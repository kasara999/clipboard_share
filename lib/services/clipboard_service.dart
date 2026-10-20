import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:pasteboard/pasteboard.dart';

import 'windows_clipboard_events.dart';

enum ClipboardItemType { text, image }

class ClipboardItem {
  final ClipboardItemType type;
  final String? text;
  final Uint8List? imageBytes;
  final DateTime timestamp;

  ClipboardItem.text(this.text)
      : type = ClipboardItemType.text,
        imageBytes = null,
        timestamp = DateTime.now();

  ClipboardItem.image(this.imageBytes)
      : type = ClipboardItemType.image,
        text = null,
        timestamp = DateTime.now();
}

/// クリップボードの変化を監視して Stream に流す。
/// Windows: WM_CLIPBOARDUPDATE（イベント駆動）
/// その他: 500ms ポーリング（macOS 等）
class ClipboardService {
  static const Duration _pollInterval = Duration(milliseconds: 500);

  Timer? _timer;
  StreamSubscription<void>? _clipboardSub;
  String? _lastText;
  String? _lastImageHash;
  /// リモート書き込みが見えるまでのポーリング回数。古い内容で消費しない。
  int _echoHoldPolls = 0;
  bool _echoExpectImage = false;
  bool _readBusy = false;
  bool _readAgain = false;

  /// ポーリングとリモート書き込みで同じ画像指紋を使う。
  /// 画像全体の base64 先頭ではなく、先頭 64 バイトの base64。
  static String imageFingerprint(Uint8List bytes) {
    final n = bytes.length < 64 ? bytes.length : 64;
    return base64Encode(bytes.sublist(0, n));
  }

  final _itemController = StreamController<ClipboardItem>.broadcast();
  Stream<ClipboardItem> get itemStream => _itemController.stream;

  void startPolling() {
    if (_timer != null || _clipboardSub != null) return;

    if (Platform.isWindows) {
      _clipboardSub = WindowsClipboardEvents.changes.listen(
        (_) => unawaited(_readClipboard()),
      );
      return;
    }

    _timer = Timer.periodic(_pollInterval, (_) => unawaited(_readClipboard()));
  }

  void stopPolling() {
    _timer?.cancel();
    _timer = null;
    unawaited(_clipboardSub?.cancel());
    _clipboardSub = null;
  }

  Future<void> _readClipboard() async {
    _readAgain = true;
    if (_readBusy) return;
    _readBusy = true;
    try {
      while (_readAgain) {
        _readAgain = false;
        await _readClipboardOnce();
      }
    } finally {
      _readBusy = false;
      if (_readAgain) {
        unawaited(_readClipboard());
      }
    }
  }

  Future<void> _readClipboardOnce() async {
    if (_echoHoldPolls > 0) {
      _echoHoldPolls--;
      if (await _clipboardMatchesRemote()) {
        _echoHoldPolls = 0;
      }
      return;
    }

    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text != null && text.isNotEmpty) {
      if (text == _lastText) return;
      _lastText = text;
      _itemController.add(ClipboardItem.text(text));
      return;
    }

    try {
      final imageBytes = await Pasteboard.image;
      if (imageBytes != null) {
        final hash = imageFingerprint(imageBytes);
        if (hash == _lastImageHash) return;
        _lastImageHash = hash;
        _itemController.add(ClipboardItem.image(imageBytes));
      }
    } catch (_) {}
  }

  /// 期待するリモート内容がクリップボードに載るまでローカル変化として流さない。
  void _armEchoHold({required bool image}) {
    _echoHoldPolls = 4;
    _echoExpectImage = image;
  }

  Future<bool> _clipboardMatchesRemote() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (_echoExpectImage) {
      // 画像へ置き換わる前のテキストでは保留を終わらせない。
      if (text != null && text.isNotEmpty) return false;
      try {
        final imageBytes = await Pasteboard.image;
        if (imageBytes == null) return false;
        return imageFingerprint(imageBytes) == _lastImageHash;
      } catch (_) {
        return false;
      }
    }
    return text != null && text.isNotEmpty && text == _lastText;
  }

  /// リモート受信直後に OS クリップボード連携（Universal Clipboard 等）で
  /// 同じ内容がローカルとして検知されるのを防ぐ。
  void noteRemoteContent(ClipboardItem item) {
    if (item.type == ClipboardItemType.text) {
      _lastText = item.text;
      _armEchoHold(image: false);
    } else if (item.imageBytes != null) {
      _lastImageHash = imageFingerprint(item.imageBytes!);
      _armEchoHold(image: true);
    }
  }

  Future<void> setFromRemote(Map<String, dynamic> message) async {
    final type = message['content_type'] as String?;
    if (type == 'text') {
      final text = message['content'] as String?;
      if (text != null) {
        _lastText = text;
        _armEchoHold(image: false);
        await Clipboard.setData(ClipboardData(text: text));
      }
    } else if (type == 'image') {
      final encoded = message['content'] as String?;
      if (encoded != null) {
        final bytes = base64Decode(encoded);
        _lastImageHash = imageFingerprint(bytes);
        _armEchoHold(image: true);
        await Pasteboard.writeImage(bytes);
      }
    }
  }

  void dispose() {
    stopPolling();
    _itemController.close();
  }
}
