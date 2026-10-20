import 'dart:io';

import '../constants/ble_protocol.dart';

String? _cachedDisplayName;

/// Bluetooth / UI / QR 用の PC 表示名。
///
/// macOS では「コンピュータ名」（例: chicow）を優先する。
/// [Platform.localHostname] は eduroam 等で一時的なネットワーク名になることがある。
String bleHostDisplayName() {
  final cached = _cachedDisplayName;
  if (cached != null && cached.isNotEmpty) return cached;
  final resolved = _resolveDisplayName();
  _cachedDisplayName = resolved;
  return resolved;
}

String _resolveDisplayName() {
  if (Platform.isMacOS) {
    final computer = _scutilGet('ComputerName');
    if (_isUsableDisplayName(computer)) return computer!;
    final local = _scutilGet('LocalHostName');
    if (_isUsableDisplayName(local)) return local!;
  }

  if (Platform.isWindows) {
    final envName = Platform.environment['COMPUTERNAME']?.trim();
    if (_isUsableDisplayName(envName)) return envName!;
  }

  try {
    final raw = Platform.localHostname.trim();
    final short = raw.split('.').first.trim();
    if (_isUsableDisplayName(short) && !_looksLikeNetworkAssignedName(raw)) {
      return short;
    }
  } catch (_) {}

  return BleProtocol.advertiseName;
}

String? _scutilGet(String key) {
  try {
    final result = Process.runSync('scutil', ['--get', key]);
    if (result.exitCode != 0) return null;
    final value = (result.stdout as String).trim();
    return value.isEmpty ? null : value;
  } catch (_) {
    return null;
  }
}

bool _isUsableDisplayName(String? name) {
  if (name == null) return false;
  final short = name.trim().split('.').first.trim();
  if (short.isEmpty) return false;
  if (short.toLowerCase() == 'localhost') return false;
  return true;
}

/// eduroam / DHCP 由来の一時ホスト名っぽいものを除外する。
bool _looksLikeNetworkAssignedName(String raw) {
  final lower = raw.toLowerCase();
  if (lower.contains('eduroam')) return true;
  if (lower.contains('.wlan.')) return true;
  if (lower.contains('.lan.')) return true;
  // FQDN っぽい（ドットが2つ以上）はネットワーク名のことが多い
  if ('.'.allMatches(raw).length >= 2) return true;
  // eduroam-078-104-022-189 のようなパターン
  if (RegExp(r'^\w+-\d{1,3}-\d{1,3}-\d{1,3}-\d{1,3}$').hasMatch(raw.split('.').first)) {
    return true;
  }
  return false;
}

/// BLE アドバタイズ用のローカル名。
///
/// 128-bit サービス UUID（16B）と同居させるため、長い `ClipSync-host` は使わない。
/// ホスト名は GATT deviceInfo / 接続後 UI で渡す。
String bleAdvertiseName() {
  assert(BleProtocol.advertiseName.length <= BleProtocol.maxAdvertiseNameBytes);
  return BleProtocol.advertiseName;
}
