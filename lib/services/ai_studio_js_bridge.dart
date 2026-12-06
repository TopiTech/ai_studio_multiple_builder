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

function base64ToFile(base64, filename, mimeType) {
  const binary = atob(base64);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i);
  }
  return new File([bytes], filename, { type: mimeType });
}

const report = {
  filesInjected: 0,
  promptInjected: false,
  submitted: false,
  error: null
};

try {
  // 1. 参照画像の注入 (input[type="file"] またはドロップ/ペースト)
  if (Array.isArray(payload.files) && payload.files.length > 0) {
    const dt = new DataTransfer();
    for (const f of payload.files) {
      dt.items.add(base64ToFile(f.base64, f.name, f.mimeType));
    }

    const fileInput = findFirst(sel.fileInputSelectors, false);
    if (fileInput) {
      fileInput.files = dt.files;
      fileInput.dispatchEvent(new Event('input', { bubbles: true }));
      fileInput.dispatchEvent(new Event('change', { bubbles: true }));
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
    const inputEl = findFirst(sel.promptInputSelectors, true);
    if (!inputEl) {
      report.error = 'プロンプト入力欄が見つかりませんでした';
      return JSON.stringify(report);
    }

    inputEl.focus();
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
        data: payload.prompt,
        inputType: 'insertText'
      }));
      inputEl.dispatchEvent(new Event('change', { bubbles: true }));
    } else {
      inputEl.textContent = payload.prompt;
      inputEl.dispatchEvent(new InputEvent('input', {
        bubbles: true,
        data: payload.prompt,
        inputType: 'insertText'
      }));
    }
    report.promptInjected = true;
  }

  // 3. 送信ボタンのクリック
  if (payload.autoSubmit) {
    const delayMs = (sel.submitDelayMs || 650) + (payload.extraSubmitDelayMs || 0);
    await new Promise((r) => setTimeout(r, delayMs));
    const submitBtn = findFirst(sel.submitButtonSelectors, true);
    if (submitBtn && !submitBtn.disabled && submitBtn.getAttribute('aria-disabled') !== 'true') {
      submitBtn.click();
      report.submitted = true;
    } else {
      const inputEl = findFirst(sel.promptInputSelectors, true);
      if (inputEl) {
        inputEl.dispatchEvent(new KeyboardEvent('keydown', {
          key: 'Enter',
          code: 'Enter',
          ctrlKey: true,
          bubbles: true
        }));
        report.submitted = true;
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
        img.addEventListener('load', resolve, { once: true });
        img.addEventListener('error', resolve, { once: true });
        setTimeout(resolve, 3000);
      });
    }
    const w = img.naturalWidth || img.width || 0;
    const h = img.naturalHeight || img.height || 0;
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

    try {
      const resp = await fetch(img.src);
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
      try {
        const canvas = document.createElement('canvas');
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
      }
    }
  }

  async function scanAndReport(forceAll) {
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
      if (!forceAll && preW > 0 && preH > 0 && window.__aiStudioMultiCaptured.has(preKey)) {
        continue;
      }
      if (window.__aiStudioMultiInFlight.has(srcKey)) continue;
      window.__aiStudioMultiInFlight.add(srcKey);
      try {
        const data = await extractImageAsBase64(img, cfg.minDim);
        if (!data) continue;
        const finalKey = srcKey + '|' + data.width + 'x' + data.height;
        if (!forceAll && window.__aiStudioMultiCaptured.has(finalKey)) continue;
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
            window.__aiStudioMultiCaptured.add(finalKey);
            sent++;
          }
        }
      } finally {
        window.__aiStudioMultiInFlight.delete(srcKey);
      }
    }
    return sent;
  }

  window.__aiStudioMultiManualScan = () => scanAndReport(true);
  window.__aiStudioMultiAutoScan = () => scanAndReport(false);

  if (!window.__aiStudioMultiObserverInstalled && document.body) {
    window.__aiStudioMultiObserverInstalled = true;
    let timer = null;
    const observer = new MutationObserver(() => {
      if (timer) clearTimeout(timer);
      timer = setTimeout(() => {
        const currentCfg = window.__aiStudioMultiConfig;
        if (currentCfg && currentCfg.autoCaptureEnabled && window.__aiStudioMultiAutoScan) {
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
