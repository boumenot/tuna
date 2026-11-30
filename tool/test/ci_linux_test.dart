import 'dart:io';

import 'package:test/test.dart';

void main() {
  group('Linux CI bootstrap', () {
    late Directory temporary;
    late String script;

    setUp(() async {
      temporary = await Directory.systemTemp.createTemp('tuna ci ');
      var repo = Directory.current;
      while (!await File('${repo.path}/flake.nix').exists()) {
        final parent = repo.parent;
        if (parent.path == repo.path) {
          throw StateError('Cannot find repository root');
        }
        repo = parent;
      }
      script = '${repo.path}/tool/ci-linux.sh';
    });

    tearDown(() => temporary.delete(recursive: true));

    Future<ProcessResult> run(Map<String, String> environment) => Process.run(
      '/bin/bash',
      [script],
      environment: {'PATH': '/usr/bin:/bin', ...environment},
      includeParentEnvironment: false,
    );

    final hosted = {
      'GITHUB_ACTIONS': 'true',
      'RUNNER_ENVIRONMENT': 'github-hosted',
      'RUNNER_OS': 'Linux',
      'RUNNER_ARCH': 'X64',
    };

    test(
      'refuses a developer, self-hosted or other-platform machine',
      () async {
        for (final environment in [
          {'RUNNER_TEMP': temporary.path},
          {...hosted, 'RUNNER_ENVIRONMENT': 'self-hosted'},
          {...hosted, 'RUNNER_OS': 'macOS', 'RUNNER_ARCH': 'ARM64'},
          {...hosted, 'RUNNER_ARCH': 'ARM64'},
        ]) {
          final result = await run({
            'RUNNER_TEMP': temporary.path,
            'IN_NIX_SHELL': 'impure',
            ...environment,
          });
          expect(result.exitCode, isNot(0), reason: '$environment');
          expect(
            result.stderr,
            contains('disposable GitHub-hosted Linux x64 job'),
            reason: '$environment',
          );
        }
        expect(await temporary.list().isEmpty, isTrue);
      },
    );

    test('refuses to run outside the Nix dev shell', () async {
      final result = await run({...hosted, 'RUNNER_TEMP': temporary.path});
      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('nix develop .#ci -c tool/ci-linux.sh'));
      expect(await temporary.list().isEmpty, isTrue);
    });

    test('Dart setup never replaces an existing directory', () async {
      final result = await Process.run('/bin/bash', [
        '${File(script).parent.path}/setup-linux-dart.sh',
        temporary.path,
      ]);
      expect(result.exitCode, 1);
      expect(result.stderr, contains('already exists'));
      expect(await temporary.list().isEmpty, isTrue);
    });
  }, skip: Platform.isWindows ? 'requires bash' : false);
}
