<template>
  <div class="pdf-preview">
    <div
      ref="scrollEl"
      class="pdf-preview__viewport"
      data-i18n-ignore
      :style="{ '--pdf-fit-page-heights': fitPageHeights + 'px' }"
      tabindex="0"
      :aria-label="title"
    >
      <div class="pdf-preview__pages">
        <div
          v-for="page in pages"
          :key="page.pageNumber"
          :ref="(el) => setPageElement(page.pageNumber, el as HTMLElement | null)"
          class="pdf-preview__page"
          :style="pageBoxStyle(page)"
          :data-page-number="page.pageNumber"
        >
          <div class="pdf-preview__canvas-wrap">
            <canvas
              :ref="(el) => setCanvasElement(page.pageNumber, el as HTMLCanvasElement | null)"
              class="pdf-preview__canvas"
            ></canvas>
          </div>
          <div
            :ref="(el) => setTextLayerElement(page.pageNumber, el as HTMLDivElement | null)"
            class="pdf-preview__text-layer textLayer"
          ></div>
        </div>
      </div>
    </div>

    <div class="pdf-preview__zoom-controls" role="group" :aria-label="translate('Zoom')">
      <button
        type="button"
        class="pdf-preview__zoom-btn"
        :disabled="!canZoomOut"
        :aria-label="translate('Zoom out')"
        :title="translate('Zoom out')"
        @click="zoomOut"
      >
        <SvgIcon name="minus" />
      </button>
      <button
        type="button"
        class="pdf-preview__zoom-btn"
        :disabled="!canZoomIn"
        :aria-label="translate('Zoom in')"
        :title="translate('Zoom in')"
        @click="zoomIn"
      >
        <SvgIcon name="plus" />
      </button>
    </div>
  </div>
</template>

<script setup lang="ts">
import { computed, nextTick, onBeforeUnmount, onMounted, ref, shallowRef, type CSSProperties } from 'vue';
import * as pdfjsLib from 'pdfjs-dist/legacy/build/pdf.mjs';
import pdfWorkerUrl from 'pdfjs-dist/legacy/build/pdf.worker.min.mjs?url&no-inline';
import pdfRendererUrl from 'pdfjs-dist/legacy/build/pdf.renderer.min.mjs?url&no-inline';

import SvgIcon from '@/components/icons/SvgIcon.vue';
import { translate } from '@/i18n';

interface PdfPageMeta {
  pageNumber: number;
  rawWidth: number;
  rawHeight: number;
  userUnit: number;
}

const props = defineProps<{
  url: string;
  title: string;
}>();

const emit = defineEmits<{
  ready: [];
  error: [];
}>();

const MIN_ZOOM = 1;
const MAX_ZOOM = 5;
const SNAP_TO_ONE_DELTA = 0.03;
const DESKTOP_ZOOM_STEPS = [1, 1.25, 1.5, 2, 2.5, 3, 4, 5] as const;
const PAGE_HORIZONTAL_PADDING = 12;
const MAX_BASE_FIT_SCALE = 2;
const MAX_CANVAS_PIXELS = 10_000_000;
const MAX_CANVAS_DIMENSION = 4096;
const MAX_RENDERED_CANVASES = 12;
const SCALE_RERENDER_THRESHOLD = 0.02;
const RESIZE_RERENDER_DEBOUNCE_MS = 100;
const WHEEL_RERENDER_DEBOUNCE_MS = 110;
const SCROLL_IDLE_MS = 100;
const IOS_GESTURE_EVENTS = ['gesturestart', 'gesturechange', 'gestureend'] as const;
const NON_PASSIVE_EVENT_OPTIONS: AddEventListenerOptions = { passive: false };

function resolvePdfWorkerSrc(rawUrl: string): string {
  if (/^(?:https?:|blob:|data:)/iu.test(rawUrl)) return rawUrl;
  if (rawUrl.startsWith('/assets/')) return rawUrl;
  if (rawUrl.startsWith('/')) return `/assets${rawUrl}`;
  return rawUrl;
}

if (!pdfjsLib.GlobalWorkerOptions.workerSrc) {
  pdfjsLib.GlobalWorkerOptions.workerSrc = resolvePdfWorkerSrc(pdfWorkerUrl);
}
if (!pdfjsLib.GlobalWorkerOptions.rendererSrc) {
  pdfjsLib.GlobalWorkerOptions.rendererSrc = resolvePdfWorkerSrc(pdfRendererUrl);
}

const scrollEl = ref<HTMLElement | null>(null);
const pages = shallowRef<PdfPageMeta[]>([]);
const containerWidth = ref(0);
const zoom = ref(1);

const fitPageHeights = computed(() =>
  pages.value.reduce((height, page) => height + page.rawHeight * pageFitScale(page), 0)
);
const canZoomOut = computed(() => zoom.value > MIN_ZOOM + 0.01);
const canZoomIn = computed(() => zoom.value < MAX_ZOOM - 0.01);

let disposed = false;
let loadingTask: pdfjsLib.PDFDocumentLoadingTask | null = null;
let pdfDoc: pdfjsLib.PDFDocumentProxy | null = null;
let intersectionObserver: IntersectionObserver | null = null;
let resizeObserver: ResizeObserver | null = null;
let rerenderTimer: number | null = null;
let scrollIdleTimer: number | null = null;

const pageElements = new Map<number, HTMLElement>();
const canvasElements = new Map<number, HTMLCanvasElement>();
const textLayerElements = new Map<number, HTMLDivElement>();
const pageProxies = new Map<number, Promise<pdfjsLib.PDFPageProxy>>();
const activeRenderTasks = new Map<number, { scale: number; task: pdfjsLib.RenderTask; done: Promise<void> }>();
const renderedCanvasScale = new Map<number, number>();
const renderedCanvasOrder: number[] = [];
const renderedTextLayers = new Map<number, pdfjsLib.TextLayer>();
const textLayerPromises = new Map<number, Promise<void>>();
const visiblePages = new Set<number>();

let pinch: { anchor: ZoomAnchor; distance: number; zoom: number } | null = null;
let remainingFinger: { x: number; y: number; scrollLeft: number; scrollTop: number } | null = null;

function clamp(value: number, min: number, max: number): number {
  return Math.min(Math.max(value, min), max);
}

function roundCssNumber(value: number): number {
  const rounded = Math.round(value * 1000) / 1000;
  return Object.is(rounded, -0) ? 0 : rounded;
}

function isCancelledError(error: unknown): boolean {
  if (!(error instanceof Error)) return false;
  return error.name === 'RenderingCancelledException' || error.name === 'AbortException';
}

function setPageElement(pageNumber: number, el: HTMLElement | null): void {
  const prev = pageElements.get(pageNumber);
  if (prev && prev !== el) {
    intersectionObserver?.unobserve(prev);
  }
  if (el) {
    pageElements.set(pageNumber, el);
    intersectionObserver?.observe(el);
  } else {
    pageElements.delete(pageNumber);
  }
}

function setCanvasElement(pageNumber: number, el: HTMLCanvasElement | null): void {
  if (el) canvasElements.set(pageNumber, el);
  else canvasElements.delete(pageNumber);
}

function setTextLayerElement(pageNumber: number, el: HTMLDivElement | null): void {
  if (el) textLayerElements.set(pageNumber, el);
  else textLayerElements.delete(pageNumber);
}

function effectiveContainerWidth(): number {
  if (containerWidth.value > 0) return containerWidth.value;
  const el = scrollEl.value;
  const measured = el ? el.clientWidth || el.getBoundingClientRect().width : 0;
  return measured > 0 ? measured : 360;
}

function pageFitScale(meta: PdfPageMeta): number {
  const available = Math.max(160, effectiveContainerWidth() - PAGE_HORIZONTAL_PADDING * 2);
  return Math.min(available / Math.max(meta.rawWidth, 1), MAX_BASE_FIT_SCALE);
}

function pageRenderScale(meta: PdfPageMeta): number {
  return pageFitScale(meta) * zoom.value;
}

function pageBoxStyle(meta: PdfPageMeta): CSSProperties {
  const scale = pageFitScale(meta);
  return {
    width: `calc(${meta.rawWidth * scale}px * var(--pdf-zoom, 1))`,
    height: `calc(${meta.rawHeight * scale}px * var(--pdf-zoom, 1))`,
    '--total-scale-factor': `calc(${scale * meta.userUnit} * var(--pdf-zoom, 1))`,
    '--scale-round-x': '1px',
    '--scale-round-y': '1px',
  };
}

function computeOutputScale(cssWidth: number, cssHeight: number): number {
  const dpr = Math.min(Math.max(window.devicePixelRatio || 1, 1), 3);
  const area = Math.max(1, cssWidth * cssHeight);
  const areaLimited = Math.sqrt(MAX_CANVAS_PIXELS / area);
  const dimLimited = MAX_CANVAS_DIMENSION / Math.max(cssWidth, cssHeight, 1);
  return Math.min(dpr, areaLimited, dimLimited);
}

function getPageProxy(pageNumber: number): Promise<pdfjsLib.PDFPageProxy> {
  const existing = pageProxies.get(pageNumber);
  if (existing) return existing;
  if (!pdfDoc) return Promise.reject(new Error('PDF document is not loaded.'));
  const promise = pdfDoc.getPage(pageNumber);
  pageProxies.set(pageNumber, promise);
  return promise;
}

function touchCanvasCache(pageNumber: number): void {
  const idx = renderedCanvasOrder.indexOf(pageNumber);
  if (idx >= 0) renderedCanvasOrder.splice(idx, 1);
  renderedCanvasOrder.push(pageNumber);

  while (renderedCanvasOrder.length > MAX_RENDERED_CANVASES) {
    const candidate = renderedCanvasOrder.find((n) => !visiblePages.has(n));
    if (candidate === undefined) break;
    const removeIdx = renderedCanvasOrder.indexOf(candidate);
    if (removeIdx >= 0) renderedCanvasOrder.splice(removeIdx, 1);
    activeRenderTasks.get(candidate)?.task.cancel();
    activeRenderTasks.delete(candidate);
    renderedCanvasScale.delete(candidate);
    const canvas = canvasElements.get(candidate);
    if (canvas) {
      canvas.width = 0;
      canvas.height = 0;
    }
  }
}

function releaseOffscreenTextLayers(selection: Selection | null): void {
  // Loading a new embedded font can force layout of every text span, even far offscreen.
  const range = selection?.rangeCount && !selection.isCollapsed ? selection.getRangeAt(0) : null;
  for (const [pageNumber, layer] of renderedTextLayers) {
    if (visiblePages.has(pageNumber)) continue;
    const container = textLayerElements.get(pageNumber);
    if (container && range?.intersectsNode(container)) continue;
    layer.cancel();
    renderedTextLayers.delete(pageNumber);
    container?.replaceChildren();
  }
}

async function ensureTextLayer(
  pageNumber: number,
  pdfPage: pdfjsLib.PDFPageProxy,
  viewport: pdfjsLib.PageViewport
): Promise<void> {
  const existingLayer = renderedTextLayers.get(pageNumber);
  if (existingLayer) {
    existingLayer.update({ viewport });
    return;
  }

  const inFlight = textLayerPromises.get(pageNumber);
  if (inFlight) return inFlight;

  // Keep selection drags working across pages, but defer new DOM during ordinary scrolling.
  if (scrollIdleTimer !== null && document.getSelection()?.isCollapsed) return;

  const container = textLayerElements.get(pageNumber);
  if (!container) return;

  const promise = (async () => {
    try {
      const textContent = await pdfPage.getTextContent();
      if (disposed || !visiblePages.has(pageNumber)) return;
      const currentContainer = textLayerElements.get(pageNumber);
      if (!currentContainer) return;

      currentContainer.replaceChildren();
      const textLayer = new pdfjsLib.TextLayer({
        textContentSource: textContent,
        container: currentContainer,
        viewport,
      });
      renderedTextLayers.set(pageNumber, textLayer);
      await textLayer.render();
    } catch (error) {
      if (!isCancelledError(error)) {
        renderedTextLayers.delete(pageNumber);
      }
    } finally {
      textLayerPromises.delete(pageNumber);
    }
  })();

  textLayerPromises.set(pageNumber, promise);
  return promise;
}

async function renderPage(pageNumber: number): Promise<void> {
  if (disposed || !pdfDoc) return;
  const meta = pages.value[pageNumber - 1];
  const targetCanvas = canvasElements.get(pageNumber);
  if (!meta || !targetCanvas) return;

  const pdfPage = await getPageProxy(pageNumber);
  if (disposed) return;

  const targetScale = pageRenderScale(meta);
  const viewport = pdfPage.getViewport({ scale: targetScale });
  void ensureTextLayer(pageNumber, pdfPage, viewport);

  const active = activeRenderTasks.get(pageNumber);
  if (active?.scale === targetScale) return active.done;
  if (active) {
    activeRenderTasks.delete(pageNumber);
    active.task.cancel();
  }
  const previousScale = renderedCanvasScale.get(pageNumber);
  if (previousScale !== undefined && Math.abs(1 - previousScale / targetScale) < SCALE_RERENDER_THRESHOLD) return;

  const cssWidth = Math.max(1, Math.floor(viewport.width));
  const cssHeight = Math.max(1, Math.floor(viewport.height));
  const outputScale = computeOutputScale(cssWidth, cssHeight);
  const pixelWidth = Math.max(1, Math.floor(cssWidth * outputScale));
  const pixelHeight = Math.max(1, Math.floor(cssHeight * outputScale));

  const scratchCanvas = document.createElement('canvas');
  scratchCanvas.width = pixelWidth;
  scratchCanvas.height = pixelHeight;

  const renderTask = pdfPage.render({
    canvas: scratchCanvas,
    viewport,
    transform: outputScale !== 1 ? [outputScale, 0, 0, outputScale, 0, 0] : undefined,
  });
  const done = renderTask.promise.then(() => {
    if (disposed || activeRenderTasks.get(pageNumber)?.task !== renderTask) return;
    targetCanvas.width = pixelWidth;
    targetCanvas.height = pixelHeight;
    const ctx = targetCanvas.getContext('2d');
    if (!ctx) throw new Error('PDF canvas is unavailable.');
    ctx.drawImage(scratchCanvas, 0, 0);
    renderedCanvasScale.set(pageNumber, targetScale);
    touchCanvasCache(pageNumber);
  }).catch((error: unknown) => {
    if (!isCancelledError(error)) throw error;
  }).finally(() => {
    scratchCanvas.width = 0;
    scratchCanvas.height = 0;
    if (activeRenderTasks.get(pageNumber)?.task === renderTask) activeRenderTasks.delete(pageNumber);
  });
  activeRenderTasks.set(pageNumber, { scale: targetScale, task: renderTask, done });
  return done;
}

function renderVisiblePages(): void {
  if (disposed || !pdfDoc || pinch) return;
  const toRender = visiblePages.size > 0 ? [...visiblePages] : pages.value.length > 0 ? [1] : [];
  toRender.sort((a, b) => a - b);
  for (const pageNumber of toRender) {
    void renderPage(pageNumber).catch(reportPreviewError);
  }
}

function scheduleRerender(delayMs: number): void {
  if (rerenderTimer !== null) window.clearTimeout(rerenderTimer);
  rerenderTimer = window.setTimeout(() => {
    rerenderTimer = null;
    renderVisiblePages();
  }, delayMs);
}

interface ZoomAnchor {
  page: HTMLElement;
  fracX: number;
  fracY: number;
  clientX: number;
  clientY: number;
}

function captureAnchor(clientX?: number, clientY?: number): ZoomAnchor | null {
  const scroller = scrollEl.value;
  if (!scroller) return null;
  const viewport = scroller.getBoundingClientRect();
  const x = clientX ?? viewport.left + viewport.width / 2;
  const y = clientY ?? viewport.top + viewport.height / 2;

  let anchor: ZoomAnchor | null = null;
  let nearest = Infinity;
  for (const page of pageElements.values()) {
    const rect = page.getBoundingClientRect();
    if (!rect.width || !rect.height) continue;
    const distance = Math.max(rect.top - y, y - rect.bottom, 0);
    if (distance < nearest) {
      nearest = distance;
      anchor = {
        page,
        fracX: (x - rect.left) / rect.width,
        fracY: (y - rect.top) / rect.height,
        clientX: x,
        clientY: y,
      };
      if (distance === 0) break;
    }
  }
  return anchor;
}

function restoreAnchor(anchor: ZoomAnchor | null): void {
  const scroller = scrollEl.value;
  if (!scroller || !anchor) return;
  const rect = anchor.page.getBoundingClientRect();
  scroller.scrollLeft += rect.left + rect.width * anchor.fracX - anchor.clientX;
  scroller.scrollTop += rect.top + rect.height * anchor.fracY - anchor.clientY;
}

function setZoom(value: number): void {
  const nextZoom = clamp(value, MIN_ZOOM, MAX_ZOOM);
  if (nextZoom === zoom.value) return;
  zoom.value = nextZoom;
  scrollEl.value?.style.setProperty('--pdf-zoom', String(nextZoom));
}

function commitZoom(nextZoom: number, clientX?: number, clientY?: number, rerenderDelayMs = 0): void {
  const anchor = captureAnchor(clientX, clientY);
  const snapToFit = nextZoom < zoom.value && nextZoom <= MIN_ZOOM + SNAP_TO_ONE_DELTA;
  setZoom(snapToFit ? MIN_ZOOM : roundCssNumber(nextZoom));
  restoreAnchor(anchor);
  if (rerenderDelayMs > 0) scheduleRerender(rerenderDelayMs);
  else renderVisiblePages();
}

function zoomIn(): void {
  const nextStep = DESKTOP_ZOOM_STEPS.find((step) => step > zoom.value + 0.02);
  if (nextStep !== undefined) commitZoom(nextStep);
}

function zoomOut(): void {
  for (let i = DESKTOP_ZOOM_STEPS.length - 1; i >= 0; i -= 1) {
    if (DESKTOP_ZOOM_STEPS[i] < zoom.value - 0.02) {
      commitZoom(DESKTOP_ZOOM_STEPS[i]);
      return;
    }
  }
}

function touchPair(event: TouchEvent) {
  const first = event.touches[0];
  const second = event.touches[1];
  return {
    x: (first.clientX + second.clientX) / 2,
    y: (first.clientY + second.clientY) / 2,
    distance: Math.max(1, Math.hypot(second.clientX - first.clientX, second.clientY - first.clientY)),
  };
}

function handleTouchStart(event: TouchEvent): void {
  const scroller = scrollEl.value;
  if (!scroller || event.touches.length < 2) return;
  if (event.cancelable) event.preventDefault();

  const { x, y, distance } = touchPair(event);
  const anchor = captureAnchor(x, y);
  if (!anchor) return;
  pinch = { anchor, distance, zoom: zoom.value };
  remainingFinger = null;
  // Stop native momentum while the fingers control both scale and scroll position.
  scroller.classList.add('pdf-preview__viewport--pinching');
}

function handleTouchMove(event: TouchEvent): void {
  const scroller = scrollEl.value;
  if (!scroller) return;

  if (pinch && event.touches.length >= 2) {
    if (event.cancelable) event.preventDefault();
    const { x, y, distance } = touchPair(event);
    pinch.anchor.clientX = x;
    pinch.anchor.clientY = y;
    setZoom(pinch.zoom * distance / pinch.distance);
    restoreAnchor(pinch.anchor);
  } else if (remainingFinger && event.touches.length === 1) {
    if (event.cancelable) event.preventDefault();
    scroller.scrollLeft = remainingFinger.scrollLeft + remainingFinger.x - event.touches[0].clientX;
    scroller.scrollTop = remainingFinger.scrollTop + remainingFinger.y - event.touches[0].clientY;
  }
}

function handleTouchEnd(event: TouchEvent): void {
  const scroller = scrollEl.value;
  if (!scroller || (!pinch && !remainingFinger)) return;
  if (event.touches.length >= 2) {
    handleTouchStart(event);
    return;
  }
  if (event.cancelable) event.preventDefault();
  if (pinch) {
    pinch = null;
    renderVisiblePages();
  }
  if (event.touches.length === 1) {
    const { clientX: x, clientY: y } = event.touches[0];
    remainingFinger = { x, y, scrollLeft: scroller.scrollLeft, scrollTop: scroller.scrollTop };
  } else {
    remainingFinger = null;
    scroller.classList.remove('pdf-preview__viewport--pinching');
  }
}

function handleTouchCancel(): void {
  pinch = null;
  remainingFinger = null;
  scrollEl.value?.classList.remove('pdf-preview__viewport--pinching');
  renderVisiblePages();
}

function containTextSelection(): void {
  const view = scrollEl.value;
  const selection = document.getSelection();
  releaseOffscreenTextLayers(selection);
  if (!view || !selection?.rangeCount || selection.isCollapsed) return;
  const { anchorNode, anchorOffset, focusNode, focusOffset } = selection;
  if (!anchorNode || !focusNode || view.contains(anchorNode) === view.contains(focusNode)) return;

  // WebKit can extend a PDF selection into the dialog when the first or last word is dragged.
  const atStart = !view.contains(selection.getRangeAt(0).startContainer);
  const spans = view.querySelectorAll('.textLayer span[role="presentation"]');
  const edge = (atStart ? spans[0] : spans[spans.length - 1])?.firstChild;
  if (!(edge instanceof Text)) return;
  const offset = atStart ? 0 : edge.length;
  if (view.contains(anchorNode)) {
    selection.setBaseAndExtent(anchorNode, anchorOffset, edge, offset);
  } else {
    selection.setBaseAndExtent(edge, offset, focusNode, focusOffset);
  }
}

function handleGesture(event: Event): void {
  if (event.cancelable) event.preventDefault();
}

function enableWheelZoom(): void {
  scrollEl.value?.addEventListener('wheel', handleWheel, NON_PASSIVE_EVENT_OPTIONS);
}

function handleKeyDown(event: KeyboardEvent): void {
  if (event.key === 'Control') enableWheelZoom();
}

function handleScroll(): void {
  if (scrollIdleTimer !== null) window.clearTimeout(scrollIdleTimer);
  scrollIdleTimer = window.setTimeout(() => {
    scrollIdleTimer = null;
    enableWheelZoom();
    if (rerenderTimer === null) renderVisiblePages();
  }, SCROLL_IDLE_MS);
}

function handleWheel(event: WheelEvent): void {
  if (!event.ctrlKey) {
    // Let the compositor handle the rest of the gesture without waiting for JavaScript.
    // Re-arm even at the document edge, where no scroll event will follow.
    scrollEl.value?.removeEventListener('wheel', handleWheel);
    handleScroll();
    return;
  }
  if (event.cancelable) event.preventDefault();
  const factor = Math.exp(-event.deltaY * 0.01);
  commitZoom(zoom.value * factor, event.clientX, event.clientY, WHEEL_RERENDER_DEBOUNCE_MS);
}

function handleContainerResize(): void {
  const scroller = scrollEl.value;
  if (!scroller || pinch) return;
  const nextWidth = scroller.clientWidth || scroller.getBoundingClientRect().width;
  if (nextWidth <= 0 || Math.abs(nextWidth - containerWidth.value) < 2) return;

  const anchor = captureAnchor();
  containerWidth.value = nextWidth;
  void nextTick(() => {
    restoreAnchor(anchor);
    scheduleRerender(RESIZE_RERENDER_DEBOUNCE_MS);
  });
}

function setupObservers(): void {
  const scroller = scrollEl.value;
  if (!scroller) return;

  containerWidth.value = scroller.clientWidth || scroller.getBoundingClientRect().width;

  if (typeof IntersectionObserver !== 'undefined') {
    intersectionObserver = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          const pageNum = Number((entry.target as HTMLElement).dataset.pageNumber || 0);
          if (!pageNum) continue;
          if (entry.isIntersecting) visiblePages.add(pageNum);
          else visiblePages.delete(pageNum);
        }
        releaseOffscreenTextLayers(document.getSelection());
        renderVisiblePages();
      },
      { root: scroller, rootMargin: '400px 0px' }
    );
    for (const el of pageElements.values()) {
      intersectionObserver.observe(el);
    }
  }

  if (typeof ResizeObserver !== 'undefined') {
    resizeObserver = new ResizeObserver(handleContainerResize);
    resizeObserver.observe(scroller);
  }
}

function reportPreviewError(error: unknown): void {
  if (disposed || isCancelledError(error)) return;
  console.warn('PDF preview failed.', error);
  emit('error');
}

async function loadDocument(): Promise<void> {
  try {
    const resources = `/assets/pdfjs/${pdfjsLib.version}/`;
    loadingTask = pdfjsLib.getDocument({
      url: props.url,
      withCredentials: true,
      enableHWA: true,
      cMapUrl: resources + 'cmaps/',
      standardFontDataUrl: resources + 'standard_fonts/',
      wasmUrl: resources + 'wasm/',
      iccUrl: resources + 'iccs/',
    });
    const doc = await loadingTask.promise;
    if (disposed) return;
    pdfDoc = doc;

    if (doc.numPages <= 0) {
      throw new Error('PDF document has no pages.');
    }

    const metaList: PdfPageMeta[] = new Array(doc.numPages);
    const BATCH_SIZE = 16;
    for (let start = 1; start <= doc.numPages; start += BATCH_SIZE) {
      const end = Math.min(doc.numPages, start + BATCH_SIZE - 1);
      const batch = [];
      for (let pageNumber = start; pageNumber <= end; pageNumber += 1) {
        batch.push(
          getPageProxy(pageNumber).then((page) => {
            const rawViewport = page.getViewport({ scale: 1 });
            metaList[pageNumber - 1] = {
              pageNumber,
              rawWidth: rawViewport.width,
              rawHeight: rawViewport.height,
              userUnit: rawViewport.userUnit,
            };
          })
        );
      }
      await Promise.all(batch);
      if (disposed) return;
    }

    pages.value = metaList;
    await nextTick();
    if (disposed) return;

    if (typeof IntersectionObserver === 'undefined') {
      const initialCount = Math.min(metaList.length, 5);
      for (let i = 1; i <= initialCount; i += 1) visiblePages.add(i);
    } else if (metaList.length > 0) {
      visiblePages.add(1);
    }

    await renderPage(1);
    if (disposed) return;

    emit('ready');
    renderVisiblePages();
  } catch (error) {
    reportPreviewError(error);
  }
}

onMounted(() => {
  document.addEventListener('selectionchange', containTextSelection);
  const scroller = scrollEl.value;
  if (scroller) {
    scroller.addEventListener('touchstart', handleTouchStart, NON_PASSIVE_EVENT_OPTIONS);
    scroller.addEventListener('touchmove', handleTouchMove, NON_PASSIVE_EVENT_OPTIONS);
    scroller.addEventListener('touchend', handleTouchEnd, NON_PASSIVE_EVENT_OPTIONS);
    scroller.addEventListener('touchcancel', handleTouchCancel, NON_PASSIVE_EVENT_OPTIONS);
    scroller.addEventListener('scroll', handleScroll, { passive: true });
    scroller.addEventListener('scrollend', enableWheelZoom);
    window.addEventListener('keydown', handleKeyDown);
    enableWheelZoom();
    for (const eventName of IOS_GESTURE_EVENTS) {
      scroller.addEventListener(eventName, handleGesture, NON_PASSIVE_EVENT_OPTIONS);
    }
  }
  setupObservers();
  void loadDocument();
});

onBeforeUnmount(() => {
  document.removeEventListener('selectionchange', containTextSelection);
  window.removeEventListener('keydown', handleKeyDown);
  if (scrollIdleTimer !== null) window.clearTimeout(scrollIdleTimer);
  disposed = true;
  if (rerenderTimer !== null) {
    window.clearTimeout(rerenderTimer);
    rerenderTimer = null;
  }

  const scroller = scrollEl.value;
  if (scroller) {
    scroller.removeEventListener('touchstart', handleTouchStart, NON_PASSIVE_EVENT_OPTIONS);
    scroller.removeEventListener('touchmove', handleTouchMove, NON_PASSIVE_EVENT_OPTIONS);
    scroller.removeEventListener('touchend', handleTouchEnd, NON_PASSIVE_EVENT_OPTIONS);
    scroller.removeEventListener('touchcancel', handleTouchCancel, NON_PASSIVE_EVENT_OPTIONS);
    scroller.removeEventListener('scroll', handleScroll);
    scroller.removeEventListener('scrollend', enableWheelZoom);
    scroller.removeEventListener('wheel', handleWheel);
    for (const eventName of IOS_GESTURE_EVENTS) {
      scroller.removeEventListener(eventName, handleGesture, NON_PASSIVE_EVENT_OPTIONS);
    }
  }

  intersectionObserver?.disconnect();
  resizeObserver?.disconnect();

  for (const { task } of activeRenderTasks.values()) task.cancel();
  activeRenderTasks.clear();

  for (const layer of renderedTextLayers.values()) layer.cancel();
  renderedTextLayers.clear();
  textLayerPromises.clear();

  for (const canvas of canvasElements.values()) {
    canvas.width = 0;
    canvas.height = 0;
  }

  pageProxies.clear();
  renderedCanvasScale.clear();
  renderedCanvasOrder.length = 0;
  visiblePages.clear();

  void loadingTask?.destroy();
  loadingTask = null;
  pdfDoc = null;
});
</script>

<style scoped>
.pdf-preview {
  position: relative;
  width: 100%;
  height: 100%;
  min-width: 0;
  min-height: 0;
  background: var(--color-surface-muted);
}

.pdf-preview__viewport {
  width: 100%;
  height: 100%;
  overflow: auto;
  overflow-anchor: none;
  overscroll-behavior: none;
  touch-action: pan-x pan-y;
}

.pdf-preview__viewport--pinching {
  overflow: hidden;
}

.pdf-preview__pages {
  position: relative;
  display: flex;
  flex-direction: column;
  align-items: center;
  gap: 12px;
  box-sizing: border-box;
  min-width: 100%;
  width: max-content;
  /* Keep the trailing space of a short document available for anchoring as its pages grow. */
  min-height: calc(100% + var(--pdf-fit-page-heights) * (var(--pdf-zoom, 1) - 1));
  padding: 12px;
}

.pdf-preview__page {
  position: relative;
  flex: 0 0 auto;
  direction: ltr;
  background: #fff;
  box-shadow: 0 1px 6px rgba(0, 0, 0, 0.14);
  overflow: hidden;
}

.pdf-preview__canvas-wrap {
  position: absolute;
  inset: 0;
}

.pdf-preview__canvas {
  display: block;
  width: 100%;
  height: 100%;
  pointer-events: none;
  user-select: none;
  -webkit-user-select: none;
}

.pdf-preview__text-layer {
  color-scheme: only light;
  position: absolute;
  text-align: initial;
  inset: 0;
  overflow: clip;
  opacity: 1;
  line-height: 1;
  letter-spacing: normal;
  word-spacing: normal;
  -webkit-text-size-adjust: none;
  text-size-adjust: none;
  forced-color-adjust: none;
  transform-origin: 0 0;
  caret-color: CanvasText;
  z-index: 1;
  --min-font-size: 1;
  --text-scale-factor: calc(var(--total-scale-factor) * var(--min-font-size));
  --min-font-size-inv: calc(1 / var(--min-font-size));
}

.pdf-preview__text-layer[data-main-rotation='90'] {
  transform: rotate(90deg) translateY(-100%);
}

.pdf-preview__text-layer[data-main-rotation='180'] {
  transform: rotate(180deg) translate(-100%, -100%);
}

.pdf-preview__text-layer[data-main-rotation='270'] {
  transform: rotate(270deg) translateX(-100%);
}

.pdf-preview__text-layer :deep(:is(span, br)) {
  color: transparent;
  position: absolute;
  white-space: pre;
  cursor: text;
  transform-origin: 0% 0%;
  -webkit-user-select: text;
  user-select: text;
}

.pdf-preview__text-layer :deep(> :not(.markedContent)),
.pdf-preview__text-layer :deep(.markedContent span:not(.markedContent)) {
  z-index: 1;
  --font-height: 0;
  font-size: calc(var(--text-scale-factor) * var(--font-height));
  --scale-x: 1;
  --rotate: 0deg;
  transform: rotate(var(--rotate)) scaleX(var(--scale-x)) scale(var(--min-font-size-inv));
}

.pdf-preview__text-layer :deep(.markedContent) {
  display: contents;
}

.pdf-preview__text-layer :deep(span[role='img']) {
  -webkit-user-select: none;
  user-select: none;
  cursor: default;
}

.pdf-preview__text-layer :deep(::selection) {
  background: rgba(37, 99, 235, 0.28);
  color: transparent;
}

.pdf-preview__text-layer :deep(br::selection) {
  background: transparent;
}

.pdf-preview__zoom-controls {
  position: absolute;
  z-index: 2;
  right: 12px;
  bottom: 12px;
  display: none;
  align-items: center;
  gap: 2px;
  padding: 3px;
  border: 1px solid var(--color-border-strong);
  border-radius: 999px;
  background: color-mix(in srgb, var(--color-surface) 92%, transparent);
  box-shadow: var(--shadow-modal);
  backdrop-filter: blur(8px);
}

@media (hover: hover) and (pointer: fine) {
  .pdf-preview__zoom-controls {
    display: inline-flex;
  }
}

.pdf-preview__zoom-btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 34px;
  height: 34px;
  padding: 0;
  border: 0;
  border-radius: 999px;
  background: transparent;
  color: var(--color-text);
  cursor: pointer;
  transition:
    background-color 0.12s ease,
    opacity 0.12s ease;
}

.pdf-preview__zoom-btn:hover:not(:disabled) {
  background: var(--color-surface-muted);
}

.pdf-preview__zoom-btn:disabled {
  opacity: 0.35;
  cursor: default;
}

:global(.attachment-preview-content--fullscreen) .pdf-preview__zoom-controls {
  right: calc(12px + var(--app-safe-area-right));
  bottom: calc(12px + var(--app-safe-area-bottom));
}

:global(.attachment-preview-content--fullscreen) .pdf-preview__pages {
  padding-top: calc(12px + var(--app-safe-area-top));
  padding-right: calc(12px + var(--app-safe-area-right));
  padding-bottom: calc(12px + var(--app-safe-area-bottom));
  padding-left: calc(12px + var(--app-safe-area-left));
}
</style>
