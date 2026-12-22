# arch-update customizations — restoration guide

Customized `arch-update` (shipped by the **`cachy-update`** package,
`/usr/bin/arch-update`, libs in `/usr/share/arch-update/lib/`, root-owned).

## TL;DR for agents

If the spinner/icons are gone (usually after a `cachy-update` upgrade
overwrote `/usr/share/arch-update/lib/`):

1. Read this file fully first.
2. We keep **new upstream** and re-apply only the two customizations below
   (icons + spinner). Never wholesale-restore the `.bak` files over a newer
   upstream — that reverts upstream features.
3. Patch: `lib/common.sh` (6 icon lines) and `lib/list_packages.sh` (spinner).
4. Install patched files with `pkexec install -m 755 ...` (GUI approval
   prompt; `sudo` also works interactively).
5. Verify with `bash -n` + a real `arch-update --list` run (see Verify).
6. Copy the patched live files back over the `.bak` files in this repo,
   commit + push here.

## What happened (Dec 2026)

`cachy-update 4.5.1-1 → 4.7.0-1` (installed 2026-12-21 23:37) replaced all of
`/usr/share/arch-update/lib/` with stock upstream, deleting local
customizations that pacman doesn't know about: the spinner vanished and
message icons reverted to `==>`/`->`. The fix (commit `c6eef47`) re-applied
the customizations on top of 4.7.0 files. **Every future `cachy-update`
upgrade will do this again** — restore from this README + the `.bak` files.

Upstream changes in 4.7.0 that we deliberately **keep** (do not revert):
update checking refactored into `check_updates.sh` + statefiles
(`last_updates_check_{packages,aur,flatpak}`), `HighlightPackagesUpdates`
config option, `hide_cached_packages_list` in `packages_cache.sh`,
`tmpdir` moved to `$XDG_RUNTIME_DIR`, trailing `\n` in
kernel/orphan messages.

## Customization 1: message icons — `lib/common.sh`

Replace upstream prefixes with Nerd Font icons (exact strings):

| Function | Upstream | Custom |
|---|---|---|
| `main_msg` | `${blue}==>` | `${blue}[U+F02FD]` (󰋽) |
| `info_msg` | `${green}==>` | `${green}[U+F02FD]` (󰋽) |
| `ask_msg`, `ask_msg_array` | `${blue}->` | `${blue}[U+F128]` () |
| `warning_msg` | `${yellow}==>` | `${yellow}[U+EA6C]` () |
| `error_msg` | `${red}==>` | `${red}[U+EA87]` () |

Lines look like (icon inside the color span, rest unchanged):

```bash
echo -e "${blue}[󰋽]${color_off}${bold} ${msg}${color_off}"
```

The two `ask_*` functions both use `${blue}->${color_off}` — replace both.
Keep the new upstream `tmpdir="${XDG_RUNTIME_DIR:-/run/user/$UID}/${name}"`
line (the `.bak` has the older `/tmp` variant — do not restore that line).

## Customization 2: “hold the door!” spinner — `lib/list_packages.sh`

In the interactive list flow, while the update check runs, show an animated
spinner (`:: hold the door! winter is coming...` with a walking highlight
char, ending `:: Hold the door! Winter is coming... [✓]`).

- Full `spinner()` function text: in `lib/list_packages.sh.bak` in this
  repo, between the two `# ------------- cachy-update progress -------`
  marker comments. Copy it verbatim.
- Insert it immediately after the
  `info_msg "$(eval_gettext "Looking for updates...\n")"` line.
- Replace the single line `source "${libdir}/check_updates.sh"` with:

```bash
( source "${libdir}/check_updates.sh" ) &
check_updates_pid=$!
spinner "${check_updates_pid}"
wait "${check_updates_pid}"
```

Notes / invariants (re-verify if upstream changes again):
- The checker runs in a subshell, so shell vars it sets are lost — this is
  fine as of 4.7.0 because `list_packages.sh` reads results from the
  `last_updates_check_*` statefiles the checker writes. If a future version
  reads checker shell vars instead, adapt (e.g. background only the
  `checkupdates` call, as the pre-4.7 `.bak` did).
- Spinner hides cursor (`tput civis`) and restores it (`tput cnorm`).
- Do **not** put the spinner in `check_updates.sh` itself — that file is
  also sourced by the non-interactive check/tray path.

## NOT customized — do not restore these `.bak` files

`kernel_reboot.sh.bak`, `orphan_packages.sh.bak`, `packages_cache.sh.bak`
are outdated upstream snapshots kept only as reference. Their diffs vs live
are upstream improvements (trailing `\n`, `hide_cached_packages_list`,
wording). Leave live versions alone.

## Restore procedure

If upstream version is unchanged since the `.bak` files were made
(check `pacman -Q cachy-update` vs the version noted in git log):

```bash
pkexec sh -c 'install -m 755 /home/ar/sys_configs/arch-update/lib/common.sh.bak /usr/share/arch-update/lib/common.sh && install -m 755 /home/ar/sys_configs/arch-update/lib/list_packages.sh.bak /usr/share/arch-update/lib/list_packages.sh'
```

If upstream is newer: patch the *current* live files in a scratch dir
(e.g. `/tmp/opencode/archfix/`), following the two customizations above,
then install the patched copies the same way. Diff before installing —
only the intended hunks should differ.

### Alternative (not currently used): survive upgrades entirely

`/usr/bin/arch-update` honors `ARCH_UPDATE_LIBDIR`, else
`~/.local/share/arch-update/lib/` if it exists (checked before
`/usr/share`). Copying the whole lib dir there + customizing freezes that
upstream snapshot — pacman upgrades then have no effect until you refresh
the local copy and re-apply customizations. Pick this only if protecting
customizations matters more than tracking upstream.

## Verify

```bash
bash -n /usr/share/arch-update/lib/common.sh /usr/share/arch-update/lib/list_packages.sh
grep -c spinner /usr/share/arch-update/lib/list_packages.sh   # expect >= 2
```

Icon codepoint sanity check (main/info icon must be U+F02FD):

```bash
python3 -c "
import pathlib,re
t=pathlib.Path('/usr/share/arch-update/lib/common.sh').read_text().splitlines()
print([hex(ord(c)) for c in re.search(r'\[([^\]]+)\]',t[69]).group(1)])"
```

Then run `arch-update --list` in a terminal and expect: `[󰋽] Looking
for updates...`, animated `:: hold the door!...` frames, final
`:: Hold the door! Winter is coming... [✓]`, then the package list or
`No update available`. (The spinner passes through the fish prefix proxy
fine — redraws via `\r` are handled there.)

## After patching

```bash
cp /usr/share/arch-update/lib/common.sh  /home/ar/sys_configs/arch-update/lib/common.sh.bak
cp /usr/share/arch-update/lib/list_packages.sh /home/ar/sys_configs/arch-update/lib/list_packages.sh.bak
# commit + push in /home/ar/sys_configs
```
