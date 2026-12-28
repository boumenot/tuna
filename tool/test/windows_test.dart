import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:tuna_tool/dev.dart';

import 'dev_test.dart' show fakeBuildGit, healthSource;

const _maintenance =
    '{"queueMode":"QUEUE_MODE_MAINTENANCE","maintenanceQuiescent":true}';
const _draining =
    '{"queueMode":"QUEUE_MODE_MAINTENANCE","maintenanceQuiescent":false}';

class WindowsShell implements Shell {
  final calls = <List<String>>[];
  final captured = <List<String>>[];
  final environments = <Map<String, String>?>[];
  bool invalidExecutable = false;
  bool useNativeHash = false;

  /// The installed broker's `status --json` output, or null when unreachable.
  String? brokerStatus;

  /// The storage schema reported by `version --json` per executable path.
  int? Function(String executable) schema = (_) => 7;

  (int, int)? Function(String executable) protocol = (_) => (2, 2);

  ProcessResult? tuna(String executable, List<String> arguments) {
    final name = executable.split(RegExp(r'[/\\]')).last;
    if (!const {'tuna', 'tuna.exe', 'previous'}.contains(name)) return null;
    if (arguments.first == 'status') {
      final status = this.brokerStatus;
      return ProcessResult(0, status == null ? 70 : 0, status ?? '', '');
    }
    if (arguments.first == 'version') {
      final schema = this.schema(executable);
      final range = this.protocol(executable);
      final protocols = range == null
          ? ''
          : ',"min_protocol_version":${range.$1},"protocol_version":${range.$2}';
      return ProcessResult(
        0,
        schema == null ? 64 : 0,
        schema == null ? '' : '{"schema_version":$schema$protocols}',
        '',
      );
    }
    throw StateError('Unexpected tuna command: $arguments');
  }

  @override
  Future<int> fileMode(String path) async => (await File(path).stat()).mode;

  @override
  Future<ProcessResult> capture(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  }) async {
    this.captured.add([executable, ...arguments]);
    final git = fakeBuildGit(executable, arguments);
    if (git != null) return git;
    final tuna = this.tuna(executable, arguments);
    if (tuna != null) return tuna;
    if (executable == 'certutil.exe') {
      if (this.useNativeHash) {
        return const ProcessShell().capture(
          executable,
          arguments,
          workingDirectory: workingDirectory,
        );
      }
      final bytes = await File(arguments[1]).readAsBytes();
      final digest = bytes.fold<int>(
        0,
        (value, byte) => (value * 31 + byte) & 0x7fffffff,
      );
      return ProcessResult(
        0,
        0,
        '${digest.toRadixString(16).padLeft(64, '0')}\n',
        '',
      );
    }
    throw StateError('Unexpected command: $executable');
  }

  @override
  Future<int> run(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
  }) async {
    this.calls.add([executable, ...arguments]);
    this.environments.add(environment);
    if (executable == 'go' && arguments.first == 'build') {
      final output = arguments[arguments.indexOf('-o') + 1];
      await File(
        output,
      ).writeAsBytes(this.invalidExecutable ? [0, 1, 2] : windowsExecutable());
    }
    if (executable == 'dotnet' && arguments.first == 'publish') {
      final output = arguments[arguments.indexOf('-o') + 1];
      await File('$output/${WindowsMonitorApp.executable}')
          .writeAsBytes(windowsExecutable());
      await File('$output/Tuna.Monitor.Core.dll').writeAsString('core');
      await File('$output/runtimes/win-x64/native.dll')
          .create(recursive: true)
          .then((file) => file.writeAsString('native'));
    }
    return 0;
  }
}

List<int> windowsExecutable() {
  final bytes = List<int>.filled(128, 0);
  bytes[0] = 0x4d;
  bytes[1] = 0x5a;
  bytes[0x3c] = 0x40;
  bytes[0x40] = 0x50;
  bytes[0x41] = 0x45;
  bytes[0x44] = 0x64;
  bytes[0x45] = 0x86;
  bytes[0x56] = 0x02;
  bytes[0x58] = 0x0b;
  bytes[0x59] = 0x02;
  return bytes;
}

const sid = 'S-1-5-21-1-2-3-1001';
const taskName = 'com.github.boumenot.tuna-$sid';

/// Records PowerShell scripts instead of running them.
class ScriptRecorder implements Shell {
  final scripts = <String>[];

  @override
  Future<int> fileMode(String path) => throw UnimplementedError();

  @override
  Future<ProcessResult> capture(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  }) async {
    expect(executable, 'powershell.exe');
    this.scripts.add(arguments.last);
    return ProcessResult(0, 0, 'changed', '');
  }

  @override
  Future<int> run(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
  }) => throw UnimplementedError();
}

class TaskInspectionShell implements Shell {
  TaskInspectionShell(this.setup);

  final String setup;

  @override
  Future<int> fileMode(String path) => throw UnimplementedError();

  @override
  Future<ProcessResult> capture(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  }) {
    final script = '${this.setup}; ${arguments.last}';
    return const ProcessShell().capture(executable, [
      ...arguments.take(arguments.length - 1),
      script,
    ], workingDirectory: workingDirectory);
  }

  @override
  Future<int> run(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
  }) => throw UnimplementedError();
}

/// Simulates Task Scheduler, tuna.exe processes and the user PATH.
class FakeServices implements WindowsServices {
  FakeServices(this.base);

  final String base;
  final events = <String>[];
  final paths = <String>{};
  final tasks = <String, WindowsTask>{};
  final xml = <String, String>{};
  List<WindowsProcess> running = [];
  List<WindowsProcess> monitors = [];
  bool ready = true;
  bool stopKills = true;

  /// Runner PIDs that outlive stopping the supervised broker.
  Set<int> survivors = {};
  bool inspectionFails = false;
  bool monitorInspectionFails = false;
  bool unregisterFails = false;
  bool startsOnRegistration = false;
  int processChecks = 0;
  int monitorChecks = 0;
  int? foreignOnProcessCheck;
  int? monitorOnProcessCheck;
  List<int>? installedAtStop;
  void Function()? onDisable;

  String get exe => '$base/Tuna/bin/tuna.exe';
  String get log => '$base/Tuna/service.log';

  void startSupervised() => this.running = [
    WindowsProcess(
      pid: 10,
      parent: 1,
      path: this.exe,
      commandLine: '"${this.exe}" supervise --log x --port 49783',
    ),
    WindowsProcess(
      pid: 11,
      parent: 10,
      path: this.exe,
      commandLine: '"${this.exe}" service --port 49783',
    ),
  ];

  @override
  Future<String> accountSid() async => sid;

  @override
  Future<List<WindowsProcess>> processes() async {
    if (this.inspectionFails) {
      throw const FileSystemException('Process inspection failed');
    }
    if (++this.processChecks == this.foreignOnProcessCheck) {
      this.running = [
        const WindowsProcess(pid: 40, parent: 5, path: r'C:\x\tuna.exe'),
      ];
    }
    return this.running;
  }

  @override
  Future<List<WindowsProcess>> monitorProcesses() async {
    if (this.monitorInspectionFails) {
      throw const FileSystemException('Monitor inspection failed');
    }
    if (++this.monitorChecks == this.monitorOnProcessCheck) {
      this.monitors = [
        const WindowsProcess(pid: 50, parent: 5, path: r'C:\x\TunaMonitor.exe'),
      ];
    }
    return this.monitors;
  }

  @override
  Future<WindowsTask?> task(String name) async => this.tasks[name];

  @override
  Future<void> registerTask(String name, String xml) async {
    this.events.add('register');
    this.xml[name] = xml;
    final command = RegExp('<Command>(.*)</Command>').firstMatch(xml)!;
    final arguments = RegExp('<Arguments>(.*)</Arguments>').firstMatch(xml)!;
    this.tasks[name] = WindowsTask(
      command: command.group(1)!,
      arguments: arguments.group(1)!.replaceAll('&quot;', '"'),
      actions: 1,
    );
    if (this.startsOnRegistration) {
      this.startSupervised();
      await this.reportReady();
    }
  }

  @override
  Future<void> setTaskEnabled(String name, {required bool enabled}) async {
    this.events.add(enabled ? 'enable' : 'disable');
    if (!enabled) this.onDisable?.call();
  }

  @override
  Future<void> startTask(String name) async {
    this.events.add('start');
    if (this.startsOnRegistration && this.running.isNotEmpty) return;
    this.startSupervised();
    await this.reportReady();
  }

  Future<void> reportReady() async {
    if (this.ready) {
      await File(this.log).parent.create(recursive: true);
      await File(this.log).writeAsString(
        'tuna: ready on 127.0.0.1:49783 with capacity 4\n',
        mode: FileMode.append,
      );
    }
  }

  @override
  Future<void> stopTask(String name) async {
    this.events.add('stop');
    final installed = File(this.exe);
    this.installedAtStop = await installed.exists()
        ? await installed.readAsBytes()
        : null;
    if (this.stopKills) {
      this.running = [
        for (final process in this.running)
          if (this.survivors.contains(process.pid)) process,
      ];
    }
  }

  @override
  Future<void> unregisterTask(String name) async {
    this.events.add('unregister');
    if (this.unregisterFails) {
      throw const FileSystemException('Unregister failed');
    }
    this.tasks.remove(name);
  }

  @override
  Future<bool> userPath(String directory, {required bool present}) async {
    this.events.add(present ? 'path+' : 'path-');
    return present ? this.paths.add(directory) : this.paths.remove(directory);
  }

  /// Start menu shortcuts by name: target and AppUserModelID.
  final shortcuts = <String, (String, String)>{};

  @override
  Future<String> startMenuShortcut(
    String name,
    String target,
    String appUserModelId, {
    String? directory,
  }) async {
    this.events.add('shortcut+');
    this.shortcuts[name] = (target, appUserModelId);
    return 'Programs\\$name.lnk';
  }

  @override
  Future<(ShortcutRemoval, String)> removeStartMenuShortcut(
    String name,
    String target, {
    String? directory,
  }) async {
    final path = 'Programs\\$name.lnk';
    final existing = this.shortcuts[name];
    if (existing == null) return (ShortcutRemoval.absent, path);
    if (existing.$1 != target) return (ShortcutRemoval.foreign, path);
    this.events.add('shortcut-');
    this.shortcuts.remove(name);
    return (ShortcutRemoval.removed, path);
  }

  @override
  Future<void> pause(Duration duration) async {}
}

void main() {
  late Directory temporary;
  late String root;
  late WindowsShell shell;
  late FakeServices services;
  late StringBuffer out;
  late StringBuffer err;

  DevContext context({String os = 'windows'}) => DevContext(
    root: root,
    os: os,
    dart: 'dart.exe',
    home: '${temporary.path}/home',
    localAppData: '${temporary.path}/local-app-data',
    shell: shell,
    windowsServices: services,
    out: out,
    err: err,
  );

  Future<int> dev(List<String> arguments, {String os = 'windows'}) =>
      runDev(arguments, context(os: os));

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('tuna_windows_');
    root = '${temporary.path}/checkout';
    await File('$root/apps/tuna/contract/health.go')
        .create(recursive: true)
        .then((file) => file.writeAsString(healthSource));
    shell = WindowsShell();
    services = FakeServices('${temporary.path}/local-app-data');
    out = StringBuffer();
    err = StringBuffer();
  });

  tearDown(() => temporary.delete(recursive: true));

  test(
    'Windows build produces x64 executables and does not run tests',
    () async {
      expect(await dev(['build', 'tuna']), 0, reason: '$err');
      expect(shell.calls.map((call) => call.take(2).join(' ')), [
        'go build',
        'go build',
      ]);
      expect(await File('$root/build/tuna/tuna.exe').exists(), isTrue);
      expect(
        await File('$root/build/tuna/${TunaApp.testBroker}.exe').exists(),
        isTrue,
      );
      expect(shell.environments, everyElement(containsPair('GOARCH', 'amd64')));
    },
  );

  test('Windows test uses Python and never builds', () async {
    expect(await dev(['test', 'all']), 0, reason: '$err');
    expect(shell.calls.map((call) => call.take(2).join(' ')), [
      'go test',
      'python $root/docs/model/check.py',
      'dotnet test',
      'go test',
      'dotnet test',
    ]);
    expect(shell.calls[1], contains('DescendantScanSafety'));
    expect(shell.calls[1], contains('QueuePriorityQuick'));
    expect(
      shell.calls.last,
      contains(
        '$root/apps/tuna-monitor-windows/tests/Tuna.Monitor.Core.Tests/Tuna.Monitor.Core.Tests.csproj',
      ),
    );
  });

  test('Windows installs the unchanged validated runner and monitor', () async {
    expect(await dev(['check', 'all']), 0, reason: '$err');
    final built = File('$root/build/tuna/tuna.exe');
    final local = '${temporary.path}/local-app-data';
    final installed = File('$local/Tuna/bin/tuna.exe');
    final monitor = '$local/Tuna/Monitor';
    expect(await dev(['install', 'all']), 0, reason: '$err');
    expect(await installed.readAsBytes(), await built.readAsBytes());
    expect(
      await File('$monitor/${WindowsMonitorApp.executable}').readAsBytes(),
      windowsExecutable(),
    );
    expect(
      await File('$monitor/runtimes/win-x64/native.dll').readAsString(),
      'native',
    );
    expect(
      await File('$local/Tuna/bin/tuna-test-broker.exe').exists(),
      isFalse,
    );
    expect(
      await File('$local/Tuna/bin/${WindowsMonitorApp.executable}').exists(),
      isFalse,
    );
    expect('$out', contains(r'Tuna\Monitor\TunaMonitor.exe'));
    expect('$out', isNot(contains('install not implemented')));
    expect(
      Directory('$local/Tuna').listSync().map((e) => e.path),
      everyElement(isNot(contains('.tuna-install-'))),
    );

    await built.writeAsBytes([...await built.readAsBytes(), 42]);
    expect(await dev(['install', 'all']), 1);
    expect('$err', contains('Artifacts changed'));
    expect(await installed.readAsBytes(), windowsExecutable());

    await built.writeAsBytes(windowsExecutable());
    await File('$root/build/monitor-windows/Tuna.Monitor.Core.dll')
        .writeAsString('changed');
    err.clear();
    expect(await dev(['install', 'all']), 1);
    expect('$err', contains('Artifacts changed'));
    expect(await File('$monitor/Tuna.Monitor.Core.dll').readAsString(), 'core');
  });

  test('Windows release installs and verifies the full monitor set', () async {
    expect(await dev(['check', 'all']), 0, reason: '$err');
    expect(
      await runReleaseInstaller(['install'], context()),
      0,
      reason: '$err',
    );
    final local = '${temporary.path}/local-app-data/Tuna';
    expect(
      await File('$local/Monitor/${WindowsMonitorApp.executable}')
          .readAsBytes(),
      windowsExecutable(),
    );
    await File('$root/build/monitor-windows/Tuna.Monitor.Core.dll')
        .writeAsString('tampered');
    expect(await runReleaseInstaller(['install'], context()), 1);
    expect('$err', contains('Artifacts changed'));
    expect(
      await File('$local/Monitor/Tuna.Monitor.Core.dll').readAsString(),
      'core',
    );
    expect(
      await runReleaseInstaller(['uninstall'], context()),
      0,
      reason: '$err',
    );
    expect(await Directory('$local/Monitor').exists(), isFalse);
    expect(await File('$local/bin/tuna.exe').exists(), isFalse);
  });

  test('Windows rejects a monitor that is not an x64 executable', () async {
    expect(await dev(['check', 'all']), 0, reason: '$err');
    await File('$root/build/monitor-windows/${WindowsMonitorApp.executable}')
        .writeAsBytes([0, 1, 2]);
    expect(await dev(['install', 'all']), 1);
    expect('$err', contains('Windows x64'));
    expect(
      await Directory('${temporary.path}/local-app-data/Tuna/Monitor').exists(),
      isFalse,
    );
  });

  test(
    'Windows refuses unsupervised tuna.exe and failed process inspection',
    () async {
      expect(await dev(['check', 'all']), 0, reason: '$err');
      services.running = [
        const WindowsProcess(
          pid: 20,
          parent: 5,
          path: r'C:\elsewhere\tuna.exe',
          commandLine: r'C:\elsewhere\tuna.exe -- go test ./...',
        ),
      ];
      expect(await dev(['install', 'all']), 1);
      expect('$err', contains('PIDs 20'));
      services.running = [];
      services.inspectionFails = true;
      expect(await dev(['install', 'all']), 1);
      expect('$err', contains('Process inspection failed'));
      expect(services.events, isEmpty);
      expect(
        await File('${temporary.path}/local-app-data/Tuna/bin/tuna.exe')
            .exists(),
        isFalse,
      );
      expect(
        await Directory('${temporary.path}/local-app-data/Tuna/Monitor')
            .exists(),
        isFalse,
      );
    },
  );

  test('install refuses a running monitor or failed inspection before stopping the broker', () async {
    expect(await dev(['check', 'all']), 0, reason: '$err');
    expect(await dev(['install', 'all']), 0, reason: '$err');
    services.events.clear();
    services.monitors = [
      const WindowsProcess(pid: 50, parent: 5, path: r'C:\x\TunaMonitor.exe'),
    ];
    expect(await dev(['install', 'all']), 1);
    expect('$err', contains('TunaMonitor.exe is running (PIDs 50)'));
    expect(services.events, isEmpty);
    expect(services.running, isNotEmpty);
    services.monitors = [];
    services.monitorInspectionFails = true;
    expect(await dev(['install', 'all']), 1);
    expect('$err', contains('Monitor inspection failed'));
    expect(services.events, isEmpty);
  });

  test(
    'install restores the broker if the monitor starts during shutdown',
    () async {
      expect(await dev(['check', 'all']), 0, reason: '$err');
      expect(await dev(['install', 'all']), 0, reason: '$err');
      services.events.clear();
      services.monitorOnProcessCheck = services.monitorChecks + 2;
      expect(await dev(['install', 'all']), 1);
      expect('$err', contains('TunaMonitor.exe is running (PIDs 50)'));
      expect(services.events, ['disable', 'stop', 'enable', 'start']);
      expect(services.running, isNotEmpty);
    },
  );

  group('Windows uninstall', () {
    String state() => '${temporary.path}/local-app-data/Tuna';
    String runner() => '${state()}/bin/tuna.exe';

    Future<void> write(String path, String contents) async {
      final file = File(path);
      await file.create(recursive: true);
      await file.writeAsString(contents);
    }

    test('removes only the installed runner and is idempotent', () async {
      await write(runner(), 'runner');
      await write('${runner()}.previous', 'backup');
      await write('${state()}/broker.db', 'data');
      await write('${state()}/broker.lock', 'lock');
      await write('${state()}/service.log', 'log');
      await write('${state()}/bin/other.exe', 'other');
      expect(await dev(['uninstall', 'all']), 0, reason: '$err');
      expect(await File(runner()).exists(), isFalse);
      for (final entry in [
        '${runner()}.previous',
        '${state()}/broker.db',
        '${state()}/broker.lock',
        '${state()}/service.log',
        '${state()}/bin/other.exe',
      ]) {
        expect(await File(entry).exists(), isTrue, reason: entry);
      }
      expect('$out', contains('Preserved'));
      expect('$out', contains('Already absent: monitor'));
      expect(await dev(['uninstall', 'all']), 0, reason: '$err');
      expect('$out', contains('not installed'));
      expect(shell.calls, isEmpty);
    });

    test('removes a verified monitor and keeps its siblings', () async {
      final monitor = '${state()}/Monitor';
      await write('$monitor/${WindowsMonitorApp.executable}', 'exe');
      await write('$monitor/Tuna.Monitor.Core.dll', 'core');
      await write('${state()}/broker.db', 'data');
      expect(await dev(['uninstall', 'all']), 0, reason: '$err');
      expect(await Directory(monitor).exists(), isFalse);
      expect(await File('${state()}/broker.db').exists(), isTrue);
      expect('$out', contains('monitor ($monitor)'));
      expect(
        Directory(state()).listSync().map((e) => e.path),
        everyElement(isNot(contains('.tuna-uninstall-'))),
      );
    });

    test('refuses a monitor directory that is not Tuna Monitor', () async {
      await write(runner(), 'runner');
      final monitor = '${state()}/Monitor';
      await write('$monitor/${WindowsMonitorApp.executable}', 'exe');
      expect(await dev(['uninstall', 'all']), 1);
      expect('$err', contains('is not Tuna Monitor'));
      expect(await File(runner()).readAsString(), 'runner');
      expect(
        await File('$monitor/${WindowsMonitorApp.executable}').exists(),
        isTrue,
      );
    });

    test(
      'uninstall refuses a running monitor without stopping the broker',
      () async {
        expect(await dev(['check', 'all']), 0, reason: '$err');
        expect(await dev(['install', 'all']), 0, reason: '$err');
        services.events.clear();
        services.monitors = [
          const WindowsProcess(
            pid: 50,
            parent: 5,
            path: r'C:\x\TunaMonitor.exe',
          ),
        ];
        expect(await dev(['uninstall', 'all']), 1);
        expect('$err', contains('TunaMonitor.exe is running (PIDs 50)'));
        expect(services.events, isEmpty);
        expect(services.running, isNotEmpty);
        expect(await File(runner()).exists(), isTrue);
        expect(await Directory('${state()}/Monitor').exists(), isTrue);
      },
    );

    test(
      'uninstall restores the broker if the monitor starts during shutdown',
      () async {
        expect(await dev(['check', 'all']), 0, reason: '$err');
        expect(await dev(['install', 'all']), 0, reason: '$err');
        services.events.clear();
        services.monitorOnProcessCheck = services.monitorChecks + 2;
        expect(await dev(['uninstall', 'all']), 1);
        expect('$err', contains('TunaMonitor.exe is running (PIDs 50)'));
        expect(services.events, ['disable', 'stop', 'enable', 'start']);
        expect(services.running, isNotEmpty);
        expect(await File(runner()).exists(), isTrue);
        expect(await Directory('${state()}/Monitor').exists(), isTrue);
      },
    );

    test(
      'refuses running processes, inspection failures and a late start',
      () async {
        await write(runner(), 'runner');
        services.running = [
          const WindowsProcess(pid: 20, parent: 5, path: r'C:\x\tuna.exe'),
        ];
        expect(await dev(['uninstall', 'all']), 1);
        expect('$err', contains('PIDs 20'));
        services.running = [];
        services.inspectionFails = true;
        expect(await dev(['uninstall', 'all']), 1);
        expect('$err', contains('Process inspection failed'));
        services.inspectionFails = false;
        services.foreignOnProcessCheck = services.processChecks + 2;
        expect(await dev(['uninstall', 'all']), 1);
        expect('$err', contains('PIDs 40'));
        expect(await File(runner()).readAsString(), 'runner');
        expect(services.events, isEmpty);
        expect(shell.calls, isEmpty);
      },
    );

    test('refuses a logon task that runs something else', () async {
      await write(runner(), 'runner');
      services.tasks[taskName] = const WindowsTask(
        command: r'C:\other\tuna.exe',
        arguments: 'supervise --log x',
        actions: 1,
      );
      expect(await dev(['uninstall', 'all']), 1);
      expect('$err', contains('does not run'));
      expect(await File(runner()).readAsString(), 'runner');
      expect(services.events, isEmpty);
    });

    test('restores the runner, PATH and task when removal fails', () async {
      expect(await dev(['check', 'all']), 0, reason: '$err');
      expect(await dev(['install', 'all']), 0, reason: '$err');
      services.events.clear();
      services.unregisterFails = true;
      expect(await dev(['uninstall', 'all']), 1);
      expect('$err', contains('Unregister failed'));
      expect(services.events, [
        'disable',
        'stop',
        'path-',
        'unregister',
        'path+',
        'enable',
        'start',
      ]);
      expect(await File(runner()).exists(), isTrue);
      expect(services.paths, hasLength(1));
      expect(services.tasks, contains(taskName));
      expect(services.running, isNotEmpty);
    });

    test('refuses recovery artifacts without removing the runner', () async {
      await write(runner(), 'runner');
      final recovery = Directory('${state()}/bin/.tuna-install-recovery');
      await recovery.create();
      expect(await dev(['uninstall', 'all']), 1);
      expect('$err', contains('Recovery artifacts'));
      expect(await File(runner()).readAsString(), 'runner');
      expect(await recovery.exists(), isTrue);
    });

    test('does not report a staged runner as already absent', () async {
      await write('${state()}/bin/.tuna-uninstall-recovery/tuna.exe', 'runner');
      expect(await dev(['uninstall', 'all']), 1);
      expect('$err', contains('Recovery artifacts'));
      expect(
        await File('${state()}/bin/.tuna-uninstall-recovery/tuna.exe')
            .readAsString(),
        'runner',
      );
    });

    test('refuses a non-regular runner destination', () async {
      await Directory(runner()).create(recursive: true);
      expect(await dev(['uninstall', 'all']), 1);
      expect('$err', contains('non-regular'));
      expect(await Directory(runner()).exists(), isTrue);
    });

    test('rejects missing and relative LOCALAPPDATA', () async {
      for (final location in [null, 'relative']) {
        final context = DevContext(
          root: root,
          os: 'windows',
          dart: 'dart.exe',
          localAppData: location,
          shell: shell,
          out: out,
          err: err,
        );
        expect(
          await runDev(['uninstall', 'all'], context),
          unavailableExitCode,
        );
      }
      expect('$err', contains('absolute'));
    });
  });

  test(
    'Windows fresh install registers, starts and waits for the broker',
    () async {
      expect(await dev(['check', 'all']), 0, reason: '$err');
      expect(await dev(['install', 'all']), 0, reason: '$err');
      expect(services.events, [
        'path+',
        'register',
        'enable',
        'start',
        'shortcut+',
      ]);
      expect(services.paths, [
        '${temporary.path}\\local-app-data\\Tuna\\bin'.replaceAll('/', '\\'),
      ]);
      final xml = services.xml[taskName]!;
      expect(
        xml,
        contains('<Command>${services.exe.replaceAll('/', '\\')}</Command>'),
      );
      expect(xml, contains('<UserId>$sid</UserId>'));
      expect('$out', contains('Broker ready on 127.0.0.1:49783'));
      expect('$out', contains('to the user PATH'));
    },
  );

  test(
    'Windows install keeps one Start menu shortcut and uninstall removes it',
    () async {
      final monitor =
          '${temporary.path}/local-app-data/Tuna/Monitor/'
          '${WindowsMonitorApp.executable}';
      services.shortcuts[windowsMonitorShortcut] = (r'C:\stale.exe', 'old');
      expect(await dev(['check', 'all']), 0, reason: '$err');
      expect(await dev(['install', 'all']), 0, reason: '$err');
      expect(await dev(['install', 'all']), 0, reason: '$err');
      expect(services.shortcuts, {
        windowsMonitorShortcut: (monitor, windowsMonitorAppUserModelId),
      });
      expect('$out', contains('Installed the Start menu shortcut'));

      services.shortcuts['Other'] = (r'C:\other.exe', 'x');
      expect(await dev(['uninstall', 'all']), 0, reason: '$err');
      expect(services.shortcuts.keys, ['Other']);
      expect('$out', contains('Removed the Start menu shortcut'));
    },
  );

  test(
    'Windows uninstall keeps a shortcut that launches something else',
    () async {
      services.shortcuts[windowsMonitorShortcut] = (r'C:\other.exe', 'x');
      expect(await dev(['uninstall', 'all']), 0, reason: '$err');
      expect(services.shortcuts, contains(windowsMonitorShortcut));
      expect('$out', contains('Kept the Start menu shortcut'));
    },
  );

  test('Start menu shortcut ID matches the monitor runtime ID', () async {
    var repo = Directory.current;
    while (!await File('${repo.path}/flake.nix').exists()) {
      repo = repo.parent;
    }
    final program = await File(
      '${repo.path}/apps/tuna-monitor-windows/src/Tuna.Monitor/Program.cs',
    ).readAsString();
    expect(
      program,
      contains(
        'SetCurrentProcessExplicitAppUserModelID("$windowsMonitorAppUserModelId")',
      ),
    );
  });

  test(
    'PowerShell creates, replaces and removes a Start menu shortcut',
    () async {
      const services = PowerShellWindowsServices(ProcessShell());
      final directory = '${temporary.path}/Programs';
      final target = Platform.resolvedExecutable;
      final path = await services.startMenuShortcut(
        'Tuna Test',
        r'C:\stale.exe',
        'stale',
        directory: directory,
      );
      expect(
        await services.startMenuShortcut(
          'Tuna Test',
          target,
          windowsMonitorAppUserModelId,
          directory: directory,
        ),
        path,
      );
      expect(Directory(directory).listSync().map((e) => e.path), hasLength(1));
      final read = await Process.run('powershell.exe', [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        "\$f = (New-Object -ComObject Shell.Application).NameSpace("
            "'${directory.replaceAll('/', '\\')}').ParseName('Tuna Test.lnk'); "
            "\$f.ExtendedProperty('System.AppUserModel.ID'); "
            "(New-Object -ComObject WScript.Shell).CreateShortcut(\$f.Path).TargetPath",
      ]);
      expect((read.stdout as String).trim().split(RegExp(r'\r?\n')), [
        windowsMonitorAppUserModelId,
        target,
      ], reason: '${read.stderr}');
      expect(
        await services.removeStartMenuShortcut(
          'Tuna Test',
          r'C:\other.exe',
          directory: directory,
        ),
        (ShortcutRemoval.foreign, path),
      );
      expect(
        await services.removeStartMenuShortcut(
          'Tuna Test',
          target,
          directory: directory,
        ),
        (ShortcutRemoval.removed, path),
      );
      expect(
        await services.removeStartMenuShortcut(
          'Tuna Test',
          target,
          directory: directory,
        ),
        (ShortcutRemoval.absent, path),
      );
      expect(Directory(directory).listSync(), isEmpty);
    },
    skip: !Platform.isWindows ? 'requires Windows PowerShell' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('Windows accepts readiness during task registration', () async {
    expect(await dev(['check', 'all']), 0, reason: '$err');
    services.startsOnRegistration = true;
    expect(await dev(['install', 'all']), 0, reason: '$err');
    expect('$out', contains('Broker ready on 127.0.0.1:49783'));
  });

  test('Windows upgrade stops the supervised broker only before the swap', () async {
    expect(await dev(['check', 'all']), 0, reason: '$err');
    expect(await dev(['install', 'all']), 0, reason: '$err');
    final installed = File(services.exe);
    final previous = await installed.readAsBytes();
    final built = File('$root/build/tuna/tuna.exe');
    await built.writeAsBytes([...await built.readAsBytes(), 7]);
    expect(await dev(['check', 'all']), 0, reason: '$err');
    services.events.clear();
    out.clear();
    expect(await dev(['install', 'all']), 0, reason: '$err');
    // The existing task is kept, the PATH is unchanged and the broker restarts.
    expect(services.events, [
      'disable',
      'stop',
      'path+',
      'enable',
      'start',
      'shortcut+',
    ]);
    expect(services.installedAtStop, previous);
    expect(await installed.readAsBytes(), await built.readAsBytes());
    expect('$out', isNot(contains('to the user PATH')));
  });

  test(
    'Windows swaps a quiescent maintenance broker while runners wait',
    () async {
      expect(await dev(['check', 'all']), 0, reason: '$err');
      expect(await dev(['install', 'all']), 0, reason: '$err');
      final installed = File(services.exe);
      final previous = await installed.readAsBytes();
      final built = File('$root/build/tuna/tuna.exe');
      await built.writeAsBytes([...await built.readAsBytes(), 7]);
      expect(await dev(['check', 'all']), 0, reason: '$err');
      final bin = installed.parent.path;
      await File('$bin/.tuna-retired-1-tuna.exe').writeAsString('retired');
      services.running = [
        ...services.running,
        WindowsProcess(
          pid: 120,
          parent: 5,
          path: services.exe,
          commandLine: '"${services.exe}" --port 49783 -- make',
        ),
      ];
      services.survivors = {120};
      services.events.clear();
      shell.brokerStatus = _draining;
      expect(await dev(['install', 'all']), 1);
      expect('$err', contains('PIDs 120'));
      expect(services.events, isEmpty);

      shell.brokerStatus = _maintenance;
      shell.protocol = (executable) =>
          executable == services.exe ? (1, 1) : (2, 2);
      err.clear();
      expect(await dev(['install', 'all']), 1);
      expect('$err', contains('drain'));
      expect(services.events, isEmpty);
      expect(await installed.readAsBytes(), previous);

      shell.protocol = (_) => (2, 2);
      out.clear();
      expect(await dev(['install', 'all']), 0, reason: '$err');
      expect(services.events, [
        'disable',
        'stop',
        'path+',
        'enable',
        'start',
        'shortcut+',
      ]);
      expect(await installed.readAsBytes(), await built.readAsBytes());
      expect('$out', contains('tuna maintenance end'));
      expect(
        Directory(bin).listSync().map((entry) => entry.path),
        everyElement(isNot(matches(r'\.tuna-(install|retired)-'))),
      );
    },
  );

  test('Windows restarts the previous broker when it does not stop', () async {
    expect(await dev(['check', 'all']), 0, reason: '$err');
    expect(await dev(['install', 'all']), 0, reason: '$err');
    final previous = await File(services.exe).readAsBytes();
    final built = File('$root/build/tuna/tuna.exe');
    await built.writeAsBytes([...await built.readAsBytes(), 7]);
    expect(await dev(['check', 'all']), 0, reason: '$err');
    services.events.clear();
    services.stopKills = false;
    expect(await dev(['install', 'all']), 1);
    expect('$err', contains('did not exit'));
    expect(services.events, ['disable', 'stop', 'enable', 'start']);
    expect(await File(services.exe).readAsBytes(), previous);
  });

  test(
    'Windows disables a stopped task before replacing its executable',
    () async {
      expect(await dev(['check', 'all']), 0, reason: '$err');
      expect(await dev(['install', 'all']), 0, reason: '$err');
      services.running = [];
      services.events.clear();
      expect(await dev(['install', 'all']), 0, reason: '$err');
      expect(services.events, [
        'disable',
        'path+',
        'enable',
        'start',
        'shortcut+',
      ]);

      services.running = [];
      services.events.clear();
      services.tasks[taskName] = WindowsTask(
        command: services.exe,
        arguments: 'supervise --log x',
        actions: 1,
        enabled: false,
      );
      services.onDisable = () => services.running = [
        const WindowsProcess(pid: 30, parent: 5, path: r'C:\x\tuna.exe'),
      ];
      expect(await dev(['install', 'all']), 1);
      expect('$err', contains('PIDs 30'));
      // A deliberately disabled task stays disabled when installation fails.
      expect(services.events, ['disable']);
    },
  );

  test('Windows refuses a logon task that runs something else', () async {
    expect(await dev(['check', 'all']), 0, reason: '$err');
    services.tasks[taskName] = const WindowsTask(
      command: r'C:\other\tuna.exe',
      arguments: 'supervise --log x',
      actions: 1,
    );
    expect(await dev(['install', 'all']), 1);
    expect('$err', contains('does not run'));
    expect(services.events, isEmpty);
    expect(await File(services.exe).exists(), isFalse);
  });

  test('Windows reports a broker that never becomes ready', () async {
    expect(await dev(['check', 'all']), 0, reason: '$err');
    services.ready = false;
    expect(await dev(['install', 'all']), 1);
    expect('$err', contains('did not report readiness'));
    expect('$err', contains('service.log'));
    expect(await File(services.exe).exists(), isTrue);
  });

  test(
    'Windows uninstall removes the task, PATH entry and executable',
    () async {
      expect(await dev(['check', 'all']), 0, reason: '$err');
      expect(await dev(['install', 'all']), 0, reason: '$err');
      services.events.clear();
      expect(await dev(['uninstall', 'all']), 0, reason: '$err');
      expect(services.events, [
        'disable',
        'stop',
        'path-',
        'unregister',
        'shortcut-',
      ]);
      expect(services.tasks, isEmpty);
      expect(services.paths, isEmpty);
      expect(await File(services.exe).exists(), isFalse);
      expect(await File(services.log).exists(), isTrue);
      expect('$out', contains('removed logon task $taskName'));

      services.events.clear();
      expect(await dev(['uninstall', 'all']), 0, reason: '$err');
      expect(services.events, isEmpty);
      expect('$out', contains('not installed'));
    },
  );

  test('Windows uninstall removes a task left without its runner', () async {
    services.tasks[taskName] = WindowsTask(
      command: services.exe,
      arguments: 'supervise --log x',
      actions: 1,
    );
    expect(await dev(['uninstall', 'all']), 0, reason: '$err');
    expect(services.events, ['disable', 'path-', 'unregister']);
    expect(services.tasks, isEmpty);
  });

  test('Windows task XML keeps the broker running indefinitely', () {
    final xml = renderWindowsTask(
      sid: sid,
      executable: r'C:/Users/A & B/AppData/Local/Tuna/bin/tuna.exe',
      log: r'C:\Users\A & B\AppData\Local\Tuna\service.log',
    );
    expect(
      xml,
      contains(
        r'<Command>C:\Users\A &amp; B\AppData\Local\Tuna\bin\tuna.exe</Command>',
      ),
    );
    expect(
      xml,
      contains(
        '<Arguments>supervise --log &quot;C:\\Users\\A &amp; B\\AppData\\'
        'Local\\Tuna\\service.log&quot; --port 49783</Arguments>',
      ),
    );
    for (final setting in [
      '<ExecutionTimeLimit>PT0S</ExecutionTimeLimit>',
      '<MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>',
      '<Interval>PT1M</Interval>',
      '<LogonType>InteractiveToken</LogonType>',
      '<RunLevel>LeastPrivilege</RunLevel>',
      '<DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>',
      '<StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>',
    ]) {
      expect(xml, contains(setting));
    }
    expect(
      () => renderWindowsTask(
        sid: sid,
        executable: r'C:\t.exe',
        log: r'C:\a"b\service.log',
      ),
      throwsFormatException,
    );
    expect(
      () => renderWindowsTask(sid: 'x', executable: 'a', log: 'b'),
      throwsFormatException,
    );
  });

  test('Windows task schedules recovery immediately after installation', () {
    final before = DateTime.now().toUtc();
    final xml = renderWindowsTask(
      sid: sid,
      executable: r'C:\Tuna\bin\tuna.exe',
      log: r'C:\Tuna\service.log',
    );
    final after = DateTime.now().toUtc();
    final trigger = RegExp(r'<TimeTrigger>([\s\S]*?)</TimeTrigger>')
        .firstMatch(xml);
    expect(trigger, isNotNull);
    final body = trigger!.group(1)!;
    expect(body, contains('<Interval>PT1M</Interval>'));
    expect(body, isNot(contains('<Duration>')));
    final boundary = RegExp(r'<StartBoundary>([^<]+)</StartBoundary>')
        .firstMatch(body);
    expect(boundary, isNotNull);
    final start = DateTime.parse(boundary!.group(1)!);
    expect(start.isAfter(before), isTrue);
    expect(start.isAfter(after.add(const Duration(minutes: 1))), isFalse);
    expect(
      xml,
      contains('<MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>'),
    );
  });

  test(
    'PowerShell services inspect this account without changing anything',
    () async {
      const services = PowerShellWindowsServices(ProcessShell());
      expect(await services.accountSid(), startsWith('S-1-5-'));
      expect(await services.task('$windowsTaskPrefix-absent-test'), isNull);
      for (final process in await services.processes()) {
        expect(process.pid, greaterThan(0));
      }
      for (final process in await services.monitorProcesses()) {
        expect(process.pid, greaterThan(0));
      }
    },
    skip: !Platform.isWindows ? 'requires Windows PowerShell' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'PowerShell monitor inspection selects the monitor and surfaces errors',
    () async {
      final selected = PowerShellWindowsServices(
        TaskInspectionShell(r'''
function Get-CimInstance {
  [CmdletBinding()] param([Parameter(Position=0)][string]$ClassName, [string]$Filter)
  if ($ClassName -ne 'Win32_Process') { throw "unexpected class: $ClassName" }
  if ($Filter -ne "Name='TunaMonitor.exe'") { throw "unexpected filter: $Filter" }
  [pscustomobject]@{ ProcessId = 50; ParentProcessId = 5; ExecutablePath = 'C:\TunaMonitor.exe'; CommandLine = 'TunaMonitor.exe' }
}
'''),
      );
      final monitors = await selected.monitorProcesses();
      expect(monitors.map((process) => process.pid), [50]);

      final denied = PowerShellWindowsServices(
        TaskInspectionShell(
          "function Get-CimInstance { [CmdletBinding()] "
          "param([Parameter(Position=0)][string]\$ClassName, [string]\$Filter) "
          "Write-Error -Category PermissionDenied 'synthetic access denied' }",
        ),
      );
      await expectLater(
        denied.monitorProcesses(),
        throwsA(
          isA<FileSystemException>().having(
            (error) => error.message,
            'message',
            contains('synthetic access denied'),
          ),
        ),
      );
    },
    skip: !Platform.isWindows ? 'requires Windows PowerShell' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'PowerShell task inspection reports errors instead of a missing task',
    () async {
      final services = PowerShellWindowsServices(
        TaskInspectionShell(
          "function Get-ScheduledTask { [CmdletBinding()] "
          "param([string]\$TaskPath, [string]\$TaskName) "
          "Write-Error -Category PermissionDenied 'synthetic access denied' }",
        ),
      );
      await expectLater(
        services.task(taskName),
        throwsA(
          isA<FileSystemException>().having(
            (error) => error.message,
            'message',
            contains('synthetic access denied'),
          ),
        ),
      );
    },
    skip: !Platform.isWindows ? 'requires Windows PowerShell' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'PowerShell task inspection selects only the named root task',
    () async {
      final services = PowerShellWindowsServices(
        TaskInspectionShell('''
function Get-ScheduledTask {
  [CmdletBinding()] param()
  [pscustomobject]@{ TaskPath = '\\other\\'; TaskName = '$taskName'; Actions = @(); Settings = @{ Enabled = \$false } }
  [pscustomobject]@{ TaskPath = '\\'; TaskName = 'another'; Actions = @(); Settings = @{ Enabled = \$false } }
  [pscustomobject]@{ TaskPath = '\\'; TaskName = '$taskName'; Actions = @(@{ Execute = 'tuna.exe'; Arguments = 'supervise --log x' }); Settings = @{ Enabled = \$true } }
}
'''),
      );
      final task = await services.task(taskName);
      expect(task, isNotNull);
      expect(task!.command, 'tuna.exe');
      expect(task.arguments, 'supervise --log x');
      expect(task.actions, 1);
      expect(task.enabled, isTrue);
    },
    skip: !Platform.isWindows ? 'requires Windows PowerShell' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('PowerShell task controls address the scheduler root', () async {
    final recorder = ScriptRecorder();
    final services = PowerShellWindowsServices(recorder);
    await services.registerTask(taskName, '<Task/>');
    await services.setTaskEnabled(taskName, enabled: false);
    await services.setTaskEnabled(taskName, enabled: true);
    await services.startTask(taskName);
    await services.stopTask(taskName);
    await services.unregisterTask(taskName);

    expect(recorder.scripts, everyElement(contains(r"-TaskPath '\'")));
  });

  test(
    'PowerShell scripts that change state parse without running',
    () async {
      final recorder = ScriptRecorder();
      final services = PowerShellWindowsServices(recorder);
      await services.registerTask(taskName, '<Task/>');
      await services.setTaskEnabled(taskName, enabled: false);
      await services.setTaskEnabled(taskName, enabled: true);
      await services.startTask(taskName);
      await services.stopTask(taskName);
      await services.unregisterTask(taskName);
      expect(await services.userPath(r"C:\it's\bin", present: true), isTrue);
      await services.userPath(r'C:\bin', present: false);
      await services.startMenuShortcut(
        windowsMonitorShortcut,
        r"C:\it's\TunaMonitor.exe",
        windowsMonitorAppUserModelId,
      );
      final encoded = recorder.scripts
          .map((script) => "'${base64Encode(utf8.encode(script))}'")
          .join(',');
      final parsed = await Process.run('powershell.exe', [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        'foreach (\$s in @($encoded)) { \$errors = \$null; '
            '[void][Management.Automation.Language.Parser]::ParseInput('
            '[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(\$s)), '
            '[ref]\$null, [ref]\$errors); if (\$errors) { \$errors | Out-String; '
            'exit 1 } }; exit 0',
      ]);
      expect(parsed.exitCode, 0, reason: '${parsed.stdout}${parsed.stderr}');
      expect(recorder.scripts, hasLength(9));
    },
    skip: !Platform.isWindows ? 'requires Windows PowerShell' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'Windows rejects a non-x64 executable before issuing a receipt',
    () async {
      shell.invalidExecutable = true;
      expect(await dev(['check', 'all']), 1);
      expect('$err', contains('Windows x64'));
      expect(await File('$root/build/validated-apps.json').exists(), isFalse);
    },
  );

  test('Windows hashes native executables with certutil', () async {
    shell.useNativeHash = true;
    expect(await dev(['check', 'all']), 0, reason: '$err');
    expect(await dev(['install', 'all']), 0, reason: '$err');
    await File('$root/build/tuna/tuna.exe')
        .writeAsBytes([...windowsExecutable(), 1]);
    expect(await dev(['install', 'all']), 1);
    expect('$err', contains('Artifacts changed'));
  }, skip: !Platform.isWindows ? 'requires Windows certutil' : false);
}
