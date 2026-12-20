import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const JS_DIR = path.resolve(__dirname, '../../assets/js');

const SCRIPT_NAMES = [
  'dom_utils.js',
  'pane_status_check.js',
  'apply_run_settings.js',
  'broadcast.js',
  'image_observer.js',
];

const SCRIPT_SOURCES = new Map(
  SCRIPT_NAMES.map((name) => [
    name,
    fs.readFileSync(path.join(JS_DIR, name), 'utf8'),
  ]),
);

const DEFAULT_SELECTORS = {
  promptInputSelectors: ['textarea.prompt', 'textarea', '[contenteditable="true"]'],
  submitButtonSelectors: ['ms-run-button button', 'button.run-button'],
  fileInputSelectors: ['input[type="file"]'],
  dropTargetSelectors: ['ms-prompt-input-wrapper', '.drop-zone'],
  runSettingsPanelSelectors: ['ms-run-settings', '.run-settings-toggle'],
  runSettingsToggleSelectors: ['button.run-settings-toggle'],
  resolutionControlSelectors: ['.resolution-wrapper', 'mat-select.resolution', 'select.resolution'],
  thinkingControlSelectors: ['.thinking-wrapper', 'mat-button-toggle-group.thinking', 'select.thinking'],
  aspectRatioControlSelectors: ['.aspect-wrapper', 'mat-select.aspect', 'select.aspect'],
  generatedImageSelectors: ['ms-image-chunk img', 'img.generated', 'img'],
  submitDelayMs: 50,
};

function stripJsComments(source) {
  // Remove single-line and block comments while skipping string literals and simple regexes.
  return source.replace(
    /\/\*[\s\S]*?\*\/|\/\/[^\r\n]*|'(?:\\.|[^'\\\r\n])*'|"(?:\\.|[^"\\\r\n])*"|`(?:\\.|[^`\\])*`/g,
    (match) => (match.startsWith('//') || match.startsWith('/*') ? '' : match),
  );
}

function splitTopLevel(selector, separator) {
  const parts = [];
  let buf = '';
  let bracketDepth = 0;
  let quote = null;
  for (let i = 0; i < selector.length; i++) {
    const ch = selector[i];
    if (quote) {
      buf += ch;
      if (ch === '\\' && i + 1 < selector.length) {
        buf += selector[++i];
      } else if (ch === quote) {
        quote = null;
      }
      continue;
    }
    if (ch === '"' || ch === "'") {
      quote = ch;
      buf += ch;
      continue;
    }
    if (ch === '[') bracketDepth++;
    else if (ch === ']') bracketDepth = Math.max(0, bracketDepth - 1);

    if (bracketDepth === 0 && ch === separator) {
      parts.push(buf.trim());
      buf = '';
      continue;
    }
    buf += ch;
  }
  if (buf.trim()) parts.push(buf.trim());
  return parts;
}

function parseCompoundSelector(simple) {
  const parts = [];
  let rest = simple.trim();
  if (!rest) return null;

  const tagMatch = rest.match(/^([a-zA-Z0-9_-]+|\*)/);
  if (tagMatch) {
    parts.push({ type: 'tag', value: tagMatch[1].toUpperCase() });
    rest = rest.slice(tagMatch[0].length);
  }
  while (rest.length > 0) {
    if (rest.startsWith('#')) {
      const m = rest.match(/^#([a-zA-Z0-9_-]+)/);
      if (!m) return null;
      parts.push({ type: 'id', value: m[1] });
      rest = rest.slice(m[0].length);
      continue;
    }
    if (rest.startsWith('.')) {
      const m = rest.match(/^\.([a-zA-Z0-9_-]+)/);
      if (!m) return null;
      parts.push({ type: 'class', value: m[1] });
      rest = rest.slice(m[0].length);
      continue;
    }
    if (rest.startsWith('[')) {
      const m = rest.match(/^\[([^\]]+)\]/);
      if (!m) return null;
      const body = m[1].trim();
      const attrMatch = body.match(
        /^([a-zA-Z0-9_:-]+)(?:\s*([*^$~|]?=)\s*(?:"([^"]*)"|'([^']*)'|([^\s\]]+))(?:\s+([iI]))?)?$/,
      );
      if (!attrMatch) return null;
      parts.push({
        type: 'attr',
        name: attrMatch[1].toLowerCase(),
        op: attrMatch[2] || null,
        value: attrMatch[3] ?? attrMatch[4] ?? attrMatch[5] ?? null,
        ci: Boolean(attrMatch[6]),
      });
      rest = rest.slice(m[0].length);
      continue;
    }
    return null;
  }
  return parts;
}

function matchesCompound(el, compound) {
  if (!el || el.nodeType !== 1) return false;
  const parts = parseCompoundSelector(compound);
  if (!parts) return false;
  for (const part of parts) {
    if (part.type === 'tag') {
      if (part.value !== '*' && el.tagName !== part.value) return false;
    } else if (part.type === 'id') {
      if (el.getAttribute('id') !== part.value) return false;
    } else if (part.type === 'class') {
      if (!el.classList.contains(part.value)) return false;
    } else if (part.type === 'attr') {
      const raw = el.getAttribute(part.name);
      if (raw === null || raw === undefined) return false;
      if (!part.op) continue;
      const actual = part.ci ? String(raw).toLowerCase() : String(raw);
      const expected = part.ci ? String(part.value).toLowerCase() : String(part.value);
      if (part.op === '=' && actual !== expected) return false;
      if (part.op === '*=' && !actual.includes(expected)) return false;
      if (part.op === '^=' && !actual.startsWith(expected)) return false;
      if (part.op === '$=' && !actual.endsWith(expected)) return false;
    }
  }
  return true;
}

function tokenizeComplexSelector(selector) {
  const tokens = [];
  let buf = '';
  let bracketDepth = 0;
  let quote = null;
  const flush = () => {
    const trimmed = buf.trim();
    if (trimmed) tokens.push(trimmed);
    buf = '';
  };
  for (let i = 0; i < selector.length; i++) {
    const ch = selector[i];
    if (quote) {
      buf += ch;
      if (ch === '\\' && i + 1 < selector.length) buf += selector[++i];
      else if (ch === quote) quote = null;
      continue;
    }
    if (ch === '"' || ch === "'") {
      quote = ch;
      buf += ch;
      continue;
    }
    if (ch === '[') bracketDepth++;
    else if (ch === ']') bracketDepth = Math.max(0, bracketDepth - 1);

    if (bracketDepth === 0 && ch === '>') {
      flush();
      tokens.push('>');
      continue;
    }
    if (bracketDepth === 0 && /\s/.test(ch)) {
      flush();
      continue;
    }
    buf += ch;
  }
  flush();
  return tokens;
}

function matchesSingleSelector(el, selector) {
  const tokens = tokenizeComplexSelector(selector);
  if (tokens.length === 0) return false;
  let idx = tokens.length - 1;
  if (!matchesCompound(el, tokens[idx])) return false;
  idx--;
  let cur = el.parentElement;
  while (idx >= 0) {
    if (tokens[idx] === '>') {
      idx--;
      if (idx < 0 || !cur || !matchesCompound(cur, tokens[idx])) return false;
      cur = cur.parentElement;
      idx--;
    } else {
      let found = null;
      while (cur) {
        if (matchesCompound(cur, tokens[idx])) {
          found = cur;
          break;
        }
        cur = cur.parentElement;
      }
      if (!found) return false;
      cur = found.parentElement;
      idx--;
    }
  }
  return true;
}

function matchesSelectorList(el, selectorList) {
  if (!el || el.nodeType !== 1 || !selectorList) return false;
  return splitTopLevel(String(selectorList), ',').some((s) =>
    matchesSingleSelector(el, s),
  );
}

class FakeEvent {
  constructor(type, init = {}) {
    this.type = type;
    this.bubbles = Boolean(init.bubbles);
    this.cancelable = Boolean(init.cancelable);
    this.composed = Boolean(init.composed);
    this.defaultPrevented = false;
    this.propagationStopped = false;
    this.target = null;
    this.currentTarget = null;
  }
  preventDefault() {
    if (this.cancelable) this.defaultPrevented = true;
  }
  stopPropagation() {
    this.propagationStopped = true;
  }
}

class FakeInputEvent extends FakeEvent {
  constructor(type, init = {}) {
    super(type, init);
    this.data = init.data ?? null;
    this.inputType = init.inputType ?? '';
  }
}

class FakeKeyboardEvent extends FakeEvent {
  constructor(type, init = {}) {
    super(type, init);
    this.key = init.key ?? '';
    this.code = init.code ?? '';
    this.keyCode = init.keyCode ?? 0;
    this.which = init.which ?? 0;
    this.ctrlKey = Boolean(init.ctrlKey);
  }
}

class FakeDragEvent extends FakeEvent {
  constructor(type, init = {}) {
    super(type, init);
    this.dataTransfer = init.dataTransfer ?? null;
  }
}

class FakeFile {
  constructor(chunks, name, options = {}) {
    const buffers = (chunks || []).map((c) => {
      if (typeof c === 'string') return Buffer.from(c);
      if (c instanceof Uint8Array) return Buffer.from(c);
      if (ArrayBuffer.isView(c)) return Buffer.from(c.buffer, c.byteOffset, c.byteLength);
      if (c instanceof ArrayBuffer) return Buffer.from(c);
      return Buffer.from(String(c));
    });
    this._buffer = Buffer.concat(buffers);
    this.name = String(name ?? '');
    this.type = String(options.type ?? '');
    this.size = this._buffer.length;
  }
  async arrayBuffer() {
    return this._buffer.buffer.slice(
      this._buffer.byteOffset,
      this._buffer.byteOffset + this._buffer.byteLength,
    );
  }
}

class FakeBlob {
  constructor(chunks = [], options = {}) {
    if (options._fakeSize !== undefined) {
      this.size = options._fakeSize;
      this.type = String(options.type ?? '');
      this._buffer = Buffer.alloc(0);
      return;
    }
    const buffers = chunks.map((c) =>
      Buffer.isBuffer(c)
        ? c
        : c instanceof Uint8Array
          ? Buffer.from(c)
          : Buffer.from(String(c)),
    );
    this._buffer = Buffer.concat(buffers);
    this.size = this._buffer.length;
    this.type = String(options.type ?? '');
  }
}

class FakeDataTransfer {
  constructor() {
    this._files = [];
    this.items = {
      add: (file) => {
        this._files.push(file);
      },
    };
  }
  get files() {
    const arr = this._files.slice();
    arr.item = (i) => arr[i] ?? null;
    return arr;
  }
}

class FakeFileReader {
  constructor() {
    this.result = null;
    this.onloadend = null;
    this.onerror = null;
  }
  readAsDataURL(blob) {
    const mime = blob && blob.type ? blob.type : 'application/octet-stream';
    const b64 = blob && blob._buffer ? blob._buffer.toString('base64') : '';
    this.result = `data:${mime};base64,${b64}`;
    queueMicrotask(() => {
      if (typeof this.onloadend === 'function') this.onloadend();
    });
  }
}

class FakeClassList {
  constructor(el) {
    this._el = el;
  }
  _set() {
    const raw = typeof this._el._className === 'string' ? this._el._className : '';
    return new Set(raw.split(/\s+/).filter(Boolean));
  }
  _write(set) {
    this._el._className = Array.from(set).join(' ');
    this._el._attrs.set('class', this._el._className);
  }
  contains(name) {
    return this._set().has(name);
  }
  add(...names) {
    const s = this._set();
    for (const n of names) s.add(n);
    this._write(s);
  }
  remove(...names) {
    const s = this._set();
    for (const n of names) s.delete(n);
    this._write(s);
  }
}

class FakeNode {
  constructor(nodeType, ownerDocument) {
    this.nodeType = nodeType;
    this.ownerDocument = ownerDocument;
    this.parentElement = null;
    this.childNodes = [];
    this._listeners = new Map();
  }
  get isConnected() {
    let cur = this;
    while (cur) {
      if (cur === this.ownerDocument.documentElement) return true;
      cur = cur.parentElement;
    }
    return false;
  }
  get textContent() {
    return this.childNodes.map((c) => c.textContent).join('');
  }
  set textContent(val) {
    this.childNodes = [];
    if (val !== null && val !== undefined && String(val).length > 0) {
      this.appendChild(new FakeTextNode(String(val), this.ownerDocument));
    }
  }
  appendChild(child) {
    if (child.parentElement) child.parentElement.removeChild(child);
    child.parentElement = this;
    this.childNodes.push(child);
    return child;
  }
  removeChild(child) {
    const idx = this.childNodes.indexOf(child);
    if (idx !== -1) {
      this.childNodes.splice(idx, 1);
      child.parentElement = null;
    }
    return child;
  }
  remove() {
    if (this.parentElement) this.parentElement.removeChild(this);
  }
  contains(node) {
    let cur = node;
    while (cur) {
      if (cur === this) return true;
      cur = cur.parentElement;
    }
    return false;
  }
  addEventListener(type, listener, options) {
    if (!this._listeners.has(type)) this._listeners.set(type, []);
    this._listeners.get(type).push({
      listener,
      once: Boolean(options && options.once),
    });
  }
  removeEventListener(type, listener) {
    const list = this._listeners.get(type);
    if (!list) return;
    this._listeners.set(
      type,
      list.filter((entry) => entry.listener !== listener),
    );
  }
  listenerCount(type) {
    return (this._listeners.get(type) || []).length;
  }
  dispatchEvent(event) {
    if (!event.target) event.target = this;
    let cur = this;
    while (cur) {
      event.currentTarget = cur;
      const entries = (cur._listeners.get(event.type) || []).slice();
      for (const entry of entries) {
        if (entry.once) cur.removeEventListener(event.type, entry.listener);
        entry.listener.call(cur, event);
      }
      if (!event.bubbles || event.propagationStopped) break;
      cur = cur.parentElement || (cur === this.ownerDocument.documentElement ? this.ownerDocument : null);
    }
    return !event.defaultPrevented;
  }
}

class FakeTextNode extends FakeNode {
  constructor(value, ownerDocument) {
    super(3, ownerDocument);
    this.nodeValue = String(value);
  }
  get textContent() {
    return this.nodeValue;
  }
  set textContent(val) {
    this.nodeValue = String(val ?? '');
  }
}

class FakeElement extends FakeNode {
  constructor(tagName, ownerDocument, attrs = {}) {
    super(1, ownerDocument);
    this.tagName = String(tagName).toUpperCase();
    this._attrs = new Map();
    this._className = '';
    this.classList = new FakeClassList(this);
    this.style = {};
    this.hidden = false;
    this.disabled = false;
    this.readOnly = false;
    this._rect = { width: 100, height: 32, top: 100, left: 0 };
    this._computedStyle = {
      display: 'block',
      visibility: 'visible',
      opacity: '1',
      clip: 'auto',
      clipPath: 'none',
      overflow: 'visible',
      position: 'static',
      width: '100px',
      height: '32px',
    };
    this._value = '';
    this.options = [];
    this.selectedIndex = 0;
    this.src = '';
    this.complete = true;
    this.naturalWidth = 0;
    this.naturalHeight = 0;
    this.clickCount = 0;
    this.focused = false;
    this.scrollIntoViewCount = 0;
    this._innerTextOverride = undefined;
    this._files = [];
    this._onFilesSet = null;
    this.clientWidth = 1280;
    this.clientHeight = 720;

    for (const [k, v] of Object.entries(attrs)) {
      if (k === 'textContent') this.textContent = v;
      else if (k === 'innerText') this._innerTextOverride = v;
      else if (k === 'rect') this._rect = { ...this._rect, ...v };
      else if (k === 'computedStyle') this._computedStyle = { ...this._computedStyle, ...v };
      else if (k === 'style') Object.assign(this.style, v);
      else if (k === 'hidden') this.hidden = Boolean(v);
      else if (k === 'disabled') this.disabled = Boolean(v);
      else if (k === 'readOnly') this.readOnly = Boolean(v);
      else if (k === 'src') this.src = v;
      else if (k === 'complete') this.complete = v;
      else if (k === 'naturalWidth') this.naturalWidth = v;
      else if (k === 'naturalHeight') this.naturalHeight = v;
      else if (k === 'value') this._value = v;
      else this.setAttribute(k, v);
    }
  }
  get className() {
    return this._className;
  }
  set className(v) {
    this._className = String(v ?? '');
    this._attrs.set('class', this._className);
  }
  get innerText() {
    return this._innerTextOverride !== undefined ? this._innerTextOverride : this.textContent;
  }
  set innerText(v) {
    this._innerTextOverride = String(v ?? '');
    this.textContent = String(v ?? '');
  }
  get value() {
    return this._value;
  }
  set value(v) {
    this._value = String(v ?? '');
    if (this.tagName === 'SELECT' && this.options.length > 0) {
      const idx = this.options.findIndex((o) => o.value === this._value);
      if (idx >= 0) this.selectedIndex = idx;
    }
  }
  get files() {
    return this._files;
  }
  set files(val) {
    if (this._onFilesSet) {
      this._files = this._onFilesSet(val);
      return;
    }
    this._files = Array.from(val || []);
  }
  getAttribute(name) {
    const key = String(name).toLowerCase();
    if (key === 'class') return this._className || null;
    if (key === 'src') return this.src || this._attrs.get('src') || null;
    return this._attrs.has(key) ? this._attrs.get(key) : null;
  }
  setAttribute(name, value) {
    const key = String(name).toLowerCase();
    const str = String(value);
    this._attrs.set(key, str);
    if (key === 'class') this._className = str;
    if (key === 'src') this.src = str;
  }
  removeAttribute(name) {
    const key = String(name).toLowerCase();
    this._attrs.delete(key);
    if (key === 'class') this._className = '';
  }
  getBoundingClientRect() {
    return { ...this._rect };
  }
  matches(selector) {
    return matchesSelectorList(this, selector);
  }
  closest(selector) {
    let cur = this;
    while (cur && cur.nodeType === 1) {
      if (matchesSelectorList(cur, selector)) return cur;
      cur = cur.parentElement;
    }
    return null;
  }
  querySelectorAll(selector) {
    const out = [];
    const visit = (node) => {
      for (const child of node.childNodes) {
        if (child.nodeType === 1) {
          if (matchesSelectorList(child, selector)) out.push(child);
          visit(child);
        }
      }
    };
    visit(this);
    return out;
  }
  querySelector(selector) {
    return this.querySelectorAll(selector)[0] ?? null;
  }
  compareDocumentPosition(other) {
    if (this === other) return 0;
    const all = [];
    const visit = (node) => {
      all.push(node);
      for (const child of node.childNodes) visit(child);
    };
    visit(this.ownerDocument.documentElement);
    const a = all.indexOf(this);
    const b = all.indexOf(other);
    if (a === -1 || b === -1) return 1; // DOCUMENT_POSITION_DISCONNECTED
    return a < b ? 4 : 2;
  }
  focus() {
    this.focused = true;
  }
  scrollIntoView() {
    this.scrollIntoViewCount++;
  }
  click() {
    this.clickCount++;
    this.dispatchEvent(new FakeEvent('click', { bubbles: true, cancelable: true }));
  }
}

class FakeHTMLElement extends FakeElement {}
class FakeHTMLTextAreaElement extends FakeHTMLElement {
  constructor(ownerDocument, attrs = {}) {
    super('textarea', ownerDocument, attrs);
  }
}
class FakeHTMLInputElement extends FakeHTMLElement {
  constructor(ownerDocument, attrs = {}) {
    super('input', ownerDocument, attrs);
  }
}
Object.defineProperty(FakeHTMLTextAreaElement.prototype, 'value', {
  get() {
    return this._value;
  },
  set(v) {
    this._value = String(v ?? '');
  },
  configurable: true,
});
Object.defineProperty(FakeHTMLInputElement.prototype, 'value', {
  get() {
    return this._value;
  },
  set(v) {
    this._value = String(v ?? '');
  },
  configurable: true,
});

function createFakeDocument(onCreateElement) {
  const doc = {
    nodeType: 9,
    documentElement: null,
    body: null,
    _listeners: new Map(),
    dispatchedEvents: [],
    createElement(tag) {
      if (onCreateElement) {
        const custom = onCreateElement(tag, doc);
        if (custom) return custom;
      }
      const upper = String(tag).toUpperCase();
      if (upper === 'TEXTAREA') return new FakeHTMLTextAreaElement(doc);
      if (upper === 'INPUT') return new FakeHTMLInputElement(doc);
      return new FakeElement(tag, doc);
    },
    createTextNode(text) {
      return new FakeTextNode(text, doc);
    },
    createRange() {
      return { selectNodeContents() {} };
    },
    execCommand() {
      return false;
    },
    querySelectorAll(sel) {
      return doc.documentElement.querySelectorAll(sel);
    },
    querySelector(sel) {
      return doc.documentElement.querySelector(sel);
    },
    contains(node) {
      return doc.documentElement.contains(node);
    },
    addEventListener(type, listener, options) {
      if (!doc._listeners.has(type)) doc._listeners.set(type, []);
      doc._listeners.get(type).push({
        listener,
        once: Boolean(options && options.once),
      });
    },
    removeEventListener(type, listener) {
      const list = doc._listeners.get(type);
      if (!list) return;
      doc._listeners.set(
        type,
        list.filter((e) => e.listener !== listener),
      );
    },
    dispatchEvent(event) {
      doc.dispatchedEvents.push(event);
      event.target = doc;
      const entries = (doc._listeners.get(event.type) || []).slice();
      for (const entry of entries) {
        if (entry.once) doc.removeEventListener(event.type, entry.listener);
        entry.listener.call(doc, event);
      }
      return !event.defaultPrevented;
    },
  };
  doc.documentElement = new FakeElement('html', doc);
  doc.body = new FakeElement('body', doc);
  doc.documentElement.appendChild(doc.body);
  return doc;
}

function createFakeTimers() {
  let now = 1_700_000_000_000;
  let nextId = 1;
  const tasks = new Map();

  class FakeDate extends Date {
    constructor(...args) {
      if (args.length === 0) super(now);
      else super(...args);
    }
    static now() {
      return now;
    }
  }

  const setTimeoutFn = (fn, ms = 0) => {
    const id = nextId++;
    const delay = Math.max(0, Number(ms) || 0);
    tasks.set(id, { id, fn, runAt: now + delay });
    return id;
  };
  const clearTimeoutFn = (id) => {
    tasks.delete(id);
  };

  async function flushMicrotasks() {
    for (let i = 0; i < 8; i++) {
      await Promise.resolve();
    }
  }

  async function advance(ms) {
    const target = now + ms;
    while (true) {
      let earliest = null;
      for (const task of tasks.values()) {
        if (task.runAt <= target && (!earliest || task.runAt < earliest.runAt || (task.runAt === earliest.runAt && task.id < earliest.id))) {
          earliest = task;
        }
      }
      if (!earliest) break;
      tasks.delete(earliest.id);
      now = earliest.runAt;
      earliest.fn();
      await flushMicrotasks();
    }
    now = target;
    await flushMicrotasks();
  }

  async function runUntilSettled(promise, maxMs = 60_000, stepMs = 50) {
    let settled = false;
    let value;
    let error;
    promise.then(
      (v) => {
        settled = true;
        value = v;
      },
      (e) => {
        settled = true;
        error = e;
      },
    );
    await flushMicrotasks();
    let elapsed = 0;
    while (!settled && elapsed <= maxMs) {
      await advance(stepMs);
      elapsed += stepMs;
    }
    if (!settled) {
      throw new Error(`Promise did not settle within ${maxMs}ms of fake time`);
    }
    if (error !== undefined) throw error;
    return value;
  }

  return {
    Date: FakeDate,
    setTimeout: setTimeoutFn,
    clearTimeout: clearTimeoutFn,
    advance,
    flushMicrotasks,
    runUntilSettled,
    pendingCount: () => tasks.size,
  };
}

function createHarness({
  scripts = SCRIPT_NAMES,
  locationHref = 'https://aistudio.google.com/prompts/new_chat',
  fetchImpl = null,
  onCreateElement = null,
  callHandlerImpl = null,
  useFakeTimers = true,
} = {}) {
  const document = createFakeDocument(onCreateElement);
  const observers = [];
  const callHandlerCalls = [];
  const fetchCalls = [];
  const timers = useFakeTimers ? createFakeTimers() : null;

  class FakeMutationObserver {
    constructor(callback) {
      this.callback = callback;
      this.target = null;
      this.options = null;
      this.disconnected = false;
      observers.push(this);
    }
    observe(target, options) {
      this.target = target;
      this.options = options;
      this.disconnected = false;
    }
    disconnect() {
      this.disconnected = true;
    }
    trigger(mutations) {
      if (!this.disconnected) this.callback(mutations, this);
    }
  }

  const windowObj = {
    location: new URL(locationHref),
    document,
    getComputedStyle: (el) => el._computedStyle,
    getSelection: () => null,
    flutter_inappwebview: {
      callHandler: async (name, payload) => {
        callHandlerCalls.push({ name, payload });
        if (callHandlerImpl) return callHandlerImpl(name, payload);
        return { ok: true };
      },
    },
  };

  const sandbox = {
    window: windowObj,
    document,
    location: windowObj.location,
    Node: { DOCUMENT_POSITION_FOLLOWING: 4, DOCUMENT_POSITION_PRECEDING: 2 },
    HTMLElement: FakeHTMLElement,
    HTMLImageElement: FakeElement,
    HTMLTextAreaElement: FakeHTMLTextAreaElement,
    HTMLInputElement: FakeHTMLInputElement,
    Event: FakeEvent,
    InputEvent: FakeInputEvent,
    KeyboardEvent: FakeKeyboardEvent,
    DragEvent: FakeDragEvent,
    DataTransfer: FakeDataTransfer,
    File: FakeFile,
    Blob: FakeBlob,
    FileReader: FakeFileReader,
    MutationObserver: FakeMutationObserver,
    AbortController,
    URL,
    WeakMap,
    WeakSet,
    Map,
    Set,
    Date: timers ? timers.Date : Date,
    setTimeout: timers ? timers.setTimeout : setTimeout,
    clearTimeout: timers ? timers.clearTimeout : clearTimeout,
    atob: (b64) => Buffer.from(b64, 'base64').toString('binary'),
    fetch: async (url, opts) => {
      fetchCalls.push({ url, opts });
      if (fetchImpl) return fetchImpl(url, opts);
      throw new Error(`Unexpected fetch: ${url}`);
    },
    getComputedStyle: windowObj.getComputedStyle,
    console,
  };
  windowObj.window = windowObj;

  const context = vm.createContext(sandbox);
  for (const name of scripts) {
    const code = SCRIPT_SOURCES.get(name);
    assert.ok(code !== undefined, `Unknown script: ${name}`);
    new vm.Script(code, { filename: name }).runInContext(context);
  }

  function el(tag, attrs = {}, children = []) {
    const node =
      tag.toUpperCase() === 'TEXTAREA'
        ? new FakeHTMLTextAreaElement(document, attrs)
        : tag.toUpperCase() === 'INPUT'
          ? new FakeHTMLInputElement(document, attrs)
          : new FakeElement(tag, document, attrs);
    for (const child of children) {
      node.appendChild(typeof child === 'string' ? document.createTextNode(child) : child);
    }
    return node;
  }

  return {
    context,
    window: windowObj,
    document,
    observers,
    callHandlerCalls,
    fetchCalls,
    timers,
    el,
    eval: (code) => vm.runInContext(code, context),
  };
}

function makeCanvasTracker() {
  const createdCanvases = [];
  let toDataUrlResult = 'data:image/png;base64,iVBORw0KGgo=';
  const onCreateElement = (tag) => {
    if (String(tag).toLowerCase() !== 'canvas') return null;
    const canvas = {
      width: 0,
      height: 0,
      finalWidth: null,
      finalHeight: null,
      drawCalled: false,
      getContext() {
        return {
          drawImage: () => {
            canvas.drawCalled = true;
          },
        };
      },
      toDataURL() {
        return toDataUrlResult;
      },
    };
    const wrapped = new Proxy(canvas, {
      set(target, prop, value) {
        target[prop] = value;
        if (prop === 'width') target.finalWidth = value;
        if (prop === 'height') target.finalHeight = value;
        return true;
      },
    });
    createdCanvases.push(wrapped);
    return wrapped;
  };
  return {
    createdCanvases,
    onCreateElement,
    setToDataUrl(val) {
      toDataUrlResult = val;
    },
  };
}

test('1. All 5 JS scripts compile, load in isolation, and avoid unsafe sink patterns', () => {
  const forbiddenPatterns = [
    { name: 'innerHTML', re: /\.innerHTML\b/ },
    { name: 'outerHTML', re: /\.outerHTML\b/ },
    { name: 'eval', re: /\beval\s*\(/ },
    { name: 'new Function', re: /\bnew\s+Function\b/ },
    { name: 'document.write', re: /\bdocument\.write\s*\(/ },
  ];

  for (const name of SCRIPT_NAMES) {
    const code = SCRIPT_SOURCES.get(name);
    const stripped = stripJsComments(code);
    for (const { name: sink, re } of forbiddenPatterns) {
      assert.equal(re.test(stripped), false, `${name} must not use ${sink}`);
    }
    const deps = name === 'dom_utils.js' ? ['dom_utils.js'] : ['dom_utils.js', name];
    const h = createHarness({ scripts: deps });
    if (name === 'dom_utils.js') {
      assert.equal(typeof h.context.isVisible, 'function');
      assert.equal(typeof h.context.__aiStudioMatchesStopText, 'function');
    } else if (name === 'pane_status_check.js') {
      assert.equal(typeof h.context.aiStudioCheckPaneStatus, 'function');
    } else if (name === 'apply_run_settings.js') {
      assert.equal(typeof h.context.aiStudioApplyRunSettings, 'function');
    } else if (name === 'broadcast.js') {
      assert.equal(typeof h.context.aiStudioBroadcast, 'function');
    } else if (name === 'image_observer.js') {
      assert.equal(typeof h.context.aiStudioInstallImageObserver, 'function');
    }
  }
});

test('2. ISSUE-08: stop/generating/excluded matching avoids false positives and catches stop labels', async () => {
  const h = createHarness();

  for (const label of ['Desktop mode', 'Reset preset', 'Enclose', 'nonstop']) {
    assert.equal(h.context.__aiStudioMatchesStopText(label), false, `stop must ignore ${label}`);
  }
  for (const label of ['Desktop mode', 'preset', 'Enclose', 'nonstop']) {
    assert.equal(
      h.context.__aiStudioMatchesResetOrCloseText(label),
      false,
      `reset/close must ignore ${label}`,
    );
  }
  assert.equal(h.context.__aiStudioMatchesResetOrCloseText('Reset preset'), true);

  for (const label of ['Stop', 'Stop generating', '停止', 'Cancel response']) {
    assert.equal(h.context.__aiStudioMatchesStopText(label), true, `stop must match ${label}`);
  }

  // Non-stop labels must not report isGenerating=true.
  const benignBtns = ['Desktop mode', 'Reset preset', 'Enclose', 'nonstop'].map((label) =>
    h.el('button', { 'aria-label': label }, [label]),
  );
  benignBtns.forEach((b) => h.document.body.appendChild(b));
  let status = JSON.parse(h.context.aiStudioCheckPaneStatus({ generatedImageSelectors: ['img'] }));
  assert.equal(status.isGenerating, false);

  // Each real stop label must report isGenerating=true.
  for (const label of ['Stop', 'Stop generating', '停止', 'Cancel response']) {
    const stopBtn = h.el('button', { 'aria-label': label }, [label]);
    h.document.body.appendChild(stopBtn);
    status = JSON.parse(h.context.aiStudioCheckPaneStatus({ generatedImageSelectors: ['img'] }));
    assert.equal(status.isGenerating, true, `expected isGenerating=true for ${label}`);
    stopBtn.remove();
  }

  // Verify broadcast excludes stop labels but does not exclude benign words like Desktop mode / Enclose / nonstop / preset.
  for (const label of ['Desktop mode', 'Enclose', 'nonstop', 'preset']) {
    const bh = createHarness();
    const prompt = bh.el('textarea', { class: 'prompt' });
    const btn = bh.el('button', { class: 'run-button', 'aria-label': label }, ['Run']);
    btn.addEventListener('click', () => {
      prompt.value = '';
    });
    bh.document.body.appendChild(prompt);
    bh.document.body.appendChild(btn);

    const promise = bh.context.aiStudioBroadcast({
      prompt: 'hi',
      autoSubmit: true,
      selectors: DEFAULT_SELECTORS,
    });
    const report = JSON.parse(await bh.timers.runUntilSettled(promise));
    assert.equal(report.submitted, true, `expected button "${label}" not to be excluded`);
    assert.equal(btn.clickCount, 1);
  }

  for (const label of ['Stop', 'Stop generating', '停止', 'Cancel response']) {
    const bh = createHarness();
    const prompt = bh.el('textarea', { class: 'prompt' });
    const stopBtn = bh.el('button', { class: 'run-button', 'aria-label': label }, ['Run']);
    bh.document.body.appendChild(prompt);
    bh.document.body.appendChild(stopBtn);

    const promise = bh.context.aiStudioBroadcast({
      prompt: 'hi',
      autoSubmit: true,
      selectors: DEFAULT_SELECTORS,
    });
    const report = JSON.parse(await bh.timers.runUntilSettled(promise));
    assert.equal(stopBtn.clickCount, 0, `stop button "${label}" must be excluded`);
    assert.notEqual(report.submitMethod, 'button.click');
  }
});

test('3. ISSUE-09: capture skips canvas fallback on AbortError, rejects SVG, enforces dimension & 50MB canvas limits', async () => {
  // (a) AbortError skips canvas fallback.
  {
    const canvasTracker = makeCanvasTracker();
    const h = createHarness({
      onCreateElement: canvasTracker.onCreateElement,
      fetchImpl: async () => {
        const err = new Error('aborted');
        err.name = 'AbortError';
        throw err;
      },
    });
    const img = h.el('img', {
      src: 'https://cdn.example.com/slow.png',
      complete: true,
      naturalWidth: 512,
      naturalHeight: 512,
    });
    h.document.body.appendChild(img);
    h.context.aiStudioInstallImageObserver({
      paneIndex: 0,
      minDim: 64,
      selectors: ['img'],
      autoCaptureEnabled: false,
    });
    const sent = await h.timers.runUntilSettled(h.window.__aiStudioMultiManualScan());
    assert.equal(sent, 0);
    assert.equal(canvasTracker.createdCanvases.length, 0);
    assert.equal(h.callHandlerCalls.length, 0);
  }

  // (b) SVG sources (data URI, .svg URL, and SVG MIME from fetch) are rejected permanently without canvas fallback.
  for (const src of [
    'data:image/svg+xml;base64,PHN2Zz48L3N2Zz4=',
    'https://cdn.example.com/vector.svg',
    'https://cdn.example.com/no-ext-svg',
  ]) {
    const canvasTracker = makeCanvasTracker();
    const h = createHarness({
      onCreateElement: canvasTracker.onCreateElement,
      fetchImpl: async () => ({
        ok: true,
        status: 200,
        blob: async () => new FakeBlob([Buffer.from('<svg/>')], { type: 'image/svg+xml' }),
      }),
    });
    h.document.body.appendChild(
      h.el('img', { src, complete: true, naturalWidth: 512, naturalHeight: 512 }),
    );
    h.context.aiStudioInstallImageObserver({
      paneIndex: 0,
      minDim: 64,
      selectors: ['img'],
      autoCaptureEnabled: true,
      settleMs: 600,
    });
    const sent = await h.timers.runUntilSettled(h.window.__aiStudioMultiAutoScan());
    assert.equal(sent, 0);
    assert.equal(canvasTracker.createdCanvases.length, 0, `SVG must not use canvas for ${src}`);
    assert.equal(h.callHandlerCalls.length, 0);
    assert.equal(h.window.__aiStudioMultiRetryTimer ?? null, null);
  }

  // (c) >8192px edge and >64MP images skip canvas creation and exhaust retries immediately.
  for (const [w, ht] of [
    [8193, 100],
    [9000, 9000],
  ]) {
    const canvasTracker = makeCanvasTracker();
    const h = createHarness({
      onCreateElement: canvasTracker.onCreateElement,
      fetchImpl: async () => {
        throw new Error('CORS blocked');
      },
    });
    h.document.body.appendChild(
      h.el('img', {
        src: `https://cdn.example.com/huge-${w}x${ht}.png`,
        complete: true,
        naturalWidth: w,
        naturalHeight: ht,
      }),
    );
    h.context.aiStudioInstallImageObserver({
      paneIndex: 0,
      minDim: 64,
      selectors: ['img'],
      autoCaptureEnabled: true,
      settleMs: 600,
    });
    const sent = await h.timers.runUntilSettled(h.window.__aiStudioMultiAutoScan());
    assert.equal(sent, 0);
    assert.equal(canvasTracker.createdCanvases.length, 0);
    assert.equal(h.window.__aiStudioMultiRetryTimer ?? null, null);
  }

  // (d) 50MB base64 limit on canvas output rejects oversized PNG and zeroes canvas dimensions.
  {
    const canvasTracker = makeCanvasTracker();
    const maxB64Len = Math.floor((50 * 1024 * 1024 * 4) / 3);
    canvasTracker.setToDataUrl('data:image/png;base64,' + 'A'.repeat(maxB64Len + 1));
    const h = createHarness({
      onCreateElement: canvasTracker.onCreateElement,
      fetchImpl: async () => {
        throw new Error('CORS blocked');
      },
    });
    h.document.body.appendChild(
      h.el('img', {
        src: 'https://cdn.example.com/giant-canvas.png',
        complete: true,
        naturalWidth: 1024,
        naturalHeight: 1024,
      }),
    );
    h.context.aiStudioInstallImageObserver({
      paneIndex: 0,
      minDim: 64,
      selectors: ['img'],
      autoCaptureEnabled: true,
      settleMs: 600,
    });
    const sent = await h.timers.runUntilSettled(h.window.__aiStudioMultiAutoScan());
    assert.equal(sent, 0);
    assert.equal(canvasTracker.createdCanvases.length, 1);
    assert.equal(canvasTracker.createdCanvases[0].drawCalled, true);
    assert.equal(canvasTracker.createdCanvases[0].finalWidth, 0);
    assert.equal(canvasTracker.createdCanvases[0].finalHeight, 0);
    assert.equal(h.callHandlerCalls.length, 0);
    assert.equal(h.window.__aiStudioMultiRetryTimer ?? null, null);
  }
});

test('4. ISSUE-10: broadcast parses filesJson, builds File objects, and clears raw base64 references', async () => {
  const h = createHarness();
  const fileInput = h.el('input', { type: 'file' });
  const prompt = h.el('textarea', { class: 'prompt' });
  h.document.body.appendChild(fileInput);
  h.document.body.appendChild(prompt);

  const sampleBytes = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  const payload = {
    filesJson: JSON.stringify([
      {
        name: 'ref.png',
        mimeType: 'image/png',
        base64: sampleBytes.toString('base64'),
      },
    ]),
    prompt: 'describe',
    autoSubmit: false,
    selectors: DEFAULT_SELECTORS,
  };

  const report = JSON.parse(
    await h.timers.runUntilSettled(h.context.aiStudioBroadcast(payload)),
  );
  assert.equal(report.filesInjected, 1);
  assert.equal(report.promptInjected, true);
  assert.equal(payload.filesJson, null);
  assert.equal(fileInput.files.length, 1);
  assert.equal(fileInput.files[0].name, 'ref.png');
  assert.equal(fileInput.files[0].type, 'image/png');
  assert.deepEqual(Buffer.from(await fileInput.files[0].arrayBuffer()), sampleBytes);

  // Also verify payload.files array entries and base64 fields are cleared.
  const fileObj = { name: 'a.png', mimeType: 'image/png', base64: sampleBytes.toString('base64') };
  const payload2 = {
    files: [fileObj],
    autoSubmit: false,
    selectors: DEFAULT_SELECTORS,
  };
  await h.timers.runUntilSettled(h.context.aiStudioBroadcast(payload2));
  assert.equal(payload2.files, null);
  assert.equal(fileObj.base64, null);
});

test('5. ISSUE-11: ensurePanelOpen ignores run-settings-toggle button and clicks it to reveal ms-run-settings', async () => {
  const h = createHarness();
  const panel = h.el('ms-run-settings', { hidden: true }, [
    h.el('select', { class: 'resolution' }, [
      h.el('option', { value: '1K' }, ['1K']),
      h.el('option', { value: '2K' }, ['2K']),
    ]),
  ]);
  const sel = panel.querySelector('select');
  sel.options = sel.querySelectorAll('option');
  sel.selectedIndex = 0;
  sel._value = '1K';

  const toggleBtn = h.el('button', {
    class: 'run-settings-toggle',
    'aria-expanded': 'false',
  });
  toggleBtn.addEventListener('click', () => {
    const isHidden = panel.hidden;
    panel.hidden = !isHidden;
    toggleBtn.setAttribute('aria-expanded', isHidden ? 'true' : 'false');
  });
  h.document.body.appendChild(toggleBtn);
  h.document.body.appendChild(panel);

  const report = JSON.parse(
    await h.timers.runUntilSettled(
      h.context.aiStudioApplyRunSettings({
        resolution: '2K',
        readyTimeoutMs: 1000,
        selectors: DEFAULT_SELECTORS,
      }),
    ),
  );
  assert.equal(report.panelFound, true);
  assert.equal(report.openedByScript, true);
  assert.equal(report.results.resolution.status, 'applied');
  assert.equal(toggleBtn.clickCount, 2); // Opened and restored closed in finally.
  assert.equal(panel.hidden, true);
});

test('6. ISSUE-12: resolution matchScore rejects 2048x1024 for 1K and accepts 1024x1024 / 2048x1024 / 1024x2048 accurately', async () => {
  async function trySelectResolution(optionLabels, target) {
    const h = createHarness();
    const sel = h.el('select', { class: 'resolution' }, optionLabels.map((l) => h.el('option', { value: l }, [l])));
    sel.options = sel.querySelectorAll('option');
    sel.selectedIndex = 0;
    sel._value = optionLabels[0];
    const panel = h.el('ms-run-settings', {}, [sel]);
    h.document.body.appendChild(panel);

    return JSON.parse(
      await h.timers.runUntilSettled(
        h.context.aiStudioApplyRunSettings({
          resolution: target,
          selectors: DEFAULT_SELECTORS,
        }),
      ),
    ).results.resolution;
  }

  assert.equal((await trySelectResolution(['default', '2048×1024'], '1K')).status, 'option_not_found');
  assert.equal((await trySelectResolution(['default', '1024x1024'], '1K')).status, 'applied');
  assert.equal((await trySelectResolution(['default', '2048×1024'], '2K')).status, 'applied');
  assert.equal((await trySelectResolution(['default', '1024x2048'], '2K')).status, 'applied');
  assert.equal((await trySelectResolution(['default', '1024x1024'], '2K')).status, 'option_not_found');
});

test('7. ISSUE-13: broadcast epoch abort, error-banner disabled button, baseline restore, and apply_run_settings deadline', async () => {
  // (a) Abort epoch cancels broadcast before submitting.
  {
    const h = createHarness();
    const prompt = h.el('textarea', { class: 'prompt' });
    const btn = h.el('button', { class: 'run-button' }, ['Run']);
    h.document.body.appendChild(prompt);
    h.document.body.appendChild(btn);

    await h.timers.runUntilSettled(
      h.context.aiStudioBroadcast({ autoSubmit: false, selectors: DEFAULT_SELECTORS }),
    );
    h.window.__aiStudioMultiAbortBroadcast(5);
    const report = JSON.parse(
      await h.timers.runUntilSettled(
        h.context.aiStudioBroadcast({
          prompt: 'should abort',
          autoSubmit: true,
          submitEpoch: 5,
          selectors: DEFAULT_SELECTORS,
        }),
      ),
    );
    assert.equal(report.submitted, false);
    assert.equal(report.submitMethod, 'aborted_epoch');
    assert.equal(btn.clickCount, 0);
  }

  // (b) Disabled button paired with an error banner is NOT treated as submitted, and restores baselineSrcs for non-batch.
  {
    const h = createHarness();
    const oldImg = h.el('img', { src: 'https://example.com/old.png' });
    const newImg = h.el('img', { src: 'https://example.com/pre-submit.png' });
    h.document.body.appendChild(oldImg);
    h.window.__aiStudioMultiBaselineSrcs = new Set(['https://example.com/old.png']);
    h.window.__aiStudioMultiCapturedSinceSubmit = 3;

    const prompt = h.el('textarea', { class: 'prompt' });
    const btn = h.el('button', { class: 'run-button' }, ['Run']);
    btn.addEventListener('click', () => {
      btn.disabled = true;
      h.document.body.appendChild(newImg);
      h.document.body.appendChild(
        h.el('div', { role: 'alert' }, ['Error: request failed']),
      );
    });
    h.document.body.appendChild(prompt);
    h.document.body.appendChild(btn);

    const report = JSON.parse(
      await h.timers.runUntilSettled(
        h.context.aiStudioBroadcast({
          prompt: 'hello',
          autoSubmit: true,
          isBatch: false,
          selectors: DEFAULT_SELECTORS,
        }),
      ),
    );
    assert.equal(report.submitted, false);
    assert.equal(report.submitMethod, 'click_no_effect');
    assert.equal(h.window.__aiStudioMultiLastSubmitAt, null);
    assert.deepEqual(Array.from(h.window.__aiStudioMultiBaselineSrcs), [
      'https://example.com/old.png',
    ]);
    assert.equal(h.window.__aiStudioMultiCapturedSinceSubmit, 3);
  }

  // (c) Batch submit does NOT restore baselineSrcs on failure.
  {
    const h = createHarness();
    const oldImg = h.el('img', { src: 'https://example.com/old.png' });
    const extraImg = h.el('img', { src: 'https://example.com/extra.png' });
    h.document.body.appendChild(oldImg);
    h.document.body.appendChild(extraImg);
    h.window.__aiStudioMultiBaselineSrcs = new Set(['https://example.com/old.png']);
    const prompt = h.el('textarea', { class: 'prompt' });
    const btn = h.el('button', { class: 'run-button' }, ['Run']);
    btn.addEventListener('click', () => {
      btn.disabled = true;
      h.document.body.appendChild(h.el('div', { role: 'alert' }, ['Error: failed']));
    });
    h.document.body.appendChild(prompt);
    h.document.body.appendChild(btn);

    const report = JSON.parse(
      await h.timers.runUntilSettled(
        h.context.aiStudioBroadcast({
          prompt: 'batch',
          autoSubmit: true,
          isBatch: true,
          selectors: DEFAULT_SELECTORS,
        }),
      ),
    );
    assert.equal(report.submitted, false);
    assert.equal(h.window.__aiStudioMultiBaselineSrcs.has('https://example.com/extra.png'), true);
  }

  // (d) apply_run_settings deadline finishes stuck call and unblocks queued call.
  {
    const h = createHarness();
    const emptyPanel = h.el('ms-run-settings');
    h.document.body.appendChild(emptyPanel);

    const firstPromise = h.context.aiStudioApplyRunSettings({
      resolution: '2K',
      readyTimeoutMs: 4000,
      totalTimeoutMs: 250,
      selectors: DEFAULT_SELECTORS,
    });
    const secondPromise = h.context.aiStudioApplyRunSettings({
      resolution: '2K',
      readyTimeoutMs: 1000,
      totalTimeoutMs: 2000,
      selectors: DEFAULT_SELECTORS,
    });

    const firstReport = JSON.parse(await h.timers.runUntilSettled(firstPromise));
    assert.equal(firstReport.error, 'timeout');

    // Add control before second call finishes its wait loop.
    const sel = h.el('select', { class: 'resolution' }, [
      h.el('option', { value: '1K' }, ['1K']),
      h.el('option', { value: '2K' }, ['2K']),
    ]);
    sel.options = sel.querySelectorAll('option');
    sel._value = '1K';
    emptyPanel.appendChild(sel);

    const secondReport = JSON.parse(await h.timers.runUntilSettled(secondPromise));
    assert.equal(secondReport.panelFound, true);
    assert.equal(secondReport.results.resolution.status, 'applied');
  }
});

test('8. ISSUE-14: broadcast reports partial fileInput.files length and dropDefaultPrevented', async () => {
  const twoFilesJson = JSON.stringify([
    { name: '1.png', mimeType: 'image/png', base64: Buffer.from('one').toString('base64') },
    { name: '2.png', mimeType: 'image/png', base64: Buffer.from('two').toString('base64') },
  ]);

  // Partial file input acceptance (accepts only 1 of 2 files).
  {
    const h = createHarness();
    const fileInput = h.el('input', { type: 'file' });
    fileInput._onFilesSet = (files) => Array.from(files).slice(0, 1);
    const dropZone = h.el('ms-prompt-input-wrapper');
    let dropFired = false;
    dropZone.addEventListener('drop', () => {
      dropFired = true;
    });
    h.document.body.appendChild(dropZone);
    dropZone.appendChild(fileInput);

    const report = JSON.parse(
      await h.timers.runUntilSettled(
        h.context.aiStudioBroadcast({
          filesJson: twoFilesJson,
          autoSubmit: false,
          selectors: DEFAULT_SELECTORS,
        }),
      ),
    );
    assert.equal(report.filesInjected, 1);
    assert.equal(report.filesPartial, true);
    assert.equal(dropFired, false);
  }

  // Empty file input falls back to drop; prevented -> filesInjected=2, dropDefaultPrevented=true.
  for (const preventDrop of [true, false]) {
    const h = createHarness();
    const fileInput = h.el('input', { type: 'file' });
    fileInput._onFilesSet = () => [];
    const dropZone = h.el('ms-prompt-input-wrapper');
    dropZone.addEventListener('drop', (e) => {
      if (preventDrop) e.preventDefault();
    });
    h.document.body.appendChild(dropZone);
    dropZone.appendChild(fileInput);

    const report = JSON.parse(
      await h.timers.runUntilSettled(
        h.context.aiStudioBroadcast({
          filesJson: twoFilesJson,
          autoSubmit: false,
          selectors: DEFAULT_SELECTORS,
        }),
      ),
    );
    assert.equal(report.dropDefaultPrevented, preventDrop);
    assert.equal(report.filesInjected, preventDrop ? 2 : 0);
    assert.equal(Boolean(report.filesUnverified), !preventDrop);
  }
});

test('9. ISSUE-15: __aiStudioImageSrcKey caches unchanged src via WeakMap and baselineSrcs stores compact keys', async () => {
  const h = createHarness();
  const longSrc1 = 'data:image/png;base64,' + 'A'.repeat(1000) + 'END1';
  const longSrc2 = 'data:image/png;base64,' + 'A'.repeat(1000) + 'END2';
  const img = h.el('img', { src: longSrc1 });
  h.document.body.appendChild(img);

  const key1 = h.context.__aiStudioImageSrcKey(img);
  assert.ok(key1.length < 200);
  assert.ok(h.window.__aiStudioMultiSrcHashCache instanceof WeakMap);
  const entry1 = h.window.__aiStudioMultiSrcHashCache.get(img);
  assert.equal(h.context.__aiStudioImageSrcKey(img), key1);
  assert.equal(h.window.__aiStudioMultiSrcHashCache.get(img), entry1);

  img.src = longSrc2;
  const key2 = h.context.__aiStudioImageSrcKey(img);
  assert.notEqual(key2, key1);
  assert.notEqual(h.window.__aiStudioMultiSrcHashCache.get(img), entry1);

  const prompt = h.el('textarea', { class: 'prompt' });
  const btn = h.el('button', { class: 'run-button' }, ['Run']);
  btn.addEventListener('click', () => {
    prompt.value = '';
  });
  h.document.body.appendChild(prompt);
  h.document.body.appendChild(btn);

  await h.timers.runUntilSettled(
    h.context.aiStudioBroadcast({
      prompt: 'go',
      autoSubmit: true,
      selectors: DEFAULT_SELECTORS,
    }),
  );
  const storedKeys = Array.from(h.window.__aiStudioMultiBaselineSrcs);
  assert.equal(storedKeys.length, 1);
  assert.equal(storedKeys[0], key2);
  assert.ok(storedKeys[0].length < 200);
});

test('10. ISSUE-16: prunePendingLoads detaches listeners, stopObserver disconnects, and debounce maxWait fires under churn', async () => {
  // (a) Detached pending <img> load event does not trigger auto-scan after prunePendingLoads.
  {
    const h = createHarness();
    const img = h.el('img', {
      src: 'https://cdn.example.com/pending.png',
      complete: false,
      naturalWidth: 0,
      naturalHeight: 0,
    });
    h.document.body.appendChild(img);
    h.context.aiStudioInstallImageObserver({
      paneIndex: 0,
      minDim: 64,
      selectors: ['img'],
      autoCaptureEnabled: true,
      settleMs: 600,
    });

    const scanPromise = h.window.__aiStudioMultiManualScan();
    await h.timers.runUntilSettled(scanPromise);
    assert.equal(img.listenerCount('load'), 1);
    assert.equal(img.listenerCount('error'), 1);

    let autoScanCalls = 0;
    h.window.__aiStudioMultiAutoScan = () => {
      autoScanCalls++;
    };
    img.remove();
    h.window.__aiStudioMultiGetCaptureStatus();
    assert.equal(img.listenerCount('load'), 0);
    assert.equal(img.listenerCount('error'), 0);

    img.dispatchEvent(new FakeEvent('load'));
    await h.timers.flushMicrotasks();
    assert.equal(autoScanCalls, 0);

    // (b) __aiStudioMultiStopObserver disconnects observer and clears state.
    const observer = h.observers[0];
    assert.equal(observer.disconnected, false);
    h.window.__aiStudioMultiStopObserver();
    assert.equal(observer.disconnected, true);
    assert.equal(h.window.__aiStudioMultiObserver, null);
    assert.equal(h.window.__aiStudioMultiObserverInstalled, false);
  }

  // (c) Debounce maxWait (2500ms) fires even when relevant mutations arrive every 300ms.
  {
    const h = createHarness();
    h.context.aiStudioInstallImageObserver({
      paneIndex: 0,
      minDim: 64,
      selectors: ['img'],
      autoCaptureEnabled: true,
    });
    let scanCount = 0;
    h.window.__aiStudioMultiAutoScan = () => {
      scanCount++;
    };
    const imgMutation = [{ type: 'attributes', target: { tagName: 'IMG' } }];
    for (let t = 0; t < 10; t++) {
      h.observers[0].trigger(imgMutation);
      await h.timers.advance(300);
    }
    assert.ok(scanCount >= 1, `expected maxWait to trigger auto-scan, got ${scanCount}`);
  }
});

test('11. ISSUE-17: 50.5MB data URL and Dart permanent rejection exhaust retries immediately', async () => {
  // (a) 50.5MB decoded payload encoded as data URL (> MAX_IMAGE_BASE64_LENGTH).
  {
    const h = createHarness();
    const b64Len = Math.ceil((50.5 * 1024 * 1024 * 4) / 3);
    const img = h.el('img', {
      src: 'data:image/png;base64,' + 'A'.repeat(b64Len),
      complete: true,
      naturalWidth: 512,
      naturalHeight: 512,
    });
    h.document.body.appendChild(img);
    h.context.aiStudioInstallImageObserver({
      paneIndex: 0,
      minDim: 64,
      selectors: ['img'],
      autoCaptureEnabled: true,
      settleMs: 600,
    });
    const sent = await h.timers.runUntilSettled(h.window.__aiStudioMultiAutoScan());
    assert.equal(sent, 0);
    assert.equal(h.callHandlerCalls.length, 0);
    assert.equal(h.window.__aiStudioMultiRetryTimer ?? null, null);
    assert.equal(h.window.__aiStudioMultiRetryCounts.get(h.context.__aiStudioImageSrcKey(img)), 4);
  }

  // (b) Dart { ok: false, permanent: true } triggers immediate exhaustion without retry.
  {
    const h = createHarness({
      callHandlerImpl: async () => ({ ok: false, permanent: true }),
    });
    const img = h.el('img', {
      src: 'data:image/png;base64,iVBORw0KGgo=',
      complete: true,
      naturalWidth: 512,
      naturalHeight: 512,
    });
    h.document.body.appendChild(img);
    h.context.aiStudioInstallImageObserver({
      paneIndex: 0,
      minDim: 64,
      selectors: ['img'],
      autoCaptureEnabled: true,
      settleMs: 600,
    });
    const sent1 = await h.timers.runUntilSettled(h.window.__aiStudioMultiAutoScan());
    assert.equal(sent1, 0);
    assert.equal(h.callHandlerCalls.length, 1);
    assert.equal(h.window.__aiStudioMultiRetryTimer ?? null, null);

    const sent2 = await h.timers.runUntilSettled(h.window.__aiStudioMultiAutoScan());
    assert.equal(sent2, 0);
    assert.equal(h.callHandlerCalls.length, 1);
  }
});

test('12. ISSUE-18: 600-char RESOURCE_EXHAUSTED detected; ID/dimension 429 ignored; HTTP 429 flagged', () => {
  const h = createHarness();
  const alert = h.el('div', { role: 'alert' });
  h.document.body.appendChild(alert);

  alert.textContent = 'Error: ' + 'x'.repeat(550) + ' RESOURCE_EXHAUSTED please wait';
  let status = JSON.parse(h.context.aiStudioCheckPaneStatus({ generatedImageSelectors: ['img'] }));
  assert.equal(status.rateLimited, true);
  assert.ok(status.errorText.includes('RESOURCE_EXHAUSTED'));

  alert.textContent = 'Error id 123-429-999';
  status = JSON.parse(h.context.aiStudioCheckPaneStatus({ generatedImageSelectors: ['img'] }));
  assert.equal(status.rateLimited, false);
  assert.equal(status.errorText, 'Error id 123-429-999');

  alert.textContent = '429x429';
  status = JSON.parse(h.context.aiStudioCheckPaneStatus({ generatedImageSelectors: ['img'] }));
  assert.equal(status.rateLimited, false);

  alert.textContent = 'HTTP 429 Too Many Requests';
  status = JSON.parse(h.context.aiStudioCheckPaneStatus({ generatedImageSelectors: ['img'] }));
  assert.equal(status.rateLimited, true);
});

test('13. ISSUE-19: unwraps wrapper control, checks aria-checked, reports apply_unverified, and dismisses overlay before closing panel on error', async () => {
  // (a) Wrapper control + aria-checked updates to true -> applied.
  {
    const h = createHarness();
    const minItem = h.el('button', { role: 'radio', 'aria-checked': 'false' }, ['Minimal']);
    const highItem = h.el('button', { role: 'radio', 'aria-checked': 'true' }, ['High']);
    minItem.addEventListener('click', () => {
      highItem.setAttribute('aria-checked', 'false');
      minItem.setAttribute('aria-checked', 'true');
    });
    const group = h.el('div', { role: 'radiogroup' }, [minItem, highItem]);
    const wrapper = h.el('div', { class: 'thinking-wrapper' }, [group]);
    h.document.body.appendChild(h.el('ms-run-settings', {}, [wrapper]));

    const report = JSON.parse(
      await h.timers.runUntilSettled(
        h.context.aiStudioApplyRunSettings({
          thinkingLevel: 'minimal',
          selectors: DEFAULT_SELECTORS,
        }),
      ),
    );
    assert.equal(report.results.thinkingLevel.status, 'applied');
  }

  // (b) aria-checked never changes -> apply_unverified.
  {
    const h = createHarness();
    const minItem = h.el('button', { role: 'radio', 'aria-checked': 'false' }, ['Minimal']);
    const group = h.el('div', { role: 'radiogroup' }, [minItem]);
    const wrapper = h.el('div', { class: 'thinking-wrapper' }, [group]);
    h.document.body.appendChild(h.el('ms-run-settings', {}, [wrapper]));

    const report = JSON.parse(
      await h.timers.runUntilSettled(
        h.context.aiStudioApplyRunSettings({
          thinkingLevel: 'minimal',
          selectors: DEFAULT_SELECTORS,
        }),
      ),
    );
    assert.equal(report.results.thinkingLevel.status, 'apply_unverified');
  }

  // (c) On error, dismissOverlay runs BEFORE restorePanelClosed.
  {
    const h = createHarness();
    const events = [];
    const panel = h.el('ms-run-settings', { hidden: true });
    const badSelect = h.el('select', { class: 'resolution' }, [
      h.el('option', { value: '1K' }, ['1K']),
      h.el('option', { value: '2K' }, ['2K']),
    ]);
    badSelect.options = badSelect.querySelectorAll('option');
    badSelect._value = '1K';
    badSelect.dispatchEvent = () => {
      throw new Error('boom during apply');
    };
    panel.appendChild(badSelect);

    const toggleBtn = h.el('button', {
      class: 'run-settings-toggle',
      'aria-expanded': 'false',
    });
    toggleBtn.addEventListener('click', () => {
      if (panel.hidden) {
        events.push('open_panel');
        panel.hidden = false;
      } else {
        events.push('restore_panel_closed');
        panel.hidden = true;
      }
    });
    h.document.addEventListener('keydown', (e) => {
      if (e.key === 'Escape') events.push('dismiss_overlay_escape');
    });
    h.document.body.appendChild(toggleBtn);
    h.document.body.appendChild(panel);

    const report = JSON.parse(
      await h.timers.runUntilSettled(
        h.context.aiStudioApplyRunSettings({
          resolution: '2K',
          readyTimeoutMs: 1000,
          selectors: DEFAULT_SELECTORS,
        }),
      ),
    );
    assert.ok(report.error.includes('boom during apply'));
    assert.deepEqual(events, [
      'open_panel',
      'dismiss_overlay_escape',
      'restore_panel_closed',
    ]);
  }
});

test('14. ISSUE-21: trailing user turn returns null, thinking minimal rejects low/低, fetch credentials scoped by origin, null cfg safe', async () => {
  // (a) __aiStudioFindTargetTurn returns null when trailing turn is a user turn.
  {
    const h = createHarness();
    const modelTurn = h.el('ms-chat-turn', { 'data-turn-role': 'model' });
    const userTurn = h.el('ms-chat-turn', { 'data-turn-role': 'user' });
    h.document.body.appendChild(modelTurn);
    h.document.body.appendChild(userTurn);
    assert.equal(h.context.__aiStudioFindTargetTurn(h.document), null);

    userTurn.remove();
    assert.equal(h.context.__aiStudioFindTargetTurn(h.document), modelTurn);

    const userTurnNested = h.el('ms-chat-turn', {}, [h.el('ms-user-query')]);
    h.document.body.appendChild(userTurnNested);
    assert.equal(h.context.__aiStudioFindTargetTurn(h.document), null);
  }

  // (b) thinking: 'minimal' does not match 'low' or '低'.
  {
    const h = createHarness();
    const sel = h.el('select', { class: 'thinking' }, [
      h.el('option', { value: 'none' }, ['Default']),
      h.el('option', { value: 'low' }, ['Low']),
      h.el('option', { value: 'ja-low' }, ['低']),
    ]);
    sel.options = sel.querySelectorAll('option');
    sel._value = 'none';
    h.document.body.appendChild(h.el('ms-run-settings', {}, [sel]));

    const report = JSON.parse(
      await h.timers.runUntilSettled(
        h.context.aiStudioApplyRunSettings({
          thinkingLevel: 'minimal',
          selectors: DEFAULT_SELECTORS,
        }),
      ),
    );
    assert.equal(report.results.thinkingLevel.status, 'option_not_found');
  }

  // (c) shouldIncludeCredentials omits credentials for non-Google external origins.
  {
    const h = createHarness({
      fetchImpl: async () => ({
        ok: true,
        status: 200,
        blob: async () => new FakeBlob([Buffer.from([0x89, 0x50, 0x4e, 0x47])], { type: 'image/png' }),
      }),
    });
    const imgs = [
      'https://cdn.example.com/a.png',
      'https://lh3.googleusercontent.com/b.png',
      'https://aistudio.google.com/c.png',
      'blob:https://aistudio.google.com/1234',
    ].map((src) => h.el('img', { src, complete: true, naturalWidth: 512, naturalHeight: 512 }));
    imgs.forEach((img) => h.document.body.appendChild(img));

    h.context.aiStudioInstallImageObserver({
      paneIndex: 0,
      minDim: 64,
      selectors: ['img'],
      autoCaptureEnabled: false,
    });
    await h.timers.runUntilSettled(h.window.__aiStudioMultiManualScan());

    const byUrl = new Map(h.fetchCalls.map((c) => [c.url, c.opts]));
    assert.equal(byUrl.get('https://cdn.example.com/a.png').credentials, 'omit');
    assert.equal(byUrl.get('https://lh3.googleusercontent.com/b.png').credentials, 'include');
    assert.equal(byUrl.get('https://aistudio.google.com/c.png').credentials, 'include');
    assert.equal(byUrl.get('blob:https://aistudio.google.com/1234').credentials, undefined);
  }

  // (d) pane_status_check.js handles null/undefined cfg safely.
  {
    const h = createHarness();
    const resNull = JSON.parse(h.context.aiStudioCheckPaneStatus(null));
    const resUndef = JSON.parse(h.context.aiStudioCheckPaneStatus(undefined));
    assert.equal(resNull.isGenerating, false);
    assert.equal(resNull.imageCount, 0);
    assert.equal(resUndef.isGenerating, false);
    assert.equal(resUndef.imageCount, 0);
  }
});

test('15. Batch 4: visually hidden check, trailing user turn isolation, untyped blob sniffing, scheme/credentials guard, nonce privacy, observer disable, coalescing, and full-width Japanese match', async () => {
  // (a) isVisible rejects .cdk-visually-hidden even when viewport is visible.
  {
    const h = createHarness();
    h.document.documentElement.clientWidth = 1280;
    h.document.documentElement.clientHeight = 720;
    const announcer = h.el('div', {
      class: 'cdk-live-announcer-element cdk-visually-hidden',
      role: 'alert',
      textContent: 'rate limit exceeded 429',
      rect: { width: 1, height: 1 },
    });
    h.document.body.appendChild(announcer);
    assert.equal(h.context.isVisible(announcer), false);
    assert.equal(h.context.__aiStudioScanErrorBanners(h.document).rateLimited, false);
  }

  // (b) collectAutoCandidates returns [] when turns exist and trailing turn is a user turn.
  {
    const h = createHarness();
    const modelTurn = h.el('ms-chat-turn');
    modelTurn.appendChild(h.el('img', {
      src: 'blob:https://aistudio.google.com/old-model-img',
      complete: true,
      naturalWidth: 512,
      naturalHeight: 512,
    }));
    const userTurn = h.el('ms-chat-turn', { 'data-author': 'user' });
    userTurn.appendChild(h.el('img', {
      src: 'blob:https://aistudio.google.com/user-ref-img',
      complete: true,
      naturalWidth: 512,
      naturalHeight: 512,
    }));
    h.document.body.appendChild(modelTurn);
    h.document.body.appendChild(userTurn);

    h.context.aiStudioInstallImageObserver({
      paneIndex: 0,
      minDim: 64,
      selectors: ['img'],
      autoCaptureEnabled: false,
    });
    // Observer must not stay installed when autoCaptureEnabled is false.
    assert.equal(h.window.__aiStudioMultiObserverInstalled, false);

    // Status check with trailing user turn must not report old images as uncaptured auto candidates.
    const capStatus = h.window.__aiStudioMultiGetCaptureStatus();
    assert.equal(capStatus.uncapturedCount, 0);
  }

  // (c) captureNonce is kept out of window.__aiStudioMultiConfig and sent in onImageCaptured payload.
  //     Non-HTTPS google host gets omitted/rejected by scheme allowlist.
  {
    const h = createHarness({
      fetchImpl: async () => ({
        ok: true,
        status: 200,
        headers: { get: () => 'image/png' },
        blob: async () => new FakeBlob([Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])], { type: 'image/png' }),
      }),
    });
    const okImg = h.el('img', {
      src: 'https://aistudio.google.com/ok.png',
      complete: true,
      naturalWidth: 512,
      naturalHeight: 512,
    });
    const httpLoopbackImg = h.el('img', {
      src: 'http://127.0.0.1:9999/secret.png',
      complete: true,
      naturalWidth: 512,
      naturalHeight: 512,
    });
    // Duplicate img element with identical src must only be captured once.
    const dupImg = h.el('img', {
      src: 'https://aistudio.google.com/ok.png',
      complete: true,
      naturalWidth: 0,
      naturalHeight: 0,
    });
    h.document.body.appendChild(okImg);
    h.document.body.appendChild(httpLoopbackImg);
    h.document.body.appendChild(dupImg);

    h.context.aiStudioInstallImageObserver({
      paneIndex: 0,
      minDim: 0,
      selectors: ['img'],
      autoCaptureEnabled: false,
      captureNonce: 'secret-nonce-123',
    });
    assert.equal(h.window.__aiStudioMultiConfig.captureNonce, undefined);
    await h.timers.runUntilSettled(h.window.__aiStudioMultiManualScan());
    const sentPayloads = h.callHandlerCalls.filter((c) => c.name === 'onImageCaptured').map((c) => c.payload);
    assert.equal(sentPayloads.length, 1);
    assert.equal(sentPayloads[0].nonce, 'secret-nonce-123');
    assert.equal(h.fetchCalls.length, 1);
    assert.equal(h.fetchCalls[0].url, 'https://aistudio.google.com/ok.png');
  }

  // (d) apply_run_settings.js dismissOverlay does not dispatch Escape when no overlay is open,
  //     and full-width Japanese punctuation matches thinking option cleanly.
  {
    let escapeDispatched = 0;
    const h = createHarness();
    const origDispatch = h.document.dispatchEvent.bind(h.document);
    h.document.dispatchEvent = (ev) => {
      if (ev && ev.key === 'Escape') escapeDispatched++;
      return origDispatch(ev);
    };
    const panel = h.el('ms-run-settings');
    const combo = h.el('mat-select', { role: 'combobox', 'aria-label': 'Thinking level' });
    const valueEl = h.el('span', { class: 'mat-mdc-select-value-text', textContent: '最小（最速）' });
    combo.appendChild(valueEl);
    panel.appendChild(combo);
    h.document.body.appendChild(panel);

    const report = JSON.parse(
      await h.timers.runUntilSettled(
        h.context.aiStudioApplyRunSettings({
          thinkingLevel: 'minimal',
          selectors: DEFAULT_SELECTORS,
        }),
      ),
    );
    assert.equal(report.results.thinkingLevel.status, 'already_set');
    assert.equal(escapeDispatched, 0);
  }
});

test('16. ISSUE-04: re-installing image observer preserves captureNonce across manual and auto scans without exposing nonce on window', async () => {
  const pngBytes = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  const makeFetch = () => async () => ({
    ok: true,
    status: 200,
    headers: { get: () => 'image/png' },
    blob: async () => new FakeBlob([pngBytes], { type: 'image/png' }),
  });
  const assertNoNonceLeaked = (win, nonce) => {
    for (const key of Object.keys(win)) {
      if (win[key] === nonce) {
        assert.fail(`window.${key} leaked raw captureNonce`);
      }
    }
    assert.equal(win.__aiStudioMultiConfig?.captureNonce, undefined);
  };

  // (a) Install with nonce-1 (auto ON), re-install without captureNonce, verify manual & auto still send nonce-1.
  {
    const h = createHarness({ fetchImpl: makeFetch() });
    h.document.body.appendChild(h.el('img', {
      src: 'https://aistudio.google.com/img1.png',
      complete: true,
      naturalWidth: 512,
      naturalHeight: 512,
    }));
    h.context.aiStudioInstallImageObserver({
      paneIndex: 0,
      minDim: 0,
      selectors: ['img'],
      autoCaptureEnabled: true,
      captureNonce: 'nonce-1',
    });
    // Simulate legacy re-install without captureNonce (previously overwrote scan closures with null).
    h.context.aiStudioInstallImageObserver({
      paneIndex: 0,
      minDim: 0,
      selectors: ['img'],
      autoCaptureEnabled: true,
    });
    assertNoNonceLeaked(h.window, 'nonce-1');

    await h.timers.runUntilSettled(h.window.__aiStudioMultiManualScan());
    h.document.body.appendChild(h.el('img', {
      src: 'https://aistudio.google.com/img2.png',
      complete: true,
      naturalWidth: 512,
      naturalHeight: 512,
    }));
    await h.timers.runUntilSettled(h.window.__aiStudioMultiAutoScan());

    const payloads = h.callHandlerCalls.filter((c) => c.name === 'onImageCaptured').map((c) => c.payload);
    assert.equal(payloads.length, 2);
    assert.equal(payloads[0].source, 'manual');
    assert.equal(payloads[0].nonce, 'nonce-1');
    assert.equal(payloads[1].source, 'auto');
    assert.equal(payloads[1].nonce, 'nonce-1');
  }

  // (b) Re-install with nonce-2 rotates nonce for both manual & auto scans.
  {
    const h = createHarness({ fetchImpl: makeFetch() });
    h.document.body.appendChild(h.el('img', {
      src: 'https://aistudio.google.com/rot1.png',
      complete: true,
      naturalWidth: 512,
      naturalHeight: 512,
    }));
    h.context.aiStudioInstallImageObserver({
      paneIndex: 0,
      minDim: 0,
      selectors: ['img'],
      autoCaptureEnabled: true,
      captureNonce: 'nonce-1',
    });
    h.context.aiStudioInstallImageObserver({
      paneIndex: 0,
      minDim: 0,
      selectors: ['img'],
      autoCaptureEnabled: true,
      captureNonce: 'nonce-2',
    });
    assertNoNonceLeaked(h.window, 'nonce-2');

    await h.timers.runUntilSettled(h.window.__aiStudioMultiManualScan());
    h.document.body.appendChild(h.el('img', {
      src: 'https://aistudio.google.com/rot2.png',
      complete: true,
      naturalWidth: 512,
      naturalHeight: 512,
    }));
    await h.timers.runUntilSettled(h.window.__aiStudioMultiAutoScan());

    const payloads = h.callHandlerCalls.filter((c) => c.name === 'onImageCaptured').map((c) => c.payload);
    assert.equal(payloads.length, 2);
    assert.equal(payloads[0].nonce, 'nonce-2');
    assert.equal(payloads[1].nonce, 'nonce-2');
  }

  // (c) Install without nonce first (auto OFF), then re-install with nonce-3 (auto ON) attaches observer and emits nonce-3.
  {
    const h = createHarness({ fetchImpl: makeFetch() });
    h.context.aiStudioInstallImageObserver({
      paneIndex: 0,
      minDim: 0,
      selectors: ['img'],
      autoCaptureEnabled: false,
    });
    assert.equal(Boolean(h.window.__aiStudioMultiObserverInstalled), false);

    h.context.aiStudioInstallImageObserver({
      paneIndex: 0,
      minDim: 0,
      selectors: ['img'],
      autoCaptureEnabled: true,
      captureNonce: 'nonce-3',
    });
    assert.equal(Boolean(h.window.__aiStudioMultiObserverInstalled), true);
    assertNoNonceLeaked(h.window, 'nonce-3');

    h.document.body.appendChild(h.el('img', {
      src: 'https://aistudio.google.com/late1.png',
      complete: true,
      naturalWidth: 512,
      naturalHeight: 512,
    }));
    await h.timers.runUntilSettled(h.window.__aiStudioMultiManualScan());
    h.document.body.appendChild(h.el('img', {
      src: 'https://aistudio.google.com/late2.png',
      complete: true,
      naturalWidth: 512,
      naturalHeight: 512,
    }));
    await h.timers.runUntilSettled(h.window.__aiStudioMultiAutoScan());

    const payloads = h.callHandlerCalls.filter((c) => c.name === 'onImageCaptured').map((c) => c.payload);
    assert.equal(payloads.length, 2);
    assert.equal(payloads[0].nonce, 'nonce-3');
    assert.equal(payloads[1].nonce, 'nonce-3');
  }
});
