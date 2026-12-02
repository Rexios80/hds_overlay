import 'dart:async';
import 'dart:convert';

import 'package:web/web.dart' as web;
import 'package:web_socket_channel/web_socket_channel.dart';

import 'models.dart';
import 'store.dart';

abstract class LiveConnection {
  Future<void> start();
  Future<void> stop();
}

bool get _isLocalHost {
  final host = web.window.location.hostname;
  return host == 'localhost' || host == '127.0.0.1';
}

class CloudSocketConnection implements LiveConnection {
  CloudSocketConnection(this.store);

  static const _collisionCloseCode = 4009;
  static const _baseRetryDelay = Duration(seconds: 2);
  static const _maxRetryDelay = Duration(seconds: 30);
  static const _stableConnectionDuration = Duration(seconds: 10);

  final AppStore store;
  var _stopped = true;
  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  Timer? _retry;
  var _retryDelay = _baseRetryDelay;
  DateTime? _connectedAt;

  @override
  Future<void> start() async {
    _stopped = false;
    _retryDelay = _baseRetryDelay;
    if (_isLocalHost) {
      store.addLog(LogLevel.hdsCloud, 'Using local HDS Cloud server');
    }
    store.addLog(LogLevel.hdsCloud, 'Connecting to HDS Cloud...');
    await _connect();
  }

  Future<void> _connect() async {
    if (_stopped) return;
    final uri = Uri(
      scheme: _isLocalHost ? 'ws' : 'wss',
      host: _isLocalHost ? '127.0.0.1' : 'cloud.hds.dev',
      port: _isLocalHost ? 8787 : null,
      path: '/overlays/${store.overlayId}',
      queryParameters: {'token': store.cloudToken},
    );
    final channel = WebSocketChannel.connect(uri);
    _channel = channel;
    try {
      await channel.ready;
    } catch (_) {
      if (_stopped || _channel != channel) return;
      _channel = null;
      _scheduleRetry(wasConnected: false);
      return;
    }
    if (_stopped || _channel != channel) {
      unawaited(channel.sink.close());
      return;
    }
    if (channel.closeCode != null) {
      _handleClose(channel);
      return;
    }
    _connectedAt = DateTime.now();
    store.addLog(LogLevel.hdsCloud, 'Connected to HDS Cloud');
    _subscription = channel.stream.listen(
      _onMessage,
      onDone: () => _handleClose(channel),
      onError: (_) {},
    );
  }

  void _onMessage(dynamic raw) {
    if (raw is! String) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    final source = decoded['s']?.toString() ?? dataSourceUnknown;
    final type = decoded['t']?.toString() ?? '';
    final reading = decoded['v']?.toString() ?? '';
    store.ingest('$type:$reading', source);
  }

  void _handleClose(WebSocketChannel channel) {
    if (_stopped || _channel != channel) return;
    _channel = null;
    unawaited(_subscription?.cancel());
    _subscription = null;
    unawaited(channel.sink.close());
    if (channel.closeCode == _collisionCloseCode) {
      _connectedAt = null;
      store.addLog(LogLevel.error, 'HDS Cloud ID collision detected');
      store.addLog(LogLevel.error, 'Regenerating HDS Cloud ID...');
      store.regenerateOverlayId();
      _retryDelay = _baseRetryDelay;
      unawaited(_connect());
      return;
    }
    final connectedAt = _connectedAt;
    _connectedAt = null;
    if (connectedAt != null &&
        DateTime.now().difference(connectedAt) >= _stableConnectionDuration) {
      _retryDelay = _baseRetryDelay;
    }
    _scheduleRetry(wasConnected: connectedAt != null);
  }

  void _scheduleRetry({required bool wasConnected}) {
    if (_stopped) return;
    if (wasConnected) {
      store.addLog(LogLevel.hdsCloud, 'Disconnected from HDS Cloud');
    }
    _retry?.cancel();
    final delay = _retryDelay;
    final doubled = _retryDelay * 2;
    _retryDelay = doubled > _maxRetryDelay ? _maxRetryDelay : doubled;
    _retry = Timer(delay, () => unawaited(_connect()));
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    _connectedAt = null;
    _retry?.cancel();
    _retry = null;
    await _subscription?.cancel();
    _subscription = null;
    await _channel?.sink.close();
    _channel = null;
  }
}

class SocketConnection implements LiveConnection {
  SocketConnection(this.store);

  final AppStore store;
  var _stopped = true;
  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  Timer? _retry;

  @override
  Future<void> start() async {
    _stopped = false;
    await _connect();
  }

  Future<void> _connect() async {
    if (_stopped) return;
    final uri = socketUri(store.settings.serverIp, store.settings.port);
    try {
      final channel = WebSocketChannel.connect(uri);
      _channel = channel;
      await channel.ready;
      if (_stopped) {
        await channel.sink.close();
        return;
      }
      store.addLog(
        LogLevel.good,
        'Connected to server: ${store.settings.serverIp}',
      );
      _subscription = channel.stream.listen(
        (message) => store.ingest('$message', dataSourceWatch),
        onDone: _scheduleRetry,
        onError: (_) => _scheduleRetry(),
      );
    } catch (_) {
      store.addLog(
        LogLevel.error,
        'Unable to connect to server: ${store.settings.serverIp}',
      );
      _retry = Timer(const Duration(seconds: 10), () => unawaited(_connect()));
    }
  }

  void _scheduleRetry() {
    if (_stopped) return;
    store.addLog(
      LogLevel.warn,
      'Disconnected from server: ${store.settings.serverIp}',
    );
    unawaited(_subscription?.cancel());
    unawaited(_channel?.sink.close());
    _retry?.cancel();
    _retry = Timer(const Duration(seconds: 5), () => unawaited(_connect()));
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    _retry?.cancel();
    await _subscription?.cancel();
    await _channel?.sink.close();
  }
}

Uri socketUri(String ip, int port) {
  final parsed = ip.startsWith('ws') ? Uri.parse(ip) : Uri.parse('ws://$ip');
  if (parsed.hasPort) return parsed;
  return parsed.replace(port: port);
}
