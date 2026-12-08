import 'dart:convert';
import 'dart:io';

import 'package:faqih_downloader_mobile/core/i18n/translator.dart';
import 'package:faqih_downloader_mobile/core/models/audio_track.dart';
import 'package:faqih_downloader_mobile/core/models/subtitle_track.dart';
import 'package:faqih_downloader_mobile/features/media_sheet/media_track_selectors.dart';
import 'package:faqih_downloader_mobile/services/coordinator/download_job_models.dart';
import 'package:faqih_downloader_mobile/services/media/format_ranker.dart';
import 'package:faqih_downloader_mobile/services/media/youtube_innertube_extractor.dart';
import 'package:faqih_downloader_mobile/services/media/youtube_track_enrichment.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _RealHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<T> runWithRealHttp<T>(Future<T> Function() fn) =>
      HttpOverrides.runZoned(
        fn,
        createHttpClient: (ctx) => _RealHttpOverrides().createHttpClient(ctx),
      );

  group('Batch 22 YouTube dubbing & translated subtitles', () {
    test('1) HLS manifest parsing & InnerTube HLS dubbing merge (skips HLS when adaptive already multi-lang)', () async {
      const sampleManifest = '''
#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud_234",NAME="Arabic (auto-dubbed)",LANGUAGE="ar",DEFAULT=YES,URI="https://manifest.example.com/audio_ar.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud_234",NAME="French",LANGUAGE="fr",DEFAULT=NO,URI="https://manifest.example.com/audio_fr.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud_234",NAME="English, Original",LANGUAGE="en",DEFAULT=NO,URI="https://manifest.example.com/audio_en.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1280x720,FRAME-RATE=30.000,CODECS="avc1.64001f,mp4a.40.2",AUDIO="aud_234"
https://manifest.example.com/video_720.m3u8
''';

      final parsedHls = YouTubeTrackEnrichment.parseHlsMasterManifest(
        sampleManifest,
        userAgent: 'TestUA/1.0',
        includeVideo: true,
      );
      final hlsAudio = parsedHls.where((f) => f['vcodec'] == 'none').toList();
      expect(hlsAudio.length, 3);
      expect(hlsAudio.firstWhere((f) => f['language'] == 'en')['is_original'], isTrue);
      expect(hlsAudio.firstWhere((f) => f['language'] == 'ar')['is_original'], isFalse);
      expect(hlsAudio.firstWhere((f) => f['language'] == 'fr')['format_id'], 'aud_234_fr');
      expect(parsedHls.any((f) => f['height'] == 720 && f['protocol'] == 'm3u8_native'), isTrue);

      await runWithRealHttp(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        var hlsHits = 0;
        var multiLangAdaptive = false;
        Map<String, dynamic>? capturedPostBody;

        server.listen((req) async {
          if (req.uri.path == '/master.m3u8') {
            hlsHits++;
            req.response.headers.contentType = ContentType('application', 'vnd.apple.mpegurl');
            req.response.write(sampleManifest);
            await req.response.close();
            return;
          }
          final bodyStr = await utf8.decodeStream(req);
          capturedPostBody = Map<String, dynamic>.from(jsonDecode(bodyStr) as Map);
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode(<String, dynamic>{
            'playabilityStatus': <String, dynamic>{'status': 'OK'},
            'videoDetails': <String, dynamic>{'videoId': 'dQw4w9WgXcQ', 'title': 'Dubbed YT'},
            'streamingData': <String, dynamic>{
              'hlsManifestUrl': 'http://127.0.0.1:${server.port}/master.m3u8',
              'adaptiveFormats': <Map<String, dynamic>>[
                <String, dynamic>{
                  'itag': 137,
                  'url': 'https://cdn.example.com/v1080.mp4',
                  'mimeType': 'video/mp4; codecs="avc1.640028"',
                  'height': 1080,
                  'bitrate': 2500000,
                },
                <String, dynamic>{
                  'itag': 140,
                  'url': 'https://cdn.example.com/en_orig.m4a',
                  'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
                  'bitrate': 128000,
                  'audioTrack': <String, dynamic>{
                    'id': 'en.4',
                    'displayName': 'English original',
                    'audioIsDefault': true,
                  },
                },
                if (multiLangAdaptive)
                  <String, dynamic>{
                    'itag': 140,
                    'url': 'https://cdn.example.com/ar_dub.m4a',
                    'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
                    'bitrate': 128000,
                    'audioTrack': <String, dynamic>{
                      'id': 'ar.3',
                      'displayName': 'Arabic',
                      'audioIsDefault': false,
                    },
                  },
              ],
            },
          }));
          await req.response.close();
        });

        final extractor = YouTubeInnerTubeExtractor(
          endpoint: Uri.parse('http://127.0.0.1:${server.port}/youtubei/v1/player'),
        );

        // Case A: adaptive has only 1 audio language -> fetches HLS and merges ar + fr
        final info = await extractor.extract('https://www.youtube.com/watch?v=dQw4w9WgXcQ');
        expect(info, isNotNull);
        expect(hlsHits, 1);
        expect(capturedPostBody?['playbackContext']?['contentPlaybackContext']?['html5Preference'], 'HTML5_PREF_WANTS');
        expect(capturedPostBody?['context']?['client']?['userAgent'], isNotEmpty);

        final en = info!.audioTracks.firstWhere((t) => t.language == 'en');
        final ar = info.audioTracks.firstWhere((t) => t.language == 'ar');
        final fr = info.audioTracks.firstWhere((t) => t.language == 'fr');
        expect(en.isOriginal, isTrue);
        expect(en.url, 'https://cdn.example.com/en_orig.m4a'); // direct HTTPS beats HLS
        expect(ar.isOriginal, isFalse);
        expect(ar.url, 'https://manifest.example.com/audio_ar.m3u8');
        expect(fr.isOriginal, isFalse);

        // Case B: adaptive already has >1 audio language -> skips HLS fetch (0 hits)
        multiLangAdaptive = true;
        final info2 = await extractor.extract('https://www.youtube.com/watch?v=dQw4w9WgXcQ');
        expect(info2, isNotNull);
        expect(hlsHits, 1);
      });
    });

    test('2) parseAudioXtags & Arabic original detection when audioTrack is absent', () {
      const urlArDub =
          'https://rr1.googlevideo.com/videoplayback?itag=140&xtags=acont%3Ddubbed-auto%3Alang%3Dar&clen=1000';
      final parsed = YouTubeTrackEnrichment.parseAudioXtags(urlArDub);
      expect(parsed.lang, 'ar');
      expect(parsed.acont, 'dubbed-auto');

      final extractor = YouTubeInnerTubeExtractor();
      final info = extractor.parsePlayerResponse(
        <String, dynamic>{
          'playabilityStatus': <String, dynamic>{'status': 'OK'},
          'videoDetails': <String, dynamic>{'videoId': 'xtag1', 'title': 'Xtags Video'},
          'streamingData': <String, dynamic>{
            'adaptiveFormats': <Map<String, dynamic>>[
              <String, dynamic>{
                'itag': 137,
                'url': 'https://cdn.example.com/v1080.mp4',
                'mimeType': 'video/mp4; codecs="avc1.640028"',
                'height': 1080,
              },
              <String, dynamic>{
                'itag': 140,
                'url': urlArDub,
                'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
                'bitrate': 128000,
                'audioTrack': <String, dynamic>{
                  'id': '',
                  'displayName': 'العربية',
                  'audioIsDefault': true,
                },
              },
              <String, dynamic>{
                'itag': 140,
                'url': 'https://rr1.googlevideo.com/videoplayback?itag=140&xtags=acont=original:lang=en',
                'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
                'bitrate': 128000,
                'audioTrack': <String, dynamic>{
                  'id': 'en.4',
                  'displayName': 'الإنجليزية (الأصلي)',
                  'audioIsDefault': false,
                },
              },
            ],
          },
        },
        'xtag1',
      );
      expect(info, isNotNull);
      final en = info!.audioTracks.firstWhere((t) => t.language == 'en');
      final ar = info.audioTracks.firstWhere((t) => t.language == 'ar');
      expect(en.isOriginal, isTrue);
      expect(ar.isOriginal, isFalse);
    });

    test('3) FormatRanker.rankAudioTracks retains yt-dlp HLS audio tracks with unknown/null acodec', () {
      const ranker = FormatRanker();
      final info = ranker.parse(<String, dynamic>{
        'id': 'hls_ytdlp',
        'title': 'HLS Dubbed',
        'formats': <Map<String, dynamic>>[
          <String, dynamic>{
            'format_id': '137',
            'ext': 'mp4',
            'height': 1080,
            'vcodec': 'avc1.640028',
            'acodec': 'none',
            'url': 'https://cdn.example.com/v.mp4',
          },
          <String, dynamic>{
            'format_id': '234-0',
            'ext': 'mp4',
            'vcodec': 'none',
            'acodec': null,
            'resolution': 'audio only',
            'audio_ext': 'mp4',
            'protocol': 'm3u8_native',
            'language': 'ar',
            'format_note': 'Arabic dubbed',
            'url': 'https://manifest.example.com/ar.m3u8',
          },
          <String, dynamic>{
            'format_id': '234-1',
            'ext': 'webm',
            'vcodec': 'none',
            'acodec': 'unknown',
            'resolution': 'audio only',
            'language': 'en',
            'is_original': true,
            'format_note': 'English original',
            'url': 'https://manifest.example.com/en.m3u8',
          },
        ],
      });

      expect(info.audioTracks.length, 2);
      final en = info.audioTracks.firstWhere((t) => t.language == 'en');
      final ar = info.audioTracks.firstWhere((t) => t.language == 'ar');
      expect(en.isOriginal, isTrue);
      expect(en.codec, 'opus');
      expect(ar.isOriginal, isFalse);
      expect(ar.codec, 'mp4a.40.2');
    });

    test('4) Auto-translated captions preserve signed params, replace fmt=srv3, avoid source lang, and deduplicate colliding subIds', () {
      const rawSignedUrl =
          'https://www.youtube.com/api/timedtext?v=abc123&signature=AB%2Bcd%3D%3D&sparams=caps%2Cv&lang=en&fmt=srv3&tlang=fr';
      final normalizedAr = YouTubeTrackEnrichment.normalizeTimedTextUrl(
        rawSignedUrl,
        tlang: 'ar',
      );
      expect(normalizedAr, contains('signature=AB%2Bcd%3D%3D'));
      expect(normalizedAr, contains('sparams=caps%2Cv'));
      expect(normalizedAr, contains('fmt=vtt'));
      expect(normalizedAr, contains('tlang=ar'));
      expect(normalizedAr.contains('fmt=srv3'), isFalse);
      expect(normalizedAr.contains('tlang=fr'), isFalse);

      // InnerTube with isTranslatable=true + manual en + manual fr -> synthesizes ar etc., skips en & fr
      final extractor = YouTubeInnerTubeExtractor();
      final ytInfo = extractor.parsePlayerResponse(
        <String, dynamic>{
          'playabilityStatus': <String, dynamic>{'status': 'OK'},
          'videoDetails': <String, dynamic>{'videoId': 'sub1', 'title': 'Captioned'},
          'streamingData': <String, dynamic>{
            'formats': <Map<String, dynamic>>[
              <String, dynamic>{
                'itag': 22,
                'url': 'https://cdn.example.com/720.mp4',
                'mimeType': 'video/mp4; codecs="avc1.64001F, mp4a.40.2"',
                'height': 720,
              },
            ],
          },
          'captions': <String, dynamic>{
            'playerCaptionsTracklistRenderer': <String, dynamic>{
              'captionTracks': <Map<String, dynamic>>[
                <String, dynamic>{
                  'baseUrl': 'https://www.youtube.com/api/timedtext?v=sub1&signature=XYZ%2F1&lang=en&fmt=srv3',
                  'languageCode': 'en',
                  'isTranslatable': true,
                  'name': <String, dynamic>{'simpleText': 'English'},
                },
                <String, dynamic>{
                  'baseUrl': 'https://www.youtube.com/api/timedtext?v=sub1&lang=fr',
                  'languageCode': 'fr',
                  'isTranslatable': true,
                  'name': <String, dynamic>{'simpleText': 'French'},
                },
              ],
              'translationLanguages': <Map<String, dynamic>>[
                <String, dynamic>{
                  'languageCode': 'ar',
                  'languageName': <String, dynamic>{'simpleText': 'العربية'},
                },
              ],
            },
          },
        },
        'sub1',
      );
      expect(ytInfo, isNotNull);
      final subs = ytInfo!.subtitleTracks;
      expect(subs.any((s) => s.subId == 'sub_en' && !s.isAutoGenerated), isTrue);
      expect(subs.any((s) => s.subId == 'sub_fr' && !s.isAutoGenerated), isTrue);
      expect(subs.any((s) => s.subId == 'auto_en'), isFalse);
      expect(subs.any((s) => s.subId == 'auto_fr'), isFalse);
      final autoAr = subs.firstWhere((s) => s.subId == 'auto_ar');
      expect(autoAr.isAutoGenerated, isTrue);
      expect(autoAr.url, contains('tlang=ar'));
      expect(autoAr.url, contains('fmt=vtt'));
      expect(autoAr.url, contains('signature=XYZ%2F1'));
      expect(subs.map((s) => s.subId).toSet().length, subs.length);

      // yt-dlp fallback colliding keys (ar + ar-en, en + en-orig) -> unique subIds & synthesized ar if absent
      const ranker = FormatRanker();
      final ytdlpInfo = ranker.parse(<String, dynamic>{
        'id': 'sub_collide',
        'title': 'Colliding Keys',
        'formats': <Map<String, dynamic>>[
          <String, dynamic>{
            'format_id': '22',
            'ext': 'mp4',
            'height': 720,
            'vcodec': 'avc1',
            'acodec': 'mp4a.40.2',
            'url': 'https://cdn.example.com/v.mp4',
          },
        ],
        'subtitles': <String, Object?>{
          'en': <Map<String, Object?>>[
            <String, Object?>{'ext': 'vtt', 'url': 'https://www.youtube.com/api/timedtext?v=sub_collide&lang=en&fmt=srv3'},
          ],
          'en-orig': <Map<String, Object?>>[
            <String, Object?>{'ext': 'vtt', 'url': 'https://www.youtube.com/api/timedtext?v=sub_collide&lang=en'},
          ],
        },
        'automatic_captions': <String, Object?>{
          'ar': <Map<String, Object?>>[
            <String, Object?>{'ext': 'vtt', 'url': 'https://www.youtube.com/api/timedtext?v=sub_collide&lang=en&tlang=ar'},
          ],
          'ar-en': <Map<String, Object?>>[
            <String, Object?>{'ext': 'vtt', 'url': 'https://www.youtube.com/api/timedtext?v=sub_collide&lang=en&tlang=ar'},
          ],
        },
      });
      final ids = ytdlpInfo.subtitleTracks.map((s) => s.subId).toList();
      expect(ids.toSet().length, ids.length);
      expect(ids.where((id) => id == 'sub_en').length, 1);
      expect(ids.where((id) => id == 'auto_ar').length, 1);
    });

    testWidgets('5) MediaTrackSelectors renders dubbed audio & translated Arabic/English subtitles with unique keys', (tester) async {
      final translator = AppTranslator(initialLanguage: 'ar');
      AudioTrack? pickedAudio;
      SubtitleTrack? pickedSub;

      await tester.pumpWidget(
        MaterialApp(
          home: Directionality(
            textDirection: TextDirection.rtl,
            child: Scaffold(
              body: SingleChildScrollView(
                child: MediaTrackSelectors(
                  translator: translator,
                  audioTracks: const <AudioTrack>[
                    AudioTrack(trackId: 'en_orig', formatId: '140', language: 'en', label: 'English (Original)', url: 'https://a/en', isOriginal: true, bitrateKbps: 128),
                    AudioTrack(trackId: 'ar_dub', formatId: 'aud_ar', language: 'ar', label: 'Arabic (Dubbed)', url: 'https://a/ar', isOriginal: false, bitrateKbps: 128),
                    AudioTrack(trackId: 'ar_dub', formatId: 'aud_ar_dup', language: 'ar', label: 'Arabic (Dubbed)', url: 'https://a/ar2', isOriginal: false),
                  ],
                  selectedAudio: null,
                  onAudioSelected: (a) => pickedAudio = a,
                  subtitleTracks: const <SubtitleTrack>[
                    SubtitleTrack(subId: 'auto_fr', language: 'fr', label: 'French (Auto)', url: 'https://s/fr', isAutoGenerated: true),
                    SubtitleTrack(subId: 'sub_en', language: 'en', label: 'English', url: 'https://s/en', isAutoGenerated: false),
                    SubtitleTrack(subId: 'auto_ar', language: 'ar', label: 'Arabic (Auto)', url: 'https://s/ar', isAutoGenerated: true),
                    SubtitleTrack(subId: 'auto_ar', language: 'ar', label: 'Arabic (Auto)', url: 'https://s/ar2', isAutoGenerated: true),
                  ],
                  selectedSubtitle: null,
                  subtitleMode: SubtitleMode.softMux,
                  audioOnly: false,
                  onSubtitleSelected: (s) => pickedSub = s,
                  onSubtitleModeChanged: (_) {},
                ),
              ),
            ),
          ),
        ),
      );

      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('audio_track_en_orig')), findsOneWidget);
      expect(find.byKey(const Key('audio_track_ar_dub')), findsOneWidget);
      expect(find.byKey(const Key('sub_track_auto_ar')), findsOneWidget);
      expect(find.byKey(const Key('sub_track_sub_en')), findsOneWidget);
      expect(find.text('AR • تلقائية'), findsOneWidget);
      expect(find.text('EN • يدوية'), findsOneWidget);

      // Arabic chip is pinned before English and French
      final arDx = tester.getTopRight(find.byKey(const Key('sub_track_auto_ar'))).dx;
      final enDx = tester.getTopRight(find.byKey(const Key('sub_track_sub_en'))).dx;
      expect(arDx, greaterThan(enDx)); // RTL: first item sits further right

      await tester.tap(find.byKey(const Key('audio_track_ar_dub')));
      await tester.tap(find.byKey(const Key('sub_track_auto_ar')));
      await tester.pump();
      expect(pickedAudio?.language, 'ar');
      expect(pickedSub?.subId, 'auto_ar');
    });
  });
}
