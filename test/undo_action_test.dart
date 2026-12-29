import 'dart:async';

import 'package:fourier/models/article.dart';
import 'package:fourier/pages/article/article_page.dart';
import 'package:fourier/services/account_session_guard.dart';
import 'package:fourier/services/bounded_history.dart';
import 'package:fourier/services/undo_service.dart';
import 'package:fourier/utils/storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

import 'support/hive_test_helper.dart';

void main() {
  ArticleModel article(String id) => ArticleModel(
    entryId: id,
    feedId: 'feed-$id',
    feedTitle: 'Feed',
    title: 'Article $id',
    url: 'https://example.com/$id',
  );

  tearDown(UndoService.clear);

  test(
    'switching accounts suppresses history commands and local article changes',
    () async {
      final original = article('old');
      UndoService.recordFilterAction(original, UndoActionType.filterKeep);
      final before = UndoService.nextUndoAction;
      AccountSessionGuard.beginAccountChange();
      try {
        expect(await UndoService.undoLastAction(), isNull);
        expect(await UndoService.redoLastAction(), isNull);
        UndoService.applyFilterReject(original);
        UndoService.applyMisclassify(original, reject: true);
        UndoService.applyReadLocally(original);
        UndoService.recordBatchRead([original]);
        expect(UndoService.nextUndoAction, same(before));
        expect(UndoService.canRedo, isFalse);
      } finally {
        AccountSessionGuard.finishAccountChange();
      }
    },
  );

  test('queued undo and redo cannot consume the next account’s history', () async {
    final started = Completer<void>();
    final release = Completer<bool>();
    UndoService.recordCustom(
      actionName: 'old',
      description: 'old',
      undo: () {
        started.complete();
        return release.future;
      },
      redo: () async => true,
    );
    final running = UndoService.undoLastAction();
    await started.future;
    final queuedUndo = UndoService.undoLastAction();
    final queuedRedo = UndoService.redoLastAction();

    AccountSessionGuard.beginAccountChange();
    UndoService.clear();
    AccountSessionGuard.finishAccountChange();
    final freshStarted = Completer<void>();
    final freshRelease = Completer<bool>();
    final unexpected = <String>[];
    UndoService.recordCustom(
      actionName: 'fresh undo',
      description: 'fresh undo',
      undo: () async {
        unexpected.add('undo');
        return true;
      },
      redo: () async => true,
    );
    UndoService.recordCustom(
      actionName: 'fresh redo',
      description: 'fresh redo',
      undo: () {
        freshStarted.complete();
        return freshRelease.future;
      },
      redo: () async {
        unexpected.add('redo');
        return true;
      },
    );

    final fresh = UndoService.undoLastAction();
    try {
      // The new account must be usable even while the old callback is blocked.
      await freshStarted.future.timeout(const Duration(seconds: 2));
      final revision = UndoService.historyRevision.value;
      release.complete(true);
      await Future.wait([running, queuedUndo, queuedRedo]);
      expect(unexpected, isEmpty);
      expect(UndoService.nextUndoAction?.actionName, 'fresh undo');
      expect(UndoService.nextRedoAction?.actionName, 'fresh redo');
      expect(UndoService.historyRevision.value, revision);
    } finally {
      AccountSessionGuard.invalidate();
      if (!release.isCompleted) release.complete(true);
      freshRelease.complete(false);
      await fresh;
    }
  });

  test('late detail failure cannot restore the old filter snapshot', () async {
    await HiveTestHelper.setUp();
    Get.testMode = true;
    addTearDown(() async {
      Get.reset();
      await HiveTestHelper.tearDown();
    });
    final original = article('same-id');
    final controller = _BlockedUnreadController(original);
    Get.put<ArticleController>(controller, tag: original.entryId);
    UndoService.recordMisclassifyAction(original, reject: true);
    final undo = UndoService.undoLastAction();
    await controller.started.future;
    AccountSessionGuard.beginAccountChange();
    try {
      UndoService.clear();
      await GStorage.articleDb.clear();
      await GStorage.readStatus.clear();
    } finally {
      AccountSessionGuard.finishAccountChange();
    }
    final fresh = original.copyWith(title: 'new account');
    await GStorage.articleDb.put(fresh.entryId, fresh.toJson());
    controller.release.complete();
    expect(await undo, isNull);
    expect(GStorage.articleDb.get(fresh.entryId), fresh.toJson());
    expect(GStorage.readStatus.get(fresh.entryId), isNull);
    expect(UndoService.canUndo, isFalse);
  });

  test('a batch read occupies one global undo entry', () {
    UndoService.recordBatchRead([article('1'), article('2')]);

    expect(UndoService.canUndo, isTrue);
    expect(UndoService.nextUndoAction?.type, UndoActionType.batchRead);
    expect(UndoService.nextUndoAction?.articles, hasLength(2));
    expect(UndoService.nextUndoAction?.description, '将 2 篇静默文章标为已读');
  });

  test(
    'deferred read history is immediately undoable but not yet published',
    () {
      final before = UndoService.historyRevision.value;

      UndoService.recordRead(article('deferred'), deferNotification: true);

      expect(UndoService.canUndo, isTrue);
      expect(UndoService.nextUndoAction?.article.entryId, 'deferred');
      expect(UndoService.historyRevision.value, before);

      UndoService.flushDeferredHistoryNotification();

      expect(UndoService.historyRevision.value, before + 1);
    },
  );

  test('partial batch undo splits restored and remaining history', () {
    final history = BoundedHistory<UndoAction>(limit: 50);
    final original = UndoAction.batchRead(
      sequence: 1,
      articles: [article('1'), article('2')],
    );
    history.push(original);
    expect(history.takeUndo(), same(original));

    history.resolvePartialUndo(
      original,
      undonePart: UndoAction.batchRead(sequence: 1, articles: [article('1')]),
      remainingPart: UndoAction.batchRead(
        sequence: 1,
        articles: [article('2')],
      ),
    );

    expect(history.nextUndo?.article.entryId, '2');
    expect(history.nextRedo?.article.entryId, '1');
  });

  test('partial batch redo splits redone and remaining history', () {
    final history = BoundedHistory<UndoAction>(limit: 50);
    final original = UndoAction.batchRead(
      sequence: 1,
      articles: [article('1'), article('2')],
    );
    history.push(original);
    expect(history.takeUndo(), same(original));

    history.resolvePartialRedo(
      original,
      redonePart: UndoAction.batchRead(sequence: 1, articles: [article('1')]),
      remainingPart: UndoAction.batchRead(
        sequence: 1,
        articles: [article('2')],
      ),
    );

    expect(history.nextUndo?.article.entryId, '1');
    expect(history.nextRedo?.article.entryId, '2');
  });

  test('custom action keeps callbacks and readable menu metadata', () async {
    var undoCalls = 0;
    var redoCalls = 0;
    final action = UndoAction.custom(
      sequence: 1,
      customActionName: '取消订阅',
      customDescription: '取消订阅《Example》',
      customTargetLabel: 'Example',
      customUndo: () async {
        undoCalls++;
        return true;
      },
      customRedo: () async {
        redoCalls++;
        return true;
      },
    );

    expect(action.type, UndoActionType.custom);
    expect(action.actionName, '取消订阅');
    expect(action.description, '取消订阅《Example》');
    expect(action.customTargetLabel, 'Example');
    expect(await action.customUndo!(), isTrue);
    expect(await action.customRedo!(), isTrue);
    expect(undoCalls, 1);
    expect(redoCalls, 1);
  });

  test('misclassify keep action carries menu metadata', () {
    final kept = ArticleModel(
      entryId: '1',
      feedId: 'f',
      feedTitle: 'F',
      title: 'T1',
      url: 'u',
      isRejectedByAi: true,
    );
    UndoService.recordMisclassifyAction(kept, reject: false);

    expect(UndoService.nextUndoAction?.type, UndoActionType.misclassifyKeep);
    expect(UndoService.nextUndoAction?.actionName, '移出垃圾拦截并标为已读');
    expect(UndoService.nextUndoAction?.description, '移出垃圾拦截并标为已读《T1》');
  });

  test('misclassify spam action carries menu metadata', () {
    final spam = ArticleModel(
      entryId: '2',
      feedId: 'f',
      feedTitle: 'F',
      title: 'T2',
      url: 'u',
    );
    UndoService.recordMisclassifyAction(spam, reject: true);

    expect(UndoService.nextUndoAction?.type, UndoActionType.misclassifySpam);
    expect(UndoService.nextUndoAction?.actionName, '移入垃圾拦截并标为已读');
    expect(UndoService.nextUndoAction?.description, '移入垃圾拦截并标为已读《T2》');
  });

  test('failed filter undo can rebuild the applied action snapshot', () {
    final original = ArticleModel(
      entryId: '3',
      feedId: 'f',
      feedTitle: 'F',
      title: 'T3',
      url: 'u',
      isRejectedByAi: true,
      filterReason: 'reason',
      filteredAt: 42,
    );

    final rejected = UndoService.appliedFilterSnapshot(
      UndoAction(
        sequence: 1,
        type: UndoActionType.filterReject,
        article: original,
      ),
    )!;
    expect(rejected.isRead, isTrue);
    expect(rejected.isRejectedByAi, isTrue);
    expect(rejected.filterReviewed, isTrue);
    expect(rejected.userAction, ArticleModel.userActionReject);

    final kept = UndoService.appliedFilterSnapshot(
      UndoAction(
        sequence: 2,
        type: UndoActionType.misclassifyKeep,
        article: original,
      ),
    )!;
    expect(kept.isRead, isTrue);
    expect(kept.isRejectedByAi, isFalse);
    expect(kept.filterReviewed, isTrue);
    expect(kept.filterReason, 'reason');
    expect(kept.filteredAt, 42);
    expect(kept.userAction, ArticleModel.userActionMisclassifyKeep);

    final spammed = UndoService.appliedFilterSnapshot(
      UndoAction(
        sequence: 3,
        type: UndoActionType.misclassifySpam,
        article: original,
      ),
    )!;
    expect(spammed.isRead, isTrue);
    expect(spammed.isRejectedByAi, isTrue);
    expect(spammed.filterReviewed, isTrue);
    expect(spammed.userAction, ArticleModel.userActionMisclassifySpam);
  });
}

class _BlockedUnreadController extends ArticleController {
  _BlockedUnreadController(super.article);
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  // ignore: must_call_super
  void onInit() {
    isRead.value = true;
  }

  @override
  Future<void> markAsUnread() {
    started.complete();
    return release.future;
  }
}
