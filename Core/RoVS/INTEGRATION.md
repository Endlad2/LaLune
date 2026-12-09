# RoVS integration (WIP)
Pinned upstream: 2026.12.09.05.16 / 8b0e5f579df21e485495f81c9ca26693420addd1.

Staged verified Windows, Linux, Android, macOS and iOS assets and OpenWrt
source builds. Desktop protocol registry, core management, URI parsing,
isolated settings, and Flutter desktop VK Workspace selection are implemented
in source. Desktop and Flutter tests are added but not yet verified.

Do not merge until builds and runtime tests pass. Android/OpenWrt runtime
registration and iOS FFI integration remain incomplete. iOS upstream
rovs_stop() does not cancel the running core and rovs_status() returns a
constant; the current static library also rejects Auto-JS. Those issues must
be resolved before iOS is enabled. RoVS is currently selectable in the
desktop UI only; router support still needs validation.
