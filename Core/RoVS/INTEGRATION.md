# RoVS integration

RoVS has its own protocol identifier, core, settings, and import handling. Desktop, Android, iOS, and OpenWrt use the pinned `Core/RoVS/release.json` release (tag `2026.12.24.13.50.49`, commit `3595de7483463b8bb47e90e4eeca8b8475d6f562`); CI verifies every asset's size and SHA-256. The macOS packet-core fd patch and the corrected iOS lifecycle core are part of that release. An older archive must not be used.

Implemented in source: desktop, Android and bundled OpenWrt runtime; iOS bridge and lifecycle; VK Workspace, Auto VK and Auto API; platform settings and packaging. iOS external-hash ZIP mode is not exposed yet. Lean OpenWrt devices may require the separate RoVS core due to flash limits. The main PR build and isolated Apple build passed before merging; actual VPN connections on each platform remain unverified. Main pushes build both workflows; Apple artifacts are attached only to the matching commit's release.
