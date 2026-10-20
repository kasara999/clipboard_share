import 'dart:math';

/// 一時セッショントークン（QR に載せ、BLE 認証で検証する）。
/// 長期の身元は [IdentityKeyService]、こちらは短命の合言葉。
class TokenService {
  static String? _token;

  static String get token {
    _token ??= _generateToken();
    return _token!;
  }

  /// QR 表示のたびに新しい一時トークンを発行する。
  static String rotate() {
    _token = _generateToken();
    return _token!;
  }

  static String _generateToken() {
    const chars =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
    final random = Random.secure();
    return List.generate(32, (_) => chars[random.nextInt(chars.length)]).join();
  }

  static void ensureInitialized() {
    // ignore: unnecessary_statements
    token;
  }

  static bool validate(String value) => value == token;
}
