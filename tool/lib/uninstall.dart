part of 'dev.dart';

const _agentLabel = 'com.github.boumenot.tuna';
const _monitorIdentifier = 'com.boumenot.tuna-monitor';

/// One installed component; [verify] throws unless it is Tuna-managed.
class _Removal {
  _Removal(this.name, this.path, this.type, this.verify);

  final String name;
  final String path;
  final FileSystemEntityType type;
  final Future<void> Function() verify;
  Directory? staging;
  bool moved = false;

  String get staged => '${this.staging!.path}/${_baseName(this.path)}';

  Future<void> _rename(String source, String target) async {
    if (this.type == FileSystemEntityType.directory) {
      await Directory(source).rename(target);
    } else {
      await File(source).rename(target);
    }
  }

  Future<void> remove() async {
    this.staging = await Directory(File(this.path).parent.path)
        .createTemp('.tuna-uninstall-');
    await this._rename(this.path, this.staged);
    this.moved = true;
  }

  Future<void> restore() async {
    if (this.moved) {
      await this._rename(this.staged, this.path);
      this.moved = false;
    }
  }

  Future<void> clean() async {
    await this.staging?.delete(recursive: true);
  }
}

Future<String?> _plistString(
  DevContext context,
  String path,
  String key,
) async {
  final result = await context.shell.capture('/usr/bin/plutil', [
    '-extract',
    key,
    'raw',
    '-o',
    '-',
    path,
  ]);
  if (result.exitCode != 0) return null;
  return (result.stdout as String).trim();
}

/// Refuses running Tuna apps or a loaded agent; never stops either.
Future<void> _requireUninstallable(DevContext context, String uid) async {
  await _requireStopped(
    context,
    'Drain all queued/running jobs, then separately stop the broker agent '
    'and quit the monitor. Nothing was removed.',
  );
  final result = await context.shell.capture('/bin/launchctl', [
    'print',
    'gui/$uid/$_agentLabel',
  ]);
  if (result.exitCode == 0) {
    throw FileSystemException(
      'The $_agentLabel agent is loaded. Drain all jobs, then separately run '
      'launchctl bootout gui/$uid/$_agentLabel. Nothing was removed.',
    );
  }
  // launchctl reports an unknown service with exit 113.
  if (result.exitCode != 113) {
    throw FileSystemException(
      'Cannot determine whether the $_agentLabel agent is loaded: '
      '${result.stderr}',
    );
  }
}

/// Removes the Start menu shortcut that launches the installed monitor; one
/// that launches anything else is reported and kept.
Future<void> _removeWindowsShortcut(DevContext context, String home) async {
  final (outcome, path) = await context.windowsServices.removeStartMenuShortcut(
    windowsMonitorShortcut,
    '${_windowsMonitorPath(home)}/${WindowsMonitorApp.executable}',
  );
  switch (outcome) {
    case ShortcutRemoval.removed:
      context.out.writeln('Removed the Start menu shortcut $path.');
    case ShortcutRemoval.foreign:
      context.out.writeln(
        'Kept the Start menu shortcut $path: it does not launch the installed '
        'monitor.',
      );
    case ShortcutRemoval.absent:
      break;
  }
}

Future<int> _uninstall(DevContext context, String target) async {
  if (target != 'all') {
    return _rejectSingleTarget(context, target, 'uninstall');
  }
  final linux = context.os == 'linux';
  if (context.os != 'macos' && context.os != 'windows' && !linux) {
    context.err.writeln('Uninstall is not supported on ${context.os}.');
    return unavailableExitCode;
  }
  final windows = context.os == 'windows';
  final home = windows ? context.localAppData : context.home;
  if (home == null || home.isEmpty || !_absolute(context, home)) {
    context.err.writeln(
      'Uninstallation requires an absolute account '
      '${windows ? 'LOCALAPPDATA' : 'HOME'}.',
    );
    return unavailableExitCode;
  }
  final binPath = windows ? '$home/Tuna/bin' : '$home/.local/bin';
  final runner = '$binPath/${windows ? 'tuna.exe' : 'tuna'}';
  final agent = '$home/Library/LaunchAgents/$_agentLabel.plist';
  final unitFile = '$home/.config/systemd/user/$linuxUnitName';
  final state = windows
      ? '$home/Tuna'
      : linux
      ? '$home/.local/state/tuna'
      : '$home/Library/Application Support/tuna';
  final candidates = linux
      ? [
          // LinuxSupervision.inspect verifies the unit runs this runner.
          _Removal(
            'user unit',
            unitFile,
            FileSystemEntityType.file,
            () async {},
          ),
          _Removal('runner', runner, FileSystemEntityType.file, () async {}),
        ]
      : windows
      ? [
          _Removal('runner', runner, FileSystemEntityType.file, () async {}),
          _Removal(
            'monitor',
            _windowsMonitorPath(home),
            FileSystemEntityType.directory,
            () async {
              final directory = _windowsMonitorPath(home);
              for (final name in [
                WindowsMonitorApp.executable,
                'Tuna.Monitor.Core.dll',
              ]) {
                if (await FileSystemEntity.type(
                      '$directory/$name',
                      followLinks: false,
                    ) !=
                    FileSystemEntityType.file) {
                  throw FileSystemException(
                    '$directory is not Tuna Monitor; inspect it',
                  );
                }
              }
            },
          ),
        ]
      : [
          _Removal('launch agent', agent, FileSystemEntityType.file, () async {
            final label = await _plistString(context, agent, 'Label');
            final program = await _plistString(
              context,
              agent,
              'ProgramArguments.0',
            );
            final command = await _plistString(
              context,
              agent,
              'ProgramArguments.1',
            );
            if (label != _agentLabel ||
                program != runner ||
                command != 'service') {
              throw FileSystemException(
                '$agent is not the Tuna agent for $runner; inspect it',
              );
            }
          }),
          _Removal('runner', runner, FileSystemEntityType.file, () async {}),
          _Removal(
            'monitor',
            '$home/Applications/${TunaMonitorApp.bundleName}',
            FileSystemEntityType.directory,
            () async {
              final bundle = '$home/Applications/${TunaMonitorApp.bundleName}';
              final identifier = await _plistString(
                context,
                '$bundle/Contents/Info.plist',
                'CFBundleIdentifier',
              );
              if (identifier != _monitorIdentifier) {
                throw FileSystemException(
                  '$bundle is not Tuna Monitor; inspect it',
                );
              }
            },
          ),
        ];

  final removals = <_Removal>[];
  RandomAccessFile? lock;
  _WindowsSupervision? supervision;
  LinuxSupervision? linuxSupervision;
  var pathRemoved = false;
  var reloaded = false;
  var result = 1;
  var safeToClean = true;
  try {
    // Hold the installer lock across the scan so a concurrent install all
    // cannot change what is removed.
    final bin = Directory(binPath);
    await bin.create(recursive: true);
    lock = await File('${bin.path}/.tuna-install.lock')
        .open(mode: FileMode.append);
    await lock.lock(FileLock.exclusive);
    for (final candidate in candidates) {
      final type = await FileSystemEntity.type(
        candidate.path,
        followLinks: false,
      );
      if (type == FileSystemEntityType.notFound) continue;
      if (type != candidate.type) {
        throw FileSystemException(
          'Refusing non-regular ${candidate.name} at ${candidate.path}; '
          'inspect it. Nothing was removed.',
        );
      }
      removals.add(candidate);
    }
    if (windows) {
      // Refuses unknown tuna.exe processes or a task not running this runner.
      supervision = await _WindowsSupervision.inspect(
        context,
        runner,
        '$home/Tuna/service.log',
      );
    }
    if (linux) {
      // Refuses runners, other tuna processes and foreign or overridden
      // units before any change.
      linuxSupervision = await LinuxSupervision.inspect(
        services: context.linuxServices,
        out: context.out,
        err: context.err,
        home: home,
        executable: runner,
        log: '$home/$_linuxServiceLog',
      );
    }
    final parents = {
      bin.path,
      for (final removal in removals) File(removal.path).parent.path,
    };
    for (final parent in parents) {
      await for (final entry in Directory(parent).list(followLinks: false)) {
        final name = _baseName(entry.path);
        if (name.startsWith('.tuna-install-') ||
            name.startsWith('.tuna-uninstall-')) {
          throw FileSystemException(
            'Recovery artifacts found at ${entry.path}; inspect/restore them '
            'before retrying. Nothing was removed.',
          );
        }
      }
    }
    final task = supervision?.task;
    if (removals.isEmpty && task == null) {
      context.out.writeln(
        windows
            ? 'Tuna runner, monitor and logon task are not installed; '
                  'nothing to remove.'
            : linux
            ? 'Tuna runner and user unit are not installed; nothing to remove.'
            : 'Tuna runner, monitor and launch agent are not installed; '
                  'nothing to remove.',
      );
      if (windows) await _removeWindowsShortcut(context, home);
      result = 0;
    } else {
      for (final removal in removals) {
        await removal.verify();
      }
      if (windows) {
        // Disable, then stop only the supervised broker; recheck that nothing
        // else started before removing anything.
        await _requireWindowsMonitorStopped(context);
        await supervision!.stop();
        await _requireStopped(context);
      } else if (linux) {
        // Stop and disable only the supervised broker; recheck that nothing
        // else started before removing anything.
        await linuxSupervision!.disable();
        await _requireStopped(context);
      } else {
        final uid = await context.shell.capture('/usr/bin/id', ['-u']);
        final id = (uid.stdout as String).trim();
        if (uid.exitCode != 0 || !RegExp(r'^[0-9]+$').hasMatch(id)) {
          throw FileSystemException(
            'Cannot determine the user ID: ${uid.stderr}',
          );
        }
        await _requireUninstallable(context, id);
        await _requireUninstallable(context, id);
      }
      safeToClean = false;
      try {
        for (final removal in removals) {
          await removal.remove();
        }
        if (windows) {
          pathRemoved = await context.windowsServices.userPath(
            _windowsPath(binPath),
            present: false,
          );
          // Last, because an unregistered task cannot be restored.
          if (task != null) {
            await context.windowsServices.unregisterTask(supervision!.name);
            supervision.stopped = false;
          }
        }
        if (linux && removals.any((r) => r.path == unitFile)) {
          await context.linuxServices.daemonReload();
          reloaded = true;
          linuxSupervision!.stopped = false;
          linuxSupervision.disabled = false;
        }
      } catch (_) {
        var restored = true;
        for (final removal in removals.reversed) {
          try {
            await removal.restore();
          } on FileSystemException catch (error) {
            restored = false;
            context.err.writeln(
              'Cannot restore ${removal.path}: ${error.message}',
            );
          }
        }
        if (pathRemoved) {
          try {
            await context.windowsServices.userPath(
              _windowsPath(binPath),
              present: true,
            );
          } on Exception catch (error) {
            context.err.writeln(
              'Cannot restore the user PATH entry ${_windowsPath(binPath)}: '
              '$error',
            );
          }
        }
        safeToClean = restored;
        rethrow;
      }
      safeToClean = true;
      if (removals.isNotEmpty) {
        context.out.writeln(
          'Removed ${removals.map((r) => '${r.name} (${r.path})').join(', ')}.',
        );
      }
      final absent = candidates.where((c) => !removals.contains(c));
      if (absent.isNotEmpty) {
        context.out.writeln(
          'Already absent: ${absent.map((c) => c.name).join(', ')}.',
        );
      }
      if (windows) {
        if (task != null) {
          context.out.writeln(
            'Stopped and removed logon task ${supervision!.name}'
            '${supervision.supervised ? ' and its broker' : ''}.',
          );
        }
        if (pathRemoved) {
          context.out.writeln(
            'Removed ${_windowsPath(binPath)} from the user PATH.',
          );
        }
        await _removeWindowsShortcut(context, home);
        context.out.writeln(
          'Preserved: broker data, logs and the singleton lock under $state '
          'and any $runner.previous backup. Reinstall with check all and '
          'install all.',
        );
      } else if (linux) {
        if (reloaded) {
          context.out.writeln(
            'Stopped, disabled and removed $linuxUnitName'
            '${linuxSupervision!.supervised ? ' and its broker' : ''}.',
          );
        }
        context.out.writeln(
          'Preserved: broker data, logs and the singleton lock under $state, '
          'any $runner.previous backup, and PATH. Reinstall with check all '
          'and install all.',
        );
      } else {
        context.out.writeln(
          'Preserved: broker data, logs and the singleton lock under $state, '
          'any $runner.previous backup, and PATH. No processes or jobs were '
          'stopped. Reinstall with check all and install all.',
        );
      }
      result = 0;
    }
  } on FileSystemException catch (error) {
    context.err.writeln('Uninstallation failed: ${error.message}');
    if (safeToClean) await supervision?.restoreRunning();
    if (safeToClean) await linuxSupervision?.restoreRunning();
  } on ProcessException catch (error) {
    context.err.writeln('Uninstallation prerequisite failed: ${error.message}');
    if (safeToClean) await supervision?.restoreRunning();
    if (safeToClean) await linuxSupervision?.restoreRunning();
  } finally {
    if (safeToClean) {
      for (final removal in removals) {
        try {
          await removal.clean();
        } on FileSystemException catch (error) {
          result = 1;
          context.err.writeln(
            'Cannot clean ${removal.staging?.path}: ${error.message}. '
            'Inspect before retrying.',
          );
        }
      }
    } else {
      for (final removal in removals) {
        if (removal.staging != null) {
          context.err.writeln(
            'Rollback interrupted; ${removal.name} retained at '
            '${removal.staging!.path} for ${removal.path}. Inspect and '
            'restore it before retrying.',
          );
        }
      }
    }
    try {
      await lock?.close();
    } on FileSystemException catch (error) {
      result = 1;
      context.err.writeln('Cannot close installer lock: ${error.message}');
    }
  }
  return result;
}
