import 'dart:async';
import 'dart:io';

import 'package:faqih_downloader_mobile/core/i18n/translator.dart';
import 'package:faqih_downloader_mobile/core/models/audio_track.dart';
import 'package:faqih_downloader_mobile/core/models/clip_range.dart';
import 'package:faqih_downloader_mobile/core/models/download_chunk.dart';
import 'package:faqih_downloader_mobile/core/models/download_status.dart';
import 'package:faqih_downloader_mobile/core/models/subtitle_track.dart';
import 'package:faqih_downloader_mobile/core/models/video_format_option.dart';
import 'package:faqih_downloader_mobile/core/models/youtube_stream_info.dart';
import 'package:faqih_downloader_mobile/engine/http_connection_helper.dart';
import 'package:faqih_downloader_mobile/features/home/download_job_card.dart';
import 'package:faqih_downloader_mobile/features/media_sheet/clipper_studio_sheet.dart';
import 'package:faqih_downloader_mobile/platform/channel_names.dart';
import 'package:faqih_downloader_mobile/platform/youtube_dl_channel.dart';
import 'package:faqih_downloader_mobile/services/coordinator/download_job_models.dart';
import 'package:faqih_downloader_mobile/services/coordinator/media_post_pipeline.dart';
import 'package:faqih_downloader_mobile/services/coordinator/stream_download_coordinator.dart';
import 'package:faqih_downloader_mobile/services/coordinator/ytdlp_stream_downloader.dart';
import 'package:faqih_downloader_mobile/services/media/ffmpeg_media_processor.dart';
import 'package:faqih_downloader_mobile/services/media/subtitle_font_provisioner.dart';
import 'package:faqih_downloader_mobile/services/media/subtitle_processor.dart';
import 'package:faqih_downloader_mobile/services/media/youtube_innertube_extractor.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _RealHttpOverrides extends HttpOverrides {}

class _TestFfmpegRecorder extends FfmpegMediaProcessor {
  final List<({String method, List<String> args})> calls =
      <({String method, List<String> args})>[];
  int extractCalls = 0;
  int clipCalls = 0;
  int burnCalls = 0;
  int softCalls = 0;
  ClipRange? lastExtractClip;

  @override
  Future<String> extractAudio({
    required String inputPath,
    required String outputPath,
    String format = 'mp3',
    int bitrateKbps = 192,
    String? title,
    String? artist,
    ClipRange? clipRange,
    required String processId,
    double? durationSec,
    void Function(double ratio)? onProgress,
  }) async {
    extractCalls++;
    lastExtractClip = clipRange;
    calls.add((method: 'extractAudio', args: <String>[inputPath, outputPath, format]));
    await File(outputPath).writeAsBytes(const <int>[1, 2, 3], flush: true);
    return outputPath;
  }

  @override
  Future<String> clipMedia({
    required String inputPath,
    required String outputPath,
    required ClipRange clipRange,
    bool accurateReencode = false,
    required String processId,
    void Function(double ratio)? onProgress,
  }) async {
    clipCalls++;
    calls.add((method: 'clipMedia', args: <String>[inputPath, outputPath, '$accurateReencode']));
    await File(outputPath).writeAsBytes(const <int>[4, 5, 6], flush: true);
    return outputPath;
  }

  @override
  Future<String> burnHardSubtitles({
    required String videoPath,
    required String subtitlePath,
    required String outputPath,
    required String fontsDir,
    String? style,
    String subtitlePosition = 'bottom',
    int subtitleFontSize = 20,
    String? audioCodec,
    ClipRange? clipRange,
    required String processId,
    double? durationSec,
    void Function(double ratio)? onProgress,
  }) async {
    burnCalls++;
    await File(outputPath).writeAsBytes(const <int>[7, 8, 9], flush: true);
    return outputPath;
  }

  @override
  Future<String> muxSoftSubtitles({
    required String videoPath,
    required String subtitlePath,
    required String outputPath,
    required String languageCode,
    required String processId,
    double? durationSec,
    void Function(double ratio)? onProgress,
  }) async {
    softCalls++;
    await File(outputPath).writeAsBytes(const <int>[10, 11, 12], flush: true);
    return outputPath;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const ytdlMethod = MethodChannel(ChannelNames.youtubeDl);
  const ytdlEvents = EventChannel(ChannelNames.youtubeDlEvents);
  const mediaStoreMethod = MethodChannel(ChannelNames.mediaStore);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('fd_b21_test_');
    messenger.setMockStreamHandler(
      ytdlEvents,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(ytdlMethod, null);
    messenger.setMockMethodCallHandler(mediaStoreMethod, null);
    messenger.setMockStreamHandler(ytdlEvents, null);
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<T> runWithRealHttp<T>(Future<T> Function() fn) =>
      HttpOverrides.runZoned(
        fn,
        createHttpClient: (ctx) => _RealHttpOverrides().createHttpClient(ctx),
      );

  group('Batch 21 end-to-end hardening', () {
    test('1) Dubbing buildSelector uses language metadata & InnerTube prefers explicit original', () {
      const reqVideo = DownloadJobRequest(
        id: 'dub_vid',
        url: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
        title: 'Dubbed Video',
      );
      const vidFmt = VideoFormatOption(
        formatId: '137',
        resolutionLabel: '1080p',
        height: 1080,
        vcodec: 'avc1.640028',
      );
      const arDub = AudioTrack(
        trackId: 'ar.3',
        formatId: '140',
        language: 'ar',
        label: 'Arabic',
        url: 'https://cdn.example.com/ar.m4a',
        isOriginal: false,
      );

      final videoSel = YtDlpStreamDownloader.buildSelector(reqVideo, vidFmt, arDub);
      expect(
        videoSel,
        startsWith(
          '137+bestaudio[language^=ar]/bestvideo[height<=1080]+bestaudio[language^=ar]/137+140/',
        ),
      );

      const reqAudio = DownloadJobRequest(
        id: 'dub_aud',
        url: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
        title: 'Dubbed Audio',
        audioOnly: true,
      );
      expect(
        YtDlpStreamDownloader.buildSelector(reqAudio, null, arDub),
        'bestaudio[language^=ar]/140/bestaudio/best',
      );

      const origNumericAudio = AudioTrack(
        trackId: 'en.4',
        formatId: '140',
        language: 'en',
        label: 'English original',
        url: 'https://cdn.example.com/en.m4a',
        isOriginal: true,
      );
      expect(
        YtDlpStreamDownloader.buildSelector(reqAudio, null, origNumericAudio),
        'bestaudio[language^=en]/140/bestaudio/best',
      );

      // InnerTube: explicit original (.4 / "original") beats locale audioIsDefault=true dubbed track
      final extractor = YouTubeInnerTubeExtractor();
      final explicitOrigInfo = extractor.parsePlayerResponse(
        <String, dynamic>{
          'playabilityStatus': <String, dynamic>{'status': 'OK'},
          'videoDetails': <String, dynamic>{'videoId': 'vid1', 'title': 'Multi Audio'},
          'streamingData': <String, dynamic>{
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
                'url': 'https://cdn.example.com/audio_es_default.m4a',
                'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
                'bitrate': 128000,
                'audioTrack': <String, dynamic>{
                  'id': 'es.3',
                  'displayName': 'Spanish (Latin America)',
                  'audioIsDefault': true,
                },
              },
              <String, dynamic>{
                'itag': 140,
                'url': 'https://cdn.example.com/audio_en_orig.m4a',
                'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
                'bitrate': 128000,
                'audioTrack': <String, dynamic>{
                  'id': 'en.4',
                  'displayName': 'English original',
                  'audioIsDefault': false,
                },
              },
            ],
          },
        },
        'vid1',
      );
      expect(explicitOrigInfo, isNotNull);
      final enTrack = explicitOrigInfo!.audioTracks.firstWhere((t) => t.language == 'en');
      final esTrack = explicitOrigInfo.audioTracks.firstWhere((t) => t.language == 'es');
      expect(enTrack.isOriginal, isTrue);
      expect(esTrack.isOriginal, isFalse);

      // Fallback to audioIsDefault when no track explicitly declares original
      final fallbackInfo = extractor.parsePlayerResponse(
        <String, dynamic>{
          'playabilityStatus': <String, dynamic>{'status': 'OK'},
          'videoDetails': <String, dynamic>{'videoId': 'vid2', 'title': 'Default Audio'},
          'streamingData': <String, dynamic>{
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
                'url': 'https://cdn.example.com/audio_fr.m4a',
                'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
                'bitrate': 128000,
                'audioTrack': <String, dynamic>{
                  'id': 'fr.3',
                  'displayName': 'French',
                  'audioIsDefault': true,
                },
              },
              <String, dynamic>{
                'itag': 140,
                'url': 'https://cdn.example.com/audio_de.m4a',
                'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
                'bitrate': 128000,
                'audioTrack': <String, dynamic>{
                  'id': 'de.3',
                  'displayName': 'German',
                  'audioIsDefault': false,
                },
              },
            ],
          },
        },
        'vid2',
      );
      expect(fallbackInfo!.audioTracks.firstWhere((t) => t.language == 'fr').isOriginal, isTrue);
      expect(fallbackInfo.audioTracks.firstWhere((t) => t.language == 'de').isOriginal, isFalse);
    });

    test('2) SubtitleProcessor converts ASS/SSA to SRT & MediaPostPipeline skips empty clipped subtitles', () async {
      const sampleAss = '''
\uFEFF[Script Info]
Title: Test ASS

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:01.20,0:00:04.50,Default,,0,0,0,,{\\an8\\pos(100,200)}مرحبا بكم،\\Nفي التطبيق
Dialogue: 0,0:00:05.00,0:00:07.00,Default,,0,0,0,,{\\i1}Second line{\\i0}
''';
      final assFile = File(p.join(tempDir.path, 'external.ass'));
      await assFile.writeAsString(sampleAss, flush: true);
      final outSrt = p.join(tempDir.path, 'converted.srt');

      final processor = SubtitleProcessor();
      await processor.downloadAndNormalize(
        SubtitleTrack(
          subId: 'ext_ass',
          language: 'und',
          label: 'external.ass',
          url: assFile.path,
          localPath: assFile.path,
          ext: 'ass',
          isExternal: true,
        ),
        outSrt,
        prepareForArabicHardBurn: true,
      );
      final srt = await File(outSrt).readAsString();
      expect(srt, contains('00:00:01,200 --> 00:00:04,500'));
      expect(srt, contains('\u202Bمرحبا بكم،\u202C'));
      expect(srt, contains('\u202Bفي التطبيق\u202C'));
      expect(srt, contains('00:00:05,000 --> 00:00:07,000\nSecond line'));
      expect(srt.contains(r'\an8'), isFalse);
      expect(srt.contains(r'\N'), isFalse);

      // MediaPostPipeline: subtitle outside clip range becomes empty -> skipped safely, clipMedia still runs
      final rawVideo = File(p.join(tempDir.path, 'raw.mp4'));
      await rawVideo.writeAsBytes(const <int>[1, 2, 3, 4], flush: true);
      final earlySrt = File(p.join(tempDir.path, 'early.srt'));
      await earlySrt.writeAsString(
        '1\n00:00:01,000 --> 00:00:03,000\nEarly cue only\n',
        flush: true,
      );

      final fakeFfmpeg = _TestFfmpegRecorder();
      final pipeline = MediaPostPipeline(
        ffmpeg: fakeFfmpeg,
        subtitleProcessor: processor,
        fontProvisioner: SubtitleFontProvisioner(bundle: rootBundle),
      );
      final res = await pipeline.process(
        request: DownloadJobRequest(
          id: 'empty_clip_sub',
          url: 'https://example.com/v',
          title: 'Clip With Empty Sub',
          subtitleMode: SubtitleMode.hardBurn,
          selectedSubtitle: SubtitleTrack(
            subId: 'early',
            language: 'en',
            label: 'English',
            url: earlySrt.path,
            localPath: earlySrt.path,
            ext: 'srt',
            isExternal: true,
          ),
          clipRange: const ClipRange(startSec: 30, endSec: 60),
        ),
        jobDir: tempDir.path,
        workDir: tempDir.path,
        rawVideoPath: rawVideo.path,
        isCancelled: () => false,
        onPhase: (_, {progress}) {},
        onTrackProcess: (_) {},
      );
      expect(fakeFfmpeg.burnCalls, 0);
      expect(fakeFfmpeg.softCalls, 0);
      expect(fakeFfmpeg.clipCalls, 1);
      expect(res.ext, 'mp4');
    });

    test('3) Fontconfig generation, 10-bit yuv420p hard-burn, & ISO-639-2 soft-mux mapping', () async {
      final provisioner = SubtitleFontProvisioner(bundle: rootBundle);
      final fontsDir = await provisioner.ensureFontsDir(tempDir.path);
      final fontsConf = File(p.join(fontsDir, 'fonts.conf'));
      expect(fontsConf.existsSync(), isTrue);
      final confXml = await fontsConf.readAsString();
      expect(confXml, contains('<fontconfig>'));
      expect(confXml, contains(fontsDir));
      expect(confXml, contains('/system/fonts'));
      expect(confXml, contains(p.join(tempDir.path, 'fc_cache')));

      // Calling again when TTF already exists still guarantees fonts.conf exists
      await fontsConf.delete();
      await provisioner.ensureFontsDir(tempDir.path);
      expect(fontsConf.existsSync(), isTrue);

      final capturedArgs = <List<String>>[];
      messenger.setMockMethodCallHandler(ytdlMethod, (call) async {
        if (call.method == 'runFfmpeg') {
          final args = ((call.arguments as Map<Object?, Object?>)['args'] as List<Object?>)
              .map((e) => e.toString())
              .toList();
          capturedArgs.add(args);
          return <String, Object?>{'exitCode': 0, 'output': 'ok'};
        }
        return true;
      });

      final ffmpeg = FfmpegMediaProcessor(
        channel: YoutubeDlChannel(methodChannel: ytdlMethod, eventChannel: ytdlEvents),
      );
      await ffmpeg.burnHardSubtitles(
        videoPath: 'hdr10.mp4',
        subtitlePath: 'sub.srt',
        outputPath: 'burned.mp4',
        fontsDir: fontsDir,
        processId: 'b21_burn',
      );
      expect(
        capturedArgs.last,
        containsAllInOrder(<String>['-map', '0:v:0', '-map', '0:a:0?']),
      );
      expect(
        capturedArgs.last,
        containsAllInOrder(<String>['-c:v', 'libx264', '-preset', 'veryfast', '-crf', '22', '-pix_fmt', 'yuv420p']),
      );

      await ffmpeg.burnHardSubtitles(
        videoPath: 'in.mp4',
        subtitlePath: 'styled.ass',
        outputPath: 'burned_ass.mp4',
        fontsDir: fontsDir,
        processId: 'b21_burn_ass',
      );
      final assVf = capturedArgs.last[capturedArgs.last.indexOf('-vf') + 1];
      expect(assVf, contains('subtitles='));
      expect(assVf.contains('force_style='), isFalse);

      expect(FfmpegMediaProcessor.iso6392LanguageFor('ar-SA'), 'ara');
      expect(FfmpegMediaProcessor.iso6392LanguageFor('en-US'), 'eng');
      expect(FfmpegMediaProcessor.iso6392LanguageFor('de-DE'), 'deu');
      expect(FfmpegMediaProcessor.iso6392LanguageFor('zz'), 'und');

      await ffmpeg.muxSoftSubtitles(
        videoPath: 'in.mp4',
        subtitlePath: 'en.srt',
        outputPath: 'soft.mp4',
        languageCode: 'en-US',
        processId: 'b21_soft',
      );
      expect(
        capturedArgs.last,
        containsAllInOrder(<String>['-map', '0:v:0', '-map', '0:a?', '-map', '1:0', '-c:v', 'copy', '-c:a', 'copy', '-c:s', 'mov_text', '-metadata:s:s:0', 'language=eng']),
      );
    });

    test('4) Clipping flags, single-pass audio extract+clip, & ClipperStudioSheet progressive preview', () async {
      final capturedArgs = <List<String>>[];
      messenger.setMockMethodCallHandler(ytdlMethod, (call) async {
        if (call.method == 'runFfmpeg') {
          final args = ((call.arguments as Map<Object?, Object?>)['args'] as List<Object?>)
              .map((e) => e.toString())
              .toList();
          capturedArgs.add(args);
          return <String, Object?>{'exitCode': 0, 'output': 'ok'};
        }
        return true;
      });

      final ffmpeg = FfmpegMediaProcessor(
        channel: YoutubeDlChannel(methodChannel: ytdlMethod, eventChannel: ytdlEvents),
      );
      await ffmpeg.clipMedia(
        inputPath: 'in.mp4',
        outputPath: 'copy.mp4',
        clipRange: const ClipRange(startSec: 5, endSec: 20),
        accurateReencode: false,
        processId: 'b21_clip_copy',
      );
      expect(
        capturedArgs.last,
        containsAllInOrder(<String>['-c', 'copy', '-avoid_negative_ts', 'make_zero']),
      );

      await ffmpeg.clipMedia(
        inputPath: 'in.mp4',
        outputPath: 'reenc.mp4',
        clipRange: const ClipRange(startSec: 5, endSec: 20),
        accurateReencode: true,
        processId: 'b21_clip_re_v',
      );
      expect(
        capturedArgs.last,
        containsAllInOrder(<String>['-c:v', 'libx264', '-preset', 'veryfast', '-crf', '22', '-pix_fmt', 'yuv420p']),
      );

      await ffmpeg.clipMedia(
        inputPath: 'in.opus',
        outputPath: 'reenc.opus',
        clipRange: const ClipRange(startSec: 5, endSec: 20),
        accurateReencode: true,
        processId: 'b21_clip_opus',
      );
      expect(
        capturedArgs.last,
        containsAllInOrder(<String>['-c:a', 'libopus', '-b:a', '192k']),
      );

      // Single-pass audio conversion + clip inside MediaPostPipeline
      final rawAudio = File(p.join(tempDir.path, 'src.m4a'));
      await rawAudio.writeAsBytes(const <int>[1, 2, 3], flush: true);
      final rec = _TestFfmpegRecorder();
      final pipeline = MediaPostPipeline(
        ffmpeg: rec,
        subtitleProcessor: SubtitleProcessor(),
        fontProvisioner: SubtitleFontProvisioner(bundle: rootBundle),
      );
      final audioRes = await pipeline.process(
        request: const DownloadJobRequest(
          id: 'single_pass_mp3',
          url: 'https://example.com/v',
          title: 'Clipped MP3',
          audioOnly: true,
          audioFormat: 'mp3',
          clipRange: ClipRange(startSec: 10, endSec: 40),
        ),
        jobDir: tempDir.path,
        workDir: tempDir.path,
        rawVideoPath: rawAudio.path,
        rawAudioPath: rawAudio.path,
        isCancelled: () => false,
        onPhase: (_, {progress}) {},
        onTrackProcess: (_) {},
      );
      expect(audioRes.ext, 'mp3');
      expect(rec.extractCalls, 1);
      expect(rec.clipCalls, 0);
      expect(rec.lastExtractClip, const ClipRange(startSec: 10, endSec: 40));

      // ClipperStudioSheet.pickPreviewSource prefers <=720p progressive MP4 over adaptive video-only
      const streamInfo = YouTubeStreamInfo(
        videoId: 'prev1',
        title: 'Preview',
        cleanFilename: 'Preview.mp4',
        isProgressive: false,
        videoUrl: 'https://cdn.example.com/adaptive_1080_video_only.mp4',
        videoFormats: <VideoFormatOption>[
          VideoFormatOption(
            formatId: '137',
            resolutionLabel: '1080p',
            height: 1080,
            isProgressive: false,
            vcodec: 'avc1.640028',
            videoUrl: 'https://cdn.example.com/adaptive_1080_video_only.mp4',
          ),
          VideoFormatOption(
            formatId: '18',
            resolutionLabel: '360p',
            height: 360,
            isProgressive: true,
            ext: 'mp4',
            vcodec: 'avc1.42001E',
            videoUrl: 'https://cdn.example.com/prog_360.mp4',
          ),
          VideoFormatOption(
            formatId: '22',
            resolutionLabel: '720p',
            height: 720,
            isProgressive: true,
            ext: 'mp4',
            vcodec: 'avc1.64001F',
            videoUrl: 'https://cdn.example.com/prog_720.mp4',
            videoHeaders: <String, String>{'User-Agent': 'ProgAgent'},
          ),
        ],
      );
      final preview = ClipperStudioSheet.pickPreviewSource(streamInfo);
      expect(preview.url, 'https://cdn.example.com/prog_720.mp4');
      expect(preview.headers['User-Agent'], 'ProgAgent');
    });

    test('5a) HttpConnectionHelper 3s cap/cancel cleanup & Coordinator.pause no-op', () async {
      await runWithRealHttp(() async {
        final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close());
        server.listen((sock) => sock.destroy());

        var fallbackCalled = 0;
        final sw = Stopwatch()..start();
        final task = await HttpConnectionHelper.connect(
          uri: Uri.parse('http://example.com:${server.port}/file.bin'),
          proxyHost: null,
          proxyPort: null,
          connectionTimeout: const Duration(seconds: 12),
          preferredType: InternetAddressType.IPv6,
          lookupFn: (_, _) async => <InternetAddress>[InternetAddress('2001:db8::1')],
          rawStartConnect: (_, _) async {
            final c = Completer<Socket>();
            return ConnectionTask.fromSocket<Socket>(c.future, () {});
          },
          fallbackConnect: (_, _, _, _) async {
            fallbackCalled++;
            return Socket.connect(InternetAddress.loopbackIPv4, server.port);
          },
        );
        final sock = await task.socket;
        sw.stop();
        sock.destroy();
        expect(fallbackCalled, 1);
        expect(sw.elapsedMilliseconds, lessThan(4500));

        // Cancelling mid-fallback destroys the fallback socket cleanly
        Socket? leakedCheck;
        final fallbackStarted = Completer<void>();
        final allowFallbackFinish = Completer<void>();
        final cancelTask = await HttpConnectionHelper.connect(
          uri: Uri.parse('http://example.com:${server.port}/cancel.bin'),
          proxyHost: null,
          proxyPort: null,
          connectionTimeout: const Duration(seconds: 2),
          preferredType: InternetAddressType.IPv6,
          lookupFn: (_, _) async => <InternetAddress>[InternetAddress('2001:db8::1')],
          rawStartConnect: (_, _) async => ConnectionTask.fromSocket<Socket>(
            Future<Socket>.delayed(
              const Duration(milliseconds: 5),
              () => throw const SocketException('IPv6 refused'),
            ),
            () {},
          ),
          fallbackConnect: (_, _, _, _) async {
            final s = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
            leakedCheck = s;
            fallbackStarted.complete();
            await allowFallbackFinish.future;
            return s;
          },
        );
        await fallbackStarted.future;
        cancelTask.cancel();
        allowFallbackFinish.complete();
        await expectLater(cancelTask.socket, throwsA(isA<SocketException>()));
        expect(leakedCheck, isNotNull);
      });

      // StreamDownloadCoordinator.pause() is a no-op when _activeRunner == null
      final emitted = <DownloadJobState>[];
      final coord = StreamDownloadCoordinator(
        request: const DownloadJobRequest(
          id: 'no_runner_pause',
          url: 'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
          title: 'YT Job',
        ),
        onStateChanged: emitted.add,
      );
      await coord.pause();
      expect(emitted, isEmpty);
      expect(coord.state.status, DownloadStatus.queued);
    });

    testWidgets('5b) DownloadJobCard pause gating hides Pause for FFmpeg/probing/yt-dlp and shows for Turbo/Paused', (tester) async {
      // DownloadJobCard hides Pause during non-chunked / ffmpeg phases, shows for Turbo & Paused
      final translator = AppTranslator(initialLanguage: 'en');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: Column(
                children: <Widget>[
                DownloadJobCard(
                  job: DownloadJobState(
                    id: 'j_ffmpeg',
                    title: 'FFmpeg Phase',
                    url: 'https://example.com/1',
                    phase: DownloadPhase.processingFfmpeg,
                    status: DownloadStatus.merging,
                    progress: 0.9,
                    downloadedBytes: 90,
                    totalBytes: 100,
                    speedBytesPerSec: 0,
                    etaSeconds: 0,
                    category: 'Video',
                    createdAt: DateTime.utc(2026, 12, 3),
                  ),
                  translator: translator,
                  onPause: () {},
                  onResume: () {},
                  onCancel: () {},
                ),
                DownloadJobCard(
                  job: DownloadJobState(
                    id: 'j_ytdlp',
                    title: 'yt-dlp Video',
                    url: 'https://example.com/1b',
                    phase: DownloadPhase.downloadingVideo,
                    status: DownloadStatus.downloading,
                    progress: 0.3,
                    downloadedBytes: 30,
                    totalBytes: 100,
                    speedBytesPerSec: 512,
                    etaSeconds: 2,
                    category: 'Video',
                    createdAt: DateTime.utc(2026, 12, 3),
                  ),
                  translator: translator,
                  onPause: () {},
                  onResume: () {},
                  onCancel: () {},
                ),
                DownloadJobCard(
                  job: DownloadJobState(
                    id: 'j_turbo',
                    title: 'Turbo Chunks',
                    url: 'https://example.com/2',
                    phase: DownloadPhase.downloadingVideo,
                    status: DownloadStatus.downloading,
                    progress: 0.5,
                    downloadedBytes: 50,
                    totalBytes: 100,
                    speedBytesPerSec: 1024,
                    etaSeconds: 1,
                    category: 'Video',
                    createdAt: DateTime.utc(2026, 12, 3),
                    chunks: const <DownloadChunk>[
                      DownloadChunk(chunkId: 0, startByte: 0, endByte: 99, downloadedBytes: 50, status: ChunkStatus.active),
                    ],
                  ),
                  translator: translator,
                  onPause: () {},
                  onResume: () {},
                  onCancel: () {},
                ),
                DownloadJobCard(
                  job: DownloadJobState(
                    id: 'j_paused',
                    title: 'Paused Turbo',
                    url: 'https://example.com/3',
                    phase: DownloadPhase.paused,
                    status: DownloadStatus.paused,
                    progress: 0.5,
                    downloadedBytes: 50,
                    totalBytes: 100,
                    speedBytesPerSec: 0,
                    etaSeconds: -1,
                    category: 'Other',
                    createdAt: DateTime.utc(2026, 12, 3),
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
      ),
      );
      expect(find.byKey(const Key('job_pause_j_ffmpeg')), findsNothing);
      expect(find.byKey(const Key('job_cancel_j_ffmpeg')), findsOneWidget);
      expect(find.byKey(const Key('job_pause_j_ytdlp')), findsNothing);
      expect(find.byKey(const Key('job_cancel_j_ytdlp')), findsOneWidget);
      expect(find.byKey(const Key('job_pause_j_turbo')), findsOneWidget);
      expect(find.byKey(const Key('job_resume_j_paused')), findsOneWidget);
    });
  });
}
