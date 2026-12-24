# qBittorrent notifications — finished-only popups

Goal: show a desktop popup **only when a download finishes**; never show
qBittorrent's `I/O Error` popups for files deleted after completion (files are
removed on purpose right after finishing to avoid seeding).

## How it works

qBittorrent 5.3 has no "errors off / finished on" toggle — its notification
master switch is all-or-nothing, and Plasma's per-app setting can only block
or allow the whole app. So:

1. **Disable qBittorrent's built-in desktop notifications completely** →
   silences I/O errors, warnings, "torrent added", and its finished popup.
2. **Use qBittorrent's native "Run external program on torrent finished" hook**
   to run `~/.local/bin/qbittorrent-finished-notify %N %Z` (`%N` = torrent
   name, `%Z` = torrent size in bytes). The wrapper calls `notify-send` with
   app name `qBittorrent` + `desktop-entry` hint
   `org.qbittorrent.qBittorrent`, so Plasma uses the qBittorrent rule/icon and
   shows a clean header (`qBittorrent`), title `Download finished`, body
   `<torrent name>` + `Size: <formatted size>`.
   - Uses **critical urgency** so the popup is visible over a fullscreen video
     (mpv movie); normal urgency is hidden by fullscreen Do Not Disturb / the
     normal notification window role.
   - Plasma keeps critical notifications on screen indefinitely, so the
     wrapper closes that specific notification via D-Bus `CloseNotification`
     after **5 seconds** (same 4–5s visible duration as a normal popup).
3. **Plasma per-app popups enabled** for `org.qbittorrent.qBittorrent`
   (`ShowPopups=true`, `ShowPopupsInDndMode=true`).

Everything lives in the home directory (`~/.config`, `~/.local/bin`), **not**
in `/usr` — pacman/CachyOS updates (or qBittorrent package upgrades) do not
overwrite it. Do **not** re-enable qBittorrent's built-in notifications in its
Preferences/GUI: that brings the I/O-error popups back (and duplicates the
finished popup).

No email notifications: no `MailNotification` keys exist in `qBittorrent.conf`
(email stays off).

## Files

- Wrapper: `local/bin/qbittorrent-finished-notify` in this repo → install to
  `~/.local/bin/qbittorrent-finished-notify` (`chmod +x`).
- qBittorrent config: `~/.config/qBittorrent/qBittorrent.conf` (edit while
  qBittorrent is **closed**, otherwise it overwrites on exit).
- Plasma: `~/.config/plasmanotifyrc` + plasmashell restart.

### qBittorrent config keys (exact sections matter!)

```ini
[Application]
GUI\Notifications\TorrentAdded=false

[GUI]
Notifications\Enabled=false

[AutoRun]
enabled=true
program=/home/ar/.local/bin/qbittorrent-finished-notify %N %Z
```

Pitfalls found while implementing (qBittorrent 5.3.1):

- `Notifications\Enabled` **must be under `[GUI]`** (key
  `GUI/Notifications/Enabled`). Putting `GUI\Notifications\Enabled` under
  `[Application]` is ignored — qBittorrent kept sending `I/O Error` Notify
  calls in testing.
- `TorrentAdded` is a different key, under `[Application]` as
  `GUI\Notifications\TorrentAdded=false`.
- `[AutoRun]` `enabled` / `program` is the **run on torrent finished** hook.
  qBittorrent strips quotes around placeholders when it rewrites the config;
  leaving `program=... %N %Z` is correct. qBittorrent splits the command first
  and only then substitutes placeholders (`Application::runExternalProgram`),
  so torrent names with spaces stay a single argument. `%Z` is torrent size in
  bytes; the wrapper converts it to KiB/MiB/GiB. No shell is involved — do not
  add shell syntax to the program line.
- Keep the rest of `qBittorrent.conf` as-is (it holds many UI/path keys).

### Plasma config (`~/.config/plasmanotifyrc`)

```ini
[Applications][org.qbittorrent.qBittorrent]
Seen=true
ShowBadges=false
ShowInHistory=false
ShowPopups=true
ShowPopupsInDndMode=true
```

## Restore / apply

```bash
# 1. wrapper
install -Dm755 /home/ar/sys_configs/local/bin/qbittorrent-finished-notify \
  ~/.local/bin/qbittorrent-finished-notify

# 2. quit qBittorrent gracefully, then edit ~/.config/qBittorrent/qBittorrent.conf
#    (add the [GUI]/[AutoRun] keys and [Application] TorrentAdded key above),
#    then relaunch:
setsid -f /usr/bin/qbittorrent >/dev/null 2>&1

# 3. Plasma popup setting
kwriteconfig6 --file plasmanotifyrc \
  --group Applications --group org.qbittorrent.qBittorrent \
  --key ShowPopups true
kwriteconfig6 --file plasmanotifyrc \
  --group Applications --group org.qbittorrent.qBittorrent \
  --key ShowPopupsInDndMode true
systemctl --user restart plasma-plasmashell.service
```

## Verify

```bash
bash -n ~/.local/bin/qbittorrent-finished-notify
# popup appears for 5s (even over fullscreen mpv) and includes size
~/.local/bin/qbittorrent-finished-notify "Test.Torrent.2026" 1610612736

awk '/^\[GUI\]/{f=1} f&&/^\[/&&!/\[GUI\]/{f=0} f&&/Notifications/{print}' \
  ~/.config/qBittorrent/qBittorrent.conf                        # Notifications\Enabled=false
grep -A3 '^\[AutoRun\]' ~/.config/qBittorrent/qBittorrent.conf  # enabled=true, program=... %N %Z
```

Expected runtime behaviour (verified 2026-12-25):

- **Finished download**: qBittorrent log shows
  `(N) ... Running external program. Torrent: "...". Command: .../qbittorrent-finished-notify <name> <bytes>`;
  wrapper sends D-Bus `Notify` with app name `qBittorrent`, summary
  `Download finished`, body `<name>\nSize: <1.5 GiB>`, desktop-entry hint
  `org.qbittorrent.qBittorrent`, critical urgency; popup shows cleanly over
  fullscreen video without the raw `org.qbittorrent...` header.
  D-Bus `NotificationClosed` arrives ~5s after `Notify` (verified: 5.10s).
- **I/O error**: e.g. log shows
  `(W) ... File error alert. ... Reason: "... file_open ... Permission denied"`
  or `partfile_read ... the specified piece has not been written to the part file`,
  but **no** `org.freedesktop.Notifications.Notify` is sent (tested with an
  isolated qBittorrent profile, tiny torrent, read-only save dir, and
  `dbus-monitor` watching for 20s → 0 Notify calls).

- Why critical + explicit close: Plasma treats critical notifications as
  sticky (`timeout=0`), so without the wrapper's `CloseNotification` call it
  would stay until dismissed. Critical urgency is what makes the popup appear
  above fullscreen mpv; normal urgency was not visible during fullscreen
  playback even with the qBittorrent app rule/whitelist. Do not remove the
  background close in the wrapper.

Manual check of the notification bus while an erroring torrent loops:

```bash
timeout 15 dbus-monitor --session \
  "type='method_call',interface='org.freedesktop.Notifications',member='Notify'"
# should show nothing for I/O errors; a finished torrent shows "Download finished" / "<name>"
```

Note: the intentionally-kept symlink under
`/home/rand0m/sub-torrent/The.Further.Mis-Adventures.Of.Cliff.Booth.2026` is
unrelated user-managed state — leave it alone.
