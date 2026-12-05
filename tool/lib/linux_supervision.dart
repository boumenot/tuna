part of 'dev.dart';

// Linux broker supervision through one systemd user unit (#104). Under the
// #102 process design, runners create job cgroups in their own delegated
// scopes and the broker only opens, kills (`cgroup.kill`), reads and removes
// them, so the broker's unit needs no `Delegate`. Its cgroup holds only the
// broker and short-lived helpers, so the default control-group `KillMode`
// never reaches runners or jobs. The unit must share the PID, cgroup, time and
// mount view of runners (see [linuxForbiddenUnitDirectives]).
// `install all`/`uninstall all` use it on Linux.

/// The per-user unit; the name matches the macOS launchd label.
const linuxUnitName = 'com.github.boumenot.tuna.service';
const linuxDefaultPort = 49783;

/// Seconds between a broker exit and its restart, and the stop timeout.
const _linuxRestartSeconds = 30;

/// The unit's runtime state as reported by `systemctl --user show`.
class LinuxUnit {
  const LinuxUnit({
    required this.loadState,
    this.activeState = 'inactive',
    this.unitFileState = '',
    this.fragmentPath = '',
    this.dropInPaths = const [],
    this.mainPid = 0,
  });

  /// `loaded`, `not-found`, `masked`, `error` or `bad-setting`.
  final String loadState;
  final String activeState;
  final String unitFileState;
  final String fragmentPath;
  final List<String> dropInPaths;
  final int mainPid;

  bool get loaded => this.loadState == 'loaded';
  bool get enabled => this.unitFileState == 'enabled';
  bool get active => const {
    'active',
    'activating',
    'reloading',
    'deactivating',
  }.contains(this.activeState);
}

/// A process whose `/proc/PID/comm` is `tuna`.
class LinuxProcess {
  const LinuxProcess({
    required this.pid,
    required this.executable,
    required this.arguments,
  });

  final int pid;

  /// The `/proc/PID/exe` target; a replaced file ends in ` (deleted)`.
  final String executable;

  /// `/proc/PID/cmdline` without the program name.
  final List<String> arguments;
}

/// Per-user systemd and process operations. Abstracted so tests never
/// change units or stop processes.
abstract class LinuxServices {
  /// The user manager's unit search path; throws without a user manager.
  Future<List<String>> unitPath();
  Future<LinuxUnit> unit(String name);

  /// This account's `tuna` processes.
  Future<List<LinuxProcess>> processes();

  /// Creates [log] and any missing parent directories with mode 0700, as the
  /// broker refuses state directories with group or other access.
  Future<void> createPrivateLog(String log);
  Future<void> daemonReload();
  Future<void> enable(String name);
  Future<void> disable(String name);
  Future<void> start(String name);
  Future<void> stop(String name);
  Future<void> pause(Duration duration);
}

/// Parses `systemctl show` `KEY=VALUE` lines.
Map<String, String> parseSystemctlShow(String output) => {
  for (final line in const LineSplitter().convert(output))
    if (line.contains('='))
      line.substring(0, line.indexOf('=')): line.substring(
        line.indexOf('=') + 1,
      ),
};

/// Returns the `Name:` and real `Uid:` fields of `/proc/PID/status`.
(String, int)? parseProcStatus(String status) {
  String? name;
  int? uid;
  for (final line in const LineSplitter().convert(status)) {
    if (line.startsWith('Name:')) name = line.substring(5).trim();
    if (line.startsWith('Uid:')) {
      uid = int.tryParse(line.substring(4).trim().split(RegExp(r'\s+')).first);
    }
  }
  return name == null || uid == null ? null : (name, uid);
}

/// Parses NUL-separated `/proc/PID/cmdline` into its arguments.
List<String> parseProcCmdline(List<int> bytes) {
  final text = utf8.decode(bytes, allowMalformed: true);
  final parts = text.split('\u0000');
  if (parts.isNotEmpty && parts.last.isEmpty) parts.removeLast();
  return parts;
}

class SystemctlLinuxServices implements LinuxServices {
  const SystemctlLinuxServices(this.shell);

  final Shell shell;

  Future<String> _systemctl(String what, List<String> arguments) async {
    final result = await this.shell.capture('systemctl', [
      '--user',
      '--no-pager',
      ...arguments,
    ]);
    if (result.exitCode != 0) {
      throw FileSystemException(
        '$what failed (exit ${result.exitCode}): '
        '${(result.stderr as String).trim()}',
      );
    }
    return result.stdout as String;
  }

  @override
  Future<List<String>> unitPath() async {
    final values = parseSystemctlShow(
      await this._systemctl('Inspecting the systemd user manager', [
        'show',
        '--property=UnitPath',
      ]),
    );
    return [
      for (final path in (values['UnitPath'] ?? '').split(' '))
        if (path.isNotEmpty) path,
    ];
  }

  @override
  Future<LinuxUnit> unit(String name) async {
    final values = parseSystemctlShow(
      await this._systemctl('Inspecting $name', [
        'show',
        '--property=LoadState,ActiveState,UnitFileState,FragmentPath,'
            'DropInPaths,MainPID',
        '--',
        name,
      ]),
    );
    return LinuxUnit(
      loadState: values['LoadState'] ?? '',
      activeState: values['ActiveState'] ?? '',
      unitFileState: values['UnitFileState'] ?? '',
      fragmentPath: values['FragmentPath'] ?? '',
      dropInPaths: [
        for (final path in (values['DropInPaths'] ?? '').split(' '))
          if (path.isNotEmpty) path,
      ],
      mainPid: int.tryParse(values['MainPID'] ?? '') ?? 0,
    );
  }

  @override
  Future<List<LinuxProcess>> processes() async {
    final self = parseProcStatus(
      await File('/proc/self/status').readAsString(),
    );
    if (self == null) {
      throw const FileSystemException('Cannot read /proc/self/status');
    }
    final found = <LinuxProcess>[];
    await for (final entry in Directory('/proc').list(followLinks: false)) {
      final pid = int.tryParse(_baseName(entry.path));
      if (pid == null) continue;
      try {
        final status = parseProcStatus(
          await File('/proc/$pid/status').readAsString(),
        );
        if (status == null) {
          throw FileSystemException('Unrecognized /proc/$pid/status');
        }
        if (status.$1 != 'tuna' || status.$2 != self.$2) continue;
        final executable = await Link('/proc/$pid/exe').target();
        final arguments = parseProcCmdline(
          await File('/proc/$pid/cmdline').readAsBytes(),
        );
        found.add(
          LinuxProcess(
            pid: pid,
            executable: executable,
            arguments: arguments.isEmpty ? const [] : arguments.sublist(1),
          ),
        );
      } on FileSystemException catch (error) {
        // An exited process is gone; anything else is unknown and refuses.
        if (await Directory('/proc/$pid').exists()) {
          throw FileSystemException(
            'Cannot inspect process $pid: ${error.message}',
          );
        }
      }
    }
    return found;
  }

  @override
  Future<void> createPrivateLog(String log) async {
    final result = await this.shell.capture('/bin/sh', [
      '-c',
      r'umask 077 && mkdir -p -- "$1" && : >> "$2"',
      'sh',
      File(log).parent.path,
      log,
    ]);
    if (result.exitCode != 0) {
      throw FileSystemException(
        'Cannot create $log (exit ${result.exitCode}): '
        '${(result.stderr as String).trim()}',
      );
    }
  }

  @override
  Future<void> daemonReload() =>
      this._systemctl('Reloading the systemd user manager', ['daemon-reload']);

  @override
  Future<void> enable(String name) =>
      this._systemctl('Enabling $name', ['enable', '--', name]);

  @override
  Future<void> disable(String name) =>
      this._systemctl('Disabling $name', ['disable', '--', name]);

  @override
  Future<void> start(String name) =>
      this._systemctl('Starting $name', ['start', '--', name]);

  @override
  Future<void> stop(String name) =>
      this._systemctl('Stopping $name', ['stop', '--', name]);

  @override
  Future<void> pause(Duration duration) => Future.delayed(duration);
}

/// Rejects paths that the unit cannot represent unambiguously.
void _checkUnitPath(String what, String path) {
  if (!path.startsWith('/') ||
      path.trim() != path ||
      RegExp('[\\x00-\\x1f\\x7f"\'\\\\\$]').hasMatch(path)) {
    throw FormatException(
      'The $what path must be absolute, without control characters, quotes, '
      'backslashes, dollar signs or surrounding whitespace: $path',
    );
  }
}

String _unitSpecifiers(String value) => value.replaceAll('%', '%%');

/// Unit directives the broker's unit must never set. The #102 design needs
/// the broker to share the runners' PID, cgroup and time namespaces, read
/// `/proc` (start ticks, `boot_id`, `btime`) unhidden, write `cgroup.kill` and
/// remove job leaves in runners' delegated scopes, and write its lock and the
/// per-boot anchor in the account directory. Delegation or a non-default kill
/// mode would let stopping the broker reach processes it does not own.
const linuxForbiddenUnitDirectives = [
  'Delegate',
  'KillMode',
  'PrivatePIDs',
  'PrivateUsers',
  'PrivateMounts',
  'ProtectProc',
  'ProcSubset',
  'ProtectControlGroups',
  'ProtectKernelTunables',
  'ProtectSystem',
  'ProtectHome',
  'ReadOnlyPaths',
  'InaccessiblePaths',
  'TemporaryFileSystem',
  'RootDirectory',
  'RootImage',
];

String? _linuxForbiddenUnitDirective(String unit) {
  for (final line in const LineSplitter().convert(unit)) {
    final trimmed = line.trimLeft();
    if (trimmed.startsWith('#') || trimmed.startsWith(';')) continue;
    final equals = trimmed.indexOf('=');
    if (equals < 0) continue;
    final directive = trimmed.substring(0, equals).trimRight();
    if (linuxForbiddenUnitDirectives.contains(directive)) return directive;
  }
  return null;
}

/// Renders the per-user unit. systemd restarts the broker after any exit no
/// sooner than 30 seconds later and never gives up, matching launchd
/// `KeepAlive` with `ThrottleInterval` 30; the broker never selects another
/// port. Output is appended to [log], whose directory must already exist.
String renderLinuxUnit({
  required String executable,
  required String log,
  int port = linuxDefaultPort,
}) {
  _checkUnitPath('executable', executable);
  _checkUnitPath('log', log);
  if (executable == log) {
    throw const FormatException('The executable and log paths must differ');
  }
  if (port < 1 || port > 65535) {
    throw FormatException('Port must be between 1 and 65535: $port');
  }
  final program = _unitSpecifiers(executable);
  final output = _unitSpecifiers(log);
  return '''
[Unit]
Description=Tuna per-user broker (tuna service). Managed by dart tool/dev.dart install all and uninstall all.
StartLimitIntervalSec=0

[Service]
Type=exec
ExecStart="$program" service --port $port
Restart=always
RestartSec=$_linuxRestartSeconds
TimeoutStopSec=$_linuxRestartSeconds
UMask=0077
StandardOutput=append:$output
StandardError=append:$output

[Install]
WantedBy=default.target
''';
}

/// Returns the single `ExecStart=` command of [unit] as arguments, or null
/// when it is absent, repeated, prefixed, continued or uses quoting this tool
/// does not write.
List<String>? linuxUnitExecStart(String unit) {
  final lines = const LineSplitter().convert(unit);
  if (lines.any((line) => line.trimRight().endsWith(r'\'))) return null;
  final commands = [
    for (final line in lines)
      if (line.trimLeft().startsWith('ExecStart='))
        line.trimLeft().substring('ExecStart='.length).trim(),
  ];
  if (commands.length != 1 || commands.single.isEmpty) return null;
  final command = commands.single;
  final arguments = <String>[];
  final token = RegExp('"([^"\'\\\\]*)"|([^\\s"\'\\\\]+)');
  var position = 0;
  while (position < command.length) {
    final space = RegExp(r'\s+').matchAsPrefix(command, position);
    if (space != null) {
      position = space.end;
      continue;
    }
    final match = token.matchAsPrefix(command, position);
    if (match == null) return null;
    final end = match.end;
    if (end < command.length && !RegExp(r'\s').hasMatch(command[end])) {
      return null;
    }
    final quoted = match.group(1);
    final raw = quoted ?? match.group(2)!;
    // systemd expands specifiers, and variables in arguments; this tool
    // writes neither.
    if (raw.replaceAll('%%', '').contains('%') || raw.contains(r'$')) {
      return null;
    }
    arguments.add(raw.replaceAll('%%', '%'));
    position = end;
  }
  if (arguments.isEmpty || RegExp(r'^[-@:+!|]').hasMatch(arguments.first)) {
    return null;
  }
  return arguments;
}

/// Whether a tuna process is (or may be) a broker rather than a runner or a
/// control command.
bool _linuxBrokerProcess(LinuxProcess process) =>
    process.arguments.isEmpty ||
    const {'service', 'supervise'}.contains(process.arguments.first);

/// The installed broker unit and its processes, inspected before any change.
/// Only the unit's main `tuna service` process started from the installed
/// executable is ours to stop; any other `tuna` process (runners holding
/// queued or running jobs, manual brokers, control commands) or a unit that
/// runs anything else makes installation refuse without changing anything. A [live] swap of a quiescent
/// maintenance broker tolerates waiting runners, which reconnect to the
/// replacement broker.
class LinuxSupervision {
  LinuxSupervision._(
    this.services,
    this.out,
    this.err,
    this.executable,
    this.unitFile,
    this.log,
    this.unit,
    this._originalUnitContents,
    this.live,
  );

  final LinuxServices services;
  final StringSink out;
  final StringSink err;
  final String executable;
  final String unitFile;
  final String log;

  /// The unit before any change; null when it is not installed.
  final LinuxUnit? unit;
  final String? _originalUnitContents;
  final bool live;
  bool stopped = false;
  bool disabled = false;
  String? _createdUnitContents;
  bool _enableAttempted = false;
  bool _startAttempted = false;

  static Future<LinuxSupervision> inspect({
    required LinuxServices services,
    required StringSink out,
    required StringSink err,
    required String home,
    required String executable,
    required String log,
    bool live = false,
  }) async {
    final directory = '$home/.config/systemd/user';
    final unitFile = '$directory/$linuxUnitName';
    final search = await services.unitPath();
    if (!search.contains(directory)) {
      throw FileSystemException(
        'The systemd user manager does not load units from $directory '
        '(UnitPath: ${search.join(' ')}). Nothing was changed.',
      );
    }
    final unit = await services.unit(linuxUnitName);
    final onDisk = await FileSystemEntity.type(unitFile, followLinks: false);
    LinuxUnit? existing;
    String? originalUnitContents;
    if (unit.loadState == 'not-found') {
      if (onDisk != FileSystemEntityType.notFound) {
        throw FileSystemException(
          '$unitFile exists but is not loaded by the user manager. Inspect it '
          'and run systemctl --user daemon-reload deliberately. Nothing was '
          'changed.',
        );
      }
    } else if (!unit.loaded ||
        unit.fragmentPath != unitFile ||
        onDisk != FileSystemEntityType.file ||
        unit.dropInPaths.isNotEmpty) {
      throw FileSystemException(
        'Unit $linuxUnitName is ${unit.loadState} from '
        '"${unit.fragmentPath}"${unit.dropInPaths.isEmpty ? '' : ' with drop-ins ${unit.dropInPaths.join(' ')}'}; '
        'only a regular $unitFile without drop-ins is managed. Inspect it '
        'before retrying; nothing was changed.',
      );
    } else {
      if (!const {'enabled', 'disabled'}.contains(unit.unitFileState)) {
        throw FileSystemException(
          '$linuxUnitName has unsupported enablement state '
          '"${unit.unitFileState}"; only enabled or disabled units can be '
          'restored safely. Inspect it before retrying; nothing was changed.',
        );
      }
      final contents = await File(unitFile).readAsString();
      final forbidden = _linuxForbiddenUnitDirective(contents);
      if (forbidden != null) {
        throw FileSystemException(
          '$unitFile sets $forbidden, which can change the broker process or '
          'cgroup view. Inspect it before retrying; nothing was changed.',
        );
      }
      final command = linuxUnitExecStart(contents);
      if (command == null ||
          command.length < 2 ||
          command[0] != executable ||
          command[1] != 'service') {
        throw FileSystemException(
          '$unitFile does not run $executable service (ExecStart: '
          '${command?.join(' ') ?? 'unrecognized'}). Inspect it before '
          'retrying; nothing was changed.',
        );
      }
      existing = unit;
      originalUnitContents = contents;
    }
    final others = [
      for (final process in await services.processes())
        if (existing == null ||
            process.pid != existing.mainPid ||
            process.executable != executable ||
            process.arguments.isEmpty ||
            process.arguments.first != 'service')
          if (!live || _linuxBrokerProcess(process)) process,
    ];
    if (others.isNotEmpty) {
      throw FileSystemException(
        'tuna is running outside the supervised broker (PIDs '
        '${others.map((p) => p.pid).join(', ')}): runners hold queued or '
        'running jobs, or another broker/command is active. Run tuna '
        'maintenance begin --wait to upgrade without draining when protocol '
        'ranges are compatible, or let jobs drain, and stop other brokers '
        'first. No process or service was changed.',
      );
    }
    if (live && !(existing?.active ?? false)) {
      throw FileSystemException(
        'Upgrading a broker in maintenance requires it to run under '
        '$linuxUnitName; stop the manual broker after jobs drain instead. '
        'No process or service was changed.',
      );
    }
    return LinuxSupervision._(
      services,
      out,
      err,
      executable,
      unitFile,
      log,
      existing,
      originalUnitContents,
      live,
    );
  }

  bool get supervised => this.unit?.active ?? false;

  /// Stops the broker unit; systemd does not restart a stopped unit.
  Future<void> stop() async {
    if (!this.supervised) return;
    this.stopped = true;
    await this.services.stop(linuxUnitName);
    for (var poll = 0; poll < _stopPolls; poll++) {
      final running = await this.services.processes();
      if (!running.any((p) => !this.live || _linuxBrokerProcess(p))) return;
      await this.services.pause(_pollInterval);
    }
    throw FileSystemException(
      'tuna did not exit within '
      '${_stopPolls * _pollInterval.inMilliseconds ~/ 1000}s of stopping '
      '$linuxUnitName',
    );
  }

  /// Returns the unit to its previous enabled and running state after a
  /// failed operation.
  Future<void> restoreRunning() async {
    if (!this.stopped) return;
    this.stopped = false;
    try {
      if (this.disabled) {
        await this.services.enable(linuxUnitName);
        this.disabled = false;
      }
      if (this.supervised) {
        await this.services.start(linuxUnitName);
        this.err.writeln('Restarted the previous supervised broker.');
      }
    } on FileSystemException catch (error) {
      this.err.writeln(
        'Cannot restore $linuxUnitName: ${error.message}. Enable and start '
        'it after inspection.',
      );
    } on ProcessException catch (error) {
      this.err.writeln(
        'Cannot restore $linuxUnitName: ${error.message}. Enable and start '
        'it after inspection.',
      );
    }
  }

  /// Stops a newly attempted service before the installed runner is restored.
  Future<void> stopActivation() async {
    if (this._startAttempted) {
      await this._verifyActivationUnit();
      await this.services.stop(linuxUnitName);
    }
  }

  /// Restores unit files and enablement changed by a failed activation.
  Future<void> restoreActivation() async {
    if (this._enableAttempted || this._createdUnitContents != null) {
      await this._verifyActivationUnit();
    }
    if (this._enableAttempted && !(this.unit?.enabled ?? false)) {
      await this.services.disable(linuxUnitName);
    }
    if (this._createdUnitContents != null) {
      await File(this.unitFile).delete();
      await this.services.daemonReload();
      this._createdUnitContents = null;
    }
  }

  Future<void> _verifyActivationUnit() async {
    final contents = this._createdUnitContents ?? this._originalUnitContents;
    if (contents == null) return;
    final type = await FileSystemEntity.type(this.unitFile, followLinks: false);
    if (type != FileSystemEntityType.file ||
        await File(this.unitFile).readAsString() != contents) {
      throw FileSystemException(
        '${this.unitFile} changed during installation; it was not changed '
        'further.',
      );
    }
  }

  /// Writes a missing unit, enables and starts it, then waits for broker
  /// readiness. An existing unit definition is kept.
  Future<void> activate() async {
    final logFile = File(this.log);
    await this.services.createPrivateLog(this.log);
    final offset = await logFile.length();
    if (this.unit == null) {
      final contents = renderLinuxUnit(
        executable: this.executable,
        log: this.log,
      );
      final directory = Directory(File(this.unitFile).parent.path);
      await directory.create(recursive: true);
      final staged = File('${this.unitFile}.tuna-install');
      await staged.create(exclusive: true);
      try {
        await staged.writeAsString(contents, flush: true);
        await staged.rename(this.unitFile);
        this._createdUnitContents = contents;
      } finally {
        if (await staged.exists()) await staged.delete();
      }
      await this.services.daemonReload();
    }
    this._enableAttempted = true;
    await this.services.enable(linuxUnitName);
    this._startAttempted = true;
    await this.services.start(linuxUnitName);
    for (var poll = 0; poll < _readyPolls; poll++) {
      final bytes = await logFile.readAsBytes();
      final start = bytes.length >= offset ? offset : 0;
      final text = utf8.decode(bytes.sublist(start), allowMalformed: true);
      final ready = RegExp('${RegExp.escape(_readyMarker)}(\\d+)')
          .firstMatch(text);
      if (ready != null) {
        this.stopped = false;
        this.out.writeln(
          'Broker ready on 127.0.0.1:${ready.group(1)} under $linuxUnitName.',
        );
        return;
      }
      await this.services.pause(_pollInterval);
    }
    throw FileSystemException(
      'The supervised broker did not report readiness within '
      '${_readyPolls * _pollInterval.inMilliseconds ~/ 1000}s; '
      'inspect ${this.log}',
    );
  }

  /// Stops and disables the unit before uninstall moves its file aside.
  Future<void> disable() async {
    final unit = this.unit;
    if (unit == null) return;
    await this.stop();
    if (!unit.enabled) return;
    this.stopped = true;
    this.disabled = true;
    await this.services.disable(linuxUnitName);
  }
}
