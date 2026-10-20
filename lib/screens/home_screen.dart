import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../constants/platform_labels.dart';
import '../services/ble_server_service.dart';
import '../services/bluetooth_permission_service.dart';
import '../services/ble_pairing_qr.dart';
import '../services/clipboard_service.dart';
import '../services/identity_key_service.dart';
import '../services/websocket_server.dart';
import '../services/windows_firewall_service.dart';

// 【home_screen.dart】
// アプリの画面全体を管理するファイル。
// WebSocketServerとClipboardServiceを組み合わせて、
// 「クリップボードの変化を検知 → iPhoneに送信」
// 「iPhoneからの受信 → クリップボードに書き込み」を実現している。

// 履歴1件分（相手端末から受信したもののみ）
class _HistoryEntry {
  final ClipboardItem item;
  final String? remoteLabel;
  _HistoryEntry(this.item, {this.remoteLabel});
}

// StatefulWidget: 状態（変化するデータ）を持つ画面
// 接続デバイス数やクリップボード履歴が変わるたびに画面を再描画する
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  // サービスクラスのインスタンスを作成（画面とサービスを繋ぐ）
  final _server = WebSocketServer();
  final _bleServer = BleServerService();
  final _clipboardService = ClipboardService();
  final _bluetoothPermission = BluetoothPermissionService();

  List<BleConnectedDevice> _bleDevices = [];
  final List<_HistoryEntry> _history = [];   // クリップボード履歴（最大50件）
  String? _lastSharedKey;
  String? _bleError;
  String? _bleNotice;
  bool _bleReady = false;

  // StreamSubscription: Streamの購読を管理するオブジェクト
  // disposeで一括キャンセルできるようにリストで管理する
  final List<StreamSubscription> _subs = [];

  // initState: ウィジェットが画面に表示される直前に1回だけ呼ばれる
  @override
  void initState() {
    super.initState();
    _startServer();
    _setupClipboardSync();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_promptBluetoothPermissionIfNeeded());
    });
  }

  Future<void> _promptBluetoothPermissionIfNeeded() async {
    if (!BleServerService.isSupported) return;

    if (!_bluetoothPermission.isRequired) {
      await _startBleServer();
      return;
    }

    if (await _bluetoothPermission.hasCompletedOnboarding()) {
      await _startBleServer();
      return;
    }

    if (!mounted) return;
    final allow = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('Use Bluetooth'),
        content: const Text(
          'ClipSync needs Bluetooth to connect to ClipSync on your phone.\n\n'
          'In the macOS dialog that appears next, choose Allow.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Not now'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Allow'),
          ),
        ],
      ),
    );

    if (!mounted) return;
    if (allow != true) {
      setState(() {
        _bleReady = false;
        _bleNotice =
            'Bluetooth listening is off. Allow Bluetooth to pair with your phone.';
      });
      return;
    }

    await _bluetoothPermission.markCompleted();
    await _startBleServer();
  }

  // WebSocket は後方互換で起動（BLE のみ UI）。失敗しても BLE ペアリングは続行。
  Future<void> _startServer() async {
    try {
      if (Platform.isWindows) {
        await WindowsFirewallService.tryAllowInboundPort(
          WebSocketServer.defaultPort,
        );
      }
      await _server.start();
    } catch (_) {
      return;
    }

    _subs.add(_server.messageStream.listen((message) async {
      if (message['type'] != 'clipboard') return;
      await _addRemoteToHistory(message);
    }));
  }

  Future<void> _startBleServer() async {
    if (!BleServerService.isSupported) return;
    try {
      await _bleServer.start();
    } catch (e) {
      if (!mounted) return;
      final message = e is StateError &&
              e.message.trim().isNotEmpty &&
              !e.message.contains('Exception')
          ? e.message
          : 'Could not start Bluetooth listening. '
              'Make sure Bluetooth is on and ClipSync is allowed in system settings.';
      setState(() {
        _bleReady = false;
        _bleError = message;
      });
      return;
    }

    _bleReady = true;
    _bleError = null;
    _bleNotice = null;
    if (mounted) setState(() {});

    _subs.add(_bleServer.devicesStream.listen((devices) {
      if (!mounted) return;
      setState(() => _bleDevices = devices);
    }));

    _subs.add(_bleServer.messageStream.listen((message) async {
      if (message['type'] != 'clipboard') return;
      await _addRemoteToHistory(message);
    }));
  }

  // クリップボードの定期監視を開始して、変化があれば全iPhoneに送信する
  void _setupClipboardSync() {
    _clipboardService.startPolling();
    // itemStream: ClipboardServiceからクリップボード変化のイベントが流れてくるStream
    _subs.add(_clipboardService.itemStream.listen((item) {
      _onLocalClipboard(item);
    }));
  }

  String _remoteDeviceLabel(Map<String, dynamic> message) {
    return PlatformLabels.mobile(message['origin'] as String?);
  }

  String _connectedDeviceLabel({String? displayName, required String platform}) {
    if (displayName != null &&
        displayName.isNotEmpty &&
        displayName.toLowerCase() != 'localhost') {
      return displayName;
    }
    return PlatformLabels.mobile(platform);
  }

  String _connectionStatusLine({
    required String transport,
    required String? displayName,
    required String platform,
  }) {
    return '$transport connected: ${_connectedDeviceLabel(displayName: displayName, platform: platform)}';
  }

  String? _contentKey(ClipboardItem item) {
    if (item.type == ClipboardItemType.text) {
      final text = item.text;
      if (text == null) return null;
      return 't:$text';
    }
    final bytes = item.imageBytes;
    if (bytes == null) return null;
    final n = bytes.length.clamp(0, 64);
    return 'i:${bytes.length}:${base64Encode(bytes.sublist(0, n))}';
  }

  bool _sameClipboardContent(ClipboardItem a, ClipboardItem b) {
    final ka = _contentKey(a);
    final kb = _contentKey(b);
    return ka != null && ka == kb;
  }

  bool _isDuplicateOfLast(ClipboardItem item) {
    final key = _contentKey(item);
    if (key == null) return false;
    if (key == _lastSharedKey) return true;
    if (_history.isNotEmpty && _sameClipboardContent(_history.first.item, item)) {
      return true;
    }
    return false;
  }

  void _rememberShared(ClipboardItem item) {
    final key = _contentKey(item);
    if (key != null) _lastSharedKey = key;
    _clipboardService.noteRemoteContent(item);
  }

  void _onLocalClipboard(ClipboardItem item) {
    if (_isDuplicateOfLast(item)) {
      _rememberShared(item);
      return;
    }
    // 履歴は相手端末からの受信のみ。自端末のコピーは送るだけ。
    _rememberShared(item);
    _broadcastClipboard(item);
  }

  void _broadcastClipboard(ClipboardItem item) {
    Map<String, dynamic>? message;
    if (item.type == ClipboardItemType.text && item.text != null) {
      message = {
        'type': 'clipboard',
        'content_type': 'text',
        'content': item.text,
        'origin': Platform.operatingSystem,
      };
    } else if (item.type == ClipboardItemType.image && item.imageBytes != null) {
      message = {
        'type': 'clipboard',
        'content_type': 'image',
        'content': base64Encode(item.imageBytes!),
        'origin': Platform.operatingSystem,
      };
    }
    if (message == null) return;
    _server.broadcast(message);
    _bleServer.broadcast(message);
  }

  Future<void> _addRemoteToHistory(Map<String, dynamic> message) async {
    final type = message['content_type'] as String?;
    ClipboardItem? item;
    if (type == 'text') {
      item = ClipboardItem.text(message['content'] as String?);
    } else if (type == 'image') {
      final bytes = base64Decode(message['content'] as String);
      item = ClipboardItem.image(bytes);
    }
    if (item == null) return;
    final remoteItem = item;
    final label = _remoteDeviceLabel(message);
    final duplicate = _isDuplicateOfLast(remoteItem);
    // クリップボードへ書く前に指紋を揃える。監視が受信画像を自分のコピーと誤認しない。
    _rememberShared(remoteItem);

    if (type == 'text' && remoteItem.text != null) {
      await _clipboardService.setFromRemote({
        'content_type': 'text',
        'content': remoteItem.text,
      });
    } else if (type == 'image' && remoteItem.imageBytes != null) {
      await _clipboardService.setFromRemote({
        'content_type': 'image',
        'content': base64Encode(remoteItem.imageBytes!),
      });
    }

    if (duplicate) return;
    _addEntry(_HistoryEntry(remoteItem, remoteLabel: label));
  }

  void _addEntry(_HistoryEntry entry) {
    _history.insert(0, entry);
    if (_history.length > 50) _history.removeLast();
    setState(() {});
  }

  Future<void> _copyItemToClipboard(ClipboardItem item) async {
    if (item.type == ClipboardItemType.text && item.text != null) {
      await _clipboardService.setFromRemote({
        'content_type': 'text',
        'content': item.text,
      });
    } else if (item.type == ClipboardItemType.image && item.imageBytes != null) {
      await _clipboardService.setFromRemote({
        'content_type': 'image',
        'content': base64Encode(item.imageBytes!),
      });
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Copied to clipboard'), duration: Duration(seconds: 1)),
      );
    }
  }

  Future<void> _showQrDialog() async {
    try {
      await IdentityKeyService.instance.ensureInitialized();
      final qrData = await BlePairingQr.build();
      if (!mounted) return;

      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Center(child: Text('Scan with phone')),
          titlePadding: const EdgeInsets.fromLTRB(24, 20, 24, 0),
          contentPadding: const EdgeInsets.fromLTRB(24, 12, 24, 8),
          content: SizedBox(
            width: 280,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Text(
                  'On your phone, open ClipSync, tap Connect with Bluetooth, '
                  'and scan this QR code.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.35,
                    color: Colors.grey.shade700,
                  ),
                ),
                const SizedBox(height: 16),
                QrImageView(data: qrData, size: 240),
              ],
            ),
          ),
          actionsAlignment: MainAxisAlignment.center,
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Close'),
            ),
          ],
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not generate QR code')),
      );
    }
  }

  // dispose: ウィジェットが画面から取り除かれるときに呼ばれる（後片付け）
  // メモリリークを防ぐために、Streamの購読やタイマーを必ず解放する
  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel(); // 全Streamの購読を停止
    }
    _server.dispose();
    _bleServer.dispose();
    _clipboardService.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('ClipSync'),
        actions: [
          if (_history.isNotEmpty)
            IconButton(
              icon: const Icon(Icons.delete_sweep),
              tooltip: 'Clear history',
              onPressed: () => setState(() => _history.clear()),
            ),
        ],
      ),
      body: Column(
        children: [
          _buildStatusCard(),
          _buildDeviceSection(),
          const Divider(height: 1),
          Expanded(child: _buildHistory()),
        ],
      ),
    );
  }

  Widget _buildStatusCard() {
    return Card(
      margin: const EdgeInsets.all(12),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(
                  _bleReady
                      ? Icons.bluetooth_connected
                      : Icons.bluetooth_disabled,
                  color: _bleError != null
                      ? Colors.red
                      : _bleReady
                          ? Colors.green
                          : Colors.grey,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _bleError != null
                        ? 'Cannot start Bluetooth'
                        : _bleReady
                            ? 'Bluetooth ready (pair with QR)'
                            : 'Bluetooth is off',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
                FilledButton.icon(
                  icon: const Icon(Icons.qr_code, size: 18),
                  label: const Text('Show QR'),
                  onPressed: _bleReady
                      ? () => unawaited(_showQrDialog())
                      : null,
                ),
              ],
            ),
            if (_bleError != null) ...[
              const SizedBox(height: 8),
              Text(
                _bleError!,
                style: const TextStyle(fontSize: 12, color: Colors.red),
              ),
            ] else if (_bleNotice != null) ...[
              const SizedBox(height: 8),
              Text(
                _bleNotice!,
                style: const TextStyle(fontSize: 12, color: Colors.black54),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildDeviceSection() {
    // BLE のみの接続方針（Wi-Fi 接続はデバッグ用にサーバーは残すが UI には出さない）
    final entries = [
      ..._bleDevices.map((d) => ('Bluetooth', d.displayName, d.platform)),
    ];
    return AnimatedSize(
      duration: const Duration(milliseconds: 200),
      child: entries.isEmpty
          ? const Padding(
              padding: EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: Row(
                children: [
                  Icon(Icons.smartphone, size: 16, color: Colors.grey),
                  SizedBox(width: 6),
                  Text('No connected devices', style: TextStyle(color: Colors.grey, fontSize: 13)),
                ],
              ),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final (transport, displayName, platform) in entries)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                    child: Row(
                      children: [
                        const Icon(Icons.smartphone, color: Colors.green, size: 20),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _connectionStatusLine(
                              transport: transport,
                              displayName: displayName,
                              platform: platform,
                            ),
                            style: const TextStyle(
                              color: Colors.green,
                              fontWeight: FontWeight.w500,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
    );
  }

  Widget _buildHistory() {
    if (_history.isEmpty) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.content_paste_off, size: 48, color: Colors.grey),
            SizedBox(height: 8),
            Text('Nothing received yet', style: TextStyle(color: Colors.grey)),
          ],
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: Text(
            'Received (${_history.length})',
            style: Theme.of(context).textTheme.labelMedium?.copyWith(color: Colors.grey),
          ),
        ),
        Expanded(
          child: ListView.separated(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
            itemCount: _history.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (_, i) => _buildHistoryItem(_history[i]),
          ),
        ),
      ],
    );
  }

  Widget _buildHistoryItem(_HistoryEntry entry) {
    final item = entry.item;

    final sourceChip = Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: Colors.blue[50],
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        entry.remoteLabel ?? 'Mobile',
        style: TextStyle(fontSize: 10, color: Colors.blue[700]),
      ),
    );

    if (item.type == ClipboardItemType.text) {
      return ListTile(
        dense: true,
        leading: const Icon(Icons.text_fields, size: 18),
        title: Text(item.text ?? '', maxLines: 2, overflow: TextOverflow.ellipsis),
        subtitle: Row(
          children: [
            sourceChip,
            const SizedBox(width: 6),
            Text(_formatTime(item.timestamp), style: const TextStyle(fontSize: 11)),
          ],
        ),
        trailing: IconButton(
          icon: const Icon(Icons.copy, size: 16),
          tooltip: 'Copy',
          onPressed: () => _copyItemToClipboard(item),
        ),
        onTap: () => _copyItemToClipboard(item),
      );
    } else {
      return ListTile(
        dense: true,
        leading: const Icon(Icons.image, size: 18),
        title: item.imageBytes != null
            ? Image.memory(
                item.imageBytes!,
                height: 56,
                fit: BoxFit.contain,
                alignment: Alignment.centerLeft,
              )
            : const Text('Image'),
        subtitle: Row(
          children: [
            sourceChip,
            const SizedBox(width: 6),
            Text(_formatTime(item.timestamp), style: const TextStyle(fontSize: 11)),
          ],
        ),
        trailing: IconButton(
          icon: const Icon(Icons.copy, size: 16),
          tooltip: 'Copy',
          onPressed: () => _copyItemToClipboard(item),
        ),
        onTap: () => _copyItemToClipboard(item),
      );
    }
  }

  String _formatTime(DateTime dt) {
    return '${dt.hour.toString().padLeft(2, '0')}:'
        '${dt.minute.toString().padLeft(2, '0')}:'
        '${dt.second.toString().padLeft(2, '0')}';
  }
}
