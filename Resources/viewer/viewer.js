// Copyright 2026 Sagar Pandey. Licensed under the Apache License 2.0; see LICENSE and NOTICE.
// kaju's markdown viewer page. Renders a document with markdown-it, marks every
// block with its source lines, and reports selections, link clicks and highlight
// clicks to kaju. It cannot send anything to a terminal.
'use strict';
(function () {
  const post = (msg) => window.webkit.messageHandlers.kaju.postMessage(msg);
  const CALLOUT_TYPE = /^[A-Za-z-]{1,20}$/;
  let offset = 0;              // lines of front matter cut before parsing
  let resolvable = new Set();  // [[link]] targets that kaju found in the vault

  const md = window.markdownit({ html: false, linkify: false, typographer: false });
  const esc = md.utils.escapeHtml;
  const key = (t) => t.trim().replace(/\.md$/i, '').toLowerCase();

  // Source lines (1-based, inclusive) on every block element.
  // A block's range ends at its last line with text (not at a blank or "> " line after it).
  md.core.ruler.push('kaju_lines', (state) => {
    const src = state.src.split('\n');
    const blank = (l) => /^[\s>]*$/.test(l || '');
    for (const t of state.tokens) {
      if (t.block && t.map && t.nesting >= 0) {
        let end = t.map[1];
        while (end > t.map[0] + 1 && blank(src[end - 1])) end--;
        t.attrSet('data-line', String(t.map[0] + 1 + offset));
        t.attrSet('data-line-end', String(end + offset));
      }
    }
  });

  // Code: one element per line, so a comment can point at a single line.
  function codeLines(content, first) {
    return content.replace(/\n$/, '').split('\n')
      .map((l, i) => `<span class="ln" data-line="${first + i}" data-line-end="${first + i}">${esc(l)}</span>`)
      .join('\n');
  }
  md.renderer.rules.fence = (tokens, idx) => {
    const t = tokens[idx], fence = t.map[0] + 1 + offset;
    return `<pre data-line="${fence}" data-line-end="${t.map[1] + offset}"><code>${codeLines(t.content, fence + 1)}</code></pre>\n`;
  };
  md.renderer.rules.code_block = (tokens, idx) => {
    const t = tokens[idx], first = t.map[0] + 1 + offset;
    return `<pre data-line="${first}" data-line-end="${t.map[1] + offset}"><code>${codeLines(t.content, first)}</code></pre>\n`;
  };

  // Images are not loaded: show their alt text.
  md.renderer.rules.image = (tokens, idx, options, env, self) =>
    `<span class="img-alt">[image: ${esc(self.renderInlineAsText(tokens[idx].children, options, env))}]</span>`;

  // Obsidian callouts: > [!type]+ Title
  md.core.ruler.after('block', 'kaju_callouts', (state) => {
    const toks = state.tokens;
    for (let i = 0; i + 2 < toks.length; i++) {
      if (toks[i].type !== 'blockquote_open' || toks[i + 1].type !== 'paragraph_open' || toks[i + 2].type !== 'inline') continue;
      const inline = toks[i + 2];
      const m = /^\[!([^\]\n]*)\][+-]?[ \t]*([^\n]*)(\n|$)/.exec(inline.content);
      if (!m || !CALLOUT_TYPE.test(m[1])) continue;
      const type = m[1].toLowerCase();
      toks[i].attrJoin('class', 'callout');
      toks[i].attrSet('data-callout', type);
      const title = new state.Token('kaju_callout_title', 'div', 0);
      title.block = true;
      title.content = m[2].trim() || type.charAt(0).toUpperCase() + type.slice(1);
      const rest = inline.content.slice(m[0].length);
      if (rest.trim() === '') toks.splice(i + 1, 3, title);
      else {
        inline.content = rest;
        // The body starts on the line after the title.
        for (const t of [toks[i + 1], inline]) if (t.map) t.map = [t.map[0] + 1, Math.max(t.map[0] + 2, t.map[1])];
        toks.splice(i + 1, 0, title);
      }
    }
  });
  md.renderer.rules.kaju_callout_title = (tokens, idx) =>
    `<div class="callout-title">${esc(tokens[idx].content)}</div>\n`;

  // Task lists: - [ ] and - [x]
  md.core.ruler.after('inline', 'kaju_tasks', (state) => {
    const toks = state.tokens;
    for (let i = 2; i < toks.length; i++) {
      const t = toks[i];
      if (t.type !== 'inline' || toks[i - 1].type !== 'paragraph_open' || toks[i - 2].type !== 'list_item_open') continue;
      const first = t.children && t.children[0];
      const m = first && first.type === 'text' && /^\[([ xX])\] /.exec(first.content);
      if (!m) continue;
      first.content = first.content.slice(m[0].length);
      const box = new state.Token('kaju_task', '', 0);
      box.meta = { checked: m[1] !== ' ' };
      t.children.unshift(box);
      toks[i - 2].attrJoin('class', 'task');
    }
  });
  md.renderer.rules.kaju_task = (tokens, idx) =>
    `<input type="checkbox" disabled${tokens[idx].meta.checked ? ' checked' : ''}>`;

  // Obsidian links: [[target#heading|text]]; ![[embeds]] stay plain text.
  function parseLink(inner) {
    const bar = inner.indexOf('|');
    const left = bar < 0 ? inner : inner.slice(0, bar);
    const text = bar < 0 ? '' : inner.slice(bar + 1).trim();
    const hash = left.indexOf('#');
    let target = (hash < 0 ? left : left.slice(0, hash)).trim();
    const heading = hash < 0 ? '' : left.slice(hash + 1).trim();
    if (/\.md$/i.test(target)) target = target.slice(0, -3);
    return { target, heading, text: text || target || heading };
  }
  md.inline.ruler.before('link', 'kaju_wikilink', (state, silent) => {
    const src = state.src, pos = state.pos;
    let open = pos;
    const embed = src.charCodeAt(pos) === 0x21;
    if (embed) open = pos + 1;
    if (src.slice(open, open + 2) !== '[[') return false;
    const end = src.indexOf(']]', open + 2);
    if (end < 0) return false;
    const inner = src.slice(open + 2, end);
    if (!inner.trim() || /[\n[\]]/.test(inner)) return false;
    if (!silent) {
      if (embed) {
        state.push('text', '', 0).content = src.slice(pos, end + 2);
      } else {
        state.push('kaju_wikilink', '', 0).meta = parseLink(inner);
      }
    }
    state.pos = end + 2;
    return true;
  });
  md.renderer.rules.kaju_wikilink = (tokens, idx) => {
    const m = tokens[idx].meta;
    if (!m.target) return `<a class="wikilink" href="#" data-heading="${esc(m.heading)}">${esc(m.text)}</a>`;
    if (resolvable.has(key(m.target))) {
      return `<a class="wikilink" href="#" data-note="${esc(m.target)}" data-heading="${esc(m.heading)}">${esc(m.text)}</a>`;
    }
    return `<span class="wikilink missing" title="No such note in this vault">${esc(m.text)}</span>`;
  };

  function splitFrontMatter(src) {
    const m = /^---[ \t]*\r?\n([\s\S]*?)\r?\n(?:---|\.\.\.)[ \t]*(?:\r?\n|$)/.exec(src);
    if (!m) return { fm: null, body: src, lines: 0 };
    const lines = m[0].split('\n').length - (m[0].endsWith('\n') ? 1 : 0);
    return { fm: m[1], body: src.slice(m[0].length), lines };
  }

  const doc = () => document.getElementById('doc');
  const blocks = () => Array.from(doc().querySelectorAll('[data-line]'));
  const blockOf = (node) => {
    const el = node && (node.nodeType === 1 ? node : node.parentElement);
    const b = el && el.closest('[data-line]');
    return b && doc().contains(b) ? b : null;
  };

  // The block at the top of the view. Containers (lists, quotes) come before their children,
  // so take the innermost block crossing the top edge, or the next one inside it.
  function topLine() {
    let pick = null;
    for (const el of blocks()) {
      const r = el.getBoundingClientRect();
      if (r.bottom <= 0) continue;
      if (r.top <= 0) { pick = el; continue; }
      if (!pick || pick.contains(el)) pick = el;
      break;
    }
    return pick ? +pick.dataset.line : null;
  }
  function scrollToLine(n) {
    let best = null;
    for (const el of blocks()) { if (+el.dataset.line <= n) best = el; else break; }
    if (best) best.scrollIntoView({ block: 'start' });
  }
  function scrollToHeading(h) {
    const want = h.trim().toLowerCase();
    const el = Array.from(doc().querySelectorAll('h1,h2,h3,h4,h5,h6')).find((x) => x.textContent.trim().toLowerCase() === want);
    if (el) el.scrollIntoView({ block: 'start' });
  }

  // Highlights for the comments of the open review on this file.
  function clearMarks() {
    for (const m of Array.from(doc().querySelectorAll('mark.kaju'))) {
      const p = m.parentNode;
      while (m.firstChild) p.insertBefore(m.firstChild, m);
      p.removeChild(m);
      p.normalize();
    }
  }
  function textIndex() {
    const walk = document.createTreeWalker(doc(), NodeFilter.SHOW_TEXT);
    let compact = '';
    const map = [];
    for (let n = walk.nextNode(); n; n = walk.nextNode()) {
      const s = n.nodeValue;
      for (let i = 0; i < s.length; i++) if (!/\s/.test(s[i])) { compact += s[i]; map.push([n, i]); }
    }
    return { compact, map };
  }
  const squeeze = (s) => (s || '').replace(/\s+/g, '');
  // Where a highlight's quote is now: in its old lines, or elsewhere only if the text
  // around it matches too (so a short quote never jumps to an unrelated copy).
  function locate(h, compact, map) {
    const q = squeeze(h.quote);
    if (!q) return -1;
    const before = squeeze(h.before), after = squeeze(h.after);
    let best = -1, bestScore = -1;
    for (let at = compact.indexOf(q); at >= 0; at = compact.indexOf(q, at + 1)) {
      const b = blockOf(map[at][0]);
      const line = b ? +b.dataset.line : 0;
      const inRange = h.first && line >= h.first && line <= h.last;
      const ctx = (before && compact.slice(Math.max(0, at - before.length), at) === before ? 1 : 0)
                + (after && compact.slice(at + q.length, at + q.length + after.length) === after ? 1 : 0);
      if (!inRange && ctx === 0 && (before || after)) continue;
      const score = (inRange ? 2 : 0) + ctx;
      if (score > bestScore) { best = at; bestScore = score; }
    }
    return best;
  }
  function applyOne(h, best, length, map) {
    const parts = new Map();  // text node -> [start, end)
    for (let i = best; i < best + length; i++) {
      const [node, off] = map[i];
      const p = parts.get(node);
      if (p) p[1] = off + 1; else parts.set(node, [off, off + 1]);
    }
    const marks = [];
    for (const [node, [s, e]] of parts) {
      const r = document.createRange();
      r.setStart(node, s);
      r.setEnd(node, e);
      const m = document.createElement('mark');
      m.className = 'kaju';
      m.dataset.id = h.id;
      r.surroundContents(m);
      marks.push(m);
    }
    const a = blockOf(marks[0]), z = blockOf(marks[marks.length - 1]);
    return { id: h.id, found: true, first: a ? +a.dataset.line : 0, last: z ? +z.dataset.lineEnd : 0 };
  }

  // One text index for all highlights. Marks go in from the end of the document back, so
  // wrapping a later one never moves the text nodes an earlier one points into.
  window.kajuHighlights = function (list) {
    clearMarks();
    if (!list.length) return [];
    const { compact, map } = textIndex();
    const found = list.map((h) => ({ h, at: locate(h, compact, map), len: squeeze(h.quote).length }));
    const order = found.filter((f) => f.at >= 0).sort((a, b) => b.at - a.at);
    const result = new Map();
    let limit = Infinity;   // overlapping highlights: the later one wins
    for (const f of order) {
      if (f.at + f.len > limit) { result.set(f.h.id, { id: f.h.id, found: true, first: f.h.first, last: f.h.last }); continue; }
      result.set(f.h.id, applyOne(f.h, f.at, f.len, map));
      limit = f.at;
    }
    return list.map((h) => result.get(h.id) || { id: h.id, found: false });
  };

  window.kajuFocus = function (id) {
    for (const m of doc().querySelectorAll('mark.kaju.focus')) m.classList.remove('focus');
    const marks = Array.from(doc().querySelectorAll('mark.kaju')).filter((m) => m.dataset.id === id);
    marks.forEach((m) => m.classList.add('focus'));
    if (marks[0]) marks[0].scrollIntoView({ block: 'center' });
  };

  window.kajuBanner = function (text) {
    const b = document.getElementById('banner');
    b.textContent = text || '';
    b.hidden = !text;
  };

  window.kajuRender = function (source, opts) {
    const keep = opts.keepScroll ? topLine() : null;
    resolvable = new Set((opts.resolvable || []).map(key));
    const { fm, body, lines } = splitFrontMatter(source);
    offset = lines;
    let html = '';
    if (fm !== null) {
      html += `<details class="frontmatter" data-line="1" data-line-end="${lines}"><summary>Properties</summary><pre>${esc(fm)}</pre></details>`;
    }
    html += md.render(body);
    doc().innerHTML = html;
    if (keep) scrollToLine(keep);
    else if (opts.heading) scrollToHeading(opts.heading);
    else if (opts.line) scrollToLine(opts.line);
    return window.kajuHighlights(opts.highlights || []);
  };

  // The selection, with the source lines it covers and a little text around it.
  window.kajuSelection = function () {
    const sel = window.getSelection();
    if (!sel || sel.rangeCount === 0 || sel.isCollapsed) return null;
    const r = sel.getRangeAt(0);
    const text = sel.toString();
    // The first and last text nodes with selected characters: a triple-click ends at offset 0
    // of the next block, and ⌘A starts in <main>, so the range's own ends can mislead.
    let firstText = null, lastText = null;
    const walk = document.createTreeWalker(doc(), NodeFilter.SHOW_TEXT);
    for (let n = walk.nextNode(); n; n = walk.nextNode()) {
      if (!r.intersectsNode(n) || !n.nodeValue.trim()) continue;
      if (n === r.endContainer && r.endOffset === 0) continue;
      if (n === r.startContainer && r.startOffset >= n.nodeValue.length) continue;
      if (!firstText) firstText = n;
      lastText = n;
    }
    const a = blockOf(firstText), z = blockOf(lastText);
    if (!text.trim() || !a || !z) return null;
    const pre = document.createRange();
    pre.setStart(a, 0);
    pre.setEnd(r.startContainer, r.startOffset);
    const rest = document.createRange();
    rest.setStart(r.endContainer, r.endOffset);
    rest.setEnd(z, z.childNodes.length);
    const rect = r.getBoundingClientRect();
    return {
      text, first: +a.dataset.line, last: Math.max(+z.dataset.lineEnd, +a.dataset.line),
      before: pre.toString().slice(-20), after: rest.toString().slice(0, 20),
      x: rect.left, y: rect.top, w: rect.width, h: rect.height,
    };
  };

  document.addEventListener('keydown', (e) => {
    if (e.key !== 'Enter' || e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return;
    const s = window.kajuSelection();
    if (s) { e.preventDefault(); post(Object.assign({ type: 'selection' }, s)); }
  });

  document.addEventListener('click', (e) => {
    const mark = e.target.closest && e.target.closest('mark.kaju');
    if (mark) post({ type: 'highlight', id: mark.dataset.id });
    const a = e.target.closest && e.target.closest('a');
    if (!a) return;
    e.preventDefault();
    if (a.dataset.note !== undefined) post({ type: 'note', target: a.dataset.note, heading: a.dataset.heading || '' });
    else if (a.dataset.heading !== undefined) scrollToHeading(a.dataset.heading);
    else {
      const href = a.getAttribute('href') || '';
      if (/^https?:\/\//i.test(href)) post({ type: 'link', url: href });
    }
  }, true);
})();
