import 'dart:typed_data';

const _k = <int>[
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

/// SHA-256（FIPS 180-4）。客户端没有第三方依赖：核对转发服务器证书指纹、校验下载的新版本安装包都用它。
Uint8List sha256(List<int> message) => (Sha256()..add(message)).close();

/// 分块计算 SHA-256：几十 MB 的安装包边读边算，不必整个放进内存。
class Sha256 {
  static const _mask = 0xffffffff;
  final _h = <int>[0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19];
  final _w = Uint32List(64);
  final _block = Uint8List(64);
  int _filled = 0;
  int _length = 0;
  bool _closed = false;

  static int _rotr(int x, int n) => ((x >> n) | (x << (32 - n))) & _mask;

  void add(List<int> data) {
    assert(!_closed, 'Sha256 已经算完');
    _length += data.length;
    var i = 0;
    if (_filled > 0) {
      while (_filled < 64 && i < data.length) {
        _block[_filled++] = data[i++];
      }
      if (_filled < 64) return;
      _compress(_block, 0);
      _filled = 0;
    }
    final view = data is Uint8List ? data : Uint8List.fromList(data);
    while (i + 64 <= view.length) {
      _compress(view, i);
      i += 64;
    }
    while (i < view.length) {
      _block[_filled++] = view[i++];
    }
  }

  void _compress(Uint8List data, int offset) {
    final w = _w;
    for (var i = 0; i < 16; i++) {
      final o = offset + i * 4;
      w[i] = (data[o] << 24) | (data[o + 1] << 16) | (data[o + 2] << 8) | data[o + 3];
    }
    for (var i = 16; i < 64; i++) {
      final s0 = _rotr(w[i - 15], 7) ^ _rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
      final s1 = _rotr(w[i - 2], 17) ^ _rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & _mask;
    }
    final h = _h;
    var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7];
    for (var i = 0; i < 64; i++) {
      final s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
      final ch = (e & f) ^ ((~e & _mask) & g);
      final t1 = (hh + s1 + ch + _k[i] + w[i]) & _mask;
      final s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final t2 = (s0 + maj) & _mask;
      hh = g;
      g = f;
      f = e;
      e = (d + t1) & _mask;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & _mask;
    }
    h[0] = (h[0] + a) & _mask;
    h[1] = (h[1] + b) & _mask;
    h[2] = (h[2] + c) & _mask;
    h[3] = (h[3] + d) & _mask;
    h[4] = (h[4] + e) & _mask;
    h[5] = (h[5] + f) & _mask;
    h[6] = (h[6] + g) & _mask;
    h[7] = (h[7] + hh) & _mask;
  }

  Uint8List close() {
    assert(!_closed, 'Sha256 已经算完');
    _closed = true;
    final bitLength = _length * 8;
    _block[_filled++] = 0x80;
    if (_filled > 56) {
      while (_filled < 64) {
        _block[_filled++] = 0;
      }
      _compress(_block, 0);
      _filled = 0;
    }
    while (_filled < 56) {
      _block[_filled++] = 0;
    }
    final tail = ByteData.sublistView(_block);
    tail.setUint32(56, (bitLength ~/ 0x100000000) & _mask);
    tail.setUint32(60, bitLength & _mask);
    _compress(_block, 0);
    final out = ByteData(32);
    for (var i = 0; i < 8; i++) {
      out.setUint32(i * 4, _h[i]);
    }
    return out.buffer.asUint8List();
  }
}

/// 十六进制小写（安装包清单里的 SHA-256 写法）。
String hexOf(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// 证书指纹的统一写法：大写十六进制、冒号分隔（和 openssl、主机设置页、转发服务器 info 一致）。
String fingerprintOf(List<int> der) =>
    sha256(der).map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase()).join(':');
