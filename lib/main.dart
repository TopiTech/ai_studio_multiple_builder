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

void _registerGlobalErrorHandlers() {
  FlutterError.onError = (FlutterErrorDetails details) {
    debugPrint(
      'FlutterError (${details.exception.runtimeType}) in ${details.library ?? 'unknown'}',
    );
  };
  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    debugPrint('Uncaught platform error (${error.runtimeType})');
    return true;
  };
}

Future<void> _disposeStartupResources({
  WorkspaceController? controller,
  WebViewProfileManager? profileManager,
  LibraryRepository? libraryRepository,
}) async {
  controller?.dispose();
  await Future.wait([
    if (profileManager != null)
      () async {
        try {
          await profileManager.dispose();
        } catch (_) {}
      }(),
    if (libraryRepository != null)
      () async {
        try {
          await libraryRepository.close();
        } catch (_) {}
      }(),
  ]);
}

ThemeData _buildAppTheme(Brightness brightness, Color seedColor) {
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

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  _registerGlobalErrorHandlers();
  // Cap decoded image cache to prevent memory spikes from high-res (2K/4K) images.
  PaintingBinding.instance.imageCache.maximumSize = 120;
  PaintingBinding.instance.imageCache.maximumSizeBytes = 64 * 1024 * 1024;

  WebViewProfileManager? profileManager;
  LibraryRepository? libraryRepository;
  WorkspaceController? controller;

  try {
    LibraryRepository.ensureInitialized();

    profileManager = WebViewProfileManager();
    await profileManager.ensureEnvironment(0);
    libraryRepository = LibraryRepository();

    controller = WorkspaceController(
      settingsService: SettingsService(),
      libraryRepository: libraryRepository,
      geminiApiService: GeminiApiService(),
      profileManager: profileManager,
    );
    await controller.initialize();
  } catch (error) {
    debugPrint('Startup initialization failed (${error.runtimeType})');
    await _disposeStartupResources(
      controller: controller,
      profileManager: profileManager,
      libraryRepository: libraryRepository,
    );
    runApp(StartupErrorApp(errorType: error.runtimeType.toString()));
    return;
  }

  final initializedProfileManager = profileManager;
  final initializedLibraryRepository = libraryRepository;

  runApp(
    AiStudioMultipleBuilderApp(
      controller: controller,
      onDispose: () => _disposeStartupResources(
        profileManager: initializedProfileManager,
        libraryRepository: initializedLibraryRepository,
      ),
    ),
  );
}

class StartupErrorApp extends StatelessWidget {
  const StartupErrorApp({super.key, required this.errorType});

  final String errorType;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'AI Studio Multiple Builder',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.system,
      theme: _buildAppTheme(Brightness.light, const Color(0xFF1A73E8)),
      darkTheme: _buildAppTheme(Brightness.dark, const Color(0xFF8AB4F8)),
      home: Scaffold(
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Card(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Initialization Failed',
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'The application could not complete startup initialization. Please restart the app.',
                      ),
                      const SizedBox(height: 8),
                      Text('Error type: $errorType'),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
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

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'AI Studio Multiple Builder',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.system,
      theme: _buildAppTheme(Brightness.light, const Color(0xFF1A73E8)),
      darkTheme: _buildAppTheme(Brightness.dark, const Color(0xFF8AB4F8)),
      home: HomeScreen(controller: widget.controller),
    );
  }
}
