import 'dart:convert';
import 'dart:io';

import 'package:tuna_tool/dev.dart';
import 'package:test/test.dart';

const testServiceVersion = '9.9.9-dev.1';
const testCommit = '0123456789abcdef0123456789abcdef01234567';
ProcessResult? fakeBuildGit(
  String executable,
  List<String> arguments, {
  String status = '',
}) {
  if (executable != 'git') return null;
  if (arguments.contains('rev-parse'))
    return ProcessResult(0, 0, '$testCommit\n', '');
  if (arguments.contains('status')) return ProcessResult(0, 0, status, '');
  return null;
}

const healthSource =
    'package contract\n\nconst (\n\tServiceVersion = "$testServiceVersion"\n)\n';
const monitorPlist =
    '<plist><dict>'
    '<key>CFBundleIdentifier</key><string>com.boumenot.tuna-monitor</string>'
    '<key>CFBundleShortVersionString</key>\n<string>0.1</string>'
    '<key>TunaCommit</key><string>unknown</string>'
    '</dict></plist>';

const _maintenance =
    '{"queueMode":"QUEUE_MODE_MAINTENANCE","maintenanceQuiescent":true}';
const _draining =
    '{"queueMode":"QUEUE_MODE_MAINTENANCE","maintenanceQuiescent":false}';

class FakeShell implements Shell {
  final calls = <List<String>>[];
  final environments = <Map<String, String>?>[];
  final directories = <String?>[];
  final failing = <String>{};
  final failingArguments = <String>{};
  final running = <String>{};
  final captured = <List<String>>[];
  void Function(List<String>)? onCapture;
  bool invalidNative = false;
  int? probeExitCode;
  int launchctlExitCode = 113;
  int? modeOverride;

  /// Whether launchd has the broker job; `bootout` unloads and `bootstrap`
  /// loads it, and bootstrapping a loaded job fails as launchd does.
  bool agentLoaded = true;

  /// `launchctl print` calls after `bootout` that still report the job while
  /// launchd tears it down.
  int unloadLag = 0;
  int _unloading = 0;

  /// The installed broker's `status --json` output, or null when unreachable.
  String? brokerStatus;

  int? Function(String executable) schema = (_) => 7;

  (int, int)? Function(String executable) protocol = (_) => (2, 2);
  String serviceVersion = testServiceVersion;
  String gitStatus = '';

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
        schema == null
            ? ''
            : '{"schema_version":$schema$protocols,"service_version":"${this.serviceVersion}"}',
        '',
      );
    }
    throw StateError('Unexpected tuna command: $arguments');
  }

  @override
  Future<int> fileMode(String path) async =>
      this.modeOverride ??
      (Platform.isWindows ? 0x1ed : (await File(path).stat()).mode);

  @override
  Future<ProcessResult> capture(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  }) async {
    final call = [executable.split('/').last, ...arguments];
    this.captured.add(call);
    this.onCapture?.call(call);
    final git = fakeBuildGit(executable, arguments, status: this.gitStatus);
    if (git != null) return git;
    final tuna = this.tuna(executable, arguments);
    if (tuna != null) return tuna;
    if (call.first == 'pgrep') {
      return ProcessResult(
        0,
        this.probeExitCode ?? (this.running.contains(arguments.last) ? 0 : 1),
        '',
        '',
      );
    }
    if (call.first == 'launchctl') {
      switch (arguments.first) {
        case 'bootout' when this.launchctlExitCode == 0:
          this.agentLoaded = false;
          this._unloading = this.unloadLag;
        case 'print' when !this.agentLoaded:
          if (this._unloading == 0) return ProcessResult(0, 113, '', '');
          this._unloading--;
        case 'bootstrap' when this.agentLoaded || this._unloading > 0:
          return ProcessResult(
            0,
            5,
            '',
            'Bootstrap failed: 5: Input/output error',
          );
        case 'bootstrap' when this.launchctlExitCode == 0:
          this.agentLoaded = true;
      }
      return ProcessResult(0, this.launchctlExitCode, '', '');
    }
    if (Platform.isWindows && call.first == 'id') {
      return ProcessResult(0, 0, '501', '');
    }
    if (!Platform.isMacOS &&
        call.first == 'plutil' &&
        arguments.first == '-extract') {
      final contents = await File(arguments.last).readAsString();
      final key = arguments[1];
      String? value;
      if (key.startsWith('ProgramArguments.')) {
        final array = RegExp(
          r'<key>ProgramArguments</key><array>(.*?)</array>',
          dotAll: true,
        ).firstMatch(contents)?.group(1);
        final values = RegExp(
          r'<string>(.*?)</string>',
          dotAll: true,
        ).allMatches(array ?? '').map((match) => match.group(1)).toList();
        final index = int.parse(key.split('.').last);
        if (index < values.length) value = values[index];
      } else {
        value = RegExp(
          '<key>${RegExp.escape(key)}</key><string>(.*?)</string>',
          dotAll: true,
        ).firstMatch(contents)?.group(1);
      }
      return ProcessResult(0, value == null ? 1 : 0, value ?? '', '');
    }
    if (call.first == 'file') {
      return ProcessResult(
        0,
        0,
        this.invalidNative ? 'ASCII text' : 'Mach-O 64-bit executable arm64',
        '',
      );
    }
    if (call.first == 'shasum' && Platform.isWindows) {
      final bytes = await File(arguments.last).readAsBytes();
      final digest = bytes.fold<int>(
        0,
        (value, byte) => (value * 31 + byte) & 0x7fffffff,
      );
      return ProcessResult(
        0,
        0,
        '${digest.toRadixString(16).padLeft(64, '0')}  ${arguments.last}',
        '',
      );
    }
    return const ProcessShell().capture(
      executable,
      arguments,
      workingDirectory: workingDirectory,
    );
  }

  @override
  Future<int> run(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
  }) async {
    final call = [executable.split('/').last, ...arguments];
    this.calls.add(call);
    this.environments.add(environment);
    this.directories.add(workingDirectory);
    final key = call.take(2).join(' ');
    if (this.failing.contains(key) ||
        call.any(this.failingArguments.contains)) {
      return 3;
    }
    if (key == 'go build') {
      await File(arguments[3]).writeAsString('tuna');
      if (!Platform.isWindows) {
        await const ProcessShell().run('chmod', ['755', arguments[3]]);
      }
    }
    if (key == 'dotnet publish') {
      final output = arguments[arguments.indexOf('-o') + 1];
      await File('$output/${WindowsMonitorApp.executable}')
          .create(recursive: true);
    }
    if (call.first == 'chmod' && !Platform.isWindows)
      return const ProcessShell().run(executable, arguments);
    return 0;
  }

  List<String> get steps => [
    for (final call in this.calls) call.take(2).join(' '),
  ];
}

class ExtraMacApp extends App {
  const ExtraMacApp();

  @override
  String get name => 'extra-mac-app';
  @override
  String get description => 'Another installable macOS application';
  @override
  Set<String> get hosts => {'macos'};
  @override
  Future<int> build(DevContext context) async => 0;
  @override
  Future<int> test(DevContext context) async => 0;
}

void main() {
  late Directory temporary;
  late String root;
  late FakeShell shell;
  late StringBuffer out;
  late StringBuffer err;

  DevContext context(
    String os, {
    String? releaseVersion,
    String? releaseCommit,
  }) => DevContext(
    root: root,
    os: os,
    dart: '/sdk/bin/dart',
    home: '${temporary.path}/home',
    shell: shell,
    out: out,
    err: err,
    pause: (_) async {},
    releaseVersion: releaseVersion,
    releaseCommit: releaseCommit,
  );

  Future<int> dev(List<String> arguments, {String os = 'macos'}) =>
      runDev(arguments, context(os));

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('tuna_dev_');
    root = '${temporary.path}/checkout';
    await File('$root/apps/tuna/contract/health.go')
        .create(recursive: true)
        .then((file) => file.writeAsString(healthSource));
    shell = FakeShell();
    out = StringBuffer();
    err = StringBuffer();
  });

  tearDown(() => temporary.delete(recursive: true));

  group('checkout commands', () {
    test(
      'setup dry run reports the native plan without running tools',
      () async {
        expect(await dev(['setup', '--dry-run'], os: 'windows'), 0);
        expect('$out', contains('tool/check-windows-toolchain.ps1'));
        expect('$out', contains('--enforce-lockfile'));
        expect(shell.calls, isEmpty);
      },
    );

    test(
      'setup stops before pub get if the toolchain does not match',
      () async {
        shell.failingArguments.add('tool/check-host-toolchain.sh');
        expect(await dev(['setup']), 3);
        expect('$err', contains('tool/check-host-toolchain.sh'));
        expect(shell.steps, isNot(contains('dart pub')));
      },
    );

    test('fmt rejects unknown flags before editing files', () async {
      expect(await dev(['fmt', '--unknown']), usageExitCode);
      expect('$err', contains('fmt --help'));
      expect(shell.calls, isEmpty);
    });

    group('shell tools', () {
      const script = 'example.sh';

      setUp(() async {
        final git = const ProcessShell();
        expect(await git.run('git', ['init', '-q'], workingDirectory: root), 0);
        await File('$root/$script').writeAsString('#!/bin/sh\n');
        expect(
          await git.run('git', [
            '-c',
            'core.autocrlf=false',
            'add',
            '--',
            script,
          ], workingDirectory: root),
          0,
        );
      });

      for (final command in ['gates', 'fmt']) {
        test('$command works on Windows without shell tools', () async {
          shell.failingArguments.addAll(['shellcheck', 'shfmt']);
          expect(await dev([command], os: 'windows'), 0, reason: '$err');
          expect(shell.steps, contains('dotnet format'));
        });

        test(
          '$command still processes tracked shell scripts on Unix',
          () async {
            expect(await dev([command], os: 'linux'), 0, reason: '$err');
            expect(shell.calls.where((call) => call.first == 'shellcheck'), [
              if (command == 'gates')
                ['shellcheck', '--severity=style', script],
            ]);
            expect(shell.calls.where((call) => call.first == 'shfmt'), [
              ['shfmt', command == 'gates' ? '-d' : '-w', script],
            ]);
          },
        );
      }
    });

    group('Swift formatting', () {
      const selected = 'Selected File.swift';
      const other = 'Other.swift';
      const generated =
          'packages/tuna-contract-swift/Sources/TunaContract/tuna.pb.swift';

      setUp(() async {
        final git = const ProcessShell();
        expect(
          (await git.capture('git', [
            'init',
            '-q',
          ], workingDirectory: root)).exitCode,
          0,
        );
        for (final path in [selected, other, generated]) {
          final file = File('$root/$path');
          await file.create(recursive: true);
          await file.writeAsString('struct Example {}\n');
        }
        expect(
          (await git.capture('git', [
            'add',
            '--',
            selected,
            other,
            generated,
          ], workingDirectory: root)).exitCode,
          0,
        );
      });

      test(
        'default formatting on macOS includes handwritten Swift only',
        () async {
          expect(await dev(['fmt', '--dry-run'], os: 'macos'), 0);
          expect(
            (jsonDecode('$out') as List).where((step) => step[0] == 'swift'),
            [
              ['swift', 'format', '--in-place', '--', other, selected],
            ],
          );
        },
      );

      test('default formatting elsewhere omits Swift', () async {
        for (final os in ['linux', 'windows']) {
          out.clear();
          expect(await dev(['fmt', '--dry-run'], os: os), 0);
          expect('$out', isNot(contains('"swift"')));
        }
      });

      test('gates do not check Swift formatting', () async {
        expect(await dev(['gates'], os: 'macos'), 0);
        expect(shell.steps, contains('shfmt -d'));
        expect(shell.steps, isNot(contains('swift format')));
      });

      test('explicit formatting includes only the named Swift files', () async {
        expect(await dev(['fmt', '--dry-run', '--swift', selected]), 0);
        expect(jsonDecode('$out'), [
          ['swift', 'format', '--in-place', '--', selected],
        ]);
      });

      test('rejects generated Swift before formatting any files', () async {
        expect(
          await dev(['fmt', '--swift', selected, generated]),
          usageExitCode,
        );
        expect('$err', contains(generated));
        expect(shell.calls, isEmpty);
      });

      test('explicit Swift formatting is unavailable on Windows', () async {
        expect(
          await dev(['fmt', '--swift', selected], os: 'windows'),
          unavailableExitCode,
        );
        expect('$err', contains('macOS'));
        expect(shell.calls, isEmpty);
      });
    });
  });

  group('targets', () {
    test('a validated release version reaches both Go builds and Go tests', () async {
      const version = '7.8.9-rc.2';
      expect(
        await runDev([
          'check',
          'tuna',
        ], context('linux', releaseVersion: version)),
        0,
      );
      final calls = shell.calls.where((call) => call.first == 'go');
      expect(calls, hasLength(3));
      for (final call in calls) {
        expect(
          call,
          containsAllInOrder([
            '-ldflags',
            '-X github.com/boumenot/tuna/apps/tuna/contract.ServiceVersion=$version+0123456789ab',
          ]),
        );
      }
    });

    test('development builds mark dirty snapshots in the full version', () async {
      shell.gitStatus = ' M docs/design.md\n';
      expect(await dev(['build', 'tuna'], os: 'linux'), 0);
      expect(
        shell.calls.first,
        contains(
          '-X github.com/boumenot/tuna/apps/tuna/contract.ServiceVersion=$testServiceVersion+0123456789ab.dirty',
        ),
      );
    });

    test('an invalid stamp fails before starting a compiler', () async {
      expect(
        await runDev([
          'build',
          'tuna',
        ], context('linux', releaseVersion: '1.2.3-dev')),
        1,
      );
      expect(shell.calls, isEmpty);
      expect('$err', contains('not publishable'));
    });

    test('refuses a release stamp from a different checkout commit', () async {
      expect(
        await runDev([
          'build',
          'tuna',
        ], context('linux', releaseVersion: '1.2.3', releaseCommit: 'f' * 40)),
        1,
      );
      expect(shell.calls, isEmpty);
      expect('$err', contains('does not match release commit'));
    });

    test('refuses a release stamp from a dirty checkout', () async {
      shell.gitStatus = '?? untracked.txt\n';
      expect(
        await runDev(
          ['build', 'tuna'],
          context('linux', releaseVersion: '1.2.3', releaseCommit: testCommit),
        ),
        1,
      );
      expect(shell.calls, isEmpty);
      expect('$err', contains('requires a clean checkout'));
    });

    test(
      'packaging rejects a stale runner despite a successful version command',
      () async {
        const version = '7.8.9-rc.2+0123456789ab';
        const stale = '7.8.9-rc.2+123456789abc';
        const binary = '/staged/tuna';
        shell.serviceVersion = stale;
        await expectLater(
          verifyPackagedTunaVersion(context('linux'), binary, version),
          throwsA(
            isA<ReleaseException>().having(
              (error) => error.message,
              'message',
              contains('$binary reports version $stale, expected $version'),
            ),
          ),
        );
        shell.serviceVersion = version;
        await verifyPackagedTunaVersion(context('linux'), binary, version);
        expect(shell.captured, everyElement(['tuna', 'version', '--json']));
      },
    );

    test('Go builds and tests disable automatic toolchain downloads', () async {
      expect(await dev(['check', 'tuna'], os: 'windows'), 0);
      for (var index = 0; index < shell.calls.length; index++) {
        if (shell.calls[index].first == 'go') {
          expect(shell.environments[index]?['GOTOOLCHAIN'], 'local');
        }
      }
      expect(shell.environments.first?['GOOS'], 'windows');
      expect(shell.environments.first?['GOARCH'], 'amd64');

      shell.calls.clear();
      shell.environments.clear();
      expect(await dev(['test', 'tuna-contract-dotnet'], os: 'windows'), 0);
      expect(shell.environments.last, {
        'TUNA_TEST_DOTNET': '1',
        'GOTOOLCHAIN': 'local',
      });
    });

    test('check runs build and test and reports each failure', () async {
      shell.failing.add('go build');
      expect(await dev(['check', 'tuna']), 1);
      expect(shell.steps, [
        'go build',
        'go test',
        'python3 $root/docs/model/check.py',
      ]);
      expect('$err', contains('Failed: build tuna (exit 3)'));
      expect('$err', isNot(contains('test tuna')));
    });

    test('all selects implemented applications for the host', () async {
      expect(await dev(['test', 'all'], os: 'linux'), 0);
      expect(shell.steps, ['go test', 'python3 $root/docs/model/check.py']);
      shell.calls.clear();

      expect(await dev(['test', 'all']), 0);
      expect(shell.steps, [
        'go test',
        'python3 $root/docs/model/check.py',
        'swift test',
        'dotnet test',
        'go test',
        'swift test',
      ]);
      expect(shell.calls[2].last, '$root/packages/tuna-contract-swift');
      expect(shell.calls[2], contains(SwiftContractApp.resolvedOnly));
      expect(shell.calls.last.last, '$root/apps/tuna-monitor-macos');
    });

    test('dotnet contract restores locked pins and probes the Go server', () async {
      expect(await dev(['check', 'tuna-contract-dotnet'], os: 'windows'), 0);
      expect(shell.steps, ['dotnet build', 'dotnet test', 'go test']);
      expect(shell.calls[0], [
        'dotnet',
        'build',
        '$root/packages/tuna-contract-dotnet/src/Tuna.Contract/Tuna.Contract.csproj',
        DotnetContractApp.lockedRestore,
        '-p:Version=$testServiceVersion',
        '-p:InformationalVersion=$testServiceVersion+0123456789ab',
        '-p:IncludeSourceRevisionInInformationalVersion=false',
      ]);
      expect(shell.calls[1], contains(DotnetContractApp.lockedRestore));
      expect(shell.directories.take(2), [root, root]);
      expect(shell.calls[2], contains(r'^TestDotnetGRPCCompatibility$'));
      expect(shell.directories[2], '$root/apps/tuna');
      expect(shell.environments[2], {
        'TUNA_TEST_DOTNET': '1',
        'GOTOOLCHAIN': 'local',
      });

      shell.calls.clear();
      shell.failing.add('dotnet test');
      expect(await dev(['test', 'tuna-contract-dotnet']), 1);
      expect(shell.steps, ['dotnet test']);
      expect('$err', contains('test tuna-contract-dotnet (exit 3)'));
    });

    test('windows monitor publishes locked output and keeps it on failure', () async {
      final target = '$root/build/monitor-windows';
      expect(await dev(['check', 'monitor-windows'], os: 'windows'), 0);
      expect(shell.steps, ['dotnet publish', 'dotnet test']);
      expect(shell.calls[0], contains(DotnetContractApp.lockedRestore));
      expect(shell.calls[0], contains('-p:Version=$testServiceVersion'));
      expect(
        shell.calls[0][2],
        '$root/apps/tuna-monitor-windows/src/Tuna.Monitor/Tuna.Monitor.csproj',
      );
      expect(shell.calls[1], [
        'dotnet',
        'test',
        '$root/apps/tuna-monitor-windows/tests/Tuna.Monitor.Core.Tests/Tuna.Monitor.Core.Tests.csproj',
        DotnetContractApp.lockedRestore,
        '-p:Version=$testServiceVersion',
        '-p:InformationalVersion=$testServiceVersion+0123456789ab',
        '-p:IncludeSourceRevisionInInformationalVersion=false',
      ]);
      expect(
        await File('$target/${WindowsMonitorApp.executable}').exists(),
        isTrue,
      );
      expect(
        Directory('$root/build').listSync().map((entry) => entry.path),
        isNot(contains(contains('.staging-'))),
      );

      shell.calls.clear();
      shell.failing.add('dotnet publish');
      expect(await dev(['build', 'monitor-windows'], os: 'windows'), 1);
      expect(
        await File('$target/${WindowsMonitorApp.executable}').exists(),
        isTrue,
      );
      expect(await dev(['build', 'monitor-windows']), unavailableExitCode);
      expect('$err', contains('monitor-windows is not supported on macos'));
      expect(
        await dev(['install', 'monitor-windows'], os: 'windows'),
        unavailableExitCode,
      );
      expect('$err', contains('Use install all to keep matching'));
    });

    test(
      'tuna test runs the bounded lifecycle models and surfaces failure',
      () async {
        expect(await dev(['test', 'tuna']), 0);
        expect(shell.steps, ['go test', 'python3 $root/docs/model/check.py']);
        expect(
          shell.calls.last,
          containsAll([
            'BackfillScenarioSafety',
            'RecoveryAdmissionSafety',
            'NoWaitLaunchSafety',
            'NoWaitLaunch',
            'VolatileFence',
            'QueuePriorityBadHistory',
            'QueuePriorityBadJob',
            'QueuePriorityBadTarget',
          ]),
        );
        expect(shell.calls.last, contains('DescendantScanSafety'));
        expect(shell.calls.last, contains('DescendantScanNoBarrier'));
        expect(shell.calls.last, contains('DescendantScanUnstable'));
        expect(shell.calls.last, contains('RunnerFinishSafety'));
        expect(shell.calls.last, contains('RunnerFinishBlocking'));
        expect(shell.calls.last, contains('RunnerFinishDropped'));
        expect(
          shell.calls.last,
          containsAll([
            'RunnerExitSafety',
            'RunnerExitFailureSafety',
            'RunnerExitOldRule',
            'RunnerExitNoBarrier',
            'RunnerExitCleanRelease',
            'RunnerExitDeathTakeover',
          ]),
        );
        expect(
          shell.calls.last,
          containsAll([
            'MonitorDelivery',
            'MonitorLoss',
            'MonitorRestart',
            'MonitorStorage',
            'MonitorGap',
            'MonitorUnknownSafe',
            'MonitorEmptySafe',
            'MonitorStaleLive',
            'MonitorStaleMode',
            'MonitorUnknownMode',
            'MonitorBlindReplay',
            'MonitorUnknownEvent',
            'MonitorEmptyFirst',
            'MonitorReplayReached',
            'MonitorGapReached',
            'SSEReplaySafety',
            'SSEReplayFair',
            'SSEReplayOldEpoch',
            'SSEReplayReached',
            'FinishedHistorySafe',
            'FinishedHistoryNoFence',
            'FinishedHistoryAhead',
            'StorageInitializationSafe',
            'StorageInitializationNoRetry',
            'StorageInitializationRetryReached',
            '--timeout',
          ]),
        );
        expect(
          shell.calls.last,
          containsAll([
            'WindowsSafety',
            'WindowsReopenKill',
            'WindowsUncheckedKill',
            'WindowsLateAssign',
            'WindowsNoKillOnClose',
            'WindowsBrokerOnlyHandle',
            'WindowsByName',
            'WindowsSkipJob',
            'WindowsDeniedExit',
            'WindowsDyingFork',
            'WindowsJobRelease',
            'WindowsFallbackRelease',
            'LinuxSafety',
            'LinuxReopenKill',
            'LinuxUncheckedKill',
            'LinuxSameTick',
            'LinuxLatePlace',
            'LinuxRunnerInCgroup',
            'LinuxUnverifiedPath',
            'LinuxSkipCgroup',
            'LinuxFalseExit',
            'LinuxMemberEscape',
            'LinuxCgroupRelease',
            'LinuxFallbackRelease',
            'LinuxFallbackSurvivor',
            'ProcessBootSafety',
            'ProcessBootUnknown',
            'ProcessBootDenied',
            'ProcessBootRebootWitness',
            'ProcessBootStaleWitness',
            'ReleasePublicationSafe',
            'ReleasePublicationNoVerify',
            'ReleasePublicationReplaceFinal',
            'ReleasePublicationNoPublishedCheck',
            'ReleasePublicationStagingPublished',
            'ReleasePublicationPublishedReached',
            'ReleasePublicationReplacedReached',
            'MaintenanceUpgradeSafe',
            'MaintenanceUpgradeSameSchema',
            'MaintenanceUpgradeForceStart',
            'MaintenanceUpgradeRollbackRestart',
            'MaintenanceUpgradeSwapReached',
            'MaintenanceUpgradeExpiryNoGuard',
            'MaintenanceUpgradeExpiryReached',
          ]),
        );

        shell.calls.clear();
        shell.failing.add('python3 $root/docs/model/check.py');
        expect(await dev(['test', 'tuna']), 1);
        expect('$err', contains('Failed: test tuna (exit 3)'));

        shell.calls.clear();
        shell.failing.add('go test');
        expect(await dev(['test', 'tuna']), 1);
        expect(shell.steps, ['go test']);
      },
    );

    test(
      'tuna coverage writes the profile, then reports against the floor',
      () async {
        final profile = '$root/build/coverage/tuna.out';
        await File(profile).create(recursive: true);
        expect(await dev(['coverage', 'tuna']), 0, reason: '$err');
        expect(shell.steps, ['go test', 'go run']);
        expect(
          shell.calls.first,
          containsAllInOrder([
            '-covermode=atomic',
            '-coverpkg=./...',
            '-coverprofile=$profile',
            './...',
          ]),
        );
        expect(shell.calls.last, [
          'go',
          'run',
          './tools/covercheck',
          '-profile',
          profile,
          '-report',
        ]);
        expect(shell.directories, everyElement('$root/apps/tuna'));
        expect(
          await File(profile).exists(),
          isFalse,
          reason: 'a stale profile must not be checked',
        );

        shell.calls.clear();
        shell.failing.add('go run');
        expect(await dev(['coverage', 'tuna']), 3);

        shell.calls.clear();
        shell.failing.add('go test');
        expect(await dev(['coverage', 'tuna']), 3);
        expect(shell.steps, ['go test']);

        shell.calls.clear();
        expect(await dev(['coverage', 'monitor-macos']), usageExitCode);
        expect('$err', contains('Coverage is measured only for tuna'));
        expect(shell.calls, isEmpty);
      },
    );

    test('tuna builds atomically', () async {
      expect(await dev(['build', 'tuna']), 0, reason: '$err');
      expect(shell.steps, ['go build', 'go build']);
      expect(shell.calls.first, isNot(contains('-tags')));
      expect(
        shell.calls.last,
        containsAllInOrder(['-tags', TunaApp.testBrokerTag]),
      );
      expect(await File('$root/build/tuna/tuna').readAsString(), 'tuna');
      expect(
        await File('$root/build/tuna/${TunaApp.testBroker}').exists(),
        isTrue,
      );
      expect(await Directory('$root/build/tuna').list().length, 2);

      shell.failing.add('go build');
      await File('$root/build/tuna/tuna').writeAsString('previous');
      expect(await dev(['build', 'tuna']), isNot(0));
      expect(await File('$root/build/tuna/tuna').readAsString(), 'previous');
      expect(await Directory('$root/build/tuna').list().length, 2);
    });

    test('a failed test broker build keeps both previous binaries', () async {
      final output = Directory('$root/build/tuna');
      await output.create(recursive: true);
      final production = File('${output.path}/tuna');
      final broker = File('${output.path}/${TunaApp.testBroker}');
      await production.writeAsString('previous tuna');
      await broker.writeAsString('previous test broker');
      shell.failingArguments.add(TunaApp.testBrokerTag);

      expect(await dev(['build', 'tuna']), isNot(0));
      expect(await production.readAsString(), 'previous tuna');
      expect(await broker.readAsString(), 'previous test broker');
      expect(await output.list().length, 2);
      expect('$err', contains('existing executables were not replaced'));
    });

    test('the monitor builds a signed bundle from pinned versions', () async {
      final package = '$root/apps/tuna-monitor-macos';
      await File('$package/.build/release/TunaMonitor').create(recursive: true);
      await File('$package/Info.plist').writeAsString(monitorPlist);
      expect(await dev(['build', 'tuna-monitor-macos']), 0, reason: '$err');
      expect(shell.steps, ['swift build', 'chmod 755', 'codesign --force']);
      expect(shell.calls.first, contains(SwiftContractApp.resolvedOnly));
      final bundle = '$root/build/tuna-monitor-macos/Tuna Monitor.app';
      expect(
        await File('$bundle/Contents/Info.plist').readAsString(),
        monitorPlist
            .replaceFirst('0.1', testServiceVersion)
            .replaceFirst('unknown', testCommit),
      );
      expect(await File('$bundle/Contents/MacOS/TunaMonitor').exists(), isTrue);
      expect(
        await Directory('$root/build/tuna-monitor-macos').list().length,
        1,
        reason: 'no staging directories remain',
      );
    });

    test('the monitor refuses a bundle it cannot stamp', () async {
      final package = '$root/apps/tuna-monitor-macos';
      await File('$package/.build/release/TunaMonitor').create(recursive: true);
      await File('$package/Info.plist').writeAsString('plist');
      final bundle = File(
        '$root/build/tuna-monitor-macos/Tuna Monitor.app/Contents/Info.plist',
      );
      await bundle.create(recursive: true);
      await bundle.writeAsString('previous');
      expect(await dev(['build', 'tuna-monitor-macos']), 1);
      expect('$err', contains('CFBundleShortVersionString'));
      expect(shell.steps, ['swift build']);
      expect(await bundle.readAsString(), 'previous');
    });

    test('the monitor tests a built tuna when available', () async {
      expect(await dev(['test', 'tuna-monitor-macos']), 0);
      expect(shell.environments.single, isNull);
      expect('$out', contains('Skipping the broker integration test'));

      // A production broker would take the account's real singleton lock.
      await File('$root/build/tuna/tuna').create(recursive: true);
      shell.environments.clear();
      expect(await dev(['test', 'tuna-monitor-macos']), 0);
      expect(shell.environments.single, isNull);

      final broker = '$root/build/tuna/${TunaApp.testBroker}';
      await File(broker).create(recursive: true);
      shell.environments.clear();
      expect(await dev(['test', 'tuna-monitor-macos']), 0);
      expect(shell.steps.last, 'swift test');
      expect(shell.calls.last, contains(SwiftContractApp.resolvedOnly));
      expect(shell.environments.single, {'TUNA_MONITOR_TEST_TUNA': broker});
    });

    test('unknown, future and unsupported targets fail clearly', () async {
      expect(await dev(['build', 'nope']), usageExitCode);
      expect('$err', contains('Unknown application: nope'));
      expect(await dev(['build', 'monitor-linux']), unavailableExitCode);
      expect('$err', contains('monitor-linux is not implemented yet'));
      expect(
        await dev(['build', 'tuna-monitor-macos'], os: 'linux'),
        unavailableExitCode,
      );
      expect('$err', contains('not supported on linux'));
      expect(await dev(['install', 'tuna']), unavailableExitCode);
      expect(await dev(['version']), usageExitCode);
      expect(await dev(['build']), usageExitCode);
      expect(shell.calls, isEmpty);
    });

    test('list distinguishes implemented, unsupported and future', () async {
      expect(await dev(['list'], os: 'linux'), 0);
      expect('$out', contains(RegExp(r'tuna +implemented - ')));
      expect(
        '$out',
        contains(
          RegExp(r'tuna-monitor-macos +implemented, unsupported on linux'),
        ),
      );
      expect('$out', contains(RegExp(r'monitor-linux +future')));
    });
  });

  group('installation', () {
    Future<void> checkedApps() async {
      final package = '$root/apps/tuna-monitor-macos';
      await File('$package/.build/release/TunaMonitor').create(recursive: true);
      await File('$package/Info.plist').writeAsString(monitorPlist);
      expect(await dev(['check', 'all']), 0, reason: '$err');
      shell.calls.clear();
      shell.captured.clear();
    }

    String installedTuna() => '${temporary.path}/home/.local/bin/tuna';
    String installedMonitor() =>
        '${temporary.path}/home/Applications/Tuna Monitor.app/Contents/MacOS/TunaMonitor';

    test(
      'all requires a successful aggregate check before installation',
      () async {
        expect(await dev(['install', 'all']), isNot(0));
        expect('$err', contains('check all'));
        expect(shell.calls, isEmpty);
      },
    );

    test(
      'aggregate check includes every host target and integration broker',
      () async {
        await checkedApps();
        expect('$out', contains('==> build tuna'));
        expect('$out', contains('==> test tuna'));
        expect('$out', contains('==> build tuna-contract-swift'));
        expect('$out', contains('==> test tuna-contract-swift'));
        expect('$out', contains('==> build tuna-contract-dotnet'));
        expect('$out', contains('==> test tuna-contract-dotnet'));
        expect('$out', contains('==> build tuna-monitor-macos'));
        expect('$out', contains('==> test tuna-monitor-macos'));
        expect(shell.environments.whereType<Map<String, String>>().last, {
          'TUNA_MONITOR_TEST_TUNA': '$root/build/tuna/${TunaApp.testBroker}',
        });
        expect(
          '$out',
          contains('Skipping monitor-windows: unsupported on macos'),
        );
        expect('$out', contains('Skipping monitor-linux: not implemented'));
      },
    );

    test(
      'first installation deploys both checked apps but not the test broker',
      () async {
        await checkedApps();
        expect(await dev(['install', 'all']), 0, reason: '$err');
        expect(await File(installedTuna()).readAsString(), 'tuna');
        expect(await File(installedMonitor()).exists(), isTrue);
        expect(await shell.fileMode(installedTuna()) & 0x49, 0x49);
        expect(
          await File('${temporary.path}/home/.local/bin/tuna-test-broker')
              .exists(),
          isFalse,
        );
        expect(shell.steps, [
          'plutil -lint',
          'codesign --verify',
          'plutil -lint',
          'codesign --verify',
        ]);
        expect(
          '$out',
          contains('No services, processes, data or login settings changed'),
        );
      },
    );

    test('uninstall then reinstall retains the macOS agent options', () async {
      await checkedApps();
      expect(await dev(['install', 'all']), 0, reason: '$err');
      final agent = File(
        '${temporary.path}/home/Library/LaunchAgents/com.github.boumenot.tuna.plist',
      );
      final configuration =
          '<plist><dict>'
          '<key>Label</key><string>com.github.boumenot.tuna</string>'
          '<key>ProgramArguments</key><array>'
          '<string>${installedTuna()}</string><string>service</string>'
          '<string>--port</string><string>49784</string>'
          '<string>--capacity</string><string>4</string>'
          '</array></dict></plist>';
      await agent.create(recursive: true);
      await agent.writeAsString(configuration);
      expect(
        await runReleaseInstaller(['uninstall'], context('macos')),
        0,
        reason: '$err',
      );
      expect(await File(installedTuna()).exists(), isFalse);
      expect(await agent.readAsString(), configuration);
      expect(
        await runReleaseInstaller(['install'], context('macos')),
        0,
        reason: '$err',
      );
      expect(await File(installedTuna()).readAsString(), 'tuna');
      expect(await File(installedMonitor()).exists(), isTrue);
      expect(await agent.readAsString(), configuration);
      expect(
        shell.captured.where(
          (call) =>
              call.first == 'launchctl' &&
              (call.contains('bootout') || call.contains('bootstrap')),
        ),
        isEmpty,
        reason: 'service stop/start remains explicit',
      );
    });

    test('a quiescent maintenance broker is swapped while runners wait', () async {
      await checkedApps();
      expect(await dev(['install', 'all']), 0);
      await File(installedTuna()).writeAsString('old runner');
      final plist = File(
        '${temporary.path}/home/Library/LaunchAgents/com.github.boumenot.tuna.plist',
      );
      await plist.create(recursive: true);
      final bin = '${temporary.path}/home/.local/bin';
      await File('$bin/.tuna-retired-1-tuna').writeAsString('retired');
      shell.running.add('tuna');
      shell.launchctlExitCode = 0;
      shell.brokerStatus = _maintenance;
      shell.protocol = (executable) =>
          executable == installedTuna() ? (2, 2) : (1, 3);
      shell.onCapture = (call) {
        if (call.first != 'launchctl') return;
        if (call[1] == 'bootout') shell.brokerStatus = null;
        if (call[1] == 'bootstrap') shell.brokerStatus = _maintenance;
      };
      out.clear();
      expect(await dev(['install', 'all']), 0, reason: '$err');
      expect(await File(installedTuna()).readAsString(), 'tuna');
      expect(
        shell.captured
            .where((call) => call.first == 'launchctl')
            .map((call) => call[1]),
        ['print', 'bootout', 'print', 'print', 'bootstrap'],
      );
      expect('$out', contains('Broker ready on 127.0.0.1:49783'));
      expect('$out', contains('tuna maintenance end'));
      expect(
        Directory(bin).listSync().map((entry) => entry.path),
        everyElement(isNot(matches(r'\.tuna-(install|retired)-'))),
      );
    });

    group('a booted-out broker that closes its port before exiting', () {
      const brokerPattern = r'(^|/)tuna (service|supervise)( |$)';
      late File plist;

      setUp(() async {
        await checkedApps();
        expect(await dev(['install', 'all']), 0);
        await File(installedTuna()).writeAsString('old runner');
        await File(installedMonitor()).writeAsString('old monitor');
        plist = File(
          '${temporary.path}/home/Library/LaunchAgents/com.github.boumenot.tuna.plist',
        );
        await plist.create(recursive: true);
        shell.running.add('tuna');
        shell.launchctlExitCode = 0;
        shell.brokerStatus = _maintenance;
        shell.protocol = (_) => (1, 1);
        shell.unloadLag = 2;
        shell.captured.clear();
        out.clear();
        err.clear();
      });

      /// Closes the port at `bootout`, keeps the process for [exitAfter]
      /// broker process probes (forever when null) and answers again once
      /// bootstrapped.
      void broker({int? exitAfter, void Function(List<String>)? also}) {
        var probes = 0;
        shell.onCapture = (call) {
          also?.call(call);
          if (call.first == 'launchctl' && call[1] == 'bootout') {
            shell.brokerStatus = null;
            shell.running.add(brokerPattern);
          }
          if (call.first == 'pgrep' &&
              call.last == brokerPattern &&
              shell.running.contains(brokerPattern) &&
              exitAfter != null &&
              ++probes > exitAfter) {
            shell.running.remove(brokerPattern);
          }
          if (call.first == 'launchctl' && call[1] == 'bootstrap') {
            expect(shell.running, isNot(contains(brokerPattern)));
            shell.brokerStatus = _maintenance;
          }
        };
      }

      List<String> verbs() => [
        for (final call in shell.captured)
          if (call.first == 'launchctl') call[1],
      ];

      test('is awaited before the swap and the bootstrap', () async {
        broker(exitAfter: 3);
        expect(await dev(['install', 'all']), 0, reason: '$err');
        expect(await File(installedTuna()).readAsString(), 'tuna');
        expect('$out', contains('Broker ready on 127.0.0.1:49783'));
        expect(verbs().where((verb) => verb == 'bootstrap'), hasLength(1));
        expect(verbs().last, 'bootstrap');
      });

      test(
        'that never exits fails with a clear error and no bootstrap',
        () async {
          broker();
          expect(await dev(['install', 'all']), 1);
          expect(
            '$err',
            contains('The previous broker process is still running'),
          );
          expect('$err', contains('launchctl bootstrap gui/'));
          expect(verbs(), isNot(contains('bootstrap')));
          expect(await File(installedTuna()).readAsString(), 'old runner');
          expect(await File(installedMonitor()).readAsString(), 'old monitor');
        },
      );

      test('is restarted by rollback after a failed swap', () async {
        broker(
          exitAfter: 3,
          also: (call) {
            if (call.first != 'launchctl' || call[1] != 'bootout') return;
            final staging = Directory('${temporary.path}/home/Applications')
                .listSync()
                .whereType<Directory>()
                .singleWhere(
                  (entry) => entry.path
                      .split(RegExp(r'[/\\]'))
                      .last
                      .startsWith('.tuna-install-'),
                );
            Directory('${staging.path}/Tuna Monitor.app')
                .deleteSync(recursive: true);
          },
        );
        expect(await dev(['install', 'all']), 1);
        expect('$err', contains('Restarted the previous broker LaunchAgent'));
        expect('$err', isNot(contains('Cannot restart')));
        expect(verbs().last, 'bootstrap');
        expect(await File(installedTuna()).readAsString(), 'old runner');
        expect(await File(installedMonitor()).readAsString(), 'old monitor');
      });

      test('that exits only after the stop timed out is restarted', () async {
        broker(exitAfter: 250);
        expect(await dev(['install', 'all']), 1);
        expect(
          '$err',
          contains('The previous broker process is still running'),
        );
        expect('$err', contains('Restarted the previous broker LaunchAgent'));
        expect(verbs().where((verb) => verb == 'bootstrap'), hasLength(1));
        expect(await File(installedTuna()).readAsString(), 'old runner');
        expect(await File(installedMonitor()).readAsString(), 'old monitor');
      });
    });

    test('incompatible or unknown protocol ranges refuse a live swap', () async {
      await checkedApps();
      expect(await dev(['install', 'all']), 0);
      await File(installedTuna()).writeAsString('old runner');
      await File(
        '${temporary.path}/home/Library/LaunchAgents/com.github.boumenot.tuna.plist',
      ).create(recursive: true);
      shell.running.add('tuna');
      shell.launchctlExitCode = 0;
      shell.brokerStatus = _maintenance;
      shell.onCapture = (call) {
        if (call.first != 'launchctl') return;
        if (call[1] == 'bootout') shell.brokerStatus = null;
        if (call[1] == 'bootstrap') shell.brokerStatus = _maintenance;
      };
      for (final (oldRange, newRange) in <((int, int)?, (int, int)?)>[
        ((1, 1), (2, 2)),
        ((1, 2), (2, 2)),
        ((2, 3), (1, 2)),
        (null, (2, 2)),
        ((2, 2), null),
        ((0, 2), (1, 3)),
        ((2, 2), (3, 2)),
      ]) {
        shell.protocol = (executable) =>
            executable == installedTuna() ? oldRange : newRange;
        shell.captured.clear();
        err.clear();
        expect(await dev(['install', 'all']), 1, reason: '$oldRange $newRange');
        expect('$err', contains('drain'), reason: '$oldRange $newRange');
        expect(await File(installedTuna()).readAsString(), 'old runner');
        expect(
          shell.captured.where((call) => call.first == 'launchctl'),
          isEmpty,
        );
      }
    });

    test(
      'runners block installation unless maintenance is quiescent',
      () async {
        await checkedApps();
        expect(await dev(['install', 'all']), 0);
        await File(installedTuna()).writeAsString('old runner');
        shell.running.add('tuna');
        shell.launchctlExitCode = 0;
        shell.brokerStatus = _draining;
        expect(await dev(['install', 'all']), 1);
        expect('$err', contains('tuna maintenance begin --wait'));
        expect(await File(installedTuna()).readAsString(), 'old runner');
        expect(
          shell.captured.where((call) => call.first == 'launchctl'),
          isEmpty,
        );
      },
    );

    test('replacement upgrades both existing apps', () async {
      await checkedApps();
      expect(await dev(['install', 'all']), 0);
      await File(installedTuna()).writeAsString('old runner');
      await File(installedMonitor()).writeAsString('old monitor');
      expect(await dev(['install', 'all']), 0, reason: '$err');
      expect(await File(installedTuna()).readAsString(), 'tuna');
      expect(await File(installedMonitor()).readAsString(), '');
    });

    test(
      'missing or modified artifacts preserve both installed apps',
      () async {
        await checkedApps();
        expect(await dev(['install', 'all']), 0);
        await File(installedTuna()).writeAsString('old runner');
        await File(installedMonitor()).writeAsString('old monitor');
        final tuna = File('$root/build/tuna/tuna');
        await tuna.writeAsString('modified');
        expect(await dev(['install', 'all']), 1);
        expect('$err', contains('Artifacts changed'));
        await tuna.delete();
        expect(await dev(['install', 'all']), 1);
        expect('$err', contains('Missing regular executable'));
        expect(await File(installedTuna()).readAsString(), 'old runner');
        expect(await File(installedMonitor()).readAsString(), 'old monitor');
      },
    );

    test('a failed recheck revokes previous installation validation', () async {
      await checkedApps();
      shell.failing.add('go test');
      expect(await dev(['check', 'all']), 1);
      expect(await dev(['install', 'all']), unavailableExitCode);
      expect(await File(installedTuna()).exists(), isFalse);
    });

    test(
      'running apps and legacy symlinks are refused without changing them',
      () async {
        await checkedApps();
        shell.running.add('TunaMonitor');
        expect(await dev(['install', 'all']), 1);
        expect('$err', contains('TunaMonitor is running'));
        expect(await File(installedTuna()).exists(), isFalse);
        shell.running.clear();
        await File('${temporary.path}/legacy-tuna').writeAsString('legacy');
        await Directory(File(installedTuna()).parent.path)
            .create(recursive: true);
        await Link(installedTuna()).create('${temporary.path}/legacy-tuna');
        expect(await dev(['install', 'all']), 1);
        expect('$err', contains('Legacy runner symlinks'));
        expect(await File(installedTuna()).readAsString(), 'legacy');
        expect(await File(installedMonitor()).exists(), isFalse);
      },
    );

    test(
      'signature failure and stopped-state recheck preserve previous apps',
      () async {
        await checkedApps();
        expect(await dev(['install', 'all']), 0);
        await File(installedTuna()).writeAsString('old runner');
        await File(installedMonitor()).writeAsString('old monitor');
        shell.failing.add('codesign --verify');
        expect(await dev(['install', 'all']), 1);
        shell.failing.clear();
        var checks = 0;
        shell.onCapture = (call) {
          if (call.first == 'pgrep' && ++checks == 3) shell.running.add('tuna');
        };
        expect(await dev(['install', 'all']), 1);
        expect(await File(installedTuna()).readAsString(), 'old runner');
        expect(await File(installedMonitor()).readAsString(), 'old monitor');
      },
    );

    test('a second swap failure rolls back both apps', () async {
      await checkedApps();
      expect(await dev(['install', 'all']), 0);
      await File(installedTuna()).writeAsString('old runner');
      await File(installedMonitor()).writeAsString('old monitor');
      var checks = 0;
      shell.onCapture = (call) {
        if (call.first == 'pgrep' && ++checks == 4) {
          final parent = Directory('${temporary.path}/home/Applications');
          final staging = parent.listSync().whereType<Directory>().singleWhere(
            (entry) => entry.path
                .split(RegExp(r'[/\\]'))
                .last
                .startsWith('.tuna-install-'),
          );
          Directory('${staging.path}/Tuna Monitor.app')
              .deleteSync(recursive: true);
        }
      };
      expect(await dev(['install', 'all']), 1);
      expect(await File(installedTuna()).readAsString(), 'old runner');
      expect(await File(installedMonitor()).readAsString(), 'old monitor');
      expect(
        Directory('${temporary.path}/home/Applications').listSync().length,
        1,
        reason: 'successful rollback cleans staging',
      );
    });

    test(
      'a first-install swap failure restores the absence of both apps',
      () async {
        await checkedApps();
        var checks = 0;
        shell.onCapture = (call) {
          if (call.first == 'pgrep' && ++checks == 4) {
            final parent = Directory('${temporary.path}/home/Applications');
            final staging = parent.listSync().whereType<Directory>().single;
            Directory('${staging.path}/Tuna Monitor.app')
                .deleteSync(recursive: true);
          }
        };
        expect(await dev(['install', 'all']), 1);
        expect(await File(installedTuna()).exists(), isFalse);
        expect(await File(installedMonitor()).exists(), isFalse);
      },
    );

    test(
      'bad native format, permissions and process inspection fail closed',
      () async {
        await checkedApps();
        shell.invalidNative = true;
        expect(await dev(['install', 'all']), 1);
        expect('$err', contains('Mach-O'));
        shell.invalidNative = false;
        if (Platform.isWindows) {
          shell.modeOverride = 0x1a4;
        } else {
          await const ProcessShell().run('chmod', [
            '644',
            '$root/build/tuna/tuna',
          ]);
        }
        expect(await dev(['install', 'all']), 1);
        expect('$err', contains('Executable permissions required'));
        if (Platform.isWindows) {
          shell.modeOverride = null;
        } else {
          await const ProcessShell().run('chmod', [
            '755',
            '$root/build/tuna/tuna',
          ]);
        }
        shell.probeExitCode = 2;
        expect(await dev(['install', 'all']), 1);
        expect('$err', contains('Cannot determine'));
        expect(await File(installedTuna()).exists(), isFalse);
      },
    );

    test(
      'incompatible receipts and interrupted-install backups are refused',
      () async {
        await checkedApps();
        final receipt = File('$root/build/validated-apps.json');
        final valid = await receipt.readAsString();
        await receipt.writeAsString(valid.replaceFirst('macos', 'linux'));
        expect(await dev(['install', 'all']), 1);
        expect('$err', contains('incompatible validation receipt'));
        await receipt.writeAsString(valid);
        await Directory(
          '${temporary.path}/home/.local/bin/.tuna-install-recovery',
        ).create(recursive: true);
        expect(await dev(['install', 'all']), 1);
        expect('$err', contains('Recovery artifacts found'));
        expect(
          await Directory(
            '${temporary.path}/home/.local/bin/.tuna-install-recovery',
          ).exists(),
          isTrue,
        );
        expect(await File(installedTuna()).exists(), isFalse);
      },
    );

    test('staged signature failure preserves the installed pair', () async {
      await checkedApps();
      expect(await dev(['install', 'all']), 0);
      await File(installedTuna()).writeAsString('old runner');
      await File(installedMonitor()).writeAsString('old monitor');
      var checks = 0;
      shell.onCapture = (call) {
        if (call.first == 'file' && ++checks == 4) {
          shell.failing.add('codesign --verify');
        }
      };
      expect(await dev(['install', 'all']), 1);
      expect(await File(installedTuna()).readAsString(), 'old runner');
      expect(await File(installedMonitor()).readAsString(), 'old monitor');
    });

    test('a blocked monitor destination leaves the runner unchanged', () async {
      await checkedApps();
      await File(installedTuna()).create(recursive: true);
      await File(installedTuna()).writeAsString('old runner');
      final applications = '${temporary.path}/home/Applications';
      await Directory(applications).create();
      await File('$applications/Tuna Monitor.app')
          .writeAsString('not a bundle');
      expect(await dev(['install', 'all']), 1);
      expect(await File(installedTuna()).readAsString(), 'old runner');
      expect(
        await File('$applications/Tuna Monitor.app').readAsString(),
        'not a bundle',
      );
    });

    test('libraries and unsupported hosts are reported explicitly', () async {
      expect(
        await dev(['install', 'tuna-contract-swift']),
        unavailableExitCode,
      );
      expect('$err', contains('library'));
      expect(
        await dev(['install', 'tuna-contract-dotnet'], os: 'windows'),
        unavailableExitCode,
      );
      expect(
        '$err',
        contains('tuna-contract-dotnet is a non-installable library'),
      );
      expect(await dev(['install', 'all'], os: 'freebsd'), unavailableExitCode);
      expect('$err', contains('No supported applications'));
      expect(await dev(['install', 'monitor-linux']), unavailableExitCode);
      expect('$err', contains('not implemented'));
      expect(shell.calls, isEmpty);
    });

    test('install all refuses to omit a supported application', () async {
      await checkedApps();
      apps.add(const ExtraMacApp());
      try {
        expect(await dev(['install', 'all']), unavailableExitCode);
        expect('$err', contains('extra-mac-app'));
        expect(await File(installedTuna()).exists(), isFalse);
      } finally {
        apps.removeLast();
      }
    });
  });

  group('uninstallation', () {
    String home() => '${temporary.path}/home';
    String runner() => '${home()}/.local/bin/tuna';
    String monitor() => '${home()}/Applications/${TunaMonitorApp.bundleName}';
    String agent() =>
        '${home()}/Library/LaunchAgents/com.github.boumenot.tuna.plist';
    String state() => '${home()}/Library/Application Support/tuna';

    String plist(Map<String, String> strings, [List<String>? arguments]) {
      final body = StringBuffer();
      for (final entry in strings.entries) {
        body.writeln('<key>${entry.key}</key><string>${entry.value}</string>');
      }
      if (arguments != null) {
        body.writeln('<key>ProgramArguments</key><array>');
        for (final argument in arguments) {
          body.writeln('<string>$argument</string>');
        }
        body.writeln('</array>');
      }
      return '<?xml version="1.0" encoding="UTF-8"?>\n'
          '<plist version="1.0"><dict>\n$body</dict></plist>\n';
    }

    Future<void> write(String path, String contents) async {
      await File(path).create(recursive: true);
      await File(path).writeAsString(contents);
    }

    Future<void> installed() async {
      await write(runner(), 'tuna');
      await write('${runner()}.previous', 'previous runner');
      await write(
        '${monitor()}/Contents/Info.plist',
        plist({'CFBundleIdentifier': 'com.boumenot.tuna-monitor'}),
      );
      await write('${monitor()}/Contents/MacOS/TunaMonitor', 'monitor');
      await write(
        agent(),
        plist(
          {'Label': 'com.github.boumenot.tuna'},
          [runner(), 'service', '--port', '49783'],
        ),
      );
      await write('${home()}/Library/LaunchAgents/other.plist', 'other');
      await write('${home()}/Applications/Other.app/marker', 'other');
      for (final name in ['tuna.db', 'tuna.db-wal', 'service.log']) {
        await write('${state()}/$name', name);
      }
      await write('${state()}/broker.lock', '');
    }

    Future<bool> exists(String path) async =>
        await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.notFound;

    Future<void> expectInstalled() async {
      expect(await File(runner()).readAsString(), 'tuna');
      expect(await exists('${monitor()}/Contents/MacOS/TunaMonitor'), isTrue);
      expect(await exists(agent()), isTrue);
    }

    Future<void> expectPreserved() async {
      expect(
        await File('${runner()}.previous').readAsString(),
        'previous runner',
      );
      expect(
        await exists('${home()}/Library/LaunchAgents/other.plist'),
        isTrue,
      );
      expect(await exists('${home()}/Applications/Other.app/marker'), isTrue);
      for (final name in [
        'tuna.db',
        'tuna.db-wal',
        'service.log',
        'broker.lock',
      ]) {
        expect(await exists('${state()}/$name'), isTrue, reason: name);
      }
    }

    test('removes apps and preserves the unloaded agent and data', () async {
      await installed();
      final configuration = await File(agent()).readAsString();
      expect(await dev(['uninstall', 'all']), 0, reason: '$err');
      expect(await exists(runner()), isFalse);
      expect(await exists(monitor()), isFalse);
      expect(await File(agent()).readAsString(), configuration);
      await expectPreserved();
      for (final parent in [
        '${home()}/.local/bin',
        '${home()}/Applications',
        '${home()}/Library/LaunchAgents',
      ]) {
        expect(
          Directory(parent)
              .listSync()
              .map((e) => File(e.path).uri.pathSegments.last),
          isNot(contains(startsWith('.tuna-uninstall-'))),
        );
      }
      expect(
        shell.captured.where((call) => call.first == 'launchctl'),
        isNotEmpty,
      );
      expect(shell.calls, isEmpty, reason: 'no services or processes run');
      expect('$out', contains(state()));
      expect('$out', contains('PATH'));
      expect('$out', contains('launchctl bootstrap'));
      expect('$out', contains('check all and install all'));
    });

    test('release uninstall gives archive reinstall guidance', () async {
      await installed();
      expect(
        await runReleaseInstaller(['uninstall'], context('macos')),
        0,
        reason: '$err',
      );
      expect(await exists(agent()), isTrue);
      expect('$out', contains('./tuna-install install'));
      expect('$out', contains('launchctl bootstrap'));
      expect('$out', isNot(contains('check all')));
      expect('$out', isNot(contains('install all')));
    });

    test(
      'keeps an agent-only installation and reports it accurately',
      () async {
        await write(agent(), 'custom agent');
        expect(await dev(['uninstall', 'all']), 0, reason: '$err');
        expect(await File(agent()).readAsString(), 'custom agent');
        expect('$out', contains('runner and monitor are not installed'));
        expect('$out', contains('launch agent'));
        expect('$out', contains('preserved'));
      },
    );

    test('already absent components succeed and remove nothing', () async {
      expect(await dev(['uninstall', 'all']), 0, reason: '$err');
      expect('$out', contains('not installed'));
      expect(
        Directory(home())
            .listSync(recursive: true)
            .map((e) => File(e.path).uri),
        unorderedEquals(
          [
            '${home()}/.local',
            '${home()}/.local/bin',
            '${home()}/.local/bin/.tuna-install.lock',
          ].map((path) => File(path).uri),
        ),
        reason: 'only the shared installer lock is created',
      );
      await write(runner(), 'tuna');
      expect(await dev(['uninstall', 'all']), 0, reason: '$err');
      expect(await exists(runner()), isFalse);
    });

    test('running apps and a loaded agent are refused unchanged', () async {
      await installed();
      for (final name in ['tuna', 'TunaMonitor']) {
        shell.running
          ..clear()
          ..add(name);
        expect(await dev(['uninstall', 'all']), 1);
        expect('$err', contains('$name is running'));
        await expectInstalled();
      }
      shell.running.clear();
      shell.launchctlExitCode = 0;
      expect(await dev(['uninstall', 'all']), 1);
      expect('$err', contains('launchctl bootout'));
      shell.launchctlExitCode = 5;
      expect(await dev(['uninstall', 'all']), 1);
      expect('$err', contains('Cannot determine'));
      shell.launchctlExitCode = 113;
      shell.probeExitCode = 2;
      expect(await dev(['uninstall', 'all']), 1);
      expect('$err', contains('Cannot determine'));
      shell.probeExitCode = null;
      var checks = 0;
      shell.onCapture = (call) {
        if (call.first == 'pgrep' && ++checks == 3) shell.running.add('tuna');
      };
      expect(await dev(['uninstall', 'all']), 1);
      await expectInstalled();
      await expectPreserved();
      expect(shell.calls, isEmpty);
    });

    test(
      'preserves a foreign agent without inspecting or removing it',
      () async {
        await installed();
        final foreign = plist(
          {'Label': 'com.github.boumenot.tuna'},
          ['/opt/other/tuna', 'service'],
        );
        await File(agent()).writeAsString(foreign);
        expect(await dev(['uninstall', 'all']), 0, reason: '$err');
        expect(await File(agent()).readAsString(), foreign);
        expect(await exists(runner()), isFalse);
        expect(await exists(monitor()), isFalse);
      },
    );

    test('unverified resources are refused without removing any', () async {
      await installed();
      final info = File('${monitor()}/Contents/Info.plist');
      await info.writeAsString(plist({'CFBundleIdentifier': 'com.example'}));
      expect(await dev(['uninstall', 'all']), 1);
      expect('$err', contains('not Tuna Monitor'));
      await expectInstalled();
      await info.writeAsString(
        plist({'CFBundleIdentifier': 'com.boumenot.tuna-monitor'}),
      );

      await File(runner()).rename('${temporary.path}/legacy');
      await Link(runner()).create('${temporary.path}/legacy');
      expect(await dev(['uninstall', 'all']), 1);
      expect('$err', contains('non-regular'));
      expect(await File('${temporary.path}/legacy').readAsString(), 'tuna');
      await Link(runner()).delete();
      await File('${temporary.path}/legacy').rename(runner());

      final recovery = Directory('${home()}/Applications/.tuna-install-x');
      await recovery.create();
      expect(await dev(['uninstall', 'all']), 1);
      expect('$err', contains('Recovery artifacts found'));
      expect(await recovery.exists(), isTrue);
      await expectInstalled();
      await expectPreserved();
    });

    test('a removal failure restores every removed component', () async {
      await installed();
      var checks = 0;
      shell.onCapture = (call) {
        if (call.first == 'pgrep' && ++checks == 4) {
          Directory(monitor()).renameSync('${temporary.path}/moved.app');
        }
      };
      expect(await dev(['uninstall', 'all']), 1);
      expect('$err', contains('Uninstallation failed'));
      expect(await File(runner()).readAsString(), 'tuna');
      expect(await exists(agent()), isTrue);
      expect(
        Directory('${home()}/.local/bin')
            .listSync()
            .map((e) => File(e.path).uri.pathSegments.last),
        isNot(contains(startsWith('.tuna-uninstall-'))),
      );
      await expectPreserved();
    });

    test('other targets and hosts are reported explicitly', () async {
      expect(
        await dev(['uninstall', 'all'], os: 'freebsd'),
        unavailableExitCode,
      );
      expect(await dev(['uninstall', 'tuna']), unavailableExitCode);
      expect('$err', contains('uninstall all'));
      expect(await dev(['uninstall', 'nope']), usageExitCode);
      expect(await dev(['uninstall']), usageExitCode);
      expect(shell.captured, isEmpty);
    });

    test(
      'a relative home is refused before inspecting or removing apps',
      () async {
        final invalid = DevContext(
          root: root,
          os: 'macos',
          dart: '/sdk/bin/dart',
          home: 'relative-home',
          shell: shell,
          out: out,
          err: err,
        );
        expect(
          await runDev(['uninstall', 'all'], invalid),
          unavailableExitCode,
        );
        expect('$err', contains('absolute account HOME'));
        expect(shell.captured, isEmpty);
      },
    );
  });

  group('skill package', () {
    const skill = '---\nname: tuna\ndescription: Heavy work.\n---\n\n# Tuna\n';
    String asset() => '$root/build/release/$skillAssetName';

    Future<File> writeSkill(String content) async {
      final file = File('$root/skills/tuna/SKILL.md');
      await file.parent.create(recursive: true);
      return file.writeAsString(content);
    }

    test('is reproducible and extracts only tuna/SKILL.md', () async {
      await writeSkill(skill);
      expect(await dev(['package', 'skill']), 0);
      final first = await File(asset()).readAsBytes();
      expect(await dev(['package', 'skill']), 0);
      expect(await File(asset()).readAsBytes(), first);
      expect(shell.calls, isEmpty);

      final listing = await Process.run('tar', ['-tf', asset()]);
      expect(listing.exitCode, 0, reason: '${listing.stderr}');
      expect((listing.stdout as String).trim().split(RegExp(r'\r?\n')), [
        'tuna/',
        'tuna/SKILL.md',
      ]);
      final destination = await Directory('${temporary.path}/skills').create();
      final extraction = await Process.run('tar', [
        '-xf',
        asset(),
        '-C',
        destination.path,
      ]);
      expect(extraction.exitCode, 0, reason: '${extraction.stderr}');
      expect(
        await File('${destination.path}/tuna/SKILL.md').readAsString(),
        skill,
      );
      expect(await destination.list(recursive: true).length, 2);
    });

    test('rejects an invalid skill and keeps the previous asset', () async {
      await writeSkill(skill);
      expect(await dev(['package', 'skill']), 0);
      final previous = await File(asset()).readAsBytes();

      await writeSkill(skill.replaceFirst('name: tuna', 'name: other'));
      expect(await dev(['package', 'skill']), 1);
      expect('$err', contains('front matter'));

      final source = File('$root/skills/tuna/SKILL.md');
      await source.rename('$root/skills/real.md');
      await Link(source.path).create('$root/skills/real.md');
      expect(await dev(['package', 'skill']), 1);
      expect('$err', contains('Not a regular file'));

      expect(await File(asset()).readAsBytes(), previous);
      expect(await dev(['package', 'other']), usageExitCode);
    });
  });

  group('skill shell examples', () {
    late String skill;
    late Directory examples;
    late Directory bin;

    setUp(() async {
      var repo = Directory.current;
      while (!await File('${repo.path}/flake.nix').exists()) {
        if (repo.parent.path == repo.path) {
          throw StateError('Cannot find repository root');
        }
        repo = repo.parent;
      }
      skill = await File('${repo.path}/skills/tuna/SKILL.md').readAsString();
      examples = await Directory('${temporary.path}/shell examples').create();
      bin = await Directory('${examples.path}/bin').create();
    });

    test(
      'macOS and Linux runner resolution fails closed when missing',
      () async {
        final match = RegExp(
          r'```bash\n(tuna="\$HOME/\.local/bin/tuna"[\s\S]+?)\n"\$tuna" --port',
        ).firstMatch(skill);
        expect(match, isNotNull);
        final script = '${match!.group(1)!}\nprintf "%s" "\$tuna"\n';
        final runner = File('${examples.path}/.local/bin/tuna');
        final missing = await Process.run(
          '/bin/bash',
          ['-c', script],
          environment: {'HOME': examples.path},
        );
        expect(missing.exitCode, isNot(0));
        expect(missing.stderr, contains('tuna runner missing: ${runner.path}'));
        expect(missing.stdout, isEmpty);

        await runner.create(recursive: true);
        final chmod = await Process.run('chmod', ['+x', runner.path]);
        expect(chmod.exitCode, 0, reason: '${chmod.stderr}');
        final resolved = await Process.run(
          '/bin/bash',
          ['-c', script],
          environment: {'HOME': examples.path},
        );
        expect(resolved.exitCode, 0, reason: '${resolved.stderr}');
        expect(resolved.stdout, runner.path);
      },
      skip: Platform.isWindows,
    );

    test('Windows runner resolution fails closed when missing', () async {
      final match = RegExp(
        r"```powershell\n(\$tuna = Join-Path[\s\S]+?)\n& \$tuna --port",
      ).firstMatch(skill);
      expect(match, isNotNull);
      final script = '${match!.group(1)!}\nWrite-Output \$tuna\n';
      final runner = File('${examples.path}/Tuna/bin/tuna.exe');
      Future<ProcessResult> run() => Process.run(
        'powershell.exe',
        ['-NoProfile', '-NonInteractive', '-Command', script],
        environment: {'LOCALAPPDATA': examples.path},
      );
      final missing = await run();
      expect(missing.exitCode, isNot(0));
      expect(missing.stderr, contains('tuna runner missing:'));
      expect(missing.stdout, isEmpty);

      await runner.create(recursive: true);
      final resolved = await run();
      expect(resolved.exitCode, 0, reason: '${resolved.stderr}');
      expect(
        (resolved.stdout as String).trim(),
        runner.absolute.path.replaceAll('/', r'\'),
      );
    }, skip: !Platform.isWindows);

    test('Windows batch example preserves the command exit status', () async {
      final match = RegExp(r'-- (cmd\.exe /d /c npm\.cmd run build)')
          .firstMatch(skill);
      expect(match, isNotNull);
      await File('${bin.path}/npm.cmd').writeAsString(
        '@echo off\r\necho npm fixture %*\r\nexit %TUNA_SKILL_EXIT%\r\n',
      );
      final command = match!.group(1)!.split(' ');
      for (final code in [0, 17]) {
        final result = await Process.run(
          command.first,
          command.skip(1).toList(),
          workingDirectory: examples.path,
          environment: {
            'PATH': '${bin.path};${Platform.environment['PATH']}',
            'TUNA_SKILL_EXIT': '$code',
          },
        );
        expect(result.exitCode, code, reason: '${result.stderr}');
        expect(result.stdout, contains('npm fixture run build'));
      }
    }, skip: !Platform.isWindows);

    test(
      'Windows pipeline propagates command and output failures',
      () async {
        final match = RegExp(
          r"""-- powershell\.exe -NoProfile -Command\s*`\s*'([^']+)'""",
        ).firstMatch(skill);
        expect(match, isNotNull);
        await File('${bin.path}/dotnet.cmd').writeAsString(
          '@echo off\r\necho dotnet fixture %*\r\nexit %TUNA_SKILL_EXIT%\r\n',
        );
        final systemRoot = Platform.environment['SystemRoot'];
        final executable =
            '$systemRoot\\System32\\WindowsPowerShell\\v1.0\\powershell.exe';
        Future<ProcessResult> run(
          String script,
          int code, {
          bool producerAvailable = true,
        }) => Process.run(
          executable,
          ['-NoProfile', '-NonInteractive', '-Command', script],
          workingDirectory: examples.path,
          environment: {
            'PATH': producerAvailable
                ? '${bin.path};${Platform.environment['PATH']}'
                : '$systemRoot\\System32',
            'PSModulePath':
                '$systemRoot\\System32\\WindowsPowerShell\\v1.0\\Modules',
            'TUNA_SKILL_EXIT': '$code',
          },
        );
        final script = match!.group(1)!;
        final success = await run(script, 0);
        expect(success.exitCode, 0, reason: '${success.stderr}');
        expect(
          await File('${examples.path}/test.log').readAsBytes(),
          containsAllInOrder('dotnet fixture test'.codeUnits),
        );
        final failure = await run(script, 17);
        expect(failure.exitCode, 17, reason: '${failure.stderr}');
        final missing = await run(script, 0, producerAvailable: false);
        expect(missing.exitCode, isNot(0), reason: '${missing.stderr}');
        expect(script, contains('-FilePath test.log'));
        final outputFailure = await run(
          script.replaceFirst(
            '-FilePath test.log',
            r'-FilePath "missing directory\test.log"',
          ),
          0,
        );
        expect(outputFailure.exitCode, isNot(0));
      },
      skip: !Platform.isWindows,
      timeout: const Timeout(Duration(minutes: 2)),
    );

    test('Bash pipeline propagates an upstream failure', () async {
      final match = RegExp(r"""-- bash -o pipefail -c '([^']+)'""")
          .firstMatch(skill);
      expect(match, isNotNull);
      final npm = File('${bin.path}/npm');
      await npm.writeAsString(
        '#!/bin/sh\necho npm fixture "\$@"\nexit "\$TUNA_SKILL_EXIT"\n',
      );
      final chmod = await Process.run('chmod', ['+x', npm.path]);
      expect(chmod.exitCode, 0, reason: '${chmod.stderr}');
      for (final code in [0, 17]) {
        final result = await Process.run(
          '/bin/bash',
          ['-o', 'pipefail', '-c', match!.group(1)!],
          workingDirectory: examples.path,
          environment: {
            'PATH': '${bin.path}:/usr/bin:/bin',
            'TUNA_SKILL_EXIT': '$code',
          },
        );
        expect(result.exitCode, code, reason: '${result.stderr}');
        expect(
          await File('${examples.path}/build.log').readAsString(),
          contains('npm fixture run build'),
        );
      }
    }, skip: Platform.isWindows);
  });
}
