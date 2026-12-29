import 'package:flutter/material.dart';

abstract final class SourceTaxonomy {
  static const Color feedColor = Color(0xFF7C3AED);
  static const Color socialColor = Color(0xFF2563EB);
  static const Color inboxColor = Color(0xFFF59E0B);
  static const Color fallbackColor = Color(0xFF64748B);

  static String viewKeyFromInt(int? view) => switch (view) {
    0 => 'feeds',
    1 => 'social',
    2 => 'inbox',
    _ => 'unknown',
  };

  static String viewLabelFromInt(int? view) =>
      viewLabelFromCategory(viewKeyFromInt(view));

  static Color viewColorFromInt(int? view) =>
      viewColorFromCategory(viewKeyFromInt(view));

  static int viewOrderFromInt(int? view) => switch (view) {
    0 => 0,
    1 => 1,
    2 => 2,
    _ => 99,
  };

  static String viewLabelFromCategory(String? category) => switch (category) {
    'feeds' => 'Articles',
    'social' => 'Social Media',
    'inbox' => 'Inbox',
    _ => '未分类',
  };

  static Color viewColorFromCategory(String? category) => switch (category) {
    'feeds' => feedColor,
    'social' => socialColor,
    'inbox' => inboxColor,
    _ => fallbackColor,
  };

  static String inboxDisplayTitle(Map<String, dynamic> inbox) {
    final candidates = <Object?>[
      inbox['title'],
      inbox['name'],
      inbox['email'],
      inbox['address'],
      inbox['id'],
    ];
    for (final candidate in candidates) {
      final value = candidate?.toString().trim() ?? '';
      if (value.isNotEmpty) return value;
    }
    return 'Inbox';
  }

  static String inboxShortLabel(Map<String, dynamic> inbox) {
    final candidates = <Object?>[
      inbox['shortName'],
      inbox['alias'],
      inbox['title'],
      inbox['name'],
      inbox['email'],
      inbox['address'],
      inbox['id'],
    ];
    for (final candidate in candidates) {
      final label = _normalizeInboxLabel(candidate?.toString() ?? '');
      if (label.isNotEmpty) return label;
    }
    return 'Inbox';
  }

  static final _whitespaceRe = RegExp(r'\s+');

  static String _normalizeInboxLabel(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';

    final lower = trimmed.toLowerCase().replaceAll(_whitespaceRe, '');
    if (lower.contains('x-ray') || lower.contains('xray')) {
      return 'x-ray';
    }
    if (lower.contains('coderbill') || lower.contains('coder-bill')) {
      return 'coderbill';
    }
    final at = lower.indexOf('@');
    return at < 0 ? trimmed : lower.substring(0, at);
  }
}
