import 'dart:io' as io;
import 'dart:typed_data';

import 'package:xml/xml.dart' show XmlDefaultEntityMapping;
import 'package:xml/xml_events.dart';

import '../../core/documents/document_kind.dart';
import '../../core/security/limits.dart';
import 'reader_model.dart';
import 'safe_zip.dart';
import 'xlsx_parser.dart' show resolvePartName;

/// Shown above every e-book in the reader.
const epubNotice = 'Showing the book’s text. Layout, fonts and embedded scripts are not used.';

/// Parses an EPUB (2 or 3) into reader blocks, chapter by chapter in spine
/// order. Uses the hardened ZIP reader ([SafeZip]); scripts, styles and
/// remote resources are never loaded. DRM-protected books are refused.
ReaderDocument parseEpub(Uint8List bytes, {DocxLimits zipLimits = const DocxLimits(), ParseBudget? budget}) {
  try {
    final zip = SafeZip(bytes, zipLimits, budget);
    if (zip.entries.containsKey('META-INF/encryption.xml')) {
      // Font obfuscation alone is harmless; anything else is DRM.
      final enc = zip.readText('META-INF/encryption.xml', 1 << 20) ?? '';
      if (RegExp(r'Algorithm="(?!http://www\.idpf\.org/2008/embedding|http://ns\.adobe\.com/pdf/enc#RC)')
              .hasMatch(enc) &&
          enc.contains('EncryptedData')) {
        throw const ReaderOpenException(ReaderFailure.unsupported);
      }
    }
    final container = zip.readText('META-INF/container.xml', 1 << 20);
    if (container == null) throw const ReaderOpenException(ReaderFailure.damaged);
    String? opfPath;
    for (final e in xmlEvents(container)) {
      if (e is XmlStartElementEvent && xmlLocal(e.name) == 'rootfile') {
        opfPath = xmlAttr(e, 'full-path');
        break;
      }
    }
    final opfName = opfPath == null ? null : resolvePartName('', Uri.decodeFull(opfPath));
    final opf = opfName == null ? null : zip.readText(opfName, zipLimits.maxXmlBytes);
    if (opf == null) throw const ReaderOpenException(ReaderFailure.damaged);
    final base = opfName!.contains('/') ? opfName.substring(0, opfName.lastIndexOf('/')) : '';

    final items = <String, ({String href, String type})>{};
    final spine = <String>[];
    String? title;
    var inTitle = false;
    for (final e in xmlEvents(opf)) {
      if (e is XmlStartElementEvent) {
        switch (xmlLocal(e.name)) {
          case 'item':
            final id = xmlAttr(e, 'id'), href = xmlAttr(e, 'href');
            if (id != null && href != null) items[id] = (href: href, type: xmlAttr(e, 'media-type') ?? '');
          case 'itemref':
            final idref = xmlAttr(e, 'idref');
            if (idref != null && xmlAttr(e, 'linear') != 'no') spine.add(idref);
          case 'title':
            inTitle = title == null && !e.isSelfClosing;
        }
      } else if (e is XmlEndElementEvent && xmlLocal(e.name) == 'title') {
        inTitle = false;
      } else if (inTitle && e is XmlTextEvent) {
        title = ((title ?? '') + e.value).trim();
      }
    }

    final out = <RBlock>[];
    if (title != null && title.isNotEmpty) out.add(TextBlock([RSpan(title)], headingLevel: 1));
    var chapters = 0;
    for (final id in spine) {
      final it = items[id];
      if (it == null || !(it.type.contains('html') || it.href.endsWith('html') || it.href.endsWith('.htm'))) continue;
      final part = resolvePartName(base, Uri.decodeFull(it.href.split('#').first));
      if (part == null) continue;
      final xhtml = zip.readText(part, zipLimits.maxXmlBytes);
      if (xhtml == null) continue;
      if (chapters++ > 0) out.add(const RuleBlock());
      final dir = part.contains('/') ? part.substring(0, part.lastIndexOf('/')) : '';
      _chapter(xhtml, out, budget, (src) {
        final p = resolvePartName(dir, Uri.decodeFull(src));
        if (p == null) return null;
        try {
          return zip.read(p, zipLimits.maxImageBytes);
        } on ZipBomb {
          return null;
        }
      });
      if (out.length > 200000) break;
    }
    if (out.isEmpty) out.add(const TextBlock([RSpan('(This book has no readable text.)')]));
    return ReaderDocument(kind: DocumentKind.epub, blocks: out, notice: epubNotice);
  } on ReaderOpenException {
    rethrow;
  } on ZipBomb {
    throw const ReaderOpenException(ReaderFailure.unsafe);
  } catch (_) {
    throw const ReaderOpenException(ReaderFailure.damaged);
  }
}

ReaderDocument parseEpubFile(String path, {ParseBudget? budget}) {
  final f = io.File(path);
  if (f.lengthSync() > SecurityLimits.maxDocxFileBytes) throw const ReaderOpenException(ReaderFailure.tooLarge);
  return parseEpub(f.readAsBytesSync(), budget: budget);
}

const _blockTags = {'p', 'div', 'section', 'article', 'li', 'dt', 'dd', 'figcaption', 'caption', 'td', 'th', 'tr'};
const _skipTags = {'head', 'script', 'style', 'svg', 'math', 'nav', 'template', 'noscript'};

void _chapter(String xhtml, List<RBlock> out, ParseBudget? budget, Uint8List? Function(String src) loadImage) {
  final spans = <RSpan>[];
  var bold = 0, italic = 0, underline = 0, strike = 0, code = 0, skip = 0, pre = 0, quote = 0, listDepth = 0;
  var heading = 0;
  String? marker;
  final preBuf = StringBuffer();
  var n = 0;

  void flush() {
    final text = spans.map((s) => s.text).join();
    if (text.trim().isNotEmpty) {
      // Trim leading/trailing whitespace of the paragraph.
      final first = spans.first, last = spans.last;
      spans[0] = first.withText(first.text.trimLeft());
      spans[spans.length - 1] = last.withText(spans.length == 1 ? spans[0].text.trimRight() : last.text.trimRight());
      out.add(
        TextBlock(
          List.of(spans),
          headingLevel: heading,
          marker: marker,
          indent: listDepth > 0 ? listDepth - 1 : 0,
          quoteDepth: quote,
        ),
      );
    }
    spans.clear();
    marker = null;
  }

  void addText(String t) {
    if (t.isEmpty) return;
    final norm = t.replaceAll(RegExp(r'[ \t\r\n]+'), ' ');
    if (spans.isEmpty && norm.trim().isEmpty) return;
    spans.add(
      RSpan(
        norm,
        bold: bold > 0 || heading > 0,
        italic: italic > 0,
        underline: underline > 0,
        strike: strike > 0,
        code: code > 0,
      ),
    );
  }

  for (final e in parseEvents(xhtml, entityMapping: const XmlDefaultEntityMapping.html5())) {
    if ((++n & 0x3FFF) == 0) budget?.check();
    if (e is XmlStartElementEvent) {
      final tag = xmlLocal(e.name).toLowerCase();
      if (skip > 0 || _skipTags.contains(tag)) {
        if (!e.isSelfClosing) skip++;
        continue;
      }
      switch (tag) {
        case 'h1' || 'h2' || 'h3' || 'h4' || 'h5' || 'h6':
          flush();
          heading = int.parse(tag.substring(1));
        case 'pre':
          flush();
          pre++;
        case 'blockquote':
          flush();
          quote++;
        case 'ul' || 'ol':
          flush();
          listDepth++;
        case 'li':
          flush();
          marker = '•';
        case 'br':
          if (pre > 0) {
            preBuf.write('\n');
          } else {
            flush();
          }
        case 'hr':
          flush();
          out.add(const RuleBlock());
        case 'img' || 'image':
          final src = xmlAttr(e, 'src') ?? xmlAttr(e, 'href');
          final alt = xmlAttr(e, 'alt') ?? '';
          flush();
          final bytes = src == null ? null : loadImage(src);
          out.add(ImageBlock(bytes: bytes, alt: alt));
        case 'b' || 'strong':
          bold++;
        case 'i' || 'em' || 'cite':
          italic++;
        case 'u':
          underline++;
        case 's' || 'strike' || 'del':
          strike++;
        case 'code' || 'tt' || 'kbd':
          code++;
        default:
          if (_blockTags.contains(tag)) flush();
      }
      if (e.isSelfClosing) {
        switch (tag) {
          case 'b' || 'strong':
            bold--;
          case 'i' || 'em' || 'cite':
            italic--;
          case 'u':
            underline--;
          case 's' || 'strike' || 'del':
            strike--;
          case 'code' || 'tt' || 'kbd':
            code--;
        }
      }
    } else if (e is XmlEndElementEvent) {
      final tag = xmlLocal(e.name).toLowerCase();
      if (skip > 0) {
        skip--;
        continue;
      }
      switch (tag) {
        case 'h1' || 'h2' || 'h3' || 'h4' || 'h5' || 'h6':
          flush();
          heading = 0;
        case 'pre':
          if (pre > 0) pre--;
          if (pre == 0) {
            final t = preBuf.toString().replaceAll(RegExp(r'^\n+|\s+$'), '');
            if (t.isNotEmpty) out.add(CodeBlock(t, quoteDepth: quote));
            preBuf.clear();
          }
        case 'blockquote':
          flush();
          if (quote > 0) quote--;
        case 'ul' || 'ol':
          flush();
          if (listDepth > 0) listDepth--;
        case 'b' || 'strong':
          if (bold > 0) bold--;
        case 'i' || 'em' || 'cite':
          if (italic > 0) italic--;
        case 'u':
          if (underline > 0) underline--;
        case 's' || 'strike' || 'del':
          if (strike > 0) strike--;
        case 'code' || 'tt' || 'kbd':
          if (code > 0) code--;
        default:
          if (_blockTags.contains(tag)) flush();
      }
    } else if (skip == 0 && (e is XmlTextEvent || e is XmlCDATAEvent)) {
      final t = e is XmlTextEvent ? e.value : (e as XmlCDATAEvent).value;
      if (pre > 0) {
        preBuf.write(t);
      } else {
        addText(t);
      }
    }
  }
  flush();
}
