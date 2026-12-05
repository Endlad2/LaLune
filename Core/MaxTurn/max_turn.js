// SPDX-License-Identifier: Apache-2.0
//
// Runs inside the authenticated MAX page after the shim (max_shim.js) has
// opened the application socket: call token -> Calls session -> conversation
// for the bound group -> ICE/TURN assignment.
//
// `__GROUP__` is replaced with the JSON-encoded group id (for example
// "-123") before the script is evaluated. The result is returned as an object;
// the Go side validates it and never logs its fields.
(async () => {
  const group = __GROUP__;
  const apiKey = 'CNHIJPLGDIHBABABA';
  const fail = stage => ({ ok: false, stage });
  if (!window.__totsMax) return fail('shim');
  for (let i = 0; i < 40 && !window.__totsMax.ready(); i++) {
    await new Promise(done => setTimeout(done, 500));
  }
  if (!window.__totsMax.ready()) return fail('socket');
  let callToken;
  try {
    const answer = await window.__totsMax.request(158, {});
    callToken = answer && answer.payload && answer.payload.token;
  } catch (e) { return { ok: false, stage: 'call-token: ' + String(e).slice(0, 120) }; }
  if (!callToken) return fail('call-token: empty');
  const form = fields => new URLSearchParams(Object.assign({
    format: 'JSON', application_key: apiKey,
  }, fields)).toString();
  const post = async fields => {
    const response = await fetch('https://calls.okcdn.ru/fb.do', {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: form(fields),
    });
    return response.json();
  };
  let login;
  try {
    login = await post({
      method: 'auth.anonymLogin',
      session_data: JSON.stringify({
        auth_token: callToken, client_type: 'SDK_JS', client_version: '1.1',
        device_id: crypto.randomUUID(), version: 3,
      }),
    });
  } catch (e) { return fail('calls-login'); }
  const sessionKey = login && login.session_key;
  if (!sessionKey) return fail('calls-login');
  const conversationId = crypto.randomUUID();
  let started;
  try {
    started = await post({
      method: 'vchat.startConversation',
      conversationId, isVideo: 'false', protocolVersion: '5', session_key: sessionKey,
      payload: JSON.stringify({ is_video: false, chat_id: group }),
    });
  } catch (e) { return fail('call'); }
  let id = conversationId;
  if (started && typeof started.id === 'string' && started.id.length === 36) id = started.id;
  else if (started && typeof started.conversationId === 'string' && started.conversationId.length === 36) id = started.conversationId;
  try {
    await post({
      method: 'vchat.joinConversation', conversationId: id, isVideo: 'false',
      session_key: sessionKey, payload: JSON.stringify({ is_video: false }),
    });
  } catch (e) { /* the owner is already in the call */ }
  let ice;
  try {
    ice = await post({ method: 'vchat.getConversationParams', conversationId: id, session_key: sessionKey });
  } catch (e) { return fail('params'); }
  const turn = ice && (ice.turn_server || (ice.turn_servers || [])[0] || null);
  const stun = ice && (ice.stun_server || (ice.stun_servers || [])[0] || null);
  if (!turn) return fail('turn');
  const urls = Array.isArray(turn.urls) ? turn.urls : (typeof turn.urls === 'string' ? turn.urls.split(',') : []);
  return {
    ok: true,
    conversation_id: id,
    username: turn.username || turn.user || '',
    password: turn.credential || turn.password || '',
    urls: urls.map(url => String(url).trim()).filter(url => /^turns?:/i.test(url)),
    stun: stun ? (Array.isArray(stun.urls) ? stun.urls : [stun.urls]).filter(url => /^stuns?:/i.test(String(url))) : [],
  };
})()
