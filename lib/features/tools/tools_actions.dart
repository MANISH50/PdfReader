import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:printing/printing.dart';

import '../../core/models/document_ref.dart';
import '../../ui/design_system/design_system.dart';
import '../create/create_flow.dart';
import 'pdf_tools.dart';

String _mb(int bytes) => '${(bytes / (1024 * 1024)).toStringAsFixed(bytes < 10 * 1024 * 1024 ? 1 : 0)} MB';

/// Print through the system dialog (Android, iOS, Windows, macOS, Linux).
Future<void> printPdf(BuildContext context, DocumentRef doc, Future<Uint8List> Function() bytes) async {
  try {
    final data = await bytes();
    await Printing.layoutPdf(onLayout: (_) async => data, name: doc.displayName);
  } catch (_) {
    if (context.mounted) showAppSnackBar(context, 'Printing isn’t available on this device.');
  }
}

/// Reduce file size: choose a level, rasterise, keep only if smaller.
Future<void> reduceSize(
  BuildContext context,
  WidgetRef ref,
  DocumentRef doc,
  Future<Uint8List> Function() bytes,
) async {
  final level = await showAppBottomSheet<CompressLevel>(
    context,
    title: 'Reduce file size',
    builder: (c) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Space.md),
            child: Text(
              'Now ${_mb(doc.sizeBytes)}. Pages are saved as images, so text in the smaller copy '
              'can’t be selected or searched. Your original stays unchanged.',
              style: Theme.of(c).textTheme.bodyMedium,
            ),
          ),
          for (final l in CompressLevel.values)
            ListTile(
              key: Key('compress.${l.name}'),
              leading: Icon(switch (l) {
                CompressLevel.strong => Icons.compress_rounded,
                CompressLevel.medium => Icons.tune_rounded,
                CompressLevel.light => Icons.high_quality_rounded,
              }),
              title: Text(l.label),
              subtitle: Text('${l.dpi.round()} dpi'),
              onTap: () => Navigator.pop(c, l),
            ),
        ],
      ),
    ),
  );
  if (level == null || !context.mounted) return;
  await buildAndOpen(context, ref, '${p.basenameWithoutExtension(doc.displayName)} (smaller).pdf', () async {
    final src = await bytes();
    final out = await compressPdf(src, level);
    if (out.length >= src.length) {
      throw UserMessageException('This PDF is already small (${_mb(src.length)}); it couldn’t be reduced further.');
    }
    return out;
  }, progress: 'Reducing size…');
}

/// Watermark, page numbers, header and footer.
Future<void> stampDocument(
  BuildContext context,
  WidgetRef ref,
  DocumentRef doc,
  Future<Uint8List> Function() bytes,
) async {
  final options = await showDialog<PageStampOptions>(context: context, builder: (_) => const _StampDialog());
  if (options == null || options.isEmpty || !context.mounted) return;
  await buildAndOpen(
    context,
    ref,
    '${p.basenameWithoutExtension(doc.displayName)} (stamped).pdf',
    () async => stampPages(await bytes(), options),
    progress: 'Adding to every page…',
  );
}

class _StampDialog extends StatefulWidget {
  const _StampDialog();
  @override
  State<_StampDialog> createState() => _StampDialogState();
}

class _StampDialogState extends State<_StampDialog> {
  final _wm = TextEditingController();
  final _header = TextEditingController();
  final _footer = TextEditingController();
  var _numbers = true;
  var _pos = StampPosition.center;

  @override
  void dispose() {
    _wm.dispose();
    _header.dispose();
    _footer.dispose();
    super.dispose();
  }

  PageStampOptions get _options => PageStampOptions(
    watermark: _wm.text,
    pageNumbers: _numbers,
    pageNumberPosition: _pos,
    header: _header.text,
    footer: _footer.text,
  );

  @override
  Widget build(BuildContext context) {
    final o = _options;
    return AlertDialog(
      title: const Text('Watermark & page numbers'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              key: const Key('stamp.watermark'),
              controller: _wm,
              decoration: const InputDecoration(labelText: 'Watermark', hintText: 'e.g. CONFIDENTIAL'),
              onChanged: (_) => setState(() {}),
            ),
            SwitchListTile(
              key: const Key('stamp.numbers'),
              contentPadding: EdgeInsets.zero,
              title: const Text('Page numbers'),
              subtitle: const Text('“Page 1 of 10”'),
              value: _numbers,
              onChanged: (v) => setState(() => _numbers = v),
            ),
            if (_numbers)
              SegmentedButton<StampPosition>(
                segments: const [
                  ButtonSegment(value: StampPosition.left, label: Text('Left')),
                  ButtonSegment(value: StampPosition.center, label: Text('Centre')),
                  ButtonSegment(value: StampPosition.right, label: Text('Right')),
                ],
                selected: {_pos},
                showSelectedIcon: false,
                onSelectionChanged: (s) => setState(() => _pos = s.first),
              ),
            TextField(
              key: const Key('stamp.header'),
              controller: _header,
              decoration: const InputDecoration(labelText: 'Header (top of each page)'),
              onChanged: (_) => setState(() {}),
            ),
            TextField(
              key: const Key('stamp.footer'),
              controller: _footer,
              decoration: const InputDecoration(labelText: 'Footer (bottom of each page)'),
              onChanged: (_) => setState(() {}),
            ),
            if (!o.encodable)
              Padding(
                padding: const EdgeInsets.only(top: Space.sm),
                child: Text(
                  'Use Latin letters only (A–Z, accents, digits).',
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          key: const Key('stamp.apply'),
          onPressed: o.isEmpty || !o.encodable ? null : () => Navigator.pop(context, o),
          child: const Text('Apply'),
        ),
      ],
    );
  }
}
