import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'platform_services.dart';

/// True on Windows / macOS / Linux.
bool get isDesktopPlatform =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.linux);

/// Files given on the command line (Explorer "Open with" / double-click)
/// and files dropped onto the window. Only existing regular files are
/// passed on; the importer sniffs and size-checks them like any pick.
class DesktopIncomingFileService implements IncomingFileService {
  DesktopIncomingFileService(this.args);
  final List<String> args;
  final _files = StreamController<IncomingFile>.broadcast();

  static IncomingFile? _toFile(String raw) {
    if (raw.startsWith('-')) return null; // flags
    final path = raw.startsWith('file://') ? (Uri.tryParse(raw)?.toFilePath() ?? raw) : raw;
    try {
      if (FileSystemEntity.typeSync(path, followLinks: true) != FileSystemEntityType.file) return null;
    } catch (_) {
      return null;
    }
    return IncomingFile(path: path, displayName: path.split(RegExp(r'[/\\]')).last);
  }

  @override
  Future<IncomingFile?> initialFile() async {
    final valid = [for (final a in args) ?_toFile(a)];
    if (valid.isEmpty) return null;
    // Extra files from a multi-select "Open" arrive like a drop.
    for (final f in valid.skip(1)) {
      scheduleMicrotask(() => _files.add(f));
    }
    return valid.first;
  }

  @override
  Stream<IncomingFile> get files => _files.stream;

  /// Called by the window's drop target.
  void addDropped(Iterable<String> paths) {
    for (final p in paths.take(20)) {
      if (_toFile(p) case final f?) _files.add(f);
    }
  }

  void dispose() => unawaited(_files.close());
}

/// Desktop "Share": save a copy where the user chooses (no share sheet).
class DesktopShareService implements ShareService {
  DesktopShareService(this.picker);
  final FilePickService picker;

  @override
  Future<void> shareFiles(List<String> paths, {String? subject}) async {
    for (final p in paths) {
      await picker.saveAs(p, suggestedName: p.split(RegExp(r'[/\\]')).last);
    }
  }
}
