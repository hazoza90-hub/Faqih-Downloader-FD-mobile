import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:faqih_downloader_mobile/core/models/download_chunk.dart';
import 'package:faqih_downloader_mobile/core/models/download_status.dart';
import 'package:faqih_downloader_mobile/core/models/video_format_option.dart';
import 'package:faqih_downloader_mobile/engine/chunk_worker.dart';
import 'package:faqih_downloader_mobile/engine/engine_callbacks.dart';
import 'package:faqih_downloader_mobile/engine/isolate_download_runner.dart';
import 'package:faqih_downloader_mobile/engine/token_bucket_rate_limiter.dart';
import 'package:faqih_downloader_mobile/platform/channel_names.dart';
import 'package:faqih_downloader_mobile/platform/media_store_channel.dart';
import 'package:faqih_downloader_mobile/platform/youtube_dl_channel.dart';
import 'package:faqih_downloader_mobile/services/coordinator/download_job_models.dart';
import 'package:faqih_downloader_mobile/services/coordinator/media_stream_acquirer.dart';
import 'package:faqih_downloader_mobile/services/coordinator/stream_download_coordinator.dart';
import 'package:faqih_downloader_mobile/services/coordinator/youtube_stream_refresher.dart';
import 'package:faqih_downloader_mobile/services/coordinator/ytdlp_stream_downloader.dart';
import 'package:faqih_downloader_mobile/services/media/format_ranker_helpers.dart';
import 'package:faqih_downloader_mobile/services/media/youtube_innertube_extractor.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _RealHttpOverrides extends HttpOverrides {}

class _RecoveryTestRunner extends IsolateDownloadRunner {
  _RecoveryTestRunner({
    required super.url,
    required super.destinationPath,
    super.headers,
    super.maxConnections,
    super.speedLimitBytesPerSec,
    super.callbacks,
    required this.onRun,
  });

  final Future<void> Function(_RecoveryTestRunner runner) onRun;
  final Completer<void> _done = Completer<void>();

  @override
  Future<void> get completion => _done.future;

  @override
  Future<void> start() async {
    try {
      await onRun(this);
    } finally {
      if (!_done.isCompleted) _done.complete();
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const ytdlMethod = MethodChannel(ChannelNames.youtubeDl);
  const ytdlEvents = EventChannel(ChannelNames.youtubeDlEvents);
  const mediaStoreMethod = MethodChannel(ChannelNames.mediaStore);
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('fd_b17_test_');
    messenger.setMockStreamHandler(ytdlEvents, MockStreamHandler.inline(onListen: (_, _) {}));
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(ytdlMethod, null);
    messenger.setMockMethodCallHandler(mediaStoreMethod, null);
    messenger.setMockStreamHandler(ytdlEvents, null);
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
  });

  Future<T> runWithRealHttp<T>(Future<T> Function() fn) =>
      HttpOverrides.runZoned(fn, createHttpClient: (ctx) => _RealHttpOverrides().createHttpClient(ctx));

  group('Batch 17 YouTube Turbo QuickJS recovery & progress reset', () {
    test('1) YouTubeInnerTubeExtractor uses ANDROID_VR 1.61.48 and supports 3 profiles with singleProfileOnly', () async {
      await runWithRealHttp(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        final seen = <({String? id, String? ver, String? ua, String? clientName, String? clientVer})>[];

        server.listen((req) async {
          final bodyMap = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
          final clientCtx = (bodyMap['context'] as Map<String, dynamic>)['client'] as Map<String, dynamic>;
          seen.add((
            id: req.headers.value('x-youtube-client-name'),
            ver: req.headers.value('x-youtube-client-version'),
            ua: req.headers.value(HttpHeaders.userAgentHeader),
            clientName: clientCtx['clientName']?.toString(),
            clientVer: clientCtx['clientVersion']?.toString(),
          ));
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode(<String, dynamic>{
            'playabilityStatus': <String, dynamic>{'status': 'OK'},
            'videoDetails': <String, dynamic>{'videoId': 'dQw4w9WgXcQ', 'title': 'VR 1.61'},
            'streamingData': <String, dynamic>{
              'formats': <Map<String, dynamic>>[
                <String, dynamic>{
                  'itag': 18,
                  'url': 'https://cdn.example.com/18.mp4',
                  'mimeType': 'video/mp4; codecs="avc1.42001E, mp4a.40.2"',
                  'height': 360,
                },
              ],
            },
          }));
          await req.response.close();
        });

        expect(YouTubeInnerTubeExtractor.profileCount, 3);
        final extractor = YouTubeInnerTubeExtractor(
          endpoint: Uri.parse('http://127.0.0.1:${server.port}/youtubei/v1/player'),
        );
        await extractor.extract('https://www.youtube.com/watch?v=dQw4w9WgXcQ');
        await extractor.extract(
          'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
          startProfileIndex: 1,
          singleProfileOnly: true,
        );
        await extractor.extract(
          'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
          startProfileIndex: 2,
          singleProfileOnly: true,
        );

        expect(seen.length, 3);
        expect(seen[0].id, '28');
        expect(seen[0].ver, '1.61.48');
        expect(seen[0].ua, contains('1.61.48'));
        expect(seen[0].clientName, 'ANDROID_VR');
        expect(seen[0].clientVer, '1.61.48');

        expect(seen[1].id, '5');
        expect(seen[1].ver, '20.10.4');
        expect(seen[1].clientName, 'IOS');

        expect(seen[2].id, '3');
        expect(seen[2].ver, '20.10.38');
        expect(seen[2].ua, contains('20.10.38'));
        expect(seen[2].clientName, 'ANDROID');
        expect(seen[2].clientVer, '20.10.38');
      });
    });

    test('2) YtDlpStreamDownloader tries default "" first, then android_vr,ios, then mweb,web with cookies', () async {
      final jobDir = p.join(tempDir.path, 'ytdlp_order');
      await Directory(jobDir).create(recursive: true);
      final attempts = <({Object? strategy, Object? cookie})>[];

      messenger.setMockMethodCallHandler(ytdlMethod, (call) async {
        if (call.method == 'downloadMedia') {
          final args = Map<Object?, Object?>.from(call.arguments as Map);
          final opts = Map<Object?, Object?>.from(args['options'] as Map);
          attempts.add((strategy: args['extractorArgs'], cookie: opts['--cookies']));
          if (attempts.length < 3) {
            return <String, Object?>{'exitCode': 1, 'stdout': '', 'stderr': '403'};
          }
          await File(p.join(jobDir, 'ytdlp_ok.mp4')).writeAsBytes(const <int>[1, 2, 3]);
          return <String, Object?>{'exitCode': 0, 'stdout': 'ok', 'stderr': ''};
        }
        return null;
      });

      final dl = YtDlpStreamDownloader(YoutubeDlChannel(methodChannel: ytdlMethod, eventChannel: ytdlEvents));
      await dl.download(
        request: const DownloadJobRequest(
          id: 'yt_order_17',
          url: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
          title: 'Order',
          cookiesFile: '/tmp/c.txt',
        ),
        jobDir: jobDir,
        formatOption: null,
        audioOption: null,
        isCancelled: () => false,
        setActiveProcessId: (_) {},
        setActivePhase: (_) {},
        onProgress: (_, _, _, _, _, _) {},
      );

      expect(attempts.map((a) => a.strategy).toList(), <Object?>[
        '',
        'youtube:player_client=android_vr,ios',
        'youtube:player_client=mweb,web',
      ]);
      expect(attempts.map((a) => a.cookie).toList(), <Object?>[null, null, '/tmp/c.txt']);
    });

    test('3) MediaStreamAcquirer recovers immediately via InnerTube IOS->ANDROID profiles without extractInfo', () async {
      await runWithRealHttp(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final seenClientIds = <String?>[];
        server.listen((req) async {
          final cid = req.headers.value('x-youtube-client-name');
          seenClientIds.add(cid);
          if (cid == '5') {
            req.response.statusCode = HttpStatus.forbidden;
            await req.response.close();
            return;
          }
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode(<String, dynamic>{
            'playabilityStatus': <String, dynamic>{'status': 'OK'},
            'videoDetails': <String, dynamic>{'videoId': 'dQw4w9WgXcQ', 'title': 'Android Solved'},
            'streamingData': <String, dynamic>{
              'adaptiveFormats': <Map<String, dynamic>>[
                <String, dynamic>{
                  'itag': 136,
                  'url': 'https://rr2.googlevideo.com/videoplayback?n=android_ok&itag=136',
                  'mimeType': 'video/mp4; codecs="avc1.4d401f"',
                  'height': 720,
                },
                <String, dynamic>{
                  'itag': 140,
                  'url': 'https://rr2.googlevideo.com/videoplayback?n=android_ok&itag=140',
                  'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
                },
              ],
            },
          }));
          await req.response.close();
        });

        final jobDir = p.join(tempDir.path, 'innertube_recover');
        await Directory(jobDir).create(recursive: true);

        var extractInfoCalls = 0;
        var downloadMediaCalls = 0;
        messenger.setMockMethodCallHandler(ytdlMethod, (call) async {
          if (call.method == 'extractInfo') extractInfoCalls++;
          if (call.method == 'downloadMedia') downloadMediaCalls++;
          return null;
        });

        final runnerUrls = <String>[];
        var resetCount = 0;
        final acquirer = MediaStreamAcquirer(
          youtubeDl: YoutubeDlChannel(methodChannel: ytdlMethod, eventChannel: ytdlEvents),
          innerTubeExtractor: YouTubeInnerTubeExtractor(
            endpoint: Uri.parse('http://127.0.0.1:${server.port}/player'),
          ),
          runnerFactory: ({
            required url,
            required destinationPath,
            headers = const <String, String>{},
            maxConnections = 8,
            speedLimitBytesPerSec = 0.0,
            callbacks,
          }) =>
              _RecoveryTestRunner(
                url: url,
                destinationPath: destinationPath,
                headers: headers,
                maxConnections: maxConnections,
                speedLimitBytesPerSec: speedLimitBytesPerSec,
                callbacks: callbacks,
                onRun: (r) async {
                  runnerUrls.add(r.url);
                  if (r.url.contains('vr-unsolved')) {
                    r.callbacks?.onError?.call(
                      StateError('HTTP 403'),
                      linkExpired: true,
                      httpStatus: 403,
                    );
                    return;
                  }
                  await File(r.destinationPath).writeAsBytes(const <int>[9, 8, 7], flush: true);
                  r.callbacks?.onComplete?.call(r.destinationPath, 3, 0.05);
                },
              ),
        );

        final res = await acquirer.acquireMedia(
          request: const DownloadJobRequest(
            id: 'innertube_rec_1',
            url: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
            title: 'InnerTube Recovery',
            selectedVideoFormat: VideoFormatOption(
              formatId: '136',
              resolutionLabel: '720p',
              height: 720,
              ext: 'mp4',
              vcodec: 'avc1.4d401f',
              videoUrl: 'https://rr1.googlevideo.com/videoplayback?n=vr-unsolved',
              audioUrl: 'https://rr1.googlevideo.com/videoplayback?n=vr-unsolved-aud',
            ),
          ),
          jobDir: jobDir,
          speedLimitBytesPerSec: 0,
          isCancelled: () => false,
          isPaused: () => false,
          setActiveRunner: (_) {},
          setActiveProcessId: (_) {},
          setActivePhase: (_) {},
          onResetProgress: () => resetCount++,
          onTurboProgress: (_, _) {},
          onYtDlpProgress: (_, _, _, _, _, _) {},
        );

        expect(seenClientIds, <String?>['5', '3']);
        expect(resetCount, 1);
        expect(extractInfoCalls, 0);
        expect(downloadMediaCalls, 0);
        expect(runnerUrls, <String>[
          'https://rr1.googlevideo.com/videoplayback?n=vr-unsolved',
          'https://rr2.googlevideo.com/videoplayback?n=android_ok&itag=136',
          'https://rr2.googlevideo.com/videoplayback?n=android_ok&itag=140',
        ]);
        expect(File(res.videoPath).existsSync(), isTrue);
        expect(res.audioPath, isNotNull);
      });
    });

    test('4) MediaStreamAcquirer goes straight to YtDlpStreamDownloader without extractInfo when all InnerTube profiles fail', () async {
      await runWithRealHttp(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final seenClientIds = <String?>[];
        server.listen((req) async {
          seenClientIds.add(req.headers.value('x-youtube-client-name'));
          req.response.statusCode = HttpStatus.forbidden;
          await req.response.close();
        });

        final jobDir = p.join(tempDir.path, 'direct_ytdlp_fallback');
        await Directory(jobDir).create(recursive: true);

        var extractInfoCalls = 0;
        var downloadMediaCalls = 0;
        messenger.setMockMethodCallHandler(ytdlMethod, (call) async {
          if (call.method == 'extractInfo') {
            extractInfoCalls++;
            return '';
          }
          if (call.method == 'downloadMedia') {
            downloadMediaCalls++;
            await File(p.join(jobDir, 'ytdlp_direct.mp4')).writeAsBytes(const <int>[1, 2, 3]);
            return <String, Object?>{'exitCode': 0, 'stdout': 'ok', 'stderr': ''};
          }
          return null;
        });

        final acquirer = MediaStreamAcquirer(
          youtubeDl: YoutubeDlChannel(methodChannel: ytdlMethod, eventChannel: ytdlEvents),
          innerTubeExtractor: YouTubeInnerTubeExtractor(
            endpoint: Uri.parse('http://127.0.0.1:${server.port}/player'),
          ),
          runnerFactory: ({
            required url,
            required destinationPath,
            headers = const <String, String>{},
            maxConnections = 8,
            speedLimitBytesPerSec = 0.0,
            callbacks,
          }) =>
              _RecoveryTestRunner(
                url: url,
                destinationPath: destinationPath,
                headers: headers,
                maxConnections: maxConnections,
                speedLimitBytesPerSec: speedLimitBytesPerSec,
                callbacks: callbacks,
                onRun: (r) async {
                  r.callbacks?.onError?.call(StateError('HTTP 403'), linkExpired: true, httpStatus: 403);
                },
              ),
        );

        final res = await acquirer.acquireMedia(
          request: const DownloadJobRequest(
            id: 'direct_fb_1',
            url: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
            title: 'Direct Fallback',
            selectedVideoFormat: VideoFormatOption(
              formatId: '22',
              resolutionLabel: '720p',
              height: 720,
              isProgressive: true,
              videoUrl: 'https://rr1.googlevideo.com/videoplayback?n=bad',
            ),
          ),
          jobDir: jobDir,
          speedLimitBytesPerSec: 0,
          isCancelled: () => false,
          isPaused: () => false,
          setActiveRunner: (_) {},
          setActiveProcessId: (_) {},
          setActivePhase: (_) {},
          onTurboProgress: (_, _) {},
          onYtDlpProgress: (_, _, _, _, _, _) {},
        );

        expect(seenClientIds, <String?>['5', '3']);
        expect(extractInfoCalls, 0);
        expect(downloadMediaCalls, 1);
        expect(res.videoPath, endsWith('ytdlp_direct.mp4'));
      });
    });

    test('5) StreamDownloadCoordinator clears 9.1MB stale progress and chunks when Turbo attempt fails', () async {
      messenger.setMockMethodCallHandler(mediaStoreMethod, (call) async {
        if (call.method == 'getAppWorkDir') return tempDir.path;
        if (call.method == 'exportToDownloads') {
          return <String, Object?>{
            'uri': 'content://media/external/downloads/999',
            'displayPath': 'Download/FaqihDownloader/Video/Recovered.mp4',
            'sizeBytes': 2048,
          };
        }
        return null;
      });
      messenger.setMockMethodCallHandler(ytdlMethod, (call) async {
        if (call.method == 'downloadMedia') {
          final args = Map<Object?, Object?>.from(call.arguments as Map);
          final opts = Map<Object?, Object?>.from(args['options'] as Map);
          final outTpl = opts['-o'].toString();
          final jobDir = p.dirname(outTpl);
          await Directory(jobDir).create(recursive: true);
          await File(p.join(jobDir, 'ytdlp_recovered.mp4')).writeAsBytes(List<int>.filled(2048, 3), flush: true);
          return <String, Object?>{'exitCode': 0, 'stdout': 'ok', 'stderr': ''};
        }
        return null;
      });

      final states = <DownloadJobState>[];
      final coord = StreamDownloadCoordinator(
        request: const DownloadJobRequest(
          id: 'coord_reset_17',
          url: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
          title: 'Recovered',
          selectedVideoFormat: VideoFormatOption(
            formatId: '22',
            resolutionLabel: '720p',
            height: 720,
            isProgressive: true,
            videoUrl: 'https://rr1.googlevideo.com/videoplayback?n=stale',
          ),
        ),
        youtubeDlChannel: YoutubeDlChannel(methodChannel: ytdlMethod, eventChannel: ytdlEvents),
        mediaStoreChannel: MediaStoreChannel(methodChannel: mediaStoreMethod),
        onStateChanged: states.add,
        runnerFactory: ({
          required url,
          required destinationPath,
          headers = const <String, String>{},
          maxConnections = 8,
          speedLimitBytesPerSec = 0.0,
          callbacks,
        }) =>
            _RecoveryTestRunner(
              url: url,
              destinationPath: destinationPath,
              headers: headers,
              maxConnections: maxConnections,
              speedLimitBytesPerSec: speedLimitBytesPerSec,
              callbacks: callbacks,
              onRun: (r) async {
                r.callbacks?.onProgress?.call(
                  EngineProgressSnapshot(
                    downloadedBytes: 9100000,
                    totalBytes: 50000000,
                    speedBytesPerSec: 1200000,
                    etaSeconds: 30,
                    activeWorkers: 6,
                    status: DownloadStatus.downloading,
                    chunks: const <DownloadChunk>[
                      DownloadChunk(chunkId: 0, startByte: 0, endByte: 9999999, downloadedBytes: 9100000, status: ChunkStatus.active),
                    ],
                  ),
                );
                r.callbacks?.onError?.call(StateError('HTTP 403'), linkExpired: true, httpStatus: 403);
              },
            ),
      );

      final result = await coord.start();
      expect(result.status, DownloadStatus.completed);

      final had9MbIdx = states.indexWhere((s) => s.downloadedBytes == 9100000 && s.chunks.isNotEmpty);
      expect(had9MbIdx, greaterThanOrEqualTo(0));
      final resetAfterIdx = states.indexWhere(
        (s) => s.phase == DownloadPhase.probing && s.downloadedBytes == 0 && s.chunks.isEmpty,
        had9MbIdx + 1,
      );
      expect(resetAfterIdx, greaterThan(had9MbIdx));
    });

    test('6) mergeHeaderMaps deduplicates case-insensitively and refreshed Turbo drops stale ANDROID_VR UA', () async {
      await runWithRealHttp(() async {
        final merged = mergeHeaderMaps(
          const <String, String>{'User-Agent': 'OldVR/1.0', 'Accept': '*/*'},
          const <String, String>{'user-agent': 'FreshUA/2.0'},
        );
        expect(merged.containsKey('User-Agent'), isFalse);
        expect(merged['user-agent'], 'FreshUA/2.0');
        expect(merged['Accept'], '*/*');

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) async {
          final cid = req.headers.value('x-youtube-client-name');
          if (cid == '5') {
            req.response.statusCode = HttpStatus.forbidden;
            await req.response.close();
            return;
          }
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode(<String, dynamic>{
            'playabilityStatus': <String, dynamic>{'status': 'OK'},
            'videoDetails': <String, dynamic>{'videoId': 'dQw4w9WgXcQ', 'title': 'Fresh Headers'},
            'streamingData': <String, dynamic>{
              'formats': <Map<String, dynamic>>[
                <String, dynamic>{
                  'itag': 22,
                  'url': 'https://rr2.googlevideo.com/videoplayback?n=fresh',
                  'mimeType': 'video/mp4; codecs="avc1.64001F, mp4a.40.2"',
                  'height': 720,
                },
              ],
            },
          }));
          await req.response.close();
        });

        final jobDir = p.join(tempDir.path, 'fresh_hdrs');
        await Directory(jobDir).create(recursive: true);

        final seenAttemptHeaders = <Map<String, String>>[];
        final acquirer = MediaStreamAcquirer(
          youtubeDl: YoutubeDlChannel(methodChannel: ytdlMethod, eventChannel: ytdlEvents),
          innerTubeExtractor: YouTubeInnerTubeExtractor(
            endpoint: Uri.parse('http://127.0.0.1:${server.port}/player'),
          ),
          runnerFactory: ({
            required url,
            required destinationPath,
            headers = const <String, String>{},
            maxConnections = 8,
            speedLimitBytesPerSec = 0.0,
            callbacks,
          }) =>
              _RecoveryTestRunner(
                url: url,
                destinationPath: destinationPath,
                headers: headers,
                maxConnections: maxConnections,
                speedLimitBytesPerSec: speedLimitBytesPerSec,
                callbacks: callbacks,
                onRun: (r) async {
                  seenAttemptHeaders.add(r.headers);
                  if (seenAttemptHeaders.length == 1) {
                    r.callbacks?.onError?.call(StateError('HTTP 403'), linkExpired: true, httpStatus: 403);
                    return;
                  }
                  await File(r.destinationPath).writeAsBytes(const <int>[1, 2, 3], flush: true);
                  r.callbacks?.onComplete?.call(r.destinationPath, 3, 0.02);
                },
              ),
        );

        await acquirer.acquireMedia(
          request: const DownloadJobRequest(
            id: 'fresh_hdrs_1',
            url: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
            title: 'Header Isolation',
            headers: <String, String>{
              'User-Agent': YouTubeInnerTubeExtractor.androidVrUserAgent,
              'X-Custom-VR': 'old',
            },
            selectedVideoFormat: VideoFormatOption(
              formatId: '22',
              resolutionLabel: '720p',
              height: 720,
              isProgressive: true,
              videoUrl: 'https://rr1.googlevideo.com/videoplayback?n=stale',
            ),
          ),
          jobDir: jobDir,
          speedLimitBytesPerSec: 0,
          isCancelled: () => false,
          isPaused: () => false,
          setActiveRunner: (_) {},
          setActiveProcessId: (_) {},
          setActivePhase: (_) {},
          onTurboProgress: (_, _) {},
          onYtDlpProgress: (_, _, _, _, _, _) {},
        );

        expect(seenAttemptHeaders.length, 2);
        expect(seenAttemptHeaders[0]['User-Agent'], contains('youtube.vr.oculus'));
        expect(seenAttemptHeaders[1]['User-Agent'], YouTubeInnerTubeExtractor.androidUserAgent);
        expect(seenAttemptHeaders[1].containsKey('X-Custom-VR'), isFalse);
      });
    });

    test('7) YouTubeStreamRefresher tries cookiesFile: null first and uses cookies only after failure', () async {
      final seenCookies = <String?>[];
      final seenArgs = <String?>[];
      var failFirst = false;

      messenger.setMockMethodCallHandler(ytdlMethod, (call) async {
        if (call.method == 'extractInfo') {
          final args = Map<Object?, Object?>.from(call.arguments as Map);
          seenCookies.add(args['cookiesFile']?.toString());
          seenArgs.add(args['extractorArgs']?.toString());
          if (failFirst && seenCookies.length == 1) {
            return '';
          }
          return jsonEncode(<String, dynamic>{
            'id': 'dQw4w9WgXcQ',
            'title': 'Cookie Policy',
            'formats': <Map<String, dynamic>>[
              <String, dynamic>{
                'format_id': '22',
                'url': 'https://rr2.googlevideo.com/videoplayback?n=ok',
                'ext': 'mp4',
                'vcodec': 'avc1.64001F',
                'acodec': 'mp4a.40.2',
                'height': 720,
              },
            ],
          });
        }
        return null;
      });

      final refresher = YouTubeStreamRefresher(
        youtubeDl: YoutubeDlChannel(methodChannel: ytdlMethod, eventChannel: ytdlEvents),
      );
      const reqWithCookies = DownloadJobRequest(
        id: 'ck_pol',
        url: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
        title: 'Cookie Test',
        cookiesFile: '/tmp/yt_cookies.txt',
      );
      const origFmt = VideoFormatOption(formatId: '22', resolutionLabel: '720p', height: 720, isProgressive: true);

      final pass1 = await refresher.refreshViaYtDlp(
        request: reqWithCookies,
        originalFmt: origFmt,
        originalAudio: null,
        isCancelled: () => false,
        setActiveProcessId: (_) {},
      );
      expect(pass1, isNotNull);
      expect(seenCookies, <String?>[null]);
      expect(seenArgs, <String?>['']);

      seenCookies.clear();
      seenArgs.clear();
      failFirst = true;
      final pass2 = await refresher.refreshViaYtDlp(
        request: reqWithCookies,
        originalFmt: origFmt,
        originalAudio: null,
        isCancelled: () => false,
        setActiveProcessId: (_) {},
      );
      expect(pass2, isNotNull);
      expect(seenCookies, <String?>[null, '/tmp/yt_cookies.txt']);
      expect(seenArgs, <String?>['', '']);
    });

    test('8) ChunkWorker fails fast after 2 consecutive zero-progress timeouts on googlevideo.com', () async {
      await runWithRealHttp(() async {
        final openSockets = <Socket>[];
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() async {
          for (final s in openSockets) {
            try {
              s.destroy();
            } catch (_) {}
          }
          await server.close(force: true);
        });

        var reqCount = 0;
        server.listen((req) async {
          reqCount++;
          final sock = await req.response.detachSocket(writeHeaders: false);
          openSockets.add(sock);
          sock.add(utf8.encode(
            'HTTP/1.1 206 Partial Content\r\n'
            'Content-Type: application/octet-stream\r\n'
            'Content-Range: bytes 0-1023/1024\r\n'
            'Content-Length: 1024\r\n\r\n',
          ));
          await sock.flush();
        });

        final client = HttpClient()
          ..connectionFactory = (uri, proxyHost, proxyPort) =>
              Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        addTearDown(() => client.close(force: true));

        var chunk = DownloadChunk(
          chunkId: 0,
          startByte: 0,
          endByte: 1023,
          partFilepath: p.join(tempDir.path, 'gv_hang.part_0'),
        );

        await expectLater(
          ChunkWorker().run(
            httpClient: client,
            url: 'http://rr1.googlevideo.com/videoplayback?id=hang',
            headers: const <String, String>{},
            supportsRanges: true,
            readChunk: () => chunk,
            updateChunk: (fn) => chunk = fn(chunk),
            rateLimiter: TokenBucketRateLimiter(bytesPerSec: 0),
            onBytesWritten: (_) {},
            isPaused: () => false,
            isCancelled: () => false,
            registerAborter: (_) {},
            unregisterAborter: (_) {},
            stallTimeout: const Duration(milliseconds: 200),
            maxRetries: 4,
          ),
          throwsA(isA<ChunkWorkerException>()),
        );

        expect(reqCount, 2);
      });
    });
  });
}
