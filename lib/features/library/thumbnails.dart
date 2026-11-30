import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';

import '../../core/documents/document_kind.dart';
import '../../core/models/document_ref.dart';
import '../../core/providers.dart';

/// Private folder for first-page thumbnails (null when storage isn't set up,
/// e.g. in widget tests).
final thumbnailDirProvider = Provider<Directory?>((ref) {
  try {
    return Directory(p.join(ref.watch(appDirsProvider).data.path, 'thumbs'));
  } catch (_) {
    return null;
  }
});

Future<void> _queue = Future.value();

/// Renders page 1 of [doc] to a small PNG once and caches it. Returns the
/// cached file, or null (encrypted, damaged, not a PDF…).
Future<File?> pdfThumbnail(Directory dir, DocumentRef doc, {int width = 180}) {
  final out = File(p.join(dir.path, '${doc.id.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_')}.png'));
  final c = Completer<File?>();
  // One at a time so a long library doesn't open many PDFs at once.
  _queue = _queue.then((_) async {
    try {
      if (await out.exists()) return c.complete(out);
      if (doc.kind != DocumentKind.pdf || !await File(doc.path).exists()) return c.complete(null);
      final pdf = await PdfDocument.openFile(doc.path);
      try {
        final page = pdf.pages.first;
        final h = (width * page.height / page.width).round().clamp(1, width * 3);
        final img = await page.render(
          width: width,
          height: h,
          fullWidth: width.toDouble(),
          fullHeight: h.toDouble(),
          backgroundColor: 0xFFFFFFFF,
        );
        if (img == null) return c.complete(null);
        try {
          final ui.Image image = await img.createImage();
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          image.dispose();
          if (data == null) return c.complete(null);
          await dir.create(recursive: true);
          await out.writeAsBytes(data.buffer.asUint8List(), flush: true);
          c.complete(out);
        } finally {
          img.dispose();
        }
      } finally {
        await pdf.dispose();
      }
    } catch (_) {
      if (!c.isCompleted) c.complete(null);
    }
  });
  return c.future;
}

/// First-page preview for a recent PDF; null child → placeholder.
class PdfThumbnail extends ConsumerStatefulWidget {
  const PdfThumbnail({super.key, required this.doc});
  final DocumentRef doc;
  @override
  ConsumerState<PdfThumbnail> createState() => _PdfThumbnailState();
}

class _PdfThumbnailState extends ConsumerState<PdfThumbnail> {
  File? _file;

  @override
  void initState() {
    super.initState();
    final dir = ref.read(thumbnailDirProvider);
    if (dir == null || widget.doc.kind != DocumentKind.pdf) return;
    unawaited(
      pdfThumbnail(dir, widget.doc).then((f) {
        if (mounted && f != null) setState(() => _file = f);
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final f = _file;
    if (f == null) return const SizedBox.shrink();
    return Image.file(
      f,
      fit: BoxFit.cover,
      alignment: Alignment.topCenter,
      gaplessPlayback: true,
      errorBuilder: (_, _, _) => const SizedBox.shrink(),
    );
  }
}
