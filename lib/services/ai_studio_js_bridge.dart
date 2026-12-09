import 'dart:convert';

import '../models/app_settings.dart';

class AiStudioJsBridge {
  static String _encodeJsonForJs(Object? value) {
    return jsonEncode(value)
        .replaceAll('\u2028', r'\u2028')
        .replaceAll('\u2029', r'\u2029');
  }

  /// `callAsyncJavaScript` の `functionBody` として渡せる、
  /// Trusted Types に抵触しない DOM 注入・送信スクリプト本体を生成する。
  static String buildBroadcastFunctionBody({
    required String prompt,
    required List<Map<String, String>> referenceFiles,
    required SelectorConfig selectors,
    required bool autoSubmit,
    int extraSubmitDelayMs = 0,
  }) {
    final payloadJson = _encodeJsonForJs({
      'prompt': prompt,
      'files': referenceFiles,
      'selectors': selectors.toJson(),
      'autoSubmit': autoSubmit,
      'extraSubmitDelayMs': extraSubmitDelayMs < 0 ? 0 : extraSubmitDelayMs,
    });

    return '''
const payload = $payloadJson;
const sel = payload.selectors;

function isVisible(el) {
  if (!el) return false;
  const style = window.getComputedStyle(el);
  if (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') {
    return false;
  }
  const rect = el.getBoundingClientRect();
  return rect.width > 0 && rect.height > 0;
}

function findFirst(list, preferVisible = false) {
  let fallback = null;
  for (const s of list) {
    try {
      const matches = document.querySelectorAll(s);
      for (const el of matches) {
        if (!fallback) fallback = el;
        if (!preferVisible || isVisible(el)) return el;
      }
    } catch (_) {}
  }
  return fallback;
}

function isInsideNonPromptRegion(el) {
  if (!el || !el.closest) return false;
  return Boolean(el.closest('ms-run-settings, ms-system-instructions, ms-navbar, header, nav'));
}

function findPromptInput() {
  let fallback = null;
  const candidates = [];
  for (const s of sel.promptInputSelectors) {
    try {
      const matches = document.querySelectorAll(s);
      for (const el of matches) {
        if (!el || el.disabled || el.readOnly) continue;
        if (!fallback) fallback = el;
        if (isVisible(el)) {
          candidates.push(el);
        }
      }
    } catch (_) {}
  }
  if (candidates.length === 0) return fallback;

  const preferred = candidates.filter((el) => !isInsideNonPromptRegion(el));
  const pool = preferred.length > 0 ? preferred : candidates;
  for (const el of pool) {
    if (el.closest && el.closest('ms-prompt-input-wrapper, ms-prompt-box, ms-chat-input')) {
      return el;
    }
  }
  // 複数候補がある場合は画面下部（メイン入力欄）を優先する
  let bottomMost = pool[0];
  let bestTop = bottomMost.getBoundingClientRect().top;
  for (let i = 1; i < pool.length; i++) {
    const top = pool[i].getBoundingClientRect().top;
    if (top > bestTop) {
      bestTop = top;
      bottomMost = pool[i];
    }
  }
  return bottomMost;
}

function readInputValue(el) {
  if (!el) return '';
  if (el.tagName === 'TEXTAREA' || el.tagName === 'INPUT') {
    return (el.value || '').trim();
  }
  const raw = typeof el.innerText === 'string' && el.innerText.length > 0
    ? el.innerText
    : (el.textContent || '');
  return raw.replace(/\\r\\n/g, '\\n').trim();
}

function normalizeTextForCompare(text) {
  return String(text || '').replace(/\\r\\n/g, '\\n').replace(/\\s+/g, '');
}

function unwrapButtonElement(el) {
  if (!el) return null;
  const tag = (el.tagName || '').toUpperCase();
  if (tag === 'BUTTON' || el.getAttribute('role') === 'button') {
    return el;
  }
  const inner = el.querySelector('button, [role="button"]');
  if (inner) return inner;
  const outer = el.closest ? el.closest('button, [role="button"]') : null;
  return outer || el;
}

function getCleanButtonText(el) {
  if (!el) return '';
  const parts = [];
  const walk = (node) => {
    if (!node) return;
    if (node.nodeType === 3) {
      const t = (node.nodeValue || '').trim();
      if (t) parts.push(t);
      return;
    }
    if (node.nodeType !== 1) return;
    const tag = (node.tagName || '').toUpperCase();
    if (tag === 'MAT-ICON' || tag === 'SVG' || tag === 'SCRIPT' || tag === 'STYLE') return;
    const cls = typeof node.className === 'string' ? node.className : '';
    if (cls.includes('material-icons') || cls.includes('material-symbols')) return;
    for (const child of node.childNodes) {
      walk(child);
    }
  };
  walk(el);
  return parts.join(' ').replace(/\\s+/g, ' ').trim();
}

function isButtonDisabled(btn) {
  if (!btn) return true;
  if (btn.disabled === true) return true;
  if (btn.getAttribute('aria-disabled') === 'true') return true;
  if (btn.classList && btn.classList.contains('mat-mdc-button-disabled')) return true;
  return false;
}

function isExcludedActionButton(btn) {
  if (!btn) return true;
  const aria = (btn.getAttribute('aria-label') || '').toLowerCase();
  const title = (btn.getAttribute('title') || '').toLowerCase();
  const cleanText = getCleanButtonText(btn).toLowerCase();
  if (
    aria.includes('run settings') ||
    aria.includes('toggle') ||
    aria.includes('rerun') ||
    aria.includes('re-run') ||
    aria.includes('stop') ||
    aria.includes('cancel') ||
    aria.includes('settings') ||
    aria.includes('get code') ||
    aria.includes('history') ||
    aria.includes('reset') ||
    aria.includes('close') ||
    aria.includes('停止') ||
    aria.includes('キャンセル') ||
    aria.includes('再実行') ||
    aria.includes('設定') ||
    title.includes('run settings') ||
    title.includes('toggle') ||
    title.includes('rerun') ||
    title.includes('settings') ||
    title.includes('設定')
  ) {
    return true;
  }
  if (
    cleanText === 'stop' ||
    cleanText === 'cancel' ||
    cleanText === 'rerun' ||
    cleanText === '停止' ||
    cleanText === 'キャンセル' ||
    cleanText === '再実行'
  ) {
    return true;
  }
  if (btn.closest && btn.closest('ms-run-settings, ms-system-instructions, ms-chat-turn, ms-navbar, header, nav')) {
    return true;
  }
  return false;
}

function looksLikeRunButton(btn) {
  if (!btn || isExcludedActionButton(btn)) return false;
  const aria = (btn.getAttribute('aria-label') || '').trim().toLowerCase();
  const cleanText = getCleanButtonText(btn).toLowerCase();
  const cls = typeof btn.className === 'string' ? btn.className.toLowerCase() : '';
  if (cls.includes('run-button')) return true;
  if (btn.closest && btn.closest('ms-run-button, run-button')) return true;
  if (aria === 'run' || aria === 'run prompt' || aria === '実行' || aria === 'submit' || aria === 'send') {
    return true;
  }
  if (aria.startsWith('run ') || aria.startsWith('run(')) return true;
  if (cleanText === 'run' || cleanText === '実行' || /^run(\\s|\$|ctrl|⌘|↵)/.test(cleanText)) {
    return true;
  }
  return false;
}

function findPromptContainer(inputEl) {
  if (!inputEl || !inputEl.closest) return null;
  const explicit = inputEl.closest(
    'ms-prompt-input-wrapper, ms-prompt-box, ms-chat-input, .prompt-box-container, .prompt-input-wrapper, form'
  );
  if (explicit) return explicit;
  let cur = inputEl.parentElement;
  for (let depth = 0; depth < 6 && cur && cur !== document.body && cur !== document.documentElement; depth++) {
    const tag = (cur.tagName || '').toUpperCase();
    if (tag === 'MAIN' || tag === 'APP-ROOT') break;
    const rawBtns = cur.querySelectorAll('button, [role="button"], ms-run-button, run-button');
    if (rawBtns.length > 0 && rawBtns.length <= 24) {
      for (const raw of rawBtns) {
        const b = unwrapButtonElement(raw);
        if (b && isVisible(b) && looksLikeRunButton(b)) {
          return cur;
        }
      }
    }
    cur = cur.parentElement;
  }
  return null;
}

function findButtonBySelectorsInScope(scope, selectors) {
  let fallback = null;
  for (const s of selectors) {
    try {
      const matches = scope.querySelectorAll(s);
      for (const raw of matches) {
        const btn = unwrapButtonElement(raw);
        if (!btn || isExcludedActionButton(btn)) continue;
        if (!fallback) fallback = btn;
        if (isVisible(btn)) return btn;
      }
    } catch (_) {}
  }
  return fallback;
}

function findRunButtonByLabelInScope(scope) {
  let fallback = null;
  try {
    const candidates = scope.querySelectorAll('ms-run-button button, run-button button, button, [role="button"]');
    for (const raw of candidates) {
      const btn = unwrapButtonElement(raw);
      if (!btn || !looksLikeRunButton(btn)) continue;
      if (!fallback) fallback = btn;
      if (isVisible(btn)) return btn;
    }
  } catch (_) {}
  return fallback;
}

function findSubmitButton(inputEl) {
  const container = findPromptContainer(inputEl);
  if (container) {
    const bySelectorInContainer = findButtonBySelectorsInScope(container, sel.submitButtonSelectors);
    if (bySelectorInContainer && isVisible(bySelectorInContainer)) return bySelectorInContainer;

    const byLabelInContainer = findRunButtonByLabelInScope(container);
    if (byLabelInContainer && isVisible(byLabelInContainer)) return byLabelInContainer;

    if (bySelectorInContainer) return bySelectorInContainer;
    if (byLabelInContainer) return byLabelInContainer;
  }

  const bySelectorGlobal = findButtonBySelectorsInScope(document, sel.submitButtonSelectors);
  if (bySelectorGlobal && isVisible(bySelectorGlobal)) return bySelectorGlobal;

  const byLabelGlobal = findRunButtonByLabelInScope(document);
  if (byLabelGlobal && isVisible(byLabelGlobal)) return byLabelGlobal;

  return bySelectorGlobal || byLabelGlobal;
}

function dispatchEnterShortcut(inputEl, withCtrl) {
  if (!inputEl) return;
  try {
    inputEl.focus({ preventScroll: true });
  } catch (_) {
    try { inputEl.focus(); } catch (__) {}
  }
  const eventInit = {
    key: 'Enter',
    code: 'Enter',
    keyCode: 13,
    which: 13,
    ctrlKey: Boolean(withCtrl),
    bubbles: true,
    cancelable: true,
    composed: true
  };
  inputEl.dispatchEvent(new KeyboardEvent('keydown', eventInit));
  inputEl.dispatchEvent(new KeyboardEvent('keypress', eventInit));
  inputEl.dispatchEvent(new KeyboardEvent('keyup', eventInit));
}

function base64ToFile(base64, filename, mimeType) {
  const binary = atob(base64);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i);
  }
  return new File([bytes], filename, { type: mimeType });
}

function findFileInput(inputEl) {
  const container = findPromptContainer(inputEl);
  if (container) {
    for (const s of sel.fileInputSelectors) {
      try {
        const el = container.querySelector(s);
        if (el) return el;
      } catch (_) {}
    }
  }
  let fallback = null;
  for (const s of sel.fileInputSelectors) {
    try {
      const matches = document.querySelectorAll(s);
      for (const el of matches) {
        if (!el || isInsideNonPromptRegion(el)) continue;
        if (!fallback) fallback = el;
        if (isVisible(el)) return el;
      }
    } catch (_) {}
  }
  return fallback;
}

const report = {
  filesInjected: 0,
  promptInjected: false,
  submitted: false,
  submitMethod: 'none',
  submitDetail: null,
  rateLimited: false,
  rateLimitText: null,
  error: null
};

function detectRateLimitBanner() {
  const keywords = [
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
  const selectors = [
    '[role="alert"]',
    'mat-snack-bar-container',
    '.mat-mdc-snack-bar-label',
    '.error-message',
    'ms-toast',
    'ms-error-banner',
    '.cdk-overlay-container [role="status"]'
  ];
  for (const s of selectors) {
    try {
      const nodes = document.querySelectorAll(s);
      for (const node of nodes) {
        if (!isVisible(node)) continue;
        const txt = (node.innerText || node.textContent || '').replace(/\\s+/g, ' ').trim();
        if (!txt || txt.length > 400) continue;
        const lower = txt.toLowerCase();
        if (/(?:^|\\D)429(?:\\D|\$)/.test(lower)) {
          return txt;
        }
        for (const kw of keywords) {
          if (lower.includes(kw)) {
            return txt;
          }
        }
      }
    } catch (_) {}
  }
  return null;
}

try {
  // 新しい入力/送信シーケンスの開始時点で前回送信フラグをクリアし、
  // 注入待機や遅延中に旧タイムスタンプが誤って post-submit 扱いにされるのを防ぐ。
  window.__aiStudioMultiLastSubmitAt = null;
  const preRateLimit = detectRateLimitBanner();
  if (preRateLimit) {
    report.rateLimited = true;
    report.rateLimitText = preRateLimit;
  }
  // 1. 参照画像の注入 (input[type="file"] またはドロップ/ペースト)
  if (Array.isArray(payload.files) && payload.files.length > 0) {
    const dt = new DataTransfer();
    for (const f of payload.files) {
      dt.items.add(base64ToFile(f.base64, f.name, f.mimeType));
    }

    const fileInput = findFileInput(findPromptInput());
    let injectedViaFileInput = false;
    if (fileInput) {
      try {
        fileInput.files = dt.files;
        fileInput.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
        fileInput.dispatchEvent(new Event('change', { bubbles: true, composed: true }));
        report.filesInjected = dt.files.length;
        injectedViaFileInput = true;
      } catch (_) {}
    }
    if (!injectedViaFileInput) {
      const dropTarget = findFirst(sel.dropTargetSelectors, true) || document.body;
      const dropEvent = new DragEvent('drop', {
        bubbles: true,
        cancelable: true,
        dataTransfer: dt
      });
      dropTarget.dispatchEvent(dropEvent);
      report.filesInjected = dt.files.length;
    }
    await new Promise((r) => setTimeout(r, 350));
  }

  // 2. プロンプトテキストの注入
  if (payload.prompt && payload.prompt.length > 0) {
    const inputEl = findPromptInput();
    if (!inputEl) {
      report.error = 'プロンプト入力欄が見つかりませんでした';
      return JSON.stringify(report);
    }

    try {
      inputEl.focus({ preventScroll: true });
    } catch (_) {
      inputEl.focus();
    }
    if (inputEl.tagName === 'TEXTAREA' || inputEl.tagName === 'INPUT') {
      const proto = inputEl.tagName === 'TEXTAREA'
        ? HTMLTextAreaElement.prototype
        : HTMLInputElement.prototype;
      const descriptor = Object.getOwnPropertyDescriptor(proto, 'value');
      if (descriptor && descriptor.set) {
        descriptor.set.call(inputEl, payload.prompt);
      } else {
        inputEl.value = payload.prompt;
      }
      inputEl.dispatchEvent(new InputEvent('input', {
        bubbles: true,
        cancelable: true,
        composed: true,
        data: payload.prompt,
        inputType: 'insertText'
      }));
      inputEl.dispatchEvent(new Event('change', { bubbles: true, composed: true }));
    } else {
      let insertedByCommand = false;
      try {
        const selection = window.getSelection();
        if (selection) {
          const range = document.createRange();
          range.selectNodeContents(inputEl);
          selection.removeAllRanges();
          selection.addRange(range);
        }
        insertedByCommand = Boolean(
          document.execCommand && document.execCommand('insertText', false, payload.prompt)
        );
      } catch (_) {}
      if (
        !insertedByCommand ||
        normalizeTextForCompare(readInputValue(inputEl)) !== normalizeTextForCompare(payload.prompt)
      ) {
        inputEl.textContent = payload.prompt;
        inputEl.dispatchEvent(new InputEvent('input', {
          bubbles: true,
          cancelable: true,
          composed: true,
          data: payload.prompt,
          inputType: 'insertText'
        }));
        inputEl.dispatchEvent(new Event('change', { bubbles: true, composed: true }));
      }
    }
    report.promptInjected = true;
  }

  // 送信直前に表示済みだった画像 (添付画像・過去の生成結果) を基準として記録し、
  // 新しい生成結果と誤認して回収しないようにする。
  const markGenerationAwaiting = () => {
    try {
      const srcs = new Set();
      document.querySelectorAll('img').forEach((img) => {
        if (img && img.src) srcs.add(img.src);
      });
      window.__aiStudioMultiBaselineSrcs = srcs;
      window.__aiStudioMultiLastSubmitAt = Date.now();
      window.__aiStudioMultiCapturedSinceSubmit = 0;
      if (window.__aiStudioMultiRetryTimer) {
        clearTimeout(window.__aiStudioMultiRetryTimer);
        window.__aiStudioMultiRetryTimer = null;
      }
    } catch (_) {}
  };

  // 3. 送信ボタンのクリック（有効化待機・誤爆防止・送信開始確認付き）
  if (payload.autoSubmit) {
    const delayMs = (sel.submitDelayMs || 650) + (payload.extraSubmitDelayMs || 0);
    await new Promise((r) => setTimeout(r, delayMs));

    const countVisibleStopButtons = () => {
      let count = 0;
      try {
        const nodes = document.querySelectorAll(
          'button[aria-label*="Stop" i], button[aria-label*="停止"], ms-stop-button, button.stop-button'
        );
        for (const node of nodes) {
          if (isVisible(node)) count++;
        }
      } catch (_) {}
      return count;
    };

    const activeInput = findPromptInput();
    const beforePromptVal = readInputValue(activeInput);
    const beforeTurnCount = document.querySelectorAll('ms-chat-turn').length;
    const beforeStopCount = countVisibleStopButtons();

    const maxEnableWaitMs = (Array.isArray(payload.files) && payload.files.length > 0) ? 6000 : 2500;
    const enableWaitStart = Date.now();
    let submitBtn = findSubmitButton(activeInput);
    while ((!submitBtn || isButtonDisabled(submitBtn)) && (Date.now() - enableWaitStart) < maxEnableWaitMs) {
      await new Promise((r) => setTimeout(r, 150));
      submitBtn = findSubmitButton(findPromptInput());
    }

    const didSubmissionStart = (clickedBtn) => {
      const curInput = findPromptInput();
      const curVal = readInputValue(curInput);
      if (beforePromptVal && curVal.length === 0) return true;
      if (beforePromptVal && curVal !== beforePromptVal && curVal.length < beforePromptVal.length) return true;
      if (document.querySelectorAll('ms-chat-turn').length > beforeTurnCount) return true;
      if (countVisibleStopButtons() > beforeStopCount) return true;
      if (clickedBtn) {
        if (!document.contains(clickedBtn) || !isVisible(clickedBtn)) return true;
        const curText = getCleanButtonText(clickedBtn).toLowerCase();
        if (curText === 'stop' || curText === 'cancel' || curText === '停止' || curText === 'キャンセル') return true;
        if (isButtonDisabled(clickedBtn)) return true;
      }
      return false;
    };

    const waitForSubmissionStart = async (clickedBtn, timeoutMs = 600) => {
      const start = Date.now();
      while (Date.now() - start < timeoutMs) {
        await new Promise((r) => setTimeout(r, 150));
        if (didSubmissionStart(clickedBtn)) return true;
      }
      return didSubmissionStart(clickedBtn);
    };

    if (submitBtn && !isButtonDisabled(submitBtn)) {
      try {
        submitBtn.scrollIntoView({ block: 'nearest', inline: 'nearest' });
      } catch (_) {}
      markGenerationAwaiting();
      submitBtn.click();

      if (await waitForSubmissionStart(submitBtn, 750)) {
        report.submitted = true;
        report.submitMethod = 'button.click';
      } else {
        // ボタンラベルが Ctrl+Enter モードか Enter モードかに合わせてキーボードフォールバックを1回試行
        const label = (
          (submitBtn.getAttribute('aria-label') || '') + ' ' + getCleanButtonText(submitBtn)
        ).toLowerCase();
        const prefersCtrl = label.includes('ctrl') || label.includes('⌘') || label.includes('command');
        const targetInput = findPromptInput();
        if (targetInput && !didSubmissionStart(submitBtn)) {
          dispatchEnterShortcut(targetInput, prefersCtrl);
          if (await waitForSubmissionStart(submitBtn, 600)) {
            report.submitted = true;
            report.submitMethod = 'keyboard.fallback';
          } else {
            report.submitted = false;
            report.submitMethod = 'click_no_effect';
            report.submitDetail = '送信ボタンをクリックしましたが送信が開始されませんでした';
          }
        } else if (didSubmissionStart(submitBtn)) {
          report.submitted = true;
          report.submitMethod = 'button.click';
        }
      }
    } else if (submitBtn && isButtonDisabled(submitBtn)) {
      report.submitted = false;
      report.submitMethod = 'button_disabled';
      report.submitDetail = '送信ボタンが無効状態(disabled)のままでした';
    } else {
      const targetInput = findPromptInput();
      if (targetInput) {
        markGenerationAwaiting();
        dispatchEnterShortcut(targetInput, true);
        if (await waitForSubmissionStart(null, 600)) {
          report.submitted = true;
          report.submitMethod = 'keyboard.ctrl_enter';
        } else {
          dispatchEnterShortcut(targetInput, false);
          if (await waitForSubmissionStart(null, 600)) {
            report.submitted = true;
            report.submitMethod = 'keyboard.enter';
          } else {
            report.submitted = false;
            report.submitMethod = 'button_not_found';
            report.submitDetail = '送信ボタンが見つかりませんでした';
          }
        }
      } else {
        report.submitted = false;
        report.submitMethod = 'button_not_found';
        report.submitDetail = '送信ボタンおよび入力欄が見つかりませんでした';
      }
    }
    if (!report.rateLimited) {
      const postRateLimit = detectRateLimitBanner();
      if (postRateLimit) {
        report.rateLimited = true;
        report.rateLimitText = postRateLimit;
      }
    }
  }
} catch (e) {
  report.error = String(e);
}

return JSON.stringify(report);
''';
  }

  /// Trusted Types (require-trusted-types-for 'script') に抵触しない
  /// DOM API のみを用いてプロンプト・参照画像を注入し送信するスクリプトを生成する。
  static String buildBroadcastScript({
    required String prompt,
    required List<Map<String, String>> referenceFiles,
    required SelectorConfig selectors,
    required bool autoSubmit,
    int extraSubmitDelayMs = 0,
  }) {
    final body = buildBroadcastFunctionBody(
      prompt: prompt,
      referenceFiles: referenceFiles,
      selectors: selectors,
      autoSubmit: autoSubmit,
      extraSubmitDelayMs: extraSubmitDelayMs,
    );
    return '(async function() {\n$body\n})();\n';
  }

  /// 生成された画像を MutationObserver で監視し、新規画像を Flutter 側へ転送するスクリプト。
  ///
  /// 自動回収では次の条件を満たす画像だけを回収する。
  /// - 送信前に表示されていた画像（プロンプトへの添付画像・過去の生成結果）ではない
  /// - ユーザーターンや思考 (thinking) 領域の画像ではない
  /// - 生成が完全に終了し、出力が安定している
  /// - 最後のアシスタントターンの最終画像である
  static String buildImageObserverScript({
    required int paneIndex,
    required SelectorConfig selectors,
    bool autoCaptureEnabled = true,
    bool requirePostSubmit = false,
    bool resetPostSubmit = false,
  }) {
    final configJson = _encodeJsonForJs({
      'paneIndex': paneIndex,
      'selectors': selectors.generatedImageSelectors,
      'minDim': selectors.minImageDimension,
      'autoCaptureEnabled': autoCaptureEnabled,
      'requirePostSubmit': requirePostSubmit,
      'settleMs': 1200,
      'maxIdleWaitMs': 9000,
    });

    return '''
(function() {
  window.__aiStudioMultiConfig = $configJson;
${resetPostSubmit ? '  window.__aiStudioMultiLastSubmitAt = null;\n  window.__aiStudioMultiCapturedSinceSubmit = 0;\n' : ''}  if (!window.__aiStudioMultiCaptured) {
    window.__aiStudioMultiCaptured = new Set();
  }
  if (!window.__aiStudioMultiInFlight) {
    window.__aiStudioMultiInFlight = new Set();
  }
  if (!window.__aiStudioMultiPendingLoads) {
    window.__aiStudioMultiPendingLoads = new WeakSet();
  }
  if (!window.__aiStudioMultiPendingLoadSet) {
    window.__aiStudioMultiPendingLoadSet = new Set();
  }
  if (!window.__aiStudioMultiBaselineSrcs) {
    window.__aiStudioMultiBaselineSrcs = new Set();
  }
  if (typeof window.__aiStudioMultiScanInProgress !== 'number') {
    window.__aiStudioMultiScanInProgress = 0;
  }
  if (typeof window.__aiStudioMultiCapturedSinceSubmit !== 'number') {
    window.__aiStudioMultiCapturedSinceSubmit = 0;
  }
  if (typeof window.__aiStudioMultiDebouncePending !== 'boolean') {
    window.__aiStudioMultiDebouncePending = false;
  }

  const NON_OUTPUT_SELECTOR = [
    'ms-prompt-input-wrapper',
    'ms-prompt-box',
    'ms-chat-input',
    'ms-navbar',
    'ms-run-settings',
    'header',
    'nav'
  ].join(',');

  // プロンプトへ添付した入力画像・ユーザーターン側の画像は生成結果ではない
  const INPUT_IMAGE_SELECTOR = [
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
    '[data-role="user"]'
  ].join(',');

  // 思考 (thinking) 中の中間画像は最終生成物ではない
  const THINKING_SELECTOR = [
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

  const STOP_BUTTON_SELECTOR = [
    'button[aria-label*="Stop" i]',
    'button[aria-label*="停止"]',
    'button[aria-label*="Cancel" i]',
    'button[aria-label*="キャンセル"]',
    'ms-stop-button',
    'button.stop-button'
  ].join(',');

  const BUSY_SELECTOR = [
    'ms-progress-spinner',
    'mat-progress-spinner',
    'mat-progress-bar',
    '[role="progressbar"]',
    '[aria-busy="true"]',
    '.loading-indicator',
    'ms-loading-indicator'
  ].join(',');

  function isVisible(el) {
    if (!el || !el.isConnected) return false;
    const style = window.getComputedStyle(el);
    if (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') {
      return false;
    }
    const rect = el.getBoundingClientRect();
    return rect.width > 0 && rect.height > 0;
  }

  function sleep(ms) {
    return new Promise((resolve) => setTimeout(resolve, ms));
  }

  function rememberCapturedKey(key) {
    const set = window.__aiStudioMultiCaptured;
    if (set.has(key)) return;
    set.add(key);
    while (set.size > 200) {
      const oldest = set.values().next().value;
      if (oldest === undefined) break;
      set.delete(oldest);
    }
  }

  function hashKey(str) {
    if (!str || str.length <= 256) return str;
    let h = 2166136261;
    for (let i = 0; i < str.length; i++) {
      h ^= str.charCodeAt(i);
      h = Math.imul(h, 16777619);
    }
    return str.length + ':' + str.slice(0, 64) + ':' + str.slice(-64) + ':' + (h >>> 0).toString(16);
  }

  async function extractImageAsBase64(img, minDim) {
    if (!img || !img.src) return null;
    if (!img.complete) {
      await new Promise((resolve) => {
        let settled = false;
        let tid = null;
        const finish = () => {
          if (settled) return;
          settled = true;
          if (tid !== null) clearTimeout(tid);
          img.removeEventListener('load', finish);
          img.removeEventListener('error', finish);
          resolve();
        };
        img.addEventListener('load', finish, { once: true });
        img.addEventListener('error', finish, { once: true });
        tid = setTimeout(finish, 350);
      });
      if (!img.complete) {
        if (!window.__aiStudioMultiPendingLoads.has(img)) {
          window.__aiStudioMultiPendingLoads.add(img);
          window.__aiStudioMultiPendingLoadSet.add(img);
          const cleanupPending = () => {
            img.removeEventListener('load', onPendingLoad);
            img.removeEventListener('error', onPendingError);
            window.__aiStudioMultiPendingLoads.delete(img);
            window.__aiStudioMultiPendingLoadSet.delete(img);
          };
          const onPendingLoad = () => {
            cleanupPending();
            const currentCfg = window.__aiStudioMultiConfig;
            if (currentCfg && currentCfg.autoCaptureEnabled && window.__aiStudioMultiAutoScan) {
              window.__aiStudioMultiAutoScan();
            }
          };
          const onPendingError = () => {
            cleanupPending();
          };
          img.addEventListener('load', onPendingLoad, { once: true });
          img.addEventListener('error', onPendingError, { once: true });
        }
        return null;
      }
    }
    const w = img.naturalWidth || 0;
    const h = img.naturalHeight || 0;
    if (w < minDim || h < minDim) return null;

    if (img.src.startsWith('data:image/')) {
      const idx = img.src.indexOf(',');
      if (idx === -1) return null;
      const header = img.src.substring(0, idx);
      const headerLower = header.toLowerCase();
      if (!headerLower.includes(';base64') || headerLower.includes('svg')) return null;
      const mimeMatch = header.match(/data:(image\\/[^;]+)/i);
      return {
        base64: img.src.substring(idx + 1),
        mimeType: mimeMatch ? mimeMatch[1] : 'image/png',
        width: w,
        height: h
      };
    }

    let fetchAbortTimer = null;
    try {
      const fetchOpts = img.src.startsWith('blob:') ? {} : { credentials: 'include' };
      if (typeof AbortController !== 'undefined') {
        const abortCtrl = new AbortController();
        fetchOpts.signal = abortCtrl.signal;
        fetchAbortTimer = setTimeout(() => {
          try { abortCtrl.abort(); } catch (_) {}
        }, 15000);
      }
      const resp = await fetch(img.src, fetchOpts);
      if (!resp.ok) throw new Error('HTTP ' + resp.status);
      const blob = await resp.blob();
      if (blob.size > 50 * 1024 * 1024) {
        return null;
      }
      const blobType = (blob.type || '').trim().toLowerCase();
      if (blobType.includes('svg') || (blobType && !blobType.startsWith('image/'))) {
        return null;
      }
      const dataUrl = await new Promise((resolve, reject) => {
        const reader = new FileReader();
        reader.onloadend = () => resolve(reader.result);
        reader.onerror = reject;
        reader.readAsDataURL(blob);
      });
      const text = String(dataUrl || '');
      const idx = text.indexOf(',');
      if (idx === -1) return null;
      return {
        base64: text.substring(idx + 1),
        mimeType: blob.type || 'image/png',
        width: w,
        height: h
      };
    } catch (_) {
      const canvas = document.createElement('canvas');
      try {
        canvas.width = w;
        canvas.height = h;
        const ctx = canvas.getContext('2d');
        if (!ctx) return null;
        ctx.drawImage(img, 0, 0);
        const dataUrl = canvas.toDataURL('image/png');
        const idx = dataUrl.indexOf(',');
        if (idx === -1) return null;
        return {
          base64: dataUrl.substring(idx + 1),
          mimeType: 'image/png',
          width: w,
          height: h
        };
      } catch (__) {
        return null;
      } finally {
        canvas.width = 0;
        canvas.height = 0;
      }
    } finally {
      if (fetchAbortTimer !== null) {
        clearTimeout(fetchAbortTimer);
      }
    }
  }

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
    return turns.length > 0 ? turns[turns.length - 1] : null;
  }

  function isInsideNonOutputRegion(el) {
    if (!el || !el.closest) return false;
    try {
      return Boolean(el.closest(NON_OUTPUT_SELECTOR)) || Boolean(el.closest(INPUT_IMAGE_SELECTOR));
    } catch (_) {
      return false;
    }
  }

  function isInsideThinkingRegion(el) {
    if (!el || !el.closest) return false;
    try {
      return Boolean(el.closest(THINKING_SELECTOR));
    } catch (_) {
      return false;
    }
  }

  function isGeneratingNow() {
    try {
      const stops = document.querySelectorAll(STOP_BUTTON_SELECTOR);
      for (const node of stops) {
        if (isVisible(node)) return true;
      }
      const runButtons = document.querySelectorAll('ms-run-button button, run-button button');
      for (const btn of runButtons) {
        if (!isVisible(btn)) continue;
        const aria = (btn.getAttribute('aria-label') || '').toLowerCase();
        const txt = (btn.innerText || btn.textContent || '').replace(/\\s+/g, ' ').trim().toLowerCase();
        if (aria.includes('stop') || aria.includes('cancel') || aria.includes('停止') || aria.includes('キャンセル')) {
          return true;
        }
        if (txt === 'stop' || txt === 'cancel' || txt === '停止' || txt === 'キャンセル' || txt === 'stop_circle') {
          return true;
        }
      }
    } catch (_) {}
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
        const busy = container.querySelectorAll(BUSY_SELECTOR);
        for (const node of busy) {
          if (isVisible(node)) return true;
        }
      } catch (_) {}
    }
    return false;
  }

  function collectImages(scope, excludeThinking) {
    const cfg = window.__aiStudioMultiConfig;
    if (!scope || !cfg || !Array.isArray(cfg.selectors)) return [];
    const matched = new Set();
    for (const s of cfg.selectors) {
      try {
        scope.querySelectorAll(s).forEach((el) => matched.add(el));
      } catch (_) {}
    }
    const result = [];
    for (const img of matched) {
      if (!img || img.tagName !== 'IMG' || !img.src) continue;
      if (isInsideNonOutputRegion(img)) continue;
      if (excludeThinking && isInsideThinkingRegion(img)) continue;
      result.push(img);
    }
    return result;
  }

  function sortByDocumentOrder(list) {
    return list.slice().sort((a, b) => {
      if (a === b) return 0;
      const pos = a.compareDocumentPosition(b);
      if (pos & Node.DOCUMENT_POSITION_FOLLOWING) return -1;
      if (pos & Node.DOCUMENT_POSITION_PRECEDING) return 1;
      return 0;
    });
  }

  function imageChunkOf(img) {
    if (!img || !img.closest) return null;
    try {
      return img.closest('ms-image-chunk, ms-image, [class*="image-chunk" i]');
    } catch (_) {
      return null;
    }
  }

  // 最終出力は「最後のアシスタントターンの最後の画像」。
  // 同じ画像チャンクに複数枚出力された場合だけ、そのチャンク内の画像をまとめて返す。
  function selectFinalImages(list) {
    const ordered = sortByDocumentOrder(list);
    if (ordered.length === 0) return [];
    const last = ordered[ordered.length - 1];
    const chunk = imageChunkOf(last);
    if (!chunk) return [last];
    const finals = [last];
    for (let i = ordered.length - 2; i >= 0; i--) {
      if (imageChunkOf(ordered[i]) === chunk) {
        finals.unshift(ordered[i]);
      } else {
        break;
      }
    }
    return finals;
  }

  function isAlreadyCaptured(img) {
    if (!img || !img.src) return false;
    const w = img.naturalWidth || 0;
    const h = img.naturalHeight || 0;
    if (w <= 0 || h <= 0) return false;
    return window.__aiStudioMultiCaptured.has(hashKey(img.src) + '|' + w + 'x' + h);
  }

  function collectAutoCandidates() {
    const cfg = window.__aiStudioMultiConfig;
    if (!cfg || !Array.isArray(cfg.selectors)) return [];
    const baseline = window.__aiStudioMultiBaselineSrcs;
    const turn = findTargetTurn();
    const scopes = turn ? [turn] : [document];
    for (const scope of scopes) {
      const images = collectImages(scope, true).filter(
        (img) => !(baseline && baseline.has(img.src))
      );
      if (images.length === 0) continue;
      return selectFinalImages(images);
    }
    return [];
  }

  // 生成中は回収せず、出力が一定時間変化しないことを確認してから回収する
  async function waitForStableFinalOutput() {
    const cfg = window.__aiStudioMultiConfig || {};
    const settleMs = Math.max(600, Number(cfg.settleMs) || 1200);
    const maxWaitMs = Math.max(settleMs, Number(cfg.maxIdleWaitMs) || 9000);
    const deadline = Date.now() + maxWaitMs;
    let lastSignature = null;
    let stableSince = 0;
    while (Date.now() < deadline) {
      if (isGeneratingNow()) {
        lastSignature = null;
        stableSince = 0;
      } else {
        const finals = collectAutoCandidates();
        const signature = finals.map((img) => img.src).join('|') + '#' + finals.length;
        if (signature !== lastSignature) {
          lastSignature = signature;
          stableSince = 0;
        } else if (stableSince === 0) {
          stableSince = Date.now();
        } else if ((Date.now() - stableSince) >= settleMs) {
          return collectAutoCandidates();
        }
      }
      await sleep(250);
    }
    if (isGeneratingNow()) return [];
    return collectAutoCandidates();
  }

  async function captureImages(images, sourceLabel) {
    let sent = 0;
    let retryNeeded = false;
    const cfg = window.__aiStudioMultiConfig || {};
    const candidates = [];
    const candidateKeys = new Set();
    for (const img of images) {
      if (!img || !img.src) continue;
      const w = img.naturalWidth || 0;
      const h = img.naturalHeight || 0;
      const candidateKey = hashKey(img.src) + '|' + w + 'x' + h;
      if (candidateKeys.has(candidateKey)) continue;
      candidateKeys.add(candidateKey);
      if (window.__aiStudioMultiInFlight.has(hashKey(img.src))) continue;
      if (isAlreadyCaptured(img)) continue;
      candidates.push(img);
    }
    for (let i = 0; i < candidates.length; i++) {
      const img = candidates[i];
      const remainingInBatch = candidates.length - 1 - i;
      const srcKey = hashKey(img.src);
      window.__aiStudioMultiInFlight.add(srcKey);
      try {
        const data = await extractImageAsBase64(img, cfg.minDim);
        if (!data) {
          if (!img.complete || (img.naturalWidth || 0) === 0) {
            retryNeeded = true;
          }
          continue;
        }
        const finalKey = srcKey + '|' + data.width + 'x' + data.height;
        if (window.__aiStudioMultiCaptured.has(finalKey)) continue;
        if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
          const res = await window.flutter_inappwebview.callHandler('onImageCaptured', {
            paneIndex: cfg.paneIndex,
            base64: data.base64,
            mimeType: data.mimeType,
            width: data.width,
            height: data.height,
            source: sourceLabel,
            remaining: remainingInBatch
          });
          if (res && res.ok === true) {
            rememberCapturedKey(finalKey);
            if (sourceLabel === 'auto') {
              window.__aiStudioMultiCapturedSinceSubmit =
                (window.__aiStudioMultiCapturedSinceSubmit || 0) + 1;
            }
            sent++;
          } else if (sourceLabel === 'auto') {
            retryNeeded = true;
          }
        }
      } finally {
        window.__aiStudioMultiInFlight.delete(srcKey);
      }
    }
    if (sourceLabel === 'auto' && retryNeeded) {
      scheduleAutoScanRetry();
    }
    return sent;
  }

  async function scanAndReportInternal(forceAll) {
    const cfg = window.__aiStudioMultiConfig;
    if (!cfg || !Array.isArray(cfg.selectors)) return 0;

    if (forceAll) {
      return captureImages(collectImages(document, true), 'manual');
    }

    if (!cfg.autoCaptureEnabled) {
      return 0;
    }
    if (cfg.requirePostSubmit && !window.__aiStudioMultiLastSubmitAt) {
      return 0;
    }
    if (isGeneratingNow()) {
      scheduleAutoScanRetry();
      return 0;
    }

    const pending = collectAutoCandidates();
    if (pending.length === 0) return 0;
    if (pending.every(isAlreadyCaptured)) return 0;

    const finals = await waitForStableFinalOutput();
    const latestCfg = window.__aiStudioMultiConfig;
    if (!latestCfg || !latestCfg.autoCaptureEnabled) {
      return 0;
    }
    if (finals.length === 0) {
      if (isGeneratingNow() || collectAutoCandidates().some((img) => !isAlreadyCaptured(img))) {
        scheduleAutoScanRetry();
      }
      return 0;
    }
    return captureImages(finals, 'auto');
  }

  function enqueueScan(forceAll) {
    window.__aiStudioMultiScanInProgress = (window.__aiStudioMultiScanInProgress || 0) + 1;
    const prev = window.__aiStudioMultiScanQueue || Promise.resolve(0);
    const next = prev
      .catch(() => 0)
      .then(() => scanAndReportInternal(forceAll))
      .catch(() => 0)
      .finally(() => {
        window.__aiStudioMultiScanInProgress = Math.max(
          0,
          (window.__aiStudioMultiScanInProgress || 1) - 1
        );
      });
    window.__aiStudioMultiScanQueue = next;
    return next;
  }

  // 生成中に自動スキャンが走った場合、生成完了後に再度スキャンする
  function scheduleAutoScanRetry() {
    const cfg = window.__aiStudioMultiConfig;
    if (!cfg || !cfg.autoCaptureEnabled) return;
    if (window.__aiStudioMultiRetryTimer) return;
    window.__aiStudioMultiRetryTimer = setTimeout(() => {
      window.__aiStudioMultiRetryTimer = null;
      const latest = window.__aiStudioMultiConfig;
      if (latest && latest.autoCaptureEnabled && window.__aiStudioMultiAutoScan) {
        window.__aiStudioMultiAutoScan();
      }
    }, 1500);
  }

  window.__aiStudioMultiManualScan = () => enqueueScan(true);
  window.__aiStudioMultiAutoScan = () => enqueueScan(false);
  window.__aiStudioMultiGetCaptureStatus = () => {
    const pendingLoads = window.__aiStudioMultiPendingLoadSet;
    if (pendingLoads) {
      for (const img of Array.from(pendingLoads)) {
        if (!img || !img.isConnected || img.complete) {
          pendingLoads.delete(img);
        }
      }
    }
    const cfg = window.__aiStudioMultiConfig || {};
    const postSubmitReady = !cfg.requirePostSubmit || Boolean(window.__aiStudioMultiLastSubmitAt);
    const candidates = postSubmitReady ? collectAutoCandidates() : [];
    const uncaptured = candidates.filter((img) => {
      if (!img || !img.src) return false;
      if (isAlreadyCaptured(img)) return false;
      if (img.complete) {
        const w = img.naturalWidth || 0;
        const h = img.naturalHeight || 0;
        if (w < (cfg.minDim || 0) || h < (cfg.minDim || 0)) return false;
      }
      return true;
    });
    const loadingCandidates = uncaptured.filter((img) => !img.complete);
    const inFlightCount = window.__aiStudioMultiInFlight ? window.__aiStudioMultiInFlight.size : 0;
    const scanActive = (window.__aiStudioMultiScanInProgress || 0) > 0;
    const debouncePending = Boolean(window.__aiStudioMultiDebouncePending);
    const retryPending = Boolean(window.__aiStudioMultiRetryTimer);
    const pendingLoadSize = pendingLoads ? pendingLoads.size : 0;
    const isCapturing =
      scanActive ||
      inFlightCount > 0 ||
      debouncePending ||
      retryPending ||
      pendingLoadSize > 0 ||
      loadingCandidates.length > 0;
    return {
      isGenerating: isGeneratingNow(),
      isCapturing,
      uncapturedCount: uncaptured.length,
      inFlightCount,
      capturedSinceSubmit: window.__aiStudioMultiCapturedSinceSubmit || 0
    };
  };

  if (!window.__aiStudioMultiObserverInstalled && document.body) {
    window.__aiStudioMultiObserverInstalled = true;
    let timer = null;
    const isImageRelevantMutation = (mutations) => {
      for (const m of mutations) {
        if (m.type === 'attributes') {
          if (m.target && m.target.tagName === 'IMG') return true;
          continue;
        }
        if (m.addedNodes && m.addedNodes.length > 0) {
          for (const node of m.addedNodes) {
            if (!node || node.nodeType !== 1) continue;
            const tag = node.tagName;
            if (tag === 'IMG' || tag === 'MS-IMAGE-CHUNK' || tag === 'MS-CHAT-TURN') {
              return true;
            }
            if (node.querySelector && node.querySelector('img')) {
              return true;
            }
          }
        }
        // 生成終了 (Stop ボタンの消滅) も検知して最終画像の回収を取りこぼさない
        if (m.removedNodes && m.removedNodes.length > 0) {
          for (const node of m.removedNodes) {
            if (!node || node.nodeType !== 1) continue;
            const tag = node.tagName;
            if (tag === 'MS-STOP-BUTTON' || tag === 'MS-IMAGE-CHUNK') return true;
            try {
              if (node.matches && node.matches('button[aria-label*="Stop" i], button[aria-label*="停止"], button.stop-button')) {
                return true;
              }
            } catch (_) {}
          }
        }
      }
      return false;
    };
    const observer = new MutationObserver((mutations) => {
      const currentCfg = window.__aiStudioMultiConfig;
      if (!currentCfg || !currentCfg.autoCaptureEnabled) {
        if (timer) {
          clearTimeout(timer);
          timer = null;
        }
        window.__aiStudioMultiDebouncePending = false;
        if (window.__aiStudioMultiRetryTimer) {
          clearTimeout(window.__aiStudioMultiRetryTimer);
          window.__aiStudioMultiRetryTimer = null;
        }
        return;
      }
      if (!isImageRelevantMutation(mutations)) return;
      if (timer) clearTimeout(timer);
      window.__aiStudioMultiDebouncePending = true;
      timer = setTimeout(() => {
        timer = null;
        window.__aiStudioMultiDebouncePending = false;
        const latestCfg = window.__aiStudioMultiConfig;
        if (latestCfg && latestCfg.autoCaptureEnabled && window.__aiStudioMultiAutoScan) {
          window.__aiStudioMultiAutoScan();
        }
      }, 800);
    });
    observer.observe(document.body, {
      childList: true,
      subtree: true,
      attributes: true,
      attributeFilter: ['src']
    });
  }
  return 'installed';
})();
''';
  }

  /// `callAsyncJavaScript` の `functionBody` として渡せる、
  /// AI Studio の Run Settings パネル（解像度・思考強度・アスペクト比）を一括設定する
  /// Trusted Types 準拠の DOM 操作スクリプトを生成する。
  static String buildApplyRunSettingsFunctionBody({
    required SelectorConfig selectors,
    String? resolution,
    String? thinkingLevel,
    String? aspectRatio,
    int readyTimeoutMs = 4000,
  }) {
    final payloadJson = _encodeJsonForJs({
      'selectors': selectors.toJson(),
      'resolution': resolution,
      'thinkingLevel': thinkingLevel,
      'aspectRatio': aspectRatio,
      'readyTimeoutMs': readyTimeoutMs.clamp(500, 15000),
    });

    return '''
const payload = $payloadJson;
const sel = payload.selectors || {};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function norm(text) {
  return String(text || '').replace(/\\s+/g, ' ').trim().toLowerCase();
}

function isVisible(el) {
  if (!el || !el.isConnected) return false;
  const style = window.getComputedStyle(el);
  if (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') {
    return false;
  }
  const rect = el.getBoundingClientRect();
  return rect.width > 0 && rect.height > 0;
}

function getCleanText(el) {
  if (!el) return '';
  const parts = [];
  const walk = (node) => {
    if (!node) return;
    if (node.nodeType === 3) {
      const t = (node.nodeValue || '').trim();
      if (t) parts.push(t);
      return;
    }
    if (node.nodeType !== 1) return;
    const tag = (node.tagName || '').toUpperCase();
    if (tag === 'MAT-ICON' || tag === 'SVG' || tag === 'SCRIPT' || tag === 'STYLE') return;
    const cls = typeof node.className === 'string' ? node.className : '';
    if (cls.includes('material-icons') || cls.includes('material-symbols')) return;
    for (const child of node.childNodes) {
      walk(child);
    }
  };
  walk(el);
  return parts.join(' ').replace(/\\s+/g, ' ').trim();
}

function findFirstVisible(list, root = document) {
  if (!Array.isArray(list)) return null;
  for (const s of list) {
    try {
      const matches = root.querySelectorAll(s);
      for (const el of matches) {
        if (isVisible(el)) return el;
      }
    } catch (_) {}
  }
  return null;
}

function findVisibleControlRoot(panel) {
  const roots = [];
  if (panel && isVisible(panel)) roots.push(panel);
  return roots[0] || null;
}

function countSettingsControls(root) {
  if (!root) return 0;
  try {
    return root.querySelectorAll(
      'mat-select, [role="combobox"], mat-button-toggle-group, [role="radiogroup"], select'
    ).length;
  } catch (_) {
    return 0;
  }
}

async function ensurePanelOpen() {
  let panel = findFirstVisible(sel.runSettingsPanelSelectors || ['ms-run-settings']);
  if (panel && isVisible(panel)) {
    if (countSettingsControls(panel) > 0) {
      return { panel, openedByScript: false };
    }
    // パネル自体は表示されているが Angular がまだ中身を描画中の場合、トグルせず描画完了を待つ
    const renderWaitDeadline = Date.now() + Math.min(payload.readyTimeoutMs || 4000, 2000);
    while (Date.now() < renderWaitDeadline) {
      await sleep(120);
      panel = findFirstVisible(sel.runSettingsPanelSelectors || ['ms-run-settings']);
      if (panel && isVisible(panel) && countSettingsControls(panel) > 0) {
        return { panel, openedByScript: false };
      }
    }
    return { panel: isVisible(panel) ? panel : null, openedByScript: false };
  }

  const toggleBtn = findFirstVisible(sel.runSettingsToggleSelectors || []);
  if (!toggleBtn) {
    return { panel: null, openedByScript: false };
  }
  const alreadyExpanded =
    toggleBtn.getAttribute('aria-expanded') === 'true' ||
    toggleBtn.getAttribute('aria-pressed') === 'true';

  if (!alreadyExpanded) {
    try {
      toggleBtn.click();
    } catch (_) {
      return { panel: null, openedByScript: false };
    }
  }

  const deadline = Date.now() + (payload.readyTimeoutMs || 4000);
  while (Date.now() < deadline) {
    await sleep(120);
    panel = findFirstVisible(sel.runSettingsPanelSelectors || ['ms-run-settings']);
    if (panel && isVisible(panel) && countSettingsControls(panel) > 0) {
      return { panel, openedByScript: !alreadyExpanded };
    }
  }
  return { panel: isVisible(panel) ? panel : null, openedByScript: !alreadyExpanded };
}

async function restorePanelClosed(openedByScript) {
  if (!openedByScript) return;
  const toggleBtn = findFirstVisible(sel.runSettingsToggleSelectors || []);
  if (!toggleBtn) return;
  try {
    toggleBtn.click();
    await sleep(120);
  } catch (_) {}
}

function buildAliases(kind, value) {
  const v = norm(value);
  if (kind === 'resolution') {
    if (v === '1k') return ['1k', '1024'];
    if (v === '2k') return ['2k', '2048'];
    if (v === '4k') return ['4k', '4096'];
    if (v === '8k') return ['8k', '8192'];
    return [v];
  }
  if (kind === 'thinking') {
    if (v === 'minimal') return ['minimal', '最小', 'min', 'lowest', 'low', '低'];
    if (v === 'medium') return ['medium', '標準', '中', 'balanced', 'moderate'];
    if (v === 'high') return ['high', '高', '最高精度', '最高'];
    return [v];
  }
  if (kind === 'aspectRatio') {
    if (v === 'auto') return ['auto', '自動', 'default', 'デフォルト'];
    if (v === '1:1') return ['1:1', 'square', '正方形'];
    return [v];
  }
  return [v];
}

function matchScore(candidateText, aliases) {
  const t = norm(candidateText);
  if (!t) return 0;
  for (let i = 0; i < aliases.length; i++) {
    const a = norm(aliases[i]);
    if (!a) continue;
    const priority = aliases.length - i;
    if (t === a) return 1000 + priority;
    const isAsciiWord = /^[a-z0-9:._-]+\$/i.test(a);
    const escaped = a.replace(/[.*+?^\${}()|[\\]\\\\]/g, '\\\\\$&');
    const boundaryRe = isAsciiWord
      ? new RegExp('(?:^|[^a-z0-9:])' + escaped + '(?:\$|[^a-z0-9:])', 'i')
      : new RegExp('(?:^|[\\\\s()\\\\[\\\\]/:：,、。・_-])' + escaped + '(?:\$|[\\\\s()\\\\[\\\\]/:：,、。・_-])', 'i');
    if (boundaryRe.test(t)) return 500 + priority;
    if (!isAsciiWord && a.length >= 2 && t.includes(a)) return 100 + priority;
  }
  return 0;
}

function isSettingControlElement(el) {
  if (!el || !el.tagName) return false;
  const tag = el.tagName.toUpperCase();
  const role = norm(el.getAttribute('role'));
  return (
    tag === 'MAT-SELECT' ||
    tag === 'SELECT' ||
    tag === 'MAT-BUTTON-TOGGLE-GROUP' ||
    role === 'combobox' ||
    role === 'radiogroup'
  );
}

function findControlBySelectors(panel, selectors) {
  if (!Array.isArray(selectors) || selectors.length === 0) return null;
  for (const s of selectors) {
    try {
      const scopes = panel ? [panel, document] : [document];
      for (const scope of scopes) {
        const matches = scope.querySelectorAll(s);
        for (const el of matches) {
          if (isVisible(el)) return el;
        }
      }
    } catch (_) {}
  }
  return null;
}

function extractControlsFromContainer(container) {
  if (!container) return [];
  const raw = container.querySelectorAll(
    'mat-select, [role="combobox"], mat-button-toggle-group, [role="radiogroup"], select'
  );
  return Array.from(raw).filter((el) => isVisible(el));
}

function getDomDepth(el) {
  let depth = 0;
  let cur = el;
  while (cur && cur.parentElement) {
    depth++;
    cur = cur.parentElement;
  }
  return depth;
}

function findControlByLabel(panel, labelKeywords) {
  if (!panel) return null;
  const labelCandidates = [];
  const nodes = panel.querySelectorAll('label, span, p, div, h3, h4, strong');
  for (const node of nodes) {
    if (!isVisible(node)) continue;
    if (node.closest && node.closest('mat-select, [role="combobox"], mat-button-toggle-group, [role="radiogroup"], select, .cdk-overlay-pane')) {
      continue;
    }
    const containedControls = extractControlsFromContainer(node);
    if (containedControls.length > 0 && !(node.tagName.toUpperCase() === 'LABEL' && containedControls.length <= 1)) {
      continue;
    }
    const text = norm(getCleanText(node)).replace(/[:：]+\$/, '').trim();
    if (!text || text.length > 60) continue;
    let bestKwScore = 0;
    for (let i = 0; i < labelKeywords.length; i++) {
      const kw = norm(labelKeywords[i]);
      if (text === kw) {
        bestKwScore = Math.max(bestKwScore, 1000 - i);
      } else if (text.includes(kw)) {
        bestKwScore = Math.max(bestKwScore, 500 - i);
      }
    }
    if (bestKwScore > 0) {
      labelCandidates.push({
        node,
        score: bestKwScore,
        textLen: text.length,
        domDepth: getDomDepth(node),
      });
    }
  }
  labelCandidates.sort((a, b) =>
    (b.score - a.score) ||
    (a.textLen - b.textLen) ||
    (b.domDepth - a.domDepth)
  );

  for (const cand of labelCandidates) {
    let cur = cand.node;
    for (let depth = 0; depth < 5 && cur && cur !== panel; depth++) {
      const controls = extractControlsFromContainer(cur);
      if (controls.length === 1) {
        return controls[0];
      }
      if (controls.length > 1) {
        for (const ctrl of controls) {
          if (cand.node.compareDocumentPosition &&
              (cand.node.compareDocumentPosition(ctrl) & Node.DOCUMENT_POSITION_FOLLOWING)) {
            return ctrl;
          }
        }
        return controls[0];
      }
      cur = cur.parentElement;
    }
  }

  // フォールバック: aria-label 属性を持つコントロールを直接探す
  const allControls = extractControlsFromContainer(panel);
  for (const ctrl of allControls) {
    const aria = norm(ctrl.getAttribute('aria-label') || ctrl.getAttribute('placeholder'));
    if (!aria) continue;
    for (const kw of labelKeywords) {
      if (aria.includes(norm(kw))) return ctrl;
    }
  }
  return null;
}

function readComboValueText(ctrl) {
  const valueEl =
    ctrl.querySelector('.mat-mdc-select-value-text, .mat-select-value-text, .mat-mdc-select-min-line') ||
    ctrl;
  return getCleanText(valueEl);
}

function collectOverlayOptions() {
  const containers = document.querySelectorAll('.cdk-overlay-pane, [role="listbox"]');
  const results = [];
  const seen = new Set();
  for (const box of containers) {
    if (!isVisible(box)) continue;
    const opts = box.querySelectorAll('mat-option, [role="option"]');
    for (const opt of opts) {
      if (!seen.has(opt) && isVisible(opt)) {
        seen.add(opt);
        results.push(opt);
      }
    }
  }
  return results;
}

async function dismissOverlay() {
  try {
    document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', keyCode: 27, bubbles: true }));
    await sleep(60);
    if (collectOverlayOptions().length > 0) {
      const backdrop = document.querySelector('.cdk-overlay-backdrop');
      if (backdrop && isVisible(backdrop)) backdrop.click();
      await sleep(60);
    }
  } catch (_) {}
}

function isControlDisabled(el) {
  if (!el) return true;
  if (el.disabled === true) return true;
  if (el.getAttribute && el.getAttribute('aria-disabled') === 'true') return true;
  if (el.classList && (
    el.classList.contains('mat-mdc-select-disabled') ||
    el.classList.contains('mat-button-toggle-disabled') ||
    el.classList.contains('mat-mdc-button-disabled')
  )) {
    return true;
  }
  return false;
}

async function applyToControl(ctrl, aliases) {
  if (!ctrl) return { status: 'not_found' };

  const tag = (ctrl.tagName || '').toUpperCase();
  const role = norm(ctrl.getAttribute('role'));

  // 1. ネイティブ <select>
  if (tag === 'SELECT') {
    if (isControlDisabled(ctrl)) return { status: 'disabled' };
    const curOpt = ctrl.options && ctrl.selectedIndex >= 0 ? ctrl.options[ctrl.selectedIndex] : null;
    if (curOpt && matchScore(curOpt.textContent + ' ' + curOpt.value, aliases) >= 500) {
      return { status: 'already_set', current: (curOpt.textContent || '').trim() };
    }
    let bestOpt = null;
    let bestScore = 0;
    for (const opt of Array.from(ctrl.options || [])) {
      const score = matchScore(opt.textContent + ' ' + opt.value, aliases);
      if (score > bestScore) {
        bestScore = score;
        bestOpt = opt;
      }
    }
    if (!bestOpt) return { status: 'option_not_found' };
    if (bestOpt.disabled) return { status: 'disabled' };
    ctrl.value = bestOpt.value;
    ctrl.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
    ctrl.dispatchEvent(new Event('change', { bubbles: true, composed: true }));
    return { status: 'applied', selected: (bestOpt.textContent || '').trim() };
  }

  // 2. トグルグループ / ラジオグループ
  if (tag === 'MAT-BUTTON-TOGGLE-GROUP' || role === 'radiogroup') {
    const rawItems = Array.from(
      ctrl.querySelectorAll('mat-button-toggle, [role="radio"], button')
    ).filter((el) => isVisible(el));
    const items = rawItems.filter(
      (el) => !(el.tagName.toUpperCase() === 'BUTTON' && el.closest('mat-button-toggle'))
    );
    let bestItem = null;
    let bestScore = 0;
    for (const item of items) {
      const label = getCleanText(item) + ' ' + (item.getAttribute('aria-label') || '');
      const score = matchScore(label, aliases);
      if (score > bestScore) {
        bestScore = score;
        bestItem = item;
      }
    }
    if (!bestItem) return { status: 'option_not_found' };
    const toggleHost = bestItem.closest ? bestItem.closest('mat-button-toggle') : null;
    const innerBtn = bestItem.querySelector('button');
    if (isControlDisabled(bestItem) || (innerBtn && isControlDisabled(innerBtn))) {
      return { status: 'disabled' };
    }
    const isChecked =
      bestItem.classList.contains('mat-button-toggle-checked') ||
      (toggleHost && toggleHost.classList.contains('mat-button-toggle-checked')) ||
      bestItem.getAttribute('aria-checked') === 'true' ||
      bestItem.getAttribute('aria-pressed') === 'true' ||
      (innerBtn && innerBtn.getAttribute('aria-pressed') === 'true');
    if (isChecked) {
      return { status: 'already_set', current: getCleanText(bestItem) };
    }
    const clickTarget = innerBtn || bestItem;
    clickTarget.click();
    await sleep(120);
    return { status: 'applied', selected: getCleanText(bestItem) };
  }

  // 3. mat-select / [role="combobox"]
  if (tag === 'MAT-SELECT' || role === 'combobox' || isSettingControlElement(ctrl)) {
    if (isControlDisabled(ctrl)) return { status: 'disabled' };
    const curText = readComboValueText(ctrl);
    if (matchScore(curText, aliases) >= 500) {
      return { status: 'already_set', current: curText };
    }

    try {
      ctrl.scrollIntoView({ block: 'nearest', inline: 'nearest' });
    } catch (_) {}
    ctrl.click();

    let options = [];
    const waitStart = Date.now();
    while (Date.now() - waitStart < 1500) {
      await sleep(80);
      options = collectOverlayOptions();
      if (options.length > 0) break;
    }
    if (options.length === 0) {
      await dismissOverlay();
      return { status: 'overlay_not_opened' };
    }

    let bestOpt = null;
    let bestScore = 0;
    for (const opt of options) {
      const text = getCleanText(opt) + ' ' + (opt.getAttribute('aria-label') || '');
      const score = matchScore(text, aliases);
      if (score > bestScore) {
        bestScore = score;
        bestOpt = opt;
      }
    }
    if (!bestOpt) {
      await dismissOverlay();
      return {
        status: 'option_not_found',
        available: options.map((o) => getCleanText(o)).slice(0, 12),
      };
    }
    if (isControlDisabled(bestOpt)) {
      await dismissOverlay();
      return { status: 'disabled' };
    }

    const selectedText = getCleanText(bestOpt);
    bestOpt.click();
    const closeStart = Date.now();
    while (Date.now() - closeStart < 700) {
      await sleep(60);
      if (collectOverlayOptions().length === 0) break;
    }
    return { status: 'applied', selected: selectedText };
  }

  return { status: 'unsupported_control', tag };
}

const runOnce = async () => {
  const report = {
    panelFound: false,
    openedByScript: false,
    results: {},
    error: null
  };

  try {
    const hasAnyTarget = Boolean(payload.resolution || payload.thinkingLevel || payload.aspectRatio);
    if (!hasAnyTarget) {
      return JSON.stringify(report);
    }

    const panelState = await ensurePanelOpen();
    const panel = findVisibleControlRoot(panelState.panel);
    report.panelFound = Boolean(panel);
    report.openedByScript = Boolean(panelState.openedByScript);

    if (!panel) {
      report.error = 'Run Settings パネルが見つかりませんでした';
      return JSON.stringify(report);
    }

    const tasks = [
      {
        key: 'resolution',
        value: payload.resolution,
        selectors: sel.resolutionControlSelectors,
        labels: ['resolution', 'output resolution', 'image size', 'media resolution', '解像度', '出力解像度', 'メディア解像度', '画像サイズ'],
        kind: 'resolution',
      },
      {
        key: 'thinkingLevel',
        value: payload.thinkingLevel,
        selectors: sel.thinkingControlSelectors,
        labels: ['thinking level', 'thinking', '思考レベル', '思考強度', '思考'],
        kind: 'thinking',
      },
      {
        key: 'aspectRatio',
        value: payload.aspectRatio,
        selectors: sel.aspectRatioControlSelectors,
        labels: ['aspect ratio', 'アスペクト比', '縦横比', '比率'],
        kind: 'aspectRatio',
      },
    ];

    try {
      for (const task of tasks) {
        if (!task.value) {
          report.results[task.key] = { status: 'skipped' };
          continue;
        }
        const ctrl =
          findControlBySelectors(panel, task.selectors) ||
          findControlByLabel(panel, task.labels);
        if (!ctrl) {
          report.results[task.key] = { status: 'not_found' };
          continue;
        }
        const aliases = buildAliases(task.kind, task.value);
        report.results[task.key] = await applyToControl(ctrl, aliases);
      }
    } finally {
      await restorePanelClosed(panelState.openedByScript);
    }
  } catch (e) {
    report.error = String(e);
  }

  return JSON.stringify(report);
};

const task = (window.__aiStudioRunSettingsQueue || Promise.resolve())
  .catch(() => {})
  .then(runOnce);
window.__aiStudioRunSettingsQueue = task;
return await task;
''';
  }

  static String buildApplyRunSettingsScript({
    required SelectorConfig selectors,
    String? resolution,
    String? thinkingLevel,
    String? aspectRatio,
    int readyTimeoutMs = 4000,
  }) {
    final body = buildApplyRunSettingsFunctionBody(
      selectors: selectors,
      resolution: resolution,
      thinkingLevel: thinkingLevel,
      aspectRatio: aspectRatio,
      readyTimeoutMs: readyTimeoutMs,
    );
    return '(async function() {\n$body\n})();\n';
  }

  /// ペインの現在の生成状態（生成中・レートリミット/エラーバナー・表示画像数）を検査する
  /// `callAsyncJavaScript` 用スクリプト本体を生成する。
  static String buildPaneStatusCheckFunctionBody({
    required SelectorConfig selectors,
  }) {
    final configJson = _encodeJsonForJs({
      'generatedImageSelectors': selectors.generatedImageSelectors,
      'minDim': selectors.minImageDimension,
    });
    return '''
const cfg = $configJson;
function isVisible(el) {
  if (!el || !el.isConnected) return false;
  const style = window.getComputedStyle(el);
  if (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') {
    return false;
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
  return turns.length > 0 ? turns[turns.length - 1] : null;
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
      const txt = (btn.innerText || btn.textContent || '').replace(/\\s+/g, ' ').trim().toLowerCase();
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
      const txt = (node.innerText || node.textContent || '').replace(/\\s+/g, ' ').trim();
      if (!txt || txt.length > 400) continue;
      const lower = txt.toLowerCase();
      if (/(?:^|\\D)429(?:\\D|\$)/.test(lower)) {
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
''';
  }
}
