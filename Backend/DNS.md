# Per-profile DNS

LaLune stores the selected resolver with the profile ID. Save a change, then reconnect.
Existing profiles that have not saved a DNS choice keep their previous tunnel-supplied resolver.

## Defaults

| Transport | Server |
| --- | --- |
| DNS (unencrypted) | [Yandex Basic](https://dns.yandex.com/): `77.88.8.8` |
| DoT | [Google Public DNS](https://developers.google.com/speed/public-dns/docs/dns-over-tls): `tls://dns.google` |
| DoH | [Cloudflare](https://developers.cloudflare.com/1.1.1.1/infrastructure/network-operators/): `https://cloudflare-dns.com/dns-query` |
| DoQ | [AdGuard Unfiltered](https://adguard-dns.io/en/public-dns.html): `quic://unfiltered.adguard-dns.com` |

Auto tries enabled servers in order: DoQ, DoH, DoT, and finally nonencrypted DNS.
A real startup lookup must succeed. Disable ordinary DNS in the Auto list if a
cleartext fallback is unacceptable. Selecting one encrypted type never silently
falls back to cleartext. After startup, failures return SERVFAIL rather than
downgrading. For a custom encrypted URL append `|IPv4` to specify bootstrap
without doing a regular hostname lookup before the VPN starts.

## System integration

- The Rust resolver uses UDP and TCP on IPv4 loopback `127.0.0.1:15353` by default.
- On supported Windows, Linux and macOS TUN paths, the backend starts the Rust
  resolver and a session-scoped loopback-only UDP/TCP adapter on standard port
  53: operating-system resolver settings accept an address, not a port. A busy
  port is an explicit connection error, not a silent fallback. The adapter is
  stopped with the tunnel. A pure SOCKS5 profile does not change OS DNS.
- On Android the VPN advertises a virtual IPv4 DNS address; its UDP queries
  are intercepted and sent to `127.0.0.1:15353` without requiring a privileged
  listener. The Android app's encrypted upstream traffic uses its ordinary
  egress (it does not loop into this VPN). DNS-over-TCP from Android clients
  is not bridged yet; unsupported packets to the virtual address are dropped.
  Soar, Jorey and custom IP split routes are not supported by this bridge.
- Capabilities advertised by each backend control what the app allows. Raw
  packet tunnels on iOS and supported OpenWrt paths provide plain IPv4 DNS only.
  On OpenWrt this controls the backend's resolver setting; it does not rewrite
  separate dnsmasq rules for LAN clients.
- Routing is separate: setting DNS does not force apps that use their own
  DoH clients, and an OS-managed VPN policy can impose additional rules.
