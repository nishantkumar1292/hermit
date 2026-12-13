/* Hermit Rich Agent Canvas Engine — Offline 120Hz Incremental Renderer */
(function () {
  "use strict";

  // ─── State ──────────────────────────────────────────────────────────────────
  const state = {
    theme: {
      isDark: true,
      bg: "#16171b",
      bgElevated: "#1e2026",
      surface: "rgba(255,255,255,0.065)",
      surfaceSubtle: "rgba(255,255,255,0.035)",
      border: "rgba(255,255,255,0.105)",
      borderStrong: "rgba(255,255,255,0.20)",
      fg: "#eceef2",
      fgMuted: "rgba(236,238,242,0.66)",
      fgDim: "rgba(236,238,242,0.44)",
      accent: "#6ea8fe",
      accentSoft: "rgba(110,168,254,0.15)",
      success: "#4cc38a",
      warning: "#e5b567",
      failure: "#ef6f6c",
      codeBg: "#1c1e24",
      codeBorder: "rgba(255,255,255,0.095)",
      diffAddBg: "rgba(76,195,138,0.14)",
      diffAddFg: "#5fd19a",
      diffDelBg: "rgba(239,111,108,0.15)",
      diffDelFg: "#f38481",
      searchBg: "rgba(229,181,103,0.34)",
      searchSelectedBg: "rgba(242,153,74,0.62)",
      monoFontFamily: '"SF Mono", ui-monospace, Menlo, Monaco, monospace',
      sansFontFamily: '-apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif',
      baseFontSize: 14.5,
    },
    snapshot: null,
    workingDirectory: null,
    hasHydratedSessionID: null,
    lastRunState: "idle",
    userScrolledUp: false,
    lastAtBottomPosted: true,
    // Preserve user UI toggles across incremental & full updates
    expandedThinking: new Set(),
    expandedToolGroups: new Set(),
    expandedTools: new Set(),
    widgetModeOverride: new Map(), // widgetID -> "preview" | "code"
    thinkingStartTimes: new Map(), // blockID -> performance.now()
    renderedTurnSignatures: new Map(), // turnID -> JSON string
    renderedMarkdownLengths: new Map(), // blockID -> last committed markdown text length
    // rAF streaming patch coalescing (with offscreen fallback timer)
    pendingPatches: new Map(),
    rafId: 0,
    patchFallbackTimer: 0,
    // 120Hz progressive stream reveal jobs for live chunked markdown arrivals
    streamReveals: new Map(), // blockID -> reveal job
    streamRevealRafId: 0,
    streamRevealTimerId: 0,
    // Find state
    findQuery: "",
    findMatches: [],
    findActiveIndex: -1,
    // Lightbox state
    lightboxZoom: 1,
    lightboxQuickLookPath: null,
    // Mermaid sequence & lazy loader
    mermaidCounter: 0,
    mermaidInitializedThemeKey: "",
    mermaidLoadPromise: null,
    // Registry of active sandboxed widget iframes for postMessage & hermit-widget:// mounting
    widgetFrames: new Map(), // widgetID -> HTMLIFrameElement
    pendingWidgetHTML: new Map(), // widgetID -> wrapped HTML string
    widgetRevision: 0,
    activePlanSignature: null,
    // Copyable payload cache keyed by element id
    copyPayloads: new Map(),
    copyCounter: 0,
  };

  // ─── DOM Elements ───────────────────────────────────────────────────────────
  const dom = {
    scroll: document.getElementById("canvas-scroll"),
    measure: document.getElementById("canvas-measure"),
    swarmBanner: document.getElementById("swarm-banner"),
    skillsBar: document.getElementById("skills-bar"),
    activePlanHost: document.getElementById("active-plan-host"),
    timeline: document.getElementById("timeline"),
    emptyState: document.getElementById("empty-state"),
    lightbox: document.getElementById("lightbox"),
    lightboxTitle: document.getElementById("lightbox-title"),
    lightboxStage: document.getElementById("lightbox-stage"),
    lightboxQuickLook: document.getElementById("lightbox-quicklook"),
    lightboxZoomReset: document.getElementById("lightbox-zoom-reset"),
  };

  // ─── Bridge (JS → Swift) ────────────────────────────────────────────────────
  function postToSwift(payload) {
    try {
      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.hermitCanvas) {
        window.webkit.messageHandlers.hermitCanvas.postMessage(payload);
      }
    } catch (_) {
      // Ignore outside WKWebView (e.g. headless verification).
    }
  }

  // ─── Utilities ──────────────────────────────────────────────────────────────
  function escapeHtml(text) {
    return String(text == null ? "" : text)
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
      .replace(/'/g, "&#39;");
  }

  function formatInlineCode(text) {
    return escapeHtml(text).replace(/`([^`\n]+)`/g, "<code>$1</code>");
  }

  function formatThinkingSummary(raw) {
    const firstLine = String(raw || "")
      .split(/\r?\n/)
      .map((line) => line.trim())
      .find((line) => line.length > 0);
    if (!firstLine) return "";

    let cleaned = firstLine
      .replace(/^#{1,6}\s+/, "")
      .replace(/^[-*+]\s+/, "")
      .replace(/\[([^\]\n]+)\]\([^)\n]+\)/g, "$1")
      .replace(/\*\*([^*\n]+)\*\*/g, "$1")
      .replace(/__([^_\n]+)__/g, "$1")
      .replace(/(^|[\s(])\*([^*\n]+)\*(?=[\s).,!?;:]|$)/g, "$1$2")
      .replace(/(^|[\s(])_([^_\n]+)_(?=[\s).,!?;:]|$)/g, "$1$2")
      .trim();

    if (!cleaned) return "";
    return formatInlineCode(cleaned);
  }

  function prefersReducedMotion() {
    try {
      return Boolean(window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches);
    } catch (_) {
      return false;
    }
  }

  function registerCopyPayload(text) {
    const id = "cp_" + ++state.copyCounter;
    state.copyPayloads.set(id, String(text || ""));
    return id;
  }

  function formatDuration(seconds) {
    if (seconds == null || isNaN(seconds) || seconds < 0) return "";
    if (seconds < 1) return Math.round(seconds * 1000) + "ms";
    if (seconds < 60) return seconds.toFixed(1) + "s";
    const mins = Math.floor(seconds / 60);
    const rem = Math.round(seconds % 60);
    return mins + "m " + rem + "s";
  }

  function basename(path) {
    if (!path) return "";
    const cleaned = String(path).replace(/[?#].*$/, "").replace(/\/+$/, "");
    const parts = cleaned.split("/");
    return parts[parts.length - 1] || cleaned;
  }

  // ─── Media & Link Helpers ───────────────────────────────────────────────────
  const IMAGE_EXTS = new Set(["png", "jpg", "jpeg", "gif", "webp", "avif", "svg", "ico", "bmp", "tif", "tiff", "heic"]);
  const VIDEO_EXTS = new Set(["mp4", "m4v", "mov", "webm", "ogv", "mkv"]);
  const AUDIO_EXTS = new Set(["mp3", "m4a", "wav", "ogg", "oga", "flac", "aac", "opus", "aif", "aiff"]);
  const DOCUMENT_EXTS = new Set(["md", "markdown", "txt", "rst", "json", "yaml", "yml", "toml", "csv", "tsv", "log"]);

  function fileExtension(target) {
    if (!target) return "";
    const cleaned = String(target).split(/[?#]/)[0];
    const lastDot = cleaned.lastIndexOf(".");
    if (lastDot < 0) return "";
    return cleaned.slice(lastDot + 1).toLowerCase();
  }

  function mediaKindFromPath(target) {
    const ext = fileExtension(target);
    if (IMAGE_EXTS.has(ext)) return "image";
    if (VIDEO_EXTS.has(ext)) return "video";
    if (AUDIO_EXTS.has(ext)) return "audio";
    if (ext === "pdf") return "pdf";
    if (DOCUMENT_EXTS.has(ext)) return "document";
    return "other";
  }

  function isExternalHttpUrl(href) {
    return /^https?:\/\//i.test(href || "");
  }

  function normalizeLocalPath(rawPath) {
    if (!rawPath) return null;
    let p = String(rawPath).trim();
    if (!p) return null;
    if (/^file:\/\//i.test(p)) {
      try {
        p = decodeURIComponent(p.replace(/^file:\/\//i, ""));
      } catch (_) {
        p = p.replace(/^file:\/\//i, "");
      }
      // Strip trailing #L... or :line:col for media resolution
      p = p.replace(/#L\d+(?:-L\d+)?$/, "");
    }
    if (p.startsWith("/") || p.startsWith("~/")) return p;
    if (state.workingDirectory && !/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(p)) {
      const base = state.workingDirectory.replace(/\/+$/, "");
      return base + "/" + p.replace(/^\.\//, "");
    }
    return p;
  }

  function toMediaSrc(rawTarget) {
    if (!rawTarget) return "";
    const trimmed = String(rawTarget).trim();
    if (/^(https?:|data:|blob:|hermit-media:)/i.test(trimmed)) {
      return trimmed;
    }
    const normalized = normalizeLocalPath(trimmed);
    if (!normalized) return trimmed;
    return "hermit-media://local?path=" + encodeURIComponent(normalized);
  }

  function parseFileLink(rawText) {
    if (!rawText) return null;
    const trimmed = String(rawText).trim();
    if (!trimmed) return null;
    if (/^file:\/\//i.test(trimmed)) {
      let path = trimmed;
      let line = null;
      let column = null;
      const hashMatch = path.match(/#L(\d+)(?:-L\d+)?$/);
      if (hashMatch) {
        line = parseInt(hashMatch[1], 10);
        path = path.slice(0, hashMatch.index);
      } else {
        const lineMatch = path.match(/:(\d+)(?::(\d+))?$/);
        if (lineMatch) {
          line = parseInt(lineMatch[1], 10) || null;
          column = lineMatch[2] ? parseInt(lineMatch[2], 10) : null;
          path = path.slice(0, lineMatch.index);
        }
      }
      return { filePath: normalizeLocalPath(path), line, column };
    }
    if (/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//.test(trimmed) || /^mailto:/i.test(trimmed)) {
      return null;
    }
    let path = trimmed;
    let line = null;
    let column = null;
    const lineMatch = trimmed.match(/:(\d+)(?::(\d+))?$/);
    if (lineMatch) {
      path = trimmed.slice(0, lineMatch.index);
      line = parseInt(lineMatch[1], 10) || null;
      column = lineMatch[2] ? parseInt(lineMatch[2], 10) : null;
    }
    if (!path || /^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(path)) return null;
    return { filePath: normalizeLocalPath(path), line, column };
  }

  // ─── HTML Classification & Sanitization (Matches HTMLContentClassifier.swift) ─
  const SAFE_INLINE_TAGS = new Set([
    "a", "abbr", "audio", "b", "blockquote", "br", "caption", "code", "col", "colgroup",
    "dd", "del", "details", "dfn", "dl", "dt", "em", "figcaption", "figure",
    "h1", "h2", "h3", "h4", "h5", "h6", "hr", "i", "img", "ins", "kbd",
    "li", "mark", "ol", "p", "picture", "pre", "q", "s", "samp", "small", "source",
    "span", "strong", "sub", "summary", "sup", "table", "tbody", "td", "tfoot",
    "th", "thead", "time", "tr", "u", "ul", "var", "video", "wbr",
  ]);

  const LAYOUT_STRUCTURE_TAGS = new Set([
    "article", "aside", "button", "div", "footer", "form", "header",
    "input", "label", "main", "nav", "section", "select", "textarea",
  ]);

  const FORBIDDEN_INLINE_TAGS = new Set([
    "applet", "base", "embed", "frame", "frameset", "iframe", "link",
    "meta", "object", "script", "style",
  ]);

  const SAFE_INLINE_ATTRS = new Set([
    "align", "alt", "aria-label", "checked", "class", "colspan", "controls", "data-canvas-link",
    "datetime", "dir", "disabled", "height", "href", "id", "lang", "loop", "muted", "open",
    "playsinline", "poster", "preload", "rowspan", "scope", "src", "start", "title", "type", "width",
  ]);

  function classifyHTML(html, isFencedCodeBlock) {
    const trimmed = String(html || "").trim();
    if (!trimmed) return "codeFragment";
    const lower = trimmed.toLowerCase();

    const tags = [];
    const tagRe = /<([a-z][a-z0-9-]*)(?=[\s>/])/g;
    let m;
    while ((m = tagRe.exec(lower)) !== null) {
      tags.push(m[1]);
    }
    if (tags.length === 0) return "codeFragment";

    const hasDocumentRoot =
      lower.includes("<!doctype") || /<(html|head|body|canvas)(?=[\s>/])/.test(lower);
    const hasStyleOrScript = /<(style|script)(?=[\s>/])/.test(lower);
    const hasVisualElement = tags.some((t) => !FORBIDDEN_INLINE_TAGS.has(t));

    if (hasDocumentRoot || (hasStyleOrScript && (isFencedCodeBlock || hasVisualElement))) {
      return "widgetDocument";
    }

    const hasInlineStyle = /\bstyle\s*=/.test(lower);
    const hasEventAttr = /\bon[a-z]+\s*=/.test(lower);
    const layoutCount = tags.filter((t) => LAYOUT_STRUCTURE_TAGS.has(t)).length;

    if (tags.includes("svg") && (hasInlineStyle || hasEventAttr || layoutCount >= 1)) {
      return "widgetDocument";
    }
    if (hasEventAttr && tags.length >= 2) {
      return "widgetDocument";
    }
    if (layoutCount >= 3 && (trimmed.length >= 220 || hasInlineStyle)) {
      return "widgetDocument";
    }
    if (hasInlineStyle && trimmed.length >= 260 && tags.length >= 3) {
      return "widgetDocument";
    }

    const hasForbidden = tags.some((t) => FORBIDDEN_INLINE_TAGS.has(t));
    const allSafe = tags.every((t) => SAFE_INLINE_TAGS.has(t));
    if (!isFencedCodeBlock && !hasForbidden && !hasEventAttr && allSafe) {
      return "inlineSafe";
    }
    return "codeFragment";
  }

  function isSafeUrlValue(attrName, val) {
    const trimmed = String(val || "").trim();
    if (!trimmed) return true;
    const lower = trimmed.toLowerCase();
    if (lower.startsWith("javascript:") || lower.startsWith("vbscript:") || lower.startsWith("data:text/html")) {
      return false;
    }
    if (attrName === "src" || attrName === "poster") {
      return true;
    }
    return true;
  }

  function sanitizePostMarkedDOM(root) {
    function cleanNode(node) {
      const children = Array.from(node.childNodes);
      for (const child of children) {
        if (child.nodeType !== Node.ELEMENT_NODE) continue;
        if (child.getAttribute("data-hermit-trusted") === "1") continue;

        const tag = child.tagName.toLowerCase();
        if (tag === "div" && child.classList.contains("table-scroll")) {
          cleanNode(child);
          continue;
        }
        if (tag === "input" && (child.getAttribute("type") || "").toLowerCase() === "checkbox") {
          for (const attr of Array.from(child.attributes)) {
            const name = attr.name.toLowerCase();
            if (name !== "type" && name !== "checked" && name !== "disabled") {
              child.removeAttribute(attr.name);
            }
          }
          child.setAttribute("disabled", "");
          continue;
        }
        if (FORBIDDEN_INLINE_TAGS.has(tag) || !SAFE_INLINE_TAGS.has(tag)) {
          if (FORBIDDEN_INLINE_TAGS.has(tag)) {
            child.remove();
          } else {
            cleanNode(child);
            while (child.firstChild) {
              node.insertBefore(child.firstChild, child);
            }
            child.remove();
          }
          continue;
        }
        for (const attr of Array.from(child.attributes)) {
          const name = attr.name.toLowerCase();
          if (name.startsWith("on") || !SAFE_INLINE_ATTRS.has(name) || !isSafeUrlValue(name, attr.value)) {
            child.removeAttribute(attr.name);
            continue;
          }
          if ((name === "src" || name === "poster") && (tag === "img" || tag === "video" || tag === "audio" || tag === "source")) {
            child.setAttribute(name, toMediaSrc(attr.value));
          }
        }
        if (tag === "video") {
          child.setAttribute("controls", "");
          child.setAttribute("playsinline", "");
          if (!child.getAttribute("preload")) child.setAttribute("preload", "metadata");
          child.classList.add("media-video");
        } else if (tag === "audio") {
          child.setAttribute("controls", "");
          if (!child.getAttribute("preload")) child.setAttribute("preload", "metadata");
        } else if (tag === "img") {
          if (isExternalHttpUrl(child.getAttribute("src") || "")) {
            child.setAttribute("loading", "lazy");
          }
          child.setAttribute("data-lightbox-img", "1");
        }
        cleanNode(child);
      }
    }

    cleanNode(root);
  }

  function sanitizeSVG(rawSVG) {
    const parser = new DOMParser();
    const doc = parser.parseFromString(rawSVG, "image/svg+xml");
    const svg = doc.querySelector("svg");
    if (!svg || doc.querySelector("parsererror")) {
      return null;
    }

    const forbidden = new Set(["script", "foreignobject", "iframe", "object", "embed", "audio", "video"]);
    function walk(el) {
      for (const child of Array.from(el.children)) {
        const tag = child.tagName.toLowerCase();
        if (forbidden.has(tag)) {
          child.remove();
          continue;
        }
        for (const attr of Array.from(child.attributes)) {
          const name = attr.name.toLowerCase();
          const val = attr.value.trim().toLowerCase();
          if (name.startsWith("on")) {
            child.removeAttribute(attr.name);
          } else if (
            (name === "href" || name === "xlink:href") &&
            (val.startsWith("javascript:") || val.startsWith("vbscript:") || val.startsWith("data:text/html") || val.startsWith("http:") || val.startsWith("https:"))
          ) {
            child.removeAttribute(attr.name);
          }
        }
        walk(child);
      }
    }
    for (const attr of Array.from(svg.attributes)) {
      if (attr.name.toLowerCase().startsWith("on")) svg.removeAttribute(attr.name);
    }
    walk(svg);
    return new XMLSerializer().serializeToString(svg);
  }

  const WIDGET_LOCKED_CSP =
    "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob: hermit-media:; font-src data:; media-src data: blob:; connect-src 'none'; frame-src 'none'; form-action 'none';";

  function buildSandboxedWidgetSrcdoc(rawHTML, widgetID) {
    const safeID = String(widgetID).replace(/\\/g, "\\\\").replace(/"/g, '\\"').replace(/<\//g, "<\\/");
    const t = state.theme;
    const headInject =
      '<meta charset="utf-8">' +
      '<meta http-equiv="Content-Security-Policy" content="' + WIDGET_LOCKED_CSP + '">' +
      '<style id="hermit-widget-base">' +
      ":root{color-scheme:" + (t.isDark ? "dark" : "light") + ";" +
      "--bg:" + (t.bgSolid || t.bg) + ";--surface:" + t.surface + ";--border:" + t.border + ";" +
      "--fg:" + t.fg + ";--fg-muted:" + t.fgMuted + ";--accent:" + t.accent + ";}" +
      "html,body{margin:0;padding:12px;height:auto;background:transparent;color:var(--fg);" +
      "font-family:" + t.sansFontFamily + ";font-size:14px;line-height:1.5;box-sizing:border-box;}" +
      "*,*::before,*::after{box-sizing:inherit;}" +
      "</style>";

    const resizeScript =
      "<script>(function(){var id=\"" + safeID + "\";" +
      "function postHeight(){var br=document.body?document.body.getBoundingClientRect().height:0;" +
      "var bs=document.body?document.body.scrollHeight:0;" +
      "var h=Math.ceil(Math.max(br,bs));" +
      "window.parent.postMessage({type:\"hermit-iframe-resize\",id:id,height:Math.min(Math.max(h,60),2400)},\"*\");}" +
      "window.addEventListener(\"load\",postHeight);" +
      "if(typeof ResizeObserver!==\"undefined\"){var ro=new ResizeObserver(postHeight);if(document.body)ro.observe(document.body);ro.observe(document.documentElement);}" +
      "setTimeout(postHeight,20);setTimeout(postHeight,150);})();</script>";

    const lower = rawHTML.toLowerCase();
    const headMatch = lower.match(/<head[^>]*>/);
    if (headMatch) {
      const idx = headMatch.index + headMatch[0].length;
      const withHead = rawHTML.slice(0, idx) + "\n" + headInject + "\n" + rawHTML.slice(idx);
      return injectBeforeBodyClose(withHead, resizeScript);
    }
    if (lower.includes("<!doctype") || lower.includes("<html")) {
      const htmlMatch = lower.match(/<html[^>]*>/);
      if (htmlMatch) {
        const idx = htmlMatch.index + htmlMatch[0].length;
        const withHead = rawHTML.slice(0, idx) + "\n<head>\n" + headInject + "\n</head>\n" + rawHTML.slice(idx);
        return injectBeforeBodyClose(withHead, resizeScript);
      }
    }
    return "<!doctype html><html><head>" + headInject + "</head><body>" + rawHTML + resizeScript + "</body></html>";
  }

  function injectBeforeBodyClose(html, snippet) {
    const idx = html.toLowerCase().lastIndexOf("</body>");
    if (idx >= 0) {
      return html.slice(0, idx) + "\n" + snippet + "\n" + html.slice(idx);
    }
    return html + "\n" + snippet;
  }

  // ─── Syntax Highlighting & Diff Renderer ────────────────────────────────────
  function highlightCodeLines(code, language) {
    const normalizedLang = (language || "").trim().toLowerCase();
    let highlightedHTML = "";
    try {
      if (window.hljs) {
        if (normalizedLang && window.hljs.getLanguage(normalizedLang)) {
          highlightedHTML = window.hljs.highlight(code, { language: normalizedLang, ignoreIllegals: true }).value;
        } else {
          highlightedHTML = escapeHtml(code);
        }
      } else {
        highlightedHTML = escapeHtml(code);
      }
    } catch (_) {
      highlightedHTML = escapeHtml(code);
    }

    // Split highlighted HTML across lines while preserving open span tags across line breaks
    const lines = splitHighlightedHTMLIntoLines(highlightedHTML);
    return lines
      .map(
        (lineHtml, idx) =>
          '<div class="code-line"><span class="code-ln">' +
          (idx + 1) +
          '</span><span class="code-src">' +
          (lineHtml || " ") +
          "</span></div>"
      )
      .join("");
  }

  function splitHighlightedHTMLIntoLines(html) {
    const rawLines = html.replace(/\r\n/g, "\n").split("\n");
    if (rawLines.length > 1 && rawLines[rawLines.length - 1] === "") {
      rawLines.pop();
    }
    const openSpans = [];
    return rawLines.map((line) => {
      const prefix = openSpans.join("");
      const tagRe = /<\/?span\b[^>]*>/g;
      let match;
      while ((match = tagRe.exec(line)) !== null) {
        if (match[0].startsWith("</")) {
          openSpans.pop();
        } else {
          openSpans.push(match[0]);
        }
      }
      const suffix = "</span>".repeat(openSpans.length);
      return prefix + line + suffix;
    });
  }

  function renderCodeCard(code, language, options) {
    const opts = options || {};
    const displayLang = (language || "text").toLowerCase();
    const copyID = registerCopyPayload(code);
    const previewButton = opts.allowPreviewToggle
      ? '<button class="card-action-btn" type="button" data-action="toggle-widget-mode" data-widget-id="' +
        escapeHtml(opts.widgetID) +
        '" data-mode="preview">Preview</button>'
      : "";

    return (
      '<div class="code-card" data-hermit-trusted="1">' +
      '<div class="card-header">' +
      '<div class="card-header-left">' +
      '<span class="card-lang-badge">' + escapeHtml(displayLang) + "</span>" +
      "</div>" +
      '<div class="card-header-actions">' +
      previewButton +
      '<button class="card-action-btn" type="button" data-action="copy" data-copy-id="' + copyID + '">Copy</button>' +
      "</div>" +
      "</div>" +
      '<div class="code-scroll"><div class="code-table">' +
      highlightCodeLines(code, displayLang) +
      "</div></div>" +
      "</div>"
    );
  }

  function parseUnifiedDiffStats(diffText) {
    let additions = 0;
    let deletions = 0;
    let detectedPath = null;
    const lines = String(diffText || "").replace(/\r\n/g, "\n").split("\n");
    for (const line of lines) {
      if (line.startsWith("+++ ")) {
        const candidate = line.slice(4).trim().replace(/^b\//, "");
        if (candidate && candidate !== "/dev/null") detectedPath = candidate;
      } else if (line.startsWith("+") && !line.startsWith("+++")) {
        additions++;
      } else if (line.startsWith("-") && !line.startsWith("---")) {
        deletions++;
      }
    }
    return { additions, deletions, detectedPath };
  }

  function renderDiffCard(diffObj) {
    const rawDiff = String(diffObj.unifiedDiff || "");
    const stats = parseUnifiedDiffStats(rawDiff);
    const filePath = diffObj.filePath || stats.detectedPath || "diff";
    const additions = diffObj.additions || stats.additions;
    const deletions = diffObj.deletions || stats.deletions;
    const copyID = registerCopyPayload(rawDiff);

    const lines = rawDiff.replace(/\r\n/g, "\n").split("\n");
    if (lines.length > 1 && lines[lines.length - 1] === "") lines.pop();

    let oldLine = 0;
    let newLine = 0;
    let inHunk = false;
    const rows = [];

    for (const line of lines) {
      if (line.startsWith("diff --git ") || line.startsWith("index ") || line.startsWith("--- ") || line.startsWith("+++ ")) {
        continue;
      }
      const hunkMatch = line.match(/^@@\s+-(\d+)(?:,\d+)?\s+\+(\d+)(?:,\d+)?\s+@@(.*)$/);
      if (hunkMatch) {
        oldLine = parseInt(hunkMatch[1], 10);
        newLine = parseInt(hunkMatch[2], 10);
        inHunk = true;
        rows.push(
          '<div class="diff-row is-hunk">' +
          '<span class="diff-gutter">…</span>' +
          '<span class="diff-gutter">…</span>' +
          '<span class="diff-sign"></span>' +
          '<span class="diff-text">' + escapeHtml(line) + "</span>" +
          "</div>"
        );
        continue;
      }

      if (line.startsWith("+")) {
        const n = inHunk ? newLine++ : "";
        rows.push(
          '<div class="diff-row is-add">' +
          '<span class="diff-gutter"></span>' +
          '<span class="diff-gutter">' + n + "</span>" +
          '<span class="diff-sign">+</span>' +
          '<span class="diff-text">' + escapeHtml(line.slice(1)) + "</span>" +
          "</div>"
        );
      } else if (line.startsWith("-")) {
        const o = inHunk ? oldLine++ : "";
        rows.push(
          '<div class="diff-row is-del">' +
          '<span class="diff-gutter">' + o + "</span>" +
          '<span class="diff-gutter"></span>' +
          '<span class="diff-sign">−</span>' +
          '<span class="diff-text">' + escapeHtml(line.slice(1)) + "</span>" +
          "</div>"
        );
      } else {
        const o = inHunk ? oldLine++ : "";
        const n = inHunk ? newLine++ : "";
        const content = line.startsWith(" ") ? line.slice(1) : line;
        rows.push(
          '<div class="diff-row">' +
          '<span class="diff-gutter">' + o + "</span>" +
          '<span class="diff-gutter">' + n + "</span>" +
          '<span class="diff-sign"> </span>' +
          '<span class="diff-text">' + escapeHtml(content) + "</span>" +
          "</div>"
        );
      }
    }

    const headerTitle =
      filePath !== "diff"
        ? '<button class="card-file-link" type="button" data-action="open-file" data-file-path="' +
          escapeHtml(filePath) +
          '">' +
          escapeHtml(filePath) +
          "</button>"
        : '<span class="card-lang-badge">diff</span>';

    const statHtml =
      additions > 0 || deletions > 0
        ? '<span class="diff-stat">' +
          (additions > 0 ? '<span class="diff-stat-add">+' + additions + "</span>" : "") +
          (deletions > 0 ? '<span class="diff-stat-del">−' + deletions + "</span>" : "") +
          "</span>"
        : "";

    return (
      '<div class="code-card diff-card" data-hermit-trusted="1">' +
      '<div class="card-header">' +
      '<div class="card-header-left">' + headerTitle + statHtml + "</div>" +
      '<div class="card-header-actions">' +
      '<button class="card-action-btn" type="button" data-action="copy" data-copy-id="' + copyID + '">Copy</button>' +
      "</div>" +
      "</div>" +
      '<div class="diff-body"><div class="diff-table">' +
      rows.join("") +
      "</div></div>" +
      "</div>"
    );
  }

  // ─── Rich Media Cards (Image, Video, Audio, PDF, Document) ──────────────────
  function renderMediaCard(kind, target, title, summary) {
    const src = toMediaSrc(target);
    const localPath = isExternalHttpUrl(target) ? null : normalizeLocalPath(target);
    const displayName = title || basename(target) || "Media";
    const resolvedKind = kind && kind !== "other" ? kind : mediaKindFromPath(target);
    const qlButton = localPath
      ? '<button class="card-action-btn" type="button" data-action="quicklook" data-path="' +
        escapeHtml(localPath) +
        '">QuickLook</button>'
      : "";

    if (resolvedKind === "video") {
      return (
        '<figure class="media-figure" data-hermit-trusted="1">' +
        '<video class="media-video" controls playsinline preload="metadata" src="' + escapeHtml(src) + '"></video>' +
        '<figcaption class="media-caption">' +
        '<span class="media-caption-name">' + escapeHtml(displayName) + "</span>" +
        qlButton +
        "</figcaption>" +
        "</figure>"
      );
    }

    if (resolvedKind === "audio") {
      return (
        '<figure class="media-figure" data-hermit-trusted="1">' +
        '<div class="media-audio-wrap">' +
        '<audio controls preload="metadata" src="' + escapeHtml(src) + '"></audio>' +
        "</div>" +
        '<figcaption class="media-caption">' +
        '<span class="media-caption-name">' + escapeHtml(displayName) + "</span>" +
        qlButton +
        "</figcaption>" +
        "</figure>"
      );
    }

    if (resolvedKind === "pdf") {
      const actionAttr = localPath
        ? 'data-action="quicklook" data-path="' + escapeHtml(localPath) + '"'
        : 'data-action="open-url" data-url="' + escapeHtml(target) + '"';
      return (
        '<div class="pdf-card" data-hermit-trusted="1">' +
        '<div class="pdf-card-left">' +
        '<div class="pdf-badge">PDF</div>' +
        '<div class="pdf-meta">' +
        '<div class="pdf-title">' + escapeHtml(displayName) + "</div>" +
        '<div class="pdf-path">' + escapeHtml(summary || localPath || target) + "</div>" +
        "</div>" +
        "</div>" +
        '<button class="pill-btn" type="button" ' + actionAttr + ">Open in QuickLook</button>" +
        "</div>"
      );
    }

    if (resolvedKind === "image") {
      return (
        '<figure class="media-figure" data-hermit-trusted="1">' +
        '<div class="media-image-wrap" data-action="lightbox-image" data-src="' +
        escapeHtml(src) +
        '" data-title="' +
        escapeHtml(displayName) +
        '" data-path="' +
        escapeHtml(localPath || "") +
        '">' +
        '<img' + (isExternalHttpUrl(target) ? ' loading="lazy"' : '') + ' src="' + escapeHtml(src) + '" alt="' + escapeHtml(displayName) + '">' +
        "</div>" +
        '<figcaption class="media-caption">' +
        '<span class="media-caption-name">' + escapeHtml(displayName) + "</span>" +
        qlButton +
        "</figcaption>" +
        "</figure>"
      );
    }

    // Explicit document / artifact card — never fall through unknown kinds to <img>.
    const ext = fileExtension(target || displayName);
    const badgeLabel = ext ? ext.slice(0, 4).toUpperCase() : "FILE";
    const openAttr = localPath
      ? 'data-action="open-file" data-file-path="' + escapeHtml(localPath) + '"'
      : 'data-action="open-url" data-url="' + escapeHtml(target) + '"';
    const quickLookBtn = localPath
      ? '<button class="card-action-btn" type="button" data-action="quicklook" data-path="' +
        escapeHtml(localPath) +
        '">QuickLook</button>'
      : "";
    return (
      '<div class="document-card" data-hermit-trusted="1">' +
      '<div class="document-card-left">' +
      '<div class="doc-badge">' + escapeHtml(badgeLabel) + "</div>" +
      '<div class="pdf-meta">' +
      '<div class="pdf-title">' + escapeHtml(displayName) + "</div>" +
      '<div class="pdf-path">' + escapeHtml(summary || localPath || target) + "</div>" +
      "</div>" +
      "</div>" +
      '<div class="document-card-actions">' +
      quickLookBtn +
      '<button class="pill-btn" type="button" ' + openAttr + ">Open</button>" +
      "</div>" +
      "</div>"
    );
  }

  // ─── Rich Widget Cards (Mermaid, SVG, Sandboxed HTML) ───────────────────────
  function renderWidgetCard(widgetID, kind, source, defaultMode, isStreaming) {
    const mode = state.widgetModeOverride.get(widgetID) || defaultMode;
    const copyID = registerCopyPayload(source);

    if (kind === "html-fragment" && mode === "code") {
      return renderCodeCard(source, "html", { allowPreviewToggle: true, widgetID });
    }

    const badgeLabel =
      kind === "mermaid" ? "Mermaid" : kind === "svg" ? "SVG" : "HTML Preview";
    const showZoom = (kind === "mermaid" || kind === "svg") && mode === "preview";

    let bodyHTML = "";
    if (mode === "code") {
      const lang = kind === "mermaid" ? "plaintext" : "xml";
      bodyHTML =
        '<div class="code-scroll"><div class="code-table">' +
        highlightCodeLines(source, lang) +
        "</div></div>";
    } else if (kind === "mermaid") {
      if (isStreaming) {
        bodyHTML =
          '<div class="code-scroll"><div class="code-table">' +
          highlightCodeLines(source, "plaintext") +
          "</div></div>";
      } else {
        bodyHTML =
          '<div class="rich-preview-stage mermaid-stage" data-mermaid-pending="1" data-widget-id="' +
          escapeHtml(widgetID) +
          '" data-mermaid-source="' +
          escapeHtml(source) +
          '">' +
          '<span style="color:var(--fg-dim);font-size:12px;">Rendering diagram…</span>' +
          "</div>";
      }
    } else if (kind === "svg") {
      const cleanSVG = sanitizeSVG(source);
      if (cleanSVG) {
        bodyHTML =
          '<div class="rich-preview-stage mermaid-stage" data-action="lightbox-svg" data-title="SVG Preview">' +
          cleanSVG +
          "</div>";
      } else {
        bodyHTML = '<div class="rich-preview-stage"><div class="mermaid-error">Unable to render SVG markup.</div></div>';
      }
    } else {
      // Sandboxed HTML widget iframe mounted over hermit-widget:// with independent locked HTTP CSP
      const wrappedHTML = buildSandboxedWidgetSrcdoc(source, widgetID);
      state.pendingWidgetHTML.set(widgetID, wrappedHTML);
      bodyHTML =
        '<iframe class="widget-frame" data-widget-frame="' +
        escapeHtml(widgetID) +
        '" data-widget-pending="1" sandbox="allow-scripts" referrerpolicy="no-referrer" src="about:blank"></iframe>';
    }

    return (
      '<div class="rich-card" data-hermit-trusted="1" data-widget-card="' + escapeHtml(widgetID) + '" data-widget-kind="' + escapeHtml(kind) + '">' +
      '<div class="card-header">' +
      '<div class="card-header-left">' +
      '<span class="card-lang-badge">' + escapeHtml(badgeLabel) + "</span>" +
      "</div>" +
      '<div class="card-header-actions">' +
      '<div class="segmented-pill" role="tablist">' +
      '<button class="segmented-btn' + (mode === "preview" ? " is-active" : "") + '" type="button" data-action="toggle-widget-mode" data-widget-id="' + escapeHtml(widgetID) + '" data-mode="preview">Preview</button>' +
      '<button class="segmented-btn' + (mode === "code" ? " is-active" : "") + '" type="button" data-action="toggle-widget-mode" data-widget-id="' + escapeHtml(widgetID) + '" data-mode="code">Code</button>' +
      "</div>" +
      (showZoom
        ? '<button class="card-action-btn" type="button" data-action="zoom-widget" data-widget-id="' + escapeHtml(widgetID) + '">Zoom</button>'
        : "") +
      '<button class="card-action-btn" type="button" data-action="copy" data-copy-id="' + copyID + '">Copy</button>' +
      "</div>" +
      "</div>" +
      bodyHTML +
      "</div>"
    );
  }

  // ─── Markdown + LaTeX + Footnotes + Callouts Pipeline ───────────────────────
  function preprocessFootnotes(markdown) {
    const definitions = new Map();
    const defLines = [];
    const lines = String(markdown || "").replace(/\r\n/g, "\n").split("\n");
    let inFence = false;
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i];
      if (/^\s*(`{3,}|~{3,})/.test(line)) {
        inFence = !inFence;
        defLines.push(line);
        continue;
      }
      if (!inFence) {
        const m = line.match(/^\[\^([^\]]+)\]:\s*(.*)$/);
        if (m) {
          definitions.set(m[1], m[2]);
          continue;
        }
      }
      defLines.push(line);
    }

    if (definitions.size === 0) {
      return { text: markdown, footnotesHTML: "" };
    }

    const order = [];
    const replaced = defLines.join("\n").replace(/\[\^([^\]]+)\]/g, (full, id) => {
      if (!definitions.has(id)) return full;
      let idx = order.indexOf(id);
      if (idx < 0) {
        order.push(id);
        idx = order.length - 1;
      }
      return '<sup class="footnote-ref"><a href="#fn-' + escapeHtml(id) + '">[' + (idx + 1) + "]</a></sup>";
    });

    if (order.length === 0) {
      return { text: markdown, footnotesHTML: "" };
    }

    const items = order
      .map((id) => '<li id="fn-' + escapeHtml(id) + '">' + escapeHtml(definitions.get(id)) + "</li>")
      .join("");
    return {
      text: replaced,
      footnotesHTML: '<section class="footnotes-section" data-hermit-trusted="1"><ol>' + items + "</ol></section>",
    };
  }

  function extractMathExpressions(markdown) {
    const mathEntries = [];
    const protectedBlocks = [];

    // 1. Temporarily mask fenced code blocks and inline code spans so math regex skips them
    let work = String(markdown || "").replace(
      /(^|\n)([ \t]*)(`{3,}|~{3,})[^\n]*\n[\s\S]*?(?:\n[ \t]*\3[ \t]*(?=\n|$)|$)/g,
      (m) => {
        const token = "@@HERMIT_CODE_" + protectedBlocks.length + "@@";
        protectedBlocks.push(m);
        return token;
      }
    );

    work = work.replace(/(`+)([^`\n]+?)\1/g, (m) => {
      const token = "@@HERMIT_CODE_" + protectedBlocks.length + "@@";
      protectedBlocks.push(m);
      return token;
    });

    function stashMath(expr, displayMode) {
      const token = "@@HERMIT_MATH_" + mathEntries.length + "@@";
      mathEntries.push({ expr: expr.trim(), displayMode });
      return token;
    }

    // 2. Display math: $$...$$ and \[...\]
    work = work.replace(/\$\$([\s\S]+?)\$\$/g, (_, expr) => stashMath(expr, true));
    work = work.replace(/\\\[([\s\S]+?)\\\]/g, (_, expr) => stashMath(expr, true));

    // 3. Inline math: \(...\) and smart $...$ (guarding against currency like $5 or $10 to $20)
    work = work.replace(/\\\(([^\n]+?)\\\)/g, (_, expr) => stashMath(expr, false));
    work = work.replace(/(^|[^\\$])\$([^\s$](?:[^$\n]*?[^\s$])?)\$(?!\d)/g, (full, prefix, expr) => {
      // Avoid matching currency pairs such as "$10 and $20"
      if (/^\d[\d,.]*$/.test(expr.trim())) return full;
      return prefix + stashMath(expr, false);
    });

    // 4. Restore code blocks & inline code
    work = work.replace(/@@HERMIT_CODE_(\d+)@@/g, (_, idx) => protectedBlocks[parseInt(idx, 10)] || "");
    return { text: work, mathEntries };
  }

  function restoreMathExpressions(html, mathEntries) {
    if (!mathEntries.length) return html;
    return html.replace(/@@HERMIT_MATH_(\d+)@@/g, (_, idxStr) => {
      const entry = mathEntries[parseInt(idxStr, 10)];
      if (!entry) return "";
      if (window.katex && typeof window.katex.renderToString === "function") {
        try {
          const rendered = window.katex.renderToString(entry.expr, {
            displayMode: entry.displayMode,
            throwOnError: true,
            strict: false,
            trust: false,
          });
          return entry.displayMode
            ? '<div class="math-display" data-hermit-trusted="1">' + rendered + "</div>"
            : '<span class="math-inline" data-hermit-trusted="1">' + rendered + "</span>";
        } catch (_) {
          // Graceful fallback showing raw LaTeX source on syntax error
        }
      }
      const raw = entry.displayMode ? "$$" + entry.expr + "$$" : "$" + entry.expr + "$";
      return entry.displayMode
        ? '<div class="math-display" data-hermit-trusted="1"><code class="math-fallback">' + escapeHtml(raw) + "</code></div>"
        : '<code class="math-fallback" data-hermit-trusted="1">' + escapeHtml(raw) + "</code>";
    });
  }

  function transformCallouts(container) {
    const quotes = Array.from(container.querySelectorAll("blockquote"));
    const calloutTypes = {
      NOTE: { cls: "callout-note", label: "Note", icon: "ℹ" },
      TIP: { cls: "callout-tip", label: "Tip", icon: "✦" },
      IMPORTANT: { cls: "callout-important", label: "Important", icon: "◆" },
      WARNING: { cls: "callout-warning", label: "Warning", icon: "▲" },
      CAUTION: { cls: "callout-caution", label: "Caution", icon: "!" },
    };

    for (const bq of quotes) {
      const firstP = bq.querySelector("p");
      if (!firstP) continue;
      const match = firstP.innerHTML.match(/^\s*\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\](?:<br\s*\/?>|\s*\n|\s+)?/i);
      if (!match) continue;

      const key = match[1].toUpperCase();
      const spec = calloutTypes[key];
      firstP.innerHTML = firstP.innerHTML.slice(match[0].length);
      if (!firstP.innerHTML.trim()) firstP.remove();

      const wrapper = document.createElement("div");
      wrapper.className = "callout " + spec.cls;
      wrapper.innerHTML =
        '<div class="callout-title"><span aria-hidden="true">' +
        spec.icon +
        "</span><span>" +
        spec.label +
        '</span></div><div class="callout-body">' +
        bq.innerHTML +
        "</div>";
      bq.replaceWith(wrapper);
    }
  }

  function renderMarkdownToHTML(markdown, blockID, isStreaming) {
    if (!markdown) return "";
    const { text: withoutFootnotes, footnotesHTML } = preprocessFootnotes(markdown);
    const { text: prepared, mathEntries } = extractMathExpressions(withoutFootnotes);

    let widgetIndex = 0;
    const renderer = new window.marked.Renderer();

    renderer.code = function (token) {
      const text = typeof token === "string" ? token : token.text || "";
      const lang = (typeof token === "object" && token.lang ? token.lang : "").trim().split(/\s+/)[0].toLowerCase();

      if (lang === "mermaid") {
        const wID = blockID + ":mermaid:" + widgetIndex++;
        return renderWidgetCard(wID, "mermaid", text, "preview", isStreaming);
      }
      if (lang === "svg") {
        const wID = blockID + ":svg:" + widgetIndex++;
        return renderWidgetCard(wID, "svg", text, "preview", isStreaming);
      }
      if (lang === "diff" || lang === "patch") {
        return renderDiffCard({ unifiedDiff: text });
      }
      if (lang === "html" || lang === "htm") {
        const classification = classifyHTML(text, true);
        const wID = blockID + ":html:" + widgetIndex++;
        if (classification === "widgetDocument") {
          return renderWidgetCard(wID, "html", text, "preview", isStreaming);
        }
        return renderWidgetCard(wID, "html-fragment", text, "code", isStreaming);
      }
      return renderCodeCard(text, lang || "plaintext");
    };

    renderer.table = function (token) {
      const origTable = window.marked.Renderer.prototype.table.call(this, token);
      return '<div class="table-scroll">' + origTable + "</div>";
    };

    renderer.image = function (token) {
      const href = typeof token === "string" ? token : token.href || "";
      const text = typeof token === "object" ? token.text || token.title || "" : "";
      const kind = mediaKindFromPath(href);
      if (kind === "video" || kind === "audio" || kind === "pdf") {
        return renderMediaCard(kind, href, text);
      }
      return renderMediaCard("image", href, text);
    };

    renderer.link = function (token) {
      const href = typeof token === "string" ? token : token.href || "";
      const title = typeof token === "object" ? token.title || "" : "";
      const label = typeof token === "object" && token.tokens ? this.parser.parseInline(token.tokens) : escapeHtml(token.text || href);
      const plainLabel = typeof token === "object" ? token.text || "" : "";

      // Promote local or file:// media links to native inline players / cards
      const kind = mediaKindFromPath(href);
      if (
        (kind === "video" || kind === "audio" || kind === "pdf") &&
        (!isExternalHttpUrl(href) || /^file:\/\//i.test(href))
      ) {
        return renderMediaCard(kind, href, plainLabel || basename(href));
      }

      const titleAttr = title ? ' title="' + escapeHtml(title) + '"' : "";
      return '<a href="' + escapeHtml(href) + '" data-canvas-link="' + escapeHtml(href) + '"' + titleAttr + ">" + label + "</a>";
    };

    renderer.html = function (token) {
      const raw = typeof token === "string" ? token : token.text || "";
      const trimmed = raw.trim();
      if (!trimmed) return "";

      // Standalone <svg> block
      if (/^<svg[\s>]/i.test(trimmed) && /<\/svg>\s*$/i.test(trimmed)) {
        const wID = blockID + ":rawsvg:" + widgetIndex++;
        return renderWidgetCard(wID, "svg", trimmed, "preview", isStreaming);
      }

      const cls = classifyHTML(trimmed, false);
      if (cls === "widgetDocument") {
        const wID = blockID + ":rawhtml:" + widgetIndex++;
        return renderWidgetCard(wID, "html", trimmed, "preview", isStreaming);
      }
      // Return raw inline HTML tokens intact so paired tags (<kbd>..</kbd>, <mark>..</mark>,
      // <details>..</details>) stay balanced before post-marked DOM sanitization runs once.
      return raw;
    };

    let html = "";
    try {
      html = window.marked.parse(prepared, {
        gfm: true,
        breaks: false,
        renderer,
      });
    } catch (_) {
      html = "<p>" + escapeHtml(markdown) + "</p>";
    }

    html = restoreMathExpressions(html, mathEntries);
    if (footnotesHTML) {
      html += footnotesHTML;
    }

    const temp = document.createElement("div");
    temp.innerHTML = html;
    sanitizePostMarkedDOM(temp);
    transformCallouts(temp);
    return temp.innerHTML;
  }

  // ─── Structured Timeline Block Rendering ────────────────────────────────────
  function renderPlanCard(title, steps) {
    if (!steps || !steps.length) return "";
    const doneCount = steps.filter((s) => s.status === "done").length;
    const rows = steps
      .map((step) => {
        const icon = step.status === "done" ? "✓" : step.status === "failed" ? "!" : "";
        return (
          '<li class="plan-step is-' + escapeHtml(step.status) + '">' +
          '<span class="plan-check" aria-hidden="true">' + icon + "</span>" +
          "<span>" + escapeHtml(step.title) + "</span>" +
          "</li>"
        );
      })
      .join("");

    return (
      '<div class="plan-card">' +
      '<div class="plan-header">' +
      '<span class="plan-title">' + escapeHtml(title || "Plan") + "</span>" +
      '<span class="plan-progress">' + doneCount + " / " + steps.length + "</span>" +
      "</div>" +
      '<ul class="plan-list">' + rows + "</ul>" +
      "</div>"
    );
  }

  function renderThinkingBlock(block) {
    const k = block.kind;
    const expanded = state.expandedThinking.has(block.id);
    const isComplete = Boolean(k.isComplete);
    if (!isComplete && !state.thinkingStartTimes.has(block.id)) {
      state.thinkingStartTimes.set(block.id, performance.now());
    }
    let elapsed = k.durationSeconds != null && k.durationSeconds > 0.05 ? k.durationSeconds : null;
    if (elapsed == null && !isComplete && state.thinkingStartTimes.has(block.id)) {
      elapsed = (performance.now() - state.thinkingStartTimes.get(block.id)) / 1000;
    }
    const durationText = elapsed != null && elapsed > 0.05 ? formatDuration(elapsed) : "";
    const rawSummary = String(k.summary || "").trim();

    let labelHTML = "";
    let extraSummaryHTML = "";
    if (isComplete) {
      if (!durationText && /^thought\b/i.test(rawSummary)) {
        labelHTML = formatThinkingSummary(rawSummary) || "Thought";
      } else if (durationText) {
        labelHTML = escapeHtml("Thought for " + durationText);
        if (rawSummary && !/^thought\b/i.test(rawSummary)) {
          extraSummaryHTML = formatThinkingSummary(rawSummary);
        }
      } else {
        labelHTML = "Thought";
        extraSummaryHTML = formatThinkingSummary(rawSummary);
      }
    } else {
      labelHTML = escapeHtml("Thinking…" + (durationText ? " " + durationText : ""));
      extraSummaryHTML = formatThinkingSummary(rawSummary);
    }

    const bodyHTML = expanded
      ? '<div class="thinking-body prose">' + renderMarkdownToHTML(k.text || "", block.id + ":think", !isComplete) + "</div>"
      : "";

    return (
      '<div class="thinking-block' + (expanded ? " is-expanded" : "") + '" data-block-id="' + escapeHtml(block.id) + '" data-thinking-live="' + (!isComplete ? "1" : "0") + '">' +
      '<button class="thinking-toggle" type="button" data-action="toggle-thinking" data-block-id="' + escapeHtml(block.id) + '">' +
      '<span class="chevron" aria-hidden="true">▸</span>' +
      (!isComplete ? '<span class="status-dot is-running" aria-hidden="true"></span>' : "") +
      '<span class="thinking-label">' + labelHTML + "</span>" +
      (extraSummaryHTML ? '<span class="thinking-summary">· ' + extraSummaryHTML + "</span>" : "") +
      "</button>" +
      bodyHTML +
      "</div>"
    );
  }

  function summarizeToolGroup(toolBlocks) {
    const counts = { read: 0, search: 0, edit: 0, command: 0, web: 0, mcp: 0, other: 0 };
    let totalDuration = 0;
    let runningCall = null;
    let completedCount = 0;
    let hasFailed = false;

    for (const blk of toolBlocks) {
      const tc = blk.kind.toolCall;
      const cat = tc.category || "other";
      counts[cat] = (counts[cat] || 0) + 1;
      if (tc.durationSeconds != null) totalDuration += tc.durationSeconds;
      if (tc.status === "running") runningCall = tc;
      else completedCount++;
      if (tc.status === "failed") hasFailed = true;
    }

    if (runningCall && toolBlocks.length > 1) {
      const activeText = runningCall.summary || runningCall.name || "Working…";
      const suffix = completedCount > 0 ? " (" + completedCount + " completed)" : "";
      return {
        label: activeText + suffix,
        duration: totalDuration > 0 ? formatDuration(totalDuration) : "",
        status: "running",
      };
    }

    const parts = [];
    const explored = counts.read + counts.search;
    if (explored > 0) parts.push("Explored " + explored + (explored === 1 ? " file" : " files"));
    if (counts.edit > 0) parts.push("Edited " + counts.edit + (counts.edit === 1 ? " file" : " files"));
    if (counts.command > 0) parts.push("Ran " + counts.command + (counts.command === 1 ? " command" : " commands"));
    if (counts.web > 0) parts.push("Web " + counts.web);
    if (counts.mcp > 0) parts.push("MCP " + counts.mcp);
    if (counts.other > 0) parts.push(counts.other + (counts.other === 1 ? " action" : " actions"));

    if (toolBlocks.length === 1) {
      const single = toolBlocks[0].kind.toolCall;
      return {
        label: single.summary || single.name,
        duration: formatDuration(totalDuration || single.durationSeconds),
        status: runningCall ? "running" : hasFailed ? "failed" : "succeeded",
      };
    }

    return {
      label: parts.join(" · ") || toolBlocks.length + " tool calls",
      duration: totalDuration > 0 ? formatDuration(totalDuration) : "",
      status: runningCall ? "running" : hasFailed ? "failed" : "succeeded",
    };
  }

  function renderToolGroup(groupID, toolBlocks) {
    const expanded = state.expandedToolGroups.has(groupID);
    const meta = summarizeToolGroup(toolBlocks);

    let listHTML = "";
    if (expanded) {
      const items = toolBlocks
        .map((blk) => {
          const tc = blk.kind.toolCall;
          const itemExpanded = state.expandedTools.has(tc.id);
          const statusCls = "is-" + (tc.status || "succeeded");
          const dur = formatDuration(tc.durationSeconds);

          let detailHTML = "";
          if (itemExpanded) {
            const detailParts = [];
            const paths = (tc.filePaths && tc.filePaths.length ? tc.filePaths : tc.filePath ? [tc.filePath] : []);
            if (paths.length) {
              detailParts.push(
                '<div class="user-attachments">' +
                paths
                  .map(
                    (p) =>
                      '<button class="attachment-chip" type="button" data-action="open-file" data-file-path="' +
                      escapeHtml(p) +
                      '">' +
                      escapeHtml(p) +
                      "</button>"
                  )
                  .join("") +
                "</div>"
              );
            }
            if (tc.input) {
              detailParts.push(
                '<div><div class="tool-detail-label">Input</div><pre class="tool-detail-pre">' +
                escapeHtml(tc.input) +
                "</pre></div>"
              );
            }
            if (tc.output) {
              detailParts.push(
                '<div><div class="tool-detail-label">Output' +
                (tc.exitCode != null ? " (exit " + tc.exitCode + ")" : "") +
                '</div><pre class="tool-detail-pre">' +
                escapeHtml(tc.output) +
                "</pre></div>"
              );
            }
            if (tc.diff) {
              detailParts.push(renderDiffCard({ filePath: tc.filePath || paths[0] || "diff", unifiedDiff: tc.diff }));
            }
            detailHTML = '<div class="tool-item-detail">' + detailParts.join("") + "</div>";
          }

          return (
            '<div class="tool-item' + (itemExpanded ? " is-expanded" : "") + '">' +
            '<button class="tool-item-header" type="button" data-action="toggle-tool-item" data-tool-id="' + escapeHtml(tc.id) + '">' +
            '<span class="tool-item-left">' +
            '<span class="chevron" aria-hidden="true">▸</span>' +
            '<span class="status-dot ' + statusCls + '" aria-hidden="true"></span>' +
            '<span class="tool-cat-tag">' + escapeHtml(tc.name || tc.category || "tool") + "</span>" +
            '<span class="tool-item-summary">' + escapeHtml(tc.summary || tc.filePath || "") + "</span>" +
            "</span>" +
            (dur ? '<span class="tool-group-duration">' + escapeHtml(dur) + "</span>" : "") +
            "</button>" +
            detailHTML +
            "</div>"
          );
        })
        .join("");

      listHTML = '<div class="tool-group-list">' + items + "</div>";
    }

    return (
      '<div class="tool-group' + (expanded ? " is-expanded" : "") + '" data-tool-group-id="' + escapeHtml(groupID) + '">' +
      '<button class="tool-group-header" type="button" data-action="toggle-tool-group" data-group-id="' + escapeHtml(groupID) + '">' +
      '<span class="tool-group-left">' +
      '<span class="chevron" aria-hidden="true">▸</span>' +
      '<span class="status-dot is-' + meta.status + '" aria-hidden="true"></span>' +
      '<span class="tool-group-summary">' + escapeHtml(meta.label) + "</span>" +
      "</span>" +
      (meta.duration ? '<span class="tool-group-duration">' + escapeHtml(meta.duration) + "</span>" : "") +
      "</button>" +
      listHTML +
      "</div>"
    );
  }

  function renderSubagentCard(block) {
    const ref = block.kind.subagentRef;
    const statusCls = "is-" + (ref.status || "running");
    const statusLabel =
      ref.status === "running"
        ? "Running"
        : ref.status === "waiting"
        ? "Awaiting input"
        : ref.status === "failed"
        ? "Failed"
        : "Done";

    return (
      '<div class="subagent-card" data-block-id="' + escapeHtml(block.id) + '">' +
      '<div class="subagent-left">' +
      '<span class="status-dot ' + statusCls + '" aria-hidden="true"></span>' +
      '<div class="subagent-info">' +
      '<div class="subagent-title-row">' +
      '<span class="subagent-name">' + escapeHtml(ref.name) + "</span>" +
      (ref.role ? '<span class="subagent-badge">' + escapeHtml(ref.role) + "</span>" : "") +
      (ref.modelName ? '<span class="subagent-badge">' + escapeHtml(ref.modelName) + "</span>" : "") +
      '<span class="subagent-badge">' + escapeHtml(statusLabel) + (ref.stepCount ? " · " + ref.stepCount + " steps" : "") + "</span>" +
      "</div>" +
      (ref.currentActivity ? '<div class="subagent-activity">' + escapeHtml(ref.currentActivity) + "</div>" : "") +
      "</div>" +
      "</div>" +
      '<button class="pill-btn" type="button" data-action="inspect-subagent" data-subagent-id="' +
      escapeHtml(ref.id) +
      '">Inspect Subagent →</button>' +
      "</div>"
    );
  }

  function renderSingleBlockHTML(block) {
    const k = block.kind || {};
    switch (k.type) {
      case "markdown":
        return (
          '<div class="block-markdown' + (block.isStreaming ? " is-streaming" : "") + '" data-block-id="' + escapeHtml(block.id) + '">' +
          '<div class="prose">' +
          renderMarkdownToHTML(k.text || "", block.id, Boolean(block.isStreaming)) +
          "</div>" +
          "</div>"
        );
      case "thinking":
        return renderThinkingBlock(block);
      case "diff":
        return '<div data-block-id="' + escapeHtml(block.id) + '">' + renderDiffCard(k.diff || {}) + "</div>";
      case "subagentRef":
        return renderSubagentCard(block);
      case "planChecklist": {
        const steps = k.steps || [];
        if (state.activePlanSignature && planSignature(steps) === state.activePlanSignature) {
          return "";
        }
        return '<div data-block-id="' + escapeHtml(block.id) + '">' + renderPlanCard(k.title, steps) + "</div>";
      }
      case "mediaArtifact": {
        const a = k.mediaArtifact || {};
        const target = a.path || a.url || "";
        return (
          '<div data-block-id="' + escapeHtml(block.id) + '">' +
          renderMediaCard(a.kind || mediaKindFromPath(target), target, a.title, a.summary) +
          "</div>"
        );
      }
      case "systemNotice": {
        const levelMap = {
          info: { cls: "callout-note", label: "Info", icon: "ℹ" },
          tip: { cls: "callout-tip", label: "Tip", icon: "✦" },
          warning: { cls: "callout-warning", label: "Warning", icon: "▲" },
          error: { cls: "callout-caution", label: "Error", icon: "!" },
        };
        const spec = levelMap[k.level] || levelMap.info;
        return (
          '<div class="callout ' + spec.cls + '" data-block-id="' + escapeHtml(block.id) + '">' +
          '<div class="callout-title"><span aria-hidden="true">' + spec.icon + "</span><span>" + escapeHtml(k.title || spec.label) + "</span></div>" +
          '<div class="callout-body">' + formatInlineCode(k.message || "") + "</div>" +
          "</div>"
        );
      }
      default:
        return "";
    }
  }

  function buildUserPromptHTML(turn) {
    if (!turn.userPrompt && !(turn.attachments && turn.attachments.length)) {
      return "";
    }
    const attHTML = (turn.attachments || [])
      .map((a) => {
        const pathAttr = a.path ? ' data-action="quicklook" data-path="' + escapeHtml(a.path) + '"' : "";
        return '<button class="attachment-chip" type="button"' + pathAttr + ">" + escapeHtml(a.name) + "</button>";
      })
      .join("");

    return (
      '<div class="user-prompt">' +
      (turn.userPrompt ? '<div class="user-prompt-text">' + escapeHtml(turn.userPrompt) + "</div>" : "") +
      (attHTML ? '<div class="user-attachments">' + attHTML + "</div>" : "") +
      "</div>"
    );
  }

  function buildTurnFooterText(tokenUsage) {
    if (!tokenUsage || !(tokenUsage.inputTokens || tokenUsage.outputTokens || tokenUsage.costUSD)) {
      return "";
    }
    const meta = [];
    if (tokenUsage.inputTokens != null) meta.push(tokenUsage.inputTokens.toLocaleString() + " in");
    if (tokenUsage.outputTokens != null) meta.push(tokenUsage.outputTokens.toLocaleString() + " out");
    if (tokenUsage.costUSD != null) meta.push("$" + tokenUsage.costUSD.toFixed(4));
    return meta.join(" · ");
  }

  function updateTurnFooter(turnEl, tokenUsage) {
    if (!turnEl) return;
    const text = buildTurnFooterText(tokenUsage);
    let footer = turnEl.querySelector(":scope > .turn-footer");
    if (!text) {
      if (footer) footer.remove();
      return;
    }
    if (!footer) {
      footer = document.createElement("div");
      footer.className = "turn-footer";
      turnEl.appendChild(footer);
    }
    if (footer.textContent !== text) {
      footer.textContent = text;
    }
  }

  function blockWidgetModeSignature(blockID) {
    const prefix = blockID + ":";
    const overrides = [];
    for (const [k, v] of state.widgetModeOverride.entries()) {
      if (k.startsWith(prefix)) overrides.push(k + "=" + v);
    }
    return overrides.length ? overrides.sort().join(",") : "";
  }

  function buildTurnRenderItems(turn) {
    const blocks = turn.blocks || [];
    const items = [];
    let i = 0;
    while (i < blocks.length) {
      if (blocks[i].kind && blocks[i].kind.type === "toolCall") {
        const group = [];
        const firstID = blocks[i].id;
        while (i < blocks.length && blocks[i].kind && blocks[i].kind.type === "toolCall") {
          group.push(blocks[i]);
          i++;
        }
        const groupID = turn.id + ":tg:" + firstID;
        const expanded = state.expandedToolGroups.has(groupID);
        const expandedToolIDs = expanded
          ? group.filter((b) => state.expandedTools.has(b.kind.toolCall.id)).map((b) => b.kind.toolCall.id)
          : [];
        items.push({
          key: "tg:" + firstID,
          type: "toolGroup",
          groupID,
          blocks: group,
          sig: JSON.stringify([group, expanded, expandedToolIDs]),
        });
      } else {
        const blk = blocks[i];
        const k = blk.kind || {};
        if (k.type === "planChecklist" && state.activePlanSignature && planSignature(k.steps || []) === state.activePlanSignature) {
          i++;
          continue;
        }
        const uiState =
          k.type === "thinking"
            ? state.expandedThinking.has(blk.id)
            : k.type === "markdown"
            ? blockWidgetModeSignature(blk.id)
            : null;
        items.push({
          key: "blk:" + blk.id,
          type: "block",
          block: blk,
          sig: JSON.stringify([blk, uiState]),
        });
        i++;
      }
    }
    return items;
  }

  function renderTurnItemNode(item) {
    const wrapper = document.createElement("div");
    if (item.type === "toolGroup") {
      wrapper.innerHTML = renderToolGroup(item.groupID, item.blocks);
    } else {
      wrapper.innerHTML = renderSingleBlockHTML(item.block);
    }
    const el = wrapper.firstElementChild;
    if (!el) return null;
    el.dataset.reconcileKey = item.key;
    el.dataset.reconcileSig = item.sig;
    return el;
  }

  function syncLiveActivityIndicator(turnEl, turn, isLastTurn) {
    if (!turnEl) return;
    const blocksHost = turnEl.querySelector(":scope > .turn-blocks");
    if (!blocksHost) return;
    const existing = blocksHost.querySelector(":scope > .live-activity-indicator");

    const runStateName = state.snapshot && state.snapshot.runState ? state.snapshot.runState.state : "idle";
    const blocks = (turn && turn.blocks) || [];
    const lastBlock = blocks.length ? blocks[blocks.length - 1] : null;
    const lastIsLive = Boolean(
      lastBlock &&
        (lastBlock.isStreaming ||
          (lastBlock.kind && lastBlock.kind.type === "toolCall" && lastBlock.kind.toolCall && lastBlock.kind.toolCall.status === "running") ||
          (lastBlock.kind && lastBlock.kind.type === "thinking" && !lastBlock.kind.isComplete))
    );
    const shouldShow = Boolean(
      isLastTurn &&
        runStateName === "running" &&
        turn &&
        turn.isStreaming &&
        !lastIsLive &&
        state.streamReveals.size === 0
    );

    if (shouldShow) {
      if (!existing) {
        const indicator = document.createElement("div");
        indicator.className = "live-activity-indicator";
        indicator.setAttribute("aria-live", "polite");
        indicator.innerHTML =
          '<span class="live-pulse-dots" aria-hidden="true"><span></span><span></span><span></span></span>' +
          '<span class="live-activity-label">Generating…</span>';
        blocksHost.appendChild(indicator);
      } else if (existing !== blocksHost.lastElementChild) {
        blocksHost.appendChild(existing);
      }
    } else if (existing) {
      existing.remove();
    }
  }

  function renderTurnElement(turn, isLastTurn) {
    const el = document.createElement("article");
    el.className = "turn";
    el.dataset.turnId = turn.id;
    const promptSig = JSON.stringify([turn.userPrompt || null, turn.attachments || []]);
    el.dataset.promptSig = promptSig;

    const promptHTML = buildUserPromptHTML(turn);
    if (promptHTML) {
      const wrap = document.createElement("div");
      wrap.innerHTML = promptHTML;
      if (wrap.firstElementChild) el.appendChild(wrap.firstElementChild);
    }

    const blocksHost = document.createElement("div");
    blocksHost.className = "turn-blocks";
    const items = buildTurnRenderItems(turn);
    for (const item of items) {
      const node = renderTurnItemNode(item);
      if (node) blocksHost.appendChild(node);
      if (item.type === "block" && item.block.kind && item.block.kind.type === "markdown") {
        state.renderedMarkdownLengths.set(item.block.id, (item.block.kind.text || "").length);
      }
    }
    el.appendChild(blocksHost);

    updateTurnFooter(el, turn.tokenUsage);
    syncLiveActivityIndicator(el, turn, Boolean(isLastTurn));
    return el;
  }

  function reconcileTurnElement(existingEl, turn, options) {
    const opts = options || {};
    const hydratedNodes = [];

    // 1. Reconcile user prompt header only if prompt or attachments changed.
    const nextPromptSig = JSON.stringify([turn.userPrompt || null, turn.attachments || []]);
    if (existingEl.dataset.promptSig !== nextPromptSig) {
      existingEl.dataset.promptSig = nextPromptSig;
      const oldPrompt = existingEl.querySelector(":scope > .user-prompt");
      const promptHTML = buildUserPromptHTML(turn);
      if (promptHTML) {
        const wrap = document.createElement("div");
        wrap.innerHTML = promptHTML;
        const freshPrompt = wrap.firstElementChild;
        if (freshPrompt) {
          if (oldPrompt) oldPrompt.replaceWith(freshPrompt);
          else existingEl.insertBefore(freshPrompt, existingEl.firstChild);
        }
      } else if (oldPrompt) {
        oldPrompt.remove();
      }
    }

    // 2. Reconcile `.turn-blocks` children by stable key so prior blocks never rebuild or flicker.
    let blocksHost = existingEl.querySelector(":scope > .turn-blocks");
    if (!blocksHost) {
      blocksHost = document.createElement("div");
      existingEl.appendChild(blocksHost);
    }

    const existingByKey = new Map();
    for (const child of Array.from(blocksHost.children)) {
      if (child.classList.contains("live-activity-indicator")) continue;
      if (child.dataset && child.dataset.reconcileKey) {
        existingByKey.set(child.dataset.reconcileKey, child);
      }
    }

    const items = buildTurnRenderItems(turn);
    const activeKeys = new Set(items.map((item) => item.key));
    for (const [key, node] of existingByKey.entries()) {
      if (!activeKeys.has(key)) {
        const blkID = node.getAttribute("data-block-id");
        if (blkID) cancelStreamReveal(blkID);
        node.remove();
      }
    }

    let newItemCount = 0;
    for (const item of items) {
      if (!existingByKey.has(item.key)) newItemCount++;
    }

    const canSmoothReveal = Boolean(
      opts.isLiveUpdate &&
        opts.isLastTurn &&
        newItemCount <= 2 &&
        !state.findQuery &&
        !prefersReducedMotion()
    );

    // If a new item arrived after a block currently revealing, finish older reveals immediately to keep order crisp.
    if (newItemCount > 0 && state.streamReveals.size > 0) {
      flushAllStreamReveals();
    }

    for (let idx = 0; idx < items.length; idx++) {
      const item = items[idx];
      const existingChild = existingByKey.get(item.key);
      const isTailItem = idx === items.length - 1;
      const anchor = blocksHost.children[idx] || null;

      if (existingChild && existingChild.dataset.reconcileSig === item.sig && !opts.forceBlockRefresh) {
        if (blocksHost.children[idx] !== existingChild) {
          blocksHost.insertBefore(existingChild, anchor);
        }
        continue;
      }

      if (existingChild && item.type === "block" && item.block.kind && item.block.kind.type === "markdown" && existingChild.classList.contains("block-markdown")) {
        const nextText = item.block.kind.text || "";
        const prevLen = state.renderedMarkdownLengths.get(item.block.id) || 0;
        const deltaLen = nextText.length - prevLen;
        existingChild.dataset.reconcileSig = item.sig;
        state.renderedMarkdownLengths.set(item.block.id, nextText.length);

        if (canSmoothReveal && isTailItem && deltaLen >= 36 && !opts.forceBlockRefresh) {
          startOrUpdateStreamReveal(turn.id, item.block, existingChild, prevLen);
        } else {
          cancelStreamReveal(item.block.id);
          existingChild.classList.toggle("is-streaming", Boolean(item.block.isStreaming));
          const proseEl = existingChild.querySelector(".prose");
          if (proseEl) {
            proseEl.innerHTML = renderMarkdownToHTML(nextText, item.block.id, Boolean(item.block.isStreaming));
            hydratedNodes.push(proseEl);
          }
        }
        if (blocksHost.children[idx] !== existingChild) {
          blocksHost.insertBefore(existingChild, anchor);
        }
        continue;
      }

      if (!existingChild && item.type === "block" && item.block.kind && item.block.kind.type === "markdown") {
        const nextText = item.block.kind.text || "";
        state.renderedMarkdownLengths.set(item.block.id, nextText.length);
        if (canSmoothReveal && isTailItem && nextText.length >= 36) {
          const placeholder = document.createElement("div");
          placeholder.className = "block-markdown is-streaming";
          placeholder.dataset.blockId = item.block.id;
          placeholder.dataset.reconcileKey = item.key;
          placeholder.dataset.reconcileSig = item.sig;
          const prose = document.createElement("div");
          prose.className = "prose";
          placeholder.appendChild(prose);
          blocksHost.insertBefore(placeholder, anchor);
          startOrUpdateStreamReveal(turn.id, item.block, placeholder, 0);
          continue;
        }
      }

      const freshNode = renderTurnItemNode(item);
      if (!freshNode) continue;
      if (item.type === "block" && item.block.kind && item.block.kind.type === "markdown") {
        state.renderedMarkdownLengths.set(item.block.id, (item.block.kind.text || "").length);
      }

      if (existingChild) {
        existingChild.replaceWith(freshNode);
      } else {
        if (opts.isLiveUpdate && !prefersReducedMotion()) {
          freshNode.classList.add("is-entering");
        }
        blocksHost.insertBefore(freshNode, anchor);
      }
      hydratedNodes.push(freshNode);
    }

    // 3. Sync footer & live activity indicator without touching blocks.
    updateTurnFooter(existingEl, turn.tokenUsage);
    syncLiveActivityIndicator(existingEl, turn, Boolean(opts.isLastTurn));

    return hydratedNodes;
  }

  // ─── Top Chrome Banners (Swarm, Skills, Active Plan) ────────────────────────
  function renderTopBanners(snapshot) {
    // Swarm summary
    if (snapshot.swarmSummary) {
      const s = snapshot.swarmSummary;
      const chips = (s.members || [])
        .map(
          (m) =>
            '<button class="swarm-chip" type="button" data-action="inspect-subagent" data-subagent-id="' +
            escapeHtml(m.id) +
            '">' +
            '<span class="status-dot is-' + escapeHtml(m.status) + '" aria-hidden="true"></span>' +
            "<span>" + escapeHtml(m.name) + "</span>" +
            (m.modelName ? '<span class="swarm-chip-model">' + escapeHtml(m.modelName) + "</span>" : "") +
            "</button>"
        )
        .join("");

      dom.swarmBanner.innerHTML =
        '<div class="swarm-banner-header">' +
        '<div class="swarm-banner-title-row">' +
        '<span class="status-dot ' + (s.activeWorkerCount > 0 ? "is-running" : "is-done") + '"></span>' +
        '<span class="swarm-title">' + escapeHtml(s.title) + "</span>" +
        "</div>" +
        '<span class="swarm-count-pill">' + s.activeWorkerCount + " / " + s.totalWorkerCount + " active</span>" +
        "</div>" +
        (s.goal ? '<p class="swarm-goal">' + escapeHtml(s.goal) + "</p>" : "") +
        (chips ? '<div class="swarm-members">' + chips + "</div>" : "");
      dom.swarmBanner.classList.remove("hidden");
    } else {
      dom.swarmBanner.classList.add("hidden");
      dom.swarmBanner.innerHTML = "";
    }

    // Recommended skills / slash command badges
    const skills = snapshot.recommendedSkills || [];
    if (skills.length > 0) {
      dom.skillsBar.innerHTML =
        '<span class="skills-label">Skills</span>' +
        skills
          .map(
            (sk) =>
              '<button class="skill-badge' +
              (sk.isRecommended ? " is-recommended" : "") +
              '" type="button" data-action="invoke-skill" data-skill-name="' +
              escapeHtml(sk.name) +
              '" title="' +
              escapeHtml(sk.description || sk.name) +
              '">/' +
              escapeHtml(sk.name.replace(/^\//, "")) +
              "</button>"
          )
          .join("");
      dom.skillsBar.classList.remove("hidden");
    } else {
      dom.skillsBar.classList.add("hidden");
      dom.skillsBar.innerHTML = "";
    }

    // Active plan
    const plan = snapshot.activePlan || [];
    if (plan.length > 0) {
      state.activePlanSignature = planSignature(plan);
      dom.activePlanHost.innerHTML = renderPlanCard("Current Plan", plan);
      dom.activePlanHost.classList.remove("hidden");
    } else {
      state.activePlanSignature = null;
      dom.activePlanHost.classList.add("hidden");
      dom.activePlanHost.innerHTML = "";
    }
  }

  function planSignature(steps) {
    if (!Array.isArray(steps) || !steps.length) return "";
    return JSON.stringify(steps.map((s) => [String(s.title || ""), String(s.status || "")]));
  }

  // ─── Mermaid Lazy Loader & Widget Post-Mount Hydrator ───────────────────────
  function ensureMermaidLoaded() {
    if (window.mermaid) return Promise.resolve(window.mermaid);
    if (state.mermaidLoadPromise) return state.mermaidLoadPromise;
    state.mermaidLoadPromise = new Promise((resolve, reject) => {
      const script = document.createElement("script");
      script.src = "vendor/mermaid.min.js";
      script.async = true;
      script.onload = () => resolve(window.mermaid);
      script.onerror = () => {
        state.mermaidLoadPromise = null;
        reject(new Error("Failed to load offline mermaid.min.js"));
      };
      document.head.appendChild(script);
    });
    return state.mermaidLoadPromise;
  }
  function configureMermaid() {
    if (!window.mermaid) return;
    const t = state.theme;
    const key = (t.isDark ? "dark" : "light") + ":" + t.bg + ":" + t.fg + ":" + t.accent;
    if (state.mermaidInitializedThemeKey === key) return;
    state.mermaidInitializedThemeKey = key;

    try {
      window.mermaid.initialize({
        startOnLoad: false,
        securityLevel: "strict",
        theme: "base",
        fontFamily: t.sansFontFamily,
        themeVariables: {
          darkMode: t.isDark,
          background: "transparent",
          primaryColor: t.bgElevated,
          primaryTextColor: t.fg,
          primaryBorderColor: t.borderStrong,
          lineColor: t.fgMuted,
          secondaryColor: t.surface,
          tertiaryColor: t.codeBg,
          edgeLabelBackground: t.bgElevated,
          clusterBkg: t.surfaceSubtle,
          clusterBorder: t.border,
          titleColor: t.fg,
          actorTextColor: t.fg,
          actorBkg: t.bgElevated,
          actorBorder: t.borderStrong,
          signalColor: t.fgMuted,
          signalTextColor: t.fg,
          noteBkgColor: t.accentSoft,
          noteTextColor: t.fg,
          noteBorderColor: t.accent,
        },
      });
    } catch (_) {
      // Ignore mermaid init errors in headless contexts.
    }
  }

  async function hydrateInteractiveNodes(root) {
    if (!root) return;

    // Register sandboxed iframes and mount via hermit-widget:// for independent locked HTTP CSP
    const hasNativeBridge = Boolean(
      window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.hermitCanvas
    );
    for (const iframe of root.querySelectorAll("iframe[data-widget-frame]")) {
      const widgetID = iframe.getAttribute("data-widget-frame");
      state.widgetFrames.set(widgetID, iframe);
      if (iframe.getAttribute("data-widget-pending") === "1") {
        iframe.removeAttribute("data-widget-pending");
        const html = state.pendingWidgetHTML.get(widgetID) || "";
        if (hasNativeBridge) {
          const rev = ++state.widgetRevision;
          postToSwift({ type: "registerWidget", id: widgetID, revision: rev, html });
        } else {
          iframe.srcdoc = html;
        }
      }
    }

    // Lazy-load Mermaid offline on first diagram block, then render
    const pendingMermaid = Array.from(root.querySelectorAll('[data-mermaid-pending="1"]'));
    if (pendingMermaid.length) {
      let mermaidLib = null;
      try {
        mermaidLib = await ensureMermaidLoaded();
      } catch (_) {
        mermaidLib = null;
      }
      if (mermaidLib) {
        configureMermaid();
        for (const stage of pendingMermaid) {
          stage.removeAttribute("data-mermaid-pending");
          const source = stage.getAttribute("data-mermaid-source") || "";
          const renderID = "hermit_mmd_" + ++state.mermaidCounter;
          try {
            const result = await mermaidLib.render(renderID, source);
            stage.innerHTML = result.svg;
            stage.setAttribute("data-action", "lightbox-svg");
            stage.setAttribute("data-title", "Mermaid Diagram");
          } catch (err) {
            const stray = document.getElementById("d" + renderID);
            if (stray) stray.remove();
            stage.innerHTML =
              '<div class="mermaid-error">Mermaid render error: ' +
              escapeHtml(err && err.message ? err.message : "Invalid diagram syntax") +
              "</div>";
          }
        }
      }
    }
  }

  async function rerenderMountedMermaidDiagrams() {
    if (!window.mermaid) return;
    configureMermaid();
    const stages = Array.from(dom.timeline.querySelectorAll("[data-mermaid-source]"));
    for (const stage of stages) {
      const source = stage.getAttribute("data-mermaid-source") || "";
      const renderID = "hermit_mmd_" + ++state.mermaidCounter;
      try {
        const result = await window.mermaid.render(renderID, source);
        stage.innerHTML = result.svg;
      } catch (_) {
        // Keep previous output if re-render fails.
      }
    }
  }

  // ─── Smart Smooth Auto-Scroll ───────────────────────────────────────────────
  let programmaticScrollDepth = 0;
  let lastObservedScrollTop = 0;
  let smoothScrollRafId = 0;
  let smoothScrollLastTime = 0;
  let isSmoothScrolling = false;

  function maxScrollTop() {
    return Math.max(0, dom.scroll.scrollHeight - dom.scroll.clientHeight);
  }

  function distanceFromBottom() {
    return Math.max(0, maxScrollTop() - dom.scroll.scrollTop);
  }

  function isNearBottom() {
    return distanceFromBottom() <= 52;
  }

  function postAtBottomIfChanged(atBottom) {
    if (atBottom !== state.lastAtBottomPosted) {
      state.lastAtBottomPosted = atBottom;
      postToSwift({ type: "scrollStateChanged", isAtBottom: atBottom });
    }
  }

  function stopSmoothScroll() {
    if (smoothScrollRafId) {
      cancelAnimationFrame(smoothScrollRafId);
      smoothScrollRafId = 0;
    }
    isSmoothScrolling = false;
  }

  function pinToBottomNow() {
    stopSmoothScroll();
    programmaticScrollDepth += 1;
    dom.scroll.scrollTop = maxScrollTop();
    lastObservedScrollTop = dom.scroll.scrollTop;
    postAtBottomIfChanged(true);
    requestAnimationFrame(function () {
      programmaticScrollDepth = Math.max(0, programmaticScrollDepth - 1);
    });
  }

  function stepSmoothScroll(now) {
    smoothScrollRafId = 0;
    if (state.userScrolledUp) {
      isSmoothScrolling = false;
      return;
    }
    const target = maxScrollTop();
    const current = dom.scroll.scrollTop;
    const diff = target - current;

    if (diff <= 0.75) {
      isSmoothScrolling = false;
      if (diff > 0) {
        programmaticScrollDepth += 1;
        dom.scroll.scrollTop = target;
        lastObservedScrollTop = dom.scroll.scrollTop;
        requestAnimationFrame(function () {
          programmaticScrollDepth = Math.max(0, programmaticScrollDepth - 1);
        });
      }
      postAtBottomIfChanged(true);
      return;
    }

    const dt = smoothScrollLastTime > 0 ? Math.min(0.05, Math.max(0.004, (now - smoothScrollLastTime) / 1000)) : 0.016;
    smoothScrollLastTime = now;
    // Exponential ease-out: soft glide for line wraps, brisk catch-up for larger additions.
    const rate = diff > 600 ? 18 : 11.5;
    const step = Math.max(0.75, diff * (1 - Math.exp(-dt * rate)));

    programmaticScrollDepth += 1;
    dom.scroll.scrollTop = Math.min(target, current + step);
    lastObservedScrollTop = dom.scroll.scrollTop;
    postAtBottomIfChanged(true);
    requestAnimationFrame(function () {
      programmaticScrollDepth = Math.max(0, programmaticScrollDepth - 1);
    });

    smoothScrollRafId = requestAnimationFrame(stepSmoothScroll);
  }

  function scheduleSmoothScrollToBottom() {
    if (state.userScrolledUp) return;
    if (prefersReducedMotion() || distanceFromBottom() <= 1) {
      pinToBottomNow();
      return;
    }
    postAtBottomIfChanged(true);
    if (!isSmoothScrolling) {
      isSmoothScrolling = true;
      smoothScrollLastTime = performance.now();
    }
    if (!smoothScrollRafId) {
      smoothScrollRafId = requestAnimationFrame(stepSmoothScroll);
    }
  }

  function updateScrollPill() {
    const currentTop = dom.scroll.scrollTop;
    if (isSmoothScrolling || programmaticScrollDepth > 0) {
      lastObservedScrollTop = currentTop;
      postAtBottomIfChanged(true);
      return;
    }
    const dist = distanceFromBottom();
    if (dist <= 48) {
      state.userScrolledUp = false;
      postAtBottomIfChanged(true);
    } else if (currentTop < lastObservedScrollTop - 2) {
      state.userScrolledUp = true;
      postAtBottomIfChanged(dist <= 96);
    } else if (state.userScrolledUp) {
      postAtBottomIfChanged(dist <= 96);
    } else {
      postAtBottomIfChanged(true);
    }
    lastObservedScrollTop = currentTop;
  }

  function maybeAutoScroll(smooth) {
    if (!state.userScrolledUp) {
      if (smooth) {
        scheduleSmoothScrollToBottom();
      } else {
        pinToBottomNow();
      }
      return;
    }
    postAtBottomIfChanged(distanceFromBottom() <= 96);
  }

  dom.scroll.addEventListener("scroll", updateScrollPill, { passive: true });
  dom.scroll.addEventListener("wheel", function (ev) {
    if (ev.deltaY < -0.5) {
      stopSmoothScroll();
      if (distanceFromBottom() > 48) {
        state.userScrolledUp = true;
        postAtBottomIfChanged(distanceFromBottom() <= 96);
      }
    }
  }, { passive: true });
  dom.scroll.addEventListener("pointerdown", function (ev) {
    // Clicking or dragging the scrollbar thumb yields control immediately.
    if (ev.clientX >= dom.scroll.clientWidth - 18) {
      stopSmoothScroll();
    }
  }, { passive: true });
  window.addEventListener("keydown", function (ev) {
    if (ev.key === "PageUp" || ev.key === "Home" || ev.key === "ArrowUp") {
      if (isSmoothScrolling) {
        stopSmoothScroll();
        state.userScrolledUp = true;
      }
    }
  }, { passive: true });

  // Keep sticky bottom pinned smoothly when async media (images/video) expand document height.
  if (typeof ResizeObserver !== "undefined") {
    const scrollGrowthObserver = new ResizeObserver(function () {
      if (!state.userScrolledUp && !isNearBottom()) {
        if (state.hasHydratedSessionID) {
          scheduleSmoothScrollToBottom();
        } else {
          pinToBottomNow();
        }
      } else if (state.userScrolledUp) {
        postAtBottomIfChanged(distanceFromBottom() <= 96);
      }
    });
    scrollGrowthObserver.observe(dom.measure);
  }

  function scrollToBottom(smooth) {
    state.userScrolledUp = false;
    postAtBottomIfChanged(true);
    if (smooth) {
      scheduleSmoothScrollToBottom();
    } else {
      pinToBottomNow();
    }
  }

  // ─── 120Hz Progressive Stream Reveal (Smooths Chunked JSONL / Burst Prose) ──
  function isInsideCodeFence(text, index) {
    const slice = text.slice(0, index);
    const matches = slice.match(/(^|\n)[ \t]*(`{3,}|~{3,})/g);
    return Boolean(matches && matches.length % 2 === 1);
  }

  function nextRevealIndex(text, current, desired) {
    const len = text.length;
    if (desired >= len) return len;
    let idx = Math.max(current + 1, Math.min(len, Math.floor(desired)));

    // Stream fenced code blocks line-by-line so syntax highlighting never flickers mid-token.
    if (isInsideCodeFence(text, current)) {
      const nextNewline = text.indexOf("\n", idx);
      idx = nextNewline >= 0 ? Math.min(len, nextNewline + 1) : len;
    } else {
      // Snap forward cleanly to a word boundary so words glide in whole.
      const limit = Math.min(len, idx + 20);
      while (idx < limit && !/\s/.test(text[idx])) {
        idx++;
      }
    }

    // Avoid splitting a UTF-16 surrogate pair (emoji / math symbols).
    if (idx < len) {
      const prevCode = text.charCodeAt(idx - 1);
      if (prevCode >= 0xd800 && prevCode <= 0xdbff) {
        idx = Math.min(len, idx + 1);
      }
    }
    return idx;
  }

  function computeRevealRate(remaining) {
    // Finish a ~300-char chunk in ~0.55s and cap total reveal time near ~0.85s for long blocks.
    return Math.max(460, Math.min(2600, remaining / 0.55));
  }

  function scheduleStreamRevealTick() {
    if (!state.streamReveals.size) return;
    if (!state.streamRevealRafId) {
      state.streamRevealRafId = requestAnimationFrame(stepStreamReveals);
    }
    if (!state.streamRevealTimerId) {
      // Fallback timer guarantees reveal completes even when WebKit pauses rAF in background/parallel tabs.
      state.streamRevealTimerId = setTimeout(stepStreamReveals, 24);
    }
  }

  function clearStreamRevealSchedulers() {
    if (state.streamRevealRafId) {
      cancelAnimationFrame(state.streamRevealRafId);
      state.streamRevealRafId = 0;
    }
    if (state.streamRevealTimerId) {
      clearTimeout(state.streamRevealTimerId);
      state.streamRevealTimerId = 0;
    }
  }

  function startOrUpdateStreamReveal(turnID, block, blockEl, startLen) {
    const proseEl = blockEl ? blockEl.querySelector(".prose") : null;
    if (!proseEl) return;
    const targetText = (block.kind && block.kind.text) || "";
    const existing = state.streamReveals.get(block.id);

    // Never hold an offscreen reveal job in a hidden tab; commit directly so switching back shows final prose.
    if (document.hidden) {
      if (existing) {
        existing.blockEl = blockEl;
        existing.proseEl = proseEl;
        existing.targetText = targetText;
        existing.finalIsStreaming = Boolean(block.isStreaming);
        finishStreamRevealJob(existing);
      } else {
        blockEl.classList.toggle("is-streaming", Boolean(block.isStreaming));
        proseEl.innerHTML = renderMarkdownToHTML(targetText, block.id, Boolean(block.isStreaming));
        hydrateInteractiveNodes(proseEl);
      }
      return;
    }

    const now = performance.now();
    if (existing) {
      existing.blockEl = blockEl;
      existing.proseEl = proseEl;
      existing.targetText = targetText;
      existing.finalIsStreaming = Boolean(block.isStreaming);
      existing.charsPerSec = computeRevealRate(Math.max(1, targetText.length - existing.revealedLen));
      if (!existing.finalIsStreaming && now - existing.startedAt >= 650) {
        finishStreamRevealJob(existing);
        return;
      }
    } else {
      const initialStep = Math.max(startLen, Math.min(targetText.length, startLen + 18));
      const initialIdx = nextRevealIndex(targetText, startLen, initialStep);
      const job = {
        turnID,
        blockID: block.id,
        blockEl,
        proseEl,
        targetText,
        revealedLen: initialIdx,
        finalIsStreaming: Boolean(block.isStreaming),
        charsPerSec: computeRevealRate(Math.max(1, targetText.length - initialIdx)),
        startedAt: now,
        lastFrameAt: now,
      };
      blockEl.classList.add("is-streaming");
      proseEl.innerHTML = renderMarkdownToHTML(targetText.slice(0, initialIdx), block.id, true);
      if (initialIdx >= targetText.length) {
        blockEl.classList.toggle("is-streaming", job.finalIsStreaming);
        proseEl.innerHTML = renderMarkdownToHTML(targetText, block.id, job.finalIsStreaming);
        hydrateInteractiveNodes(proseEl);
        return;
      }
      state.streamReveals.set(block.id, job);
    }

    scheduleStreamRevealTick();
  }

  function finishStreamRevealJob(job) {
    state.streamReveals.delete(job.blockID);
    if (state.streamReveals.size === 0) {
      clearStreamRevealSchedulers();
    }
    if (!job.blockEl || !job.blockEl.isConnected || !job.proseEl) return;
    job.blockEl.classList.toggle("is-streaming", job.finalIsStreaming);
    job.proseEl.innerHTML = renderMarkdownToHTML(job.targetText, job.blockID, job.finalIsStreaming);
    hydrateInteractiveNodes(job.proseEl);
  }

  function cancelStreamReveal(blockID) {
    state.streamReveals.delete(blockID);
    if (state.streamReveals.size === 0) {
      clearStreamRevealSchedulers();
    }
  }

  function flushAllStreamReveals() {
    clearStreamRevealSchedulers();
    if (!state.streamReveals.size) return;
    const jobs = Array.from(state.streamReveals.values());
    for (const job of jobs) {
      finishStreamRevealJob(job);
    }
  }

  function flushCompletedStreamReveals() {
    if (!state.streamReveals.size) return;
    let anyFlushed = false;
    for (const job of Array.from(state.streamReveals.values())) {
      if (!job.finalIsStreaming) {
        finishStreamRevealJob(job);
        anyFlushed = true;
      }
    }
    if (anyFlushed) {
      maybeAutoScroll(false);
    }
  }

  document.addEventListener("visibilitychange", function () {
    if (!document.hidden) {
      flushCompletedStreamReveals();
      if (state.streamReveals.size > 0) {
        scheduleStreamRevealTick();
      }
    }
  });

  window.addEventListener("focus", function () {
    flushCompletedStreamReveals();
    if (state.streamReveals.size > 0) {
      scheduleStreamRevealTick();
    }
  });

  function stepStreamReveals() {
    clearStreamRevealSchedulers();
    if (!state.streamReveals.size) return;

    const now = performance.now();
    let anyUpdated = false;
    let anyFinished = false;
    for (const job of Array.from(state.streamReveals.values())) {
      if (!job.blockEl || !job.blockEl.isConnected) {
        state.streamReveals.delete(job.blockID);
        continue;
      }
      if (document.hidden) {
        finishStreamRevealJob(job);
        anyUpdated = true;
        anyFinished = true;
        continue;
      }
      const dt = Math.min(0.5, Math.max(0.004, (now - job.lastFrameAt) / 1000));
      job.lastFrameAt = now;
      const desired = job.revealedLen + Math.max(2, job.charsPerSec * dt);
      const nextIdx = nextRevealIndex(job.targetText, job.revealedLen, desired);
      if (nextIdx !== job.revealedLen) {
        job.revealedLen = nextIdx;
        anyUpdated = true;
        if (nextIdx >= job.targetText.length) {
          finishStreamRevealJob(job);
          anyFinished = true;
        } else {
          job.blockEl.classList.add("is-streaming");
          job.proseEl.innerHTML = renderMarkdownToHTML(job.targetText.slice(0, nextIdx), job.blockID, true);
        }
      }
    }

    if (anyFinished && state.streamReveals.size === 0 && state.snapshot && state.snapshot.turns && state.snapshot.turns.length) {
      const lastTurn = state.snapshot.turns[state.snapshot.turns.length - 1];
      const lastTurnEl = dom.timeline.querySelector('[data-turn-id="' + CSS.escape(lastTurn.id) + '"]');
      if (lastTurnEl) {
        syncLiveActivityIndicator(lastTurnEl, lastTurn, true);
      }
    }

    if (anyUpdated) {
      maybeAutoScroll(true);
    }
    if (state.streamReveals.size > 0) {
      scheduleStreamRevealTick();
    }
  }

  function rerenderTurnInPlace(turnID) {
    if (!state.snapshot || !turnID) return;
    const turns = state.snapshot.turns || [];
    const turnIdx = turns.findIndex((t) => t.id === turnID);
    const turn = turnIdx >= 0 ? turns[turnIdx] : null;
    const existing = dom.timeline.querySelector('[data-turn-id="' + CSS.escape(turnID) + '"]');
    if (!turn || !existing) return;
    flushAllStreamReveals();
    state.renderedTurnSignatures.set(turn.id, JSON.stringify(turn));
    const hydratedNodes = reconcileTurnElement(existing, turn, {
      isLiveUpdate: false,
      forceBlockRefresh: false,
      isLastTurn: turnIdx === turns.length - 1,
    });
    for (const node of hydratedNodes) {
      hydrateInteractiveNodes(node);
    }
  }

  // ─── Full Document Render (Keyed Turn + Block Reconciliation) ───────────────
  function renderDocument(snapshot, forceFullRebuild) {
    state.pendingPatches.clear();
    const prevSessionID = state.hasHydratedSessionID;
    const prevRunState = state.lastRunState;
    const nextSessionID = snapshot.sessionID || "";
    const nextRunState = snapshot.runState ? snapshot.runState.state : "idle";
    const isSameSession = prevSessionID !== null && prevSessionID === nextSessionID;
    const wasOrIsRunning = prevRunState === "running" || nextRunState === "running";

    state.snapshot = snapshot;
    state.workingDirectory = snapshot.workingDirectory || null;
    state.lastRunState = nextRunState;

    const prevPlanSig = state.activePlanSignature;
    renderTopBanners(snapshot);
    const planSigChanged = prevPlanSig !== state.activePlanSignature;

    const turns = snapshot.turns || [];
    dom.emptyState.classList.toggle("hidden", turns.length > 0);

    if (forceFullRebuild || planSigChanged || !isSameSession) {
      flushAllStreamReveals();
      state.renderedTurnSignatures.clear();
      if (!isSameSession) {
        state.renderedMarkdownLengths.clear();
        state.userScrolledUp = false;
      }
      dom.timeline.innerHTML = "";
    }

    const existingByID = new Map();
    for (const child of Array.from(dom.timeline.children)) {
      if (child.dataset && child.dataset.turnId) {
        existingByID.set(child.dataset.turnId, child);
      }
    }

    const activeIDs = new Set(turns.map((t) => t.id));
    for (const [id, node] of existingByID.entries()) {
      if (!activeIDs.has(id)) {
        node.remove();
        state.renderedTurnSignatures.delete(id);
      }
    }

    const hadPriorTurns = existingByID.size > 0;
    const isBulkCatchUp = turns.length - existingByID.size > 1;
    const isLiveSessionUpdate = Boolean(
      isSameSession && !forceFullRebuild && !planSigChanged && wasOrIsRunning && !isBulkCatchUp
    );
    const hydratedNodes = [];
    for (let idx = 0; idx < turns.length; idx++) {
      const turn = turns[idx];
      const isLastTurn = idx === turns.length - 1;
      const signature = JSON.stringify(turn);
      const existing = existingByID.get(turn.id);
      const prevSig = state.renderedTurnSignatures.get(turn.id);

      if (existing && prevSig === signature) {
        if (dom.timeline.children[idx] !== existing) {
          dom.timeline.insertBefore(existing, dom.timeline.children[idx] || null);
        }
        // Keep live activity indicator in sync when runState transitions without turn mutations.
        syncLiveActivityIndicator(existing, turn, isLastTurn);
        continue;
      }

      state.renderedTurnSignatures.set(turn.id, signature);
      if (existing) {
        const updated = reconcileTurnElement(existing, turn, {
          isLiveUpdate: isLiveSessionUpdate,
          forceBlockRefresh: false,
          isLastTurn,
        });
        for (const node of updated) hydratedNodes.push(node);
      } else {
        if (isLiveSessionUpdate && isLastTurn && hadPriorTurns) {
          // Create turn shell first, then reconcile so a brand-new live assistant block glides smoothly.
          const shell = renderTurnElement(
            Object.assign({}, turn, { blocks: [] }),
            isLastTurn
          );
          dom.timeline.insertBefore(shell, dom.timeline.children[idx] || null);
          const updated = reconcileTurnElement(shell, turn, {
            isLiveUpdate: true,
            forceBlockRefresh: false,
            isLastTurn: true,
          });
          for (const node of updated) hydratedNodes.push(node);
        } else {
          const fresh = renderTurnElement(turn, isLastTurn);
          dom.timeline.insertBefore(fresh, dom.timeline.children[idx] || null);
          hydratedNodes.push(fresh);
        }
      }
    }

    for (const node of hydratedNodes) {
      hydrateInteractiveNodes(node);
    }

    state.hasHydratedSessionID = nextSessionID;

    if (state.findQuery) {
      applyFindHighlights(state.findQuery, false);
    }
    maybeAutoScroll(isSameSession && hadPriorTurns && !isBulkCatchUp && !forceFullRebuild);
  }

  // ─── 120Hz rAF-Coalesced Incremental Streaming Block Patcher ────────────────
  function enqueueBlockPatch(patch) {
    const key = patch.turnID + "::" + patch.block.id;
    state.pendingPatches.set(key, patch);
    if (!state.rafId) {
      state.rafId = requestAnimationFrame(flushBlockPatches);
    }
    if (!state.patchFallbackTimer) {
      state.patchFallbackTimer = setTimeout(flushBlockPatches, 32);
    }
  }

  function flushBlockPatches() {
    if (state.rafId) {
      cancelAnimationFrame(state.rafId);
      state.rafId = 0;
    }
    if (state.patchFallbackTimer) {
      clearTimeout(state.patchFallbackTimer);
      state.patchFallbackTimer = 0;
    }
    if (!state.pendingPatches.size) return;
    const patches = Array.from(state.pendingPatches.values());
    state.pendingPatches.clear();

    for (const patch of patches) {
      applySingleBlockPatch(patch);
    }
    if (state.findQuery) {
      applyFindHighlights(state.findQuery, false);
    }
    maybeAutoScroll(true);
  }

  function applySingleBlockPatch(patch) {
    let targetTurn = null;
    let isLastTurn = true;
    // Keep local snapshot model synced so UI toggles re-render accurately.
    if (state.snapshot && Array.isArray(state.snapshot.turns)) {
      if (patch.runState) {
        state.snapshot.runState = patch.runState;
        state.lastRunState = patch.runState.state || state.lastRunState;
      }
      const turnIdx = state.snapshot.turns.findIndex((t) => t.id === patch.turnID);
      if (turnIdx >= 0) {
        const turn = state.snapshot.turns[turnIdx];
        targetTurn = turn;
        isLastTurn = turnIdx === state.snapshot.turns.length - 1;
        turn.isStreaming = Boolean(patch.turnIsStreaming);
        if (patch.tokenUsage !== undefined) {
          turn.tokenUsage = patch.tokenUsage;
        }
        const existingIdx = turn.blocks.findIndex((b) => b.id === patch.block.id);
        if (existingIdx >= 0) {
          turn.blocks[existingIdx] = patch.block;
        } else if (patch.appendIfMissing) {
          turn.blocks.push(patch.block);
        }
        state.renderedTurnSignatures.set(turn.id, JSON.stringify(turn));
      }
    }

    const turnEl = dom.timeline.querySelector('[data-turn-id="' + CSS.escape(patch.turnID) + '"]');
    if (!turnEl) {
      if (state.snapshot) renderDocument(state.snapshot, false);
      return;
    }

    const blocksHost = turnEl.querySelector(":scope > .turn-blocks");
    if (!blocksHost) return;

    const existingBlockEl = blocksHost.querySelector('[data-block-id="' + CSS.escape(patch.block.id) + '"]');
    const k = patch.block.kind || {};
    const uiState =
      k.type === "thinking"
        ? state.expandedThinking.has(patch.block.id)
        : k.type === "markdown"
        ? blockWidgetModeSignature(patch.block.id)
        : null;
    const nextReconcileKey = "blk:" + patch.block.id;
    const nextReconcileSig = JSON.stringify([patch.block, uiState]);

    if (existingBlockEl) {
      existingBlockEl.dataset.reconcileKey = nextReconcileKey;
      existingBlockEl.dataset.reconcileSig = nextReconcileSig;

      if (k.type === "markdown" && existingBlockEl.classList.contains("block-markdown")) {
        const nextText = k.text || "";
        const prevLen = state.renderedMarkdownLengths.get(patch.block.id) || 0;
        const deltaLen = nextText.length - prevLen;
        state.renderedMarkdownLengths.set(patch.block.id, nextText.length);

        const activeReveal = state.streamReveals.get(patch.block.id);
        if ((activeReveal || deltaLen >= 36) && !state.findQuery && !prefersReducedMotion()) {
          startOrUpdateStreamReveal(patch.turnID, patch.block, existingBlockEl, prevLen);
        } else {
          cancelStreamReveal(patch.block.id);
          existingBlockEl.classList.toggle("is-streaming", Boolean(patch.block.isStreaming));
          const proseEl = existingBlockEl.querySelector(".prose");
          if (proseEl) {
            proseEl.innerHTML = renderMarkdownToHTML(nextText, patch.block.id, Boolean(patch.block.isStreaming));
            hydrateInteractiveNodes(proseEl);
          }
        }
      } else {
        const wrapper = document.createElement("div");
        wrapper.innerHTML = renderSingleBlockHTML(patch.block);
        const nextBlockEl = wrapper.firstElementChild;
        if (nextBlockEl) {
          nextBlockEl.dataset.reconcileKey = nextReconcileKey;
          nextBlockEl.dataset.reconcileSig = nextReconcileSig;
          existingBlockEl.replaceWith(nextBlockEl);
          hydrateInteractiveNodes(nextBlockEl);
        }
      }
    } else if (patch.appendIfMissing) {
      if (state.streamReveals.size > 0) {
        flushAllStreamReveals();
      }
      const indicator = blocksHost.querySelector(":scope > .live-activity-indicator");

      if (k.type === "markdown") {
        const nextText = k.text || "";
        state.renderedMarkdownLengths.set(patch.block.id, nextText.length);
        if (nextText.length >= 36 && !state.findQuery && !prefersReducedMotion()) {
          const placeholder = document.createElement("div");
          placeholder.className = "block-markdown is-streaming";
          placeholder.dataset.blockId = patch.block.id;
          placeholder.dataset.reconcileKey = nextReconcileKey;
          placeholder.dataset.reconcileSig = nextReconcileSig;
          const prose = document.createElement("div");
          prose.className = "prose";
          placeholder.appendChild(prose);
          blocksHost.insertBefore(placeholder, indicator || null);
          startOrUpdateStreamReveal(patch.turnID, patch.block, placeholder, 0);
        } else {
          const wrapper = document.createElement("div");
          wrapper.innerHTML = renderSingleBlockHTML(patch.block);
          const nextBlockEl = wrapper.firstElementChild;
          if (nextBlockEl) {
            nextBlockEl.dataset.reconcileKey = nextReconcileKey;
            nextBlockEl.dataset.reconcileSig = nextReconcileSig;
            blocksHost.insertBefore(nextBlockEl, indicator || null);
            hydrateInteractiveNodes(nextBlockEl);
          }
        }
      } else {
        const wrapper = document.createElement("div");
        wrapper.innerHTML = renderSingleBlockHTML(patch.block);
        const nextBlockEl = wrapper.firstElementChild;
        if (nextBlockEl) {
          nextBlockEl.dataset.reconcileKey = nextReconcileKey;
          nextBlockEl.dataset.reconcileSig = nextReconcileSig;
          if (!prefersReducedMotion()) nextBlockEl.classList.add("is-entering");
          blocksHost.insertBefore(nextBlockEl, indicator || null);
          hydrateInteractiveNodes(nextBlockEl);
        }
      }
    }

    if (patch.tokenUsage !== undefined) {
      updateTurnFooter(turnEl, patch.tokenUsage);
    }
    if (targetTurn) {
      syncLiveActivityIndicator(turnEl, targetTurn, isLastTurn);
    }
  }

  // ─── Live Thinking Elapsed Timer ────────────────────────────────────────────
  setInterval(function () {
    const liveNodes = dom.timeline.querySelectorAll('[data-thinking-live="1"]');
    if (!liveNodes.length) return;
    const now = performance.now();
    for (const node of liveNodes) {
      const id = node.getAttribute("data-block-id");
      const started = state.thinkingStartTimes.get(id);
      if (started == null) continue;
      const label = node.querySelector(".thinking-label");
      if (label) {
        label.textContent = "Thinking… " + formatDuration((now - started) / 1000);
      }
    }
  }, 150);

  // ─── In-Canvas Find (⌘F) ────────────────────────────────────────────────────
  function clearFindHighlights() {
    for (const mark of Array.from(dom.timeline.querySelectorAll("mark.canvas-find-match"))) {
      const parent = mark.parentNode;
      if (!parent) continue;
      parent.replaceChild(document.createTextNode(mark.textContent || ""), mark);
      parent.normalize();
    }
    state.findMatches = [];
    state.findActiveIndex = -1;
  }

  function applyFindHighlights(query, scrollToFirst) {
    if (state.pendingPatches.size) {
      flushBlockPatches();
    }
    if (state.streamReveals.size) {
      flushAllStreamReveals();
    }
    clearFindHighlights();
    state.findQuery = query || "";
    const trimmed = state.findQuery.trim();
    if (!trimmed) {
      postToSwift({ type: "findResults", count: 0, activeIndex: -1 });
      return;
    }

    const lowerQuery = trimmed.toLowerCase();
    const walker = document.createTreeWalker(dom.timeline, NodeFilter.SHOW_TEXT, {
      acceptNode(node) {
        if (!node.nodeValue || !node.nodeValue.trim()) return NodeFilter.FILTER_REJECT;
        const parent = node.parentElement;
        if (!parent || parent.closest("script, style, svg, .katex-mathml")) {
          return NodeFilter.FILTER_REJECT;
        }
        return NodeFilter.FILTER_ACCEPT;
      },
    });

    const textNodes = [];
    let current;
    while ((current = walker.nextNode())) {
      if (current.nodeValue.toLowerCase().includes(lowerQuery)) {
        textNodes.push(current);
      }
    }

    const matches = [];
    for (const node of textNodes) {
      const text = node.nodeValue;
      const lower = text.toLowerCase();
      let start = 0;
      let idx = lower.indexOf(lowerQuery, start);
      if (idx < 0) continue;

      const frag = document.createDocumentFragment();
      while (idx >= 0) {
        if (idx > start) {
          frag.appendChild(document.createTextNode(text.slice(start, idx)));
        }
        const mark = document.createElement("mark");
        mark.className = "canvas-find-match";
        mark.textContent = text.slice(idx, idx + trimmed.length);
        frag.appendChild(mark);
        matches.push(mark);
        start = idx + trimmed.length;
        idx = lower.indexOf(lowerQuery, start);
      }
      if (start < text.length) {
        frag.appendChild(document.createTextNode(text.slice(start)));
      }
      node.parentNode.replaceChild(frag, node);
    }

    state.findMatches = matches;
    state.findActiveIndex = matches.length > 0 ? 0 : -1;
    if (matches.length > 0) {
      highlightActiveFindMatch(scrollToFirst !== false);
    }
    postToSwift({ type: "findResults", count: matches.length, activeIndex: state.findActiveIndex });
  }

  function highlightActiveFindMatch(shouldScroll) {
    state.findMatches.forEach((m, i) => m.classList.toggle("is-active", i === state.findActiveIndex));
    const active = state.findMatches[state.findActiveIndex];
    if (active && shouldScroll) {
      active.scrollIntoView({ behavior: "smooth", block: "center" });
    }
  }

  function stepFind(delta) {
    if (!state.findMatches.length) return;
    state.findActiveIndex =
      (state.findActiveIndex + delta + state.findMatches.length) % state.findMatches.length;
    highlightActiveFindMatch(true);
    postToSwift({ type: "findResults", count: state.findMatches.length, activeIndex: state.findActiveIndex });
  }

  // ─── Lightbox (Images, Mermaid, SVG) ────────────────────────────────────────
  function openLightbox({ title, htmlContent, quickLookPath }) {
    state.lightboxZoom = 1;
    state.lightboxQuickLookPath = quickLookPath || null;
    dom.lightboxTitle.textContent = title || "Preview";
    dom.lightboxZoomReset.textContent = "100%";
    dom.lightboxQuickLook.classList.toggle("hidden", !quickLookPath);
    dom.lightboxStage.innerHTML = '<div class="lightbox-content">' + htmlContent + "</div>";
    dom.lightbox.classList.remove("hidden");
  }

  function closeLightbox() {
    dom.lightbox.classList.add("hidden");
    dom.lightboxStage.innerHTML = "";
    state.lightboxQuickLookPath = null;
  }

  function setLightboxZoom(nextZoom) {
    state.lightboxZoom = Math.min(4, Math.max(0.25, nextZoom));
    dom.lightboxZoomReset.textContent = Math.round(state.lightboxZoom * 100) + "%";
    const content = dom.lightboxStage.querySelector(".lightbox-content");
    if (content) {
      content.style.transform = "scale(" + state.lightboxZoom + ")";
    }
  }

  document.getElementById("lightbox-zoom-in").addEventListener("click", () => setLightboxZoom(state.lightboxZoom + 0.25));
  document.getElementById("lightbox-zoom-out").addEventListener("click", () => setLightboxZoom(state.lightboxZoom - 0.25));
  document.getElementById("lightbox-zoom-reset").addEventListener("click", () => setLightboxZoom(1));
  document.getElementById("lightbox-close").addEventListener("click", closeLightbox);
  dom.lightboxQuickLook.addEventListener("click", () => {
    if (state.lightboxQuickLookPath) {
      postToSwift({ type: "openQuickLook", path: state.lightboxQuickLookPath });
    }
  });
  dom.lightbox.addEventListener("click", (ev) => {
    if (ev.target === dom.lightbox || ev.target === dom.lightboxStage) closeLightbox();
  });

  window.addEventListener("keydown", (ev) => {
    if (!dom.lightbox.classList.contains("hidden")) {
      if (ev.key === "Escape") {
        ev.preventDefault();
        closeLightbox();
      } else if (ev.key === "+" || ev.key === "=") {
        setLightboxZoom(state.lightboxZoom + 0.25);
      } else if (ev.key === "-") {
        setLightboxZoom(state.lightboxZoom - 0.25);
      } else if (ev.key === "0") {
        setLightboxZoom(1);
      }
    }
  });

  // ─── Sandboxed Iframe Auto-Resize Listener ──────────────────────────────────
  window.addEventListener("message", function (event) {
    const data = event.data;
    if (!data || data.type !== "hermit-iframe-resize" || typeof data.id !== "string") return;
    const iframe = state.widgetFrames.get(data.id);
    if (!iframe || iframe.contentWindow !== event.source) return;
    const height = Number(data.height);
    if (!Number.isFinite(height)) return;
    const clamped = Math.min(Math.max(Math.ceil(height), 60), 2400);
    const initialCap = iframe.dataset.expanded === "1" ? clamped : Math.min(clamped, 520);
    iframe.style.height = initialCap + "px";
    if (clamped > 520 && iframe.dataset.expanded !== "1") {
      const card = iframe.closest(".rich-card");
      if (card && !card.querySelector('[data-action="expand-widget"]')) {
        const footer = document.createElement("div");
        footer.className = "media-caption";
        footer.innerHTML =
          '<span class="media-caption-name">Widget height clipped to 520px</span>' +
          '<button class="card-action-btn" type="button" data-action="expand-widget" data-widget-id="' +
          escapeHtml(data.id) +
          '" data-full-height="' +
          clamped +
          '">Expand full height</button>';
        card.appendChild(footer);
      }
    }
  });

  // ─── Delegated Interaction Handler ──────────────────────────────────────────
  document.addEventListener("click", function (ev) {
    // 1. Anchors inside markdown prose
    const anchor = ev.target.closest("a[href]");
    if (anchor) {
      const href = anchor.getAttribute("href") || "";
      if (href.startsWith("#")) return; // allow local footnote jumps
      ev.preventDefault();
      if (isExternalHttpUrl(href) || /^mailto:/i.test(href)) {
        postToSwift({ type: "openLink", url: href });
      } else {
        const parsed = parseFileLink(href);
        if (parsed && parsed.filePath) {
          postToSwift({
            type: "openLink",
            url: href,
            filePath: parsed.filePath,
            line: parsed.line,
            column: parsed.column,
          });
        } else {
          postToSwift({ type: "openLink", url: href });
        }
      }
      return;
    }

    // 2. Inline safe <img> clicks -> Lightbox
    const inlineImg = ev.target.closest('img[data-lightbox-img="1"]');
    if (inlineImg) {
      openLightbox({
        title: inlineImg.getAttribute("alt") || "Image",
        htmlContent: '<img src="' + escapeHtml(inlineImg.src) + '" alt="' + escapeHtml(inlineImg.alt || "") + '">',
      });
      return;
    }

    // 3. Data-action controls
    const actionEl = ev.target.closest("[data-action]");
    if (!actionEl) return;
    const action = actionEl.getAttribute("data-action");

    switch (action) {
      case "copy": {
        const copyID = actionEl.getAttribute("data-copy-id");
        const payload = state.copyPayloads.get(copyID) || "";
        postToSwift({ type: "copyText", text: payload });
        const orig = actionEl.textContent;
        actionEl.textContent = "✓ Copied";
        actionEl.classList.add("is-copied");
        setTimeout(() => {
          actionEl.textContent = orig;
          actionEl.classList.remove("is-copied");
        }, 1400);
        break;
      }
      case "toggle-thinking": {
        const blockID = actionEl.getAttribute("data-block-id");
        if (state.expandedThinking.has(blockID)) state.expandedThinking.delete(blockID);
        else state.expandedThinking.add(blockID);
        const turnEl = actionEl.closest(".turn");
        if (turnEl) rerenderTurnInPlace(turnEl.dataset.turnId);
        break;
      }
      case "toggle-tool-group": {
        const groupID = actionEl.getAttribute("data-group-id");
        if (state.expandedToolGroups.has(groupID)) state.expandedToolGroups.delete(groupID);
        else state.expandedToolGroups.add(groupID);
        const turnEl = actionEl.closest(".turn");
        if (turnEl) rerenderTurnInPlace(turnEl.dataset.turnId);
        break;
      }
      case "toggle-tool-item": {
        const toolID = actionEl.getAttribute("data-tool-id");
        if (state.expandedTools.has(toolID)) state.expandedTools.delete(toolID);
        else state.expandedTools.add(toolID);
        const turnEl = actionEl.closest(".turn");
        if (turnEl) rerenderTurnInPlace(turnEl.dataset.turnId);
        break;
      }
      case "toggle-widget-mode": {
        const widgetID = actionEl.getAttribute("data-widget-id");
        const mode = actionEl.getAttribute("data-mode");
        state.widgetModeOverride.set(widgetID, mode);
        const turnEl = actionEl.closest(".turn");
        if (turnEl) rerenderTurnInPlace(turnEl.dataset.turnId);
        break;
      }
      case "zoom-widget": {
        const widgetID = actionEl.getAttribute("data-widget-id");
        const card = dom.timeline.querySelector('[data-widget-card="' + CSS.escape(widgetID) + '"]');
        const svg = card ? card.querySelector("svg") : null;
        if (svg) {
          openLightbox({ title: "Diagram Preview", htmlContent: svg.outerHTML });
        }
        break;
      }
      case "lightbox-svg": {
        const svg = actionEl.querySelector("svg");
        if (svg) {
          openLightbox({ title: actionEl.getAttribute("data-title") || "Preview", htmlContent: svg.outerHTML });
        }
        break;
      }
      case "lightbox-image": {
        const src = actionEl.getAttribute("data-src") || "";
        const title = actionEl.getAttribute("data-title") || "Image";
        const path = actionEl.getAttribute("data-path") || null;
        openLightbox({
          title,
          htmlContent: '<img src="' + escapeHtml(src) + '" alt="' + escapeHtml(title) + '">',
          quickLookPath: path,
        });
        break;
      }
      case "quicklook": {
        const path = actionEl.getAttribute("data-path");
        if (path) postToSwift({ type: "openQuickLook", path });
        break;
      }
      case "open-file": {
        const rawPath = actionEl.getAttribute("data-file-path");
        const parsed = parseFileLink(rawPath);
        if (parsed && parsed.filePath) {
          postToSwift({
            type: "openLink",
            filePath: parsed.filePath,
            line: parsed.line,
            column: parsed.column,
          });
        }
        break;
      }
      case "open-url": {
        const url = actionEl.getAttribute("data-url");
        if (url) postToSwift({ type: "openLink", url });
        break;
      }
      case "inspect-subagent": {
        const id = actionEl.getAttribute("data-subagent-id");
        if (id) postToSwift({ type: "inspectSubagent", id });
        break;
      }
      case "invoke-skill": {
        const name = actionEl.getAttribute("data-skill-name");
        if (name) postToSwift({ type: "invokeSkill", name });
        break;
      }
      case "expand-widget": {
        const widgetID = actionEl.getAttribute("data-widget-id");
        const fullHeight = parseInt(actionEl.getAttribute("data-full-height") || "800", 10);
        const iframe = state.widgetFrames.get(widgetID);
        if (iframe) {
          iframe.dataset.expanded = "1";
          iframe.style.height = Math.min(Math.max(fullHeight, 60), 2400) + "px";
          const cap = actionEl.closest(".media-caption");
          if (cap) cap.remove();
        }
        break;
      }
      case "toggle-raw-pty": {
        postToSwift({ type: "toggleRawPTY" });
        break;
      }
      default:
        break;
    }
  });

  // ─── Theme Application (MactermTheme + TerminalFont Sync) ───────────────────
  function applyTheme(tokens) {
    if (!tokens) return;
    state.theme = Object.assign({}, state.theme, tokens);
    const root = document.documentElement;
    root.classList.add("theme-switching");
    root.classList.toggle("theme-light", !state.theme.isDark);
    root.classList.toggle("theme-dark", Boolean(state.theme.isDark));

    const vars = {
      "--bg": state.theme.bg,
      "--bg-solid": state.theme.bgSolid || state.theme.bg,
      "--bg-elevated": state.theme.bgElevated,
      "--surface": state.theme.surface,
      "--surface-elevated": state.theme.surfaceElevated || state.theme.surface,
      "--surface-subtle": state.theme.surfaceSubtle,
      "--border": state.theme.border,
      "--border-strong": state.theme.borderStrong,
      "--fg": state.theme.fg,
      "--fg-muted": state.theme.fgMuted,
      "--fg-dim": state.theme.fgDim,
      "--accent": state.theme.accent,
      "--accent-soft": state.theme.accentSoft,
      "--success": state.theme.success,
      "--success-soft": state.theme.successSoft || state.theme.diffAddBg,
      "--warning": state.theme.warning,
      "--warning-soft": state.theme.warningSoft || "rgba(229,181,103,0.14)",
      "--failure": state.theme.failure,
      "--failure-soft": state.theme.failureSoft || state.theme.diffDelBg,
      "--code-bg": state.theme.codeBg,
      "--code-border": state.theme.codeBorder,
      "--diff-add-bg": state.theme.diffAddBg,
      "--diff-add-fg": state.theme.diffAddFg,
      "--diff-del-bg": state.theme.diffDelBg,
      "--diff-del-fg": state.theme.diffDelFg,
      "--search-bg": state.theme.searchBg,
      "--search-selected-bg": state.theme.searchSelectedBg,
      "--font-mono": state.theme.monoFontFamily,
      "--font-sans": state.theme.sansFontFamily,
      "--font-size-base": (state.theme.baseFontSize || 14.5) + "px",
    };

    for (const [k, v] of Object.entries(vars)) {
      if (v != null) root.style.setProperty(k, String(v));
    }

    // Force synchronous style recalc while transitions are disabled so color flips are instantaneous
    void root.offsetHeight;
    requestAnimationFrame(() => root.classList.remove("theme-switching"));
    setTimeout(() => root.classList.remove("theme-switching"), 32);

    // Refresh Mermaid diagrams and only turns containing sandboxed HTML widgets
    rerenderMountedMermaidDiagrams();
    if (state.snapshot) {
      const widgetTurns = new Set();
      for (const iframe of dom.timeline.querySelectorAll("iframe[data-widget-frame]")) {
        const turnEl = iframe.closest(".turn");
        if (turnEl && turnEl.dataset.turnId) widgetTurns.add(turnEl.dataset.turnId);
      }
      for (const turnID of widgetTurns) {
        rerenderTurnInPlace(turnID);
      }
    }
  }

  // ─── Public Bridge API (Swift → JS) ─────────────────────────────────────────
  window.HermitCanvas = {
    setTheme(tokens) {
      applyTheme(tokens);
    },
    setDocument(snapshot) {
      renderDocument(snapshot, false);
    },
    patchStreamingBlock(patch) {
      enqueueBlockPatch(patch);
    },
    mountWidget(widgetID, url) {
      const iframe = state.widgetFrames.get(widgetID);
      if (iframe && iframe.isConnected) {
        iframe.src = url;
      }
    },
    setFindQuery(query) {
      applyFindHighlights(query, true);
    },
    findNext() {
      stepFind(1);
    },
    findPrevious() {
      stepFind(-1);
    },
    scrollToBottom() {
      scrollToBottom(true);
    },
    // Exposed for automated offline verification
    _debug: {
      classifyHTML,
      renderMarkdownToHTML,
      formatThinkingSummary,
      parseFileLink,
      toMediaSrc,
    },
  };

  // Notify Swift immediately once lightweight core scripts load (Mermaid lazy-loads on demand)
  function notifyReady() {
    postToSwift({ type: "ready" });
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", notifyReady);
  } else {
    notifyReady();
  }
})();
