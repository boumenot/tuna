part of 'dev.dart';

typedef _CheckoutStep = (String, List<String>);

Future<int> _checkout(
  String command,
  List<String> arguments,
  DevContext context,
) async {
  final usage =
      'Usage: dart tool/dev.dart $command'
      '${command == 'gates' ? '' : ' [--dry-run]'}'
      '${command == 'fmt' ? ' [--swift <file...>]' : ''}';
  if (arguments.length == 1 && {'-h', '--help'}.contains(arguments.single)) {
    context.out.writeln(usage);
    return 0;
  }
  final dryRun =
      command != 'gates' &&
      arguments.isNotEmpty &&
      arguments.first == '--dry-run';
  final rest = dryRun ? arguments.sublist(1) : arguments;
  final swiftFiles = switch (rest) {
    ['--swift', final first, ...final more] when command == 'fmt' => [
      first,
      ...more,
    ],
    [] => const <String>[],
    _ => null,
  };
  if (swiftFiles == null) {
    context.err.writeln(
      'Unexpected arguments for $command. Run dart tool/dev.dart $command --help.',
    );
    return usageExitCode;
  }

  try {
    final List<_CheckoutStep> steps;
    if (swiftFiles.isEmpty) {
      steps = await _checkoutSteps(command, context);
    } else {
      if (context.os != 'macos') {
        context.err.writeln('Swift formatting requires macOS with Xcode.');
        return unavailableExitCode;
      }
      final tracked = (await _handwrittenSwift(context)).toSet();
      for (final path in swiftFiles) {
        if (!tracked.contains(path) ||
            await FileSystemEntity.type(
                  '${context.root}/$path',
                  followLinks: false,
                ) !=
                FileSystemEntityType.file) {
          context.err.writeln(
            'Cannot format "$path". Name an existing, tracked handwritten Swift '
            'file by its path relative to the repository root.',
          );
          return usageExitCode;
        }
      }
      steps = [_swiftFormat(swiftFiles)];
    }
    if (dryRun) {
      context.out.writeln(
        jsonEncode([
          for (final (program, args) in steps) [program, ...args],
        ]),
      );
      return 0;
    }

    for (final (program, args) in steps) {
      final label = [program, ...args].join(' ');
      context.err.writeln('==> $label');
      if (program == 'gofmt' && args.first == '-l') {
        final result = await context.shell.capture(
          program,
          args,
          workingDirectory: context.root,
        );
        if (result.exitCode != 0) {
          context.err.write(result.stderr);
          return result.exitCode;
        }
        if ((result.stdout as String).isNotEmpty) {
          context.err.writeln('Go sources need formatting. Run just fmt:');
          context.err.write(result.stdout);
          return 1;
        }
      } else {
        final code = await context.shell.run(
          program,
          args,
          workingDirectory: context.root,
          environment: program == 'go' ? {'GOTOOLCHAIN': 'local'} : null,
        );
        if (code != 0) {
          context.err.writeln('$label failed (exit $code).');
          return code;
        }
      }
    }
    return 0;
  } on ProcessException catch (error) {
    context.err.writeln('Cannot run ${error.executable}: ${error.message}');
    return 127;
  }
}

Future<List<_CheckoutStep>> _checkoutSteps(
  String command,
  DevContext context,
) async {
  final windows = context.os == 'windows';
  final mac = context.os == 'macos';
  if (command == 'setup') {
    return [
      if (windows)
        (
          'powershell.exe',
          [
            '-NoProfile',
            '-NonInteractive',
            '-File',
            'tool/check-windows-toolchain.ps1',
          ],
        )
      else
        ('bash', ['tool/check-host-toolchain.sh', '--race']),
      (context.dart, ['pub', 'get', '--enforce-lockfile']),
    ];
  }
  final check = command == 'gates';
  final scripts = windows
      ? const <String>[]
      : await _trackedFiles(context, ['*.sh']);
  final swift = check || !mac
      ? const <String>[]
      : await _handwrittenSwift(context);
  return [
    if (check) (context.dart, ['analyze', '--fatal-infos']),
    (
      context.dart,
      [
        'format',
        if (check) ...['--output=none', '--set-exit-if-changed'],
        'tool',
      ],
    ),
    ('gofmt', [check ? '-l' : '-w', 'apps/tuna']),
    if (check) ('go', ['-C', 'apps/tuna', 'vet', './...']),
    if (!windows) ...[
      if (check) ('shellcheck', ['--severity=style', ...scripts]),
      ('shfmt', [check ? '-d' : '-w', ...scripts]),
    ],
    for (final solution in [
      if (mac || windows) 'packages/tuna-contract-dotnet/TunaContract.slnx',
      if (windows) 'apps/tuna-monitor-windows/TunaMonitorWindows.slnx',
    ]) ...[
      ('dotnet', ['restore', solution, '--locked-mode']),
      (
        'dotnet',
        ['format', solution, if (check) '--verify-no-changes', '--no-restore'],
      ),
      if (check)
        (
          'dotnet',
          [
            'build',
            solution,
            '--configuration',
            'Release',
            '--no-restore',
            '-warnaserror',
          ],
        ),
    ],
    if (swift.isNotEmpty) _swiftFormat(swift),
  ];
}

_CheckoutStep _swiftFormat(List<String> files) =>
    ('swift', ['format', '--in-place', '--', ...files]);

Future<List<String>> _handwrittenSwift(DevContext context) => _trackedFiles(
  context,
  [
    '*.swift',
    ':(exclude)packages/tuna-contract-swift/Sources/TunaContract/tuna.*.swift',
  ],
);

Future<List<String>> _trackedFiles(
  DevContext context,
  List<String> patterns,
) async {
  final args = ['ls-files', '-z', '--', ...patterns];
  final result = await context.shell.capture(
    'git',
    args,
    workingDirectory: context.root,
  );
  if (result.exitCode != 0) {
    throw ProcessException('git', args, '${result.stderr}', result.exitCode);
  }
  return (result.stdout as String)
      .split('\x00')
      .where((path) => path.isNotEmpty)
      .toList();
}
