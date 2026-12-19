#!/usr/bin/env bash
# Launch FreeLLMAPI and keep the stable AppImage symlink correct.
#
# The desktop build auto-updates by dropping a new FreeLLMAPI-<version>.AppImage
# in ~/Applications, deleting the old one, and launching the new build directly
# by its versioned path. That leaves the stable ~/Applications/FreeLLMAPI.AppImage
# symlink pointing at the deleted file, which breaks anything that uses the
# stable path (autostart, menu entry, wrappers).
#
# This launcher therefore ALWAYS resolves the newest AppImage and repairs the
# symlink FIRST, before the "already running" early-exit. That way it heals a
# dangling link even when the router is already up.

set -euo pipefail

APP_DIR="${HOME}/Applications"
LINK="${APP_DIR}/FreeLLMAPI.AppImage"
PING_URL="http://127.0.0.1:31415/api/ping"

# Newest AppImage by modification time.
newest="$(
    find "$APP_DIR" -maxdepth 1 -type f -name 'FreeLLMAPI-*.AppImage' \
        -printf '%T@ %p\n' 2>/dev/null \
    | sort -nr | head -n1 | cut -d' ' -f2-
)"

if [[ -z "${newest}" || ! -f "${newest}" ]]; then
    echo "FreeLLMAPI: no AppImage found in ${APP_DIR}" >&2
    exit 1
fi

# AppImages lose the executable bit after some updates/copies.
if [[ ! -x "${newest}" ]]; then
    chmod +x "${newest}" 2>/dev/null || true
fi

# Always point the stable path at the real file (repairs a broken symlink),
# even when the router is already serving requests.
if [[ "$(readlink -f "$LINK" 2>/dev/null || true)" != "$newest" ]]; then
    ln -sfn "$newest" "$LINK"
fi

# Already running? Nothing more to do.
if command -v curl >/dev/null 2>&1 && curl -sf -m 1 "$PING_URL" >/dev/null 2>&1; then
    exit 0
fi

exec "$newest" "$@"
