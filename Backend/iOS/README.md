# LaLune iOS: native packet tunnel

Flutter uses the local HTTP control API in the app. The app creates and starts
its own `NETunnelProviderManager`. The app and its embedded
`LaLuneTunnel.appex` are separate processes: iOS keeps the packet tunnel
independent from the Flutter UI when the screen locks. No companion app,
microphone permission, or background audio is used. A system or network
failure can still stop the tunnel; a lock/unlock device test is required.

The provider handles CSQTT, CSQTTR and RoVS by linking the same native cores and
sharing raw IPv4 packets with their loopback bridge. Soar uses its local SOCKS
listener and a TUN adapter inside the extension. Soar subscription *import* uses
a separate temporary listener in the app and does not change the active VPN.

The control app keeps only the extension identity in system VPN preferences;
credentials are passed to the provider when Start is requested. Consequently
a process restart initiated by iOS with no start request does not automatically
restore the relay credentials. Open LaLune and connect again in that case.

Routing for CSQTT/CSQTTR/RoVS supports IPv4/CIDR inclusion and exclusion,
with local/transport bypasses. The raw extension cannot safely support
arbitrary domain rules. Soar uses virtual DNS and rejects custom split
routing rather than silently ignoring any rule. IPv6 is captured and not
forwarded by these IPv4-only bridges.

## Device verification

1. Use a correctly signed build. Confirm a fresh install launches, grants VPN
   configuration permission and shows the iOS VPN status after connecting.
2. Check traffic through the selected endpoint. Test both IPv4/CIDR modes
   against controlled endpoints and verify DNS/IPv6 behavior.
3. Lock the iPhone for several minutes. Verify new traffic after wake, then
   repeat when switching between Wi-Fi and cellular. Log any system extension
   termination separately from an app crash.
4. Test disconnect/reconnect, re-open LaLune without restarting the active
   provider, and try a deliberately invalid profile to verify clean failure.
