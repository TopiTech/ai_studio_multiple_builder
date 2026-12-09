function aiStudioCheckPaneStatus(cfg) {
  function isVisible(el) {
    if (!el || !el.isConnected || el.hidden) return false;
    const style = window.getComputedStyle(el);
    if (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') {
      return false;
    }
    const docEl = document.documentElement;
    const viewportHidden = Boolean(
      docEl && (docEl.clientWidth === 0 || docEl.clientHeight === 0)
    );
    if (viewportHidden) {
      let cur = el.parentElement;
      while (cur && cur !== document.body && cur !== docEl) {
        if (cur.hidden) return false;
        const parentStyle = window.getComputedStyle(cur);
        if (parentStyle.display === 'none' || parentStyle.visibility === 'hidden' || parentStyle.opacity === '0') {
          return false;
        }
        cur = cur.parentElement;
      }
      return true;
    }
    const rect = el.getBoundingClientRect();
    return rect.width > 0 && rect.height > 0;
  }

  const stopSelectors = [
    'button[aria-label*="Stop" i]',
    'button[aria-label*="停止"]',
    'button[aria-label*="Cancel" i]',
    'button[aria-label*="キャンセル"]',
    'ms-stop-button',
    'button.stop-button'
  ];
  const busySelector = [
    'ms-progress-spinner',
    'mat-progress-spinner',
    'mat-progress-bar',
    '[role="progressbar"]',
    '[aria-busy="true"]',
    '.loading-indicator',
    'ms-loading-indicator'
  ].join(',');
  function isUserTurn(turn) {
    if (!turn) return false;
    try {
      if (turn.matches && turn.matches(
        '[data-turn-role="user"], [data-role="user"], [data-message-author-role="user"], ' +
        '[data-author="user"], .user-turn, [class*="user-turn" i]'
      )) {
        return true;
      }
      if (turn.querySelector && turn.querySelector(
        'ms-user-turn, ms-user-query, ms-user-message, .user-turn, .user-query, ' +
        '.user-message, [class*="user-query" i]'
      )) {
        return true;
      }
    } catch (_) {}
    return false;
  }
  function findTargetTurn() {
    let turns = [];
    try {
      turns = Array.from(document.querySelectorAll('ms-chat-turn'));
    } catch (_) {
      turns = [];
    }
    for (let i = turns.length - 1; i >= 0; i--) {
      if (!isUserTurn(turns[i])) return turns[i];
    }
    return null;
  }
  let isGenerating = false;
  for (const s of stopSelectors) {
    try {
      const nodes = document.querySelectorAll(s);
      for (const node of nodes) {
        if (isVisible(node)) {
          isGenerating = true;
          break;
        }
      }
    } catch (_) {}
    if (isGenerating) break;
  }
  if (!isGenerating) {
    try {
      const runButtons = document.querySelectorAll('ms-run-button button, run-button button');
      for (const btn of runButtons) {
        if (!isVisible(btn)) continue;
        const aria = (btn.getAttribute('aria-label') || '').toLowerCase();
        const txt = (btn.innerText || btn.textContent || '').replace(/\s+/g, ' ').trim().toLowerCase();
        if (aria.includes('stop') || aria.includes('cancel') || aria.includes('停止') || aria.includes('キャンセル')) {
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
    const scope = findTargetTurn();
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

  const rateKeywords = [
    'too many requests',
    'rate limit',
    'quota exceeded',
    'resource exhausted',
    'resource_exhausted',
    "you've reached your limit",
    'reached your limit',
    'try again later',
    'access denied',
    'permission denied',
    '制限に達しました',
    'リクエストが多すぎます',
    'しばらくしてから',
    '利用制限'
  ];
  const alertSelectors = [
    '[role="alert"]',
    'mat-snack-bar-container',
    '.mat-mdc-snack-bar-label',
    '.error-message',
    'ms-toast',
    'ms-error-banner',
    '.cdk-overlay-container [role="status"]'
  ];
  let rateLimited = false;
  let errorText = null;
  for (const s of alertSelectors) {
    try {
      const nodes = document.querySelectorAll(s);
      for (const node of nodes) {
        if (!isVisible(node)) continue;
        const txt = (node.innerText || node.textContent || '').replace(/\s+/g, ' ').trim();
        if (!txt || txt.length > 400) continue;
        const lower = txt.toLowerCase();
        if (/(?:^|\D)429(?:\D|$)/.test(lower)) {
          rateLimited = true;
          errorText = txt;
          break;
        }
        for (const kw of rateKeywords) {
          if (lower.includes(kw)) {
            rateLimited = true;
            errorText = txt;
            break;
          }
        }
        if (rateLimited) break;
        if (!errorText && (lower.includes('error') || lower.includes('failed') || lower.includes('失敗') || lower.includes('エラー'))) {
          errorText = txt;
        }
      }
    } catch (_) {}
    if (rateLimited) break;
  }

  const imgs = new Set();
  for (const s of (cfg.generatedImageSelectors || [])) {
    try {
      document.querySelectorAll(s).forEach((el) => {
        if (
          el &&
          el.tagName === 'IMG' &&
          (!el.closest || !el.closest('ms-prompt-input-wrapper, ms-prompt-box, ms-chat-input, ms-navbar, header, nav, ms-run-settings')) &&
          el.src &&
          (el.naturalWidth || 0) >= cfg.minDim &&
          (el.naturalHeight || 0) >= cfg.minDim
        ) {
          imgs.add(el.src);
        }
      });
    } catch (_) {}
  }

  let isCapturing = false;
  let uncapturedCount = 0;
  let inFlightCount = 0;
  let capturedSinceSubmit = 0;
  try {
    if (typeof window.__aiStudioMultiGetCaptureStatus === 'function') {
      const cap = window.__aiStudioMultiGetCaptureStatus();
      if (cap) {
        if (cap.isGenerating) isGenerating = true;
        isCapturing = Boolean(cap.isCapturing);
        uncapturedCount = Number(cap.uncapturedCount) || 0;
        inFlightCount = Number(cap.inFlightCount) || 0;
        capturedSinceSubmit = Number(cap.capturedSinceSubmit) || 0;
      }
    }
  } catch (_) {}

  return JSON.stringify({
    isGenerating,
    isCapturing,
    uncapturedCount,
    inFlightCount,
    capturedSinceSubmit,
    rateLimited,
    errorText,
    imageCount: imgs.size
  });
}
