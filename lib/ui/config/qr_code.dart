import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';

/// R77：纯 Dart QR 编码器（byte mode / 纠错等级 M / 版本 1~10 自动）。
///
/// 为什么自实现：pubspec 无任何 QR 依赖，新增 qr_flutter 要在 CI
/// 现拉 pub 包（版本兼容 + 拉包失败都会整轮翻车）；二维码内容只是
/// 本机服务的局域网地址（几十字节），byte mode + ECC M + 版本自动
/// 选取的编码量可控，本地生成、零依赖、零网络。算法按 QR 规范
/// （ISO/IEC 18004）实现：GF(256) Reed-Solomon、块交织、8 种掩码
/// 逐一试画并按四条罚分规则取最小、格式/版本信息 BCH 编码。
///
/// 容量：版本 10-M byte mode 上限 213 字节，地址类内容远低于此；
/// 超限返回 null，调用方必须如实降级（不画假码）。
class QrCodeData {
  const QrCodeData._(this.version, this.modules);

  /// QR 版本（1~10），边长模块数 = version * 4 + 17。
  final int version;

  /// modules[y][x]，true = 黑模块。不含静区，绘制时自行留白。
  final List<List<bool>> modules;

  int get size => modules.length;

  /// ECC M 每版 [每块纠错码字数, 块数]（规范表，版本 1~10）。
  static const List<List<int>> _eccM = <List<int>>[
    <int>[10, 1], // V1
    <int>[16, 1], // V2
    <int>[26, 1], // V3
    <int>[18, 2], // V4
    <int>[24, 2], // V5
    <int>[16, 4], // V6
    <int>[18, 4], // V7
    <int>[22, 4], // V8
    <int>[22, 5], // V9
    <int>[26, 5], // V10
  ];

  /// 对齐图案中心坐标（规范表，版本 1~10；V1 无对齐图案）。
  static const List<List<int>> _alignCenters = <List<int>>[
    <int>[],
    <int>[6, 18],
    <int>[6, 22],
    <int>[6, 26],
    <int>[6, 30],
    <int>[6, 34],
    <int>[6, 22, 38],
    <int>[6, 24, 42],
    <int>[6, 26, 46],
    <int>[6, 28, 50],
  ];

  /// 原始数据模块总数（含余数位）：规范几何公式。
  static int _rawDataModules(int version) {
    var result = (16 * version + 128) * version + 64;
    if (version >= 2) {
      final numAlign = version ~/ 7 + 2;
      result -= (25 * numAlign - 10) * numAlign - 55;
      if (version >= 7) result -= 36;
    }
    return result;
  }

  /// 该版数据码字数（扣掉纠错码字后）。
  static int _dataCodewords(int version) {
    final ecc = _eccM[version - 1];
    return _rawDataModules(version) ~/ 8 - ecc[0] * ecc[1];
  }

  /// R78：编码结果缓存（同一地址顶部大码/卡片小码/底单码
  /// 多处复用，rebuild 不重算）。
  static final Map<String, QrCodeData?> _cache = <String, QrCodeData?>{};

  /// 编码文本（UTF-8 byte mode）；超版本 10-M 容量返回 null。
  static QrCodeData? encode(String text) {
    if (_cache.containsKey(text)) return _cache[text];
    final result = _encodeUncached(text);
    if (_cache.length > 32) _cache.clear();
    _cache[text] = result;
    return result;
  }

  static QrCodeData? _encodeUncached(String text) {
    final bytes = utf8.encode(text);
    int? version;
    for (var v = 1; v <= 10; v++) {
      final countBits = v <= 9 ? 8 : 16;
      if (4 + countBits + bytes.length * 8 <= _dataCodewords(v) * 8) {
        version = v;
        break;
      }
    }
    if (version == null) return null;
    final data = _makeDataCodewords(bytes, version);
    final all = _addEccAndInterleave(data, version);
    return _draw(version, all);
  }

  /// 模式指示 + 长度 + 数据 + 终止符 + 填充字节 → 数据码字。
  static List<int> _makeDataCodewords(List<int> bytes, int version) {
    final capacityBits = _dataCodewords(version) * 8;
    final bits = <int>[];
    void append(int value, int length) {
      for (var i = length - 1; i >= 0; i--) {
        bits.add((value >> i) & 1);
      }
    }

    append(0x4, 4); // byte mode 指示 0100
    append(bytes.length, version <= 9 ? 8 : 16);
    for (final b in bytes) {
      append(b, 8);
    }
    // 终止符（最多 4 位）+ 补齐到字节边界 + EC/11 交替填充。
    final terminator = math.min(4, capacityBits - bits.length);
    for (var i = 0; i < terminator; i++) {
      bits.add(0);
    }
    while (bits.length % 8 != 0) {
      bits.add(0);
    }
    for (var pad = 0xEC; bits.length < capacityBits; pad ^= 0xEC ^ 0x11) {
      append(pad, 8);
    }
    final out = <int>[];
    for (var i = 0; i < bits.length; i += 8) {
      var byte = 0;
      for (var j = 0; j < 8; j++) {
        byte = (byte << 1) | bits[i + j];
      }
      out.add(byte);
    }
    return out;
  }

  /// 分块算纠错码并交织（短块在前、长块多 1 数据码字，规范排法）。
  static List<int> _addEccAndInterleave(List<int> data, int version) {
    final eccPerBlock = _eccM[version - 1][0];
    final numBlocks = _eccM[version - 1][1];
    final rawCodewords = _rawDataModules(version) ~/ 8;
    final numShortBlocks = numBlocks - rawCodewords % numBlocks;
    final shortBlockDataLen = rawCodewords ~/ numBlocks - eccPerBlock;
    final divisor = _rsDivisor(eccPerBlock);
    final blocks = <List<int>>[];
    var k = 0;
    for (var i = 0; i < numBlocks; i++) {
      final isShort = i < numShortBlocks;
      final datLen = shortBlockDataLen + (isShort ? 0 : 1);
      final blockData = data.sublist(k, k + datLen);
      k += datLen;
      // 短块在数据与纠错之间垫一位 0 占位，使各块等长、纠错段
      // 对齐；交织时跳过该占位（规范排法，漏垫会让 V8~V10 的
      // 纠错码错位一格）。
      blocks.add(<int>[
        ...blockData,
        if (isShort) 0,
        ..._rsRemainder(blockData, divisor),
      ]);
    }
    final out = <int>[];
    for (var i = 0; i < blocks[0].length; i++) {
      for (var j = 0; j < blocks.length; j++) {
        if (i != shortBlockDataLen || j >= numShortBlocks) {
          out.add(blocks[j][i]);
        }
      }
    }
    return out;
  }

  /// Reed-Solomon 生成多项式系数（GF(256)，本原多项式 0x11D）。
  static List<int> _rsDivisor(int degree) {
    // R78：List.filled 默认定长，add/removeAt 会抛 Unsupported
    // operation（R77 真机日志实锤，整页灰白）；必须 growable。
    final result = List<int>.filled(degree - 1, 0, growable: true)..add(1);
    var root = 1;
    for (var i = 0; i < degree; i++) {
      for (var j = 0; j < result.length; j++) {
        result[j] = _gfMultiply(result[j], root);
        if (j + 1 < result.length) result[j] ^= result[j + 1];
      }
      root = _gfMultiply(root, 0x02);
    }
    return result;
  }

  static List<int> _rsRemainder(List<int> data, List<int> divisor) {
    final result = List<int>.filled(divisor.length, 0, growable: true);
    for (final b in data) {
      final factor = b ^ result.removeAt(0);
      result.add(0);
      for (var i = 0; i < divisor.length; i++) {
        result[i] ^= _gfMultiply(divisor[i], factor);
      }
    }
    return result;
  }

  static int _gfMultiply(int x, int y) {
    var z = 0;
    for (var i = 7; i >= 0; i--) {
      z = (z << 1) ^ ((z >> 7) * 0x11D);
      if (((y >> i) & 1) != 0) z ^= x;
    }
    return z;
  }

  /// 画功能图案 + 数据位，8 种掩码试画取罚分最小者。
  static QrCodeData _draw(int version, List<int> codewords) {
    final size = version * 4 + 17;
    final modules =
        List<List<bool>>.generate(size, (_) => List<bool>.filled(size, false));
    final isFunction =
        List<List<bool>>.generate(size, (_) => List<bool>.filled(size, false));

    void setFn(int x, int y, bool dark) {
      if (x < 0 || x >= size || y < 0 || y >= size) return;
      modules[y][x] = dark;
      isFunction[y][x] = true;
    }

    // 时序图案。
    for (var i = 0; i < size; i++) {
      setFn(6, i, i % 2 == 0);
      setFn(i, 6, i % 2 == 0);
    }
    // 三个定位图案（含分隔带）。
    void finder(int cx, int cy) {
      for (var dy = -4; dy <= 4; dy++) {
        for (var dx = -4; dx <= 4; dx++) {
          final dist = math.max(dx.abs(), dy.abs());
          setFn(cx + dx, cy + dy, dist != 2 && dist != 4);
        }
      }
    }

    finder(3, 3);
    finder(size - 4, 3);
    finder(3, size - 4);
    // 对齐图案（跳过与定位图案重叠的三个角）。
    final centers = _alignCenters[version - 1];
    for (var i = 0; i < centers.length; i++) {
      for (var j = 0; j < centers.length; j++) {
        final skip = (i == 0 && j == 0) ||
            (i == 0 && j == centers.length - 1) ||
            (i == centers.length - 1 && j == 0);
        if (skip) continue;
        for (var dy = -2; dy <= 2; dy++) {
          for (var dx = -2; dx <= 2; dx++) {
            final dist = math.max(dx.abs(), dy.abs());
            setFn(centers[j] + dx, centers[i] + dy, dist != 1);
          }
        }
      }
    }
    // 先以掩码 0 占位格式信息区（标记功能模块），版本信息一并画好。
    _drawFormatBits(modules, isFunction, 0);
    if (version >= 7) {
      var rem = version;
      for (var i = 0; i < 12; i++) {
        rem = (rem << 1) ^ ((rem >> 11) * 0x1F25);
      }
      final bits = (version << 12) | rem;
      for (var i = 0; i < 18; i++) {
        final dark = ((bits >> i) & 1) != 0;
        setFn(size - 11 + i % 3, i ~/ 3, dark);
        setFn(i ~/ 3, size - 11 + i % 3, dark);
      }
    }
    // 数据位蛇形填充（自右下向上，跳过第 6 列时序带）。
    final totalBits = _rawDataModules(version);
    var bitIndex = 0;
    var right = size - 1;
    while (right >= 1) {
      if (right == 6) right = 5;
      for (var vert = 0; vert < size; vert++) {
        for (var j = 0; j < 2; j++) {
          final x = right - j;
          final upward = ((right + 1) & 2) == 0;
          final y = upward ? size - 1 - vert : vert;
          if (!isFunction[y][x]) {
            var dark = false;
            if (bitIndex < codewords.length * 8) {
              dark =
                  ((codewords[bitIndex >> 3] >> (7 - (bitIndex & 7))) & 1) !=
                      0;
            }
            // 超出码字位的是余数位，恒 0（totalBits 已含余数）。
            assert(bitIndex < totalBits);
            modules[y][x] = dark;
            bitIndex++;
          }
        }
      }
      right -= 2;
    }
    // 试 8 种掩码：拷贝 → 施掩码 → 画格式位 → 罚分，取最小。
    List<List<bool>>? best;
    var bestPenalty = 1 << 62;
    for (var mask = 0; mask < 8; mask++) {
      final trial = modules.map((row) => List<bool>.of(row)).toList();
      for (var y = 0; y < size; y++) {
        for (var x = 0; x < size; x++) {
          if (!isFunction[y][x] && _maskBit(mask, x, y)) {
            trial[y][x] = !trial[y][x];
          }
        }
      }
      _drawFormatBits(trial, isFunction, mask);
      final penalty = _penalty(trial);
      if (penalty < bestPenalty) {
        bestPenalty = penalty;
        best = trial;
      }
    }
    return QrCodeData._(version, best!);
  }

  /// 格式信息（ECC M 指示位 00）：15 位 BCH + 掩码 0x5412，两处副本。
  static void _drawFormatBits(
    List<List<bool>> modules,
    List<List<bool>> isFunction,
    int mask,
  ) {
    final size = modules.length;
    final data = mask; // (M=0b00 << 3) | mask
    var rem = data;
    for (var i = 0; i < 10; i++) {
      rem = (rem << 1) ^ ((rem >> 9) * 0x537);
    }
    final bits = ((data << 10) | rem) ^ 0x5412;
    bool bit(int i) => ((bits >> i) & 1) != 0;
    void setFn(int x, int y, bool dark) {
      modules[y][x] = dark;
      isFunction[y][x] = true;
    }

    for (var i = 0; i <= 5; i++) {
      setFn(8, i, bit(i));
    }
    setFn(8, 7, bit(6));
    setFn(8, 8, bit(7));
    setFn(7, 8, bit(8));
    for (var i = 9; i < 15; i++) {
      setFn(14 - i, 8, bit(i));
    }
    for (var i = 0; i < 8; i++) {
      setFn(size - 1 - i, 8, bit(i));
    }
    for (var i = 8; i < 15; i++) {
      setFn(8, size - 15 + i, bit(i));
    }
    setFn(8, size - 8, true); // 恒黑模块
  }

  static bool _maskBit(int mask, int x, int y) {
    switch (mask) {
      case 0:
        return (x + y) % 2 == 0;
      case 1:
        return y % 2 == 0;
      case 2:
        return x % 3 == 0;
      case 3:
        return (x + y) % 3 == 0;
      case 4:
        return (y ~/ 2 + x ~/ 3) % 2 == 0;
      case 5:
        return (x * y) % 2 + (x * y) % 3 == 0;
      case 6:
        return ((x * y) % 2 + (x * y) % 3) % 2 == 0;
      default:
        return ((x + y) % 2 + (x * y) % 3) % 2 == 0;
    }
  }

  /// 罚分（规范四规则；只决定掩码选择，近似不影响可解码性）：
  /// ①同色长串 ②2×2 同色块 ③定位图案样纹 ④黑白比例。
  static int _penalty(List<List<bool>> m) {
    final size = m.length;
    var score = 0;
    // ① 行/列同色串 ≥5。
    for (var y = 0; y < size; y++) {
      var runColor = m[y][0];
      var runLen = 1;
      for (var x = 1; x < size; x++) {
        if (m[y][x] == runColor) {
          runLen++;
        } else {
          if (runLen >= 5) score += 3 + (runLen - 5);
          runColor = m[y][x];
          runLen = 1;
        }
      }
      if (runLen >= 5) score += 3 + (runLen - 5);
    }
    for (var x = 0; x < size; x++) {
      var runColor = m[0][x];
      var runLen = 1;
      for (var y = 1; y < size; y++) {
        if (m[y][x] == runColor) {
          runLen++;
        } else {
          if (runLen >= 5) score += 3 + (runLen - 5);
          runColor = m[y][x];
          runLen = 1;
        }
      }
      if (runLen >= 5) score += 3 + (runLen - 5);
    }
    // ② 2×2 同色块。
    for (var y = 0; y < size - 1; y++) {
      for (var x = 0; x < size - 1; x++) {
        final c = m[y][x];
        if (c == m[y][x + 1] && c == m[y + 1][x] && c == m[y + 1][x + 1]) {
          score += 3;
        }
      }
    }
    // ③ 1011101 前/后带 4 位浅色的定位样纹（行/列）。
    const patA = <bool>[
      true, false, true, true, true, false, true,
      false, false, false, false,
    ];
    const patB = <bool>[
      false, false, false, false,
      true, false, true, true, true, false, true,
    ];
    bool matches(List<bool> line, int start, List<bool> pat) {
      for (var i = 0; i < pat.length; i++) {
        if (line[start + i] != pat[i]) return false;
      }
      return true;
    }

    for (var y = 0; y < size; y++) {
      for (var x = 0; x + 11 <= size; x++) {
        if (matches(m[y], x, patA) || matches(m[y], x, patB)) score += 40;
      }
    }
    for (var x = 0; x < size; x++) {
      final col = List<bool>.generate(size, (y) => m[y][x]);
      for (var y = 0; y + 11 <= size; y++) {
        if (matches(col, y, patA) || matches(col, y, patB)) score += 40;
      }
    }
    // ④ 黑模块占比偏离 50%（每 5% 一档 +10）。
    var dark = 0;
    for (final row in m) {
      for (final cell in row) {
        if (cell) dark++;
      }
    }
    final total = size * size;
    var k = ((dark * 20 - total * 10).abs() + total - 1) ~/ total - 1;
    if (k < 0) k = 0;
    score += k * 10;
    return score;
  }
}

/// 二维码视图：白底圆角卡 + 黑模块（静区 4 模块，规范要求）。
/// 内容超容量（[QrCodeData.encode] 返回 null）时画占位图标，
/// 调用方应在此之前就降级文案——这里不画假码。
class QrCodeView extends StatelessWidget {
  const QrCodeView({super.key, required this.data, required this.size});

  /// 要编码的真实地址文本。
  final String data;

  /// 卡片边长（pt，含静区）。
  final double size;

  @override
  Widget build(BuildContext context) {
    // R78：编码异常只降级本组件（占位图标），绝不拖垮整页
    // （R77 编码抛错 → body 整块灰色 ErrorWidget）。
    QrCodeData? qr;
    try {
      qr = QrCodeData.encode(data);
    } catch (_) {
      qr = null;
    }
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(size * 0.06),
      ),
      child: qr == null
          ? Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.qr_code_2,
                    size: size * 0.4, color: Colors.black26),
                if (size >= 100) ...[
                  const SizedBox(height: 6),
                  const Text('二维码生成失败',
                      style: TextStyle(fontSize: 12, color: Colors.black45)),
                  const Text('可点卡片在应用里打开',
                      style: TextStyle(fontSize: 12, color: Colors.black45)),
                ],
              ],
            )
          : CustomPaint(
              size: Size.square(size),
              painter: _QrPainter(qr),
            ),
    );
  }
}

class _QrPainter extends CustomPainter {
  const _QrPainter(this.qr);

  final QrCodeData qr;

  @override
  void paint(Canvas canvas, Size size) {
    const quiet = 4;
    final count = qr.size + quiet * 2;
    final cell = size.width / count;
    final paint = Paint()..color = Colors.black;
    for (var y = 0; y < qr.size; y++) {
      for (var x = 0; x < qr.size; x++) {
        if (!qr.modules[y][x]) continue;
        // 模块矩形外扩 0.5px 防缩放缝隙透白线。
        canvas.drawRect(
          Rect.fromLTWH(
            (x + quiet) * cell - 0.25,
            (y + quiet) * cell - 0.25,
            cell + 0.5,
            cell + 0.5,
          ),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_QrPainter oldDelegate) =>
      !identical(oldDelegate.qr.modules, qr.modules);
}
