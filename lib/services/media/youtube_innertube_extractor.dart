import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../core/models/youtube_stream_info.dart';
import '../../core/utils/url_detector.dart';
import '../../engine/http_client_factory.dart';
import 'format_ranker.dart';
import 'youtube_track_enrichment.dart';

class _InnerTubeProfile {
  const _InnerTubeProfile({
    required this.clientId,
    required this.clientVersion,
    required this.userAgent,
    required this.clientBody,
  });

  final String clientId;
  final String clientVersion;
  final String userAgent;
  final Map<String, Object?> clientBody;
}

/// Fast pure-Dart YouTube InnerTube (`ANDROID_VR` + `IOS`) metadata & stream extractor.
class YouTubeInnerTubeExtractor {
  YouTubeInnerTubeExtractor({
    FormatRanker ranker = const FormatRanker(),
    HttpClient Function()? httpClientFactory,
    Uri? endpoint,
    Duration timeout = const Duration(milliseconds: 7000),
  })  : _ranker = ranker,
        _httpClientFactory = httpClientFactory,
        _endpoint = endpoint ?? _defaultEndpoint,
        _timeout = timeout;

  static final Uri _defaultEndpoint =
      Uri.parse('https://www.youtube.com/youtubei/v1/player?prettyPrint=false');

  static const String visionOsUserAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 '
      '(KHTML, like Gecko) Version/26.0 Safari/605.1.15';

  static const String iosProducerUserAgent =
      'com.google.ios.youtubeproducer/0.147.945 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)';

  static const String androidVrUserAgent =
      'com.google.android.apps.youtube.vr.oculus/1.61.48 '
      '(Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip';

  static const List<_InnerTubeProfile> _profiles = <_InnerTubeProfile>[
    _InnerTubeProfile(
      clientId: '101', clientVersion: '1.02', userAgent: visionOsUserAgent,
      clientBody: <String, Object?>{
        'clientName': 'VISIONOS', 'clientVersion': '1.02', 'deviceMake': 'Apple',
        'deviceModel': 'RealityDevice17,1', 'osName': 'visionOS', 'osVersion': '26.5.23O471',
        'userAgent': visionOsUserAgent, 'hl': 'en', 'gl': 'US',
      },
    ),
    _InnerTubeProfile(
      clientId: '92', clientVersion: '0.147.945', userAgent: iosProducerUserAgent,
      clientBody: <String, Object?>{
        'clientName': 'IOS_PRODUCER', 'clientVersion': '0.147.945', 'deviceMake': 'Apple',
        'deviceModel': 'iPhone16,2', 'osName': 'iPhone', 'osVersion': '18.3.2.22D82',
        'userAgent': iosProducerUserAgent, 'hl': 'en', 'gl': 'US',
      },
    ),
    _InnerTubeProfile(
      clientId: '28', clientVersion: '1.61.48', userAgent: androidVrUserAgent,
      clientBody: <String, Object?>{
        'clientName': 'ANDROID_VR', 'clientVersion': '1.61.48', 'deviceMake': 'Oculus',
        'deviceModel': 'Quest 3', 'osName': 'Android', 'osVersion': '12L',
        'androidSdkVersion': 32, 'userAgent': androidVrUserAgent, 'hl': 'en', 'gl': 'US',
      },
    ),
  ];

  static int get profileCount => _profiles.length;

  final FormatRanker _ranker;
  final HttpClient Function()? _httpClientFactory;
  final Uri _endpoint;
  final Duration _timeout;

  /// Extracts ranked streams for a single YouTube video URL, or returns `null`.
  Future<YouTubeStreamInfo?> extract(
    String url, {
    void Function(void Function() aborter)? onRegisterAbort,
    int startProfileIndex = 0,
    bool singleProfileOnly = false,
  }) async {
    if (startProfileIndex >= _profiles.length) return null;
    final cleanUrl = url.trim();
    if (cleanUrl.toLowerCase().contains('/playlist?')) return null;
    final videoId = UrlDetector.extractYouTubeId(cleanUrl);
    if (videoId == null) return null;

    HttpClient? activeClient;
    var aborted = false;
    onRegisterAbort?.call(() {
      aborted = true;
      activeClient?.close(force: true);
    });

    final startIdx = startProfileIndex < 0 ? 0 : startProfileIndex;
    final endIdx = singleProfileOnly ? startIdx + 1 : _profiles.length;
    for (var i = startIdx; i < endIdx && i < _profiles.length; i++) {
      final profile = _profiles[i];
      if (aborted) return null;
      HttpClient? client;
      try {
        client = _httpClientFactory?.call() ??
            HttpClientFactory.create(connectionTimeout: _timeout, idleTimeout: _timeout);
        activeClient = client;
        if (aborted) return null;
        final req = await client.postUrl(_endpoint).timeout(_timeout);
        req.headers.set(HttpHeaders.contentTypeHeader, 'application/json; charset=utf-8');
        req.headers.set(HttpHeaders.userAgentHeader, profile.userAgent);
        req.headers.set('X-YouTube-Client-Name', profile.clientId);
        req.headers.set('X-YouTube-Client-Version', profile.clientVersion);
        req.write(jsonEncode(<String, dynamic>{
          'videoId': videoId,
          'contentCheckOk': true,
          'racyCheckOk': true,
          'playbackContext': <String, Object?>{
            'contentPlaybackContext': <String, Object?>{
              'html5Preference': 'HTML5_PREF_WANTS',
            },
          },
          'context': <String, Object?>{'client': profile.clientBody},
        }));
        final resp = await req.close().timeout(_timeout);
        if (aborted || resp.statusCode != HttpStatus.ok) {
          await resp.drain<void>().catchError((_) {});
          if (aborted) return null;
          continue;
        }
        final decoded = jsonDecode(await utf8.decodeStream(resp).timeout(_timeout));
        if (aborted) return null;
        if (decoded is! Map) continue;
        final playerMap = Map<String, dynamic>.from(decoded);
        final extraFormats = await _fetchHlsExtraFormatsIfNeeded(
          playerMap,
          client: client,
          userAgent: profile.userAgent,
          isAborted: () => aborted,
        );
        if (aborted) return null;
        final parsed = parsePlayerResponse(
          playerMap,
          videoId,
          fallbackUrl: cleanUrl,
          userAgent: profile.userAgent,
          extraFormats: extraFormats,
        );
        if (parsed != null) return parsed;
      } catch (_) {
        if (aborted) return null;
      } finally {
        if (identical(activeClient, client)) activeClient = null;
        client?.close(force: true);
      }
    }
    return null;
  }

  /// Parses a raw InnerTube `/youtubei/v1/player` JSON map into [YouTubeStreamInfo].
  YouTubeStreamInfo? parsePlayerResponse(
    Map<String, dynamic> data,
    String videoId, {
    String? fallbackUrl,
    String userAgent = androidVrUserAgent,
    List<Map<String, dynamic>> extraFormats = const <Map<String, dynamic>>[],
  }) {
    final playability = data['playabilityStatus'];
    if (playability is! Map || playability['status']?.toString() != 'OK') {
      return null;
    }
    final streaming = data['streamingData'];
    if (streaming is! Map) return null;

    final normalizedFormats = <Map<String, dynamic>>[];
    _collectFormats(streaming['formats'], progressive: true, out: normalizedFormats);
    _collectFormats(streaming['adaptiveFormats'], progressive: false, out: normalizedFormats);
    normalizedFormats.addAll(extraFormats);
    if (normalizedFormats.isEmpty) return null;

    final videoDetails = data['videoDetails'] is Map
        ? Map<String, dynamic>.from(data['videoDetails'] as Map)
        : const <String, dynamic>{};
    final captions = YouTubeTrackEnrichment.extractInnerTubeCaptions(data['captions']);
    final watchUrl = 'https://www.youtube.com/watch?v=$videoId';

    final normalized = <String, dynamic>{
      'id': videoDetails['videoId']?.toString() ?? videoId,
      'title': videoDetails['title']?.toString() ?? 'YouTube Video',
      'duration': int.tryParse('${videoDetails['lengthSeconds'] ?? ''}') ?? 0,
      'thumbnail': _pickBestThumbnail(videoDetails['thumbnail']),
      'webpage_url': watchUrl,
      'extractor_key': 'Youtube',
      'http_headers': <String, String>{'User-Agent': userAgent},
      'formats': normalizedFormats,
      'subtitles': captions.manual,
      'automatic_captions': captions.auto,
      '_captions_enriched': true,
    };

    final info = _ranker.parse(normalized, fallbackUrl: fallbackUrl ?? watchUrl);
    return info.videoFormats.isEmpty ? null : info;
  }

  static bool _isExplicitOriginalTrack(Map<dynamic, dynamic> track) {
    final display = track['displayName']?.toString().trim() ?? '';
    final lowerDisplay = display.toLowerCase();
    final rawId = track['id']?.toString().trim().toLowerCase() ?? '';
    return lowerDisplay.contains('original') ||
        display.contains('الأصلي') ||
        rawId.endsWith('.4');
  }

  void _collectFormats(Object? rawList, {required bool progressive, required List<Map<String, dynamic>> out}) {
    if (rawList is! List) return;
    final rawMaps = rawList.whereType<Map>().toList(growable: false);
    final hasExplicitOriginal = rawMaps.any((raw) {
      final url = raw['url']?.toString().trim() ?? '';
      return UrlDetector.isHttpUrl(url) &&
          ((raw['audioTrack'] is Map && _isExplicitOriginalTrack(raw['audioTrack'] as Map)) ||
              YouTubeTrackEnrichment.parseAudioXtags(url).acont == 'original');
    });

    for (final raw in rawMaps) {
      final url = raw['url']?.toString().trim() ?? '';
      if (!UrlDetector.isHttpUrl(url)) continue;

      final parsedMime = _parseMime(raw['mimeType']?.toString() ?? '', progressive: progressive);
      final avgBitrate = int.tryParse('${raw['averageBitrate'] ?? ''}') ?? 0;
      final peakBitrate = int.tryParse('${raw['bitrate'] ?? ''}') ?? 0;
      final effectiveBitrate = avgBitrate > 0 ? avgBitrate : peakBitrate;
      final tbrKbps = effectiveBitrate > 0 ? effectiveBitrate / 1000.0 : 0.0;
      var contentLen = int.tryParse('${raw['contentLength'] ?? ''}') ?? 0;
      if (contentLen <= 0) {
        contentLen = int.tryParse(Uri.tryParse(url)?.queryParameters['clen'] ?? '') ?? 0;
      }
      final qualityNote = (raw['qualityLabel'] ?? raw['quality'] ?? '').toString().trim();
      final fmt = <String, dynamic>{
        'format_id': '${raw['itag'] ?? ''}', 'url': url, 'ext': parsedMime.ext,
        'vcodec': parsedMime.vcodec, 'acodec': parsedMime.acodec,
        if (raw['width'] != null) 'width': raw['width'],
        if (raw['height'] != null) 'height': raw['height'],
        if (raw['fps'] != null) 'fps': raw['fps'],
        if (contentLen > 0) 'filesize': contentLen,
        if (tbrKbps > 0) 'tbr': tbrKbps,
        if (parsedMime.isAudioOnly && tbrKbps > 0) 'abr': tbrKbps,
        'format_note': qualityNote,
      };
      final track = raw['audioTrack'] is Map ? raw['audioTrack'] as Map : null;
      final rawId = track?['id']?.toString().trim() ?? '';
      final xtags = parsedMime.isAudioOnly ? YouTubeTrackEnrichment.parseAudioXtags(url) : (lang: null, acont: null);
      if (track != null || (xtags.lang != null && xtags.lang!.isNotEmpty)) {
        final isOrig = hasExplicitOriginal
            ? ((track != null && _isExplicitOriginalTrack(track)) || xtags.acont == 'original')
            : (track?['audioIsDefault'] == true || xtags.acont == 'original');
        fmt['language'] = rawId.isNotEmpty ? rawId.split('.').first : (xtags.lang ?? 'und');
        fmt['is_original'] = isOrig;
        fmt['language_preference'] = isOrig ? 10 : 0;
        if (!isOrig && !qualityNote.toLowerCase().contains('dub')) {
          fmt['format_note'] = qualityNote.isEmpty ? 'dubbed' : '$qualityNote dubbed';
        }
      }
      out.add(fmt);
    }
  }

  Future<List<Map<String, dynamic>>> _fetchHlsExtraFormatsIfNeeded(
    Map<String, dynamic> data, {
    required HttpClient client,
    required String userAgent,
    required bool Function() isAborted,
  }) async {
    final playability = data['playabilityStatus'];
    if (playability is! Map || playability['status']?.toString() != 'OK') {
      return const <Map<String, dynamic>>[];
    }
    final streaming = data['streamingData'];
    if (streaming is! Map) return const <Map<String, dynamic>>[];
    final hlsUrl = streaming['hlsManifestUrl']?.toString().trim() ?? '';
    if (!UrlDetector.isHttpUrl(hlsUrl)) return const <Map<String, dynamic>>[];

    final need = _probeHlsNeed(streaming);
    if (!need.needAudio && !need.needVideo) return const <Map<String, dynamic>>[];

    try {
      const hlsTimeout = Duration(seconds: 4);
      final req = await client.getUrl(Uri.parse(hlsUrl)).timeout(hlsTimeout);
      req.headers.set(HttpHeaders.userAgentHeader, userAgent);
      final resp = await req.close().timeout(hlsTimeout);
      if (isAborted() || resp.statusCode != HttpStatus.ok) {
        await resp.drain<void>().catchError((_) {});
        return const <Map<String, dynamic>>[];
      }
      final body = await utf8.decodeStream(resp).timeout(hlsTimeout);
      if (isAborted()) return const <Map<String, dynamic>>[];
      return YouTubeTrackEnrichment.parseHlsMasterManifest(
        body,
        userAgent: userAgent,
        includeVideo: need.needVideo,
      );
    } catch (_) {
      return const <Map<String, dynamic>>[];
    }
  }

  static ({bool needAudio, bool needVideo}) _probeHlsNeed(Map<dynamic, dynamic> streaming) {
    final audioLangs = <String>{};
    var hasVideo = false;
    void scan(Object? list, bool prog) {
      if (list is! List) return;
      for (final raw in list.whereType<Map>()) {
        final url = raw['url']?.toString().trim() ?? '';
        if (!UrlDetector.isHttpUrl(url)) continue;
        final mime = _parseMime(raw['mimeType']?.toString() ?? '', progressive: prog);
        if (!mime.isAudioOnly) { hasVideo = true; continue; }
        final track = raw['audioTrack'] is Map ? raw['audioTrack'] as Map : null;
        final rawId = track?['id']?.toString().trim() ?? '';
        final lang = (rawId.isNotEmpty
                ? rawId.split('.').first
                : (YouTubeTrackEnrichment.parseAudioXtags(url).lang ?? ''))
            .trim()
            .toLowerCase();
        if (lang.isNotEmpty && lang != 'und') audioLangs.add(lang.split(RegExp(r'[-_]')).first);
      }
    }
    scan(streaming['formats'], true);
    scan(streaming['adaptiveFormats'], false);
    return (needAudio: audioLangs.length <= 1, needVideo: !hasVideo);
  }

  static ({String ext, String vcodec, String acodec, bool isAudioOnly}) _parseMime(
    String mimeType, {
    required bool progressive,
  }) {
    final parts = mimeType.split(';');
    final base = parts.first.trim().toLowerCase();
    final isAudioOnly = !progressive && base.startsWith('audio/');
    final rawSub = base.contains('/') ? base.split('/').last : 'mp4';
    final ext = isAudioOnly && rawSub == 'mp4'
        ? 'm4a'
        : (rawSub == '3gpp' ? '3gp' : (rawSub.isEmpty ? 'mp4' : rawSub));

    var codecsStr = '';
    for (final part in parts.skip(1)) {
      final m = RegExp(r'''codecs\s*=\s*"?([^"]+)"?''', caseSensitive: false).firstMatch(part);
      if (m != null) { codecsStr = m.group(1)!.trim(); break; }
    }
    final codecList = codecsStr.split(',').map((c) => c.trim()).where((c) => c.isNotEmpty).toList(growable: false);
    if (progressive) {
      return (
        ext: ext,
        vcodec: codecList.isNotEmpty ? codecList.first : 'avc1',
        acodec: codecList.length > 1 ? codecList[1] : 'mp4a.40.2',
        isAudioOnly: false,
      );
    }
    if (isAudioOnly) {
      return (
        ext: ext, vcodec: 'none',
        acodec: codecList.isNotEmpty ? codecList.first : (ext == 'webm' ? 'opus' : 'mp4a.40.2'),
        isAudioOnly: true,
      );
    }
    return (
      ext: ext,
      vcodec: codecList.isNotEmpty ? codecList.first : (ext == 'webm' ? 'vp9' : 'avc1'),
      acodec: 'none',
      isAudioOnly: false,
    );
  }

  static String _pickBestThumbnail(Object? rawThumbnail) {
    if (rawThumbnail is! Map || rawThumbnail['thumbnails'] is! List) return '';
    final list = (rawThumbnail['thumbnails'] as List).whereType<Map>().toList();
    if (list.isEmpty) return '';
    list.sort((a, b) => (int.tryParse('${b['width']}') ?? 0).compareTo(int.tryParse('${a['width']}') ?? 0));
    return list.first['url']?.toString().trim() ?? '';
  }
}
