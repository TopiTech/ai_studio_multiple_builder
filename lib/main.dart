import 'package:material_ui/material_ui.dart';

import 'controllers/workspace_controller.dart';
import 'models/app_settings.dart';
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

  if (controller.settings.webViewAccountMode == WebViewAccountMode.dual &&
      profileManager.supportsMultiAccount) {
    await profileManager.ensureEnvironment(1);
  }

  runApp(AiStudioMultipleBuilderApp(controller: controller));
}

class AiStudioMultipleBuilderApp extends StatelessWidget {
  const AiStudioMultipleBuilderApp({
    super.key,
    required this.controller,
  });

  final WorkspaceController controller;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'AI Studio Multiple Builder',
      debugShowCheckedModeBanner: false,
      themeMode: ThemeMode.system,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF1A73E8),
        useMaterial3: true,
        brightness: Brightness.light,
      ),
      darkTheme: ThemeData(
        colorSchemeSeed: const Color(0xFF8AB4F8),
        useMaterial3: true,
        brightness: Brightness.dark,
      ),
      home: HomeScreen(controller: controller),
    );
  }
}
