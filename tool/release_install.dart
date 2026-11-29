// Entry point of `tuna-install` in a release archive. See tool/release/README.md.
import 'dart:io';

import 'lib/dev.dart';

Future<void> main(List<String> arguments) async {
  final directory = File(Platform.resolvedExecutable).parent.absolute.path;
  exitCode = await runReleaseInstaller(
    arguments,
    DevContext.host(directory, buildRoot: directory),
  );
}
