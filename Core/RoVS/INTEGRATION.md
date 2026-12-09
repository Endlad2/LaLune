# RoVS integration

RoVS has its own protocol identifier, core, settings, and import handling. Desktop, Android and OpenWrt use the pinned 2026.12.09.05.16 release or exact source commit for OpenWrt. iOS requires the corrected upstream commit e32ec8b2a4567270d1dac73cf50d5e7ad83d131b; CI verifies the release digest and the new lifecycle ABI. An older archive must not be used.

Implemented in source: desktop, Android and bundled OpenWrt runtime; iOS bridge and lifecycle; VK Workspace, Auto VK and Auto API; platform settings and packaging. iOS external-hash ZIP mode is not exposed yet. Lean OpenWrt devices may require the separate RoVS core due to flash limits. Builds and actual VPN connections remain to be verified before merge.
