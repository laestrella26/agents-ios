import Foundation

// MARK: - Page scripts for the browser host
// The Mac (apps/electron/src/main/browser-cdp.ts) drives its pages over the Chrome DevTools Protocol:
// Accessibility.getFullAXTree for snapshots, backend node ids for refs, trusted Input.dispatch* events.
// WKWebView has none of that, so the same logic runs as page JavaScript:
//  - the snapshot walks the DOM, computes role/name/value/states the way Chrome's AX tree reports them,
//    and keeps the same filter (INTERACTIVE_ROLES, CONTENT_ROLES with a name, anything with a value,
//    500-node cap, focusable fallback when nothing qualifies) and the same "@eN" refs, stable per element;
//  - clicks are the Mac's DOM-event fallback (SCRIPT_CLICK_FN), since there is no trusted input here;
//  - fill, select and the popup helpers are the Mac's page functions, called directly.
// The library runs in its own content world (the page can't see or spoof it) and is cached on window.

enum BrowserJS {
    /// Prefix for every callAsyncJavaScript body: defines `H`.
    static let lib = #"""
const H = window.__craftAH || (window.__craftAH = (() => {
  const INTERACTIVE_ROLES = new Set(['button', 'link', 'textbox', 'searchbox', 'combobox',
    'checkbox', 'radio', 'switch', 'slider', 'spinbutton',
    'tab', 'menuitem', 'menuitemcheckbox', 'menuitemradio',
    'option', 'treeitem', 'row', 'cell', 'columnheader',
    'rowheader', 'gridcell'])
  const CONTENT_ROLES = new Set(['heading', 'img', 'table', 'list', 'listitem',
    'paragraph', 'blockquote', 'article', 'main',
    'navigation', 'complementary', 'contentinfo', 'banner',
    'form', 'region', 'alert', 'dialog', 'alertdialog',
    'status', 'progressbar', 'meter', 'timer'])
  const MAX_AX_SNAPSHOT_NODES = 500
  const FALLBACK_EXCLUDED_ROLES = new Set(['none', 'generic', 'rootwebarea', 'webarea'])
  const NAME_FROM_CONTENT = new Set(['button', 'link', 'heading', 'cell', 'gridcell', 'columnheader', 'rowheader',
    'option', 'tab', 'menuitem', 'menuitemcheckbox', 'menuitemradio', 'treeitem', 'checkbox', 'radio', 'switch',
    'row', 'tooltip', 'term'])
  const SKIP_TAGS = new Set(['script', 'style', 'noscript', 'template', 'head', 'meta', 'link', 'title', 'base'])
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms))

  // PAGE_HELPERS (browser-cdp.ts:172)
  const elementOf = (node) => node && node.nodeType === 1 ? node : node && node.parentElement
  const isVisible = (el) => {
    if (!el || !el.isConnected) return false
    const style = getComputedStyle(el)
    if (style.display === 'none' || style.visibility === 'hidden') return false
    const rect = el.getBoundingClientRect()
    return rect.width > 0 && rect.height > 0
  }
  const normalize = (text) => String(text ?? '').replace(/\s+/g, ' ').trim().toLowerCase()
  const norm = (text) => String(text ?? '').replace(/\s+/g, ' ').trim()
  const POPUPS = '[role="listbox"], [role="menu"], [cmdk-list]'
  const ITEMS = '[role="option"], [role="menuitem"], [role="menuitemradio"], [role="menuitemcheckbox"], [cmdk-item], option'
  const RECEIVERS = 'a[href], button, input, select, textarea, label, summary, [tabindex]:not([tabindex="-1"]), [role="button"], [role="link"], [role="tab"], [role="option"], [role="menuitem"], [role="menuitemradio"], [role="menuitemcheckbox"], [role="checkbox"], [role="radio"], [role="switch"], [role="treeitem"]'

  // Refs: stable per element across snapshots (backendNodeRefMap); only the latest snapshot resolves (refMap).
  let counter = 0
  const refByEl = new WeakMap()
  let current = new Map()
  let details = new Map()
  const allocateRef = (el) => {
    const existing = refByEl.get(el)
    if (existing) return existing
    counter += 1
    const ref = '@e' + counter
    refByEl.set(el, ref)
    return ref
  }

  // ---- Roles, names, values: what Chrome's AX tree reports for common markup ----
  const landmarkScoped = (el) => !!el.parentElement && !!el.parentElement.closest('article, aside, main, nav, section')
  function implicitRole(el) {
    const tag = el.localName
    if (el.isContentEditable && !(el.parentElement && el.parentElement.isContentEditable)) return 'textbox'
    switch (tag) {
      case 'a': case 'area': return el.hasAttribute('href') ? 'link' : 'generic'
      case 'button': case 'summary': return 'button'
      case 'input': {
        const t = (el.getAttribute('type') || 'text').toLowerCase()
        if (t === 'hidden') return 'none'
        if (t === 'button' || t === 'submit' || t === 'reset' || t === 'image' || t === 'file' || t === 'color') return 'button'
        if (t === 'checkbox') return 'checkbox'
        if (t === 'radio') return 'radio'
        if (t === 'range') return 'slider'
        if (t === 'number') return 'spinbutton'
        if (t === 'search') return el.hasAttribute('list') ? 'combobox' : 'searchbox'
        return el.hasAttribute('list') ? 'combobox' : 'textbox'
      }
      case 'textarea': return 'textbox'
      case 'select': return (el.multiple || el.size > 1) ? 'listbox' : 'combobox'
      case 'option': return 'option'
      case 'h1': case 'h2': case 'h3': case 'h4': case 'h5': case 'h6': return 'heading'
      case 'img': return el.getAttribute('alt') === '' ? 'none' : 'img'
      case 'svg': return (el.getAttribute('aria-label') || el.querySelector(':scope > title')) ? 'img' : 'none'
      case 'table': return 'table'
      case 'tr': return 'row'
      case 'td': return 'cell'
      case 'th': return el.getAttribute('scope') === 'row' ? 'rowheader' : 'columnheader'
      case 'ul': case 'ol': case 'menu': return 'list'
      case 'li': return 'listitem'
      case 'dt': return 'term'
      case 'p': return 'paragraph'
      case 'blockquote': return 'blockquote'
      case 'article': return 'article'
      case 'main': return 'main'
      case 'nav': return 'navigation'
      case 'aside': return 'complementary'
      case 'footer': return landmarkScoped(el) ? 'generic' : 'contentinfo'
      case 'header': return landmarkScoped(el) ? 'generic' : 'banner'
      case 'form': return 'form'
      case 'section': return 'region'
      case 'dialog': return 'dialog'
      case 'progress': return 'progressbar'
      case 'meter': return 'meter'
      case 'output': return 'status'
      default: return 'generic'
    }
  }
  function roleOf(el) {
    const explicit = (el.getAttribute('role') || '').trim().split(/\s+/)[0].toLowerCase()
    if (explicit) return explicit === 'presentation' ? 'none' : explicit
    return implicitRole(el)
  }
  function textOf(el, budget = { left: 2000 }) {
    let out = ''
    for (const n of el.childNodes) {
      if (budget.left <= 0) break
      if (n.nodeType === 3) { out += n.textContent; budget.left -= n.textContent.length; continue }
      if (n.nodeType !== 1 || SKIP_TAGS.has(n.localName)) continue
      if (n.getAttribute('aria-hidden') === 'true') continue
      const st = getComputedStyle(n)
      if (st.display === 'none' || st.visibility === 'hidden') continue
      const label = n.getAttribute('aria-label')
      if (label && label.trim()) { out += ' ' + label + ' '; continue }
      if (n.localName === 'img') { out += ' ' + (n.getAttribute('alt') || '') + ' '; continue }
      if (n.localName === 'input' && /^(button|submit|reset)$/i.test(n.type)) { out += ' ' + n.value + ' '; continue }
      const block = st.display !== 'inline' && st.display !== 'contents'
      out += (block ? ' ' : '') + textOf(n, budget) + (block ? ' ' : '')
    }
    if (el.shadowRoot) out += ' ' + textOf(el.shadowRoot, budget)
    return out
  }
  const byIds = (ids) => ids.split(/\s+/).map((id) => document.getElementById(id)).filter(Boolean)
  function nameOf(el, role) {
    const labelledBy = el.getAttribute('aria-labelledby')
    if (labelledBy) {
      const t = norm(byIds(labelledBy).map((e) => e.getAttribute('aria-label') || textOf(e)).join(' '))
      if (t) return t
    }
    const aria = norm(el.getAttribute('aria-label'))
    if (aria) return aria
    const tag = el.localName
    if (tag === 'input' || tag === 'textarea' || tag === 'select') {
      const t = (el.type || '').toLowerCase()
      if (t === 'submit' || t === 'reset' || t === 'button') return norm(el.value || (t === 'submit' ? 'Submit' : t === 'reset' ? 'Reset' : ''))
      if (t === 'image') return norm(el.alt || el.value || 'Submit')
      const labels = el.labels ? norm(Array.from(el.labels).map((l) => textOf(l)).join(' ')) : ''
      if (labels) return labels
      return norm(el.getAttribute('title')) || norm(el.getAttribute('placeholder'))
    }
    if (tag === 'img' || tag === 'area') { const alt = norm(el.getAttribute('alt')); if (alt) return alt }
    if (tag === 'svg') { const t = el.querySelector(':scope > title'); if (t) return norm(t.textContent) }
    if (tag === 'fieldset') { const l = el.querySelector(':scope > legend'); if (l) return norm(textOf(l)) }
    if (tag === 'table') { const c = el.querySelector(':scope > caption'); if (c) return norm(textOf(c)) }
    if (tag === 'figure') { const c = el.querySelector(':scope > figcaption'); if (c) return norm(textOf(c)) }
    if (NAME_FROM_CONTENT.has(role)) { const t = norm(textOf(el)); if (t) return t }
    return norm(el.getAttribute('title'))
  }
  function valueOf(el, role) {
    const tag = el.localName
    if (tag === 'input') {
      const t = (el.type || '').toLowerCase()
      if (/^(checkbox|radio|button|submit|reset|image|hidden|file)$/.test(t)) return undefined
      if (t === 'password') return el.value ? '•'.repeat(el.value.length) : undefined
      return el.value || undefined
    }
    if (tag === 'textarea') return el.value || undefined
    if (tag === 'select' && !el.multiple) { const o = el.options[el.selectedIndex]; return o ? norm(o.label || o.textContent) || undefined : undefined }
    if (role === 'textbox' && el.isContentEditable) return norm(el.innerText) || undefined
    const vt = el.getAttribute('aria-valuetext') || el.getAttribute('aria-valuenow')
    if (vt) return vt
    if (tag === 'progress' || tag === 'meter') return String(el.value)
    return undefined
  }
  const isDisabled = (el) => el.getAttribute('aria-disabled') === 'true' || (typeof el.matches === 'function' && el.matches(':disabled'))
  const isChecked = (el) => el.checked === true || el.getAttribute('aria-checked') === 'true' || el.getAttribute('aria-selected') === 'true' && el.getAttribute('role') === 'tab'
  const isFocusable = (el) => el.tabIndex >= 0 && !isDisabled(el)
  function descriptionOf(el, name) {
    const by = el.getAttribute('aria-describedby')
    if (by) { const t = norm(byIds(by).map((e) => textOf(e)).join(' ')); if (t) return t }
    const title = norm(el.getAttribute('title'))
    return title && title !== name ? title : undefined
  }
  function shown(el) {
    if (typeof el.checkVisibility === 'function') return el.checkVisibility({ visibilityProperty: true })
    return getComputedStyle(el).display !== 'none'
  }

  // getAccessibilitySnapshot (browser-cdp.ts:482)
  function snapshot(base) {
    counter = Math.max(counter, base | 0)
    current = new Map()
    details = new Map()
    const result = []
    const fallback = []
    const seen = new Set()
    const push = (entry) => {
      if (result.length >= MAX_AX_SNAPSHOT_NODES) return false
      if (seen.has(entry.el)) return true
      seen.add(entry.el)
      const ref = allocateRef(entry.el)
      current.set(ref, entry.el)
      details.set(ref, { role: entry.role, name: entry.name })
      const node = { ref, role: entry.role, name: entry.name }
      if (entry.value !== undefined) node.value = entry.value
      if (entry.description) node.description = entry.description
      if (entry.focused) node.focused = true
      if (entry.checked) node.checked = true
      if (entry.disabled) node.disabled = true
      result.push(node)
      return true
    }
    const consider = (el) => {
      const role = roleOf(el)
      const interactive = INTERACTIVE_ROLES.has(role)
      const content = CONTENT_ROLES.has(role)
      const focusable = isFocusable(el)
      const cheap = !interactive && !content && !focusable && role === 'generic'
      const name = cheap ? norm(el.getAttribute('aria-label')) : nameOf(el, role)
      const value = valueOf(el, role)
      const hasValue = value !== undefined && value !== ''
      const focused = document.activeElement === el
      const entry = { el, role, name, value: hasValue ? String(value) : undefined, focused,
        checked: isChecked(el), disabled: isDisabled(el) }
      const hasPrimarySignal = interactive || (content && !!name) || hasValue
      const isGenericWithoutName = (!role || role === 'generic' || role === 'none') && !name
      if (hasPrimarySignal && !isGenericWithoutName) {
        entry.description = descriptionOf(el, name)
        push(entry)
        return
      }
      if (!FALLBACK_EXCLUDED_ROLES.has(role) && (!!name || hasValue || focusable || focused)) fallback.push(entry)
    }
    const visit = (el) => {
      if (result.length >= MAX_AX_SNAPSHOT_NODES) return
      if (SKIP_TAGS.has(el.localName)) return
      if (el.getAttribute('aria-hidden') === 'true') return
      if (el.localName === 'option') {
        // A collapsed <select> lists its options as MenuListOption in Chrome's tree, which the filter drops.
        const sel = el.closest('select')
        if (sel && (!(sel.multiple || sel.size > 1) || !shown(sel))) return
        consider(el)
      } else if (!shown(el)) {
        // display:none prunes the subtree; visibility:hidden hides only this element.
        const st = getComputedStyle(el)
        if (st.display === 'none' || st.contentVisibility === 'hidden') return
      } else consider(el)
      const kids = el.shadowRoot ? [...el.shadowRoot.children, ...el.children] : el.children
      for (const c of kids) visit(c)
      if (el.localName === 'iframe') {
        try { const d = el.contentDocument; if (d && d.body) visit(d.body) } catch {}
      }
    }
    if (document.body) visit(document.body)
    if (result.length === 0) for (const c of fallback) { if (!push(c)) break }
    return { nodes: result, nextRef: counter }
  }

  const resolve = (ref) => {
    const el = current.get(ref)
    if (!el || !el.isConnected) throw new Error('Element ' + ref + ' not found. Run browser_snapshot first to get current element refs.')
    return el
  }

  // getElementGeometry (browser-cdp.ts:650): content box, centre as click point.
  function geometry(ref, el) {
    el = elementOf(el || resolve(ref))
    const r = el.getBoundingClientRect()
    const s = getComputedStyle(el)
    const px = (v) => parseFloat(v) || 0
    const x = r.left + px(s.borderLeftWidth) + px(s.paddingLeft)
    const y = r.top + px(s.borderTopWidth) + px(s.paddingTop)
    const width = Math.max(0, r.width - px(s.borderLeftWidth) - px(s.paddingLeft) - px(s.borderRightWidth) - px(s.paddingRight))
    const height = Math.max(0, r.height - px(s.borderTopWidth) - px(s.paddingTop) - px(s.borderBottomWidth) - px(s.paddingBottom))
    const d = details.get(ref) || {}
    return { ref, role: d.role, name: d.name, box: { x, y, width, height }, clickPoint: { x: x + width / 2, y: y + height / 2 } }
  }

  // SCROLL_INTO_VIEW_FN
  async function scrollIntoView(node) {
    const el = elementOf(node)
    if (!el) return false
    const rect = el.getBoundingClientRect()
    const inView = rect.top >= 0 && rect.left >= 0 && rect.bottom <= innerHeight && rect.right <= innerWidth
    if (!inView) el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' })
    await new Promise((resolve) => {
      let settled = false
      const done = () => { if (!settled) { settled = true; resolve(true) } }
      requestAnimationFrame(() => requestAnimationFrame(done))
      setTimeout(done, 150)
    })
    return true
  }

  // clickablePoint (browser-cdp.ts:1160): centre of the largest visible part, viewport CSS px.
  function clickablePoint(node) {
    const el = elementOf(node)
    if (!el) return null
    let best = null
    let bestArea = 1
    for (const q of el.getClientRects()) {
      const left = Math.max(0, q.left), right = Math.min(innerWidth, q.right)
      const top = Math.max(0, q.top), bottom = Math.min(innerHeight, q.bottom)
      const area = (right - left) * (bottom - top)
      if (right > left && bottom > top && area > bestArea) { bestArea = area; best = { x: (left + right) / 2, y: (top + bottom) / 2 } }
    }
    return best
  }

  // HIT_TEST_FN
  function hitTest(node, x, y) {
    const el = elementOf(node)
    if (!el || window !== window.top) return { ok: true }
    let hit = document.elementFromPoint(x, y)
    while (hit && hit.shadowRoot) {
      const inner = hit.shadowRoot.elementFromPoint(x, y)
      if (!inner || inner === hit) break
      hit = inner
    }
    if (!hit) return { ok: false, covering: 'nothing at that point' }
    const within = (root, n) => { for (let m = n; m; m = m.parentNode || m.host) { if (m === root) return true } return false }
    const receiver = el.closest(RECEIVERS) || el
    if (within(el, hit) || within(receiver, hit)) return { ok: true }
    const classes = typeof hit.className === 'string' ? hit.className.trim().split(/\s+/).filter(Boolean).slice(0, 2) : []
    return { ok: false, covering: hit.tagName.toLowerCase() + (hit.id ? '#' + hit.id : '') + classes.map((c) => '.' + c).join('') }
  }

  // SCRIPT_CLICK_FN
  function scriptClick(node, x, y) {
    const el = elementOf(node)
    if (!el) return false
    const rect = el.getBoundingClientRect()
    const clientX = typeof x === 'number' ? x : rect.left + rect.width / 2
    const clientY = typeof y === 'number' ? y : rect.top + rect.height / 2
    const mouse = { bubbles: true, cancelable: true, composed: true, view: window, clientX, clientY, screenX: clientX, screenY: clientY, button: 0 }
    const pointer = { ...mouse, pointerId: 1, pointerType: 'mouse', isPrimary: true, width: 1, height: 1 }
    const fire = (type, Ctor, init) => {
      try { return el.dispatchEvent(new Ctor(type, init)) } catch { return el.dispatchEvent(new MouseEvent(type, init)) }
    }
    fire('pointerover', PointerEvent, { ...pointer, buttons: 0 })
    fire('mouseover', MouseEvent, { ...mouse, buttons: 0 })
    const downAllowed = fire('pointerdown', PointerEvent, { ...pointer, buttons: 1 })
    if (downAllowed) fire('mousedown', MouseEvent, { ...mouse, buttons: 1, detail: 1 })
    if (typeof el.focus === 'function') el.focus({ preventScroll: true })
    fire('pointerup', PointerEvent, { ...pointer, buttons: 0 })
    if (downAllowed) fire('mouseup', MouseEvent, { ...mouse, buttons: 0, detail: 1 })
    if (typeof el.click === 'function') el.click()
    else fire('click', MouseEvent, { ...mouse, buttons: 0, detail: 1 })
    return true
  }

  // clickObject (browser-cdp.ts:1203), DOM-event path only: there is no trusted mouse on iOS.
  async function clickObject(node, opts = {}) {
    if (!opts.scrolled) await scrollIntoView(node)
    const point = clickablePoint(node)
    let note
    if (point) {
      const hit = hitTest(node, point.x, point.y)
      note = hit.ok === false ? 'it was covered by ' + (hit.covering || 'another element') : 'this browser host has no trusted mouse input'
    } else {
      note = 'no part of it was visible in the viewport'
    }
    scriptClick(node, point ? point.x : null, point ? point.y : null)
    return { via: 'script', note, point }
  }

  async function click(ref) {
    const el = resolve(ref)
    try {
      await scrollIntoView(el)
      const g = geometry(ref, el)
      const outcome = await clickObject(el, { scrolled: true })
      return { ...g, via: outcome.via, note: outcome.note, clickPoint: outcome.point || g.clickPoint }
    } catch (err) {
      throw new Error('Failed to click ' + ref + ': ' + err)
    }
  }

  const deepElementFromPoint = (x, y) => {
    let hit = document.elementFromPoint(x, y)
    while (hit && hit.shadowRoot) {
      const inner = hit.shadowRoot.elementFromPoint(x, y)
      if (!inner || inner === hit) break
      hit = inner
    }
    return hit
  }

  function clickAt(x, y) {
    const hit = deepElementFromPoint(x, y)
    if (hit) scriptClick(hit, x, y)
    return !!hit
  }

  async function drag(x1, y1, x2, y2) {
    const start = deepElementFromPoint(x1, y1) || document.body
    const base = { bubbles: true, cancelable: true, composed: true, view: window, button: 0 }
    const ev = (target, type, x, y, buttons) => {
      const init = { ...base, clientX: x, clientY: y, screenX: x, screenY: y, buttons }
      try { target.dispatchEvent(new PointerEvent('pointer' + type, { ...init, pointerId: 1, pointerType: 'mouse', isPrimary: true })) } catch {}
      target.dispatchEvent(new MouseEvent('mouse' + type, init))
    }
    ev(start, 'down', x1, y1, 1)
    const dx = x2 - x1, dy = y2 - y1
    const steps = Math.max(5, Math.min(20, Math.round(Math.sqrt(dx * dx + dy * dy) / 20)))
    let last = start
    for (let i = 1; i <= steps; i++) {
      const x = Math.round(x1 + dx * i / steps), y = Math.round(y1 + dy * i / steps)
      last = deepElementFromPoint(x, y) || last
      ev(last, 'move', x, y, 1)
      await sleep(10)
    }
    ev(last, 'up', x2, y2, 0)
    return true
  }

  // Native value setter, so React's value tracker sees the change (CLEAR_VALUE_FN / SETTLE_VALUE_FN).
  const protoOf = (el) => el instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : el instanceof HTMLInputElement ? HTMLInputElement.prototype : null
  const setValue = (el, v) => Object.getOwnPropertyDescriptor(protoOf(el), 'value').set.call(el, v)
  const key = (target, type, k) => target.dispatchEvent(new KeyboardEvent(type, { key: k, bubbles: true, cancelable: true, composed: true }))

  async function fill(ref, value) {
    let el = elementOf(resolve(ref))
    try {
      if (!protoOf(el) && !el.isContentEditable) {
        const inner = el.querySelector('input:not([type=hidden]), textarea, [contenteditable=""], [contenteditable="true"]')
        if (inner) el = inner
      }
      if (typeof el.focus === 'function') el.focus()
      if (protoOf(el)) {
        setValue(el, '')
        el.dispatchEvent(new Event('input', { bubbles: true }))
        for (const ch of value) {
          key(el, 'keydown', ch)
          setValue(el, el.value + ch)
          el.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: ch }))
          key(el, 'keyup', ch)
        }
        const isPassword = el instanceof HTMLInputElement && el.type === 'password'
        if (el.value !== value) { setValue(el, value); el.dispatchEvent(new Event('input', { bubbles: true })) }
        el.dispatchEvent(new Event('change', { bubbles: true }))
        return { ...geometry(ref), isPassword }
      }
      if (el.isContentEditable) {
        const sel = getSelection()
        const range = document.createRange()
        range.selectNodeContents(el)
        sel.removeAllRanges(); sel.addRange(range)
        document.execCommand('insertText', false, value)
        return { ...geometry(ref), isPassword: false }
      }
      throw new Error('the element is not editable')
    } catch (err) {
      throw new Error('Failed to fill ' + ref + ': ' + err)
    }
  }

  function insertText(text) {
    const el = document.activeElement
    if (el && protoOf(el)) {
      const start = el.selectionStart ?? el.value.length, end = el.selectionEnd ?? el.value.length
      for (const ch of text) key(el, 'keydown', ch)
      try { el.setRangeText(text, start, end, 'end') } catch { setValue(el, el.value + text) }
      el.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: text }))
      for (const ch of text) key(el, 'keyup', ch)
      return true
    }
    if (el && el.isContentEditable) return document.execCommand('insertText', false, text)
    const target = el || document.body
    for (const ch of text) { key(target, 'keydown', ch); key(target, 'keypress', ch); key(target, 'keyup', ch) }
    return false
  }

  // resolveCdpKey (browser-cdp.ts:148) names; the default actions a real key would have are emulated.
  const NAMED = { enter: 'Enter', return: 'Enter', escape: 'Escape', esc: 'Escape', tab: 'Tab', backspace: 'Backspace',
    delete: 'Delete', del: 'Delete', space: ' ', spacebar: ' ', arrowup: 'ArrowUp', up: 'ArrowUp', arrowdown: 'ArrowDown',
    down: 'ArrowDown', arrowleft: 'ArrowLeft', left: 'ArrowLeft', arrowright: 'ArrowRight', right: 'ArrowRight',
    home: 'Home', end: 'End', pageup: 'PageUp', pagedown: 'PageDown' }
  function pressKey(name, modifiers) {
    const trimmed = String(name || '').trim()
    const shift = modifiers.includes('shift')
    let k = NAMED[trimmed.toLowerCase().replace(/[\s_-]/g, '')]
    if (!k && trimmed.length === 1) k = shift ? trimmed.toUpperCase() : trimmed
    if (!k && /^f([1-9]|1[0-2])$/i.test(trimmed)) k = trimmed.toUpperCase()
    if (!k) k = trimmed
    const target = document.activeElement || document.body
    const init = { key: k, bubbles: true, cancelable: true, composed: true, shiftKey: shift,
      ctrlKey: modifiers.includes('control'), altKey: modifiers.includes('alt'), metaKey: modifiers.includes('meta') }
    const allowed = target.dispatchEvent(new KeyboardEvent('keydown', init))
    if (allowed && !init.ctrlKey && !init.metaKey) {
      const editable = protoOf(target)
      if (k === 'Enter') {
        if (editable && target.form && target.localName === 'input') {
          if (typeof target.form.requestSubmit === 'function') target.form.requestSubmit(); else target.form.submit()
        } else if (target.localName === 'textarea' || target.isContentEditable) insertText('\n')
        else if (target.matches && target.matches('a[href], button, [role=button], [role=link], summary')) scriptClick(target)
      } else if (k === 'Tab') {
        const all = Array.from(document.querySelectorAll('a[href], button, input, select, textarea, [tabindex], [contenteditable]'))
          .filter((e) => e.tabIndex >= 0 && !isDisabled(e) && isVisible(e))
        const i = all.indexOf(target)
        const next = all[(i + (shift ? -1 : 1) + all.length) % all.length]
        if (next) next.focus()
      } else if (k === 'Backspace' || k === 'Delete') {
        if (editable) {
          let s = target.selectionStart ?? target.value.length, e = target.selectionEnd ?? s
          if (s === e) { if (k === 'Backspace') s = Math.max(0, s - 1); else e = Math.min(target.value.length, e + 1) }
          target.setRangeText('', s, e, 'end')
          target.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: k === 'Backspace' ? 'deleteContentBackward' : 'deleteContentForward' }))
        } else if (target.isContentEditable) document.execCommand(k === 'Backspace' ? 'delete' : 'forwardDelete')
      } else if (k === ' ' && target.matches && target.matches('button, [role=button], input[type=checkbox], input[type=radio], [role=checkbox], [role=switch]')) {
        scriptClick(target)
      } else if (k.length === 1 && (editable || target.isContentEditable)) {
        insertText(k)
      } else if (k === 'PageDown' || k === 'PageUp') {
        window.scrollBy(0, (k === 'PageDown' ? 1 : -1) * innerHeight * 0.9)
      }
    }
    target.dispatchEvent(new KeyboardEvent('keyup', init))
    return true
  }

  // selectOption (browser-cdp.ts:1295) with the page functions it calls.
  function selectNative(el, value) {
    if (!(el instanceof HTMLSelectElement)) return null
    const wanted = normalize(value)
    const label = (option) => normalize(option.label || option.textContent)
    const options = Array.from(el.options)
    const match = options.find((o) => o.value === value)
      || options.find((o) => normalize(o.value) === wanted || label(o) === wanted)
      || options.find((o) => label(o).startsWith(wanted))
      || options.find((o) => label(o).includes(wanted))
    if (!match) return { ok: false, options: options.slice(0, 30).map((o) => (o.label || o.textContent || o.value).trim()) }
    if (match.disabled) return { ok: false, reason: 'option "' + (match.label || match.textContent).trim() + '" is disabled' }
    Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, 'value').set.call(el, match.value)
    el.dispatchEvent(new Event('input', { bubbles: true }))
    el.dispatchEvent(new Event('change', { bubbles: true }))
    return { ok: el.value === match.value }
  }
  let popupBaseline = null
  function findPopup(triggerNode) {
    const trigger = elementOf(triggerNode)
    if (!trigger) return null
    for (const id of [trigger.getAttribute('aria-controls'), trigger.getAttribute('aria-owns')]) {
      const linked = id ? document.getElementById(id) : null
      if (isVisible(linked) && (linked.matches(POPUPS) || linked.querySelector(ITEMS))) return linked
    }
    const candidates = Array.from(document.querySelectorAll(POPUPS)).filter((el) => isVisible(el) && !el.contains(trigger))
    return candidates.find((el) => el.getAttribute('data-state') === 'open')
      || candidates.find((el) => !(popupBaseline && popupBaseline.has(el)))
      || null
  }
  function findOption(popup, value) {
    const wanted = normalize(value)
    if (!wanted) return null
    const items = Array.from(popup.querySelectorAll(ITEMS)).filter((el) => isVisible(el)
      && el.getAttribute('aria-disabled') !== 'true' && !el.hasAttribute('data-disabled') && !el.disabled)
    const labels = (el) => [el.textContent, el.getAttribute('aria-label'), el.getAttribute('data-value'), el.getAttribute('value')].map(normalize).filter(Boolean)
    return items.find((el) => labels(el).some((l) => l === wanted))
      || items.find((el) => labels(el).some((l) => l.startsWith(wanted)))
      || items.find((el) => labels(el).some((l) => l.includes(wanted)))
      || null
  }
  async function poll(fn, timeoutMs) {
    const deadline = Date.now() + timeoutMs
    for (;;) {
      const found = fn()
      if (found || Date.now() >= deadline) return found
      await sleep(50)
    }
  }
  function findSearchInput(popup, trigger) {
    const TEXT_INPUTS = 'input:not([type]), input[type="text"], input[type="search"], [cmdk-input]'
    if (trigger && trigger.matches && trigger.matches(TEXT_INPUTS)) return trigger
    const scope = popup.closest('[cmdk-root], [role="dialog"], [data-radix-popper-content-wrapper]') || popup
    return Array.from(scope.querySelectorAll(TEXT_INPUTS)).find(isVisible) || null
  }
  function verifySelection(trigger, popup, option, text) {
    const shownText = normalize([trigger && trigger.value, trigger && trigger.getAttribute('aria-valuetext'), trigger && trigger.textContent].filter(Boolean).join(' '))
    const reflects = !!text && shownText.includes(normalize(text))
    const marked = !!option && (option.getAttribute('aria-selected') === 'true' || option.getAttribute('aria-checked') === 'true' || option.getAttribute('data-state') === 'checked')
    const closed = !popup || !isVisible(popup)
    return reflects || marked || closed
  }
  async function select(ref, value) {
    const trigger = elementOf(resolve(ref))
    try {
      const native = selectNative(trigger, value)
      if (native) {
        if (!native.ok) throw new Error(native.reason || ('no option matches "' + value + '"' + (native.options && native.options.length ? ' (options: ' + native.options.join(', ') + ')' : '')))
        return geometry(ref)
      }
      popupBaseline = new WeakSet(Array.from(document.querySelectorAll(POPUPS)).filter(isVisible))
      const alreadyOpen = trigger.getAttribute && trigger.getAttribute('aria-expanded') === 'true'
      let popup = alreadyOpen ? findPopup(trigger) : null
      if (!popup) {
        await clickObject(trigger)
        popup = await poll(() => findPopup(trigger), 1500)
      }
      if (!popup) throw new Error('clicking ' + ref + ' opened no listbox or menu')
      let option = await poll(() => findOption(popup, value), 1000)
      if (!option) {
        const input = findSearchInput(popup, trigger)
        if (input) {
          if (typeof input.focus === 'function') input.focus()
          setValue(input, value)
          input.dispatchEvent(new Event('input', { bubbles: true }))
          option = await poll(() => findOption(popup, value), 1000)
        }
      }
      if (!option) {
        const available = Array.from(popup.querySelectorAll(ITEMS)).filter(isVisible).slice(0, 20).map((el) => normalize(el.textContent)).filter(Boolean)
        throw new Error('option "' + value + '" not found' + (available.length ? ' (options: ' + available.join(', ') + ')' : ''))
      }
      const optionText = norm(option.textContent) || value
      await clickObject(option)
      let ok = verifySelection(trigger, popup, option, optionText)
      if (!ok) {
        if (typeof option.focus === 'function') option.focus()
        pressKey('Enter', [])
        ok = verifySelection(trigger, popup, option, optionText)
      }
      if (!ok) throw new Error('clicked option "' + optionText + '", but ' + ref + ' did not change')
      return geometry(ref)
    } catch (err) {
      throw new Error('Failed to select option in ' + ref + ': ' + err)
    }
  }

  function viewport() {
    return { width: window.innerWidth, height: window.innerHeight, dpr: window.devicePixelRatio || 1,
      scrollX: window.scrollX || 0, scrollY: window.scrollY || 0 }
  }

  // getElementGeometryBySelector (browser-cdp.ts:683)
  function selectorGeometry(selector) {
    const candidates = Array.from(document.querySelectorAll(selector))
    if (candidates.length === 0) throw new Error('No element found for selector "' + selector + '"')
    const vis = (el) => {
      const style = getComputedStyle(el)
      if (!style || style.display === 'none' || style.visibility === 'hidden') return false
      if (Number(style.opacity || '1') === 0) return false
      const rect = el.getBoundingClientRect()
      return rect.width > 0 && rect.height > 0
    }
    const el = candidates.find(vis) || candidates[0]
    const rect = el.getBoundingClientRect()
    if (rect.width <= 0 || rect.height <= 0) throw new Error('Element found for selector "' + selector + '" has zero size')
    return { ref: 'selector:' + selector, role: el.localName || 'element', name: String(el.textContent || '').slice(0, 120).trim(),
      box: { x: rect.left, y: rect.top, width: rect.width, height: rect.height },
      clickPoint: { x: rect.left + rect.width / 2, y: rect.top + rect.height / 2 } }
  }

  // renderTemporaryOverlay / clearTemporaryOverlay (browser-cdp.ts:765-861)
  function renderOverlay(payload) {
    clearOverlay()
    const root = document.createElement('div')
    root.id = '__craft_agent_screenshot_overlay__'
    Object.assign(root.style, { position: 'fixed', inset: '0', pointerEvents: 'none', zIndex: '2147483647' })
    for (const g of payload.geometries || []) {
      const box = document.createElement('div')
      Object.assign(box.style, { position: 'fixed', left: g.box.x + 'px', top: g.box.y + 'px', width: g.box.width + 'px',
        height: g.box.height + 'px', border: '2px solid rgba(59, 130, 246, 0.95)', borderRadius: '6px' })
      root.appendChild(box)
      const label = document.createElement('div')
      Object.assign(label.style, { position: 'fixed', left: g.box.x + 'px', top: Math.max(4, g.box.y - 24) + 'px',
        padding: '2px 6px', borderRadius: '6px', font: '12px -apple-system, BlinkMacSystemFont, Segoe UI, sans-serif',
        background: 'rgba(15, 23, 42, 0.92)', color: 'white', maxWidth: '70vw', whiteSpace: 'nowrap', overflow: 'hidden', textOverflow: 'ellipsis' })
      label.textContent = [g.ref, g.role, g.name].filter(Boolean).join(' • ')
      root.appendChild(label)
      if (payload.includeClickPoints && g.clickPoint) {
        const point = document.createElement('div')
        Object.assign(point.style, { position: 'fixed', left: (g.clickPoint.x - 4) + 'px', top: (g.clickPoint.y - 4) + 'px',
          width: '8px', height: '8px', borderRadius: '999px', background: 'rgba(239, 68, 68, 0.98)' })
        root.appendChild(point)
      }
    }
    if (payload.includeMetadata && payload.metadataText) {
      const meta = document.createElement('div')
      Object.assign(meta.style, { position: 'fixed', right: '8px', bottom: '8px', padding: '4px 8px', borderRadius: '6px',
        font: '11px -apple-system, BlinkMacSystemFont, Segoe UI, sans-serif', background: 'rgba(15, 23, 42, 0.92)', color: 'white' })
      meta.textContent = payload.metadataText
      root.appendChild(meta)
    }
    document.documentElement.appendChild(root)
    return true
  }
  function clearOverlay() {
    const existing = document.getElementById('__craft_agent_screenshot_overlay__')
    if (existing) existing.remove()
    return true
  }

  // SECURITY_CHALLENGE_PAGE_SCRIPT (security-challenge.ts:79)
  function challengeFacts() {
    const viewWidth = window.innerWidth || 0
    const viewHeight = window.innerHeight || 0
    const box = (el) => {
      const rect = el.getBoundingClientRect()
      const left = Math.max(rect.left, 0)
      const top = Math.max(rect.top, 0)
      const width = Math.min(rect.right, viewWidth) - left
      const height = Math.min(rect.bottom, viewHeight) - top
      if (!(width > 0 && height > 0)) return { visible: false, width: 0, height: 0 }
      const checkable = typeof el.checkVisibility !== 'function' || el.checkVisibility({ opacityProperty: true, visibilityProperty: true })
      const hit = checkable ? document.elementFromPoint(left + width / 2, top + height / 2) : null
      return { visible: !!hit && (hit === el || el.contains(hit)), width: Math.round(width), height: Math.round(height) }
    }
    const frames = []
    for (const frame of document.querySelectorAll('iframe')) {
      if (frames.length >= 20) break
      const src = frame.src || ''
      if (/hcaptcha\.com|\/recaptcha\/|captcha-delivery\.com|challenges\.cloudflare\.com/i.test(src)) frames.push({ src: src.slice(0, 500), ...box(frame) })
    }
    const px = document.getElementById('px-captcha')
    return {
      readyState: document.readyState,
      title: document.title || '',
      cfChallengeOptions: false,
      challengeForm: !!document.querySelector('form#challenge-form[action*="__cf_chl_"], form#challenge-form[action*="/cdn-cgi/"]'),
      challengeStage: !!document.getElementById('challenge-stage'),
      text: ((document.body && document.body.innerText) || '').slice(0, 2000),
      frames,
      turnstile: Array.from(document.querySelectorAll('.cf-turnstile, #turnstile-wrapper')).slice(0, 10).map(box),
      pxCaptcha: px ? box(px) : null,
      overlayOpen: !!document.querySelector('[data-aria-hidden], [aria-modal="true"], [role="menu"][data-state="open"], [role="listbox"][data-state="open"], [role="dialog"][data-state="open"], [aria-expanded="true"]'),
    }
  }

  // classifySecurityChallenge (security-challenge.ts:155)
  function classifyChallenge(facts) {
    const none = { detected: false, provider: 'none', signals: [], suspected: false }
    const parse = (v) => { try { return new URL(v) } catch { return null } }
    const isHost = (h, d) => h === d || h.endsWith('.' + d)
    const isShown = (b) => b.visible && b.width >= 60 && b.height >= 30
    const page = facts.page
    const url = parse(facts.url)
    if (facts.loading || facts.urlChanged || !page || page.readyState !== 'complete'
      || (url?.protocol !== 'https:' && url?.protocol !== 'http:')) return none
    const frameProvider = (src) => {
      const u = parse(src)
      if (!u) return null
      if (isHost(u.hostname, 'hcaptcha.com')) return /[#&?]frame=checkbox/.test(src) ? null : 'hcaptcha'
      if ((isHost(u.hostname, 'google.com') || isHost(u.hostname, 'recaptcha.net')) && /^\/recaptcha\/(?:api2|enterprise)\/bframe/.test(u.pathname)) return 'recaptcha'
      if (isHost(u.hostname, 'captcha-delivery.com')) return 'datadome'
      return null
    }
    const strong = []
    const title = page.title.trim()
    if (page.cfChallengeOptions) strong.push({ signal: 'js:cf-chl-opt', provider: 'cloudflare' })
    if (page.challengeForm) strong.push({ signal: 'dom:challenge-form', provider: 'cloudflare' })
    if (page.challengeStage) strong.push({ signal: 'dom:challenge-stage', provider: 'cloudflare' })
    if (title === 'Just a moment...' || title === 'Just a moment…') strong.push({ signal: 'title:just-a-moment', provider: 'cloudflare' })
    if (title === 'Attention Required! | Cloudflare') strong.push({ signal: 'title:attention-required', provider: 'cloudflare' })
    if (url.pathname.startsWith('/cdn-cgi/challenge-platform/')) strong.push({ signal: 'url:cdn-cgi-challenge', provider: 'cloudflare' })
    if (/(?:^|\.)google(?:\.com|\.co)?\.[a-z]{2,3}$/.test(url.hostname) && url.pathname.startsWith('/sorry/')) strong.push({ signal: 'url:google-sorry', provider: 'google' })
    for (const frame of page.frames) {
      const provider = isShown(frame) ? frameProvider(frame.src) : null
      if (provider) strong.push({ signal: 'frame:' + provider, provider })
    }
    if (page.pxCaptcha && isShown(page.pxCaptcha)) strong.push({ signal: 'dom:px-captcha', provider: 'perimeterx' })
    const PHRASES = [['text:verify-human', /Verify you are human by completing the action below/i],
      ['text:checking-browser', /Checking (if the site connection is secure|your browser before accessing)/i],
      ['text:security-verification', /Performing security verification/i]]
    const phrases = PHRASES.filter(([, p]) => p.test(page.text)).map(([s]) => s)
    const widget = page.turnstile.some(isShown) || page.frames.some((f) => isShown(f) && parse(f.src)?.hostname === 'challenges.cloudflare.com')
    const mediumKinds = (phrases.length > 0 ? 1 : 0) + (widget ? 1 : 0)
    const context = []
    if ([...url.searchParams.keys()].some((k) => k.startsWith('__cf_chl_'))) context.push('url:cf-chl-token')
    if (!page.overlayOpen && facts.ax && facts.ax.nodes > 0 && facts.ax.actionable <= 2) context.push('ax:near-empty(' + facts.ax.actionable + '/' + facts.ax.nodes + ')')
    const signals = [...strong.map((s) => s.signal), ...phrases, ...(widget ? ['widget:turnstile'] : []), ...context]
    if (strong.length > 0) return { detected: true, provider: strong[0].provider, signals, suspected: false }
    if (mediumKinds === 2) return { detected: true, provider: 'cloudflare', signals, suspected: false }
    if (mediumKinds === 1) return { detected: false, provider: 'cloudflare', signals, suspected: true }
    return { detected: false, provider: 'none', signals, suspected: false }
  }

  return { snapshot, resolve, geometry, click, clickAt, drag, fill, insertText, pressKey, select, viewport,
    selectorGeometry, renderOverlay, clearOverlay, challengeFacts, classifyChallenge }
})())
"""#

    /// Page-world hooks (document start): console and fetch/XHR activity, for getConsoleLogs,
    /// getNetworkLogs and `wait network-idle`. The Mac reads these from webContents and webRequest.
    static let hooks = #"""
(() => {
  if (window.__craftHooks) return
  window.__craftHooks = true
  const post = (m) => { try { window.webkit.messageHandlers.craftAgents.postMessage(m) } catch {} }
  const str = (a) => { if (typeof a === 'string') return a; try { return JSON.stringify(a) } catch { return String(a) } }
  for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
    const orig = console[level]
    console[level] = function (...args) {
      try { post({ t: 'console', level: level === 'debug' ? 'log' : level, message: args.map(str).join(' ').slice(0, 4000) }) } catch {}
      return orig.apply(this, args)
    }
  }
  window.addEventListener('error', (e) => post({ t: 'console', level: 'error', message: String(e.message || e) }))
  const origFetch = window.fetch
  if (origFetch) {
    window.fetch = function (input, init) {
      const method = String((init && init.method) || (input && input.method) || 'GET').toUpperCase()
      const url = typeof input === 'string' ? input : (input && input.url) || String(input)
      post({ t: 'net', phase: 'start' })
      return origFetch.apply(this, arguments).then(
        (r) => { post({ t: 'net', phase: 'end', method, url: r.url || url, status: r.status, ok: r.ok, type: 'fetch' }); return r },
        (err) => { post({ t: 'net', phase: 'end', method, url, status: 0, ok: false, type: 'fetch' }); throw err })
    }
  }
  const XHR = window.XMLHttpRequest && window.XMLHttpRequest.prototype
  if (XHR) {
    const open = XHR.open, send = XHR.send
    XHR.open = function (method, url) { this.__craft = { method: String(method || 'GET').toUpperCase(), url: String(url) }; return open.apply(this, arguments) }
    XHR.send = function () {
      const info = this.__craft || { method: 'GET', url: '' }
      post({ t: 'net', phase: 'start' })
      this.addEventListener('loadend', () => post({ t: 'net', phase: 'end', method: info.method, url: this.responseURL || info.url,
        status: this.status, ok: this.status >= 200 && this.status < 400, type: 'xhr' }))
      return send.apply(this, arguments)
    }
  }
})()
"""#
}
