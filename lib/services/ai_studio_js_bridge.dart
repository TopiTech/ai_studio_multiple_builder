import 'dart:convert';

import '../models/app_settings.dart';

class AiStudioJsBridge {
  /// Trusted Types (require-trusted-types-for 'script') に抵触しない
  /// DOM API のみを用いてプロンプト・参照画像を注入し送信するスクリプトを生成する。
  static String buildBroadcastScript({
    required String prompt,
    required List<Map<String, String>> referenceFiles,
    required SelectorConfig selectors,
    required bool autoSubmit,
  }) {
    final payloadJson = jsonEncode({
      'prompt': prompt,
      'files': referenceFiles,
      'selectors': selectors.toJson(),
      'autoSubmit': autoSubmit,
    });

    return '''
(async function() {
  const payload = $payloadJson;
  const sel = payload.selectors;

  function findFirst(list) {
    for (const s of list) {
      try {
        const el = document.querySelector(s);
        if (el) return el;
      } catch (_) {}
    }
    return null;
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

      const fileInput = findFirst(sel.fileInputSelectors);
      if (fileInput) {
        fileInput.files = dt.files;
        fileInput.dispatchEvent(new Event('input', { bubbles: true }));
        fileInput.dispatchEvent(new Event('change', { bubbles: true }));
        report.filesInjected = dt.files.length;
      } else {
        const dropTarget = findFirst(sel.dropTargetSelectors) || document.body;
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
      const inputEl = findFirst(sel.promptInputSelectors);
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
      await new Promise((r) => setTimeout(r, sel.submitDelayMs || 650));
      const submitBtn = findFirst(sel.submitButtonSelectors);
      if (submitBtn && !submitBtn.disabled) {
        submitBtn.click();
        report.submitted = true;
      } else {
        const inputEl = findFirst(sel.promptInputSelectors);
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
})();
''';
  }

  /// 生成された画像を MutationObserver で監視し、新規画像を Flutter 側へ転送するスクリプト。
  static String buildImageObserverScript({
    required int paneIndex,
    required SelectorConfig selectors,
  }) {
    final configJson = jsonEncode({
      'paneIndex': paneIndex,
      'selectors': selectors.generatedImageSelectors,
      'minDim': selectors.minImageDimension,
    });

    return '''
(function() {
  const cfg = $configJson;
  if (!window.__aiStudioMultiCaptured) {
    window.__aiStudioMultiCaptured = new Set();
  }

  async function extractImageAsBase64(img) {
    if (!img || !img.src) return null;
    if (!img.complete) {
      await new Promise((resolve) => {
        img.addEventListener('load', resolve, { once: true });
        setTimeout(resolve, 3000);
      });
    }
    const w = img.naturalWidth || img.width || 0;
    const h = img.naturalHeight || img.height || 0;
    if (w < cfg.minDim || h < cfg.minDim) return null;

    if (img.src.startsWith('data:image/')) {
      const idx = img.src.indexOf(',');
      if (idx === -1) return null;
      const header = img.src.substring(0, idx);
      const mimeMatch = header.match(/data:(image\\/[^;]+)/);
      return {
        base64: img.src.substring(idx + 1),
        mimeType: mimeMatch ? mimeMatch[1] : 'image/png',
        width: w,
        height: h
      };
    }

    try {
      const resp = await fetch(img.src);
      const blob = await resp.blob();
      const dataUrl = await new Promise((resolve, reject) => {
        const reader = new FileReader();
        reader.onloadend = () => resolve(reader.result);
        reader.onerror = reject;
        reader.readAsDataURL(blob);
      });
      const idx = String(dataUrl).indexOf(',');
      return {
        base64: String(dataUrl).substring(idx + 1),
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
        ctx.drawImage(img, 0, 0);
        const dataUrl = canvas.toDataURL('image/png');
        return {
          base64: dataUrl.split(',')[1],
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
    const matched = new Set();
    for (const s of cfg.selectors) {
      try {
        document.querySelectorAll(s).forEach((el) => matched.add(el));
      } catch (_) {}
    }

    let sent = 0;
    for (const img of matched) {
      const key = img.src + '|' + (img.naturalWidth || 0) + 'x' + (img.naturalHeight || 0);
      if (!forceAll && window.__aiStudioMultiCaptured.has(key)) continue;
      const data = await extractImageAsBase64(img);
      if (!data) continue;
      window.__aiStudioMultiCaptured.add(key);
      if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
        await window.flutter_inappwebview.callHandler('onImageCaptured', {
          paneIndex: cfg.paneIndex,
          base64: data.base64,
          mimeType: data.mimeType,
          width: data.width,
          height: data.height
        });
        sent++;
      }
    }
    return sent;
  }

  window.__aiStudioMultiManualScan = () => scanAndReport(true);

  if (!window.__aiStudioMultiObserverInstalled) {
    window.__aiStudioMultiObserverInstalled = true;
    let timer = null;
    const observer = new MutationObserver(() => {
      if (timer) clearTimeout(timer);
      timer = setTimeout(() => { scanAndReport(false); }, 800);
    });
    if (document.body) {
      observer.observe(document.body, {
        childList: true,
        subtree: true,
        attributes: true,
        attributeFilter: ['src']
      });
    }
  }
  return 'installed';
})();
''';
  }
}
