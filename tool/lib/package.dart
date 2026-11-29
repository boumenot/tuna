part of 'dev.dart';

/// Release asset holding only the consumer skill, extracted into a skills
/// directory as `tuna/SKILL.md`.
const skillAssetName = 'tuna-skill.tar';
const _skillSource = 'skills/tuna/SKILL.md';
const _skillEntry = 'tuna/SKILL.md';

Future<int> _package(DevContext context, String target) async {
  if (target == 'release') return _packageRelease(context);
  if (target != 'skill') {
    context.err.writeln('Unknown package: $target. Known: skill, release.');
    return usageExitCode;
  }
  final source = '${context.root}/$_skillSource';
  final output = Directory('${context.buildRoot}/release');
  final asset = '${output.path}/$skillAssetName';
  final temporary = File('$asset.$pid.tmp');
  try {
    if (await FileSystemEntity.type(source, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FileSystemException('Not a regular file', source);
    }
    final content = await File(source).readAsBytes();
    if (!utf8.decode(content).startsWith('---\nname: tuna\n')) {
      throw FileSystemException('Missing "name: tuna" front matter', source);
    }
    await output.create(recursive: true);
    await temporary.writeAsBytes(skillArchive(content), flush: true);
    await temporary.rename(asset);
  } on FormatException catch (error) {
    context.err.writeln('Cannot package skill: $source: ${error.message}');
    return 1;
  } on FileSystemException catch (error) {
    context.err.writeln(
      'Cannot package skill: ${error.message}: ${error.path}',
    );
    return 1;
  } finally {
    if (await temporary.exists()) await temporary.delete();
  }
  context.out.writeln('Packaged: $asset');
  return 0;
}

/// A deterministic POSIX ustar archive of `tuna/` and `tuna/SKILL.md`: fixed
/// order, modes, root ownership without names and a zero timestamp, so equal
/// skill content yields identical bytes.
List<int> skillArchive(List<int> skill) {
  final archive = BytesBuilder()
    ..add(_tarHeader('tuna/', 0x1ed, 0, '5'))
    ..add(_tarHeader(_skillEntry, 0x1a4, skill.length, '0'))
    ..add(skill)
    ..add(List.filled((512 - skill.length % 512) % 512, 0))
    ..add(List.filled(1024, 0));
  return archive.takeBytes();
}

List<int> _tarHeader(String name, int mode, int size, String type) {
  final header = List.filled(512, 0);
  void put(int offset, String value) =>
      header.setRange(offset, offset + value.length, ascii.encode(value));
  String octal(int value, int width) =>
      '${value.toRadixString(8).padLeft(width - 1, '0')}\x00';
  var prefix = '';
  if (utf8.encode(name).length > 100) {
    final split = name.lastIndexOf('/', name.length - 2);
    prefix = split < 0 ? '' : name.substring(0, split);
    name = name.substring(split + 1);
    if (split < 0 ||
        utf8.encode(prefix).length > 155 ||
        utf8.encode(name).length > 100) {
      throw FileSystemException('Archive path too long', '$prefix/$name');
    }
  }
  if (name.codeUnits.any((unit) => unit > 0x7f) ||
      prefix.codeUnits.any((unit) => unit > 0x7f)) {
    throw FileSystemException('Archive path must be ASCII', '$prefix/$name');
  }
  put(0, name);
  put(345, prefix);
  put(100, octal(mode, 8));
  put(108, octal(0, 8));
  put(116, octal(0, 8));
  put(124, octal(size, 12));
  put(136, octal(0, 12));
  put(148, ' ' * 8);
  put(156, type);
  put(257, 'ustar\x0000');
  put(329, octal(0, 8));
  put(337, octal(0, 8));
  final checksum = header.fold<int>(0, (sum, byte) => sum + byte);
  put(148, '${checksum.toRadixString(8).padLeft(6, '0')}\x00 ');
  return header;
}
