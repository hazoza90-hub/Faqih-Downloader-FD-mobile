import 'dart:convert';

import '../../core/models/audio_track.dart';
import '../../core/models/video_format_option.dart';
import '../../core/models/youtube_stream_info.dart';
import '../../core/utils/url_detector.dart';
import '../../platform/youtube_dl_channel.dart';
import '../media/format_ranker.dart';
import '../media/media_exceptions.dart';
import '../media/youtube_innertube_extractor.dart';
import 'download_job_models.dart';
import 'media_stream_helpers.dart';

class RefreshedYouTubeStreams {
  const RefreshedYouTubeStreams({
    required this.videoFormat,
    required this.audioTrack,
  });

  final VideoFormatOption? videoFormat;
  final AudioTrack? audioTrack;
}

/// Refreshes expired/n-challenged YouTube stream URLs via InnerTube or yt-dlp QuickJS.
class YouTubeStreamRefresher {
  YouTubeStreamRefresher({
    required YoutubeDlChannel youtubeDl,
    YouTubeInnerTubeExtractor? innerTubeExtractor,
    FormatRanker ranker = const FormatRanker(),
  })  : _youtubeDl = youtubeDl,
        _innerTube = innerTubeExtractor ?? YouTubeInnerTubeExtractor(ranker: ranker),
        _ranker = ranker;

  final YoutubeDlChannel _youtubeDl;
  final YouTubeInnerTubeExtractor _innerTube;
  final FormatRanker _ranker;

  static bool isSingleYouTubeVideo(String url) =>
      UrlDetector.extractYouTubeId(url) != null &&
      !url.toLowerCase().contains('/playlist?');

  Future<RefreshedYouTubeStreams?> extractInitial(
    DownloadJobRequest request, {
    required bool Function() isCancelled,
  }) async {
    if (!isSingleYouTubeVideo(request.url)) return null;
    final fast = await _innerTube.extract(request.url);
    if (isCancelled()) {
      throw const MediaExtractionException(
        kind: MediaErrorKind.cancelled,
        message: 'Download cancelled',
      );
    }
    if (fast == null) return null;
    final picked = MediaStreamHelpers.pickInnerTubeFormat(
      fast,
      request.preferredVideoHeight,
    );
    if (picked == null) return null;
    return RefreshedYouTubeStreams(
      videoFormat: picked,
      audioTrack: picked.selectedAudioTrack ?? fast.selectedAudioTrack,
    );
  }

  Future<RefreshedYouTubeStreams?> refreshViaInnerTubeProfile({
    required DownloadJobRequest request,
    required VideoFormatOption? originalFmt,
    required AudioTrack? originalAudio,
    required int profileIndex,
    required bool Function() isCancelled,
  }) async {
    if (!isSingleYouTubeVideo(request.url)) return null;
    if (isCancelled()) {
      throw const MediaExtractionException(kind: MediaErrorKind.cancelled, message: 'Download cancelled');
    }
    final info = await _innerTube.extract(
      request.url,
      startProfileIndex: profileIndex,
      singleProfileOnly: true,
    );
    if (isCancelled()) {
      throw const MediaExtractionException(kind: MediaErrorKind.cancelled, message: 'Download cancelled');
    }
    return info == null ? null : _selectStreams(info, request, originalFmt, originalAudio);
  }

  RefreshedYouTubeStreams? _selectStreams(
    YouTubeStreamInfo info,
    DownloadJobRequest request,
    VideoFormatOption? originalFmt,
    AudioTrack? originalAudio,
  ) {
    final targetHeight = (originalFmt?.height ?? 0) > 0 ? originalFmt!.height : request.preferredVideoHeight;
    final altFmt = request.audioOnly
        ? null
        : MediaStreamHelpers.pickInnerTubeFormat(
            info, targetHeight,
            preferredFormatId: originalFmt?.formatId, preferredVcodec: originalFmt?.vcodec,
            strictHeight: targetHeight >= 480,
          );
    final wantsAudio = request.audioOnly ||
        (altFmt?.needsAudioMerge ?? false) ||
        (originalAudio != null && !originalAudio.isOriginal);
    final altAudio = MediaStreamHelpers.matchAudioTrack(
      info, preferredAudio: originalAudio, pickedVideo: altFmt, wantsAudio: wantsAudio,
    );
    if (!MediaStreamHelpers.canTryTurbo(request, altFmt, altAudio)) return null;
    return RefreshedYouTubeStreams(videoFormat: altFmt, audioTrack: altAudio);
  }

  Future<RefreshedYouTubeStreams?> refreshViaYtDlp({
    required DownloadJobRequest request,
    required VideoFormatOption? originalFmt,
    required AudioTrack? originalAudio,
    required bool Function() isCancelled,
    required void Function(String? pid) setActiveProcessId,
  }) async {
    if (!isSingleYouTubeVideo(request.url)) return null;
    final pid = '${request.id}_refresh';
    final rawCookie = request.cookiesFile?.trim() ?? '';
    final cookieAttempts = rawCookie.isEmpty ? const <String?>[null] : <String?>[null, rawCookie];
    try {
      for (final attemptCookie in cookieAttempts) {
        if (isCancelled()) {
          throw const MediaExtractionException(kind: MediaErrorKind.cancelled, message: 'Download cancelled');
        }
        setActiveProcessId(pid);
        try {
          final rawOut = await _youtubeDl.extractInfo(
            url: request.url, processId: pid, cookiesFile: attemptCookie, extractorArgs: '', timeoutSeconds: 18,
          );
          if (isCancelled()) {
            throw const MediaExtractionException(kind: MediaErrorKind.cancelled, message: 'Download cancelled');
          }
          final startIdx = rawOut.indexOf('{');
          final endIdx = rawOut.lastIndexOf('}');
          if (startIdx < 0 || endIdx <= startIdx) continue;
          final decoded = jsonDecode(rawOut.substring(startIdx, endIdx + 1));
          if (decoded is! Map) continue;
          final info = _ranker.parse(Map<String, dynamic>.from(decoded));
          final selected = _selectStreams(info, request, originalFmt, originalAudio);
          if (selected != null) return selected;
        } on MediaExtractionException catch (e) {
          if (e.kind == MediaErrorKind.cancelled || isCancelled()) rethrow;
        } catch (_) {
          if (isCancelled()) {
            throw const MediaExtractionException(kind: MediaErrorKind.cancelled, message: 'Download cancelled');
          }
        }
      }
      return null;
    } finally {
      setActiveProcessId(null);
    }
  }
}
