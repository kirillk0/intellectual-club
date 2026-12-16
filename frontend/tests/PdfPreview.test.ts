import { flushPromises, mount } from '@vue/test-utils';

const pdfMocks = vi.hoisted(() => ({
  getDocument: vi.fn(),
  workerOptions: { workerSrc: '', rendererSrc: '' },
  textLayerInstances: [] as Array<{
    container: HTMLElement;
    viewport: { scale: number };
    render: ReturnType<typeof vi.fn>;
    update: ReturnType<typeof vi.fn>;
    cancel: ReturnType<typeof vi.fn>;
  }>,
}));

vi.mock('pdfjs-dist/legacy/build/pdf.worker.min.mjs?url&no-inline', () => ({
  default: '/js/chunks/pdf.worker-test.js',
}));

vi.mock('pdfjs-dist/legacy/build/pdf.renderer.min.mjs?url&no-inline', () => ({
  default: '/js/chunks/pdf.renderer-test.js',
}));

vi.mock('pdfjs-dist/legacy/build/pdf.mjs', () => {
  class MockTextLayer {
    container: HTMLElement;
    viewport: { scale: number };
    render = vi.fn(async () => {
      const span = document.createElement('span');
      span.setAttribute('role', 'presentation');
      span.textContent = 'Selectable PDF text';
      this.container.appendChild(span);
    });
    update = vi.fn(({ viewport }: { viewport: { scale: number } }) => {
      this.viewport = viewport;
    });
    cancel = vi.fn();

    constructor({ container, viewport }: { container: HTMLElement; viewport: { scale: number } }) {
      this.container = container;
      this.viewport = viewport;
      pdfMocks.textLayerInstances.push(this);
    }
  }

  return {
    GlobalWorkerOptions: pdfMocks.workerOptions,
    version: 'test-version',
    getDocument: pdfMocks.getDocument,
    TextLayer: MockTextLayer,
  };
});

import PdfPreview from '@/components/chat/PdfPreview.vue';

function createMockPdfDocument(pageDims: Array<{ width: number; height: number }>) {
  const destroy = vi.fn().mockResolvedValue(undefined);
  const pageMocks = pageDims.map(({ width, height }) => {
    const renderCalls: Array<{ scale: number; pixelWidth: number; pixelHeight: number }> = [];
    const render = vi.fn(({ canvas, viewport }: { canvas: HTMLCanvasElement; viewport: { scale: number } }) => {
      renderCalls.push({ scale: viewport.scale, pixelWidth: canvas.width, pixelHeight: canvas.height });
      return {
        promise: Promise.resolve(),
        cancel: vi.fn(),
      };
    });
    const getTextContent = vi.fn().mockResolvedValue({ items: [{ str: 'Selectable PDF text' }], styles: {} });
    const getViewport = vi.fn(({ scale }: { scale: number }) => ({
      width: width * scale,
      height: height * scale,
      scale,
      rotation: 0,
      userUnit: 1,
      rawDims: { pageWidth: width, pageHeight: height, pageX: 0, pageY: 0 },
    }));
    return { render, renderCalls, getTextContent, getViewport };
  });

  const loadingTask = {
    promise: Promise.resolve({
      numPages: pageDims.length,
      loadingTask: { destroy },
      getPage: vi.fn(async (pageNumber: number) => pageMocks[pageNumber - 1]),
    }),
    destroy,
  };

  return { loadingTask, pageMocks, destroy };
}

function mockVisibility() {
  let notify!: (entries: Partial<IntersectionObserverEntry>[]) => void;
  vi.stubGlobal('IntersectionObserver', class {
    constructor(callback: typeof notify) { notify = callback; }
    observe() {}
    unobserve() {}
    disconnect() {}
  });
  return (entries: Partial<IntersectionObserverEntry>[]) => notify(entries);
}

function dispatchTouch(element: EventTarget, type: string, points: Array<{ clientX: number; clientY: number }>) {
  const event = new Event(type, { bubbles: true, cancelable: true });
  Object.defineProperty(event, 'touches', { value: points });
  element.dispatchEvent(event);
  return event;
}

describe('PdfPreview', () => {
  beforeEach(() => {
    pdfMocks.getDocument.mockReset();
    pdfMocks.textLayerInstances.length = 0;
    vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockReturnValue({
      drawImage: vi.fn(),
    } as unknown as CanvasRenderingContext2D);
  });

  afterEach(() => {
    vi.useRealTimers();
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  it('configures both lazy workers, renders selectable pages, and destroys on unmount', async () => {
    const { loadingTask, pageMocks, destroy } = createMockPdfDocument([
      { width: 600, height: 800 },
      { width: 600, height: 800 },
    ]);
    pdfMocks.getDocument.mockReturnValue(loadingTask);

    const wrapper = mount(PdfPreview, {
      props: { url: '/api/bff/files/1', title: 'sheet.pdf' },
      global: { stubs: { SvgIcon: true } },
    });
    await flushPromises();

    expect(pdfMocks.workerOptions.workerSrc).toBe('/assets/js/chunks/pdf.worker-test.js');
    expect(pdfMocks.workerOptions.rendererSrc).toBe('/assets/js/chunks/pdf.renderer-test.js');
    expect(pdfMocks.getDocument).toHaveBeenCalledWith({
      url: '/api/bff/files/1',
      withCredentials: true,
      enableHWA: true,
      cMapUrl: '/assets/pdfjs/test-version/cmaps/',
      standardFontDataUrl: '/assets/pdfjs/test-version/standard_fonts/',
      wasmUrl: '/assets/pdfjs/test-version/wasm/',
      iccUrl: '/assets/pdfjs/test-version/iccs/',
    });
    expect(wrapper.emitted('ready')).toHaveLength(1);
    expect(wrapper.findAll('.pdf-preview__page')).toHaveLength(2);
    expect(pageMocks[0].render).toHaveBeenCalledTimes(1);
    expect(pageMocks[0].getTextContent).toHaveBeenCalledTimes(1);
    expect(wrapper.get('.pdf-preview__text-layer').text()).toContain('Selectable PDF text');

    wrapper.unmount();
    expect(destroy).toHaveBeenCalledTimes(1);
    expect(pdfMocks.textLayerInstances[0].cancel).toHaveBeenCalledTimes(1);
  });

  it('contains forward and backward selections within the document and preserves selections across pages', async () => {
    const { loadingTask } = createMockPdfDocument([{ width: 400, height: 500 }, { width: 400, height: 500 }]);
    pdfMocks.getDocument.mockReturnValue(loadingTask);
    const header = document.createTextNode('Attachment title');
    document.body.append(header);
    const wrapper = mount(PdfPreview, {
      attachTo: document.body,
      props: { url: '/doc.pdf', title: 'doc.pdf' },
      global: { stubs: { SvgIcon: true } },
    });
    try {
      await flushPromises();
      const [first, last] = wrapper.findAll('.textLayer span').map(({ element }) => element.firstChild as Text);
      const selection = document.getSelection()!;
      for (const forward of [true, false]) {
        if (forward) selection.setBaseAndExtent(header, 2, first, 10);
        else selection.setBaseAndExtent(first, 10, header, 2);
        document.dispatchEvent(new Event('selectionchange'));
        expect(selection.toString()).toBe('Selectable');
        expect(selection.anchorNode).toBe(first);
        expect(selection.anchorOffset).toBe(forward ? 0 : 10);
      }
      selection.setBaseAndExtent(first, 2, last, 5);
      document.dispatchEvent(new Event('selectionchange'));
      expect(selection.anchorNode).toBe(first);
      expect(selection.anchorOffset).toBe(2);
      expect(selection.focusNode).toBe(last);
      expect(selection.focusOffset).toBe(5);
    } finally {
      document.getSelection()?.removeAllRanges();
      wrapper.unmount();
      header.remove();
    }
  });

  it('releases offscreen text after a cross-page selection ends and restores it without repainting', async () => {
    const notifyVisible = mockVisibility();
    const { loadingTask, pageMocks } = createMockPdfDocument(Array(3).fill({ width: 400, height: 500 }));
    pdfMocks.getDocument.mockReturnValue(loadingTask);
    const wrapper = mount(PdfPreview, {
      attachTo: document.body,
      props: { url: '/doc.pdf', title: 'doc.pdf' },
      global: { stubs: { SvgIcon: true } },
    });
    const selection = document.getSelection()!;
    try {
      await flushPromises();
      const pages = wrapper.findAll('.pdf-preview__page').map(({ element }) => element);
      const setVisible = async (...visible: number[]) => {
        notifyVisible(pages.map((target, i) => ({ target, isIntersecting: visible.includes(i + 1) })));
        await flushPromises();
      };
      await setVisible(1, 2);
      const [first, second] = wrapper.findAll('.textLayer span').map(({ element }) => element.firstChild!);
      selection.setBaseAndExtent(first, 4, second, 2);
      const selectedText = selection.toString();
      await setVisible(3);
      expect(selection.toString()).toBe(selectedText);
      expect(selection.anchorNode).toBe(first);
      expect(selection.focusNode).toBe(second);

      selection.removeAllRanges();
      document.dispatchEvent(new Event('selectionchange'));
      expect(pages.map(page => page.querySelectorAll('.textLayer span').length)).toEqual([0, 0, 1]);
      await setVisible(1);
      expect(pages.map(page => page.querySelectorAll('.textLayer span').length)).toEqual([1, 0, 0]);
      expect(pageMocks[0].render).toHaveBeenCalledTimes(1);
    } finally {
      selection.removeAllRanges();
      wrapper.unmount();
    }
  });

  it('paints pages during scrolling and builds selectable text only where the scroll settles', async () => {
    const notifyVisible = mockVisibility();
    const { loadingTask, pageMocks } = createMockPdfDocument(Array(3).fill({ width: 400, height: 500 }));
    pdfMocks.getDocument.mockReturnValue(loadingTask);
    const wrapper = mount(PdfPreview, {
      props: { url: '/doc.pdf', title: 'doc.pdf' },
      global: { stubs: { SvgIcon: true } },
    });
    try {
      await flushPromises();
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
      const viewport = wrapper.get('.pdf-preview__viewport');
      const pages = wrapper.findAll('.pdf-preview__page');
      for (const index of [1, 2]) {
        await viewport.trigger('scroll');
        notifyVisible(pages.map(({ element }, i) => ({ target: element, isIntersecting: i === index })));
        await flushPromises();
        await vi.advanceTimersByTimeAsync(70);
        expect(pageMocks[index].render).toHaveBeenCalledTimes(1);
        expect(pageMocks[index].getTextContent).not.toHaveBeenCalled();
      }

      await vi.runAllTimersAsync();
      expect(pageMocks[1].getTextContent).not.toHaveBeenCalled();
      expect(pages[2].get('.textLayer span').text()).toBe('Selectable PDF text');
      expect(pageMocks[2].render).toHaveBeenCalledTimes(1);
    } finally {
      wrapper.unmount();
    }
  });

  it('lets the browser scroll freely and restores wheel zoom on scroll end, Control or idle', async () => {
    const { loadingTask } = createMockPdfDocument([{ width: 400, height: 500 }]);
    pdfMocks.getDocument.mockReturnValue(loadingTask);
    const wrapper = mount(PdfPreview, {
      props: { url: '/doc.pdf', title: 'doc.pdf' },
      global: { stubs: { SvgIcon: true } },
    });
    try {
      await flushPromises();
      vi.useFakeTimers();
      const viewport = wrapper.get('.pdf-preview__viewport').element as HTMLElement;
      const wheel = (ctrlKey: boolean) => {
        const event = new WheelEvent('wheel', { ctrlKey, cancelable: true, deltaY: -1 });
        viewport.dispatchEvent(event);
        return event.defaultPrevented;
      };
      const remove = vi.spyOn(viewport, 'removeEventListener');
      expect(wheel(false)).toBe(false);
      expect(remove).toHaveBeenCalledWith('wheel', expect.any(Function));
      viewport.dispatchEvent(new Event('scrollend'));
      expect(wheel(true)).toBe(true);
      expect(Number(viewport.style.getPropertyValue('--pdf-zoom'))).toBeGreaterThan(1);

      expect(wheel(false)).toBe(false);
      window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Control', ctrlKey: true }));
      expect(wheel(true)).toBe(true);

      expect(wheel(false)).toBe(false);
      await vi.runAllTimersAsync();
      expect(wheel(true)).toBe(true);
    } finally {
      wrapper.unmount();
    }
  });

  it('discards late text extraction when the page has left the render window', async () => {
    const notifyVisible = mockVisibility();
    const { loadingTask, pageMocks } = createMockPdfDocument(Array(2).fill({ width: 400, height: 500 }));
    let finish!: () => void;
    pageMocks[0].getTextContent.mockReturnValueOnce(new Promise<void>(resolve => { finish = resolve; }));
    pdfMocks.getDocument.mockReturnValue(loadingTask);
    const wrapper = mount(PdfPreview, {
      props: { url: '/doc.pdf', title: 'doc.pdf' },
      global: { stubs: { SvgIcon: true } },
    });
    try {
      await flushPromises();
      const [first, second] = wrapper.findAll('.pdf-preview__page');
      notifyVisible([
        { target: first.element, isIntersecting: false },
        { target: second.element, isIntersecting: true },
      ]);
      finish();
      await flushPromises();
      expect(first.find('.textLayer span').exists()).toBe(false);
      expect(second.get('.textLayer span').text()).toBe('Selectable PDF text');
    } finally {
      wrapper.unmount();
    }
  });

  it('waits for the first bitmap when visibility changes during the initial render', async () => {
    const { loadingTask, pageMocks } = createMockPdfDocument([{ width: 400, height: 500 }]);
    const notifyVisible = mockVisibility();
    let finish!: () => void;
    const pending = new Promise<void>(resolve => { finish = resolve; });
    const cancel = vi.fn();
    pageMocks[0].render.mockReturnValue({ promise: pending, cancel });
    pdfMocks.getDocument.mockReturnValue(loadingTask);
    const wrapper = mount(PdfPreview, {
      props: { url: '/doc.pdf', title: 'doc.pdf' },
      global: { stubs: { SvgIcon: true } },
    });
    try {
      await flushPromises();
      notifyVisible([{ target: wrapper.get('.pdf-preview__page').element, isIntersecting: true }]);
      await flushPromises();
      expect(pageMocks[0].render).toHaveBeenCalledTimes(1);
      expect(cancel).not.toHaveBeenCalled();
      expect(wrapper.emitted('ready')).toBeUndefined();
      finish();
      await flushPromises();
      expect(wrapper.emitted('ready')).toHaveLength(1);
    } finally {
      wrapper.unmount();
    }
  });

  it('limits raster dimensions for tall pages while keeping their full layout height', async () => {
    const { loadingTask, pageMocks } = createMockPdfDocument([{ width: 400, height: 12_000 }]);
    pdfMocks.getDocument.mockReturnValue(loadingTask);
    const wrapper = mount(PdfPreview, {
      props: { url: '/tall.pdf', title: 'tall.pdf' },
      global: { stubs: { SvgIcon: true } },
    });
    await flushPromises();
    expect(pageMocks[0].renderCalls[0].pixelHeight).toBeLessThanOrEqual(4096);
    expect(pageMocks[0].renderCalls[0].pixelWidth).toBeGreaterThan(0);
    expect(wrapper.emitted('ready')).toHaveLength(1);
    wrapper.unmount();
  });

  it('shows the download fallback when the first page cannot be rendered', async () => {
    const { loadingTask, pageMocks } = createMockPdfDocument([{ width: 400, height: 500 }]);
    pageMocks[0].render.mockImplementation(() => ({
      promise: Promise.reject(new Error('Cannot render page')),
      cancel: vi.fn(),
    }));
    pdfMocks.getDocument.mockReturnValue(loadingTask);
    vi.spyOn(console, 'warn').mockImplementation(() => {});
    const wrapper = mount(PdfPreview, {
      props: { url: '/doc.pdf', title: 'doc.pdf' },
      global: { stubs: { SvgIcon: true } },
    });
    await flushPromises();
    expect(wrapper.emitted('error')).toHaveLength(1);
    expect(wrapper.emitted('ready')).toBeUndefined();
    wrapper.unmount();
  });

  it('keeps the same point on a scrolled page under the moving midpoint, including after release', async () => {
    const { loadingTask, pageMocks } = createMockPdfDocument([
      { width: 400, height: 500 },
      { width: 400, height: 500 },
    ]);
    pdfMocks.getDocument.mockReturnValue(loadingTask);
    const wrapper = mount(PdfPreview, {
      props: { url: '/doc.pdf', title: 'doc.pdf' },
      global: { stubs: { SvgIcon: true } },
    });
    await flushPromises();

    const viewport = wrapper.get('.pdf-preview__viewport').element as HTMLElement;
    const frame = new DOMRect(30, 95, 360, 500);
    vi.spyOn(viewport, 'getBoundingClientRect').mockReturnValue(frame);
    const scale = () => Number(viewport.style.getPropertyValue('--pdf-zoom') || 1);
    const pages = wrapper.findAll('.pdf-preview__page');
    pages.forEach(({ element }, index) => {
      vi.spyOn(element, 'getBoundingClientRect').mockImplementation(() => new DOMRect(
        frame.left + 12 - viewport.scrollLeft,
        frame.top + 12 + index * (420 * scale() + 12) - viewport.scrollTop,
        336 * scale(),
        420 * scale()
      ));
    });
    viewport.scrollTop = 320;

    const touch = (type: string, x: number, y: number, radius: number) => dispatchTouch(viewport, type, [
      { clientX: x - radius, clientY: y },
      { clientX: x + radius, clientY: y },
    ]);
    const page = pages[1].element;
    const start = { x: 245, y: 272 };
    const initial = page.getBoundingClientRect();
    const fx = (start.x - initial.left) / initial.width;
    const fy = (start.y - initial.top) / initial.height;
    const expectPoint = (x: number, y: number) => {
      const rect = page.getBoundingClientRect();
      expect(rect.left + fx * rect.width).toBeCloseTo(x);
      expect(rect.top + fy * rect.height).toBeCloseTo(y);
    };

    const renders = pageMocks[1].render.mock.calls.length;
    expect(touch('touchstart', start.x, start.y, 40).defaultPrevented).toBe(true);
    touch('touchmove', 255, 280, 62);
    expectPoint(255, 280);
    touch('touchmove', 238, 290, 80);
    expectPoint(238, 290);
    expect(scale()).toBe(2);
    expect(pageMocks[1].render).toHaveBeenCalledTimes(renders);

    // Lifting one finger preserves the position. The survivor can pan from that position.
    dispatchTouch(viewport, 'touchend', [{ clientX: 158, clientY: 290 }]);
    await flushPromises();
    expectPoint(238, 290);
    expect(pageMocks[1].render).toHaveBeenCalledTimes(renders + 1);
    expect(pdfMocks.textLayerInstances[1].update).toHaveBeenCalled();
    dispatchTouch(viewport, 'touchmove', [{ clientX: 140, clientY: 297 }]);
    expectPoint(220, 297);
    dispatchTouch(viewport, 'touchend', []);

    touch('touchstart', 220, 297, 60);
    touch('touchmove', 215, 287, 45);
    expect(scale()).toBe(1.5);
    expectPoint(215, 287);
    dispatchTouch(viewport, 'touchcancel', []);
    await flushPromises();
    expectPoint(215, 287);

    // A fresh one-finger sequence stays available to native scrolling and text selection.
    for (const type of ['touchstart', 'touchmove', 'touchend']) {
      const fingers = type === 'touchend' ? [] : [{ clientX: 150, clientY: 180 }];
      expect(dispatchTouch(viewport, type, fingers).defaultPrevented).toBe(false);
    }
    const gesture = new Event('gesturestart', { bubbles: true, cancelable: true });
    viewport.dispatchEvent(gesture);
    expect(gesture.defaultPrevented).toBe(true);

    await wrapper.get('button[aria-label="Zoom out"]').trigger('click');
    expect(scale()).toBe(1.25);
    wrapper.unmount();
  });

  it('emits error when PDF loading fails', async () => {
    pdfMocks.getDocument.mockReturnValue({
      promise: Promise.reject(new Error('Corrupted PDF')),
      destroy: vi.fn(),
    });
    const warnSpy = vi.spyOn(console, 'warn').mockImplementation(() => {});

    const wrapper = mount(PdfPreview, {
      props: { url: '/broken.pdf', title: 'broken.pdf' },
      global: { stubs: { SvgIcon: true } },
    });
    await flushPromises();

    expect(wrapper.emitted('error')).toHaveLength(1);
    expect(wrapper.emitted('ready')).toBeUndefined();
    expect(warnSpy).toHaveBeenCalled();
    wrapper.unmount();
  });
});
