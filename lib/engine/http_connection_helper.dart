import 'dart:io';

/// Connects sockets with preferred IP-family binding and Happy Eyeballs fallback.
abstract final class HttpConnectionHelper {
  static const Duration maxPreferredFamilyTimeout = Duration(seconds: 3);

  static Future<ConnectionTask<Socket>> connect({
    required Uri uri,
    required String? proxyHost,
    required int? proxyPort,
    required Duration connectionTimeout,
    required InternetAddressType? preferredType,
    Future<List<InternetAddress>> Function(String host, InternetAddressType type)?
        lookupFn,
    Future<ConnectionTask<Socket>> Function(Object host, int port)?
        rawStartConnect,
    Future<Socket> Function(Uri uri, int port, bool isHttps, Duration timeout)?
        fallbackConnect,
  }) async {
    if (proxyHost != null) {
      return Socket.startConnect(proxyHost, proxyPort ?? 80);
    }
    final isHttps = uri.scheme.toLowerCase() == 'https';
    final port = uri.hasPort ? uri.port : (isHttps ? 443 : 80);
    if (preferredType != null) {
      final preferredTimeout = connectionTimeout < maxPreferredFamilyTimeout
          ? connectionTimeout
          : maxPreferredFamilyTimeout;
      try {
        final addrs = await (lookupFn ?? _defaultLookup)(uri.host, preferredType);
        if (addrs.isNotEmpty) {
          final rawTask = await (rawStartConnect ?? Socket.startConnect)(addrs.first, port);
          var cancelled = false;
          final socketFuture = () async {
            Socket? raw;
            try {
              raw = await rawTask.socket.timeout(preferredTimeout);
              if (cancelled) {
                raw.destroy();
                throw const SocketException('Connection cancelled');
              }
              if (!isHttps) return raw;
              final secure = await SecureSocket.secure(
                raw,
                host: uri.host,
                onBadCertificate: (_) => true,
              ).timeout(preferredTimeout);
              if (cancelled) {
                secure.destroy();
                throw const SocketException('Connection cancelled');
              }
              return secure;
            } catch (_) {
              try {
                raw?.destroy();
              } catch (_) {}
              if (cancelled) {
                throw const SocketException('Connection cancelled');
              }
              final sock = await (fallbackConnect ?? _defaultFallback)(
                uri,
                port,
                isHttps,
                connectionTimeout,
              );
              if (cancelled) {
                sock.destroy();
                throw const SocketException('Connection cancelled');
              }
              return sock;
            }
          }();
          return ConnectionTask.fromSocket<Socket>(socketFuture, () {
            cancelled = true;
            rawTask.cancel();
          });
        }
      } catch (_) {}
    }
    if (isHttps) {
      return SecureSocket.startConnect(
        uri.host,
        port,
        onBadCertificate: (_) => true,
      );
    }
    return Socket.startConnect(uri.host, port);
  }

  static Future<List<InternetAddress>> _defaultLookup(
    String host,
    InternetAddressType type,
  ) =>
      InternetAddress.lookup(host, type: type).timeout(const Duration(seconds: 4));

  static Future<Socket> _defaultFallback(
    Uri uri,
    int port,
    bool isHttps,
    Duration timeout,
  ) =>
      isHttps
          ? SecureSocket.connect(
              uri.host,
              port,
              onBadCertificate: (_) => true,
              timeout: timeout,
            )
          : Socket.connect(uri.host, port, timeout: timeout);
}
