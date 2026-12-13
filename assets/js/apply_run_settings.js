async function aiStudioApplyRunSettings(payload) {
  const sel = payload.selectors || {};
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

  function norm(text) {
    return String(text || '').replace(/\s+/g, ' ').trim().toLowerCase();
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
    return parts.join(' ').replace(/\s+/g, ' ').trim();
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
    const visiblePanel = findFirstVisible(
      sel.runSettingsPanelSelectors || ['ms-run-settings'],
    );
    if (!visiblePanel) return;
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
      const isAsciiWord = /^[a-z0-9:._-]+$/i.test(a);
      const isNumericAlias = /^\d+$/.test(a);
      const escaped = a.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
      const boundaryRe = isNumericAlias
        ? new RegExp('(?:^|[^a-z0-9:]|\\b\\d+[x×])' + escaped + '(?:$|[x×](?=\\d)|[^a-z0-9:])', 'i')
        : isAsciiWord
        ? new RegExp('(?:^|[^a-z0-9:])' + escaped + '(?:$|[^a-z0-9:])', 'i')
        : new RegExp('(?:^|[\\s()\\[\\]/:：,、。・_-])' + escaped + '(?:$|[\\s()\\[\\]/:：,、。・_-])', 'i');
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
      const text = norm(getCleanText(node)).replace(/[:：]+$/, '').trim();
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

  function hasVisibleBackdrop() {
    const backdrops = document.querySelectorAll('.cdk-overlay-backdrop');
    for (const el of backdrops) {
      if (isVisible(el)) return el;
    }
    return null;
  }

  async function dismissOverlay() {
    try {
      document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', code: 'Escape', keyCode: 27, bubbles: true }));
      await sleep(60);
      const backdrop = hasVisibleBackdrop();
      if (collectOverlayOptions().length > 0 || backdrop) {
        if (backdrop) backdrop.click();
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
      if (isControlDisabled(ctrl)) return { status: 'disabled' };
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
      if (collectOverlayOptions().length > 0 || hasVisibleBackdrop()) {
        await dismissOverlay();
      }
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
        if (collectOverlayOptions().length === 0 && !hasVisibleBackdrop()) break;
      }
      if (collectOverlayOptions().length > 0 || hasVisibleBackdrop()) {
        await dismissOverlay();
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

      let panelState = null;
      try {
        panelState = await ensurePanelOpen();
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
        if (panelState) {
          await restorePanelClosed(panelState.openedByScript);
        }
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
}
