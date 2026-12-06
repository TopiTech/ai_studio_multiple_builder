import 'package:material_ui/material_ui.dart';

import 'controllers/workspace_controller.dart';
import 'screens/home_screen.dart';
import 'services/gemini_api_service.dart';
import 'services/library_repository.dart';
import 'services/settings_service.dart';
import 'services/webview_profile_manager.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  LibraryRepository.ensureInitialized();

  final profileManager = WebViewProfileManager();
  await profileManager.ensureEnvironment(0);

  final controller = WorkspaceController(
    settingsService: SettingsService(),
    libraryRepository: LibraryRepository(),
    geminiApiService: GeminiApiService(),
    profileManager: profileManager,
  );
  await controller.initialize();

  runApp(AiStudioMultipleBuilderApp(controller: controller));
}

class AiStudioMultipleBuilderApp extends StatelessWidget {
  const AiStudioMultipleBuilderApp({
    super.key,
    required this.controller,
  });

  final WorkspaceController controller;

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
      home: HomeScreen(controller: controller),
    );
  }
}
