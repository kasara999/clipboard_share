import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:path_provider/path_provider.dart';

/// PC の長期 X25519 鍵。秘密鍵は端末内のみ、公開鍵は QR に載せる。
class IdentityKeyService {
  IdentityKeyService._();
  static final instance = IdentityKeyService._();

  static const _fileName = 'clipsync_identity.json';
  final _x25519 = X25519();

  SimpleKeyPair? _keyPair;
  String? _publicKeyBase64;

  String get publicKeyBase64 {
    final value = _publicKeyBase64;
    if (value == null) {
      throw StateError('IdentityKeyService is not initialized');
    }
    return value;
  }

  Future<void> ensureInitialized() async {
    if (_keyPair != null) return;

    final file = await _identityFile();
    if (await file.exists()) {
      try {
        final map = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        final seed = base64Decode(map['seed'] as String);
        _keyPair = await _x25519.newKeyPairFromSeed(seed);
        final pub = await _keyPair!.extractPublicKey();
        _publicKeyBase64 = base64Encode(pub.bytes);
        return;
      } catch (_) {}
    }

    final seed = _randomSeed();
    _keyPair = await _x25519.newKeyPairFromSeed(seed);
    final pub = await _keyPair!.extractPublicKey();
    _publicKeyBase64 = base64Encode(pub.bytes);
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode({
      'seed': base64Encode(seed),
      'pk': _publicKeyBase64,
      'v': 1,
    }));
  }

  Uint8List _randomSeed() {
    final random = Random.secure();
    return Uint8List.fromList(List.generate(32, (_) => random.nextInt(256)));
  }

  Future<File> _identityFile() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/$_fileName');
  }
}
