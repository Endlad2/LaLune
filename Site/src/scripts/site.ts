import { gsap } from 'gsap';

const api = 'https://api.github.com/repos/Endlad2/LaLune';

async function readGitHub(path: string) {
  const response = await fetch(`${api}${path}`, { signal: AbortSignal.timeout(8000) });
  if (!response.ok) throw new Error(`GitHub returned ${response.status}`);
  return response.json();
}

const releaseVersion = document.querySelector('#release-version');
readGitHub('/releases/latest').then(({ tag_name: tag }) => {
  if (typeof tag === 'string' && releaseVersion) releaseVersion.textContent = `Версия ${tag}`;
}).catch(() => { /* The download URLs follow GitHub's latest release redirect. */ });

const list = document.querySelector<HTMLUListElement>('#contributors')!;
const status = document.querySelector<HTMLParagraphElement>('#contributors-status')!;
const previous = document.querySelector<HTMLButtonElement>('[data-scroll="-1"]')!;
const next = document.querySelector<HTMLButtonElement>('[data-scroll="1"]')!;
const count = new Intl.NumberFormat('ru');
const plural = new Intl.PluralRules('ru');

function updateCarousel() {
  previous.disabled = list.scrollLeft <= 1;
  next.disabled = list.scrollLeft + list.clientWidth >= list.scrollWidth - 1;
}

list.addEventListener('scroll', updateCarousel, { passive: true });
new ResizeObserver(updateCarousel).observe(list);
for (const button of [previous, next]) {
  button.addEventListener('click', () => {
    const direction = Number(button.dataset.scroll);
    const reducedMotion = matchMedia('(prefers-reduced-motion: reduce)').matches;
    list.scrollBy({ left: direction * list.clientWidth, behavior: reducedMotion ? 'instant' : 'smooth' });
  });
}

async function loadContributors() {
  status.textContent = 'Загружаем участников…';
  let page = 1;
  while (true) {
    const people = await readGitHub(`/contributors?per_page=100&page=${page}`);
    if (!Array.isArray(people)) throw new Error('Invalid contributors response');

    const cards = people.map(({ id, login, contributions }) => {
      const item = document.createElement('li');
      const link = document.createElement('a');
      link.className = 'card contributor-link';
      link.href = `https://github.com/${encodeURIComponent(login)}`;
      const avatar = document.createElement('img');
      avatar.src = `https://avatars.githubusercontent.com/u/${Number(id)}?s=112`;
      avatar.width = avatar.height = 56;
      avatar.alt = '';
      avatar.loading = 'lazy';
      const name = document.createElement('strong');
      name.textContent = login;
      const commits = document.createElement('span');
      commits.className = 'muted';
      const forms = { one: 'коммит', few: 'коммита', many: 'коммитов', other: 'коммита' };
      commits.textContent = `${count.format(contributions)} ${forms[plural.select(contributions) as keyof typeof forms]}`;
      link.append(avatar, name, commits);
      item.append(link);
      return item;
    });
    list.append(...cards);
    if (people.length < 100) break;
    page += 1;
  }
  status.hidden = Boolean(list.children.length);
  status.textContent = 'Список пока пуст.';
  updateCarousel();
}

loadContributors().catch(() => {
  status.textContent = 'Остальные данные об участниках доступны на GitHub.';
  if (!list.children.length) status.textContent = 'Список участников доступен на GitHub.';
  updateCarousel();
});

const copyStatus = document.querySelector('#copy-status')!;
document.querySelectorAll<HTMLButtonElement>('[data-copy]').forEach((button) => {
  button.addEventListener('click', async () => {
    try {
      await navigator.clipboard.writeText(button.dataset.copy!);
      button.textContent = 'Скопировано';
      copyStatus.textContent = 'Команда скопирована.';
    } catch {
      const command = button.closest('article')!.querySelector('code')!;
      const range = document.createRange();
      range.selectNodeContents(command);
      const selection = window.getSelection();
      selection?.removeAllRanges();
      selection?.addRange(range);
      copyStatus.textContent = 'Команда выделена для копирования.';
    }
  });
});

gsap.matchMedia().add('(prefers-reduced-motion: no-preference)', () => {
  gsap.from('[data-intro]', { opacity: 0, y: 16, duration: .6, stagger: .08, ease: 'power2.out', clearProps: 'all' });
  gsap.from('.orbit', { opacity: 0, scale: .94, duration: 1, ease: 'power2.out', clearProps: 'all' });
  const observer = new IntersectionObserver((entries) => {
    for (const entry of entries) {
      if (!entry.isIntersecting) continue;
      gsap.from(entry.target, { opacity: .35, y: 16, duration: .5, ease: 'power2.out', clearProps: 'all' });
      observer.unobserve(entry.target);
    }
  }, { threshold: .12 });
  document.querySelectorAll('[data-reveal]').forEach((element) => observer.observe(element));
  return () => observer.disconnect();
});
