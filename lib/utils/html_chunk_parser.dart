import 'dart:convert';
import 'dart:isolate';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

import '../services/article_image_service.dart';
import 'article_content_compatibility.dart';

// Cached normalized HTML may still contain the pre-Fourier internal tags.
const _authorListTags = {'fourier-author-list', 'auto-folo-author-list'};
const _authorTags = 'fourier-author, auto-folo-author';

enum HtmlChunkType {
  heading,
  paragraph,
  image,
  codeBlock,
  blockquote,
  table,
  list,
  horizontalRule,
  iframeVideo,
  rawHtml,
  authorList,
}

class HtmlAuthorItem {
  final String name;
  final String handle;
  final String avatarUrl;
  final String profileUrl;

  const HtmlAuthorItem({
    required this.name,
    required this.handle,
    required this.avatarUrl,
    required this.profileUrl,
  });
}

class HtmlChunk {
  final HtmlChunkType type;
  final String content;
  final Map<String, String> attributes;
  final int? headingLevel;
  final double? imageWidth;
  final double? imageHeight;
  final String? imageSrc;
  final String? imageAlt;
  final String? posterSrc;
  final List<HtmlAuthorItem> authors;

  const HtmlChunk({
    required this.type,
    required this.content,
    this.attributes = const {},
    this.headingLevel,
    this.imageWidth,
    this.imageHeight,
    this.imageSrc,
    this.imageAlt,
    this.posterSrc,
    this.authors = const [],
  });

  String? get normalizedImageUrl {
    if (imageSrc == null) return null;
    return ArticleImageService.toProxiedUrl(imageSrc);
  }

  /// 预估该块在屏幕上的高度（像素），用于占位 SizedBox。
  /// 不做精确计算，误差在 ±30% 以内即可，避免图片加载后大幅跳布局。
  double get estimatedHeight {
    const double charPerLine = 42; // 混合中英文，16px 字号在 ~340px 宽下的粗略每行字符数
    const double lineH = 27.0; // ~16px * 1.7 行高

    switch (type) {
      case HtmlChunkType.heading:
        final lines = (content.length / charPerLine)
            .ceil()
            .clamp(1, 5)
            .toDouble();
        final fontSize = switch (headingLevel) {
          1 => 24.0,
          2 => 20.0,
          3 => 18.0,
          4 => 16.0,
          _ => 15.0,
        };
        return lines * fontSize * 1.35 + 32; // 24 top + 8 bottom
      case HtmlChunkType.paragraph:
        final lines = (content.length / charPerLine)
            .ceil()
            .clamp(1, 100)
            .toDouble();
        return lines * lineH + 14;
      case HtmlChunkType.image:
        if (imageWidth != null &&
            imageHeight != null &&
            imageHeight! > 0 &&
            imageWidth! > 0) {
          final ratio = imageHeight! / imageWidth!;
          return (340 * ratio).clamp(40, 1020) + 24;
        }
        return 220;
      case HtmlChunkType.codeBlock:
        final lines = content.split('\n').length.clamp(1, 50).toDouble();
        return lines * 20 + 24;
      case HtmlChunkType.blockquote:
        final lines = (content.length / charPerLine)
            .ceil()
            .clamp(1, 50)
            .toDouble();
        return lines * 24 + 24;
      case HtmlChunkType.table:
        return 120;
      case HtmlChunkType.list:
        final lines = (content.length / charPerLine)
            .ceil()
            .clamp(1, 30)
            .toDouble();
        return lines * 24 + 14;
      case HtmlChunkType.horizontalRule:
        return 32;
      case HtmlChunkType.iframeVideo:
        return 250;
      case HtmlChunkType.rawHtml:
        final lines = (content.length / charPerLine)
            .ceil()
            .clamp(1, 50)
            .toDouble();
        return lines * lineH + 14;
      case HtmlChunkType.authorList:
        return ((authors.length / 3).ceil().clamp(1, 10) * 52).toDouble();
    }
  }
}

/// HTML 块解析器 — 将完整 HTML 拆分为可逐块渲染的模型列表。
///
/// 策略：DOM 深度遍历，每个块级元素（或特殊内联元素如 img/iframe）
/// 独立成一个 HtmlChunk。文本节点合并到最近的块级父元素。
abstract final class HtmlChunkParser {
  static const int _isolateThresholdCodeUnits = 500 * 1024;

  static const _containerTags = {
    'div',
    'section',
    'article',
    'header',
    'footer',
    'main',
    'aside',
  };

  static const _headingTags = {'h1', 'h2', 'h3', 'h4', 'h5', 'h6'};

  static const _mediaTags = {
    'img',
    'iframe',
    'video',
    'audio',
    'table',
    'pre',
    'blockquote',
    'ul',
    'ol',
    'hr',
  };

  /// 启发式判断一个元素是否为代码块（多行代码）
  static bool _isBlockCode(dom.Element element) {
    final tag = element.localName?.toLowerCase() ?? '';
    if (tag == 'pre') return true;
    if (tag == 'code') {
      if (element.text.contains('\n')) return true;
      final className = element.attributes['class'] ?? '';
      if (className.contains('language-') || className.contains('hljs')) {
        return true;
      }
      final style = element.attributes['style'] ?? '';
      if (style.contains('display: block') || style.contains('display:block')) {
        return true;
      }
    }
    return false;
  }

  /// 递归检查元素是否包含媒体子节点（图片/视频/表格等）
  static bool _hasMediaDescendant(dom.Element element) {
    for (final child in element.nodes) {
      if (child is dom.Element) {
        final tag = child.localName?.toLowerCase() ?? '';
        if (_mediaTags.contains(tag) || _isBlockCode(child)) return true;
        if (_hasMediaDescendant(child)) return true;
      }
    }
    return false;
  }

  /// 在标题副本上拆出媒体，链接和其他行内格式留在标题中。
  static void _extractHeadingMedia(dom.Element element, List<HtmlChunk> media) {
    for (final child in element.children.toList()) {
      final tag = child.localName;
      if (_mediaTags.contains(tag) || _isBlockCode(child)) {
        _processElement(child, media);
        child.remove();
      } else {
        _extractHeadingMedia(child, media);
      }
    }
  }

  static Future<List<HtmlChunk>> parse(
    String rawHtml, {
    String? sourceUrl,
  }) async {
    if (rawHtml.trim().isEmpty) return const [];

    if (rawHtml.length > _isolateThresholdCodeUnits) {
      return await Isolate.run(() => parseSync(rawHtml, sourceUrl: sourceUrl));
    }
    return parseSync(rawHtml, sourceUrl: sourceUrl);
  }

  static List<HtmlChunk> parseSync(String rawHtml, {String? sourceUrl}) =>
      _parseSync(
        ArticleContentCompatibility.forDisplay(rawHtml, sourceUrl: sourceUrl),
      );

  static List<HtmlChunk> _parseSync(String rawHtml) {
    final fragment = html_parser.parseFragment(rawHtml);

    final chunks = <HtmlChunk>[];
    _processMixedNodes(fragment.nodes, chunks);

    final renderableChunks = chunks
        .where(_hasRenderableChunkContent)
        .toList(growable: false);
    return _mergeAdjacentParagraphs(renderableChunks);
  }

  static bool _hasRenderableChunkContent(HtmlChunk chunk) {
    switch (chunk.type) {
      case HtmlChunkType.heading:
      case HtmlChunkType.paragraph:
      case HtmlChunkType.blockquote:
      case HtmlChunkType.table:
      case HtmlChunkType.list:
      case HtmlChunkType.rawHtml:
        final fragment = html_parser.parseFragment(chunk.content);
        final visibleText = (fragment.text ?? '').replaceAll(
          RegExp(r'[\s\u00a0\u200b-\u200d\u2060\ufeff]'),
          '',
        );
        if (visibleText.isNotEmpty) return true;

        // Widget-only HTML is safe inside SelectionArea and must remain visible.
        // Empty formatting structures are not: flutter_html can turn them into
        // an empty Text.rich, which violates RenderParagraph's selection range.
        return fragment.querySelector('img, iframe, video, audio') != null;
      case HtmlChunkType.codeBlock:
        return chunk.content.trim().isNotEmpty;
      case HtmlChunkType.image:
      case HtmlChunkType.horizontalRule:
      case HtmlChunkType.iframeVideo:
      case HtmlChunkType.authorList:
        return true;
    }
  }

  static void _processMixedNodes(
    Iterable<dom.Node> nodes,
    List<HtmlChunk> chunks,
  ) {
    final buffer = StringBuffer();
    void flush() {
      final text = buffer.toString().trim();
      if (text.isNotEmpty) {
        chunks.add(HtmlChunk(type: HtmlChunkType.paragraph, content: text));
      }
      buffer.clear();
    }

    for (final child in nodes) {
      if (child is dom.Element) {
        final tag = child.localName?.toLowerCase() ?? '';

        // 过滤无用的内联样式和脚本，避免引发 flutter_html 渲染性能灾难和破坏 App 主题
        if (tag == 'style' ||
            tag == 'script' ||
            tag == 'link' ||
            tag == 'meta') {
          continue;
        }

        final isBlockLike =
            _containerTags.contains(tag) ||
            tag == 'p' ||
            _headingTags.contains(tag) ||
            tag == 'figure' ||
            _authorListTags.contains(tag) ||
            _isBlockCode(child);
        if (_mediaTags.contains(tag) ||
            isBlockLike ||
            _hasMediaDescendant(child)) {
          flush();
          _processElement(child, chunks);
        } else {
          buffer.write(child.outerHtml);
        }
      } else if (child is dom.Text) {
        buffer.write(
          const HtmlEscape(HtmlEscapeMode.element).convert(child.data),
        );
      }
    }
    flush();
  }

  static void _processElement(dom.Element element, List<HtmlChunk> chunks) {
    final tag = element.localName?.toLowerCase() ?? '';

    if (_authorListTags.contains(tag)) {
      final authors = element
          .querySelectorAll(_authorTags)
          .map(
            (author) => HtmlAuthorItem(
              name: (author.attributes['name'] ?? '').trim(),
              handle: (author.attributes['handle'] ?? '').trim(),
              avatarUrl: (author.attributes['avatar'] ?? '').trim(),
              profileUrl: (author.attributes['profile'] ?? '').trim(),
            ),
          )
          .where(
            (author) => author.name.isNotEmpty && author.avatarUrl.isNotEmpty,
          )
          .toList(growable: false);
      if (authors.isNotEmpty) {
        chunks.add(
          HtmlChunk(
            type: HtmlChunkType.authorList,
            content: '',
            authors: authors,
          ),
        );
      }
      return;
    }

    if (_headingTags.contains(tag)) {
      final media = <HtmlChunk>[];
      var heading = element;
      if (_hasMediaDescendant(element)) {
        heading = element.clone(true);
        _extractHeadingMedia(heading, media);
      }
      if (heading.text.trim().isNotEmpty) {
        chunks.add(
          HtmlChunk(
            type: HtmlChunkType.heading,
            content: heading.innerHtml.trim(),
            headingLevel: int.tryParse(tag.substring(1)) ?? 1,
          ),
        );
      }
      chunks.addAll(media);
      return;
    }

    // 图片 — 跳过无 src 的占位图
    if (tag == 'img') {
      final src = _extractSrc(element);
      if (src.isEmpty) return; // 无有效 src（如 CSS background 占位），跳过
      final (w, h) = mediaDimensions(element.attributes);
      chunks.add(
        HtmlChunk(
          type: HtmlChunkType.image,
          content: '',
          // Relative widths and CSS caps need the actual column width.
          attributes: {
            'style': ?element.attributes['style'],
            'width': ?element.attributes['width'],
          },
          imageSrc: src,
          imageWidth: w,
          imageHeight: h,
          imageAlt:
              element.attributes['alt'] ?? element.attributes['title'] ?? '',
        ),
      );
      return;
    }

    // iframe / video / audio → 降级为占位卡片
    if (tag == 'iframe' || tag == 'video' || tag == 'audio') {
      var src = _extractSrc(element);
      // <video>/<audio> may provide the resource through a child <source>.
      if (src.isEmpty && (tag == 'video' || tag == 'audio')) {
        final source = element.querySelector('source[src]');
        if (source != null) {
          src = (source.attributes['src'] ?? '').trim();
        }
      }
      final poster = (element.attributes['poster'] ?? '').trim();
      final (w, h) = mediaDimensions(element.attributes);
      chunks.add(
        HtmlChunk(
          type: HtmlChunkType.iframeVideo,
          content: '',
          imageSrc: src.isEmpty ? null : src,
          posterSrc: poster.isEmpty ? null : poster,
          imageWidth: w,
          imageHeight: h,
          attributes: {
            'mediaTag': tag,
            if (src.isEmpty) 'mediaUnavailableReason': 'missingSource',
          },
        ),
      );
      return;
    }

    // 代码块 - 回退为提取纯文本，降低渲染负担
    if (_isBlockCode(element)) {
      final content = element.text.trim();
      if (content.isEmpty) return;
      chunks.add(HtmlChunk(type: HtmlChunkType.codeBlock, content: content));
      return;
    }

    if (tag == 'blockquote') {
      chunks.add(
        HtmlChunk(type: HtmlChunkType.blockquote, content: element.innerHtml),
      );
      return;
    }

    // 表格 — 保持原生结构，交给前端渲染
    if (tag == 'table') {
      chunks.add(
        HtmlChunk(type: HtmlChunkType.table, content: element.outerHtml),
      );
      return;
    }

    if (tag == 'ul' || tag == 'ol') {
      chunks.add(
        HtmlChunk(type: HtmlChunkType.list, content: element.outerHtml),
      );
      return;
    }

    if (tag == 'hr') {
      chunks.add(HtmlChunk(type: HtmlChunkType.horizontalRule, content: ''));
      return;
    }

    // 容器标签 → 强制递归处理子节点，避免巨大富文本
    if (_containerTags.contains(tag)) {
      _processMixedNodes(element.nodes, chunks);
      return;
    }

    if (tag == 'p') {
      if (!_hasMediaDescendant(element)) {
        final content = element.innerHtml.trim();
        if (content.isNotEmpty) {
          chunks.add(
            HtmlChunk(type: HtmlChunkType.paragraph, content: content),
          );
        }
        return;
      }
      _processMixedNodes(element.nodes, chunks);
      return;
    }

    // figure → 提取内部 img/iframe + figcaption
    if (tag == 'figure') {
      final childChunks = <HtmlChunk>[];
      final nonCaptionNodes = element.nodes.where(
        (n) =>
            !(n is dom.Element && n.localName?.toLowerCase() == 'figcaption'),
      );
      _processMixedNodes(nonCaptionNodes, childChunks);

      final caption = element.querySelector('figcaption');
      if (caption != null) {
        final text = caption.innerHtml.trim();
        if (text.isNotEmpty) {
          childChunks.add(
            HtmlChunk(type: HtmlChunkType.paragraph, content: text),
          );
        }
      }
      chunks.addAll(childChunks);
      return;
    }

    // 未知元素 → 递归子节点（如 <a><img></a>），不再只提取文本导致媒体丢失
    if (!_hasMediaDescendant(element)) {
      final content = element.outerHtml.trim();
      if (content.isNotEmpty) {
        chunks.add(HtmlChunk(type: HtmlChunkType.paragraph, content: content));
      }
      return;
    }
    _processMixedNodes(element.nodes, chunks);
  }

  static String _extractSrc(dom.Element element) {
    // 仅提取原始 URL，不做代理（代理由 normalizedImageUrl 统一处理）
    final raw =
        element.attributes['src'] ??
        element.attributes['data-src'] ??
        element.attributes['data-original'];
    return ArticleImageService.normalizeImageUrl(raw) ?? '';
  }

  static final _dimension = RegExp(
    r'^(\d+(?:\.\d+)?|\.\d+)\s*(px|in|cm|mm|q|pt|pc|%)?$',
    caseSensitive: false,
  );
  static final _styleDimension = RegExp(
    r'(?:^|;)\s*((?:max-)?(?:width|height))\s*:([^;!]+)(?:!\s*important\s*)?(?=;|$)',
    caseSensitive: false,
  );

  /// HTML 的无单位数值按像素处理。相对单位留给布局阶段决定。
  static double? pixelDimension(String? raw, {double? relativeTo}) {
    if (raw == null) return null;
    final match = _dimension.firstMatch(raw.trim());
    if (match == null) return null;
    final scale = switch (match[2]?.toLowerCase()) {
      'in' => 96.0,
      'cm' => 96 / 2.54,
      'mm' => 96 / 25.4,
      'q' => 96 / 101.6,
      'pt' => 96 / 72,
      'pc' => 16.0,
      '%' => (relativeTo ?? 0) / 100,
      _ => 1.0,
    };
    final pixels = double.parse(match[1]!) * scale;
    return pixels.isFinite && pixels > 0 ? pixels : null;
  }

  static double? stylePixelDimension(
    String? style,
    String dimension, {
    bool includeMax = false,
    double? relativeTo,
  }) {
    if (style == null || style.isEmpty) return null;
    for (final match in _styleDimension.allMatches(style)) {
      final property = match[1]!.toLowerCase();
      if (property != dimension &&
          !(includeMax && property == 'max-$dimension')) {
        continue;
      }
      final pixels = pixelDimension(match[2], relativeTo: relativeTo);
      if (pixels != null) return pixels;
    }
    return null;
  }

  static (double?, double?) mediaDimensions(Map<Object, String> attrs) {
    double? dimension(String name) =>
        pixelDimension(attrs[name]) ??
        stylePixelDimension(attrs['style'], name);
    return (dimension('width'), dimension('height'));
  }

  /// 合并相邻的纯文本 paragraph，减少 widget 数量
  /// 注：这里移除了强制拼接大量文本的逻辑，因为如果一次性拼接过长（如 1500 字），
  /// 在滑动时构建单个庞大的 `Html` 组件会导致严重的单帧阻塞（掉帧）。
  /// 只拼接连续的纯文本且适度保持颗粒度，以确保滑动流畅。
  static List<HtmlChunk> _mergeAdjacentParagraphs(List<HtmlChunk> chunks) {
    if (chunks.isEmpty) return chunks;

    final merged = <HtmlChunk>[];
    for (final chunk in chunks) {
      if (merged.isNotEmpty &&
          merged.last.type == HtmlChunkType.paragraph &&
          chunk.type == HtmlChunkType.paragraph) {
        // 我们使用 <br><br> 来拼接段落，这样既合并了 Flutter 组件，又完全保留了原有的段落间距排版！
        final combinedLength =
            merged.last.content.length + chunk.content.length;
        if (combinedLength > 2000) {
          // 合并后过长，强制断开，保护单帧渲染性能
          merged.add(chunk);
        } else {
          merged.last = HtmlChunk(
            type: HtmlChunkType.paragraph,
            content: '${merged.last.content}<br><br>${chunk.content}',
          );
        }
      } else {
        merged.add(chunk);
      }
    }
    return merged;
  }
}
