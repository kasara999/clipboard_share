import 'ble_host_info.dart';
import 'identity_key_service.dart';
import 'token_service.dart';

/// BLE ペアリング用 QR ペイロード。
///
/// 例: clipsync://ble-pair?v=2&token=...&pk=...&name=chicow
class BlePairingQr {
  static const scheme = 'clipsync';
  static const host = 'ble-pair';
  static const version = '2';

  /// 新しい一時トークンを発行して QR 文字列を作る。
  static Future<String> build() async {
    await IdentityKeyService.instance.ensureInitialized();
    final token = TokenService.rotate();
    final pk = IdentityKeyService.instance.publicKeyBase64;
    final name = bleHostDisplayName();
    return Uri(
      scheme: scheme,
      host: host,
      queryParameters: {
        'v': version,
        'token': token,
        'pk': pk,
        'name': name,
      },
    ).toString();
  }
}
