function aiStudioCheckPaneStatus(cfg) {
  const safeCfg = cfg && typeof cfg === 'object' ? cfg : {};
  const minDim = Math.max(1, Number(safeCfg.minDim) || 0);
  const busySelector = [
    'ms-progress-spinner',
    'mat-progress-spinner',
    'mat-progress-bar',
    '[role="progressbar"]',
    '[aria-busy="true"]',
    '.loading-indicator',
    'ms-loading-indicator'
  ].join(',');
  const nonOutputSelector = [
    'ms-prompt-input-wrapper',
    'ms-prompt-box',
    'ms-chat-input',
    'ms-navbar',
    'header',
    'nav',
    'ms-run-settings',
    'ms-user-turn',
    'ms-user-query',
    'ms-user-message',
    'ms-attachment',
    'ms-attachment-preview',
    '.user-turn',
    '.user-query',
    '.user-message',
    '[class*="user-turn" i]',
    '[class*="user-query" i]',
    '[class*="user-message" i]',
    '[class*="attachment" i]',
    '[data-turn-role="user"]',
    '[data-message-author-role="user"]',
    '[data-author="user"]',
    '[data-role="user"]',
    'ms-thinking',
    'ms-thought',
    'ms-thoughts',
    'ms-thinking-chunk',
    'ms-reasoning',
    '[class*="thought-chunk" i]',
    '[class*="thinking-chunk" i]',
    '[class*="reasoning-chunk" i]',
    '[data-test-id*="thought" i]',
    '[data-test-id*="thinking" i]'
  ].join(',');

  let isGenerating = __aiStudioFindVisibleStopButtons(document).length > 0;
  if (!isGenerating) {
    try {
      const runButtons = document.querySelectorAll('ms-run-button button, run-button button');
      for (const btn of runButtons) {
        if (!isVisible(btn)) continue;
        const aria = btn.getAttribute('aria-label') || '';
        const txt = (btn.innerText || btn.textContent || '').replace(/\s+/g, ' ').trim().toLowerCase();
        if (__aiStudioMatchesStopText(aria)) {
          isGenerating = true;
          break;
        }
        if (txt === 'stop' || txt === 'cancel' || txt === '停止' || txt === 'キャンセル' || txt === 'stop_circle') {
          isGenerating = true;
          break;
        }
      }
    } catch (_) {}
  }
  if (!isGenerating) {
    const busyContainers = [];
    const scope = __aiStudioFindTargetTurn(document);
    if (scope) busyContainers.push(scope);
    try {
      document.querySelectorAll('ms-run-button, run-button, ms-prompt-input-wrapper, ms-prompt-box').forEach((el) => {
        if (el) busyContainers.push(el);
      });
    } catch (_) {}
    for (const container of busyContainers) {
      try {
        const busy = container.querySelectorAll(busySelector);
        for (const node of busy) {
          if (isVisible(node)) {
            isGenerating = true;
            break;
          }
        }
      } catch (_) {}
      if (isGenerating) break;
    }
  }

  const banner = __aiStudioScanErrorBanners(document);
  const rateLimited = banner.rateLimited;
  const errorText = banner.errorText;

  const imgs = new Set();
  for (const s of (Array.isArray(safeCfg.generatedImageSelectors) ? safeCfg.generatedImageSelectors : [])) {
    try {
      document.querySelectorAll(s).forEach((el) => {
        if (
          el &&
          el.tagName === 'IMG' &&
          (!el.closest || !el.closest(nonOutputSelector)) &&
          !(el.closest && __aiStudioIsUserTurn(el.closest('ms-chat-turn'))) &&
          el.src &&
          (el.naturalWidth || 0) >= minDim &&
          (el.naturalHeight || 0) >= minDim
        ) {
          imgs.add(__aiStudioImageSrcKey(el));
        }
      });
    } catch (_) {}
  }

  let isCapturing = false;
  let uncapturedCount = 0;
  let inFlightCount = 0;
  let capturedSinceSubmit = 0;
  let batchSettled = false;
  try {
    if (typeof window.__aiStudioMultiGetCaptureStatus === 'function') {
      const cap = window.__aiStudioMultiGetCaptureStatus();
      if (cap) {
        if (cap.isGenerating) isGenerating = true;
        isCapturing = Boolean(cap.isCapturing);
        uncapturedCount = Number(cap.uncapturedCount) || 0;
        inFlightCount = Number(cap.inFlightCount) || 0;
        capturedSinceSubmit = Number(cap.capturedSinceSubmit) || 0;
        batchSettled = Boolean(cap.batchSettled) &&
          !isGenerating &&
          !isCapturing &&
          inFlightCount === 0 &&
          uncapturedCount === 0;
      }
    }
  } catch (_) {}

  return JSON.stringify({
    isGenerating,
    isCapturing,
    uncapturedCount,
    inFlightCount,
    capturedSinceSubmit,
    batchSettled,
    rateLimited,
    errorText,
    imageCount: imgs.size
  });
}
