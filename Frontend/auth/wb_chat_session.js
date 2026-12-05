// SPDX-License-Identifier: Apache-2.0
//
// Отдаёт LaLune сессию ВБ Чата (`session.wb-session`), которую видит сама
// страница. Скрипт устанавливается до бандла сайта и делает две вещи:
//
//  1. наблюдает собственные запросы вкладки и запоминает строку авторизации
//     аккаунта (тот же токен, что сайт получает в /oauth-bff/api/v1/token);
//  2. раз в три секунды проверяет текущий адрес. Как только открыта страница
//     https://chat.wb.ru/profile/privacySettings, сессия собирается и
//     отправляется в приложение: LaLune сохраняет файл и сразу отдаёт его ядру
//     ToTS, поэтому отдельного «импорта» пользователю делать не нужно.
//
// Это единственный источник сессии: токен никогда не вводится и не передаётся
// снаружи, он берётся из уже запущенной сессии браузера.
(() => {
    'use strict';
    const origin = 'https://chat.wb.ru';
    if (window !== window.top || location.origin !== origin) return;

    // Desktop: playwright binding; Android: WebMessageListener; iOS: WKScriptMessageHandler.
    // Хосты, которым удобнее сами опрашивать страницу (WebView), читают
    // готовую сессию через window.__laluneWbChat.session().
    const bridge = window.laluneWbSession || window.webkit?.messageHandlers?.laluneWbSession;

    // Тот же путь, по которому сайт сам просит токен аккаунта.
    const tokenPath = '/oauth-bff/api/v1/token';
    // Страница, на которой сессия сохраняется.
    const privacyPath = '/profile/privacySettings';
    const accountPath = /^\/api\/platform\/v2\/users\/([^/]+)(?:\/|$)/;
    const invalidID = /[^A-Za-z0-9_.:-]/;
    const pollMs = 3000;
    const tokenRetryMs = 5000;
    const tokenAttempts = 6;
    const maxSession = 32768;

    const validSecret = value => typeof value === 'string' && value.length > 0 && !/[^!-~]/.test(value);
    const validID = value => validSecret(value) && value.length <= 256 &&
        value !== '.' && value !== '..' && !invalidID.test(value);

    let account;
    let token;
    let validationKey;
    let delivered = false;
    let navigated = false;
    let refreshedAt = 0;
    let refreshes = 0;

    // Отправляет готовую сессию в приложение. Playwright-мост возвращает
    // подтверждение, и если приложение отказалось (например, страница уже не
    // настройки), сессия будет отправлена снова на следующем тике.
    function post(serialized) {
        try {
            if (typeof bridge === 'function') {
                const answer = bridge(serialized);
                if (answer && typeof answer.then === 'function') {
                    answer.then(saved => { if (saved !== true) delivered = false; }).catch(() => {
                        delivered = false;
                    });
                }
                return true;
            }
            if (typeof bridge.postMessage === 'function') {
                bridge.postMessage(serialized);
                return true;
            }
        } catch (_) {
            // A closing window must not break the website.
            return false;
        }
        return false;
    }

    function deliver() {
        if (delivered || !validSecret(token)) return false;
        if (!validID(account) && !accountFromToken()) return false;
        const session = { version: 1, user_id: account, access_token: token };
        // The validation key is optional for ToTS, so a page that never sent it
        // still yields a usable session instead of saving nothing at all.
        if (validSecret(validationKey)) session.validation_key = validationKey;
        const serialized = JSON.stringify(session);
        if (serialized.length > maxSession) return false;
        delivered = post(serialized);
        return delivered;
    }

    // Токен ВБ Чата — JWT, поэтому идентификатор аккаунта можно взять из его
    // полезной нагрузки, даже если страница ещё не сделала ни одного запроса
    // к /api/platform/v2/users/<id>/….
    function tokenClaims() {
        try {
            const payload = token.split('.')[1];
            if (!payload) return null;
            const base64 = payload.replace(/-/g, '+').replace(/_/g, '/');
            const padded = base64 + '='.repeat((4 - (base64.length % 4)) % 4);
            const binary = atob(padded);
            const bytes = new Uint8Array(binary.length);
            for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
            return JSON.parse(new TextDecoder().decode(bytes));
        } catch (_) {
            return null;
        }
    }

    function accountFromToken() {
        if (validID(account)) return true;
        const claims = tokenClaims();
        if (!claims) return false;
        // Первый же подходящий по формату идентификатор: у разных версий
        // токена он лежит в разных полях (sub/uid/wbid/…).
        for (const key of ['sub', 'uid', 'userId', 'user_id', 'wbid', 'wbUserId', 'accountId', 'account_id']) {
            const value = claims[key];
            const text = typeof value === 'number' && Number.isSafeInteger(value) ? String(value) : value;
            if (validID(text)) {
                account = text;
                return true;
            }
        }
        return false;
    }

    function firstValue(source, keys) {
        for (const key of keys) {
            const value = source[key];
            if (typeof value === 'number' && Number.isSafeInteger(value) && value > 0) return String(value);
            if (validSecret(value)) return value;
        }
        return undefined;
    }

    function learnToken(body) {
        if (!body || typeof body !== 'object') return;
        // The endpoint has used both camelCase and snake_case spellings.
        const access = firstValue(body, ['accessToken', 'access_token', 'token']);
        const key = firstValue(body, ['validationKey', 'validation_key']);
        const user = firstValue(body, [
            'userId', 'user_id', 'wbid', 'wbUserId', 'accountId', 'account_id',
        ]);
        if (access) token = access;
        if (key) validationKey = key;
        if (user && validID(user)) account = user;
    }

    function learnRequest(request, headers, body) {
        if (request.token) {
            learnToken(body);
            return;
        }
        if (request.user) account = request.user;
        const authorization = headers.get('authorization');
        const bearer = authorization?.replace(/^Bearer\s+/i, '');
        if (!validSecret(bearer)) return;
        token = bearer;
        const key = headers.get('x-wbid-sdk-validation-key');
        if (validSecret(key)) validationKey = key;
    }

    function endpoint(value, method) {
        try {
            const url = new URL(value, document.baseURI);
            if (url.origin !== origin || url.username || url.password) return null;
            if (url.pathname === tokenPath) return { url, token: true };
            const match = accountPath.exec(url.pathname);
            const user = match ? decodeURIComponent(match[1]) : undefined;
            if (user !== undefined && !validID(user)) return null;
            if (user === undefined && (method || 'GET').toUpperCase() !== 'GET') return null;
            return { url, user };
        } catch (_) {
            return null;
        }
    }

    function onPrivacyPage() {
        try {
            return location.origin === origin &&
                location.pathname.replace(/\/+$/, '') === privacyPath;
        } catch (_) {
            return false;
        }
    }

    // A page that restored its session from cookies may never ask for a token
    // again, but the account API still needs one: ask for it ourselves.
    function refreshToken() {
        if (refreshes >= tokenAttempts) return;
        const now = Date.now();
        if (now - refreshedAt < tokenRetryMs) return;
        refreshedAt = now;
        refreshes += 1;
        try {
            // window.fetch, а не сохранённая ссылка: собственный запрос тоже
            // должен пройти через наблюдатель, иначе токен не запомнится.
            window.fetch(tokenPath, { credentials: 'include', cache: 'no-store' })
                .catch(() => {});
        } catch (_) {
            // Observation must never interfere with the website.
        }
    }

    function tick() {
        if (delivered) return;
        // Требование: на странице настроек конфиденциальности сессия
        // сохраняется сразу, без ручного импорта.
        if (onPrivacyPage()) {
            if (!deliver()) refreshToken();
            return;
        }
        // Сайт уже отдал токен — один раз переходим на страницу настроек,
        // как это делает десктопный помощник входа. Сессия при этом не
        // сохраняется: deliver() требует известный аккаунт, а его даёт запрос
        // самой страницы настроек, поэтому анонимный токен со страницы входа
        // ничего не сохранит.
        if (!navigated && validSecret(token)) {
            navigated = true;
            try {
                location.assign(origin + privacyPath);
            } catch (_) {}
            return;
        }
        // Пока токена нет, просим его тем же запросом, что и сам сайт.
        if (!validSecret(token)) refreshToken();
    }

    const fetch = window.fetch;
    window.fetch = function (input, options) {
        const response = fetch.apply(this, arguments);
        try {
            const request = endpoint(
                input instanceof Request ? input.url : input,
                options?.method || input?.method,
            );
            if (request) {
                const headers = new Headers(
                    options?.headers ?? (input instanceof Request ? input.headers : undefined),
                );
                response.then(async result => {
                    if (delivered || !result || result.status !== 200) return;
                    const body = request.token ? await result.clone().json() : undefined;
                    learnRequest(request, headers, body);
                }).catch(() => {});
            }
        } catch (_) {
            // Observation must never interfere with the website's own request.
        }
        return response;
    };

    const xhr = XMLHttpRequest.prototype;
    const open = xhr.open;
    const setHeader = xhr.setRequestHeader;
    const send = xhr.send;
    const requests = new WeakMap();
    xhr.open = function (method, url) {
        const result = open.apply(this, arguments);
        requests.delete(this);
        try {
            const request = endpoint(url, method);
            if (request) requests.set(this, { request, headers: new Headers() });
        } catch (_) {}
        return result;
    };
    xhr.setRequestHeader = function (name, value) {
        const result = setHeader.apply(this, arguments);
        try {
            if (/^(authorization|x-wbid-sdk-validation-key)$/i.test(name)) {
                requests.get(this)?.headers.append(name, value);
            }
        } catch (_) {}
        return result;
    };
    xhr.send = function () {
        const observed = requests.get(this);
        if (observed) {
            this.addEventListener('loadend', () => {
                const { request, headers } = observed;
                if (delivered || requests.get(this) !== observed || this.status !== 200) return;
                try {
                    const body = request.token
                        ? (this.responseType === 'json' ? this.response : JSON.parse(this.responseText))
                        : undefined;
                    learnRequest(request, headers, body);
                } catch (_) {}
            }, { once: true });
        }
        return send.apply(this, arguments);
    };

    // Хост (Android WebView, iOS WKWebView) раз в 3 секунды проверяет адрес и
    // забирает готовую сессию отсюда — это второй, независимый от моста путь.
    window.__laluneWbChat = {
        privacyPage: onPrivacyPage,
        session() {
            if (!validSecret(token)) return '';
            if (!validID(account) && !accountFromToken()) return '';
            const session = { version: 1, user_id: account, access_token: token };
            if (validSecret(validationKey)) session.validation_key = validationKey;
            return JSON.stringify(session);
        },
    };

    setInterval(tick, pollMs);
    setTimeout(tick, 0);
    if (bridge) tick();
})();
