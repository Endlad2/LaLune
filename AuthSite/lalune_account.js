/* Reads the account of the page the user is signed in on and builds the accounts profile
   (docs/accounts-import.md). No UI and no network: the bookmarklet and the Shortcuts action both call it.
   Returns {ok:true, what, profile} or {ok:false, error} or {ok:false, authorize:url}. Block comments only:
   a bookmark may lose its line breaks. */
function rawlineExtract() {
  var L = location, host = L.hostname.toLowerCase();
  var FIRST = 'Первый мессенджер Пашки', SECOND = 'Мессенджер, который ловит даже на парковке';
  /* Where access is given: the site's own domain, now the second one. That page has ended with an error for some
     (HTTP 405 in RawlineMobile): run there, the command goes to the other domain's. */
  function authorize() {
    var stuck = /^(oauth|id|login)\./.test(host), zone = stuck && on('vk.ru') ? 'com' : 'ru', page = 'https://oauth.vk.' + zone;
    return page + '/authorize?client_id=6287487&display=page&redirect_uri=' + encodeURIComponent(page + '/blank.html') + '&response_type=token&scope=messages&v=5.199';
  }
  /* No double bars, underscores or asterisks in this file: the script is passed on in messengers, and Telegram takes
     them for formatting and removes them (build.py checks). */
  function or(a, b) { return a ? a : b; }
  var KEY = '_' + '_oneme_';
  function on(domain) { return L.protocol === 'https:' && or(host === domain, host.slice(-domain.length - 1) === '.' + domain); }
  function parse(v) { try { return JSON.parse(v); } catch (e) { return v; } }
  /* The app's own limits (AccountTransfer): first 16-4096, second 32-4096 characters, no spaces. */
  function token(v, min) { return typeof v === 'string' && v.length >= min && v.length <= 4096 && !/\s/.test(v); }
  var hash = new URLSearchParams(L.hash.slice(1));

  var first = or(on('vk.com'), on('vk.ru'));
  if (first && hash.has('access_token')) {
    var vkToken = or(hash.get('access_token'), ''), life = parseInt(or(hash.get('expires_in'), '0'), 10);
    if (!token(vkToken, 16)) return { ok: false, error: '«' + FIRST + '»: в адресе нет действительного токена. Получите его заново.' };
    var entry = { token: vkToken, user: or(hash.get('user_id'), '') };
    if (life > 0) entry.expires = Math.floor(Date.now() / 1000) + life;
    /* The token stays out of the address bar and its history from here on. */
    try { history.replaceState(null, '', L.pathname); } catch (e) {}
    return { ok: true, what: FIRST, profile: { rawline_accounts: 1, vk: [entry] } };
  }
  if (first) return { ok: false, authorize: authorize(), error: '«' + FIRST + '»: откройте страницу выдачи доступа, нажмите «Разрешить» и запустите ещё раз на открывшейся странице. Если там ошибка, тоже запустите ещё раз.' };
  if (on('max.ru')) {
    var auth = or(parse(localStorage.getItem(KEY + 'auth')), {});
    var token2 = auth && typeof auth === 'object' && typeof auth.token === 'string' ? auth.token : '';
    var fields = function (v) { return v && typeof v === 'object' ? [v.deviceId, v.device_id, v.deviceID, v.device && v.device.id] : []; };
    var cands = fields(auth);
    [KEY + 'device_id', KEY + 'deviceId', 'oneme_device_id', 'deviceId', 'device_id', 'deviceID'].forEach(function (k) {
      var v = parse(localStorage.getItem(k)); cands.push(v); cands = cands.concat(fields(v));
    });
    Object.keys(localStorage).forEach(function (k) { if (k.indexOf(KEY) === 0) cands = cands.concat(fields(parse(localStorage.getItem(k)))); });
    var device = or(cands.filter(function (v) { return typeof v === 'string' && /^[^\s|]{4,128}$/.test(v); })[0], '');
    /* The group's number is in the address of its chat (RawlineMobile's MaxAccount.groupIdFromUrl). */
    var seg = L.pathname.replace(/^\/+|\/+$/g, '').split('/');
    var cand = ['chat', 'chats', 'c'].indexOf(seg[0]) >= 0 ? seg[1] : seg[0], group = '';
    if (/^-?[0-9]{1,64}$/.test(or(cand, ''))) group = cand;
    else new URLSearchParams(L.search).forEach(function (v, k) {
      if (!group && ['chat_id', 'chatId', 'chat', 'chat_id_str'].indexOf(k) >= 0 && /^-?[0-9]{1,64}$/.test(v)) group = v;
    });
    if (!token(token2, 32)) return { ok: false, error: '«' + SECOND + '»: войдите в веб-версию и запустите ещё раз.' };
    if (!group) return { ok: false, error: '«' + SECOND + '»: откройте группу, в которой будут звонки (её номер в адресе), и запустите ещё раз.' };
    if (!device) return { ok: false, error: '«' + SECOND + '»: не найден идентификатор устройства сессии. Обновите страницу и запустите ещё раз.' };
    var lang = or(navigator.language, 'ru').slice(0, 2), zone = '';
    try { zone = or(Intl.DateTimeFormat().resolvedOptions().timeZone, ''); } catch (e) {}
    return { ok: true, what: SECOND, profile: { rawline_accounts: 1, max: [{ token: token2, group: group, device_id: device, user_agent: {
      deviceType: 'WEB', pushDeviceType: 'WEBPUSH', appVersion: '26.10.3', deviceName: 'Browser',
      headerUserAgent: navigator.userAgent, locale: lang, deviceLocale: lang,
      screen: screen.width + 'x' + screen.height + ' ' + or(window.devicePixelRatio, 1) + 'x', timezone: or(zone, 'Europe/Moscow') } }] } };
  }
  return { ok: false, error: 'Откройте страницу сервиса, в котором вы вошли (после выдачи доступа или в группе для звонков), и запустите ещё раз.' };
}
/* Shortcuts: sends the page's account to LaLune through the lalune:// scheme.
   A successful extraction opens LaLune with the Rawline profile; a VK page that
   needs authorization opens that URL in Safari; an error is shown by LaLune. */
(function () {
  var r;
  try { r = rawlineExtract(); } catch (e) { r = { ok: false, error: 'Не удалось прочитать страницу: ' + e }; }
  var url = r.ok
    ? 'lalune://bindings?data=' + encodeURIComponent(JSON.stringify(r.profile))
    : r.authorize
      ? 'lalune://bindings?authorize=' + encodeURIComponent(r.authorize)
      : 'lalune://bindings?error=' + encodeURIComponent(r.error);
  completion(url);
})();
