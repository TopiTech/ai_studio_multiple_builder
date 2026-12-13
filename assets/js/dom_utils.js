function __aiStudioIsViewportHidden() {
  const docEl = document.documentElement;
  return Boolean(docEl && (docEl.clientWidth === 0 || docEl.clientHeight === 0));
}

function isVisible(el) {
  if (!el || !el.isConnected) return false;
  if (el.hidden) return false;
  const style = window.getComputedStyle(el);
  if (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') {
    return false;
  }
  if (__aiStudioIsViewportHidden()) {
    let cur = el.parentElement;
    while (cur && cur !== document.body && cur !== document.documentElement) {
      if (cur.hidden) return false;
      const parentStyle = window.getComputedStyle(cur);
      if (
        parentStyle.display === 'none' ||
        parentStyle.visibility === 'hidden' ||
        parentStyle.opacity === '0'
      ) {
        return false;
      }
      cur = cur.parentElement;
    }
    return true;
  }
  const rect = el.getBoundingClientRect();
  return rect.width > 0 && rect.height > 0;
}
