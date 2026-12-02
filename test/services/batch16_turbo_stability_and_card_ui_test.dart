import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:faqih_downloader_mobile/core/i18n/translator.dart';
import 'package:faqih_downloader_mobile/core/models/download_chunk.dart';
import 'package:faqih_downloader_mobile/core/models/download_status.dart';
import 'package:faqih_downloader_mobile/engine/chunk_worker.dart';
import 'package:faqih_downloader_mobile/engine/engine_callbacks.dart';
import 'package:faqih_downloader_mobile/engine/googlevideo_window_helper.dart';
import 'package:faqih_downloader_mobile/engine/isolate_download_runner.dart';
import 'package:faqih_downloader_mobile/engine/token_bucket_rate_limiter.dart';
import 'package:faqih_downloader_mobile/engine/turbo_download_engine.dart';
import 'package:faqih_downloader_mobile/features/home/chunk_segmented_bar.dart';
import 'package:faqih_downloader_mobile/features/home/download_job_card.dart';
import 'package:faqih_downloader_mobile/platform/channel_names.dart';
import 'package:faqih_downloader_mobile/platform/media_store_channel.dart';
import 'package:faqih_downloader_mobile/services/coordinator/download_job_models.dart';
import 'package:faqih_downloader_mobile/services/coordinator/stream_download_coordinator.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _RealHttpOverrides extends HttpOverrides {}

class _EmitChunksRunner extends IsolateDownloadRunner {
  _EmitChunksRunner({
    required super.url,
    required super.destinationPath,
    super.headers,
    super.maxConnections,
    super.speedLimitBytesPerSec,
    super.callbacks,
    required this.emittedChunks,
  });

  final List<DownloadChunk> emittedChunks;
  final Completer<void> _done = Completer<void>();

  @override
  Future<void> get completion => _done.future;

  @override
  Future<void> start() async {
    try {
      callbacks?.onProgress?.call(
        EngineProgressSnapshot(
          downloadedBytes: 512,
          totalBytes: 1024,
          speedBytesPerSec: 128000,
          etaSeconds: 4,
          activeWorkers: 2,
          status: DownloadStatus.downloading,
          chunks: emittedChunks,
        ),
      );
      await File(destinationPath).parent.create(recursive: true);
      await File(destinationPath).writeAsBytes(List<int>.filled(1024, 7), flush: true);
      callbacks?.onComplete?.call(destinationPath, 1024, 0.01);
    } finally {
      if (!_done.isCompleted) _done.complete();
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const mediaStoreMethod = MethodChannel(ChannelNames.mediaStore);
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('fd_b16_test_');
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(mediaStoreMethod, null);
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
  });

  Future<T> runWithRealHttp<T>(Future<T> Function() fn) =>
      HttpOverrides.runZoned(fn, createHttpClient: (ctx) => _RealHttpOverrides().createHttpClient(ctx));

  group('Batch 16 turbo stability, chunks visualizer & card UI', () {
    test('1) GoogleVideoWindowHelper strips old range/rn, tracks adaptive window & redirects', () {
      const base = 'https://rr1---sn.googlevideo.com/videoplayback?range=0-99&rn=4&expire=123';
      expect(
        GoogleVideoWindowHelper.buildWindowUrl(base, 100, 200, reqNum: 0),
        'https://rr1---sn.googlevideo.com/videoplayback?expire=123&range=100-200&rn=0',
      );
      expect(
        GoogleVideoWindowHelper.buildWindowUrl(
          'https://rr1.googlevideo.com/videoplayback?id=1&rn=9&range=1-2',
          0,
          500,
          reqNum: 7,
        ),
        'https://rr1.googlevideo.com/videoplayback?id=1&range=0-500&rn=7',
      );
      expect(
        ChunkWorker.buildGoogleVideoWindowUrl('https://rr1.googlevideo.com/v?a=1', 5, 10, reqNum: 2),
        'https://rr1.googlevideo.com/v?a=1&range=5-10&rn=2',
      );

      final state = GoogleVideoWindowState('https://rr1.googlevideo.com/videoplayback?id=abc');
      expect(state.windowBytes, 2 * 1024 * 1024);
      final req0 = state.buildNextRequestUrl(0, 20 * 1024 * 1024);
      expect(req0, contains('range=0-2097151'));
      expect(req0, contains('rn=0'));

      state.recordRedirect(Uri.parse('https://rr5.googlevideo.com/videoplayback?id=abc&range=0-1&rn=0'), req0);
      final req1 = state.buildNextRequestUrl(2097152, 20 * 1024 * 1024);
      expect(req1, startsWith('https://rr5.googlevideo.com/videoplayback?id=abc'));
      expect(req1, contains('rn=1'));

      state.recordWindowSuccess(bytesRead: 2 * 1024 * 1024, elapsedMs: 1000);
      expect(state.windowBytes, 4 * 1024 * 1024);
      state.recordWindowSuccess(bytesRead: 4 * 1024 * 1024, elapsedMs: 1000);
      expect(state.windowBytes, 6 * 1024 * 1024);
      state.recordWindowSuccess(bytesRead: 100 * 1024, elapsedMs: 1000);
      expect(state.windowBytes, 1572864);

      state.resetBaseUrl();
      expect(state.activeBaseUrl, 'https://rr1.googlevideo.com/videoplayback?id=abc');
    });

    test('2) ChunkWorker resets retries on progress across >maxRetries socket cuts', () async {
      await runWithRealHttp(() async {
        final payload = List<int>.generate(512, (i) => (i * 7 + 3) & 0xff);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        var reqCount = 0;

        server.listen((req) async {
          reqCount++;
          final rangeHeader = req.headers.value(HttpHeaders.rangeHeader) ?? 'bytes=0-511';
          final start = int.parse(rangeHeader.substring(6).split('-').first);
          final endSlice = math.min(start + 64, payload.length);
          final sock = await req.response.detachSocket(writeHeaders: false);
          sock.add(utf8.encode(
            'HTTP/1.1 206 Partial Content\r\n'
            'Content-Type: application/octet-stream\r\n'
            'Content-Range: bytes $start-${payload.length - 1}/${payload.length}\r\n'
            'Content-Length: ${payload.length - start}\r\n'
            'Connection: close\r\n\r\n',
          ));
          sock.add(payload.sublist(start, endSlice));
          await sock.flush();
          sock.destroy();
        });

        final partPath = p.join(tempDir.path, 'cut.part_0');
        var chunk = DownloadChunk(
          chunkId: 0,
          startByte: 0,
          endByte: payload.length - 1,
          partFilepath: partPath,
        );
        final client = _RealHttpOverrides().createHttpClient(null);
        addTearDown(() => client.close(force: true));

        await ChunkWorker().run(
          httpClient: client,
          url: 'http://127.0.0.1:${server.port}/cut.bin',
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
          maxRetries: 2,
        );

        expect(reqCount, 8);
        expect(chunk.isCompleted, isTrue);
        expect(File(partPath).readAsBytesSync(), payload);
      });
    });

    test('2b) ChunkWorker does not loop infinitely on non-range streams with partial socket cuts', () async {
      await runWithRealHttp(() async {
        final payload64 = List<int>.generate(64, (i) => i & 0xff);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        var reqCount = 0;

        server.listen((req) async {
          reqCount++;
          final sock = await req.response.detachSocket(writeHeaders: false);
          sock.add(utf8.encode(
            'HTTP/1.1 200 OK\r\n'
            'Content-Type: application/octet-stream\r\n'
            'Content-Length: 512\r\n'
            'Connection: close\r\n\r\n',
          ));
          sock.add(payload64);
          await sock.flush();
          sock.destroy();
        });

        final partPath = p.join(tempDir.path, 'nonrange_cut.part_0');
        var chunk = DownloadChunk(
          chunkId: 0,
          startByte: 0,
          endByte: -1,
          partFilepath: partPath,
        );
        final client = _RealHttpOverrides().createHttpClient(null);
        addTearDown(() => client.close(force: true));

        await expectLater(
          ChunkWorker().run(
            httpClient: client,
            url: 'http://127.0.0.1:${server.port}/nonrange.bin',
            headers: const <String, String>{},
            supportsRanges: false,
            readChunk: () => chunk,
            updateChunk: (fn) => chunk = fn(chunk),
            rateLimiter: TokenBucketRateLimiter(bytesPerSec: 0),
            onBytesWritten: (_) {},
            isPaused: () => false,
            isCancelled: () => false,
            registerAborter: (_) {},
            unregisterAborter: (_) {},
            maxRetries: 2,
          ),
          throwsA(isA<ChunkWorkerException>()),
        );

        expect(reqCount, 3);
      });
    });

    test('3) TurboDownloadEngine never falls back to single-stream without Range on googlevideo.com', () async {
      await runWithRealHttp(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final seenUrls = <Uri>[];

        server.listen((req) async {
          if (req.uri.queryParameters['range'] == '0-1023') {
            req.response.statusCode = HttpStatus.partialContent;
            req.response.headers.set('Content-Range', 'bytes 0-1023/262144');
            req.response.contentLength = 1024;
            req.response.add(List<int>.filled(1024, 1));
            await req.response.close();
            return;
          }
          seenUrls.add(req.requestedUri);
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
        });

        final client = HttpClient()
          ..connectionFactory = (uri, proxyHost, proxyPort) =>
              Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        addTearDown(() => client.close(force: true));

        final logs = <String>[];
        final engine = TurboDownloadEngine(
          url: 'http://rr1.googlevideo.com/videoplayback?clen=262144&id=1',
          destinationPath: p.join(tempDir.path, 'yt.mp4'),
          maxConnections: 2,
          initialChunks: 2,
          httpClient: client,
          callbacks: EngineCallbacks(onLog: logs.add),
        );

        await expectLater(engine.start(), throwsA(isA<ChunkWorkerException>()));
        expect(seenUrls, isNotEmpty);
        expect(seenUrls.every((u) => u.queryParameters.containsKey('range')), isTrue);
        expect(logs.any((l) => l.contains('[FALLBACK]')), isFalse);
      });
    });

    test('4) DownloadJobState preserves thumbnailUrl and Coordinator emits Turbo chunks', () async {
      const req = DownloadJobRequest(
        id: 'thumb_job',
        url: 'https://cdn.example.com/file.zip',
        title: 'Archive',
        thumbnailUrl: 'https://i.ytimg.com/vi/abc/hqdefault.jpg',
      );
      final initialState = DownloadJobState.fromRequest(req);
      expect(initialState.thumbnailUrl, 'https://i.ytimg.com/vi/abc/hqdefault.jpg');
      expect(initialState.chunks, isEmpty);

      messenger.setMockMethodCallHandler(mediaStoreMethod, (call) async {
        if (call.method == 'getAppWorkDir') return tempDir.path;
        if (call.method == 'exportToDownloads') {
          return <String, Object?>{
            'uri': 'content://media/external/downloads/910',
            'displayPath': 'Download/FaqihDownloader/Compressed/Archive.zip',
            'sizeBytes': 1024,
          };
        }
        return null;
      });

      const fakeChunks = <DownloadChunk>[
        DownloadChunk(chunkId: 0, startByte: 0, endByte: 511, downloadedBytes: 512, status: ChunkStatus.completed),
        DownloadChunk(chunkId: 1, startByte: 512, endByte: 1023, downloadedBytes: 256, status: ChunkStatus.active),
      ];
      final states = <DownloadJobState>[];
      final coord = StreamDownloadCoordinator(
        request: req,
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
            _EmitChunksRunner(
              url: url,
              destinationPath: destinationPath,
              headers: headers,
              maxConnections: maxConnections,
              speedLimitBytesPerSec: speedLimitBytesPerSec,
              callbacks: callbacks,
              emittedChunks: fakeChunks,
            ),
      );

      final finalState = await coord.start();
      expect(states.any((s) => s.chunks.length == 2 && s.chunkTotalBytes == 1024), isTrue);
      expect(finalState.thumbnailUrl, 'https://i.ytimg.com/vi/abc/hqdefault.jpg');
      expect(finalState.chunks, isEmpty);
    });

    testWidgets('5) DownloadJobCard renders thumbnail, 2-line title, chunk pipes, and dark single bar', (tester) async {
      final translator = AppTranslator(initialLanguage: 'en');
      final multiChunkJob = DownloadJobState(
        id: 'card_chunks',
        title: 'Very Long Video Title For Readable Two Line Layout Without Overlapping Badge',
        url: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
        phase: DownloadPhase.downloadingVideo,
        status: DownloadStatus.downloading,
        progress: 0.5,
        downloadedBytes: 512,
        totalBytes: 1024,
        speedBytesPerSec: 102400,
        etaSeconds: 5,
        category: 'Video',
        resolution: '720p',
        thumbnailUrl: 'http://127.0.0.1:9/thumb.jpg',
        createdAt: DateTime.utc(2026, 11, 30),
        chunks: const <DownloadChunk>[
          DownloadChunk(chunkId: 0, startByte: 0, endByte: 511, downloadedBytes: 512, status: ChunkStatus.completed),
          DownloadChunk(chunkId: 1, startByte: 512, endByte: 1023, downloadedBytes: 200, status: ChunkStatus.active),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: <Widget>[
                DownloadJobCard(
                  job: multiChunkJob,
                  translator: translator,
                  onPause: () {},
                  onResume: () {},
                  onCancel: () {},
                ),
                DownloadJobCard(
                  job: DownloadJobState(
                    id: 'card_single',
                    title: 'yt-dlp job',
                    url: 'https://example.com/v',
                    phase: DownloadPhase.downloadingVideo,
                    status: DownloadStatus.downloading,
                    progress: 0.2,
                    downloadedBytes: 200,
                    totalBytes: 1000,
                    speedBytesPerSec: 50000,
                    etaSeconds: 16,
                    category: 'Video',
                    createdAt: DateTime.utc(2026, 11, 30),
                  ),
                  translator: translator,
                  onPause: () {},
                  onResume: () {},
                  onCancel: () {},
                ),
              ],
            ),
          ),
        ),
      );

      expect(find.byKey(const Key('job_thumb_card_chunks')), findsOneWidget);
      final titleText = tester.widget<Text>(find.text(multiChunkJob.title));
      expect(titleText.maxLines, 2);
      expect(find.text('720p'), findsOneWidget);
      expect(find.text('2×'), findsOneWidget);

      final segmentedBar = find.byKey(const Key('chunk_segmented_bar_card_chunks'));
      expect(segmentedBar, findsOneWidget);
      expect(tester.widget<ChunkSegmentedBar>(segmentedBar).chunks.length, 2);
      expect(find.descendant(of: segmentedBar, matching: find.byType(CustomPaint)), findsOneWidget);

      final singleBar = find.byKey(const Key('chunk_segmented_bar_card_single'));
      expect(singleBar, findsOneWidget);
      final linear = tester.widget<LinearProgressIndicator>(
        find.descendant(of: singleBar, matching: find.byType(LinearProgressIndicator)),
      );
      expect(linear.backgroundColor, const Color(0xFF1E293B));
    });
  });
}
