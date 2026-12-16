import { flushPromises, mount, type VueWrapper } from '@vue/test-utils';

import ChatAttachmentPreviewModal from '@/components/chat/ChatAttachmentPreviewModal.vue';
import type { AttachmentPreviewKind } from '@/features/chat/attachments';

vi.mock('@/components/chat/DocxPreview.vue', () => ({
  __esModule: true,
  default: { name: 'DocxPreview', props: ['file', 'title'], emits: ['ready', 'error'], template: '<div>DOCX</div>' },
}));
vi.mock('@/components/chat/XlsxPreview.vue', () => ({
  __esModule: true,
  default: { name: 'XlsxPreview', props: ['file', 'title'], emits: ['ready', 'error'], template: '<div>XLSX</div>' },
}));
vi.mock('@/components/chat/PdfPreview.vue', () => ({
  __esModule: true,
  default: { name: 'PdfPreview', props: ['url', 'title'], emits: ['ready', 'error'], template: '<div>PDF</div>' },
}));

const ModalWindowStub = {
  props: ['modalClass', 'backdropClass', 'closeOnBackdrop'],
  emits: ['cancel'],
  template:
    '<div class="modal-window-stub" :class="[modalClass, backdropClass]" :data-close-on-backdrop="closeOnBackdrop"><slot /></div>',
};

function mountPreview(
  kind: AttachmentPreviewKind,
  text = '',
  url = '/attachment',
  extraProps: Record<string, unknown> = {}
) {
  return mount(ChatAttachmentPreviewModal, {
    props: {
      open: true,
      title: 'preview.html',
      kind,
      text,
      url,
      ...extraProps,
    },
    global: {
      stubs: {
        ModalWindow: ModalWindowStub,
        SvgIcon: true,
      },
    },
  });
}

type TouchPoint = { clientX: number; clientY: number };

function dispatchTouch(element: EventTarget, type: string, points: TouchPoint[]) {
  const event = new Event(type, { bubbles: true, cancelable: true });
  const touches = points.map((point, index) => ({
    identifier: index,
    clientX: point.clientX,
    clientY: point.clientY,
  }));
  Object.defineProperty(event, 'touches', { value: touches });
  element.dispatchEvent(event);
  return event;
}

function mockElementBox(
  element: HTMLElement,
  box: {
    left?: number;
    top?: number;
    width: number;
    height: number;
    clientWidth?: number;
    clientHeight?: number;
    scrollWidth?: number;
    scrollHeight?: number;
  }
) {
  const left = box.left ?? 0;
  const top = box.top ?? 0;
  vi.spyOn(element, 'getBoundingClientRect').mockReturnValue({
    x: left,
    y: top,
    left,
    top,
    right: left + box.width,
    bottom: top + box.height,
    width: box.width,
    height: box.height,
    toJSON: () => ({}),
  } as DOMRect);
  Object.defineProperty(element, 'offsetWidth', { configurable: true, value: box.width });
  Object.defineProperty(element, 'offsetHeight', { configurable: true, value: box.height });
  Object.defineProperty(element, 'clientWidth', { configurable: true, value: box.clientWidth ?? box.width });
  Object.defineProperty(element, 'clientHeight', { configurable: true, value: box.clientHeight ?? box.height });
  if (box.scrollWidth !== undefined) {
    Object.defineProperty(element, 'scrollWidth', { configurable: true, value: box.scrollWidth });
  }
  if (box.scrollHeight !== undefined) {
    Object.defineProperty(element, 'scrollHeight', { configurable: true, value: box.scrollHeight });
  }
}

describe('ChatAttachmentPreviewModal', () => {
  let wrappers: VueWrapper[] = [];

  afterEach(() => {
    for (const wrapper of wrappers) wrapper.unmount();
    wrappers = [];
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  });

  it.each(['video', 'audio'] as const)('renders native %s controls and recovers after switching a failed file', async (kind) => {
    const wrapper = mountPreview(kind);
    wrappers.push(wrapper);
    const media = wrapper.get(kind);
    expect(media.attributes()).toMatchObject({ src: '/attachment', controls: '', preload: 'metadata' });
    expect(media.attributes('autoplay')).toBeUndefined();

    await media.trigger('error');
    expect(wrapper.text()).toContain('This browser cannot preview this file.');
    await wrapper.get('button[aria-label="Download preview.html"]').trigger('click');
    expect(wrapper.emitted('download')).toHaveLength(1);

    await wrapper.setProps({ url: '/second' });
    expect(wrapper.get(kind).attributes('src')).toBe('/second');
    expect(wrapper.text()).not.toContain('This browser cannot preview this file.');
  });

  it('keeps the DOCX viewer in layout while loading and reveals it when ready', async () => {
    const wrapper = mountPreview('docx', '', '/document', { file: new File(['word'], 'document.docx') });
    wrappers.push(wrapper);
    await flushPromises();

    const docx = wrapper.getComponent({ name: 'DocxPreview' });
    const viewer = docx.element as HTMLElement;
    expect(viewer.style.display).not.toBe('none');
    expect(viewer.style.visibility).toBe('hidden');

    docx.vm.$emit('ready');
    await wrapper.vm.$nextTick();
    expect(docx.isVisible()).toBe(true);
    expect(wrapper.find('[role="status"]').exists()).toBe(false);
  });

  it('shows a download fallback on office render errors and resets when switching files', async () => {
    const wrapper = mountPreview('docx');
    wrappers.push(wrapper);
    await wrapper.setProps({ file: new File(['word'], 'first.docx') });
    await flushPromises();
    const docx = wrapper.getComponent({ name: 'DocxPreview' });
    expect(docx.props('file')).toBe(wrapper.props('file'));
    expect(wrapper.text()).toContain('Loading attachment…');
    docx.vm.$emit('error');
    await wrapper.vm.$nextTick();
    expect(wrapper.text()).toContain('Download it to open it');
    await wrapper.get('button[aria-label="Download preview.html"]').trigger('click');
    expect(wrapper.emitted('download')).toHaveLength(1);

    await wrapper.setProps({ kind: 'xlsx', file: new File(['sheet'], 'second.xlsx'), url: '/second' });
    await flushPromises();
    const xlsx = wrapper.getComponent({ name: 'XlsxPreview' });
    xlsx.vm.$emit('ready');
    await wrapper.vm.$nextTick();
    expect(xlsx.isVisible()).toBe(true);
    expect(wrapper.text()).not.toContain('Loading attachment…');
    expect(wrapper.text()).not.toContain('Download it to open it');
  });

  it('links directly to the original when an office file cannot be loaded for preview', async () => {
    const wrapper = mountPreview('xlsx');
    wrappers.push(wrapper);
    await wrapper.setProps({ error: 'Too large', title: 'book.xlsx' });
    expect(wrapper.get('a').attributes()).toMatchObject({ href: '/attachment', download: 'book.xlsx' });
  });

  it('renders PDF lazily through PdfPreview and falls back to download on errors', async () => {
    const wrapper = mountPreview('pdf', '', '/first.pdf');
    wrappers.push(wrapper);
    await flushPromises();

    const pdf = wrapper.getComponent({ name: 'PdfPreview' });
    expect(pdf.props('url')).toBe('/first.pdf');
    expect(wrapper.text()).toContain('Loading attachment…');

    pdf.vm.$emit('ready');
    await wrapper.vm.$nextTick();
    expect(wrapper.text()).not.toContain('Loading attachment…');

    pdf.vm.$emit('error');
    await wrapper.vm.$nextTick();
    expect(wrapper.text()).toContain('This browser cannot preview this file.');
    await wrapper.get('button[aria-label="Download preview.html"]').trigger('click');
    expect(wrapper.emitted('download')).toHaveLength(1);

    await wrapper.setProps({ url: '/second.pdf' });
    await flushPromises();
    const nextPdf = wrapper.getComponent({ name: 'PdfPreview' });
    expect(nextPdf.props('url')).toBe('/second.pdf');
    expect(wrapper.text()).not.toContain('This browser cannot preview this file.');
  });

  it('renders HTML as an isolated script-enabled srcdoc document', () => {
    const html = '<!doctype html><style>body{color:red}</style><script>document.body.dataset.ready="yes"</script>';
    const wrapper = mountPreview('html', html);
    wrappers.push(wrapper);

    const iframe = wrapper.get('iframe').element as HTMLIFrameElement;

    expect(iframe.srcdoc).toContain('<!doctype html><script>document.addEventListener("click"');
    expect(iframe.srcdoc).toContain('event.preventDefault();');
    expect(iframe.srcdoc).toContain('target.scrollIntoView({block:"start"});');
    expect(iframe.srcdoc).toContain(
      '<style>body{color:red}</style><script>document.body.dataset.ready="yes"</script>'
    );
    expect(iframe.getAttribute('sandbox')).toBe('allow-scripts allow-modals');
    expect(iframe.getAttribute('sandbox')).not.toContain('allow-same-origin');
    expect(iframe.getAttribute('allow')).toBe(
      "camera 'none'; microphone 'none'; geolocation 'none'; clipboard-read 'none'; clipboard-write 'none'"
    );
    expect(iframe.getAttribute('referrerpolicy')).toBe('no-referrer');
    expect(iframe.title).toBe('preview.html');
  });

  it('installs the fragment navigation guard first in a complete HTML document head', () => {
    const html = '<!doctype html><html><head><title>Preview</title></head><body><a href="#target">Target</a><h2 id="target">Section</h2></body></html>';
    const wrapper = mountPreview('html', html);
    wrappers.push(wrapper);

    expect((wrapper.get('iframe').element as HTMLIFrameElement).srcdoc).toMatch(
      /^<!doctype html><html><head><script>document\.addEventListener\("click".*<\/script><title>Preview<\/title>/u
    );
  });

  it('recreates the iframe when switching attachments', async () => {
    const wrapper = mountPreview('html', '<script>window.previewRuns = 1</script>', '/first');
    wrappers.push(wrapper);
    const firstIframe = wrapper.get('iframe').element;

    await wrapper.setProps({ url: '/second' });

    expect(wrapper.get('iframe').element).not.toBe(firstIframe);
  });

  it.each(['image', 'video', 'audio', 'pdf', 'html', 'markdown', 'text', 'binary'] as const)(
    'opens the %s preview full-screen with only the collapse action remaining',
    async (kind) => {
      const wrapper = mountPreview(kind, '<p>content</p>');
      wrappers.push(wrapper);
      const iframe = kind === 'html' ? wrapper.get('iframe').element : null;

      await wrapper.get('button[aria-label="Open full-screen preview"]').trigger('click');

      expect(wrapper.classes()).toContain('attachment-preview-modal--fullscreen');
      expect(wrapper.classes()).toContain('attachment-preview-backdrop--fullscreen');
      expect(wrapper.attributes('data-close-on-backdrop')).toBe('false');
      expect(wrapper.find('.attachment-preview-title-wrap').exists()).toBe(false);
      expect(wrapper.findAll('.attachment-preview-action')).toHaveLength(1);
      expect(wrapper.get('.attachment-preview-action').attributes('aria-label')).toBe(
        'Exit full-screen preview'
      );
      expect(wrapper.get('.attachment-preview-content').classes()).toContain(
        'attachment-preview-content--fullscreen'
      );
      if (iframe) expect(wrapper.get('iframe').element).toBe(iframe);
    }
  );

  it('returns to the regular modal instead of closing from full-screen mode', async () => {
    const wrapper = mountPreview('text', 'content');
    wrappers.push(wrapper);

    await wrapper.get('button[aria-label="Open full-screen preview"]').trigger('click');
    await wrapper.get('button[aria-label="Exit full-screen preview"]').trigger('click');

    expect(wrapper.emitted('close')).toBeUndefined();
    expect(wrapper.classes()).not.toContain('attachment-preview-modal--fullscreen');
    expect(wrapper.find('button[aria-label="Close preview"]').exists()).toBe(true);
  });

  it('collapses on the first cancel and closes on the second', async () => {
    const wrapper = mountPreview('text', 'content');
    wrappers.push(wrapper);
    const modal = wrapper.getComponent(ModalWindowStub);

    await wrapper.get('button[aria-label="Open full-screen preview"]').trigger('click');
    modal.vm.$emit('cancel');
    await wrapper.vm.$nextTick();

    expect(wrapper.emitted('close')).toBeUndefined();
    expect(wrapper.classes()).not.toContain('attachment-preview-modal--fullscreen');

    modal.vm.$emit('cancel');
    await wrapper.vm.$nextTick();

    expect(wrapper.emitted('close')).toHaveLength(1);
  });

  it.each([
    ['image', '.attachment-preview-image'],
    ['markdown', '.attachment-preview-markdown'],
    ['text', '.attachment-preview-text'],
    ['binary', '.attachment-preview-state'],
  ] as const)('keeps the existing %s renderer', (kind, selector) => {
    const wrapper = mountPreview(kind, 'content');
    wrappers.push(wrapper);

    expect(wrapper.find('iframe').exists()).toBe(false);
    expect(wrapper.find(selector).exists()).toBe(true);
  });

  it('pinch-zooms and pans images inside their container without triggering navigation clicks', async () => {
    const wrapper = mountPreview('image', '', '/photo-1.png', { canNavigate: true });
    wrappers.push(wrapper);

    const wrapEl = wrapper.get('.attachment-preview-image-wrap').element as HTMLElement;
    const imgEl = wrapper.get('.attachment-preview-image').element as HTMLElement;
    mockElementBox(wrapEl, { left: 0, top: 0, width: 400, height: 300 });
    mockElementBox(imgEl, { left: 0, top: 0, width: 400, height: 300 });

    // Plain tap at 1x still advances to the next attachment.
    await wrapper.get('.attachment-preview-image').trigger('click');
    expect(wrapper.emitted('next')).toHaveLength(1);

    // Pinch to 2x centered at (300, 150) — 100px right of container center (200, 150).
    const startEvent = dispatchTouch(wrapEl, 'touchstart', [
      { clientX: 250, clientY: 150 },
      { clientX: 350, clientY: 150 },
    ]);
    expect(startEvent.defaultPrevented).toBe(true);

    const moveEvent = dispatchTouch(wrapEl, 'touchmove', [
      { clientX: 200, clientY: 150 },
      { clientX: 400, clientY: 150 },
    ]);
    expect(moveEvent.defaultPrevented).toBe(true);
    await wrapper.vm.$nextTick();

    expect(imgEl.style.transform).toBe('translate(-100px, 0px) scale(2)');
    expect(wrapper.get('.attachment-preview-image-wrap').classes()).toContain('attachment-preview-image-wrap--zoomed');
    expect(wrapper.get('.attachment-preview-image').classes()).not.toContain('attachment-preview-image--interactive');

    // Lifting one finger transitions smoothly into single-finger pan clamped to container bounds.
    dispatchTouch(wrapEl, 'touchend', [{ clientX: 200, clientY: 150 }]);
    const panMove = dispatchTouch(wrapEl, 'touchmove', [{ clientX: 50, clientY: 0 }]);
    expect(panMove.defaultPrevented).toBe(true);
    await wrapper.vm.$nextTick();
    // At 2x on a 400x300 image in a 400x300 box, max translation is +/-200px horizontally and +/-150px vertically.
    expect(imgEl.style.transform).toBe('translate(-200px, -150px) scale(2)');

    dispatchTouch(wrapEl, 'touchend', []);
    await wrapper.vm.$nextTick();

    // Clicks while zoomed do not trigger next-attachment navigation.
    await wrapper.get('.attachment-preview-image').trigger('click');
    expect(wrapper.emitted('next')).toHaveLength(1);

    // Switching attachments resets the zoom transform.
    await wrapper.setProps({ url: '/photo-2.png' });
    await wrapper.vm.$nextTick();
    expect(imgEl.style.transform).toBe('');
    expect(wrapper.get('.attachment-preview-image-wrap').classes()).not.toContain('attachment-preview-image-wrap--zoomed');

    await wrapper.get('.attachment-preview-image').trigger('click');
    expect(wrapper.emitted('next')).toHaveLength(2);
  });

  it('reuses image bounds during pinch and pan, and updates them on resize mid-gesture', async () => {
    const wrapper = mountPreview('image');
    wrappers.push(wrapper);
    const wrap = wrapper.get('.attachment-preview-image-wrap').element as HTMLElement;
    const img = wrapper.get('.attachment-preview-image').element as HTMLElement;
    mockElementBox(wrap, { width: 400, height: 300 });
    mockElementBox(img, { width: 400, height: 300 });

    const pinch = (radius: number) => [
      { clientX: 200 - radius, clientY: 150 },
      { clientX: 200 + radius, clientY: 150 },
    ];
    dispatchTouch(wrap, 'touchstart', pinch(50));
    dispatchTouch(wrap, 'touchmove', pinch(80));
    dispatchTouch(wrap, 'touchmove', pinch(100));
    dispatchTouch(wrap, 'touchend', [{ clientX: 100, clientY: 150 }]);
    dispatchTouch(wrap, 'touchmove', [{ clientX: 200, clientY: 150 }]);
    dispatchTouch(wrap, 'touchmove', [{ clientX: 350, clientY: 150 }]);
    await wrapper.vm.$nextTick();
    expect(img.style.transform).toBe('translate(200px, 0px) scale(2)');
    expect(wrap.getBoundingClientRect).toHaveBeenCalledTimes(1);

    mockElementBox(wrap, { width: 600, height: 300 });
    window.dispatchEvent(new Event('resize'));
    await wrapper.vm.$nextTick();
    expect(img.style.transform).toBe('translate(100px, 0px) scale(2)');
    dispatchTouch(wrap, 'touchmove', [{ clientX: 400, clientY: 150 }]);
    await wrapper.vm.$nextTick();
    expect(img.style.transform).toBe('translate(100px, 0px) scale(2)');
    dispatchTouch(wrap, 'touchend', []);
  });

  it('prevents iOS gesture events on image preview and suppresses click right after pinch back to 1x', async () => {
    const wrapper = mountPreview('image', '', '/photo-1.png', { canNavigate: true });
    wrappers.push(wrapper);

    const wrapEl = wrapper.get('.attachment-preview-image-wrap').element as HTMLElement;
    const imgEl = wrapper.get('.attachment-preview-image').element as HTMLElement;
    mockElementBox(wrapEl, { left: 0, top: 0, width: 300, height: 300 });
    mockElementBox(imgEl, { left: 0, top: 0, width: 300, height: 300 });

    const gesture = new Event('gesturestart', { bubbles: true, cancelable: true });
    wrapEl.dispatchEvent(gesture);
    expect(gesture.defaultPrevented).toBe(true);

    // Pinch out then pinch back to 1x and release.
    dispatchTouch(wrapEl, 'touchstart', [
      { clientX: 100, clientY: 150 },
      { clientX: 200, clientY: 150 },
    ]);
    dispatchTouch(wrapEl, 'touchmove', [
      { clientX: 50, clientY: 150 },
      { clientX: 250, clientY: 150 },
    ]);
    dispatchTouch(wrapEl, 'touchmove', [
      { clientX: 100, clientY: 150 },
      { clientX: 200, clientY: 150 },
    ]);
    dispatchTouch(wrapEl, 'touchend', []);
    await wrapper.vm.$nextTick();

    expect(imgEl.style.transform).toBe('');
    // A synthetic click immediately after releasing a pinch gesture must not navigate.
    await wrapper.get('.attachment-preview-image').trigger('click');
    expect(wrapper.emitted('next')).toBeUndefined();
  });

  it('pinch-zooms text and markdown previews inside their scroll containers while keeping single-finger scroll native', async () => {
    const wrapper = mountPreview('text', 'Long preview text content');
    wrappers.push(wrapper);

    const scrollEl = wrapper.get('.attachment-preview-text-wrap').element as HTMLElement;
    const contentEl = wrapper.get('.attachment-preview-text').element as HTMLElement;
    mockElementBox(scrollEl, { left: 0, top: 0, width: 300, height: 200 });
    mockElementBox(contentEl, { left: 0, top: 0, width: 300, height: 400, scrollWidth: 300, scrollHeight: 400 });

    // Single-finger touch events are left untouched for native scrolling.
    const singleStart = dispatchTouch(scrollEl, 'touchstart', [{ clientX: 100, clientY: 100 }]);
    const singleMove = dispatchTouch(scrollEl, 'touchmove', [{ clientX: 100, clientY: 60 }]);
    expect(singleStart.defaultPrevented).toBe(false);
    expect(singleMove.defaultPrevented).toBe(false);

    // Two-finger pinch doubles scale around (150, 100) and updates scroll offsets.
    const pinchStart = dispatchTouch(scrollEl, 'touchstart', [
      { clientX: 100, clientY: 100 },
      { clientX: 200, clientY: 100 },
    ]);
    expect(pinchStart.defaultPrevented).toBe(true);
    dispatchTouch(scrollEl, 'touchmove', [
      { clientX: 50, clientY: 100 },
      { clientX: 250, clientY: 100 },
    ]);
    expect(contentEl.style.zoom).toBe('2');
    expect(scrollEl.scrollLeft).toBe(150);
    expect(scrollEl.scrollTop).toBe(100);

    // Entering full-screen resets text zoom so content reflows to the full viewport width.
    await wrapper.get('button[aria-label="Open full-screen preview"]').trigger('click');
    await wrapper.vm.$nextTick();
    expect(contentEl.style.zoom).toBe('');

    // Markdown preview supports the same pinch-zoom and snaps cleanly back to 1x when released near 1x.
    await wrapper.setProps({ kind: 'markdown', text: '# Heading\n\nParagraph' });
    await wrapper.vm.$nextTick();
    const mdScrollEl = wrapper.get('.attachment-preview-markdown').element as HTMLElement;
    const mdContentEl = wrapper.get('.attachment-preview-message').element as HTMLElement;
    mockElementBox(mdScrollEl, { left: 0, top: 0, width: 320, height: 240 });
    mockElementBox(mdContentEl, { left: 0, top: 0, width: 320, height: 500, scrollWidth: 320, scrollHeight: 500 });

    dispatchTouch(mdScrollEl, 'touchstart', [
      { clientX: 110, clientY: 120 },
      { clientX: 210, clientY: 120 },
    ]);
    dispatchTouch(mdScrollEl, 'touchmove', [
      { clientX: 60, clientY: 120 },
      { clientX: 260, clientY: 120 },
    ]);
    expect(mdContentEl.style.zoom).toBe('2');

    // Pinch back near 1x (1.02x), lift one finger then the second — snaps cleanly to unscaled 1x.
    dispatchTouch(mdScrollEl, 'touchmove', [
      { clientX: 109, clientY: 120 },
      { clientX: 211, clientY: 120 },
    ]);
    dispatchTouch(mdScrollEl, 'touchend', [{ clientX: 109, clientY: 120 }]);
    dispatchTouch(mdScrollEl, 'touchend', []);
    expect(mdContentEl.style.zoom).toBe('');
  });

  it('keeps image pinch-zoom working when document-level standalone PWA zoom prevention is active', async () => {
    const preventDocumentPinch = (event: TouchEvent) => {
      if (event.touches.length > 1) event.preventDefault();
    };
    const preventDocumentGesture = (event: Event) => {
      event.preventDefault();
    };
    document.addEventListener('touchstart', preventDocumentPinch, { passive: false });
    document.addEventListener('touchmove', preventDocumentPinch, { passive: false });
    document.addEventListener('gesturestart', preventDocumentGesture, { passive: false });

    const wrapper = mount(ChatAttachmentPreviewModal, {
      attachTo: document.body,
      props: {
        open: true,
        title: 'photo.png',
        kind: 'image',
        url: '/photo.png',
      },
      global: {
        stubs: {
          ModalWindow: ModalWindowStub,
          SvgIcon: true,
        },
      },
    });
    wrappers.push(wrapper);

    try {
      const wrapEl = wrapper.get('.attachment-preview-image-wrap').element as HTMLElement;
      const imgEl = wrapper.get('.attachment-preview-image').element as HTMLElement;
      mockElementBox(wrapEl, { left: 0, top: 0, width: 320, height: 320 });
      mockElementBox(imgEl, { left: 0, top: 0, width: 320, height: 320 });

      dispatchTouch(wrapEl, 'touchstart', [
        { clientX: 110, clientY: 160 },
        { clientX: 210, clientY: 160 },
      ]);
      dispatchTouch(wrapEl, 'touchmove', [
        { clientX: 60, clientY: 160 },
        { clientX: 260, clientY: 160 },
      ]);
      await wrapper.vm.$nextTick();

      expect(imgEl.style.transform).toBe('translate(0px, 0px) scale(2)');
    } finally {
      document.removeEventListener('touchstart', preventDocumentPinch);
      document.removeEventListener('touchmove', preventDocumentPinch);
      document.removeEventListener('gesturestart', preventDocumentGesture);
    }
  });
});
