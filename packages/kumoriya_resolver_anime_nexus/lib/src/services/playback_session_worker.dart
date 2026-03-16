import 'dart:async';
import 'dart:isolate';

import '../models/nexus_ws_models.dart';
import 'ws_client.dart';

final class NexusPlaybackSessionWorkerException implements Exception {
  const NexusPlaybackSessionWorkerException(this.message);

  final String message;

  @override
  String toString() => 'NexusPlaybackSessionWorkerException: $message';
}

final class NexusPlaybackSessionWorker {
  NexusPlaybackSessionWorker._({
    required Isolate isolate,
    required SendPort commandPort,
    required ReceivePort eventPort,
    void Function(String message)? onDebugLog,
  }) : _isolate = isolate,
       _commandPort = commandPort,
       _eventPort = eventPort,
       _debugLogSink = onDebugLog {
    _subscription = _eventPort.listen(_handleMessage);
  }

  final Isolate _isolate;
  final SendPort _commandPort;
  final ReceivePort _eventPort;
  final void Function(String message)? _debugLogSink;
  final Map<int, Completer<Map<String, dynamic>>> _pending =
      <int, Completer<Map<String, dynamic>>>{};

  late final StreamSubscription<dynamic> _subscription;
  int _requestId = 0;
  bool _closed = false;

  static Future<NexusPlaybackSessionWorker> spawn({
    required String socketVideoId,
    required String fingerprint,
    required String? cookieHeader,
    required String m3u8Url,
    required String wsRef,
    void Function(String message)? onDebugLog,
  }) async {
    final readyPort = ReceivePort();
    final eventPort = ReceivePort();

    final isolate = await Isolate.spawn(_workerMain, <String, Object?>{
      'readyPort': readyPort.sendPort,
      'eventPort': eventPort.sendPort,
      'socketVideoId': socketVideoId,
      'fingerprint': fingerprint,
      'cookieHeader': cookieHeader,
      'm3u8Url': m3u8Url,
      'wsRef': wsRef,
    });

    final readyMessage = await readyPort.first.timeout(
      const Duration(seconds: 15),
      onTimeout: () => throw const NexusPlaybackSessionWorkerException(
        'Anime Nexus worker startup timed out.',
      ),
    );
    readyPort.close();

    final ready = Map<String, dynamic>.from(readyMessage as Map);
    if (ready['ok'] != true) {
      isolate.kill(priority: Isolate.immediate);
      throw NexusPlaybackSessionWorkerException(
        ready['error']?.toString().trim() ??
            'Anime Nexus worker failed to start.',
      );
    }

    final commandPort = ready['commandPort'];
    if (commandPort is! SendPort) {
      isolate.kill(priority: Isolate.immediate);
      eventPort.close();
      throw const NexusPlaybackSessionWorkerException(
        'Anime Nexus worker did not provide a command port.',
      );
    }

    return NexusPlaybackSessionWorker._(
      isolate: isolate,
      commandPort: commandPort,
      eventPort: eventPort,
      onDebugLog: onDebugLog,
    );
  }

  Future<void> ensureReady({bool forceReconnect = false}) async {
    await _request('ensureReady', <String, Object?>{
      'forceReconnect': forceReconnect,
    });
  }

  Future<void> refreshSession({bool requestResetStream = false}) async {
    await _request('refreshSession', <String, Object?>{
      'requestResetStream': requestResetStream,
    });
  }

  Future<String> getSessionId() async {
    final payload = await _request('getSessionId');
    final sessionId = payload['sessionId']?.toString().trim() ?? '';
    if (sessionId.isEmpty) {
      throw const NexusPlaybackSessionWorkerException(
        'Anime Nexus worker returned an empty session id.',
      );
    }
    return sessionId;
  }

  Future<NexusStreamToken> getManifestToken({
    required String resourcePath,
  }) async {
    final payload = await _request('getManifestToken', <String, Object?>{
      'resourcePath': resourcePath,
    });
    return NexusStreamToken.fromMap(payload);
  }

  Future<NexusStreamToken> getSegmentToken({
    required String resourcePath,
  }) async {
    final payload = await _request('getSegmentToken', <String, Object?>{
      'resourcePath': resourcePath,
    });
    return NexusStreamToken.fromMap(payload);
  }

  Future<void> sendProgress({
    required double currentTime,
    required double duration,
    required double buffered,
  }) async {
    await _request('sendProgress', <String, Object?>{
      'currentTime': currentTime,
      'duration': duration,
      'buffered': buffered,
    });
  }

  Future<void> close() async {
    if (_closed) {
      return;
    }

    try {
      await _request('close');
    } catch (_) {
      // The worker may already be shutting down.
    } finally {
      _closed = true;
      for (final completer in _pending.values) {
        if (!completer.isCompleted) {
          completer.completeError(
            const NexusPlaybackSessionWorkerException(
              'Anime Nexus worker was closed.',
            ),
          );
        }
      }
      _pending.clear();
      await _subscription.cancel();
      _eventPort.close();
      _isolate.kill(priority: Isolate.immediate);
    }
  }

  Future<Map<String, dynamic>> _request(
    String type, [
    Map<String, Object?> payload = const <String, Object?>{},
  ]) async {
    if (_closed) {
      throw const NexusPlaybackSessionWorkerException(
        'Anime Nexus worker is already closed.',
      );
    }

    final id = _requestId++;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;

    _commandPort.send(<String, Object?>{'id': id, 'type': type, ...payload});

    final timeout = _timeoutForCommand(type);
    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _pending.remove(id);
        throw NexusPlaybackSessionWorkerException(
          'Anime Nexus worker command timed out: $type after ${timeout.inSeconds}s',
        );
      },
    );
  }

  Duration _timeoutForCommand(String type) {
    switch (type) {
      case 'ensureReady':
      case 'refreshSession':
        return const Duration(seconds: 12);
      case 'getManifestToken':
        return const Duration(seconds: 8);
      case 'getSegmentToken':
        return const Duration(seconds: 6);
      case 'sendProgress':
        return const Duration(seconds: 3);
      case 'getSessionId':
      case 'close':
        return const Duration(seconds: 5);
      default:
        return const Duration(seconds: 10);
    }
  }

  void _handleMessage(dynamic raw) {
    if (raw is! Map) {
      return;
    }

    final message = Map<String, dynamic>.from(raw);
    if (message['kind'] == 'log') {
      final payload = message['message']?.toString().trim() ?? '';
      if (payload.isNotEmpty) {
        _debugLogSink?.call(payload);
      }
      return;
    }
    final id = message['id'];
    if (id is! int) {
      return;
    }

    final completer = _pending.remove(id);
    if (completer == null) {
      return;
    }

    if (message['ok'] == true) {
      final data = message['data'];
      if (data is Map) {
        completer.complete(Map<String, dynamic>.from(data));
      } else {
        completer.complete(const <String, dynamic>{});
      }
      return;
    }

    completer.completeError(
      NexusPlaybackSessionWorkerException(
        message['error']?.toString().trim() ??
            'Anime Nexus worker command failed.',
      ),
    );
  }
}

Future<void> _workerMain(Map<String, Object?> args) async {
  final readyPort = args['readyPort'] as SendPort;
  final eventPort = args['eventPort'] as SendPort;

  await runZonedGuarded(
    () async {
      final commandPort = ReceivePort();

      final runtime = _NexusPlaybackSessionWorkerRuntime(
        eventPort: eventPort,
        socketVideoId: args['socketVideoId']! as String,
        fingerprint: args['fingerprint']! as String,
        cookieHeader: args['cookieHeader'] as String?,
        m3u8Url: args['m3u8Url']! as String,
        wsRef: args['wsRef']! as String,
      );

      try {
        await runtime.initialize();
        readyPort.send(<String, Object?>{
          'ok': true,
          'commandPort': commandPort.sendPort,
        });
      } catch (error) {
        readyPort.send(<String, Object?>{
          'ok': false,
          'error': error.toString(),
        });
        commandPort.close();
        return;
      }

      await runtime.run(commandPort);
    },
    (Object error, StackTrace stackTrace) {
      eventPort.send(<String, Object?>{
        'kind': 'log',
        'message':
            '[anime-nexus.worker] uncaught error=$error stack=$stackTrace',
      });
      readyPort.send(<String, Object?>{
        'ok': false,
        'error': 'Uncaught worker error: $error',
      });
    },
  );
}

final class _NexusPlaybackSessionWorkerRuntime {
  _NexusPlaybackSessionWorkerRuntime({
    required SendPort eventPort,
    required String socketVideoId,
    required String fingerprint,
    required String? cookieHeader,
    required String m3u8Url,
    required String wsRef,
  }) : _eventPort = eventPort,
       _wsRef = wsRef,
       _m3u8Url = m3u8Url,
       _client = NexusWsClient(
         socketVideoId: socketVideoId,
         fingerprint: fingerprint,
         cookieHeader: cookieHeader,
         m3u8Url: m3u8Url,
         onDebugLog: (message) {
           eventPort.send(<String, Object?>{'kind': 'log', 'message': message});
         },
       );

  final SendPort _eventPort;
  final String _wsRef;
  final String _m3u8Url;
  final NexusWsClient _client;

  bool _closed = false;

  Future<void> initialize() async {
    _log('initialize');
    await _client.connect(wsRef: _wsRef);
    // Request an initial manifest token using the master manifest resource
    // path so the proxy has a warm token for the first request.
    final resourcePath = Uri.tryParse(_m3u8Url)?.path ?? _m3u8Url;
    await _client.getManifestToken(resourcePath: resourcePath);
  }

  Future<void> run(ReceivePort commandPort) async {
    try {
      await for (final dynamic raw in commandPort) {
        if (raw is! Map) {
          continue;
        }

        final command = Map<String, dynamic>.from(raw);
        final id = command['id'];
        if (id is! int) {
          continue;
        }

        final type = command['type']?.toString() ?? '';
        _log('command type=$type');

        // Token and progress commands can run concurrently — the WS client
        // uses ACK-based token responses.  Session management commands
        // must remain sequential because they mutate connection state.
        if (_isConcurrentSafe(type)) {
          unawaited(_runConcurrent(id, type, command));
          continue;
        }

        try {
          final data = await _handleCommand(type, command);
          _eventPort.send(<String, Object?>{
            'id': id,
            'ok': true,
            'data': data,
          });
          if (type == 'close') {
            break;
          }
        } catch (error) {
          _eventPort.send(<String, Object?>{
            'id': id,
            'ok': false,
            'error': error.toString(),
          });
        }
      }
    } finally {
      commandPort.close();
      if (!_closed) {
        await _client.close();
        _closed = true;
      }
      Isolate.exit();
    }
  }

  bool _isConcurrentSafe(String type) {
    return type == 'getSegmentToken' ||
        type == 'getManifestToken' ||
        type == 'sendProgress';
  }

  Future<void> _runConcurrent(
    int id,
    String type,
    Map<String, dynamic> command,
  ) async {
    try {
      final data = await _handleCommand(type, command);
      _eventPort.send(<String, Object?>{'id': id, 'ok': true, 'data': data});
    } catch (error) {
      _eventPort.send(<String, Object?>{
        'id': id,
        'ok': false,
        'error': error.toString(),
      });
    }
  }

  Future<Map<String, Object?>> _handleCommand(
    String type,
    Map<String, dynamic> command,
  ) async {
    switch (type) {
      case 'ensureReady':
        await _client.ensureActiveSession(
          forceReconnect: command['forceReconnect'] == true,
        );
        return _client.session.toMap();
      case 'refreshSession':
        await _client.refreshSession(
          requestResetStream: command['requestResetStream'] == true,
        );
        return _client.session.toMap();
      case 'getSessionId':
        await _client.ensureActiveSession();
        return <String, Object?>{'sessionId': _client.session.sessionId};
      case 'getManifestToken':
        final token = await _client.getManifestToken(
          resourcePath: command['resourcePath']! as String,
        );
        return token.toMap();
      case 'getSegmentToken':
        final token = await _client.getSegmentToken(
          resourcePath: command['resourcePath']! as String,
        );
        return token.toMap();
      case 'sendProgress':
        await _client.sendProgress(
          currentTime: (command['currentTime']! as num).toDouble(),
          duration: (command['duration']! as num).toDouble(),
          buffered: (command['buffered']! as num).toDouble(),
        );
        return const <String, Object?>{};
      case 'close':
        if (!_closed) {
          await _client.close();
          _closed = true;
        }
        return const <String, Object?>{};
      default:
        throw NexusPlaybackSessionWorkerException(
          'Anime Nexus worker received unknown command: $type',
        );
    }
  }

  void _log(String message) {
    _eventPort.send(<String, Object?>{
      'kind': 'log',
      'message': '[anime-nexus.worker] $message',
    });
  }
}
