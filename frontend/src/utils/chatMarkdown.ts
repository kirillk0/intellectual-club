import DOMPurify, { type Config } from 'dompurify';
import { marked } from 'marked';
import type { Options as TemmlOptions } from 'temml';
import temmlScriptUrl from 'temml/dist/temml.min.js?url&no-inline';

import { translate } from '@/i18n';
import type { ChatMessageContent } from '@/types/api';
import { highlightCodeBlocks } from './syntaxHighlight';

marked.setOptions({ breaks: true });

type MathDelimiter = {
  left: string;
  right: string;
  display: boolean;
  preserveDelimiters?: boolean;
  isValidStart?: (text: string, index: number) => boolean;
  isValidEnd?: (text: string, index: number) => boolean;
};

type MathSegment =
  | { type: 'text'; value: string }
  | { type: 'math'; value: string; raw: string; display: boolean };

type TemmlAutoRenderOptions = TemmlOptions & {
  macros?: Record<string, unknown>;
};

type TemmlStatic = typeof import('temml').default;

type PreparedMarkdownMath = {
  markdown: string;
  placeholders: Map<string, Extract<MathSegment, { type: 'math' }>>;
};

type MarkdownFence = {
  char: '`' | '~';
  len: number;
};

type MarkdownMathChunk = {
  value: string;
  protectMath: boolean;
};

const isWhitespace = (value: string | undefined) => value != null && /\s/u.test(value);

const isDigit = (value: string | undefined) => value != null && /\d/u.test(value);

const isEscaped = (text: string, index: number) => {
  let backslashCount = 0;
  let cursor = index - 1;

  while (cursor >= 0 && text[cursor] === '\\') {
    backslashCount += 1;
    cursor -= 1;
  }

  return backslashCount % 2 === 1;
};

const DOLLAR_DELIMITER: MathDelimiter = {
  left: '$',
  right: '$',
  display: false,
  isValidStart: (text, index) => {
    const prev = text[index - 1];
    const next = text[index + 1];
    return !isWhitespace(next) && !isDigit(prev);
  },
  isValidEnd: (text, index) => {
    const prev = text[index - 1];
    const next = text[index + 1];
    return !isWhitespace(prev) && !isDigit(next);
  },
};

const MATH_DELIMITERS: MathDelimiter[] = [
  { left: '$$', right: '$$', display: true },
  { left: '\\[', right: '\\]', display: true },
  { left: '\\(', right: '\\)', display: false },
  { left: '\\begin{equation}', right: '\\end{equation}', display: true, preserveDelimiters: true },
  { left: '\\begin{equation*}', right: '\\end{equation*}', display: true, preserveDelimiters: true },
  { left: '\\begin{align}', right: '\\end{align}', display: true, preserveDelimiters: true },
  { left: '\\begin{align*}', right: '\\end{align*}', display: true, preserveDelimiters: true },
  { left: '\\begin{alignat}', right: '\\end{alignat}', display: true, preserveDelimiters: true },
  { left: '\\begin{alignat*}', right: '\\end{alignat*}', display: true, preserveDelimiters: true },
  { left: '\\begin{gather}', right: '\\end{gather}', display: true, preserveDelimiters: true },
  { left: '\\begin{gather*}', right: '\\end{gather*}', display: true, preserveDelimiters: true },
  { left: '\\begin{CD}', right: '\\end{CD}', display: true, preserveDelimiters: true },
  { left: '\\ref{', right: '}', display: false, preserveDelimiters: true },
  { left: '\\eqref{', right: '}', display: false, preserveDelimiters: true },
  DOLLAR_DELIMITER,
];

const appendMarkdownMathChunk = (chunks: MarkdownMathChunk[], value: string, protectMath: boolean) => {
  if (!value) return;

  const previous = chunks[chunks.length - 1];
  if (previous && previous.protectMath === protectMath) {
    previous.value += value;
    return;
  }

  chunks.push({ value, protectMath });
};

const stripBlockQuoteMarkers = (line: string) => {
  let rest = line;

  while (true) {
    const match = /^ {0,3}>[ \t]?/u.exec(rest);
    if (!match) return rest;
    rest = rest.slice(match[0].length);
  }
};

const matchOpeningFence = (line: string): MarkdownFence | null => {
  const match = /^ {0,3}([`~]{3,})/u.exec(stripBlockQuoteMarkers(line));
  if (!match) return null;

  const marker = match[1] ?? '';
  return {
    char: marker[0] as '`' | '~',
    len: marker.length,
  };
};

const matchesClosingFence = (line: string, fence: MarkdownFence) => {
  const match = /^ {0,3}([`~]{3,})[ \t]*$/u.exec(stripBlockQuoteMarkers(line));
  if (!match) return false;

  const marker = match[1] ?? '';
  return marker[0] === fence.char && marker.length >= fence.len;
};

const splitMarkdownFencedBlocks = (input: string): MarkdownMathChunk[] => {
  const chunks: MarkdownMathChunk[] = [];
  const lines = input.split(/(\r?\n)/u);
  let fence: MarkdownFence | null = null;

  for (let index = 0; index < lines.length; index += 2) {
    const line = lines[index] ?? '';
    const lineEnding = lines[index + 1] ?? '';
    const value = line + lineEnding;

    if (fence) {
      appendMarkdownMathChunk(chunks, value, true);
      if (matchesClosingFence(line, fence)) fence = null;
      continue;
    }

    const openingFence = matchOpeningFence(line);
    if (openingFence) {
      fence = openingFence;
      appendMarkdownMathChunk(chunks, value, true);
      continue;
    }

    appendMarkdownMathChunk(chunks, value, false);
  }

  return chunks;
};

const splitInlineCodeSpans = (input: string): MarkdownMathChunk[] => {
  const chunks: MarkdownMathChunk[] = [];
  let cursor = 0;

  while (cursor < input.length) {
    const opening = /`+/gu.exec(input.slice(cursor));
    if (!opening?.[0]) {
      appendMarkdownMathChunk(chunks, input.slice(cursor), false);
      break;
    }

    const openStart = cursor + opening.index;
    const marker = opening[0];
    const contentStart = openStart + marker.length;
    const closeStart = input.indexOf(marker, contentStart);

    if (closeStart === -1) {
      appendMarkdownMathChunk(chunks, input.slice(cursor), false);
      break;
    }

    appendMarkdownMathChunk(chunks, input.slice(cursor, openStart), false);
    appendMarkdownMathChunk(chunks, input.slice(openStart, closeStart + marker.length), true);
    cursor = closeStart + marker.length;
  }

  return chunks;
};

const splitMarkdownForMath = (input: string): MarkdownMathChunk[] => {
  const chunks: MarkdownMathChunk[] = [];

  splitMarkdownFencedBlocks(input).forEach((chunk) => {
    if (chunk.protectMath) {
      appendMarkdownMathChunk(chunks, chunk.value, true);
      return;
    }

    splitInlineCodeSpans(chunk.value).forEach((inlineChunk) => {
      appendMarkdownMathChunk(chunks, inlineChunk.value, inlineChunk.protectMath);
    });
  });

  return chunks;
};

const TEMML_RENDER_OPTIONS: TemmlAutoRenderOptions = {
  throwOnError: true,
  strict: false,
};

let temmlPromise: Promise<TemmlStatic> | null = null;
let temmlScriptPromise: Promise<TemmlStatic> | null = null;
let temmlStylesPromise: Promise<void> | null = null;

const loadTemmlStyles = async () => {
  if (document.querySelector('style[data-temml-css="true"]')) return;

  if (!temmlStylesPromise) {
    temmlStylesPromise = Promise.all([
      import('temml/dist/Temml-Local.css?raw'),
      import('temml/dist/Temml.woff2?url'),
    ])
      .then(([cssModule, fontModule]) => {
        if (document.querySelector('style[data-temml-css="true"]')) return;

        const css = cssModule.default.replace(/url\((['"]?)Temml\.woff2\1\)/gu, `url("${fontModule.default}")`);
        const style = document.createElement('style');
        style.setAttribute('data-temml-css', 'true');
        style.textContent = css;
        document.head.appendChild(style);
      })
      .catch((error) => {
        temmlStylesPromise = null;
        throw error;
      });
  }

  return temmlStylesPromise;
};

const getWindowTemml = () => (window as Window & { temml?: TemmlStatic }).temml;

const getTemmlScriptUrl = () => {
  if (temmlScriptUrl.startsWith('/assets/')) return temmlScriptUrl;
  if (temmlScriptUrl.startsWith('/')) return `/assets${temmlScriptUrl}`;
  return temmlScriptUrl;
};

const loadTemmlScript = async () => {
  const loadedTemml = getWindowTemml();
  if (loadedTemml) return loadedTemml;

  if (!temmlScriptPromise) {
    temmlScriptPromise = new Promise<TemmlStatic>((resolve, reject) => {
      const existingScript = document.querySelector<HTMLScriptElement>('script[data-temml-script="true"]');
      const script = existingScript ?? document.createElement('script');

      const handleLoad = () => {
        const temml = getWindowTemml();
        if (temml) {
          resolve(temml);
          return;
        }

        temmlScriptPromise = null;
        reject(new Error('Temml script loaded without exposing window.temml'));
      };

      const handleError = () => {
        temmlScriptPromise = null;
        reject(new Error('Failed to load Temml script'));
      };

      script.addEventListener('load', handleLoad, { once: true });
      script.addEventListener('error', handleError, { once: true });

      if (!existingScript) {
        script.async = true;
        script.src = getTemmlScriptUrl();
        script.setAttribute('data-temml-script', 'true');
        document.head.appendChild(script);
      }
    }).catch((error) => {
      temmlScriptPromise = null;
      throw error;
    });
  }

  return temmlScriptPromise;
};

const loadTemml = async () => {
  if (!temmlPromise) {
    temmlPromise = Promise.all([loadTemmlScript(), loadTemmlStyles()])
      .then(([temml]) => temml)
      .catch((error) => {
        temmlPromise = null;
        throw error;
      });
  }

  return temmlPromise;
};

const normalizeChatMarkdown = (input: string) => {
  const lines = input.split(/\r?\n/);

  let fence: MarkdownFence | null = null;

  const normalized = lines.map((line) => {
    if (fence) {
      if (matchesClosingFence(line, fence)) fence = null;
      return line;
    }

    const openingFence = matchOpeningFence(line);
    if (openingFence) {
      fence = openingFence;
      return line;
    }

    return line.replace(/^(\s{0,3})(#{1,6})(?=[^\s#])/, '$1$2 ');
  });

  return normalized.join('\n');
};

const SANITIZE_OPTIONS: Config = {
  USE_PROFILES: { html: true, mathMl: true },
  FORBID_TAGS: [
    'style',
    'link',
    'meta',
    'base',
    'iframe',
    'object',
    'embed',
    'portal',
    'frame',
    'frameset',
  ],
  FORBID_ATTR: ['style', 'srcset', 'formaction'],
};

const findNextMathDelimiter = (text: string, startIndex: number) => {
  for (let index = startIndex; index < text.length; index += 1) {
    const marker = text[index];
    if (marker !== '$' && marker !== '\\') continue;

    for (const delimiter of MATH_DELIMITERS) {
      if (!text.startsWith(delimiter.left, index)) continue;
      if (isEscaped(text, index)) continue;
      if (delimiter.isValidStart && !delimiter.isValidStart(text, index)) continue;
      return { delimiter, index };
    }
  }

  return null;
};

const findMathEnd = (text: string, delimiter: MathDelimiter, startIndex: number) => {
  let index = startIndex;
  let braceLevel = 0;

  while (index < text.length) {
    const char = text[index];

    if (
      braceLevel <= 0 &&
      text.startsWith(delimiter.right, index) &&
      !isEscaped(text, index) &&
      (!delimiter.isValidEnd || delimiter.isValidEnd(text, index))
    ) {
      return index;
    }

    if (char === '\\') {
      index += 2;
      continue;
    }

    if (char === '{') braceLevel += 1;
    if (char === '}') braceLevel -= 1;

    index += 1;
  }

  return -1;
};

const splitTextIntoMathSegments = (text: string): MathSegment[] => {
  const segments: MathSegment[] = [];
  let cursor = 0;

  while (cursor < text.length) {
    const next = findNextMathDelimiter(text, cursor);
    if (!next) {
      segments.push({ type: 'text', value: text.slice(cursor) });
      break;
    }

    if (next.index > cursor) {
      segments.push({ type: 'text', value: text.slice(cursor, next.index) });
    }

    const mathStart = next.index + next.delimiter.left.length;
    const mathEnd = findMathEnd(text, next.delimiter, mathStart);

    if (mathEnd === -1) {
      segments.push({ type: 'text', value: next.delimiter.left });
      cursor = mathStart;
      continue;
    }

    const raw = text.slice(next.index, mathEnd + next.delimiter.right.length);
    const value = next.delimiter.preserveDelimiters
      ? raw
      : text.slice(mathStart, mathEnd);

    segments.push({
      type: 'math',
      value,
      raw,
      display: next.delimiter.display,
    });

    cursor = mathEnd + next.delimiter.right.length;
  }

  if (!segments.length) return [{ type: 'text', value: text }];
  return segments;
};

const escapeRegex = (value: string) => value.replace(/[.*+?^${}()|[\]\\]/gu, '\\$&');

const prepareMarkdownMath = (input: string): PreparedMarkdownMath => {
  const placeholders = new Map<string, Extract<MathSegment, { type: 'math' }>>();
  let placeholderIndex = 0;

  const markdown = splitMarkdownForMath(input)
    .map((chunk) => {
      if (chunk.protectMath) return chunk.value;

      return splitTextIntoMathSegments(chunk.value)
        .map((segment) => {
          if (segment.type === 'text') return segment.value;

          const placeholder = `ICTEXPLACEHOLDER${placeholderIndex}IC`;
          placeholderIndex += 1;
          placeholders.set(placeholder, segment);
          return placeholder;
        })
        .join('');
    })
    .join('');

  return { markdown, placeholders };
};

const appendRenderedMath = (
  fragment: DocumentFragment,
  segment: Extract<MathSegment, { type: 'math' }>,
  macros: Record<string, unknown>,
  temml: TemmlStatic
) => {
  try {
    const rendered = temml.renderToString(segment.value, {
      ...TEMML_RENDER_OPTIONS,
      displayMode: segment.display,
      macros,
    });
    const template = document.createElement('template');
    template.innerHTML = DOMPurify.sanitize(rendered, SANITIZE_OPTIONS);
    fragment.appendChild(template.content.cloneNode(true));
  } catch {
    fragment.append(document.createTextNode(segment.raw));
  }
};

const restoreMathPlaceholders = (
  root: HTMLElement,
  placeholders: Map<string, Extract<MathSegment, { type: 'math' }>>
) => {
  if (!placeholders.size) return;

  const tokenPattern = new RegExp(
    Array.from(placeholders.keys())
      .map((token) => escapeRegex(token))
      .join('|'),
    'gu'
  );

  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  const targets: Text[] = [];

  while (walker.nextNode()) {
    const node = walker.currentNode as Text;
    tokenPattern.lastIndex = 0;
    if (tokenPattern.test(node.data)) targets.push(node);
  }

  targets.forEach((textNode) => {
    const fragment = document.createDocumentFragment();
    let lastIndex = 0;
    tokenPattern.lastIndex = 0;

    let match: RegExpExecArray | null;
    // eslint-disable-next-line no-cond-assign
    while ((match = tokenPattern.exec(textNode.data)) !== null) {
      const token = match[0];
      const start = match.index;
      const end = start + token.length;
      const segment = placeholders.get(token);

      if (start > lastIndex) {
        fragment.append(document.createTextNode(textNode.data.slice(lastIndex, start)));
      }

      if (!segment) {
        fragment.append(document.createTextNode(token));
      } else {
        fragment.append(document.createTextNode(segment.raw));
      }

      lastIndex = end;
    }

    if (lastIndex < textNode.data.length) {
      fragment.append(document.createTextNode(textNode.data.slice(lastIndex)));
    }

    textNode.replaceWith(fragment);
  });
};

const renderTexExpressions = async (root: HTMLElement) => {
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  const targets: Array<{ textNode: Text; segments: MathSegment[] }> = [];

  while (walker.nextNode()) {
    const node = walker.currentNode as Text;
    const parent = node.parentElement;
    if (!parent) continue;
    if (parent.closest('pre, code, script, style, textarea, option, math')) continue;
    if (!node.data.includes('$') && !node.data.includes('\\')) continue;

    const segments = splitTextIntoMathSegments(node.data);
    if (!segments.some((segment) => segment.type === 'math')) continue;
    targets.push({ textNode: node, segments });
  }

  if (!targets.length) return;

  const temml = await loadTemml();
  const macros: Record<string, unknown> = {};

  targets.forEach(({ textNode, segments }) => {
    if (!textNode.parentNode) return;
    const fragment = document.createDocumentFragment();
    segments.forEach((segment) => {
      if (segment.type === 'text') {
        fragment.append(document.createTextNode(segment.value));
        return;
      }

      appendRenderedMath(fragment, segment, macros, temml);
    });

    textNode.replaceWith(fragment);
  });

  try {
    temml.postProcess(root);
  } catch {
    // Keep rendered output even if post-processing fails.
  }
};

const speechRanges = (text: string) => {
  const ranges: { start: number; end: number }[] = [];
  let offset = 0;

  for (const line of text.split('\n')) {
    const opening = /^\s*—(?=\s)/u.exec(line);
    let speechStart = opening ? opening[0].length - 1 : null;

    // Consume quoted phrases as a whole so their punctuation cannot start an attribution.
    for (const match of line.matchAll(/«[^»]+»|“[^”]+”|"[^"]+"|([,.!?…:])\s+—(?=\s)/gu)) {
      const punctuation = match[1];
      if (!punctuation) {
        if (speechStart === null) {
          ranges.push({ start: offset + match.index, end: offset + match.index + match[0].length });
        }
      } else if (opening) {
        if (speechStart === null) {
          speechStart = match.index + match[0].length - 1;
        } else if (punctuation !== ':') {
          ranges.push({ start: offset + speechStart, end: offset + match.index + 1 });
          speechStart = null;
        }
      }
    }

    if (speechStart !== null) ranges.push({ start: offset + speechStart, end: offset + line.length });
    offset += line.length + 1;
  }
  return ranges;
};

const highlightQuotes = (root: HTMLElement) => {
  if (!/[—«“"]/u.test(root.textContent ?? '')) return;
  const nodes: { node: Text; offset: number }[] = [];
  let text = '';

  // Read rendered lines across inline markup while keeping offsets into the original text nodes.
  const collect = (node: Node) => {
    if (node.nodeType === Node.TEXT_NODE) {
      const textNode = node as Text;
      nodes.push({ node: textNode, offset: text.length });
      text += textNode.data;
      return;
    }
    if (!(node instanceof Element)) return;
    if (node.matches('br, pre, hr')) {
      text += '\n';
      return;
    }
    if (node.matches('code, math, img, textarea, script, style')) {
      text += '\uFFFC';
      return;
    }

    const block = node.matches('p, div, blockquote, li, h1, h2, h3, h4, h5, h6, td, th, details, summary');
    if (block) text += '\n';
    node.childNodes.forEach(collect);
    if (block) text += '\n';
  };
  collect(root);

  const ranges = speechRanges(text);
  let first = 0;
  for (const { node, offset } of nodes) {
    const end = offset + node.length;
    while (first < ranges.length && ranges[first].end <= offset) first++;
    if (first === ranges.length) break;
    if (ranges[first].start >= end) continue;

    const fragment = document.createDocumentFragment();
    let cursor = 0;
    for (let i = first; i < ranges.length && ranges[i].start < end; i++) {
      const start = Math.max(0, ranges[i].start - offset);
      const stop = Math.min(node.length, ranges[i].end - offset);
      fragment.append(node.data.slice(cursor, start));
      const span = document.createElement('span');
      span.className = 'quote-highlight';
      span.textContent = node.data.slice(start, stop);
      fragment.append(span);
      cursor = stop;
    }
    fragment.append(node.data.slice(cursor));
    node.replaceWith(fragment);
  }
};

const wrapTables = (html: string) => {
  if (!html.includes('<table')) return html;
  const doc = new DOMParser().parseFromString(html, 'text/html');
  doc.querySelectorAll('table').forEach((table) => {
    if (table.closest('.table-scroll')) return;
    const wrapper = doc.createElement('div');
    wrapper.className = 'table-scroll';
    table.parentNode?.insertBefore(wrapper, table);
    wrapper.appendChild(table);
  });
  return doc.body.innerHTML;
};

const addCodeCopyButtons = (root: HTMLElement) => {
  root.querySelectorAll('pre > code').forEach((code) => {
    const pre = code.parentElement;
    if (!pre || pre.parentElement?.classList.contains('code-copy-block')) return;

    const wrapper = document.createElement('div');
    wrapper.className = 'code-copy-block';

    const button = document.createElement('button');
    button.type = 'button';
    button.className = 'code-copy-button';
    button.setAttribute('data-code-copy-button', 'true');
    button.setAttribute('aria-label', 'Copy code');
    button.setAttribute('title', 'Copy code');

    pre.parentNode?.insertBefore(wrapper, pre);
    wrapper.append(button, pre);
  });
};

const isExternalHref = (href: string) => {
  try {
    const url = new URL(href, window.location.href);

    if (url.protocol === 'http:' || url.protocol === 'https:') {
      return url.origin !== window.location.origin;
    }

    return url.protocol !== window.location.protocol;
  } catch (_error) {
    return false;
  }
};

const addSafeExternalLinkTargets = (root: HTMLElement) => {
  root.querySelectorAll<HTMLAnchorElement>('a[href]').forEach((anchor) => {
    const href = anchor.getAttribute('href') || '';
    if (!isExternalHref(href)) return;

    const relValues = new Set(
      (anchor.getAttribute('rel') || '')
        .split(/\s+/u)
        .map((value) => value.trim())
        .filter(Boolean)
    );

    relValues.add('noopener');
    relValues.add('noreferrer');

    anchor.setAttribute('target', '_blank');
    anchor.setAttribute('rel', Array.from(relValues).join(' '));
  });
};

const applyImageLoadingDefaults = (root: HTMLElement, liveChat: boolean) => {
  root.querySelectorAll<HTMLImageElement>('img').forEach((image) => {
    image.setAttribute('loading', 'lazy');
    image.setAttribute('decoding', 'async');
    if (liveChat && image.hasAttribute('src') && !image.hasAttribute('width') && !image.hasAttribute('height')) {
      image.classList.add('chat-image-pending');
    }
  });
};

// Match ChatFilesController's inline limit to skip even the request when the size is known.
const MAX_INLINE_IMAGE_BYTES = 1024 * 1024;
const attachmentPath = /^\/api\/bff\/chat-files\/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$/iu;

type ImageHint = 'link' | { width: number; height: number };

export const chatImageHints = (contents: ChatMessageContent[]) => {
  const hints = new Map<string, ImageHint>();
  for (const { media } of contents) {
    if (!media?.file_external_id) continue;
    const id = media.file_external_id.toLowerCase();
    const { width, height } = media;
    if (media.size_bytes > MAX_INLINE_IMAGE_BYTES) {
      hints.set(id, 'link');
    } else if (width && height && width > 0 && height > 0 && !hints.has(id)) {
      hints.set(id, { width, height });
    }
  }
  return hints;
};

const replaceImageWithLink = (image: Element, url: string) => {
  const name = image.getAttribute('alt')?.trim();
  const label = name ? translate('View image “{name}”', { name }) : translate('View image');
  const parentLink = image.closest('a');
  if (parentLink?.getAttribute('href') === url) {
    image.replaceWith(label);
    return;
  }

  const link = document.createElement('a');
  link.setAttribute('href', url);
  link.setAttribute('download', '');
  link.textContent = label;
  const title = image.getAttribute('title');
  if (title) link.title = title;
  if (parentLink) {
    // Keep an explicitly linked image's original destination without nesting anchors.
    image.replaceWith(name || parentLink.getAttribute('href') || '');
    parentLink.after(' ', link);
  } else {
    image.replaceWith(link);
  }
};

// A file from another message can return 204 for an inline request. Its full preview still works.
export const handleChatImageError = (event: Event) => {
  const image = event.target;
  if (!(image instanceof HTMLImageElement)) return;
  image.classList.remove('chat-image-pending');
  if (!image.classList.contains('chat-attachment-image')) return;
  const url = image.getAttribute('src')?.split('?')[0];
  if (url && attachmentPath.test(url)) replaceImageWithLink(image, url);
};

const resolveAttachmentReferences = (root: HTMLElement, imageHints?: ReadonlyMap<string, ImageHint>) => {
  const fileReference = /^file:\/\/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$/iu;

  root.querySelectorAll<HTMLAnchorElement | HTMLImageElement>('a[href], img[src]').forEach((element) => {
    if (element.closest('pre, code, math')) return;

    const isImage = element.tagName === 'IMG';
    const attribute = isImage ? 'src' : 'href';
    const match = fileReference.exec(element.getAttribute(attribute) || '');
    if (!match) return;

    const fileId = match[1].toLowerCase();
    const url = `/api/bff/chat-files/${fileId}`;
    if (isImage) {
      const hint = imageHints?.get(fileId);
      if (hint === 'link') return replaceImageWithLink(element, url);
      if (hint && !element.hasAttribute('width') && !element.hasAttribute('height')) {
        element.setAttribute('width', String(hint.width));
        element.setAttribute('height', String(hint.height));
      }
      element.setAttribute('src', `${url}?inline=1`);
      element.classList.add('chat-attachment-image');
    } else {
      element.setAttribute('href', url);
      element.setAttribute('download', '');
      element.removeAttribute('target');
    }
  });
};

export const clickedChatAttachmentFileId = (event: MouseEvent): string | null => {
  if (event.button !== 0 || event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return null;
  if (!(event.target instanceof Element)) return null;

  const anchor = event.target.closest<HTMLAnchorElement>('a[href]');
  const match = attachmentPath.exec(anchor?.getAttribute('href') || '');
  return match?.[1]?.toLowerCase() || null;
};

export const renderChatMessageHtml = (
  content: string | null | undefined,
  options?: { highlightCode?: boolean; codeCopyButtons?: boolean; attachmentLinks?: boolean; imageHints?: ReadonlyMap<string, ImageHint> }
) => {
  const raw = content == null || content === '' ? '…' : content;
  const prepared = prepareMarkdownMath(raw);
  const normalized = normalizeChatMarkdown(prepared.markdown);
  const html = marked.parse(normalized) as string;
  const template = document.createElement('template');
  const wrapper = document.createElement('div');
  // Keep parsing inert until file references are resolved and HTML is sanitized.
  template.content.append(wrapper);
  wrapper.innerHTML = html;

  if (options?.attachmentLinks) {
    resolveAttachmentReferences(wrapper, options.imageHints);
  }

  highlightQuotes(wrapper);
  restoreMathPlaceholders(wrapper, prepared.placeholders);
  if (options?.codeCopyButtons) {
    addCodeCopyButtons(wrapper);
  }

  const sanitized = DOMPurify.sanitize(wrapper.innerHTML, SANITIZE_OPTIONS);
  const sanitizedTemplate = document.createElement('template');
  const sanitizedWrapper = document.createElement('div');
  // Keep sanitized HTML inert while adding link targets and lazy-loading attributes.
  sanitizedTemplate.content.append(sanitizedWrapper);
  sanitizedWrapper.innerHTML = sanitized;
  addSafeExternalLinkTargets(sanitizedWrapper);
  applyImageLoadingDefaults(sanitizedWrapper, Boolean(options?.attachmentLinks));
  return wrapTables(sanitizedWrapper.innerHTML);
};

export const enhanceRenderedChatMessageHtml = async (
  root: HTMLElement,
  options?: { highlightCode?: boolean; highlightedAttr?: string }
) => {
  const tasks: Promise<void>[] = [renderTexExpressions(root)];

  if (options?.highlightCode) {
    tasks.push(highlightCodeBlocks(root, { highlightedAttr: options.highlightedAttr }));
  }

  await Promise.all(tasks);
};
