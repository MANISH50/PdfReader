import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import '../../core/documents/document_kind.dart';
import '../../core/models/document_ref.dart';
import '../../core/providers.dart';
import '../../platform/file_names.dart';
import '../../ui/design_system/design_system.dart';
import '../library/open_document.dart';
import '../reader/reader_loader.dart';
import '../reader/reader_model.dart';
import 'pdf_builder.dart';

Future<CreateFonts> loadCreateFonts() async => CreateFonts(
  regular: await rootBundle.load('assets/fonts/NotoSans-Regular.ttf'),
  bold: await rootBundle.load('assets/fonts/NotoSans-Bold.ttf'),
);

/// An error whose [message] can be shown to the user as is.
class UserMessageException implements Exception {
  const UserMessageException(this.message);
  final String message;
}

String createFailureText(Object e) {
  if (e is UserMessageException) return e.message;
  if (e is CreateException) {
    return switch (e.failure) {
      CreateFailure.noInput => 'Nothing to put in the PDF.',
      CreateFailure.imageTooLarge => 'One of the images is too large.',
      CreateFailure.badImage => 'One of the files isn’t an image PdfReader can read.',
      CreateFailure.tooManyPages => 'The PDF would be too long or a part is too big for a page.',
    };
  }
  return 'Couldn’t create the PDF.';
}

/// Home "Create" sheet.
Future<void> showCreateSheet(BuildContext context, WidgetRef ref) async {
  final choice = await showAppBottomSheet<String>(
    context,
    title: 'Create PDF',
    builder: (c) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (key, icon, title, sub, color) in [
            ('images', Icons.photo_library_rounded, 'From photos or images', 'One image per page', 'PDF'),
            ('document', Icons.description_rounded, 'From a document', 'Word, Excel, CSV, Markdown or text', 'DOC'),
            ('text', Icons.edit_note_rounded, 'Blank or typed pages', 'Write text or add empty pages', 'MD'),
          ])
            ListTile(
              key: Key('create.$key'),
              leading: IconBadge(icon, color: FileTypeStyle.color(color)),
              title: Text(title),
              subtitle: Text(sub),
              onTap: () => Navigator.pop(c, key),
            ),
          const SizedBox(height: Space.sm),
        ],
      ),
    ),
  );
  if (!context.mounted) return;
  switch (choice) {
    case 'images':
      await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const CreateImagesScreen()));
    case 'document':
      final docs = await pickAndImport(context, ref, anyDocument: true);
      if (docs == null || docs.isEmpty || !context.mounted) return;
      final doc = docs.first;
      if (doc.kind == DocumentKind.pdf) {
        showAppSnackBar(context, 'That file is already a PDF.');
        await openInViewer(context, ref, doc);
        return;
      }
      await convertDocumentToPdf(context, ref, doc);
    case 'text':
      await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const CreateTextScreen()));
  }
}

/// Converts a Word/Excel/CSV/Markdown/text document to PDF and opens it.
Future<void> convertDocumentToPdf(BuildContext context, WidgetRef ref, DocumentRef doc, {ReaderDocument? parsed}) =>
    buildAndOpen(context, ref, '${p.basenameWithoutExtension(doc.displayName)}.pdf', () async {
      final d = parsed ?? await loadReaderDocument(doc);
      final fonts = await loadCreateFonts();
      final title = p.basenameWithoutExtension(doc.displayName);
      return Isolate.run(() => documentToPdf(d, fonts: fonts, title: title));
    });

/// Runs [build] behind a progress dialog, saves the bytes privately as
/// [name], imports and opens the new PDF.
Future<void> buildAndOpen(BuildContext context, WidgetRef ref, String name, Future<Uint8List> Function() build,
    {String progress = 'Creating PDF…'}) async {
  final nav = Navigator.of(context, rootNavigator: true);
  final dialog = showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => PopScope(
      canPop: false,
      child: AlertDialog(
        content: Row(
          children: [
            const CircularProgressIndicator(),
            const SizedBox(width: Space.lg),
            Flexible(child: Text(progress)),
          ],
        ),
      ),
    ),
  );
  DocumentRef? doc;
  Object? error;
  try {
    final bytes = await build();
    final dirs = ref.read(appDirsProvider);
    final dir = Directory(p.join(dirs.inbox.path, 'cr_${DateTime.now().microsecondsSinceEpoch}'));
    await dir.create(recursive: true);
    final fileName = pdfFileName(name);
    final path = p.join(dir.path, fileName);
    await File(path).writeAsBytes(bytes, flush: true);
    doc = await ref.read(documentServiceProvider).importFile(path, displayName: fileName);
  } catch (e) {
    error = e;
  }
  nav.pop();
  await dialog;
  if (!context.mounted) return;
  if (doc == null) {
    showAppSnackBar(
        context,
        error is CreateException || error is UserMessageException
            ? createFailureText(error!)
            : friendlyOpenError(error ?? ''));
    return;
  }
  await openInViewer(context, ref, doc);
}

Widget _pageSizePicker(CreatePageSize value, ValueChanged<CreatePageSize> onChanged, {bool fit = true}) =>
    SegmentedButton<CreatePageSize>(
      key: const Key('create.pageSize'),
      segments: [
        const ButtonSegment(value: CreatePageSize.a4, label: Text('A4')),
        const ButtonSegment(value: CreatePageSize.letter, label: Text('Letter')),
        if (fit) const ButtonSegment(value: CreatePageSize.fit, label: Text('Fit image')),
      ],
      selected: {value},
      showSelectedIcon: false,
      onSelectionChanged: (s) => onChanged(s.first),
    );

class _Img {
  _Img(this.path, this.bytes);
  final String path;
  final Uint8List bytes;
  int turns = 0;
}

/// Images → PDF: reorder, rotate, remove, page size, margins.
class CreateImagesScreen extends ConsumerStatefulWidget {
  const CreateImagesScreen({super.key});
  @override
  ConsumerState<CreateImagesScreen> createState() => _CreateImagesScreenState();
}

class _CreateImagesScreenState extends ConsumerState<CreateImagesScreen> {
  final _items = <_Img>[];
  var _size = CreatePageSize.a4;
  var _margin = true;
  var _picking = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _add());
  }

  Future<void> _add() async {
    if (_picking) return;
    setState(() => _picking = true);
    try {
      final paths = await ref.read(filePickServiceProvider).pickImages();
      final added = <_Img>[];
      for (final path in paths) {
        added.add(_Img(path, await File(path).readAsBytes()));
      }
      if (mounted) setState(() => _items.addAll(added));
    } catch (_) {
      if (mounted) showAppSnackBar(context, 'Couldn’t add those images.');
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  static bool get _hasCamera =>
      defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.iOS;

  /// Take a photo with the system camera app (no camera permission needed
  /// on Android: the camera app returns the picture).
  Future<void> _takePhoto() async {
    try {
      final shot = await ImagePicker().pickImage(source: ImageSource.camera, imageQuality: 92, maxWidth: 4000);
      if (shot == null) return;
      final bytes = await shot.readAsBytes();
      if (mounted) setState(() => _items.add(_Img(shot.path, bytes)));
    } catch (_) {
      if (mounted) showAppSnackBar(context, 'The camera isn’t available.');
    }
  }

  Future<void> _create() async {
    final input = [for (final i in _items) CreateImage(i.bytes, quarterTurns: i.turns, name: p.basename(i.path))];
    final size = _size, margin = _margin;
    final name = _items.length == 1 ? '${p.basenameWithoutExtension(_items.first.path)}.pdf' : 'Images.pdf';
    await buildAndOpen(context, ref, name, () => Isolate.run(() => imagesToPdf(input, pageSize: size, margin: margin)));
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Images to PDF'),
        actions: [
          if (_hasCamera)
            IconButton(
              key: const Key('create.camera'),
              tooltip: 'Take a photo',
              icon: const Icon(Icons.photo_camera_outlined),
              onPressed: _picking ? null : _takePhoto,
            ),
          IconButton(
            key: const Key('create.addImages'),
            tooltip: 'Add images',
            icon: const Icon(Icons.add_photo_alternate_outlined),
            onPressed: _picking ? null : _add,
          ),
        ],
      ),
      body: _items.isEmpty
          ? Center(
              child: EmptyState(
                icon: Icons.photo_library_outlined,
                title: 'No images yet',
                message: 'Add photos or images. Each one becomes a page.',
                action: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    PrimaryButton(label: 'Add images', icon: Icons.add, busy: _picking, onPressed: _add),
                    if (_hasCamera)
                      TextButton.icon(
                        onPressed: _picking ? null : _takePhoto,
                        icon: const Icon(Icons.photo_camera_outlined),
                        label: const Text('Take a photo'),
                      ),
                  ],
                ),
              ),
            )
          : ReorderableListView.builder(
              padding: const EdgeInsets.symmetric(vertical: Space.sm),
              itemCount: _items.length,
              onReorderItem: (a, b) => setState(() => _items.insert(b, _items.removeAt(a))),
              itemBuilder: (_, i) {
                final it = _items[i];
                return ListTile(
                  key: ObjectKey(it),
                  leading: ClipRRect(
                    borderRadius: BorderRadius.circular(Radii.sm),
                    child: SizedBox(
                      width: 48,
                      height: 48,
                      child: RotatedBox(
                        quarterTurns: it.turns,
                        child: Image.memory(
                          it.bytes,
                          cacheWidth: 96,
                          fit: BoxFit.cover,
                          gaplessPlayback: true,
                          errorBuilder: (_, _, _) => const Icon(Icons.broken_image_outlined),
                        ),
                      ),
                    ),
                  ),
                  title: Text('Page ${i + 1}'),
                  subtitle: Text(p.basename(it.path), maxLines: 1, overflow: TextOverflow.ellipsis),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: 'Rotate',
                        icon: const Icon(Icons.rotate_right_rounded),
                        onPressed: () => setState(() => it.turns = (it.turns + 1) % 4),
                      ),
                      IconButton(
                        tooltip: 'Remove',
                        icon: const Icon(Icons.delete_outline_rounded),
                        onPressed: () => setState(() => _items.removeAt(i)),
                      ),
                      const SizedBox(width: Space.lg),
                    ],
                  ),
                );
              },
            ),
      bottomNavigationBar: _items.isEmpty
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(Space.md, Space.sm, Space.md, Space.md),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _pageSizePicker(_size, (v) => setState(() => _size = v)),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text('Margins', style: t.textTheme.bodyLarge),
                      value: _margin,
                      onChanged: (v) => setState(() => _margin = v),
                    ),
                    SizedBox(
                      width: double.infinity,
                      child: PrimaryButton(
                        key: const Key('create.go'),
                        label: 'Create PDF (${_items.length} ${_items.length == 1 ? 'page' : 'pages'})',
                        icon: Icons.picture_as_pdf_rounded,
                        onPressed: _create,
                      ),
                    ),
                  ],
                ),
              ),
            ),
    );
  }
}

/// Blank or typed pages → PDF.
class CreateTextScreen extends ConsumerStatefulWidget {
  const CreateTextScreen({super.key});
  @override
  ConsumerState<CreateTextScreen> createState() => _CreateTextScreenState();
}

class _CreateTextScreenState extends ConsumerState<CreateTextScreen> {
  final _title = TextEditingController();
  final _body = TextEditingController();
  var _size = CreatePageSize.a4;
  var _blank = 1;

  @override
  void dispose() {
    _title.dispose();
    _body.dispose();
    super.dispose();
  }

  bool get _empty => _title.text.trim().isEmpty && _body.text.trim().isEmpty;

  Future<void> _create() async {
    final title = _title.text, body = _body.text, size = _size, blank = _blank;
    final name = title.trim().isEmpty ? (_empty ? 'Blank.pdf' : 'Document.pdf') : '${title.trim()}.pdf';
    final fonts = await loadCreateFonts();
    if (!mounted) return;
    await buildAndOpen(
      context,
      ref,
      sanitizeDisplayName(name),
      () => Isolate.run(() => textToPdf(fonts: fonts, title: title, body: body, blankPages: blank, pageSize: size)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('New PDF')),
      body: ListView(
        padding: const EdgeInsets.all(Space.md),
        children: [
          TextField(
            key: const Key('create.title'),
            controller: _title,
            decoration: const InputDecoration(labelText: 'Title (optional)'),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: Space.md),
          TextField(
            key: const Key('create.body'),
            controller: _body,
            minLines: 8,
            maxLines: null,
            keyboardType: TextInputType.multiline,
            decoration: const InputDecoration(
              labelText: 'Text (optional)',
              hintText: 'Leave empty for blank pages you can write or sign on.',
              alignLabelWithHint: true,
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: Space.md),
          _pageSizePicker(_size, (v) => setState(() => _size = v), fit: false),
          if (_empty) ...[
            const SizedBox(height: Space.sm),
            Row(
              children: [
                const Expanded(child: Text('Blank pages')),
                IconButton(
                  tooltip: 'Fewer pages',
                  icon: const Icon(Icons.remove_circle_outline),
                  onPressed: _blank > 1 ? () => setState(() => _blank--) : null,
                ),
                Text('$_blank', key: const Key('create.blankCount')),
                IconButton(
                  tooltip: 'More pages',
                  icon: const Icon(Icons.add_circle_outline),
                  onPressed: _blank < 100 ? () => setState(() => _blank++) : null,
                ),
              ],
            ),
          ],
          const SizedBox(height: Space.lg),
          PrimaryButton(
            key: const Key('create.go'),
            label: 'Create PDF',
            icon: Icons.picture_as_pdf_rounded,
            onPressed: _create,
          ),
        ],
      ),
    );
  }
}
