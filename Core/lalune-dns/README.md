# LaLune local DNS

`cargo run --locked -- --mode auto --port 15353`

Binds UDP and TCP on IPv4 loopback only. The default is 15353 on all platforms. An explicit `--port` overrides it. This process neither rewrites your system DNS nor routes networking outside the VPN by itself. The application must apply the socket/routing policy appropriate for its platform.

The ready line is printed only once the selected upstream has returned a real A answer for the configured probe name and both local sockets are listening. Auto probes DoQ → DoH → DoT → cleartext UDP/TCP DNS, in that order. Auto can therefore send the probe and subsequent DNS traffic in cleartext if all encrypted candidates fail; use a fixed encrypted mode to prohibit downgrade. Selection happens on startup; query failures after startup result in SERVFAIL rather than an unannounced downgrade. No HTTP redirects, proxies, or system DNS bootstrap are used. Standard WebPKI roots authenticate encrypted upstreams.

Override endpoints using `--doq IP[:port],tls-name`, `--doh IP[:port],tls-name[,/dns-query]`, `--dot IP[:port],tls-name`, `--dns IP[:port]`. IPv6 upstream addresses with a port must be bracketed. The local resolver only listens on IPv4. No DNS caching or independent DNSSEC validation is performed. EDNS UDP responses are capped at 4096 bytes; clients can retry truncated replies over TCP.

Pass `off` to an endpoint flag to disable that upstream explicitly; with all upstreams disabled startup fails.
