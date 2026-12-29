import 'dart:async';

import 'package:get/get.dart';

import '../../services/account_service.dart';
import '../../models/article.dart';
import '../../services/article_state_notifier.dart';
import '../../services/classification_updates.dart';
import '../../services/local_article_db_service.dart';
import '../../utils/storage.dart';

class RecentReadController extends GetxController {
  final articles = <ArticleModel>[].obs;
  final selectedArticle = Rxn<ArticleModel>();
  late final Worker _accountWorker;
  late final StreamSubscription<ClassificationBatch>
  _classificationSubscription;
  late final Worker _articleStateWorker;

  @override
  void onInit() {
    super.onInit();

    _classificationSubscription = ClassificationUpdates.batches.listen((batch) {
      batch.patch(articles);
    });
    _articleStateWorker = ever(
      ArticleStateNotifier.version,
      (_) => refreshData(),
    );
    _accountWorker = ever(AccountService.instance.accountRevision, (_) {
      selectedArticle.value = null;
      refreshData();
    });
    refreshData();
  }

  @override
  void onClose() {
    _classificationSubscription.cancel();
    _accountWorker.dispose();
    _articleStateWorker.dispose();
    super.onClose();
  }

  void refreshData() {
    final local = LocalArticleDbService.readAllArticles();
    final readArticles = LocalArticleDbService.mergeReadOverrides(local)
        .where((a) => a.isRead)
        .toList();

    readArticles.sort((a, b) {
      final timeA = GStorage.readHistory.get(a.entryId) as int?;
      final timeB = GStorage.readHistory.get(b.entryId) as int?;

      if (timeA != null && timeB != null) {
        return timeB.compareTo(timeA);
      }
      if (timeA != null && timeB == null) return -1;
      if (timeA == null && timeB != null) return 1;

      // 都没有时间戳，回退到按发布时间排序
      final pubA = _timeScore(a.publishedAt);
      final pubB = _timeScore(b.publishedAt);
      return pubB.compareTo(pubA);
    });

    articles.value = readArticles;
  }

  int _timeScore(String publishedAt) {
    final raw = publishedAt.trim();
    if (raw.isEmpty) return 0;
    return DateTime.tryParse(raw)?.millisecondsSinceEpoch ?? 0;
  }
}
