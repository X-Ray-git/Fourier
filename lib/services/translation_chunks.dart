import 'dart:convert';

import 'package:flutter/widgets.dart' show StringCharacters;
import 'package:html/dom.dart' as dom;
import 'package:html/html_escape.dart';
import 'package:html/parser.dart';

/// 大文章按完整元素组块。超限元素的外壳留在本地，只把子节点送去翻译，
/// 避免从标签、属性或实体中间截断，也无需让模型补齐跨块的标签。
final class TranslationChunks {
  TranslationChunks(String normalizedHtml) {
    _appendNodes(parseFragment(normalizedHtml).nodes);
    _flush();
  }

  static const maxBytes = 12 * 1024;
  final requests = <String>[];
  final _prefixes = <String>[];
  final _literal = StringBuffer();
  final _pending = StringBuffer();
  int _bytes = 0;

  String assemble(List<String> translations) {
    if (translations.length != requests.length) {
      throw StateError('分块译文数量不完整');
    }
    final result = StringBuffer();
    for (var i = 0; i < translations.length; i++) {
      result
        ..write(_prefixes[i])
        ..write(translations[i]);
    }
    return (result..write(_literal)).toString();
  }

  void _appendNodes(List<dom.Node> nodes) {
    for (final node in nodes) {
      if (node is dom.Text) {
        // 先按字素切割再转义，使组合字符、表情和 HTML 实体一起留在同一块。
        final escape = node.parentNode is dom.DocumentFragment
            ? const HtmlEscape(HtmlEscapeMode.element).convert
            : htmlSerializeEscape;
        final text = escape(node.data);
        if (utf8.encode(text).length <= maxBytes) {
          _append(text);
        } else {
          for (final character in node.data.characters) {
            _append(escape(character));
          }
        }
      } else if (node is dom.Element) {
        final html = node.outerHtml;
        if (html.length <= maxBytes && utf8.encode(html).length <= maxBytes) {
          _append(html);
        } else if (node.nodes.isEmpty) {
          _keep(html);
        } else {
          final endTag = '</${node.localName}>';
          final startLength =
              html.length - endTag.length - node.innerHtml.length;
          _keep(html.substring(0, startLength));
          _appendNodes(node.nodes);
          _keep(endTag);
        }
      } else if (node is dom.Comment) {
        _append('<!--${node.data}-->', isComment: true);
      }
    }
  }

  void _append(String value, {bool isComment = false}) {
    final size = utf8.encode(value).length;
    if (_bytes + size > maxBytes) _flush();
    // 段间注释与前文一起组块。块首的注释、空白及超限单元留在本地，
    // 避免每个 WordPress 段落都触发一次请求，或单独发送注释。
    if (size > maxBytes ||
        (_pending.isEmpty && (isComment || value.trim().isEmpty))) {
      _literal.write(value);
      return;
    }
    _pending.write(value);
    _bytes += size;
  }

  void _keep(String value) {
    _flush();
    _literal.write(value);
  }

  void _flush() {
    if (_pending.isEmpty) return;
    final input = _pending.toString();
    _pending.clear();
    _bytes = 0;
    // 模型输出会 trim，块边界的空白由本地负责拼回。
    final text = input.trim();
    if (text.isEmpty) {
      _literal.write(input);
      return;
    }
    _literal.write(input.substring(0, input.length - input.trimLeft().length));
    _prefixes.add(_literal.toString());
    requests.add(text);
    _literal
      ..clear()
      ..write(input.substring(input.trimRight().length));
  }
}
