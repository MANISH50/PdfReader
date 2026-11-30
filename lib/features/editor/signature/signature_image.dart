import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../../create/pdf_builder.dart' show decodeForPdf;

/// Turns a photo of a handwritten signature into a transparent PNG:
/// pixels lighter than [threshold] (0..255 luminance) become transparent,
/// darker ones keep their colour with a soft alpha edge; the result is
/// cropped to the ink. Returns null when no ink is found. Pure Dart.
Uint8List? signatureFromPhoto(Uint8List bytes, {int threshold = 170, int maxSide = 1600}) {
  var src = decodeForPdf(bytes);
  final longest = math.max(src.width, src.height);
  if (longest > maxSide) {
    src = img.copyResize(
      src,
      width: src.width >= src.height ? maxSide : null,
      height: src.height > src.width ? maxSide : null,
    );
  }
  final out = img.Image(width: src.width, height: src.height, numChannels: 4);
  var l = src.width, t = src.height, r = -1, b = -1;
  final th = threshold.clamp(20, 250);
  for (final px in src) {
    final lum = 0.299 * px.r + 0.587 * px.g + 0.114 * px.b;
    if (lum >= th) continue;
    final a = (((th - lum) / th) * 255 * 2.2).clamp(0, 255).toInt();
    if (a < 8) continue;
    out.setPixelRgba(px.x, px.y, px.r, px.g, px.b, a);
    if (px.x < l) l = px.x;
    if (px.x > r) r = px.x;
    if (px.y < t) t = px.y;
    if (px.y > b) b = px.y;
  }
  if (r < 0) return null;
  const pad = 4;
  l = math.max(0, l - pad);
  t = math.max(0, t - pad);
  r = math.min(src.width - 1, r + pad);
  b = math.min(src.height - 1, b + pad);
  return img.encodePng(img.copyCrop(out, x: l, y: t, width: r - l + 1, height: b - t + 1));
}
