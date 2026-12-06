import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'controllers/workspace_controller.dart';
import 'screens/home_screen.dart';
import 'services/gemini_api_service.dart';
import 'services/library_repository.dart';
import 'services/settings_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  LibraryRepository.ensureInitialized();

  WebViewEnvironment? webViewEnvironment;
  if (!kIsWeb && Platform.isWindows) {
    try {
      final supportDir = await getApplicationSupportDirectory();
      final userDataDir = p.join(supportDir.path, 'webview2_shared_profile');
      webViewEnvironment = await WebViewEnvironment.create(
        settings: WebViewEnvironmentSettings(userDataFolder: userDataDir),
      );
    } catch (_) {
      webViewEnvironment = null;
    }
  }

  final controller = WorkspaceController(
    settingsService: SettingsService(),
    libraryRepository: LibraryRepository(),
    geminiApiService: GeminiApiService(),
  );
  await controller.initialize();

  runApp(
    AiStudioMultipleBuilderApp(
      controller: controller,
      webViewEnvironment: webViewEnvironment,
    ),
  );
}

class AiStudioMultipleBuilderApp extends StatelessWidget {
  const AiStudioMultipleBuilderApp({
    super.key,
    required this.controller,
    this.webViewEnvironment,
  });

  final WorkspaceController controller;
  final WebViewEnvironment? webViewEnvironment;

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
      home: HomeScreen(
        controller: controller,
        webViewEnvironment: webViewEnvironment,
      ),
    );
  }
}
