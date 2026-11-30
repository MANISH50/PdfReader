import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pdfreader/platform/url_fetch_service.dart';

void main() {
  test('parseDocumentUrl accepts https only and adds the scheme', () {
    expect(parseDocumentUrl('example.com/a.pdf').toString(), 'https://example.com/a.pdf');
    expect(parseDocumentUrl(' https://x.org/f.pdf#p=2 ').toString(), 'https://x.org/f.pdf');
    expect(parseDocumentUrl('http://x.org/f.pdf'), isNull);
    expect(parseDocumentUrl('file:///etc/passwd'), isNull);
    expect(parseDocumentUrl('javascript:alert(1)'), isNull);
    expect(parseDocumentUrl('https://user:pw@x.org/f.pdf'), isNull);
    expect(parseDocumentUrl('https://x.org/a b.pdf'), isNull);
    expect(parseDocumentUrl(''), isNull);
  });

  test('local and private addresses are blocked', () {
    for (final a in [
      '127.0.0.1',
      '10.1.2.3',
      '172.16.0.1',
      '192.168.1.1',
      '169.254.1.1',
      '100.64.0.1',
      '0.0.0.0',
      '224.0.0.1',
      '::1',
      '::',
      'fd00::1',
      'fe80::1',
      '::ffff:192.168.0.1',
    ]) {
      expect(isBlockedAddress(InternetAddress(a)), isTrue, reason: a);
    }
    for (final a in ['8.8.8.8', '1.1.1.1', '2606:4700::1111']) {
      expect(isBlockedAddress(InternetAddress(a)), isFalse, reason: a);
    }
  });

  test('fetch refuses localhost, private IPs and non-https before connecting', () async {
    final s = UrlFetchService(
      inboxPath: Directory.systemTemp.path,
      resolve: (_) async => [InternetAddress('10.0.0.5')],
    );
    Future<FetchFailure> failureOf(String u) async {
      try {
        await s.fetch(Uri.parse(u));
      } on FetchException catch (e) {
        return e.failure;
      }
      throw StateError('no exception');
    }

    expect(await failureOf('https://localhost/a.pdf'), FetchFailure.blockedHost);
    expect(await failureOf('https://127.0.0.1/a.pdf'), FetchFailure.blockedHost);
    expect(await failureOf('https://intranet.example/a.pdf'), FetchFailure.blockedHost); // resolves to 10.x
    expect(await failureOf('http://example.com/a.pdf'), FetchFailure.notHttps);
  });
}
