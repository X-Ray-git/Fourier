import 'dart:collection';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

import '../services/article_image_service.dart';
import 'article_content_compatibility.dart';
import 'bilibili_embed_utils.dart';
import 'youtube_embed_utils.dart';

abstract final class ArticleContentUtils {
  static const int _cacheMax = 200;
  static const HtmlEscape _elementTextEscape = HtmlEscape(
    HtmlEscapeMode.element,
  );
  static final LinkedHashMap<String, _NormalizedHtmlCacheEntry> _cache =
      LinkedHashMap();

  /// 带缓存的 HTML 规范化，避免同一篇被翻译/摘要各解析一次。
  /// [feedUrl] 是主线程解析的原始 RSS 地址，不是文章原文链接。
  static String normalizeHtmlForEntry(
    String entryId,
    String rawHtml, {
    String? sourceUrl,
    String? feedId,
    String? feedUrl,
    String? category,
  }) {
    final cached = _cache[entryId];
    final sourceDigest = sha256.convert(
      utf8.encode(
        '${sourceUrl ?? ''}\u0000${feedId ?? ''}\u0000${feedUrl ?? ''}'
        '\u0000${category ?? ''}'
        '\u0000$rawHtml',
      ),
    );
    if (cached != null && cached.sourceDigest == sourceDigest) {
      return cached.normalizedHtml;
    }

    if (cached == null && _cache.length >= _cacheMax) {
      _cache.remove(_cache.keys.first);
    }
    final normalized = normalizeHtml(
      rawHtml,
      sourceUrl: sourceUrl,
      feedId: feedId,
      feedUrl: feedUrl,
      category: category,
    );
    _cache[entryId] = _NormalizedHtmlCacheEntry(sourceDigest, normalized);
    return normalized;
  }

  static void clearCacheForEntry(String entryId) {
    _cache.remove(entryId);
  }

  static void clearCache() {
    _cache.clear();
  }

  static const Set<String> _blockTags = {
    'p',
    'div',
    'section',
    'article',
    'figure',
    'figcaption',
  };

  static final _multipleBrRe = RegExp(
    r'(<br\s*/?>\s*){3,}',
    caseSensitive: false,
  );
  static final _emptyParagraphRe = RegExp(
    r'<p>\s*(?:&nbsp;|\u00A0|<br\s*/?>|\s)*\s*</p>',
    caseSensitive: false,
  );

  static String normalizeHtml(
    String rawHtml, {
    String? sourceUrl,
    String? feedId,
    String? feedUrl,
    String? category,
  }) {
    final normalized = rawHtml.trim();
    if (normalized.isEmpty) return '';

    final fragment = html_parser.parseFragment(normalized);
    _removeUnsafeTags(fragment);
    _removeTrackingPixels(fragment);
    _removeHiddenElements(fragment);
    ArticleContentCompatibility.apply(
      fragment,
      sourceUrl: sourceUrl,
      feedUrl: feedUrl,
      category: category,
    );
    _normalizeImages(fragment, sourceUrl: sourceUrl);
    _trimSpacingStyles(fragment);
    _removeEmptyBlocks(fragment);
    _flattenLayoutTables(fragment);
    _autoLinkifyTextNodes(fragment);

    var html = _fragmentToHtml(fragment);
    html = html.replaceAll(_multipleBrRe, '<br><br>');
    html = html.replaceAll(_emptyParagraphRe, '');
    return html.trim();
  }

  static List<String> extractImageUrls(String html, {String? sourceUrl}) {
    if (html.trim().isEmpty) return const [];
    final fragment = html_parser.parseFragment(html);
    final result = <String>[];
    final seen = <String>{};

    for (final img in fragment.querySelectorAll('img')) {
      final url = imageUrlFromAttributes(img.attributes, sourceUrl: sourceUrl);
      if (url == null || seen.contains(url)) continue;
      seen.add(url);
      result.add(url);
    }
    return result;
  }

  static String? imageUrlFromAttributes(
    Map<dynamic, dynamic> attributes, {
    String? sourceUrl,
  }) {
    String? pickFirstSrcsetUrl(String? raw) {
      if (raw == null) return null;
      final first = raw.split(',').first.trim();
      if (first.isEmpty) return null;
      return first.split(RegExp(r'\s+')).first.trim();
    }

    final raw =
        (attributes['src'] as String?) ??
        (attributes['data-src'] as String?) ??
        (attributes['data-original'] as String?) ??
        (attributes['data-lazy-src'] as String?) ??
        pickFirstSrcsetUrl(attributes['srcset'] as String?) ??
        pickFirstSrcsetUrl(attributes['data-srcset'] as String?);
    if (raw == null) return null;

    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final normalized = _resolveResourceUrl(trimmed, sourceUrl: sourceUrl);
    if (normalized == null) return null;
    return ArticleImageService.toProxiedUrl(normalized);
  }

  static String? _resolveResourceUrl(String raw, {String? sourceUrl}) {
    if (raw.startsWith('//')) return 'https:$raw';

    final parsed = Uri.tryParse(raw);
    if (parsed == null) return null;
    if (parsed.hasScheme) {
      final scheme = parsed.scheme.toLowerCase();
      return scheme == 'http' || scheme == 'https' ? parsed.toString() : null;
    }

    final base = Uri.tryParse(sourceUrl?.trim() ?? '');
    if (base == null ||
        (base.scheme.toLowerCase() != 'http' &&
            base.scheme.toLowerCase() != 'https') ||
        base.host.isEmpty) {
      return null;
    }
    return base.resolveUri(parsed).toString();
  }

  static String _fragmentToHtml(dom.DocumentFragment fragment) {
    final buffer = StringBuffer();
    for (final node in fragment.nodes) {
      if (node is dom.Element) {
        buffer.write(node.outerHtml);
      } else if (node is dom.Text) {
        buffer.write(_elementTextEscape.convert(node.data));
      }
    }
    return buffer.toString();
  }

  static void _removeUnsafeTags(dom.DocumentFragment fragment) {
    for (final element in fragment.querySelectorAll(
      'script, style, noscript',
    )) {
      element.remove();
    }
  }

  static void _normalizeImages(
    dom.DocumentFragment fragment, {
    String? sourceUrl,
  }) {
    for (final image in fragment.querySelectorAll('img')) {
      final url = imageUrlFromAttributes(
        image.attributes,
        sourceUrl: sourceUrl,
      );
      if (url == null) continue;
      image.attributes['src'] = url;
    }
  }

  static void _trimSpacingStyles(dom.DocumentFragment fragment) {
    for (final element in fragment.querySelectorAll('*')) {
      if (!_blockTags.contains(element.localName)) continue;

      final style = element.attributes['style'];
      if (style == null || style.trim().isEmpty) continue;

      final kept = style.split(';').map((item) => item.trim()).where((item) {
        final lower = item.toLowerCase();
        return item.isNotEmpty &&
            !lower.startsWith('height') &&
            !lower.startsWith('min-height') &&
            !lower.startsWith('max-height') &&
            !lower.startsWith('margin') &&
            !lower.startsWith('padding');
      }).toList();

      if (kept.isEmpty) {
        element.attributes.remove('style');
      } else {
        element.attributes['style'] = '${kept.join('; ')};';
      }
    }
  }

  static const Set<String> _emptyBlockFormattingTags = {
    'br',
    'span',
    'font',
    'b',
    'strong',
    'i',
    'em',
    'u',
    'small',
    'mark',
    's',
    'del',
    'ins',
    'sub',
    'sup',
  };

  static void _removeEmptyBlocks(dom.DocumentFragment fragment) {
    // 先移除内层空块，父块可直接保留仍在树中的非格式元素（含表格和媒体）。
    for (final element in fragment.querySelectorAll('*').reversed) {
      if (_blockTags.contains(element.localName) &&
          !_hasBlockContent(element)) {
        element.remove();
      }
    }
  }

  static bool _hasBlockContent(dom.Element element) {
    if (_hasAnchorIdentity(element)) return true;
    for (final child in element.nodes) {
      if (child is dom.Text && child.data.trim().isNotEmpty) return true;
      if (child is dom.Element &&
          (!_emptyBlockFormattingTags.contains(child.localName) ||
              _hasBlockContent(child))) {
        return true;
      }
    }
    return false;
  }

  static bool _hasAnchorIdentity(dom.Element element) {
    return (element.attributes['id']?.trim().isNotEmpty ?? false) ||
        (element.attributes['name']?.trim().isNotEmpty ?? false);
  }

  /// 扁平化邮件 Newsletter 的表格布局（保留文字、链接、图片），大幅缩减退给 LLM 的正文体积
  static void _flattenLayoutTables(dom.DocumentFragment fragment) {
    final tables = fragment.querySelectorAll('table').toList();
    for (final table in tables) {
      if (_looksLikeDataTable(table)) continue;
      _unwrapElements(_elementsBelongingToTable(table, 'td'));
      _unwrapElements(_elementsBelongingToTable(table, 'tr'));
      _unwrapElements(_elementsBelongingToTable(table, 'thead'));
      _unwrapElements(_elementsBelongingToTable(table, 'tbody'));
      _unwrapElements(_elementsBelongingToTable(table, 'tfoot'));
      _unwrapElements([table]);
    }
  }

  static bool _looksLikeDataTable(dom.Element table) {
    if (table.attributes['role']?.toLowerCase() == 'presentation') return false;
    if (table.querySelector('table') != null) return false;
    if (_elementsBelongingToTable(table, 'th').isNotEmpty) return true;

    final rows = _elementsBelongingToTable(table, 'tr');
    if (rows.length < 2) return false;

    final columnCounts = <int>[];
    var populatedCells = 0;
    var mediaCells = 0;
    var totalCells = 0;

    for (final row in rows) {
      final cells = row.children.where((child) {
        final tag = child.localName?.toLowerCase();
        return tag == 'td' || tag == 'th';
      }).toList();
      if (cells.isEmpty) return false;

      var columnCount = 0;
      for (final cell in cells) {
        final span = int.tryParse(cell.attributes['colspan'] ?? '') ?? 1;
        columnCount += span.clamp(1, 12);
        totalCells++;
        if (cell.text.trim().isNotEmpty) populatedCells++;
        if (cell.querySelector('img, video, iframe, table') != null) {
          mediaCells++;
        }
      }
      columnCounts.add(columnCount);
    }

    final widest = columnCounts.reduce((a, b) => a > b ? a : b);
    if (widest < 2) return false;

    final frequencies = <int, int>{};
    for (final count in columnCounts) {
      frequencies[count] = (frequencies[count] ?? 0) + 1;
    }
    final dominantCount = frequencies.values.reduce((a, b) => a > b ? a : b);
    final hasStableGrid = dominantCount / rows.length >= 0.75;
    final isTextRich = populatedCells / totalCells >= 0.5;
    final isMediaHeavy = mediaCells / totalCells >= 0.5;
    return hasStableGrid && isTextRich && !isMediaHeavy;
  }

  static List<dom.Element> _elementsBelongingToTable(
    dom.Element table,
    String selector,
  ) {
    return table.querySelectorAll(selector).where((element) {
      dom.Element? ancestor = element.parent;
      while (ancestor != null && ancestor.localName != 'table') {
        ancestor = ancestor.parent;
      }
      return identical(ancestor, table);
    }).toList();
  }

  static void _unwrapElements(List<dom.Element> elements) {
    for (final el in elements) {
      final children = el.nodes.toList();
      for (final child in children) {
        el.parentNode?.insertBefore(child, el);
      }
      el.remove();
    }
  }

  /// 剔除邮件追踪像素（1×1 不可见图片）
  static void _removeTrackingPixels(dom.DocumentFragment fragment) {
    for (final img in fragment.querySelectorAll('img')) {
      final w = img.attributes['width'] ?? '';
      final h = img.attributes['height'] ?? '';
      if ((w == '1' && h == '1') || (w == '0' || h == '0')) {
        img.remove();
      }
    }
  }

  /// 剔除隐藏元素：style="display:none" / visibility:hidden / opacity:0
  static void _removeHiddenElements(dom.DocumentFragment fragment) {
    final toRemove = <dom.Element>[];
    for (final el in fragment.querySelectorAll('*')) {
      final style = el.attributes['style'] ?? '';
      if (style.isEmpty) continue;
      if (_isHiddenByInlineStyle(style)) {
        toRemove.add(el);
      }
    }
    for (final el in toRemove) {
      el.remove();
    }
  }

  static bool _isHiddenByInlineStyle(String style) {
    for (final declaration in style.split(';')) {
      final separator = declaration.indexOf(':');
      if (separator <= 0) continue;

      final property = declaration.substring(0, separator).trim().toLowerCase();
      var value = declaration.substring(separator + 1).trim().toLowerCase();
      value = value.replaceFirst(RegExp(r'\s*!important\s*$'), '').trim();

      if (property == 'display' && value == 'none') return true;
      if (property == 'visibility' && value == 'hidden') return true;
      if (property != 'opacity') continue;

      final opacity = double.tryParse(value);
      if (opacity != null && opacity == 0) return true;
    }
    return false;
  }

  /// 提取核心正文算法（类似 Readability）
  static dom.Element? getReadabilityContent(
    dom.Document document, {
    String? sourceUrl,
  }) {
    // 1. Remove unwanted elements
    final junk = document.querySelectorAll(
      'script, style, noscript, nav, header, footer, aside, form, button, dialog',
    );
    for (final el in junk) {
      el.remove();
    }
    // 提示层内的段落也会参与评分，先连同子树移除，避免覆盖订阅原文。
    final overlays = document.body?.querySelectorAll(
      '[role], [aria-modal], [id], [class]',
    );
    for (final el in overlays ?? const <dom.Element>[]) {
      final role = el.attributes['role']?.trim().toLowerCase();
      if (role == 'dialog' ||
          role == 'alertdialog' ||
          el.attributes['aria-modal']?.toLowerCase() == 'true' ||
          _overlayName.hasMatch(el.id) ||
          _overlayName.hasMatch(el.className)) {
        el.remove();
      }
    }
    for (final iframe in document.querySelectorAll('iframe')) {
      final src = iframe.attributes['src'];
      if (YouTubeEmbedInfo.tryParse(src) == null &&
          BilibiliEmbedInfo.tryParse(src) == null) {
        iframe.remove();
      }
    }

    // 2. Score paragraphs
    final paragraphs = document.querySelectorAll('p, blockquote, article');
    final candidates = <dom.Element, double>{};

    for (final p in paragraphs) {
      final text = p.text.trim();
      if (text.length < 25) continue;

      double score = 1.0;
      score += text.length / 100.0;
      score += text.split(',').length;
      score += text.split('，').length;
      score += text.split('。').length;

      final parent = p.parent;
      final grandParent = parent?.parent;

      if (parent != null) {
        candidates[parent] = (candidates[parent] ?? 0.0) + score;
      }
      if (grandParent != null) {
        candidates[grandParent] =
            (candidates[grandParent] ?? 0.0) + (score / 2.0);
      }
    }

    // 3. Find top candidate
    dom.Element? topCandidate;
    double topScore = 0;

    candidates.forEach((el, score) {
      if (_readabilityNoise.hasMatch(el.className) ||
          _readabilityNoise.hasMatch(el.id)) {
        score *= 0.1;
      }

      if (score > topScore) {
        topScore = score;
        topCandidate = el;
      }
    });

    return topCandidate ??
        ArticleContentCompatibility.extractReadabilityFallback(
          document,
          sourceUrl: sourceUrl,
        ) ??
        _directDivProse(document);
  }

  static final _readabilityNoise = RegExp(
    'comment|sidebar|menu',
    caseSensitive: false,
  );
  // 仅匹配完整组件名，保留讨论 Cookie 和登录机制的文章。
  static final _overlayName = RegExp(
    r'(?:^|\s)(?:(?:cookies?(?:[-_]?consent)?|privacy|gdpr|consent|log[-_]?in|sign[-_]?in)'
    r'[-_]?(?:banner|bar|notice|alert|overlay|modal|popup|dialog|prompt|wall|gate|consent)'
    r'|onetrust-banner-sdk)(?:$|\s)',
    caseSensitive: false,
  );
  static final _navigation = RegExp(
    r'\bnav(?:igation|bar)?\b',
    caseSensitive: false,
  );
  static final _sentenceEnd = RegExp(r'[。！？!?]|\.(?:\s|$)');

  // 仅在普通段落与来源专属规则均无结果时，尝试直接写在 div 内的正文。
  static dom.Element? _directDivProse(dom.Document document) {
    final lengths = <dom.Element, int>{};
    dom.Element? best;
    for (final div in document.querySelectorAll('div').reversed) {
      final text = div.nodes
          .whereType<dom.Text>()
          .map((n) => n.data)
          .join()
          .trim();
      final children = div.children;
      if (text.isEmpty &&
          children.length > 1 &&
          children.every(lengths.containsKey)) {
        // 只合并所有子元素均为正文的容器，绝不把候选提升到 body。
        lengths[div] = children.fold<int>(
          0,
          (sum, child) => sum + lengths[child]!,
        );
      } else {
        if (text.length < 25 ||
            !_sentenceEnd.hasMatch(text) ||
            div.querySelector('div') != null ||
            _isPageChrome(div)) {
          continue;
        }
        lengths[div] = text.length;
      }
      if (best == null || lengths[div]! > lengths[best]!) best = div;
    }
    return best;
  }

  static bool _isPageChrome(dom.Element? element) {
    while (element != null) {
      final attributes = element.attributes;
      if (_readabilityNoise.hasMatch(element.className) ||
          _readabilityNoise.hasMatch(element.id) ||
          _navigation.hasMatch(element.className) ||
          _navigation.hasMatch(element.id) ||
          attributes['role']?.toLowerCase() == 'navigation' ||
          attributes.containsKey('hidden') ||
          attributes['aria-hidden'] == 'true' ||
          _isHiddenByInlineStyle(attributes['style'] ?? '')) {
        return true;
      }
      element = element.parent;
    }
    return false;
  }

  static final _urlRe = RegExp(
    r'https?:\/\/[a-zA-Z0-9\-._~:/?#\[\]@!$&*+,;=%]*[a-zA-Z0-9\-_~/#]',
    caseSensitive: false,
  );

  /// 遍历 DOM 树，将纯文本中的 URL 替换为 <a> 标签
  static void _autoLinkifyTextNodes(dom.Node node, {bool insideLink = false}) {
    if (node is dom.DocumentFragment) {
      for (int i = node.nodes.length - 1; i >= 0; i--) {
        _autoLinkifyTextNodes(node.nodes[i], insideLink: insideLink);
      }
    } else if (node is dom.Element) {
      final isLink = insideLink || node.localName == 'a';
      // 跳过不可见或无需替换的标签
      if (const {
        'pre',
        'code',
        'script',
        'style',
        'noscript',
      }.contains(node.localName)) {
        return;
      }
      // 倒序遍历，因为替换文本节点时会修改父节点的 children 列表
      for (int i = node.nodes.length - 1; i >= 0; i--) {
        _autoLinkifyTextNodes(node.nodes[i], insideLink: isLink);
      }
    } else if (node is dom.Text) {
      if (insideLink) return;

      final text = node.text;
      if (!text.contains('://')) return;

      final matches = _urlRe.allMatches(text).toList();
      if (matches.isEmpty) return;

      final buffer = StringBuffer();
      var cursor = 0;
      for (final match in matches) {
        if (match.start > cursor) {
          buffer.write(htmlEscape.convert(text.substring(cursor, match.start)));
        }

        final url = match.group(0)!;
        final escapedUrl = htmlEscape.convert(url);
        buffer.write('<a href="$escapedUrl">$escapedUrl</a>');
        cursor = match.end;
      }
      if (cursor < text.length) {
        buffer.write(htmlEscape.convert(text.substring(cursor)));
      }

      final parent = node.parentNode;
      if (parent != null) {
        final fragment = html_parser.parseFragment(buffer.toString());
        final index = parent.nodes.indexOf(node);
        if (index != -1) {
          node.remove();
          parent.nodes.insertAll(index, fragment.nodes);
        }
      }
    }
  }
}

final class _NormalizedHtmlCacheEntry {
  final Digest sourceDigest;
  final String normalizedHtml;

  const _NormalizedHtmlCacheEntry(this.sourceDigest, this.normalizedHtml);
}
