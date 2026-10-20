import 'dart:convert';
import 'dart:typed_data';

import '../constants/ble_protocol.dart';

/// BLE 向け JSON メッセージのチャンク分割・復元。
class BleMessageCodec {
  /// [maxBytes] は1回の notify/write に載せられる最大バイト数（MTU 由来）。
  /// 返る各チャンクはその長さ以下。収まらない場合は [StateError]。
  static List<Uint8List> encode(
    String json, {
    int maxBytes = BleProtocol.maxChunkBytes,
  }) {
    if (maxBytes < 1) {
      throw ArgumentError.value(maxBytes, 'maxBytes', 'must be at least 1');
    }
    final bytes = utf8.encode(json);
    if (bytes.length <= maxBytes) {
      return [Uint8List.fromList(bytes)];
    }

    var digits = 1;
    while (true) {
      final payloadMax = _maxRawPayload(maxBytes, digits);
      if (payloadMax < 1) {
        throw StateError(
          'BLE chunk size $maxBytes cannot frame ${bytes.length} bytes',
        );
      }
      final total = (bytes.length + payloadMax - 1) ~/ payloadMax;
      final neededDigits = total.toString().length;
      if (neededDigits > digits) {
        digits = neededDigits;
        continue;
      }

      final chunks = <Uint8List>[];
      for (var i = 0; i < total; i++) {
        final start = i * payloadMax;
        final end = start + payloadMax > bytes.length
            ? bytes.length
            : start + payloadMax;
        final frame = _frame(
          i,
          total,
          Uint8List.sublistView(Uint8List.fromList(bytes), start, end),
        );
        if (frame.length > maxBytes) {
          throw StateError(
            'encoded BLE frame is ${frame.length} bytes, limit is $maxBytes',
          );
        }
        chunks.add(frame);
      }
      return chunks;
    }
  }

  /// インデックスが [digits] 桁のとき、フレームが [maxBytes] に収まる生バイト数。
  static int _maxRawPayload(int maxBytes, int digits) {
    final index = _nines(digits);
    var low = 0;
    var high = maxBytes;
    var best = 0;
    while (low <= high) {
      final mid = (low + high) >> 1;
      final frame = _frame(index, index, Uint8List(mid));
      if (frame.length <= maxBytes) {
        best = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    return best;
  }

  static int _nines(int digits) {
    var n = 0;
    for (var i = 0; i < digits; i++) {
      n = n * 10 + 9;
    }
    return n;
  }

  static Uint8List _frame(int index, int total, Uint8List raw) {
    final frame = jsonEncode({
      'i': index,
      'n': total,
      'p': base64Encode(raw),
    });
    return Uint8List.fromList(utf8.encode(frame));
  }

  static String? decodeChunk(Uint8List data, {Map<int, String>? assembly}) {
    final text = utf8.decode(data);
    if (!text.startsWith('{')) {
      return text;
    }
    final map = jsonDecode(text) as Map<String, dynamic>;
    if (!map.containsKey('i')) {
      return text;
    }
    final index = map['i'] as int;
    final total = map['n'] as int;
    final payload = map['p'] as String;
    assembly ??= {};
    assembly[index] = payload;
    if (assembly.length < total) return null;
    final bytes = BytesBuilder();
    for (var i = 0; i < total; i++) {
      final part = assembly[i];
      if (part == null) return null;
      bytes.add(base64Decode(part));
    }
    assembly.clear();
    return utf8.decode(bytes.takeBytes());
  }
}
