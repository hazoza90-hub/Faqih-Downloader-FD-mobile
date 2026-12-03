import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../../core/models/audio_track.dart';
import '../../core/models/video_format_option.dart';
import '../../core/utils/url_detector.dart';
import '../../platform/native_models.dart';
import '../../platform/youtube_dl_channel.dart';
import '../media/media_exceptions.dart';
import 'download_job_models.dart';
import 'media_stream_helpers.dart';
import 'ytdlp_progress_parser.dart';

export 'ytdlp_progress_parser.dart' show YtDlpProgressSample;

/// Fallback media stream downloader routed natively through `YoutubeDlChannel`.
class YtDlpStreamDownloader {
  const YtDlpStreamDownloader(this._youtubeDl);

  final YoutubeDlChannel _youtubeDl;

  static bool _autoUpdatedThisSession = false;
  static Future<bool>? _inFlightAutoUpdate;

  @visibleForTesting
  static void resetAutoUpdateStateForTest() {
    _autoUpdatedThisSession = false;
    _inFlightAutoUpdate = null;
  }

  static YtDlpProgressSample parseProgressLine(
    String line, {
    double fallbackRatio = 0.0,
    double fallbackEta = -1.0,
    int lastTotalBytes = 0,
  }) =>
      YtDlpProgressParser.parseProgressLine(
        line,
        fallbackRatio: fallbackRatio,
        fallbackEta: fallbackEta,
        lastTotalBytes: lastTotalBytes,
      );

  static List<String> buildSafeHeaders(
    Map<String, String> headers, {
    required bool isYouTube,
    required bool hasCookieFile,
  }) {
    const blocked = <String>{
      'host',
      'content-length',
      'accept-encoding',
      'range',
      'connection',
    };
    return <String>[
      for (final e in headers.entries)
        if (!blocked.contains(e.key.trim().toLowerCase()) &&
            !(isYouTube && e.key.trim().toLowerCase() == 'user-agent') &&
            !(hasCookieFile && e.key.trim().toLowerCase() == 'cookie'))
          '${e.key}:${e.value}',
    ];
  }

  static String mergeOutputFormatFor(VideoFormatOption? fmt) =>
      YtDlpProgressParser.mergeOutputFormatFor(fmt);

  static String extractStderrReason(String stderr, int exitCode) =>
      YtDlpProgressParser.extractStderrReason(stderr, exitCode);

  Future<String> download({
    required DownloadJobRequest request,
    required String jobDir,
    required VideoFormatOption? formatOption,
    required AudioTrack? audioOption,
    required bool Function() isCancelled,
    required void Function(String? pid) setActiveProcessId,
    required void Function(DownloadPhase phase) setActivePhase,
    required void Function(
      DownloadPhase phase,
      double progress,
      double eta,
      int downloadedBytes,
      int totalBytes,
      double speedBytesPerSec,
    ) onProgress,
  }) async {
    final phase = request.audioOnly
        ? DownloadPhase.downloadingAudio
        : DownloadPhase.downloadingVideo;
    setActivePhase(phase);
    final pid = '${request.id}_ytdlp';
    setActiveProcessId(pid);
    var lastTotalBytes = request.audioOnly
        ? (audioOption?.filesize ?? formatOption?.audioSize ?? 0)
        : (formatOption?.filesizeApprox ?? 0) + (formatOption?.audioSize ?? 0);
    final initialKnownTotal = lastTotalBytes;
    var lastDownloadedBytes = 0;
    var lastProgress = 0.0;
    var lastSampleAt = DateTime.now();
    onProgress(phase, 0.0, -1.0, 0, lastTotalBytes, 0.0);

    StreamSubscription<NativeProgressEvent>? sub;
    try {
      sub = _youtubeDl.events
          .where((e) => e.processId == pid && e.type == 'progress')
          .listen((ev) {
        if (isCancelled()) return;
        final hasMetrics = YtDlpProgressParser.pctRegex.hasMatch(ev.line) ||
            YtDlpProgressParser.unknownDlRegex.hasMatch(ev.line) ||
            YtDlpProgressParser.speedRegex.hasMatch(ev.line);
        if (ev.progress < 0 && (!ev.line.contains('[download]') || !hasMetrics)) {
          return;
        }
        final fallbackRatio = ev.progress >= 0
            ? (ev.progress / 100.0).clamp(0.0, 1.0)
            : lastProgress;
        final sample = parseProgressLine(
          ev.line,
          fallbackRatio: fallbackRatio,
          fallbackEta: ev.etaSeconds.toDouble(),
          lastTotalBytes: lastTotalBytes,
        );
        lastProgress = sample.progress;
        var acceptedTotal = true;
        if (sample.totalBytes > 0) {
          acceptedTotal = !sample.isTotalApproximate ||
              lastTotalBytes <= 0 ||
              initialKnownTotal <= 0 ||
              sample.progress >= 0.15;
          if (acceptedTotal) {
            lastTotalBytes = sample.totalBytes;
          }
        }
        final effectiveDownloaded =
            (!acceptedTotal && lastTotalBytes > 0 && sample.progress > 0)
                ? (lastTotalBytes * sample.progress).round()
                : sample.downloadedBytes;
        var speed = sample.speedBytesPerSec;
        final now = DateTime.now();
        final dt = now.difference(lastSampleAt).inMilliseconds / 1000.0;
        if (speed <= 0 && dt >= 0.1 && effectiveDownloaded > lastDownloadedBytes) {
          speed = (effectiveDownloaded - lastDownloadedBytes) / dt;
        }
        if (effectiveDownloaded > 0) {
          lastDownloadedBytes = effectiveDownloaded;
          lastSampleAt = now;
        }
        onProgress(
          phase,
          sample.progress,
          sample.etaSeconds,
          effectiveDownloaded > 0 ? effectiveDownloaded : lastDownloadedBytes,
          lastTotalBytes,
          speed,
        );
      });
    } catch (_) {}

    final isYt = UrlDetector.isYouTubeUrl(request.url);
    final formatSpec = buildSelector(
      request,
      formatOption,
      audioOption,
      strictHeight: isYt && (formatOption?.height ?? 0) >= 480,
    );
    final rawCookie = request.cookiesFile?.trim() ?? '';
    final attempts = isYt
        ? <({String? strategy, String? cookie})>[
            (strategy: 'youtube:player_client=visionos,ios_producer;player_skip=webpage,configs', cookie: null),
            (strategy: '', cookie: null),
            if (rawCookie.isNotEmpty)
              (strategy: 'youtube:player_client=tv_samsung,web_embedded,mweb', cookie: rawCookie),
          ]
        : (rawCookie.isEmpty
            ? const <({String? strategy, String? cookie})>[
                (strategy: null, cookie: null),
              ]
            : <({String? strategy, String? cookie})>[
                (strategy: null, cookie: rawCookie),
                (strategy: null, cookie: null),
              ]);

    Future<({String? path, MediaExtractionException? error})> runAttempts() async {
      MediaExtractionException? lastError;
      for (final attempt in attempts) {
        if (isCancelled()) {
          throw const MediaExtractionException(
            kind: MediaErrorKind.cancelled,
            message: 'Download cancelled',
          );
        }
        _cleanupAttemptFiles(jobDir);
        lastTotalBytes = initialKnownTotal;
        lastDownloadedBytes = 0;
        lastProgress = 0.0;
        lastSampleAt = DateTime.now();
        final attemptCookie = attempt.cookie;
        final hasCookieFile = attemptCookie != null && attemptCookie.isNotEmpty;
        final headerList = buildSafeHeaders(
          request.headers,
          isYouTube: isYt,
          hasCookieFile: hasCookieFile,
        );
        final opts = <String, Object?>{
          '-f': formatSpec,
          '-o': p.join(jobDir, 'ytdlp_%(id)s.%(ext)s'),
          '--no-playlist': true,
          if (!request.audioOnly)
            '--merge-output-format': mergeOutputFormatFor(formatOption),
          if (hasCookieFile) '--cookies': attemptCookie,
          if (headerList.isNotEmpty) '--add-header': headerList,
        };
        try {
          final res = await _youtubeDl.downloadMedia(
            url: request.url,
            processId: pid,
            options: opts,
            extractorArgs: attempt.strategy,
          );
          if (isCancelled()) {
            throw const MediaExtractionException(
              kind: MediaErrorKind.cancelled,
              message: 'Download cancelled',
            );
          }
          if (!res.isSuccess) {
            final reason = extractStderrReason(res.stderr, res.exitCode);
            throw MediaExtractionException(
              kind: MediaErrorKind.networkError,
              message: 'yt-dlp failed: $reason',
              rawDetails: res.stderr,
            );
          }
          final downloaded = findDownloadedFile(jobDir);
          if (downloaded == null) {
            throw const MediaExtractionException(
              kind: MediaErrorKind.unknown,
              message: 'yt-dlp reported success but output file was not found',
            );
          }
          return (path: downloaded, error: null);
        } on MediaExtractionException catch (e) {
          if (e.kind == MediaErrorKind.cancelled || isCancelled()) rethrow;
          lastError = e;
        } catch (e) {
          if (isCancelled()) {
            throw const MediaExtractionException(
              kind: MediaErrorKind.cancelled,
              message: 'Download cancelled',
            );
          }
          lastError = MediaExtractionException(
            kind: MediaErrorKind.networkError,
            message: e.toString(),
          );
        }
      }
      return (path: null, error: lastError);
    }

    try {
      final firstPass = await runAttempts();
      if (firstPass.path != null) return firstPass.path!;
      if (isYt && !isCancelled() && await _tryAutoUpdateOnce()) {
        final retryPass = await runAttempts();
        if (retryPass.path != null) return retryPass.path!;
        if (retryPass.error != null) throw retryPass.error!;
      }
      throw firstPass.error!;
    } finally {
      setActiveProcessId(null);
      await sub?.cancel();
    }
  }

  Future<bool> _tryAutoUpdateOnce() async {
    final inFlight = _inFlightAutoUpdate;
    if (inFlight != null) return inFlight;
    if (_autoUpdatedThisSession) return false;

    _autoUpdatedThisSession = true;
    final fut = () async {
      try {
        final res = await _youtubeDl.updateYoutubeDL();
        return res.status.toUpperCase() == 'DONE';
      } catch (_) {
        return false;
      } finally {
        _inFlightAutoUpdate = null;
      }
    }();
    _inFlightAutoUpdate = fut;
    return fut;
  }

  static void _cleanupAttemptFiles(String jobDir) {
    try {
      final dir = Directory(jobDir);
      if (!dir.existsSync()) return;
      for (final entity in dir.listSync()) {
        if (p.basename(entity.path).startsWith('ytdlp_')) {
          try {
            entity.deleteSync(recursive: true);
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  static String buildSelector(
    DownloadJobRequest request,
    VideoFormatOption? fmt,
    AudioTrack? audio, {
    bool strictHeight = false,
  }) {
    final lang = audio?.language.trim() ?? '';
    final hasExplicitLang =
        audio != null && lang.isNotEmpty && lang.toLowerCase() != 'und';

    if (request.audioOnly) {
      if (audio != null && audio.formatId.isNotEmpty) {
        final isNumericId = RegExp(r'^\d+$').hasMatch(audio.formatId);
        if (hasExplicitLang && (!audio.isOriginal || isNumericId)) {
          return 'bestaudio[language^=$lang]/${audio.formatId}/bestaudio/best';
        }
        return '${audio.formatId}/bestaudio/best';
      }
      if (hasExplicitLang) {
        return 'bestaudio[language^=$lang]/bestaudio/best';
      }
      return 'bestaudio/best';
    }
    if (fmt != null && fmt.formatId.isNotEmpty) {
      final family = MediaStreamHelpers.codecFamilyOf(fmt.vcodec);
      final String hFallback;
      if (strictHeight && fmt.height >= 480) {
        final minH = MediaStreamHelpers.minAcceptableHeightFor(fmt.height);
        final range = '[height>=$minH][height<=${fmt.height}]';
        final tail =
            'bestvideo[height<=${fmt.height}]+bestaudio/best[height<=${fmt.height}]/best';
        hFallback = family.isNotEmpty
            ? 'bestvideo$range[vcodec^=$family]+bestaudio/bestvideo$range+bestaudio/best$range/$tail'
            : 'bestvideo$range+bestaudio/best$range/$tail';
      } else {
        final codecLayer = (fmt.height > 0 && family.isNotEmpty)
            ? 'bestvideo[height<=${fmt.height}][vcodec^=$family]+bestaudio/'
            : '';
        hFallback = fmt.height > 0
            ? '${codecLayer}bestvideo[height<=${fmt.height}]+bestaudio/best[height<=${fmt.height}]/best'
            : 'best';
      }
      final hasDubbing = audio != null &&
          !audio.isOriginal &&
          (hasExplicitLang || audio.formatId.isNotEmpty);
      if (hasDubbing) {
        if (hasExplicitLang) {
          final dubAudio = 'bestaudio[language^=$lang]';
          final vHeight =
              fmt.height > 0 ? 'bestvideo[height<=${fmt.height}]' : 'bestvideo';
          final idPair =
              audio.formatId.isNotEmpty ? '${fmt.formatId}+${audio.formatId}/' : '';
          return '${fmt.formatId}+$dubAudio/$vHeight+$dubAudio/$idPair$hFallback';
        }
        return '${fmt.formatId}+${audio.formatId}/$hFallback';
      }
      if (fmt.isProgressive) return '${fmt.formatId}/$hFallback';
      final aId = (audio?.formatId.isNotEmpty ?? false)
          ? audio!.formatId
          : 'bestaudio';
      return '${fmt.formatId}+$aId/$hFallback';
    }
    if (request.preferredVideoHeight > 0) {
      return 'bestvideo[height<=${request.preferredVideoHeight}]+bestaudio/'
          'best[height<=${request.preferredVideoHeight}]/best';
    }
    return 'bestvideo+bestaudio/best';
  }

  static String? findDownloadedFile(String jobDir) {
    final files = Directory(jobDir).listSync().whereType<File>().where((f) {
      final name = p.basename(f.path);
      return name.startsWith('ytdlp_') &&
          !name.endsWith('.part') &&
          !name.endsWith('.ytdl');
    }).toList();
    if (files.isEmpty) return null;
    files.sort((a, b) => b.lengthSync().compareTo(a.lengthSync()));
    return files.first.path;
  }
}
