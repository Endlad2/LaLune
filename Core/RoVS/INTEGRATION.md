# RoVS integration (WIP)
Pinned upstream: 2026.12.09.05.16 / 8b0e5f579df21e485495f81c9ca26693420addd1.
This commit stages verified Windows, Linux, Android, macOS and iOS assets and
the OpenWrt source build. It does NOT enable RoVS as a working protocol.
Do not merge until the runtime registry, separate settings, config imports,
process lifecycle, routing, logs, updates and iOS FFI linkage are implemented
and tested. The CLI uses ROVS_PASSWORD rather than the CSQTTR variable; options
and FFI must be reviewed individually. Existing protocols remain registered.
