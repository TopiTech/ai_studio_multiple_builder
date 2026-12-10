import 'package:material_ui/material_ui.dart';

import '../controllers/workspace_controller.dart';
import '../services/library_repository.dart';
import '../widgets/capture_notification_overlay.dart';
import '../widgets/image_export_actions.dart';
import '../widgets/synchronized_compare_view.dart';
import 'library_screen.dart';
import 'settings_screen.dart';
import 'workspace_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.controller,
    this.pickDirectoryOverride,
    this.safWriterOverride,
    this.captureNotificationDuration = const Duration(seconds: 8),
  });

  final WorkspaceController controller;
  final PickDirectoryCallback? pickDirectoryOverride;
  final SafFileWriter? safWriterOverride;
  final Duration captureNotificationDuration;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int _selectedTab = 0;
  bool _isWorkspaceFocusMode = false;
  late bool _isInitialized;
  late int _lastWorkspaceNavigationSeq;

  @override
  void initState() {
    super.initState();
    _isInitialized = widget.controller.isInitialized;
    _lastWorkspaceNavigationSeq = widget.controller.workspaceNavigationSeq;
    widget.controller.addListener(_onControllerChanged);
  }

  @override
  void didUpdateWidget(covariant HomeScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_onControllerChanged);
      _isInitialized = widget.controller.isInitialized;
      _lastWorkspaceNavigationSeq = widget.controller.workspaceNavigationSeq;
      widget.controller.addListener(_onControllerChanged);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final nextInit = widget.controller.isInitialized;
    final nextNavSeq = widget.controller.workspaceNavigationSeq;
    if (nextInit != _isInitialized ||
        nextNavSeq != _lastWorkspaceNavigationSeq) {
      setState(() {
        _isInitialized = nextInit;
        if (nextNavSeq != _lastWorkspaceNavigationSeq) {
          _lastWorkspaceNavigationSeq = nextNavSeq;
          _isWorkspaceFocusMode = false;
          _selectedTab = 0;
        }
      });
    }
  }

  Widget _buildLibraryBadge(IconData iconData) {
    return ListenableBuilder(
      listenable: widget.controller.library,
      builder: (context, _) {
        final count = widget.controller.sessions.length;
        return Badge(
          isLabelVisible: count > 0,
          label: Text('$count'),
          child: Icon(iconData),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_isInitialized) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    final width = MediaQuery.sizeOf(context).width;
    final isWide = width >= WorkspaceScreen.desktopRailBreakpoint;
    final isCompactWorkspace = !isWide && _selectedTab == 0;
    final isFocusEligible = width < WorkspaceScreen.compactWidthBreakpoint;
    final hideBottomNav =
        isCompactWorkspace && isFocusEligible && _isWorkspaceFocusMode;
    final pages = [
      WorkspaceScreen(
        controller: widget.controller,
        onOpenSettings: () => setState(() {
          _isWorkspaceFocusMode = false;
          _selectedTab = 2;
        }),
        isFocusMode: isFocusEligible && _isWorkspaceFocusMode,
        onToggleFocusMode: () =>
            setState(() => _isWorkspaceFocusMode = !_isWorkspaceFocusMode),
        pickDirectoryOverride: widget.pickDirectoryOverride,
        safWriterOverride: widget.safWriterOverride,
      ),
      LibraryScreen(
        controller: widget.controller,
        pickDirectoryOverride: widget.pickDirectoryOverride,
        safWriterOverride: widget.safWriterOverride,
      ),
      SettingsScreen(controller: widget.controller),
    ];

    final destinations = [
      const NavigationDestination(
        icon: Icon(Icons.grid_view_outlined),
        selectedIcon: Icon(Icons.grid_view),
        label: 'ワークスペース',
      ),
      NavigationDestination(
        icon: _buildLibraryBadge(Icons.photo_library_outlined),
        selectedIcon: _buildLibraryBadge(Icons.photo_library),
        label: '画像ライブラリ',
      ),
      const NavigationDestination(
        icon: Icon(Icons.settings_outlined),
        selectedIcon: Icon(Icons.settings),
        label: '設定',
      ),
    ];

    final mainContent = Row(
      children: [
        if (isWide)
          NavigationRail(
            selectedIndex: _selectedTab,
            onDestinationSelected: (i) => setState(() {
              if (i != 0) _isWorkspaceFocusMode = false;
              _selectedTab = i;
            }),
            labelType: NavigationRailLabelType.all,
            destinations: [
              const NavigationRailDestination(
                icon: Icon(Icons.grid_view_outlined),
                selectedIcon: Icon(Icons.grid_view),
                label: Text('ワークスペース'),
              ),
              NavigationRailDestination(
                icon: _buildLibraryBadge(Icons.photo_library_outlined),
                selectedIcon: _buildLibraryBadge(Icons.photo_library),
                label: const Text('画像ライブラリ'),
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
          key: const ValueKey('home_main_content'),
          child: IndexedStack(index: _selectedTab, children: pages),
        ),
      ],
    );

    return Scaffold(
      appBar: isCompactWorkspace
          ? null
          : AppBar(
              title: const Text(
                'AI Studio Multiple Builder',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
              centerTitle: false,
              bottom: PreferredSize(
                preferredSize: const Size.fromHeight(1),
                child: Divider(
                  height: 1,
                  color: Theme.of(context).colorScheme.outlineVariant,
                ),
              ),
              actions: [
                ListenableBuilder(
                  listenable: widget.controller,
                  builder: (context, _) {
                    if (!widget.controller.isAdvancedMode) {
                      return const SizedBox.shrink();
                    }
                    final scheme = Theme.of(context).colorScheme;
                    return Padding(
                      padding: const EdgeInsets.only(right: 12),
                      child: ActionChip(
                        avatar: Icon(
                          Icons.tune,
                          size: 14,
                          color: scheme.primary,
                        ),
                        label: Text(
                          'アドバンス',
                          style: Theme.of(context).textTheme.labelSmall
                              ?.copyWith(
                                color: scheme.primary,
                                fontWeight: FontWeight.w600,
                              ),
                        ),
                        visualDensity: VisualDensity.compact,
                        side: BorderSide(
                          color: scheme.primary.withValues(alpha: 0.4),
                        ),
                        backgroundColor: scheme.primaryContainer.withValues(
                          alpha: 0.45,
                        ),
                        tooltip: '設定でアドバンスモードを変更',
                        onPressed: () => setState(() {
                          _isWorkspaceFocusMode = false;
                          _selectedTab = 2;
                        }),
                      ),
                    );
                  },
                ),
              ],
            ),
      body: Stack(
        children: [
          SafeArea(
            top: isCompactWorkspace,
            bottom: isCompactWorkspace && hideBottomNav,
            left: isCompactWorkspace,
            right: isCompactWorkspace,
            child: mainContent,
          ),
          Positioned(
            top: isCompactWorkspace
                ? MediaQuery.paddingOf(context).top + 8
                : 10,
            left: 12,
            right: 12,
            child: Align(
              alignment: Alignment.topRight,
              heightFactor: 1.0,
              child: CaptureNotificationOverlay(
                controller: widget.controller,
                autoDismissDuration: widget.captureNotificationDuration,
                pickDirectoryOverride: widget.pickDirectoryOverride,
                safWriterOverride: widget.safWriterOverride,
                onInspectSession: (sessionId) {
                  Navigator.of(context).push<void>(
                    MaterialPageRoute<void>(
                      builder: (_) => SynchronizedCompareView(
                        sessionId: sessionId,
                        controller: widget.controller,
                        pickDirectoryOverride: widget.pickDirectoryOverride,
                        safWriterOverride: widget.safWriterOverride,
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ],
      ),
      bottomNavigationBar: (isWide || hideBottomNav)
          ? null
          : NavigationBar(
              height: 58,
              selectedIndex: _selectedTab,
              onDestinationSelected: (i) => setState(() {
                if (i != 0) _isWorkspaceFocusMode = false;
                _selectedTab = i;
              }),
              destinations: destinations,
            ),
    );
  }
}
