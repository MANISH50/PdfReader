import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:pdfreader/core/documents/document_kind.dart';
import 'package:pdfreader/features/create/pdf_builder.dart';
import 'package:pdfreader/features/reader/reader_model.dart';
import 'package:pdfrx/pdfrx.dart';

import '../helpers/corpus.dart';

CreateFonts fonts() => CreateFonts(
  regular: ByteData.sublistView(File('assets/fonts/NotoSans-Regular.ttf').readAsBytesSync()),
  bold: ByteData.sublistView(File('assets/fonts/NotoSans-Bold.ttf').readAsBytesSync()),
);

Uint8List png(int w, int h) => img.encodePng(img.Image(width: w, height: h)..clear(img.ColorRgb8(200, 30, 30)));

Future<PdfDocument> open(Uint8List bytes) => PdfDocument.openData(bytes);

Future<String> allText(PdfDocument d) async {
  final b = StringBuffer();
  for (final p in d.pages) {
    b.writeln((await p.loadText())?.fullText ?? '');
  }
  return b.toString();
}

void main() {
  setUpAll(initPdfrxForTests);

  test('images → one page each, landscape image gets a landscape page', () async {
    final bytes = await imagesToPdf([CreateImage(png(300, 400)), CreateImage(png(800, 400))]);
    final d = await open(bytes);
    expect(d.pages.length, 2);
    expect(d.pages[0].width < d.pages[0].height, isTrue);
    expect(d.pages[1].width > d.pages[1].height, isTrue);
    await d.dispose();
  });

  test('fit page size follows the image; rotation swaps sides', () async {
    final d = await open(
      await imagesToPdf([CreateImage(png(400, 200), quarterTurns: 1)], pageSize: CreatePageSize.fit, margin: false),
    );
    expect(d.pages.first.width, closeTo(150, 1));
    expect(d.pages.first.height, closeTo(300, 1));
    await d.dispose();
  });

  test('EXIF (incl. GPS) is not copied into the PDF', () async {
    final src = img.Image(width: 40, height: 40)..clear(img.ColorRgb8(1, 2, 3));
    src.exif.imageIfd['Make'] = 'SecretCam';
    final jpg = img.encodeJpg(src);
    expect(String.fromCharCodes(jpg).contains('SecretCam'), isTrue);
    final pdf = await imagesToPdf([CreateImage(jpg)]);
    expect(String.fromCharCodes(pdf).contains('SecretCam'), isFalse);
  });

  test('pixel cap and bad data are rejected', () {
    expect(
      () => decodeForPdf(png(100, 100), maxPixels: 5000),
      throwsA(isA<CreateException>().having((e) => e.failure, 'f', CreateFailure.imageTooLarge)),
    );
    expect(
      () => decodeForPdf(Uint8List.fromList([1, 2, 3, 4])),
      throwsA(isA<CreateException>().having((e) => e.failure, 'f', CreateFailure.badImage)),
    );
  });

  test('typed text and blank pages', () async {
    final d = await open(await textToPdf(fonts: fonts(), title: 'Hello', body: 'Ünïcode line\nSecond'));
    final text = await allText(d);
    expect(text, contains('Hello'));
    expect(text, contains('Ünïcode'));
    await d.dispose();
    final b = await open(await textToPdf(fonts: fonts(), blankPages: 3));
    expect(b.pages.length, 3);
    await b.dispose();
  });

  test('document blocks and a sheet with repeated header', () async {
    const doc = ReaderDocument(
      kind: DocumentKind.docx,
      blocks: [
        TextBlock([RSpan('Report')], headingLevel: 1),
        TextBlock([RSpan('Bold', bold: true), RSpan(' and plain')]),
        TableBlock([
          [
            [
              [RSpan('H1')],
            ],
            [
              [RSpan('H2')],
            ],
          ],
          [
            [
              [RSpan('a')],
            ],
            [
              [RSpan('b')],
            ],
          ],
        ], headerRows: 1),
      ],
    );
    final d = await open(await documentToPdf(doc, fonts: fonts()));
    final t = await allText(d);
    expect(t, allOf(contains('Report'), contains('Bold and plain'), contains('H2')));
    await d.dispose();

    final rows = [
      ['Name', 'Qty'],
      for (var i = 0; i < 300; i++) ['item$i', '$i'],
    ];
    final sheet = ReaderDocument(
      kind: DocumentKind.sheet,
      sheets: [SheetData(name: 'S1', rows: rows, columnCount: 2)],
    );
    final s = await open(await documentToPdf(sheet, fonts: fonts()));
    expect(s.pages.length, greaterThan(1));
    final last = (await s.pages.last.loadText())?.fullText ?? '';
    expect(last, contains('Name'), reason: 'header row repeats on every page');
    expect(await allText(s), contains('item299'));
    await s.dispose();
  });
}
