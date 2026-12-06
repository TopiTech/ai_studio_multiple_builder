import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../controllers/workspace_controller.dart';
import 'library_screen.dart';
import 'settings_screen.dart';
import 'workspace_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.controller,
    this.webViewEnvironment,
  });

  final WorkspaceController controller;
  final WebViewEnvironment? webViewEnvironment;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int _selectedTab = 0;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        if (!widget.controller.isInitialized) {
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        }

        final isWide = MediaQuery.of(context).size.width >= 820;
        final pages = [
          WorkspaceScreen(
            controller: widget.controller,
            webViewEnvironment: widget.webViewEnvironment,
            onOpenSettings: () => setState(() => _selectedTab = 2),
          ),
          LibraryScreen(controller: widget.controller),
          SettingsScreen(controller: widget.controller),
        ];

        final destinations = [
          const NavigationDestination(
            icon: Icon(Icons.grid_view_outlined),
            selectedIcon: Icon(Icons.grid_view),
            label: 'ワークスペース',
          ),
          NavigationDestination(
            icon: Badge(
              isLabelVisible: widget.controller.sessions.isNotEmpty,
              label: Text('${widget.controller.sessions.length}'),
              child: const Icon(Icons.photo_library_outlined),
            ),
            selectedIcon: const Icon(Icons.photo_library),
            label: '精査ライブラリ',
          ),
          const NavigationDestination(
            icon: Icon(Icons.settings_outlined),
            selectedIcon: Icon(Icons.settings),
            label: '設定',
          ),
        ];

        return Scaffold(
          appBar: AppBar(
            title: const Text('AI Studio Multiple Builder'),
            centerTitle: false,
          ),
          body: Row(
            children: [
              if (isWide)
                NavigationRail(
                  selectedIndex: _selectedTab,
                  onDestinationSelected: (i) =>
                      setState(() => _selectedTab = i),
                  labelType: NavigationRailLabelType.all,
                  destinations: [
                    const NavigationRailDestination(
                      icon: Icon(Icons.grid_view_outlined),
                      selectedIcon: Icon(Icons.grid_view),
                      label: Text('ワークスペース'),
                    ),
                    NavigationRailDestination(
                      icon: Badge(
                        isLabelVisible: widget.controller.sessions.isNotEmpty,
                        label: Text('${widget.controller.sessions.length}'),
                        child: const Icon(Icons.photo_library_outlined),
                      ),
                      selectedIcon: const Icon(Icons.photo_library),
                      label: const Text('精査ライブラリ'),
                    ),
                    const NavigationRailDestination(
                      icon: Icon(Icons.settings_outlined),
                      selectedIcon: Icon(Icons.settings),
                      label: Text('設定'),
                    ),
                  ],
                ),
              if (isWide) const VerticalDivider(width: 1),
              Expanded(
                child: IndexedStack(
                  index: _selectedTab,
                  children: pages,
                ),
              ),
            ],
          ),
          bottomNavigationBar: isWide
              ? null
              : NavigationBar(
                  selectedIndex: _selectedTab,
                  onDestinationSelected: (i) =>
                      setState(() => _selectedTab = i),
                  destinations: destinations,
                ),
        );
      },
    );
  }
}
