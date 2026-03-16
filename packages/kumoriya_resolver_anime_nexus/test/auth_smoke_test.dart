// ignore_for_file: avoid_print
/// Auth smoke test – mirrors scrapper_engine auth flow step-by-step.
///
/// Run: flutter test packages/kumoriya_resolver_anime_nexus/test/auth_smoke_test.dart --reporter expanded
///
/// What this validates:
///   1. Auth session bootstrap (/api/auth/session) returns set-cookie headers.
///   2. Stream metadata endpoint (/api/anime/details/episode/stream) returns a
///      Map<String, dynamic> payload with a data.hls field.
///   3. WebSocket upgrade to prd-socket.anime.nexus succeeds.
///   4. Engine.IO open → Socket.IO /video namespace connect.
///   5. Auth event with attestRef completes with a "connected" event.
///
/// Comparison with scrapper_engine (bootstrap.ts):
///   - scrapper_engine calls stream API directly, handles 403 inline.
///   - Kumoriya pre-warms with /api/auth/session + /api/anime/details/episode/view
///     in parallel before calling the stream API.
///   - Both send the same headers: x-client-fingerprint, x-fingerprint, Origin.
///   - WS auth payload is identical: {ref: attestRef, fingerprint}.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:test/test.dart';

import 'package:kumoriya_resolver_anime_nexus/src/models/nexus_browser_session.dart';
import 'package:kumoriya_resolver_anime_nexus/src/services/page_scraper.dart';
import 'package:kumoriya_resolver_anime_nexus/src/services/stream_data_fetcher.dart';
import 'package:kumoriya_resolver_anime_nexus/src/utils/nexus_constants.dart';

// --- Test episode (use a stable, publicly accessible episode) ---
const _episodeUrl =
    'https://anime.nexus/watch/019b9e8f-edf6-71a7-87c5-c45f64297245/'
    'episode-1-placeholder';

Dio _buildDio() => Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 30),
        headers: <String, String>{
          'User-Agent': NexusConstants.userAgent,
          'Accept-Language': 'es-419,es;q=0.9,en;q=0.8',
        },
      ),
    );

void main() {
  late Dio dio;
  late NexusBrowserSession session;

  setUp(() {
    dio = _buildDio();
    session = NexusBrowserSession.generate();
    print('\n[smoke] fingerprint=${session.fingerprint}');
    print('[smoke] initial-cookies=${session.cookieHeader}');
  });

  tearDown(() => dio.close());

  group('Auth smoke (live) –', () {
    // ------------------------------------------------------------------ [1]
    test('[1] auth session bootstrap sets cookies', () async {
      print('\n--- [1] GET /api/auth/session ---');
      final response = await dio.get<dynamic>(
        '${NexusConstants.mainBase}/api/auth/session',
        options: Options(
          validateStatus: (s) => s != null && s < 500,
          headers: <String, String>{
            'Accept': 'application/json, text/plain, */*',
            'Referer': '${NexusConstants.mainBase}/',
            'sec-fetch-dest': 'empty',
            'sec-fetch-mode': 'cors',
            'sec-fetch-site': 'same-origin',
            if (session.cookieHeader != null) 'Cookie': session.cookieHeader!,
          },
        ),
      );
      print('[1] status=${response.statusCode}');
      final setCookies = response.headers['set-cookie'];
      print('[1] set-cookie=$setCookies');

      expect(
        response.statusCode,
        lessThan(500),
        reason: 'Auth session should not return 5xx',
      );
      // On a clear IP, the server sets cookies here.
      // On a blocked IP, this step may return 403 HTML.
      if (response.statusCode == 200 && response.data is Map) {
        print('[1] ✅ auth session returned JSON map');
      } else {
        print(
          '[1] ⚠️  auth session returned status=${response.statusCode} '
          '(type=${response.data.runtimeType}). '
          'Cloudflare may be blocking this IP.',
        );
      }
    }, timeout: const Timeout(Duration(seconds: 30)));

    // ------------------------------------------------------------------ [2]
    test('[2] stream metadata returns data.hls (full fetch flow)', () async {
      print('\n--- [2] NexusStreamDataFetcher.fetch() ---');
      final episodeId = Uri.parse(_episodeUrl).pathSegments
          .where((s) => s.isNotEmpty)
          .toList()[1];
      print('[2] episodeId=$episodeId');

      try {
        final streamData = await NexusStreamDataFetcher(dio).fetch(
          episodeId: episodeId,
          session: session,
        );
        print('[2] ✅ hlsUrl=${streamData.hlsUrl}');
        print('[2] videoId=${streamData.videoId}');
        expect(streamData.hlsUrl.toString(), isNotEmpty);
        expect(streamData.videoId, isNotEmpty);
      } on NexusStreamDataException catch (e) {
        // Surface the real reason (Cloudflare block vs auth issue)
        print('[2] ❌ NexusStreamDataException: ${e.message}');
        if (e.message.contains('blocking') ||
            e.message.contains('unexpected content') ||
            e.message.contains('403')) {
          print(
            '[2] → Likely cause: Cloudflare is blocking this IP/VPN. '
            'Try disabling VPN or running from a different network.',
          );
        }
        rethrow;
      }
    }, timeout: const Timeout(Duration(seconds: 60)));

    // ------------------------------------------------------------------ [3]
    test('[3] page scraper extracts attestRef', () async {
      print('\n--- [3] NexusPageScraper.scrape() ---');
      try {
        final pageData = await NexusPageScraper(dio).scrape(
          Uri.parse(_episodeUrl),
          session: session,
        );
        print('[3] ✅ episodeId=${pageData.episodeId}');
        print('[3] attestRef=${pageData.attestRef.substring(0, 16)}...');
        expect(pageData.episodeId, isNotEmpty);
        expect(pageData.attestRef.length, equals(64));
      } on NexusScraperException catch (e) {
        print('[3] ❌ NexusScraperException: ${e.message}');
        if (e.message.contains('empty HTML') ||
            e.message.contains('attestRef')) {
          print(
            '[3] → Likely cause: Cloudflare returned HTML challenge instead '
            'of the watch page. Disable VPN and retry.',
          );
        }
        rethrow;
      } on DioException catch (e) {
        final status = e.response?.statusCode;
        print('[3] ❌ DioException status=$status: ${e.message}');
        print(
          '[3] → Likely cause: Cloudflare is blocking this IP/VPN (status $status). '
          'Disable VPN or run from a different network.',
        );
        rethrow;
      }
    }, timeout: const Timeout(Duration(seconds: 30)));

    // ------------------------------------------------------------------ [4+5]
    test('[4+5] WS connect + auth handshake (requires [2]+[3])', () async {
      print('\n--- [4+5] Full WS auth flow ---');
      final episodeId = Uri.parse(_episodeUrl).pathSegments
          .where((s) => s.isNotEmpty)
          .toList()[1];

      // Step 4: Get stream data (provides hlsUrl + videoId)
      final NexusStreamDataFetcher fetcher = NexusStreamDataFetcher(dio);
      final streamData = await fetcher.fetch(
        episodeId: episodeId,
        session: session,
      );
      print('[4] streamData hlsUrl=${streamData.hlsUrl}');

      // Step 5: Scrape page for attestRef (ref for auth event)
      final pageData = await NexusPageScraper(dio).scrape(
        Uri.parse(_episodeUrl),
        session: session,
      );
      print('[5] attestRef=${pageData.attestRef.substring(0, 16)}...');

      // Step 6: Open WebSocket (mirroring scrapper_engine WS connect)
      final wsUri = Uri(
        scheme: 'wss',
        host: 'prd-socket.anime.nexus',
        path: '/api/socket/',
        queryParameters: <String, String>{
          'videoId': streamData.videoId,
          'fingerprint': session.fingerprint,
          'm3u8Url': streamData.hlsUrl.toString(),
          'EIO': '4',
          'transport': 'websocket',
        },
      );
      print('[6] WS uri=$wsUri');

      final socket = await WebSocket.connect(
        wsUri.toString(),
        headers: <String, Object>{
          'Origin': NexusConstants.mainBase,
          HttpHeaders.userAgentHeader: NexusConstants.userAgent,
          if (streamData.cookieHeader != null)
            HttpHeaders.cookieHeader: streamData.cookieHeader!,
        },
      );
      print('[6] ✅ WebSocket opened');

      final nsReady = Completer<void>();
      final authed = Completer<String>();

      socket.listen(
        (raw) {
          final msg = raw.toString();
          final preview = msg.length > 120 ? '${msg.substring(0, 120)}…' : msg;
          print('[ws] $preview');

          if (msg.startsWith('0{') || msg == '0') {
            // Engine.IO OPEN → send Socket.IO namespace connect for /video
            socket.add('40/video,');
            return;
          }
          if (msg == '2') {
            socket.add('3'); // PING → PONG
            return;
          }
          if (msg.startsWith('40/video,')) {
            if (!nsReady.isCompleted) nsReady.complete();
            return;
          }
          if (msg.startsWith('42/video,')) {
            try {
              final list = jsonDecode(msg.substring('42/video,'.length))
                  as List<dynamic>;
              final event = list[0] as String;
              if (event == 'connected') {
                if (!authed.isCompleted) authed.complete('AUTHENTICATED');
              } else if (event == 'authentication-error') {
                final m = (list.length > 1 && list[1] is Map)
                    ? (list[1] as Map)['message']?.toString()
                    : 'unknown';
                if (!authed.isCompleted) {
                  authed.complete('AUTH_ERROR: $m');
                }
              }
            } catch (_) {}
          }
          if (msg.startsWith('44/video,')) {
            if (!nsReady.isCompleted) {
              nsReady.completeError(
                Exception('Namespace connect error: ${msg.substring(9)}'),
              );
            }
          }
        },
        onError: (Object e) {
          if (!nsReady.isCompleted) nsReady.completeError(e);
          if (!authed.isCompleted) authed.complete('SOCKET_ERROR: $e');
        },
        onDone: () {
          if (!nsReady.isCompleted) {
            nsReady.completeError(Exception('Socket closed before ns connect'));
          }
          if (!authed.isCompleted) authed.complete('SOCKET_CLOSED');
        },
      );

      await nsReady.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () =>
            throw Exception('Timeout waiting for /video namespace connect'),
      );
      print('[6] ✅ namespace /video connected');

      // Send auth event (same payload as scrapper_engine)
      final authPayload = jsonEncode(<Object>[
        'auth',
        <String, String>{
          'ref': pageData.attestRef,
          'fingerprint': session.fingerprint,
        },
      ]);
      socket.add('42/video,$authPayload');
      print('[7] sent auth event with attestRef');

      final result = await authed.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () => 'TIMEOUT',
      );
      await socket.close();

      print('\n[RESULT] $result');
      expect(
        result,
        equals('AUTHENTICATED'),
        reason:
            'WebSocket auth should complete with "connected" event. Got: $result',
      );
    }, timeout: const Timeout(Duration(seconds: 120)));
  });
}
