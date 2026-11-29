part of 'dev.dart';

const _monitorArtifact = 'tuna-monitor-macos/${TunaMonitorApp.bundleName}';
const _windowsMonitorArtifact = 'monitor-windows';

/// The installed Windows monitor directory under [localAppData].
String _windowsMonitorPath(String localAppData) => '$localAppData/Tuna/Monitor';

bool _checkInstallTargets(DevContext context) {
  final handled = switch (context.os) {
    'macos' => const {'tuna', 'tuna-monitor-macos'},
    'windows' => const {'tuna', 'monitor-windows'},
    _ => const <String>{},
  };
  final supported = {
    for (final app in apps)
      if (app.support == Support.implemented &&
          app.hosts.contains(context.os) &&
          app.installable)
        app.name,
  };
  final unhandled = supported.difference(handled);
  final missing = handled.difference(supported);
  if (unhandled.isEmpty && missing.isEmpty) return true;
  context.err.writeln(
    'Install target configuration does not match supported apps on '
    '${context.os}; unhandled: ${unhandled.join(', ')}; '
    'unavailable: ${missing.join(', ')}.',
  );
  return false;
}

/// Checksums of the runner and, when [includeMonitor], the monitor artifact.
/// Windows releases exclude the monitor; macOS releases always include it.
Future<String> _checksums(
  DevContext context,
  String buildRoot, {
  String? tuna,
  String? monitor,
  bool includeMonitor = true,
}) async {
  final windows = context.os == 'windows';
  final executable = windows ? 'tuna.exe' : 'tuna';
  final paths = {'tuna/$executable': tuna ?? '$buildRoot/tuna/$executable'};
  final artifact = windows ? _windowsMonitorArtifact : _monitorArtifact;
  final bundle = monitor ?? '$buildRoot/$artifact';
  await for (final entry
      in includeMonitor
          ? Directory(bundle).list(recursive: true, followLinks: false)
          : const Stream<FileSystemEntity>.empty()) {
    if (entry is Link) {
      throw FileSystemException('Symlink in app artifact: ${entry.path}');
    }
    if (entry is File) {
      if ((await entry.stat()).type != FileSystemEntityType.file) {
        throw FileSystemException('Non-regular app artifact: ${entry.path}');
      }
      final relative = entry.path
          .substring(bundle.length + 1)
          .replaceAll(r'\', '/');
      paths['$artifact/$relative'] = entry.path;
    }
  }
  final names = paths.keys.toList()..sort();
  final checksums = StringBuffer();
  for (final name in names) {
    final result = windows
        ? await context.shell.capture('certutil.exe', [
            '-hashfile',
            paths[name]!,
            'SHA256',
          ])
        : await context.shell.capture('/usr/bin/shasum', [
            '-a',
            '256',
            paths[name]!,
          ]);
    String? hash;
    if (windows) {
      for (final line in (result.stdout as String).split('\n')) {
        final candidate = line.replaceAll(RegExp(r'\s+'), '').toLowerCase();
        if (RegExp(r'^[0-9a-f]{64}$').hasMatch(candidate)) {
          hash = candidate;
          break;
        }
      }
    } else {
      hash = RegExp(r'^[0-9a-f]{64}')
          .firstMatch(result.stdout as String)
          ?.group(0);
    }
    if (result.exitCode != 0 || hash == null) {
      throw FileSystemException('Artifact hashing failed: ${result.stderr}');
    }
    checksums.writeln('$hash  $name');
  }
  return checksums.toString();
}

Future<void> _validateArtifacts(
  DevContext context,
  String buildRoot, {
  String? tuna,
  String? monitor,
  bool includeMonitor = true,
}) async {
  if (context.os == 'windows') {
    await _validateWindowsExecutable(tuna ?? '$buildRoot/tuna/tuna.exe');
    if (!includeMonitor) return;
    final directory = monitor ?? '$buildRoot/$_windowsMonitorArtifact';
    if (await FileSystemEntity.type(directory, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw FileSystemException('Missing regular app directory: $directory');
    }
    await _validateWindowsExecutable(
      '$directory/${WindowsMonitorApp.executable}',
    );
    return;
  }
  final bundle = monitor ?? '$buildRoot/$_monitorArtifact';
  if (await FileSystemEntity.type(bundle, followLinks: false) !=
      FileSystemEntityType.directory) {
    throw FileSystemException('Missing regular app bundle: $bundle');
  }
  for (final binary in [
    tuna ?? '$buildRoot/tuna/tuna',
    '$bundle/Contents/MacOS/TunaMonitor',
  ]) {
    if (await FileSystemEntity.type(binary, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FileSystemException('Missing regular executable: $binary');
    }
    if (await context.shell.fileMode(binary) & 0x49 != 0x49) {
      throw FileSystemException('Executable permissions required: $binary');
    }
    final result = await context.shell.capture('/usr/bin/file', ['-b', binary]);
    if (result.exitCode != 0 ||
        !(result.stdout as String).contains('Mach-O') ||
        !(result.stdout as String).contains('arm64')) {
      throw FileSystemException(
        'Expected an Apple Silicon Mach-O executable: $binary (${result.stdout}; ${result.stderr})',
      );
    }
  }
  for (final command in [
    ['/usr/bin/plutil', '-lint', '$bundle/Contents/Info.plist'],
    ['/usr/bin/codesign', '--verify', '--deep', '--strict', bundle],
  ]) {
    final code = await context.shell.run(command.first, command.sublist(1));
    if (code != 0) {
      throw FileSystemException(
        'Artifact validation failed (exit $code): ${command.join(' ')}',
      );
    }
  }
}

Future<void> _validateWindowsExecutable(String path) async {
  if (await FileSystemEntity.type(path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw FileSystemException('Missing regular executable: $path');
  }
  final file = await File(path).open();
  var valid = false;
  try {
    final length = await file.length();
    if (length >= 64) {
      final dos = await file.read(64);
      final offset =
          dos[0x3c] | (dos[0x3d] << 8) | (dos[0x3e] << 16) | (dos[0x3f] << 24);
      if (dos[0] == 0x4d &&
          dos[1] == 0x5a &&
          offset >= 64 &&
          offset <= length - 26) {
        await file.setPosition(offset);
        final pe = await file.read(26);
        final flags = pe[22] | (pe[23] << 8);
        valid =
            pe[0] == 0x50 &&
            pe[1] == 0x45 &&
            pe[2] == 0 &&
            pe[3] == 0 &&
            pe[4] == 0x64 &&
            pe[5] == 0x86 &&
            flags & 0x0002 != 0 &&
            flags & 0x2000 == 0 &&
            pe[24] == 0x0b &&
            pe[25] == 0x02;
      }
    }
  } finally {
    await file.close();
  }
  if (!valid) {
    throw FileSystemException('Expected a Windows x64 PE executable: $path');
  }
}

Future<void> _requireStopped(
  DevContext context, [
  String advice =
      'Drain all queued/running jobs, then separately stop the broker agent '
      'and quit the monitor; keep both stopped until installation finishes. '
      'No process or service was changed.',
]) async {
  if (context.os == 'windows') {
    final running = await context.windowsServices.processes();
    if (running.isNotEmpty) {
      throw FileSystemException(
        'tuna.exe is running (PIDs ${running.map((p) => p.pid).join(', ')}) '
        'after the supervised broker stopped. Drain jobs and stop it before '
        'retrying.',
      );
    }
    await _requireWindowsMonitorStopped(context);
    return;
  }
  for (final name in ['tuna', 'TunaMonitor']) {
    final result = await context.shell.capture('/usr/bin/pgrep', ['-x', name]);
    if (result.exitCode == 0) {
      throw FileSystemException('$name is running. $advice');
    }
    if (result.exitCode != 1) {
      throw FileSystemException(
        'Cannot determine whether $name is running: ${result.stderr}',
      );
    }
  }
}

Future<void> _requireWindowsMonitorStopped(DevContext context) async {
  final running = await context.windowsServices.monitorProcesses();
  if (running.isNotEmpty) {
    throw FileSystemException(
      'TunaMonitor.exe is running (PIDs ${running.map((p) => p.pid).join(', ')}). '
      'Exit the monitor from its notification-area menu before retrying.',
    );
  }
}

/// Rejects a single-application install/uninstall target.
int _rejectSingleTarget(DevContext context, String target, String command) {
  final matches = apps.where((app) => app.name == target);
  if (matches.isEmpty) {
    context.err.writeln('Unknown application: $target.');
    return usageExitCode;
  }
  final app = matches.single;
  if (app.support == Support.future || !app.hosts.contains(context.os)) {
    context.err.writeln(
      '${app.name} is ${app.support == Support.future ? 'not implemented' : 'unsupported on ${context.os}'}.',
    );
    return unavailableExitCode;
  }
  context.err.writeln(
    app.library
        ? '$target is a non-installable library.'
        : !app.installable
        ? '$target has no install support yet; run it from ${context.buildRoot}/$target.'
        : 'Use $command all to keep matching Tuna and monitor artifacts together.',
  );
  return unavailableExitCode;
}

/// Installs the validated app set. Windows release archives pass
/// [includeMonitor] false: they install only the runner and its logon task
/// and leave any existing Windows monitor unchanged.
Future<int> _install(
  DevContext context,
  String target, {
  bool includeMonitor = true,
}) async {
  if (target != 'all') {
    return _rejectSingleTarget(context, target, 'install');
  }
  if (context.os != 'macos' && context.os != 'windows') {
    context.err.writeln('No supported applications on ${context.os}.');
    return unavailableExitCode;
  }
  if (!_checkInstallTargets(context)) return unavailableExitCode;
  final windows = context.os == 'windows';
  if (!includeMonitor && !windows) {
    context.err.writeln('The macOS installation always includes the monitor.');
    return unavailableExitCode;
  }
  final receipt = File('${context.buildRoot}/validated-apps.json');
  if (!await receipt.exists()) {
    context.err.writeln(
      'No validated app set. Run the brokered check all command first.',
    );
    return unavailableExitCode;
  }
  final location = windows ? context.localAppData : context.home;
  if (location == null || location.isEmpty || !Directory(location).isAbsolute) {
    context.err.writeln(
      'Installation requires an absolute account '
      '${windows ? 'LOCALAPPDATA' : 'HOME'}.',
    );
    return unavailableExitCode;
  }
  final bin = Directory(
    windows ? '$location/Tuna/bin' : '$location/.local/bin',
  );

  final replacements = <_Replacement>[];
  RandomAccessFile? lock;
  _WindowsSupervision? supervision;
  var safeToClean = true;
  var result = 1;
  try {
    final manifest = jsonDecode(await receipt.readAsString());
    if (manifest is! Map<String, dynamic> ||
        manifest['os'] != context.os ||
        manifest['checksums'] is! String) {
      throw const FormatException('Invalid or incompatible validation receipt');
    }
    final expected = manifest['checksums'] as String;
    await _validateArtifacts(
      context,
      context.buildRoot,
      includeMonitor: includeMonitor,
    );
    if (await _checksums(
          context,
          context.buildRoot,
          includeMonitor: includeMonitor,
        ) !=
        expected) {
      throw const FormatException('Artifacts changed after check all');
    }
    if (!windows) await _requireStopped(context);
    await bin.create(recursive: true);
    lock = await File('${bin.path}/.tuna-install.lock')
        .open(mode: FileMode.append);
    await lock.lock(FileLock.exclusive);
    if (windows) {
      // Refuses runners, manual brokers and foreign tasks before any change.
      supervision = await _WindowsSupervision.inspect(
        context,
        '${bin.path}/tuna.exe',
        '$location/Tuna/service.log',
      );
      await _requireWindowsMonitorStopped(context);
    }
    final items = windows
        ? [
            ('tuna/tuna.exe', '${bin.path}/tuna.exe', false),
            if (includeMonitor)
              (_windowsMonitorArtifact, _windowsMonitorPath(location), true),
          ]
        : [
            ('tuna/tuna', '${bin.path}/tuna', false),
            (
              _monitorArtifact,
              '$location/Applications/${TunaMonitorApp.bundleName}',
              true,
            ),
          ];
    for (final item in items) {
      final replacement = _Replacement(item.$2, item.$3);
      replacements.add(replacement);
      await replacement.stage('${context.buildRoot}/${item.$1}');
    }
    // Verify the copies, not just the source, before touching either installed app.
    final staged = includeMonitor ? replacements[1].staged : null;
    await _validateArtifacts(
      context,
      context.buildRoot,
      tuna: replacements[0].staged,
      monitor: staged,
      includeMonitor: includeMonitor,
    );
    if (await _checksums(
          context,
          context.buildRoot,
          tuna: replacements[0].staged,
          monitor: staged,
          includeMonitor: includeMonitor,
        ) !=
        expected) {
      throw const FormatException('Staged artifacts do not match check all');
    }
    await supervision?.stop();
    await _requireStopped(context);
    safeToClean = false;
    try {
      for (final replacement in replacements) {
        await replacement.swap();
      }
    } on FileSystemException {
      var restored = true;
      for (final replacement in replacements.reversed) {
        try {
          await replacement.restore();
        } on FileSystemException catch (error) {
          restored = false;
          context.err.writeln(
            'Cannot restore ${replacement.target}: ${error.message}',
          );
        }
      }
      safeToClean = restored;
      rethrow;
    }
    safeToClean = true;
    if (supervision != null) {
      context.out.writeln('Installed ${_windowsPath(bin.path)}\\tuna.exe.');
      final monitorPath = _windowsPath(_windowsMonitorPath(location));
      context.out.writeln(
        includeMonitor
            ? 'Installed $monitorPath\\${WindowsMonitorApp.executable}.'
            : 'Tuna Monitor is not part of this installation; any existing '
                  '$monitorPath was left unchanged.',
      );
      if (await context.windowsServices.userPath(
        _windowsPath(bin.path),
        present: true,
      )) {
        context.out.writeln(
          'Added ${_windowsPath(bin.path)} to the user PATH; open a new '
          'terminal to use tuna.',
        );
      }
      await supervision.activate();
    } else {
      context.out.writeln(
        'Installed Tuna and Tuna Monitor. No services, processes, data or login '
        'settings changed. Separately restart the broker using ${bin.path}/tuna, '
        'verify readiness on the configured port, then open '
        '$location/Applications/${TunaMonitorApp.bundleName}. '
        'Existing agents pointing elsewhere require explicit reconfiguration.',
      );
    }
    final libraries = [
      for (final app in apps)
        if (app.support == Support.implemented && app.library) app.name,
    ];
    final uninstallable = [
      for (final app in apps)
        if (app.support == Support.implemented &&
            !app.library &&
            !app.installable &&
            app.hosts.contains(context.os))
          app.name,
    ];
    context.out.writeln(
      'Skipping ${libraries.join(', ')}: non-installable libraries; '
      '${uninstallable.isEmpty ? '' : '${uninstallable.join(', ')}: install not implemented yet; '}'
      'monitor-linux: not implemented.',
    );
    result = 0;
  } on FileSystemException catch (error) {
    context.err.writeln('Installation failed: ${error.message}');
  } on FormatException catch (error) {
    context.err.writeln('${error.message}. Rerun brokered check all.');
  } on ProcessException catch (error) {
    context.err.writeln('Installation prerequisite failed: ${error.message}');
  } finally {
    // Only an unchanged or fully restored previous executable is restarted.
    if (safeToClean) await supervision?.restoreRunning();
    if (safeToClean) {
      for (final replacement in replacements) {
        try {
          await replacement.clean();
        } on FileSystemException catch (error) {
          result = 1;
          context.err.writeln(
            'Cannot clean installation staging at ${replacement.staging?.path}: '
            '${error.message}. Inspect before retrying.',
          );
        }
      }
    } else {
      for (final replacement in replacements) {
        context.err.writeln(
          'Replacement/rollback interrupted; keep both apps stopped. '
          'Recovery artifacts retained at ${replacement.staging?.path}; '
          'destination ${replacement.target}. Inspect before retrying.',
        );
      }
    }
    try {
      await lock?.close();
    } on FileSystemException catch (error) {
      result = 1;
      context.err.writeln('Cannot close installer lock: ${error.message}');
    }
  }
  return result;
}

Future<void> _copyDirectory(String source, String target) async {
  await Directory(target).create();
  await for (final entry in Directory(source).list(followLinks: false)) {
    final destination = '$target/${_baseName(entry.path)}';
    if (entry is File) {
      await entry.copy(destination);
    } else if (entry is Directory) {
      await _copyDirectory(entry.path, destination);
    } else {
      throw FileSystemException('Unsupported app artifact: ${entry.path}');
    }
  }
}

String _baseName(String path) =>
    path.split(Platform.isWindows ? RegExp(r'[/\\]') : RegExp(r'/')).last;

class _Replacement {
  _Replacement(this.target, this.directory);

  final String target;
  final bool directory;
  Directory? staging;
  bool saved = false;
  bool installed = false;

  String get staged => '${this.staging!.path}/${_baseName(this.target)}';
  String get backup => '${this.staging!.path}/previous';

  Future<void> stage(String source) async {
    final type = await FileSystemEntity.type(this.target, followLinks: false);
    if (type != FileSystemEntityType.notFound &&
        type !=
            (this.directory
                ? FileSystemEntityType.directory
                : FileSystemEntityType.file)) {
      throw FileSystemException(
        'Refusing non-regular destination ${this.target}. Legacy runner '
        'symlinks require a separately authorized migration; their targets '
        'and service configuration are not changed by install all.',
      );
    }
    final parent = Directory(File(this.target).parent.path);
    await parent.create(recursive: true);
    await for (final entry in parent.list(followLinks: false)) {
      if (_baseName(entry.path).startsWith('.tuna-install-')) {
        throw FileSystemException(
          'Recovery artifacts found at ${entry.path}; keep apps stopped and '
          'inspect/restore the previous pair before retrying.',
        );
      }
    }
    this.staging = await parent.createTemp('.tuna-install-');
    if (this.directory) {
      await _copyDirectory(source, this.staged);
    } else {
      await File(source).copy(this.staged);
    }
  }

  Future<void> _rename(String source, String target) async {
    if (this.directory) {
      await Directory(source).rename(target);
    } else {
      await File(source).rename(target);
    }
  }

  Future<void> swap() async {
    if (await FileSystemEntity.type(this.target, followLinks: false) !=
        FileSystemEntityType.notFound) {
      await this._rename(this.target, this.backup);
      this.saved = true;
    }
    await this._rename(this.staged, this.target);
    this.installed = true;
  }

  Future<void> restore() async {
    if (this.installed) {
      await this._rename(this.target, this.staged);
      this.installed = false;
    }
    if (this.saved) {
      await this._rename(this.backup, this.target);
      this.saved = false;
    }
  }

  Future<void> clean() async {
    final staging = this.staging;
    if (staging != null) await staging.delete(recursive: true);
  }
}
