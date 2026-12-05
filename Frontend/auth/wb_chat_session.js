// SPDX-License-Identifier: Apache-2.0
(() => {
    'use strict';
    const origin = 'https://chat.wb.ru';
    if (window !== window.top || location.origin !== origin) return;

    const bridge = window.laluneWbSession || window.webkit?.messageHandlers?.laluneWbSession;
    if (!bridge) return;
    const tokenPath = '/oauth-bff/api/v1/token';
    const privacyPath = /^\/api\/platform\/v2\/users\/([^/]+)\/privacySettings$/;
    const invalidID = /[^A-Za-z0-9_.:-]/;
    const validSecret = value => typeof value === 'string' && value.length > 0 && !/[^!-~]/.test(value);
    let validation;
    let session;
    let delivered = false;

    function endpoint(value, method) {
        const url = new URL(value, document.baseURI);
        if (url.origin !== origin || url.username || url.password) return null;
        if (url.pathname === tokenPath) return { url, token: true };
        const match = method.toUpperCase() === 'GET' && privacyPath.exec(url.pathname);
        if (!match) return null;
        const user = decodeURIComponent(match[1]);
        if (!user || user.length > 256 || invalidID.test(user) || user === '.' || user === '..') return null;
        return { url, user };
    }

    function observe(request, headers, body) {
        if (delivered) return;
        if (request.token) {
            if (!validSecret(body?.accessToken) || !validSecret(body?.validationKey)) return;
            validation = { accessToken: body.accessToken, validationKey: body.validationKey };
        } else {
            const bearer = headers.get('authorization');
            if (!bearer?.startsWith('Bearer ') || !validSecret(bearer.slice(7))) return;
            session = {
                version: 1,
                user_id: request.user,
                access_token: bearer.slice(7),
                validation_key: headers.get('x-wbid-sdk-validation-key')
            };
        }
        if (!session) return;
        if (!session.validation_key && validation?.accessToken === session.access_token) {
            session.validation_key = validation.validationKey;
        }
        if (!validSecret(session.validation_key)) return;
        const serialized = JSON.stringify(session);
        if (serialized.length > 32768) return;
        bridge.postMessage(serialized);
        delivered = true;
        session = validation = undefined;
    }

    const fetch = window.fetch;
    window.fetch = function (input, options) {
        const response = fetch.apply(this, arguments);
        try {
            const request = endpoint(input instanceof Request ? input.url : input, options?.method || input?.method || 'GET');
            if (request) {
                const headers = new Headers(options?.headers ?? (input instanceof Request ? input.headers : undefined));
                response.then(async result => {
                    if (!result.ok || result.url !== request.url.href) return;
                    observe(request, headers, request.token ? await result.clone().json() : undefined);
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
        if (/^(authorization|x-wbid-sdk-validation-key)$/i.test(name)) {
            requests.get(this)?.headers.append(name, value);
        }
        return result;
    };
    xhr.send = function () {
        const observed = requests.get(this);
        if (observed) {
            this.addEventListener('loadend', () => {
                const { request, headers } = observed;
                if (requests.get(this) !== observed || this.status < 200 || this.status >= 300 ||
                    this.responseURL !== request.url.href) return;
                try {
                    const body = request.token
                        ? (this.responseType === 'json' ? this.response : JSON.parse(this.responseText))
                        : undefined;
                    observe(request, headers, body);
                } catch (_) {}
            }, { once: true });
        }
        return send.apply(this, arguments);
    };
    // The privacy screen makes the authenticated request used above.
    // Wait for signed-in navigation before leaving the login flow.
    const privacyPage = '/profile/privacySettings';
    if (location.pathname !== privacyPage && typeof MutationObserver === 'function') {
        let scheduled = false;
        const openPrivacy = () => {
            scheduled = false;
            if (delivered || location.pathname === privacyPage) {
                navigationObserver.disconnect();
                return;
            }
            const elements = document.querySelectorAll('a, button, [role="tab"], [role="button"], nav span');
            for (const element of elements) {
                if (element.textContent.trim() !== 'Все чаты' || !element.getClientRects().length) continue;
                navigationObserver.disconnect();
                const link = Array.from(document.querySelectorAll('a[href]')).find(anchor =>
                    anchor.origin === origin && anchor.pathname === privacyPage
                );
                if (link) link.click();
                else location.assign(origin + privacyPage);
                break;
            }
        };
        const navigationObserver = new MutationObserver(() => {
            if (scheduled) return;
            scheduled = true;
            setTimeout(openPrivacy, 150);
        });
        navigationObserver.observe(document, { childList: true, subtree: true, characterData: true });
        openPrivacy();
    }
})();
