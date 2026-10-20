import 'package:bluetooth_low_energy/bluetooth_low_energy.dart';

/// ClipSync BLE GATT 定義（PC = Peripheral、スマホ = Central）。
///
/// ## 広告パケット（31 バイト）と Apple の実効上限
/// BLE 広告は最大 31 バイト。Flags（約 3B）を除くと実質 ~28B。
/// Apple Core Bluetooth もフォアグラウンドで「名前 + サービス UUID」に約 28B
/// （各 AD の 2B ヘッダは別カウント）と案内している。
///
/// | 要素 | ペイロード |
/// |---|---|
/// | 128-bit Service UUID ×1 | 16 B |
/// | ローカル名 `ClipSync` (8) | 8 B |
/// | 合計 | 24 B ≤ 28 B → 収まる |
///
/// `ClipSync-<hostname>`（例 15 文字）+ 128-bit UUID は 15+16=31 > 28 で溢れる。
/// 溢れた UUID は Apple 独自の overflow 領域に入り、**Android からは見えない**。
/// そのため広告名は短く固定し、ホスト名は GATT deviceInfo で渡す。
///
/// 旧 `UUID.short(0xC151)` は Bluetooth Base 上の 16-bit 展開で、
/// Apple 広告に乗りにくい／Android と不一致になりやすいため、独自 128-bit に変更。
class BleProtocol {
  /// 独自 128-bit（Bluetooth Base 上の short 展開ではない）。
  static final serviceUuid = UUID.fromString(
    '8e88c151-7a2b-4e6d-9c1f-2a3b4c5d6e01',
  );
  static final deviceInfoUuid = UUID.fromString(
    '8e88c152-7a2b-4e6d-9c1f-2a3b4c5d6e01',
  );
  static final messageUuid = UUID.fromString(
    '8e88c153-7a2b-4e6d-9c1f-2a3b4c5d6e01',
  );

  /// 広告用ローカル名（8 文字。128-bit UUID と併用しても 31B 内に収める）
  static const advertiseName = 'ClipSync';

  /// Apple 実効予算 28B − UUID 16B を想定した名前の最大長
  static const maxAdvertiseNameBytes = 12;

  static const protocolVersion = 2;

  /// 1 チャンクあたりの最大 JSON バイト数（MTU 余裕）。
  static const maxChunkBytes = 400;
}
