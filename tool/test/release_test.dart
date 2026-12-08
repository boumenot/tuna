import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:tuna_tool/dev.dart';
import 'package:test/test.dart';

/// In-memory GitHub releases with optional interference before a call.
class FakeReleaseApi implements ReleaseApi {
  FakeReleaseApi({this.commit = 'abc'});

  String commit;
  final releases = <int, GitHubRelease>{};
  final prereleases = <int, bool>{};
  final bodies = <int, String>{};
  final log = <String>[];
  var nextId = 1;
  void Function(String call)? before;

  GitHubRelease put(
    String name, {
    bool draft = true,
    bool prerelease = true,
    Map<String, String> assets = const {},
    String tag = 'v1.0.0',
    String body = '',
  }) {
    final id = this.nextId++;
    final release = GitHubRelease.fromJson({
      'id': id,
      'tag_name': tag,
      'name': name,
      'draft': draft,
      'prerelease': prerelease,
      'assets': [
        for (final entry in assets.entries)
          {'name': entry.key, 'state': 'uploaded', 'digest': entry.value},
      ],
    });
    this.releases[release.id] = release;
    this.prereleases[release.id] = prerelease;
    this.bodies[release.id] = body;
    return release;
  }

  void setPrerelease(int id, bool prerelease) {
    final old = this.releases[id]!;
    this.prereleases[id] = prerelease;
    this.releases[id] = GitHubRelease.fromJson({
      'id': id,
      'tag_name': old.tag,
      'name': old.name,
      'draft': old.draft,
      'prerelease': prerelease,
      'assets': [
        for (final entry in old.assets.entries)
          {'name': entry.key, 'state': 'uploaded', 'digest': entry.value},
      ],
    });
  }

  void _call(String call) {
    this.log.add(call);
    this.before?.call(call);
  }

  @override
  Future<List<GitHubRelease>> list() async {
    this._call('list');
    return this.releases.values.toList();
  }

  @override
  Future<GitHubRelease?> get(int id) async {
    this._call('get $id');
    return this.releases[id];
  }

  @override
  Future<String> tagCommit(String tag) async {
    this._call('tag');
    return this.commit;
  }

  @override
  Future<GitHubRelease> createDraft(
    String tag,
    String name,
    String body,
  ) async {
    this._call('create');
    return this.put(name, tag: tag, body: body);
  }

  @override
  Future<void> upload(int id, String name, List<int> bytes) async {
    this._call('upload $name');
    this.releases[id]!.assets[name] = 'sha256:${sha256Hex(bytes)}';
  }

  @override
  Future<void> rename(int id, String tag, String name, String? body) async {
    this._call('rename $id');
    final old = this.releases[id]!;
    if (body != null) this.bodies[id] = body;
    this.releases[id] = GitHubRelease.fromJson({
      'id': id,
      // Like GitHub, an update sets the draft's tag to the one it sends.
      'tag_name': tag,
      'name': name,
      'draft': old.draft,
      'prerelease': this.prereleases[id],
      'assets': [
        for (final entry in old.assets.entries)
          {'name': entry.key, 'state': 'uploaded', 'digest': entry.value},
      ],
    });
  }

  @override
  Future<void> delete(int id) async {
    this._call('delete $id');
    this.releases.remove(id);
    this.prereleases.remove(id);
    this.bodies.remove(id);
  }
}

class FakeAttestationShell implements Shell {
  FakeAttestationShell(this.digests);

  final Map<String, String> digests;
  final calls = <List<String>>[];
  String repository = 'boumenot/tuna';
  String workflow = 'boumenot/tuna/.github/workflows/release.yml';
  String ref = 'refs/tags/v9.9.9-rc.1';
  String commit = '0123456789abcdef0123456789abcdef01234567';
  String? rejectedSubject;
  String version = '2.102.0';
  int versionExitCode = 0;
  bool versionCommandMissing = false;

  @override
  Future<int> fileMode(String path) => throw UnsupportedError(
    'fileMode is not used by attestation verification',
  );

  @override
  Future<ProcessResult> capture(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  }) async {
    if (executable != 'gh' ||
        arguments.length != 1 ||
        arguments[0] != '--version') {
      throw UnsupportedError('unexpected capture: $executable $arguments');
    }
    if (this.versionCommandMissing) {
      throw const ProcessException('gh', ['--version'], 'not found');
    }
    return ProcessResult(
      0,
      this.versionExitCode,
      'gh version ${this.version} (2026-09-30)\n',
      '',
    );
  }

  @override
  Future<int> run(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
  }) async {
    this.calls.add([executable, ...arguments]);
    if (executable != 'gh' ||
        arguments.length < 3 ||
        arguments[0] != 'attestation' ||
        arguments[1] != 'verify') {
      return 2;
    }
    String? option(String name) {
      final index = arguments.indexOf(name);
      return index < 0 || index + 1 >= arguments.length
          ? null
          : arguments[index + 1];
    }

    final file = File(arguments[2]);
    final name = file.uri.pathSegments.last;
    if (option('-R') != this.repository ||
        option('--signer-workflow') != this.workflow ||
        option('--source-ref') != this.ref ||
        option('--source-digest') != this.commit ||
        option('--bundle') == null ||
        name == this.rejectedSubject ||
        !await file.exists()) {
      return 1;
    }
    return sha256Hex(await file.readAsBytes()) == this.digests[name] ? 0 : 1;
  }
}

Future<Directory> repositoryRoot() async {
  var root = Directory.current;
  while (!await File('${root.path}/flake.nix').exists()) {
    if (root.parent.path == root.path) {
      throw StateError('Cannot find repository root');
    }
    root = root.parent;
  }
  return root;
}

void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('tuna-release-test-');
  });

  tearDown(() async {
    await temp.delete(recursive: true);
  });

  test('NuGet SBOM uses published packages and includes their license text', () async {
    final root = temp.path;
    final cache = '$root/cache/example/1.2.3';
    Future<void> write(String path, String text) async {
      await File(path).parent.create(recursive: true);
      await File(path).writeAsString(text);
    }

    await write(
      '$root/published/TunaMonitor.deps.json',
      jsonEncode({
        'libraries': {
          'Example/1.2.3': {'type': 'package'},
          'Tuna.Monitor.Core/1.0.0': {'type': 'project'},
        },
      }),
    );
    await write(
      '$root/apps/tuna-monitor-windows/src/Tuna.Monitor/obj/project.assets.json',
      jsonEncode({
        'packageFolders': {'$root/cache': {}},
        'libraries': {
          'Example/1.2.3': {'type': 'package', 'path': 'example/1.2.3'},
          'BuildOnly/4.0.0': {'type': 'package', 'path': 'buildonly/4.0.0'},
        },
      }),
    );
    await write(
      '$cache/example.nuspec',
      '<license type="expression">MIT</license>',
    );
    await write('$cache/LICENSE.txt', 'Copyright example\nMIT license text');
    await write('$cache/NOTICE', 'Example notice');
    final components = await releaseNugetComponents(root, '$root/published');
    expect(components.map((c) => c.name), ['Example']);
    expect(
      await Future.wait(
        components.single.licenses.map((f) => f.readAsString()),
      ),
      ['Copyright example\nMIT license text', 'Example notice'],
    );
    final sbom = jsonDecode(
      releaseSbom(
        version: '1.0.0',
        platform: 'windows-x64',
        archive: 'tuna.zip',
        archiveSha256: sha256Hex([]),
        commit: 'abc',
        created: DateTime.utc(2026),
        components: components,
      ),
    );
    expect(sbom['packages'][1]['versionInfo'], '1.2.3');
    expect(sbom['packages'][1]['licenseDeclared'], 'MIT');
    await File('$cache/LICENSE.txt').delete();
    await expectLater(
      releaseNugetComponents(root, '$root/published'),
      throwsA(isA<ReleaseException>()),
    );
    await write('$cache/LICENSE.txt', 'license');
    await Directory(cache).rename('$cache-missing');
    await expectLater(
      releaseNugetComponents(root, '$root/published'),
      throwsA(isA<ReleaseException>()),
    );
  });

  test('NuGet expression-only packages require reviewed upstream revisions', () async {
    final root = temp.path;
    Future<void> write(String path, String text) async {
      await File(path).parent.create(recursive: true);
      await File(path).writeAsString(text);
    }

    await write(
      '$root/published/TunaMonitor.deps.json',
      jsonEncode({
        'libraries': {
          'Grpc.Net.Client/2.85.0': {'type': 'package'},
        },
      }),
    );
    await write(
      '$root/apps/tuna-monitor-windows/src/Tuna.Monitor/obj/project.assets.json',
      jsonEncode({
        'packageFolders': {'$root/cache': {}},
        'libraries': {
          'Grpc.Net.Client/2.85.0': {
            'type': 'package',
            'path': 'grpc.net.client/2.85.0',
          },
        },
      }),
    );
    final spec = '$root/cache/grpc.net.client/2.85.0/grpc.net.client.nuspec';
    const metadata =
        '<license type="expression">Apache-2.0</license>'
        '<repository commit="a7767e28a2c2f4e89a17e9efb95f75e8a82637d0" />';
    await write(spec, metadata);
    await write('$root/tool/release/grpc-dotnet.LICENSE', 'reviewed text');
    final components = await releaseNugetComponents(root, '$root/published');
    expect(
      await components.single.licenses.single.readAsString(),
      'reviewed text',
    );
    await write(spec, metadata.replaceAll('a7767e28', '00000000'));
    await expectLater(
      releaseNugetComponents(root, '$root/published'),
      throwsA(isA<ReleaseException>()),
    );
  });

  group('archives', () {
    test('sha256 and crc32 match published vectors', () {
      expect(
        sha256Hex(const []),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
      expect(
        sha256Hex(utf8.encode('abc')),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
      expect(
        sha256Hex(
          utf8.encode(
            'abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq',
          ),
        ),
        '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1',
      );
      expect(
        sha256Hex(List.filled(1000000, 0x61)),
        'cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0',
      );
      expect(crc32(utf8.encode('123456789')), 0xcbf43926);
    });

    final entries = [
      const ArchiveEntry.directory('top/'),
      ArchiveEntry.file(
        'top/run',
        utf8.encode('#!/bin/sh\n'),
        executable: true,
      ),
      ArchiveEntry.file(
        'top/${'d' * 60}/${'n' * 90}.txt',
        utf8.encode('long path\n'),
      ),
      ArchiveEntry.file('top/empty', const []),
    ];

    Future<String> extract(
      List<int> archive,
      String name,
      List<String> tool,
    ) async {
      await File('${temp.path}/$name').writeAsBytes(archive);
      final out = Directory('${temp.path}/out-$name')..createSync();
      final result = await Process.run(tool.first, [
        ...tool.skip(1),
        '${temp.path}/$name',
      ], workingDirectory: out.path);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      return out.path;
    }

    for (final (format, name, tool) in [
      ('tar.gz', 'a.tar.gz', ['tar', '-xzf']),
      ('zip', 'a.zip', Platform.isWindows ? ['tar', '-xf'] : ['unzip', '-q']),
    ]) {
      test('$format is deterministic and extracts with system tools', () async {
        List<int> build() => format == 'zip'
            ? zipArchive(entries)
            : gzipBytes(tarArchive(entries));
        final archive = build();
        expect(build(), archive);
        final out = await extract(archive, name, tool);
        expect(
          File('$out/top/${'d' * 60}/${'n' * 90}.txt').readAsStringSync(),
          'long path\n',
        );
        expect(File('$out/top/empty').lengthSync(), 0);
        if (!Platform.isWindows) {
          expect(File('$out/top/run').statSync().mode & 0x40, isNonZero);
          expect(File('$out/top/empty').statSync().mode & 0x40, 0);
        }
      });
    }

    for (final (platform, format, tool, source) in [
      ('macos-arm64', 'tar.gz', ['tar', '-xzf'], 'README.md'),
      (
        'windows-x64',
        'zip',
        Platform.isWindows ? ['tar', '-xf'] : ['unzip', '-q'],
        'README.md',
      ),
      ('linux-x64', 'tar.gz', ['tar', '-xzf'], 'README.linux.md'),
    ]) {
      test(
        '$platform archive includes resolved verification instructions',
        () async {
          const version = '9.9.9-rc.1';
          final root = await repositoryRoot();
          final template = await File('${root.path}/tool/release/$source')
              .readAsString();
          final readme = renderReleaseReadme(template, version, platform);
          final entries = [
            ArchiveEntry.file(
              'tuna-$version-$platform/README.md',
              utf8.encode(readme),
            ),
          ];
          final archive = format == 'zip'
              ? zipArchive(entries)
              : gzipBytes(tarArchive(entries));
          final out = await extract(archive, 'readme.$format', tool);
          final extracted = await File('$out/tuna-$version-$platform/README.md')
              .readAsString();
          expect(extracted, contains('Tuna $version ($platform)'));
          expect(extracted, contains(releaseVerificationInstructions(version)));
          expect(extracted, isNot(contains(RegExp(r'\{\{[^}]+\}\}'))));
        },
      );
    }

    test('tar refuses paths it cannot represent', () {
      expect(
        () => tarArchive([ArchiveEntry.file('${'x' * 101}', const [])]),
        throwsA(anything),
      );
      expect(
        () => tarArchive([ArchiveEntry.file('top/é', const [])]),
        throwsA(anything),
      );
    });
  });

  test('notice fences outlast backtick runs in license texts', () {
    expect(markdownFence('MIT'), '```');
    expect(markdownFence('see ```code``` and ````x````'), '`````');
  });

  test(
    'release guide keeps the executable verification examples in sync',
    () async {
      final root = await repositoryRoot();
      final guide = await File('${root.path}/docs/releases.md').readAsString();
      expect(
        guide.replaceAll('\r\n', '\n'),
        contains(releaseVerificationInstructions('<V>').trim()),
      );
    },
  );

  test('release notes require the successful tagged staging job', () {
    final notes = releaseNotes('1.0.0');
    expect(notes, contains('latest tag-push Release workflow run'));
    expect(notes, contains('`Attest and stage draft` job'));
    expect(notes, contains('manual-dispatch rehearsals never stage'));
  });

  group('versions', () {
    Future<void> declare(String version) async {
      final file = File('${temp.path}/apps/tuna/contract/health.go');
      await file.parent.create(recursive: true);
      await file.writeAsString(
        'package contract\n\nconst (\n\tServiceVersion = "$version"\n)\n',
      );
    }

    test('a tag must name the declared publishable version', () async {
      await declare('3.0.0-rc.1');
      expect(await verifyReleaseTag(temp.path, 'v3.0.0-rc.1'), '3.0.0-rc.1');
      await expectLater(
        verifyReleaseTag(temp.path, 'v3.0.0'),
        throwsA(isA<ReleaseException>()),
      );
      await expectLater(
        verifyReleaseTag(temp.path, '3.0.0-rc.1'),
        throwsA(isA<ReleaseException>()),
      );
    });

    for (final version in [
      '3.0.0-dev.3',
      '1.0.0-rc.dev1',
      '01.0.0',
      '1.0.0+b',
    ]) {
      test('refuses $version', () async {
        await declare(version);
        await expectLater(
          verifyReleaseTag(temp.path, 'v$version'),
          throwsA(isA<ReleaseException>()),
        );
      });
    }

    test('reads the embedded monitor versions', () {
      expect(
        bundleShortVersion(
          '<key>CFBundleShortVersionString</key>\n  <string>1.0.0-rc.1</string>',
        ),
        '1.0.0-rc.1',
      );
      expect(
        bundleShortVersion('<key>CFBundleVersion</key><string>1</string>'),
        isNull,
      );
      String deps(Map<String, Object> libraries) =>
          jsonEncode({'libraries': libraries});
      expect(
        windowsMonitorVersion(
          deps({
            'TunaMonitor/1.0.0-rc.1': {'type': 'project'},
            'Tuna.Contract/1.0.0-rc.1': {'type': 'project'},
            'Google.Protobuf/3.36.2': {'type': 'package'},
          }),
        ),
        '1.0.0-rc.1',
      );
      expect(
        windowsMonitorVersion(
          deps({
            'TunaMonitor/1.0.0': {'type': 'package'},
          }),
        ),
        isNull,
      );
      expect(windowsMonitorVersion('not json'), isNull);
    });

    test('parses go version -m output with replacements', () {
      final info = GoBuildInfo.parse(
        'build/tuna/tuna: go1.27.3\n'
        '\tpath\tgithub.com/boumenot/tuna\n'
        '\tmod\tgithub.com/boumenot/tuna\t(devel)\t\n'
        '\tdep\tgolang.org/x/sys\tv0.1.0\th1:abc=\n'
        '\tdep\tmodernc.org/sqlite\tv1.0.0\n'
        '\t=>\tmodernc.org/sqlite\tv1.0.1\th1:def=\n'
        '\tbuild\t-trimpath=true\n'
        '\tbuild\tvcs.revision=0123\n'
        '\tbuild\tvcs.modified=false\n',
      );
      expect(info.goVersion, 'go1.27.3');
      expect(info.modules, [
        ('golang.org/x/sys', 'v0.1.0'),
        ('modernc.org/sqlite', 'v1.0.1'),
      ]);
      expect(info.settings['vcs.revision'], '0123');
      expect(info.settings['vcs.modified'], 'false');
    });
  });

  group('Linux ELF portability', () {
    /// A minimal ELF64 x86-64 image with one LOAD segment covering the file
    /// and optional INTERP and DYNAMIC segments.
    Uint8List elf({String? interpreter, List<(int, String)> names = const []}) {
      const base = 0x400000;
      final strings = BytesBuilder()..addByte(0);
      final tags = <(int, int)>[];
      for (final (tag, value) in names) {
        tags.add((tag, strings.length));
        strings
          ..add(latin1.encode(value))
          ..addByte(0);
      }
      final phnum = 1 + (interpreter == null ? 0 : 1) + (names.isEmpty ? 0 : 1);
      final interpOffset = 64 + 56 * phnum;
      final interp = interpreter == null
          ? <int>[]
          : [...latin1.encode(interpreter), 0];
      final strOffset = interpOffset + interp.length;
      final table = strings.toBytes();
      final dynOffset = (strOffset + table.length + 7) & ~7;
      final entries = [
        ...tags,
        (5, base + strOffset),
        (10, table.length),
        (0, 0),
      ];
      final length = names.isEmpty
          ? strOffset
          : dynOffset + 16 * entries.length;
      final bytes = Uint8List(length);
      final data = ByteData.sublistView(bytes);
      bytes.setAll(0, [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1]);
      data
        ..setUint16(16, 2, Endian.little)
        ..setUint16(18, 0x3e, Endian.little)
        ..setUint64(0x20, 64, Endian.little)
        ..setUint16(0x36, 56, Endian.little)
        ..setUint16(0x38, phnum, Endian.little);
      var header = 64;
      void segment(int type, int offset, int size) {
        data
          ..setUint32(header, type, Endian.little)
          ..setUint64(header + 8, offset, Endian.little)
          ..setUint64(header + 16, base + offset, Endian.little)
          ..setUint64(header + 32, size, Endian.little);
        header += 56;
      }

      segment(1, 0, length);
      if (interpreter != null) {
        segment(3, interpOffset, interp.length);
        bytes.setAll(interpOffset, interp);
      }
      if (names.isNotEmpty) {
        segment(2, dynOffset, 16 * entries.length);
        bytes.setAll(strOffset, table);
        for (final (index, (tag, value)) in entries.indexed) {
          data
            ..setUint64(dynOffset + 16 * index, tag, Endian.little)
            ..setUint64(dynOffset + 16 * index + 8, value, Endian.little);
        }
      }
      return bytes;
    }

    test('accepts static and Ubuntu-linked executables', () {
      expect(elfPortabilityProblems(elf()), isEmpty);
      expect(
        elfPortabilityProblems(
          elf(
            interpreter: ubuntuX64Interpreter,
            names: [(1, 'libc.so.6'), (15, r'$ORIGIN/')],
          ),
        ),
        isEmpty,
      );
    });

    test('refuses a Nix interpreter, RUNPATH or NEEDED path', () {
      const nix = '/nix/store/abc-glibc-2.44/lib';
      expect(
        elfPortabilityProblems(
          elf(
            interpreter: '$nix/ld-linux-x86-64.so.2',
            names: [
              (1, 'libc.so.6'),
              (
                29,
                r'$ORIGIN/:'
                    '$nix',
              ),
              (1, '$nix/libz.so.1'),
            ],
          ),
        ),
        [
          'interpreter $nix/ld-linux-x86-64.so.2',
          r'RUNPATH $ORIGIN/:'
              '$nix',
          'NEEDED $nix/libz.so.1',
        ],
      );
    });

    test('refuses a non-ELF64 file', () {
      expect(elfPortabilityProblems(Uint8List(64)), [
        'not a little-endian ELF64 file',
      ]);
    });
  });

  group('release assembly', () {
    const version = '9.9.9-rc.1';
    const tag = 'v$version';
    const assets = ReleaseAssets(version);
    late Directory macos;
    late Directory windows;
    late Directory linux;
    late Directory output;
    late StringBuffer errors;
    late Map<String, List<int>> expected;

    String child(String parent, String name) =>
        '$parent${Platform.pathSeparator}$name';

    Future<int> assemble([String releaseTag = tag]) => runRelease(
      [
        'assemble',
        releaseTag,
        macos.path,
        windows.path,
        linux.path,
        output.path,
      ],
      DevContext(
        root: temp.path,
        os: Platform.operatingSystem,
        dart: Platform.resolvedExecutable,
        out: StringBuffer(),
        err: errors,
      ),
    );

    setUp(() async {
      macos = await Directory(child(temp.path, 'macos')).create();
      windows = await Directory(child(temp.path, 'windows')).create();
      linux = await Directory(child(temp.path, 'linux')).create();
      output = Directory(child(temp.path, 'output'));
      errors = StringBuffer();
      final health = File(
        child(
          child(child(child(temp.path, 'apps'), 'tuna'), 'contract'),
          'health.go',
        ),
      );
      await health.parent.create(recursive: true);
      await health.writeAsString(
        'package contract\n\nconst (\n  ServiceVersion = "$version"\n)\n',
      );
      expected = {
        assets.archive('macos-arm64'): utf8.encode('macOS archive'),
        assets.sbom('macos-arm64'): utf8.encode('macOS SBOM'),
        assets.archive('windows-x64'): utf8.encode('Windows archive'),
        assets.sbom('windows-x64'): utf8.encode('Windows SBOM'),
        assets.archive('linux-x64'): utf8.encode('Linux archive'),
        assets.sbom('linux-x64'): utf8.encode('Linux SBOM'),
        assets.skill: utf8.encode('same skill'),
      };
      for (final entry in expected.entries) {
        for (final (platform, directory) in [
          ('macos-arm64', macos),
          ('windows-x64', windows),
          ('linux-x64', linux),
        ]) {
          if (entry.key.contains(platform) || entry.key == assets.skill) {
            await File(child(directory.path, entry.key))
                .writeAsBytes(entry.value);
          }
        }
      }
    });

    test('assembles the exact inputs and checksums with one skill', () async {
      expect(await assemble(), 0, reason: errors.toString());
      final names = [
        await for (final entry in output.list()) entry.uri.pathSegments.last,
      ]..sort();
      expect(names, [...assets.subjects, ReleaseAssets.sums]..sort());
      for (final entry in expected.entries) {
        expect(
          await File(child(output.path, entry.key)).readAsBytes(),
          orderedEquals(entry.value),
        );
      }
      final sums = [
        for (final name in assets.subjects)
          '${sha256Hex(expected[name]!)}  $name',
      ].join('\n');
      expect(
        (await File(
          child(output.path, ReleaseAssets.sums),
        ).readAsString()).trim(),
        sums,
      );
    });

    for (final (label, mutate) in <(String, Future<void> Function())>[
      (
        'different skills',
        () async {
          await File(child(windows.path, assets.skill)).writeAsString('bad');
        },
      ),
      (
        'a different Linux skill',
        () async {
          await File(child(linux.path, assets.skill)).writeAsString('bad');
        },
      ),
      (
        'a missing Linux asset',
        () async {
          await File(child(linux.path, assets.archive('linux-x64'))).delete();
        },
      ),
      (
        'an extra Linux asset',
        () async {
          await File(child(linux.path, 'extra')).writeAsString('extra');
        },
      ),
      (
        'a missing macOS asset',
        () async {
          await File(child(macos.path, assets.archive('macos-arm64'))).delete();
        },
      ),
      (
        'a missing Windows asset',
        () async {
          await File(child(windows.path, assets.sbom('windows-x64'))).delete();
        },
      ),
      (
        'an extra macOS asset',
        () async {
          await File(child(macos.path, 'extra')).writeAsString('extra');
        },
      ),
      (
        'an extra Windows asset',
        () async {
          await File(child(windows.path, 'extra')).writeAsString('extra');
        },
      ),
      (
        'a directory in place of an asset',
        () async {
          final file = File(child(macos.path, assets.sbom('macos-arm64')));
          await file.delete();
          await Directory(file.path).create();
        },
      ),
    ]) {
      test('refuses $label before writing output', () async {
        await mutate();
        expect(await assemble(), 1);
        expect(errors.toString(), isNotEmpty);
        expect(await output.exists(), isFalse);
      });
    }

    test('does not overwrite a nonempty output directory', () async {
      await output.create();
      final existing = File(child(output.path, 'existing'));
      await existing.writeAsString('keep');
      expect(await assemble(), 1);
      expect(errors.toString(), isNotEmpty);
      expect(await existing.readAsString(), 'keep');
      expect(await output.list().length, 1);
    });

    test('rejects a tag that does not match the fixture version', () async {
      expect(await assemble('v9.9.9'), 1);
      expect(errors.toString(), contains('does not match'));
      expect(await output.exists(), isFalse);
    });
  });

  group('asset directory', () {
    const assets = ReleaseAssets('1.0.0');

    Future<void> write({
      String? omit,
      String? extra,
      bool badSums = false,
      bool sidecars = true,
    }) async {
      for (final name in assets.subjects) {
        if (name != omit) await File('${temp.path}/$name').writeAsString(name);
      }
      await File('${temp.path}/${assets.bundle}').writeAsString('{}');
      final sums = [
        for (final name in assets.subjects)
          '${sha256Hex(utf8.encode(badSums && name == assets.skill ? 'x' : name))}  $name',
      ].join('\n');
      await File('${temp.path}/${ReleaseAssets.sums}').writeAsString('$sums\n');
      if (sidecars && omit == null && !badSums) {
        await writeReleaseSidecars('1.0.0', temp.path);
      }
      if (extra != null) await File('${temp.path}/$extra').writeAsString('x');
    }

    test('names macOS, Windows and Linux assets and their sidecars only', () {
      const attested = [
        'SHA256SUMS',
        'tuna-1.0.0-linux-x64.spdx.json',
        'tuna-1.0.0-linux-x64.tar.gz',
        'tuna-1.0.0-macos-arm64.spdx.json',
        'tuna-1.0.0-macos-arm64.tar.gz',
        'tuna-1.0.0-windows-x64.spdx.json',
        'tuna-1.0.0-windows-x64.zip',
        'tuna-skill-1.0.0.tar',
      ];
      expect(
        assets.all,
        [
          ...attested,
          for (final name in attested) ...[
            '$name.sha256',
            '$name.sigstore.json',
          ],
          'tuna-1.0.0.sigstore.json',
        ]..sort(),
      );
    });

    test('reads exactly the expected, checksummed set', () async {
      await write();
      expect((await readReleaseAssets('1.0.0', temp.path)).keys, hasLength(25));
    });

    test('writes ghr-style sidecars beside each attested asset', () async {
      await write();
      for (final name in assets.attested) {
        final bytes = await File('${temp.path}/$name').readAsBytes();
        expect(
          await File('${temp.path}/$name.sha256').readAsString(),
          '${sha256Hex(bytes)}  $name\n',
        );
        expect(
          await File('${temp.path}/$name.sigstore.json').readAsString(),
          '{}',
        );
      }
    });

    test('refuses to overwrite existing sidecars', () async {
      await write();
      await expectLater(
        writeReleaseSidecars('1.0.0', temp.path),
        throwsA(isA<ReleaseException>()),
      );
    });

    for (final (label, setup) in <(String, Future<void> Function())>[
      ('a missing asset', () => write(omit: assets.skill)),
      ('an extra asset', () => write(extra: 'tuna-1.0.0-linux-arm64.tar.gz')),
      ('a wrong checksum', () => write(badSums: true)),
      ('missing sidecars', () => write(sidecars: false)),
      (
        'a checksum sidecar that does not match its asset',
        () async {
          await write();
          await File(
            '${temp.path}/${assets.skill}.sha256',
          ).writeAsString('${sha256Hex(utf8.encode('x'))}  ${assets.skill}\n');
        },
      ),
      (
        'a Sigstore sidecar that differs from the bundle',
        () async {
          await write();
          await File('${temp.path}/${assets.skill}.sigstore.json')
              .writeAsString('{"other": true}');
        },
      ),
    ]) {
      test('refuses $label', () async {
        await setup();
        await expectLater(
          readReleaseAssets('1.0.0', temp.path),
          throwsA(isA<ReleaseException>()),
        );
      });
    }
  });

  group('release provenance', () {
    const version = '9.9.9-rc.1';
    const tag = 'v$version';
    const commit = '0123456789abcdef0123456789abcdef01234567';
    const assets = ReleaseAssets(version);
    late Directory root;
    late Directory directory;
    late File attestationInput;
    late StringBuffer errors;
    late FakeAttestationShell shell;
    late Map<String, List<int>> files;

    String child(String parent, String name) =>
        '$parent${Platform.pathSeparator}$name';

    Future<int> release(List<String> arguments) => runRelease(
      arguments,
      DevContext(
        root: root.path,
        os: Platform.operatingSystem,
        dart: Platform.resolvedExecutable,
        shell: shell,
        out: StringBuffer(),
        err: errors,
      ),
    );

    setUp(() async {
      root = await Directory(child(temp.path, 'checkout')).create();
      directory = await Directory(child(temp.path, 'assets')).create();
      attestationInput = File(child(temp.path, 'attestation-input.sha256'));
      errors = StringBuffer();
      final health = File(
        child(
          child(child(child(root.path, 'apps'), 'tuna'), 'contract'),
          'health.go',
        ),
      );
      await health.parent.create(recursive: true);
      await health.writeAsString(
        'package contract\n\nconst (\n  ServiceVersion = "$version"\n)\n',
      );
      files = {
        for (final name in assets.subjects) name: utf8.encode('bytes:$name'),
      };
      final sums = [
        for (final name in assets.subjects) '${sha256Hex(files[name]!)}  $name',
      ].join('\n');
      files[ReleaseAssets.sums] = utf8.encode('$sums\n');
      for (final entry in files.entries) {
        await File(child(directory.path, entry.key)).writeAsBytes(entry.value);
      }
      shell = FakeAttestationShell({
        for (final entry in files.entries) entry.key: sha256Hex(entry.value),
      });
    });

    test(
      'writes exactly eight attestation subjects outside the assets',
      () async {
        expect(
          await release([
            'attest-checksums',
            tag,
            directory.path,
            attestationInput.path,
          ]),
          0,
          reason: errors.toString(),
        );
        final names = [...assets.subjects, ReleaseAssets.sums]..sort();
        final expected = [
          for (final name in names) '${sha256Hex(files[name]!)}  $name',
        ].join('\n');
        expect((await attestationInput.readAsString()).trim(), expected);
        expect(await directory.list().length, 8);
      },
    );

    test(
      'refuses a corrupted payload before writing attestation input',
      () async {
        await File(child(directory.path, assets.skill))
            .writeAsString('changed');
        expect(
          await release([
            'attest-checksums',
            tag,
            directory.path,
            attestationInput.path,
          ]),
          1,
        );
        expect(errors.toString(), isNotEmpty);
        expect(await attestationInput.exists(), isFalse);
      },
    );

    test('refuses an attestation input inside the asset directory', () async {
      final output = File(child(directory.path, 'attestation-input.sha256'));
      expect(
        await release(['attest-checksums', tag, directory.path, output.path]),
        1,
      );
      expect(errors.toString(), isNotEmpty);
      expect(await output.exists(), isFalse);
    });

    group('verification', () {
      Future<int> verify() =>
          release(['verify-provenance', tag, directory.path, commit]);

      setUp(() async {
        await File(child(directory.path, assets.bundle)).writeAsString('{}');
        expect(
          await release(['sidecars', tag, directory.path]),
          0,
          reason: errors.toString(),
        );
      });

      test('authenticates the manifest before all seven payloads', () async {
        expect(await verify(), 0, reason: errors.toString());
        final verified = [
          for (final call in shell.calls) File(call[3]).uri.pathSegments.last,
        ];
        expect(verified, [ReleaseAssets.sums, ...assets.subjects]);
        for (final (index, call) in shell.calls.indexed) {
          expect(
            File(call[call.indexOf('--bundle') + 1]).uri,
            File(child(directory.path, '${verified[index]}.sigstore.json')).uri,
          );
        }
      });

      test('rejects a sidecar that differs from the bundle', () async {
        await File(child(directory.path, '${assets.skill}.sigstore.json'))
            .writeAsString('{"other": true}');
        expect(await verify(), 1);
        expect(errors.toString(), contains('.sigstore.json'));
      });

      for (final (label, mutate)
          in <(String, void Function(FakeAttestationShell))>[
            ('an affected version', (shell) => shell.version = '2.101.0'),
            ('a prerelease version', (shell) => shell.version = '2.102.0-pre'),
            ('an unparseable version', (shell) => shell.version = 'unknown'),
            ('a failed version command', (shell) => shell.versionExitCode = 1),
            (
              'a missing command',
              (shell) => shell.versionCommandMissing = true,
            ),
          ]) {
        test('rejects $label before verifying provenance', () async {
          mutate(shell);
          expect(await verify(), 1);
          expect(errors.toString(), contains('2.102.0'));
          expect(shell.calls, isEmpty);
        });
      }

      test('accepts a later major GitHub CLI version', () async {
        shell.version = '3.0.0';
        expect(await verify(), 0, reason: errors.toString());
      });

      for (final (label, mutate)
          in <(String, void Function(FakeAttestationShell))>[
            ('repository', (shell) => shell.repository = 'other/repository'),
            ('workflow', (shell) => shell.workflow = 'other/workflow.yml'),
            ('tag', (shell) => shell.ref = 'refs/tags/v9.9.9'),
            ('commit', (shell) => shell.commit = 'different-commit'),
          ]) {
        test('rejects an unexpected $label', () async {
          mutate(shell);
          expect(await verify(), 1);
          expect(errors.toString(), isNotEmpty);
          expect(shell.calls, hasLength(1));
        });
      }

      test('rejects a tampered checksum manifest', () async {
        await File(child(directory.path, ReleaseAssets.sums))
            .writeAsString('${utf8.decode(files[ReleaseAssets.sums]!)}\n');
        expect(await verify(), 1);
        expect(shell.calls, hasLength(1));
      });

      test('rejects a payload that no longer matches the manifest', () async {
        await File(child(directory.path, assets.skill))
            .writeAsString('changed');
        expect(await verify(), 1);
        expect(errors.toString(), contains('SHA256SUMS'));
        expect(shell.calls, hasLength(1));
      });

      test('rejects an unexpected file in the release directory', () async {
        await File(child(directory.path, 'unexpected')).writeAsString('extra');
        expect(await verify(), 1);
        expect(errors.toString(), isNotEmpty);
        expect(shell.calls, hasLength(1));
      });

      test('propagates a failed payload attestation', () async {
        shell.rejectedSubject = assets.skill;
        expect(await verify(), 1);
        expect(errors.toString(), contains(assets.skill));
      });
    });

    group('consumer verification example', () {
      late Directory bin;
      late File log;

      setUp(() async {
        await File(child(directory.path, assets.bundle)).writeAsString('{}');
        bin = await Directory(child(temp.path, 'bin')).create();
        log = File(child(temp.path, 'attestation-calls.log'));
        final gh = File(child(bin.path, Platform.isWindows ? 'gh.cmd' : 'gh'));
        if (Platform.isWindows) {
          await gh.writeAsString(r'''
@echo off
if /I "%1"=="--version" (
  echo gh version %TUNA_TEST_GH_VERSION% ^(2026-09-30^)
  exit 0
)
if /I "%1"=="release" exit 0
if /I "%1"=="api" (
  echo 0123456789abcdef0123456789abcdef01234567
  exit 0
)
if /I "%1"=="attestation" (
  >> "%TUNA_TEST_LOG%" echo %*
  if /I "%TUNA_TEST_REJECT%"=="%~nx3" exit 1
  exit 0
)
exit 2
''');
        } else {
          await gh.writeAsString(r'''#!/bin/sh
case "$1" in
  --version) echo "gh version $TUNA_TEST_GH_VERSION (2026-09-30)"; exit 0 ;;
  release) exit 0 ;;
  api) echo 0123456789abcdef0123456789abcdef01234567; exit 0 ;;
  attestation)
    printf '%s\n' "$*" >> "$TUNA_TEST_LOG"
    [ "${TUNA_TEST_REJECT:-}" = "$3" ] && exit 1
    exit 0 ;;
esac
exit 2
''');
          final chmod = await Process.run('chmod', ['+x', gh.path]);
          expect(chmod.exitCode, 0, reason: '${chmod.stderr}');
        }
      });

      Future<ProcessResult> runExample({
        String reject = '',
        String ghVersion = '2.102.0',
      }) async {
        final language = Platform.isWindows ? 'powershell' : '(?:bash|sh)';
        final match = RegExp('```$language\\r?\\n([\\s\\S]*?)\\r?\\n```')
            .firstMatch(releaseNotes(version));
        expect(match, isNotNull, reason: 'Missing $language verification');
        final script = File(
          child(temp.path, Platform.isWindows ? 'verify.ps1' : 'verify.sh'),
        );
        await script.writeAsString(match!.group(1)!);
        final executable = Platform.isWindows
            ? '${Platform.environment['SystemRoot']}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe'
            : '/bin/bash';
        final arguments = Platform.isWindows
            ? ['-NoProfile', '-NonInteractive', '-File', script.path]
            : [script.path];
        final systemPath = Platform.isWindows
            ? '${Platform.environment['SystemRoot']}\\System32'
            : '/usr/bin:/bin';
        return Process.run(
          executable,
          arguments,
          workingDirectory: directory.path,
          environment: {
            'PATH': '${bin.path}${Platform.isWindows ? ';' : ':'}$systemPath',
            // A Dart child inherits PowerShell 7's incompatible module path.
            if (Platform.isWindows)
              'PSModulePath':
                  '${Platform.environment['SystemRoot']}\\System32\\WindowsPowerShell\\v1.0\\Modules',
            'TUNA_TEST_LOG': log.path,
            'TUNA_TEST_REJECT': reject,
            'TUNA_TEST_GH_VERSION': ghVersion,
          },
        );
      }

      test(
        'verifies the manifest and all payloads against the tagged commit',
        () async {
          final result = await runExample();
          expect(
            result.exitCode,
            0,
            reason: '${result.stdout}\n${result.stderr}',
          );
          final calls = await log.readAsLines();
          expect(calls, hasLength(8));
          expect(calls.first, startsWith('attestation verify SHA256SUMS '));
          for (final call in calls) {
            expect(call, contains('-R boumenot/tuna'));
            expect(
              call,
              contains(
                '--signer-workflow boumenot/tuna/.github/workflows/release.yml',
              ),
            );
            expect(call, contains('--source-ref refs/tags/$tag'));
            expect(call, contains('--source-digest $commit'));
            expect(call, contains('--bundle ${assets.bundle}'));
          }
        },
      );

      test('stops if the checksum manifest attestation fails', () async {
        final result = await runExample(reject: ReleaseAssets.sums);
        expect(result.exitCode, isNot(0), reason: '${result.stderr}');
        expect(await log.readAsLines(), hasLength(1));
      });

      test('rejects vulnerable or prerelease GitHub CLI versions', () async {
        for (final version in ['2.101.0', '2.102.0-pre', 'unknown']) {
          final result = await runExample(ghVersion: version);
          expect(result.exitCode, isNot(0), reason: 'gh version $version');
          expect('${result.stderr}', contains('2.102.0'));
          expect(await log.exists(), isFalse);
        }
      });

      test('rejects a malformed or duplicate checksum entry', () async {
        final manifest = File(child(directory.path, ReleaseAssets.sums));
        final lines = await manifest.readAsLines();
        lines[1] = lines[0];
        await manifest.writeAsString('${lines.join('\n')}\n');
        final result = await runExample();
        expect(result.exitCode, isNot(0));
        expect(await log.readAsLines(), hasLength(1));
      });

      test(
        'rejects a changed payload and a failed payload attestation',
        () async {
          final skill = File(child(directory.path, assets.skill));
          await skill.writeAsString('changed');
          expect((await runExample()).exitCode, isNot(0));
          await skill.writeAsBytes(files[assets.skill]!);
          final result = await runExample(reject: assets.skill);
          expect(result.exitCode, isNot(0));
        },
      );
    });
  });

  group('staging (docs/model/ReleasePublication.tla)', () {
    const tag = 'v1.0.0';
    const staging = '$tag (staging: incomplete, do not publish)';
    final assets = {'a.tar.gz': utf8.encode('a'), 'b.zip': utf8.encode('b')};
    Map<String, String> digests([Map<String, List<int>>? set]) => {
      for (final MapEntry(:key, :value) in (set ?? assets).entries)
        key: 'sha256:${sha256Hex(value)}',
    };

    Future<GitHubRelease> stage(FakeReleaseApi api) => stageRelease(
      api,
      tag: tag,
      commit: 'abc',
      assets: assets,
      notes: 'notes',
      log: (_) {},
    );

    test('creates a verified draft and renames it last', () async {
      final api = FakeReleaseApi()..put('other', tag: 'v0.9.0', draft: false);
      final release = await stage(api);
      expect(release.name, tag);
      expect(release.draft, isTrue);
      expect(release.assets, digests());
      expect(api.log.sublist(api.log.length - 3), [
        'rename ${release.id}',
        'get ${release.id}',
        'tag',
      ]);
      expect(api.releases[1]!.name, 'other');
    });

    test('is idempotent for an identical reviewable draft', () async {
      final api = FakeReleaseApi();
      final existing = api.put(tag, assets: digests());
      expect((await stage(api)).id, existing.id);
      expect(api.log, isNot(contains(startsWith('create'))));
    });

    test('refuses an identical draft that is not a prerelease', () async {
      final api = FakeReleaseApi()
        ..put(tag, assets: digests(), prerelease: false);
      await expectLater(stage(api), throwsA(isA<ReleaseException>()));
      expect(api.log, isNot(contains(startsWith('create'))));
    });

    test('rechecks an existing draft before accepting it', () async {
      final api = FakeReleaseApi();
      final existing = api.put(tag, assets: digests());
      api.before = (call) {
        if (call == 'get ${existing.id}') {
          api.setPrerelease(existing.id, false);
        }
      };
      await expectLater(stage(api), throwsA(isA<ReleaseException>()));
    });

    test('refuses a prerelease flag change before finalizing', () async {
      final api = FakeReleaseApi();
      api.before = (call) {
        if (call == 'get 1' && api.releases[1]!.name == staging) {
          api.setPrerelease(1, false);
        }
      };
      await expectLater(stage(api), throwsA(isA<ReleaseException>()));
      expect(api.releases[1]!.name, staging);
      expect(api.log, isNot(contains('rename 1')));
    });

    test(
      'refuses a prerelease flag change during final verification',
      () async {
        final api = FakeReleaseApi();
        api.before = (call) {
          if (call == 'get 1' && api.releases[1]!.name == tag) {
            api.setPrerelease(1, false);
          }
        };
        await expectLater(stage(api), throwsA(isA<ReleaseException>()));
        expect(api.releases[1]!.name, staging);
      },
    );

    test(
      'refuses a prerelease flag change immediately before renaming',
      () async {
        final api = FakeReleaseApi();
        api.before = (call) {
          if (call == 'rename 1') api.setPrerelease(1, false);
        };
        await expectLater(stage(api), throwsA(isA<ReleaseException>()));
        expect(api.releases[1]!.name, staging);
      },
    );

    test('marks a changed upload incomplete after finalizing', () async {
      final api = FakeReleaseApi();
      api.before = (call) {
        if (call == 'rename 1' && api.releases[1]!.name == staging) {
          api.releases[1]!.assets.remove('b.zip');
        }
      };
      await expectLater(stage(api), throwsA(isA<ReleaseException>()));
      expect(api.releases[1]!.name, staging);
    });

    test(
      'preserves the release body when marking a draft incomplete',
      () async {
        final api = FakeReleaseApi();
        api.before = (call) {
          if (call == 'get 1' && api.releases[1]!.name == tag) {
            api.releases[1]!.assets.remove('b.zip');
            api.bodies[1] = 'changed notes';
          }
        };
        await expectLater(stage(api), throwsA(isA<ReleaseException>()));
        expect(api.releases[1]!.name, staging);
        expect(api.bodies[1], 'changed notes');
      },
    );

    test('does not quarantine a release that became published', () async {
      final api = FakeReleaseApi();
      api.before = (call) {
        if (call == 'get 1' && api.releases[1]!.name == tag) {
          final old = api.releases[1]!;
          api.releases[1] = GitHubRelease(
            id: old.id,
            tag: old.tag,
            name: old.name,
            draft: false,
            prerelease: old.prerelease,
            assets: old.assets,
          );
        }
      };
      await expectLater(stage(api), throwsA(isA<ReleaseException>()));
      expect(api.releases[1]!.draft, isFalse);
      expect(api.log.where((call) => call == 'rename 1'), hasLength(1));
    });

    test('does not quarantine a draft whose tag changed', () async {
      final api = FakeReleaseApi();
      api.before = (call) {
        final old = api.releases[1];
        if (call == 'get 1' &&
            old != null &&
            old.name == tag &&
            old.tag == tag) {
          api.releases[1] = GitHubRelease(
            id: old.id,
            tag: 'v2.0.0',
            name: old.name,
            draft: true,
            prerelease: old.prerelease,
            assets: old.assets,
          );
        }
      };
      await expectLater(stage(api), throwsA(isA<ReleaseException>()));
      expect(api.releases[1]!.tag, 'v2.0.0');
      expect(api.log.where((call) => call == 'rename 1'), hasLength(1));
    });

    test('refuses a tag moved during final verification', () async {
      final api = FakeReleaseApi();
      api.before = (call) {
        if (call == 'get 1' && api.releases[1]!.name == tag) {
          api.commit = 'moved';
        }
      };
      await expectLater(stage(api), throwsA(isA<ReleaseException>()));
      expect(api.releases[1]!.name, staging);
    });

    test('never replaces a differing reviewable draft', () async {
      final api = FakeReleaseApi();
      api.put(tag, assets: {'a.tar.gz': digests()['a.tar.gz']!});
      await expectLater(stage(api), throwsA(isA<ReleaseException>()));
      expect(
        api.log.where((call) => !call.startsWith('list') && call != 'tag'),
        isEmpty,
      );
    });

    test('refuses a published release', () async {
      final api = FakeReleaseApi()..put(tag, draft: false, assets: digests());
      await expectLater(stage(api), throwsA(isA<ReleaseException>()));
      expect(api.releases, hasLength(1));
    });

    test('refuses an unrecognized draft', () async {
      final api = FakeReleaseApi()..put('my notes');
      await expectLater(stage(api), throwsA(isA<ReleaseException>()));
      expect(api.releases, hasLength(1));
    });

    test('replaces an incomplete staging draft from a crashed run', () async {
      final api = FakeReleaseApi();
      final stale = api.put(staging, assets: {'a.tar.gz': 'sha256:00'});
      final release = await stage(api);
      expect(api.releases.keys, [release.id]);
      expect(api.log, contains('delete ${stale.id}'));
    });

    test('does not delete a staging draft that changed meanwhile', () async {
      final api = FakeReleaseApi();
      final stale = api.put(staging);
      api.before = (call) {
        if (call == 'get ${stale.id}') {
          api.releases[stale.id] = GitHubRelease(
            id: stale.id,
            tag: tag,
            name: tag,
            draft: true,
            prerelease: true,
            assets: {},
          );
        }
      };
      await expectLater(stage(api), throwsA(isA<ReleaseException>()));
      expect(api.releases[stale.id]!.name, tag);
    });

    test('does not delete a staging draft whose tag changed', () async {
      final api = FakeReleaseApi();
      final stale = api.put(staging);
      api.before = (call) {
        if (call == 'get ${stale.id}') {
          api.releases[stale.id] = GitHubRelease(
            id: stale.id,
            tag: 'v2.0.0',
            name: staging,
            draft: true,
            prerelease: true,
            assets: {},
          );
        }
      };
      await expectLater(stage(api), throwsA(isA<ReleaseException>()));
      expect(api.releases[stale.id]!.tag, 'v2.0.0');
      expect(api.log, isNot(contains('delete ${stale.id}')));
    });

    test('leaves a corrupted upload marked incomplete', () async {
      final api = FakeReleaseApi();
      api.before = (call) {
        if (call == 'get 1') api.releases[1]!.assets['b.zip'] = 'sha256:00';
      };
      await expectLater(stage(api), throwsA(isA<ReleaseException>()));
      expect(api.releases[1]!.name, staging);
      expect(api.log, isNot(contains('rename 1')));
    });

    test('fails closed when GitHub reports no digest', () async {
      final api = FakeReleaseApi();
      api.before = (call) {
        if (call == 'get 1') api.releases[1]!.assets.updateAll((_, _) => '');
      };
      await expectLater(stage(api), throwsA(isA<ReleaseException>()));
      expect(api.releases[1]!.name, staging);
    });

    test('refuses a tag that moved off the built commit', () async {
      final api = FakeReleaseApi(commit: 'other');
      await expectLater(stage(api), throwsA(isA<ReleaseException>()));
      expect(api.log, ['tag']);
    });

    test('rechecks the tag before finalizing', () async {
      final api = FakeReleaseApi();
      api.before = (call) {
        if (call == 'get 1') api.commit = 'moved';
      };
      await expectLater(stage(api), throwsA(isA<ReleaseException>()));
      expect(api.releases[1]!.name, staging);
    });
  });
}
