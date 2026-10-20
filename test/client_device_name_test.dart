import 'package:clipboard_share/services/client_device_name.dart';
import 'package:test/test.dart';

void main() {
  group('parseClientDeviceName', () {
    test('name フィールドを返す', () {
      expect(
        parseClientDeviceName({'name': 'edulaom'}),
        'edulaom',
      );
    });

    test('空文字は null', () {
      expect(parseClientDeviceName({'name': '  '}), isNull);
      expect(parseClientDeviceName({'name': 'localhost'}), isNull);
      expect(parseClientDeviceName({}), isNull);
    });
  });
}
