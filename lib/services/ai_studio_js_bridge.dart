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
    title.includes('run settings') ||
    title.includes('toggle') ||
    title.includes('rerun') ||
    title.includes('settings')
  ) {
    return true;
  }
  if (cleanText === 'stop' || cleanText === 'cancel' || cleanText === 'rerun') {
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
  return findFirst(sel.fileInputSelectors, false);
}

const report = {
  filesInjected: 0,
  promptInjected: false,
  submitted: false,
  submitMethod: 'none',
  submitDetail: null,
  error: null
};

try {
  // 1. 参照画像の注入 (input[type="file"] またはドロップ/ペースト)
  if (Array.isArray(payload.files) && payload.files.length > 0) {
    const dt = new DataTransfer();
    for (const f of payload.files) {
      dt.items.add(base64ToFile(f.base64, f.name, f.mimeType));
    }

    const fileInput = findFileInput(findPromptInput());
    if (fileInput) {
      fileInput.files = dt.files;
      fileInput.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
      fileInput.dispatchEvent(new Event('change', { bubbles: true, composed: true }));
      report.filesInjected = dt.files.length;
    } else {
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
      }
    }
    report.promptInjected = true;
  }

  // 3. 送信ボタンのクリック（有効化待機・誤爆防止・送信開始確認付き）
  if (payload.autoSubmit) {
    const delayMs = (sel.submitDelayMs || 650) + (payload.extraSubmitDelayMs || 0);
    await new Promise((r) => setTimeout(r, delayMs));

    const activeInput = findPromptInput();
    const beforePromptVal = readInputValue(activeInput);
    const beforeTurnCount = document.querySelectorAll('ms-chat-turn').length;
    const beforeStopCount = document.querySelectorAll('button[aria-label*="Stop" i], ms-stop-button').length;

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
      if (document.querySelectorAll('button[aria-label*="Stop" i], ms-stop-button').length > beforeStopCount) return true;
      if (clickedBtn) {
        if (!document.contains(clickedBtn) || !isVisible(clickedBtn)) return true;
        const curText = getCleanButtonText(clickedBtn).toLowerCase();
        if (curText === 'stop' || curText === 'cancel') return true;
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
  static String buildImageObserverScript({
    required int paneIndex,
    required SelectorConfig selectors,
    bool autoCaptureEnabled = true,
  }) {
    final configJson = _encodeJsonForJs({
      'paneIndex': paneIndex,
      'selectors': selectors.generatedImageSelectors,
      'minDim': selectors.minImageDimension,
      'autoCaptureEnabled': autoCaptureEnabled,
    });

    return '''
(function() {
  window.__aiStudioMultiConfig = $configJson;
  if (!window.__aiStudioMultiCaptured) {
    window.__aiStudioMultiCaptured = new Set();
  }
  if (!window.__aiStudioMultiInFlight) {
    window.__aiStudioMultiInFlight = new Set();
  }
  if (!window.__aiStudioMultiPendingLoads) {
    window.__aiStudioMultiPendingLoads = new WeakSet();
  }

  function rememberCapturedKey(key) {
    const set = window.__aiStudioMultiCaptured;
    if (set.has(key)) return;
    set.add(key);
    while (set.size > 500) {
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
        tid = setTimeout(finish, 3000);
      });
      if (!img.complete && !window.__aiStudioMultiPendingLoads.has(img)) {
        window.__aiStudioMultiPendingLoads.add(img);
        const cleanupPending = () => {
          img.removeEventListener('load', onPendingLoad);
          img.removeEventListener('error', onPendingError);
          window.__aiStudioMultiPendingLoads.delete(img);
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
      if (!header.toLowerCase().includes(';base64')) return null;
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

  async function scanAndReportInternal(forceAll) {
    const cfg = window.__aiStudioMultiConfig;
    if (!cfg || !Array.isArray(cfg.selectors)) return 0;

    const matched = new Set();
    for (const s of cfg.selectors) {
      try {
        document.querySelectorAll(s).forEach((el) => matched.add(el));
      } catch (_) {}
    }

    let sent = 0;
    for (const img of matched) {
      const src = img && img.src ? img.src : '';
      if (!src) continue;
      const srcKey = hashKey(src);
      const preW = img.naturalWidth || 0;
      const preH = img.naturalHeight || 0;
      const preKey = srcKey + '|' + preW + 'x' + preH;
      if (preW > 0 && preH > 0 && window.__aiStudioMultiCaptured.has(preKey)) {
        continue;
      }
      if (window.__aiStudioMultiInFlight.has(srcKey)) continue;
      window.__aiStudioMultiInFlight.add(srcKey);
      try {
        const data = await extractImageAsBase64(img, cfg.minDim);
        if (!data) continue;
        const finalKey = srcKey + '|' + data.width + 'x' + data.height;
        if (window.__aiStudioMultiCaptured.has(finalKey)) continue;
        if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
          const res = await window.flutter_inappwebview.callHandler('onImageCaptured', {
            paneIndex: cfg.paneIndex,
            base64: data.base64,
            mimeType: data.mimeType,
            width: data.width,
            height: data.height,
            source: forceAll ? 'manual' : 'auto'
          });
          if (res && res.ok === true) {
            rememberCapturedKey(finalKey);
            sent++;
          }
        }
      } finally {
        window.__aiStudioMultiInFlight.delete(srcKey);
      }
    }
    return sent;
  }

  function enqueueScan(forceAll) {
    const prev = window.__aiStudioMultiScanQueue || Promise.resolve(0);
    const next = prev
      .catch(() => 0)
      .then(() => scanAndReportInternal(forceAll));
    window.__aiStudioMultiScanQueue = next;
    return next;
  }

  window.__aiStudioMultiManualScan = () => enqueueScan(true);
  window.__aiStudioMultiAutoScan = () => enqueueScan(false);

  if (!window.__aiStudioMultiObserverInstalled && document.body) {
    window.__aiStudioMultiObserverInstalled = true;
    let timer = null;
    const observer = new MutationObserver(() => {
      const currentCfg = window.__aiStudioMultiConfig;
      if (!currentCfg || !currentCfg.autoCaptureEnabled) {
        if (timer) {
          clearTimeout(timer);
          timer = null;
        }
        return;
      }
      if (timer) clearTimeout(timer);
      timer = setTimeout(() => {
        timer = null;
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
}
