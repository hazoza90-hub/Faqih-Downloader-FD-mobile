import 'dart:math' as math;

/// Adaptive byte-window and redirect state helper for `googlevideo.com` ranged streams.
abstract final class GoogleVideoWindowHelper {
  static const int initialWindowBytes = 2 * 1024 * 1024;
  static const int maxWindowBytes = 6 * 1024 * 1024;
  static const int minWindowBytes = 1572864;
  static const double fastSpeedThresholdBytesPerSec = 450 * 1024;
  static const double slowSpeedThresholdBytesPerSec = 160 * 1024;

  static bool isGoogleVideoUrl(String url) =>
      (Uri.tryParse(url)?.host.toLowerCase() ?? '').contains('googlevideo.com');

  static String stripRangeParams(String url) => url
      .replaceAll(RegExp(r'&(range|rn)=[^&]*', caseSensitive: false), '')
      .replaceAll(RegExp(r'\?(range|rn)=[^&]*&', caseSensitive: false), '?')
      .replaceAll(RegExp(r'\?(range|rn)=[^&]*$', caseSensitive: false), '');

  static String buildWindowUrl(
    String url,
    int startByte,
    int endByte, {
    int? reqNum,
  }) {
    final cleaned = stripRangeParams(url);
    final sep = cleaned.contains('?') ? '&' : '?';
    final rnPart = reqNum != null ? '&rn=$reqNum' : '';
    return '$cleaned${sep}range=$startByte-$endByte$rnPart';
  }
}

/// Tracks adaptive window size, request counter (`rn`), and cached 302 redirect target.
class GoogleVideoWindowState {
  GoogleVideoWindowState(this.originalUrl) : _activeBaseUrl = originalUrl;

  final String originalUrl;
  String _activeBaseUrl;
  int windowBytes = GoogleVideoWindowHelper.initialWindowBytes;
  int _winRn = 0;

  String get activeBaseUrl => _activeBaseUrl;
  int get currentReqNum => _winRn;

  String buildNextRequestUrl(int rangeStart, int chunkEndByte) {
    final winEnd = math.min(chunkEndByte, rangeStart + windowBytes - 1);
    final reqNum = _winRn++;
    return GoogleVideoWindowHelper.buildWindowUrl(
      _activeBaseUrl,
      rangeStart,
      winEnd,
      reqNum: reqNum,
    );
  }

  void recordRedirect(Uri finalUri, String requestedUrl) {
    final next = finalUri.toString();
    if (next != requestedUrl &&
        finalUri.scheme.toLowerCase().startsWith('http')) {
      _activeBaseUrl = next;
    }
  }

  void recordWindowSuccess({required int bytesRead, required int elapsedMs}) {
    if (bytesRead <= 0) return;
    final seconds = elapsedMs > 0 ? elapsedMs / 1000.0 : 0.001;
    final bps = bytesRead / seconds;
    if (bps >= GoogleVideoWindowHelper.fastSpeedThresholdBytesPerSec) {
      windowBytes = math.min(
        GoogleVideoWindowHelper.maxWindowBytes,
        windowBytes * 2,
      );
    } else if (bps < GoogleVideoWindowHelper.slowSpeedThresholdBytesPerSec) {
      windowBytes = GoogleVideoWindowHelper.minWindowBytes;
    }
  }

  void resetBaseUrl() {
    _activeBaseUrl = originalUrl;
  }
}
