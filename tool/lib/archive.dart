part of 'dev.dart';

/// One archive member. Directories end in `/` and carry no content.
class ArchiveEntry {
  const ArchiveEntry.directory(this.path)
    : this.bytes = null,
      this.executable = false;
  const ArchiveEntry.file(
    this.path,
    List<int> this.bytes, {
    this.executable = false,
  });

  final String path;
  final List<int>? bytes;
  final bool executable;

  bool get isDirectory => this.bytes == null;
}

/// Lists [directory] as archive entries under [prefix], sorted so equal trees
/// yield equal archives. Refuses links and other special files.
Future<List<ArchiveEntry>> archiveTree(
  DevContext context,
  String directory,
  String prefix,
) async {
  final entries = <ArchiveEntry>[ArchiveEntry.directory('$prefix/')];
  final children = await Directory(directory).list(followLinks: false).toList()
    ..sort((a, b) => _baseName(a.path).compareTo(_baseName(b.path)));
  for (final child in children) {
    final name = '$prefix/${_baseName(child.path)}';
    if (child is Directory) {
      entries.addAll(await archiveTree(context, child.path, name));
    } else if (child is File &&
        await FileSystemEntity.type(child.path, followLinks: false) ==
            FileSystemEntityType.file) {
      final executable =
          context.os != 'windows' &&
          await context.shell.fileMode(child.path) & 0x40 != 0;
      entries.add(
        ArchiveEntry.file(
          name,
          await child.readAsBytes(),
          executable: executable,
        ),
      );
    } else {
      throw FileSystemException('Unsupported release file', child.path);
    }
  }
  return entries;
}

/// A deterministic POSIX ustar archive: entry order as given, fixed modes,
/// root ownership without names and a zero timestamp.
List<int> tarArchive(List<ArchiveEntry> entries) {
  final archive = BytesBuilder();
  for (final entry in entries) {
    final bytes = entry.bytes;
    if (bytes == null) {
      archive.add(_tarHeader(entry.path, 0x1ed, 0, '5'));
      continue;
    }
    archive
      ..add(
        _tarHeader(
          entry.path,
          entry.executable ? 0x1ed : 0x1a4,
          bytes.length,
          '0',
        ),
      )
      ..add(bytes)
      ..add(List.filled((512 - bytes.length % 512) % 512, 0));
  }
  archive.add(List.filled(1024, 0));
  return archive.takeBytes();
}

/// Gzip with a zero modification time and no file name.
List<int> gzipBytes(List<int> bytes) => GZipCodec(level: 9).encode(bytes);

/// A deterministic ZIP archive with deflated files, UTF-8 names and a fixed
/// 1980-01-01 timestamp.
List<int> zipArchive(List<ArchiveEntry> entries) {
  final body = BytesBuilder();
  final central = BytesBuilder();
  const date = (0 << 9) | (1 << 5) | 1;
  void u16(BytesBuilder out, int value) =>
      out.add([value & 0xff, (value >> 8) & 0xff]);
  void u32(BytesBuilder out, int value) => out.add([
    value & 0xff,
    (value >> 8) & 0xff,
    (value >> 16) & 0xff,
    (value >> 24) & 0xff,
  ]);
  for (final entry in entries) {
    final name = utf8.encode(entry.path);
    final content = entry.bytes ?? const <int>[];
    final deflated = entry.isDirectory
        ? const <int>[]
        : ZLibCodec(raw: true, level: 9).encode(content);
    final method = entry.isDirectory ? 0 : 8;
    final crc = crc32(content);
    final offset = body.length;
    u32(body, 0x04034b50);
    u16(body, 20);
    u16(body, 0x0800);
    u16(body, method);
    u16(body, 0);
    u16(body, date);
    u32(body, crc);
    u32(body, deflated.length);
    u32(body, content.length);
    u16(body, name.length);
    u16(body, 0);
    body
      ..add(name)
      ..add(deflated);
    u32(central, 0x02014b50);
    // Made by Unix (3) so extractors that honor modes keep executables.
    u16(central, 0x0314);
    u16(central, 20);
    u16(central, 0x0800);
    u16(central, method);
    u16(central, 0);
    u16(central, date);
    u32(central, crc);
    u32(central, deflated.length);
    u32(central, content.length);
    u16(central, name.length);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0);
    u16(central, 0);
    final mode = entry.isDirectory
        ? 0x41ed
        : (entry.executable ? 0x81ed : 0x81a4);
    u32(central, (mode << 16) | (entry.isDirectory ? 0x10 : 0));
    u32(central, offset);
    central.add(name);
  }
  final directoryOffset = body.length;
  final directory = central.takeBytes();
  body.add(directory);
  u32(body, 0x06054b50);
  u16(body, 0);
  u16(body, 0);
  u16(body, entries.length);
  u16(body, entries.length);
  u32(body, directory.length);
  u32(body, directoryOffset);
  u16(body, 0);
  return body.takeBytes();
}

final List<int> _crcTable = List.generate(256, (index) {
  var value = index;
  for (var bit = 0; bit < 8; bit++) {
    value = value & 1 != 0 ? 0xedb88320 ^ (value >> 1) : value >> 1;
  }
  return value;
});

int crc32(List<int> bytes) {
  var crc = 0xffffffff;
  for (final byte in bytes) {
    crc = _crcTable[(crc ^ byte) & 0xff] ^ (crc >> 8);
  }
  return crc ^ 0xffffffff;
}

const _sha256K = [
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, //
  0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
  0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
  0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
  0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

/// Lowercase hexadecimal SHA-256 of [bytes].
String sha256Hex(List<int> bytes) {
  final length = bytes.length;
  final padded = Uint8List(((length + 9 + 63) ~/ 64) * 64)
    ..setRange(0, length, bytes);
  padded[length] = 0x80;
  final bits = ByteData.sublistView(padded);
  bits.setUint32(padded.length - 8, (length * 8) ~/ 0x100000000);
  bits.setUint32(padded.length - 4, (length * 8) & 0xffffffff);
  final hash = [
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, //
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
  ];
  final w = List.filled(64, 0);
  int rotr(int value, int count) =>
      ((value >> count) | (value << (32 - count))) & 0xffffffff;
  for (var chunk = 0; chunk < padded.length; chunk += 64) {
    for (var i = 0; i < 16; i++) {
      w[i] = bits.getUint32(chunk + i * 4);
    }
    for (var i = 16; i < 64; i++) {
      final s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
      final s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }
    var [a, b, c, d, e, f, g, h] = hash;
    for (var i = 0; i < 64; i++) {
      final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      final choice = (e & f) ^ (~e & 0xffffffff & g);
      final t1 = (h + s1 + choice + _sha256K[i] + w[i]) & 0xffffffff;
      final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      final majority = (a & b) ^ (a & c) ^ (b & c);
      final t2 = (s0 + majority) & 0xffffffff;
      h = g;
      g = f;
      f = e;
      e = (d + t1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & 0xffffffff;
    }
    for (final (index, value) in [a, b, c, d, e, f, g, h].indexed) {
      hash[index] = (hash[index] + value) & 0xffffffff;
    }
  }
  return hash.map((value) => value.toRadixString(16).padLeft(8, '0')).join();
}
