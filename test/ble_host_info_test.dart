import 'package:clipboard_share/services/ble_host_info.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('bleHostDisplayName は空でない表示名を返す', () {
    final name = bleHostDisplayName();
    expect(name, isNotEmpty);
  });
}
