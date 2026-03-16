import 'package:dio/dio.dart';
import 'dart:async';
import 'package:kumoriya_plugins/kumoriya_plugins.dart';

import '../models/nexus_browser_session.dart';
import '../services/cdn_edge_selector.dart';
import '../services/hls_manifest_parser.dart';
import '../services/playback_proxy_server.dart';
import '../services/playback_session_worker.dart';
import '../utils/nexus_constants.dart';

final class NexusSignedHlsException implements Exception {
  const NexusSignedHlsException(this.message);

  final String message;

  @override
  String toString() => 'NexusSignedHlsException: $message';
}

final class NexusSignedHlsBuilder {
  NexusSignedHlsBuilder(this._dio, {void Function(String message)? onDebugLog})
    : _debugLogSink = onDebugLog,
      _edgeSelector = NexusCdnEdgeSelector(_dio),
      _parser = const NexusHlsManifestParser();

  final Dio _dio;
  final NexusCdnEdgeSelector _edgeSelector;
  final NexusHlsManifestParser _parser;
  final void Function(String message)? _debugLogSink;

  Future<List<ResolvedStream>> build({
    required Uri watchUrl,
    required String episodeId,
    required String videoId,
    required String attestRef,
    required NexusBrowserSession browserSession,
    required String? cookieHeader,
    required Uri masterManifestUrl,
  }) async {
    _log(
      'build start episodeId=$episodeId videoId=$videoId '
      'manifest=$masterManifestUrl',
    );

    // Worker spawn, master manifest fetch, and CDN edge selection are all
    // independent — launch them in parallel so the isolate boot + WS connect,
    // the HTTP round-trip, and the edge API call all overlap.
    final workerFuture = NexusPlaybackSessionWorker.spawn(
      socketVideoId: videoId,
      fingerprint: browserSession.fingerprint,
      cookieHeader: cookieHeader,
      m3u8Url: masterManifestUrl.toString(),
      wsRef: attestRef,
      onDebugLog: _debugLogSink,
    );

    final manifestFuture = _dio.get<String>(
      masterManifestUrl.toString(),
      options: Options(
        responseType: ResponseType.plain,
        headers: _browserFetchHeaders(),
      ),
    );

    // Use the manifest URL host as a reasonable fallback for edge selection
    // so we don't have to wait for the manifest response.
    final edgeFuture = _edgeSelector.candidateHosts(
      fallbackHost: masterManifestUrl.host.isNotEmpty
          ? masterManifestUrl.host
          : Uri.parse(NexusConstants.cdnBase).host,
    );

    final masterResponse = await manifestFuture;

    final masterBody = masterResponse.data?.trim() ?? '';
    if (!masterBody.startsWith('#EXTM3U')) {
      throw const NexusSignedHlsException(
        'Anime Nexus master manifest was empty or invalid.',
      );
    }

    final masterManifest = _parser.parseMasterManifest(
      content: masterBody,
      baseUri: masterResponse.realUri,
    );
    if (masterManifest.streamEntries.isEmpty) {
      throw const NexusSignedHlsException(
        'Anime Nexus master manifest did not expose video streams.',
      );
    }

    final candidateHosts = await edgeFuture;
    _log(
      'build candidate-hosts hosts=${candidateHosts.join(",")} '
      'streams=${masterManifest.streamEntries.length}',
    );

    final worker = await workerFuture;

    try {
      final proxySession = NexusPlaybackProxySession(
        playbackId: generateNexusPlaybackId(),
        dio: _dio,
        episodeId: episodeId,
        videoId: videoId,
        fingerprint: browserSession.fingerprint,
        candidateHosts: candidateHosts,
        masterManifest: masterManifest,
        worker: worker,
        onDebugLog: _debugLogSink,
      );
      final proxyServer = NexusPlaybackProxyServer.instance;
      await proxyServer.registerSession(proxySession);

      final sortedStreams = masterManifest.streamEntries.toList(growable: false)
        ..sort(
          (a, b) => _numericLabel(
            b.qualityLabel,
          ).compareTo(_numericLabel(a.qualityLabel)),
        );

      // Prime only the primary (highest) quality eagerly to minimize
      // resolve-to-play latency.  Remaining qualities are registered as
      // lazy candidates — the proxy will prime them on-demand when the
      // player first requests their manifest.
      final primaryStream = sortedStreams.first;
      _log(
        'build prime-primary quality=${primaryStream.qualityLabel} '
        'variant=${primaryStream.metadata.variant} '
        'track=${primaryStream.metadata.track}',
      );
      await proxyServer.primeStream(
        session: proxySession,
        stream: primaryStream,
      );

      final streams = <ResolvedStream>[
        ResolvedStream(
          url: proxyServer.qualityMasterUri(
            session: proxySession,
            stream: primaryStream,
          ),
          qualityLabel: primaryStream.qualityLabel,
          mimeType: 'application/vnd.apple.mpegurl',
          isHls: true,
        ),
      ];

      // Register remaining qualities without eagerly priming them.
      for (final stream in sortedStreams.skip(1)) {
        try {
          streams.add(
            ResolvedStream(
              url: proxyServer.qualityMasterUri(
                session: proxySession,
                stream: stream,
              ),
              qualityLabel: stream.qualityLabel,
              mimeType: 'application/vnd.apple.mpegurl',
              isHls: true,
            ),
          );
          _log(
            'build lazy-register quality=${stream.qualityLabel} '
            'variant=${stream.metadata.variant} '
            'track=${stream.metadata.track}',
          );
        } catch (_) {
          _log(
            'build skip-quality quality=${stream.qualityLabel} '
            'variant=${stream.metadata.variant} track=${stream.metadata.track}',
          );
        }
      }

      _log('build completed playable-streams=${streams.length}');
      return streams;
    } catch (error) {
      _log('build error error=$error');
      await worker.close();
      rethrow;
    }
  }

  Map<String, String> _browserFetchHeaders() {
    return <String, String>{
      'User-Agent': NexusConstants.userAgent,
      'Accept': '*/*',
      'Accept-Language': 'es-419,es;q=0.9,en;q=0.8',
      'Origin': NexusConstants.mainBase,
      'Referer': '${NexusConstants.mainBase}/',
      'sec-fetch-dest': 'empty',
      'sec-fetch-mode': 'cors',
      'sec-fetch-site': 'cross-site',
    };
  }

  int _numericLabel(String? label) {
    return int.tryParse(label?.replaceAll(RegExp(r'[^0-9]'), '') ?? '') ?? 0;
  }

  void _log(String message) {
    _debugLogSink?.call('[anime-nexus.builder] $message');
  }
}
