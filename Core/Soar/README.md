# LaLune Soar

The wrapper uses the pinned [soar-rs](https://github.com/getlantern/soar-rs)
client and exposes a loopback-only SOCKS5 listener. Soar carries TCP streams;
SOCKS5 UDP ASSOCIATE is not supported. The remote Soar server enforces its own
destination and port rules.

```sh
cargo build --release --locked --manifest-path Core/Soar/Cargo.toml
lalune-soar --zone tunnel.example.org --pubkey BASE64 --resolver 192.0.2.53 --listen 127.0.0.1:1080
```

A `soar://` profile contains base64url-encoded UTF-8 JSON with `zone`,
`pubkey` (base64 Ed25519 public key) and `resolvers` (an array of IPs or
IP:port endpoints; enclose IPv6 in brackets when including a port).

A `dns://` subscription contains base64 or base64url-encoded UTF-8 JSON:
`{"sub_url":"https://example.org/sub.json","config":{…}}`. The `config`
value can also be a `soar://` profile string. Import/refresh starts a separate
SOCKS5 session for the GET; it does not create a TUN device, follow redirects,
or fall back to a direct request. HTTPS certificates are verified normally.

- Desktop: run the existing LaLune backend with the privileges needed for its
  platform TUN. Windows TUN also needs the app's Wintun driver.
- On Android the app creates a VpnService TUN and passes TCP to the local SOCKS
  listener. On iOS the packet bridge runs inside the native VPN extension
  and requires IPv4 resolvers; the separate subscription importer uses SOCKS only.
- OpenWrt on targets without native 64-bit atomics (including ramips) cannot
  start the tun2proxy bridge. The packaged Soar helper can still run SOCKS5 only.
- Soar is TCP-only; UDP traffic (including QUIC) is not transported.
