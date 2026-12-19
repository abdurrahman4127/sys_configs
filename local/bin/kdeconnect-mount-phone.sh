#!/usr/bin/env bash
# Mount the paired Android phone's storage via KDE Connect (sshfs).
# Runs after the graphical session is up; retries while the phone,
# Wi-Fi and kdeconnectd come up (previously raced the display at login
# and kdeconnectd crashed before it could mount).
set -u
DEVICE_ID="1af005bcf01043218ef3872694266175"
MOUNT_POINT="/run/user/1000/${DEVICE_ID}"
TARGET="${MOUNT_POINT}/storage/emulated/0"

for attempt in $(seq 1 30); do
    if [ -d "$TARGET" ]; then
        exit 0
    fi
    if kdeconnect-cli -a 2>/dev/null | grep -q "$DEVICE_ID"; then
        kdeconnect-cli -d "$DEVICE_ID" --mount >/dev/null 2>&1 || true
        sleep 5
        if [ -d "$TARGET" ]; then
            exit 0
        fi
    fi
    sleep 5
done

# Phone unreachable this time: leave unmounted, a later login/session retries.
exit 0
