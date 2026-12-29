import 'package:flutter/material.dart';

import '../../models/article.dart';

String articleListSubtitle(List<ArticleModel> articles) {
  final unread = articles.where((article) => !article.isRead).length;
  final total = articles.length;
  return unread > 0 ? '$unread 篇未读 · $total 篇当前列表' : '$total 篇当前列表';
}

class ArticleSkeletonBlock extends StatelessWidget {
  final double width;
  final double height;
  final double borderRadius;

  const ArticleSkeletonBlock({
    super.key,
    required this.width,
    required this.height,
    this.borderRadius = 4,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(borderRadius),
      ),
    );
  }
}
