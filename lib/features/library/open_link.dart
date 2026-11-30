import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/providers.dart';
import '../../core/security/link_policy.dart';
import '../../platform/url_fetch_service.dart';
import '../../ui/design_system/design_system.dart';
import 'open_document.dart';

/// "Open link": ask for an https URL (prefilled from the clipboard), show the
/// full address, download once with progress + Cancel, then open offline.
Future<void> openFromLink(BuildContext context, WidgetRef ref) async {
  String? clip;
  try {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (data?.text case final t? when parseDocumentUrl(t) != null && t.trim().contains('://')) clip = t.trim();
  } catch (_) {}
  if (!context.mounted) return;
  final url = await showDialog<Uri>(
    context: context,
    builder: (_) => _LinkDialog(initial: clip),
  );
  if (url == null || !context.mounted) return;

  final cancel = FetchCancel();
  final progress = ValueNotifier<double?>(null);
  final dialog = showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (c) => PopScope(
      canPop: false,
      child: AlertDialog(
        title: const Text('Downloading…'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(LinkPolicy.displayUrl(url), maxLines: 2, overflow: TextOverflow.ellipsis),
            const SizedBox(height: Space.md),
            ValueListenableBuilder<double?>(
              valueListenable: progress,
              builder: (_, v, _) => LinearProgressIndicator(value: v),
            ),
          ],
        ),
        actions: [TextButton(key: const Key('link.cancel'), onPressed: cancel.cancel, child: const Text('Cancel'))],
      ),
    ),
  );
  FetchedFile? file;
  String? error;
  try {
    file = await ref
        .read(urlFetchServiceProvider)
        .fetch(url, cancel: cancel, onProgress: (r, t) => progress.value = t == null || t == 0 ? null : r / t);
  } on FetchException catch (e) {
    error = fetchFailureText(e);
  } catch (_) {
    error = 'Couldn’t download the file.';
  }
  if (context.mounted) Navigator.of(context, rootNavigator: true).pop();
  await dialog;
  progress.dispose();
  if (!context.mounted) return;
  if (file == null) {
    if (error != null) showAppSnackBar(context, error);
    return;
  }
  try {
    final doc = await ref
        .read(documentServiceProvider)
        .importFile(file.path, displayName: file.displayName, sourceUri: url.toString());
    if (!context.mounted) return;
    await openInViewer(context, ref, doc);
  } catch (e) {
    if (context.mounted) showAppSnackBar(context, friendlyOpenError(e));
  }
}

String fetchFailureText(FetchException e) => switch (e.failure) {
  FetchFailure.invalidUrl => 'That isn’t a valid link.',
  FetchFailure.notHttps => 'Only secure https:// links can be opened.',
  FetchFailure.blockedHost => 'Links to local or private network addresses are blocked.',
  FetchFailure.network => 'Couldn’t reach the site. Check your connection.',
  FetchFailure.httpError =>
    e.status == null ? 'The site didn’t return the file.' : 'The site returned error ${e.status}.',
  FetchFailure.tooLarge => 'That file is too large to download (max 200 MB).',
  FetchFailure.timeout => 'The download took too long.',
  FetchFailure.cancelled => 'Download cancelled.',
  FetchFailure.unsupported => 'That link isn’t a PDF or a document PdfReader can open.',
};

class _LinkDialog extends StatefulWidget {
  const _LinkDialog({this.initial});
  final String? initial;
  @override
  State<_LinkDialog> createState() => _LinkDialogState();
}

class _LinkDialogState extends State<_LinkDialog> {
  late final _ctl = TextEditingController(text: widget.initial ?? '');
  Uri? get _uri => parseDocumentUrl(_ctl.text);

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final uri = _uri;
    final s = Theme.of(context).colorScheme;
    return AlertDialog(
      icon: const Icon(Icons.link_rounded),
      title: const Text('Open from link'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            key: const Key('link.field'),
            controller: _ctl,
            autofocus: true,
            keyboardType: TextInputType.url,
            autocorrect: false,
            decoration: const InputDecoration(hintText: 'https://example.com/file.pdf', labelText: 'Link'),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) {
              if (_uri case final u?) Navigator.pop(context, u);
            },
          ),
          const SizedBox(height: Space.sm),
          if (uri != null)
            Container(
              width: double.maxFinite,
              padding: const EdgeInsets.all(Space.sm),
              decoration: BoxDecoration(
                color: s.surfaceContainerHighest,
                borderRadius: const BorderRadius.all(Radius.circular(Radii.sm)),
              ),
              child: SelectableText(LinkPolicy.displayUrl(uri), key: const Key('link.display')),
            )
          else if (_ctl.text.trim().isNotEmpty)
            Text('Enter a secure https:// link.', style: TextStyle(color: s.error)),
          const SizedBox(height: Space.sm),
          Text(
            'PDF, Word, Excel, CSV, Markdown or text. The file is downloaded once, then read offline.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(
          key: const Key('link.open'),
          onPressed: uri == null ? null : () => Navigator.pop(context, uri),
          child: const Text('Download & open'),
        ),
      ],
    );
  }
}
