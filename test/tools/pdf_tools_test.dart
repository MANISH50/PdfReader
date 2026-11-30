import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:pdfreader/core/models/annotation.dart';
import 'package:pdfreader/features/editor/engine/pdfrx_page_editor.dart';
import 'package:pdfreader/features/tools/pdf_tools.dart';
import 'package:pdfreader/features/tools/read_aloud.dart';
import 'package:pdfrx/pdfrx.dart';

import '../editor/pdf_fixtures.dart';

Future<String> textOf(Uint8List b, int page) async {
  final d = await PdfDocument.openData(b);
  try {
    return (await d.pages[page - 1].loadText())?.fullText ?? '';
  } finally {
    await d.dispose();
  }
}

void main() {
  setUpAll(() async => pdfrxInitialize());

  test('redaction removes the text of that page only and paints black', () async {
    final src = await makePdf(2, prefix: 'Secret');
    expect(await textOf(src, 1), contains('Secret'));
    final out = await applyRedactions(src, {
      1: [const Rect.fromLTRB(0, 0, 600, 850)],
    });
    expect(await textOf(out, 1), isNot(contains('Secret')));
    expect(await textOf(out, 2), contains('Secret 2'));
    expect(String.fromCharCodes(out).contains('Secret 1'), isFalse);
    final d = await PdfDocument.openData(out);
    final page = d.pages.first;
    final im = await renderUnrotated(page, dpi: 36);
    final px = im.getPixel(im.width ~/ 2, im.height ~/ 2);
    expect(px.r, lessThan(30));
    expect(d.pages.length, 2);
    await d.dispose();
  });

  test('stamping adds watermark, page numbers, header and footer as text', () async {
    final src = await makePdf(3);
    final out = await stampPages(src,
        const PageStampOptions(watermark: 'CONFIDENTIAL', pageNumbers: true, header: 'Acme report', footer: 'Draft'));
    final t2 = await textOf(out, 2);
    expect(t2, allOf(contains('CONFIDENTIAL'), contains('Page 2 of 3'), contains('Acme report'), contains('Draft')));
    expect(await textOf(out, 1), contains('Page 1'));
  });

  test('flatten with a redact annotation removes the text underneath', () async {
    final src = await PdfDocument.openData(await makePdf(1, prefix: 'Hidden'));
    final out = await PdfrxPageEditor().flatten(src, const [
      ShapeAnnotation(id: 'r', page: 1, color: Color(0xFF000000), shape: ShapeKind.redact,
          bounds: Rect.fromLTRB(0, 0, 600, 850), strokeWidth: 1),
    ]);
    expect(await textOf(Uint8List.fromList(out), 1), isNot(contains('Hidden')));
    await src.dispose();
  });

  test('speech chunks stay under the limit and keep all words', () {
    final text = List.generate(400, (i) => 'Sentence number $i is here.').join(' ');
    final chunks = speechChunks(text, max: 500);
    expect(chunks.every((c) => c.length <= 501), isTrue);
    expect(chunks.join(' ').split(' ').length, text.split(' ').length);
  });

  test('compress turns pages into images and keeps the page count/size', () async {
    final src = await makePdf(2);
    final out = await compressPdf(src, CompressLevel.strong);
    final d = await PdfDocument.openData(out);
    expect(d.pages.length, 2);
    expect(d.pages.first.width, closeTo(595, 2));
    expect((await d.pages.first.loadText())?.fullText.trim() ?? '', isEmpty);
    await d.dispose();
  });
}
