import '../../core/utils/url_detector.dart';
import 'format_ranker_helpers.dart';

/// Enriches YouTube dubbing tracks (HLS master manifest, `xtags`) and translated timedtext captions.
abstract final class YouTubeTrackEnrichment {
  static const Map<String, String> priorityLanguages = <String, String>{
    'ar': 'Arabic', 'en': 'English', 'fr': 'French', 'es': 'Spanish', 'de': 'German',
    'tr': 'Turkish', 'ur': 'Urdu', 'ru': 'Russian', 'id': 'Indonesian', 'hi': 'Hindi',
    'pt': 'Portuguese', 'it': 'Italian', 'ja': 'Japanese', 'ko': 'Korean',
    'zh-Hans': 'Chinese (Simplified)',
  };

  /// Replaces/appends `fmt=vtt` and sets optional `tlang` without re-encoding signed query params.
  static String normalizeTimedTextUrl(String rawUrl, {String? tlang}) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return trimmed;
    final hashIdx = trimmed.indexOf('#');
    final withoutFrag = hashIdx >= 0 ? trimmed.substring(0, hashIdx) : trimmed;
    final fragment = hashIdx >= 0 ? trimmed.substring(hashIdx) : '';
    final qIdx = withoutFrag.indexOf('?');
    final base = qIdx >= 0 ? withoutFrag.substring(0, qIdx) : withoutFrag;
    final query = qIdx >= 0 ? withoutFrag.substring(qIdx + 1) : '';

    final kept = <String>[];
    var replacedFmt = false;
    if (query.isNotEmpty) {
      for (final part in query.split('&')) {
        if (part.isEmpty) continue;
        final eqIdx = part.indexOf('=');
        final key = (eqIdx >= 0 ? part.substring(0, eqIdx) : part).toLowerCase();
        if (key == 'tlang') continue;
        if (key == 'fmt') {
          if (!replacedFmt) { kept.add('fmt=vtt'); replacedFmt = true; }
          continue;
        }
        kept.add(part);
      }
    }
    if (!replacedFmt) kept.add('fmt=vtt');
    final cleanTlang = tlang?.trim() ?? '';
    if (cleanTlang.isNotEmpty) kept.add('tlang=$cleanTlang');
    return '$base?${kept.join('&')}$fragment';
  }

  static Map<String, List<Map<String, dynamic>>> buildTranslatedSubtitleMap({
    required String sourceUrl,
    required String sourceLang,
    required Set<String> existingLanguages,
    Object? rawTranslationLanguages,
  }) {
    final out = <String, List<Map<String, dynamic>>>{};
    if (!UrlDetector.isHttpUrl(sourceUrl)) return out;
    final apiNames = _parseTranslationLanguageNames(rawTranslationLanguages);
    final sourcePrimary = normalizeLanguageCode(sourceLang);
    final existingPrimary = <String>{for (final l in existingLanguages) normalizeLanguageCode(l)};

    for (final entry in priorityLanguages.entries) {
      final code = entry.key;
      final primary = normalizeLanguageCode(code);
      if ((sourcePrimary != 'und' && primary == sourcePrimary) || existingPrimary.contains(primary)) continue;
      final name = apiNames[code] ?? apiNames[code.toLowerCase()] ?? entry.value;
      out[code] = <Map<String, dynamic>>[
        <String, dynamic>{'url': normalizeTimedTextUrl(sourceUrl, tlang: code), 'ext': 'vtt', 'name': name},
      ];
    }
    return out;
  }

  static ({
    Map<String, List<Map<String, dynamic>>> manual,
    Map<String, List<Map<String, dynamic>>> auto,
  }) extractInnerTubeCaptions(Object? rawCaptions) {
    final manual = <String, List<Map<String, dynamic>>>{};
    final auto = <String, List<Map<String, dynamic>>>{};
    if (rawCaptions is! Map) return (manual: manual, auto: auto);
    final renderer = rawCaptions['playerCaptionsTracklistRenderer'];
    if (renderer is! Map || renderer['captionTracks'] is! List) return (manual: manual, auto: auto);

    String? sourceUrl, sourceLang;
    var sourceIsManual = false;
    for (final raw in (renderer['captionTracks'] as List).whereType<Map>()) {
      final rawUrl = raw['baseUrl']?.toString().trim() ?? '';
      if (!UrlDetector.isHttpUrl(rawUrl)) continue;
      final baseUrl = normalizeTimedTextUrl(rawUrl);
      final lang = (raw['languageCode']?.toString() ?? 'und').trim();
      final name = _readTextObj(raw['name']);
      final isAuto = raw['kind']?.toString().toLowerCase() == 'asr';
      ((isAuto ? auto : manual)[lang] ??= <Map<String, dynamic>>[]).add(<String, dynamic>{
        'url': baseUrl, 'ext': 'vtt', if (name.isNotEmpty) 'name': name,
      });
      if (raw['isTranslatable'] == true && (sourceUrl == null || (!isAuto && !sourceIsManual))) {
        sourceUrl = baseUrl; sourceLang = lang; sourceIsManual = !isAuto;
      }
    }

    if (sourceUrl != null && sourceLang != null) {
      final translated = buildTranslatedSubtitleMap(
        sourceUrl: sourceUrl, sourceLang: sourceLang,
        existingLanguages: <String>{...manual.keys, ...auto.keys},
        rawTranslationLanguages: renderer['translationLanguages'],
      );
      for (final e in translated.entries) { auto.putIfAbsent(e.key, () => e.value); }
    }
    return (manual: manual, auto: auto);
  }

  static ({String url, String lang})? findTranslatableTimedTextSource(Object? rawManual, Object? rawAuto) {
    ({String url, String lang})? scan(Object? group) {
      if (group is! Map) return null;
      for (final entry in group.entries) {
        if (entry.value is! List) continue;
        for (final item in (entry.value as List).whereType<Map>()) {
          final url = item['url']?.toString().trim() ?? '';
          final lower = url.toLowerCase();
          if (!UrlDetector.isHttpUrl(url) || !lower.contains('youtube.com/api/timedtext')) continue;
          if (RegExp(r'(?:[?&])tlang=').hasMatch(lower)) continue;
          final uriLang = Uri.tryParse(url)?.queryParameters['lang']?.trim() ?? '';
          return (url: url, lang: uriLang.isNotEmpty ? uriLang : entry.key.toString());
        }
      }
      return null;
    }
    return scan(rawManual) ?? scan(rawAuto);
  }

  static List<Map<String, dynamic>> parseHlsMasterManifest(
    String manifestText, {
    required String userAgent,
    bool includeVideo = false,
  }) {
    final out = <Map<String, dynamic>>[];
    final lines = manifestText.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');
    final audioEntries = <Map<String, String>>[];
    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (!line.startsWith('#EXT-X-MEDIA:')) continue;
      final attrs = _parseHlsAttributes(line.substring('#EXT-X-MEDIA:'.length));
      if ((attrs['TYPE'] ?? '').toUpperCase() == 'AUDIO' && UrlDetector.isHttpUrl((attrs['URI'] ?? '').trim())) {
        audioEntries.add(attrs);
      }
    }

    final hasExplicitOrig = audioEntries.any((a) => _isOriginalHlsName(a['NAME'] ?? ''));
    for (var i = 0; i < audioEntries.length; i++) {
      final attrs = audioEntries[i];
      final url = attrs['URI']!.trim();
      final xtags = parseAudioXtags(url);
      final rawLang = (attrs['LANGUAGE'] ?? '').trim();
      final lang = rawLang.isNotEmpty ? rawLang : (xtags.lang ?? 'und');
      final isOrig = hasExplicitOrig
          ? _isOriginalHlsName(attrs['NAME'] ?? '')
          : ((attrs['DEFAULT'] ?? '').toUpperCase() == 'YES' || xtags.acont == 'original');
      final groupId = (attrs['GROUP-ID'] ?? '').trim();
      out.add(<String, dynamic>{
        'format_id': groupId.isNotEmpty ? '${groupId}_$lang' : 'hls_audio_$i',
        'url': url, 'ext': 'm4a', 'vcodec': 'none', 'acodec': 'mp4a.40.2',
        'protocol': 'm3u8_native', 'language': lang, 'is_original': isOrig,
        'language_preference': isOrig ? 10 : 0, 'format_note': isOrig ? 'original' : 'dubbed',
        'http_headers': <String, String>{'User-Agent': userAgent},
      });
    }

    if (includeVideo) {
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i].trim();
        if (!line.startsWith('#EXT-X-STREAM-INF:')) continue;
        final attrs = _parseHlsAttributes(line.substring('#EXT-X-STREAM-INF:'.length));
        String? streamUrl;
        for (var j = i + 1; j < lines.length; j++) {
          final next = lines[j].trim();
          if (next.isEmpty) continue;
          if (!next.startsWith('#') && UrlDetector.isHttpUrl(next)) streamUrl = next;
          break;
        }
        if (streamUrl == null) continue;
        final res = (attrs['RESOLUTION'] ?? '').split('x');
        final w = res.length == 2 ? int.tryParse(res[0]) : null;
        final h = res.length == 2 ? int.tryParse(res[1]) : null;
        final bw = int.tryParse(attrs['AVERAGE-BANDWIDTH'] ?? attrs['BANDWIDTH'] ?? '') ?? 0;
        final codecs = (attrs['CODECS'] ?? '').split(',').map((c) => c.trim()).where((c) => c.isNotEmpty).toList();
        out.add(<String, dynamic>{
          'format_id': 'hls_${h ?? out.length}', 'url': streamUrl, 'ext': 'mp4',
          if (w != null && w > 0) 'width': w, if (h != null && h > 0) 'height': h,
          if ((double.tryParse(attrs['FRAME-RATE'] ?? '') ?? 0) > 0) 'fps': double.parse(attrs['FRAME-RATE']!).round(),
          if (bw > 0) 'tbr': bw / 1000.0,
          'vcodec': codecs.isNotEmpty ? codecs.first : 'avc1',
          'acodec': codecs.length > 1 ? codecs[1] : 'mp4a.40.2',
          'protocol': 'm3u8_native', 'http_headers': <String, String>{'User-Agent': userAgent},
        });
      }
    }
    return out;
  }

  static ({String? lang, String? acont}) parseAudioXtags(String url) {
    final raw = Uri.tryParse(url)?.queryParameters['xtags']?.trim() ?? '';
    if (raw.isEmpty) return (lang: null, acont: null);
    final decoded = raw.contains('%') ? Uri.decodeComponent(raw) : raw;
    String? lang, acont;
    for (final seg in decoded.split(RegExp(r'[:&;]'))) {
      final eq = seg.indexOf('=');
      if (eq <= 0) continue;
      final k = seg.substring(0, eq).trim().toLowerCase();
      final v = seg.substring(eq + 1).trim();
      if (v.isEmpty) continue;
      if (k == 'lang') lang = v;
      if (k == 'acont') acont = v.toLowerCase();
    }
    return (lang: lang, acont: acont);
  }

  static bool _isOriginalHlsName(String name) =>
      name.toLowerCase().contains('original') || name.contains('الأصلي');

  static Map<String, String> _parseHlsAttributes(String input) {
    final out = <String, String>{};
    var i = 0;
    while (i < input.length) {
      while (i < input.length && (input[i] == ',' || input[i] == ' ')) { i++; }
      final eq = input.indexOf('=', i);
      if (eq <= i) break;
      final key = input.substring(i, eq).trim().toUpperCase();
      i = eq + 1;
      String val;
      if (i < input.length && input[i] == '"') {
        final end = input.indexOf('"', ++i);
        val = end >= 0 ? input.substring(i, end) : input.substring(i);
        i = end >= 0 ? end + 1 : input.length;
      } else {
        final comma = input.indexOf(',', i);
        val = (comma >= 0 ? input.substring(i, comma) : input.substring(i)).trim();
        i = comma >= 0 ? comma + 1 : input.length;
      }
      if (key.isNotEmpty) out[key] = val;
    }
    return out;
  }

  static Map<String, String> _parseTranslationLanguageNames(Object? raw) {
    final names = <String, String>{};
    if (raw is! List) return names;
    for (final item in raw.whereType<Map>()) {
      final code = item['languageCode']?.toString().trim() ?? '';
      final name = _readTextObj(item['languageName']);
      if (code.isNotEmpty && name.isNotEmpty) { names[code] = name; names[code.toLowerCase()] = name; }
    }
    return names;
  }

  static String _readTextObj(Object? obj) {
    if (obj is! Map) return '';
    final simple = obj['simpleText']?.toString().trim() ?? '';
    if (simple.isNotEmpty) return simple;
    if (obj['runs'] is List) {
      return (obj['runs'] as List).whereType<Map>().map((r) => r['text']?.toString() ?? '').join().trim();
    }
    return '';
  }
}
