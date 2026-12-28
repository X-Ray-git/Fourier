import 'dart:io';
import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_displaymode/flutter_displaymode.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:get/get.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:window_manager/window_manager.dart';

import 'common/constants/constants.dart';
import 'common/constants/macos_layout_metrics.dart';
import 'common/liquid_glass/liquid_glass.dart';
import 'common/widgets/loading_widget.dart';
import 'common/widgets/macos_app_menu.dart';
import 'common/widgets/no_overscroll_indicator_behavior.dart';
import 'http/init.dart';
import 'router/app_pages.dart';
import 'pages/main/main_controller.dart';
import 'pages/timeline/timeline_controller.dart';
import 'services/account_service.dart';
import 'services/ui_diagnostic_service.dart';
import 'services/image_network_cache.dart';
import 'services/app_license_service.dart';
import 'services/app_version_service.dart';
import 'services/folo_request_metadata.dart';
import 'services/article_relation_worker.dart';
import 'services/llm_config.dart';
import 'services/mac_article_shortcut_service.dart';
import 'services/macos_display_gamut_guard.dart';
import 'services/macos_energy_diagnostic_service.dart';
import 'services/macos_window_activity_service.dart';
import 'utils/storage.dart';
import 'services/undo_service.dart';
import 'utils/macos_window_controls.dart';

class UndoReadIntent extends Intent {
  const UndoReadIntent();
}

class RedoReadIntent extends Intent {
  const RedoReadIntent();
}

class OpenSettingsIntent extends Intent {
  const OpenSettingsIntent();
}

class RefreshTimelineIntent extends Intent {
  const RefreshTimelineIntent();
}

enum MacSection { allArticles, filterReview }

class NavigateMacSectionIntent extends Intent {
  const NavigateMacSectionIntent(this.section);

  final MacSection section;
}

class SelectUnselectedArticleBoundaryIntent extends Intent {
  const SelectUnselectedArticleBoundaryIntent(this.direction);

  final int direction;
}

class SelectUnselectedArticleBoundaryAction
    extends Action<SelectUnselectedArticleBoundaryIntent> {
  @override
  bool isEnabled(SelectUnselectedArticleBoundaryIntent intent) =>
      MacArticleShortcutService.instance.canSelectBoundary;

  @override
  Object? invoke(SelectUnselectedArticleBoundaryIntent intent) {
    MacArticleShortcutService.instance.selectBoundary(intent.direction);
    return null;
  }
}

void main() async {
  final binding = WidgetsFlutterBinding.ensureInitialized();
  await UiDiagnosticService.initialize();
  AppLicenseService.register();

  // 扩大全局图片内存缓存池到 300MB，解决长列表大图滚动时由于频繁换入换出导致的解码掉帧问题
  PaintingBinding.instance.imageCache.maximumSizeBytes = 1024 * 1024 * 300;

  // 初始化存储
  await GStorage.init();
  ImageNetworkCache.initialize();
  unawaited(ImageNetworkCache.maintainFiles());
  await LlmConfig.migrateLegacyModelAliases();
  await ArticleRelationWorker.initialize();

  // 初始化运行时版本信息，供请求头与设置页统一读取 pubspec 版本
  await AppVersionService.init();
  await FoloRequestMetadata.init();

  // 初始化网络请求
  Request();

  // 注册服务
  Get.put(AccountService());

  // 设置状态栏样式 (全局透明)
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarDividerColor: Colors.transparent,
    ),
  );

  // 设置沉浸式状态栏
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);

  // 设置高帧率（Android）
  if (Platform.isAndroid) {
    try {
      await FlutterDisplayMode.setHighRefreshRate();
    } catch (e) {
      debugPrint('Error setting high refresh rate: $e');
    }
  }

  // macOS 窗口先在隐藏状态完成配置，首帧栅格化后再一次性显示。
  var shouldShowMacWindow = false;
  if (Platform.isMacOS) {
    await LiquidGlassWidgets.initialize();
    await windowManager.ensureInitialized();
    await MacosWindowActivityService.initialize();
    const windowOptions = WindowOptions(
      size: Size(1000, 750),
      minimumSize: Size(600, 500),
      center: true,
      backgroundColor: Colors.transparent,
      skipTaskbar: false,
      titleBarStyle: TitleBarStyle.hidden,
    );
    await windowManager.waitUntilReadyToShow(windowOptions);
    await windowManager.setMovable(false);
    shouldShowMacWindow = true;
  }

  runApp(const FourierApp());
  unawaited(MacosEnergyDiagnosticService.initialize());

  if (shouldShowMacWindow) {
    try {
      await binding.waitUntilFirstFrameRasterized.timeout(
        const Duration(seconds: 5),
      );
    } on TimeoutException {
      debugPrint('macOS first frame timed out; showing the window fallback.');
    }
    await windowManager.show();
  }
}

/// 应用入口
class FourierApp extends StatelessWidget {
  const FourierApp({super.key});

  static final TransitionBuilder dialogBuilder = FlutterSmartDialog.init(
    // The reader and its overlays use the app's Flutter Material theme.
    styleBuilder: (overlay) =>
        Material(color: Colors.transparent, child: overlay),
    toastBuilder: (msg) => _CustomToast(msg: msg),
    loadingBuilder: (msg) => LoadingWidget(msg: msg),
  );

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: GStorage.setting.listenable(
        keys: const [StorageKeys.appearanceMode],
      ),
      builder: (context, settingsBox, child) {
        final appearanceMode = _currentAppearanceMode;
        return GetMaterialApp(
          title: AppConstants.appName,
          debugShowCheckedModeBanner: false,
          scrollBehavior: const NoOverscrollIndicatorBehavior(),

          // 多语言
          localizationsDelegates: const [
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: const [Locale('zh', 'CN'), Locale('en', 'US')],
          locale: const Locale('zh', 'CN'),
          fallbackLocale: const Locale('en', 'US'),

          // 路由
          getPages: appPages,
          initialRoute: Routes.main,
          defaultTransition: Transition.native,

          // 主题 (注入全局组件规范)
          theme: ThemeData(
            colorScheme: _defaultLightScheme,
            useMaterial3: true,
            brightness: Brightness.light,
            scaffoldBackgroundColor: _defaultLightScheme.surface,
            appBarTheme: AppBarTheme(
              backgroundColor: _defaultLightScheme.surface,
              scrolledUnderElevation: 0, // 全局移除 AppBar 滚动时的生硬投影色
              elevation: 0,
              centerTitle: true,
              iconTheme: IconThemeData(color: _defaultLightScheme.onSurface),
            ),
            cardTheme: CardThemeData(
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16), // 全局统一 16px 卡片圆角
              ),
              clipBehavior: Clip.antiAlias,
            ),
            pageTransitionsTheme: const PageTransitionsTheme(
              builders: {
                TargetPlatform.android: PredictiveBackPageTransitionsBuilder(),
              },
            ),
          ),
          darkTheme: ThemeData(
            colorScheme: _defaultDarkScheme,
            useMaterial3: true,
            brightness: Brightness.dark,
            scaffoldBackgroundColor: _defaultDarkScheme.surface,
            appBarTheme: AppBarTheme(
              backgroundColor: _defaultDarkScheme.surface,
              scrolledUnderElevation: 0,
              elevation: 0,
              centerTitle: true,
              iconTheme: IconThemeData(color: _defaultDarkScheme.onSurface),
            ),
            cardTheme: CardThemeData(
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
              clipBehavior: Clip.antiAlias,
            ),
            pageTransitionsTheme: const PageTransitionsTheme(
              builders: {
                TargetPlatform.android: PredictiveBackPageTransitionsBuilder(),
              },
            ),
          ),
          themeMode: _themeModeFor(appearanceMode),

          // SmartDialog 注入毛玻璃版全局基础 Toast
          builder: (context, child) {
            final brightness = Theme.of(context).brightness;
            final appChild = Shortcuts(
              shortcuts: <ShortcutActivator, Intent>{
                SingleActivator(
                  LogicalKeyboardKey.keyZ,
                  meta: Platform.isMacOS,
                  control: !Platform.isMacOS,
                ): const UndoReadIntent(),
                if (Platform.isMacOS)
                  const SingleActivator(
                    LogicalKeyboardKey.keyZ,
                    meta: true,
                    shift: true,
                  ): const RedoReadIntent(),
                if (Platform.isMacOS)
                  SingleActivator(LogicalKeyboardKey.comma, meta: true):
                      const OpenSettingsIntent(),
                if (Platform.isMacOS)
                  SingleActivator(LogicalKeyboardKey.keyR, meta: true):
                      const RefreshTimelineIntent(),
                if (Platform.isMacOS)
                  SingleActivator(LogicalKeyboardKey.digit1, meta: true):
                      const NavigateMacSectionIntent(MacSection.allArticles),
                if (Platform.isMacOS)
                  SingleActivator(LogicalKeyboardKey.digit2, meta: true):
                      const NavigateMacSectionIntent(MacSection.filterReview),
                if (Platform.isMacOS)
                  const SingleActivator(LogicalKeyboardKey.arrowLeft):
                      const SelectUnselectedArticleBoundaryIntent(-1),
                if (Platform.isMacOS)
                  const SingleActivator(LogicalKeyboardKey.arrowRight):
                      const SelectUnselectedArticleBoundaryIntent(1),
              },
              child: Actions(
                actions: <Type, Action<Intent>>{
                  UndoReadIntent: CallbackAction<UndoReadIntent>(
                    onInvoke: (intent) {
                      final focusContext =
                          FocusManager.instance.primaryFocus?.context;
                      if (focusContext
                              ?.findAncestorWidgetOfExactType<EditableText>() !=
                          null) {
                        return null;
                      }
                      unawaited(UndoService.undoLastAction());
                      return null;
                    },
                  ),
                  RedoReadIntent: CallbackAction<RedoReadIntent>(
                    onInvoke: (intent) {
                      final focusContext =
                          FocusManager.instance.primaryFocus?.context;
                      if (focusContext
                              ?.findAncestorWidgetOfExactType<EditableText>() !=
                          null) {
                        return null;
                      }
                      unawaited(UndoService.redoLastAction());
                      return null;
                    },
                  ),
                  OpenSettingsIntent: CallbackAction<OpenSettingsIntent>(
                    onInvoke: (intent) {
                      if (Get.currentRoute != Routes.main) {
                        Get.until(
                          (route) => route.settings.name == Routes.main,
                        );
                      }
                      if (Get.isRegistered<MainController>()) {
                        Get.find<MainController>().changeIndex(3);
                      }
                      return null;
                    },
                  ),
                  RefreshTimelineIntent: CallbackAction<RefreshTimelineIntent>(
                    onInvoke: (intent) {
                      final focusContext =
                          FocusManager.instance.primaryFocus?.context;
                      if (focusContext
                              ?.findAncestorWidgetOfExactType<EditableText>() !=
                          null) {
                        return null;
                      }
                      if (Get.isRegistered<TimelineController>()) {
                        unawaited(
                          Get.find<TimelineController>()
                              .loadFeedsThenArticles(),
                        );
                      }
                      return null;
                    },
                  ),
                  NavigateMacSectionIntent:
                      CallbackAction<NavigateMacSectionIntent>(
                        onInvoke: (intent) {
                          if (Get.currentRoute != Routes.main) {
                            Get.until(
                              (route) => route.settings.name == Routes.main,
                            );
                          }
                          if (!Get.isRegistered<MainController>() ||
                              !Get.isRegistered<TimelineController>()) {
                            return null;
                          }

                          final mainController = Get.find<MainController>();
                          final timelineController =
                              Get.find<TimelineController>();
                          switch (intent.section) {
                            case MacSection.allArticles:
                              timelineController.setTimelineScope();
                              mainController.selectIndex(0);
                              break;
                            case MacSection.filterReview:
                              mainController.selectIndex(1);
                              break;
                          }
                          return null;
                        },
                      ),
                  SelectUnselectedArticleBoundaryIntent:
                      SelectUnselectedArticleBoundaryAction(),
                },
                child: dialogBuilder(context, child),
              ),
            );
            Widget result = ValueListenableBuilder(
              valueListenable: GStorage.setting.listenable(
                keys: const [StorageKeys.macosMaxFlingVelocity],
              ),
              child: appChild,
              builder: (context, _, child) {
                return ScrollConfiguration(
                  behavior: NoOverscrollIndicatorBehavior(
                    macosMaxFlingVelocity: NoOverscrollIndicatorBehavior
                        .currentMacosMaxFlingVelocity,
                  ),
                  child: child ?? const SizedBox.shrink(),
                );
              },
            );
            if (Platform.isMacOS) {
              result = MacOSAppMenu(child: result);
              result = _MacOSAppearanceSync(
                mode: appearanceMode,
                child: MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(platformBrightness: brightness),
                  child: result,
                ),
              );
            }
            return result;
          },
          navigatorObservers: [FlutterSmartDialog.observer],
        );
      },
    );
  }

  static String get _currentAppearanceMode {
    final raw = GStorage.setting.get(
      StorageKeys.appearanceMode,
      defaultValue: AppConstants.defaultAppearanceMode,
    );
    return switch (raw) {
      'light' || 'dark' || 'system' => raw as String,
      _ => AppConstants.defaultAppearanceMode,
    };
  }

  static ThemeMode _themeModeFor(String mode) {
    return switch (mode) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };
  }

  // ── Folo UIKit 配色 ──────────────────────────
  // accent: #FF5C00 · 表面: 中性灰白 · 文字: 高对比
  static const _accent = Color(0xFFFF5C00);
  static const _onAccent = Color(0xFFFFFFFF);
  // primary container: 亮/暗两套
  static const _primaryContainerLight = Color(0xFFFFD4B8);
  static const _onPrimaryContainerLight = Color(0xFF331100);
  static const _primaryContainerDark = Color(0xFF5C2800);
  static const _onPrimaryContainerDark = Color(0xFFFFD4B8);

  static final _defaultLightScheme = ColorScheme(
    brightness: Brightness.light,
    primary: _accent,
    onPrimary: _onAccent,
    primaryContainer: _primaryContainerLight,
    onPrimaryContainer: _onPrimaryContainerLight,
    secondary: _accent,
    onSecondary: _onAccent,
    error: const Color(0xFFBA1A1A),
    onError: const Color(0xFFFFFFFF),
    errorContainer: const Color(0xFFFFDAD6),
    onErrorContainer: const Color(0xFF410002),
    surface: const Color(0xFFFAFAFA),
    onSurface: const Color(0xFF1C1B1F),
    surfaceContainerHighest: const Color(0xFFEDEDED),
    surfaceContainerLow: const Color(0xFFF5F5F5),
    surfaceContainer: const Color(0xFFF0F0F0),
    surfaceContainerHigh: const Color(0xFFE8E8E8),
    onSurfaceVariant: const Color(0xFF666666),
    outline: const Color(0xFF8E8E93),
    outlineVariant: const Color(0xFFDEDEDE),
    shadow: const Color(0xFF000000),
    scrim: const Color(0xFF000000),
    inverseSurface: const Color(0xFF313033),
    onInverseSurface: const Color(0xFFF4EFF4),
    inversePrimary: const Color(0xFFD96E2C),
  );

  static final _defaultDarkScheme = ColorScheme(
    brightness: Brightness.dark,
    primary: _accent,
    onPrimary: _onAccent,
    primaryContainer: _primaryContainerDark,
    onPrimaryContainer: _onPrimaryContainerDark,
    secondary: _accent,
    onSecondary: _onAccent,
    error: const Color(0xFFFFB4AB),
    onError: const Color(0xFF690005),
    errorContainer: const Color(0xFF93000A),
    onErrorContainer: const Color(0xFFFFDAD6),
    surface: const Color(0xFF1A1A1C),
    onSurface: const Color(0xFFE6E1E5),
    surfaceContainerHighest: const Color(0xFF3A3A3C),
    surfaceContainerLow: const Color(0xFF2C2C2E),
    surfaceContainer: const Color(0xFF333336),
    surfaceContainerHigh: const Color(0xFF444446),
    onSurfaceVariant: const Color(0xFFBEBEC3),
    outline: const Color(0xFF636366),
    outlineVariant: const Color(0xFF3A3A3C),
    shadow: const Color(0xFF000000),
    scrim: const Color(0xFF000000),
    inverseSurface: const Color(0xFFE6E1E5),
    onInverseSurface: const Color(0xFF313033),
    inversePrimary: const Color(0xFFD96E2C),
  );
}

class _MacOSAppearanceSync extends StatefulWidget {
  final String mode;
  final Widget child;

  const _MacOSAppearanceSync({required this.mode, required this.child});

  @override
  State<_MacOSAppearanceSync> createState() => _MacOSAppearanceSyncState();
}

class _MacOSAppearanceSyncState extends State<_MacOSAppearanceSync> {
  late final MacosDisplayGamutGuard _gamutGuard;

  @override
  void initState() {
    super.initState();
    _gamutGuard = MacosDisplayGamutGuard();
    _syncAppearance();
    unawaited(
      MacOSWindowControls.setSidebarGlassGeometry(
        width: MacOSLayoutMetrics.sidebarExpandedWidth,
        margin: MacOSLayoutMetrics.sidebarPanelMarginValue,
        radius: MacOSLayoutMetrics.sidebarPanelRadius,
      ),
    );
  }

  @override
  void dispose() {
    _gamutGuard.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _MacOSAppearanceSync oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.mode != oldWidget.mode) {
      _syncAppearance();
    }
  }

  void _syncAppearance() {
    unawaited(MacOSWindowControls.setAppearance(widget.mode));
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// 全局基础 Toast (毛玻璃胶囊形态)
/// 作为未调用 AppFeedback 时的全局兜底方案，保持视觉大一统。
class _CustomToast extends StatelessWidget {
  final String msg;

  const _CustomToast({required this.msg});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    // 背景色：采用与当前亮度适配的半透明基色，以衬托毛玻璃效果
    final bgColor = isDark
        ? const Color(0xFF1C1C1E).withValues(alpha: 0.85)
        : const Color(0xFFF9F9F9).withValues(alpha: 0.85);

    return SafeArea(
      child: Container(
        margin: const EdgeInsets.only(bottom: 48), // 避开底部安全区和可能的导航栏
        constraints: const BoxConstraints(maxWidth: 320),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              decoration: BoxDecoration(
                color: bgColor,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: cs.outlineVariant.withValues(alpha: 0.5),
                  width: 0.5,
                ),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.08),
                    blurRadius: 16,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Text(
                msg,
                style: TextStyle(
                  color: cs.onSurface,
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  height: 1.3,
                ),
                textAlign: TextAlign.center,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
