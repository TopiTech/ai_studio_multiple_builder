async function aiStudioBroadcast(payload) {
  const safePayload = payload && typeof payload === 'object' ? payload : {};
  const sel = (safePayload.selectors && typeof safePayload.selectors === 'object')
    ? safePayload.selectors
    : {};

  function findFirst(list, preferVisible = false) {
    let fallback = null;
    for (const s of (Array.isArray(list) ? list : [])) {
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
    for (const s of (Array.isArray(sel.promptInputSelectors) ? sel.promptInputSelectors : [])) {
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
    return raw.replace(/\r\n/g, '\n').trim();
  }

  function normalizeTextForCompare(text) {
    return String(text || '').replace(/\r\n/g, '\n').replace(/\s+/g, '');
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
    return parts.join(' ').replace(/\s+/g, ' ').trim();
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
    if (cleanText === 'run' || cleanText === '実行' || /^run(\s|$|ctrl|⌘|↵)/.test(cleanText)) {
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
    for (const s of (Array.isArray(selectors) ? selectors : [])) {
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
      for (const s of (Array.isArray(sel.fileInputSelectors) ? sel.fileInputSelectors : [])) {
        try {
          const el = container.querySelector(s);
          if (el) return el;
        } catch (_) {}
      }
    }
    let fallback = null;
    for (const s of (Array.isArray(sel.fileInputSelectors) ? sel.fileInputSelectors : [])) {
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
          const txt = (node.innerText || node.textContent || '').replace(/\s+/g, ' ').trim();
          if (!txt || txt.length > 400) continue;
          const lower = txt.toLowerCase();
          if (/(?:^|\D)429(?:\D|$)/.test(lower)) {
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
    if (Array.isArray(safePayload.files) && safePayload.files.length > 0) {
      const dt = new DataTransfer();
      for (const f of safePayload.files) {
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
    if (safePayload.prompt && safePayload.prompt.length > 0) {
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
          descriptor.set.call(inputEl, safePayload.prompt);
        } else {
          inputEl.value = safePayload.prompt;
        }
        inputEl.dispatchEvent(new InputEvent('input', {
          bubbles: true,
          cancelable: true,
          composed: true,
          data: safePayload.prompt,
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
            document.execCommand && document.execCommand('insertText', false, safePayload.prompt)
          );
        } catch (_) {}
        if (
          !insertedByCommand ||
          normalizeTextForCompare(readInputValue(inputEl)) !== normalizeTextForCompare(safePayload.prompt)
        ) {
          inputEl.textContent = safePayload.prompt;
          inputEl.dispatchEvent(new InputEvent('input', {
            bubbles: true,
            cancelable: true,
            composed: true,
            data: safePayload.prompt,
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
        if (window.__aiStudioMultiRetryCounts instanceof Map) {
          window.__aiStudioMultiRetryCounts.clear();
        }
        if (window.__aiStudioMultiRetryTimer) {
          clearTimeout(window.__aiStudioMultiRetryTimer);
          window.__aiStudioMultiRetryTimer = null;
        }
        if (window.__aiStudioMultiDebounceTimer) {
          clearTimeout(window.__aiStudioMultiDebounceTimer);
          window.__aiStudioMultiDebounceTimer = null;
        }
        window.__aiStudioMultiDebouncePending = false;
      } catch (_) {}
    };

    // 3. 送信ボタンのクリック（有効化待機・誤爆防止・送信開始確認付き）
    if (safePayload.autoSubmit) {
      const delayMs = (sel.submitDelayMs || 650) + (safePayload.extraSubmitDelayMs || 0);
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

      const maxEnableWaitMs = (Array.isArray(safePayload.files) && safePayload.files.length > 0) ? 6000 : 2500;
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
          if (!document.contains(clickedBtn) || (!__aiStudioIsViewportHidden() && !isVisible(clickedBtn))) return true;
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
      if (!report.submitted) {
        window.__aiStudioMultiLastSubmitAt = null;
      }
    }
  } catch (e) {
    report.error = String(e);
    if (!report.submitted) {
      window.__aiStudioMultiLastSubmitAt = null;
    }
  }

  return JSON.stringify(report);
}
