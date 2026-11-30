import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import '../core/models/download_chunk.dart';
import 'googlevideo_window_helper.dart';
import 'http_client_factory.dart';
import 'token_bucket_rate_limiter.dart';

class _RetryableHttpException implements Exception {
  const _RetryableHttpException(this.message, this.httpStatus);
  final String message;
  final int httpStatus;
  @override
  String toString() => message;
}

class ChunkWorkerException implements Exception {
  const ChunkWorkerException(
    this.message, {
    this.linkExpired = false,
    this.httpStatus,
  });

  final String message;
  final bool linkExpired;
  final int? httpStatus;

  @override
  String toString() => 'ChunkWorkerException($message, status=$httpStatus)';
}

/// Streams a single byte-range chunk (or unknown-length stream) to `.part_<id>`.
class ChunkWorker {
  static const int googleVideoWindowBytes = GoogleVideoWindowHelper.initialWindowBytes;
  static bool isGoogleVideoUrl(String url) => GoogleVideoWindowHelper.isGoogleVideoUrl(url);
  static String buildGoogleVideoWindowUrl(String url, int startByte, int endByte, {int? reqNum}) =>
      GoogleVideoWindowHelper.buildWindowUrl(url, startByte, endByte, reqNum: reqNum);

  Future<void> run({
    required HttpClient httpClient,
    required String url,
    required Map<String, String> headers,
    required bool supportsRanges,
    required DownloadChunk Function() readChunk,
    required void Function(DownloadChunk Function(DownloadChunk current) updater)
        updateChunk,
    required TokenBucketRateLimiter rateLimiter,
    required void Function(int deltaBytes) onBytesWritten,
    required bool Function() isPaused,
    required bool Function() isCancelled,
    required void Function(void Function() abortCallback) registerAborter,
    required void Function(void Function() abortCallback) unregisterAborter,
    Duration requestTimeout = const Duration(seconds: 20),
    Duration stallTimeout = const Duration(seconds: 25),
    int maxRetries = 4,
  }) async {
    var chunk = readChunk();
    if (chunk.isCompleted) return;

    final partFile = File(chunk.partFilepath);
    await partFile.parent.create(recursive: true);
    final raf = await partFile.open(mode: FileMode.append);

    void resetNonRangeStream() {
      chunk = readChunk();
      final isRanged = supportsRanges && chunk.endByte >= 0;
      if (!isRanged && (chunk.downloadedBytes > 0 || raf.lengthSync() > 0)) {
        raf.truncateSync(0);
        raf.setPositionSync(0);
        updateChunk((c) => c.copyWith(downloadedBytes: 0, status: ChunkStatus.active, errorMsg: ''));
        chunk = readChunk();
      }
    }

    try {
      chunk = readChunk();
      if (chunk.isCompleted) return;
      final initiallyRanged = supportsRanges && chunk.endByte >= 0;
      if (!initiallyRanged) {
        resetNonRangeStream();
      } else {
        if (raf.lengthSync() != chunk.downloadedBytes) {
          raf.truncateSync(chunk.downloadedBytes);
        }
        raf.setPositionSync(chunk.downloadedBytes);
      }
      updateChunk((c) => c.copyWith(status: ChunkStatus.active, errorMsg: ''));

      final isGoogleVideo = isGoogleVideoUrl(url);
      final effectiveMaxRetries = isGoogleVideo ? math.max(maxRetries, 8) : maxRetries;
      final gvState = isGoogleVideo ? GoogleVideoWindowState(url) : null;
      var retries = 0;
      var consecutiveZeroProgressErrors = 0;

      while (!isPaused() && !isCancelled()) {
        resetNonRangeStream();
        if (chunk.endByte >= 0 && chunk.currentByte > chunk.endByte) {
          updateChunk((c) => c.copyWith(status: ChunkStatus.completed));
          break;
        }
        final beforeByte = chunk.currentByte;
        final sw = Stopwatch()..start();
        try {
          await _streamOnce(
            httpClient: httpClient,
            url: url,
            headers: headers,
            supportsRanges: supportsRanges,
            isGoogleVideo: isGoogleVideo,
            gvState: gvState,
            raf: raf,
            readChunk: readChunk,
            updateChunk: updateChunk,
            rateLimiter: rateLimiter,
            onBytesWritten: onBytesWritten,
            isPaused: isPaused,
            isCancelled: isCancelled,
            registerAborter: registerAborter,
            unregisterAborter: unregisterAborter,
            requestTimeout: requestTimeout,
            stallTimeout: stallTimeout,
          );
          sw.stop();
          chunk = readChunk();
          if (isPaused() || isCancelled()) break;
          if (gvState != null && chunk.currentByte > beforeByte) {
            gvState.recordWindowSuccess(bytesRead: chunk.currentByte - beforeByte, elapsedMs: sw.elapsedMilliseconds);
          }
          if (chunk.endByte == -1 || chunk.currentByte > chunk.endByte) {
            updateChunk((c) => c.copyWith(status: ChunkStatus.completed));
            break;
          }
          if (supportsRanges && chunk.endByte >= 0 && chunk.currentByte <= beforeByte) {
            throw const HttpException('Empty response during ranged chunk transfer');
          }
          if (!(supportsRanges && chunk.endByte >= 0)) {
            throw HttpException('Premature EOF at byte ${chunk.currentByte} of ${chunk.endByte + 1}');
          }
          retries = 0;
          consecutiveZeroProgressErrors = 0;
        } on ChunkWorkerException {
          rethrow;
        } catch (error) {
          if (isPaused() || isCancelled()) break;
          gvState?.resetBaseUrl();
          final latest = readChunk();
          final madeKeptProgress = supportsRanges && latest.endByte >= 0 && latest.currentByte > beforeByte;
          if (madeKeptProgress) {
            retries = 0;
            consecutiveZeroProgressErrors = 0;
          } else {
            retries++;
            if (isGoogleVideo) consecutiveZeroProgressErrors++;
          }
          if (retries > effectiveMaxRetries || (isGoogleVideo && consecutiveZeroProgressErrors >= 2)) {
            updateChunk((c) => c.copyWith(status: ChunkStatus.failed, errorMsg: error.toString()));
            final failed = readChunk();
            throw ChunkWorkerException(
              'Chunk #${failed.chunkId} failed after $effectiveMaxRetries retries: $error',
              httpStatus: error is _RetryableHttpException ? error.httpStatus : null,
            );
          }
          final backoffMs = retries <= 0 ? 100 : math.min(1500, 150 * (1 << (retries - 1)));
          await Future<void>.delayed(Duration(milliseconds: backoffMs));
        }
      }

      if (isPaused() && !isCancelled()) {
        updateChunk((c) => c.isCompleted ? c : c.copyWith(status: ChunkStatus.pending));
      }
    } finally {
      try {
        raf.flushSync();
      } catch (_) {}
      try {
        raf.closeSync();
      } catch (_) {}
    }
  }

  Future<void> _streamOnce({
    required HttpClient httpClient,
    required String url,
    required Map<String, String> headers,
    required bool supportsRanges,
    required bool isGoogleVideo,
    required GoogleVideoWindowState? gvState,
    required RandomAccessFile raf,
    required DownloadChunk Function() readChunk,
    required void Function(DownloadChunk Function(DownloadChunk current) updater)
        updateChunk,
    required TokenBucketRateLimiter rateLimiter,
    required void Function(int deltaBytes) onBytesWritten,
    required bool Function() isPaused,
    required bool Function() isCancelled,
    required void Function(void Function() abortCallback) registerAborter,
    required void Function(void Function() abortCallback) unregisterAborter,
    required Duration requestTimeout,
    required Duration stallTimeout,
  }) async {
    final snapshot = readChunk();
    final isRanged = supportsRanges && snapshot.endByte >= 0;
    final rangeStart = snapshot.currentByte;
    final targetUrl = (isRanged && gvState != null)
        ? gvState.buildNextRequestUrl(rangeStart, snapshot.endByte)
        : url;

    HttpClientRequest? activeReq;
    StreamSubscription<List<int>>? activeSub;
    Timer? stallTimer;
    var receivedAnyData = false;
    var aborted = false;
    final done = Completer<void>();

    void abort([Object? error]) {
      aborted = true;
      stallTimer?.cancel();
      stallTimer = null;
      activeSub?.cancel();
      try { activeReq?.abort(); } catch (_) {}
      if (!done.isCompleted) {
        if (error != null) {
          done.completeError(error);
        } else {
          done.complete();
        }
      }
    }

    void resetStallTimer() {
      stallTimer?.cancel();
      if (aborted || done.isCompleted || isPaused() || isCancelled()) return;
      final effectiveTimeout = (isGoogleVideo && !receivedAnyData && stallTimeout > const Duration(seconds: 12))
          ? const Duration(seconds: 12)
          : stallTimeout;
      stallTimer = Timer(effectiveTimeout, () {
        if (aborted || done.isCompleted || isPaused() || isCancelled()) return;
        abort(TimeoutException('Chunk stream stalled', effectiveTimeout));
      });
    }

    void abortHandler() => abort();

    final effectiveReqTimeout =
        (isGoogleVideo && requestTimeout > const Duration(seconds: 12)) ? const Duration(seconds: 12) : requestTimeout;
    registerAborter(abortHandler);
    try {
      final redir = await HttpClientFactory.openWithCookieRedirects(
        client: httpClient,
        method: 'GET',
        uri: Uri.parse(targetUrl),
        headers: headers,
        rangeHeader: (isRanged && !isGoogleVideo) ? 'bytes=$rangeStart-${snapshot.endByte}' : null,
        timeout: effectiveReqTimeout,
        onActiveRequest: (r) { activeReq = r; if (aborted) { try { r?.abort(); } catch (_) {} } },
        shouldAbort: () => aborted || isPaused() || isCancelled(),
      );
      if (aborted || isPaused() || isCancelled()) { try { activeReq?.abort(); } catch (_) {} return; }
      final resp = redir.response;
      await _validateResponse(resp, isRanged, isGoogleVideo, rangeStart);
      if (isRanged && gvState != null) gvState.recordRedirect(redir.finalUri, targetUrl);

      resetStallTimer();
      activeSub = resp.listen(
        (data) async {
          if (data.isNotEmpty) receivedAnyData = true;
          stallTimer?.cancel();
          activeSub?.pause();
          try {
            final keepReading = await _handlePacket(
              data: data,
              raf: raf,
              readChunk: readChunk,
              updateChunk: updateChunk,
              rateLimiter: rateLimiter,
              onBytesWritten: onBytesWritten,
              isPaused: isPaused,
              isCancelled: isCancelled,
            );
            if (!keepReading) {
              await activeSub?.cancel();
              if (!done.isCompleted) done.complete();
            } else {
              resetStallTimer();
              activeSub?.resume();
            }
          } catch (err, st) {
            await activeSub?.cancel();
            if (!done.isCompleted) done.completeError(err, st);
          }
        },
        onError: (Object err, StackTrace st) {
          if (!done.isCompleted) done.completeError(err, st);
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: true,
      );
      await done.future;
    } finally {
      stallTimer?.cancel();
      unregisterAborter(abortHandler);
      await activeSub?.cancel();
    }
  }

  Future<void> _validateResponse(
    HttpClientResponse resp,
    bool isRanged,
    bool isGoogleVideo,
    int rangeStart,
  ) async {
    final status = resp.statusCode;
    if (status == 401 || status == 403 || status == 410) {
      await resp.drain<void>();
      throw ChunkWorkerException(
        'Download link expired (HTTP $status)',
        linkExpired: true,
        httpStatus: status,
      );
    }
    if (status < 200 || status >= 300) {
      await resp.drain<void>();
      final msg = 'HTTP $status during chunk transfer';
      if (status >= 400 && status < 500 && status != 408 && status != 429) {
        throw ChunkWorkerException(msg, httpStatus: status);
      }
      throw _RetryableHttpException(msg, status);
    }
    if (isRanged && !isGoogleVideo && rangeStart > 0 && status == HttpStatus.ok) {
      await resp.drain<void>();
      throw ChunkWorkerException(
        'Server ignored Range header (HTTP 200 for non-zero offset)',
        httpStatus: status,
      );
    }
  }

  Future<bool> _handlePacket({
    required List<int> data,
    required RandomAccessFile raf,
    required DownloadChunk Function() readChunk,
    required void Function(DownloadChunk Function(DownloadChunk current) updater)
        updateChunk,
    required TokenBucketRateLimiter rateLimiter,
    required void Function(int deltaBytes) onBytesWritten,
    required bool Function() isPaused,
    required bool Function() isCancelled,
  }) async {
    if (isPaused() || isCancelled()) return false;
    var latest = readChunk();
    if (latest.endByte >= 0 && latest.currentByte > latest.endByte) return false;

    if (rateLimiter.limitBytesPerSec > 0) {
      final preAllowed = latest.endByte >= 0
          ? math.min(data.length, latest.endByte - latest.currentByte + 1)
          : data.length;
      await rateLimiter.consume(
        preAllowed,
        shouldAbort: () => isPaused() || isCancelled(),
      );
    }
    if (isPaused() || isCancelled()) return false;

    latest = readChunk();
    final allowed = latest.endByte >= 0
        ? (latest.endByte - latest.currentByte + 1)
        : data.length;
    if (allowed <= 0) {
      updateChunk((c) => c.copyWith(status: ChunkStatus.completed));
      return false;
    }

    final toWrite = data.length > allowed ? data.sublist(0, allowed) : data;
    if (toWrite.isNotEmpty) {
      raf.writeFromSync(toWrite);
      final newDownloaded = latest.downloadedBytes + toWrite.length;
      final finished = latest.endByte >= 0 &&
          (latest.startByte + newDownloaded - 1) >= latest.endByte;
      updateChunk(
        (c) => c.copyWith(
          downloadedBytes: newDownloaded,
          status: finished ? ChunkStatus.completed : ChunkStatus.active,
          errorMsg: '',
        ),
      );
      onBytesWritten(toWrite.length);
      if (finished) return false;
    }
    return true;
  }
}
