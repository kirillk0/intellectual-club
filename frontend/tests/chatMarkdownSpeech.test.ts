import { renderChatMessageHtml } from '@/utils/chatMarkdown';

function render(markdown: string) {
  const root = document.createElement('div');
  root.innerHTML = renderChatMessageHtml(markdown);
  return root;
}

function highlights(root: Element) {
  return Array.from(root.querySelectorAll('.quote-highlight'), (span) => span.textContent);
}

describe('chat Markdown speech highlighting', () => {
  it('leaves the attribution between two spoken sentences in the normal style', () => {
    const line = '— Заткнись, — обрывает его Гарольд. — Ты тоже хочешь сказать, что я испугался?';
    const root = render(line);
    expect(highlights(root)).toEqual(['— Заткнись,', '— Ты тоже хочешь сказать, что я испугался?']);
    expect(root.querySelector('p')?.textContent).toBe(line);
  });

  it('keeps unpunctuated dashes within the same spoken passage', () => {
    const line = '— Четвёртое, самое полезное: ему нельзя дать нормально ответить. Если он полезет в драку — он агрессор, или слабак, которого уложили при всех. Если промолчит — подтвердил, что с ним можно. Если побежит жаловаться — ябеда, и следующие уже знают, что он стучит. Любой его ход должен делать ему хуже.';
    expect(highlights(render(line))).toEqual([line]);
  });

  it.each(['?', '!', '…', '...', '?!'])('recognizes an attribution after %s', (mark) => {
    expect(highlights(render(`— Кто там${mark} — спросил он.`))).toEqual([`— Кто там${mark}`]);
  });

  it('resumes mid-sentence after an attribution and after a colon introducing more speech', () => {
    const line = '— Я, — сказал он, — вернусь! — и добавил: — Обещаю.';
    expect(highlights(render(line))).toEqual(['— Я,', '— вернусь!', '— Обещаю.']);
  });

  it('starts fresh after line and paragraph breaks and keeps quoted text highlighted', () => {
    const root = render('Снаружи — тихо.\n— «Пойдём?»\nОн ответил “позже”.\n\n—\u00a0Ладно.\n—Без пробела.');
    expect(highlights(root)).toEqual(['— «Пойдём?»', '“позже”', '—\u00a0Ладно.']);
  });

  it('keeps punctuation inside quotes separate from the surrounding dialogue', () => {
    const root = render('— Он крикнул «Кто? — Я!» и убежал, — прочла она слово "убежал".');
    expect(highlights(root)).toEqual(['— Он крикнул «Кто? — Я!» и убежал,', '"убежал"']);
  });

  it('preserves TeX containing dialogue punctuation for the math renderer', () => {
    const root = render('— Запиши $x \\text{, — } y$, — сказал он.');
    expect(highlights(root)).toEqual(['— Запиши $x \\text{, — } y$,']);
  });

  it('follows the line through inline Markdown and leaves code literal', () => {
    const root = render('Слово *— пояснение*.\n— **Стой!** — *крикнул он*. — Прочти `— пример` и [ответь](#reply).\n\n```\n— Код «как есть».\n```');
    expect(highlights(root).join('')).toBe('— Стой!— Прочти  и ответь.');
    expect(highlights(root.querySelector('strong')!)).toEqual(['Стой!']);
    expect(highlights(root.querySelector('a')!)).toEqual(['ответь']);
    expect(root.querySelector('em .quote-highlight, code .quote-highlight')).toBeNull();
  });
});
