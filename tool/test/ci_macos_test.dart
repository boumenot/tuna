import 'dart:io';

import 'package:test/test.dart';

void main() {
  group('macOS CI bootstrap', () {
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
      script = '${repo.path}/tool/ci-macos.sh';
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
      'RUNNER_OS': 'macOS',
      'RUNNER_ARCH': 'ARM64',
    };

    test('refuses a developer or self-hosted machine', () async {
      final local = await run({'RUNNER_TEMP': temporary.path});
      expect(local.exitCode, isNot(0));
      expect(
        local.stderr,
        contains('disposable GitHub-hosted macOS arm64 job'),
      );

      final selfHosted = await run({
        ...hosted,
        'RUNNER_ENVIRONMENT': 'self-hosted',
        'RUNNER_TEMP': temporary.path,
        'IN_NIX_SHELL': 'impure',
      });
      expect(selfHosted.exitCode, isNot(0));
      expect(
        selfHosted.stderr,
        contains('disposable GitHub-hosted macOS arm64 job'),
      );
      expect(await Directory('${temporary.path}/tuna-ci').exists(), isFalse);
    });

    test('refuses to run outside the Nix dev shell', () async {
      final result = await run({...hosted, 'RUNNER_TEMP': temporary.path});
      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('nix develop .#ci -c tool/ci-macos.sh'));
      expect(await Directory('${temporary.path}/tuna-ci').exists(), isFalse);
    });
  }, skip: Platform.isWindows ? 'requires bash' : false);
}
