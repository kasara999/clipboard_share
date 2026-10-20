import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:typed_data';

import 'package:bluetooth_low_energy/bluetooth_low_energy.dart';

import '../constants/ble_protocol.dart';
import 'ble_host_info.dart';
import 'ble_message_codec.dart';
import 'client_device_name.dart';
import 'identity_key_service.dart';
import 'token_service.dart';

class BleConnectedDevice {
  final String id;
  final Central central;
  final DateTime connectedAt;
  final String platform;
  final String? displayName;

  BleConnectedDevice({
    required this.id,
    required this.central,
    required this.connectedAt,
    required this.platform,
    this.displayName,
  });

  String get address => central.uuid.toString();
}

/// PC 側 BLE Peripheral（GATT サーバー + アドバタイズ）。
class BleServerService {
  PeripheralManager? _manager;
  PeripheralManager get _mgr => _manager!;

  GATTCharacteristic? _messageCharacteristic;
  final Map<String, Central> _notifyCentrals = {};
  final Map<String, bool> _authenticated = {};
  final Map<String, BleConnectedDevice> _devices = {};
  final Map<String, Map<int, String>> _assemblyBuffers = {};
  final Map<String, Map<String, dynamic>> _pendingAuthOk = {};
  final Map<String, Timer> _unsubscribeCleanupTimers = {};

  bool _advertising = false;
  bool _started = false;

  final _devicesController = StreamController<List<BleConnectedDevice>>.broadcast();
  final _messageController = StreamController<Map<String, dynamic>>.broadcast();
  final _logController = StreamController<String>.broadcast();

  Stream<List<BleConnectedDevice>> get devicesStream => _devicesController.stream;
  Stream<Map<String, dynamic>> get messageStream => _messageController.stream;
  Stream<String> get logStream => _logController.stream;

  List<BleConnectedDevice> get devices => List.unmodifiable(_devices.values);
  bool get isAdvertising => _advertising;
  BluetoothLowEnergyState get state =>
      _manager?.state ?? BluetoothLowEnergyState.unknown;

  StreamSubscription? _readSub;
  StreamSubscription? _writeSub;
  StreamSubscription? _notifySub;
  StreamSubscription? _stateSub;

  static bool get isSupported =>
      Platform.isWindows || Platform.isMacOS || Platform.isAndroid;

  Future<void> start() async {
    if (!isSupported || _started) return;
    _manager ??= PeripheralManager();
    final manager = _manager!;
    TokenService.ensureInitialized();
    await IdentityKeyService.instance.ensureInitialized();

    await _waitForAdapterReady();

    _stateSub ??= manager.stateChanged.listen((event) async {
      if (event.state == BluetoothLowEnergyState.unauthorized) {
        _log('Bluetooth access not allowed (check System Settings)');
      }
    });

    await _waitForAdapterReady();

    _readSub ??= manager.characteristicReadRequested.listen(_onReadRequested);
    _writeSub ??= manager.characteristicWriteRequested.listen(_onWriteRequested);
    _notifySub ??= manager.characteristicNotifyStateChanged.listen(_onNotifyStateChanged);

    await manager.removeAllServices();

    final hostName = bleHostDisplayName();

    _messageCharacteristic = GATTCharacteristic.mutable(
      uuid: BleProtocol.messageUuid,
      properties: [
        GATTCharacteristicProperty.read,
        GATTCharacteristicProperty.write,
        GATTCharacteristicProperty.writeWithoutResponse,
        GATTCharacteristicProperty.notify,
      ],
      permissions: [
        GATTCharacteristicPermission.read,
        GATTCharacteristicPermission.write,
      ],
      descriptors: [],
    );

    final deviceInfoCharacteristic = GATTCharacteristic.mutable(
      uuid: BleProtocol.deviceInfoUuid,
      properties: [GATTCharacteristicProperty.read],
      permissions: [GATTCharacteristicPermission.read],
      descriptors: [],
    );

    final service = GATTService(
      uuid: BleProtocol.serviceUuid,
      isPrimary: true,
      includedServices: [],
      characteristics: [
        deviceInfoCharacteristic,
        _messageCharacteristic!,
      ],
    );

    await manager.addService(service);

    final advertiseName = bleAdvertiseName();
    final advertisement = Advertisement(
      name: advertiseName,
      serviceUUIDs: [BleProtocol.serviceUuid],
    );
    await manager.startAdvertising(advertisement);
    _advertising = true;
    _started = true;
    _log('Bluetooth listening started ($hostName / adv=$advertiseName)');
  }

  Future<void> stop() async {
    if (!_started) return;
    final manager = _manager;
    if (manager == null) return;
    if (_advertising) {
      await manager.stopAdvertising();
      _advertising = false;
    }
    await manager.removeAllServices();
    for (final timer in _unsubscribeCleanupTimers.values) {
      timer.cancel();
    }
    _unsubscribeCleanupTimers.clear();
    _notifyCentrals.clear();
    _authenticated.clear();
    _pendingAuthOk.clear();
    _devices.clear();
    _devicesController.add(devices);
    _started = false;
    _log('Bluetooth listening stopped');
  }

  void broadcast(Map<String, dynamic> message, {String? excludeId}) {
    final characteristic = _messageCharacteristic;
    if (characteristic == null || !_advertising) return;

    for (final entry in _notifyCentrals.entries) {
      if (excludeId != null && entry.key == excludeId) continue;
      if (_authenticated[entry.key] != true) continue;
      unawaited(_sendToCentral(entry.value, message));
    }
  }

  Future<bool> _notifyChunks(
    Central central,
    GATTCharacteristic characteristic,
    List<Uint8List> chunks,
  ) async {
    for (final chunk in chunks) {
      try {
        await _mgr.notifyCharacteristic(
          central,
          characteristic,
          value: chunk,
        );
      } catch (e) {
        _log('Bluetooth notify failed (${chunk.length} bytes): $e');
        return false;
      }
    }
    return true;
  }

  Future<void> _waitForAdapterReady() async {
    final manager = _manager;
    if (manager == null) return;

    BluetoothLowEnergyState current = manager.state;
    if (current == BluetoothLowEnergyState.unknown) {
      current = await manager.stateChanged
          .map((event) => event.state)
          .firstWhere((state) => state != BluetoothLowEnergyState.unknown)
          .timeout(const Duration(seconds: 10));
    }

    switch (current) {
      case BluetoothLowEnergyState.poweredOn:
        return;
      case BluetoothLowEnergyState.unauthorized:
        throw StateError(
          'Bluetooth access is not allowed. '
          'In System Settings → Privacy & Security → Bluetooth, allow ClipSync.',
        );
      case BluetoothLowEnergyState.poweredOff:
        throw StateError('Bluetooth is off. Turn on Bluetooth on this PC.');
      case BluetoothLowEnergyState.unsupported:
        throw StateError('This PC does not support Bluetooth listening.');
      default:
        throw StateError('Bluetooth is not ready ($current)');
    }
  }

  Future<void> _ensureAuthorized() async {
    final manager = _manager;
    if (manager == null) return;
    if (manager.state != BluetoothLowEnergyState.unauthorized) return;
    if (Platform.isAndroid) {
      await manager.authorize();
      return;
    }
    throw StateError(
      'Bluetooth access is not allowed. '
      'Allow ClipSync to use Bluetooth in System Settings.',
    );
  }

  Future<void> _onReadRequested(GATTCharacteristicReadRequestedEventArgs event) async {
    final request = event.request;
    final characteristic = event.characteristic;
    if (characteristic.uuid != BleProtocol.deviceInfoUuid) {
      await _mgr.respondReadRequestWithError(
        request,
        error: GATTError.readNotPermitted,
      );
      return;
    }
    final deviceInfo = utf8.encode(jsonEncode({
      'token': TokenService.token,
      'platform': Platform.operatingSystem,
      'name': bleHostDisplayName(),
      'pk': IdentityKeyService.instance.publicKeyBase64,
      'v': BleProtocol.protocolVersion,
    }));
    final offset = request.offset;
    final value = Uint8List.fromList(
      deviceInfo.sublist(offset.clamp(0, deviceInfo.length)),
    );
    await _mgr.respondReadRequestWithValue(request, value: value);
  }

  Future<void> _onWriteRequested(GATTCharacteristicWriteRequestedEventArgs event) async {
    final request = event.request;
    final central = event.central;
    final centralId = central.uuid.toString();

    if (event.characteristic.uuid != BleProtocol.messageUuid) {
      await _mgr.respondWriteRequest(request);
      return;
    }

    await _mgr.respondWriteRequest(request);
    await _handleIncoming(central, request.value);
  }

  Future<void> _handleIncoming(Central central, Uint8List data) async {
    final centralId = central.uuid.toString();
    final assembly = _assemblyBuffers.putIfAbsent(centralId, () => {});
    final jsonText = BleMessageCodec.decodeChunk(data, assembly: assembly);
    if (jsonText == null) return;

    try {
      final message = jsonDecode(jsonText) as Map<String, dynamic>;
      final type = message['type'] as String?;

      if (type == 'auth') {
        final token = message['token'] as String?;
        if (token != null && TokenService.validate(token)) {
          final already = _authenticated[centralId] == true;
          _authenticated[centralId] = true;
          final platform = message['platform'] as String? ?? 'unknown';
          final clientName = parseClientDeviceName(message);
          final device = BleConnectedDevice(
            id: centralId,
            central: central,
            connectedAt: DateTime.now(),
            platform: platform,
            displayName: clientName,
          );
          _devices[centralId] = device;
          _devicesController.add(devices);
          final authOk = {
            'type': 'auth_ok',
            'platform': Platform.operatingSystem,
            'name': bleHostDisplayName(),
          };
          // 購読前／notify 失敗／クライアント再送に備えて保持し、送れるまで再試行する
          _pendingAuthOk[centralId] = authOk;
          unawaited(_flushAuthOk(central, centralId));
          if (!already) {
            _log('Bluetooth auth succeeded (${clientName ?? platform})');
          } else {
            _log('Bluetooth auth resent (${clientName ?? platform})');
          }
        } else {
          _log('Bluetooth auth failed');
          if (_notifyCentrals.containsKey(centralId)) {
            await _sendToCentral(central, {
              'type': 'auth_error',
              'message': 'Invalid token',
            });
          }
        }
        return;
      }

      if (_authenticated[centralId] != true) return;

      _messageController.add(message);
    } catch (_) {}
  }

  Future<bool> _sendToCentral(Central central, Map<String, dynamic> message) async {
    final characteristic = _messageCharacteristic;
    if (characteristic == null) return false;

    var maxLen = BleProtocol.maxChunkBytes;
    try {
      maxLen = await _mgr.getMaximumNotifyLength(central);
    } catch (e) {
      _log('getMaximumNotifyLength failed: $e');
    }
    if (maxLen < 1) maxLen = 1;

    final List<Uint8List> chunks;
    try {
      chunks = BleMessageCodec.encode(
        jsonEncode(message),
        maxBytes: maxLen,
      );
    } catch (e) {
      _log('Bluetooth message does not fit notify length $maxLen: $e');
      return false;
    }
    return _notifyChunks(central, characteristic, chunks);
  }

  /// auth_ok を notify 購読待ち込みで数回再送する（時間差・一時失敗に強くする）。
  Future<void> _flushAuthOk(Central central, String centralId) async {
    for (var attempt = 0; attempt < 5; attempt++) {
      final pending = _pendingAuthOk[centralId];
      if (pending == null) return;
      if (!_notifyCentrals.containsKey(centralId)) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        continue;
      }
      final sent = await _sendToCentral(central, pending);
      if (sent) {
        _pendingAuthOk.remove(centralId);
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  }

  void _onNotifyStateChanged(GATTCharacteristicNotifyStateChangedEventArgs event) {
    final centralId = event.central.uuid.toString();
    if (event.characteristic.uuid != BleProtocol.messageUuid) return;

    if (event.state) {
      _unsubscribeCleanupTimers.remove(centralId)?.cancel();
      _notifyCentrals[centralId] = event.central;
      _log('Bluetooth notifications subscribed ($centralId)');
      if (_pendingAuthOk.containsKey(centralId)) {
        unawaited(_flushAuthOk(event.central, centralId));
      }
    } else {
      // CCCD の一瞬オフ対策: すぐには切断扱いにせず、再購読がなければ掃除する
      _notifyCentrals.remove(centralId);
      _log('Bluetooth notifications unsubscribed ($centralId)');
      _unsubscribeCleanupTimers[centralId]?.cancel();
      _unsubscribeCleanupTimers[centralId] = Timer(
        const Duration(seconds: 2),
        () {
          if (_notifyCentrals.containsKey(centralId)) return;
          _pendingAuthOk.remove(centralId);
          _authenticated.remove(centralId);
          _devices.remove(centralId);
          _assemblyBuffers.remove(centralId);
          _devicesController.add(devices);
          _unsubscribeCleanupTimers.remove(centralId);
          _log('Bluetooth disconnected ($centralId)');
        },
      );
    }
  }

  void _log(String message) {
    developer.log(message, name: 'ClipSync.BLE');
    if (!_logController.isClosed) {
      _logController.add(message);
    }
  }

  void dispose() {
    _readSub?.cancel();
    _writeSub?.cancel();
    _notifySub?.cancel();
    _stateSub?.cancel();
    stop();
    _devicesController.close();
    _messageController.close();
    _logController.close();
  }
}
