'use strict';
const API = 'https://api.github.com/repos/Endlad2/LaLune';
const valid = /^[a-z\d][a-z\d-]{0,38}$/i;
async function read(path) {
  const res = await fetch(API + path, { credentials: 'omit', signal: AbortSignal.timeout(6000) });
  if (!res.ok) throw new Error('GitHub API unavailable');
  return res.json();
}
read('/releases/latest').then(data => {
  if (typeof data.tag_name !== 'string' || !/^[a-z0-9._-]{1,90}$/i.test(data.tag_name)) return;
  document.querySelector('#version').textContent = data.tag_name;
  const link = document.querySelector('#release-link');
  link.href = 'https://github.com/Endlad2/LaLune/releases/tag/' + encodeURIComponent(data.tag_name);
  link.textContent = 'Что нового ↗';
}).catch(() => {});
read('/contributors?per_page=12').then(data => {
  if (!Array.isArray(data)) return;
  const cards = data.filter(x => x && x.type === 'User' && valid.test(x.login) && Number.isSafeInteger(x.id) && x.id > 0).slice(0, 8).map(x => {
    const li = document.createElement('li');
    const a = document.createElement('a');
    a.href = 'https://github.com/' + x.login;
    const img = document.createElement('img');
    img.src = 'https://avatars.githubusercontent.com/u/' + x.id + '?s=84';
    img.alt = '';
    img.width = img.height = 42;
    img.loading = 'lazy';
    const name = document.createElement('span');
    name.textContent = x.login;
    a.append(img, name);
    li.append(a);
    return li;
  });
  if (cards.length) document.querySelector('#people').replaceChildren(...cards);
}).catch(() => {});