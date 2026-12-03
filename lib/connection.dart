import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:web/web.dart' as web;
import 'package:web_socket_channel/web_socket_channel.dart';

import 'firebase_client.dart';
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

void _ingestPayload(AppStore store, Object? payload) {
  if (payload is! Map) return;
  final source = payload['s']?.toString() ?? dataSourceUnknown;
  final type = payload['t']?.toString() ?? '';
  final reading = payload['v']?.toString() ?? '';
  store.ingest('$type:$reading', source);
}

class DualCloudConnection implements LiveConnection {
  DualCloudConnection(this.store, this.client);

  final AppStore store;
  final FirebaseClient client;
  var _stopped = true;
  var _generation = 0;
  CloudSocketConnection? _cloud;
  RtdConnection? _rtd;

  @override
  Future<void> start() async {
    _stopped = false;
    await _startBoth();
  }

  Future<void> _startBoth() async {
    if (_stopped) return;
    final generation = ++_generation;
    await _stopChildren();
    if (_stopped || generation != _generation) return;

    final overlayId = store.overlayId;
    final cloud = CloudSocketConnection(
      store,
      overlayId: overlayId,
      onCollision: () => _handleCollision(overlayId, generation),
    );
    final rtd = RtdConnection(
      store,
      client,
      overlayId: overlayId,
      onCollision: () => _handleCollision(overlayId, generation),
    );
    _cloud = cloud;
    _rtd = rtd;

    await Future.wait([
      cloud.start().catchError((Object error) {
        if (_stopped || generation != _generation) return;
        store.addLog(LogLevel.error, 'HDS Cloud connection failed: $error');
      }),
      rtd.start().catchError((Object error) {
        if (_stopped || generation != _generation) return;
        store.addLog(LogLevel.warn, 'Unable to connect to legacy HDS Cloud');
      }),
    ]);
  }

  void _handleCollision(String collidedId, int generation) {
    if (_stopped || generation != _generation) return;
    if (store.overlayId != collidedId) return;
    store.addLog(LogLevel.error, 'HDS Cloud ID collision detected');
    store.addLog(LogLevel.error, 'Regenerating HDS Cloud ID...');
    store.regenerateOverlayId();
    unawaited(_startBoth());
  }

  Future<void> _stopChildren() async {
    final cloud = _cloud;
    final rtd = _rtd;
    _cloud = null;
    _rtd = null;
    await Future.wait([
      if (cloud != null) cloud.stop(),
      if (rtd != null) rtd.stop(),
    ]);
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    _generation++;
    await _stopChildren();
  }
}

class CloudSocketConnection implements LiveConnection {
  CloudSocketConnection(
    this.store, {
    required this.overlayId,
    required this.onCollision,
  });

  static const _collisionCloseCode = 4009;
  static const _baseRetryDelay = Duration(seconds: 2);
  static const _maxRetryDelay = Duration(seconds: 30);
  static const _stableConnectionDuration = Duration(seconds: 10);

  final AppStore store;
  final String overlayId;
  final void Function() onCollision;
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
      path: '/overlays/$overlayId',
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
    _ingestPayload(store, decoded);
  }

  void _handleClose(WebSocketChannel channel) {
    if (_stopped || _channel != channel) return;
    _channel = null;
    unawaited(_subscription?.cancel());
    _subscription = null;
    unawaited(channel.sink.close());
    if (channel.closeCode == _collisionCloseCode) {
      _connectedAt = null;
      _stopped = true;
      _retry?.cancel();
      _retry = null;
      onCollision();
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

class RtdConnection implements LiveConnection {
  RtdConnection(
    this.store,
    this.client, {
    required this.overlayId,
    required this.onCollision,
  });

  final AppStore store;
  final FirebaseClient client;
  final String overlayId;
  final void Function() onCollision;
  JSFunction? _messageCallback;
  JSFunction? _connectedCallback;
  DatabaseReference? _messageRef;
  DatabaseReference? _connectedRef;
  var _stopped = true;

  @override
  Future<void> start() async {
    _stopped = false;
    if (client.usingLocalEmulators) {
      store.addLog(LogLevel.hdsCloud, 'Using local Firebase emulators');
    }
    store.addLog(LogLevel.hdsCloud, 'Connecting to legacy HDS Cloud...');
    await client.ensureSignedIn();
    if (_stopped) return;
    final claimed = await _claim();
    if (_stopped || !claimed) return;
    _listen();
  }

  Future<bool> _claim() async {
    final uidRef = client.database.ref('overlays/$overlayId/uid');
    final raw = await uidRef.once('value').toDart;
    if (_stopped) return false;
    final snapshot = DataSnapshot(raw! as JSObject);
    final existing = snapshot.val()?.dartify()?.toString();
    if (snapshot.exists() && existing != client.uid) {
      _stopped = true;
      onCollision();
      return false;
    }
    if (!snapshot.exists()) {
      store.addLog(LogLevel.hdsCloud, 'Registering with legacy HDS Cloud...');
      try {
        await uidRef.set(client.uid?.toJS).toDart;
        if (_stopped) return false;
        store.addLog(LogLevel.hdsCloud, 'Registered with legacy HDS Cloud');
      } catch (_) {
        if (!_stopped) {
          store.addLog(
            LogLevel.error,
            'Unable to register with legacy HDS Cloud',
          );
        }
        return false;
      }
    }
    await client.database
        .ref('overlays/$overlayId/lastConnected')
        .set(DateTime.now().toIso8601String().toJS)
        .toDart;
    return !_stopped;
  }

  void _listen() {
    _messageRef = client.database.ref('overlays/$overlayId/message');
    var first = true;
    _messageCallback = ((JSAny? raw) {
      if (_stopped) return;
      if (first) {
        first = false;
        return;
      }
      if (raw == null || raw.isUndefinedOrNull) return;
      _ingestPayload(store, DataSnapshot(raw as JSObject).val()?.dartify());
    }).toJS;
    _messageRef!.on('value', _messageCallback!);

    _connectedRef = client.database.ref('.info/connected');
    var wasConnected = false;
    _connectedCallback = ((JSAny? raw) {
      if (_stopped) return;
      if (raw == null || raw.isUndefinedOrNull) return;
      final connected = DataSnapshot(raw as JSObject).val()?.dartify() == true;
      if (connected) {
        wasConnected = true;
        store.addLog(LogLevel.hdsCloud, 'Connected to legacy HDS Cloud');
      } else if (wasConnected) {
        wasConnected = false;
        store.addLog(LogLevel.hdsCloud, 'Disconnected from legacy HDS Cloud');
      }
    }).toJS;
    _connectedRef!.on('value', _connectedCallback!);
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    if (_messageCallback != null) _messageRef?.off('value', _messageCallback);
    if (_connectedCallback != null) {
      _connectedRef?.off('value', _connectedCallback);
    }
    _messageCallback = null;
    _connectedCallback = null;
    _messageRef = null;
    _connectedRef = null;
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
