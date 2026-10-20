import 'package:clipboard_share/constants/ble_protocol.dart';
import 'package:clipboard_share/services/ble_host_info.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('128-bit UUID is not Bluetooth Base short form', () {
    expect(BleProtocol.serviceUuid.isShort, isFalse);
    expect(BleProtocol.deviceInfoUuid.isShort, isFalse);
    expect(BleProtocol.messageUuid.isShort, isFalse);
  });

  test('advertise name fits Apple 28-byte budget with one 128-bit UUID', () {
    // Apple: ~28B for name + service UUIDs (headers excluded).
    // One 128-bit UUID = 16B → name payload budget ≈ 12B.
    const uuidPayload = 16;
    const appleBudget = 28;
    final name = bleAdvertiseName();
    expect(name.length, lessThanOrEqualTo(BleProtocol.maxAdvertiseNameBytes));
    expect(uuidPayload + name.length, lessThanOrEqualTo(appleBudget));
  });

  test('legacy long host-prefixed name would overflow with 128-bit UUID', () {
    const longName = 'ClipSync-chicow'; // 15
    const uuidPayload = 16;
    const appleBudget = 28;
    expect(longName.length + uuidPayload, greaterThan(appleBudget));
  });
}
