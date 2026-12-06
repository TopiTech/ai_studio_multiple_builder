import 'package:material_ui/material_ui.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../controllers/workspace_controller.dart';
import '../models/app_settings.dart';

class WebviewPaneWidget extends StatefulWidget {
  const WebviewPaneWidget({
    super.key,
    required this.paneIndex,
    required this.controller,
  });

  final int paneIndex;
  final WorkspaceController controller;

  @override
  State<WebviewPaneWidget> createState() => _WebviewPaneWidgetState();
}

class _WebviewPaneWidgetState extends State<WebviewPaneWidget>
    with AutomaticKeepAliveClientMixin {
  InAppWebViewController? _activeWebController;

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    final active = _activeWebController;
    if (active != null) {
      widget.controller.unregisterWebController(widget.paneIndex, active);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final ctrl = widget.controller;
    final state = ctrl.paneStates[widget.paneIndex];
    final theme = Theme.of(context);
    final isDualAccount =
        ctrl.settings.webViewAccountMode == WebViewAccountMode.dual;
    final accountIndex = ctrl.accountIndexForPane(widget.paneIndex);
    final accountLabel = ctrl.settings.accountLabel(accountIndex);
    final webViewEnvironment = ctrl.webViewEnvironmentForPane(widget.paneIndex);
    final isLoginPage = WorkspaceController.isGoogleLoginUrl(state.currentUrl);

    final badgeBg = accountIndex == 0
        ? theme.colorScheme.primaryContainer
        : theme.colorScheme.tertiaryContainer;
    final badgeFg = accountIndex == 0
        ? theme.colorScheme.onPrimaryContainer
        : theme.colorScheme.onTertiaryContainer;

    final statusText = state.lastStatusMessage ??
        (isLoginPage
            ? 'ログイン待ち ($accountLabel)'
            : (state.currentUrl.isEmpty
                ? 'Google AI Studio'
                : state.currentUrl));

    return Container(
      decoration: BoxDecoration(
        border: Border.all(
          color: ctrl.targetPanes[widget.paneIndex]
              ? (accountIndex == 0
                    ? theme.colorScheme.primary.withValues(alpha: 0.65)
                    : theme.colorScheme.tertiary.withValues(alpha: 0.75))
              : theme.dividerColor,
          width: ctrl.targetPanes[widget.paneIndex] ? 1.5 : 1,
        ),
        borderRadius: BorderRadius.circular(8),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          Container(
            height: 34,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            color: theme.colorScheme.surfaceContainerHighest,
            child: Row(
              children: [
                CircleAvatar(
                  radius: 10,
                  backgroundColor: ctrl.targetPanes[widget.paneIndex]
                      ? (accountIndex == 0
                            ? theme.colorScheme.primary
                            : theme.colorScheme.tertiary)
                      : theme.colorScheme.outline,
                  child: Text(
                    '${widget.paneIndex + 1}',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onPrimary,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Tooltip(
                  message: isDualAccount
                      ? '$accountLabel（クリックでアカウント1/2を切替）'
                      : '$accountLabel（1アカウント共有モード）',
                  child: InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: isDualAccount
                        ? () => ctrl.togglePaneAccount(widget.paneIndex)
                        : null,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: badgeBg,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 88),
                        child: Text(
                          accountLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: badgeFg,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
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
                IconButton(
                  tooltip: 'AI Studio 新規チャットへ',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  iconSize: 16,
                  icon: const Icon(Icons.home_outlined),
                  onPressed: () => ctrl.openUrlInPane(
                    widget.paneIndex,
                    ctrl.settings.aiStudioUrl,
                  ),
                ),
                IconButton(
                  tooltip: 'この画面の画像をライブラリへ回収',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  iconSize: 16,
                  icon: const Icon(Icons.download_for_offline_outlined),
                  onPressed: () =>
                      ctrl.manualCaptureFromPane(widget.paneIndex),
                ),
                IconButton(
                  tooltip: 'リロード',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  iconSize: 16,
                  icon: const Icon(Icons.refresh),
                  onPressed: () => ctrl.reloadPane(widget.paneIndex),
                ),
              ],
            ),
          ),
          Expanded(
            child: InAppWebView(
              key: ValueKey(
                'inappwebview-${widget.paneIndex}-acc-$accountIndex-ua-${ctrl.settings.effectiveUserAgent ?? 'default'}',
              ),
              webViewEnvironment: webViewEnvironment,
              initialUrlRequest: URLRequest(
                url: WebUri(ctrl.settings.aiStudioUrl),
              ),
              initialSettings: InAppWebViewSettings(
                javaScriptEnabled: true,
                domStorageEnabled: true,
                databaseEnabled: true,
                thirdPartyCookiesEnabled: true,
                supportMultipleWindows: false,
                mediaPlaybackRequiresUserGesture: false,
                useHybridComposition: true,
                userAgent: ctrl.settings.effectiveUserAgent,
              ),
              onWebViewCreated: (webController) {
                _activeWebController = webController;
                ctrl.registerWebController(widget.paneIndex, webController);
                webController.addJavaScriptHandler(
                  handlerName: 'onImageCaptured',
                  callback: (args) async {
                    if (args.isEmpty || args.first is! Map) {
                      return {'ok': false};
                    }
                    final rawMap = args.first as Map;
                    final base64Data = rawMap['base64']?.toString() ?? '';
                    final mimeType =
                        rawMap['mimeType']?.toString() ?? 'image/png';
                    final source = rawMap['source']?.toString();
                    if (base64Data.isEmpty) {
                      return {'ok': false};
                    }
                    final saved = await ctrl.handleWebviewCapturedImage(
                      paneIndex: widget.paneIndex,
                      base64Data: base64Data,
                      mimeType: mimeType,
                      isAutoCapture: source == 'auto',
                    );
                    return {'ok': saved};
                  },
                );
              },
              onLoadStart: (_, url) {
                ctrl.updateWebPaneLoading(
                  widget.paneIndex,
                  true,
                  url: url?.toString(),
                );
              },
              onLoadStop: (_, url) async {
                ctrl.updateWebPaneLoading(
                  widget.paneIndex,
                  false,
                  url: url?.toString(),
                );
                await ctrl.installObserverOnPane(widget.paneIndex);
              },
              onReceivedError: (_, request, error) {
                if (request.isForMainFrame ?? true) {
                  ctrl.updateWebPaneError(widget.paneIndex, error.description);
                }
              },
            ),
          ),
        ],
      ),
    );
  }
}
