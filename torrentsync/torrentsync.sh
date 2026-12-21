#!/usr/bin/env bash

set -u

# Fixed source directories
# Only sub-torrent is linked now (partitions merged): each torrent folder
# inside /home/rand0m/sub-torrent gets its own link in /home/ar/torrents.
# Other rand0m top-level dirs (books2read, research) are not torrents and
# must not be linked into the target.
sources=(
    "/home/rand0m/sub-torrent"
)

# Fixed target directory
target="/home/ar/torrents"

interval=300
assume_yes=0
watch=0
strict=1
stop=0
lock_file="${XDG_RUNTIME_DIR:-/tmp}/torrentsync.lock"
missing_reported="__UNSET__"

script_path="$(realpath -m "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")"
script_dir="$(dirname "$script_path")"
log_file="$script_dir/torrentsync.log"
notify_cooldown=300
last_notify_epoch=0

inotifywait_bin="$(command -v inotifywait 2>/dev/null || true)"
if [[ -z "$inotifywait_bin" && -x "$HOME/.local/bin/inotifywait" ]]; then
    inotifywait_bin="$HOME/.local/bin/inotifywait"
fi

usage() {
    cat <<'EOF'
Usage: torrentsync.sh [options]

  -y, --yes            Do not prompt for confirmation
  -w, --watch          Watch sources and sync on changes (no prompt)
      --interval N     Fallback reconciliation interval in watch mode (seconds, default 300)
  -h, --help           Show this help

Without --watch, syncs once (prompting unless --yes is given).
Only warnings/errors are appended to torrentsync.log next to this script
(routine events go to stdout/journal only); warnings/errors also raise a
desktop notification (throttled to one per 5 minutes).
EOF
}

_log() {
    local level=$1 msg=$2 ts size
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    # The log file is for warnings/errors only; INFO still goes to stdout/journal.
    if [[ "$level" == "WARN" || "$level" == "ERROR" ]]; then
        if [[ -f "$log_file" ]]; then
            size="$(stat -c%s "$log_file" 2>/dev/null || echo 0)"
            if (( size > 1048576 )); then
                mv -f "$log_file" "$log_file.1" 2>/dev/null || true
            fi
        fi
        printf '[%s] %-5s %s\n' "$ts" "$level" "$msg" >>"$log_file" 2>/dev/null || true
    fi
    printf '%s\n' "$msg"
}

log_event() {
    _log "INFO" "$1"
}

_notify() {
    local now
    command -v notify-send >/dev/null 2>&1 || return 0
    [[ -n "${DISPLAY:-}" || -n "${WAYLAND_DISPLAY:-}" || -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]] || return 0
    now="$(date +%s)"
    (( now - last_notify_epoch < notify_cooldown )) && return 0
    last_notify_epoch=$now
    notify-send -a TorrentSync -u normal "TorrentSync warning — check the log" \
        "$1 Log: $log_file" >/dev/null 2>&1 || true
}

log_warn() {
    _log "WARN" "$1"
    _notify "$1"
}

log_error() {
    _log "ERROR" "$1"
    _notify "$1"
}

canonical_path() {
    local p=$1
    [[ $p == /* ]] || p="$PWD/$p"
    realpath -m "$p" 2>/dev/null || printf '%s\n' "$p"
}

link_target_canonical() {
    local raw
    raw="$(readlink "$1" 2>/dev/null)" || return 1
    if [[ $raw == /* ]]; then
        canonical_path "$raw"
    else
        canonical_path "$(dirname "$1")/$raw"
    fi
}

# True if $1 (or a parent below /home) is an exact mountpoint.
# Conservative: a plain directory directly under /home counts as not mounted,
# so dangling links are never pruned just because a disk was unplugged.
is_mounted_source() {
    local mp=$1
    while [[ $mp != "/home" && $mp != "/" && $mp != "." ]]; do
        if [[ "$(findmnt -no TARGET "$mp" 2>/dev/null)" == "$mp" ]]; then
            return 0
        fi
        mp="$(dirname "$mp")"
    done
    return 1
}

source_present() {
    [[ -d "$1" ]] && is_mounted_source "$1"
}

source_canons=()
for src in "${sources[@]}"; do
    source_canons+=("$(canonical_path "$src")")
done

# True if canonical path $1 is a direct child of one of the sources.
is_direct_child_of_source() {
    local canon=$1 sc
    for sc in "${source_canons[@]}"; do
        [[ "$(dirname "$canon")" == "$sc" ]] && return 0
    done
    return 1
}

lock_acquire() {
    exec 9>"$lock_file" || return 1
    if ! flock -n 9; then
        exec 9>&-
        return 1
    fi
}

lock_release() {
    flock -u 9 2>/dev/null || true
    exec 9>&- || true
}

# sync_once <quiet>
sync_once() {
    local quiet=$1
    local linked=0 skipped=0 failed=0 removed=0 repointed=0 pruned=0
    local -a present_sources=() missing_sources=()
    local src

    for src in "${sources[@]}"; do
        if source_present "$src"; then
            present_sources+=("$src")
        else
            missing_sources+=("$src")
        fi
    done

    if (( ${#missing_sources[@]} > 0 )); then
        if (( strict )); then
            for src in "${missing_sources[@]}"; do
                log_error "  ✗ Source directory does not exist or is not mounted: $src"
            done
            return 1
        fi
        local missing_key="${missing_sources[*]}"
        if [[ "$missing_key" != "$missing_reported" ]]; then
            for src in "${missing_sources[@]}"; do
                log_warn "  WARN source missing or not mounted, skipping: $src"
            done
            missing_reported="$missing_key"
        fi
    elif [[ "$missing_reported" != "__UNSET__" && "$missing_reported" != "" ]]; then
        log_event "  OK all sources present"
        missing_reported=""
    fi

    if [[ ! -d "$target" ]]; then
        mkdir -p "$target" || {
            log_error "  ✗ Failed to create target directory: $target"
            return 1
        }
    fi

    (( quiet )) || echo "Syncing..."

    # Map: canonical target of every depth-2 symlink -> the symlink itself.
    # A top-level dir found here is already reachable inside another series
    # folder (e.g. a stray season), so it must not get a duplicate top link.
    local -A nested_targets=()
    local roots=("${present_sources[@]}" "$target")
    local root link canon
    for root in "${roots[@]}"; do
        [[ -d "$root" ]] || continue
        while IFS= read -r -d '' link; do
            canon="$(link_target_canonical "$link" || true)"
            if [[ -n "$canon" && -z "${nested_targets[$canon]:-}" ]]; then
                nested_targets["$canon"]="$link"
            fi
        done < <(find "$root" -mindepth 2 -maxdepth 2 -type l -print0 2>/dev/null)
    done

    local dir name linkpath cand_canon nested_link link_canon
    for src in "${present_sources[@]}"; do
        while IFS= read -r -d '' dir; do
            name="${dir##*/}"
            linkpath="$target/$name"
            cand_canon="$(canonical_path "$dir")"
            nested_link="${nested_targets[$cand_canon]:-}"

            # Already linked inside another series folder: skip, and remove
            # our own top-level duplicate if one was made before it was nested.
            if [[ -n "$nested_link" ]]; then
                if [[ -L "$linkpath" ]]; then
                    link_canon="$(link_target_canonical "$linkpath" || true)"
                    if [[ "$link_canon" == "$cand_canon" ]]; then
                        if rm -f "$linkpath"; then
                            ((removed++))
                            log_event "  REMOVE-DUPLICATE $name (already linked as $nested_link)"
                        else
                            ((failed++))
                            log_error "  FAIL   $name (could not remove duplicate link)"
                        fi
                        continue
                    fi
                fi
                ((skipped++))
                log_event "  ALREADY-LINKED $name ($nested_link)"
                continue
            fi

            # Broken symlink under this name: repoint it if it pointed into
            # a source (folder moved between sources), else leave it alone.
            if [[ -L "$linkpath" && ! -e "$linkpath" ]]; then
                link_canon="$(link_target_canonical "$linkpath" || true)"
                if [[ "$link_canon" != "$cand_canon" ]] && is_direct_child_of_source "$link_canon"; then
                    if rm -f "$linkpath" && ln -s "$dir" "$linkpath"; then
                        ((repointed++))
                        log_event "  REPOINT $name -> $dir"
                    else
                        ((failed++))
                        log_error "  FAIL   $name"
                    fi
                else
                    ((skipped++))
                    (( quiet )) || echo "  SKIP   $name"
                fi
                continue
            fi

            if [[ -e "$linkpath" || -L "$linkpath" ]]; then
                ((skipped++))
                (( quiet )) || echo "  SKIP   $name"
                continue
            fi

            if ln -s "$dir" "$linkpath"; then
                ((linked++))
                log_event "  LINK   $name"
            else
                ((failed++))
                log_error "  FAIL   $name"
            fi
        done < <(
            find "$src" \
                -mindepth 1 \
                -maxdepth 1 \
                -type d \
                ! -name ".Trash-1000" \
                -print0 2>/dev/null
        )
    done

    # Prune dangling top-level links (renamed/deleted/moved-out in a source).
    # Only symlinks whose target was a direct child of a source that is
    # currently present and mounted; real dirs/files are never touched.
    while IFS= read -r -d '' link; do
        [[ -L "$link" && ! -e "$link" ]] || continue
        canon="$(link_target_canonical "$link" || true)"
        [[ -n "$canon" ]] || continue
        local i eligible=0
        for i in "${!source_canons[@]}"; do
            if [[ "$(dirname "$canon")" == "${source_canons[$i]}" ]] \
                && source_present "${sources[$i]}"; then
                eligible=1
                break
            fi
        done
        if (( eligible )); then
            if rm -f "$link"; then
                ((pruned++))
                log_event "  PRUNE-DANGLING $(basename "$link") -> $canon"
            else
                ((failed++))
                log_error "  FAIL   prune $(basename "$link")"
            fi
        fi
    done < <(find "$target" -mindepth 1 -maxdepth 1 -type l -print0 2>/dev/null)

    if (( ! quiet )); then
        echo
        echo "  Linked : $linked"
        echo "  Repointed: $repointed"
        echo "  Removed duplicates: $removed"
        echo "  Pruned dangling: $pruned"
        echo "  Skipped: $skipped"
        echo "  Failed : $failed"
    fi
    return 0
}

run_sync() {
    local quiet=$1
    if ! lock_acquire; then
        log_event "  WARN another torrentsync pass is running; skipping this pass"
        return 1
    fi
    sync_once "$quiet"
    local rc=$?
    lock_release
    return $rc
}

sleep_interruptible() {
    sleep "$1" &
    wait "$!" 2>/dev/null || true
}

while (( $# > 0 )); do
    case "$1" in
        -y|--yes)
            assume_yes=1
            ;;
        -w|--watch)
            watch=1
            ;;
        --interval)
            shift
            (( $# > 0 )) || { echo "  ✗ --interval requires a value" >&2; exit 2; }
            interval=$1
            ;;
        --interval=*)
            interval="${1#--interval=}"
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
    shift
done

if ! [[ "$interval" =~ ^[0-9]+$ ]] || (( interval <= 0 )); then
    echo "  ✗ --interval must be a positive integer (seconds)" >&2
    exit 2
fi

if (( watch )); then
    strict=0
    assume_yes=1
    trap 'stop=1' INT TERM

    log_event "TorrentSync watcher started (fallback interval: ${interval}s, inotify: ${inotifywait_bin:-not found, polling})"
    echo "  Sources: ${sources[*]}"
    echo "  Target:  $target"
    echo "  Log:     $log_file"

    run_sync 1 || true

    while (( ! stop )); do
        # Rebuild watch list each pass so unmounted sources are retried.
        watch_dirs=()
        for src in "${sources[@]}"; do
            source_present "$src" && watch_dirs+=("$src")
        done

        if (( ${#watch_dirs[@]} == 0 )); then
            sleep_interruptible "$interval"
            (( stop )) && break
            run_sync 1 || true
            continue
        fi

        if [[ -n "$inotifywait_bin" ]]; then
            "$inotifywait_bin" -q -t "$interval" \
                -e create,moved_to,delete,moved_from,move_self,delete_self \
                "${watch_dirs[@]}" >/dev/null 2>&1
            rc=$?
            (( stop )) && break
            if (( rc == 0 )); then
                # Debounce: collapse a burst of events into one pass.
                sleep_interruptible 2
            elif (( rc == 2 )); then
                : # timeout: fallback reconciliation pass
            else
                # Watch error (e.g. source unmounted): avoid a tight loop.
                sleep_interruptible 5
            fi
        else
            sleep_interruptible "$interval"
        fi
        (( stop )) && break
        run_sync 1 || true
    done
    log_event "TorrentSync watcher stopped."
    exit 0
fi

# --- Manual one-shot mode (original behaviour) ---

echo
echo "╭──────────────────────────────╮"
echo "│        TorrentSync           │"
echo "╰──────────────────────────────╯"
echo

for src in "${sources[@]}"; do
    if ! source_present "$src"; then
        log_error "  ✗ Source directory does not exist or is not mounted: $src"
        exit 1
    fi
done

if [[ ! -d "$target" ]]; then
    echo "Target directory does not exist. Creating it..."
    mkdir -p "$target" || {
        log_error "  ✗ Failed to create target directory: $target"
        exit 1
    }
fi

echo "Sources:"
for src in "${sources[@]}"; do
    echo "  → $src"
done

echo
echo "Target:"
echo "  → $target"
echo

if (( ! assume_yes )); then
    read -rp "Continue? [Y/n]: " confirm
    if [[ "$confirm" =~ ^[Nn]$ ]]; then
        echo "Cancelled."
        exit 0
    fi
fi

echo
run_sync 0
rc=$?

echo
echo "╭──────────────────────────────╮"
echo "│           Complete           │"
echo "╰──────────────────────────────╯"
echo

exit $rc
