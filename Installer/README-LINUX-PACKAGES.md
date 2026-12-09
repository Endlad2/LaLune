# Native Linux packages

The main CI builds native x86-64 (Debian amd64) and AArch64 (Debian arm64) Flutter desktop applications, and publishes two DEB and two RPM packages. Install the matching architecture using `sudo apt install ./LaLune-linux-amd64.deb` (Ubuntu/Debian) or `sudo dnf install ./LaLune-linux-x86_64.rpm` (Fedora/RHEL-family). ARM64 equivalents use `arm64` and `aarch64`.

The application, backend, CSQTT, CSQTT 2.1.9, CSQTTR, RoVS, WDTToR, ToTS, MRTT, MDTT and VK/WB/MAX helpers are included. Installation does not download protocol cores. The launcher seeds the bundled cores and version markers into each user's existing ~/.la-lune directory on the first launch or package upgrade without deleting settings or configs. Standard OS dependencies are managed by apt/dnf; browser-based login may still require Chromium, and VPN connections require network access. The existing ZIP and OpenWrt builds remain available. 32-bit desktop builds are not offered.

CI checks ELF architecture, validates both package payloads, and exercises the local first-launch initialization with a temporary home. Actual desktop installation and live VPN connections should be tested on target distributions.
