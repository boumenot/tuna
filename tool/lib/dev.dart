// Repository build orchestration: explicit per-application build, test and
// check targets. Uses only `dart:` libraries so `tool/dev.dart`
// runs without `pub get`.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

part 'install.dart';
part 'uninstall.dart';
part 'windows_supervision.dart';
part 'linux_supervision.dart';
part 'package.dart';
part 'archive.dart';
part 'release.dart';
part 'checkout.dart';

const usageExitCode = 64;
const unavailableExitCode = 69;

/// Per-case wall-clock budget for the lifecycle models in `test tuna`: a
/// hang backstop, not a performance gate. See docs/model/README.md.
const modelCaseTimeoutSeconds = 180;

const _usage = '''
Usage: dart tool/dev.dart <command> [arguments]

Commands:
  list                         Show applications and their host support.
  setup [--dry-run]             Check host tools and restore Dart dependencies.
  gates                        Run the language gates through Tuna.
  fmt [--dry-run]                Format Dart, Go and applicable C# sources;
                                shell scripts on macOS/Linux and handwritten
                                Swift on macOS.
  fmt [--dry-run] --swift <file...>
                                Format only named, tracked Swift files on macOS.
  build <app|all>              Compile into build/<app>/. Does not run tests.
  test <app|all>               Run the application's tests.
  check <app|all>              Build, then test; reports both results.
  coverage tuna                Run the Go tests with coverage into
                               build/coverage/ and report behavior
                               coverage against the floor (not enforced).
  install all                  Install the unchanged artifacts from check all;
                               on Windows also registers and (re)starts the
                               per-user broker logon task and creates the
                               Start menu shortcut, on Linux the systemd user
                               unit.
  uninstall all                Remove installed apps; on Windows also stops and
                               removes the logon task, user PATH entry and
                               Start menu shortcut, on Linux the systemd user
                               unit. Keeps broker data and logs.
  package skill                Write the Tuna skill release asset to
                               build/release/tuna-skill.tar.
  package release              Package the unchanged artifacts from check all
                               as this platform's versioned release assets in
                               build/release/; requires a clean checkout.
  release verify-tag <tag>     Validate <tag> and print its release version.
  release assemble <tag> <mac> <win> <linux> <dir>
                               Assemble the platform assets and checksums.
  release attest-checksums <tag> <dir> <file>
                               Write checksums for all attested subjects.
  release sidecars <tag> <dir> Write each attested asset's .sha256 and
                               .sigstore.json sidecars beside it.
  release verify-provenance <tag> <dir> <commit>
                               Verify each release subject and its identity.
  release stage <tag> <dir>    Stage <dir>'s assets as a reviewable draft
                               GitHub release; never publishes or overwrites.

`all` selects the applications implemented for this host.''';

abstract class Shell {
  Future<int> fileMode(String path);

  Future<ProcessResult> capture(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  });

  /// Runs a command with inherited output and returns its exit code.
  Future<int> run(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
  });
}

class ProcessShell implements Shell {
  const ProcessShell();

  @override
  Future<int> fileMode(String path) async => (await File(path).stat()).mode;

  @override
  Future<ProcessResult> capture(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  }) => Process.run(
    executable,
    arguments,
    workingDirectory: workingDirectory,
    environment: executable == 'go' ? {'GOTOOLCHAIN': 'local'} : null,
  );

  @override
  Future<int> run(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
  }) async {
    try {
      final process = await Process.start(
        executable,
        arguments,
        workingDirectory: workingDirectory,
        environment: environment,
        mode: ProcessStartMode.inheritStdio,
      );
      return await process.exitCode;
    } on ProcessException catch (error) {
      stderr.writeln('Cannot run $executable: ${error.message}');
      return 127;
    }
  }
}

class DevContext {
  DevContext({
    required this.root,
    required this.os,
    required this.dart,
    this.home,
    this.localAppData,
    String? releaseVersion,
    String? releaseCommit,
    String? buildRoot,
    this.shell = const ProcessShell(),
    WindowsServices? windowsServices,
    LinuxServices? linuxServices,
    StringSink? out,
    StringSink? err,
    Future<void> Function(Duration)? pause,
  }) : this._releaseVersion = releaseVersion,
       this._releaseCommit = releaseCommit,
       this.buildRoot = buildRoot ?? '$root/build',
       this.pause = pause ?? _delay,
       this.windowsServices =
           windowsServices ?? PowerShellWindowsServices(shell),
       this.linuxServices = linuxServices ?? SystemctlLinuxServices(shell),
       this.out = out ?? stdout,
       this.err = err ?? stderr;

  factory DevContext.host(String root, {String? buildRoot}) => DevContext(
    root: root,
    buildRoot: buildRoot,
    os: Platform.operatingSystem,
    dart: Platform.resolvedExecutable,
    home: Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'],
    localAppData: Platform.environment['LOCALAPPDATA'],
    releaseVersion: Platform.environment['TUNA_BUILD_VERSION'],
    releaseCommit: Platform.environment['TUNA_BUILD_COMMIT'],
  );

  final String root;
  final String os;
  final String dart;
  final String? home;
  final String? localAppData;
  final String? _releaseVersion;
  final String? _releaseCommit;
  late final Future<_BuildStamp> _buildStamp = _readBuildStamp(this);
  String? get releaseVersion => switch (this._releaseVersion) {
    final value? => verifyReleaseTag('v$value'),
    null => null,
  };
  final Shell shell;
  final WindowsServices windowsServices;
  final LinuxServices linuxServices;
  final StringSink out;
  final StringSink err;

  final Future<void> Function(Duration) pause;

  /// Artifact directory: `build/` in a checkout, or an extracted release.
  final String buildRoot;
}

Future<void> _delay(Duration duration) => Future<void>.delayed(duration);

enum Support { implemented, future }

abstract class App {
  const App();

  String get name;
  String get description;
  Support get support => Support.implemented;
  bool get installable => true;

  bool get library => false;

  /// Hosts on which this application can be built and tested.
  Set<String> get hosts;

  Future<int> build(DevContext context);
  Future<int> test(DevContext context);
}

bool _hosted(DevContext context, App app) => app.hosts.contains(context.os);

final List<App> apps = [
  const TunaApp(),
  const SwiftContractApp(),
  const DotnetContractApp(),
  const TunaMonitorApp(),
  const WindowsMonitorApp(),
  const FutureApp('monitor-linux', 'Linux status monitor', 'linux'),
];

Future<int> runDev(List<String> arguments, DevContext context) async {
  if (arguments.isEmpty) {
    context.err.writeln(_usage);
    return usageExitCode;
  }
  final command = arguments.first;
  final rest = arguments.sublist(1);
  switch (command) {
    case '-h' || '--help' || 'help' when rest.isEmpty:
      context.out.writeln(_usage);
      return 0;
    case 'list' when rest.isEmpty:
      _list(context);
      return 0;
    case 'setup' || 'gates' || 'fmt':
      return _checkout(command, rest, context);
    case 'build' || 'test' || 'check' when rest.length == 1:
      return _withArtifactsLock(
        context,
        () => _forTargets(context, command, rest.single),
      );
    case 'coverage' when rest.length == 1:
      return _withArtifactsLock(context, () => _coverage(context, rest.single));
    case 'install' when rest.length == 1:
      return _withArtifactsLock(context, () => _install(context, rest.single));
    case 'uninstall' when rest.length == 1:
      return _withArtifactsLock(
        context,
        () => _uninstall(context, rest.single),
      );
    case 'package' when rest.length == 1:
      return _withArtifactsLock(context, () => _package(context, rest.single));
    case 'release' when rest.isNotEmpty:
      return runRelease(rest, context);
  }
  context.err.writeln(_usage);
  return usageExitCode;
}

Future<int> _withArtifactsLock(
  DevContext context,
  Future<int> Function() action,
) async {
  RandomAccessFile? lock;
  try {
    await Directory(context.buildRoot).create(recursive: true);
    lock = await File('${context.buildRoot}/.dev.lock')
        .open(mode: FileMode.append);
    await lock.lock(FileLock.exclusive);
    return await action();
  } on ReleaseException catch (error) {
    context.err.writeln('Orchestrator failed: ${error.message}');
    return 1;
  } on FileSystemException catch (error) {
    context.err.writeln(
      'Orchestrator failed: ${error.message}. '
      'Another command may be active; do not remove its lock file.',
    );
    return 1;
  } finally {
    await lock?.close();
  }
}

void _list(DevContext context) {
  for (final app in apps) {
    final status = switch (app.support) {
      Support.future => 'future (not implemented)',
      Support.implemented when _hosted(context, app) => 'implemented',
      Support.implemented =>
        'implemented, unsupported on ${context.os} '
            '(${app.hosts.join(', ')} only)',
    };
    context.out.writeln(
      '${app.name.padRight(16)} $status - ${app.description}',
    );
  }
}

Future<int> _forTargets(
  DevContext context,
  String command,
  String target,
) async {
  final List<App> selected;
  if (target == 'all') {
    selected = [
      for (final app in apps)
        if (app.support == Support.implemented && _hosted(context, app)) app,
    ];
    for (final app in apps.where((app) => !selected.contains(app))) {
      context.out.writeln(
        'Skipping ${app.name}: ${app.support == Support.future ? 'not implemented' : 'unsupported on ${context.os}'}.',
      );
    }
    if (selected.isEmpty) {
      context.err.writeln('No supported applications on ${context.os}.');
      return unavailableExitCode;
    }
  } else {
    final matches = apps.where((app) => app.name == target);
    if (matches.isEmpty) {
      context.err.writeln(
        'Unknown application: $target. '
        'Known: ${apps.map((app) => app.name).join(', ')}, all.',
      );
      return usageExitCode;
    }
    final app = matches.single;
    if (app.support == Support.future) {
      context.err.writeln('${app.name} is not implemented yet.');
      return unavailableExitCode;
    }
    if (!_hosted(context, app)) {
      context.err.writeln(
        '${app.name} is not supported on ${context.os} '
        '(${app.hosts.join(', ')} only).',
      );
      return unavailableExitCode;
    }
    selected = [app];
  }

  // A failed or partial recheck must not authorize installation of old output.
  final receipt = File('${context.buildRoot}/validated-apps.json');
  if (await receipt.exists()) await receipt.delete();
  final failures = <String>[];
  for (final app in selected) {
    final steps = switch (command) {
      'build' => ['build'],
      'test' => ['test'],
      _ => ['build', 'test'],
    };
    for (final step in steps) {
      context.out.writeln('==> $step ${app.name}');
      final code = switch (step) {
        'build' => await app.build(context),
        _ => await app.test(context),
      };
      if (code != 0) failures.add('$step ${app.name} (exit $code)');
    }
  }
  if (failures.isNotEmpty) {
    context.err.writeln('Failed: ${failures.join(', ')}');
    return 1;
  }
  if (command == 'check' && target == 'all') {
    if (!_checkInstallTargets(context)) return unavailableExitCode;
    try {
      await _validateArtifacts(context, context.buildRoot);
      final checksums = await _checksums(context, context.buildRoot);
      await receipt.writeAsString(
        jsonEncode({'os': context.os, 'checksums': checksums}),
        flush: true,
      );
      context.out.writeln('Validated app set: ready for install all.');
    } on FileSystemException catch (error) {
      context.err.writeln('Cannot validate app set: ${error.message}');
      return 1;
    } on ProcessException catch (error) {
      context.err.writeln('Cannot validate app set: ${error.message}');
      return 1;
    }
  }
  return 0;
}

Future<int> _coverage(DevContext context, String target) async {
  if (target != 'tuna') {
    context.err.writeln('Coverage is measured only for tuna, not $target.');
    return usageExitCode;
  }
  final directory = Directory('${context.buildRoot}/coverage');
  await directory.create(recursive: true);
  final profile = File('${directory.path}/tuna.out');
  if (await profile.exists()) await profile.delete();
  final package = '${context.root}/apps/tuna';
  const environment = {'GOTOOLCHAIN': 'local'};
  final code = await context.shell.run(
    'go',
    [
      'test',
      ..._goVersionArgs((await context._buildStamp).fullVersion),
      '-count=1',
      '-covermode=atomic',
      '-coverpkg=./...',
      '-coverprofile=${profile.path}',
      './...',
    ],
    workingDirectory: package,
    environment: environment,
  );
  if (code != 0) return code;
  return context.shell.run(
    'go',
    ['run', './tools/covercheck', '-profile', profile.path, '-report'],
    workingDirectory: package,
    environment: environment,
  );
}

class FutureApp extends App {
  const FutureApp(this.name, this.description, String host) : this._host = host;

  @override
  final String name;
  @override
  final String description;
  final String _host;

  @override
  Support get support => Support.future;
  @override
  Set<String> get hosts => {this._host};

  @override
  Future<int> build(DevContext context) async => unavailableExitCode;
  @override
  Future<int> test(DevContext context) async => unavailableExitCode;
}

class TunaApp extends App {
  const TunaApp();

  @override
  String get name => 'tuna';
  @override
  String get description => 'Tuna runner and broker (Go)';
  @override
  Set<String> get hosts => const {'macos', 'linux', 'windows'};

  /// Broker for integration tests outside the Go test binary, such as the
  /// monitor's. Its build tag requires `TUNA_TEST_LOCK_DIR`, so it never
  /// takes the account's real singleton lock; the production executable
  /// has no such override.
  static const testBroker = 'tuna-test-broker';
  static const testBrokerTag = 'tuna_test_broker';

  String _package(DevContext context) => '${context.root}/apps/tuna';

  @override
  Future<int> build(DevContext context) async {
    final version = (await context._buildStamp).fullVersion;
    final output = Directory('${context.buildRoot}/tuna');
    await output.create(recursive: true);
    final extension = context.os == 'windows' ? '.exe' : '';
    final executables = <String, List<String>>{
      'tuna$extension': const [],
      '$testBroker$extension': const ['-tags', testBrokerTag],
    };
    final staged = <String, String>{};
    try {
      for (final MapEntry(key: executable, value: flags)
          in executables.entries) {
        final temporary = '${output.path}/.$executable.$pid.tmp';
        staged[executable] = temporary;
        final code = await context.shell.run(
          'go',
          [
            'build',
            '-trimpath',
            '-o',
            temporary,
            ...flags,
            ..._goVersionArgs(version),
            '.',
          ],
          workingDirectory: this._package(context),
          environment: {
            'GOTOOLCHAIN': 'local',
            if (context.os == 'windows') ...{
              'GOOS': 'windows',
              'GOARCH': 'amd64',
            },
            if (context.os == 'linux') ...{'GOOS': 'linux', 'GOARCH': 'amd64'},
          },
        );
        if (code != 0 || !await File(temporary).exists()) {
          context.err.writeln(
            'Build failed; existing executables were not replaced.',
          );
          return code == 0 ? 1 : code;
        }
      }
      for (final MapEntry(key: executable, value: temporary)
          in staged.entries) {
        await File(temporary).rename('${output.path}/$executable');
      }
    } finally {
      for (final temporary in staged.values) {
        final file = File(temporary);
        if (await file.exists()) await file.delete();
      }
    }
    for (final executable in executables.keys) {
      context.out.writeln('Built: ${output.path}/$executable');
    }
    return 0;
  }

  @override
  Future<int> test(DevContext context) async {
    final code = await context.shell.run(
      'go',
      [
        'test',
        ..._goVersionArgs((await context._buildStamp).fullVersion),
        './...',
      ],
      workingDirectory: this._package(context),
      environment: {'GOTOOLCHAIN': 'local'},
    );
    if (code != 0) return code;
    return context.shell.run(
      context.os == 'windows' ? 'python' : 'python3',
      [
        '${context.root}/docs/model/check.py',
        'BackfillScenarioSafety',
        'RecoveryAdmissionSafety',
        'NoWaitLaunchSafety',
        'NoWaitLaunch',
        'VolatileFence',
        'DescendantScanSafety',
        'DescendantScanNoBarrier',
        'DescendantScanUnstable',
        'DescendantScanStable',
        'DescendantScanRestart',
        'DescendantScanFailure',
        'RunnerFinishSafety',
        'RunnerFinishBlocking',
        'RunnerFinishDropped',
        'RunnerFinishEarlyAck',
        'RunnerFinishEarlyFinal',
        'RunnerExitSafety',
        'RunnerExitFailureSafety',
        'RunnerExitOldRule',
        'RunnerExitNoBarrier',
        'RunnerExitCleanRelease',
        'RunnerExitDeathTakeover',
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
        'FinishedHistorySafe',
        'FinishedHistoryNoFence',
        'FinishedHistoryAhead',
        'StorageInitializationSafe',
        'StorageInitializationNoRetry',
        'StorageInitializationRetryReached',
        'QueuePriorityQuick',
        'QueuePriorityBadHistory',
        'QueuePriorityBadJob',
        'QueuePriorityBadTarget',
        'QueuePrioritySeqOnly',
        'QueuePriorityNoClamp',
        'QueuePriorityNoWaitAppend',
        'QueuePriorityNoWaitFront',
        'QueuePriorityOvertake',
        'QueuePriorityHeld',
        'QueuePriorityClamp',
        'QueuePriorityRestart',
        'SSEReplaySafety',
        'SSEReplayFair',
        'SSEReplayOldEpoch',
        'SSEReplayReached',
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
        'LiveCapacitySafe',
        'LiveCapacityNoGuard',
        'LiveCapacityDrainReached',
        'AutoWeightQuick',
        'AutoWeightRecompute',
        'AutoWeightNoStep',
        'AutoWeightUnusable',
        'AutoWeightEarly',
        'AutoWeightLowered',
        'AutoWeightRaised',
        'AutoWeightStale',
        '--timeout',
        '$modelCaseTimeoutSeconds',
        '--logs',
        '${context.buildRoot}/tuna-model',
      ],
      workingDirectory: context.root,
      environment: {'JAVA_TOOL_OPTIONS': '-Xmx256m'},
    );
  }
}

List<String> _goVersionArgs(String version) => [
  '-ldflags',
  '-X github.com/boumenot/tuna/apps/tuna/contract.ServiceVersion=$version',
];

List<String> _swiftVersionArgs(String version) => [
  '-Xcc',
  '-DTUNA_SWIFT_SERVICE_VERSION="$version"',
];

List<String> _dotnetVersionArgs(_BuildStamp stamp) => [
  '-p:Version=${stamp.version}',
  '-p:InformationalVersion=${stamp.fullVersion}',
  '-p:IncludeSourceRevisionInInformationalVersion=false',
];

class SwiftContractApp extends App {
  const SwiftContractApp();

  @override
  String get name => 'tuna-contract-swift';
  @override
  String get description => 'Tuna contract Swift bindings (library)';
  @override
  bool get installable => false;
  @override
  bool get library => true;
  @override
  Set<String> get hosts => const {'macos'};

  String _package(DevContext context) =>
      '${context.root}/packages/tuna-contract-swift';

  @override
  Future<int> build(DevContext context) async => context.shell.run('swift', [
    'build',
    resolvedOnly,
    ..._swiftVersionArgs((await context._buildStamp).fullVersion),
    '--package-path',
    this._package(context),
  ]);

  @override
  Future<int> test(DevContext context) async => context.shell.run('swift', [
    'test',
    resolvedOnly,
    ..._swiftVersionArgs((await context._buildStamp).fullVersion),
    '--package-path',
    this._package(context),
  ]);

  /// Builds only the dependency versions in Package.resolved, which flake.nix
  /// verifies against its Swift pins.
  static const resolvedOnly = '--only-use-versions-from-resolved-file';
}

/// Commands run from the repository root so global.json selects the pinned
/// SDK and nuget.config the pinned feed.
class DotnetContractApp extends App {
  const DotnetContractApp();

  @override
  String get name => 'tuna-contract-dotnet';
  @override
  String get description => 'Tuna contract .NET bindings (library)';
  @override
  bool get installable => false;
  @override
  bool get library => true;
  @override
  Set<String> get hosts => const {'macos', 'windows'};

  static const _package = 'packages/tuna-contract-dotnet';

  static const lockedRestore = '-p:RestoreLockedMode=true';

  @override
  Future<int> build(DevContext context) async => context.shell.run('dotnet', [
    'build',
    '${context.root}/$_package/src/Tuna.Contract/Tuna.Contract.csproj',
    lockedRestore,
    ..._dotnetVersionArgs(await context._buildStamp),
  ], workingDirectory: context.root);

  /// Runs the unit tests, then the shared-port probe that drives the .NET
  /// client against the Go gRPC server.
  @override
  Future<int> test(DevContext context) async {
    final code = await context.shell.run('dotnet', [
      'test',
      '${context.root}/$_package/tests/Tuna.Contract.Tests/Tuna.Contract.Tests.csproj',
      lockedRestore,
      ..._dotnetVersionArgs(await context._buildStamp),
    ], workingDirectory: context.root);
    if (code != 0) return code;
    return context.shell.run(
      'go',
      [
        'test',
        ..._goVersionArgs((await context._buildStamp).fullVersion),
        './transport',
        '-run',
        '^TestDotnetGRPCCompatibility\$',
        '-count=1',
      ],
      workingDirectory: '${context.root}/apps/tuna',
      environment: {'TUNA_TEST_DOTNET': '1', 'GOTOOLCHAIN': 'local'},
    );
  }
}

/// The Tuna Windows monitor (WPF). Its build publishes a framework-dependent
/// x64 application into `build/monitor-windows`, keeping the previous
/// output on failure; `install all` installs it under
/// `%LOCALAPPDATA%\Tuna\Monitor`.
class WindowsMonitorApp extends App {
  const WindowsMonitorApp();

  static const executable = 'TunaMonitor.exe';
  static const _package = 'apps/tuna-monitor-windows';

  @override
  String get name => 'monitor-windows';
  @override
  String get description => 'Tuna Windows monitor and controls';
  @override
  Set<String> get hosts => const {'windows'};

  @override
  Future<int> build(DevContext context) async {
    final stamp = await context._buildStamp;
    final target = '${context.buildRoot}/${this.name}';
    final output = Directory(File(target).parent.path);
    await output.create(recursive: true);
    final staging = await output.createTemp('.staging-monitor-windows-');
    try {
      final code = await context.shell.run('dotnet', [
        'publish',
        '${context.root}/$_package/src/Tuna.Monitor/Tuna.Monitor.csproj',
        '-c',
        'Release',
        '-o',
        staging.path,
        ..._dotnetVersionArgs(stamp),
        DotnetContractApp.lockedRestore,
      ], workingDirectory: context.root);
      if (code != 0) return code;
      if (!await File('${staging.path}/$executable').exists()) {
        context.err.writeln('Publish produced no $executable.');
        return 1;
      }
      final result = await replaceDirectory(staging.path, target);
      if (result != null) {
        context.err.writeln(result);
        return 1;
      }
    } finally {
      if (await staging.exists()) await staging.delete(recursive: true);
    }
    context.out.writeln('Built: $target/$executable');
    return 0;
  }

  @override
  Future<int> test(DevContext context) async => context.shell.run('dotnet', [
    'test',
    '${context.root}/$_package/tests/Tuna.Monitor.Core.Tests/Tuna.Monitor.Core.Tests.csproj',
    DotnetContractApp.lockedRestore,
    ..._dotnetVersionArgs(await context._buildStamp),
  ], workingDirectory: context.root);
}

class TunaMonitorApp extends App {
  const TunaMonitorApp();

  static const bundleName = 'Tuna Monitor.app';

  @override
  String get name => 'tuna-monitor-macos';
  @override
  String get description => 'Tuna macOS monitor and controls';
  @override
  Set<String> get hosts => const {'macos'};

  String _package(DevContext context) =>
      '${context.root}/apps/tuna-monitor-macos';

  @override
  Future<int> build(DevContext context) async {
    final stamp = await context._buildStamp;
    return buildMacBundle(
      context,
      package: this._package(context),
      executable: 'TunaMonitor',
      bundle: '${context.buildRoot}/tuna-monitor-macos/$bundleName',
      swiftArguments: [
        SwiftContractApp.resolvedOnly,
        ..._swiftVersionArgs(stamp.fullVersion),
      ],
      version: stamp.version,
      commit: stamp.commit,
    );
  }

  /// Runs the integration test against the isolated test broker when it has
  /// been built (`check all` builds tuna first); it is skipped otherwise.
  @override
  Future<int> test(DevContext context) async {
    final tuna = File('${context.buildRoot}/tuna/${TunaApp.testBroker}');
    final integration = await tuna.exists();
    if (!integration) {
      context.out.writeln(
        'Skipping the broker integration test: ${tuna.path} is not built.',
      );
    }
    return context.shell.run('swift', [
      'test',
      SwiftContractApp.resolvedOnly,
      ..._swiftVersionArgs((await context._buildStamp).fullVersion),
      '--package-path',
      this._package(context),
    ], environment: integration ? {'TUNA_MONITOR_TEST_TUNA': tuna.path} : null);
  }
}

final _bundleShortVersion = RegExp(
  r'(<key>CFBundleShortVersionString</key>\s*<string>)([^<]*)(</string>)',
);
final _bundleCommit = RegExp(
  r'(<key>TunaCommit</key>\s*<string>)([^<]*)(</string>)',
);

/// [plist] with its `CFBundleShortVersionString` set to [version], or null
/// when it does not declare exactly one.
String? stampBundleVersion(String plist, String version) {
  if (_bundleShortVersion.allMatches(plist).length != 1) return null;
  return plist.replaceFirstMapped(
    _bundleShortVersion,
    (match) => '${match[1]}$version${match[3]}',
  );
}

/// The `CFBundleShortVersionString` declared by [plist], if exactly one.
String? bundleShortVersion(String plist) {
  final matches = _bundleShortVersion.allMatches(plist).toList();
  return matches.length == 1 ? matches.single[2] : null;
}

/// Builds [executable] from the Swift [package] in release mode and replaces
/// the signed app [bundle], keeping the previous bundle on failure. A
/// [version] replaces the bundle's `CFBundleShortVersionString`.
Future<int> buildMacBundle(
  DevContext context, {
  required String package,
  required String executable,
  required String bundle,
  List<String> swiftArguments = const [],
  String? version,
  String? commit,
}) async {
  var code = await context.shell.run('swift', [
    'build',
    ...swiftArguments,
    '--package-path',
    package,
    '-c',
    'release',
  ]);
  if (code != 0) return code;
  final binary = File('$package/.build/release/$executable');
  if (!await binary.exists()) {
    context.err.writeln('Swift build produced no executable: ${binary.path}');
    return 1;
  }
  final output = Directory(File(bundle).parent.path);
  await output.create(recursive: true);
  final staging = await output.createTemp('.staging-');
  try {
    final staged = '${staging.path}/${bundle.split('/').last}';
    await Directory('$staged/Contents/MacOS').create(recursive: true);
    await binary.copy('$staged/Contents/MacOS/$executable');
    final info = File('$staged/Contents/Info.plist');
    await File('$package/Info.plist').copy(info.path);
    if (version != null) {
      var stamped = stampBundleVersion(await info.readAsString(), version);
      if (stamped == null) {
        context.err.writeln(
          '$package/Info.plist must declare one CFBundleShortVersionString; '
          'previous build kept.',
        );
        return 1;
      }
      if (commit != null) {
        if (_bundleCommit.allMatches(stamped).length != 1) {
          context.err.writeln(
            '$package/Info.plist must declare one TunaCommit; previous build kept.',
          );
          return 1;
        }
        stamped = stamped.replaceFirstMapped(
          _bundleCommit,
          (match) => '${match[1]}$commit${match[3]}',
        );
      }
      await info.writeAsString(stamped);
    }
    code = await context.shell.run('chmod', [
      '755',
      '$staged/Contents/MacOS/$executable',
    ]);
    if (code == 0) {
      code = await context.shell.run('codesign', [
        '--force',
        '--sign',
        '-',
        staged,
      ]);
    }
    if (code != 0) {
      context.err.writeln('Bundle signing failed; previous build kept.');
      return code;
    }
    final result = await replaceDirectory(staged, bundle);
    if (result != null) {
      context.err.writeln(result);
      return 1;
    }
  } finally {
    if (await staging.exists()) await staging.delete(recursive: true);
  }
  context.out.writeln('Built: $bundle');
  return 0;
}

/// Moves [source] to [target], replacing an existing directory so a failure
/// leaves either the old or the new copy in place. Returns an error message
/// on failure.
Future<String?> replaceDirectory(String source, String target) async {
  final existing = Directory(target);
  final backup = '$target.previous-$pid';
  final hadExisting = await existing.exists();
  if (hadExisting) {
    try {
      await existing.rename(backup);
    } on FileSystemException catch (error) {
      return 'Cannot replace $target: ${error.message}; it was not changed.';
    }
  }
  try {
    await Directory(source).rename(target);
  } on FileSystemException catch (error) {
    if (hadExisting) await Directory(backup).rename(target);
    return 'Cannot replace $target: ${error.message}; it was not changed.';
  }
  if (hadExisting) await Directory(backup).delete(recursive: true);
  return null;
}
