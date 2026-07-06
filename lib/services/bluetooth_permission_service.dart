import 'dart:io' show Platform;

import 'package:flutter/services.dart';

/// macOS の Bluetooth 許可を初回起動時に案内する。
class BluetoothPermissionService {
  static const _channel = MethodChannel('clipsync/settings');

  bool get isRequired => Platform.isMacOS;

  Future<bool> hasCompletedOnboarding() async {
    if (!isRequired) return true;
    return await _channel.invokeMethod<bool>(
          'hasBluetoothPermissionPrompted',
        ) ??
        false;
  }

  Future<void> markCompleted() async {
    if (!isRequired) return;
    await _channel.invokeMethod<void>('setBluetoothPermissionPrompted');
  }
}
