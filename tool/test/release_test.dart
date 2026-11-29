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
  final log = <String>[];
  var nextId = 1;
  void Function(String call)? before;

  GitHubRelease put(
    String name, {
    bool draft = true,
    Map<String, String> assets = const {},
    String tag = 'v1.0.0',
  }) {
    final release = GitHubRelease(
      id: this.nextId++,
      tag: tag,
      name: name,
      draft: draft,
      assets: Map.of(assets),
    );
    this.releases[release.id] = release;
    return release;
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
    return this.put(name, tag: tag);
  }

  @override
  Future<void> upload(int id, String name, List<int> bytes) async {
    this._call('upload $name');
    this.releases[id]!.assets[name] = 'sha256:${sha256Hex(bytes)}';
  }

  @override
  Future<void> rename(int id, String name, String body) async {
    this._call('rename $id');
    final old = this.releases[id]!;
    this.releases[id] = GitHubRelease(
      id: id,
      tag: old.tag,
      name: name,
      draft: old.draft,
      assets: old.assets,
    );
  }

  @override
  Future<void> delete(int id) async {
    this._call('delete $id');
    this.releases.remove(id);
  }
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

  group('Linux rehearsal ELF portability', () {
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

  group('asset directory', () {
    const assets = ReleaseAssets('1.0.0');

    Future<void> write({
      String? omit,
      String? extra,
      bool badSums = false,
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
      if (extra != null) await File('${temp.path}/$extra').writeAsString('x');
    }

    test('names macOS and Windows assets only', () {
      expect(assets.all, [
        'SHA256SUMS',
        'tuna-1.0.0-macos-arm64.spdx.json',
        'tuna-1.0.0-macos-arm64.tar.gz',
        'tuna-1.0.0-windows-x64.spdx.json',
        'tuna-1.0.0-windows-x64.zip',
        'tuna-1.0.0.sigstore.json',
        'tuna-skill-1.0.0.tar',
      ]);
    });

    test('reads exactly the expected, checksummed set', () async {
      await write();
      expect((await readReleaseAssets('1.0.0', temp.path)).keys, hasLength(7));
    });

    for (final (label, setup) in <(String, Future<void> Function())>[
      ('a missing asset', () => write(omit: assets.skill)),
      ('an extra asset', () => write(extra: 'tuna-1.0.0-linux-x64.tar.gz')),
      ('a wrong checksum', () => write(badSums: true)),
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
      expect(api.log.indexOf('rename ${release.id}'), api.log.length - 2);
      expect(api.releases[1]!.name, 'other');
    });

    test('is idempotent for an identical reviewable draft', () async {
      final api = FakeReleaseApi();
      final existing = api.put(tag, assets: digests());
      expect((await stage(api)).id, existing.id);
      expect(api.log, isNot(contains(startsWith('create'))));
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
            assets: {},
          );
        }
      };
      await expectLater(stage(api), throwsA(isA<ReleaseException>()));
      expect(api.releases[stale.id]!.name, tag);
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
