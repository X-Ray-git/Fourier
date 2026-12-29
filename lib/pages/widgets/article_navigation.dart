import 'package:get/get.dart';

import '../../models/article.dart';
import '../../router/app_pages.dart';

/// Freeze the pager order at tap time. A rebuild may already have replaced
/// the tapped card's model, or removed the article from the visible list.
Map<String, Object> articleRouteArguments(
  ArticleModel article,
  Iterable<ArticleModel> articles,
) {
  final sequence = List<ArticleModel>.unmodifiable(articles);
  final index = sequence.indexWhere((row) => row.entryId == article.entryId);
  if (index < 0) return {'article': article};
  return {'article': sequence[index], 'sequence': sequence, 'index': index};
}

void openArticleFromList(
  ArticleModel article,
  Iterable<ArticleModel> articles,
) {
  Get.toNamed(
    Routes.article,
    arguments: articleRouteArguments(article, articles),
  );
}
