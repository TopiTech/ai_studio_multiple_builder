import 'package:material_ui/material_ui.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../controllers/workspace_controller.dart';

class WebviewPaneWidget extends StatefulWidget {
  const WebviewPaneWidget({
    super.key,
    required this.paneIndex,
    required this.controller,
    this.webViewEnvironment,
  });

  final int paneIndex;
  final WorkspaceController controller;
  final WebViewEnvironment? webViewEnvironment;

  @override
  State<WebviewPaneWidget> createState() => _WebviewPaneWidgetState();
}

class _WebviewPaneWidgetState extends State<WebviewPaneWidget>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final ctrl = widget.controller;
    final state = ctrl.paneStates[widget.paneIndex];
    final theme = Theme.of(context);

    return Container(
      decoration: BoxDecoration(
        border: Border.all(
          color: ctrl.targetPanes[widget.paneIndex]
              ? theme.colorScheme.primary.withValues(alpha: 0.65)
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
                      ? theme.colorScheme.primary
                      : theme.colorScheme.outline,
                  child: Text(
                    '${widget.paneIndex + 1}',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onPrimary,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    state.lastStatusMessage ??
                        (state.currentUrl.isEmpty
                            ? 'Google AI Studio'
                            : state.currentUrl),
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
                  onPressed: ctrl.manualCaptureFromVisiblePanes,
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
              webViewEnvironment: widget.webViewEnvironment,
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
                ctrl.registerWebController(widget.paneIndex, webController);
                webController.addJavaScriptHandler(
                  handlerName: 'onImageCaptured',
                  callback: (args) async {
                    if (args.isEmpty || args.first is! Map)
                      return {'ok': false};
                    final payload = Map<String, dynamic>.from(
                      args.first as Map,
                    );
                    final base64Data = payload['base64']?.toString() ?? '';
                    final mimeType =
                        payload['mimeType']?.toString() ?? 'image/png';
                    if (base64Data.isNotEmpty) {
                      await ctrl.handleWebviewCapturedImage(
                        paneIndex: widget.paneIndex,
                        base64Data: base64Data,
                        mimeType: mimeType,
                      );
                    }
                    return {'ok': true};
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
              onReceivedError: (_, _, error) {
                ctrl.updateWebPaneLoading(widget.paneIndex, false);
              },
            ),
          ),
        ],
      ),
    );
  }
}
