import { flushPromises, mount } from '@vue/test-utils';
import readExcelFile from 'read-excel-file/browser';

import XlsxPreview from '@/components/chat/XlsxPreview.vue';

vi.mock('read-excel-file/browser', () => ({ default: vi.fn() }));

const open = () => mount(XlsxPreview, { props: { file: new Blob(), title: 'Budget.xlsx' } });

describe('XlsxPreview', () => {
  it('shows only the selected sheet and treats labels and values as text', async () => {
    vi.mocked(readExcelFile).mockResolvedValue([
      { sheet: 'Data', data: [[0, false, new Date('2025-03-02T00:00:00.000Z'), null, '<img src=x>']] },
      { sheet: '<b>Other</b>', data: [[new Date('2025-03-02T06:00:00.000Z')]] },
      { sheet: 'Empty', data: [] },
    ]);
    const wrapper = open();
    await flushPromises();
    expect(wrapper.emitted('ready')).toHaveLength(1);
    expect(wrapper.findAll('tbody td').map(cell => cell.text())).toEqual(['0', 'FALSE', '2025-03-02', '', '<img src=x>']);
    expect(wrapper.find('img, b').exists()).toBe(false);
    await wrapper.get('select').setValue(1);
    expect(wrapper.findAll('tbody td').map(cell => cell.text())).toEqual(['2025-03-02 06:00:00']);
    await wrapper.get('select').setValue(2);
    expect(wrapper.text()).toContain('This worksheet is empty.');
    expect(wrapper.find('table').exists()).toBe(false);
    wrapper.unmount();
  });

  it('caps the rendered rows and columns and tells the user about the limit', async () => {
    vi.mocked(readExcelFile).mockResolvedValue([{ sheet: 'Large', data: Array.from({ length: 205 }, () => Array(40).fill('value')) }]);
    const wrapper = open();
    await flushPromises();
    expect(wrapper.get('[role="status"]').text()).toContain('200 rows and 32 columns');
    expect(wrapper.findAll('tbody tr')).toHaveLength(200);
    expect(wrapper.findAll('thead th').at(-1)?.text()).toBe('AF');
    expect(wrapper.findAll('tbody td')).toHaveLength(200 * 32);
    wrapper.unmount();
  });

  it('reports a failed parse to the preview modal', async () => {
    vi.mocked(readExcelFile).mockRejectedValue(new Error('Invalid file'));
    const wrapper = open();
    await flushPromises();
    expect(wrapper.emitted('error')).toHaveLength(1);
    expect(wrapper.emitted('ready')).toBeUndefined();
    wrapper.unmount();
  });

  it('pinch-zooms wide worksheets in and out inside the grid and resets when switching sheets', async () => {
    vi.mocked(readExcelFile).mockResolvedValue([
      { sheet: 'Wide', data: [['A', 'B', 'C', 'D']] },
      { sheet: 'Second', data: [['X', 'Y']] },
    ]);
    const wrapper = open();
    await flushPromises();

    const gridEl = wrapper.get('.xlsx-preview__grid').element as HTMLElement;
    const contentEl = wrapper.get('.xlsx-preview__grid table').element as HTMLElement;
    vi.spyOn(gridEl, 'getBoundingClientRect').mockReturnValue({
      x: 0,
      y: 0,
      left: 0,
      top: 0,
      right: 300,
      bottom: 200,
      width: 300,
      height: 200,
      toJSON: () => ({}),
    } as DOMRect);
    Object.defineProperty(gridEl, 'clientWidth', { configurable: true, value: 300 });
    Object.defineProperty(gridEl, 'clientHeight', { configurable: true, value: 200 });
    Object.defineProperty(contentEl, 'offsetWidth', { configurable: true, value: 1200 });
    Object.defineProperty(contentEl, 'offsetHeight', { configurable: true, value: 300 });
    Object.defineProperty(contentEl, 'scrollWidth', { configurable: true, value: 1200 });
    Object.defineProperty(contentEl, 'scrollHeight', { configurable: true, value: 300 });

    const fireTouch = (type: string, points: Array<{ clientX: number; clientY: number }>) => {
      const event = new Event(type, { bubbles: true, cancelable: true });
      Object.defineProperty(event, 'touches', { value: points });
      gridEl.dispatchEvent(event);
      return event;
    };

    // Single-finger scrolling stays native.
    expect(fireTouch('touchstart', [{ clientX: 50, clientY: 50 }]).defaultPrevented).toBe(false);

    // Pinch out to 2x.
    expect(
      fireTouch('touchstart', [
        { clientX: 100, clientY: 100 },
        { clientX: 200, clientY: 100 },
      ]).defaultPrevented
    ).toBe(true);
    fireTouch('touchmove', [
      { clientX: 50, clientY: 100 },
      { clientX: 250, clientY: 100 },
    ]);
    expect(contentEl.style.zoom).toBe('2');

    // Even a sheet wider than three viewports fits at its minimum scale.
    fireTouch('touchmove', [
      { clientX: 145, clientY: 100 },
      { clientX: 155, clientY: 100 },
    ]);
    fireTouch('touchend', []);
    expect(contentEl.style.zoom).toBe('0.25');

    // Switching sheets mounts a fresh unscaled grid.
    await wrapper.get('select').setValue(1);
    const nextContentEl = wrapper.get('.xlsx-preview__grid table').element as HTMLElement;
    expect(nextContentEl.style.zoom).toBe('');
    wrapper.unmount();
  });
});
