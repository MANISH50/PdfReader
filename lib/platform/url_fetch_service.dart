// The ONLY network code in the app: downloads a document the user typed or
// pasted a link to, after they confirmed the full URL. Reading never touches
// the network. Enforced by test/security/no_network_test.dart.
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import '../core/documents/document_kind.dart';
import '../core/security/limits.dart';

enum FetchFailure { invalidUrl, notHttps, blockedHost, network, httpError, tooLarge, timeout, cancelled, unsupported }

class FetchException implements Exception {
  const FetchException(this.failure, [this.status]);
  final FetchFailure failure;
  final int? status;
  @override
  String toString() => 'FetchException($failure${status == null ? '' : ', $status'})';
}

/// Lets the UI cancel a running download.
class FetchCancel {
  bool _cancelled = false;
  final _listeners = <void Function()>[];
  bool get isCancelled => _cancelled;
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final l in _listeners) {
      l();
    }
  }

  void _onCancel(void Function() f) => _listeners.add(f);
}

/// Result of a download: a file in the private inbox and a display name.
class FetchedFile {
  const FetchedFile(this.path, this.displayName);
  final String path;
  final String displayName;
}

/// Parses user input into an https URL, or null. Adds `https://` when the
/// scheme is missing; refuses every other scheme and credentials in the URL.
Uri? parseDocumentUrl(String input) {
  var s = input.trim();
  if (s.isEmpty || s.length > 4096 || s.contains(RegExp(r'\s'))) return null;
  if (!s.contains('://')) s = 'https://$s';
  final u = Uri.tryParse(s);
  if (u == null || u.host.isEmpty || u.userInfo.isNotEmpty) return null;
  if (u.scheme.toLowerCase() != 'https') return null;
  return u.removeFragment();
}

/// True for loopback, private, link-local, CGNAT, multicast and unspecified
/// addresses (no fetching from the local network).
bool isBlockedAddress(InternetAddress a) {
  if (a.isLoopback || a.isLinkLocal || a.isMulticast) return true;
  final b = a.rawAddress;
  if (a.type == InternetAddressType.IPv4) {
    return b[0] == 0 ||
        b[0] == 10 ||
        b[0] == 127 ||
        (b[0] == 100 && b[1] >= 64 && b[1] < 128) ||
        (b[0] == 169 && b[1] == 254) ||
        (b[0] == 172 && b[1] >= 16 && b[1] < 32) ||
        (b[0] == 192 && b[1] == 168) ||
        b[0] >= 224;
  }
  if (a.type == InternetAddressType.IPv6) {
    if (b.every((x) => x == 0)) return true; // ::
    if ((b[0] & 0xFE) == 0xFC) return true; // fc00::/7 unique local
    // IPv4-mapped ::ffff:a.b.c.d
    if (b.sublist(0, 10).every((x) => x == 0) && b[10] == 0xFF && b[11] == 0xFF) {
      return isBlockedAddress(InternetAddress.fromRawAddress(b.sublist(12)));
    }
  }
  return false;
}

bool _blockedHostName(String host) {
  final h = host.toLowerCase();
  return h == 'localhost' || h.endsWith('.localhost') || h.endsWith('.local') || h.endsWith('.internal');
}

typedef HostResolver = Future<List<InternetAddress>> Function(String host);

class UrlFetchService {
  UrlFetchService({
    required this.inboxPath,
    HttpClient Function()? clientFactory,
    HostResolver? resolve,
    this.maxBytes = SecurityLimits.maxDownloadBytes,
    this.idleTimeout = const Duration(seconds: 30),
    this.totalTimeout = const Duration(minutes: 5),
  }) : _clientFactory = clientFactory ?? HttpClient.new,
       _resolve = resolve ?? InternetAddress.lookup;

  final String inboxPath;
  final int maxBytes;
  final Duration idleTimeout, totalTimeout;
  final HttpClient Function() _clientFactory;
  final HostResolver _resolve;

  static const maxRedirects = 5;

  Future<void> _checkHost(Uri u) async {
    if (u.scheme != 'https') throw const FetchException(FetchFailure.notHttps);
    if (_blockedHostName(u.host)) throw const FetchException(FetchFailure.blockedHost);
    final literal = InternetAddress.tryParse(u.host);
    final List<InternetAddress> addrs;
    try {
      addrs = literal != null ? [literal] : await _resolve(u.host);
    } on SocketException {
      throw const FetchException(FetchFailure.network);
    }
    if (addrs.isEmpty) throw const FetchException(FetchFailure.network);
    if (addrs.any(isBlockedAddress)) throw const FetchException(FetchFailure.blockedHost);
  }

  /// Downloads [url] into the inbox. Calls [onProgress] with bytes received
  /// and the expected total (null if unknown). Throws [FetchException].
  Future<FetchedFile> fetch(Uri url, {void Function(int received, int? total)? onProgress, FetchCancel? cancel}) async {
    final client = _clientFactory()
      ..userAgent = 'PdfReader'
      ..connectionTimeout = const Duration(seconds: 20)
      ..autoUncompress = true;
    cancel?._onCancel(() => client.close(force: true));
    final deadline = DateTime.now().add(totalTimeout);
    File? out;
    try {
      var uri = url;
      HttpClientResponse? res;
      for (var hop = 0; ; hop++) {
        if (cancel?.isCancelled ?? false) throw const FetchException(FetchFailure.cancelled);
        await _checkHost(uri);
        final req = await client.getUrl(uri).timeout(idleTimeout);
        req
          ..followRedirects = false
          ..persistentConnection = false
          ..headers.set(HttpHeaders.acceptHeader, '*/*');
        res = await req.close().timeout(idleTimeout);
        if (res.isRedirect) {
          final loc = res.headers.value(HttpHeaders.locationHeader);
          await res.drain<void>().catchError((_) {});
          if (loc == null || hop >= maxRedirects) throw const FetchException(FetchFailure.httpError);
          final next = uri.resolve(loc);
          if (next.scheme != 'https') throw const FetchException(FetchFailure.notHttps);
          uri = next.removeFragment();
          continue;
        }
        break;
      }
      if (res.statusCode != 200) {
        await res.drain<void>().catchError((_) {});
        throw FetchException(FetchFailure.httpError, res.statusCode);
      }
      final total = res.contentLength >= 0 ? res.contentLength : null;
      if (total != null && total > maxBytes) throw const FetchException(FetchFailure.tooLarge);

      final name = _displayName(uri, res.headers);
      final dir = Directory(inboxPath);
      await dir.create(recursive: true);
      final rnd = Random.secure();
      final id = List.generate(12, (_) => rnd.nextInt(36).toRadixString(36)).join();
      out = File(p.join(inboxPath, 'dl_$id${_safeExt(name)}'));
      final sink = out.openWrite();
      var received = 0;
      try {
        await for (final chunk in res.timeout(idleTimeout)) {
          if (cancel?.isCancelled ?? false) throw const FetchException(FetchFailure.cancelled);
          if (DateTime.now().isAfter(deadline)) throw const FetchException(FetchFailure.timeout);
          received += chunk.length;
          if (received > maxBytes) throw const FetchException(FetchFailure.tooLarge);
          sink.add(chunk);
          onProgress?.call(received, total);
        }
      } finally {
        await sink.close();
      }
      final kind = await sniffDocumentKind(out.path, displayName: name);
      if (kind == null) throw const FetchException(FetchFailure.unsupported);
      return FetchedFile(out.path, name);
    } on FetchException {
      await _delete(out);
      rethrow;
    } on TimeoutException {
      await _delete(out);
      throw const FetchException(FetchFailure.timeout);
    } catch (_) {
      await _delete(out);
      throw FetchException((cancel?.isCancelled ?? false) ? FetchFailure.cancelled : FetchFailure.network);
    } finally {
      client.close(force: true);
    }
  }

  static Future<void> _delete(File? f) async {
    try {
      if (f != null && await f.exists()) await f.delete();
    } catch (_) {}
  }

  static String _safeExt(String name) {
    final e = p.extension(name).toLowerCase();
    return RegExp(r'^\.[a-z0-9]{1,5}$').hasMatch(e) ? e : '';
  }

  /// File name from Content-Disposition, else the last path segment.
  static String _displayName(Uri uri, HttpHeaders h) {
    String? n;
    final cd = h.value('content-disposition');
    if (cd != null) {
      final m = RegExp(r'''filename\*?=(?:UTF-8'')?"?([^";]+)"?''', caseSensitive: false).firstMatch(cd);
      if (m != null) n = Uri.decodeComponent(m.group(1)!.trim());
    }
    if (n == null || n.isEmpty) {
      final segs = uri.pathSegments.where((s) => s.isNotEmpty);
      n = segs.isEmpty ? uri.host : segs.last;
    }
    n = p.basename(n.replaceAll('\\', '/')).replaceAll(RegExp(r'[\x00-\x1F<>:"|?*]'), '_');
    if (n.length > 120) n = n.substring(0, 120);
    if (p.extension(n).isEmpty) {
      final ct = h.contentType?.mimeType ?? '';
      n += switch (ct) {
        'application/pdf' => '.pdf',
        'text/csv' => '.csv',
        'text/markdown' => '.md',
        'text/plain' => '.txt',
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document' => '.docx',
        'application/epub+zip' => '.epub',
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' => '.xlsx',
        _ => '',
      };
    }
    return n.isEmpty ? 'download' : n;
  }
}
