import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:faqih_downloader_mobile/core/models/download_chunk.dart';
import 'package:faqih_downloader_mobile/core/models/download_status.dart';
import 'package:faqih_downloader_mobile/engine/chunk_worker.dart';
import 'package:faqih_downloader_mobile/engine/engine_callbacks.dart';
import 'package:faqih_downloader_mobile/engine/token_bucket_rate_limiter.dart';
import 'package:faqih_downloader_mobile/engine/turbo_download_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _RealHttpOverrides extends HttpOverrides {}

class _SocketErrorHttpClient extends Fake implements HttpClient {
  _SocketErrorHttpClient(this.onOpenUrl);
  final Future<HttpClientRequest> Function(String method, Uri url) onOpenUrl;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) => onOpenUrl(method, url);
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('fd_b19_test_');
  });

  tearDown(() async {
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
  });

  Future<T> runWithRealHttp<T>(Future<T> Function() fn) =>
      HttpOverrides.runZoned(fn, createHttpClient: (ctx) => _RealHttpOverrides().createHttpClient(ctx));

  group('Batch 19 fatal abort deadlock & zero-progress fast-fail', () {
    test('1) TurboDownloadEngine aborts slow/stalled sibling chunks within 1.5s when one chunk returns 403', () async {
      await runWithRealHttp(() async {
        const totalSize = 2 * 1024 * 1024;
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

        server.listen((req) async {
          final range = req.uri.queryParameters['range'] ?? '';
          if (range == '0-1023') {
            req.response.statusCode = HttpStatus.partialContent;
            req.response.headers.contentType = ContentType.binary;
            req.response.headers.set('Content-Range', 'bytes 0-1023/$totalSize');
            req.response.contentLength = 1024;
            req.response.add(List<int>.filled(1024, 1));
            await req.response.close();
            return;
          }
          if (range.startsWith('524288-')) {
            req.response.statusCode = HttpStatus.forbidden;
            await req.response.close();
            return;
          }
          final sock = await req.response.detachSocket(writeHeaders: false);
          openSockets.add(sock);
          final start = int.tryParse(range.split('-').first) ?? 0;
          final len = 524288;
          sock.add(utf8.encode(
            'HTTP/1.1 206 Partial Content\r\n'
            'Content-Type: application/octet-stream\r\n'
            'Content-Range: bytes $start-${start + len - 1}/$totalSize\r\n'
            'Content-Length: $len\r\n\r\n',
          ));
          if (start == 0) {
            sock.add(List<int>.filled(4096, 1));
          }
          await sock.flush();
        });

        final client = HttpClient()
          ..connectionFactory = (uri, proxyHost, proxyPort) =>
              Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        addTearDown(() => client.close(force: true));

        bool? cbLinkExpired;
        int? cbHttpStatus;
        final engine = TurboDownloadEngine(
          url: 'http://rr1.googlevideo.com/videoplayback?clen=$totalSize&id=deadlock',
          destinationPath: p.join(tempDir.path, 'deadlock.mp4'),
          maxConnections: 4,
          initialChunks: 4,
          httpClient: client,
          callbacks: EngineCallbacks(
            onError: (_, {linkExpired = false, httpStatus}) {
              cbLinkExpired = linkExpired;
              cbHttpStatus = httpStatus;
            },
          ),
        );

        final sw = Stopwatch()..start();
        await expectLater(engine.start(), throwsA(isA<ChunkWorkerException>()));
        sw.stop();

        expect(cbLinkExpired, isTrue);
        expect(cbHttpStatus, 403);
        expect(sw.elapsedMilliseconds, lessThan(1500));
      });
    });

    test('2) ChunkWorker fails fast after 2 consecutive zero-progress SocketExceptions on googlevideo.com', () async {
      var attempts = 0;
      final fakeClient = _SocketErrorHttpClient((_, _) async {
        attempts++;
        throw const SocketException('Connection timed out');
      });

      var chunk = DownloadChunk(
        chunkId: 0,
        startByte: 0,
        endByte: 1023,
        partFilepath: p.join(tempDir.path, 'sockerr.part_0'),
      );

      await expectLater(
        ChunkWorker().run(
          httpClient: fakeClient,
          url: 'http://rr1.googlevideo.com/videoplayback?id=sockerr',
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
          maxRetries: 4,
        ),
        throwsA(isA<ChunkWorkerException>()),
      );

      expect(attempts, 2);
    });

    test('3) Non-googlevideo single-stream fallback and Pause/Resume remain unaffected', () async {
      await runWithRealHttp(() async {
        final payload = List<int>.generate(64 * 1024, (i) => (i * 11) & 0xff);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        var allowRange = false;
        server.listen((req) async {
          if (req.method == 'HEAD') {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.set('Accept-Ranges', 'bytes');
            req.response.contentLength = payload.length;
            await req.response.close();
            return;
          }
          final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
          if (rangeHeader != null && !allowRange) {
            req.response.statusCode = HttpStatus.forbidden;
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType = ContentType.binary;
          req.response.contentLength = payload.length;
          req.response.add(payload);
          await req.response.close();
        });

        final out1 = p.join(tempDir.path, 'fallback.bin');
        final engine1 = TurboDownloadEngine(
          url: 'http://127.0.0.1:${server.port}/fallback.bin',
          destinationPath: out1,
          maxConnections: 2,
          minSplitThreshold: 1024,
        );
        await engine1.start();
        expect(engine1.status, DownloadStatus.completed);
        expect(File(out1).readAsBytesSync(), payload);

        // Pause -> Resume regression test
        allowRange = true;
        final slowServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => slowServer.close(force: true));
        final firstReqSent = Completer<void>();
        slowServer.listen((req) async {
          if (req.method == 'HEAD') {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.set('Accept-Ranges', 'bytes');
            req.response.contentLength = payload.length;
            await req.response.close();
            return;
          }
          final rh = req.headers.value(HttpHeaders.rangeHeader) ?? 'bytes=0-${payload.length - 1}';
          final parts = rh.substring(6).split('-');
          final start = int.parse(parts[0]);
          final end = int.parse(parts[1]);
          req.response.bufferOutput = false;
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set('Content-Range', 'bytes $start-$end/${payload.length}');
          req.response.contentLength = end - start + 1;
          req.response.add(payload.sublist(start, start + 1024));
          await req.response.flush();
          if (!firstReqSent.isCompleted) firstReqSent.complete();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          req.response.add(payload.sublist(start + 1024, end + 1));
          await req.response.close();
        });

        final out2 = p.join(tempDir.path, 'pause_resume.bin');
        final engine2 = TurboDownloadEngine(
          url: 'http://127.0.0.1:${slowServer.port}/pause_resume.bin',
          destinationPath: out2,
          maxConnections: 2,
          minSplitThreshold: 1024,
        );
        final runFut = engine2.start();
        await firstReqSent.future;
        await engine2.pause();
        await runFut;
        expect(engine2.status, DownloadStatus.paused);

        await engine2.resume();
        expect(engine2.status, DownloadStatus.completed);
        expect(File(out2).readAsBytesSync(), payload);
      });
    });
  });
}
