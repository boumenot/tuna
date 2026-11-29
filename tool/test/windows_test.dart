import 'dart:io';

import 'package:test/test.dart';
import 'package:tuna_tool/dev.dart';

class WindowsShell implements Shell {
  final calls = <List<String>>[];
  final captured = <List<String>>[];
  final environments = <Map<String, String>?>[];
  bool running = false;
  bool invalidExecutable = false;
  bool processProbeFails = false;
  bool taskPresent = false;
  bool taskProbeFails = false;
  int taskChecks = 0;
  int? registerOnTaskCheck;
  int processChecks = 0;
  int? startOnProcessCheck;
  bool useNativeHash = false;

  @override
  Future<int> fileMode(String path) async => (await File(path).stat()).mode;

  @override
  Future<ProcessResult> capture(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  }) async {
    this.captured.add([executable, ...arguments]);
    if (executable == 'powershell.exe') {
      if (arguments.last.contains('Get-ScheduledTask')) {
        this.taskChecks++;
        return ProcessResult(
          0,
          this.taskProbeFails
              ? 2
              : (this.taskPresent || this.taskChecks == this.registerOnTaskCheck
                    ? 0
                    : 1),
          '',
          this.taskProbeFails ? 'Task inspection failed' : '',
        );
      }
      this.processChecks++;
      return ProcessResult(
        0,
        this.processProbeFails
            ? 2
            : (this.running || this.processChecks == this.startOnProcessCheck
                  ? 0
                  : 1),
        '',
        this.processProbeFails ? 'Process inspection failed' : '',
      );
    }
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
      await File('$output/${WindowsMonitorApp.executable}').create();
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

void main() {
  late Directory temporary;
  late String root;
  late WindowsShell shell;
  late StringBuffer out;
  late StringBuffer err;

  Future<int> dev(List<String> arguments) => runDev(
    arguments,
    DevContext(
      root: root,
      os: 'windows',
      dart: 'dart.exe',
      home: '${temporary.path}/home',
      localAppData: '${temporary.path}/local-app-data',
      shell: shell,
      out: out,
      err: err,
    ),
  );

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('tuna_windows_');
    root = '${temporary.path}/checkout';
    await Directory(root).create(recursive: true);
    shell = WindowsShell();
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

  test('Windows installs only the unchanged validated runner', () async {
    expect(await dev(['check', 'all']), 0, reason: '$err');
    final built = File('$root/build/tuna/tuna.exe');
    final installed = File(
      '${temporary.path}/local-app-data/Tuna/bin/tuna.exe',
    );
    expect(
      await File('$root/build/monitor-windows/TunaMonitor.exe').exists(),
      isTrue,
    );
    expect(await dev(['install', 'all']), 0, reason: '$err');
    expect(await installed.readAsBytes(), await built.readAsBytes());
    expect(
      await File(
        '${temporary.path}/local-app-data/Tuna/bin/tuna-test-broker.exe',
      ).exists(),
      isFalse,
    );
    expect(
      await File('${temporary.path}/local-app-data/Tuna/bin/TunaMonitor.exe')
          .exists(),
      isFalse,
    );

    await built.writeAsBytes([...await built.readAsBytes(), 42]);
    expect(await dev(['install', 'all']), 1);
    expect('$err', contains('Artifacts changed'));
    expect(await installed.readAsBytes(), windowsExecutable());
  });

  test(
    'Windows refuses a running runner and failed process inspection',
    () async {
      expect(await dev(['check', 'all']), 0, reason: '$err');
      shell.running = true;
      expect(await dev(['install', 'all']), 1);
      expect('$err', contains('tuna.exe is running'));
      shell.running = false;
      shell.processProbeFails = true;
      expect(await dev(['install', 'all']), 1);
      expect('$err', contains('Cannot determine'));
      expect(
        await File('${temporary.path}/local-app-data/Tuna/bin/tuna.exe')
            .exists(),
        isFalse,
      );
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
      expect('$out', contains('PATH'));
      expect(await dev(['uninstall', 'all']), 0, reason: '$err');
      expect('$out', contains('not installed'));
      expect(shell.calls, isEmpty);
    });

    test(
      'refuses running processes, inspection failures and a late start',
      () async {
        await write(runner(), 'runner');
        shell.running = true;
        expect(await dev(['uninstall', 'all']), 1);
        shell.running = false;
        shell.processProbeFails = true;
        expect(await dev(['uninstall', 'all']), 1);
        shell.processProbeFails = false;
        shell.startOnProcessCheck = shell.processChecks + 2;
        expect(await dev(['uninstall', 'all']), 1);
        expect(await File(runner()).readAsString(), 'runner');
        expect('$err', contains('tuna.exe is running'));
        expect('$err', contains('Cannot determine'));
        expect(shell.calls, isEmpty);
      },
    );

    test('refuses a prior supervision task or failed inspection', () async {
      await write(runner(), 'runner');
      shell.taskPresent = true;
      expect(await dev(['uninstall', 'all']), 1);
      shell.taskPresent = false;
      shell.taskProbeFails = true;
      expect(await dev(['uninstall', 'all']), 1);
      shell.taskProbeFails = false;
      shell.registerOnTaskCheck = shell.taskChecks + 2;
      expect(await dev(['uninstall', 'all']), 1);
      expect(await File(runner()).readAsString(), 'runner');
      expect('$err', contains('task'));
      expect(shell.calls, isEmpty);
    });

    test('native task inspection executes read-only', () async {
      await write(runner(), 'runner');
      expect(await dev(['uninstall', 'all']), 0, reason: '$err');
      final probe = shell.captured.firstWhere(
        (call) => call.last.contains('Get-ScheduledTask'),
      );
      final result = await Process.run(probe.first, probe.sublist(1));
      expect(
        result.exitCode,
        anyOf(0, 1),
        reason: '${result.stdout}\n${result.stderr}',
      );
    }, skip: !Platform.isWindows ? 'requires Windows Task Scheduler' : false);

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
