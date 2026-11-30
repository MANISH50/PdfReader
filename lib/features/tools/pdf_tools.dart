// PDF tools: true redaction, reduce file size, watermark / page numbers /
// header & footer. Rendering uses pdfrx; new documents are composed with
// pdfrx's page assembly, which imports only the pages it is given (so
// removed content is not carried over).
import 'dart:ffi';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:ffi/ffi.dart';
import 'package:image/image.dart' as img;
import 'package:pdf/pdf.dart' as pdfpkg;
import 'package:pdf/widgets.dart' as pw;
import 'package:pdfium_dart/pdfium_dart.dart' show FPDF_DOCUMENT;
import 'package:pdfrx/pdfrx.dart';

import '../../core/security/limits.dart';
import '../editor/engine/pdfium_native.dart';
import '../editor/model/text_layout.dart' show helveticaWidth, isWinAnsiEncodable;

/// Renders [page] unrotated at [dpi] (pixel-capped) as an RGB image.
Future<img.Image> renderUnrotated(PdfPage page, {double dpi = 150}) async {
  final odd = page.rotation.index.isOdd;
  final uw = odd ? page.height : page.width, uh = odd ? page.width : page.height;
  var s = dpi / 72;
  if (uw * uh * s * s > SecurityLimits.maxRenderPixels) s = math.sqrt(SecurityLimits.maxRenderPixels / (uw * uh));
  final w = math.max(1, (uw * s).round()), h = math.max(1, (uh * s).round());
  final r = await page.render(
    width: w,
    height: h,
    fullWidth: w.toDouble(),
    fullHeight: h.toDouble(),
    backgroundColor: 0xFFFFFFFF,
    rotationOverride: PdfPageRotation.none,
  );
  if (r == null) throw const FormatException('render failed');
  try {
    return img.Image.fromBytes(
      width: r.width,
      height: r.height,
      bytes: Uint8List.fromList(r.pixels).buffer,
      numChannels: 4,
      order: img.ChannelOrder.bgra,
    ).convert(numChannels: 3);
  } finally {
    r.dispose();
  }
}

/// Builds a PDF whose pages are the given JPEG images at the given point
/// sizes (unrotated).
Future<Uint8List> _imagePagesPdf(List<({Uint8List jpg, double w, double h})> pages) {
  final doc = pw.Document(creator: 'PdfReader', producer: 'PdfReader');
  for (final p in pages) {
    final image = pw.MemoryImage(p.jpg);
    doc.addPage(
      pw.Page(
        pageFormat: pdfpkg.PdfPageFormat(p.w, p.h),
        margin: pw.EdgeInsets.zero,
        build: (_) => pw.Image(image, fit: pw.BoxFit.fill, width: p.w, height: p.h),
      ),
    );
  }
  return doc.save();
}

/// Replaces [doc]'s pages listed in [replace] (0-based index → page of
/// [other]) and returns the new document's bytes. All other pages are
/// imported as they are.
Future<Uint8List> _compose(PdfDocument doc, Map<int, PdfPage> replace) async {
  final out = await PdfDocument.createNew(sourceName: 'tools-new');
  try {
    out.pages = [
      for (var i = 0; i < doc.pages.length; i++)
        if (replace[i] case final r?) r.rotatedTo(doc.pages[i].rotation) else doc.pages[i],
    ];
    return await out.encodePdf();
  } finally {
    await out.dispose();
  }
}

/// True redaction: each page with [rects] (PDF points, unrotated, origin
/// bottom-left) becomes an image with the areas painted solid black, so the
/// text, images and annotations underneath are gone, not just covered.
/// Other pages are copied; document-level extras (bookmarks, form fields,
/// metadata) are not.
Future<Uint8List> applyRedactions(Uint8List bytes, Map<int, List<Rect>> rectsByPage, {double dpi = 150}) async {
  if (rectsByPage.isEmpty) return bytes;
  final doc = await PdfDocument.openData(bytes);
  try {
    final idx = <int>[];
    final images = <({Uint8List jpg, double w, double h})>[];
    for (final MapEntry(key: n, value: rects) in rectsByPage.entries) {
      if (n < 1 || n > doc.pages.length || rects.isEmpty) continue;
      final page = doc.pages[n - 1];
      final odd = page.rotation.index.isOdd;
      final uw = odd ? page.height : page.width, uh = odd ? page.width : page.height;
      final image = await renderUnrotated(page, dpi: dpi);
      final sx = image.width / uw, sy = image.height / uh;
      for (final r in rects) {
        final l = math.min(r.left, r.right), rr = math.max(r.left, r.right);
        final b = math.min(r.top, r.bottom), t = math.max(r.top, r.bottom);
        img.fillRect(
          image,
          x1: (l * sx).floor() - 1,
          y1: ((uh - t) * sy).floor() - 1,
          x2: (rr * sx).ceil() + 1,
          y2: ((uh - b) * sy).ceil() + 1,
          color: img.ColorRgb8(0, 0, 0),
        );
      }
      idx.add(n - 1);
      images.add((jpg: img.encodeJpg(image, quality: 85), w: uw, h: uh));
    }
    if (idx.isEmpty) return bytes;
    final imgDoc = await PdfDocument.openData(await _imagePagesPdf(images));
    try {
      return await _compose(doc, {for (var k = 0; k < idx.length; k++) idx[k]: imgDoc.pages[k]});
    } finally {
      await imgDoc.dispose();
    }
  } finally {
    await doc.dispose();
  }
}

enum CompressLevel {
  strong(dpi: 72, quality: 50, label: 'Smallest'),
  medium(dpi: 110, quality: 65, label: 'Balanced'),
  light(dpi: 150, quality: 80, label: 'Best quality');

  const CompressLevel({required this.dpi, required this.quality, required this.label});
  final double dpi;
  final int quality;
  final String label;
}

/// Reduce file size: every page becomes a JPEG image at [level]. Text is no
/// longer selectable or searchable. Returns the new bytes (the caller keeps
/// the original if this isn't smaller).
Future<Uint8List> compressPdf(
  Uint8List bytes,
  CompressLevel level, {
  void Function(int done, int total)? onProgress,
}) async {
  final doc = await PdfDocument.openData(bytes);
  try {
    final n = doc.pages.length;
    if (n > SecurityLimits.maxCreatePages) throw const FormatException('too many pages');
    final images = <({Uint8List jpg, double w, double h})>[];
    for (var i = 0; i < n; i++) {
      final page = doc.pages[i];
      final odd = page.rotation.index.isOdd;
      final image = await renderUnrotated(page, dpi: level.dpi);
      images.add((
        jpg: img.encodeJpg(image, quality: level.quality),
        w: odd ? page.height : page.width,
        h: odd ? page.width : page.height,
      ));
      onProgress?.call(i + 1, n);
    }
    final imgDoc = await PdfDocument.openData(await _imagePagesPdf(images));
    try {
      return await _compose(doc, {for (var i = 0; i < n; i++) i: imgDoc.pages[i]});
    } finally {
      await imgDoc.dispose();
    }
  } finally {
    await doc.dispose();
  }
}

enum StampPosition { left, center, right }

/// Watermark, page numbers and header / footer added to every page as real
/// PDF text (Helvetica, Latin characters).
class PageStampOptions {
  const PageStampOptions({
    this.watermark = '',
    this.watermarkOpacity = 0.18,
    this.pageNumbers = false,
    this.pageNumberFormat = 'Page {n} of {total}',
    this.pageNumberPosition = StampPosition.center,
    this.header = '',
    this.footer = '',
    this.fontSize = 10,
  });
  final String watermark;
  final double watermarkOpacity;
  final bool pageNumbers;
  final String pageNumberFormat;
  final StampPosition pageNumberPosition;
  final String header, footer;
  final double fontSize;

  bool get isEmpty => watermark.trim().isEmpty && !pageNumbers && header.trim().isEmpty && footer.trim().isEmpty;

  /// Texts that can't be drawn with the built-in font.
  bool get encodable =>
      isWinAnsiEncodable(watermark) &&
      isWinAnsiEncodable(header) &&
      isWinAnsiEncodable(footer) &&
      isWinAnsiEncodable(pageNumberFormat);
}

Future<Uint8List> stampPages(Uint8List bytes, PageStampOptions o) =>
    o.isEmpty ? Future.value(bytes) : NativePdf.edit(bytes, o, _stampTask);

void _stampTask(FPDF_DOCUMENT doc, PageStampOptions o) {
  final p = NativePdf.pdfium;
  final arena = Arena();
  try {
    final font = p.FPDFText_LoadStandardFont(doc, 'Helvetica'.toNativeUtf8(allocator: arena).cast());
    final bold = p.FPDFText_LoadStandardFont(doc, 'Helvetica-Bold'.toNativeUtf8(allocator: arena).cast());
    if (font == nullptr) return;
    final total = p.FPDF_GetPageCount(doc);
    for (var i = 0; i < total; i++) {
      final page = p.FPDF_LoadPage(doc, i);
      if (page == nullptr) continue;
      try {
        final box = NativePdf.withRect((r) {
          p.FPDF_GetPageBoundingBox(page, r);
          return Rect.fromLTRB(r.ref.left, r.ref.bottom, r.ref.right, r.ref.top);
        });
        // Draw in the page's displayed orientation: rotate our frame with /Rotate.
        final rot = p.FPDFPage_GetRotation(page).clamp(0, 3);
        final odd = rot.isOdd;
        final vw = odd ? box.height : box.width, vh = odd ? box.width : box.height;

        // Map a point in the displayed (vw×vh, y-up) frame to user space.
        (double, double) map(double x, double y) => switch (rot) {
          1 => (box.left + vh - y, box.bottom + x),
          2 => (box.right - x, box.top - y),
          3 => (box.left + y, box.top - x),
          _ => (box.left + x, box.bottom + y),
        };
        void text(
          String s,
          double x,
          double y,
          double size, {
          double angle = 0,
          double alpha = 1,
          bool useBold = false,
        }) {
          if (s.isEmpty) return;
          final obj = p.FPDFPageObj_CreateTextObj(doc, useBold && bold != nullptr ? bold : font, size);
          if (obj == nullptr) return;
          final w = NativePdf.wide(s);
          try {
            p.FPDFText_SetText(obj, w);
          } finally {
            calloc.free(w);
          }
          final grey = alpha < 1 ? 120 : 60;
          p.FPDFPageObj_SetFillColor(obj, grey, grey, grey, (alpha * 255).round().clamp(0, 255));
          final t = angle + rot * math.pi / 2; // displayed angle → user space
          final cs = math.cos(t), sn = math.sin(t);
          final (ux, uy) = map(x, y);
          p.FPDFPageObj_Transform(obj, cs, sn, -sn, cs, ux, uy);
          p.FPDFPage_InsertObject(page, obj);
        }

        double xFor(StampPosition pos, double width) => switch (pos) {
          StampPosition.left => 36,
          StampPosition.center => (vw - width) / 2,
          StampPosition.right => vw - 36 - width,
        };
        final fs = o.fontSize;
        if (o.header.trim().isNotEmpty) {
          final s = o.header.trim();
          text(s, xFor(StampPosition.center, helveticaWidth(s, fs)), vh - 24 - fs, fs);
        }
        if (o.footer.trim().isNotEmpty) {
          final s = o.footer.trim();
          final pos = o.pageNumbers && o.pageNumberPosition == StampPosition.center
              ? StampPosition.left
              : StampPosition.center;
          text(s, xFor(pos, helveticaWidth(s, fs)), 22, fs);
        }
        if (o.pageNumbers) {
          final s = o.pageNumberFormat.replaceAll('{n}', '${i + 1}').replaceAll('{total}', '$total');
          text(s, xFor(o.pageNumberPosition, helveticaWidth(s, fs)), 22, fs);
        }
        if (o.watermark.trim().isNotEmpty) {
          final s = o.watermark.trim();
          final diag = math.sqrt(vw * vw + vh * vh);
          final size = (diag * 0.75 / math.max(1, helveticaWidth(s, 1))).clamp(12.0, 160.0);
          final angle = math.atan2(vh, vw);
          final tw = helveticaWidth(s, size);
          // Centre the baseline-left origin on the page centre along the diagonal.
          final x = vw / 2 - math.cos(angle) * tw / 2 + math.sin(angle) * size * 0.35;
          final y = vh / 2 - math.sin(angle) * tw / 2 - math.cos(angle) * size * 0.35;
          text(s, x, y, size, angle: angle, alpha: o.watermarkOpacity, useBold: true);
        }
        p.FPDFPage_GenerateContent(page);
      } finally {
        p.FPDF_ClosePage(page);
      }
    }
    if (bold != nullptr) p.FPDFFont_Close(bold);
    p.FPDFFont_Close(font);
  } finally {
    arena.releaseAll();
  }
}
