import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../constants/platform_labels.dart';
import '../services/ble_server_service.dart';
import '../services/bluetooth_permission_service.dart';
import '../services/clipboard_service.dart';
import '../services/local_ip_service.dart';
import '../services/token_service.dart';
import '../services/websocket_server.dart';
import '../services/windows_firewall_service.dart';

// 【home_screen.dart】
// アプリの画面全体を管理するファイル。
// WebSocketServerとClipboardServiceを組み合わせて、
// 「クリップボードの変化を検知 → iPhoneに送信」
// 「iPhoneからの受信 → クリップボードに書き込み」を実現している。

// クリップボードの内容がどちら側から来たかを区別するための列挙型
enum _Source { local, remote } // local=このPC, remote=モバイル

// 履歴1件分のデータ（内容 + 送信元）
class _HistoryEntry {
  final ClipboardItem item;
  final _Source source;
  final String? remoteLabel;
  _HistoryEntry(this.item, this.source, {this.remoteLabel});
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

  List<ConnectedDevice> _devices = [];
  List<BleConnectedDevice> _bleDevices = [];
  final List<_HistoryEntry> _history = [];   // クリップボード履歴（最大50件）
  String? _localIp;
  bool _serverRunning = false;
  String? _bleError;
  String? _serverError;
  String? _firewallHint;
  final List<String> _connectionLogs = [];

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
        title: const Text('Bluetooth の使用'),
        content: const Text(
          'スマートフォンの ClipSync と Bluetooth で接続するために、'
          'Bluetooth の使用許可が必要です。\n\n'
          '次に表示される macOS のダイアログで「許可」を選んでください。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('あとで'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('許可する'),
          ),
        ],
      ),
    );

    if (!mounted || allow != true) return;

    await _bluetoothPermission.markCompleted();
    await _startBleServer();
  }

  // WebSocketサーバーを起動して、接続・メッセージの監視を開始する
  Future<void> _startServer() async {
    try {
      if (Platform.isWindows) {
        final fw = await WindowsFirewallService.tryAllowInboundPort(
          WebSocketServer.defaultPort,
        );
        if (!mounted) return;
        // ユーザーの対応が必要な場合のみ表示する
        _firewallHint = switch (fw.status) {
          FirewallSetupStatus.failed =>
            'ファイアウォール規則の自動追加に失敗しました。McAfee 等でポート ${WebSocketServer.defaultPort} を許可してください。',
          _ => null,
        };
      }

      await _server.start();
      final entries = await LocalIpService.getLanIpEntries();
      final ip = LocalIpService.pickBestLanIp(entries)?.ip ??
          await LocalIpService.getLanIPv4();
      if (!mounted) return;
      setState(() {
        _serverRunning = true;
        _localIp = ip;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _serverError = e.toString());
      return;
    }

    _subs.add(_server.devicesStream.listen((devices) {
      setState(() => _devices = devices);
    }));

    _subs.add(_server.messageStream.listen((message) async {
      _addRemoteToHistory(message);
    }));

    _subs.add(_server.connectionLogStream.listen((event) {
      _pushLog(event.message);
    }));
  }

  // ログはメイン画面には出さず、ログダイアログからだけ見られるようにする
  void _pushLog(String message) {
    if (!mounted) return;
    setState(() {
      _connectionLogs.insert(0, '[${_formatTime(DateTime.now())}] $message');
      if (_connectionLogs.length > 100) _connectionLogs.removeLast();
    });
  }

  Future<void> _startBleServer() async {
    if (!BleServerService.isSupported) return;
    try {
      await _bleServer.start();
      if (!mounted) return;
      _pushLog('Bluetooth 待ち受けを開始しました');
    } catch (e) {
      if (!mounted) return;
      final message = e is StateError ? e.message : e.toString();
      setState(() => _bleError = message);
      _pushLog('Bluetooth 起動エラー: $message');
      return;
    }

    _subs.add(_bleServer.devicesStream.listen((devices) {
      if (!mounted) return;
      setState(() => _bleDevices = devices);
    }));

    _subs.add(_bleServer.messageStream.listen((message) async {
      _addRemoteToHistory(message);
    }));

    _subs.add(_bleServer.logStream.listen(_pushLog));
  }

  Future<void> _refreshLocalIp() async {
    final entries = await LocalIpService.getLanIpEntries();
    final ip = LocalIpService.pickBestLanIp(entries)?.ip;
    if (!mounted) return;
    setState(() => _localIp = ip);
  }

  // クリップボードの定期監視を開始して、変化があれば全iPhoneに送信する
  void _setupClipboardSync() {
    _clipboardService.startPolling();
    // itemStream: ClipboardServiceからクリップボード変化のイベントが流れてくるStream
    _subs.add(_clipboardService.itemStream.listen((item) {
      _onLocalClipboard(item);
    }));
  }

  String get _localPlatformLabel => PlatformLabels.desktopLocal();

  String _remoteDeviceLabel(Map<String, dynamic> message) {
    return PlatformLabels.mobile(message['origin'] as String?);
  }

  IconData _deviceIcon(String platform) {
    switch (platform) {
      case 'android':
        return Icons.android;
      case 'ios':
        return Icons.phone_iphone;
      default:
        return Icons.smartphone;
    }
  }

  bool _sameClipboardContent(ClipboardItem a, ClipboardItem b) {
    if (a.type != b.type) return false;
    if (a.type == ClipboardItemType.text) {
      return a.text == b.text;
    }
    final aBytes = a.imageBytes;
    final bBytes = b.imageBytes;
    if (aBytes == null || bBytes == null) return false;
    if (aBytes.length != bBytes.length) return false;
    final n = aBytes.length.clamp(0, 64);
    for (var i = 0; i < n; i++) {
      if (aBytes[i] != bBytes[i]) return false;
    }
    return true;
  }

  void _onLocalClipboard(ClipboardItem item) {
    if (_history.isNotEmpty &&
        _history.first.source == _Source.remote &&
        _sameClipboardContent(_history.first.item, item)) {
      return;
    }
    _addEntry(_HistoryEntry(item, _Source.local));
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

  void _addRemoteToHistory(Map<String, dynamic> message) {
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

    _clipboardService.noteRemoteContent(remoteItem);

    if (_history.isNotEmpty &&
        _history.first.source == _Source.local &&
        _sameClipboardContent(_history.first.item, remoteItem)) {
      setState(() => _history[0] = _HistoryEntry(remoteItem, _Source.remote, remoteLabel: label));
      return;
    }
    _addEntry(_HistoryEntry(remoteItem, _Source.remote, remoteLabel: label));
  }

  void _addEntry(_HistoryEntry entry) {
    setState(() {
      _history.insert(0, entry);
      if (_history.length > 50) _history.removeLast();
    });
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
        const SnackBar(content: Text('クリップボードにコピーしました'), duration: Duration(seconds: 1)),
      );
    }
  }

  void _showQrDialog() {
    final ip = _localIp ?? '0.0.0.0';
    final token = TokenService.token;
    final qrData = 'clipsync://$ip:${WebSocketServer.defaultPort}?token=$token';

    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('スマホで読み取ってください'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            QrImageView(data: qrData, size: 240),
            const SizedBox(height: 12),
            Text(
              '$ip:${WebSocketServer.defaultPort}',
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            _TokenRow(token: token),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('閉じる'),
          ),
        ],
      ),
    );
  }

  // トラブルシューティング用の接続ログ（通常操作では見せない）
  void _showLogDialog() {
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('接続ログ'),
        content: SizedBox(
          width: 420,
          height: 360,
          child: _connectionLogs.isEmpty
              ? const Center(
                  child: Text('ログはまだありません', style: TextStyle(color: Colors.grey)),
                )
              : ListView.builder(
                  itemCount: _connectionLogs.length,
                  itemBuilder: (_, i) => Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: SelectableText(
                      _connectionLogs[i],
                      style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
                    ),
                  ),
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('閉じる'),
          ),
        ],
      ),
    );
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
              tooltip: '履歴をクリア',
              onPressed: () => setState(() => _history.clear()),
            ),
          IconButton(
            icon: const Icon(Icons.receipt_long),
            tooltip: '接続ログ',
            onPressed: _showLogDialog,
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
    if (_serverError != null) {
      return Card(
        margin: const EdgeInsets.all(12),
        color: Colors.red[50],
        child: ListTile(
          leading: const Icon(Icons.error_outline, color: Colors.red),
          title: const Text('起動エラー', style: TextStyle(color: Colors.red)),
          subtitle: Text(_serverError!, style: const TextStyle(fontSize: 12)),
        ),
      );
    }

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
                  _serverRunning ? Icons.wifi : Icons.hourglass_empty,
                  color: _serverRunning ? Colors.green : Colors.orange,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _serverRunning
                        ? '接続の準備ができました'
                        : '起動中...',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
                FilledButton.icon(
                  icon: const Icon(Icons.qr_code, size: 18),
                  label: const Text('QR表示'),
                  onPressed: _serverRunning && _localIp != null ? _showQrDialog : null,
                ),
              ],
            ),
            if (_serverRunning && _localIp == null) ...[
              const SizedBox(height: 8),
              Text(
                'IPアドレスを取得できません。Wi-Fi または有線LANの接続を確認してください。',
                style: TextStyle(fontSize: 12, color: Colors.orange[800]),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: _refreshLocalIp,
                  icon: const Icon(Icons.refresh, size: 16),
                  label: const Text('再試行'),
                ),
              ),
            ],
            if (_firewallHint != null) ...[
              const SizedBox(height: 8),
              Text(
                _firewallHint!,
                style: TextStyle(fontSize: 12, color: Colors.orange[800]),
              ),
            ],
            if (_bleError != null) ...[
              const SizedBox(height: 8),
              Text(
                _bleError!,
                style: const TextStyle(fontSize: 12, color: Colors.red),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildDeviceSection() {
    final total = _devices.length + _bleDevices.length;
    return AnimatedSize(
      duration: const Duration(milliseconds: 200),
      child: total == 0
          ? const Padding(
              padding: EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: Row(
                children: [
                  Icon(Icons.smartphone, size: 16, color: Colors.grey),
                  SizedBox(width: 6),
                  Text('接続中のデバイスなし', style: TextStyle(color: Colors.grey, fontSize: 13)),
                ],
              ),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                  child: Row(
                    children: [
                      const Icon(Icons.smartphone, size: 16, color: Colors.green),
                      const SizedBox(width: 6),
                      Text(
                        '接続中 $total台',
                        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                      ),
                    ],
                  ),
                ),
                ..._devices.map((d) => ListTile(
                      dense: true,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                      leading: Icon(_deviceIcon(d.platform), size: 18, color: Colors.blue),
                      title: Text(
                        '${PlatformLabels.mobile(d.platform)} · ${d.address}',
                        style: const TextStyle(fontSize: 13),
                      ),
                      subtitle: Text(
                        'Wi-Fi · 接続: ${_formatTime(d.connectedAt)}',
                        style: const TextStyle(fontSize: 11),
                      ),
                    )),
                ..._bleDevices.map((d) => ListTile(
                      dense: true,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                      leading: Icon(_deviceIcon(d.platform), size: 18, color: Colors.indigo),
                      title: Text(
                        '${PlatformLabels.mobile(d.platform)} · Bluetooth',
                        style: const TextStyle(fontSize: 13),
                      ),
                      subtitle: Text(
                        '接続: ${_formatTime(d.connectedAt)}',
                        style: const TextStyle(fontSize: 11),
                      ),
                    )),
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
            Text('クリップボード履歴なし', style: TextStyle(color: Colors.grey)),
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
            '履歴 (${_history.length}件)',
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
    final isRemote = entry.source == _Source.remote;

    final sourceChip = Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: isRemote ? Colors.blue[50] : Colors.green[50],
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        isRemote ? (entry.remoteLabel ?? 'Mobile') : _localPlatformLabel,
        style: TextStyle(
          fontSize: 10,
          color: isRemote ? Colors.blue[700] : Colors.green[700],
        ),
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
          tooltip: 'コピー',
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
            : const Text('画像'),
        subtitle: Row(
          children: [
            sourceChip,
            const SizedBox(width: 6),
            Text(_formatTime(item.timestamp), style: const TextStyle(fontSize: 11)),
          ],
        ),
        trailing: IconButton(
          icon: const Icon(Icons.copy, size: 16),
          tooltip: 'コピー',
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

class _TokenRow extends StatefulWidget {
  final String token;
  const _TokenRow({required this.token});

  @override
  State<_TokenRow> createState() => _TokenRowState();
}

class _TokenRowState extends State<_TokenRow> {
  bool _copied = false;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: SelectableText(
            widget.token,
            style: const TextStyle(fontSize: 10, fontFamily: 'monospace', color: Colors.grey),
          ),
        ),
        IconButton(
          icon: Icon(_copied ? Icons.check : Icons.copy, size: 14),
          tooltip: 'トークンをコピー',
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: widget.token));
            setState(() => _copied = true);
            await Future.delayed(const Duration(seconds: 2));
            if (mounted) setState(() => _copied = false);
          },
        ),
      ],
    );
  }
}
