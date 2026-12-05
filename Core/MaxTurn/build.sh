#!/bin/sh
#
# Builds the LaLune MAX TURN helper for the host OS into Core/MaxTurn/dist/.
#
# The script is idempotent: every run rebuilds the binary and overwrites the
# previous one. Chromium is not bundled — the helper installs it through
# Playwright on first use (or with -install-browser).
#
# Usage:
#   ./build.sh
#   sh build.sh            # POSIX shell is enough
#   GO_BIN=/path/to/go ./build.sh
#
# The script is deliberately POSIX-compatible: CI runs it as `sh build.sh`,
# where bash-only options such as `pipefail` would abort immediately.
set -eu

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
DIST_DIR="${SCRIPT_DIR}/dist"
GO_BIN="${GO_BIN:-go}"

if ! command -v "${GO_BIN}" >/dev/null 2>&1; then
  echo "[build] go not found: install Go 1.22+ or set GO_BIN to the toolchain binary" >&2
  exit 1
fi
GO_BIN="$(command -v "${GO_BIN}")"

BINARY="lalune-max-turn"
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN* | Windows_NT) BINARY="${BINARY}.exe" ;;
esac

mkdir -p "${DIST_DIR}"
OUT="${DIST_DIR}/${BINARY}"

echo "[build] $("${GO_BIN}" version)"
echo "[build] host $(uname -s)/$(uname -m) -> dist/${BINARY}"

(
  cd "${SCRIPT_DIR}"
  CGO_ENABLED=0 "${GO_BIN}" build -trimpath -ldflags "-s -w" -o "${OUT}" .
)

chmod +x "${OUT}" 2>/dev/null || true

printf '[build] %s: %s bytes\n' "${OUT}" "$(wc -c <"${OUT}" | tr -d '[:space:]')"
echo "[build] Chromium is not bundled; the helper installs it via Playwright."
