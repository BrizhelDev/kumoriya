import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../models/nexus_ws_models.dart';
import '../utils/nexus_constants.dart';

final class NexusWsException implements Exception {
  const NexusWsException(this.message);

  final String message;

  @override
  String toString() => 'NexusWsException: $message';
}

final class NexusWsClient {
  NexusWsClient({
    required String socketVideoId,
    required String fingerprint,
    String? cookieHeader,
    required String m3u8Url,
    void Function(String message)? onDebugLog,
  }) : _socketVideoId = socketVideoId,
       _fingerprint = fingerprint,
       _cookieHeader = cookieHeader,
       _m3u8Url = m3u8Url,
       _debugLogSink = onDebugLog;

  final String _socketVideoId;
  final String _fingerprint;
  final String? _cookieHeader;
  final String _m3u8Url;
  final void Function(String message)? _debugLogSink;

  WebSocket? _socket;
  StreamSubscription<dynamic>? _subscription;

  NexusWsSession? _session;
  String? _wsRef;
  bool _closed = false;
  bool _needsReconnect = false;
  Completer<void>? _reconnectCompleter;

  /// ACK-based pending token requests.  Each request gets a unique incrementing
  /// id that is embedded in the Socket.IO packet so the server response can be
  /// correlated back to the original request.
  int _ackCounter = 0;
  final Map<int, Completer<Map<String, dynamic>>> _pendingAcks =
      <int, Completer<Map<String, dynamic>>>{};

  static const String _namespace = '/video';

  NexusWsSession get session {
    final session = _session;
    if (session == null) {
      throw const NexusWsException(
        'connect() must complete before session access.',
      );
    }
    return session;
  }

  Future<void> connect({required String wsRef}) async {
    _log('connect wsRef=$wsRef');
    _closed = false;
    _wsRef = wsRef;
    await _openAndAuthenticate();
  }

  Future<void> ensureActiveSession({bool forceReconnect = false}) async {
    if (_closed) {
      throw const NexusWsException('Anime Nexus WebSocket is already closed.');
    }
    if (!forceReconnect && !_needsReconnect && _session != null) {
      return;
    }
    _log('ensure-active-session forceReconnect=$forceReconnect');
    await _reconnect(force: forceReconnect);
  }

  Future<void> refreshSession({bool requestResetStream = false}) async {
    _log('refresh-session requestResetStream=$requestResetStream');
    if (requestResetStream) {
      _sendNamespacedEvent('reset-stream');
    }
    _needsReconnect = true;
    await ensureActiveSession(forceReconnect: true);
  }

  // ---------------------------------------------------------------------------
  // Connection lifecycle
  // ---------------------------------------------------------------------------

  Future<void> _openAndAuthenticate() async {
    final namespaceReady = Completer<void>();
    final authed = Completer<void>();

    _log('_openAndAuthenticate starting');
    _socket = await _openSocket();
    _log('socket opened, setting up listener');
    _subscription = _socket!.listen(
      (raw) => _onFrame(
        raw.toString(),
        namespaceReady: namespaceReady,
        authed: authed,
      ),
      onError: (Object error) {
        _log('socket error: $error');
        if (!namespaceReady.isCompleted) namespaceReady.completeError(error);
        if (!authed.isCompleted) authed.completeError(error);
        _failAllPending(error);
      },
      onDone: () {
        _log('socket done');
        final wasClosing = _closed;
        if (wasClosing) {
          if (!namespaceReady.isCompleted) namespaceReady.complete();
          if (!authed.isCompleted) authed.complete();
          return;
        }
        const closed = NexusWsException(
          'Anime Nexus WebSocket closed unexpectedly.',
        );
        if (!namespaceReady.isCompleted) namespaceReady.completeError(closed);
        if (!authed.isCompleted) authed.completeError(closed);
        _failAllPending(closed);
      },
    );

    // Phase 1: Wait for Engine.IO OPEN → then client sends 40/video, (namespace connect)
    // The namespace connect is sent inside _onFrame when we receive the Engine.IO open.
    _log('waiting for namespace connect ack');
    await namespaceReady.future.timeout(
      const Duration(seconds: 10),
      onTimeout: () => throw const NexusWsException(
        'Anime Nexus namespace connect timed out.',
      ),
    );
    _log('namespace connected');

    // Phase 2: Send auth event on /video namespace and wait for "connected" event
    final authPayload = <String, Object?>{
      'ref': _wsRef,
      'fingerprint': _fingerprint,
    };
    _log('sending auth event');
    _sendNamespacedEvent('auth', authPayload);

    await authed.future.timeout(
      const Duration(seconds: 10),
      onTimeout: () => throw const NexusWsException(
        'Anime Nexus auth handshake timed out.',
      ),
    );
    _log('authenticated');
    _needsReconnect = false;
  }

  // ---------------------------------------------------------------------------
  // Token requests (ACK-based)
  // ---------------------------------------------------------------------------

  Future<NexusStreamToken> getManifestToken({
    required String resourcePath,
  }) {
    return _getToken(<String, Object?>{
      'requestType': 'manifest',
      'resourcePath': resourcePath,
    });
  }

  Future<NexusStreamToken> getSegmentToken({
    required String resourcePath,
  }) {
    return _getToken(<String, Object?>{
      'requestType': 'segment',
      'resourcePath': resourcePath,
    });
  }

  Future<NexusStreamToken> _getToken(Map<String, Object?> params) async {
    await ensureActiveSession();
    _log('getToken requestType=${params['requestType']} resourcePath=${params['resourcePath']}');

    final socket = _socket;
    if (socket == null) {
      throw const NexusWsException(
        'Anime Nexus WebSocket is not connected to request tokens.',
      );
    }

    final ackId = ++_ackCounter;
    final completer = Completer<Map<String, dynamic>>();
    _pendingAcks[ackId] = completer;

    // Send: 42/video,{ackId}["getToken", {requestType, resourcePath}]
    final payload = jsonEncode(<Object>['getToken', params]);
    _send('42$_namespace,$ackId$payload');

    final Map<String, dynamic> responseData;
    try {
      responseData = await completer.future.timeout(
        const Duration(seconds: 30),
        onTimeout: () {
          _pendingAcks.remove(ackId);
          _needsReconnect = true;
          throw const NexusWsException(
            'Anime Nexus getToken timed out (stale channel).',
          );
        },
      );
    } catch (e) {
      _pendingAcks.remove(ackId);
      rethrow;
    }

    if (responseData['error'] != null) {
      _needsReconnect = true;
      final code = responseData['code']?.toString() ?? '';
      final error = responseData['error']?.toString().trim() ?? 'Token request failed.';
      throw NexusWsException(code.isNotEmpty ? '$error ($code)' : error);
    }

    final token = NexusStreamToken.fromMap(responseData);
    if (token.token.trim().isEmpty) {
      throw const NexusWsException(
        'Anime Nexus token response did not include a token.',
      );
    }
    _log(
      'getToken success requestType=${params['requestType']} '
      'token=${token.token.substring(0, min(12, token.token.length))}...',
    );
    return token;
  }

  // ---------------------------------------------------------------------------
  // Progress
  // ---------------------------------------------------------------------------

  Future<void> sendProgress({
    required double currentTime,
    required double duration,
    required double buffered,
  }) async {
    await ensureActiveSession();
    _log('send-progress currentTime=$currentTime duration=$duration buffered=$buffered');
    _sendNamespacedEvent('progress', <String, double>{
      'currentTime': currentTime,
      'duration': duration,
      'buffered': buffered,
    });
  }

  // ---------------------------------------------------------------------------
  // Close
  // ---------------------------------------------------------------------------

  Future<void> close() async {
    _closed = true;
    _needsReconnect = false;
    _failAllPending(
      const NexusWsException('Anime Nexus WebSocket was closed.'),
    );
    await _closeSocket();
  }

  Future<void> _closeSocket() async {
    final subscription = _subscription;
    _subscription = null;
    if (subscription != null) {
      await subscription.cancel();
    }

    final socket = _socket;
    _socket = null;
    if (socket != null) {
      await socket.close();
    }
  }

  // ---------------------------------------------------------------------------
  // Reconnection
  // ---------------------------------------------------------------------------

  Future<void> _reconnect({required bool force}) async {
    final pending = _reconnectCompleter;
    if (pending != null) {
      return pending.future;
    }

    final completer = Completer<void>();
    _reconnectCompleter = completer;

    () async {
      try {
        if (force || _socket != null) {
          await _closeSocket();
        }
        _session = null;
        await _openAndAuthenticate();
        completer.complete();
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      } finally {
        if (identical(_reconnectCompleter, completer)) {
          _reconnectCompleter = null;
        }
      }
    }();

    return completer.future;
  }

  // ---------------------------------------------------------------------------
  // Frame handling (Engine.IO + Socket.IO /video namespace)
  // ---------------------------------------------------------------------------

  void _onFrame(
    String message, {
    required Completer<void> namespaceReady,
    required Completer<void> authed,
  }) {
    // Engine.IO OPEN: 0{...}
    // On receiving this, we send the Socket.IO namespace connect for /video.
    if (message.startsWith('0{') || message == '0') {
      _log('engine.io open, sending namespace connect');
      _send('40$_namespace,');
      return;
    }

    // Engine.IO PING → respond with PONG
    if (message == '2') {
      _send('3');
      return;
    }

    // Engine.IO PONG → ignore
    if (message == '3') return;

    // Socket.IO namespace CONNECT ACK for /video: 40/video,{...}
    if (message.startsWith('40$_namespace,')) {
      if (!namespaceReady.isCompleted) {
        _log('namespace connect ack received');
        namespaceReady.complete();
      }
      return;
    }

    // Socket.IO DISCONNECT for /video: 41/video,
    if (message.startsWith('41$_namespace,') || message == '41$_namespace') {
      _log('namespace disconnect');
      _needsReconnect = true;
      return;
    }

    // Socket.IO EVENT on /video: 42/video,[...]
    if (message.startsWith('42$_namespace,')) {
      _handleEvent(message.substring('42$_namespace,'.length), authed);
      return;
    }

    // Socket.IO ACK on /video: 43/video,{ackId}[...]
    if (message.startsWith('43$_namespace,')) {
      _handleAck(message.substring('43$_namespace,'.length));
      return;
    }

    // Socket.IO CONNECT_ERROR on /video: 44/video,{...}
    if (message.startsWith('44$_namespace,')) {
      var errorMsg = 'Socket.IO connection error';
      final payload = message.substring('44$_namespace,'.length);
      if (payload.isNotEmpty) {
        try {
          errorMsg = (jsonDecode(payload) as Map<String, dynamic>)['message']
                  ?.toString() ??
              errorMsg;
        } catch (_) {}
      }
      _log('connect-error $errorMsg');
      _needsReconnect = true;
      if (!namespaceReady.isCompleted) {
        namespaceReady.completeError(NexusWsException(errorMsg));
      }
      if (!authed.isCompleted) {
        authed.completeError(NexusWsException(errorMsg));
      }
      return;
    }
  }

  void _handleEvent(String payload, Completer<void> authed) {
    try {
      final list = jsonDecode(payload) as List<dynamic>;
      if (list.isEmpty) return;
      final event = list[0] as String;
      final data = list.length > 1 ? list[1] : null;

      if (event == 'connected') {
        final map = data is Map<String, dynamic>
            ? data
            : <String, dynamic>{};
        _session = NexusWsSession(
          sessionId: map['sessionId']?.toString() ?? '',
          authenticated: map['authenticated'] == true,
          sessionExpiry: (map['sessionExpiry'] as num?)?.toInt() ?? 0,
        );
        _log('connected sessionId=${_session!.sessionId}');
        if (!authed.isCompleted) {
          authed.complete();
        }
        return;
      }

      if (event == 'reset-challenge') {
        _log('reset-challenge');
        _needsReconnect = true;
        return;
      }

      if (event == 'authentication-error') {
        // If already authenticated (e.g. late duplicate), ignore.
        if (_session?.authenticated == true) return;
        final message =
            (data as Map<String, dynamic>?)?['message']?.toString().trim() ??
            'Authentication failed.';
        _log('authentication-error message=$message');
        _needsReconnect = true;
        final error = NexusWsException(
          'Anime Nexus WebSocket auth failed: $message',
        );
        if (!authed.isCompleted) {
          authed.completeError(error);
        }
        _failAllPending(error);
        return;
      }

      _log('unhandled-event name=$event');
    } catch (_) {
      return;
    }
  }

  /// Handle Socket.IO ACK responses: 43/video,{ackId}[{data}]
  void _handleAck(String payload) {
    // Find the first '[' to split ackId from the JSON array.
    final bracketIndex = payload.indexOf('[');
    if (bracketIndex <= 0) return;

    final ackId = int.tryParse(payload.substring(0, bracketIndex));
    if (ackId == null) return;

    final completer = _pendingAcks.remove(ackId);
    if (completer == null) return;

    try {
      final list = jsonDecode(payload.substring(bracketIndex)) as List<dynamic>;
      if (list.isNotEmpty && list[0] is Map) {
        completer.complete(Map<String, dynamic>.from(list[0] as Map));
      } else {
        completer.complete(const <String, dynamic>{});
      }
    } catch (error) {
      completer.completeError(error);
    }
  }

  // ---------------------------------------------------------------------------
  // Send helpers
  // ---------------------------------------------------------------------------

  void _send(String frame) {
    _socket?.add(frame);
  }

  /// Send a Socket.IO event on the /video namespace.
  void _sendNamespacedEvent(String eventName, [Object? data]) {
    final payload = data != null
        ? jsonEncode(<Object>[eventName, data])
        : jsonEncode(<Object>[eventName]);
    _send('42$_namespace,$payload');
  }

  void _failAllPending(Object error) {
    for (final completer in _pendingAcks.values) {
      if (!completer.isCompleted) {
        completer.completeError(error);
      }
    }
    _pendingAcks.clear();
  }

  // ---------------------------------------------------------------------------
  // Socket setup
  // ---------------------------------------------------------------------------

  Uri _buildUri() {
    return Uri(
      scheme: 'wss',
      host: 'prd-socket.anime.nexus',
      path: '/api/socket/',
      queryParameters: <String, String>{
        'videoId': _socketVideoId,
        'fingerprint': _fingerprint,
        'm3u8Url': _m3u8Url,
        'EIO': '4',
        'transport': 'websocket',
      },
    );
  }

  Future<WebSocket> _openSocket() async {
    final wsUri = _buildUri();
    final headers = <String, dynamic>{
      'Origin': NexusConstants.mainBase,
      HttpHeaders.userAgentHeader: NexusConstants.userAgent,
    };

    final cookieHeader = _cookieHeader?.trim() ?? '';
    if (cookieHeader.isNotEmpty) {
      headers[HttpHeaders.cookieHeader] = cookieHeader;
    }

    final socket = await WebSocket.connect(wsUri.toString(), headers: headers);
    _log('socket-upgraded uri=$wsUri');
    return socket;
  }

  void _log(String message) {
    _debugLogSink?.call('[anime-nexus.ws] $message');
  }
}
