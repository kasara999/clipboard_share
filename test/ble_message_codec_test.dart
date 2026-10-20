import 'dart:convert';
import 'dart:typed_data';

import 'package:clipboard_share/services/ble_message_codec.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('encode single chunk for small JSON', () {
    final chunks = BleMessageCodec.encode('{"type":"auth"}');
    expect(chunks.length, 1);
    expect(utf8.decode(chunks.first), '{"type":"auth"}');
  });

  test('encode and decode multi chunk message', () {
    final payload = 'x' * 900;
    final original = jsonEncode({'type': 'clipboard', 'content': payload});
    final chunks = BleMessageCodec.encode(original);

    expect(chunks.length, greaterThan(1));

    final assembly = <int, String>{};
    String? decoded;
    for (final chunk in chunks) {
      decoded = BleMessageCodec.decodeChunk(chunk, assembly: assembly);
    }
    expect(decoded, original);
  });

  test('encode respects maxBytes for MTU-limited notify', () {
    final original = jsonEncode({
      'type': 'auth_ok',
      'platform': 'macos',
      'name': 'chicow',
    });
    final chunks = BleMessageCodec.encode(original, maxBytes: 80);
    for (final chunk in chunks) {
      expect(chunk.length, lessThanOrEqualTo(80));
    }
    final assembly = <int, String>{};
    String? decoded;
    for (final chunk in chunks) {
      decoded = BleMessageCodec.decodeChunk(chunk, assembly: assembly);
    }
    expect(decoded, original);
  });

  test('encode never emits a chunk larger than maxBytes', () {
    final original = jsonEncode({
      'type': 'clipboard',
      'content': 'y' * 180,
    });
    for (var maxBytes = 1; maxBytes <= 96; maxBytes++) {
      List<Uint8List> chunks;
      try {
        chunks = BleMessageCodec.encode(original, maxBytes: maxBytes);
      } on StateError {
        continue;
      }
      for (final chunk in chunks) {
        expect(
          chunk.length,
          lessThanOrEqualTo(maxBytes),
          reason: 'maxBytes=$maxBytes',
        );
      }
      final assembly = <int, String>{};
      String? decoded;
      for (final chunk in chunks) {
        decoded = BleMessageCodec.decodeChunk(chunk, assembly: assembly);
      }
      expect(decoded, original, reason: 'maxBytes=$maxBytes');
    }
  });

  test('default ATT notify size cannot hide an oversized frame', () {
    final original = jsonEncode({
      'type': 'auth_ok',
      'platform': 'macos',
      'name': 'chicow',
    });
    expect(utf8.encode(original).length, greaterThan(20));
    expect(
      () => BleMessageCodec.encode(original, maxBytes: 20),
      throwsStateError,
    );
  });
}
