import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../controllers/workspace_controller.dart';
import '../models/app_settings.dart';
import 'pane_override_dialog.dart';
import 'ui_helpers.dart';

class WebviewPaneWidget extends StatefulWidget {
  const WebviewPaneWidget({
    super.key,
    required this.paneIndex,
    required this.controller,
    this.showHeader = true,
    this.edgeToEdge = false,
  });

  final int paneIndex;
  final WorkspaceController controller;
  final bool showHeader;
  final bool edgeToEdge;

  @override
  State<WebviewPaneWidget> createState() => _WebviewPaneWidgetState();
}

class _WebviewPaneWidgetState extends State<WebviewPaneWidget> {
  InAppWebViewController? _activeWebController;
  WorkspaceController? _registeredOwner;
  int? _registeredPaneIndex;
  String? _activeControllerKey;
  String? _activeCaptureNonce;

  static String _generateCaptureNonce() {
    final rng = Random.secure();
    final buf = StringBuffer();
    for (var i = 0; i < 16; i++) {
      buf.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }

  String _currentWebViewKey(WorkspaceController ctrl) {
    final envId = identityHashCode(
      ctrl.webViewEnvironmentForPane(widget.paneIndex),
    );
    return '${widget.paneIndex}|${ctrl.accountIndexForPane(widget.paneIndex)}|${ctrl.settings.effectiveUserAgent ?? 'default'}|$envId';
  }

  bool _isActiveController(InAppWebViewController webController) =>
      mounted &&
      identical(_activeWebController, webController) &&
      _activeControllerKey == _currentWebViewKey(widget.controller);

  void _releaseActiveController() {
    final active = _activeWebController;
    if (active != null) {
      try {
        active.removeJavaScriptHandler(handlerName: 'onImageCaptured');
      } catch (_) {}
      final owner = _registeredOwner ?? widget.controller;
      final paneIndex = _registeredPaneIndex ?? widget.paneIndex;
      owner.unregisterWebController(paneIndex, active, notify: false);
      _activeWebController = null;
      _registeredOwner = null;
      _registeredPaneIndex = null;
      _activeControllerKey = null;
      _activeCaptureNonce = null;
    }
  }

  @override
  void didUpdateWidget(covariant WebviewPaneWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    final active = _activeWebController;
    if (active == null) return;
    final nextKey = _currentWebViewKey(widget.controller);
    if (_activeControllerKey != nextKey) {
      _releaseActiveController();
      return;
    }
    if (!identical(oldWidget.controller, widget.controller) ||
        oldWidget.paneIndex != widget.paneIndex) {
      (_registeredOwner ?? oldWidget.controller).unregisterWebController(
        _registeredPaneIndex ?? oldWidget.paneIndex,
        active,
        notify: false,
      );
      _registeredOwner = widget.controller;
      _registeredPaneIndex = widget.paneIndex;
      widget.controller.registerWebController(
        widget.paneIndex,
        active,
        captureNonce: _activeCaptureNonce,
      );
    }
  }

  @override
  void dispose() {
    _releaseActiveController();
    super.dispose();
  }

  static int _effectivePort(Uri uri) =>
      uri.hasPort ? uri.port : (uri.scheme.toLowerCase() == 'https' ? 443 : 80);

  static bool _matchesConfiguredHttpOrigin(Uri candidate, String configuredUrl) {
    final configured = Uri.tryParse(configuredUrl.trim());
    if (configured == null || configured.scheme.toLowerCase() != 'http') {
      return false;
    }
    return AppSettings.canonicalHost(candidate.host) ==
            AppSettings.canonicalHost(configured.host) &&
        _effectivePort(candidate) == _effectivePort(configured);
  }

  static bool _isAllowedNavigationUri(
    Uri uri, {
    required bool isMainFrame,
    required WorkspaceController ctrl,
  }) {
    final s = uri.scheme.toLowerCase();
    if (s == 'https' || s == 'about') {
      return true;
    }
    if (s == 'blob') {
      return !isMainFrame;
    }
    if (s == 'http') {
      final host = AppSettings.canonicalHost(uri.host);
      if (host.isEmpty) return false;
      return _matchesConfiguredHttpOrigin(uri, ctrl.settings.aiStudioUrl) ||
          _matchesConfiguredHttpOrigin(uri, ctrl.settings.aiStudioImageUrl);
    }
    return !isMainFrame && s == 'data';
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final state = ctrl.paneStates[widget.paneIndex];
    final theme = Theme.of(context);
    final isMultiAccount = ctrl.settings.webViewAccountMode.isMultiAccount;
    final accountIndex = ctrl.accountIndexForPane(widget.paneIndex);
    final accountLabel = ctrl.settings.accountLabel(accountIndex);
    final webViewEnvironment = ctrl.webViewEnvironmentForPane(widget.paneIndex);
    final isLoginPage = WorkspaceController.isGoogleLoginUrl(state.currentUrl);
    final accountColors = accountAccentColors(theme.colorScheme, accountIndex);
    final badgeBg = accountColors.container;
    final badgeFg = accountColors.onContainer;

    final statusText = state.lastStatusMessage ??
        (isLoginPage
            ? 'ログイン待ち ($accountLabel)'
            : (state.currentUrl.isEmpty
                ? 'Google AI Studio'
                : state.currentUrl));

    return Container(
      decoration: widget.edgeToEdge
          ? null
          : BoxDecoration(
              border: Border.all(
                color: ctrl.targetPanes[widget.paneIndex]
                    ? accountColors.accent.withValues(alpha: 0.7)
                    : theme.dividerColor,
                width: ctrl.targetPanes[widget.paneIndex] ? 1.5 : 1,
              ),
              borderRadius: BorderRadius.circular(8),
            ),
      clipBehavior: widget.edgeToEdge ? Clip.none : Clip.antiAlias,
      child: Column(
        children: [
          if (widget.showHeader)
            Container(
            key: ValueKey('webview_pane_header_${widget.paneIndex}'),
            constraints: const BoxConstraints(minHeight: 34),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            color: theme.colorScheme.surfaceContainerHighest,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final compact = constraints.maxWidth < 300;
                final accountText = compact
                    ? 'A${accountIndex + 1}'
                    : accountLabel;
                final showCapture =
                    ctrl.isWebViewImageMode && ctrl.isAdvancedMode;
                final showOverride =
                    ctrl.isWebViewImageMode && ctrl.isAdvancedMode;
                final hasOverride =
                    ctrl.paneOverrideForPane(widget.paneIndex) != null;
                final isBusy = ctrl.isAnyBatchOrBroadcastRunning;

                void openHome() {
                  safeUnawaited(
                    runGuardedUiAction(
                      context,
                      () => ctrl.openUrlInPane(
                        widget.paneIndex,
                        ctrl.webView.targetUrlForPane(widget.paneIndex),
                      ),
                      errorPrefix: 'ページの移動に失敗しました',
                    ),
                  );
                }

                void capture() {
                  safeUnawaited(
                    runGuardedUiAction(
                      context,
                      () async {
                        await ctrl.manualCaptureFromPane(widget.paneIndex);
                      },
                      errorPrefix: '画像回収に失敗しました',
                    ),
                  );
                }

                void reload() {
                  safeUnawaited(
                    runGuardedUiAction(
                      context,
                      () => ctrl.reloadPane(widget.paneIndex),
                      errorPrefix: 'リロードに失敗しました',
                    ),
                  );
                }

                return Row(
                  children: [
                    CircleAvatar(
                      radius: 10,
                      backgroundColor: ctrl.targetPanes[widget.paneIndex]
                          ? accountColors.accent
                          : theme.colorScheme.outline,
                      child: Text(
                        '${widget.paneIndex + 1}',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: ctrl.targetPanes[widget.paneIndex]
                              ? accountOnAccentColor(
                                  theme.colorScheme,
                                  accountIndex,
                                )
                              : theme.colorScheme.surface,
                        ),
                      ),
                    ),
                    if (isMultiAccount) ...[
                      const SizedBox(width: 6),
                      Semantics(
                        button: true,
                        enabled: !isBusy,
                        label: '$accountLabel アカウントを切替',
                        child: Tooltip(
                          message: '$accountLabel（クリックでアカウントを切替）',
                          child: Opacity(
                            opacity: isBusy ? 0.5 : 1.0,
                            child: Material(
                              color: Colors.transparent,
                              borderRadius: BorderRadius.circular(6),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(6),
                                onTap: isBusy
                                    ? null
                                    : () => safeUnawaited(
                                        runGuardedUiAction(
                                          context,
                                          () => ctrl.togglePaneAccount(
                                            widget.paneIndex,
                                          ),
                                          errorPrefix: 'アカウント切替に失敗しました',
                                        ),
                                      ),
                                child: Ink(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: badgeBg,
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: ConstrainedBox(
                                    constraints: BoxConstraints(
                                      maxWidth: compact ? 34 : 88,
                                    ),
                                    child: Text(
                                      accountText,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.labelSmall
                                          ?.copyWith(
                                            color: badgeFg,
                                            fontWeight: FontWeight.w600,
                                          ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        statusText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall,
                      ),
                    ),
                    if (state.isWebLoading)
                      const Padding(
                        padding: EdgeInsets.only(right: 6),
                        child: SizedBox(
                          width: 12,
                          height: 12,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                    if (compact)
                      PopupMenuButton<String>(
                        enabled: !isBusy,
                        tooltip: 'ページ操作',
                        padding: EdgeInsets.zero,
                        onSelected: (value) {
                          if (widget.controller.isAnyBatchOrBroadcastRunning) {
                            return;
                          }
                          if (value == 'home') {
                            openHome();
                          } else if (value == 'capture') {
                            capture();
                          } else if (value == 'override') {
                            safeUnawaited(
                              showPaneOverrideDialog(
                                context,
                                controller: ctrl,
                                paneIndex: widget.paneIndex,
                              ),
                            );
                          } else if (value == 'reload') {
                            reload();
                          }
                        },
                        itemBuilder: (context) => [
                          PopupMenuItem(
                            value: 'home',
                            child: Row(
                              children: [
                                const Icon(Icons.home_outlined, size: 18),
                                const SizedBox(width: 8),
                                Text(
                                  ctrl.isWebViewImageMode
                                      ? '画像生成の初期画面へ'
                                      : 'テキスト初期画面へ',
                                ),
                              ],
                            ),
                          ),
                          if (showCapture)
                            const PopupMenuItem(
                              value: 'capture',
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.download_for_offline_outlined,
                                    size: 18,
                                  ),
                                  SizedBox(width: 8),
                                  Text('この画面の画像を回収'),
                                ],
                              ),
                            ),
                          if (showOverride)
                            PopupMenuItem(
                              value: 'override',
                              child: Row(
                                children: [
                                  const Icon(Icons.tune, size: 18),
                                  const SizedBox(width: 8),
                                  Text(hasOverride ? '個別設定 (適用中)' : '個別設定'),
                                ],
                              ),
                            ),
                          const PopupMenuItem(
                            value: 'reload',
                            child: Row(
                              children: [
                                Icon(Icons.refresh, size: 18),
                                SizedBox(width: 8),
                                Text('リロード'),
                              ],
                            ),
                          ),
                        ],
                        child: SizedBox(
                          width: 32,
                          height: 32,
                          child: Icon(
                            Icons.more_horiz,
                            size: 17,
                            color: isBusy ? theme.disabledColor : null,
                          ),
                        ),
                      )
                    else ...[
                      if (showOverride)
                        IconButton(
                          tooltip: hasOverride
                              ? '個別設定（適用中）を変更'
                              : 'この画面だけモデル・解像度・思考強度を設定',
                          padding: EdgeInsets.zero,
                          visualDensity: VisualDensity.compact,
                          constraints: const BoxConstraints(
                            minWidth: 28,
                            minHeight: 28,
                          ),
                          iconSize: 16,
                          icon: Icon(
                            Icons.tune,
                            color: hasOverride
                                ? theme.colorScheme.primary
                                : null,
                          ),
                          onPressed: isBusy
                              ? null
                              : () => safeUnawaited(
                                  showPaneOverrideDialog(
                                    context,
                                    controller: ctrl,
                                    paneIndex: widget.paneIndex,
                                  ),
                                ),
                        ),
                      IconButton(
                        tooltip: ctrl.isWebViewImageMode
                            ? '${ctrl.selectedImageModelPreset.shortLabel} (画像生成) へ'
                            : 'AI Studio テキスト新規チャットへ',
                        padding: EdgeInsets.zero,
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(
                          minWidth: 28,
                          minHeight: 28,
                        ),
                        iconSize: 16,
                        icon: const Icon(Icons.home_outlined),
                        onPressed: isBusy ? null : openHome,
                      ),
                      if (showCapture)
                        IconButton(
                          tooltip: 'この画面の画像をライブラリへ回収',
                          padding: EdgeInsets.zero,
                          visualDensity: VisualDensity.compact,
                          constraints: const BoxConstraints(
                            minWidth: 28,
                            minHeight: 28,
                          ),
                          iconSize: 16,
                          icon: const Icon(Icons.download_for_offline_outlined),
                          onPressed: isBusy ? null : capture,
                        ),
                      IconButton(
                        tooltip: 'リロード',
                        padding: EdgeInsets.zero,
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(
                          minWidth: 28,
                          minHeight: 28,
                        ),
                        iconSize: 16,
                        icon: const Icon(Icons.refresh),
                        onPressed: isBusy ? null : reload,
                      ),
                    ],
                  ],
                );
              },
            ),
          )
          else
            SizedBox.shrink(
              key: ValueKey('webview_pane_header_hidden_${widget.paneIndex}'),
            ),
          Expanded(
            key: ValueKey('webview_pane_body_${widget.paneIndex}'),
            child: InAppWebView(
              key: ValueKey(
                'inappwebview-${widget.paneIndex}-acc-$accountIndex-ua-${ctrl.settings.effectiveUserAgent ?? 'default'}-env-${identityHashCode(webViewEnvironment)}',
              ),
              webViewEnvironment: webViewEnvironment,
              initialUrlRequest: URLRequest(
                url: WebUri(ctrl.webView.targetUrlForPane(widget.paneIndex)),
              ),
              initialSettings: InAppWebViewSettings(
                javaScriptEnabled: true,
                javaScriptCanOpenWindowsAutomatically: false,
                domStorageEnabled: true,
                databaseEnabled: true,
                cacheEnabled: true,
                transparentBackground: false,
                thirdPartyCookiesEnabled: true,
                supportMultipleWindows: false,
                mediaPlaybackRequiresUserGesture: true,
                mixedContentMode: MixedContentMode.MIXED_CONTENT_NEVER_ALLOW,
                useHybridComposition: true,
                useShouldOverrideUrlLoading: true,
                allowContentAccess: false,
                allowFileAccess: false,
                allowFileAccessFromFileURLs: false,
                allowUniversalAccessFromFileURLs: false,
                userAgent: ctrl.settings.effectiveUserAgent,
              ),
              shouldOverrideUrlLoading: (webController, navigationAction) async {
                final uri = navigationAction.request.url;
                if (uri == null) return NavigationActionPolicy.CANCEL;
                final isMainFrame = navigationAction.isForMainFrame;
                if (!_isAllowedNavigationUri(
                  uri,
                  isMainFrame: isMainFrame,
                  ctrl: widget.controller,
                )) {
                  return NavigationActionPolicy.CANCEL;
                }
                return NavigationActionPolicy.ALLOW;
              },
              // On Android, returning false triggers defaultBehaviour which
              // removes the pending windowWebViewMessages entry cleanly without
              // opening a popup. On Windows (flutter_inappwebview_windows
              // 0.7.0-beta.3), returning false unconditionally calls loadUrl
              // and returning true leaks the NewWindowRequested deferral, so
              // keep onCreateWindow unset on Windows.
              onCreateWindow: (!kIsWeb && Platform.isAndroid)
                  ? (webController, createWindowAction) async => false
                  : null,
              onReceivedServerTrustAuthRequest: (webController, challenge) async {
                return ServerTrustAuthResponse(
                  action: ServerTrustAuthResponseAction.CANCEL,
                );
              },
              onPermissionRequest: (webController, request) async {
                return PermissionResponse(
                  resources: request.resources,
                  action: PermissionResponseAction.DENY,
                );
              },
              onDownloadStarting: (webController, request) async {
                if (_isActiveController(webController)) {
                  final uri = request.url;
                  debugPrint(
                    'WebviewPaneWidget[${widget.paneIndex}]: blocked unexpected '
                    'download (scheme=${uri.scheme}, host=${uri.host})',
                  );
                }
                return DownloadStartResponse(
                  handled: true,
                  action: DownloadStartResponseAction.CANCEL,
                );
              },
              onWebViewCreated: (webController) {
                if (!mounted) return;
                if (!identical(_activeWebController, webController)) {
                  _releaseActiveController();
                }
                final nonce = _generateCaptureNonce();
                _activeWebController = webController;
                _registeredOwner = widget.controller;
                _registeredPaneIndex = widget.paneIndex;
                _activeControllerKey = _currentWebViewKey(widget.controller);
                _activeCaptureNonce = nonce;
                widget.controller.registerWebController(
                  widget.paneIndex,
                  webController,
                  captureNonce: nonce,
                );
                webController.addJavaScriptHandler(
                  handlerName: 'onImageCaptured',
                  callback: (List<dynamic> args) async {
                    if (!_isActiveController(webController)) {
                      return {'ok': false, 'permanent': true};
                    }
                    String? actualUrl;
                    try {
                      actualUrl = (await webController
                              .getUrl()
                              .timeout(const Duration(seconds: 5)))
                          ?.toString();
                    } catch (e) {
                      debugPrint(
                        'WebviewPaneWidget[${widget.paneIndex}]: getUrl failed: ${e.runtimeType}',
                      );
                    }
                    if (!_isActiveController(webController)) {
                      return {'ok': false, 'permanent': true};
                    }
                    final activeCtrl = widget.controller;
                    final paneIndex = widget.paneIndex;
                    if (actualUrl == null ||
                        !activeCtrl.isAllowedAiStudioOrigin(actualUrl)) {
                      return {'ok': false, 'permanent': true};
                    }
                    if (args.isEmpty) {
                      return {'ok': false, 'permanent': true};
                    }
                    final firstArg = args.first;
                    if (firstArg is! Map) {
                      return {'ok': false, 'permanent': true};
                    }
                    final expectedNonce = _activeCaptureNonce;
                    final receivedNonce = firstArg['nonce'];
                    if (expectedNonce == null ||
                        receivedNonce is! String ||
                        receivedNonce != expectedNonce) {
                      return {'ok': false, 'permanent': true};
                    }
                    final rawBase64 = firstArg['base64'];
                    if (rawBase64 is! String || rawBase64.isEmpty) {
                      return {'ok': false, 'permanent': true};
                    }
                    final rawMime = firstArg['mimeType'];
                    final mimeType = rawMime is String && rawMime.trim().isNotEmpty
                        ? rawMime
                        : 'image/png';
                    final rawSource = firstArg['source'];
                    final source = rawSource is String ? rawSource : null;
                    final rawRemaining = firstArg['remaining'];
                    final remainingInBatch =
                        (rawRemaining is num &&
                                rawRemaining.isFinite &&
                                rawRemaining > 0)
                            ? rawRemaining.toInt().clamp(0, 1000)
                            : 0;
                    try {
                      final res =
                          await activeCtrl.handleWebviewCapturedImageDetailed(
                        paneIndex: paneIndex,
                        base64Data: rawBase64,
                        mimeType: mimeType,
                        isAutoCapture: source == 'auto',
                        remainingInBatch: remainingInBatch,
                      );
                      return {'ok': res.ok, 'permanent': res.permanent};
                    } catch (e) {
                      debugPrint(
                        'WebviewPaneWidget[$paneIndex]: handleWebviewCapturedImageDetailed failed: ${e.runtimeType}',
                      );
                      return {'ok': false, 'permanent': false};
                    }
                  },
                );
              },
              onLoadStart: (webController, url) {
                if (!_isActiveController(webController)) {
                  return;
                }
                widget.controller.updateWebPaneLoading(
                  widget.paneIndex,
                  true,
                  url: url?.toString(),
                );
              },
              onLoadStop: (webController, url) async {
                if (!_isActiveController(webController)) {
                  return;
                }
                widget.controller.updateWebPaneLoading(
                  widget.paneIndex,
                  false,
                  url: url?.toString(),
                );
                try {
                  await widget.controller.installObserverOnPane(widget.paneIndex);
                } catch (e) {
                  debugPrint(
                    'WebviewPaneWidget[${widget.paneIndex}]: installObserverOnPane failed: ${e.runtimeType}',
                  );
                }
                if (!_isActiveController(webController)) {
                  return;
                }
                safeUnawaited(
                  widget.controller.onWebPaneLoadCompleted(widget.paneIndex),
                );
              },
              onUpdateVisitedHistory: (webController, url, isReload) {
                if (!_isActiveController(webController)) {
                  return;
                }
                widget.controller.updateWebPaneVisitedUrl(
                  widget.paneIndex,
                  url?.toString(),
                );
              },
              onReceivedError: (webController, request, error) {
                if (!_isActiveController(webController)) {
                  return;
                }
                if (request.isForMainFrame ?? true) {
                  widget.controller.updateWebPaneError(
                    widget.paneIndex,
                    error.description,
                  );
                }
              },
            ),
          ),
        ],
      ),
    );
  }
}
