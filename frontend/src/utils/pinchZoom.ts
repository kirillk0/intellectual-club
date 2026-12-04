import { computed, onScopeDispose, ref, watch, type CSSProperties, type Ref } from 'vue';

const IOS_GESTURE_EVENTS = ['gesturestart', 'gesturechange', 'gestureend'] as const;
const NON_PASSIVE_EVENT_OPTIONS: AddEventListenerOptions = { passive: false };
const TAP_SLOP_PX = 6;
const CLICK_SUPPRESSION_MS = 450;
const SCALE_ONE_EPSILON = 0.001;
const SNAP_TO_ONE_DELTA = 0.03;

function clamp(value: number, min: number, max: number): number {
  return Math.min(Math.max(value, min), max);
}

function roundCssNumber(value: number): number {
  const rounded = Math.round(value * 1000) / 1000;
  return Object.is(rounded, -0) ? 0 : rounded;
}

function getTouchDistance(first: Touch, second: Touch): number {
  return Math.hypot(second.clientX - first.clientX, second.clientY - first.clientY);
}

function getTouchMidpoint(first: Touch, second: Touch): { x: number; y: number } {
  return {
    x: (first.clientX + second.clientX) / 2,
    y: (first.clientY + second.clientY) / 2,
  };
}

function preventIfCancelable(event: Event): void {
  if (event.cancelable) event.preventDefault();
}

function bindGesturePrevention(element: HTMLElement): () => void {
  const prevent = (event: Event) => preventIfCancelable(event);
  for (const eventName of IOS_GESTURE_EVENTS) {
    element.addEventListener(eventName, prevent, NON_PASSIVE_EVENT_OPTIONS);
  }
  return () => {
    for (const eventName of IOS_GESTURE_EVENTS) {
      element.removeEventListener(eventName, prevent, NON_PASSIVE_EVENT_OPTIONS);
    }
  };
}

export interface PanPinchZoomOptions {
  minScale?: number;
  maxScale?: number;
}

/**
 * Enables two-finger pinch-to-zoom and one-finger panning (while zoomed) for an
 * element centered inside a fixed-bounds container, such as an image preview.
 */
export function usePanPinchZoom(
  containerRef: Ref<HTMLElement | null>,
  contentRef: Ref<HTMLElement | null>,
  options: PanPinchZoomOptions = {}
) {
  const minScale = options.minScale ?? 1;
  const maxScale = options.maxScale ?? 6;

  const scale = ref(1);
  const translateX = ref(0);
  const translateY = ref(0);

  let mode: 'idle' | 'pan' | 'pinch' = 'idle';
  let movedDuringGesture = false;
  let startedZoomed = false;
  let suppressClickUntil = 0;

  let singleTouchStartX = 0;
  let singleTouchStartY = 0;

  let panStartClientX = 0;
  let panStartClientY = 0;
  let panStartX = 0;
  let panStartY = 0;

  let pinchStartDistance = 1;
  let pinchStartScale = 1;
  let pinchStartX = 0;
  let pinchStartY = 0;
  let pinchStartMidX = 0;
  let pinchStartMidY = 0;

  const isZoomed = computed(() => scale.value > 1 + SCALE_ONE_EPSILON);

  const contentStyle = computed<CSSProperties>(() => {
    if (!isZoomed.value && translateX.value === 0 && translateY.value === 0) {
      return {};
    }

    return {
      transform: `translate(${roundCssNumber(translateX.value)}px, ${roundCssNumber(translateY.value)}px) scale(${roundCssNumber(scale.value)})`,
      transformOrigin: 'center center',
    };
  });

  function readContainerAndContentSize(): {
    wrapWidth: number;
    wrapHeight: number;
    baseWidth: number;
    baseHeight: number;
  } | null {
    const container = containerRef.value;
    const content = contentRef.value;
    if (!container || !content) return null;

    const containerRect = container.getBoundingClientRect();
    const wrapWidth = container.clientWidth || containerRect.width;
    const wrapHeight = container.clientHeight || containerRect.height;

    const currentScale = Math.max(scale.value, 1);
    const contentRect = content.getBoundingClientRect();
    const baseWidth = content.offsetWidth || content.clientWidth || contentRect.width / currentScale;
    const baseHeight = content.offsetHeight || content.clientHeight || contentRect.height / currentScale;

    if (wrapWidth <= 0 || wrapHeight <= 0 || baseWidth <= 0 || baseHeight <= 0) {
      return null;
    }

    return { wrapWidth, wrapHeight, baseWidth, baseHeight };
  }

  function clampTranslation(nextX: number, nextY: number, nextScale: number): { x: number; y: number } {
    const sizes = readContainerAndContentSize();
    if (!sizes) return { x: 0, y: 0 };

    const maxX = Math.max(0, (sizes.baseWidth * nextScale - sizes.wrapWidth) / 2);
    const maxY = Math.max(0, (sizes.baseHeight * nextScale - sizes.wrapHeight) / 2);
    return {
      x: clamp(nextX, -maxX, maxX),
      y: clamp(nextY, -maxY, maxY),
    };
  }

  function clampToBounds(): void {
    if (scale.value <= 1 + SCALE_ONE_EPSILON) {
      scale.value = 1;
      translateX.value = 0;
      translateY.value = 0;
      return;
    }

    const clamped = clampTranslation(translateX.value, translateY.value, scale.value);
    translateX.value = clamped.x;
    translateY.value = clamped.y;
  }

  function reset(): void {
    scale.value = 1;
    translateX.value = 0;
    translateY.value = 0;
    mode = 'idle';
    movedDuringGesture = false;
    startedZoomed = false;
    suppressClickUntil = 0;
  }

  function shouldIgnoreClick(): boolean {
    return isZoomed.value || Date.now() <= suppressClickUntil;
  }

  function startPinch(first: Touch, second: Touch): void {
    const container = containerRef.value;
    if (!container) return;

    const rect = container.getBoundingClientRect();
    const mid = getTouchMidpoint(first, second);
    mode = 'pinch';
    pinchStartDistance = Math.max(getTouchDistance(first, second), 1);
    pinchStartScale = scale.value;
    pinchStartX = translateX.value;
    pinchStartY = translateY.value;
    pinchStartMidX = mid.x - (rect.left + rect.width / 2);
    pinchStartMidY = mid.y - (rect.top + rect.height / 2);
  }

  function startPan(touch: Touch): void {
    mode = 'pan';
    panStartClientX = touch.clientX;
    panStartClientY = touch.clientY;
    panStartX = translateX.value;
    panStartY = translateY.value;
  }

  function onTouchStart(event: TouchEvent): void {
    if (event.touches.length >= 2) {
      preventIfCancelable(event);
      movedDuringGesture = true;
      startPinch(event.touches[0], event.touches[1]);
      return;
    }

    if (event.touches.length === 1) {
      const touch = event.touches[0];
      if (mode === 'idle') {
        movedDuringGesture = false;
        startedZoomed = isZoomed.value;
        singleTouchStartX = touch.clientX;
        singleTouchStartY = touch.clientY;
      }
      if (isZoomed.value) {
        startPan(touch);
      }
    }
  }

  function onTouchMove(event: TouchEvent): void {
    if (event.touches.length >= 2) {
      preventIfCancelable(event);
      movedDuringGesture = true;
      const first = event.touches[0];
      const second = event.touches[1];
      if (mode !== 'pinch') {
        startPinch(first, second);
        return;
      }

      const distance = getTouchDistance(first, second);
      if (distance < 1) return;

      const nextScale = clamp(pinchStartScale * (distance / pinchStartDistance), minScale, maxScale);
      if (nextScale <= 1 + SCALE_ONE_EPSILON) {
        scale.value = 1;
        translateX.value = 0;
        translateY.value = 0;
        return;
      }

      const container = containerRef.value;
      if (!container) return;

      const rect = container.getBoundingClientRect();
      const mid = getTouchMidpoint(first, second);
      const midX = mid.x - (rect.left + rect.width / 2);
      const midY = mid.y - (rect.top + rect.height / 2);
      const ratio = nextScale / pinchStartScale;
      const rawX = midX - (pinchStartMidX - pinchStartX) * ratio;
      const rawY = midY - (pinchStartMidY - pinchStartY) * ratio;
      const clamped = clampTranslation(rawX, rawY, nextScale);

      scale.value = nextScale;
      translateX.value = clamped.x;
      translateY.value = clamped.y;
      return;
    }

    if (event.touches.length === 1) {
      const touch = event.touches[0];
      if (mode === 'pan') {
        preventIfCancelable(event);
        const dx = touch.clientX - panStartClientX;
        const dy = touch.clientY - panStartClientY;
        if (Math.hypot(dx, dy) > TAP_SLOP_PX) movedDuringGesture = true;
        const clamped = clampTranslation(panStartX + dx, panStartY + dy, scale.value);
        translateX.value = clamped.x;
        translateY.value = clamped.y;
        return;
      }

      if (Math.hypot(touch.clientX - singleTouchStartX, touch.clientY - singleTouchStartY) > TAP_SLOP_PX) {
        movedDuringGesture = true;
      }
    }
  }

  function finishAllTouches(): void {
    if (scale.value <= 1 + SNAP_TO_ONE_DELTA) {
      scale.value = 1;
      translateX.value = 0;
      translateY.value = 0;
    } else {
      clampToBounds();
    }

    if (movedDuringGesture || startedZoomed) {
      suppressClickUntil = Date.now() + CLICK_SUPPRESSION_MS;
    }

    mode = 'idle';
    movedDuringGesture = false;
    startedZoomed = false;
  }

  function onTouchEnd(event: TouchEvent): void {
    if (event.touches.length >= 2) {
      startPinch(event.touches[0], event.touches[1]);
      return;
    }

    if (event.touches.length === 1) {
      if (scale.value > 1 + SNAP_TO_ONE_DELTA) {
        startPan(event.touches[0]);
      } else {
        scale.value = 1;
        translateX.value = 0;
        translateY.value = 0;
        mode = 'idle';
      }
      return;
    }

    finishAllTouches();
  }

  function onTouchCancel(): void {
    finishAllTouches();
  }

  watch(
    [containerRef, contentRef],
    ([container, content], _previous, onCleanup) => {
      if (!container) return;

      container.addEventListener('touchstart', onTouchStart, NON_PASSIVE_EVENT_OPTIONS);
      container.addEventListener('touchmove', onTouchMove, NON_PASSIVE_EVENT_OPTIONS);
      container.addEventListener('touchend', onTouchEnd, NON_PASSIVE_EVENT_OPTIONS);
      container.addEventListener('touchcancel', onTouchCancel, NON_PASSIVE_EVENT_OPTIONS);
      const unbindGestures = bindGesturePrevention(container);

      const handleResize = () => clampToBounds();
      window.addEventListener('resize', handleResize);

      let resizeObserver: ResizeObserver | null = null;
      if (typeof ResizeObserver !== 'undefined') {
        resizeObserver = new ResizeObserver(handleResize);
        resizeObserver.observe(container);
        if (content) resizeObserver.observe(content);
      }

      onCleanup(() => {
        container.removeEventListener('touchstart', onTouchStart, NON_PASSIVE_EVENT_OPTIONS);
        container.removeEventListener('touchmove', onTouchMove, NON_PASSIVE_EVENT_OPTIONS);
        container.removeEventListener('touchend', onTouchEnd, NON_PASSIVE_EVENT_OPTIONS);
        container.removeEventListener('touchcancel', onTouchCancel, NON_PASSIVE_EVENT_OPTIONS);
        unbindGestures();
        window.removeEventListener('resize', handleResize);
        resizeObserver?.disconnect();
      });
    },
    { flush: 'sync', immediate: true }
  );

  onScopeDispose(() => {
    reset();
  });

  return {
    scale,
    translateX,
    translateY,
    isZoomed,
    contentStyle,
    clampToBounds,
    reset,
    shouldIgnoreClick,
  };
}

export interface ScrollPinchZoomOptions {
  minScale?: number;
  maxScale?: number;
  allowZoomOutToFitWidth?: boolean;
}

/**
 * Enables two-finger pinch-to-zoom inside an overflow-scrollable container while
 * preserving native single-finger momentum scrolling.
 */
export function useScrollPinchZoom(
  scrollRef: Ref<HTMLElement | null>,
  contentRef: Ref<HTMLElement | null>,
  options: ScrollPinchZoomOptions = {}
) {
  const minScaleOption = options.minScale ?? (options.allowZoomOutToFitWidth ? 0 : 1);
  const maxScale = options.maxScale ?? 4;
  const allowZoomOutToFitWidth = options.allowZoomOutToFitWidth ?? false;

  const scale = ref(1);
  const isZoomed = computed(() => Math.abs(scale.value - 1) > SCALE_ONE_EPSILON);

  let baseWidth = 0;
  let layoutWidth = 0;
  let pinching = false;
  let hadPinch = false;
  let pinchStartDistance = 1;
  let pinchStartScale = 1;
  let pinchAnchorX = 0;
  let pinchAnchorY = 0;
  let pinchPaddingLeft = 0;
  let pinchPaddingTop = 0;

  function measureBaseDimensions(): boolean {
    const content = contentRef.value;
    if (!content) return false;

    if (Math.abs(scale.value - 1) <= SCALE_ONE_EPSILON || baseWidth <= 0) {
      const rect = content.getBoundingClientRect();
      baseWidth = Math.max(content.offsetWidth, content.scrollWidth, rect.width);
      layoutWidth = content.offsetWidth || rect.width;
    }

    return layoutWidth > 0;
  }

  function getEffectiveMinScale(scrollEl: HTMLElement): number {
    if (!allowZoomOutToFitWidth || baseWidth <= 0) return minScaleOption;
    const viewportWidth = scrollEl.clientWidth || scrollEl.getBoundingClientRect().width;
    if (viewportWidth <= 0 || baseWidth <= viewportWidth) return 1;
    return Math.min(1, Math.max(minScaleOption, viewportWidth / baseWidth));
  }

  function applyScaleStyles(nextScale: number): void {
    const content = contentRef.value;
    if (!content) return;

    scale.value = Math.abs(nextScale - 1) <= SCALE_ONE_EPSILON ? 1 : nextScale;
    // Keep wrapping at the original width. Layout zoom preserves sticky cells and scroll extents.
    content.style.width = scale.value === 1 ? '' : `${layoutWidth}px`;
    content.style.zoom = scale.value === 1 ? '' : String(scale.value);
  }

  function reset(): void {
    pinching = false;
    hadPinch = false;
    baseWidth = 0;
    layoutWidth = 0;
    applyScaleStyles(1);
    if (scrollRef.value) {
      scrollRef.value.scrollLeft = 0;
      scrollRef.value.scrollTop = 0;
    }
  }

  function startPinch(first: Touch, second: Touch): void {
    const scrollEl = scrollRef.value;
    if (!scrollEl || !measureBaseDimensions()) return;

    const rect = scrollEl.getBoundingClientRect();
    const padding = window.getComputedStyle(scrollEl);
    pinchPaddingLeft = Number.parseFloat(padding.paddingLeft) || 0;
    pinchPaddingTop = Number.parseFloat(padding.paddingTop) || 0;
    const mid = getTouchMidpoint(first, second);
    const relMidX = mid.x - rect.left - scrollEl.clientLeft;
    const relMidY = mid.y - rect.top - scrollEl.clientTop;

    pinching = true;
    hadPinch = true;
    pinchStartDistance = Math.max(getTouchDistance(first, second), 1);
    pinchStartScale = scale.value;
    pinchAnchorX = (scrollEl.scrollLeft + relMidX - pinchPaddingLeft) / pinchStartScale;
    pinchAnchorY = (scrollEl.scrollTop + relMidY - pinchPaddingTop) / pinchStartScale;
  }

  function onTouchStart(event: TouchEvent): void {
    if (event.touches.length < 2) return;
    preventIfCancelable(event);
    startPinch(event.touches[0], event.touches[1]);
  }

  function onTouchMove(event: TouchEvent): void {
    if (event.touches.length < 2) return;
    preventIfCancelable(event);

    const first = event.touches[0];
    const second = event.touches[1];
    if (!pinching) {
      startPinch(first, second);
      return;
    }

    const distance = getTouchDistance(first, second);
    if (distance < 1) return;

    const scrollEl = scrollRef.value;
    if (!scrollEl) return;

    const effectiveMinScale = getEffectiveMinScale(scrollEl);
    const nextScale = clamp(pinchStartScale * (distance / pinchStartDistance), effectiveMinScale, maxScale);
    const rect = scrollEl.getBoundingClientRect();
    const mid = getTouchMidpoint(first, second);
    const relMidX = mid.x - rect.left - scrollEl.clientLeft;
    const relMidY = mid.y - rect.top - scrollEl.clientTop;

    applyScaleStyles(nextScale);

    scrollEl.scrollLeft = pinchPaddingLeft + pinchAnchorX * scale.value - relMidX;
    scrollEl.scrollTop = pinchPaddingTop + pinchAnchorY * scale.value - relMidY;
  }

  function finishPinch(): void {
    pinching = false;
    hadPinch = false;
    if (Math.abs(scale.value - 1) <= SNAP_TO_ONE_DELTA) {
      const scrollEl = scrollRef.value;
      const prevScale = scale.value;
      const prevScrollLeft = scrollEl?.scrollLeft ?? 0;
      const prevScrollTop = scrollEl?.scrollTop ?? 0;
      applyScaleStyles(1);
      if (scrollEl && prevScale !== 1) {
        scrollEl.scrollLeft = Math.max(0, prevScrollLeft / prevScale);
        scrollEl.scrollTop = Math.max(0, prevScrollTop / prevScale);
      }
    }
  }

  function onTouchEnd(event: TouchEvent): void {
    if (event.touches.length >= 2) {
      startPinch(event.touches[0], event.touches[1]);
      return;
    }
    pinching = false;
    if (hadPinch && event.touches.length === 0) {
      finishPinch();
    }
  }

  function onTouchCancel(): void {
    if (pinching || hadPinch) finishPinch();
  }

  watch(
    [scrollRef, contentRef],
    ([scrollEl], _previous, onCleanup) => {
      reset();
      if (!scrollEl) return;

      scrollEl.addEventListener('touchstart', onTouchStart, NON_PASSIVE_EVENT_OPTIONS);
      scrollEl.addEventListener('touchmove', onTouchMove, NON_PASSIVE_EVENT_OPTIONS);
      scrollEl.addEventListener('touchend', onTouchEnd, NON_PASSIVE_EVENT_OPTIONS);
      scrollEl.addEventListener('touchcancel', onTouchCancel, NON_PASSIVE_EVENT_OPTIONS);
      const unbindGestures = bindGesturePrevention(scrollEl);

      onCleanup(() => {
        scrollEl.removeEventListener('touchstart', onTouchStart, NON_PASSIVE_EVENT_OPTIONS);
        scrollEl.removeEventListener('touchmove', onTouchMove, NON_PASSIVE_EVENT_OPTIONS);
        scrollEl.removeEventListener('touchend', onTouchEnd, NON_PASSIVE_EVENT_OPTIONS);
        scrollEl.removeEventListener('touchcancel', onTouchCancel, NON_PASSIVE_EVENT_OPTIONS);
        unbindGestures();
      });
    },
    { flush: 'sync', immediate: true }
  );

  onScopeDispose(() => {
    reset();
  });

  return {
    scale,
    isZoomed,
    reset,
  };
}
