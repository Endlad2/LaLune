(() => {
  if (window.__totsMax) return;
  const Native = window.WebSocket;
  const state = { socket: null, seq: 40000, pending: new Map() };

  // ── MessagePack (only what the MAX application frames need) ──────────────
  function decode(buf, start) {
    let pos = start;
    const take = n => { const s = buf.subarray(pos, pos + n); pos += n; return s; };
    const u8 = () => buf[pos++];
    const read = () => {
      const b = u8();
      if (b <= 0x7f) return b;
      if (b >= 0xe0 && b <= 0xff) return b - 0x100;
      if (b >= 0xa0 && b <= 0xbf) { const n = b & 0x1f; return utf8(take(n)); }
      if (b >= 0x90 && b <= 0x9f) { const n = b & 0x0f; const a = []; for (let i = 0; i < n; i++) a.push(read()); return a; }
      if (b >= 0x80 && b <= 0x8f) { const n = b & 0x0f; const m = {}; for (let i = 0; i < n; i++) { const k = read(); m[String(k)] = read(); } return m; }
      switch (b) {
        case 0xc0: return null;
        case 0xc2: return false;
        case 0xc3: return true;
        case 0xcc: return u8();
        case 0xcd: { const v = (buf[pos] << 8) | buf[pos + 1]; pos += 2; return v; }
        case 0xce: { const v = (buf[pos] << 24 | buf[pos + 1] << 16 | buf[pos + 2] << 8 | buf[pos + 3]) >>> 0; pos += 4; return v; }
        case 0xcf: case 0xd3: { let v = 0; for (let i = 0; i < 8; i++) v = v * 256 + buf[pos + i]; pos += 8; return v; }
        case 0xd0: { const v = u8(); return v > 127 ? v - 256 : v; }
        case 0xd1: { const v = (buf[pos] << 8) | buf[pos + 1]; pos += 2; return v > 32767 ? v - 65536 : v; }
        case 0xd2: { const v = (buf[pos] << 24 | buf[pos + 1] << 16 | buf[pos + 2] << 8 | buf[pos + 3]); pos += 4; return v; }
        case 0xca: { const v = new DataView(buf.buffer, buf.byteOffset + pos, 4).getFloat32(0); pos += 4; return v; }
        case 0xcb: { const v = new DataView(buf.buffer, buf.byteOffset + pos, 8).getFloat64(0); pos += 8; return v; }
        case 0xd9: { const n = u8(); return utf8(take(n)); }
        case 0xda: { const n = (buf[pos] << 8) | buf[pos + 1]; pos += 2; return utf8(take(n)); }
        case 0xdb: { const n = (buf[pos] << 24 | buf[pos + 1] << 16 | buf[pos + 2] << 8 | buf[pos + 3]) >>> 0; pos += 4; return utf8(take(n)); }
        case 0xc4: { const n = u8(); return take(n).slice(); }
        case 0xc5: { const n = (buf[pos] << 8) | buf[pos + 1]; pos += 2; return take(n).slice(); }
        case 0xc6: { const n = (buf[pos] << 24 | buf[pos + 1] << 16 | buf[pos + 2] << 8 | buf[pos + 3]) >>> 0; pos += 4; return take(n).slice(); }
        case 0xdc: { const n = (buf[pos] << 8) | buf[pos + 1]; pos += 2; const a = []; for (let i = 0; i < n; i++) a.push(read()); return a; }
        case 0xdd: { const n = (buf[pos] << 24 | buf[pos + 1] << 16 | buf[pos + 2] << 8 | buf[pos + 3]) >>> 0; pos += 4; const a = []; for (let i = 0; i < n; i++) a.push(read()); return a; }
        case 0xde: { const n = (buf[pos] << 8) | buf[pos + 1]; pos += 2; const m = {}; for (let i = 0; i < n; i++) { const k = read(); m[String(k)] = read(); } return m; }
        case 0xdf: { const n = (buf[pos] << 24 | buf[pos + 1] << 16 | buf[pos + 2] << 8 | buf[pos + 3]) >>> 0; pos += 4; const m = {}; for (let i = 0; i < n; i++) { const k = read(); m[String(k)] = read(); } return m; }
        case 0xd4: case 0xd5: case 0xd6: case 0xd7: case 0xd8: {
          const size = 1 << (b - 0xd4); u8(); return utf8(take(size));
        }
        case 0xc7: { const n = u8(); u8(); return utf8(take(n)); }
        case 0xc8: { const n = (buf[pos] << 8) | buf[pos + 1]; pos += 2; u8(); return utf8(take(n)); }
        case 0xc9: { const n = (buf[pos] << 24 | buf[pos + 1] << 16 | buf[pos + 2] << 8 | buf[pos + 3]) >>> 0; pos += 4; u8(); return utf8(take(n)); }
        default: throw new Error('msgpack ' + b);
      }
    };
    return read();
  }
  const utf8 = bytes => new TextDecoder('utf-8').decode(bytes);

  // LZ4 block decompression (the header flag is a size hint, the body is a block).
  function lz4(src) {
    const out = [];
    let i = 0;
    while (i < src.length) {
      const token = src[i++];
      let literals = token >> 4;
      if (literals === 15) { let b; do { b = src[i++]; literals += b; } while (b === 255); }
      for (let k = 0; k < literals; k++) out.push(src[i++]);
      if (i >= src.length) break;
      const offset = src[i++] | (src[i++] << 8);
      let matchLength = (token & 15) + 4;
      if ((token & 15) === 15) { let b; do { b = src[i++]; matchLength += b; } while (b === 255); }
      const start = out.length - offset;
      if (start < 0) throw new Error('lz4 offset');
      for (let k = 0; k < matchLength; k++) out.push(out[start + k]);
    }
    return Uint8Array.from(out);
  }

  // Encode just an empty map / small flat objects.
  function encode(value) {
    if (value === null || value === undefined) return [0xc0];
    if (typeof value === 'boolean') return [value ? 0xc3 : 0xc2];
    if (typeof value === 'number') {
      if (Number.isInteger(value) && value >= 0 && value < 128) return [value];
      if (Number.isInteger(value) && value < 0 && value >= -32) return [value & 0xff];
      if (Number.isInteger(value) && value >= 0 && value <= 0xffff) return [0xcd, value >> 8, value & 0xff];
      const out = [0xd3];
      const big = BigInt(Math.round(value));
      for (let shift = 56n; shift >= 0n; shift -= 8n) out.push(Number((big >> shift) & 0xffn));
      return out;
    }
    if (typeof value === 'string') {
      const bytes = new TextEncoder().encode(value);
      if (bytes.length < 32) return [0xa0 | bytes.length, ...bytes];
      return [0xd9, bytes.length, ...bytes];
    }
    if (Array.isArray(value)) return [0x90 | value.length, ...value.flatMap(encode)];
    const keys = Object.keys(value);
    const out = [0x80 | keys.length];
    for (const key of keys) { out.push(...encode(key), ...encode(value[key])); }
    return out;
  }

  function onFrame(event) {
    let data = event.data;
    if (!(data instanceof ArrayBuffer)) return;
    const frame = new Uint8Array(data);
    if (frame.length < 10 || frame[0] !== 10) return;
    const seq = (frame[2] << 8) | frame[3];
    const waiter = state.pending.get(seq);
    if (!waiter) return;
    state.pending.delete(seq);
    const cmd = frame[1];
    const opcode = (frame[4] << 8) | frame[5];
    const flag = frame[6];
    let length = (frame[7] << 16) | (frame[8] << 8) | frame[9];
    let body = frame.subarray(10, 10 + length);
    try {
      if (flag === 0xff || flag === 0x0a) body = lz4(body);
      else if (flag !== 0) body = lz4(body);
      const payload = body.length ? decode(new Uint8Array(body), 0) : {};
      if (cmd === 1) waiter.resolve({ opcode, payload });
      else if (cmd === 3) waiter.reject('refused: ' + JSON.stringify(payload && payload.error || opcode));
      else waiter.resolve({ opcode, payload: {} });
    } catch (e) { waiter.reject('decode: ' + e.message); }
  }

  function Wrapped(url, protocols) {
    const ws = protocols === undefined ? new Native(url) : new Native(url, protocols);
    if (String(url).indexOf('oneme.ru') >= 0) {
      state.socket = ws;
      ws.addEventListener('message', onFrame);
      ws.addEventListener('close', () => {
        if (state.socket === ws) state.socket = null;
        for (const waiter of state.pending.values()) waiter.reject('socket closed');
        state.pending.clear();
      });
    }
    return ws;
  }
  Wrapped.prototype = Native.prototype;
  Wrapped.CONNECTING = 0; Wrapped.OPEN = 1; Wrapped.CLOSING = 2; Wrapped.CLOSED = 3;
  window.WebSocket = Wrapped;

  window.__totsMax = {
    state,
    ready: () => !!state.socket && state.socket.readyState === 1,
    request: (opcode, payload) => new Promise((resolve, reject) => {
      const ws = state.socket;
      if (!ws || ws.readyState !== 1) { reject('socket is not open'); return; }
      const seq = state.seq++;
      const body = encode(payload || {});
      const frame = [10, 0, (seq >> 8) & 0xff, seq & 0xff, (opcode >> 8) & 0xff, opcode & 0xff,
        (body.length >> 24) & 0xff, (body.length >> 16) & 0xff, (body.length >> 8) & 0xff, body.length & 0xff,
        ...body];
      state.pending.set(seq, { resolve, reject });
      setTimeout(() => { if (state.pending.delete(seq)) reject('opcode ' + opcode + ' timed out'); }, 20000);
      ws.send(Uint8Array.from(frame));
    }),
  };
})();
