import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:fourier/http/init.dart';
import 'package:fourier/models/feed.dart';
import 'package:fourier/models/article.dart';
import 'package:fourier/services/local_article_db_service.dart';
import 'package:fourier/pages/main/widgets/macos_sidebar.dart';
import 'package:fourier/pages/subscriptions/subscriptions_controller.dart';
import 'package:fourier/pages/timeline/timeline_controller.dart';
import 'package:fourier/services/feed_silent_settings_service.dart';

import 'support/hive_test_helper.dart';

class _Timeline extends TimelineController {
  @override
  // ignore: must_call_super
  void onInit() {} // No startup requests in a sidebar interaction test.
}

class _Subscriptions extends SubscriptionsController {
  @override
  // ignore: must_call_super
  void onInit() {}
}

class _Harness {
  _Harness(this.timeline, this.subscriptions, this.group, this.page);
  final TimelineController timeline;
  final SubscriptionsController subscriptions;
  final SilentFeedGroup group;
  final ValueNotifier<int> page;
}

Future<_Harness> _pumpSidebar(
  WidgetTester tester, {
  FocusNode? inputFocus,
}) async {
  final group = (await tester.runAsync(() async {
    final group = await FeedSilentSettingsService.createGroup(
      'Silent category',
    );
    await FeedSilentSettingsService.setSilent(
      'silent-feed',
      true,
      groupId: group.id,
    );
    return group;
  }))!;
  final timeline = Get.put<TimelineController>(_Timeline());
  final subscriptions = Get.put<SubscriptionsController>(_Subscriptions());
  subscriptions.loadingState.value = const Success<List<SourceViewNode>>([]);
  subscriptions.viewNodes.assignAll([
    SourceViewNode(
      view: 0,
      name: 'Articles',
      categories: [
        SourceCategoryNode(
          name: 'Normal category',
          feeds: [
            FeedModel(feedId: 'normal-feed', title: 'Normal feed'),
            FeedModel(feedId: 'silent-feed', title: 'Silent feed'),
          ],
        ),
      ],
    ),
  ]);
  subscriptions.setExpanded('cat:Articles:Normal category', true);
  subscriptions.setExpanded('silent-group:${group.id}', true);
  final page = ValueNotifier(0);
  addTearDown(page.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(platform: TargetPlatform.macOS),
      home: Scaffold(
        body: Row(
          children: [
            SizedBox(
              width: macOSSidebarExpandedWidth,
              child: ValueListenableBuilder<int>(
                valueListenable: page,
                builder: (_, index, _) => MacOSSidebar(
                  currentIndex: index,
                  onIndexChanged: (index) => page.value = index,
                ),
              ),
            ),
            if (inputFocus != null)
              Expanded(child: TextField(focusNode: inputFocus)),
          ],
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return _Harness(timeline, subscriptions, group, page);
}

FocusNode _focus(WidgetTester tester, String label) =>
    Focus.of(tester.element(find.text(label)));

bool _selected(WidgetTester tester, String label) =>
    tester
        .widget<Material>(
          find
              .ancestor(of: find.text(label), matching: find.byType(Material))
              .first,
        )
        .color !=
    Colors.transparent;

InkWell _navigationInk(WidgetTester tester, String label) =>
    tester.widget<InkWell>(
      find.ancestor(of: find.text(label), matching: find.byType(InkWell)).first,
    );

bool _hasFocusRing(WidgetTester tester, String label) {
  final decoration =
      (_navigationInk(tester, label).child! as DecoratedBox).decoration
          as BoxDecoration;
  return decoration.border != null;
}

Future<void> _focusLabel(WidgetTester tester, String label) async {
  _focus(tester, label).requestFocus();
  await tester.pumpAndSettle();
}

void main() {
  late FocusHighlightStrategy strategy;
  setUp(() async {
    await HiveTestHelper.setUp();
    Get.testMode = true;
    strategy = FocusManager.instance.highlightStrategy;
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
  });
  tearDown(() async {
    FocusManager.instance.highlightStrategy = strategy;
    Get.reset();
    await HiveTestHelper.tearDown();
  });

  testWidgets(
    'clicking a silent category removes All focus and selects only that category',
    (tester) async {
      final harness = await _pumpSidebar(tester);
      await _focusLabel(tester, '全部文章');
      await tester.tap(find.text('Silent category'));
      await tester.pumpAndSettle();
      expect(harness.timeline.selectedSilentGroupId.value, harness.group.id);
      expect(harness.timeline.isSilentSelected.value, true);
      expect(_selected(tester, '全部文章'), false);
      expect(_selected(tester, 'Silent category'), true);
      expect(_focus(tester, '全部文章').hasFocus, false);
      expect(_focus(tester, 'Silent category').hasPrimaryFocus, true);
    },
  );

  testWidgets(
    'normal categories and individual normal or silent feeds transfer focus',
    (tester) async {
      final harness = await _pumpSidebar(tester);
      var previous = '全部文章';
      await _focusLabel(tester, previous);
      for (final label in [
        'Normal category',
        'Normal feed',
        'Silent feed',
        '全部文章',
      ]) {
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
        expect(_focus(tester, previous).hasFocus, false);
        expect(_focus(tester, label).hasPrimaryFocus, true);
        expect(_selected(tester, label), true);
        previous = label;
      }
      expect(harness.timeline.isSilentSelected.value, false);
      expect(harness.timeline.selectedFeedId.value, isNull);
    },
  );

  testWidgets(
    'page destinations transfer focus away from the old navigation entry',
    (tester) async {
      final harness = await _pumpSidebar(tester);
      await _focusLabel(tester, '全部文章');
      var previous = '全部文章';
      for (final entry in {'垃圾拦截': 1, '最近阅读': 2, '设置': 3}.entries) {
        await tester.tap(find.text(entry.key));
        await tester.pumpAndSettle();
        expect(harness.page.value, entry.value);
        expect(_focus(tester, previous).hasFocus, false);
        expect(_focus(tester, entry.key).hasPrimaryFocus, true);
        expect(_selected(tester, entry.key), true);
        previous = entry.key;
      }
    },
  );

  testWidgets(
    'programmatic scope changes release only the deselected entry focus',
    (tester) async {
      final inputFocus = FocusNode();
      addTearDown(inputFocus.dispose);
      final harness = await _pumpSidebar(tester, inputFocus: inputFocus);
      await _focusLabel(tester, '全部文章');
      harness.timeline.setTimelineScope(
        silent: true,
        silentGroupId: harness.group.id,
      );
      await tester.pumpAndSettle();
      expect(_focus(tester, '全部文章').hasFocus, false);
      expect(_focus(tester, 'Silent category').hasFocus, false);
      inputFocus.requestFocus();
      await tester.pumpAndSettle();
      harness.timeline.setTimelineScope();
      await tester.pumpAndSettle();
      expect(inputFocus.hasPrimaryFocus, true);
    },
  );

  testWidgets(
    'Tab keeps a visible focus target and Enter activates the unselected entry',
    (tester) async {
      final harness = await _pumpSidebar(tester);
      await _focusLabel(tester, '全部文章');
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(_focus(tester, '垃圾拦截').hasPrimaryFocus, true);
      expect(harness.page.value, 0);
      expect(_selected(tester, '垃圾拦截'), false);
      final ink = _navigationInk(tester, '垃圾拦截');
      expect(ink.canRequestFocus, true);
      expect(
        ink.focusColor ??
            Theme.of(tester.element(find.text('垃圾拦截'))).focusColor,
        Colors.transparent,
      );
      expect(_hasFocusRing(tester, '垃圾拦截'), true);
      expect(_hasFocusRing(tester, '全部文章'), false);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(harness.page.value, 1);
      expect(_selected(tester, '垃圾拦截'), true);
      expect(_focus(tester, '垃圾拦截').hasPrimaryFocus, true);
      expect(_hasFocusRing(tester, '垃圾拦截'), true);
    },
  );

  testWidgets(
    'pointer selection has no focus fill or ring; hover does not cancel keyboard ring',
    (tester) async {
      await _pumpSidebar(tester);
      await tester.tap(find.text('全部文章'));
      await tester.pumpAndSettle();
      expect(_focus(tester, '全部文章').hasPrimaryFocus, true);
      expect(_hasFocusRing(tester, '全部文章'), false);
      expect(_navigationInk(tester, '全部文章').focusColor, Colors.transparent);
      expect(_navigationInk(tester, '全部文章').overlayColor, isNull);
      expect(_navigationInk(tester, '全部文章').hoverColor, isNull);
      expect(_navigationInk(tester, '全部文章').highlightColor, isNull);

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(_hasFocusRing(tester, '垃圾拦截'), true);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: tester.getCenter(find.text('设置')));
      await tester.pumpAndSettle();
      expect(_hasFocusRing(tester, '垃圾拦截'), true);
      expect(_hasFocusRing(tester, '设置'), false);
      await tester.tap(find.text('设置'));
      await tester.pumpAndSettle();
      expect(_selected(tester, '设置'), true);
      expect(_hasFocusRing(tester, '设置'), false);
      expect(_hasFocusRing(tester, '垃圾拦截'), false);
      await mouse.removePointer();
    },
  );

  testWidgets(
    'Tab from outside and Shift Tab show one ring; disposal removes observers',
    (tester) async {
      final inputFocus = FocusNode();
      addTearDown(inputFocus.dispose);
      await _pumpSidebar(tester, inputFocus: inputFocus);
      inputFocus.requestFocus();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      // Reading-order traversal enters the row nearest the external field,
      // which need not be the first navigation entry.
      final focused = [
        for (final label in [
          '全部文章',
          '垃圾拦截',
          '最近阅读',
          '设置',
          'Normal category',
          'Normal feed',
          'Silent category',
          'Silent feed',
        ])
          if (_focus(tester, label).hasPrimaryFocus) label,
      ];
      expect(focused, hasLength(1));
      expect(_hasFocusRing(tester, focused.single), true);
      await _focusLabel(tester, '全部文章');
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(_hasFocusRing(tester, '垃圾拦截'), true);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(_hasFocusRing(tester, '全部文章'), true);
      expect(_hasFocusRing(tester, '垃圾拦截'), false);
      await tester.pumpWidget(const MaterialApp(home: SizedBox.expand()));
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the disclosure button only changes expansion and removal disposes focus safely',
    (tester) async {
      final harness = await _pumpSidebar(tester);
      await _focusLabel(tester, '全部文章');
      final row = find
          .ancestor(
            of: find.text('Silent category'),
            matching: find.byType(Row),
          )
          .first;
      await tester.tap(
        find.descendant(of: row, matching: find.byType(IconButton)).first,
      );
      await tester.pumpAndSettle();
      expect(
        harness.subscriptions.isExpanded('silent-group:${harness.group.id}'),
        false,
      );
      expect(harness.timeline.isSilentSelected.value, false);
      expect(_selected(tester, '全部文章'), true);
      await tester.tap(find.text('Silent category'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'inactive window cannot restore focus to a deselected sidebar destination',
    (tester) async {
      FocusManager.instance.listenToApplicationLifecycleChangesIfSupported();
      final harness = await _pumpSidebar(tester);
      await tester.tap(find.text('垃圾拦截'));
      await tester.pumpAndSettle();
      expect(_focus(tester, '垃圾拦截').hasPrimaryFocus, true);

      // Normal window switching preserves focus if selection did not change.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pumpAndSettle();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(_focus(tester, '垃圾拦截').hasPrimaryFocus, true);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pumpAndSettle();
      expect(_focus(tester, '垃圾拦截').hasFocus, false);
      harness.page.value = 3;
      await tester.pumpAndSettle();
      expect(_selected(tester, '设置'), true);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(_focus(tester, '垃圾拦截').hasFocus, false);
      expect(_selected(tester, '垃圾拦截'), false);

      // The retired entry is still keyboard-accessible when requested afresh.
      await _focusLabel(tester, '全部文章');
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(_focus(tester, '垃圾拦截').hasPrimaryFocus, true);
      expect(_hasFocusRing(tester, '垃圾拦截'), true);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pumpAndSettle();
      expect(_hasFocusRing(tester, '垃圾拦截'), false);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(_hasFocusRing(tester, '垃圾拦截'), true);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(harness.page.value, 1);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
  testWidgets('the last retired silent feed keeps its ungrouped entry', (
    tester,
  ) async {
    final harness = await _pumpSidebar(tester);
    final article = ArticleModel(
      entryId: 'retained',
      feedId: 'silent-feed',
      feedTitle: 'Retired',
      title: 'Retained',
      url: '',
    );
    await tester.runAsync(() async {
      await FeedSilentSettingsService.deleteGroup(harness.group.id);
      LocalArticleDbService.upsertOne(article, forceReplace: true);
    });
    harness.subscriptions.viewNodes.clear();
    harness.subscriptions.refreshUnreadCounts();
    await tester.pumpAndSettle();
    expect(find.text('暂无订阅源'), findsNothing);
    await tester.tap(find.text('未分组'));
    await tester.pumpAndSettle();
    expect(
      harness.timeline.selectedSilentGroupId.value,
      FeedSilentSettingsService.ungroupedId,
    );
    await tester.runAsync(() async {
      LocalArticleDbService.setReadState(article.entryId, true);
    });
    harness.subscriptions.refreshUnreadCounts(article.entryId);
    await tester.pumpAndSettle();
    expect(find.text('暂无订阅源'), findsOneWidget);
  });

  testWidgets('silent group badge reacts to retained-feed unread changes', (
    tester,
  ) async {
    final harness = await _pumpSidebar(tester);
    final article = ArticleModel(
      entryId: 'retired-entry',
      feedId: 'retired-feed',
      feedTitle: 'Synthetic',
      title: 'Synthetic',
      url: '',
    );
    await tester.runAsync(() async {
      await FeedSilentSettingsService.setSilent(
        'retired-feed',
        true,
        groupId: harness.group.id,
      );
      LocalArticleDbService.upsertOne(article, forceReplace: true);
    });
    harness.subscriptions.refreshUnreadCounts();
    await tester.pumpAndSettle();
    final row = find
        .ancestor(of: find.text('Silent category'), matching: find.byType(Row))
        .first;
    expect(find.descendant(of: row, matching: find.text('1')), findsOneWidget);
    expect(
      harness.subscriptions.silentGroups.single.feeds.map((f) => f.feedId),
      ['silent-feed'],
    );
    await tester.runAsync(() async {
      LocalArticleDbService.setReadState(article.entryId, true);
    });
    harness.subscriptions.refreshUnreadCounts(article.entryId);
    await tester.pumpAndSettle();
    expect(find.descendant(of: row, matching: find.text('1')), findsNothing);
  });
}
