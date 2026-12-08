import '../../core/models/audio_track.dart';
import '../../core/models/subtitle_track.dart';
import '../../core/models/video_format_option.dart';
import '../../core/utils/url_detector.dart';

class ScoredCandidate<T> {
  const ScoredCandidate({required this.score, required this.value});
  final double score;
  final T value;
}

AudioTrack? pickDefaultAudio(List<AudioTrack> tracks) {
  if (tracks.isEmpty) return null;
  return tracks.firstWhere((t) => t.isOriginal, orElse: () => tracks.first);
}

List<Map<String, dynamic>> readFormatMaps(Object? raw) {
  if (raw is! List) return const <Map<String, dynamic>>[];
  return raw
      .whereType<Map>()
      .map(Map<String, dynamic>.from)
      .toList(growable: false);
}

String bucketForResolution(int height, int fps) {
  if (height >= 2160) return '2160p';
  if (height >= 1440) return '1440p';
  if (height >= 1080) return fps >= 50 ? '1080p60' : '1080p';
  if (height >= 720) return '720p';
  if (height >= 480) return '480p';
  if (height >= 360) return '360p';
  if (height >= 240) return '240p';
  return height > 0 ? '${height}p' : 'best';
}

String labelForResolutionBucket(String bucket, int height) {
  if (bucket == '2160p') return '2160p (4K)';
  if (bucket == '1440p') return '1440p (2K)';
  if (bucket == '1080p60') return '1080p 60fps';
  if (height > 0) return bucket;
  return 'Best';
}

double scoreVideoOption(VideoFormatOption f) {
  final directScore = f.isHlsOrDash ? 0.0 : 100000.0;
  final vc = f.vcodec.toLowerCase();
  final codecScore = (vc.contains('avc1') || vc.contains('h264'))
      ? 20000.0
      : ((vc.contains('vp9') || vc.contains('vp09')) ? 10000.0 : 1500.0);
  final extScore = f.ext == 'mp4' ? 5000.0 : 0.0;
  final progScore = f.isProgressive ? 500.0 : 0.0;
  return directScore +
      codecScore +
      extScore +
      progScore +
      f.tbrKbps.clamp(0.0, 15000.0);
}

int resolveFormatHeight(Map<String, dynamic> fmt) {
  final h = parseIntValue(fmt['height']);
  if (h > 0) return h;
  final m = RegExp(r'(\d{3,4})p').firstMatch(
    '${fmt['resolution'] ?? ''} ${fmt['format_note'] ?? ''}',
  );
  return m != null ? (int.tryParse(m.group(1)!) ?? 0) : 0;
}

int resolveFormatFilesize(
  Map<String, dynamic> fmt, {
  required double rootDuration,
  required double tbrKbps,
}) {
  final exact = parseIntValue(
    fmt['filesize'],
    fallback: parseIntValue(fmt['filesize_approx']),
  );
  if (exact > 0) return exact;
  final rawUrl = fmt['url']?.toString().trim() ?? '';
  if (rawUrl.isNotEmpty) {
    final clen =
        int.tryParse(Uri.tryParse(rawUrl)?.queryParameters['clen'] ?? '') ?? 0;
    if (clen > 0) return clen;
  }
  if (rootDuration > 0 && tbrKbps > 0) {
    return ((tbrKbps * 1000.0 / 8.0) * rootDuration).round();
  }
  return 0;
}

String readMediaTitle(Map<String, dynamic> raw, {required String fallback}) {
  final t = raw['title']?.toString().trim() ?? '';
  return t.isEmpty ? fallback : t;
}

final RegExp _bareYouTubeIdRegex = RegExp(r'^[a-zA-Z0-9_-]{11}$');

String readMediaWebpageUrl(Map<String, dynamic> raw, String fallbackUrl) {
  final primary =
      (raw['webpage_url'] ?? raw['original_url'])?.toString().trim() ?? '';
  if (primary.isNotEmpty) {
    return primary.startsWith('/') ? 'https://www.youtube.com$primary' : primary;
  }
  final rawUrl = raw['url']?.toString().trim() ?? '';
  if (rawUrl.isNotEmpty) {
    if (UrlDetector.isHttpUrl(rawUrl)) return rawUrl;
    if (rawUrl.startsWith('/')) return 'https://www.youtube.com$rawUrl';
    if (_bareYouTubeIdRegex.hasMatch(rawUrl)) {
      return 'https://www.youtube.com/watch?v=$rawUrl';
    }
  }
  final rawId = raw['id']?.toString().trim() ?? '';
  final extractor =
      '${raw['ie_key'] ?? ''} ${raw['extractor_key'] ?? ''}'.toLowerCase();
  if (_bareYouTubeIdRegex.hasMatch(rawId) &&
      (extractor.contains('youtube') || UrlDetector.isYouTubeUrl(fallbackUrl))) {
    return 'https://www.youtube.com/watch?v=$rawId';
  }
  return fallbackUrl;
}

String resolveMediaPlatform(String url, Map<String, dynamic> raw) {
  return UrlDetector.extractMediaPlatform(url) ??
      raw['extractor_key']?.toString() ??
      'YouTube';
}

Map<String, String> toHeaderMap(Object? raw) {
  if (raw is! Map) return const <String, String>{};
  return <String, String>{
    for (final e in raw.entries) e.key.toString(): e.value?.toString() ?? '',
  };
}

Map<String, String> mergeHeaderMaps(
  Map<String, String> base,
  Map<String, String> over,
) {
  if (base.isEmpty) return Map<String, String>.from(over);
  if (over.isEmpty) return Map<String, String>.from(base);
  final overLower = <String>{for (final k in over.keys) k.toLowerCase()};
  return <String, String>{
    for (final e in base.entries)
      if (!overLower.contains(e.key.toLowerCase())) e.key: e.value,
    ...over,
  };
}

Map<String, String> mergeCookiesIntoHeaders(
  Map<String, String> headers,
  Object? rawCookies,
) {
  if (rawCookies == null) return headers;
  final hasCookie = headers.entries.any(
    (e) => e.key.toLowerCase() == 'cookie' && e.value.trim().isNotEmpty,
  );
  if (hasCookie) return headers;
  var cookieStr = '';
  if (rawCookies is String) {
    cookieStr = rawCookies.trim();
  } else if (rawCookies is Map) {
    cookieStr = rawCookies.entries
        .where((e) => e.key.toString().trim().isNotEmpty && e.value != null)
        .map((e) => '${e.key}=${e.value}')
        .join('; ');
  }
  if (cookieStr.isEmpty) return headers;
  return <String, String>{...headers, 'Cookie': cookieStr};
}

bool isManifestUrlOrProto(String url, String protocol) {
  final p = protocol.toLowerCase();
  final u = url.toLowerCase();
  return p.contains('hls') ||
      p.contains('m3u8') ||
      p.contains('dash') ||
      p.contains('f4m') ||
      u.contains('.m3u8') ||
      u.contains('.mpd') ||
      u.contains('/manifest/hls') ||
      u.contains('/manifest/dash');
}

String normalizeLanguageCode(String? raw) {
  final trimmed = (raw ?? '').trim().toLowerCase();
  if (trimmed.isEmpty) return 'und';
  return trimmed.split(RegExp(r'[-_]')).first;
}

int languageSortPriority(String lang) =>
    lang == 'ar' ? 0 : (lang == 'en' ? 1 : 2);

String languageDisplayName(String lang) {
  const names = <String, String>{
    'ar': 'Arabic',
    'en': 'English',
    'fr': 'French',
    'es': 'Spanish',
    'de': 'German',
    'tr': 'Turkish',
    'ur': 'Urdu',
    'ru': 'Russian',
    'id': 'Indonesian',
    'hi': 'Hindi',
    'pt': 'Portuguese',
    'it': 'Italian',
    'ja': 'Japanese',
    'ko': 'Korean',
    'zh': 'Chinese',
    'zh-hans': 'Chinese (Simplified)',
    'und': 'Default',
  };
  return names[lang.toLowerCase()] ?? lang.toUpperCase();
}

String formatAudioTrackLabel(String lang, bool isOriginal) =>
    '${languageDisplayName(lang)} (${isOriginal ? 'Original' : 'Dubbed'})';

int parseIntValue(Object? raw, {int fallback = 0}) => raw is int
    ? raw
    : (raw is num ? raw.toInt() : int.tryParse('$raw') ?? fallback);

double parseDoubleValue(Object? raw, {double fallback = 0.0}) => raw is double
    ? raw
    : (raw is num ? raw.toDouble() : double.tryParse('$raw') ?? fallback);

void collectRankedSubGroup(
  Object? rawGroup, {
  required bool isAuto,
  required List<SubtitleTrack> out,
  required Set<String> skipLangs,
  required Set<String> collectedLangs,
}) {
  if (rawGroup is! Map) return;
  final bestByLang = <String, ({int score, SubtitleTrack track})>{};
  for (final entry in rawGroup.entries) {
    final rawKey = entry.key.toString().trim();
    final lang = normalizeLanguageCode(rawKey);
    if (skipLangs.contains(lang) || entry.value is! List) continue;
    final isExactKey = rawKey.toLowerCase() == lang;
    for (final rawItem in entry.value as List) {
      if (rawItem is! Map) continue;
      final url = rawItem['url']?.toString().trim() ?? '';
      if (url.isEmpty) continue;
      final ext = (rawItem['ext']?.toString() ?? 'vtt').toLowerCase();
      final extScore = ext == 'vtt' ? 3 : (ext == 'srt' ? 2 : 1);
      final score = (isExactKey ? 10 : 0) + extScore;
      final prev = bestByLang[lang];
      if (prev == null || score > prev.score) {
        final name = rawItem['name']?.toString().trim();
        final display = (name != null && name.isNotEmpty) ? name : languageDisplayName(lang);
        bestByLang[lang] = (
          score: score,
          track: SubtitleTrack(
            subId: '${isAuto ? 'auto' : 'sub'}_$lang',
            language: lang,
            label: isAuto ? '$display (Auto)' : display,
            url: url,
            ext: ext,
            isAutoGenerated: isAuto,
          ),
        );
      }
    }
  }
  for (final e in bestByLang.entries) {
    collectedLangs.add(e.key);
    out.add(e.value.track);
  }
}
