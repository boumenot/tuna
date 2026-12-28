part of 'dev.dart';

const _monitorArtifact = 'tuna-monitor-macos/${TunaMonitorApp.bundleName}';
const _windowsMonitorArtifact = 'monitor-windows';

/// The installed Windows monitor directory under [localAppData].
String _windowsMonitorPath(String localAppData) => '$localAppData/Tuna/Monitor';

/// The broker log under the account data directory the broker requires.
const _linuxServiceLog = '.local/state/tuna/service.log';

/// Whether [path] is absolute for the target OS; systemd units need POSIX
/// paths even when tests exercise the Linux path on another host.
bool _absolute(DevContext context, String path) =>
    context.os == 'linux' ? path.startsWith('/') : Directory(path).isAbsolute;

bool _checkInstallTargets(DevContext context) {
  final handled = switch (context.os) {
    'macos' => const {'tuna', 'tuna-monitor-macos'},
    'windows' => const {'tuna', 'monitor-windows'},
    'linux' => const {'tuna'},
    _ => const <String>{},
  };
  final supported = {
    for (final app in apps)
      if (app.support == Support.implemented &&
          _hosted(context, app) &&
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

Future<String> _checksums(
  DevContext context,
  String buildRoot, {
  String? tuna,
  String? monitor,
}) async {
  final windows = context.os == 'windows';
  final linux = context.os == 'linux';
  final executable = windows ? 'tuna.exe' : 'tuna';
  final paths = {'tuna/$executable': tuna ?? '$buildRoot/tuna/$executable'};
  // The Linux monitor is deferred; Linux installs only the runner/broker.
  final artifact = windows ? _windowsMonitorArtifact : _monitorArtifact;
  final bundle = monitor ?? '$buildRoot/$artifact';
  await for (final entry
      in linux
          ? const Stream<FileSystemEntity>.empty()
          : Directory(bundle).list(recursive: true, followLinks: false)) {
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
        : linux
        ? await context.shell.capture('/usr/bin/sha256sum', [
            '--',
            paths[name]!,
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
}) async {
  if (context.os == 'windows') {
    await _validateWindowsExecutable(tuna ?? '$buildRoot/tuna/tuna.exe');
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
  if (context.os == 'linux') {
    final binary = tuna ?? '$buildRoot/tuna/tuna';
    await _validateLinuxExecutable(binary);
    if (await context.shell.fileMode(binary) & 0x40 == 0) {
      throw FileSystemException('Executable permissions required: $binary');
    }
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

/// Requires a regular little-endian ELF64 x86-64 executable (`ET_EXEC`, or
/// `ET_DYN` for a position-independent build).
Future<void> _validateLinuxExecutable(String path) async {
  if (await FileSystemEntity.type(path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw FileSystemException('Missing regular executable: $path');
  }
  final file = await File(path).open();
  var valid = false;
  try {
    if (await file.length() >= 64) {
      final header = await file.read(20);
      final type = header[16] | (header[17] << 8);
      final machine = header[18] | (header[19] << 8);
      valid =
          header[0] == 0x7f &&
          header[1] == 0x45 &&
          header[2] == 0x4c &&
          header[3] == 0x46 &&
          header[4] == 2 &&
          header[5] == 1 &&
          (type == 2 || type == 3) &&
          machine == 0x3e;
    }
  } finally {
    await file.close();
  }
  if (!valid) {
    throw FileSystemException('Expected a Linux x86-64 ELF executable: $path');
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
      'Drain all queued/running jobs (or run tuna maintenance begin --wait '
      'to upgrade while they wait if the protocol ranges are compatible), '
      'then separately stop the broker agent and quit the monitor; keep both '
      'stopped until installation finishes. No process or service was changed.',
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
  if (context.os == 'linux') {
    final running = await context.linuxServices.processes();
    if (running.isNotEmpty) {
      throw FileSystemException(
        'tuna is running (PIDs ${running.map((p) => p.pid).join(', ')}) '
        'outside or after the supervised broker. Drain jobs and stop it '
        'before retrying.',
      );
    }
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

/// Requires no broker or monitor to run while tolerating runners (and control
/// commands) waiting for a quiescent maintenance broker to be replaced.
Future<void> _requireBrokerStopped(DevContext context) async {
  if (context.os == 'windows') {
    final running = (await context.windowsServices.processes())
        .where(_windowsBrokerProcess)
        .toList();
    if (running.isNotEmpty) {
      throw FileSystemException(
        'A tuna.exe broker is running (PIDs '
        '${running.map((p) => p.pid).join(', ')}) after the supervised broker '
        'stopped. Stop it before retrying.',
      );
    }
    await _requireWindowsMonitorStopped(context);
    return;
  }
  if (context.os == 'linux') {
    final running = (await context.linuxServices.processes())
        .where(_linuxBrokerProcess)
        .toList();
    if (running.isNotEmpty) {
      throw FileSystemException(
        'A tuna broker is running (PIDs '
        '${running.map((p) => p.pid).join(', ')}) outside or after the '
        'supervised broker. Stop it before retrying.',
      );
    }
    return;
  }
  final broker = await _brokerProcessRunning(context);
  if (broker) {
    throw const FileSystemException(
      'A tuna broker is running after the LaunchAgent stopped. Stop it '
      'before retrying.',
    );
  }
  await _requireMacMonitorStopped(context);
}

/// Whether a macOS `tuna service` or `tuna supervise` process is running.
Future<bool> _brokerProcessRunning(DevContext context) async {
  final broker = await context.shell.capture('/usr/bin/pgrep', [
    '-f',
    r'(^|/)tuna (service|supervise)( |$)',
  ]);
  if (broker.exitCode == 0) return true;
  if (broker.exitCode != 1) {
    throw FileSystemException(
      'Cannot determine whether a tuna broker is running: ${broker.stderr}',
    );
  }
  return false;
}

Future<void> _requireMacMonitorStopped(DevContext context) async {
  final result = await context.shell.capture('/usr/bin/pgrep', [
    '-x',
    'TunaMonitor',
  ]);
  if (result.exitCode == 0) {
    throw const FileSystemException(
      'TunaMonitor is running. Quit the monitor and keep it closed until '
      'installation finishes. No process or service was changed.',
    );
  }
  if (result.exitCode != 1) {
    throw FileSystemException(
      'Cannot determine whether TunaMonitor is running: ${result.stderr}',
    );
  }
}

/// The port of the supervised broker that a live swap replaces.
const _brokerPort = 49783;

/// Interval between broker status polls during a macOS live swap.
const _brokerPollInterval = Duration(milliseconds: 250);
const _brokerPolls = 120;

/// Polls (60 s) for a booted-out broker to exit and launchd to unload its job.
const _brokerExitPolls = 240;

Future<ProcessResult?> _brokerStatus(
  DevContext context,
  String executable,
) async {
  if (await FileSystemEntity.type(executable, followLinks: false) !=
      FileSystemEntityType.file) {
    return null;
  }
  try {
    return await context.shell.capture(executable, [
      'status',
      '--json',
      '--port',
      '$_brokerPort',
    ]);
  } on ProcessException {
    return null;
  }
}

/// Whether the installed broker is in maintenance with every reservation
/// released, so it can be replaced while runners wait. Quiescence comes from
/// the broker's own status, never from process names.
Future<bool> _quiescentMaintenance(
  DevContext context,
  String executable,
) async {
  final result = await _brokerStatus(context, executable);
  if (result == null || result.exitCode != 0) return false;
  try {
    final status = jsonDecode(result.stdout as String);
    return status is Map &&
        status['queueMode'] == 'QUEUE_MODE_MAINTENANCE' &&
        status['maintenanceQuiescent'] == true;
  } on FormatException {
    return false;
  }
}

/// The storage schema an executable migrates to, or null when it cannot say
/// (including executables predating `tuna version`).
Future<int?> _schemaVersion(DevContext context, String executable) async {
  try {
    final result = await context.shell.capture(executable, [
      'version',
      '--json',
    ]);
    if (result.exitCode != 0) return null;
    final version = jsonDecode(result.stdout as String);
    final schema = version is Map ? version['schema_version'] : null;
    return schema is int ? schema : null;
  } on ProcessException {
    return null;
  } on FormatException {
    return null;
  }
}

/// The wire protocols an executable serves, or null if unavailable or invalid.
Future<(int, int)?> _protocolRange(
  DevContext context,
  String executable,
) async {
  try {
    final result = await context.shell.capture(executable, [
      'version',
      '--json',
    ]);
    if (result.exitCode != 0) return null;
    final version = jsonDecode(result.stdout as String);
    if (version is! Map) return null;
    final low = version['min_protocol_version'];
    final high = version['protocol_version'];
    if (low is! int ||
        high is! int ||
        low < 1 ||
        high < low ||
        high > 0xffffffff) {
      return null;
    }
    return (low, high);
  } on ProcessException {
    return null;
  } on FormatException {
    return null;
  }
}

/// The loaded broker LaunchAgent that a macOS live swap boots out and back in.
class _MacAgent {
  _MacAgent._(this.context, this.domain, this.plist);

  final DevContext context;
  final String domain;
  final String plist;
  bool stopped = false;

  String get service => '${this.domain}/$_agentLabel';

  static Future<_MacAgent> inspect(DevContext context, String home) async {
    final uid = await context.shell.capture('/usr/bin/id', ['-u']);
    final id = (uid.stdout as String).trim();
    if (uid.exitCode != 0 || !RegExp(r'^[0-9]+$').hasMatch(id)) {
      throw FileSystemException('Cannot determine the user ID: ${uid.stderr}');
    }
    final plist = '$home/Library/LaunchAgents/$_agentLabel.plist';
    final loaded = await context.shell.capture('/bin/launchctl', [
      'print',
      'gui/$id/$_agentLabel',
    ]);
    if (loaded.exitCode != 0 || !await File(plist).exists()) {
      throw FileSystemException(
        'Upgrading a broker in maintenance requires it to run under the '
        'loaded LaunchAgent $_agentLabel ($plist); stop the manual broker '
        'after jobs drain instead. No process or service was changed.',
      );
    }
    return _MacAgent._(context, 'gui/$id', plist);
  }

  /// Boots the agent out and waits until the broker has exited, not merely
  /// stopped answering: a broker closes its port before it finishes shutting
  /// down, and launchd keeps the job until the process exits.
  Future<void> stop(String executable) async {
    this.stopped = true;
    final result = await this.context.shell.capture('/bin/launchctl', [
      'bootout',
      this.service,
    ]);
    if (result.exitCode != 0) {
      throw FileSystemException(
        'launchctl bootout ${this.service} failed: ${result.stderr}',
      );
    }
    await this._awaitExit(executable);
  }

  /// Waits until the broker does not answer, no broker process remains and
  /// launchd no longer has the job, so the job can be bootstrapped again.
  Future<void> _awaitExit(String executable) async {
    var waiting = '';
    for (var poll = 0; poll < _brokerExitPolls; poll++) {
      final status = await _brokerStatus(this.context, executable);
      if (status != null && status.exitCode == 0) {
        waiting = 'still answers on port $_brokerPort';
      } else if (await _brokerProcessRunning(this.context)) {
        waiting = 'process is still running';
      } else if ((await this.context.shell.capture('/bin/launchctl', [
            'print',
            this.service,
          ])).exitCode ==
          0) {
        waiting = 'job is still loaded in launchd';
      } else {
        return;
      }
      await this.context.pause(_brokerPollInterval);
    }
    throw FileSystemException(
      'The previous broker $waiting '
      '${_brokerExitPolls * _brokerPollInterval.inMilliseconds ~/ 1000}s '
      'after booting out ${this.service}. Wait for it to exit, then run '
      'launchctl bootstrap ${this.domain} ${this.plist}',
    );
  }

  /// Bootstraps the agent once the previous broker has exited and waits for
  /// the broker to answer.
  Future<void> start(String executable) async {
    this.stopped = false;
    await this._awaitExit(executable);
    final result = await this.context.shell.capture('/bin/launchctl', [
      'bootstrap',
      this.domain,
      this.plist,
    ]);
    if (result.exitCode != 0) {
      throw FileSystemException(
        'launchctl bootstrap ${this.domain} ${this.plist} failed: '
        '${result.stderr}',
      );
    }
    for (var poll = 0; poll < _brokerPolls; poll++) {
      final status = await _brokerStatus(this.context, executable);
      if (status != null && status.exitCode == 0) {
        this.context.out.writeln(
          'Broker ready on 127.0.0.1:$_brokerPort under $_agentLabel.',
        );
        return;
      }
      await this.context.pause(_brokerPollInterval);
    }
    throw FileSystemException(
      'The broker did not answer on port $_brokerPort within '
      '${_brokerPolls * _brokerPollInterval.inMilliseconds ~/ 1000}s of '
      'bootstrapping $_agentLabel',
    );
  }

  /// Restarts the previous broker after a failed swap.
  Future<void> restoreRunning(String executable) async {
    if (!this.stopped) return;
    try {
      await this.start(executable);
      this.context.err.writeln('Restarted the previous broker LaunchAgent.');
    } on FileSystemException catch (error) {
      this.context.err.writeln(
        'Cannot restart $_agentLabel: ${error.message}. Bootstrap it after '
        'inspection.',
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
  if (app.support == Support.future || !_hosted(context, app)) {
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

Future<int> _install(DevContext context, String target) async {
  if (target != 'all') {
    return _rejectSingleTarget(context, target, 'install');
  }
  final linux = context.os == 'linux';
  if (context.os != 'macos' && context.os != 'windows' && !linux) {
    context.err.writeln('No supported applications on ${context.os}.');
    return unavailableExitCode;
  }
  if (!_checkInstallTargets(context)) return unavailableExitCode;
  final receipt = File('${context.buildRoot}/validated-apps.json');
  if (!await receipt.exists()) {
    context.err.writeln(
      'No validated app set. Run the brokered check all command first.',
    );
    return unavailableExitCode;
  }
  final windows = context.os == 'windows';
  final location = windows ? context.localAppData : context.home;
  if (location == null || location.isEmpty || !_absolute(context, location)) {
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
  LinuxSupervision? linuxSupervision;
  _MacAgent? macAgent;
  var live = false;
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
    await _validateArtifacts(context, context.buildRoot);
    if (await _checksums(context, context.buildRoot) != expected) {
      throw const FormatException('Artifacts changed after check all');
    }
    final installed = windows ? '${bin.path}/tuna.exe' : '${bin.path}/tuna';
    live = await _quiescentMaintenance(context, installed);
    if (!windows && !linux) {
      live
          ? await _requireMacMonitorStopped(context)
          : await _requireStopped(context);
    }
    await bin.create(recursive: true);
    lock = await File('${bin.path}/.tuna-install.lock')
        .open(mode: FileMode.append);
    await lock.lock(FileLock.exclusive);
    if (live) {
      final previous = await _protocolRange(context, installed);
      final executable = windows ? 'tuna.exe' : 'tuna';
      final replacement = await _protocolRange(
        context,
        '${context.buildRoot}/tuna/$executable',
      );
      if (previous == null ||
          replacement == null ||
          replacement.$1 > previous.$1 ||
          replacement.$2 < previous.$2) {
        throw const FileSystemException(
          'Cannot safely replace the maintenance broker: the previous '
          'protocol range is not fully supported by the replacement, or a '
          'range is unavailable. Fully drain queued and running jobs and '
          'stop the old runners, broker and monitor before retrying. '
          'No process or service was changed.',
        );
      }
      context.out.writeln(
        'The broker is in quiescent maintenance; replacing it while queued '
        'runners wait.',
      );
    }
    if (windows) {
      // Refuses runners, manual brokers and foreign tasks before any change.
      supervision = await _WindowsSupervision.inspect(
        context,
        '${bin.path}/tuna.exe',
        '$location/Tuna/service.log',
        live: live,
      );
      await _requireWindowsMonitorStopped(context);
    }
    if (linux) {
      // Refuses runners, manual brokers and foreign units before any change.
      linuxSupervision = await LinuxSupervision.inspect(
        services: context.linuxServices,
        out: context.out,
        err: context.err,
        home: location,
        executable: '${bin.path}/tuna',
        log: '$location/$_linuxServiceLog',
        live: live,
      );
    }
    if (live && !windows && !linux) {
      macAgent = await _MacAgent.inspect(context, location);
    }
    final items = windows
        ? [
            ('tuna/tuna.exe', '${bin.path}/tuna.exe', false),
            (_windowsMonitorArtifact, _windowsMonitorPath(location), true),
          ]
        : linux
        ? [('tuna/tuna', '${bin.path}/tuna', false)]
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
    final stagedMonitor = replacements.length > 1
        ? replacements[1].staged
        : null;
    await _validateArtifacts(
      context,
      context.buildRoot,
      tuna: replacements[0].staged,
      monitor: stagedMonitor,
    );
    if (await _checksums(
          context,
          context.buildRoot,
          tuna: replacements[0].staged,
          monitor: stagedMonitor,
        ) !=
        expected) {
      throw const FormatException('Staged artifacts do not match check all');
    }
    Future<void> requireStopped() =>
        live ? _requireBrokerStopped(context) : _requireStopped(context);
    if (live && !await _quiescentMaintenance(context, replacements[0].target)) {
      throw const FileSystemException(
        'The broker left quiescent maintenance during installation; nothing '
        'was changed. Retry after tuna maintenance begin --wait.',
      );
    }
    await supervision?.stop();
    await linuxSupervision?.stop();
    await macAgent?.stop(replacements[0].target);
    await requireStopped();
    safeToClean = false;
    var linuxActivationStarted = false;
    var replacementCompleted = false;
    try {
      for (final replacement in replacements) {
        await replacement.swap();
      }
      if (linuxSupervision != null) {
        linuxActivationStarted = true;
        await linuxSupervision.activate();
      }
      replacementCompleted = true;
    } finally {
      if (!replacementCompleted) {
        var restored = true;
        if (linuxActivationStarted) {
          try {
            await linuxSupervision!.stopActivation();
            await requireStopped();
            await linuxSupervision.restoreActivation();
          } on FileSystemException catch (error) {
            restored = false;
            context.err.writeln(
              'Cannot roll back Linux supervision: ${error.message}',
            );
          } on ProcessException catch (error) {
            restored = false;
            context.err.writeln(
              'Cannot roll back Linux supervision: ${error.message}',
            );
          }
        }
        if (restored && linuxActivationStarted && replacements[0].saved) {
          // The new broker may have migrated storage before failing; never
          // restart an executable that cannot open the migrated schema.
          final previous = await _schemaVersion(
            context,
            replacements[0].backup,
          );
          final current = await _schemaVersion(context, replacements[0].target);
          if (previous == null || current == null || previous != current) {
            restored = false;
            context.err.writeln(
              'The new broker may have migrated storage (schema '
              '${previous ?? 'unknown'} to ${current ?? 'unknown'}), so the '
              'previous executable was not restored or restarted. Fix the '
              'failure and rerun install, or restore the pre-migration '
              'backup described in docs/storage.md.',
            );
          }
        }
        if (restored) {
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
        }
        safeToClean = restored;
      }
    }
    safeToClean = true;
    if (supervision != null) {
      context.out.writeln('Installed ${_windowsPath(bin.path)}\\tuna.exe.');
      context.out.writeln(
        'Installed ${_windowsPath(_windowsMonitorPath(location))}'
        '\\${WindowsMonitorApp.executable}.',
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
      final shortcut = await context.windowsServices.startMenuShortcut(
        windowsMonitorShortcut,
        '${_windowsMonitorPath(location)}/${WindowsMonitorApp.executable}',
        windowsMonitorAppUserModelId,
      );
      context.out.writeln('Installed the Start menu shortcut $shortcut.');
    } else if (linuxSupervision != null) {
      context.out.writeln('Installed ${bin.path}/tuna.');
    } else if (macAgent != null) {
      context.out.writeln(
        'Installed Tuna and Tuna Monitor; restarting $_agentLabel.',
      );
      await macAgent.start(replacements[0].target);
    } else {
      context.out.writeln(
        'Installed Tuna and Tuna Monitor. No services, processes, data or login '
        'settings changed. Separately restart the broker using ${bin.path}/tuna, '
        'verify readiness on the configured port, then open '
        '$location/Applications/${TunaMonitorApp.bundleName}. '
        'Existing agents pointing elsewhere require explicit reconfiguration.',
      );
    }
    if (live) {
      context.out.writeln(
        'The broker restarted in maintenance and waiting runners reconnect '
        'to it. Run tuna maintenance end to resume admission.',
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
            _hosted(context, app))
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
    if (safeToClean) await linuxSupervision?.restoreRunning();
    if (safeToClean) await macAgent?.restoreRunning(replacements[0].target);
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
          'Replacement/rollback interrupted; keep '
          '${linux ? 'Tuna' : 'both apps'} stopped. '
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

/// Deletes a retired executable, leaving it for a later sweep when it is
/// still in use.
Future<void> _discard(String path) async {
  try {
    await Directory(path).exists()
        ? await Directory(path).delete(recursive: true)
        : await File(path).delete();
  } on FileSystemException {
    // Still running (Windows); a later install sweeps it.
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
      if (_baseName(entry.path).startsWith('.tuna-retired-')) {
        await _discard(entry.path);
      } else if (_baseName(entry.path).startsWith('.tuna-install-')) {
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

  /// Removes staging. A replaced executable may still be running (waiting
  /// runners after a live swap; Windows cannot delete it), so it is retired
  /// outside staging and removed best-effort, now or by a later install.
  Future<void> clean() async {
    final staging = this.staging;
    if (staging == null) return;
    if (this.saved) {
      final retired =
          '${File(this.target).parent.path}/.tuna-retired-'
          '${DateTime.now().microsecondsSinceEpoch}-${_baseName(this.target)}';
      await this._rename(this.backup, retired);
      this.saved = false;
      await _discard(retired);
    }
    await staging.delete(recursive: true);
  }
}
