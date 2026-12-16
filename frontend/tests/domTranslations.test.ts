import { effectScope } from 'vue';

import { setPreferredLocale } from '@/i18n';
import { installDomTranslations } from '@/i18n/dom';

describe('DOM translations', () => {
  it('skips ignored changes and translates nearby controls in mixed batches', async ({ onTestFinished }) => {
    const scope = effectScope();
    const observe = vi.spyOn(MutationObserver.prototype, 'observe');
    const { alert, confirm } = window;
    onTestFinished(() => {
      (observe.mock.contexts[0] as MutationObserver).disconnect();
      scope.stop();
      Object.assign(window, { alert, confirm });
      setPreferredLocale(null);
      document.body.replaceChildren();
    });
    setPreferredLocale('ru');
    const frame = vi.spyOn(window, 'requestAnimationFrame').mockReturnValue(1);
    document.body.innerHTML = '<div data-i18n-ignore><section></section></div>';
    const layer = document.querySelector('section')!;
    scope.run(() => installDomTranslations(document.body));

    layer.innerHTML = '<span title="Save">Save</span>';
    await Promise.resolve();
    expect(frame).not.toHaveBeenCalled();

    layer.firstElementChild!.setAttribute('title', 'Close');
    const button = document.createElement('button');
    button.textContent = 'Save';
    document.body.append(button);
    await Promise.resolve();
    expect(frame).toHaveBeenCalledTimes(1);
    frame.mock.calls[0][0](0);
    expect(button.textContent).toBe('Сохранить');
    expect(layer.textContent).toBe('Save');
    expect(layer.firstElementChild!.getAttribute('title')).toBe('Close');
  });
});
