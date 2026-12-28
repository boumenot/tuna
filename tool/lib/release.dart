part of 'dev.dart';

/// Release target per host, named in every platform asset.
const releasePlatforms = {
  'macos': 'macos-arm64',
  'windows': 'windows-x64',
  'linux': 'linux-x64',
};

/// The program interpreter of Ubuntu x86-64 dynamic executables.
const ubuntuX64Interpreter = '/lib64/ld-linux-x86-64.so.2';

const _releaseRepository = 'boumenot/tuna';
const _healthSource = 'apps/tuna/contract/health.go';
const _monitorPackage = 'apps/tuna-monitor-macos';

final _semVer = RegExp(
  r'^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)'
  r'(?:-((?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)'
  r'(?:\.(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*))?$',
);

final _gitCommit = RegExp(r'^(?:[0-9a-f]{40}|[0-9a-f]{64})$');

class _BuildStamp {
  const _BuildStamp(this.version, this.commit, this.dirty);

  final String version;
  final String commit;
  final bool dirty;

  String get fullVersion =>
      '${this.version}+${this.commit.substring(0, 12)}${this.dirty ? '.dirty' : ''}';
}

Future<_BuildStamp> _readBuildStamp(DevContext context) async {
  final release = context.releaseVersion;
  final version = release ?? await _developmentVersion(context.root);
  final commit = (await _captureText(context, 'git', [
    '-C',
    context.root,
    'rev-parse',
    'HEAD',
  ])).trim();
  if (!_gitCommit.hasMatch(commit)) {
    throw const ReleaseException('Cannot determine the checkout commit.');
  }
  final expected = context._releaseCommit;
  if (expected != null && (release == null || commit != expected)) {
    throw ReleaseException(
      'Checkout commit $commit does not match release commit $expected.',
    );
  }
  final changes = await _captureText(context, 'git', [
    '-C',
    context.root,
    'status',
    '--porcelain',
    '--untracked-files=normal',
  ]);
  final dirty = changes.trim().isNotEmpty;
  if (release != null && dirty) {
    throw const ReleaseException('A release build requires a clean checkout.');
  }
  return _BuildStamp(version, commit, dirty);
}

class ReleaseException implements Exception {
  const ReleaseException(this.message);

  final String message;

  @override
  String toString() => this.message;
}

/// Asset names of one release; the published set is exactly [all].
class ReleaseAssets {
  const ReleaseAssets(this.version);

  final String version;

  static const sums = 'SHA256SUMS';

  String archive(String platform) =>
      'tuna-${this.version}-$platform.'
      '${platform.startsWith('windows') ? 'zip' : 'tar.gz'}';
  String sbom(String platform) => 'tuna-${this.version}-$platform.spdx.json';
  String get skill => 'tuna-skill-${this.version}.tar';
  String get bundle => 'tuna-${this.version}.sigstore.json';

  /// Assets covered by [sums] and the provenance attestation.
  List<String> get subjects => [
    for (final platform in releasePlatforms.values) ...[
      this.archive(platform),
      this.sbom(platform),
    ],
    this.skill,
  ]..sort();

  /// Every attestation subject: the payloads and [sums].
  List<String> get attested => [...this.subjects, sums]..sort();

  /// Per-asset `<asset>.sha256` checksum sidecar, as ghr and Zeven publish.
  static String checksumSidecar(String name) => '$name.sha256';

  /// Per-asset `<asset>.sigstore.json` copy of [bundle], as ghr and Zeven
  /// publish; the one bundle covers every [attested] subject by name.
  static String bundleSidecar(String name) => '$name.sigstore.json';

  List<String> get sidecars => [
    for (final name in this.attested) ...[
      checksumSidecar(name),
      bundleSidecar(name),
    ],
  ]..sort();

  List<String> get all =>
      [...this.attested, this.bundle, ...this.sidecars]..sort();
}

/// The neutral `ServiceVersion` declared by the checkout's Go contract.
Future<String> _developmentVersion(String root) async {
  final String source;
  try {
    source = await File('$root/$_healthSource').readAsString();
  } on FileSystemException catch (error) {
    throw ReleaseException('Cannot read $_healthSource: ${error.message}.');
  }
  final match = RegExp(
    r'^\s*(?:var )?ServiceVersion\s*=\s*"([^"]*)"',
    multiLine: true,
  ).firstMatch(source);
  final version = match?.group(1);
  if (version == null || !_semVer.hasMatch(version)) {
    throw ReleaseException(
      'No SemVer ServiceVersion (without build metadata) in $_healthSource.',
    );
  }
  return version;
}

/// Returns the release version for [tag], or throws unless it is publishable.
String verifyReleaseTag(String tag) {
  final version = tag.startsWith('v') ? tag.substring(1) : '';
  final match = _semVer.firstMatch(version);
  if (match == null || match.end != version.length) {
    throw ReleaseException(
      'Invalid release tag ${jsonEncode(tag)}; expected vMAJOR.MINOR.PATCH '
      'with an optional SemVer prerelease and no build metadata.',
    );
  }
  final prerelease = match.group(4) ?? '';
  if (prerelease.split('.').any((part) => part.startsWith('dev'))) {
    throw ReleaseException(
      'Tag $tag is a development version and is not publishable.',
    );
  }
  return version;
}

/// Parsed `go version -m` output.
class GoBuildInfo {
  GoBuildInfo(this.goVersion, this.modules, this.settings);

  factory GoBuildInfo.parse(String output) {
    final lines = const LineSplitter().convert(output);
    if (lines.isEmpty || !lines.first.contains(': go')) {
      throw const ReleaseException('Unrecognized go version -m output.');
    }
    final goVersion = lines.first.substring(lines.first.lastIndexOf(': ') + 2);
    final modules = <(String, String)>[];
    final settings = <String, String>{};
    for (final line in lines.skip(1)) {
      final fields = line.trim().split('\t');
      switch (fields) {
        case ['dep', final path, final version, ...]:
          modules.add((path, version));
        case ['=>', final path, final version, ...]:
          modules[modules.length - 1] = (path, version);
        case ['build', final setting]:
          final separator = setting.indexOf('=');
          if (separator > 0) {
            settings[setting.substring(0, separator)] = setting.substring(
              separator + 1,
            );
          }
      }
    }
    return GoBuildInfo(goVersion.trim(), modules, settings);
  }

  final String goVersion;

  /// Linked modules after replacement, as (path, version).
  final List<(String, String)> modules;
  final Map<String, String> settings;
}

Future<String> _captureText(
  DevContext context,
  String executable,
  List<String> arguments, {
  String? workingDirectory,
}) async {
  final ProcessResult result;
  try {
    result = await context.shell.capture(
      executable,
      arguments,
      workingDirectory: workingDirectory,
    );
  } on ProcessException catch (error) {
    throw ReleaseException('Cannot run $executable: ${error.message}');
  }
  if (result.exitCode != 0) {
    throw ReleaseException(
      '$executable ${arguments.join(' ')} failed (exit ${result.exitCode}): '
      '${result.stderr}',
    );
  }
  return result.stdout as String;
}

final _licenseFile = RegExp(
  r'^(licen[cs]e|copying|notice)([-._][0-9a-z.-]*)?$',
  caseSensitive: false,
);

/// License and notice files at the top of [directory], sorted by name.
Future<List<File>> _licenseFiles(String directory, String component) async {
  final files = [
    await for (final entry in Directory(directory).list(followLinks: false))
      if (entry is File && _licenseFile.hasMatch(_baseName(entry.path))) entry,
  ]..sort((a, b) => _baseName(a.path).compareTo(_baseName(b.path)));
  if (!files.any(
    (file) => !_baseName(file.path).toLowerCase().startsWith('notice'),
  )) {
    throw ReleaseException('No license file for $component in $directory.');
  }
  return files;
}

/// A third-party component shipped in a release archive.
class _Component {
  _Component(
    this.name,
    this.version,
    this.source,
    this.licenses, {
    this.licenseDeclared = 'NOASSERTION',
  });

  final String name;
  final String version;
  final String source;
  final List<File> licenses;
  final String licenseDeclared;
}

/// Runtime NuGet packages in the published monitor, not build/test packages.
/// Restore metadata locates the exact cache used by locked dotnet publish.
Future<List<_Component>> releaseNugetComponents(
  String root,
  String published,
) async {
  final deps = jsonDecode(
    await File('$published/TunaMonitor.deps.json').readAsString(),
  ) as Map<String, dynamic>;
  final assets = jsonDecode(
    await File(
      '$root/apps/tuna-monitor-windows/src/Tuna.Monitor/obj/project.assets.json',
    ).readAsString(),
  ) as Map<String, dynamic>;
  final folders = (assets['packageFolders'] as Map<String, dynamic>).keys;
  final libraries = assets['libraries'] as Map<String, dynamic>;
  final runtime = deps['libraries'] as Map<String, dynamic>;
  final names = [
    for (final entry in runtime.entries)
      if ((entry.value as Map<String, dynamic>)['type'] == 'package') entry.key,
  ]..sort();
  final components = <_Component>[];
  for (final name in names) {
    final library = libraries[name] as Map<String, dynamic>?;
    if (library == null || library['type'] != 'package') {
      throw ReleaseException('Missing restored NuGet package $name.');
    }
    final path = library['path'] as String;
    String? directory;
    for (final folder in folders) {
      if (await Directory('$folder/$path').exists()) {
        directory = '$folder/$path';
        break;
      }
    }
    if (directory == null) {
      throw ReleaseException('Missing NuGet cache for $name.');
    }
    final parts = name.split('/');
    final id = parts[0];
    final version = parts[1];
    final nuspec = await File('$directory/${id.toLowerCase()}.nuspec')
        .readAsString();
    final declared = RegExp(r'<license type="expression">([^<]+)</license>')
        .firstMatch(nuspec)
        ?.group(1);
    if (declared == null) {
      throw ReleaseException('Missing SPDX license expression for $name.');
    }
    final licenses = [
      await for (final entry in Directory(directory).list(followLinks: false))
        if (entry is File && _licenseFile.hasMatch(_baseName(entry.path)))
          entry,
    ]..sort((a, b) => a.path.compareTo(b.path));
    if (!licenses.any(
      (file) => !_baseName(file.path).toLowerCase().startsWith('notice'),
    )) {
      // These packages declare a license expression but omit the text.
      // Refuse changed upstream revisions until their notices are reviewed.
      final pinned = switch ((id, version, declared)) {
        (
          'Grpc.Core.Api' ||
              'Grpc.Net.Client' ||
              'Grpc.Net.Common' ||
              'Grpc.StatusProto',
          '2.85.0',
          'Apache-2.0',
        ) =>
          ('grpc-dotnet', 'a7767e28a2c2f4e89a17e9efb95f75e8a82637d0'),
        ('Google.Protobuf', '3.36.2', 'BSD-3-Clause') => (
          'protobuf',
          '2c74169b34066ceb8ddb6b882fcb3fb32d737a55',
        ),
        _ => null,
      };
      if (pinned == null || !nuspec.contains('commit="${pinned.$2}"')) {
        throw ReleaseException('No reviewed license text for $name.');
      }
      licenses.add(File('$root/tool/release/${pinned.$1}.LICENSE'));
    }
    components.add(
      _Component(
        id,
        version,
        'https://www.nuget.org/packages/$id/$version',
        licenses,
        licenseDeclared: declared,
      ),
    );
  }
  if (components.isEmpty) {
    throw const ReleaseException(
      'Published monitor has no NuGet dependencies.',
    );
  }
  return components;
}

Future<List<_Component>> _goComponents(
  DevContext context,
  GoBuildInfo info,
) async {
  final components = <_Component>[
    _Component(
      'Go standard library and runtime',
      info.goVersion,
      'https://go.dev',
      [File('${context.root}/tool/release/go.LICENSE')],
    ),
  ];
  if (info.modules.isEmpty) return components;
  final output = await _captureText(context, 'go', [
    'mod',
    'download',
    '-json',
    for (final (path, version) in info.modules) '$path@$version',
  ], workingDirectory: '${context.root}/apps/tuna');
  final directories = <String, String>{};
  for (final match in RegExp(
    r'^\{$.*?^\}$',
    multiLine: true,
    dotAll: true,
  ).allMatches(output)) {
    final module = jsonDecode(match.group(0)!) as Map<String, dynamic>;
    if (module['Error'] != null || module['Dir'] is! String) {
      throw ReleaseException(
        'Cannot locate Go module ${module['Path']}: ${module['Error']}',
      );
    }
    directories['${module['Path']}@${module['Version']}'] =
        module['Dir'] as String;
  }
  for (final (path, version) in info.modules) {
    final directory = directories['$path@$version'];
    if (directory == null) {
      throw ReleaseException('Cannot locate Go module $path@$version.');
    }
    components.add(
      _Component(
        path,
        version,
        'https://pkg.go.dev/$path@$version',
        await _licenseFiles(directory, '$path@$version'),
      ),
    );
  }
  return components;
}

Future<List<_Component>> _swiftComponents(DevContext context) async {
  final resolved = jsonDecode(
    await File('${context.root}/$_monitorPackage/Package.resolved')
        .readAsString(),
  ) as Map<String, dynamic>;
  final components = <_Component>[];
  for (final pin in (resolved['pins'] as List).cast<Map<String, dynamic>>()) {
    final location = pin['location'] as String;
    final state = pin['state'] as Map<String, dynamic>;
    final checkout = location
        .split('/')
        .last
        .replaceFirst(RegExp(r'\.git$'), '');
    components.add(
      _Component(
        pin['identity'] as String,
        '${state['version']} (${state['revision']})',
        location,
        await _licenseFiles(
          '${context.root}/$_monitorPackage/.build/checkouts/$checkout',
          pin['identity'] as String,
        ),
      ),
    );
  }
  return components;
}

Future<String> _notices(String version, List<_Component> components) async {
  final notices = StringBuffer()
    ..writeln('# Third-party notices for Tuna $version')
    ..writeln()
    ..writeln(
      'Tuna is licensed under the MIT License (LICENSE). This archive also '
      'contains the following third-party software.',
    );
  for (final component in components) {
    notices
      ..writeln()
      ..writeln('## ${component.name} ${component.version}')
      ..writeln()
      ..writeln('Source: ${component.source}');
    for (final license in component.licenses) {
      final text = (await license.readAsString()).trimRight();
      final fence = markdownFence(text);
      notices
        ..writeln()
        ..writeln('### ${_baseName(license.path)}')
        ..writeln()
        ..writeln('${fence}text')
        ..writeln(text)
        ..writeln(fence);
    }
  }
  return notices.toString();
}

/// A Markdown code fence longer than any backtick run in [text].
String markdownFence(String text) {
  var longest = 0;
  for (final run in RegExp('`+').allMatches(text)) {
    if (run.end - run.start > longest) longest = run.end - run.start;
  }
  return '`' * (longest < 3 ? 3 : longest + 1);
}

String _spdxId(String name) =>
    'SPDXRef-Package-${name.replaceAll(RegExp(r'[^A-Za-z0-9.-]'), '-')}';

/// An SPDX 2.3 JSON document describing one platform archive.
String releaseSbom({
  required String version,
  required String platform,
  required String archive,
  required String archiveSha256,
  required String commit,
  required DateTime created,
  required List<_Component> components,
}) {
  final root = _spdxId('tuna');
  final packages = <Map<String, Object?>>[
    {
      'SPDXID': root,
      'name': 'tuna',
      'versionInfo': version,
      'packageFileName': archive,
      'downloadLocation':
          'https://github.com/$_releaseRepository/releases/download/v$version/$archive',
      'filesAnalyzed': false,
      'checksums': [
        {'algorithm': 'SHA256', 'checksumValue': archiveSha256},
      ],
      'licenseConcluded': 'MIT',
      'licenseDeclared': 'MIT',
      'copyrightText': 'NOASSERTION',
      'sourceInfo':
          'Built from git commit $commit of '
          'https://github.com/$_releaseRepository for $platform.',
    },
  ];
  final relationships = <Map<String, String>>[
    {
      'spdxElementId': 'SPDXRef-DOCUMENT',
      'relationshipType': 'DESCRIBES',
      'relatedSpdxElement': root,
    },
  ];
  for (final component in components) {
    final id = _spdxId(component.name);
    packages.add({
      'SPDXID': id,
      'name': component.name,
      'versionInfo': component.version,
      'downloadLocation': component.source,
      'filesAnalyzed': false,
      'licenseConcluded': 'NOASSERTION',
      'licenseDeclared': component.licenseDeclared,
      'copyrightText': 'NOASSERTION',
    });
    relationships.add({
      'spdxElementId': root,
      'relationshipType': 'CONTAINS',
      'relatedSpdxElement': id,
    });
  }
  final document = {
    'spdxVersion': 'SPDX-2.3',
    'dataLicense': 'CC0-1.0',
    'SPDXID': 'SPDXRef-DOCUMENT',
    'name': 'tuna-$version-$platform',
    'documentNamespace':
        'https://github.com/$_releaseRepository/releases/v$version/$platform/$commit',
    'creationInfo': {
      'created': '${created.toUtc().toIso8601String().split('.').first}Z',
      'creators': ['Tool: tuna-dev-package-release'],
    },
    'packages': packages,
    'relationships': relationships,
  };
  return '${const JsonEncoder.withIndent('  ').convert(document)}\n';
}

Future<void> _requireNoNixLinks(
  DevContext context,
  List<String> binaries,
) async {
  for (final binary in binaries) {
    final libraries = await _captureText(context, '/usr/bin/otool', [
      '-L',
      binary,
    ]);
    if (libraries.contains('/nix/store/')) {
      throw ReleaseException(
        '$binary links a Nix store library and would not run elsewhere:\n'
        '$libraries',
      );
    }
  }
}

/// Reasons an ELF64 x86-64 executable would not start on a clean Ubuntu
/// host: an interpreter other than [ubuntuX64Interpreter], or a Nix store
/// path in its interpreter, `NEEDED`, `RPATH` or `RUNPATH`. A static
/// executable has none.
List<String> elfPortabilityProblems(Uint8List bytes) {
  if (bytes.length < 64 ||
      bytes[0] != 0x7f ||
      bytes[1] != 0x45 ||
      bytes[2] != 0x4c ||
      bytes[3] != 0x46 ||
      bytes[4] != 2 ||
      bytes[5] != 1) {
    return ['not a little-endian ELF64 file'];
  }
  final data = ByteData.sublistView(bytes);
  int u16(int offset) => data.getUint16(offset, Endian.little);
  int u32(int offset) => data.getUint32(offset, Endian.little);
  int u64(int offset) => data.getUint64(offset, Endian.little);
  String text(int start, int end) {
    var stop = start;
    while (stop < end && bytes[stop] != 0) {
      stop++;
    }
    return String.fromCharCodes(bytes, start, stop);
  }

  final phoff = u64(0x20);
  final phentsize = u16(0x36);
  final phnum = u16(0x38);
  if (phentsize < 56 || phoff + phnum * phentsize > bytes.length) {
    return ['truncated program headers'];
  }
  final loads = <(int, int, int)>[];
  String? interpreter;
  (int, int)? dynamic;
  for (var index = 0; index < phnum; index++) {
    final header = phoff + index * phentsize;
    final type = u32(header);
    final offset = u64(header + 8);
    final address = u64(header + 16);
    final size = u64(header + 32);
    if (type != 1 && type != 2 && type != 3) continue;
    if (offset + size > bytes.length) return ['truncated segment $index'];
    switch (type) {
      case 1:
        loads.add((address, offset, size));
      case 2:
        dynamic = (offset, size);
      case 3:
        interpreter = text(offset, offset + size);
    }
  }
  final problems = <String>[
    if (interpreter != null && interpreter != ubuntuX64Interpreter)
      'interpreter $interpreter',
  ];
  if (dynamic case (final start, final size)) {
    int? strtab;
    var strsz = 0;
    final names = <(String, int)>[];
    for (var entry = start; entry + 16 <= start + size; entry += 16) {
      final tag = u64(entry);
      final value = u64(entry + 8);
      if (tag == 0) break;
      switch (tag) {
        case 1:
          names.add(('NEEDED', value));
        case 5:
          strtab = value;
        case 10:
          strsz = value;
        case 15:
          names.add(('RPATH', value));
        case 29:
          names.add(('RUNPATH', value));
      }
    }
    int? table;
    for (final (address, offset, length) in loads) {
      if (strtab != null && strtab >= address && strtab < address + length) {
        table = offset + strtab - address;
      }
    }
    if (names.isNotEmpty && table == null) {
      problems.add('unmapped dynamic string table');
    } else if (table != null) {
      final end = table + strsz > bytes.length ? bytes.length : table + strsz;
      for (final (kind, offset) in names) {
        if (table + offset >= end) {
          problems.add('$kind outside the string table');
          continue;
        }
        final value = text(table + offset, end);
        if (value.contains('/nix/store/')) problems.add('$kind $value');
      }
    }
  }
  return problems;
}

Future<void> _requirePortableElf(List<String> binaries) async {
  for (final binary in binaries) {
    final problems = elfPortabilityProblems(await File(binary).readAsBytes());
    if (problems.isNotEmpty) {
      throw ReleaseException(
        '$binary would not run on a clean Ubuntu host: '
        '${problems.join('; ')}. Build it with a host toolchain outside the '
        'Nix store (for example the upstream Dart SDK).',
      );
    }
  }
}

/// The version of the `TunaMonitor` project recorded in a published
/// [depsJson], if it records exactly one.
String? windowsMonitorVersion(String depsJson) {
  final Object? deps;
  try {
    deps = jsonDecode(depsJson);
  } on FormatException {
    return null;
  }
  if (deps is! Map<String, dynamic>) return null;
  final libraries = deps['libraries'];
  if (libraries is! Map<String, dynamic>) return null;
  final versions = [
    for (final entry in libraries.entries)
      if (entry.key.startsWith('TunaMonitor/') &&
          entry.value is Map<String, dynamic> &&
          (entry.value as Map<String, dynamic>)['type'] == 'project')
        entry.key.substring('TunaMonitor/'.length),
  ];
  return versions.length == 1 ? versions.single : null;
}

/// Refuses a packaged monitor whose embedded version is not [version].
Future<void> _requireMonitorVersion(
  DevContext context,
  String top,
  _BuildStamp stamp, {
  required bool macos,
  required bool windows,
}) async {
  if (macos) {
    final bundle = '$top/$_monitorArtifact/Contents';
    final plist = '$bundle/Info.plist';
    final info = await File(plist).readAsString();
    _requireVersion(plist, bundleShortVersion(info), stamp.version);
    final commits = _bundleCommit.allMatches(info).toList();
    _requireVersion(
      '$plist (TunaCommit)',
      commits.length == 1 ? commits.single[2] : null,
      stamp.commit,
    );
    final binary = '$bundle/MacOS/TunaMonitor';
    final reported = await _captureText(context, binary, ['--version']);
    _requireVersion(binary, reported.trim(), stamp.fullVersion);
  } else if (windows) {
    final monitor = '$top/$_windowsMonitorArtifact';
    final deps = '$monitor/TunaMonitor.deps.json';
    _requireVersion(
      deps,
      windowsMonitorVersion(await File(deps).readAsString()),
      stamp.version,
    );
    for (final dll in ['TunaMonitor.dll', 'Tuna.Contract.dll']) {
      final path = '$monitor/$dll';
      final reported = await _captureText(context, 'powershell.exe', [
        '-NoProfile',
        '-File',
        '${context.root}/tool/release/read-product-version.ps1',
        '-Path',
        path,
      ]);
      _requireVersion(path, reported.trim(), stamp.fullVersion);
    }
  }
}

void _requireVersion(String path, Object? actual, String version) {
  if (actual != version) {
    throw ReleaseException(
      '$path reports version ${actual ?? '(none)'}, expected $version.',
    );
  }
}

/// Checks the staged runner's version without contacting a broker.
Future<void> verifyPackagedTunaVersion(
  DevContext context,
  String executable,
  String version,
) async {
  final text = await _captureText(context, executable, ['version', '--json']);
  final Object? info = jsonDecode(text);
  _requireVersion(
    executable,
    info is Map<String, dynamic> ? info['service_version'] : null,
    version,
  );
}

Future<int> _packageRelease(DevContext context) async {
  final platform = releasePlatforms[context.os];
  if (platform == null) {
    context.err.writeln(
      'Release packaging supports ${releasePlatforms.keys.join(', ')}.',
    );
    return unavailableExitCode;
  }
  final windows = context.os == 'windows';
  final macos = context.os == 'macos';
  final linux = context.os == 'linux';
  final output = Directory('${context.buildRoot}/release');
  Directory? staging;
  try {
    final stamp = await context._buildStamp;
    final version = stamp.version;
    final commit = stamp.commit;
    final assets = ReleaseAssets(version);
    if (stamp.dirty) {
      throw const ReleaseException(
        'The checkout has uncommitted changes; release assets must come from '
        'a commit.',
      );
    }
    final committed = DateTime.fromMillisecondsSinceEpoch(
      int.parse(
            (await _captureText(context, 'git', [
              '-C',
              context.root,
              'show',
              '-s',
              '--format=%ct',
              'HEAD',
            ])).trim(),
          ) *
          1000,
      isUtc: true,
    );

    final receipt = File('${context.buildRoot}/validated-apps.json');
    if (!await receipt.exists()) {
      throw const ReleaseException(
        'No validated app set. Run the brokered check all command first.',
      );
    }
    final manifest = jsonDecode(await receipt.readAsString());
    if (manifest is! Map<String, dynamic> ||
        manifest['os'] != context.os ||
        manifest['checksums'] is! String) {
      throw const ReleaseException(
        'Invalid or incompatible validation receipt.',
      );
    }
    final expected = manifest['checksums'] as String;
    await _validateArtifacts(context, context.buildRoot);
    if (await _checksums(context, context.buildRoot) != expected) {
      throw const ReleaseException(
        'Artifacts changed after check all; rerun brokered check all.',
      );
    }
    final executable = windows ? 'tuna.exe' : 'tuna';
    final tuna = '${context.buildRoot}/tuna/$executable';
    final info = GoBuildInfo.parse(
      await _captureText(context, 'go', ['version', '-m', tuna]),
    );
    if (info.settings['vcs.revision'] != commit ||
        info.settings['vcs.modified'] != 'false') {
      // Go also counts untracked, non-ignored files as modifications.
      final status = (await _captureText(context, 'git', [
        '-C',
        context.root,
        'status',
        '--porcelain',
      ])).trim();
      throw ReleaseException(
        '$tuna was not built from unmodified commit $commit '
        '(vcs.revision=${info.settings['vcs.revision']}, '
        'vcs.modified=${info.settings['vcs.modified']}); remove or ignore '
        'untracked files and rerun check all.'
        '${status.isEmpty ? '' : '\nCurrent git status:\n$status'}',
      );
    }

    await output.create(recursive: true);
    staging = await output.createTemp('.package-');
    final name = 'tuna-$version-$platform';
    final top = '${staging.path}/$name';
    await Directory('$top/tuna').create(recursive: true);
    await File(tuna).copy('$top/tuna/$executable');
    if (macos) {
      await Directory('$top/tuna-monitor-macos').create();
      await _copyDirectory(
        '${context.buildRoot}/$_monitorArtifact',
        '$top/$_monitorArtifact',
      );
    } else if (windows) {
      await _copyDirectory(
        '${context.buildRoot}/$_windowsMonitorArtifact',
        '$top/$_windowsMonitorArtifact',
      );
    }
    await receipt.copy('$top/validated-apps.json');
    await _validateArtifacts(context, top);
    if (await _checksums(context, top) != expected) {
      throw const ReleaseException('Copied artifacts differ from check all.');
    }
    await verifyPackagedTunaVersion(
      context,
      '$top/tuna/$executable',
      stamp.fullVersion,
    );
    await _requireMonitorVersion(
      context,
      top,
      stamp,
      macos: macos,
      windows: windows,
    );

    final installer = '$top/tuna-install${windows ? '.exe' : ''}';
    var code = await context.shell.run(context.dart, [
      'compile',
      'exe',
      '-DTUNA_BUILD_VERSION=${stamp.fullVersion}',
      '--output',
      installer,
      '${context.root}/tool/release_install.dart',
    ], workingDirectory: context.root);
    if (code == 0 && macos) {
      code = await context.shell.run('/usr/bin/codesign', [
        '--force',
        '--sign',
        '-',
        installer,
      ]);
    }
    if (code != 0 || !await File(installer).exists()) {
      throw ReleaseException(
        'Cannot build the release installer (exit $code).',
      );
    }
    await _captureText(context, installer, ['--help']);
    final installerVersion = await _captureText(context, installer, [
      '--version',
    ]);
    _requireVersion(installer, installerVersion.trim(), stamp.fullVersion);
    if (linux) await _requirePortableElf(['$top/tuna/tuna', installer]);
    if (macos) {
      await _requireNoNixLinks(context, [
        '$top/tuna/tuna',
        '$top/$_monitorArtifact/Contents/MacOS/TunaMonitor',
        installer,
      ]);
      await Directory('$top/tool').create();
      await File('${context.root}/tool/render-tuna-launch-agent.sh')
          .copy('$top/tool/render-tuna-launch-agent.sh');
    }

    final components = [
      ...await _goComponents(context, info),
      if (macos) ...await _swiftComponents(context),
      if (windows)
        ...await releaseNugetComponents(
          context.root,
          '$top/$_windowsMonitorArtifact',
        ),
      _Component(
        'Dart runtime (tuna-install)',
        Platform.version.split(' ').first,
        'https://dart.dev',
        [File('${context.root}/tool/release/dart.LICENSE')],
      ),
    ];
    await File('${context.root}/LICENSE').copy('$top/LICENSE');
    await File('$top/THIRD_PARTY_NOTICES.md')
        .writeAsString(await _notices(version, components));
    await File('$top/README.md').writeAsString(
      renderReleaseReadme(
        await File(
          '${context.root}/tool/release/'
          '${linux ? 'README.linux.md' : 'README.md'}',
        ).readAsString(),
        version,
        platform,
      ),
    );
    await File('$top/BUILD-INFO.json').writeAsString(
      '${const JsonEncoder.withIndent('  ').convert({'version': version, 'platform': platform, 'commit': commit, 'committed': '${committed.toIso8601String().split('.').first}Z', 'go': info.goVersion, 'goBuild': info.settings, 'dart': Platform.version})}\n',
    );

    final entries = await archiveTree(context, top, name);
    final archive = windows
        ? zipArchive(entries)
        : gzipBytes(tarArchive(entries));
    final skill = await File('${context.root}/$_skillSource').readAsBytes();
    if (!utf8.decode(skill).startsWith('---\nname: tuna\n')) {
      throw const ReleaseException('Missing "name: tuna" skill front matter.');
    }
    final files = {
      assets.archive(platform): archive,
      assets.sbom(platform): utf8.encode(
        releaseSbom(
          version: version,
          platform: platform,
          archive: assets.archive(platform),
          archiveSha256: sha256Hex(archive),
          commit: commit,
          created: committed,
          components: components,
        ),
      ),
      assets.skill: skillArchive(skill),
    };
    for (final MapEntry(key: asset, value: bytes) in files.entries) {
      await File('${staging.path}/$asset').writeAsBytes(bytes, flush: true);
    }
    for (final asset in files.keys) {
      await File('${staging.path}/$asset').rename('${output.path}/$asset');
      context.out.writeln('Packaged: ${output.path}/$asset');
    }
    return 0;
  } on ReleaseException catch (error) {
    context.err.writeln('Cannot package release: ${error.message}');
  } on FileSystemException catch (error) {
    context.err.writeln(
      'Cannot package release: ${error.message}: ${error.path}',
    );
  } on FormatException catch (error) {
    context.err.writeln('Cannot package release: ${error.message}');
  } finally {
    if (staging != null && await staging.exists()) {
      await staging.delete(recursive: true);
    }
  }
  return 1;
}

/// `tuna-install` in a release archive: installs or uninstalls the archive's
/// validated app set with the same safeguards as `install all`.
Future<int> runReleaseInstaller(
  List<String> arguments,
  DevContext context,
) async {
  switch (arguments) {
    case ['--version']:
      context.out.writeln(
        const String.fromEnvironment(
          'TUNA_BUILD_VERSION',
          defaultValue: '0.0.0-dev+unknown',
        ),
      );
      return 0;
    case ['install']:
      return _withArtifactsLock(context, () => _install(context, 'all'));
    case ['uninstall']:
      return _withArtifactsLock(
        context,
        () => _uninstall(context, 'all', release: true),
      );
    case ['-h' || '--help' || 'help']:
      context.out.writeln(_installerUsage(context.os));
      return 0;
  }
  context.err.writeln(_installerUsage(context.os));
  return usageExitCode;
}

String _installerUsage(String os) {
  final supervision = switch (os) {
    'windows' =>
      '\n             Also registers and (re)starts the per-user broker logon '
          'task.',
    'linux' =>
      '\n             Also enables and (re)starts the systemd user unit '
          '$linuxUnitName.',
    _ => '',
  };
  final removal = switch (os) {
    'windows' => ' and the logon task',
    'linux' => ' and the systemd user unit',
    _ => '',
  };
  return '''
Usage: tuna-install <install|uninstall|--version>

  install    Install this archive's validated Tuna apps for the current
             account; refuses running or foreign installations.$supervision
  uninstall  Remove installed Tuna apps$removal; keeps broker data and logs.

See README.md in this directory.''';
}

Future<int> runRelease(List<String> arguments, DevContext context) async {
  try {
    switch (arguments) {
      case ['verify-tag', final tag]:
        context.out.writeln(verifyReleaseTag(tag));
        return 0;
      case ['assemble', final tag, ...final paths]
          when paths.length == releasePlatforms.length + 1:
        final version = verifyReleaseTag(tag);
        final output = paths.last;
        await assembleReleaseSubjects(version, {
          for (final (index, platform) in releasePlatforms.values.indexed)
            platform: paths[index],
        }, output);
        context.out.writeln('Assembled release assets in $output.');
        return 0;
      case ['attest-checksums', final tag, final directory, final output]:
        final version = verifyReleaseTag(tag);
        await writeReleaseAttestationChecksums(version, directory, output);
        context.out.writeln('Wrote attestation checksums to $output.');
        return 0;
      case ['sidecars', final tag, final directory]:
        final version = verifyReleaseTag(tag);
        await writeReleaseSidecars(version, directory);
        context.out.writeln('Wrote per-asset sidecars in $directory.');
        return 0;
      case ['verify-provenance', final tag, final directory, final commit]:
        final version = verifyReleaseTag(tag);
        await verifyReleaseProvenance(
          version,
          tag,
          directory,
          commit,
          context.shell,
        );
        context.out.writeln('Verified release provenance for $tag.');
        return 0;
      case ['stage', final tag, final directory]:
        final version = verifyReleaseTag(tag);
        final api = GitHubReleaseApi.fromEnvironment();
        final commit = Platform.environment['GITHUB_SHA'];
        if (commit == null || commit.isEmpty) {
          throw const ReleaseException('GITHUB_SHA is required.');
        }
        final release = await stageRelease(
          api,
          tag: tag,
          commit: commit,
          assets: await readReleaseAssets(version, directory),
          notes: releaseNotes(version),
          log: context.out.writeln,
        );
        context.out.writeln(
          'Staged draft prerelease ${release.name} (id ${release.id}). Review '
          'it, then publish it manually; this workflow never publishes.',
        );
        return 0;
    }
  } on ReleaseException catch (error) {
    context.err.writeln('Release refused: ${error.message}');
    return 1;
  } on FileSystemException catch (error) {
    context.err.writeln('Release failed: ${error.message}: ${error.path}');
    return 1;
  }
  context.err.writeln(_usage);
  return usageExitCode;
}

/// Combines each release platform's `package release` output, given by
/// platform name in [inputs], into the release subjects and `SHA256SUMS`;
/// every platform must carry byte-identical skill archives.
Future<void> assembleReleaseSubjects(
  String version,
  Map<String, String> inputs,
  String outputDirectory,
) async {
  final assets = ReleaseAssets(version);
  final platforms = releasePlatforms.values.toList();
  if (inputs.length != platforms.length ||
      !platforms.every(inputs.containsKey)) {
    throw ReleaseException(
      'Release inputs must be exactly ${platforms.join(', ')}; '
      'found ${inputs.keys.join(', ')}.',
    );
  }
  final files = <String, List<int>>{};
  for (final platform in platforms) {
    final directory = inputs[platform]!;
    final expected = [
      assets.archive(platform),
      assets.sbom(platform),
      assets.skill,
    ]..sort();
    final entries = await Directory(directory)
        .list(followLinks: false)
        .toList();
    final names = [for (final entry in entries) _baseName(entry.path)]..sort();
    if (names.join('\n') != expected.join('\n') ||
        entries.any((entry) => entry is! File)) {
      throw ReleaseException(
        '$platform input must contain exactly the files '
        '${expected.join(', ')}; found ${names.join(', ')}.',
      );
    }
    for (final entry in entries) {
      final name = _baseName(entry.path);
      final bytes = await File(entry.path).readAsBytes();
      final previous = files[name];
      if (previous != null) {
        if (!_sameBytes(previous, bytes)) {
          throw const ReleaseException('The platform skill archives differ.');
        }
      } else {
        files[name] = bytes;
      }
    }
  }

  final output = Directory(outputDirectory);
  final type = await FileSystemEntity.type(output.path, followLinks: false);
  if (type != FileSystemEntityType.notFound &&
      (type != FileSystemEntityType.directory ||
          !await output.list(followLinks: false).isEmpty)) {
    throw ReleaseException('Output directory must be empty: $outputDirectory');
  }
  await output.create(recursive: true);
  for (final name in assets.subjects) {
    final file = File('$outputDirectory/$name');
    await file.create(exclusive: true);
    await file.writeAsBytes(files[name]!, flush: true);
  }
  final sums = File('$outputDirectory/${ReleaseAssets.sums}');
  await sums.create(exclusive: true);
  await sums.writeAsString(
    '${[for (final name in assets.subjects) '${sha256Hex(files[name]!)}  $name'].join('\n')}\n',
    flush: true,
  );
}

bool _sameBytes(List<int> first, List<int> second) {
  if (first.length != second.length) return false;
  for (var index = 0; index < first.length; index++) {
    if (first[index] != second[index]) return false;
  }
  return true;
}

Future<void> writeReleaseAttestationChecksums(
  String version,
  String directory,
  String output,
) async {
  final files = await _readReleaseAssetSet(version, directory, bundle: false);
  final assetDirectory = await Directory(directory).resolveSymbolicLinks();
  final outputDirectory = await File(output).absolute.parent
      .resolveSymbolicLinks();
  final assetsPath = Platform.isWindows
      ? assetDirectory.toLowerCase()
      : assetDirectory;
  final outputPath = Platform.isWindows
      ? outputDirectory.toLowerCase()
      : outputDirectory;
  if (outputPath == assetsPath ||
      outputPath.startsWith('$assetsPath${Platform.pathSeparator}')) {
    throw const ReleaseException(
      'Attestation checksums must be outside the release asset directory.',
    );
  }
  final names = ReleaseAssets(version).attested;
  final file = File(output);
  await file.create(exclusive: true);
  await file.writeAsString(
    '${[for (final name in names) '${sha256Hex(files[name]!)}  $name'].join('\n')}\n',
    flush: true,
  );
}

Future<void> verifyReleaseProvenance(
  String version,
  String tag,
  String directory,
  String commit,
  Shell shell,
) async {
  if (!RegExp(r'^(?:[0-9a-f]{40}|[0-9a-f]{64})$').hasMatch(commit)) {
    throw const ReleaseException('A full lowercase source commit is required.');
  }
  await _requirePatchedGitHubCli(shell);
  final assets = ReleaseAssets(version);
  Future<void> verify(String name) async {
    final code = await shell.run('gh', [
      'attestation',
      'verify',
      '$directory/$name',
      '-R',
      _releaseRepository,
      '--bundle',
      '$directory/${ReleaseAssets.bundleSidecar(name)}',
      '--signer-workflow',
      '$_releaseRepository/.github/workflows/release.yml',
      '--source-ref',
      'refs/tags/$tag',
      '--source-digest',
      commit,
    ]);
    if (code != 0) {
      throw ReleaseException(
        'Provenance verification failed for $name (exit $code).',
      );
    }
  }

  await verify(ReleaseAssets.sums);
  await readReleaseAssets(version, directory);
  for (final name in assets.subjects) {
    await verify(name);
  }
}

Future<void> _requirePatchedGitHubCli(Shell shell) async {
  const message =
      'GitHub CLI 2.102.0 or newer is required for provenance verification.';
  final ProcessResult result;
  try {
    result = await shell.capture('gh', ['--version']);
  } on ProcessException catch (error) {
    throw ReleaseException('$message Cannot run gh: ${error.message}');
  }
  final match = RegExp(r'^gh version ([0-9]+)\.([0-9]+)\.([0-9]+)(?:\s|$)')
      .firstMatch(result.stdout.toString());
  final major = match == null ? null : int.tryParse(match[1]!);
  final minor = match == null ? null : int.tryParse(match[2]!);
  final patch = match == null ? null : int.tryParse(match[3]!);
  if (result.exitCode != 0 ||
      major == null ||
      minor == null ||
      patch == null ||
      major < 2 ||
      (major == 2 && minor < 102)) {
    throw const ReleaseException(message);
  }
}

/// Reads exactly the expected release assets from [directory] and checks
/// that `SHA256SUMS` covers every subject and every per-asset sidecar
/// matches its asset and the bundle.
Future<Map<String, List<int>>> readReleaseAssets(
  String version,
  String directory,
) => _readReleaseAssetSet(version, directory, bundle: true, sidecars: true);

Future<Map<String, List<int>>> _readReleaseAssetSet(
  String version,
  String directory, {
  required bool bundle,
  bool sidecars = false,
}) async {
  final assets = ReleaseAssets(version);
  final expected = [
    ...assets.attested,
    if (bundle) assets.bundle,
    if (sidecars) ...assets.sidecars,
  ]..sort();
  final entries = await Directory(directory).list(followLinks: false).toList();
  final names = [for (final entry in entries) _baseName(entry.path)]..sort();
  if (names.join('\n') != expected.join('\n') ||
      entries.any((entry) => entry is! File)) {
    throw ReleaseException(
      'Asset directory must contain exactly ${expected.join(', ')}; '
      'found ${names.join(', ')}.',
    );
  }
  final files = <String, List<int>>{
    for (final name in expected)
      name: await File('$directory/$name').readAsBytes(),
  };
  final sums = [
    for (final name in assets.subjects) '${sha256Hex(files[name]!)}  $name',
  ].join('\n');
  final String manifest;
  try {
    manifest = utf8.decode(files[ReleaseAssets.sums]!).trim();
  } on FormatException {
    throw const ReleaseException('SHA256SUMS is not valid UTF-8.');
  }
  if (manifest != sums) {
    throw const ReleaseException('SHA256SUMS does not match the assets.');
  }
  if (sidecars) {
    for (final name in assets.attested) {
      final checksum = ReleaseAssets.checksumSidecar(name);
      if (!_sameBytes(files[checksum]!, _checksumLine(name, files[name]!))) {
        throw ReleaseException('$checksum does not match $name.');
      }
      final sidecar = ReleaseAssets.bundleSidecar(name);
      if (!_sameBytes(files[sidecar]!, files[assets.bundle]!)) {
        throw ReleaseException('$sidecar differs from ${assets.bundle}.');
      }
    }
  }
  return files;
}

List<int> _checksumLine(String name, List<int> bytes) =>
    utf8.encode('${sha256Hex(bytes)}  $name\n');

/// Writes the per-asset `<asset>.sha256` and `<asset>.sigstore.json`
/// sidecars beside the attested assets and their bundle in [directory].
Future<void> writeReleaseSidecars(String version, String directory) async {
  final files = await _readReleaseAssetSet(version, directory, bundle: true);
  final assets = ReleaseAssets(version);
  for (final name in assets.attested) {
    for (final (sidecar, bytes) in [
      (ReleaseAssets.checksumSidecar(name), _checksumLine(name, files[name]!)),
      (ReleaseAssets.bundleSidecar(name), files[assets.bundle]!),
    ]) {
      final file = File('$directory/$sidecar');
      await file.create(exclusive: true);
      await file.writeAsBytes(bytes, flush: true);
    }
  }
  await readReleaseAssets(version, directory);
}

String renderReleaseReadme(String template, String version, String platform) =>
    template
        .replaceAll('{{version}}', version)
        .replaceAll('{{platform}}', platform)
        .replaceAll(
          '{{verification}}',
          releaseVerificationInstructions(version),
        );

String releaseVerificationInstructions(String version) =>
    r'''
### Quick check with ghr

Every attested asset has a `<asset>.sha256` checksum and a
`<asset>.sigstore.json` copy of the provenance bundle beside it, so
[`ghr`](https://github.com/cataggar/ghr) can verify a download on its own:

```text
ghr download boumenot/tuna@v{{version}}
ghr download boumenot/tuna/tuna-{{version}}-windows-x64.zip@v{{version}}
ghr download boumenot/tuna/tuna-skill-{{version}}.tar@v{{version}}
```

The first picks the archive for the current platform. Accept the download
only if `ghr` prints all four of `verified github sha256`, `verified sha256`,
`verified sigstore` and `verified github attestation`, and each identity is
`https://github.com/boumenot/tuna/.github/workflows/release.yml@refs/tags/v{{version}}`
with issuer `https://token.actions.githubusercontent.com`. A zero exit
status alone is not enough: `ghr` succeeds with weaker checks when a release
lacks provenance. This is build provenance, not code signing. The scripts
below also bind every asset to the tag's commit and check the exact asset set.

Tuna's own Windows executables are not Authenticode-signed. Some of the
ZIP's third-party NuGet DLLs (Google.Protobuf and Grpc.*) carry vendor
signatures with legacy PKCS#9 (non RFC 3161) timestamps, which `ghr` 0.10.5
rejects before its attestation step.
For the Windows ZIP, add `--skip-authenticode` and still require all four
lines and the identity above (upstream: cataggar/ghr#270).

### macOS and Linux (Bash)

Run in an empty download directory with GitHub CLI 2.102.0 or newer installed:

```bash
set -euo pipefail
gh_version="$(gh --version)" || { echo 'Cannot run gh --version' >&2; exit 1; }
if ! printf '%s\n' "$gh_version" | awk '
  NR == 1 {
    split($3, v, "[.]")
    if ($1 != "gh" || $2 != "version" ||
        $3 !~ /^[0-9]+\.[0-9]+\.[0-9]+$/ ||
        v[1] < 2 || (v[1] == 2 && v[2] < 102)) exit 1
    valid = 1
  }
  END { if (!valid) exit 1 }
'; then
  echo 'GitHub CLI 2.102.0 or newer is required' >&2
  exit 1
fi
repo='boumenot/tuna'
tag='v{{version}}'
version="${tag#v}"
bundle="tuna-${version}.sigstore.json"
workflow="$repo/.github/workflows/release.yml"
gh release download "$tag" -R "$repo"
commit="$(gh api "repos/$repo/commits/$tag" --jq .sha)"
case "$commit" in
  *[!0-9a-f]*|'') echo 'Invalid tag commit' >&2; exit 1 ;;
esac
if [ "${#commit}" -ne 40 ] && [ "${#commit}" -ne 64 ]; then
  echo 'Invalid tag commit' >&2
  exit 1
fi
verify() {
  gh attestation verify "$1" -R "$repo" --bundle "$bundle" \
    --signer-workflow "$workflow" --source-ref "refs/tags/$tag" \
    --source-digest "$commit"
}
verify SHA256SUMS
assets=(
  "tuna-${version}-linux-x64.spdx.json"
  "tuna-${version}-linux-x64.tar.gz"
  "tuna-${version}-macos-arm64.spdx.json"
  "tuna-${version}-macos-arm64.tar.gz"
  "tuna-${version}-windows-x64.spdx.json"
  "tuna-${version}-windows-x64.zip"
  "tuna-skill-${version}.tar"
)
names="$(awk 'NF != 2 || length($1) != 64 || $1 !~ /^[0-9a-f]+$/ { exit 1 } { print $2 }' SHA256SUMS)" || {
  echo 'Malformed SHA256SUMS' >&2; exit 1;
}
expected="$(printf '%s\n' "${assets[@]}")"
[ "$names" = "$expected" ] || { echo 'Unexpected checksum subjects' >&2; exit 1; }
if command -v sha256sum >/dev/null; then
  sha256sum -c SHA256SUMS
else
  shasum -a 256 -c SHA256SUMS
fi
for asset in "${assets[@]}"; do verify "$asset"; done
```

### Windows (PowerShell)

Run in an empty download directory with GitHub CLI 2.102.0 or newer installed:

```powershell
$ErrorActionPreference = 'Stop'
$GhVersion = (& gh --version | Out-String)
$GhMatch = [regex]::Match($GhVersion, '^gh version ([0-9]+)\.([0-9]+)\.([0-9]+)(?:\s|$)')
if ($LASTEXITCODE -ne 0 -or -not $GhMatch.Success -or
    [int]$GhMatch.Groups[1].Value -lt 2 -or
    ([int]$GhMatch.Groups[1].Value -eq 2 -and [int]$GhMatch.Groups[2].Value -lt 102)) {
  throw 'GitHub CLI 2.102.0 or newer is required'
}
$Repo = 'boumenot/tuna'
$Tag = 'v{{version}}'
$Version = $Tag.Substring(1)
$Bundle = "tuna-$Version.sigstore.json"
$Workflow = "$Repo/.github/workflows/release.yml"
& gh release download $Tag -R $Repo
if ($LASTEXITCODE -ne 0) { throw 'Release download failed' }
$Commit = (& gh api "repos/$Repo/commits/$Tag" --jq '.sha' | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or $Commit -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') {
  throw 'Cannot resolve the tag to a commit'
}
function Test-Provenance([string] $File) {
  & gh attestation verify $File -R $Repo --bundle $Bundle `
    --signer-workflow $Workflow --source-ref "refs/tags/$Tag" `
    --source-digest $Commit
  if ($LASTEXITCODE -ne 0) { throw "Provenance verification failed: $File" }
}
Test-Provenance 'SHA256SUMS'
$Expected = @(
  "tuna-$Version-linux-x64.spdx.json"
  "tuna-$Version-linux-x64.tar.gz"
  "tuna-$Version-macos-arm64.spdx.json"
  "tuna-$Version-macos-arm64.tar.gz"
  "tuna-$Version-windows-x64.spdx.json"
  "tuna-$Version-windows-x64.zip"
  "tuna-skill-$Version.tar"
)
$Lines = @(Get-Content -LiteralPath 'SHA256SUMS')
if ($Lines.Count -ne $Expected.Count) { throw 'Unexpected checksum count' }
$Seen = @{}
foreach ($Line in $Lines) {
  $Match = [regex]::Match($Line, '^([0-9a-f]{64})  ([^/\\]+)$')
  if (-not $Match.Success) { throw 'Malformed SHA256SUMS' }
  $Hash = $Match.Groups[1].Value
  $Name = $Match.Groups[2].Value
  if ($Expected -cnotcontains $Name -or $Seen.ContainsKey($Name)) {
    throw "Unexpected or duplicate checksum: $Name"
  }
  $Seen[$Name] = $true
  if (-not (Test-Path -LiteralPath $Name -PathType Leaf)) {
    throw "Missing asset: $Name"
  }
  if ((Get-FileHash -LiteralPath $Name -Algorithm SHA256).Hash.ToLowerInvariant() -cne $Hash) {
    throw "Checksum mismatch: $Name"
  }
}
foreach ($Name in $Expected) {
  if (-not $Seen.ContainsKey($Name)) { throw "Missing checksum: $Name" }
  Test-Provenance $Name
}
```
'''
        .replaceAll('{{version}}', version);

String releaseNotes(String version) =>
    '''
Tuna $version for macOS 26+ on Apple Silicon, Windows 10/11 x64 and
Ubuntu 26.04 LTS x64.

This is a prerelease. Assets are not signed with a developer identity or
notarized. Verify the checksum manifest and all seven payloads before
installing; the Sigstore bundle cannot attest itself.

**Do not publish until the latest tag-push Release workflow run for this tag
has succeeded, including its `Attest and stage draft` job, and its commit
matches the tag.** A draft title alone does not prove finalization succeeded;
manual-dispatch rehearsals never stage. Do not edit or publish a draft while
staging is running; inspect failed or cancelled attempts before retrying.

${releaseVerificationInstructions(version)}
Each archive's README.md covers installation, upgrade, rollback and
uninstall. The Linux archive has no monitor.''';

String _stagingName(String tag) => '$tag (staging: incomplete, do not publish)';

/// A GitHub release as returned by the REST API.
class GitHubRelease {
  GitHubRelease({
    required this.id,
    required this.tag,
    required this.name,
    required this.draft,
    required this.prerelease,
    required this.assets,
  });

  factory GitHubRelease.fromJson(Map<String, dynamic> json) => GitHubRelease(
    id: json['id'] as int,
    tag: json['tag_name'] as String,
    name: (json['name'] as String?) ?? '',
    draft: json['draft'] as bool,
    prerelease: json['prerelease'] as bool,
    assets: {
      for (final asset
          in (json['assets'] as List? ?? const []).cast<Map<String, dynamic>>())
        if (asset['state'] == 'uploaded')
          asset['name'] as String: (asset['digest'] as String?) ?? '',
    },
  );

  final int id;
  final String tag;
  final String name;
  final bool draft;
  final bool prerelease;

  /// Uploaded asset name to `sha256:` digest (empty when GitHub has none).
  final Map<String, String> assets;
}

/// The release API calls staging makes; each is one GitHub request.
abstract class ReleaseApi {
  Future<List<GitHubRelease>> list();
  Future<GitHubRelease?> get(int id);
  Future<String> tagCommit(String tag);
  Future<GitHubRelease> createDraft(String tag, String name, String body);
  Future<void> upload(int id, String name, List<int> bytes);

  /// Renames draft [id]; [tag] is always resent because GitHub detaches a
  /// draft from its tag (`untagged-…`) when an update omits `tag_name`.
  Future<void> rename(int id, String tag, String name, String? body);
  Future<void> delete(int id);
}

bool _hasExactly(GitHubRelease release, Map<String, List<int>> assets) =>
    release.assets.length == assets.length &&
    assets.entries.every(
      (asset) =>
          release.assets[asset.key] == 'sha256:${sha256Hex(asset.value)}',
    );

/// Stages [assets] as a reviewable draft prerelease named [tag]; see
/// docs/model/ReleasePublication.tla. Never publishes or intentionally
/// replaces a reviewable draft. Maintainers must not edit or publish drafts
/// during staging because GitHub cannot make updates or deletions conditional.
Future<GitHubRelease> stageRelease(
  ReleaseApi api, {
  required String tag,
  required String commit,
  required Map<String, List<int>> assets,
  required String notes,
  void Function(String) log = print,
}) async {
  final staging = _stagingName(tag);
  Future<void> requireTag() async {
    final tagged = await api.tagCommit(tag);
    if (tagged != commit) {
      throw ReleaseException(
        'Tag $tag now points at $tagged, not the built commit $commit.',
      );
    }
  }

  await requireTag();
  for (var attempt = 0; ; attempt++) {
    final releases = [
      for (final release in await api.list())
        if (release.tag == tag) release,
    ];
    if (releases.any((release) => !release.draft)) {
      throw ReleaseException(
        'A published release already exists for $tag; published releases '
        'are never modified. Use a new version.',
      );
    }
    final reviewable = releases
        .where((release) => release.name == tag)
        .toList();
    if (reviewable.isNotEmpty) {
      if (reviewable.length == 1 && _hasExactly(reviewable.single, assets)) {
        final existing = reviewable.single;
        if (!existing.prerelease) {
          throw ReleaseException('Draft ${existing.id} is not a prerelease.');
        }
        final current = await api.get(existing.id);
        if (current == null ||
            !current.draft ||
            !current.prerelease ||
            current.tag != tag ||
            current.name != tag ||
            !_hasExactly(current, assets)) {
          throw ReleaseException(
            'Draft ${existing.id} changed while verifying it.',
          );
        }
        await requireTag();
        log('Draft ${current.id} already holds these exact assets.');
        return current;
      }
      throw ReleaseException(
        'A reviewable draft for $tag already exists with different assets. '
        'Delete it to restage; it is never replaced automatically.',
      );
    }
    final unknown = releases.where((release) => release.name != staging);
    if (unknown.isNotEmpty) {
      throw ReleaseException(
        'Unrecognized draft ${unknown.first.id} ("${unknown.first.name}") '
        'for $tag; delete or rename it before staging.',
      );
    }
    if (releases.isEmpty) break;
    if (attempt >= 3) {
      throw ReleaseException('Incomplete drafts for $tag keep reappearing.');
    }
    for (final release in releases) {
      final current = await api.get(release.id);
      if (current == null) continue;
      if (!current.draft ||
          !current.prerelease ||
          current.tag != tag ||
          current.name != staging) {
        throw ReleaseException(
          'Release ${release.id} changed while staging; inspect it first.',
        );
      }
      log('Deleting incomplete draft ${release.id} from an earlier attempt.');
      await api.delete(release.id);
    }
  }

  final draft = await api.createDraft(
    tag,
    staging,
    'Incomplete: assets are still being uploaded or verified. Do not '
    'publish this draft.',
  );
  if (!draft.draft ||
      !draft.prerelease ||
      draft.tag != tag ||
      draft.name != staging) {
    throw ReleaseException(
      'New draft ${draft.id} is not an incomplete prerelease.',
    );
  }
  log('Created incomplete draft ${draft.id}.');
  for (final name in assets.keys.toList()..sort()) {
    await api.upload(draft.id, name, assets[name]!);
    log('Uploaded $name.');
  }
  final uploaded = await api.get(draft.id);
  if (uploaded == null ||
      !uploaded.draft ||
      !uploaded.prerelease ||
      uploaded.tag != tag ||
      uploaded.name != staging ||
      !_hasExactly(uploaded, assets)) {
    throw ReleaseException(
      'Draft ${draft.id} does not hold exactly the local assets after upload; '
      'it remains marked incomplete.',
    );
  }
  await requireTag();
  await api.rename(draft.id, tag, tag, notes);

  Future<void> quarantine() async {
    final current = await api.get(draft.id);
    if (current != null &&
        current.draft &&
        current.tag == tag &&
        current.name == tag) {
      await api.rename(draft.id, tag, staging, null);
      log('Marked draft ${draft.id} incomplete after failed finalization.');
    } else {
      log('Could not mark draft ${draft.id} incomplete; inspect it manually.');
    }
  }

  final staged = await api.get(draft.id);
  if (staged == null ||
      !staged.draft ||
      !staged.prerelease ||
      staged.tag != tag ||
      staged.name != tag ||
      !_hasExactly(staged, assets)) {
    await quarantine();
    throw ReleaseException(
      'Draft ${draft.id} changed while finalizing; do not publish it.',
    );
  }
  try {
    await requireTag();
  } on ReleaseException catch (error) {
    await quarantine();
    throw ReleaseException(
      '${error.message} Do not publish draft ${draft.id}.',
    );
  }
  return staged;
}

/// [ReleaseApi] over the GitHub REST API with the workflow's token.
class GitHubReleaseApi implements ReleaseApi {
  GitHubReleaseApi(this.repository, this.token);

  factory GitHubReleaseApi.fromEnvironment() {
    final token = Platform.environment['GITHUB_TOKEN'];
    final repository = Platform.environment['GITHUB_REPOSITORY'];
    if (token == null || token.isEmpty || repository != _releaseRepository) {
      throw const ReleaseException(
        'GITHUB_TOKEN and GITHUB_REPOSITORY=$_releaseRepository are required.',
      );
    }
    return GitHubReleaseApi(repository!, token);
  }

  final String repository;
  final String token;
  final HttpClient _client = HttpClient();

  Future<(int, Object?)> _request(
    String method,
    Uri uri, {
    Object? json,
    List<int>? bytes,
  }) async {
    final request = await this._client.openUrl(method, uri);
    request.headers
      ..set('Authorization', 'Bearer ${this.token}')
      ..set('Accept', 'application/vnd.github+json')
      ..set('X-GitHub-Api-Version', '2022-11-28')
      ..set('User-Agent', 'tuna-release');
    if (json != null) {
      request.headers.contentType = ContentType.json;
      request.add(utf8.encode(jsonEncode(json)));
    } else if (bytes != null) {
      request.headers.contentType = ContentType.binary;
      request.contentLength = bytes.length;
      request.add(bytes);
    }
    final response = await request.close();
    final body = await response.transform(utf8.decoder).join();
    return (response.statusCode, body.isEmpty ? null : jsonDecode(body));
  }

  Uri _api(String path, [Map<String, String>? query]) =>
      Uri.https('api.github.com', '/repos/${this.repository}$path', query);

  Never _fail(String action, int status, Object? body) =>
      throw ReleaseException('GitHub $action failed (HTTP $status): $body');

  @override
  Future<List<GitHubRelease>> list() async {
    final releases = <GitHubRelease>[];
    for (var page = 1; ; page++) {
      final (status, body) = await this._request(
        'GET',
        this._api('/releases', {'per_page': '100', 'page': '$page'}),
      );
      if (status != 200) this._fail('list releases', status, body);
      final items = (body as List).cast<Map<String, dynamic>>();
      releases.addAll(items.map(GitHubRelease.fromJson));
      if (items.length < 100) return releases;
    }
  }

  @override
  Future<GitHubRelease?> get(int id) async {
    final (status, body) = await this._request(
      'GET',
      this._api('/releases/$id'),
    );
    if (status == 404) return null;
    if (status != 200) this._fail('get release $id', status, body);
    return GitHubRelease.fromJson(body as Map<String, dynamic>);
  }

  @override
  Future<String> tagCommit(String tag) async {
    var (status, body) = await this._request(
      'GET',
      this._api('/git/ref/tags/${Uri.encodeComponent(tag)}'),
    );
    if (status != 200) this._fail('read tag $tag', status, body);
    var object =
        (body as Map<String, dynamic>)['object'] as Map<String, dynamic>;
    while (object['type'] == 'tag') {
      (status, body) = await this._request(
        'GET',
        this._api('/git/tags/${object['sha']}'),
      );
      if (status != 200) this._fail('read tag object', status, body);
      object = (body as Map<String, dynamic>)['object'] as Map<String, dynamic>;
    }
    if (object['type'] != 'commit') {
      throw ReleaseException('Tag $tag does not point at a commit.');
    }
    return object['sha'] as String;
  }

  @override
  Future<GitHubRelease> createDraft(
    String tag,
    String name,
    String body,
  ) async {
    final (status, response) = await this._request(
      'POST',
      this._api('/releases'),
      json: {
        'tag_name': tag,
        'name': name,
        'body': body,
        'draft': true,
        'prerelease': true,
      },
    );
    if (status != 201) this._fail('create draft', status, response);
    return GitHubRelease.fromJson(response as Map<String, dynamic>);
  }

  @override
  Future<void> upload(int id, String name, List<int> bytes) async {
    final (status, body) = await this._request(
      'POST',
      Uri.https(
        'uploads.github.com',
        '/repos/${this.repository}/releases/$id/assets',
        {'name': name},
      ),
      bytes: bytes,
    );
    if (status != 201) this._fail('upload $name', status, body);
  }

  @override
  Future<void> rename(int id, String tag, String name, String? body) async {
    final (status, response) = await this._request(
      'PATCH',
      this._api('/releases/$id'),
      json: {'tag_name': tag, 'name': name, if (body != null) 'body': body},
    );
    if (status != 200) this._fail('update draft $id', status, response);
  }

  @override
  Future<void> delete(int id) async {
    final (status, body) = await this._request(
      'DELETE',
      this._api('/releases/$id'),
    );
    if (status != 204 && status != 404) {
      this._fail('delete draft $id', status, body);
    }
  }
}
