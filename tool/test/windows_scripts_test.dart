import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

void main() {
  group('Windows development scripts', () {
    late Directory temporary;
    late Directory checkout;
    late Directory bin;
    late Directory repo;
    late Map<String, String> environment;

    Future<void> fakeCommand(String name, String output) async {
      await File('${bin.path}/$name.cmd')
          .writeAsString('@echo off\r\necho $output\r\nexit /b 0\r\n');
    }

    Future<ProcessResult> runScript(String name, List<String> arguments) {
      final systemRoot = Platform.environment['SystemRoot']!;
      return Process.run(
        '$systemRoot\\System32\\WindowsPowerShell\\v1.0\\powershell.exe',
        [
          '-NoProfile',
          '-NonInteractive',
          '-File',
          '${checkout.path}/tool/$name',
          ...arguments,
        ],
        workingDirectory: checkout.path,
        environment: environment,
      );
    }

    setUp(() async {
      temporary = await Directory.systemTemp.createTemp('tuna script ');
      checkout = Directory('${temporary.path}/checkout with spaces');
      bin = Directory('${temporary.path}/bin');
      await Directory('${checkout.path}/tool').create(recursive: true);
      await bin.create();
      repo = Directory.current;
      while (!await File('${repo.path}/flake.nix').exists()) {
        final parent = repo.parent;
        if (parent.path == repo.path) {
          throw StateError('Cannot find repository root');
        }
        repo = parent;
      }
      final systemRoot = Platform.environment['SystemRoot']!;
      environment = {
        'PATH':
            '${bin.path};$systemRoot\\System32;'
            '$systemRoot\\System32\\WindowsPowerShell\\v1.0',
      };
    });

    tearDown(() => temporary.delete(recursive: true));

    test('CI bootstrap refuses a developer or self-hosted machine', () async {
      await File('${repo.path}/tool/ci-windows.ps1')
          .copy('${checkout.path}/tool/ci-windows.ps1');
      environment['GITHUB_ACTIONS'] = 'false';
      final local = await runScript('ci-windows.ps1', []);
      expect(local.exitCode, isNot(0));
      expect(
        '${local.stdout}\n${local.stderr}',
        contains('disposable GitHub-hosted Windows x64 job'),
      );

      environment.addAll({
        'GITHUB_ACTIONS': 'true',
        'RUNNER_ENVIRONMENT': 'self-hosted',
        'RUNNER_OS': 'Windows',
        'RUNNER_ARCH': 'X64',
        'RUNNER_TEMP': temporary.path,
      });
      final selfHosted = await runScript('ci-windows.ps1', []);
      expect(selfHosted.exitCode, isNot(0));
      expect(
        await Directory('${temporary.path}/tuna-toolchain').exists(),
        isFalse,
      );
    });

    test('CI prepares Go temp before checks and stops on failure', () async {
      await File('${repo.path}/tool/ci-windows.ps1')
          .copy('${checkout.path}/tool/ci-windows.ps1');
      await File('${checkout.path}/tool/setup-windows-toolchain.ps1')
          .writeAsString('exit 0\r\n');
      await File('${checkout.path}/tool/check-windows-toolchain.ps1')
          .writeAsString(r'''
$root = Split-Path -Parent $PSScriptRoot
$sdk = Join-Path $env:RUNNER_TEMP 'tuna-toolchain'
if ($env:GOTMPDIR -ne (Join-Path $root 'build\go-tmp') -or
    -not (Test-Path -LiteralPath $env:GOTMPDIR -PathType Container)) {
    throw 'Go temp directory is not ready for the toolchain check.'
}
if ($env:GOCACHE -ne (Join-Path $sdk 'go-build-cache') -or
    $env:GOPATH -ne (Join-Path $sdk 'go-work') -or
    $env:PUB_CACHE -ne (Join-Path $sdk 'pub-cache')) {
    throw 'CI cache locations changed.'
}
''');
      await File('${bin.path}/dart.cmd').writeAsString(
        '@echo off\r\n'
        'if "%1"=="analyze" exit /b 23\r\n'
        'exit /b 0\r\n',
      );
      environment.addAll({
        'GITHUB_ACTIONS': 'true',
        'RUNNER_ENVIRONMENT': 'github-hosted',
        'RUNNER_OS': 'Windows',
        'RUNNER_ARCH': 'X64',
        'RUNNER_TEMP': temporary.path,
        'GOTMPDIR': temporary.path,
      });
      final failed = await runScript('ci-windows.ps1', []);
      expect(failed.exitCode, isNot(0));
      expect(
        '${failed.stdout}\n${failed.stderr}',
        contains('dart analyze failed (exit 23)'),
      );
      expect(await Directory('${temporary.path}/tuna-ci').exists(), isFalse);
    });

    test(
      'toolchain check accepts matching versions and rejects drift',
      () async {
        final script = File('${repo.path}/tool/check-windows-toolchain.ps1');
        expect(
          await script.exists(),
          isTrue,
          reason: 'Windows checker is missing',
        );
        await script.copy('${checkout.path}/tool/check-windows-toolchain.ps1');
        await File('${checkout.path}/tool/windows-toolchain.json')
            .writeAsString(
              jsonEncode({
                'versions': {
                  'dart': '3.14.123',
                  'dotnet': '10.0.77',
                  'go': '1.27.50',
                  'protoc': '36.77',
                  'protoc-gen-go': '1.36.80',
                  'protoc-gen-go-grpc': '1.6.80',
                  'tlaplus': '1.8.0',
                },
              }),
            );
        await fakeCommand(
          'dart',
          'Dart SDK version: 3.14.123 (stable) on "windows_x64"',
        );
        await fakeCommand('go', 'go version go1.27.50 windows/amd64');
        await fakeCommand('dotnet', '10.0.77');
        await fakeCommand('protoc', 'libprotoc 36.77');
        await fakeCommand('protoc-gen-go', 'protoc-gen-go.exe v1.36.80');
        await fakeCommand(
          'protoc-gen-go-grpc',
          'protoc-gen-go-grpc.exe 1.6.80',
        );

        final valid = await runScript('check-windows-toolchain.ps1', []);
        expect(valid.exitCode, 0, reason: '${valid.stdout}\n${valid.stderr}');
        await fakeCommand('go', 'go version go1.27.51 windows/amd64');
        final drift = await runScript('check-windows-toolchain.ps1', []);
        expect(drift.exitCode, isNot(0));
        expect('${drift.stdout}\n${drift.stderr}', contains('1.27.50'));
        expect('${drift.stdout}\n${drift.stderr}', contains('1.27.51'));
        await fakeCommand('go', 'go version go1.27.50 windows/amd64');
        await fakeCommand('dotnet', '10.0.78');
        final sdkDrift = await runScript('check-windows-toolchain.ps1', []);
        expect(sdkDrift.exitCode, isNot(0));
        expect('${sdkDrift.stdout}\n${sdkDrift.stderr}', contains('10.0.78'));
      },
    );

    test('toolchain setup refuses an existing destination', () async {
      final script = File('${repo.path}/tool/setup-windows-toolchain.ps1');
      expect(await script.exists(), isTrue, reason: 'Windows setup is missing');
      await script.copy('${checkout.path}/tool/setup-windows-toolchain.ps1');
      final destination = Directory('${temporary.path}/existing');
      await destination.create();
      final sentinel = File('${destination.path}/sentinel');
      await sentinel.writeAsString('keep');
      final result = await runScript('setup-windows-toolchain.ps1', [
        '-Destination',
        destination.path,
      ]);
      expect(result.exitCode, isNot(0));
      expect('${result.stdout}\n${result.stderr}', contains('already exists'));
      expect(await sentinel.readAsString(), 'keep');
      final relative = await runScript('setup-windows-toolchain.ps1', [
        '-Destination',
        'relative-directory',
      ]);
      expect(relative.exitCode, isNot(0));
      expect('${relative.stdout}\n${relative.stderr}', contains('absolute'));
      expect(
        await Directory('${checkout.path}/relative-directory').exists(),
        isFalse,
      );
    });

    test('autocrlf checkouts keep Go source gofmt-clean', () async {
      final worktree = Directory('${temporary.path}/git checkout');
      await worktree.create();
      await File('${repo.path}/.gitattributes')
          .copy('${worktree.path}/.gitattributes');
      final source = File('${worktree.path}/apps/tuna/main.go');
      await source.parent.create(recursive: true);
      await source.writeAsString('package main\n\nfunc main() {}\n');

      Future<void> git(List<String> arguments) async {
        final result = await Process.run('git', [
          '-C',
          worktree.path,
          '-c',
          'core.autocrlf=true',
          ...arguments,
        ]);
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      }

      await git(['init', '--quiet']);
      await git(['add', '.gitattributes', 'apps/tuna/main.go']);
      await source.delete();
      await git(['checkout-index', '--force', '--all']);

      final format = await Process.run('gofmt', ['-l', source.path]);
      expect(format.exitCode, 0, reason: '${format.stderr}');
      expect(format.stdout, isEmpty);
    });

    test(
      'Go and C# binding check detects stale output without Swift',
      () async {
        final script = File('${repo.path}/tool/generate.ps1');
        expect(
          await script.exists(),
          isTrue,
          reason: 'Windows generator is missing',
        );
        await script.copy('${checkout.path}/tool/generate.ps1');
        await Directory('${checkout.path}/docs').create();
        await File('${checkout.path}/docs/tuna.proto').writeAsString('proto');
        final target = Directory('${checkout.path}/apps/tuna/gen/tunapb');
        await target.create(recursive: true);
        await File('${target.path}/tuna.pb.go')
            .writeAsString('generated-go\nnext\n');
        await File('${target.path}/tuna_grpc.pb.go')
            .writeAsString('generated-grpc');
        final csharp = Directory(
          '${checkout.path}/packages/tuna-contract-dotnet/src/Tuna.Contract',
        );
        await csharp.create(recursive: true);
        await File('${csharp.path}/Tuna.cs').writeAsString('generated-cs\n');
        await File('${csharp.path}/TunaGrpc.cs')
            .writeAsString('generated-cs-grpc\n');
        final grpcTools = Directory('${temporary.path}/nuget/grpc.tools/2.0.0');
        await File('${grpcTools.path}/tools/windows_x64/grpc_csharp_plugin.exe')
            .create(recursive: true);
        await File('${bin.path}/dotnet.cmd').writeAsString(
          '@echo off\r\n'
          'powershell.exe -NoProfile -NonInteractive -File '
          '"%~dp0fake-dotnet.ps1" %*\r\n'
          'exit /b %errorlevel%\r\n',
        );
        await File('${bin.path}/fake-dotnet.ps1').writeAsString('''
# powershell -File may split "-name:value" arguments, so match the joined line.
\$line = \$args -join ' '
if (\$args[0] -eq 'restore' -and \$line -like '*--locked-mode*') { exit 0 }
if (\$args[0] -eq 'msbuild' -and \$line -like '*getProperty*PkgGrpc_Tools*') {
    Write-Output '${grpcTools.path}'
    exit 0
}
exit 11
''');
        await File('${bin.path}/protoc.cmd').writeAsString(
          '@echo off\r\n'
          'powershell.exe -NoProfile -NonInteractive -File '
          '"%~dp0fake-protoc.ps1" %*\r\n'
          'exit /b %errorlevel%\r\n',
        );
        await File('${bin.path}/fake-protoc.ps1').writeAsString(r'''
$go = $args | Where-Object { $_ -like '--go_out=*' }
$grpc = $args | Where-Object { $_ -like '--go-grpc_out=*' }
$cs = $args | Where-Object { $_ -like '--csharp_out=*' }
$csGrpc = $args | Where-Object { $_ -like '--grpc_out=*' }
$plugin = $args | Where-Object { $_ -like '--plugin=protoc-gen-grpc=*' }
if (-not $go -or -not $grpc -or -not $cs -or -not $csGrpc) { exit 10 }
if (-not $plugin -or -not (Test-Path -LiteralPath $plugin.Substring(25))) { exit 12 }
if (-not ($args -contains '--grpc_opt=no_server')) { exit 13 }
[IO.File]::WriteAllText((Join-Path $go.Substring(9) 'tuna.pb.go'), "generated-go`nnext`n")
if ($env:TUNA_FAKE_MISSING_GRPC -ne '1') {
    [IO.File]::WriteAllText((Join-Path $grpc.Substring(14) 'tuna_grpc.pb.go'), 'generated-grpc')
}
[IO.File]::WriteAllText((Join-Path $cs.Substring(13) 'Tuna.cs'), "generated-cs`n")
[IO.File]::WriteAllText((Join-Path $csGrpc.Substring(11) 'TunaGrpc.cs'), "generated-cs-grpc`n")
''');
        await fakeCommand('protoc-gen-go', 'unused');
        await fakeCommand('protoc-gen-go-grpc', 'unused');

        final clean = await runScript('generate.ps1', ['--check']);
        expect(clean.exitCode, 0, reason: '${clean.stdout}\n${clean.stderr}');
        await File('${csharp.path}/TunaGrpc.cs').writeAsString('stale-cs');
        final staleCs = await runScript('generate.ps1', ['--check']);
        expect(staleCs.exitCode, 1);
        expect(
          '${staleCs.stdout}\n${staleCs.stderr}',
          contains(r'Stale: packages\tuna-contract-dotnet'),
        );
        await File('${csharp.path}/TunaGrpc.cs')
            .writeAsString('generated-cs-grpc\r\n');
        await File('${target.path}/tuna.pb.go')
            .writeAsString('generated-go\r\nnext\r\n');
        final windowsLineEndings = await runScript('generate.ps1', ['--check']);
        expect(
          windowsLineEndings.exitCode,
          0,
          reason: '${windowsLineEndings.stdout}\n${windowsLineEndings.stderr}',
        );
        await File('${target.path}/tuna.pb.go').writeAsString('stale');
        final stale = await runScript('generate.ps1', ['--check']);
        expect(stale.exitCode, 1);
        expect('${stale.stdout}\n${stale.stderr}', contains('Stale:'));
        expect(await File('${target.path}/tuna.pb.go').readAsString(), 'stale');

        final generated = await runScript('generate.ps1', []);
        expect(
          generated.exitCode,
          0,
          reason: '${generated.stdout}\n${generated.stderr}',
        );
        expect(
          await File('${target.path}/tuna.pb.go').readAsString(),
          'generated-go\nnext\n',
        );

        await File('${target.path}/tuna.pb.go').writeAsString('old-go');
        await File('${target.path}/tuna_grpc.pb.go').writeAsString('old-grpc');
        environment['TUNA_FAKE_MISSING_GRPC'] = '1';
        final incomplete = await runScript('generate.ps1', []);
        expect(incomplete.exitCode, 1);
        expect(
          await File('${target.path}/tuna.pb.go').readAsString(),
          'old-go',
        );
        expect(
          await File('${target.path}/tuna_grpc.pb.go').readAsString(),
          'old-grpc',
        );

        await File('${bin.path}/protoc-gen-go-grpc.cmd').delete();
        final missing = await runScript('generate.ps1', ['--check']);
        expect(missing.exitCode, 69);
        expect(
          '${missing.stdout}\n${missing.stderr}',
          contains('protoc-gen-go-grpc'),
        );
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }, skip: Platform.isWindows ? false : 'requires Windows PowerShell');
}
