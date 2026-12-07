part of 'dev.dart';

/// Task name prefix; the account SID suffix keeps per-user tasks distinct in
/// the machine-wide Task Scheduler root folder.
const windowsTaskPrefix = 'com.github.boumenot.tuna';
const windowsDefaultPort = 49783;
const _readyMarker = 'ready on 127.0.0.1:';
const _pollInterval = Duration(milliseconds: 500);
const _stopPolls = 60;
const _readyPolls = 120;

/// The AppUserModelID Tuna Monitor sets at runtime (see its Program.cs); the
/// Start menu shortcut carries the same ID so taskbar grouping and pinning
/// match the running monitor.
const windowsMonitorAppUserModelId = 'Tuna.Monitor';

/// The per-user Start menu shortcut name, without `.lnk`.
const windowsMonitorShortcut = 'Tuna Monitor';

/// The outcome of removing the Start menu shortcut.
enum ShortcutRemoval { removed, absent, foreign }

/// Defines Tuna.Shortcut.Save, which writes a shell link with an
/// AppUserModelID; WScript.Shell cannot set that property.
const _shortcutType = r'''
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
using System.Text;
namespace Tuna {
  [ComImport, Guid("000214F9-0000-0000-C000-000000000046"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IShellLinkW {
    void GetPath([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder file, int size, IntPtr data, uint flags);
    void GetIDList(out IntPtr idList);
    void SetIDList(IntPtr idList);
    void GetDescription([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder name, int size);
    void SetDescription([MarshalAs(UnmanagedType.LPWStr)] string name);
    void GetWorkingDirectory([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder directory, int size);
    void SetWorkingDirectory([MarshalAs(UnmanagedType.LPWStr)] string directory);
    void GetArguments([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder arguments, int size);
    void SetArguments([MarshalAs(UnmanagedType.LPWStr)] string arguments);
    void GetHotkey(out short hotkey);
    void SetHotkey(short hotkey);
    void GetShowCmd(out int command);
    void SetShowCmd(int command);
    void GetIconLocation([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder path, int size, out int index);
    void SetIconLocation([MarshalAs(UnmanagedType.LPWStr)] string path, int index);
    void SetRelativePath([MarshalAs(UnmanagedType.LPWStr)] string path, uint reserved);
    void Resolve(IntPtr window, uint flags);
    void SetPath([MarshalAs(UnmanagedType.LPWStr)] string file);
  }
  [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IPropertyStore {
    void GetCount(out uint count);
    void GetAt(uint index, out PropertyKey key);
    void GetValue(ref PropertyKey key, IntPtr value);
    void SetValue(ref PropertyKey key, IntPtr value);
    void Commit();
  }
  [StructLayout(LayoutKind.Sequential, Pack = 4)]
  struct PropertyKey { public Guid Format; public uint Id; }
  [ComImport, Guid("00021401-0000-0000-C000-000000000046")]
  class ShellLink {}
  public static class Shortcut {
    [DllImport("ole32.dll")]
    static extern int PropVariantClear(IntPtr value);
    public static void Save(string path, string target, string appId) {
      var link = (IShellLinkW)new ShellLink();
      try {
        link.SetPath(target);
        link.SetWorkingDirectory(System.IO.Path.GetDirectoryName(target));
        link.SetIconLocation(target, 0);
        link.SetDescription("Tuna Monitor");
        // PKEY_AppUserModel_ID as a VT_LPWSTR PROPVARIANT.
        var key = new PropertyKey { Format = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"), Id = 5 };
        var value = Marshal.AllocCoTaskMem(24);
        try {
          for (var offset = 0; offset < 24; offset += 8) Marshal.WriteInt64(value, offset, 0);
          Marshal.WriteInt16(value, 0, 31);
          Marshal.WriteIntPtr(value, 8, Marshal.StringToCoTaskMemUni(appId));
          var store = (IPropertyStore)link;
          store.SetValue(ref key, value);
          store.Commit();
        } finally {
          PropVariantClear(value);
          Marshal.FreeCoTaskMem(value);
        }
        ((IPersistFile)link).Save(path, true);
      } finally {
        Marshal.ReleaseComObject(link);
      }
    }
  }
}
'@
''';

/// A `tuna.exe` process as reported by Windows.
class WindowsProcess {
  const WindowsProcess({
    required this.pid,
    required this.parent,
    this.path,
    this.commandLine,
  });

  final int pid;
  final int parent;
  final String? path;
  final String? commandLine;
}

/// The single exec action of an existing logon task.
class WindowsTask {
  const WindowsTask({
    required this.command,
    required this.arguments,
    required this.actions,
    this.enabled = true,
  });

  final String command;
  final String arguments;
  final int actions;
  final bool enabled;
}

/// Per-user Windows service-manager operations. Abstracted so tests never
/// register tasks, stop processes or edit the user's PATH.
abstract class WindowsServices {
  Future<String> accountSid();
  Future<List<WindowsProcess>> processes();
  Future<List<WindowsProcess>> monitorProcesses();
  Future<WindowsTask?> task(String name);
  Future<void> registerTask(String name, String xml);
  Future<void> setTaskEnabled(String name, {required bool enabled});
  Future<void> startTask(String name);
  Future<void> stopTask(String name);
  Future<void> unregisterTask(String name);

  /// Adds or removes [directory] in the user PATH; returns whether it changed.
  Future<bool> userPath(String directory, {required bool present});

  /// Creates or replaces the per-user Start menu shortcut [name].lnk that
  /// launches [target] with [appUserModelId]; returns the shortcut path.
  /// [directory] overrides the Start menu Programs folder in tests.
  Future<String> startMenuShortcut(
    String name,
    String target,
    String appUserModelId, {
    String? directory,
  });

  /// Removes the per-user Start menu shortcut [name].lnk only when it
  /// launches [target]; returns the outcome and the shortcut path.
  Future<(ShortcutRemoval, String)> removeStartMenuShortcut(
    String name,
    String target, {
    String? directory,
  });
  Future<void> pause(Duration duration);
}

class PowerShellWindowsServices implements WindowsServices {
  const PowerShellWindowsServices(this.shell);

  final Shell shell;

  static String quote(String value) => "'${value.replaceAll("'", "''")}'";

  Future<String> _run(String what, String script) async {
    final result = await this.shell.capture('powershell.exe', [
      '-NoProfile',
      '-NonInteractive',
      '-ExecutionPolicy',
      'Bypass',
      '-Command',
      "\$ErrorActionPreference = 'Stop'; \$ProgressPreference = 'SilentlyContinue'; $script",
    ]);
    if (result.exitCode != 0) {
      throw FileSystemException(
        '$what failed (exit ${result.exitCode}): '
        '${(result.stderr as String).trim()}',
      );
    }
    return (result.stdout as String).trim();
  }

  @override
  Future<String> accountSid() async {
    final sid = await this._run(
      'Reading the account SID',
      '[Security.Principal.WindowsIdentity]::GetCurrent().User.Value',
    );
    if (!RegExp(r'^S-1-[0-9-]+$').hasMatch(sid)) {
      throw FileSystemException('Unexpected account SID: $sid');
    }
    return sid;
  }

  @override
  Future<List<WindowsProcess>> processes() => this._processes('tuna.exe');

  @override
  Future<List<WindowsProcess>> monitorProcesses() =>
      this._processes('TunaMonitor.exe');

  Future<List<WindowsProcess>> _processes(String name) async {
    final json = await this._run(
      'Inspecting $name processes',
      'ConvertTo-Json -Compress -InputObject @('
          'Get-CimInstance Win32_Process -Filter ${quote("Name='$name'")} | '
          r'ForEach-Object { [pscustomobject]@{ pid = [int]$_.ProcessId; parent = [int]$_.ParentProcessId; path = $_.ExecutablePath; commandLine = $_.CommandLine } })',
    );
    final decoded = jsonDecode(json.isEmpty ? '[]' : json);
    final list = decoded is List ? decoded : [decoded];
    return [
      for (final item in list.cast<Map<String, dynamic>>())
        WindowsProcess(
          pid: item['pid'] as int,
          parent: item['parent'] as int,
          path: item['path'] as String?,
          commandLine: item['commandLine'] as String?,
        ),
    ];
  }

  @override
  Future<WindowsTask?> task(String name) async {
    final json = await this._run(
      'Inspecting the logon task',
      '\$t = Get-ScheduledTask -ErrorAction Stop | Where-Object { '
          '\$_.TaskPath -eq \'\\\' -and \$_.TaskName -eq ${quote(name)} }; '
          'if (-not \$t) { \'null\' } else { '
          '[pscustomobject]@{ actions = @(\$t.Actions).Count; '
          'command = [string]@(\$t.Actions)[0].Execute; '
          'arguments = [string]@(\$t.Actions)[0].Arguments; '
          'enabled = [bool]\$t.Settings.Enabled } | '
          'ConvertTo-Json -Compress }',
    );
    final decoded = jsonDecode(json);
    if (decoded == null) return null;
    final task = decoded as Map<String, dynamic>;
    return WindowsTask(
      command: task['command'] as String? ?? '',
      arguments: task['arguments'] as String? ?? '',
      actions: task['actions'] as int,
      enabled: task['enabled'] as bool? ?? true,
    );
  }

  @override
  Future<void> registerTask(String name, String xml) => this._run(
    'Registering the logon task',
    'Register-ScheduledTask -TaskPath \'\\\' -TaskName ${quote(name)} -Xml '
        '([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('
        '${quote(base64Encode(utf8.encode(xml)))}))) | Out-Null',
  );

  @override
  Future<void> setTaskEnabled(String name, {required bool enabled}) =>
      this._run(
        '${enabled ? 'Enabling' : 'Disabling'} the logon task',
        '${enabled ? 'Enable' : 'Disable'}-ScheduledTask -TaskPath \'\\\' '
            '-TaskName ${quote(name)} | Out-Null',
      );

  @override
  Future<void> startTask(String name) => this._run(
    'Starting the logon task',
    'Start-ScheduledTask -TaskPath \'\\\' -TaskName ${quote(name)}',
  );

  @override
  Future<void> stopTask(String name) => this._run(
    'Stopping the logon task',
    'Stop-ScheduledTask -TaskPath \'\\\' -TaskName ${quote(name)}',
  );

  @override
  Future<void> unregisterTask(String name) => this._run(
    'Removing the logon task',
    'Unregister-ScheduledTask -TaskPath \'\\\' -TaskName ${quote(name)} '
        '-Confirm:\$false',
  );

  @override
  Future<bool> userPath(String directory, {required bool present}) async {
    // Read the raw value so %VARIABLES% and the registry value kind survive.
    final result = await this._run('Updating the user PATH', '''
\$dir = ${quote(directory)}
\$key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment')
try {
  \$exists = \$key.GetValueNames() -contains 'Path'
  \$kind = if (\$exists) { \$key.GetValueKind('Path') } else { [Microsoft.Win32.RegistryValueKind]::ExpandString }
  if (\$kind -ne 'String' -and \$kind -ne 'ExpandString') { throw "Unsupported user PATH value kind \$kind" }
  \$raw = [string]\$key.GetValue('Path', '', 'DoNotExpandEnvironmentNames')
  \$entries = @(\$raw -split ';' | Where-Object { \$_ -ne '' })
  \$kept = @(\$entries | Where-Object { \$_.TrimEnd('\\') -ine \$dir.TrimEnd('\\') })
  \$wanted = if (${present ? r'$true' : r'$false'}) { \$kept + \$dir } else { \$kept }
  if ((\$wanted -join ';') -ceq (\$entries -join ';')) { 'unchanged'; return }
  \$key.SetValue('Path', (\$wanted -join ';'), \$kind)
} finally { \$key.Close() }
Add-Type -Namespace Tuna -Name Native -MemberDefinition '[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint msg, UIntPtr wParam, string lParam, uint flags, uint timeout, out UIntPtr result);'
\$ignored = [UIntPtr]::Zero
[void][Tuna.Native]::SendMessageTimeout([IntPtr]0xffff, 0x1a, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]\$ignored)
'changed'
''');
    return result.endsWith('changed') && !result.endsWith('unchanged');
  }

  static String _shortcutPath(String name, String? directory) =>
      '\$dir = ${directory == null ? "[Environment]::GetFolderPath('Programs')" : quote(_windowsPath(directory))}\n'
      '\$path = Join-Path \$dir ${quote('$name.lnk')}\n';

  @override
  Future<String> startMenuShortcut(
    String name,
    String target,
    String appUserModelId, {
    String? directory,
  }) => this._run('Creating the Start menu shortcut', '''
${_shortcutPath(name, directory)}if (-not \$dir) { throw 'The Start menu Programs folder is unavailable' }
[void](New-Item -ItemType Directory -Force -Path \$dir)
$_shortcutType
[Tuna.Shortcut]::Save(\$path, ${quote(_windowsPath(target))}, ${quote(appUserModelId)})
\$path
''');

  @override
  Future<(ShortcutRemoval, String)> removeStartMenuShortcut(
    String name,
    String target, {
    String? directory,
  }) async {
    final result = await this._run('Removing the Start menu shortcut', '''
${_shortcutPath(name, directory)}if (-not \$dir -or -not (Test-Path -LiteralPath \$path -PathType Leaf)) { "absent|\$path"; return }
\$link = (New-Object -ComObject WScript.Shell).CreateShortcut(\$path)
if (\$link.TargetPath -ine ${quote(_windowsPath(target))}) { "foreign|\$path"; return }
Remove-Item -LiteralPath \$path -Force
"removed|\$path"
''');
    final separator = result.indexOf('|');
    final outcome = ShortcutRemoval.values.where(
      (value) => separator > 0 && value.name == result.substring(0, separator),
    );
    if (outcome.isEmpty) {
      throw FileSystemException('Unexpected shortcut removal result: $result');
    }
    return (outcome.single, result.substring(separator + 1));
  }

  @override
  Future<void> pause(Duration duration) => Future.delayed(duration);
}

String _windowsPath(String path) => path.replaceAll('/', '\\');

String _xmlEscape(String value) => value
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');

/// Quotes one Windows command-line argument for CommandLineToArgvW.
String _windowsArgument(String value) {
  if (value.isNotEmpty && !RegExp(r'[\s"]').hasMatch(value)) return value;
  if (value.contains('"') || value.endsWith('\\')) {
    throw FormatException('Unsupported task argument: $value');
  }
  return '"$value"';
}

String windowsSupervisorArguments(
  String log, {
  int port = windowsDefaultPort,
}) => 'supervise --log ${_windowsArgument(_windowsPath(log))} --port $port';

/// Renders the per-user task. A logon trigger starts the supervisor, and an
/// independent time trigger repeats every minute, including before the first
/// logon after installation. IgnoreNew leaves a running supervisor alone.
/// The task runs only while the user is logged on, with a least-privileged
/// interactive token.
String renderWindowsTask({
  required String sid,
  required String executable,
  required String log,
  int port = windowsDefaultPort,
}) {
  if (!RegExp(r'^S-1-[0-9-]+$').hasMatch(sid)) {
    throw FormatException('Invalid account SID: $sid');
  }
  final command = _xmlEscape(_windowsPath(executable));
  final arguments = _xmlEscape(windowsSupervisorArguments(log, port: port));
  final firstRetry = DateTime.now().toUtc().add(const Duration(minutes: 1));
  final startBoundary = '${firstRetry.toIso8601String().split('.').first}Z';
  return '''
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Tuna per-user broker supervisor (tuna supervise). Managed by dart tool/dev.dart install all and uninstall all.</Description>
  </RegistrationInfo>
  <Triggers>
    <LogonTrigger>
      <Enabled>true</Enabled>
      <UserId>$sid</UserId>
    </LogonTrigger>
    <TimeTrigger>
      <StartBoundary>$startBoundary</StartBoundary>
      <Enabled>true</Enabled>
      <Repetition>
        <Interval>PT1M</Interval>
        <StopAtDurationEnd>false</StopAtDurationEnd>
      </Repetition>
    </TimeTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>$sid</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>LeastPrivilege</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <IdleSettings>
      <StopOnIdleEnd>false</StopOnIdleEnd>
      <RestartOnIdle>false</RestartOnIdle>
    </IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>false</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <Priority>5</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$command</Command>
      <Arguments>$arguments</Arguments>
    </Exec>
  </Actions>
</Task>
''';
}

/// Returns the first argument after the program in a Windows command line.
String? _firstArgument(String commandLine) {
  var rest = commandLine.trimLeft();
  if (rest.startsWith('"')) {
    final end = rest.indexOf('"', 1);
    if (end < 0) return null;
    rest = rest.substring(end + 1);
  } else {
    final end = rest.indexOf(RegExp(r'\s'));
    if (end < 0) return null;
    rest = rest.substring(end);
  }
  final match = RegExp(r'^\s+([^\s"]+)').firstMatch(rest);
  return match?.group(1);
}

/// Whether a tuna.exe process is (or may be) a broker or supervisor rather
/// than a runner or a control command.
bool _windowsBrokerProcess(WindowsProcess process) =>
    process.commandLine == null ||
    const {
      'service',
      'supervise',
      null,
    }.contains(_firstArgument(process.commandLine!));

bool _samePath(String? a, String b) =>
    a != null && _windowsPath(a).toLowerCase() == _windowsPath(b).toLowerCase();

/// The installed supervisor task and its processes, inspected before any
/// change. Only `tuna supervise` started from the installed executable and the
/// `tuna service` children it started are ours to stop; anything else (runners
/// with running or queued jobs, manual brokers, control commands, other
/// executables) makes installation refuse without changing anything. A
/// [live] swap of a quiescent maintenance broker tolerates waiting runners,
/// which reconnect to the replacement broker.
class _WindowsSupervision {
  _WindowsSupervision._(
    this.context,
    this.name,
    this.executable,
    this.log,
    this.task,
    this.supervised,
    this.live,
  );

  final DevContext context;
  final String name;
  final String executable;
  final String log;
  final WindowsTask? task;
  final bool supervised;
  final bool live;
  bool stopped = false;

  WindowsServices get services => this.context.windowsServices;

  static Future<_WindowsSupervision> inspect(
    DevContext context,
    String executable,
    String log, {
    bool live = false,
  }) async {
    final services = context.windowsServices;
    final name = '$windowsTaskPrefix-${await services.accountSid()}';
    final task = await services.task(name);
    if (task != null &&
        (task.actions != 1 ||
            !_samePath(task.command, executable) ||
            !task.arguments.trimLeft().startsWith('supervise '))) {
      throw FileSystemException(
        'Logon task $name does not run ${_windowsPath(executable)} '
        'supervise (found ${task.actions} action(s): ${task.command} '
        '${task.arguments}). Inspect it before retrying; nothing was changed.',
      );
    }
    final processes = await services.processes();
    final supervisors = {
      for (final process in processes)
        if (task != null &&
            _samePath(process.path, executable) &&
            process.commandLine != null &&
            _firstArgument(process.commandLine!) == 'supervise')
          process.pid,
    };
    final others = [
      for (final process in processes)
        if (!supervisors.contains(process.pid) &&
            !(supervisors.contains(process.parent) &&
                _samePath(process.path, executable) &&
                process.commandLine != null &&
                _firstArgument(process.commandLine!) == 'service'))
          if (!live || _windowsBrokerProcess(process)) process,
    ];
    if (others.isNotEmpty) {
      throw FileSystemException(
        'tuna.exe is running outside the supervised broker (PIDs '
        '${others.map((p) => p.pid).join(', ')}): runners hold queued or '
        'running jobs, or another broker/command is active. Run tuna '
        'maintenance begin --wait to upgrade without draining when protocol '
        'ranges are compatible, or let jobs drain, and stop other brokers '
        'first. No process or service was changed.',
      );
    }
    if (live && supervisors.isEmpty) {
      throw FileSystemException(
        'Upgrading a broker in maintenance requires it to run under logon '
        'task $name; stop the manual broker after jobs drain instead. No '
        'process or service was changed.',
      );
    }
    return _WindowsSupervision._(
      context,
      name,
      executable,
      log,
      task,
      supervisors.isNotEmpty,
      live,
    );
  }

  /// Disables the task so its repetition cannot relaunch the supervisor, then
  /// stops it, which terminates the supervisor and its contained broker.
  Future<void> stop() async {
    if (this.task == null) return;
    this.stopped = true;
    await this.services.setTaskEnabled(this.name, enabled: false);
    if (!this.supervised) return;
    await this.services.stopTask(this.name);
    for (var poll = 0; poll < _stopPolls; poll++) {
      final running = await this.services.processes();
      if (!running.any((p) => !this.live || _windowsBrokerProcess(p))) return;
      await this.services.pause(_pollInterval);
    }
    throw FileSystemException(
      'tuna.exe did not exit within '
      '${_stopPolls * _pollInterval.inMilliseconds ~/ 1000}s of stopping '
      'logon task ${this.name}',
    );
  }

  /// Returns the task to its previous state after a failed operation.
  Future<void> restoreRunning() async {
    if (!this.stopped) return;
    this.stopped = false;
    try {
      if (this.task!.enabled) {
        await this.services.setTaskEnabled(this.name, enabled: true);
      }
      if (this.supervised) {
        await this.services.startTask(this.name);
        this.context.err.writeln(
          'Restarted the previous supervised broker (task ${this.name}).',
        );
      }
    } on FileSystemException catch (error) {
      this.context.err.writeln(
        'Cannot restore logon task ${this.name}: ${error.message}. Enable '
        'and start it after inspection.',
      );
    }
  }

  /// Registers a missing task, enables and starts it, then waits for broker
  /// readiness.
  Future<void> activate() async {
    final logFile = File(this.log);
    final offset = await logFile.exists() ? await logFile.length() : 0;
    if (this.task == null) {
      await this.services.registerTask(
        this.name,
        renderWindowsTask(
          sid: this.name.substring(windowsTaskPrefix.length + 1),
          executable: this.executable,
          log: this.log,
        ),
      );
    }
    this.stopped = false;
    await this.services.setTaskEnabled(this.name, enabled: true);
    await this.services.startTask(this.name);
    for (var poll = 0; poll < _readyPolls; poll++) {
      if (await logFile.exists()) {
        final bytes = await logFile.readAsBytes();
        final start = bytes.length >= offset ? offset : 0;
        final text = utf8.decode(bytes.sublist(start), allowMalformed: true);
        final ready = RegExp('${RegExp.escape(_readyMarker)}(\\d+)')
            .firstMatch(text);
        if (ready != null) {
          this.context.out.writeln(
            'Broker ready on 127.0.0.1:${ready.group(1)} under logon task '
            '${this.name}.',
          );
          return;
        }
      }
      await this.services.pause(_pollInterval);
    }
    throw FileSystemException(
      'The supervised broker did not report readiness within '
      '${_readyPolls * _pollInterval.inMilliseconds ~/ 1000}s. The '
      'supervisor keeps retrying every 30s; inspect ${_windowsPath(this.log)}',
    );
  }
}
