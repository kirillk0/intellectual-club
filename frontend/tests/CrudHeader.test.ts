import { mount, type VueWrapper } from '@vue/test-utils';
import { h } from 'vue';
import CrudHeader from '@/components/CrudHeader.vue';
import ShareToolbarButton from '@/components/ShareToolbarButton.vue';
import { setPreferredLocale } from '@/i18n';

let wrapper: VueWrapper | null = null;

function mountHeader(props: Record<string, unknown> = {}) {
  wrapper = mount(CrudHeader, {
    props: {
      title: 'Bot',
      position: 1,
      total: 3,
      navDisabled: false,
      showDelete: true,
      showDuplicate: true,
      ...props,
    },
    slots: {
      'extra-actions': ({ disabled }: { disabled: boolean }) =>
        h(ShareToolbarButton, { shared: true, disabled }),
    },
  });
  return wrapper;
}

function toolbarButton(label: string) {
  const button = document.querySelector<HTMLButtonElement>(`#toolbar-host button[aria-label="${label}"]`);
  expect(button, `Expected toolbar button "${label}"`).not.toBeNull();
  return button!;
}

beforeEach(() => {
  setPreferredLocale('en');
  document.body.innerHTML = '<div id="toolbar-host"></div>';
});

afterEach(() => {
  wrapper?.unmount();
  wrapper = null;
  document.body.innerHTML = '';
  setPreferredLocale(null);
});

describe('CrudHeader feedback and busy states', () => {
  it('shows spinner feedback on Duplicate and locks toolbar actions and shortcuts while duplicating', async () => {
    const header = mountHeader({ dirty: true, duplicating: true });

    const duplicateButton = toolbarButton('Duplicating…');
    expect(duplicateButton.disabled).toBe(true);
    expect(duplicateButton.getAttribute('aria-busy')).toBe('true');
    expect(duplicateButton.classList.contains('crud-icon-button--busy')).toBe(true);
    expect(duplicateButton.querySelector('.crud-button-spinner')).not.toBeNull();
    expect(duplicateButton.textContent).toContain('Duplicating…');

    expect(toolbarButton('Save').disabled).toBe(true);
    expect(toolbarButton('Cancel').disabled).toBe(true);
    expect(toolbarButton('Create').disabled).toBe(true);
    expect(toolbarButton('Sharing settings. Shared with groups.').disabled).toBe(true);
    expect(toolbarButton('Delete').disabled).toBe(true);
    expect(toolbarButton('Previous').disabled).toBe(true);
    expect(toolbarButton('Next').disabled).toBe(true);

    duplicateButton.click();
    window.dispatchEvent(new KeyboardEvent('keydown', { key: 's', ctrlKey: true, cancelable: true }));
    window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', cancelable: true }));

    expect(header.emitted('duplicate')).toBeUndefined();
    expect(header.emitted('save')).toBeUndefined();
    expect(header.emitted('cancel')).toBeUndefined();

    setPreferredLocale('ru');
    await header.vm.$nextTick();
    expect(toolbarButton('Дублирование…').textContent).toContain('Дублирование…');
  });

  it('shows localized completion feedback after duplicating while keeping Duplicate clickable', async () => {
    const header = mountHeader({ duplicated: true });

    const duplicateButton = toolbarButton('Duplicated');
    expect(duplicateButton.disabled).toBe(false);
    expect(duplicateButton.classList.contains('crud-icon-button--success')).toBe(true);
    expect(duplicateButton.querySelector('.crud-button-spinner')).toBeNull();
    expect(duplicateButton.textContent).toContain('Duplicated');

    duplicateButton.click();
    expect(header.emitted('duplicate')).toHaveLength(1);

    setPreferredLocale('ru');
    await header.vm.$nextTick();
    expect(toolbarButton('Дублировано').textContent).toContain('Дублировано');
  });

  it('shows spinner feedback on Save and Delete and locks conflicting actions', () => {
    mountHeader({ dirty: true, saving: true });

    const saveButton = toolbarButton('Saving…');
    expect(saveButton.disabled).toBe(true);
    expect(saveButton.getAttribute('aria-busy')).toBe('true');
    expect(saveButton.classList.contains('crud-icon-button--busy')).toBe(true);
    expect(saveButton.querySelector('.crud-button-spinner')).not.toBeNull();
    expect(toolbarButton('Create').disabled).toBe(true);
    expect(toolbarButton('Duplicate').disabled).toBe(true);
    expect(toolbarButton('Delete').disabled).toBe(true);
    expect(toolbarButton('Previous').disabled).toBe(true);
    expect(toolbarButton('Next').disabled).toBe(true);

    wrapper?.unmount();
    mountHeader({ dirty: false, deleting: true });

    const deleteButton = toolbarButton('Deleting…');
    expect(deleteButton.disabled).toBe(true);
    expect(deleteButton.getAttribute('aria-busy')).toBe('true');
    expect(deleteButton.classList.contains('crud-icon-button--busy')).toBe(true);
    expect(deleteButton.querySelector('.crud-button-spinner')).not.toBeNull();
    expect(toolbarButton('Create').disabled).toBe(true);
    expect(toolbarButton('Duplicate').disabled).toBe(true);
    expect(toolbarButton('Close').disabled).toBe(true);
    expect(toolbarButton('Previous').disabled).toBe(true);
    expect(toolbarButton('Next').disabled).toBe(true);
  });

  it('disables record mutations while loading or errored without blocking navigation or close', () => {
    mountHeader({ loading: true });

    expect(toolbarButton('Duplicate').disabled).toBe(true);
    expect(toolbarButton('Delete').disabled).toBe(true);
    expect(toolbarButton('Sharing settings. Shared with groups.').disabled).toBe(true);
    expect(toolbarButton('Create').disabled).toBe(false);
    expect(toolbarButton('Previous').disabled).toBe(false);
    expect(toolbarButton('Next').disabled).toBe(false);
    expect(toolbarButton('Close').disabled).toBe(false);

    wrapper?.unmount();
    mountHeader({ loadError: true });

    expect(toolbarButton('Duplicate').disabled).toBe(true);
    expect(toolbarButton('Delete').disabled).toBe(true);
    expect(toolbarButton('Sharing settings. Shared with groups.').disabled).toBe(true);
    expect(toolbarButton('Close').disabled).toBe(false);
  });
});
