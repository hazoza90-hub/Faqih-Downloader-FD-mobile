import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:faqih_downloader_mobile/app/app_controller.dart';
import 'package:faqih_downloader_mobile/app/vault_storage_actions.dart';
import 'package:faqih_downloader_mobile/core/config/settings_repository.dart';
import 'package:faqih_downloader_mobile/core/i18n/translator.dart';
import 'package:faqih_downloader_mobile/core/models/video_format_option.dart';
import 'package:faqih_downloader_mobile/engine/http_connection_helper.dart';
import 'package:faqih_downloader_mobile/engine/server_prober.dart';
import 'package:faqih_downloader_mobile/platform/channel_names.dart';
import 'package:faqih_downloader_mobile/platform/youtube_dl_channel.dart';
import 'package:faqih_downloader_mobile/services/coordinator/download_job_models.dart';
import 'package:faqih_downloader_mobile/services/coordinator/ytdlp_stream_downloader.dart';
import 'package:faqih_downloader_mobile/services/history/history_manager.dart';
import 'package:faqih_downloader_mobile/services/history/history_storage.dart';
import 'package:faqih_downloader_mobile/services/media/youtube_innertube_extractor.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

class _RealHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const ytdlMethod = MethodChannel(ChannelNames.youtubeDl);
  const ytdlEvents = EventChannel(ChannelNames.youtubeDlEvents);
  const fgMethod = MethodChannel(ChannelNames.foregroundService);
  const fgEvents = EventChannel(ChannelNames.serviceEvents);
  const mediaMethod = MethodChannel(ChannelNames.mediaStore);
  const shareMethod = MethodChannel(ChannelNames.shareIntent);
  const shareEvents = EventChannel(ChannelNames.shareEvents);
  const floatingMethod = MethodChannel(ChannelNames.floatingCapture);
  const bgMethod = MethodChannel(ChannelNames.backgroundCapture);

  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory tempDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tempDir = await Directory.systemTemp.createTemp('fd_b20_test_');
    messenger.setMockStreamHandler(ytdlEvents, MockStreamHandler.inline(onListen: (_, _) {}));
    messenger.setMockStreamHandler(fgEvents, MockStreamHandler.inline(onListen: (_, _) {}));
    messenger.setMockStreamHandler(shareEvents, MockStreamHandler.inline(onListen: (_, _) {}));
    messenger.setMockMethodCallHandler(fgMethod, (_) async => true);
    messenger.setMockMethodCallHandler(mediaMethod, (call) async {
      if (call.method == 'getAppWorkDir') return tempDir.path;
      return true;
    });
    messenger.setMockMethodCallHandler(shareMethod, (_) async => null);
    messenger.setMockMethodCallHandler(floatingMethod, (_) async => false);
    messenger.setMockMethodCallHandler(bgMethod, (_) async => false);
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(ytdlMethod, null);
    messenger.setMockStreamHandler(ytdlEvents, null);
    messenger.setMockMethodCallHandler(fgMethod, null);
    messenger.setMockStreamHandler(fgEvents, null);
    messenger.setMockMethodCallHandler(mediaMethod, null);
    messenger.setMockMethodCallHandler(shareMethod, null);
    messenger.setMockStreamHandler(shareEvents, null);
    messenger.setMockMethodCallHandler(floatingMethod, null);
    messenger.setMockMethodCallHandler(bgMethod, null);
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
  });

  Future<T> runWithRealHttp<T>(Future<T> Function() fn) =>
      HttpOverrides.runZoned(fn, createHttpClient: (ctx) => _RealHttpOverrides().createHttpClient(ctx));

  group('Batch 20 YouTube 2026 clients, preflight & fallback', () {
    test('1) YouTubeInnerTubeExtractor cascades VISIONOS (101) -> IOS_PRODUCER (92) -> ANDROID_VR (28)', () async {
      await runWithRealHttp(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final attempts = <({String? id, String? ver, String? ua, String? name, String? bodyVer})>[];

        server.listen((req) async {
          final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
          final c = (body['context'] as Map<String, dynamic>)['client'] as Map<String, dynamic>;
          attempts.add((
            id: req.headers.value('x-youtube-client-name'),
            ver: req.headers.value('x-youtube-client-version'),
            ua: req.headers.value(HttpHeaders.userAgentHeader),
            name: c['clientName']?.toString(),
            bodyVer: c['clientVersion']?.toString(),
          ));
          if (attempts.length < 3) {
            req.response.statusCode = HttpStatus.forbidden;
            await req.response.close();
            return;
          }
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode(<String, dynamic>{
            'playabilityStatus': <String, dynamic>{'status': 'OK'},
            'videoDetails': <String, dynamic>{'videoId': 'dQw4w9WgXcQ', 'title': 'VR Legacy'},
            'streamingData': <String, dynamic>{
              'formats': <Map<String, dynamic>>[
                <String, dynamic>{
                  'itag': 18,
                  'url': 'https://cdn.example.com/28.mp4',
                  'mimeType': 'video/mp4; codecs="avc1.42001E, mp4a.40.2"',
                  'height': 360,
                },
              ],
            },
          }));
          await req.response.close();
        });

        final extractor = YouTubeInnerTubeExtractor(
          endpoint: Uri.parse('http://127.0.0.1:${server.port}/youtubei/v1/player'),
        );
        final res = await extractor.extract('https://www.youtube.com/watch?v=dQw4w9WgXcQ');
        expect(res, isNotNull);
        expect(attempts.length, 3);

        expect(attempts[0].id, '101');
        expect(attempts[0].ver, '1.02');
        expect(attempts[0].ua, YouTubeInnerTubeExtractor.visionOsUserAgent);
        expect(attempts[0].name, 'VISIONOS');
        expect(attempts[0].bodyVer, '1.02');

        expect(attempts[1].id, '92');
        expect(attempts[1].ver, '0.147.945');
        expect(attempts[1].ua, YouTubeInnerTubeExtractor.iosProducerUserAgent);
        expect(attempts[1].name, 'IOS_PRODUCER');
        expect(attempts[1].bodyVer, '0.147.945');

        expect(attempts[2].id, '28');
        expect(attempts[2].ver, '1.61.48');
        expect(attempts[2].ua, YouTubeInnerTubeExtractor.androidVrUserAgent);
        expect(attempts[2].name, 'ANDROID_VR');
        expect(attempts[2].bodyVer, '1.61.48');
      });
    });

    test('2) ServerProber googlevideo preflight sends range=0-1023, flags 403 immediately, and strips redirect params', () async {
      await runWithRealHttp(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        var mode = '403';
        final seenQueries = <Map<String, String>>[];

        server.listen((req) async {
          seenQueries.add(req.uri.queryParameters);
          if (req.uri.path == '/redir') {
            req.response.statusCode = HttpStatus.movedTemporarily;
            req.response.headers.set(
              HttpHeaders.locationHeader,
              'http://rr9---sn.googlevideo.com/videoplayback?clen=55555&range=0-1023&rn=0&id=redir',
            );
            await req.response.close();
            return;
          }
          if (mode == '403') {
            req.response.statusCode = HttpStatus.forbidden;
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.contentType = ContentType.binary;
          req.response.headers.set('Content-Range', 'bytes 0-1023/55555');
          req.response.contentLength = 1024;
          req.response.add(List<int>.filled(1024, 9));
          await req.response.close();
        });

        final client = HttpClient()
          ..connectionFactory = (uri, proxyHost, proxyPort) =>
              Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        addTearDown(() => client.close(force: true));

        final expired = await ServerProber(httpClient: client).probe(
          'http://rr1---sn.googlevideo.com/videoplayback?clen=55555&id=bad',
        );
        expect(expired.linkExpired, isTrue);
        expect(expired.httpStatus, 403);
        expect(seenQueries.single['range'], '0-1023');
        expect(seenQueries.single['rn'], '0');

        mode = '206';
        seenQueries.clear();
        final ok = await ServerProber(httpClient: client).probe(
          'http://rr1---sn.googlevideo.com/redir?clen=55555&id=redir',
        );
        expect(ok.linkExpired, isFalse);
        expect(ok.httpStatus, 206);
        expect(ok.totalSize, 55555);
        expect(ok.supportsRanges, isTrue);
        expect(ok.finalUrl, 'http://rr9---sn.googlevideo.com/videoplayback?clen=55555&id=redir');
        expect(ok.finalUrl.contains('range='), isFalse);
        expect(ok.finalUrl.contains('rn='), isFalse);
      });
    });

    test('3) HttpConnectionHelper falls back cleanly when preferred-family connect fails', () async {
      await runWithRealHttp(() async {
        final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close());
        server.listen((sock) => sock.destroy());

        var rawCalls = 0;
        var fallbackCalls = 0;
        final task = await HttpConnectionHelper.connect(
          uri: Uri.parse('https://rr1---sn.googlevideo.com:${server.port}/videoplayback?ip=2001%3Adb8%3A%3A1'),
          proxyHost: null,
          proxyPort: null,
          connectionTimeout: const Duration(seconds: 2),
          preferredType: InternetAddressType.IPv6,
          lookupFn: (_, _) async => <InternetAddress>[InternetAddress('2001:db8::1')],
          rawStartConnect: (_, _) async {
            rawCalls++;
            return ConnectionTask.fromSocket<Socket>(
              Future<Socket>.delayed(
                const Duration(milliseconds: 5),
                () => throw const SocketException('IPv6 unreachable'),
              ),
              () {},
            );
          },
          fallbackConnect: (_, port, isHttps, timeout) async {
            fallbackCalls++;
            expect(isHttps, isTrue);
            return Socket.connect(InternetAddress.loopbackIPv4, server.port, timeout: timeout);
          },
        );

        final sock = await task.socket;
        sock.destroy();
        expect(rawCalls, 1);
        expect(fallbackCalls, 1);
      });
    });

    test('4) YtDlpStreamDownloader tries visionos,ios_producer first and buildSelector includes graceful tail', () async {
      final sel1440 = YtDlpStreamDownloader.buildSelector(
        const DownloadJobRequest(id: 'q1', url: 'https://youtube.com/watch?v=dQw4w9WgXcQ', title: '4K'),
        const VideoFormatOption(formatId: '313', resolutionLabel: '2160p', height: 2160, vcodec: 'vp9'),
        null,
        strictHeight: true,
      );
      expect(
        sel1440,
        endsWith('/bestvideo[height<=2160]+bestaudio/best[height<=2160]/best'),
      );
      expect(sel1440, contains('height>=1500'));

      final jobDir = p.join(tempDir.path, 'ytdlp_b20');
      await Directory(jobDir).create(recursive: true);
      final strategies = <Object?>[];
      final cookies = <Object?>[];
      messenger.setMockMethodCallHandler(ytdlMethod, (call) async {
        if (call.method == 'downloadMedia') {
          final args = Map<Object?, Object?>.from(call.arguments as Map);
          final opts = Map<Object?, Object?>.from(args['options'] as Map);
          strategies.add(args['extractorArgs']);
          cookies.add(opts['--cookies']);
          if (strategies.length < 3) {
            return <String, Object?>{'exitCode': 1, 'stdout': '', 'stderr': '403'};
          }
          await File(p.join(jobDir, 'ytdlp_v20.mp4')).writeAsBytes(const <int>[1, 2, 3]);
          return <String, Object?>{'exitCode': 0, 'stdout': 'ok', 'stderr': ''};
        }
        return null;
      });

      final dl = YtDlpStreamDownloader(YoutubeDlChannel(methodChannel: ytdlMethod, eventChannel: ytdlEvents));
      await dl.download(
        request: const DownloadJobRequest(
          id: 'b20_dl',
          url: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
          title: 'B20',
          cookiesFile: '/tmp/ck20.txt',
        ),
        jobDir: jobDir,
        formatOption: null,
        audioOption: null,
        isCancelled: () => false,
        setActiveProcessId: (_) {},
        setActivePhase: (_) {},
        onProgress: (_, _, _, _, _, _) {},
      );

      expect(strategies, <Object?>[
        'youtube:player_client=visionos,ios_producer;player_skip=webpage,configs',
        '',
        'youtube:player_client=tv_samsung,web_embedded,mweb',
      ]);
      expect(cookies, <Object?>[null, null, '/tmp/ck20.txt']);
    });

    test('5) AppController silently updates yt-dlp in background when version < 2026.11', () async {
      expect(VaultStorageActions.isYtdlpVersionOlderThan('2025.04.26'), isTrue);
      expect(VaultStorageActions.isYtdlpVersionOlderThan('2026.10.21'), isTrue);
      expect(VaultStorageActions.isYtdlpVersionOlderThan('unknown'), isTrue);
      expect(VaultStorageActions.isYtdlpVersionOlderThan('2026.11.23'), isFalse);
      expect(VaultStorageActions.isYtdlpVersionOlderThan('2027.01.01'), isFalse);

      var updateCalls = 0;
      final updateDone = Completer<void>();
      messenger.setMockMethodCallHandler(ytdlMethod, (call) async {
        if (call.method == 'initialize') {
          return <String, Object?>{
            'initialized': true,
            'ytdlpVersion': '2025.04.26',
            'ffmpegReady': true,
          };
        }
        if (call.method == 'updateYoutubeDL') {
          updateCalls++;
          if (!updateDone.isCompleted) updateDone.complete();
          return <String, Object?>{'status': 'DONE', 'ytdlpVersion': '2026.11.23'};
        }
        return null;
      });

      final repo = await SettingsRepository.create();
      final history = DownloadHistoryManager(
        storage: HistoryStorage(p.join(tempDir.path, 'hist.json')),
      );
      final ctrl = AppController(
        translator: AppTranslator(initialLanguage: 'en', repository: repo),
        settingsRepository: repo,
        historyManager: history,
        youtubeDlChannel: YoutubeDlChannel(methodChannel: ytdlMethod, eventChannel: ytdlEvents),
        autoInitNative: true,
      );
      addTearDown(ctrl.dispose);

      await ctrl.initialize();
      await updateDone.future.timeout(const Duration(seconds: 2));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(updateCalls, 1);
      expect(ctrl.ytdlpVersion, '2026.11.23');
    });
  });
}
