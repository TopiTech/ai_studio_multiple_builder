function aiStudioInstallImageObserver(config) {
  window.__aiStudioMultiConfig = config;
  if (!window.__aiStudioMultiCaptured) {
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
  if (!(window.__aiStudioMultiPendingLoadCleanups instanceof Map)) {
    window.__aiStudioMultiPendingLoadCleanups = new Map();
  }
  if (!window.__aiStudioMultiBaselineSrcs) {
    window.__aiStudioMultiBaselineSrcs = new Set();
  }
  if (!(window.__aiStudioMultiRetryCounts instanceof Map)) {
    window.__aiStudioMultiRetryCounts = new Map();
  }
  if (typeof window.__aiStudioMultiScanInProgress !== 'number') {
    window.__aiStudioMultiScanInProgress = 0;
  }
  const MAX_AUTO_RETRIES = 4;
  const MAX_IMAGE_BYTES = 50 * 1024 * 1024;
  const MAX_IMAGE_BASE64_LENGTH = Math.floor((MAX_IMAGE_BYTES * 4) / 3);
  const MAX_CANVAS_EDGE = 8192;
  const MAX_CANVAS_PIXELS = 8192 * 8192;
  const DEBOUNCE_DELAY_MS = 800;
  const DEBOUNCE_MAX_WAIT_MS = 2500;
  if (typeof window.__aiStudioMultiCapturedSinceSubmit !== 'number') {
    window.__aiStudioMultiCapturedSinceSubmit = 0;
  }
  if (typeof window.__aiStudioMultiDebouncePending !== 'boolean') {
    window.__aiStudioMultiDebouncePending = false;
  }

  function clearPendingTimers() {
    if (window.__aiStudioMultiDebounceTimer) {
      clearTimeout(window.__aiStudioMultiDebounceTimer);
      window.__aiStudioMultiDebounceTimer = null;
    }
    window.__aiStudioMultiDebounceFirstAt = null;
    window.__aiStudioMultiDebouncePending = false;
    if (window.__aiStudioMultiRetryTimer) {
      clearTimeout(window.__aiStudioMultiRetryTimer);
      window.__aiStudioMultiRetryTimer = null;
    }
  }

  if (!config || !config.autoCaptureEnabled || config.resetPostSubmit === true) {
    clearPendingTimers();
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

  const BUSY_SELECTOR = [
    'ms-progress-spinner',
    'mat-progress-spinner',
    'mat-progress-bar',
    '[role="progressbar"]',
    '[aria-busy="true"]',
    '.loading-indicator',
    'ms-loading-indicator'
  ].join(',');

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

  function retryKeyForImage(img) {
    if (!img || !img.src) return null;
    return __aiStudioImageSrcKey(img);
  }

  function trimRetryCountsIfNeeded() {
    const map = window.__aiStudioMultiRetryCounts;
    if (!(map instanceof Map)) return;
    while (map.size > 200) {
      const oldest = map.keys().next().value;
      if (oldest === undefined) break;
      map.delete(oldest);
    }
  }

  function isRetryExhausted(img) {
    const key = retryKeyForImage(img);
    const map = window.__aiStudioMultiRetryCounts;
    if (!key || !(map instanceof Map)) return false;
    return (map.get(key) || 0) >= MAX_AUTO_RETRIES;
  }

  function recordAutoRetry(img) {
    const key = retryKeyForImage(img);
    if (!key) return false;
    if (!(window.__aiStudioMultiRetryCounts instanceof Map)) {
      window.__aiStudioMultiRetryCounts = new Map();
    }
    const next = (window.__aiStudioMultiRetryCounts.get(key) || 0) + 1;
    window.__aiStudioMultiRetryCounts.set(key, next);
    trimRetryCountsIfNeeded();
    return next < MAX_AUTO_RETRIES;
  }

  function markAutoRetryExhausted(img) {
    const key = retryKeyForImage(img);
    if (!key) return;
    if (!(window.__aiStudioMultiRetryCounts instanceof Map)) {
      window.__aiStudioMultiRetryCounts = new Map();
    }
    window.__aiStudioMultiRetryCounts.set(key, MAX_AUTO_RETRIES);
    trimRetryCountsIfNeeded();
  }

  function clearAutoRetry(img) {
    const key = retryKeyForImage(img);
    const map = window.__aiStudioMultiRetryCounts;
    if (!key || !(map instanceof Map)) return;
    map.delete(key);
  }

  function isSvgSource(src) {
    const lower = String(src || '').trim().toLowerCase();
    if (lower.startsWith('data:image/svg')) return true;
    try {
      const parsed = new URL(src, window.location.href);
      const pathLower = parsed.pathname.toLowerCase();
      if (pathLower.endsWith('.svg') || pathLower.endsWith('.svgz')) return true;
    } catch (_) {
      if (/\.svgz?(?:[?#]|$)/i.test(lower)) return true;
    }
    return false;
  }

  function shouldIncludeCredentials(src) {
    if (!src || src.startsWith('blob:') || src.startsWith('data:')) return false;
    try {
      const parsed = new URL(src, window.location.href);
      if (parsed.origin === window.location.origin) return true;
      const host = parsed.hostname.toLowerCase();
      return (
        host === 'google.com' ||
        host.endsWith('.google.com') ||
        host.endsWith('.googleusercontent.com') ||
        host.endsWith('.gstatic.com') ||
        host.endsWith('.googleapis.com')
      );
    } catch (_) {
      return false;
    }
  }

  async function extractImageAsBase64(img, minDim) {
    if (!img || !img.src) {
      return { ok: false, permanent: true, reason: 'missing_src' };
    }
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
            if (window.__aiStudioMultiPendingLoadCleanups instanceof Map) {
              window.__aiStudioMultiPendingLoadCleanups.delete(img);
            }
          };
          const onPendingLoad = () => {
            if (!img.isConnected) {
              cleanupPending();
              return;
            }
            cleanupPending();
            clearAutoRetry(img);
            const currentCfg = window.__aiStudioMultiConfig;
            if (currentCfg && currentCfg.autoCaptureEnabled && window.__aiStudioMultiAutoScan) {
              window.__aiStudioMultiAutoScan();
            }
          };
          const onPendingError = () => {
            cleanupPending();
            if (!img.isConnected) return;
          };
          if (window.__aiStudioMultiPendingLoadCleanups instanceof Map) {
            window.__aiStudioMultiPendingLoadCleanups.set(img, cleanupPending);
          }
          img.addEventListener('load', onPendingLoad, { once: true });
          img.addEventListener('error', onPendingError, { once: true });
        }
        return { ok: false, permanent: false, reason: 'loading' };
      }
    }
    const w = img.naturalWidth || 0;
    const h = img.naturalHeight || 0;
    if (w < minDim || h < minDim) {
      return { ok: false, permanent: true, reason: 'too_small' };
    }

    if (isSvgSource(img.src)) {
      return { ok: false, permanent: true, reason: 'svg_rejected' };
    }

    if (img.src.startsWith('data:image/')) {
      const idx = img.src.indexOf(',');
      if (idx === -1) return { ok: false, permanent: true, reason: 'invalid_data_url' };
      const header = img.src.substring(0, idx);
      const headerLower = header.toLowerCase();
      if (!headerLower.includes(';base64') || headerLower.includes('svg')) {
        return { ok: false, permanent: true, reason: 'invalid_data_url' };
      }
      const b64 = img.src.substring(idx + 1);
      if (!b64 || b64.length > MAX_IMAGE_BASE64_LENGTH) {
        return { ok: false, permanent: true, reason: 'size_limit' };
      }
      const mimeMatch = header.match(/data:(image\/[^;]+)/i);
      return {
        ok: true,
        base64: b64,
        mimeType: mimeMatch ? mimeMatch[1] : 'image/png',
        width: w,
        height: h
      };
    }

    let fetchAbortTimer = null;
    try {
      const fetchOpts = img.src.startsWith('blob:')
        ? {}
        : shouldIncludeCredentials(img.src)
        ? { credentials: 'include' }
        : { credentials: 'omit' };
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
      if (blob.size === 0) {
        return { ok: false, permanent: false, reason: 'empty_blob' };
      }
      if (blob.size > MAX_IMAGE_BYTES) {
        return { ok: false, permanent: true, reason: 'size_limit' };
      }
      const blobType = (blob.type || '').trim().toLowerCase();
      if (blobType.includes('svg') || (blobType && !blobType.startsWith('image/'))) {
        return { ok: false, permanent: true, reason: 'unsupported_mime' };
      }
      const dataUrl = await new Promise((resolve, reject) => {
        const reader = new FileReader();
        reader.onloadend = () => resolve(reader.result);
        reader.onerror = reject;
        reader.readAsDataURL(blob);
      });
      const text = String(dataUrl || '');
      const idx = text.indexOf(',');
      if (idx === -1) return { ok: false, permanent: true, reason: 'invalid_data_url' };
      const dataMimeMatch = text.substring(0, idx).match(/data:(image\/[^;]+)/i);
      const resolvedMime = blob.type || (dataMimeMatch ? dataMimeMatch[1] : 'image/png');
      if (resolvedMime.toLowerCase().includes('svg')) {
        return { ok: false, permanent: true, reason: 'svg_rejected' };
      }
      const b64 = text.substring(idx + 1);
      if (!b64 || b64.length > MAX_IMAGE_BASE64_LENGTH) {
        return { ok: false, permanent: true, reason: 'size_limit' };
      }
      return {
        ok: true,
        base64: b64,
        mimeType: resolvedMime,
        width: w,
        height: h
      };
    } catch (fetchErr) {
      if (fetchErr && fetchErr.name === 'AbortError') {
        return { ok: false, permanent: false, reason: 'timeout' };
      }
      if (isSvgSource(img.src)) {
        return { ok: false, permanent: true, reason: 'svg_rejected' };
      }
      if (w <= 0 || h <= 0 || w > MAX_CANVAS_EDGE || h > MAX_CANVAS_EDGE || (w * h) > MAX_CANVAS_PIXELS) {
        return { ok: false, permanent: true, reason: 'canvas_budget_exceeded' };
      }
      const canvas = document.createElement('canvas');
      try {
        canvas.width = w;
        canvas.height = h;
        const ctx = canvas.getContext('2d');
        if (!ctx) return { ok: false, permanent: false, reason: 'canvas_unavailable' };
        ctx.drawImage(img, 0, 0);
        const dataUrl = canvas.toDataURL('image/png');
        const idx = dataUrl.indexOf(',');
        if (idx === -1) return { ok: false, permanent: true, reason: 'invalid_data_url' };
        const b64 = dataUrl.substring(idx + 1);
        if (!b64 || b64.length > MAX_IMAGE_BASE64_LENGTH) {
          return { ok: false, permanent: true, reason: 'size_limit' };
        }
        return {
          ok: true,
          base64: b64,
          mimeType: 'image/png',
          width: w,
          height: h
        };
      } catch (canvasErr) {
        const permanent = Boolean(canvasErr && canvasErr.name === 'SecurityError');
        return { ok: false, permanent, reason: 'canvas_error' };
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
      if (__aiStudioFindVisibleStopButtons(document).length > 0) return true;
      const runButtons = document.querySelectorAll('ms-run-button button, run-button button');
      for (const btn of runButtons) {
        if (!isVisible(btn)) continue;
        const aria = btn.getAttribute('aria-label') || '';
        const txt = (btn.innerText || btn.textContent || '').replace(/\s+/g, ' ').trim().toLowerCase();
        if (__aiStudioMatchesStopText(aria)) {
          return true;
        }
        if (txt === 'stop' || txt === 'cancel' || txt === '停止' || txt === 'キャンセル' || txt === 'stop_circle') {
          return true;
        }
      }
    } catch (_) {}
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
    return window.__aiStudioMultiCaptured.has(__aiStudioImageSrcKey(img) + '|' + w + 'x' + h);
  }

  function collectAutoCandidates() {
    const cfg = window.__aiStudioMultiConfig;
    if (!cfg || !Array.isArray(cfg.selectors)) return [];
    const baseline = window.__aiStudioMultiBaselineSrcs;
    const turn = __aiStudioFindTargetTurn(document);
    const scopes = turn ? [turn] : [document];
    for (const scope of scopes) {
      const images = collectImages(scope, true).filter(
        (img) => !(baseline && baseline.has(__aiStudioImageSrcKey(img)))
      );
      if (images.length === 0) continue;
      return selectFinalImages(images);
    }
    return [];
  }

  // 生成中は回収せず、出力が一定時間変化しないことを確認してから回収する
  async function waitForStableFinalOutput(expectedSubmitAt) {
    const cfg = window.__aiStudioMultiConfig || {};
    const settleMs = Math.max(600, Number(cfg.settleMs) || 1200);
    const maxWaitMs = Math.max(settleMs, Number(cfg.maxIdleWaitMs) || 9000);
    const deadline = Date.now() + maxWaitMs;
    let lastSignature = null;
    let stableSince = 0;
    const isStaleRun = () => {
      const liveCfg = window.__aiStudioMultiConfig;
      if (!liveCfg || !liveCfg.autoCaptureEnabled) {
        return true;
      }
      if (
        liveCfg.requirePostSubmit &&
        (!window.__aiStudioMultiLastSubmitAt ||
          window.__aiStudioMultiLastSubmitAt !== expectedSubmitAt)
      ) {
        return true;
      }
      return false;
    };
    while (Date.now() < deadline) {
      if (isStaleRun()) {
        return [];
      }
      if (isGeneratingNow()) {
        lastSignature = null;
        stableSince = 0;
      } else {
        const finals = collectAutoCandidates();
        const signature = finals.map((img) => __aiStudioImageSrcKey(img)).join('|') + '#' + finals.length;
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
      if (isStaleRun()) {
        return [];
      }
    }
    if (isStaleRun() || isGeneratingNow()) return [];
    return collectAutoCandidates();
  }

  async function captureImages(images, sourceLabel, expectedSubmitAt) {
    let sent = 0;
    let retryNeeded = false;
    const cfg = window.__aiStudioMultiConfig || {};
    const candidates = [];
    const candidateKeys = new Set();
    for (const img of images) {
      if (!img || !img.src) continue;
      const w = img.naturalWidth || 0;
      const h = img.naturalHeight || 0;
      const srcKey = __aiStudioImageSrcKey(img);
      const candidateKey = srcKey + '|' + w + 'x' + h;
      if (candidateKeys.has(candidateKey)) continue;
      candidateKeys.add(candidateKey);
      if (window.__aiStudioMultiInFlight.has(srcKey)) continue;
      if (isAlreadyCaptured(img)) continue;
      if (sourceLabel === 'auto' && isRetryExhausted(img)) continue;
      candidates.push(img);
    }
    const readyItems = [];
    const trackedInFlight = new Set();
    try {
      for (let i = 0; i < candidates.length; i++) {
        const img = candidates[i];
        const srcKey = __aiStudioImageSrcKey(img);
        if (!window.__aiStudioMultiInFlight.has(srcKey)) {
          window.__aiStudioMultiInFlight.add(srcKey);
          trackedInFlight.add(srcKey);
        }
        const data = await extractImageAsBase64(img, cfg.minDim);
        if (!data || data.ok !== true) {
          if (sourceLabel === 'auto') {
            if (data && data.permanent === true) {
              markAutoRetryExhausted(img);
            } else if (!img.complete) {
              if (recordAutoRetry(img)) {
                retryNeeded = true;
              }
            } else if ((img.naturalWidth || 0) >= (cfg.minDim || 0) &&
                (img.naturalHeight || 0) >= (cfg.minDim || 0)) {
              if (recordAutoRetry(img)) {
                retryNeeded = true;
              }
            } else {
              markAutoRetryExhausted(img);
            }
          }
          continue;
        }
        const finalKey = srcKey + '|' + data.width + 'x' + data.height;
        if (window.__aiStudioMultiCaptured.has(finalKey)) continue;
        readyItems.push({ img, finalKey, data });
      }
      for (let j = 0; j < readyItems.length; j++) {
        const item = readyItems[j];
        const remainingInBatch = (readyItems.length - 1 - j) + (retryNeeded ? 1 : 0);
        if (sourceLabel === 'auto') {
          const liveCfg = window.__aiStudioMultiConfig;
          if (!liveCfg || !liveCfg.autoCaptureEnabled) {
            break;
          }
          if (
            liveCfg.requirePostSubmit &&
            (!window.__aiStudioMultiLastSubmitAt ||
              window.__aiStudioMultiLastSubmitAt !== expectedSubmitAt)
          ) {
            break;
          }
        }
        if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
          try {
            const res = await window.flutter_inappwebview.callHandler('onImageCaptured', {
              paneIndex: cfg.paneIndex,
              base64: item.data.base64,
              mimeType: item.data.mimeType,
              width: item.data.width,
              height: item.data.height,
              source: sourceLabel,
              remaining: remainingInBatch
            });
            if (res && res.ok === true) {
              clearAutoRetry(item.img);
              rememberCapturedKey(item.finalKey);
              if (sourceLabel === 'auto') {
                window.__aiStudioMultiCapturedSinceSubmit =
                  (window.__aiStudioMultiCapturedSinceSubmit || 0) + 1;
              }
              sent++;
            } else if (sourceLabel === 'auto') {
              if (res && res.ok === false && res.permanent === true) {
                markAutoRetryExhausted(item.img);
              } else if (recordAutoRetry(item.img)) {
                retryNeeded = true;
              }
            }
          } catch (_) {
            if (sourceLabel === 'auto' && recordAutoRetry(item.img)) {
              retryNeeded = true;
            }
          }
        } else if (sourceLabel === 'auto') {
          if (recordAutoRetry(item.img)) {
            retryNeeded = true;
          }
        }
      }
    } finally {
      for (const key of trackedInFlight) {
        window.__aiStudioMultiInFlight.delete(key);
      }
    }
    if (sourceLabel === 'auto' && retryNeeded) {
      scheduleAutoScanRetry();
    }
    return sent;
  }

  function prunePendingLoads() {
    const pendingLoads = window.__aiStudioMultiPendingLoadSet;
    const cleanups = window.__aiStudioMultiPendingLoadCleanups;
    if (!pendingLoads) return null;
    for (const img of Array.from(pendingLoads)) {
      if (!img || !img.isConnected || img.complete) {
        const cleanup = cleanups instanceof Map ? cleanups.get(img) : null;
        if (typeof cleanup === 'function') {
          try { cleanup(); } catch (_) {}
        } else {
          pendingLoads.delete(img);
          if (window.__aiStudioMultiPendingLoads) {
            window.__aiStudioMultiPendingLoads.delete(img);
          }
        }
      }
    }
    return pendingLoads;
  }

  async function scanAndReportInternal(forceAll) {
    prunePendingLoads();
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
    const submitAtAtStart = window.__aiStudioMultiLastSubmitAt;
    if (isGeneratingNow()) {
      scheduleAutoScanRetry();
      return 0;
    }

    const pending = collectAutoCandidates();
    if (pending.length === 0) return 0;
    if (pending.every((img) => isAlreadyCaptured(img) || isRetryExhausted(img))) return 0;

    const finals = await waitForStableFinalOutput(submitAtAtStart);
    const latestCfg = window.__aiStudioMultiConfig;
    if (!latestCfg || !latestCfg.autoCaptureEnabled) {
      return 0;
    }
    if (
      latestCfg.requirePostSubmit &&
      (!window.__aiStudioMultiLastSubmitAt ||
        window.__aiStudioMultiLastSubmitAt !== submitAtAtStart)
    ) {
      return 0;
    }
    if (finals.length === 0) {
      if (
        isGeneratingNow() ||
        collectAutoCandidates().some(
          (img) =>
            !isAlreadyCaptured(img) &&
            !isRetryExhausted(img) &&
            !(img.complete && (img.naturalWidth || 0) === 0)
        )
      ) {
        scheduleAutoScanRetry();
      }
      return 0;
    }
    return captureImages(finals, 'auto', submitAtAtStart);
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
    const pendingLoads = prunePendingLoads();
    const cfg = window.__aiStudioMultiConfig || {};
    const postSubmitReady = !cfg.requirePostSubmit || Boolean(window.__aiStudioMultiLastSubmitAt);
    const candidates = postSubmitReady ? collectAutoCandidates() : [];
    const uncaptured = candidates.filter((img) => {
      if (!img || !img.src) return false;
      if (isAlreadyCaptured(img)) return false;
      if (isRetryExhausted(img)) return false;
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
    const isGeneratingNowState = isGeneratingNow();
    const capturedSinceSubmit = window.__aiStudioMultiCapturedSinceSubmit || 0;
    return {
      isGenerating: isGeneratingNowState,
      isCapturing,
      uncapturedCount: uncaptured.length,
      inFlightCount,
      capturedSinceSubmit,
      batchSettled: capturedSinceSubmit > 0 && !isGeneratingNowState && !isCapturing && uncaptured.length === 0
    };
  };

  window.__aiStudioMultiStopObserver = () => {
    clearPendingTimers();
    if (window.__aiStudioMultiObserver) {
      try { window.__aiStudioMultiObserver.disconnect(); } catch (_) {}
      window.__aiStudioMultiObserver = null;
    }
    window.__aiStudioMultiObserverInstalled = false;
    if (window.__aiStudioMultiPendingLoadCleanups instanceof Map) {
      for (const cleanup of Array.from(window.__aiStudioMultiPendingLoadCleanups.values())) {
        try { cleanup(); } catch (_) {}
      }
      window.__aiStudioMultiPendingLoadCleanups.clear();
    }
    if (window.__aiStudioMultiPendingLoadSet instanceof Set) {
      window.__aiStudioMultiPendingLoadSet.clear();
    }
  };

  if (!window.__aiStudioMultiObserverInstalled && document.body) {
    window.__aiStudioMultiObserverInstalled = true;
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
            if (__aiStudioNodeContainsStopButton(node)) {
              return true;
            }
          }
        }
      }
      return false;
    };
    const flushDebounce = () => {
      if (window.__aiStudioMultiDebounceTimer) {
        clearTimeout(window.__aiStudioMultiDebounceTimer);
        window.__aiStudioMultiDebounceTimer = null;
      }
      window.__aiStudioMultiDebounceFirstAt = null;
      window.__aiStudioMultiDebouncePending = false;
      const latestCfg = window.__aiStudioMultiConfig;
      if (latestCfg && latestCfg.autoCaptureEnabled && window.__aiStudioMultiAutoScan) {
        window.__aiStudioMultiAutoScan();
      }
    };
    const observer = new MutationObserver((mutations) => {
      const currentCfg = window.__aiStudioMultiConfig;
      if (!currentCfg || !currentCfg.autoCaptureEnabled) {
        clearPendingTimers();
        return;
      }
      if (!isImageRelevantMutation(mutations)) return;
      const now = Date.now();
      if (!window.__aiStudioMultiDebounceFirstAt) {
        window.__aiStudioMultiDebounceFirstAt = now;
      }
      const elapsed = now - window.__aiStudioMultiDebounceFirstAt;
      if (elapsed >= DEBOUNCE_MAX_WAIT_MS) {
        flushDebounce();
        return;
      }
      if (window.__aiStudioMultiDebounceTimer) {
        clearTimeout(window.__aiStudioMultiDebounceTimer);
      }
      window.__aiStudioMultiDebouncePending = true;
      const delay = Math.min(DEBOUNCE_DELAY_MS, Math.max(0, DEBOUNCE_MAX_WAIT_MS - elapsed));
      window.__aiStudioMultiDebounceTimer = setTimeout(flushDebounce, delay);
    });
    window.__aiStudioMultiObserver = observer;
    observer.observe(document.body, {
      childList: true,
      subtree: true,
      attributes: true,
      attributeFilter: ['src']
    });
  }
  return 'installed';
}
