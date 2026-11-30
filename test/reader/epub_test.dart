import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdfreader/core/documents/document_kind.dart';
import 'package:pdfreader/features/reader/epub_parser.dart';
import 'package:pdfreader/features/reader/reader_model.dart';

Uint8List epub(Map<String, String> files) {
  final a = Archive();
  for (final e in {'mimetype': 'application/epub+zip', ...files}.entries) {
    final b = utf8.encode(e.value);
    a.addFile(ArchiveFile(e.key, b.length, b));
  }
  return Uint8List.fromList(ZipEncoder().encode(a));
}

const container = '<?xml version="1.0"?><container xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
    '<rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>';
const opf = '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" xmlns:dc="http://purl.org/dc/elements/1.1/">'
    '<metadata><dc:title>My Book</dc:title></metadata><manifest>'
    '<item id="c1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>'
    '<item id="c2" href="text/ch2.xhtml" media-type="application/xhtml+xml"/>'
    '<item id="s" href="s.js" media-type="text/javascript"/></manifest>'
    '<spine><itemref idref="c2"/><itemref idref="c1"/></spine></package>';
const ch1 = '<?xml version="1.0"?><!DOCTYPE html><html xmlns="http://www.w3.org/1999/xhtml"><head><title>x</title>'
    '<script>alert(1)</script><style>p{}</style></head><body><h1>Chapter One</h1>'
    '<p>Hello&nbsp;<b>bold</b> and <i>it</i>.</p><ul><li>first</li><li>second</li></ul></body></html>';
const ch2 = '<html xmlns="http://www.w3.org/1999/xhtml"><body><h2>Prologue</h2><p>Start here.</p></body></html>';

void main() {
  test('EPUB chapters in spine order, with headings, styles and lists; scripts ignored', () {
    final d = parseEpub(epub({'META-INF/container.xml': container, 'OEBPS/content.opf': opf,
        'OEBPS/text/ch1.xhtml': ch1, 'OEBPS/text/ch2.xhtml': ch2}));
    expect(d.kind, DocumentKind.epub);
    final texts = [for (final b in d.blocks) b.searchText];
    expect(texts.first, 'My Book');
    expect(texts.indexOf('Prologue'), lessThan(texts.indexOf('Chapter One')));
    expect(texts, contains('Hello bold and it.'));
    expect(texts, containsAll(['first', 'second']));
    expect(texts.join(), isNot(contains('alert')));
    final hello = d.blocks.whereType<TextBlock>().firstWhere((b) => b.searchText.startsWith('Hello'));
    expect(hello.spans.any((s) => s.bold && s.text == 'bold'), isTrue);
    expect(d.blocks.whereType<TextBlock>().firstWhere((b) => b.searchText == 'first').marker, '•');
  });

  test('path traversal in the manifest and DRM are refused', () {
    final bad = opf.replaceFirst('text/ch1.xhtml', '../../etc/passwd');
    final d = parseEpub(epub({'META-INF/container.xml': container, 'OEBPS/content.opf': bad,
        'OEBPS/text/ch2.xhtml': ch2}));
    expect(d.blocks.map((b) => b.searchText), contains('Start here.'));
    expect(() => parseEpub(epub({'META-INF/container.xml': container, 'OEBPS/content.opf': opf,
        'META-INF/encryption.xml': '<encryption><EncryptedData><EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"/></EncryptedData></encryption>'})),
        throwsA(isA<ReaderOpenException>().having((e) => e.failure, 'f', ReaderFailure.unsupported)));
  });

  test('sniffs as epub', () async {
    final f = File('${Directory.systemTemp.createTempSync('ep').path}/b.epub')
      ..writeAsBytesSync(epub({'META-INF/container.xml': container, 'OEBPS/content.opf': opf}));
    expect(await sniffDocumentKind(f.path), DocumentKind.epub);
  });
}
