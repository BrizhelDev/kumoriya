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
       _sessionId = _generateSessionId(),
       _debugLogSink = onDebugLog;

  final String _socketVideoId;
  final String _fingerprint;
  final String? _cookieHeader;
  final String _m3u8Url;

  /// Client-generated UUID v4 used in auth and token requests.
  final String _sessionId;

  final void Function(String message)? _debugLogSink;

  WebSocket? _socket;
  StreamSubscription<dynamic>? _subscription;

  NexusWsSession? _session;
  bool _closed = false;
  bool _needsReconnect = false;
  Completer<void>? _reconnectCompleter;

  /// FIFO queue for pending token requests. The server pushes `token` events
  /// in response to `get-token` emissions; we resolve them in order.
  final List<Completer<NexusStreamToken>> _pendingTokens =
      <Completer<NexusStreamToken>>[];

  NexusWsSession get session {
    final session = _session;
    if (session == null) {
      throw const NexusWsException(
        'connect() must complete before session access.',
      );
    }
    return session;
  }

  Future<void> connect() async {
    _log('connect sessionId=$_sessionId');
    _closed = false;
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
      _sendEvent('reset-stream');
    }
    _needsReconnect = true;
    await ensureActiveSession(forceReconnect: true);
  }

  // ---------------------------------------------------------------------------
  // Connection lifecycle
  // ---------------------------------------------------------------------------

  Future<void> _openAndAuthenticate() async {
    final authed = Completer<void>();

    _log('_openAndAuthenticate starting');
    _socket = await _openSocket();
    _log('socket opened, setting up listener');
    _subscription = _socket!.listen(
      (raw) => _onFrame(raw.toString(), authed: authed),
      onError: (Object error) {
        _log('socket error: $error');
        if (!authed.isCompleted) authed.completeError(error);
        _failAllPending(error);
      },
      onDone: () {
        _log('socket done');
        if (_closed) {
          if (!authed.isCompleted) authed.complete();
          return;
        }
        const closed = NexusWsException(
          'Anime Nexus WebSocket closed unexpectedly.',
        );
        if (!authed.isCompleted) authed.completeError(closed);
        _failAllPending(closed);
      },
    );

    // The Socket.IO global CONNECT with auth is sent when we receive the
    // Engine.IO OPEN frame (inside _onFrame). We wait for the global CONNECT
    // ACK here, which the server sends once auth is accepted.
    _log('waiting for auth ack');
    await authed.future.timeout(
      const Duration(seconds: 10),
      onTimeout: () => throw const NexusWsException(
        'Anime Nexus auth timed out.',
      ),
    );
    _log('authenticated');
    _needsReconnect = false;
  }

  // ---------------------------------------------------------------------------
  // Token requests (event-based, FIFO)
  // ---------------------------------------------------------------------------

  Future<NexusStreamToken> getManifestToken({
    required String resourcePath,
  }) {
    return _getToken('manifest', resourcePath);
  }

  Future<NexusStreamToken> getSegmentToken({
    required String resourcePath,
  }) {
    return _getToken('segment', resourcePath);
  }

  Future<NexusStreamToken> _getToken(
    String requestType,
    String resourcePath,
  ) async {
    await ensureActiveSession();
    _log('getToken event=get-token requestType=$requestType resourcePath=$resourcePath');

    final socket = _socket;
    if (socket == null) {
      throw const NexusWsException(
        'Anime Nexus WebSocket is not connected to request tokens.',
      );
    }

    final completer = Completer<NexusStreamToken>();
    _pendingTokens.add(completer);

    // Send: 42["get-token", {requestType, resourcePath, sessionId}]
    _sendEvent('get-token', <String, Object?>{
      'requestType': requestType,
      'resourcePath': resourcePath,
      'sessionId': _sessionId,
    });

    final NexusStreamToken result;
    try {
      result = await completer.future.timeout(
        const Duration(seconds: 30),
        onTimeout: () {
          _pendingTokens.remove(completer);
          _needsReconnect = true;
          throw const NexusWsException(
            'Anime Nexus getToken timed out (stale channel).',
          );
        },
      );
    } catch (e) {
      _pendingTokens.remove(completer);
      rethrow;
    }

    _log(
      'getToken success requestType=$requestType '
      'token=${result.token.substring(0, min(12, result.token.length))}...',
    );
    return result;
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
    _log(
      'send-progress currentTime=$currentTime '
      'duration=$duration buffered=$buffered',
    );
    _sendEvent('progress', <String, double>{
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
  // Frame handling (Engine.IO + Socket.IO global namespace)
  // ---------------------------------------------------------------------------

  void _onFrame(String message, {required Completer<void> authed}) {
    // Engine.IO OPEN: 0{...}
    // Respond with Socket.IO global namespace CONNECT carrying auth payload.
    if (message.startsWith('0{') || message == '0') {
      _log('engine.io open, sending global CONNECT with auth');
      final auth = <String, Object?>{
        'videoId': _socketVideoId,
        'fingerprint': _fingerprint,
        'm3u8Url': _m3u8Url,
        'sessionId': _sessionId,
      };
      _send('40${jsonEncode(auth)}');
      return;
    }

    // Engine.IO PING → respond with PONG
    if (message == '2') {
      _send('3');
      return;
    }

    // Engine.IO PONG → ignore
    if (message == '3') return;

    // Socket.IO global CONNECT ACK: starts with '40' but not '40/' (namespace).
    // Server sends this once auth is accepted → AUTHENTICATED.
    if (message.startsWith('40') && !message.startsWith('40/')) {
      if (!authed.isCompleted) {
        String sid = '';
        final payload = message.length > 2 ? message.substring(2) : '';
        if (payload.isNotEmpty) {
          try {
            sid =
                (jsonDecode(payload) as Map<String, dynamic>)['sid']
                    ?.toString() ??
                '';
          } catch (_) {}
        }
        _session = NexusWsSession(sessionId: sid, authenticated: true);
        _log('auth ack, sessionId=$sid');
        authed.complete();
      }
      return;
    }

    // Socket.IO global DISCONNECT: 41
    if (message.startsWith('41') && !message.startsWith('41/')) {
      _log('disconnect');
      _needsReconnect = true;
      return;
    }

    // Socket.IO global EVENT: 42[...]
    if (message.startsWith('42') && !message.startsWith('42/')) {
      _handleEvent(message.substring(2), authed);
      return;
    }

    // Socket.IO /video namespace CONNECT ACK: 40/video,{...}
    // Server may auto-join us to /video after global auth.
    if (message.startsWith('40/video,')) {
      final payload = message.substring('40/video,'.length);
      _log('video-ns connect ack payload=$payload');
      return;
    }

    // Socket.IO /video namespace DISCONNECT: 41/video,
    if (message.startsWith('41/video,') || message == '41/video') {
      _log('video-ns disconnect');
      _needsReconnect = true;
      return;
    }

    // Socket.IO /video namespace EVENT: 42/video,[...]
    // Token responses arrive here after the server auto-joins us to /video.
    if (message.startsWith('42/video,')) {
      _handleEvent(message.substring('42/video,'.length), authed);
      return;
    }

    // Socket.IO global CONNECT_ERROR: 44{...}
    if (message.startsWith('44') && !message.startsWith('44/')) {
      var errorMsg = 'Socket.IO connection error';
      final payload = message.length > 2 ? message.substring(2) : '';
      if (payload.isNotEmpty) {
        try {
          errorMsg =
              (jsonDecode(payload) as Map<String, dynamic>)['message']
                  ?.toString() ??
              errorMsg;
        } catch (_) {}
      }
      _log('connect-error $errorMsg');
      _needsReconnect = true;
      if (!authed.isCompleted) {
        authed.completeError(NexusWsException(errorMsg));
      }
      return;
    }

    // Unhandled frame — log it so we can diagnose protocol surprises.
    _log('unhandled-frame: ${message.length > 120 ? message.substring(0, 120) : message}');
  }

  void _handleEvent(String payload, Completer<void> authed) {
    try {
      final list = jsonDecode(payload) as List<dynamic>;
      if (list.isEmpty) return;
      final event = list[0] as String;
      final data = list.length > 1 ? list[1] : null;

      if (event == 'token') {
        // Server pushed a token response. Resolve the oldest pending request.
        if (_pendingTokens.isEmpty) {
          _log('received token event but no pending requests');
          return;
        }
        final completer = _pendingTokens.removeAt(0);
        if (!completer.isCompleted) {
          final map =
              data is Map<String, dynamic> ? data : <String, dynamic>{};
          try {
            final token = NexusStreamToken.fromMap(map);
            if (token.token.trim().isEmpty) {
              completer.completeError(
                const NexusWsException(
                  'Anime Nexus token response did not include a token.',
                ),
              );
            } else {
              completer.complete(token);
            }
          } catch (e) {
            completer.completeError(
              NexusWsException('Anime Nexus token parse error: $e'),
            );
          }
        }
        return;
      }

      if (event == 'reset-challenge') {
        _log('reset-challenge');
        _needsReconnect = true;
        return;
      }

      // The server may send authentication-error if the global CONNECT auth
      // is rejected (e.g. invalid sessionId or stale fingerprint).
      if (event == 'authentication-error') {
        if (_session?.authenticated == true) return;
        final msg =
            (data as Map<String, dynamic>?)?['message']?.toString().trim() ??
            'Authentication failed.';
        _log('authentication-error message=$msg');
        _needsReconnect = true;
        final error = NexusWsException(
          'Anime Nexus WebSocket auth failed: $msg',
        );
        if (!authed.isCompleted) authed.completeError(error);
        _failAllPending(error);
        return;
      }

      _log('unhandled-event name=$event');
    } catch (_) {
      return;
    }
  }

  // ---------------------------------------------------------------------------
  // Send helpers
  // ---------------------------------------------------------------------------

  void _send(String frame) {
    _socket?.add(frame);
  }

  /// Send a Socket.IO event on the global namespace.
  void _sendEvent(String eventName, [Object? data]) {
    final payload = data != null
        ? jsonEncode(<Object>[eventName, data])
        : jsonEncode(<Object>[eventName]);
    _send('42$payload');
  }

  void _failAllPending(Object error) {
    for (final completer in List<Completer<NexusStreamToken>>.from(
      _pendingTokens,
    )) {
      if (!completer.isCompleted) {
        completer.completeError(error);
      }
    }
    _pendingTokens.clear();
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

  // ---------------------------------------------------------------------------
  // UUID v4 generation
  // ---------------------------------------------------------------------------

  static String _generateSessionId() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40; // version 4
    bytes[8] = (bytes[8] & 0x3f) | 0x80; // variant 1
    final hex =
        bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}'
        '-${hex.substring(12, 16)}-${hex.substring(16, 20)}'
        '-${hex.substring(20)}';
  }
}
