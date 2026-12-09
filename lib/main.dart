import 'dart:async';
import 'dart:ui';

import 'package:material_ui/material_ui.dart';

import 'controllers/workspace_controller.dart';
import 'screens/home_screen.dart';
import 'services/gemini_api_service.dart';
import 'services/library_repository.dart';
import 'services/settings_service.dart';
import 'services/webview_profile_manager.dart';
import 'widgets/ui_helpers.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Cap decoded image cache to prevent memory spikes from high-res (2K/4K) images.
  PaintingBinding.instance.imageCache.maximumSize = 120;
  PaintingBinding.instance.imageCache.maximumSizeBytes = 64 * 1024 * 1024;
  LibraryRepository.ensureInitialized();

  final profileManager = WebViewProfileManager();
  await profileManager.ensureEnvironment(0);
  final libraryRepository = LibraryRepository();

  final controller = WorkspaceController(
    settingsService: SettingsService(),
    libraryRepository: libraryRepository,
    geminiApiService: GeminiApiService(),
    profileManager: profileManager,
  );
  await controller.initialize();

  runApp(
    AiStudioMultipleBuilderApp(
      controller: controller,
      onDispose: () async {
        await Future.wait([
          () async {
            try {
              await profileManager.dispose();
            } catch (_) {}
          }(),
          () async {
            try {
              await libraryRepository.close();
            } catch (_) {}
          }(),
        ]);
      },
    ),
  );
}

class AiStudioMultipleBuilderApp extends StatefulWidget {
  const AiStudioMultipleBuilderApp({
    super.key,
    required this.controller,
    this.onDispose,
  });

  final WorkspaceController controller;
  final FutureOr<void> Function()? onDispose;

  @override
  State<AiStudioMultipleBuilderApp> createState() =>
      _AiStudioMultipleBuilderAppState();
}

class _AiStudioMultipleBuilderAppState
    extends State<AiStudioMultipleBuilderApp> {
  late final AppLifecycleListener _lifecycleListener;
  bool _resourcesDisposed = false;

  @override
  void initState() {
    super.initState();
    _lifecycleListener = AppLifecycleListener(
      onExitRequested: _handleExitRequested,
    );
  }

  Future<void> _disposeResources() async {
    if (_resourcesDisposed) return;
    _resourcesDisposed = true;
    widget.controller.dispose();
    await widget.onDispose?.call();
  }

  Future<AppExitResponse> _handleExitRequested() async {
    await _disposeResources();
    return AppExitResponse.exit;
  }

  @override
  void dispose() {
    _lifecycleListener.dispose();
    safeUnawaited(_disposeResources());
    super.dispose();
  }

  ThemeData _buildTheme(Brightness brightness, Color seedColor) {
    final scheme = ColorScheme.fromSeed(
      seedColor: seedColor,
      brightness: brightness,
    );
    return ThemeData(
      colorScheme: scheme,
      useMaterial3: true,
      appBarTheme: AppBarTheme(
        elevation: 0,
        scrolledUnderElevation: 0,
        backgroundColor: scheme.surface,
        foregroundColor: scheme.onSurface,
        toolbarHeight: 48,
      ),
      cardTheme: CardThemeData(
        elevation: 0,
        color: scheme.surfaceContainerLow,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.7)),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'AI Studio Multiple Builder',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.system,
      theme: _buildTheme(Brightness.light, const Color(0xFF1A73E8)),
      darkTheme: _buildTheme(Brightness.dark, const Color(0xFF8AB4F8)),
      home: HomeScreen(controller: widget.controller),
    );
  }
}
