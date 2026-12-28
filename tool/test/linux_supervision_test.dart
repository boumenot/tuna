import 'dart:io';

import 'package:test/test.dart';
import 'package:tuna_tool/dev.dart';

import 'dev_test.dart' show fakeBuildGit, healthSource;

const executable = '/home/user name/.local/bin/tuna';

/// Records systemd operations instead of performing them.
class FakeLinuxServices implements LinuxServices {
  FakeLinuxServices(this.unitPathEntries);

  final List<String> unitPathEntries;
  LinuxUnit current = const LinuxUnit(loadState: 'not-found');
  List<LinuxProcess> running = [];
  final calls = <String>[];
  String? readyLog;
  bool stopKills = true;
  bool reloadFails = false;
  int reloadFailures = 0;
  int enableFailures = 0;
  int startFailures = 0;
  int failOnStop = 0;
  LinuxProcess? runnerAfterRollbackStop;
  (String, String)? unitOnFailedStart;
  int pauses = 0;

  @override
  Future<List<String>> unitPath() async => this.unitPathEntries;

  @override
  Future<LinuxUnit> unit(String name) async {
    expect(name, linuxUnitName);
    return this.current;
  }

  @override
  Future<List<LinuxProcess>> processes() async => this.running;

  @override
  Future<void> createPrivateLog(String log) async {
    this.calls.add('create-log');
    await File(log).create(recursive: true);
  }

  @override
  Future<void> daemonReload() async {
    this.calls.add('daemon-reload');
    if (this.reloadFailures > 0) {
      this.reloadFailures--;
      throw const FileSystemException('daemon-reload failed');
    }
    if (this.reloadFails) {
      throw const FileSystemException('daemon-reload failed');
    }
  }

  @override
  Future<void> enable(String name) async {
    this.calls.add('enable');
    if (this.enableFailures > 0) {
      this.enableFailures--;
      throw const FileSystemException('enable failed');
    }
  }

  @override
  Future<void> disable(String name) async => this.calls.add('disable');

  @override
  Future<void> start(String name) async {
    this.calls.add('start');
    if (this.startFailures > 0) {
      this.startFailures--;
      final changed = this.unitOnFailedStart;
      if (changed != null) await File(changed.$1).writeAsString(changed.$2);
      throw const FileSystemException('start failed');
    }
    final log = this.readyLog;
    if (log != null) {
      await File(log).writeAsString(
        'ready on 127.0.0.1:49783 with capacity 4\n',
        mode: FileMode.append,
      );
    }
  }

  @override
  Future<void> stop(String name) async {
    this.calls.add('stop');
    final stops = this.calls.where((call) => call == 'stop').length;
    if (stops == this.failOnStop) {
      throw const FileSystemException('stop failed');
    }
    if (this.stopKills) {
      this.running = [
        for (final process in this.running)
          if (process.pid != this.current.mainPid) process,
      ];
    }
    if (stops == 2 && this.runnerAfterRollbackStop != null) {
      this.running.add(this.runnerAfterRollbackStop!);
    }
  }

  @override
  Future<void> pause(Duration duration) async => this.pauses++;
}

/// A drive-relative POSIX-style path to [directory], so Windows hosts can run
/// the Linux tests on the temporary directory's drive.
String posix(Directory directory) => Platform.isWindows
    ? directory.path.substring(2).replaceAll(r'\', '/')
    : directory.path;

/// A minimal ELF64 little-endian x86-64 position-independent executable header.
List<int> linuxExecutable() {
  final bytes = List<int>.filled(64, 0);
  bytes.setAll(0, [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1]);
  bytes[16] = 3;
  bytes[18] = 0x3e;
  return bytes;
}

/// Builds ELF executables and hashes with a deterministic digest.
const _maintenance =
    '{"queueMode":"QUEUE_MODE_MAINTENANCE","maintenanceQuiescent":true}';
const _draining =
    '{"queueMode":"QUEUE_MODE_MAINTENANCE","maintenanceQuiescent":false}';

class LinuxShell implements Shell {
  final captured = <List<String>>[];
  final environments = <Map<String, String>?>[];
  List<int> built = linuxExecutable();
  int mode = 0x1ed;
  int? stagedMode;
  bool realFileModes = false;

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
  Future<int> fileMode(String path) async {
    if (this.realFileModes) return (await File(path).stat()).mode;
    return path.contains('.tuna-install-')
        ? this.stagedMode ?? this.mode
        : this.mode;
  }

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
    if (executable != '/usr/bin/sha256sum') {
      throw StateError('Unexpected command: $executable');
    }
    final bytes = await File(arguments.last).readAsBytes();
    final digest = bytes.fold<int>(
      0,
      (value, byte) => (value * 31 + byte) & 0x7fffffff,
    );
    return ProcessResult(
      0,
      0,
      '${digest.toRadixString(16).padLeft(64, '0')}  ${arguments.last}\n',
      '',
    );
  }

  @override
  Future<int> run(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
  }) async {
    this.environments.add(environment);
    if (executable == 'go' && arguments.first == 'build') {
      final output = arguments[arguments.indexOf('-o') + 1];
      await File(output).writeAsBytes(this.built);
      if (this.realFileModes) {
        final chmod = await Process.run('/bin/chmod', ['755', output]);
        if (chmod.exitCode != 0) {
          throw ProcessException('/bin/chmod', [
            '755',
            output,
          ], '${chmod.stderr}');
        }
      }
    }
    return 0;
  }
}

void main() {
  group('renderLinuxUnit', () {
    test('restarts forever after 30 seconds with private output', () {
      final unit = renderLinuxUnit(
        executable: '/home/u/.local/bin/tuna',
        log: '/home/u/.local/state/tuna/service.log',
      );
      for (final line in [
        'StartLimitIntervalSec=0',
        'Type=exec',
        'ExecStart="/home/u/.local/bin/tuna" service --port 49783',
        'Restart=always',
        'RestartSec=30',
        'TimeoutStopSec=30',
        'UMask=0077',
        'StandardOutput=append:/home/u/.local/state/tuna/service.log',
        'StandardError=append:/home/u/.local/state/tuna/service.log',
        'WantedBy=default.target',
      ]) {
        expect(unit.split('\n'), contains(line));
      }
    });

    test('keeps the process view runners and job cgroups need', () {
      final unit = renderLinuxUnit(
        executable: '/home/u/.local/bin/tuna',
        log: '/home/u/.local/state/tuna/service.log',
      );
      final keys = [
        for (final line in unit.split('\n'))
          if (line.contains('=')) line.substring(0, line.indexOf('=')),
      ];
      for (final directive in linuxForbiddenUnitDirectives) {
        expect(keys, isNot(contains(directive)), reason: directive);
      }
    });

    test('escapes specifiers and variables', () {
      final unit = renderLinuxUnit(
        executable: '/home/a b/100%/x/tuna',
        log: '/home/a b/100%/service.log',
        port: 49790,
      );
      expect(
        unit,
        contains('ExecStart="/home/a b/100%%/x/tuna" service --port 49790'),
      );
      expect(
        unit,
        contains('StandardOutput=append:/home/a b/100%%/service.log'),
      );
      expect(linuxUnitExecStart(unit), [
        '/home/a b/100%/x/tuna',
        'service',
        '--port',
        '49790',
      ]);
    });

    test('rejects paths and ports the unit cannot represent', () {
      for (final (binary, log, port) in [
        ('tuna', '/l', 1),
        ('/t', 'l', 1),
        ('/t"x', '/l', 1),
        ('/t\\x', '/l', 1),
        (r'/t$x', '/l', 1),
        ("/t'x", '/l', 1),
        ('/t\nx', '/l', 1),
        ('/t ', '/l', 1),
        ('/same', '/same', 1),
        ('/t', '/l', 0),
        ('/t', '/l', 65536),
      ]) {
        expect(
          () => renderLinuxUnit(executable: binary, log: log, port: port),
          throwsFormatException,
          reason: '$binary $log $port',
        );
      }
    });
  });

  test('linuxUnitExecStart refuses commands it does not write', () {
    expect(linuxUnitExecStart('ExecStart=/t service\n'), ['/t', 'service']);
    for (final unit in [
      '[Service]\nType=exec\n',
      'ExecStart=/t service\nExecStart=/t service\n',
      'ExecStart=-/t service\n',
      'ExecStart=/t \\\n service\n',
      'ExecStart=%h/t service\n',
      r'ExecStart=$HOME/t service'
          '\n',
      "ExecStart='/t' service\n",
      'ExecStart="/t"x service\n',
      'ExecStart="/t\\x" service\n',
    ]) {
      expect(linuxUnitExecStart(unit), isNull, reason: unit);
    }
  });

  test('parses systemctl show and /proc output', () {
    expect(parseSystemctlShow('LoadState=loaded\nDropInPaths=\nX=a=b\n'), {
      'LoadState': 'loaded',
      'DropInPaths': '',
      'X': 'a=b',
    });
    expect(
      parseProcStatus(
        'Name:\ttuna\nUmask:\t0077\nUid:\t1000\t1000\t1000\t1000\n',
      ),
      ('tuna', 1000),
    );
    expect(parseProcStatus('Name:\ttuna\n'), isNull);
    expect(
      parseProcCmdline('/t\u0000service\u0000--port\u00001\u0000'.codeUnits),
      ['/t', 'service', '--port', '1'],
    );
  });

  group('LinuxSupervision', () {
    late Directory temp;
    late String home;
    late String unitDirectory;
    late String unitFile;
    late String log;
    late FakeLinuxServices services;
    late StringBuffer out;
    late StringBuffer err;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('tuna-linux-');
      home = posix(temp);
      unitDirectory = '$home/.config/systemd/user';
      unitFile = '$unitDirectory/$linuxUnitName';
      log = '$home/.local/state/tuna/service.log';
      services = FakeLinuxServices(['/etc/systemd/user', unitDirectory]);
      out = StringBuffer();
      err = StringBuffer();
    });

    tearDown(() => temp.delete(recursive: true));

    Future<LinuxSupervision> inspect({String binary = executable}) =>
        LinuxSupervision.inspect(
          services: services,
          out: out,
          err: err,
          home: home,
          executable: binary,
          log: log,
        );

    Future<void> installUnit(String contents, {bool active = true}) async {
      await Directory(unitDirectory).create(recursive: true);
      await File(unitFile).writeAsString(contents);
      services.current = LinuxUnit(
        loadState: 'loaded',
        activeState: active ? 'active' : 'inactive',
        unitFileState: 'enabled',
        fragmentPath: unitFile,
        mainPid: active ? 42 : 0,
      );
      if (active) {
        services.running = [
          const LinuxProcess(
            pid: 42,
            executable: executable,
            arguments: ['service', '--port', '49783'],
          ),
        ];
      }
    }

    test('refuses without a user manager loading the unit directory', () async {
      services = FakeLinuxServices(['/etc/systemd/user']);
      await expectLater(
        inspect(),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            contains('does not load units from'),
          ),
        ),
      );
    });

    test('first install writes, enables and starts the unit', () async {
      final supervision = await inspect();
      expect(supervision.unit, isNull);
      await supervision.stop();
      services.readyLog = log;
      await supervision.activate();
      expect(services.calls, [
        'create-log',
        'daemon-reload',
        'enable',
        'start',
      ]);
      expect(
        await File(unitFile).readAsString(),
        renderLinuxUnit(executable: executable, log: log),
      );
      expect(File('$unitFile.tuna-install').existsSync(), isFalse);
      expect(out.toString(), contains('Broker ready on 127.0.0.1:49783'));
    });

    test('does not overwrite a leftover unit staging file', () async {
      await Directory(unitDirectory).create(recursive: true);
      final staged = File('$unitFile.tuna-install');
      await staged.writeAsString('keep this recovery file');
      final supervision = await inspect();
      await expectLater(
        supervision.activate(),
        throwsA(isA<FileSystemException>()),
      );
      expect(await staged.readAsString(), 'keep this recovery file');
      expect(File(unitFile).existsSync(), isFalse);
      expect(services.calls, ['create-log']);
    });

    test(
      'upgrade stops only the supervised broker and keeps the unit',
      () async {
        const custom =
            '[Service]\nExecStart="$executable" service --port 49783 '
            '--capacity 4\n';
        await installUnit(custom);
        await Directory(File(log).parent.path).create(recursive: true);
        await File(log).writeAsString('ready on 127.0.0.1:1 earlier\n');
        final supervision = await inspect();
        expect(supervision.supervised, isTrue);
        await supervision.stop();
        expect(services.calls, ['stop']);
        services.readyLog = log;
        await supervision.activate();
        expect(services.calls, ['stop', 'create-log', 'enable', 'start']);
        expect(await File(unitFile).readAsString(), custom);
        expect(out.toString(), contains('127.0.0.1:49783'));
        expect(out.toString(), isNot(contains('127.0.0.1:1 ')));
      },
    );

    test('refuses runners and other brokers before any change', () async {
      await installUnit('ExecStart="$executable" service\n');
      services.running = [
        ...services.running,
        const LinuxProcess(
          pid: 77,
          executable: executable,
          arguments: ['--port', '49783', '--', 'make'],
        ),
        const LinuxProcess(
          pid: 78,
          executable: '/other/tuna',
          arguments: ['service'],
        ),
      ];
      await expectLater(
        inspect(),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            contains('PIDs 77, 78'),
          ),
        ),
      );
      expect(services.calls, isEmpty);
    });

    test('refuses a broker running without the unit', () async {
      services.running = [
        const LinuxProcess(
          pid: 9,
          executable: executable,
          arguments: ['service'],
        ),
      ];
      await expectLater(inspect(), throwsA(isA<FileSystemException>()));
    });

    test('refuses units it does not manage', () async {
      Future<void> refuses(String why) async {
        await expectLater(
          inspect(),
          throwsA(isA<FileSystemException>()),
          reason: why,
        );
        expect(services.calls, isEmpty, reason: why);
      }

      await installUnit('ExecStart="/elsewhere/tuna" service\n');
      await refuses('foreign executable');
      await installUnit('ExecStart="$executable" supervise\n');
      await refuses('foreign command');
      await installUnit('ExecStart="$executable" service\n');
      services.current = LinuxUnit(
        loadState: 'loaded',
        fragmentPath: unitFile,
        dropInPaths: ['$unitFile.d/override.conf'],
      );
      await refuses('drop-in');
      services.current = const LinuxUnit(loadState: 'masked');
      await refuses('masked');
      services.current = const LinuxUnit(loadState: 'not-found');
      await refuses('unit file not loaded');
    });

    test('refuses existing units that alter the broker process view', () async {
      for (final (directive, value) in [
        ('Delegate', 'yes'),
        ('KillMode', 'process'),
        ('PrivateUsers', 'yes'),
        ('ProtectControlGroups', 'yes'),
      ]) {
        await installUnit(
          '[Service]\nExecStart="$executable" service\n$directive=$value\n',
        );
        await expectLater(
          inspect(),
          throwsA(
            isA<FileSystemException>().having(
              (error) => error.message,
              'message',
              contains(directive),
            ),
          ),
        );
        expect(services.calls, isEmpty);
      }

      await installUnit(
        '[Service]\n# PrivateUsers=yes\n; Delegate=yes\n'
        'ExecStart="$executable" service\n',
      );
      expect((await inspect()).supervised, isTrue);
    });

    test('refuses unsupported unit enablement states', () async {
      await installUnit('ExecStart="$executable" service\n', active: false);
      for (final state in ['enabled-runtime', 'linked', 'static', '']) {
        services.current = LinuxUnit(
          loadState: 'loaded',
          unitFileState: state,
          fragmentPath: unitFile,
        );
        await expectLater(
          inspect(),
          throwsA(
            isA<FileSystemException>().having(
              (error) => error.message,
              'message',
              contains('enablement state'),
            ),
          ),
          reason: state,
        );
        expect(services.calls, isEmpty);
      }
    });

    test('restores the previous running state after a failure', () async {
      await installUnit('ExecStart="$executable" service\n');
      final supervision = await inspect();
      await supervision.disable();
      expect(services.calls, ['stop', 'disable']);
      await supervision.restoreRunning();
      expect(services.calls, ['stop', 'disable', 'enable', 'start']);
      expect(err.toString(), contains('Restarted the previous'));
      await supervision.restoreRunning();
      expect(services.calls, hasLength(4));
    });

    test('does not start a previously stopped unit on restore', () async {
      await installUnit('ExecStart="$executable" service\n', active: false);
      final supervision = await inspect();
      await supervision.disable();
      await supervision.restoreRunning();
      expect(services.calls, ['disable', 'enable']);
    });

    test('fails when the broker outlives the stop timeout', () async {
      await installUnit('ExecStart="$executable" service\n');
      services.stopKills = false;
      final supervision = await inspect();
      await expectLater(
        supervision.stop(),
        throwsA(isA<FileSystemException>()),
      );
      expect(services.pauses, greaterThan(0));
    });

    test('reports a readiness timeout without stopping the unit', () async {
      final supervision = await inspect();
      await expectLater(
        supervision.activate(),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            contains('did not report readiness'),
          ),
        ),
      );
      expect(services.calls.last, 'start');
    });
  });

  group('Linux install all and uninstall all', () {
    late Directory temp;
    late String root;
    late String home;
    late String runner;
    late String unitFile;
    late String log;
    late LinuxShell shell;
    late FakeLinuxServices services;
    late StringBuffer out;
    late StringBuffer err;

    Future<int> dev(List<String> arguments) => runDev(
      arguments,
      DevContext(
        root: root,
        os: 'linux',
        dart: 'dart',
        home: home,
        shell: shell,
        linuxServices: services,
        out: out,
        err: err,
      ),
    );

    /// The state the user manager reports after a successful install.
    void supervised() {
      services.current = LinuxUnit(
        loadState: 'loaded',
        activeState: 'active',
        unitFileState: 'enabled',
        fragmentPath: unitFile,
        mainPid: 42,
      );
      services.running = [
        LinuxProcess(pid: 42, executable: runner, arguments: const ['service']),
      ];
      services.calls.clear();
    }

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('tuna-linux-install-');
      root = '${temp.path}/checkout';
      await File('$root/apps/tuna/contract/health.go')
          .create(recursive: true)
          .then((file) => file.writeAsString(healthSource));
      home = '${posix(temp)}/home';
      runner = '$home/.local/bin/tuna';
      unitFile = '$home/.config/systemd/user/$linuxUnitName';
      log = '$home/.local/state/tuna/service.log';
      shell = LinuxShell();
      services = FakeLinuxServices([
        '/etc/systemd/user',
        '$home/.config/systemd/user',
      ])..readyLog = log;
      out = StringBuffer();
      err = StringBuffer();
    });

    tearDown(() => temp.delete(recursive: true));

    test('installs the validated runner under the user unit', () async {
      expect(await dev(['check', 'all']), 0, reason: '$err');
      expect(
        shell.environments.first,
        allOf(containsPair('GOOS', 'linux'), containsPair('GOARCH', 'amd64')),
      );
      expect(await dev(['install', 'all']), 0, reason: '$err');
      expect(await File(runner).readAsBytes(), linuxExecutable());
      expect(
        await File(unitFile).readAsString(),
        renderLinuxUnit(executable: runner, log: log),
      );
      expect(services.calls, [
        'create-log',
        'daemon-reload',
        'enable',
        'start',
      ]);
      expect(
        File('$home/.local/bin/${TunaApp.testBroker}').existsSync(),
        false,
      );
      expect('$out', contains('Broker ready on 127.0.0.1:49783'));
      expect(
        shell.captured.map((c) => c.first),
        everyElement(isIn(['git', '/usr/bin/sha256sum'])),
      );

      // An upgrade stops only the supervised broker and keeps the unit.
      supervised();
      await File(unitFile)
          .writeAsString('ExecStart="$runner" service --capacity 2\n');
      expect(await dev(['check', 'all']), 0, reason: '$err');
      expect(await dev(['install', 'all']), 0, reason: '$err');
      expect(services.calls, ['stop', 'create-log', 'enable', 'start']);
      expect(await File(unitFile).readAsString(), contains('--capacity 2'));
    });

    test('refuses runners holding jobs before any change', () async {
      expect(await dev(['check', 'all']), 0, reason: '$err');
      expect(await dev(['install', 'all']), 0, reason: '$err');
      supervised();
      services.running = [
        ...services.running,
        LinuxProcess(pid: 77, executable: runner, arguments: const ['make']),
      ];
      shell.built = [...linuxExecutable(), 1];
      expect(await dev(['check', 'all']), 0, reason: '$err');
      expect(await dev(['install', 'all']), 1);
      expect('$err', contains('PIDs 77'));
      expect(services.calls, isEmpty);
      expect(await File(runner).readAsBytes(), linuxExecutable());
    });

    test('swaps a quiescent maintenance broker while runners wait', () async {
      expect(await dev(['check', 'all']), 0, reason: '$err');
      expect(await dev(['install', 'all']), 0, reason: '$err');
      supervised();
      const waiting = ['--port', '49783', '--', 'make'];
      services.running = [
        ...services.running,
        LinuxProcess(pid: 77, executable: runner, arguments: waiting),
      ];
      shell.built = [...linuxExecutable(), 1];
      expect(await dev(['check', 'all']), 0, reason: '$err');
      shell.brokerStatus = _draining;
      expect(await dev(['install', 'all']), 1);
      expect('$err', contains('PIDs 77'));
      expect(services.calls, isEmpty);

      shell.brokerStatus = _maintenance;
      shell.protocol = (executable) => executable == runner ? (1, 1) : (2, 2);
      err.clear();
      expect(await dev(['install', 'all']), 1);
      expect('$err', contains('drain'));
      expect(services.calls, isEmpty);
      expect(await File(runner).readAsBytes(), linuxExecutable());

      shell.protocol = (_) => (2, 2);
      out.clear();
      expect(await dev(['install', 'all']), 0, reason: '$err');
      expect(services.calls, ['stop', 'create-log', 'enable', 'start']);
      expect(services.running.map((p) => p.pid), contains(77));
      expect(await File(runner).readAsBytes(), shell.built);
      expect('$out', contains('tuna maintenance end'));
    });

    test(
      'a failed start after a schema change keeps the new runner stopped',
      () async {
        expect(await dev(['check', 'all']), 0, reason: '$err');
        expect(await dev(['install', 'all']), 0, reason: '$err');
        supervised();
        shell.built = [...linuxExecutable(), 1];
        expect(await dev(['check', 'all']), 0, reason: '$err');
        shell.schema = (path) => path.endsWith('previous') ? 6 : 7;
        services.startFailures = 1;
        expect(await dev(['install', 'all']), 1);
        expect('$err', contains('schema 6 to 7'));
        expect('$err', contains('Recovery artifacts retained'));
        expect(await File(runner).readAsBytes(), shell.built);
        expect(services.calls, [
          'stop',
          'create-log',
          'enable',
          'start',
          'stop',
        ]);
      },
    );

    test('failed first start removes the new runner and unit', () async {
      expect(await dev(['check', 'all']), 0, reason: '$err');
      services.startFailures = 1;
      expect(await dev(['install', 'all']), 1);
      expect('$err', contains('start failed'));
      expect(File(runner).existsSync(), isFalse);
      expect(File(unitFile).existsSync(), isFalse);
      expect(services.calls, [
        'create-log',
        'daemon-reload',
        'enable',
        'start',
        'stop',
        'disable',
        'daemon-reload',
      ]);
    });

    test('failed first reload restores the absence of the unit', () async {
      expect(await dev(['check', 'all']), 0, reason: '$err');
      services.reloadFailures = 1;
      expect(await dev(['install', 'all']), 1);
      expect('$err', contains('daemon-reload failed'));
      expect(File(runner).existsSync(), isFalse);
      expect(File(unitFile).existsSync(), isFalse);
      expect(services.calls, ['create-log', 'daemon-reload', 'daemon-reload']);
    });

    test('failed enable leaves a previously disabled unit disabled', () async {
      expect(await dev(['check', 'all']), 0, reason: '$err');
      expect(await dev(['install', 'all']), 0, reason: '$err');
      services.current = LinuxUnit(
        loadState: 'loaded',
        unitFileState: 'disabled',
        fragmentPath: unitFile,
      );
      services.running = [];
      services.calls.clear();
      shell.built = [...linuxExecutable(), 1];
      expect(await dev(['check', 'all']), 0, reason: '$err');
      services.enableFailures = 1;
      expect(await dev(['install', 'all']), 1);
      expect('$err', contains('enable failed'));
      expect(await File(runner).readAsBytes(), linuxExecutable());
      expect(services.calls, ['create-log', 'enable', 'disable']);
    });

    test(
      'failed upgrade start restores the previous runner and broker',
      () async {
        expect(await dev(['check', 'all']), 0, reason: '$err');
        expect(await dev(['install', 'all']), 0, reason: '$err');
        supervised();
        shell.built = [...linuxExecutable(), 1];
        expect(await dev(['check', 'all']), 0, reason: '$err');
        services.startFailures = 1;
        expect(await dev(['install', 'all']), 1);
        expect('$err', contains('start failed'));
        expect('$err', contains('Restarted the previous supervised broker'));
        expect(await File(runner).readAsBytes(), linuxExecutable());
        expect(services.calls, [
          'stop',
          'create-log',
          'enable',
          'start',
          'stop',
          'start',
        ]);
      },
    );

    test('readiness timeout restores an inactive disabled unit', () async {
      expect(await dev(['check', 'all']), 0, reason: '$err');
      expect(await dev(['install', 'all']), 0, reason: '$err');
      services.current = LinuxUnit(
        loadState: 'loaded',
        unitFileState: 'disabled',
        fragmentPath: unitFile,
      );
      services.running = [];
      services.calls.clear();
      services.readyLog = null;
      shell.built = [...linuxExecutable(), 1];
      expect(await dev(['check', 'all']), 0, reason: '$err');
      expect(await dev(['install', 'all']), 1);
      expect('$err', contains('did not report readiness'));
      expect(await File(runner).readAsBytes(), linuxExecutable());
      expect(services.calls, [
        'create-log',
        'enable',
        'start',
        'stop',
        'disable',
      ]);
    });

    test(
      'preserves the previous runner if rollback cannot stop the unit',
      () async {
        expect(await dev(['check', 'all']), 0, reason: '$err');
        expect(await dev(['install', 'all']), 0, reason: '$err');
        supervised();
        shell.built = [...linuxExecutable(), 1];
        expect(await dev(['check', 'all']), 0, reason: '$err');
        services.startFailures = 1;
        services.failOnStop = 2;
        expect(await dev(['install', 'all']), 1);
        expect('$err', contains('stop failed'));
        expect('$err', contains('Recovery artifacts retained'));
        expect(await File(runner).readAsBytes(), shell.built);
        final bin = Directory('$home/.local/bin');
        final recovery = bin.listSync().whereType<Directory>().singleWhere(
          (entry) => entry.path.contains('.tuna-install-'),
        );
        expect(
          await File('${recovery.path}/previous').readAsBytes(),
          linuxExecutable(),
        );
        expect(services.calls.where((call) => call == 'start'), hasLength(1));
      },
    );

    test('does not change a unit replaced during failed activation', () async {
      expect(await dev(['check', 'all']), 0, reason: '$err');
      const foreign = '[Service]\nExecStart=/other/program\n';
      services.startFailures = 1;
      services.unitOnFailedStart = (unitFile, foreign);
      expect(await dev(['install', 'all']), 1);
      expect('$err', contains('changed during installation'));
      expect('$err', contains('Recovery artifacts retained'));
      expect(await File(unitFile).readAsString(), foreign);
      expect(services.calls, [
        'create-log',
        'daemon-reload',
        'enable',
        'start',
      ]);
    });

    test(
      'preserves the previous runner if a job starts during rollback',
      () async {
        expect(await dev(['check', 'all']), 0, reason: '$err');
        expect(await dev(['install', 'all']), 0, reason: '$err');
        supervised();
        shell.built = [...linuxExecutable(), 1];
        expect(await dev(['check', 'all']), 0, reason: '$err');
        services.startFailures = 1;
        services.runnerAfterRollbackStop = LinuxProcess(
          pid: 77,
          executable: runner,
          arguments: const ['make'],
        );
        expect(await dev(['install', 'all']), 1);
        expect('$err', contains('PIDs 77'));
        expect('$err', contains('Recovery artifacts retained'));
        expect(await File(runner).readAsBytes(), shell.built);
        final recovery = Directory('$home/.local/bin')
            .listSync()
            .whereType<Directory>()
            .singleWhere((entry) => entry.path.contains('.tuna-install-'));
        expect(
          await File('${recovery.path}/previous').readAsBytes(),
          linuxExecutable(),
        );
        expect(services.calls.where((call) => call == 'start'), hasLength(1));
      },
    );

    test('rejects artifacts that are not Linux x86-64 executables', () async {
      shell.built = [0x7f, 0x45, 0x4c, 0x46, 1, 1];
      expect(await dev(['check', 'all']), 1);
      expect('$err', contains('Linux x86-64 ELF'));
      shell.built = linuxExecutable();
      shell.mode = 0x1a4;
      err.clear();
      expect(await dev(['check', 'all']), 1);
      expect('$err', contains('Executable permissions'));
    });

    test('installs an owner-executable staged runner', () async {
      shell.stagedMode = 0x1c0;
      expect(await dev(['check', 'all']), 0, reason: '$err');
      expect(await dev(['install', 'all']), 0, reason: '$err');
      expect(await File(runner).readAsBytes(), linuxExecutable());
    });

    test('installs under a restrictive umask on Linux', () async {
      const childFlag = 'TUNA_TEST_LINUX_UMASK_CHILD';
      const testName = 'installs under a restrictive umask on Linux';
      if (Platform.environment[childFlag] == '1') {
        shell.realFileModes = true;
        expect(await dev(['check', 'all']), 0, reason: '$err');
        expect(await dev(['install', 'all']), 0, reason: '$err');
        expect((await File(runner).stat()).mode & 0x1ff, 0x1c0);
        return;
      }
      final child = await Process.run(
        '/bin/sh',
        [
          '-c',
          r'umask 077; exec "$@"',
          'sh',
          Platform.resolvedExecutable,
          'test',
          'tool/test/linux_supervision_test.dart',
          '--plain-name',
          testName,
          '--reporter',
          'expanded',
        ],
        environment: {childFlag: '1'},
      );
      expect(child.exitCode, 0, reason: '${child.stdout}\n${child.stderr}');
      expect(child.stdout, contains('All tests passed!'));
    }, skip: !Platform.isLinux);

    test('uninstall stops and removes the unit and keeps state', () async {
      expect(await dev(['check', 'all']), 0, reason: '$err');
      expect(await dev(['install', 'all']), 0, reason: '$err');
      supervised();
      expect(await dev(['uninstall', 'all']), 0, reason: '$err');
      expect(services.calls, ['stop', 'disable', 'daemon-reload']);
      expect(File(runner).existsSync(), isFalse);
      expect(File(unitFile).existsSync(), isFalse);
      expect(File(log).existsSync(), isTrue);
      expect('$out', contains('removed $linuxUnitName and its broker'));

      services.current = const LinuxUnit(loadState: 'not-found');
      services.calls.clear();
      out.clear();
      expect(await dev(['uninstall', 'all']), 0, reason: '$err');
      expect('$out', contains('not installed'));
      expect(services.calls, isEmpty);
    });

    test('uninstall restores the unit and broker after a failure', () async {
      expect(await dev(['check', 'all']), 0, reason: '$err');
      expect(await dev(['install', 'all']), 0, reason: '$err');
      supervised();
      services.reloadFails = true;
      expect(await dev(['uninstall', 'all']), 1);
      expect(services.calls, [
        'stop',
        'disable',
        'daemon-reload',
        'enable',
        'start',
      ]);
      expect(File(runner).existsSync(), isTrue);
      expect(File(unitFile).existsSync(), isTrue);
      expect('$err', contains('Restarted the previous'));
    });
  });
}
