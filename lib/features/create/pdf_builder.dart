// Builds new PDFs (Create PDF): from images, from parsed documents
// (Word / Markdown / text / Excel / CSV) and from typed text or blank pages.
// Pure Dart (package:pdf + package:image); safe to run in Isolate.run.
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../../core/security/limits.dart';
import '../reader/reader_model.dart';

enum CreatePageSize { a4, letter, fit }

enum CreateFailure { noInput, imageTooLarge, badImage, tooManyPages }

class CreateException implements Exception {
  const CreateException(this.failure, [this.detail]);
  final CreateFailure failure;
  final String? detail;
  @override
  String toString() => 'CreateException($failure${detail == null ? '' : ', $detail'})';
}

/// Font bytes (Noto Sans) so non-ASCII text renders; loaded from assets by
/// the caller and passed in (isolates can't read the asset bundle).
class CreateFonts {
  const CreateFonts({required this.regular, required this.bold});
  final ByteData regular, bold;

  pw.ThemeData theme({double fontSize = 11}) => pw.ThemeData.withFont(
    base: pw.Font.ttf(regular),
    bold: pw.Font.ttf(bold),
    italic: pw.Font.ttf(regular),
    boldItalic: pw.Font.ttf(bold),
  ).copyWith(defaultTextStyle: pw.TextStyle(fontSize: fontSize));
}

PdfPageFormat _format(CreatePageSize s, {bool landscape = false}) {
  final f = s == CreatePageSize.letter ? PdfPageFormat.letter : PdfPageFormat.a4;
  return landscape ? f.landscape : f;
}

/// One input image with a user rotation in quarter turns (clockwise).
class CreateImage {
  const CreateImage(this.bytes, {this.quarterTurns = 0, this.name = ''});
  final Uint8List bytes;
  final int quarterTurns;
  final String name;
}

/// Decodes [bytes] under the pixel cap, applies EXIF orientation and
/// [quarterTurns], and re-encodes as JPEG (drops all metadata incl. GPS).
img.Image decodeForPdf(Uint8List bytes, {int quarterTurns = 0, int maxPixels = SecurityLimits.maxImportImagePixels}) {
  final decoder = img.findDecoderForData(bytes);
  if (decoder == null) throw const CreateException(CreateFailure.badImage);
  final info = decoder.startDecode(bytes);
  if (info == null || info.width <= 0 || info.height <= 0) throw const CreateException(CreateFailure.badImage);
  if (info.width * info.height > maxPixels) throw const CreateException(CreateFailure.imageTooLarge);
  img.Image? image;
  try {
    image = decoder.decode(bytes, frame: 0);
  } catch (_) {
    image = null;
  }
  if (image == null) throw const CreateException(CreateFailure.badImage);
  image = img.bakeOrientation(image);
  // Drop every bit of metadata (EXIF incl. GPS, text chunks) before re-encoding.
  image.exif = img.ExifData();
  image.textData = null;
  final turns = quarterTurns % 4;
  if (turns != 0) image = img.copyRotate(image, angle: 90 * turns);
  // Flatten transparency on white so PNG cut-outs don't print black.
  if (image.hasAlpha) {
    final bg = img.Image(width: image.width, height: image.height)..clear(img.ColorRgb8(255, 255, 255));
    image = img.compositeImage(bg, image);
  }
  return image;
}

/// Images → PDF, one image per page.
Future<Uint8List> imagesToPdf(
  List<CreateImage> images, {
  CreatePageSize pageSize = CreatePageSize.a4,
  bool margin = true,
}) async {
  if (images.isEmpty) throw const CreateException(CreateFailure.noInput);
  if (images.length > SecurityLimits.maxCreateImages) throw const CreateException(CreateFailure.tooManyPages);
  final doc = pw.Document(title: 'Images', creator: 'PdfReader', producer: 'PdfReader');
  for (final ci in images) {
    final image = decodeForPdf(ci.bytes, quarterTurns: ci.quarterTurns);
    final jpg = img.encodeJpg(image, quality: 90);
    final mem = pw.MemoryImage(jpg);
    final m = margin ? 24.0 : 0.0;
    final PdfPageFormat format;
    if (pageSize == CreatePageSize.fit) {
      // 1 px = 0.75 pt (96 dpi), page at most 14400 pt.
      final scale = math.min(0.75, SecurityLimits.maxPageSidePt / math.max(image.width, image.height));
      format = PdfPageFormat(image.width * scale + 2 * m, image.height * scale + 2 * m);
    } else {
      format = _format(pageSize, landscape: image.width > image.height);
    }
    doc.addPage(
      pw.Page(
        pageFormat: format.copyWith(marginLeft: m, marginRight: m, marginTop: m, marginBottom: m),
        build: (_) => pw.Center(child: pw.Image(mem, fit: pw.BoxFit.contain)),
      ),
    );
  }
  return doc.save();
}

/// Typed text (title + body) or [blankPages] empty pages → PDF.
Future<Uint8List> textToPdf({
  required CreateFonts fonts,
  String title = '',
  String body = '',
  int blankPages = 1,
  CreatePageSize pageSize = CreatePageSize.a4,
}) async {
  final format = _format(pageSize == CreatePageSize.fit ? CreatePageSize.a4 : pageSize);
  final doc = pw.Document(title: title.isEmpty ? null : title, creator: 'PdfReader', producer: 'PdfReader');
  if (title.trim().isEmpty && body.trim().isEmpty) {
    final n = blankPages.clamp(1, SecurityLimits.maxCreatePages);
    for (var i = 0; i < n; i++) {
      doc.addPage(pw.Page(pageFormat: format, build: (_) => pw.SizedBox()));
    }
    return doc.save();
  }
  _multi(doc, fonts, format, [
    if (title.trim().isNotEmpty)
      pw.Padding(
        padding: const pw.EdgeInsets.only(bottom: 12),
        child: pw.Text(title.trim(), style: pw.TextStyle(fontSize: 22, fontWeight: pw.FontWeight.bold)),
      ),
    for (final para in body.split('\n'))
      pw.Padding(padding: const pw.EdgeInsets.only(bottom: 4), child: pw.Text(para.isEmpty ? ' ' : para)),
  ]);
  return doc.save();
}

void _multi(
  pw.Document doc,
  CreateFonts fonts,
  PdfPageFormat format,
  List<pw.Widget> children, {
  double fontSize = 11,
}) {
  doc.addPage(
    pw.MultiPage(
      pageFormat: format.copyWith(marginLeft: 48, marginRight: 48, marginTop: 48, marginBottom: 48),
      theme: fonts.theme(fontSize: fontSize),
      maxPages: SecurityLimits.maxCreatePages,
      build: (_) => children,
    ),
  );
}

/// A parsed document (reader blocks or sheets) → PDF.
Future<Uint8List> documentToPdf(
  ReaderDocument d, {
  required CreateFonts fonts,
  String title = '',
  CreatePageSize pageSize = CreatePageSize.a4,
}) async {
  final doc = pw.Document(title: title.isEmpty ? null : title, creator: 'PdfReader', producer: 'PdfReader');
  final size = pageSize == CreatePageSize.fit ? CreatePageSize.a4 : pageSize;
  try {
    final sheets = d.sheets;
    if (sheets != null) {
      for (final s in sheets) {
        _sheet(doc, fonts, s, size, showName: sheets.length > 1);
      }
    } else {
      final widgets = <pw.Widget>[for (final b in d.blocks) ?_block(b)];
      if (widgets.isEmpty) widgets.add(pw.Text(' '));
      _multi(doc, fonts, _format(size), widgets, fontSize: d.monospace ? 9 : 11);
    }
    return await doc.save();
  } on CreateException {
    rethrow;
  } catch (e) {
    // MultiPage overflow (one row/paragraph larger than a page) and similar.
    throw CreateException(CreateFailure.tooManyPages, '$e');
  }
}

pw.Widget? _block(RBlock b) {
  switch (b) {
    case TextBlock():
      if (b.spans.every((s) => s.text.isEmpty)) return pw.SizedBox(height: 6);
      final size = switch (b.headingLevel) {
        1 => 20.0,
        2 => 17.0,
        3 => 15.0,
        4 || 5 || 6 => 13.0,
        _ => 11.0,
      };
      final text = pw.RichText(
        text: pw.TextSpan(
          style: pw.TextStyle(fontSize: size, fontWeight: b.headingLevel > 0 ? pw.FontWeight.bold : null),
          children: [
            if (b.marker case final m?) pw.TextSpan(text: '$m '),
            for (final s in b.spans) _span(s),
          ],
        ),
      );
      return pw.Padding(
        padding: pw.EdgeInsets.only(left: 16.0 * (b.indent + b.quoteDepth), top: b.headingLevel > 0 ? 8 : 0, bottom: 4),
        child: text,
      );
    case LineBlock():
      return pw.Padding(
        padding: pw.EdgeInsets.only(top: b.gapBefore ? 6 : 0),
        child: pw.Text(b.text.isEmpty ? ' ' : b.text),
      );
    case CodeBlock():
      return pw.Container(
        margin: pw.EdgeInsets.only(left: 16.0 * b.indent, bottom: 6),
        padding: const pw.EdgeInsets.all(6),
        color: PdfColors.grey200,
        child: pw.Text(b.text, style: const pw.TextStyle(fontSize: 9)),
      );
    case TableBlock():
      if (b.rows.isEmpty) return null;
      return pw.Padding(
        padding: const pw.EdgeInsets.only(bottom: 8),
        child: pw.Table(
          border: pw.TableBorder.all(color: PdfColors.grey400, width: 0.5),
          children: [
            for (var r = 0; r < b.rows.length; r++)
              pw.TableRow(
                repeat: r < b.headerRows,
                children: [
                  for (var c = 0; c < b.columnCount; c++)
                    pw.Padding(
                      padding: const pw.EdgeInsets.all(3),
                      child: pw.Text(
                        c < b.rows[r].length ? b.rows[r][c].map(spansText).join('\n') : '',
                        style: pw.TextStyle(fontSize: 9, fontWeight: r < b.headerRows ? pw.FontWeight.bold : null),
                      ),
                    ),
                ],
              ),
          ],
        ),
      );
    case RuleBlock():
      return pw.Divider(color: PdfColors.grey400);
    case PageBreakBlock():
      return pw.NewPage();
    case ImageBlock():
      final bytes = b.bytes;
      if (bytes == null) return b.alt.isEmpty ? null : pw.Text('[${b.alt}]');
      try {
        final image = decodeForPdf(bytes, maxPixels: SecurityLimits.maxRenderPixels);
        return pw.Padding(
          padding: const pw.EdgeInsets.symmetric(vertical: 4),
          child: pw.Image(pw.MemoryImage(img.encodeJpg(image, quality: 85)), fit: pw.BoxFit.scaleDown),
        );
      } catch (_) {
        return b.alt.isEmpty ? null : pw.Text('[${b.alt}]');
      }
  }
}

pw.InlineSpan _span(RSpan s) => pw.TextSpan(
  text: s.imageAlt != null ? (s.imageAlt!.isEmpty ? '' : '[${s.imageAlt}]') : s.text,
  style: pw.TextStyle(
    fontWeight: s.bold ? pw.FontWeight.bold : null,
    fontStyle: s.italic ? pw.FontStyle.italic : null,
    decoration: s.underline ? pw.TextDecoration.underline : (s.strike ? pw.TextDecoration.lineThrough : null),
    color: s.link != null ? PdfColors.blue800 : null,
  ),
);

/// Relative column widths (in characters) from the first 200 rows.
List<double> sheetColumnWidths(SheetData s) {
  final w = List<double>.filled(s.columnCount, 4);
  final n = math.min(s.rows.length, 200);
  for (var r = 0; r < n; r++) {
    final row = s.rows[r];
    for (var c = 0; c < row.length && c < w.length; c++) {
      final len = row[c].length.toDouble();
      if (len > w[c]) w[c] = len;
    }
  }
  return [for (final x in w) x.clamp(4, 40).toDouble()];
}

void _sheet(pw.Document doc, CreateFonts fonts, SheetData s, CreatePageSize size, {required bool showName}) {
  final cols = s.columnCount;
  final rows = s.rows.length > SecurityLimits.maxCreateSheetRows
      ? s.rows.sublist(0, SecurityLimits.maxCreateSheetRows)
      : s.rows;
  final cut = s.truncated || rows.length < s.rows.length;
  final fontSize = cols > 14 ? 6.5 : (cols > 8 ? 7.5 : 9.0);
  final widths = sheetColumnWidths(s);
  final format = _format(size, landscape: cols > 6);
  pw.Widget cell(String t, {bool header = false}) => pw.Padding(
    padding: const pw.EdgeInsets.symmetric(horizontal: 3, vertical: 2),
    child: pw.Text(
      t,
      maxLines: 3,
      style: pw.TextStyle(fontSize: fontSize, fontWeight: header ? pw.FontWeight.bold : null),
    ),
  );
  doc.addPage(
    pw.MultiPage(
      pageFormat: format.copyWith(marginLeft: 28, marginRight: 28, marginTop: 28, marginBottom: 28),
      theme: fonts.theme(fontSize: fontSize),
      maxPages: SecurityLimits.maxCreatePages,
      build: (_) => [
        if (showName)
          pw.Padding(
            padding: const pw.EdgeInsets.only(bottom: 6),
            child: pw.Text(s.name, style: pw.TextStyle(fontSize: 13, fontWeight: pw.FontWeight.bold)),
          ),
        if (cols == 0)
          pw.Text('(empty sheet)')
        else
          pw.Table(
            border: pw.TableBorder.all(color: PdfColors.grey400, width: 0.4),
            columnWidths: {for (var c = 0; c < cols; c++) c: pw.FlexColumnWidth(widths[c])},
            children: [
              for (var r = 0; r < rows.length; r++)
                pw.TableRow(
                  repeat: r == 0,
                  decoration: r == 0 ? const pw.BoxDecoration(color: PdfColors.grey200) : null,
                  children: [for (var c = 0; c < cols; c++) cell(c < rows[r].length ? rows[r][c] : '', header: r == 0)],
                ),
            ],
          ),
        if (cut)
          pw.Padding(
            padding: const pw.EdgeInsets.only(top: 6),
            child: pw.Text(
              'Showing the first ${rows.length} rows.',
              style: const pw.TextStyle(color: PdfColors.grey700),
            ),
          ),
      ],
    ),
  );
}
