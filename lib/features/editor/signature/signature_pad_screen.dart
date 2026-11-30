import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:material_ui/material_ui.dart';

import '../../../ui/design_system/tokens.dart';
import '../model/annotation_ops.dart';
import '../widgets/annotation_painter.dart' show strokePath;
import 'signature_image.dart';
import 'signature_store.dart';

/// Fonts bundled for typed signatures (all SIL OFL).
const kSignatureFonts = ['SigDancing', 'SigGreatVibes', 'SigCaveat'];

/// Full-screen signature creator with three tabs: Draw, Type and Image.
/// Every tab saves a transparent PNG to [SignatureStore] (so placing and
/// flattening are the same). Pops with the new id (or null).
class SignaturePadScreen extends StatefulWidget {
  const SignaturePadScreen({super.key, required this.store, this.initials = false});
  final SignatureStore store;
  final bool initials;

  static Future<String?> open(BuildContext context, SignatureStore store, {bool initials = false}) =>
      Navigator.of(context).push<String>(
        MaterialPageRoute(
          fullscreenDialog: true,
          builder: (_) => SignaturePadScreen(store: store, initials: initials),
        ),
      );

  /// Reads one image chosen by the user (overridable in tests).
  static Future<Uint8List?> Function() pickImageBytes = _pickImage;

  static Future<Uint8List?> _pickImage() async {
    final f = await FilePicker.pickFile(type: FileType.image);
    if (f == null) return null;
    final b = BytesBuilder(copy: false);
    await for (final chunk in f.readAsByteStream()) {
      b.add(chunk);
      if (b.length > 30 * 1024 * 1024) throw const FormatException('image too large');
    }
    return b.takeBytes();
  }

  @override
  State<SignaturePadScreen> createState() => _SignaturePadScreenState();
}

class _SignaturePadScreenState extends State<SignaturePadScreen> with SingleTickerProviderStateMixin {
  final List<List<Offset>> _strokes = [];
  Color _color = const Color(0xFF0B1F66);
  bool _saving = false;
  static const double _width = 3;
  late final TabController _tabs = TabController(length: 3, vsync: this)..addListener(() => setState(() {}));
  final _typed = TextEditingController();
  String _font = kSignatureFonts.first;
  Uint8List? _photo; // original bytes
  Uint8List? _photoPng; // processed
  int _threshold = 170;
  bool _processing = false;

  @override
  void dispose() {
    _tabs.dispose();
    _typed.dispose();
    super.dispose();
  }

  bool get _canSave => switch (_tabs.index) {
    0 => _strokes.isNotEmpty,
    1 => _typed.text.trim().isNotEmpty,
    _ => _photoPng != null,
  };

  Future<void> _save() async {
    if (!_canSave || _saving) return;
    setState(() => _saving = true);
    try {
      final png = switch (_tabs.index) {
        0 => await renderSignaturePng(_strokes, _color, _width),
        1 => await renderTypedSignaturePng(_typed.text.trim(), _font, _color),
        _ => _photoPng!,
      };
      final id = await widget.store.save(png, initials: widget.initials);
      if (mounted) Navigator.pop(context, id);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not save the signature')));
        setState(() => _saving = false);
      }
    }
  }

  Future<void> _choosePhoto() async {
    try {
      final bytes = await SignaturePadScreen.pickImageBytes();
      if (bytes == null || !mounted) return;
      _photo = bytes;
      await _process();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Couldn’t read that image')));
      }
    }
  }

  Future<void> _process() async {
    final bytes = _photo;
    if (bytes == null) return;
    setState(() => _processing = true);
    final th = _threshold;
    Uint8List? png;
    try {
      png = await Isolate.run(() => signatureFromPhoto(bytes, threshold: th));
    } catch (_) {
      png = null;
    }
    if (!mounted) return;
    setState(() {
      _processing = false;
      _photoPng = png;
    });
    if (png == null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('No signature found. Try a darker pen or the slider.')));
    }
  }

  Widget _paper(Widget child) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.all(Space.md),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: Radii.card,
          border: Border.all(color: scheme.outlineVariant),
        ),
        child: ClipRRect(borderRadius: Radii.card, child: child),
      ),
    );
  }

  Widget _drawTab() {
    final scheme = Theme.of(context).colorScheme;
    return _paper(
      GestureDetector(
        behavior: HitTestBehavior.opaque,
        dragStartBehavior: DragStartBehavior.down,
        onPanStart: (d) => setState(() => _strokes.add([d.localPosition])),
        onPanUpdate: (d) => setState(() => _strokes.last.add(d.localPosition)),
        onPanEnd: (_) => setState(() {
          _strokes.last = simplifyStroke(_strokes.last, minDistance: 1);
        }),
        child: CustomPaint(painter: _PadPainter(_strokes, _color, _width, scheme.outlineVariant), size: Size.infinite),
      ),
    );
  }

  Widget _typeTab() {
    final name = _typed.text.trim();
    return ListView(
      padding: const EdgeInsets.all(Space.md),
      children: [
        TextField(
          key: const Key('signature.typed'),
          controller: _typed,
          textCapitalization: TextCapitalization.words,
          maxLength: widget.initials ? 6 : 60,
          decoration: InputDecoration(labelText: widget.initials ? 'Your initials' : 'Your name'),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: Space.sm),
        for (final f in kSignatureFonts)
          Padding(
            padding: const EdgeInsets.only(bottom: Space.sm),
            child: Material(
              color: Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: Radii.card,
                side: BorderSide(
                  color: f == _font ? Brand.gradientColors[1] : Theme.of(context).colorScheme.outlineVariant,
                  width: f == _font ? 2 : 1,
                ),
              ),
              child: InkWell(
                key: Key('signature.font.$f'),
                customBorder: RoundedRectangleBorder(borderRadius: Radii.card),
                onTap: () => setState(() => _font = f),
                child: SizedBox(
                  height: 76,
                  child: Center(
                    child: Text(
                      name.isEmpty ? (widget.initials ? 'AB' : 'Your Name') : name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontFamily: f, fontSize: 38, color: _color),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _imageTab() {
    final png = _photoPng;
    return Column(
      children: [
        Expanded(
          child: _paper(
            Center(
              child: _processing
                  ? const CircularProgressIndicator()
                  : png == null
                  ? Padding(
                      padding: const EdgeInsets.all(Space.lg),
                      child: Text(
                        'Sign on white paper, take a photo, then choose it here. '
                        'The background is removed automatically.',
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: Colors.black87),
                      ),
                    )
                  : Padding(
                      padding: const EdgeInsets.all(Space.md),
                      child: Image.memory(png, fit: BoxFit.contain),
                    ),
            ),
          ),
        ),
        if (_photo != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Space.md),
            child: Row(
              children: [
                const Icon(Icons.contrast),
                Expanded(
                  child: Slider(
                    key: const Key('signature.threshold'),
                    min: 60,
                    max: 240,
                    value: _threshold.toDouble(),
                    label: 'Background removal',
                    semanticFormatterCallback: (v) => 'Background removal ${v.round()}',
                    onChanged: (v) => setState(() => _threshold = v.round()),
                    onChangeEnd: (_) => _process(),
                  ),
                ),
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.only(bottom: Space.md),
          child: OutlinedButton.icon(
            key: const Key('signature.choosePhoto'),
            onPressed: _processing ? null : _choosePhoto,
            icon: const Icon(Icons.add_photo_alternate_outlined),
            label: Text(_photo == null ? 'Choose a photo' : 'Choose another photo'),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final drawing = _tabs.index == 0;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.initials ? 'New initials' : 'New signature'),
        actions: [
          if (drawing) ...[
            IconButton(
              tooltip: 'Undo stroke',
              onPressed: _strokes.isEmpty ? null : () => setState(_strokes.removeLast),
              icon: const Icon(Icons.undo),
            ),
            IconButton(
              tooltip: 'Clear',
              onPressed: _strokes.isEmpty ? null : () => setState(_strokes.clear),
              icon: const Icon(Icons.delete_outline),
            ),
          ],
          Padding(
            padding: const EdgeInsets.only(right: Space.sm),
            child: FilledButton(
              key: const Key('signature.save'),
              onPressed: !_canSave || _saving ? null : () => unawaited(_save()),
              child: const Text('Save'),
            ),
          ),
        ],
        bottom: TabBar(
          controller: _tabs,
          tabs: const [
            Tab(key: Key('signature.tab.draw'), icon: Icon(Icons.gesture), text: 'Draw'),
            Tab(key: Key('signature.tab.type'), icon: Icon(Icons.keyboard_outlined), text: 'Type'),
            Tab(key: Key('signature.tab.image'), icon: Icon(Icons.image_outlined), text: 'Image'),
          ],
        ),
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: TabBarView(
                controller: _tabs,
                physics: const NeverScrollableScrollPhysics(), // drawing must not swipe tabs
                children: [_drawTab(), _typeTab(), _imageTab()],
              ),
            ),
            if (_tabs.index != 2)
              Padding(
                padding: const EdgeInsets.only(bottom: Space.md),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    for (final c in const [Color(0xFF0B1F66), Color(0xFF000000), Color(0xFF1565C0)])
                      Semantics(
                        label: 'Ink colour',
                        selected: c == _color,
                        button: true,
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: () => setState(() => _color = c),
                          child: SizedBox(
                            width: kMinTouchTarget,
                            height: kMinTouchTarget,
                            child: Center(
                              child: CircleAvatar(radius: c == _color ? 16 : 12, backgroundColor: c),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Renders typed [text] in a handwriting [fontFamily] to a cropped,
/// transparent PNG (about 3x the on-screen size).
Future<Uint8List> renderTypedSignaturePng(String text, String fontFamily, Color color) async {
  final tp = TextPainter(
    text: TextSpan(
      text: text,
      style: TextStyle(fontFamily: fontFamily, fontSize: 120, color: color),
    ),
    textDirection: TextDirection.ltr,
    maxLines: 1,
  )..layout();
  const pad = 16.0;
  final w = math.min(4096, (tp.width + 2 * pad).ceil());
  final h = math.min(1024, (tp.height + 2 * pad).ceil());
  final rec = ui.PictureRecorder();
  tp.paint(Canvas(rec), const Offset(pad, pad));
  tp.dispose();
  final pic = rec.endRecording();
  final image = await pic.toImage(math.max(1, w), math.max(1, h));
  pic.dispose();
  try {
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return data!.buffer.asUint8List();
  } finally {
    image.dispose();
  }
}

class _PadPainter extends CustomPainter {
  _PadPainter(this.strokes, this.color, this.width, this.guide);
  final List<List<Offset>> strokes;
  final Color color;
  final double width;
  final Color guide;

  @override
  void paint(Canvas canvas, Size size) {
    final y = size.height * 0.7;
    canvas.drawLine(Offset(24, y), Offset(size.width - 24, y), Paint()..color = guide);
    final p = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = color;
    for (final s in strokes) {
      canvas.drawPath(strokePath(s), p);
    }
  }

  @override
  bool shouldRepaint(_PadPainter old) => true;
}

/// Renders [strokes] (logical px) to a transparent PNG cropped to the ink,
/// at 3x resolution, capped at 2048 px on the longest side.
Future<Uint8List> renderSignaturePng(List<List<Offset>> strokes, Color color, double width) async {
  final all = strokes.expand((s) => s).toList();
  var bounds = Rect.fromPoints(all.first, all.first);
  for (final p in all) {
    bounds = bounds.expandToInclude(Rect.fromPoints(p, p));
  }
  bounds = bounds.inflate(width + 2);
  var scale = 3.0;
  final longest = math.max(bounds.width, bounds.height);
  if (longest * scale > 2048) scale = 2048 / longest;
  final w = math.max(1, (bounds.width * scale).ceil());
  final h = math.max(1, (bounds.height * scale).ceil());
  final rec = ui.PictureRecorder();
  final canvas = Canvas(rec);
  canvas.scale(scale);
  canvas.translate(-bounds.left, -bounds.top);
  final p = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = width
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round
    ..color = color;
  for (final s in strokes) {
    canvas.drawPath(strokePath(s), p);
  }
  final pic = rec.endRecording();
  final img = await pic.toImage(w, h);
  pic.dispose();
  try {
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    return data!.buffer.asUint8List();
  } finally {
    img.dispose();
  }
}
