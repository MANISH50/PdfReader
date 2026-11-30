import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../tools/read_aloud.dart';
import '../tools/tools_actions.dart';
import '../viewer/viewer_hooks.dart';
import 'editor_viewer_bridge.dart';

/// Plugs the editor (annotation overlay, edit toolbar, forms, save) into the
/// viewer; the default value of [viewerExtensionsProvider].
ViewerExtensions editorViewerExtensions(Ref ref) {
  final editor = ref.watch(editorBridgeProvider);
  return ViewerExtensions(
    pageOverlays: [(context, vc, page) => editor.overlay(vc.document, page.page, page.pdfToLocal)],
    onEdit: (context, vc, enabled) => editor.setEditing(vc.document, enabled),
    editToolbarBuilder: (context, vc) => editor.toolbar(context, vc.document),
    extraActions: [
      ViewerAction(
        id: 'print',
        label: 'Print',
        icon: Icons.print_outlined,
        onPressed: (c, vc) => unawaited(printPdf(c, vc.document, () => editor.currentBytes(vc.document, vc.pdf))),
      ),
      ViewerAction(
        id: 'read-aloud',
        label: 'Read aloud',
        icon: Icons.record_voice_over_outlined,
        onPressed: (c, vc) => unawaited(
          showReadAloud(
            c,
            partCount: vc.pdf.pages.length,
            startPart: vc.currentPage.value,
            loadPart: (n) async => (await vc.pdf.pages[n - 1].loadText())?.fullText ?? '',
            onPart: (n) => unawaited(vc.controller?.goToPage(pageNumber: n)),
          ),
        ),
      ),
      ViewerAction(
        id: 'reduce-size',
        label: 'Reduce file size',
        icon: Icons.compress_rounded,
        onPressed: (c, vc) =>
            unawaited(reduceSize(c, vc.ref!, vc.document, () => editor.currentBytes(vc.document, vc.pdf))),
      ),
      ViewerAction(
        id: 'stamp',
        label: 'Watermark & page numbers',
        icon: Icons.branding_watermark_outlined,
        onPressed: (c, vc) =>
            unawaited(stampDocument(c, vc.ref!, vc.document, () => editor.currentBytes(vc.document, vc.pdf))),
      ),
      ViewerAction(
        id: 'fill-form',
        label: 'Fill form',
        icon: Icons.edit_note,
        onPressed: (c, vc) => editor.fillForm(c, vc.document, vc.pdf),
      ),
      ViewerAction(
        id: 'save-annotated',
        label: 'Save copy with annotations',
        icon: Icons.save_alt,
        onPressed: (c, vc) async {
          final messenger = ScaffoldMessenger.maybeOf(c);
          try {
            await editor.saveAnnotated(vc.document, vc.pdf);
            messenger?.showSnackBar(
              const SnackBar(content: Text('Saved a copy with your annotations. Use Export or Share to send it.')),
            );
          } catch (_) {
            messenger?.showSnackBar(const SnackBar(content: Text('Could not save the copy.')));
          }
        },
      ),
    ],
  );
}
