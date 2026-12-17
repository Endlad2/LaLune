# Soar Android TUN bridge

Android's VpnService owns the system TUN and passes its descriptor via JNI.
This small wrapper duplicates the descriptor and connects the userspace TCP
stack from [tun2proxy](https://github.com/tun2proxy/tun2proxy) to the Soar SOCKS5
listener at 127.0.0.1. It does not configure the system, route these sockets
through the VPN, or spawn a helper process. Its separate cancellation token
shuts down the bridge when the VPN is stopped or Android detaches the TUN.

Soar has a TCP stream transport. This bridge answers address lookups with
virtual DNS addresses, then forwards TCP sessions by hostname; arbitrary UDP
(including QUIC) is not tunneled. Resolver sockets run under LaLune's UID,
outside the TUN, so VPN app allow-lists only work with other apps selected.
IP allow-list mode is not exposed for this bridge because it would conflict
with virtual DNS. Subscription import has its own short-lived SOCKS5 listener
and never starts this bridge or requests VPN permission.

See [LICENSE-tun2proxy](LICENSE-tun2proxy) for the upstream MIT license.
