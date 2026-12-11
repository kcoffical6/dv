#!/data/data/com.termux/files/usr/bin/bash
export LANG=en_US.UTF-8
export LC_ALL=en_US.UTF-8
set -o pipefail

# Google Home identity is stable; its DHCP IP may change.
GOOGLE_HOME_MAC="${GOOGLE_HOME_MAC:-ac:67:84:3a:57:ce}"
DEVICE_IP=""
RCLONE_CFG="${RCLONE_CONFIG:-/sdcard/Download/rclone.conf}"
# Box is the primary library. Set PLAYER_RCLONE_REMOTE=4 and
# PLAYER_RCLONE_PATH=4/songs to switch back to the existing Drive library.
REMOTE="${PLAYER_RCLONE_REMOTE:-box}"
BASE_PATH="${PLAYER_RCLONE_PATH:-}"
RCLONE_ROOT="${REMOTE}:${BASE_PATH}"
rclone_path() {
    local root="${RCLONE_ROOT%/}"
    if [ -n "${1:-}" ]; then printf "%s/%s" "$root" "$1"; else printf "%s" "$root"; fi
}
BASE_URL="https://rclone-proxy.render-left067.workers.dev"
ROOT_LABEL="🎵 (Root Songs)"

STATE_DIR="$HOME/.player"
CACHE_DIR="$STATE_DIR/cache"
 mkdir -p "$CACHE_DIR"

# Persistent live diagnostics: view them in Termux with tail -f ~/.player/loop.log
player_log() {
    printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" >> "$STATE_DIR/loop.log"
}

[ -s "$STATE_DIR/device_ip" ] && DEVICE_IP="$(cat "$STATE_DIR/device_ip")"

FOLDER_FILE="$STATE_DIR/current_folder"
INDEX_FILE="$STATE_DIR/current_index"
FILE_FILE="$STATE_DIR/current_file"
PLAYING_FILE="$STATE_DIR/playing"
VOLUME_FILE="$STATE_DIR/volume"
LOOP_PID_FILE="$STATE_DIR/loop_pid"
SIG_NEXT="$STATE_DIR/sig_next"
SIG_PREV="$STATE_DIR/sig_prev"
SIG_STOP="$STATE_DIR/sig_stop"
PAUSED_FILE="$STATE_DIR/paused"

CACHE_TTL=600
GC="$HOME/go/bin/go-chromecast"

# Resolve the Google Home's current DHCP address using its stable MAC first.
# Termux may expose the neighbour table through /proc/net/arp or ip neigh.
find_google_home_ip_by_mac() {
    local found="" target
    target="$(printf '%s' "$GOOGLE_HOME_MAC" | tr '[:upper:]' '[:lower:]')"
    [ -n "$target" ] || return 1

    found=$(awk -v mac="$target" '
        tolower($4)==mac && $3!="0x0" {print $1; exit}
    ' /proc/net/arp 2>/dev/null)

    if [ -z "$found" ] && command -v ip >/dev/null 2>&1; then
        found=$(ip neigh show 2>/dev/null | awk -v mac="$target" '
            {
                for (i=1; i<NF; i++) {
                    if ($i=="lladdr" && tolower($(i+1))==mac) {
                        print $1
                        exit
                    }
                }
            }')
    fi

    if [ -n "$found" ] && python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$found" >/dev/null 2>&1; then
        printf '%s\n' "$found"
        return 0
    fi
    return 1
}

save_device_ip() {
    local ip="$1"
    [ -n "$ip" ] || return 1
    DEVICE_IP="$ip"
    printf '%s\n' "$DEVICE_IP" > "$STATE_DIR/device_ip"
}

# MAC lookup is authoritative. Chromecast discovery is a fallback when
# Termux cannot currently see the device's neighbour-table entry.
discover_cast_ip() {
    local found=""
    found="$(find_google_home_ip_by_mac)" && {
        save_device_ip "$found"
        return 0
    }

    if command -v python3 >/dev/null 2>&1; then
        found=$(python3 - <<'PYCAST' 2>/dev/null
try:
    import pychromecast
    casts, browser = pychromecast.get_chromecasts(timeout=2)
    try:
        for cast in casts:
            name = (getattr(cast, "name", "") or "").lower()
            host = getattr(getattr(cast, "cast_info", None), "host", "") or ""
            if host and ("google" in name or "nest" in name or "home" in name):
                print(host)
                break
    finally:
        pychromecast.discovery.stop_discovery(browser)
except Exception:
    pass
PYCAST
)
    fi

    if [ -n "$found" ] && python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$found" >/dev/null 2>&1; then
        save_device_ip "$found"
        return 0
    fi
    return 1
}

# Do not send commands to a fabricated/default address. If the saved address
# is stale, rediscover by MAC and retry once.
cast_retry() {
    local rc limit=10 old_ip refreshed_ip
    # Status polling must never block the playback loop for a long time:
    # the loop checks Next/Previous immediately after each status response.
    [ "$1" = "status" ] && limit=1

    if [ -z "$DEVICE_IP" ]; then
        player_log "CAST: no saved Google Home IP; discovering device"
        discover_cast_ip || { player_log "CAST ERROR: Google Home discovery failed"; return 1; }
        player_log "CAST: Google Home found at $DEVICE_IP"
    fi

    if command -v timeout >/dev/null 2>&1; then
        timeout -k 1 "$limit" "$GC" -a "$DEVICE_IP" "$@"
    else
        "$GC" -a "$DEVICE_IP" "$@"
    fi
    rc=$?
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
        player_log "CAST TIMEOUT: command='$*' after ${limit}s (IP $DEVICE_IP)"
        # A load/volume timeout can happen after the router changes the
        # speaker's DHCP address. Refresh from its stable MAC and retry only
        # when the address actually changed; never waste another 10s retrying
        # the same unreachable address. Keep status polling fast for controls.
        if [ "$1" = "status" ]; then
            old_ip="$DEVICE_IP"
            refreshed_ip="$(find_google_home_ip_by_mac 2>/dev/null)" || refreshed_ip=""
            if [ -n "$refreshed_ip" ] && [ "$refreshed_ip" != "$old_ip" ]; then
                save_device_ip "$refreshed_ip"
                player_log "CAST RECOVERY: status found Google Home at new IP $DEVICE_IP; retrying status"
                if command -v timeout >/dev/null 2>&1; then
                    timeout -k 1 "$limit" "$GC" -a "$DEVICE_IP" "$@"
                else
                    "$GC" -a "$DEVICE_IP" "$@"
                fi
                return $?
            fi
            return "$rc"
        fi
        old_ip="$DEVICE_IP"
        refreshed_ip="$(find_google_home_ip_by_mac 2>/dev/null)" || refreshed_ip=""
        if [ -n "$refreshed_ip" ] && [ "$refreshed_ip" != "$old_ip" ]; then
            save_device_ip "$refreshed_ip"
            player_log "CAST RECOVERY: Google Home IP changed from $old_ip to $DEVICE_IP; retrying command"
            if command -v timeout >/dev/null 2>&1; then
                timeout -k 1 "$limit" "$GC" -a "$DEVICE_IP" "$@"
            else
                "$GC" -a "$DEVICE_IP" "$@"
            fi
            rc=$?
            if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
                player_log "CAST TIMEOUT: retry command='$*' after ${limit}s (IP $DEVICE_IP)"
            elif [ "$rc" -ne 0 ]; then
                player_log "CAST ERROR: retry command='$*' exit=$rc (IP $DEVICE_IP)"
            fi
        fi
        return "$rc"
    elif [ "$rc" -ne 0 ]; then
        player_log "CAST ERROR: command='$*' exit=$rc (IP $DEVICE_IP)"
    fi

    if [ "$rc" -ne 0 ] && discover_cast_ip; then
        if command -v timeout >/dev/null 2>&1; then
            timeout -k 1 "$limit" "$GC" -a "$DEVICE_IP" "$@"
            return $?
        else
            "$GC" -a "$DEVICE_IP" "$@"
            return $?
        fi
    fi
    return "$rc"
}

cast_play()   { cast_retry load "$1" >/dev/null 2>&1; }

# A Cast load can wait on its own response for several seconds. Keep it
# asynchronous so Next/Previous are checked by the playback loop immediately.
CAST_LOAD_PID=""
cancel_pending_cast_load() {
    if [ -n "$CAST_LOAD_PID" ] && kill -0 "$CAST_LOAD_PID" 2>/dev/null; then
        pkill -TERM -P "$CAST_LOAD_PID" 2>/dev/null || true
        kill -TERM "$CAST_LOAD_PID" 2>/dev/null || true
        player_log "CAST LOAD: cancelled pending CLI request for navigation"
    fi
    CAST_LOAD_PID=""
}
cast_play_fast() {
    local url="$1" rc refreshed_ip
    # Normalize plain URLs and legacy Markdown-wrapped URLs before Cast.
    local url_regex="^\\[.*\\]\\((https?://[^)]*)\\)$"
    if [[ "$url" =~ $url_regex ]]; then
        url="${BASH_REMATCH[1]}"
    fi
    # Strip carriage returns that can arrive from cached or pasted URLs.
    url="$(printf '%s' "$url" | tr -d '\r')"
    if [[ ! "$url" =~ ^https?://[^[:space:]]+$ ]]; then
        player_log "CAST LOAD ERROR: invalid stream URL"
        return 2
    fi

    # Refresh the speaker's DHCP address by its stable MAC before every
    # load. Otherwise a stale saved IP can make Cast load silently hang.
    refreshed_ip="$(find_google_home_ip_by_mac 2>/dev/null)" || refreshed_ip=""
    if [ -n "$refreshed_ip" ] && [ "$refreshed_ip" != "$DEVICE_IP" ]; then
        player_log "CAST RECOVERY: refreshing Google Home IP $DEVICE_IP -> $refreshed_ip before load"
        save_device_ip "$refreshed_ip"
    fi

    cancel_pending_cast_load
    cast_retry load "$url" >/dev/null 2>&1 &
    CAST_LOAD_PID=$!
    # Give the CLI a brief opportunity to send the Cast request, but never
    # wait for its slow response. The playback loop monitors actual status.
    sleep 0.25
    if ! kill -0 "$CAST_LOAD_PID" 2>/dev/null; then
        wait "$CAST_LOAD_PID"
        rc=$?
        CAST_LOAD_PID=""
        return "$rc"
    fi
    player_log "CAST LOAD: request dispatched; monitoring playback asynchronously"
    return 0
}

cast_pause()  { cast_retry pause >/dev/null 2>&1; }
cast_resume() { cast_retry unpause >/dev/null 2>&1; }
cast_stop()   { cast_retry stop >/dev/null 2>&1; }
cast_status() { cast_retry status 2>&1; }

# go-chromecast reports live playback time as remaining/total seconds.
cast_remaining_seconds() {
    printf '%s\n' "$1" | sed -nE 's/.*time remaining=([0-9]+)s\/[0-9]+s.*/\1/p' | head -1
}

is_playing() {
    cast_status | grep -q "(PLAYING)"
}

cast_vol() {
    local v=$1
    local f
    f=$(awk -v v="$v" 'BEGIN {printf "%.2f", v/100}')
    cast_retry volume "$f"
}

key_of() { echo -n "$1" | md5sum | cut -d' ' -f1; }

get_stream_base_url() {
    local local_ip=""
    if [ -n "$DEVICE_IP" ] && command -v ip >/dev/null 2>&1; then
        local_ip=$(ip route get "$DEVICE_IP" 2>/dev/null | awk '{
            for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}
        }')
    fi
    if [ -z "$local_ip" ] && command -v ip >/dev/null 2>&1; then
        local_ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{
            for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}
        }')
    fi
    if [[ "$local_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf 'http://%s:%s' "$local_ip" "${PLAYER_RCLONE_HTTP_PORT:-8080}"
    else
        printf '%s' "$BASE_URL"
    fi
}

build_cache() {
    local folder="$1" key out tmp rpath
    key=$(key_of "$folder")
    out="$CACHE_DIR/songs_${key}.tsv"
    tmp="${out}.tmp.$$"
    rpath="$(rclone_path "$folder")/"
    [ "$folder" = "$ROOT_LABEL" ] && rpath="$(rclone_path)/"

    local stream_base stream_prefix
    stream_base="$(get_stream_base_url)"
    if [[ "$stream_base" == http://* ]]; then
        stream_prefix=""
    else
        stream_prefix="$BASE_PATH"
    fi
    if ! rclone --config "$RCLONE_CFG" lsf "$rpath" --files-only 2>/dev/null | \
        FOLDER="$folder" BASE_URL="$stream_base" URL_PATH_PREFIX="$stream_prefix" ROOT_LABEL="$ROOT_LABEL" python3 -c '
import os, sys, urllib.parse, re
folder = os.environ["FOLDER"]
base = os.environ["BASE_URL"]
prefix = os.environ["URL_PATH_PREFIX"].strip("/")
root = os.environ["ROOT_LABEL"]
rows = []
for line in sys.stdin:
    name = line.rstrip("\n")
    if not name: continue
    encoded_name = urllib.parse.quote(name, safe="")
    path_prefix = f"/{prefix}" if prefix else ""
    if folder == root:
        url = f"{base}{path_prefix}/{encoded_name}"
    else:
        encoded_folder = urllib.parse.quote(folder, safe="")
        url = f"{base}{path_prefix}/{encoded_folder}/{encoded_name}"
    def natural_key(value):
        return [int(part) if part.isdigit() else part.casefold()
                for part in re.split(r"(\d+)", value)]
    rows.append((name, url))
rows.sort(key=lambda row: natural_key(row[0]))
for name, url in rows:
    print(f"{name}\t{url}")
' > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$out"
}
ensure_cache() {
    local folder="$1" force="$2"
    local out="$CACHE_DIR/songs_$(key_of "$folder").tsv"
    local stream_base previous_stream_base age refresh_lock
    stream_base="$(get_stream_base_url)"
    previous_stream_base="$(cat "$STATE_DIR/stream_base_url" 2>/dev/null)"
    if [ "$stream_base" != "$previous_stream_base" ]; then
        # URLs contain the LAN server address; never serve an old cache after it changes.
        force="refresh"
        printf '%s\n' "$stream_base" > "$STATE_DIR/stream_base_url"
    fi

    if [ "$force" = "refresh" ] || [ ! -s "$out" ]; then
        if ! build_cache "$folder"; then
            [ -s "$out" ] && return 0
            return 1
        fi
        return 0
    fi

    age=$(( $(date +%s) - $(stat -c %Y "$out" 2>/dev/null || echo 0) ))
    if [ "$age" -gt "$CACHE_TTL" ]; then
        # Serve the last complete playlist immediately; refresh it atomically in background.
        refresh_lock="${out}.refresh.lock"
        if mkdir "$refresh_lock" 2>/dev/null; then
            (
                if ! build_cache "$folder"; then
                    player_log "CACHE REFRESH WARNING: keeping previous playlist for '$folder'"
                fi
                rmdir "$refresh_lock" 2>/dev/null
            ) >/dev/null 2>&1 </dev/null &
        fi
    fi
    return 0
}

cmd_folders() {
    local out="$CACHE_DIR/folders.txt" force="$1"
    if [ "$force" = "refresh" ] || [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt "$CACHE_TTL" ]; then
        local dirs_tmp="${out}.dirs.$$" files_tmp="${out}.files.$$" sorted_tmp="${out}.sorted.$$"
        if ! rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --dirs-only 2>/dev/null > "$dirs_tmp"; then
            rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
            [ -f "$out" ] && cat "$out"
            return 0
        fi
        if ! rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --files-only 2>/dev/null > "$files_tmp"; then
            rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
            [ -f "$out" ] && cat "$out"
            return 0
        fi
        sed -i 's|/$||' "$dirs_tmp"
        sort -f -V "$dirs_tmp" > "$sorted_tmp"
        if [ -s "$files_tmp" ]; then
            { printf '%s\n' "$ROOT_LABEL"; cat "$sorted_tmp"; } > "${out}.tmp.$$"
        else
            cat "$sorted_tmp" > "${out}.tmp.$$"
        fi
        mv "${out}.tmp.$$" "$out"
        rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
    fi
    cat "$out"
}

cmd_playlist() {
    local folder="$1"
    ensure_cache "$folder" "$2" || return 1
    python3 -c '
import json,sys
rows=[]
with open(sys.argv[1], encoding="utf-8") as f:
    for index,line in enumerate(f):
        parts=line.rstrip("\n").split("\t",1)
        if len(parts)==2:
            rows.append({"index":index,"name":parts[0],"url":parts[1]})
print(json.dumps(rows, ensure_ascii=False))
' "$CACHE_DIR/songs_$(key_of "$folder").tsv"
}

cmd_songs() { ensure_cache "$1" "$2"; cut -f1 "$CACHE_DIR/songs_$(key_of "$1").tsv"; }
cmd_urls()  { ensure_cache "$1" "$2"; cut -f2 "$CACHE_DIR/songs_$(key_of "$1").tsv"; }

cmd_search() {
    local out="$CACHE_DIR/all.txt" tmp="${CACHE_DIR}/all.txt.tmp.$$"
    if [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt 1800 ]; then
        if rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --recursive --files-only 2>/dev/null > "$tmp"; then
            mv "$tmp" "$out"
        else
            rm -f "$tmp"
            [ -f "$out" ] || return 1
        fi
    fi
    grep -iF -- "$1" "$out"
}


cmd_battery() {
    local out=$(termux-battery-status 2>/dev/null)
    if [ -z "$out" ]; then
        echo '{"percentage":0,"status":"UNKNOWN","plugged":"UNPLUGGED"}'
        return
    fi
    echo "$out"
}


set_device_ip() {
    local newip="$1"
    if ! python3 -c 'import ipaddress,sys; ip=ipaddress.ip_address(sys.argv[1]); assert ip.version == 4 and ip.is_private' "$newip" >/dev/null 2>&1; then
        echo "ERROR: enter a valid private IPv4 address"
        return 1
    fi
    save_device_ip "$newip"
    echo "IP set to $newip"
}

get_device_ip() {
    if discover_cast_ip; then
        echo "$DEVICE_IP"
    else
        echo "Not Found"
        return 1
    fi
}

auto_detect_ip() {
    discover_cast_ip || true
}

cmd_duration() {
    local url="$1"
    # Use ffprobe to read the length of the audio file remotely without downloading it
    local dur=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$url" 2>/dev/null)
    if [ -n "$dur" ]; then
        echo "$dur"
    else
        echo "0"
    fi
}

set_playing() { echo "$1" > "$PLAYING_FILE"; }
get_playing() { cat "$PLAYING_FILE" 2>/dev/null || echo "0"; }
get_volume()  { cat "$VOLUME_FILE" 2>/dev/null || echo "60"; }
set_volume() {
    local value="$1"
    if ! [[ "$value" =~ ^[0-9]+$ ]] || [ "$value" -lt 0 ] || [ "$value" -gt 100 ]; then
        echo "ERROR: volume must be a whole number from 0 to 100" >&2
        return 2
    fi
    if cast_vol "$value"; then
        printf '%s\n' "$value" > "$VOLUME_FILE"
        echo "Volume set to ${value}%"
    else
        echo "ERROR: Google Home volume update failed; saved volume was not changed" >&2
        return 1
    fi
}

# Count navigation presses instead of touch flags, which collapse rapid taps.
request_control() {
    local file="$1" lock="${1}.lock" owner n tries=0
    while ! mkdir "$lock" 2>/dev/null; do
        owner=$(cat "$lock/pid" 2>/dev/null)
        if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$lock" 2>/dev/null; continue; fi
        tries=$((tries+1)); [ "$tries" -gt 200 ] && { player_log "CONTROL ERROR: timed out acquiring request lock for $file"; return 1; }
        sleep 0.01
    done
    printf '%s\n' "$$" > "$lock/pid"
    n=$(cat "$file" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] || n=0
    printf '%s\n' "$((n+1))" > "${file}.tmp.$$"
    mv "${file}.tmp.$$" "$file"
    rm -f "$lock/pid"
    rmdir "$lock" 2>/dev/null
}
has_control() {
    local n
    n=$(cat "$1" 2>/dev/null)
    [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt 0 ]
}
consume_control() {
    local file="$1" lock="${1}.lock" owner n result=1 tries=0
    while ! mkdir "$lock" 2>/dev/null; do
        owner=$(cat "$lock/pid" 2>/dev/null)
        if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$lock" 2>/dev/null; continue; fi
        tries=$((tries+1)); [ "$tries" -gt 100 ] && return 1
        sleep 0.01
    done
    printf '%s\n' "$$" > "$lock/pid"
    n=$(cat "$file" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] || n=0
    if [ "$n" -gt 0 ]; then
        n=$((n-1))
        printf '%s\n' "$n" > "${file}.tmp.$$"
        mv "${file}.tmp.$$" "$file"
        result=0
    fi
    rm -f "$lock/pid"
    rmdir "$lock" 2>/dev/null
    return "$result"
}
kill_loop() {
    local pid=""
    if [ -f "$LOOP_PID_FILE" ]; then
        pid=$(cat "$LOOP_PID_FILE" 2>/dev/null)
        [ -n "$pid" ] && kill "$pid" 2>/dev/null
        [ -n "$pid" ] && pkill -P "$pid" 2>/dev/null
    fi
    rm -f "$LOOP_PID_FILE" "$SIG_NEXT" "$SIG_PREV" "$SIG_STOP" "$PAUSED_FILE"
}

run_loop() {
    local folder="$1" start="$2" single="${3:-0}" no_queue="${4:-0}"
    ensure_cache "$folder" || {
        player_log "ERROR: Could not refresh song list for folder: $folder"
        set_playing 0
        return 1
    }
    local tsv="$CACHE_DIR/songs_$(key_of "$folder").tsv"
    [ -s "$tsv" ] || { set_playing 0; return 0; }
    mapfile -t lines < "$tsv"
    local -a display_indices=()
    local total=${#lines[@]}

    # Shuffle exactly once, retaining original indexes for correct UI highlighting.
    if [ "$start" = "random" ]; then
        local -a original_lines=() order=()
        original_lines=("${lines[@]}")
        mapfile -t order < <(shuf -i 0-$((total-1)))
        lines=()
        for original_index in "${order[@]}"; do
            lines+=("${original_lines[$original_index]}")
            display_indices+=("$original_index")
        done
        start=0
    else
        for ((n=0; n<total; n++)); do display_indices+=("$n"); done
    fi
    [ "$total" -eq 0 ] && { set_playing 0; return 0; }
    # Persist exact order for Upcoming Songs, including random mode.
    printf '%s\n' "${lines[@]}" > "$STATE_DIR/active_playlist.tsv"
    printf "folder\n" > "$STATE_DIR/active_playlist_mode"
    printf '0\n' > "$STATE_DIR/current_position"
    [[ "$start" =~ ^[0-9]+$ ]] || start=0
    [ "$start" -lt "$total" ] || { set_playing 0; return 0; }

    rm -f "$SIG_STOP"
    local i="$start"
    while [ "$i" -ge 0 ] && [ "$i" -lt "$total" ]; do
        if [ -f "$SIG_STOP" ]; then
            rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
            cast_stop; set_playing 0; return 0
        fi
        if consume_control "$SIG_NEXT"; then
            player_log "NEXT consumed before track start; moving from index $i to $((i+1))"
            i=$((i+1)); continue
        fi
        if consume_control "$SIG_PREV"; then
            local old_i="$i"
            i=$((i-1)); [ "$i" -lt 0 ] && i=0
            player_log "PREVIOUS consumed before track start; moving from index $old_i to $i"
            continue
        fi

        while [ -f "$PAUSED_FILE" ]; do
            [ -f "$SIG_STOP" ] && break
            if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then break; fi
            sleep 1
        done
        [ -f "$SIG_STOP" ] && continue
        if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then continue; fi

        local entry name url
        entry="${lines[$i]}"
        name=$(printf '%s' "$entry" | cut -f1)
        url=$(printf '%s' "$entry" | cut -f2-)
        if [ -z "$name" ] || [ -z "$url" ]; then
            echo "[$(date '+%H:%M:%S')] Invalid playlist entry at index $i" >> "$STATE_DIR/loop.log"
            i=$((i+1)); continue
        fi

        printf '%s\n' "$folder" > "$FOLDER_FILE"
        printf '%s\n' "${display_indices[$i]}" > "$INDEX_FILE"
        printf '%s\n' "$i" > "$STATE_DIR/current_position"
        printf '%s\n' "$name" > "$FILE_FILE"
        set_playing 1
        rm -f "$PAUSED_FILE"
        player_log "NOW PLAYING [$((i+1))/$total] folder='$folder' track='$name'"
        player_log "CAST LOAD: sending track to Google Home"

        if ! cast_play_fast "$url"; then
            player_log "CAST LOAD WARNING: '$name' did not become active; retrying once"
            if ! cast_play_fast "$url"; then
                player_log "CAST LOAD FAILED TWICE: $name"
                i=$((i+1)); [ "$single" = "1" ] && break
                continue
            fi
        fi

        local seen_active=0 misses=0 startup_checks=0 load_retries=0 status
        local remaining="" end_checks=0
        while true; do
            if [ -f "$SIG_STOP" ]; then
                rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
                cast_stop; set_playing 0; return 0
            fi
            if consume_control "$SIG_NEXT"; then
                local old_i="$i"
                i=$((i+1))
                cancel_pending_cast_load
                player_log "NEXT received during playback: index $old_i -> $i"
                if [ "$i" -ge "$total" ]; then
                    player_log "NEXT: end of playlist reached; stopping Google Home"
                    cast_stop
                fi
                break
            fi
            if consume_control "$SIG_PREV"; then
                local old_i="$i"
                i=$((i-1)); [ "$i" -lt 0 ] && i=0
                cancel_pending_cast_load
                player_log "PREVIOUS received during playback: index $old_i -> $i"
                break
            fi
            if [ -f "$PAUSED_FILE" ]; then sleep 0.2; continue; fi

            status="$(cast_status)"
            if [ -z "$status" ]; then
                player_log "CAST STATUS: empty response; waiting for Google Home"
            elif printf '%s' "$status" | grep -Eiq 'PLAYING|BUFFERING|PAUSED'; then
                seen_active=1; misses=0; startup_checks=0
                remaining="$(cast_remaining_seconds "$status")"
                if printf '%s' "$status" | grep -Fq '(PLAYING)' && [[ "$remaining" =~ ^[0-9]+$ ]]; then
                    if [ "$remaining" -le 1 ]; then
                        end_checks=$((end_checks+1))
                        if [ "$end_checks" -ge 2 ]; then
                            player_log "TRACK END: Google Home reports ${remaining}s remaining; advancing from '$name'"
                            i=$((i+1)); break
                        fi
                    else
                        end_checks=0
                    fi
                else
                    end_checks=0
                fi
            elif [ "$seen_active" -eq 1 ]; then
                misses=$((misses+1))
                if [ "$misses" -ge 3 ]; then i=$((i+1)); break; fi
            else
                startup_checks=$((startup_checks+1))
                if [ "$startup_checks" -ge 15 ]; then
                    load_retries=$((load_retries+1))
                    if [ "$load_retries" -le 2 ] && cast_play_fast "$url"; then
                        startup_checks=0
                    else
                        player_log "PLAYBACK ERROR: track never became active after retries: $name"
                        i=$((i+1)); break
                    fi
                fi
            fi
            sleep 0.1
        done
        [ "$single" = "1" ] && break
    done

    # Scheduled playback must stay inside its selected folder/song.
    # Do not hand off to manual folder/song queues when this run completes.
    if [ "$no_queue" = "1" ]; then
        player_log "SCHEDULE PLAYBACK COMPLETE: queue handoff suppressed"
        set_playing 0
        return 0
    fi

    local qfile="$STATE_DIR/queue.txt"
    if [ -s "$qfile" ]; then
        local next_folder
        next_folder=$(head -1 "$qfile")
        sed -i '1d' "$qfile"
        if [ -n "$next_folder" ]; then run_loop "$next_folder" 0; return; fi
    fi

    local qsfile="$STATE_DIR/queue_songs.txt"
    if [ -s "$qsfile" ]; then
        local queued entry_folder entry_index
        queued=$(head -1 "$qsfile")
        sed -i '1d' "$qsfile"
        entry_folder=$(printf '%s' "$queued" | cut -f1)
        entry_index=$(printf '%s' "$queued" | cut -f2)
        if [ -n "$entry_folder" ] && [[ "$entry_index" =~ ^[0-9]+$ ]]; then
            run_loop "$entry_folder" "$entry_index" 1
            return
        fi
    fi
    set_playing 0
}
case "$1" in
    folders)     cmd_folders "$2" ;;
    songs)       cmd_songs "$2" "$3" ;;
    playlist)    cmd_playlist "$2" "$3" ;;
    urls)        cmd_urls "$2" "$3" ;;
    search)      cmd_search "$2" ;;
    play-one)    
        kill_loop
        : > "$STATE_DIR/queue.txt"
        setsid bash "$0" _run "$2" "$3" >/dev/null 2>&1 < /dev/null & echo $! > "$LOOP_PID_FILE" 
        ;;
    play-folder) 
        kill_loop
        : > "$STATE_DIR/queue.txt"
        setsid bash "$0" _run "$2" 0 >/dev/null 2>&1 < /dev/null & echo $! > "$LOOP_PID_FILE" 
        ;;
    _run)        run_loop "$2" "$3" "${4:-0}" ;;
    _loop)       run_loop "$2" 0 ;;
    _multi)      
        while IFS= read -r fld; do
            [ -z "$fld" ] && continue
            run_loop "$fld" 0
        done < "$2"
        ;;
    next)
        if request_control "$SIG_NEXT"; then player_log "CONTROL REQUEST: NEXT button/command received"; echo "next requested"; else player_log "CONTROL ERROR: could not queue NEXT"; echo "next request failed"; exit 1; fi
        ;;
    prev)
        if request_control "$SIG_PREV"; then player_log "CONTROL REQUEST: PREVIOUS button/command received"; echo "prev requested"; else player_log "CONTROL ERROR: could not queue PREVIOUS"; echo "prev request failed"; exit 1; fi
        ;;
    pause)
        if ! cast_pause; then
            player_log "CONTROL FAILED: PAUSE command was not accepted by Google Home"
            echo "Google Home pause command failed"
            exit 1
        fi
        set_playing 0
        touch "$PAUSED_FILE"
        echo "paused"
        ;;
    resume)
        if [ -f "$LOOP_PID_FILE" ] && kill -0 "$(cat "$LOOP_PID_FILE")" 2>/dev/null; then
            if ! cast_resume; then
                player_log "CONTROL FAILED: RESUME command was not accepted by Google Home"
                echo "Google Home resume command failed"
                exit 1
            fi
            set_playing 1
            rm -f "$PAUSED_FILE"
            echo "resumed"
        else
            echo "no active loop; use play-folder/play-one"
            exit 1
        fi
        ;;
    stop)
        if [ -f "$LOOP_PID_FILE" ] && kill -0 "$(cat "$LOOP_PID_FILE" 2>/dev/null)" 2>/dev/null; then
            touch "$SIG_STOP"
            echo "stop requested"
        else
            cast_stop
            set_playing 0
            rm -f "$SIG_STOP"
            echo "stopped"
        fi
        ;;
    queue)       cat "$STATE_DIR/queue.txt" 2>/dev/null || echo "" ;;
    setvol)      set_volume "$2" ;;
    getvol)      cast_retry volume ;;
    setip)       set_device_ip "$2" ;;
    getip)       get_device_ip ;;
    duration)    cmd_duration "$2" ;;
    clear-queue) rm -f "$STATE_DIR/queue.txt" "$STATE_DIR/queue_songs.txt" "$STATE_DIR/day_queue.txt" ;;
    battery)     cmd_battery ;;
    cast-time)
        cast_retry status
        ;;
    status)
        echo "folder: $(cat "$FOLDER_FILE")"
        echo "index: $(cat "$INDEX_FILE")"
        echo "file: $(cat "$FILE_FILE")"
        echo "playing: $(get_playing)"
        echo "paused: $([ -f "$PAUSED_FILE" ] && echo 1 || echo 0)"
        echo "volume: $(get_volume)"
        ;;
    _run_day_queue)
        DAYQ="$STATE_DIR/day_queue.txt"
        [ ! -s "$DAYQ" ] && { set_playing 0; exit 0; }
        
        # Read the tab-separated file into an array
        mapfile -t lines < <(shuf "$DAYQ")
        # Persist the shuffled Day Collection order for Upcoming Songs.
        printf '%s\n' "${lines[@]}" > "$STATE_DIR/active_playlist.tsv"
        printf "day\n" > "$STATE_DIR/active_playlist_mode"
        printf '0\n' > "$STATE_DIR/current_position"
        total=${#lines[@]}
        [ "$total" -eq 0 ] && { set_playing 0; exit 0; }
        
        rm -f "$SIG_STOP"
        i=0
        while [ "$i" -ge 0 ] && [ "$i" -lt "$total" ]; do
            if [ -f "$SIG_STOP" ]; then rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"; cast_stop; set_playing 0; exit 0; fi
            if consume_control "$SIG_NEXT"; then
                i=$((i+1))
                [ "$i" -ge "$total" ] && cast_stop
                continue
            fi
            if consume_control "$SIG_PREV"; then
                i=$((i-1)); [ "$i" -lt 0 ] && i=0
                continue
            fi

            while [ -f "$PAUSED_FILE" ]; do
                [ -f "$SIG_STOP" ] && break
                if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then break; fi
                sleep 1
            done
            if [ -f "$SIG_STOP" ]; then continue; fi
            if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then continue; fi

            entry="${lines[$i]}"
            fld=$(printf '%s' "$entry" | cut -f1)
            url=$(printf '%s' "$entry" | cut -f2)
            name=$(basename "$url")

            echo "$fld" > "$FOLDER_FILE"; echo "$i" > "$INDEX_FILE"; echo "$name" > "$FILE_FILE"
            echo "$i" > "$STATE_DIR/current_position"
            set_playing 1
            rm -f "$PAUSED_FILE"

            echo "[$(date '+%H:%M:%S')] DayAll [$((i+1))/$total]: $name" >> "$STATE_DIR/loop.log"
            
            if ! cast_play_fast "$url"; then
                player_log "DAY QUEUE LOAD WARNING: '$name' did not become active; retrying once"
                if ! cast_play_fast "$url"; then
                    player_log "DAY QUEUE LOAD FAILED TWICE: $name"
                    i=$((i+1))
                    continue
                fi
            fi

            seen_active=0; misses=0; startup_checks=0; load_retries=0; status=""
            remaining=""; end_checks=0
            while true; do
                if [ -f "$SIG_STOP" ]; then
                    rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
                    cast_stop; set_playing 0; exit 0
                fi
                if consume_control "$SIG_NEXT"; then
                    i=$((i+1))
                    [ "$i" -ge "$total" ] && cast_stop
                    break
                fi
                if consume_control "$SIG_PREV"; then
                    i=$((i-1)); [ "$i" -lt 0 ] && i=0
                    break
                fi
                if [ -f "$PAUSED_FILE" ]; then sleep 1; continue; fi

                status="$(cast_status)"
                if printf '%s' "$status" | grep -Eiq 'PLAYING|BUFFERING|PAUSED'; then
                    seen_active=1; misses=0; startup_checks=0
                    remaining="$(cast_remaining_seconds "$status")"
                    if printf '%s' "$status" | grep -Fq '(PLAYING)' && [[ "$remaining" =~ ^[0-9]+$ ]]; then
                        if [ "$remaining" -le 1 ]; then
                            end_checks=$((end_checks+1))
                            if [ "$end_checks" -ge 2 ]; then
                                player_log "DAY QUEUE TRACK END: Google Home reports ${remaining}s remaining; advancing"
                                i=$((i+1)); break
                            fi
                        else
                            end_checks=0
                        fi
                    else
                        end_checks=0
                    fi
                elif [ "$seen_active" -eq 1 ]; then
                    misses=$((misses+1))
                    if [ "$misses" -ge 3 ]; then i=$((i+1)); break; fi
                else
                    startup_checks=$((startup_checks+1))
                    if [ "$startup_checks" -ge 15 ]; then
                        load_retries=$((load_retries+1))
                        if [ "$load_retries" -le 2 ] && cast_play_fast "$url"; then
                            startup_checks=0
                        else
                            echo "[$(date '+%H:%M:%S')] Day queue track never became active: $name" >> "$STATE_DIR/loop.log"
                            i=$((i+1)); break
                        fi
                    fi
                fi
                sleep 1
            done
        done
        rm -f "$DAYQ"
        set_playing 0
        ;;
    kill-loop)   kill_loop ;;
esac
\r'/}"
    if [[ ! "$url" =~ ^https?://[^[:space:]]+$ ]]; then
        player_log "CAST LOAD ERROR: invalid stream URL"
        return 2
    fi

    # Refresh the speaker's DHCP address by its stable MAC before every
    # load. Otherwise a stale saved IP can make Cast load silently hang.
    refreshed_ip="$(find_google_home_ip_by_mac 2>/dev/null)" || refreshed_ip=""
    if [ -n "$refreshed_ip" ] && [ "$refreshed_ip" != "$DEVICE_IP" ]; then
        player_log "CAST RECOVERY: refreshing Google Home IP $DEVICE_IP -> $refreshed_ip before load"
        save_device_ip "$refreshed_ip"
    fi

    cancel_pending_cast_load
    cast_retry load "$url" >/dev/null 2>&1 &
    CAST_LOAD_PID=$!
    # Give the CLI a brief opportunity to send the Cast request, but never
    # wait for its slow response. The playback loop monitors actual status.
    sleep 0.25
    if ! kill -0 "$CAST_LOAD_PID" 2>/dev/null; then
        wait "$CAST_LOAD_PID"
        rc=$?
        CAST_LOAD_PID=""
        return "$rc"
    fi
    player_log "CAST LOAD: request dispatched; monitoring playback asynchronously"
    return 0
}

cast_pause()  { cast_retry pause >/dev/null 2>&1; }
cast_resume() { cast_retry unpause >/dev/null 2>&1; }
cast_stop()   { cast_retry stop >/dev/null 2>&1; }
cast_status() { cast_retry status 2>&1; }

# go-chromecast reports live playback time as remaining/total seconds.
cast_remaining_seconds() {
    printf '%s\n' "$1" | sed -nE 's/.*time remaining=([0-9]+)s\/[0-9]+s.*/\1/p' | head -1
}

is_playing() {
    cast_status | grep -q "(PLAYING)"
}

cast_vol() {
    local v=$1
    local f=$(python3 -c "print(f'{$v/100:.2f}')")
    cast_retry volume "$f"
}

key_of() { echo -n "$1" | md5sum | cut -d' ' -f1; }

get_stream_base_url() {
    local local_ip=""
    if [ -n "$DEVICE_IP" ] && command -v ip >/dev/null 2>&1; then
        local_ip=$(ip route get "$DEVICE_IP" 2>/dev/null | awk '{
            for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}
        }')
    fi
    if [ -z "$local_ip" ] && command -v ip >/dev/null 2>&1; then
        local_ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{
            for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}
        }')
    fi
    if [[ "$local_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf 'http://%s:%s' "$local_ip" "${PLAYER_RCLONE_HTTP_PORT:-8080}"
    else
        printf '%s' "$BASE_URL"
    fi
}

build_cache() {
    local folder="$1" key out tmp rpath
    key=$(key_of "$folder")
    out="$CACHE_DIR/songs_${key}.tsv"
    tmp="${out}.tmp.$$"
    rpath="$(rclone_path "$folder")/"
    [ "$folder" = "$ROOT_LABEL" ] && rpath="$(rclone_path)/"

    local stream_base stream_prefix
    stream_base="$(get_stream_base_url)"
    if [[ "$stream_base" == http://* ]]; then
        stream_prefix=""
    else
        stream_prefix="$BASE_PATH"
    fi
    if ! rclone --config "$RCLONE_CFG" lsf "$rpath" --files-only 2>/dev/null | \
        FOLDER="$folder" BASE_URL="$stream_base" URL_PATH_PREFIX="$stream_prefix" ROOT_LABEL="$ROOT_LABEL" python3 -c '
import os, sys, urllib.parse, re
folder = os.environ["FOLDER"]
base = os.environ["BASE_URL"]
prefix = os.environ["URL_PATH_PREFIX"].strip("/")
root = os.environ["ROOT_LABEL"]
rows = []
for line in sys.stdin:
    name = line.rstrip("\n")
    if not name: continue
    encoded_name = urllib.parse.quote(name, safe="")
    path_prefix = f"/{prefix}" if prefix else ""
    if folder == root:
        url = f"{base}{path_prefix}/{encoded_name}"
    else:
        encoded_folder = urllib.parse.quote(folder, safe="")
        url = f"{base}{path_prefix}/{encoded_folder}/{encoded_name}"
    def natural_key(value):
        return [int(part) if part.isdigit() else part.casefold()
                for part in re.split(r"(\d+)", value)]
    rows.append((name, url))
rows.sort(key=lambda row: natural_key(row[0]))
for name, url in rows:
    print(f"{name}\t{url}")
' > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$out"
}
ensure_cache() {
    local folder="$1" force="$2"
    local out="$CACHE_DIR/songs_$(key_of "$folder").tsv"
    local stream_base previous_stream_base age refresh_lock
    stream_base="$(get_stream_base_url)"
    previous_stream_base="$(cat "$STATE_DIR/stream_base_url" 2>/dev/null)"
    if [ "$stream_base" != "$previous_stream_base" ]; then
        # URLs contain the LAN server address; never serve an old cache after it changes.
        force="refresh"
        printf '%s\n' "$stream_base" > "$STATE_DIR/stream_base_url"
    fi

    if [ "$force" = "refresh" ] || [ ! -s "$out" ]; then
        if ! build_cache "$folder"; then
            [ -s "$out" ] && return 0
            return 1
        fi
        return 0
    fi

    age=$(( $(date +%s) - $(stat -c %Y "$out" 2>/dev/null || echo 0) ))
    if [ "$age" -gt "$CACHE_TTL" ]; then
        # Serve the last complete playlist immediately; refresh it atomically in background.
        refresh_lock="${out}.refresh.lock"
        if mkdir "$refresh_lock" 2>/dev/null; then
            (
                if ! build_cache "$folder"; then
                    player_log "CACHE REFRESH WARNING: keeping previous playlist for '$folder'"
                fi
                rmdir "$refresh_lock" 2>/dev/null
            ) >/dev/null 2>&1 </dev/null &
        fi
    fi
    return 0
}

cmd_folders() {
    local out="$CACHE_DIR/folders.txt" force="$1"
    if [ "$force" = "refresh" ] || [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt "$CACHE_TTL" ]; then
        local dirs_tmp="${out}.dirs.$$" files_tmp="${out}.files.$$" sorted_tmp="${out}.sorted.$$"
        if ! rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --dirs-only 2>/dev/null > "$dirs_tmp"; then
            rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
            [ -f "$out" ] && cat "$out"
            return 0
        fi
        if ! rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --files-only 2>/dev/null > "$files_tmp"; then
            rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
            [ -f "$out" ] && cat "$out"
            return 0
        fi
        sed -i 's|/$||' "$dirs_tmp"
        sort -f -V "$dirs_tmp" > "$sorted_tmp"
        if [ -s "$files_tmp" ]; then
            { printf '%s\n' "$ROOT_LABEL"; cat "$sorted_tmp"; } > "${out}.tmp.$$"
        else
            cat "$sorted_tmp" > "${out}.tmp.$$"
        fi
        mv "${out}.tmp.$$" "$out"
        rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
    fi
    cat "$out"
}

cmd_playlist() {
    local folder="$1"
    ensure_cache "$folder" "$2" || return 1
    python3 -c '
import json,sys
rows=[]
with open(sys.argv[1], encoding="utf-8") as f:
    for index,line in enumerate(f):
        parts=line.rstrip("\n").split("\t",1)
        if len(parts)==2:
            rows.append({"index":index,"name":parts[0],"url":parts[1]})
print(json.dumps(rows, ensure_ascii=False))
' "$CACHE_DIR/songs_$(key_of "$folder").tsv"
}

cmd_songs() { ensure_cache "$1" "$2"; cut -f1 "$CACHE_DIR/songs_$(key_of "$1").tsv"; }
cmd_urls()  { ensure_cache "$1" "$2"; cut -f2 "$CACHE_DIR/songs_$(key_of "$1").tsv"; }

cmd_search() {
    local out="$CACHE_DIR/all.txt" tmp="${CACHE_DIR}/all.txt.tmp.$$"
    if [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt 1800 ]; then
        if rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --recursive --files-only 2>/dev/null > "$tmp"; then
            mv "$tmp" "$out"
        else
            rm -f "$tmp"
            [ -f "$out" ] || return 1
        fi
    fi
    grep -iF -- "$1" "$out"
}


cmd_battery() {
    local out=$(termux-battery-status 2>/dev/null)
    if [ -z "$out" ]; then
        echo '{"percentage":0,"status":"UNKNOWN","plugged":"UNPLUGGED"}'
        return
    fi
    echo "$out"
}


set_device_ip() {
    local newip="$1"
    if ! python3 -c 'import ipaddress,sys; ip=ipaddress.ip_address(sys.argv[1]); assert ip.version == 4 and ip.is_private' "$newip" >/dev/null 2>&1; then
        echo "ERROR: enter a valid private IPv4 address"
        return 1
    fi
    save_device_ip "$newip"
    echo "IP set to $newip"
}

get_device_ip() {
    if discover_cast_ip; then
        echo "$DEVICE_IP"
    else
        echo "Not Found"
        return 1
    fi
}

auto_detect_ip() {
    discover_cast_ip || true
}

cmd_duration() {
    local url="$1"
    # Use ffprobe to read the length of the audio file remotely without downloading it
    local dur=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$url" 2>/dev/null)
    if [ -n "$dur" ]; then
        echo "$dur"
    else
        echo "0"
    fi
}

set_playing() { echo "$1" > "$PLAYING_FILE"; }
get_playing() { cat "$PLAYING_FILE" 2>/dev/null || echo "0"; }
get_volume()  { cat "$VOLUME_FILE" 2>/dev/null || echo "60"; }
set_volume() {
    local value="$1"
    if ! [[ "$value" =~ ^[0-9]+$ ]] || [ "$value" -lt 0 ] || [ "$value" -gt 100 ]; then
        echo "ERROR: volume must be a whole number from 0 to 100" >&2
        return 2
    fi
    if cast_vol "$value"; then
        printf '%s\n' "$value" > "$VOLUME_FILE"
        echo "Volume set to ${value}%"
    else
        echo "ERROR: Google Home volume update failed; saved volume was not changed" >&2
        return 1
    fi
}

# Count navigation presses instead of touch flags, which collapse rapid taps.
request_control() {
    local file="$1" lock="${1}.lock" owner n tries=0
    while ! mkdir "$lock" 2>/dev/null; do
        owner=$(cat "$lock/pid" 2>/dev/null)
        if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$lock" 2>/dev/null; continue; fi
        tries=$((tries+1)); [ "$tries" -gt 200 ] && { player_log "CONTROL ERROR: timed out acquiring request lock for $file"; return 1; }
        sleep 0.01
    done
    printf '%s\n' "$$" > "$lock/pid"
    n=$(cat "$file" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] || n=0
    printf '%s\n' "$((n+1))" > "${file}.tmp.$$"
    mv "${file}.tmp.$$" "$file"
    rm -f "$lock/pid"
    rmdir "$lock" 2>/dev/null
}
has_control() {
    local n
    n=$(cat "$1" 2>/dev/null)
    [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt 0 ]
}
consume_control() {
    local file="$1" lock="${1}.lock" owner n result=1 tries=0
    while ! mkdir "$lock" 2>/dev/null; do
        owner=$(cat "$lock/pid" 2>/dev/null)
        if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$lock" 2>/dev/null; continue; fi
        tries=$((tries+1)); [ "$tries" -gt 100 ] && return 1
        sleep 0.01
    done
    printf '%s\n' "$$" > "$lock/pid"
    n=$(cat "$file" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] || n=0
    if [ "$n" -gt 0 ]; then
        n=$((n-1))
        printf '%s\n' "$n" > "${file}.tmp.$$"
        mv "${file}.tmp.$$" "$file"
        result=0
    fi
    rm -f "$lock/pid"
    rmdir "$lock" 2>/dev/null
    return "$result"
}
kill_loop() {
    local pid=""
    if [ -f "$LOOP_PID_FILE" ]; then
        pid=$(cat "$LOOP_PID_FILE" 2>/dev/null)
        [ -n "$pid" ] && kill "$pid" 2>/dev/null
        [ -n "$pid" ] && pkill -P "$pid" 2>/dev/null
    fi
    rm -f "$LOOP_PID_FILE" "$SIG_NEXT" "$SIG_PREV" "$SIG_STOP" "$PAUSED_FILE"
}

run_loop() {
    local folder="$1" start="$2" single="${3:-0}" no_queue="${4:-0}"
    ensure_cache "$folder" || {
        player_log "ERROR: Could not refresh song list for folder: $folder"
        set_playing 0
        return 1
    }
    local tsv="$CACHE_DIR/songs_$(key_of "$folder").tsv"
    [ -s "$tsv" ] || { set_playing 0; return 0; }
    mapfile -t lines < "$tsv"
    local -a display_indices=()
    local total=${#lines[@]}

    # Shuffle exactly once, retaining original indexes for correct UI highlighting.
    if [ "$start" = "random" ]; then
        local -a original_lines=() order=()
        original_lines=("${lines[@]}")
        mapfile -t order < <(shuf -i 0-$((total-1)))
        lines=()
        for original_index in "${order[@]}"; do
            lines+=("${original_lines[$original_index]}")
            display_indices+=("$original_index")
        done
        start=0
    else
        for ((n=0; n<total; n++)); do display_indices+=("$n"); done
    fi
    [ "$total" -eq 0 ] && { set_playing 0; return 0; }
    # Persist exact order for Upcoming Songs, including random mode.
    printf '%s\n' "${lines[@]}" > "$STATE_DIR/active_playlist.tsv"
    printf "folder\n" > "$STATE_DIR/active_playlist_mode"
    printf '0\n' > "$STATE_DIR/current_position"
    [[ "$start" =~ ^[0-9]+$ ]] || start=0
    [ "$start" -lt "$total" ] || { set_playing 0; return 0; }

    rm -f "$SIG_STOP"
    local i="$start"
    while [ "$i" -ge 0 ] && [ "$i" -lt "$total" ]; do
        if [ -f "$SIG_STOP" ]; then
            rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
            cast_stop; set_playing 0; return 0
        fi
        if consume_control "$SIG_NEXT"; then
            player_log "NEXT consumed before track start; moving from index $i to $((i+1))"
            i=$((i+1)); continue
        fi
        if consume_control "$SIG_PREV"; then
            local old_i="$i"
            i=$((i-1)); [ "$i" -lt 0 ] && i=0
            player_log "PREVIOUS consumed before track start; moving from index $old_i to $i"
            continue
        fi

        while [ -f "$PAUSED_FILE" ]; do
            [ -f "$SIG_STOP" ] && break
            if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then break; fi
            sleep 1
        done
        [ -f "$SIG_STOP" ] && continue
        if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then continue; fi

        local entry name url
        entry="${lines[$i]}"
        name=$(printf '%s' "$entry" | cut -f1)
        url=$(printf '%s' "$entry" | cut -f2-)
        if [ -z "$name" ] || [ -z "$url" ]; then
            echo "[$(date '+%H:%M:%S')] Invalid playlist entry at index $i" >> "$STATE_DIR/loop.log"
            i=$((i+1)); continue
        fi

        printf '%s\n' "$folder" > "$FOLDER_FILE"
        printf '%s\n' "${display_indices[$i]}" > "$INDEX_FILE"
        printf '%s\n' "$i" > "$STATE_DIR/current_position"
        printf '%s\n' "$name" > "$FILE_FILE"
        set_playing 1
        rm -f "$PAUSED_FILE"
        player_log "NOW PLAYING [$((i+1))/$total] folder='$folder' track='$name'"
        player_log "CAST LOAD: sending track to Google Home"

        if ! cast_play_fast "$url"; then
            player_log "CAST LOAD WARNING: '$name' did not become active; retrying once"
            if ! cast_play_fast "$url"; then
                player_log "CAST LOAD FAILED TWICE: $name"
                i=$((i+1)); [ "$single" = "1" ] && break
                continue
            fi
        fi

        local seen_active=0 misses=0 startup_checks=0 load_retries=0 status
        local remaining="" end_checks=0
        while true; do
            if [ -f "$SIG_STOP" ]; then
                rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
                cast_stop; set_playing 0; return 0
            fi
            if consume_control "$SIG_NEXT"; then
                local old_i="$i"
                i=$((i+1))
                cancel_pending_cast_load
                player_log "NEXT received during playback: index $old_i -> $i"
                if [ "$i" -ge "$total" ]; then
                    player_log "NEXT: end of playlist reached; stopping Google Home"
                    cast_stop
                fi
                break
            fi
            if consume_control "$SIG_PREV"; then
                local old_i="$i"
                i=$((i-1)); [ "$i" -lt 0 ] && i=0
                cancel_pending_cast_load
                player_log "PREVIOUS received during playback: index $old_i -> $i"
                break
            fi
            if [ -f "$PAUSED_FILE" ]; then sleep 0.2; continue; fi

            status="$(cast_status)"
            if [ -z "$status" ]; then
                player_log "CAST STATUS: empty response; waiting for Google Home"
            elif printf '%s' "$status" | grep -Eiq 'PLAYING|BUFFERING|PAUSED'; then
                seen_active=1; misses=0; startup_checks=0
                remaining="$(cast_remaining_seconds "$status")"
                if printf '%s' "$status" | grep -Fq '(PLAYING)' && [[ "$remaining" =~ ^[0-9]+$ ]]; then
                    if [ "$remaining" -le 1 ]; then
                        end_checks=$((end_checks+1))
                        if [ "$end_checks" -ge 2 ]; then
                            player_log "TRACK END: Google Home reports ${remaining}s remaining; advancing from '$name'"
                            i=$((i+1)); break
                        fi
                    else
                        end_checks=0
                    fi
                else
                    end_checks=0
                fi
            elif [ "$seen_active" -eq 1 ]; then
                misses=$((misses+1))
                if [ "$misses" -ge 3 ]; then i=$((i+1)); break; fi
            else
                startup_checks=$((startup_checks+1))
                if [ "$startup_checks" -ge 15 ]; then
                    load_retries=$((load_retries+1))
                    if [ "$load_retries" -le 2 ] && cast_play_fast "$url"; then
                        startup_checks=0
                    else
                        player_log "PLAYBACK ERROR: track never became active after retries: $name"
                        i=$((i+1)); break
                    fi
                fi
            fi
            sleep 0.1
        done
        [ "$single" = "1" ] && break
    done

    # Scheduled playback must stay inside its selected folder/song.
    # Do not hand off to manual folder/song queues when this run completes.
    if [ "$no_queue" = "1" ]; then
        player_log "SCHEDULE PLAYBACK COMPLETE: queue handoff suppressed"
        set_playing 0
        return 0
    fi

    local qfile="$STATE_DIR/queue.txt"
    if [ -s "$qfile" ]; then
        local next_folder
        next_folder=$(head -1 "$qfile")
        sed -i '1d' "$qfile"
        if [ -n "$next_folder" ]; then run_loop "$next_folder" 0; return; fi
    fi

    local qsfile="$STATE_DIR/queue_songs.txt"
    if [ -s "$qsfile" ]; then
        local queued entry_folder entry_index
        queued=$(head -1 "$qsfile")
        sed -i '1d' "$qsfile"
        entry_folder=$(printf '%s' "$queued" | cut -f1)
        entry_index=$(printf '%s' "$queued" | cut -f2)
        if [ -n "$entry_folder" ] && [[ "$entry_index" =~ ^[0-9]+$ ]]; then
            run_loop "$entry_folder" "$entry_index" 1
            return
        fi
    fi
    set_playing 0
}
case "$1" in
    folders)     cmd_folders "$2" ;;
    songs)       cmd_songs "$2" "$3" ;;
    playlist)    cmd_playlist "$2" "$3" ;;
    urls)        cmd_urls "$2" "$3" ;;
    search)      cmd_search "$2" ;;
    play-one)    
        kill_loop
        : > "$STATE_DIR/queue.txt"
        setsid bash "$0" _run "$2" "$3" >/dev/null 2>&1 < /dev/null & echo $! > "$LOOP_PID_FILE" 
        ;;
    play-folder) 
        kill_loop
        : > "$STATE_DIR/queue.txt"
        setsid bash "$0" _run "$2" 0 >/dev/null 2>&1 < /dev/null & echo $! > "$LOOP_PID_FILE" 
        ;;
    _run)        run_loop "$2" "$3" "${4:-0}" ;;
    _loop)       run_loop "$2" 0 ;;
    _multi)      
        while IFS= read -r fld; do
            [ -z "$fld" ] && continue
            run_loop "$fld" 0
        done < "$2"
        ;;
    next)
        if request_control "$SIG_NEXT"; then player_log "CONTROL REQUEST: NEXT button/command received"; echo "next requested"; else player_log "CONTROL ERROR: could not queue NEXT"; echo "next request failed"; exit 1; fi
        ;;
    prev)
        if request_control "$SIG_PREV"; then player_log "CONTROL REQUEST: PREVIOUS button/command received"; echo "prev requested"; else player_log "CONTROL ERROR: could not queue PREVIOUS"; echo "prev request failed"; exit 1; fi
        ;;
    pause)
        if ! cast_pause; then
            player_log "CONTROL FAILED: PAUSE command was not accepted by Google Home"
            echo "Google Home pause command failed"
            exit 1
        fi
        set_playing 0
        touch "$PAUSED_FILE"
        echo "paused"
        ;;
    resume)
        if [ -f "$LOOP_PID_FILE" ] && kill -0 "$(cat "$LOOP_PID_FILE")" 2>/dev/null; then
            if ! cast_resume; then
                player_log "CONTROL FAILED: RESUME command was not accepted by Google Home"
                echo "Google Home resume command failed"
                exit 1
            fi
            set_playing 1
            rm -f "$PAUSED_FILE"
            echo "resumed"
        else
            echo "no active loop; use play-folder/play-one"
            exit 1
        fi
        ;;
    stop)
        if [ -f "$LOOP_PID_FILE" ] && kill -0 "$(cat "$LOOP_PID_FILE" 2>/dev/null)" 2>/dev/null; then
            touch "$SIG_STOP"
            echo "stop requested"
        else
            cast_stop
            set_playing 0
            rm -f "$SIG_STOP"
            echo "stopped"
        fi
        ;;
    queue)       cat "$STATE_DIR/queue.txt" 2>/dev/null || echo "" ;;
    setvol)      set_volume "$2" ;;
    getvol)      cast_retry volume ;;
    setip)       set_device_ip "$2" ;;
    getip)       get_device_ip ;;
    duration)    cmd_duration "$2" ;;
    clear-queue) rm -f "$STATE_DIR/queue.txt" "$STATE_DIR/queue_songs.txt" "$STATE_DIR/day_queue.txt" ;;
    battery)     cmd_battery ;;
    cast-time)
        cast_retry status
        ;;
    status)
        echo "folder: $(cat "$FOLDER_FILE")"
        echo "index: $(cat "$INDEX_FILE")"
        echo "file: $(cat "$FILE_FILE")"
        echo "playing: $(get_playing)"
        echo "paused: $([ -f "$PAUSED_FILE" ] && echo 1 || echo 0)"
        echo "volume: $(get_volume)"
        ;;
    _run_day_queue)
        DAYQ="$STATE_DIR/day_queue.txt"
        [ ! -s "$DAYQ" ] && { set_playing 0; exit 0; }
        
        # Read the tab-separated file into an array
        mapfile -t lines < <(shuf "$DAYQ")
        # Persist the shuffled Day Collection order for Upcoming Songs.
        printf '%s\n' "${lines[@]}" > "$STATE_DIR/active_playlist.tsv"
        printf "day\n" > "$STATE_DIR/active_playlist_mode"
        printf '0\n' > "$STATE_DIR/current_position"
        total=${#lines[@]}
        [ "$total" -eq 0 ] && { set_playing 0; exit 0; }
        
        rm -f "$SIG_STOP"
        i=0
        while [ "$i" -ge 0 ] && [ "$i" -lt "$total" ]; do
            if [ -f "$SIG_STOP" ]; then rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"; cast_stop; set_playing 0; exit 0; fi
            if consume_control "$SIG_NEXT"; then
                i=$((i+1))
                [ "$i" -ge "$total" ] && cast_stop
                continue
            fi
            if consume_control "$SIG_PREV"; then
                i=$((i-1)); [ "$i" -lt 0 ] && i=0
                continue
            fi

            while [ -f "$PAUSED_FILE" ]; do
                [ -f "$SIG_STOP" ] && break
                if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then break; fi
                sleep 1
            done
            if [ -f "$SIG_STOP" ]; then continue; fi
            if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then continue; fi

            entry="${lines[$i]}"
            fld=$(printf '%s' "$entry" | cut -f1)
            url=$(printf '%s' "$entry" | cut -f2)
            name=$(basename "$url")

            echo "$fld" > "$FOLDER_FILE"; echo "$i" > "$INDEX_FILE"; echo "$name" > "$FILE_FILE"
            echo "$i" > "$STATE_DIR/current_position"
            set_playing 1
            rm -f "$PAUSED_FILE"

            echo "[$(date '+%H:%M:%S')] DayAll [$((i+1))/$total]: $name" >> "$STATE_DIR/loop.log"
            
            if ! cast_play_fast "$url"; then
                player_log "DAY QUEUE LOAD WARNING: '$name' did not become active; retrying once"
                if ! cast_play_fast "$url"; then
                    player_log "DAY QUEUE LOAD FAILED TWICE: $name"
                    i=$((i+1))
                    continue
                fi
            fi

            seen_active=0; misses=0; startup_checks=0; load_retries=0; status=""
            remaining=""; end_checks=0
            while true; do
                if [ -f "$SIG_STOP" ]; then
                    rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
                    cast_stop; set_playing 0; exit 0
                fi
                if consume_control "$SIG_NEXT"; then
                    i=$((i+1))
                    [ "$i" -ge "$total" ] && cast_stop
                    break
                fi
                if consume_control "$SIG_PREV"; then
                    i=$((i-1)); [ "$i" -lt 0 ] && i=0
                    break
                fi
                if [ -f "$PAUSED_FILE" ]; then sleep 1; continue; fi

                status="$(cast_status)"
                if printf '%s' "$status" | grep -Eiq 'PLAYING|BUFFERING|PAUSED'; then
                    seen_active=1; misses=0; startup_checks=0
                    remaining="$(cast_remaining_seconds "$status")"
                    if printf '%s' "$status" | grep -Fq '(PLAYING)' && [[ "$remaining" =~ ^[0-9]+$ ]]; then
                        if [ "$remaining" -le 1 ]; then
                            end_checks=$((end_checks+1))
                            if [ "$end_checks" -ge 2 ]; then
                                player_log "DAY QUEUE TRACK END: Google Home reports ${remaining}s remaining; advancing"
                                i=$((i+1)); break
                            fi
                        else
                            end_checks=0
                        fi
                    else
                        end_checks=0
                    fi
                elif [ "$seen_active" -eq 1 ]; then
                    misses=$((misses+1))
                    if [ "$misses" -ge 3 ]; then i=$((i+1)); break; fi
                else
                    startup_checks=$((startup_checks+1))
                    if [ "$startup_checks" -ge 15 ]; then
                        load_retries=$((load_retries+1))
                        if [ "$load_retries" -le 2 ] && cast_play_fast "$url"; then
                            startup_checks=0
                        else
                            echo "[$(date '+%H:%M:%S')] Day queue track never became active: $name" >> "$STATE_DIR/loop.log"
                            i=$((i+1)); break
                        fi
                    fi
                fi
                sleep 1
            done
        done
        rm -f "$DAYQ"
        set_playing 0
        ;;
    kill-loop)   kill_loop ;;
esac
\r'/}"
    if [[ ! "$url" =~ ^https?://[^[:space:]]+$ ]]; then
        player_log "CAST LOAD ERROR: invalid stream URL"
        return 2
    fi

    # Refresh the speaker's DHCP address by its stable MAC before every
    # load. Otherwise a stale saved IP can make Cast load silently hang.
    refreshed_ip="$(find_google_home_ip_by_mac 2>/dev/null)" || refreshed_ip=""
    if [ -n "$refreshed_ip" ] && [ "$refreshed_ip" != "$DEVICE_IP" ]; then
        player_log "CAST RECOVERY: refreshing Google Home IP $DEVICE_IP -> $refreshed_ip before load"
        save_device_ip "$refreshed_ip"
    fi

    cancel_pending_cast_load
    cast_retry load "$url" >/dev/null 2>&1 &
    CAST_LOAD_PID=$!
    # Give the CLI a brief opportunity to send the Cast request, but never
    # wait for its slow response. The playback loop monitors actual status.
    sleep 0.25
    if ! kill -0 "$CAST_LOAD_PID" 2>/dev/null; then
        wait "$CAST_LOAD_PID"
        rc=$?
        CAST_LOAD_PID=""
        return "$rc"
    fi
    player_log "CAST LOAD: request dispatched; monitoring playback asynchronously"
    return 0
}

cast_pause()  { cast_retry pause >/dev/null 2>&1; }
cast_resume() { cast_retry unpause >/dev/null 2>&1; }
cast_stop()   { cast_retry stop >/dev/null 2>&1; }
cast_status() { cast_retry status 2>&1; }

# go-chromecast reports live playback time as remaining/total seconds.
cast_remaining_seconds() {
    printf '%s\n' "$1" | sed -nE 's/.*time remaining=([0-9]+)s\/[0-9]+s.*/\1/p' | head -1
}

is_playing() {
    cast_status | grep -q "(PLAYING)"
}

cast_vol() {
    local v=$1
    local f=$(python3 -c "print(f'{$v/100:.2f}')")
    cast_retry volume "$f"
}

key_of() { echo -n "$1" | md5sum | cut -d' ' -f1; }

get_stream_base_url() {
    local local_ip=""
    if [ -n "$DEVICE_IP" ] && command -v ip >/dev/null 2>&1; then
        local_ip=$(ip route get "$DEVICE_IP" 2>/dev/null | awk '{
            for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}
        }')
    fi
    if [ -z "$local_ip" ] && command -v ip >/dev/null 2>&1; then
        local_ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{
            for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}
        }')
    fi
    if [[ "$local_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf 'http://%s:%s' "$local_ip" "${PLAYER_RCLONE_HTTP_PORT:-8080}"
    else
        printf '%s' "$BASE_URL"
    fi
}

build_cache() {
    local folder="$1" key out tmp rpath
    key=$(key_of "$folder")
    out="$CACHE_DIR/songs_${key}.tsv"
    tmp="${out}.tmp.$$"
    rpath="$(rclone_path "$folder")/"
    [ "$folder" = "$ROOT_LABEL" ] && rpath="$(rclone_path)/"

    local stream_base stream_prefix
    stream_base="$(get_stream_base_url)"
    if [[ "$stream_base" == http://* ]]; then
        stream_prefix=""
    else
        stream_prefix="$BASE_PATH"
    fi
    if ! rclone --config "$RCLONE_CFG" lsf "$rpath" --files-only 2>/dev/null | \
        FOLDER="$folder" BASE_URL="$stream_base" URL_PATH_PREFIX="$stream_prefix" ROOT_LABEL="$ROOT_LABEL" python3 -c '
import os, sys, urllib.parse, re
folder = os.environ["FOLDER"]
base = os.environ["BASE_URL"]
prefix = os.environ["URL_PATH_PREFIX"].strip("/")
root = os.environ["ROOT_LABEL"]
rows = []
for line in sys.stdin:
    name = line.rstrip("\n")
    if not name: continue
    encoded_name = urllib.parse.quote(name, safe="")
    path_prefix = f"/{prefix}" if prefix else ""
    if folder == root:
        url = f"{base}{path_prefix}/{encoded_name}"
    else:
        encoded_folder = urllib.parse.quote(folder, safe="")
        url = f"{base}{path_prefix}/{encoded_folder}/{encoded_name}"
    def natural_key(value):
        return [int(part) if part.isdigit() else part.casefold()
                for part in re.split(r"(\d+)", value)]
    rows.append((name, url))
rows.sort(key=lambda row: natural_key(row[0]))
for name, url in rows:
    print(f"{name}\t{url}")
' > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$out"
}
ensure_cache() {
    local folder="$1" force="$2"
    local out="$CACHE_DIR/songs_$(key_of "$folder").tsv"
    local stream_base previous_stream_base age refresh_lock
    stream_base="$(get_stream_base_url)"
    previous_stream_base="$(cat "$STATE_DIR/stream_base_url" 2>/dev/null)"
    if [ "$stream_base" != "$previous_stream_base" ]; then
        # URLs contain the LAN server address; never serve an old cache after it changes.
        force="refresh"
        printf '%s\n' "$stream_base" > "$STATE_DIR/stream_base_url"
    fi

    if [ "$force" = "refresh" ] || [ ! -s "$out" ]; then
        if ! build_cache "$folder"; then
            [ -s "$out" ] && return 0
            return 1
        fi
        return 0
    fi

    age=$(( $(date +%s) - $(stat -c %Y "$out" 2>/dev/null || echo 0) ))
    if [ "$age" -gt "$CACHE_TTL" ]; then
        # Serve the last complete playlist immediately; refresh it atomically in background.
        refresh_lock="${out}.refresh.lock"
        if mkdir "$refresh_lock" 2>/dev/null; then
            (
                if ! build_cache "$folder"; then
                    player_log "CACHE REFRESH WARNING: keeping previous playlist for '$folder'"
                fi
                rmdir "$refresh_lock" 2>/dev/null
            ) >/dev/null 2>&1 </dev/null &
        fi
    fi
    return 0
}

cmd_folders() {
    local out="$CACHE_DIR/folders.txt" force="$1"
    if [ "$force" = "refresh" ] || [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt "$CACHE_TTL" ]; then
        local dirs_tmp="${out}.dirs.$$" files_tmp="${out}.files.$$" sorted_tmp="${out}.sorted.$$"
        if ! rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --dirs-only 2>/dev/null > "$dirs_tmp"; then
            rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
            [ -f "$out" ] && cat "$out"
            return 0
        fi
        if ! rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --files-only 2>/dev/null > "$files_tmp"; then
            rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
            [ -f "$out" ] && cat "$out"
            return 0
        fi
        sed -i 's|/$||' "$dirs_tmp"
        sort -f -V "$dirs_tmp" > "$sorted_tmp"
        if [ -s "$files_tmp" ]; then
            { printf '%s\n' "$ROOT_LABEL"; cat "$sorted_tmp"; } > "${out}.tmp.$$"
        else
            cat "$sorted_tmp" > "${out}.tmp.$$"
        fi
        mv "${out}.tmp.$$" "$out"
        rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
    fi
    cat "$out"
}

cmd_playlist() {
    local folder="$1"
    ensure_cache "$folder" "$2" || return 1
    python3 -c '
import json,sys
rows=[]
with open(sys.argv[1], encoding="utf-8") as f:
    for index,line in enumerate(f):
        parts=line.rstrip("\n").split("\t",1)
        if len(parts)==2:
            rows.append({"index":index,"name":parts[0],"url":parts[1]})
print(json.dumps(rows, ensure_ascii=False))
' "$CACHE_DIR/songs_$(key_of "$folder").tsv"
}

cmd_songs() { ensure_cache "$1" "$2"; cut -f1 "$CACHE_DIR/songs_$(key_of "$1").tsv"; }
cmd_urls()  { ensure_cache "$1" "$2"; cut -f2 "$CACHE_DIR/songs_$(key_of "$1").tsv"; }

cmd_search() {
    local out="$CACHE_DIR/all.txt" tmp="${CACHE_DIR}/all.txt.tmp.$$"
    if [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt 1800 ]; then
        if rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --recursive --files-only 2>/dev/null > "$tmp"; then
            mv "$tmp" "$out"
        else
            rm -f "$tmp"
            [ -f "$out" ] || return 1
        fi
    fi
    grep -iF -- "$1" "$out"
}


cmd_battery() {
    local out=$(termux-battery-status 2>/dev/null)
    if [ -z "$out" ]; then
        echo '{"percentage":0,"status":"UNKNOWN","plugged":"UNPLUGGED"}'
        return
    fi
    echo "$out"
}


set_device_ip() {
    local newip="$1"
    if ! python3 -c 'import ipaddress,sys; ip=ipaddress.ip_address(sys.argv[1]); assert ip.version == 4 and ip.is_private' "$newip" >/dev/null 2>&1; then
        echo "ERROR: enter a valid private IPv4 address"
        return 1
    fi
    save_device_ip "$newip"
    echo "IP set to $newip"
}

get_device_ip() {
    if discover_cast_ip; then
        echo "$DEVICE_IP"
    else
        echo "Not Found"
        return 1
    fi
}

auto_detect_ip() {
    discover_cast_ip || true
}

cmd_duration() {
    local url="$1"
    # Use ffprobe to read the length of the audio file remotely without downloading it
    local dur=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$url" 2>/dev/null)
    if [ -n "$dur" ]; then
        echo "$dur"
    else
        echo "0"
    fi
}

set_playing() { echo "$1" > "$PLAYING_FILE"; }
get_playing() { cat "$PLAYING_FILE" 2>/dev/null || echo "0"; }
get_volume()  { cat "$VOLUME_FILE" 2>/dev/null || echo "60"; }
set_volume() {
    local value="$1"
    if ! [[ "$value" =~ ^[0-9]+$ ]] || [ "$value" -lt 0 ] || [ "$value" -gt 100 ]; then
        echo "ERROR: volume must be a whole number from 0 to 100" >&2
        return 2
    fi
    if cast_vol "$value"; then
        printf '%s\n' "$value" > "$VOLUME_FILE"
        echo "Volume set to ${value}%"
    else
        echo "ERROR: Google Home volume update failed; saved volume was not changed" >&2
        return 1
    fi
}

# Count navigation presses instead of touch flags, which collapse rapid taps.
request_control() {
    local file="$1" lock="${1}.lock" owner n tries=0
    while ! mkdir "$lock" 2>/dev/null; do
        owner=$(cat "$lock/pid" 2>/dev/null)
        if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$lock" 2>/dev/null; continue; fi
        tries=$((tries+1)); [ "$tries" -gt 200 ] && { player_log "CONTROL ERROR: timed out acquiring request lock for $file"; return 1; }
        sleep 0.01
    done
    printf '%s\n' "$$" > "$lock/pid"
    n=$(cat "$file" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] || n=0
    printf '%s\n' "$((n+1))" > "${file}.tmp.$$"
    mv "${file}.tmp.$$" "$file"
    rm -f "$lock/pid"
    rmdir "$lock" 2>/dev/null
}
has_control() {
    local n
    n=$(cat "$1" 2>/dev/null)
    [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt 0 ]
}
consume_control() {
    local file="$1" lock="${1}.lock" owner n result=1 tries=0
    while ! mkdir "$lock" 2>/dev/null; do
        owner=$(cat "$lock/pid" 2>/dev/null)
        if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$lock" 2>/dev/null; continue; fi
        tries=$((tries+1)); [ "$tries" -gt 100 ] && return 1
        sleep 0.01
    done
    printf '%s\n' "$$" > "$lock/pid"
    n=$(cat "$file" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] || n=0
    if [ "$n" -gt 0 ]; then
        n=$((n-1))
        printf '%s\n' "$n" > "${file}.tmp.$$"
        mv "${file}.tmp.$$" "$file"
        result=0
    fi
    rm -f "$lock/pid"
    rmdir "$lock" 2>/dev/null
    return "$result"
}
kill_loop() {
    local pid=""
    if [ -f "$LOOP_PID_FILE" ]; then
        pid=$(cat "$LOOP_PID_FILE" 2>/dev/null)
        [ -n "$pid" ] && kill "$pid" 2>/dev/null
        [ -n "$pid" ] && pkill -P "$pid" 2>/dev/null
    fi
    rm -f "$LOOP_PID_FILE" "$SIG_NEXT" "$SIG_PREV" "$SIG_STOP" "$PAUSED_FILE"
}

run_loop() {
    local folder="$1" start="$2" single="${3:-0}" no_queue="${4:-0}"
    ensure_cache "$folder" || {
        player_log "ERROR: Could not refresh song list for folder: $folder"
        set_playing 0
        return 1
    }
    local tsv="$CACHE_DIR/songs_$(key_of "$folder").tsv"
    [ -s "$tsv" ] || { set_playing 0; return 0; }
    mapfile -t lines < "$tsv"
    local -a display_indices=()
    local total=${#lines[@]}

    # Shuffle exactly once, retaining original indexes for correct UI highlighting.
    if [ "$start" = "random" ]; then
        local -a original_lines=() order=()
        original_lines=("${lines[@]}")
        mapfile -t order < <(shuf -i 0-$((total-1)))
        lines=()
        for original_index in "${order[@]}"; do
            lines+=("${original_lines[$original_index]}")
            display_indices+=("$original_index")
        done
        start=0
    else
        for ((n=0; n<total; n++)); do display_indices+=("$n"); done
    fi
    [ "$total" -eq 0 ] && { set_playing 0; return 0; }
    # Persist exact order for Upcoming Songs, including random mode.
    printf '%s\n' "${lines[@]}" > "$STATE_DIR/active_playlist.tsv"
    printf "folder\n" > "$STATE_DIR/active_playlist_mode"
    printf '0\n' > "$STATE_DIR/current_position"
    [[ "$start" =~ ^[0-9]+$ ]] || start=0
    [ "$start" -lt "$total" ] || { set_playing 0; return 0; }

    rm -f "$SIG_STOP"
    local i="$start"
    while [ "$i" -ge 0 ] && [ "$i" -lt "$total" ]; do
        if [ -f "$SIG_STOP" ]; then
            rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
            cast_stop; set_playing 0; return 0
        fi
        if consume_control "$SIG_NEXT"; then
            player_log "NEXT consumed before track start; moving from index $i to $((i+1))"
            i=$((i+1)); continue
        fi
        if consume_control "$SIG_PREV"; then
            local old_i="$i"
            i=$((i-1)); [ "$i" -lt 0 ] && i=0
            player_log "PREVIOUS consumed before track start; moving from index $old_i to $i"
            continue
        fi

        while [ -f "$PAUSED_FILE" ]; do
            [ -f "$SIG_STOP" ] && break
            if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then break; fi
            sleep 1
        done
        [ -f "$SIG_STOP" ] && continue
        if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then continue; fi

        local entry name url
        entry="${lines[$i]}"
        name=$(printf '%s' "$entry" | cut -f1)
        url=$(printf '%s' "$entry" | cut -f2-)
        if [ -z "$name" ] || [ -z "$url" ]; then
            echo "[$(date '+%H:%M:%S')] Invalid playlist entry at index $i" >> "$STATE_DIR/loop.log"
            i=$((i+1)); continue
        fi

        printf '%s\n' "$folder" > "$FOLDER_FILE"
        printf '%s\n' "${display_indices[$i]}" > "$INDEX_FILE"
        printf '%s\n' "$i" > "$STATE_DIR/current_position"
        printf '%s\n' "$name" > "$FILE_FILE"
        set_playing 1
        rm -f "$PAUSED_FILE"
        player_log "NOW PLAYING [$((i+1))/$total] folder='$folder' track='$name'"
        player_log "CAST LOAD: sending track to Google Home"

        if ! cast_play_fast "$url"; then
            player_log "CAST LOAD WARNING: '$name' did not become active; retrying once"
            if ! cast_play_fast "$url"; then
                player_log "CAST LOAD FAILED TWICE: $name"
                i=$((i+1)); [ "$single" = "1" ] && break
                continue
            fi
        fi

        local seen_active=0 misses=0 startup_checks=0 load_retries=0 status
        local remaining="" end_checks=0
        while true; do
            if [ -f "$SIG_STOP" ]; then
                rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
                cast_stop; set_playing 0; return 0
            fi
            if consume_control "$SIG_NEXT"; then
                local old_i="$i"
                i=$((i+1))
                cancel_pending_cast_load
                player_log "NEXT received during playback: index $old_i -> $i"
                if [ "$i" -ge "$total" ]; then
                    player_log "NEXT: end of playlist reached; stopping Google Home"
                    cast_stop
                fi
                break
            fi
            if consume_control "$SIG_PREV"; then
                local old_i="$i"
                i=$((i-1)); [ "$i" -lt 0 ] && i=0
                cancel_pending_cast_load
                player_log "PREVIOUS received during playback: index $old_i -> $i"
                break
            fi
            if [ -f "$PAUSED_FILE" ]; then sleep 0.2; continue; fi

            status="$(cast_status)"
            if [ -z "$status" ]; then
                player_log "CAST STATUS: empty response; waiting for Google Home"
            elif printf '%s' "$status" | grep -Eiq 'PLAYING|BUFFERING|PAUSED'; then
                seen_active=1; misses=0; startup_checks=0
                remaining="$(cast_remaining_seconds "$status")"
                if printf '%s' "$status" | grep -Fq '(PLAYING)' && [[ "$remaining" =~ ^[0-9]+$ ]]; then
                    if [ "$remaining" -le 1 ]; then
                        end_checks=$((end_checks+1))
                        if [ "$end_checks" -ge 2 ]; then
                            player_log "TRACK END: Google Home reports ${remaining}s remaining; advancing from '$name'"
                            i=$((i+1)); break
                        fi
                    else
                        end_checks=0
                    fi
                else
                    end_checks=0
                fi
            elif [ "$seen_active" -eq 1 ]; then
                misses=$((misses+1))
                if [ "$misses" -ge 3 ]; then i=$((i+1)); break; fi
            else
                startup_checks=$((startup_checks+1))
                if [ "$startup_checks" -ge 15 ]; then
                    load_retries=$((load_retries+1))
                    if [ "$load_retries" -le 2 ] && cast_play_fast "$url"; then
                        startup_checks=0
                    else
                        player_log "PLAYBACK ERROR: track never became active after retries: $name"
                        i=$((i+1)); break
                    fi
                fi
            fi
            sleep 0.1
        done
        [ "$single" = "1" ] && break
    done

    # Scheduled playback must stay inside its selected folder/song.
    # Do not hand off to manual folder/song queues when this run completes.
    if [ "$no_queue" = "1" ]; then
        player_log "SCHEDULE PLAYBACK COMPLETE: queue handoff suppressed"
        set_playing 0
        return 0
    fi

    local qfile="$STATE_DIR/queue.txt"
    if [ -s "$qfile" ]; then
        local next_folder
        next_folder=$(head -1 "$qfile")
        sed -i '1d' "$qfile"
        if [ -n "$next_folder" ]; then run_loop "$next_folder" 0; return; fi
    fi

    local qsfile="$STATE_DIR/queue_songs.txt"
    if [ -s "$qsfile" ]; then
        local queued entry_folder entry_index
        queued=$(head -1 "$qsfile")
        sed -i '1d' "$qsfile"
        entry_folder=$(printf '%s' "$queued" | cut -f1)
        entry_index=$(printf '%s' "$queued" | cut -f2)
        if [ -n "$entry_folder" ] && [[ "$entry_index" =~ ^[0-9]+$ ]]; then
            run_loop "$entry_folder" "$entry_index" 1
            return
        fi
    fi
    set_playing 0
}
case "$1" in
    folders)     cmd_folders "$2" ;;
    songs)       cmd_songs "$2" "$3" ;;
    playlist)    cmd_playlist "$2" "$3" ;;
    urls)        cmd_urls "$2" "$3" ;;
    search)      cmd_search "$2" ;;
    play-one)    
        kill_loop
        : > "$STATE_DIR/queue.txt"
        setsid bash "$0" _run "$2" "$3" >/dev/null 2>&1 < /dev/null & echo $! > "$LOOP_PID_FILE" 
        ;;
    play-folder) 
        kill_loop
        : > "$STATE_DIR/queue.txt"
        setsid bash "$0" _run "$2" 0 >/dev/null 2>&1 < /dev/null & echo $! > "$LOOP_PID_FILE" 
        ;;
    _run)        run_loop "$2" "$3" "${4:-0}" ;;
    _loop)       run_loop "$2" 0 ;;
    _multi)      
        while IFS= read -r fld; do
            [ -z "$fld" ] && continue
            run_loop "$fld" 0
        done < "$2"
        ;;
    next)
        if request_control "$SIG_NEXT"; then player_log "CONTROL REQUEST: NEXT button/command received"; echo "next requested"; else player_log "CONTROL ERROR: could not queue NEXT"; echo "next request failed"; exit 1; fi
        ;;
    prev)
        if request_control "$SIG_PREV"; then player_log "CONTROL REQUEST: PREVIOUS button/command received"; echo "prev requested"; else player_log "CONTROL ERROR: could not queue PREVIOUS"; echo "prev request failed"; exit 1; fi
        ;;
    pause)
        if ! cast_pause; then
            player_log "CONTROL FAILED: PAUSE command was not accepted by Google Home"
            echo "Google Home pause command failed"
            exit 1
        fi
        set_playing 0
        touch "$PAUSED_FILE"
        echo "paused"
        ;;
    resume)
        if [ -f "$LOOP_PID_FILE" ] && kill -0 "$(cat "$LOOP_PID_FILE")" 2>/dev/null; then
            if ! cast_resume; then
                player_log "CONTROL FAILED: RESUME command was not accepted by Google Home"
                echo "Google Home resume command failed"
                exit 1
            fi
            set_playing 1
            rm -f "$PAUSED_FILE"
            echo "resumed"
        else
            echo "no active loop; use play-folder/play-one"
            exit 1
        fi
        ;;
    stop)
        if [ -f "$LOOP_PID_FILE" ] && kill -0 "$(cat "$LOOP_PID_FILE" 2>/dev/null)" 2>/dev/null; then
            touch "$SIG_STOP"
            echo "stop requested"
        else
            cast_stop
            set_playing 0
            rm -f "$SIG_STOP"
            echo "stopped"
        fi
        ;;
    queue)       cat "$STATE_DIR/queue.txt" 2>/dev/null || echo "" ;;
    setvol)      set_volume "$2" ;;
    getvol)      cast_retry volume ;;
    setip)       set_device_ip "$2" ;;
    getip)       get_device_ip ;;
    duration)    cmd_duration "$2" ;;
    clear-queue) rm -f "$STATE_DIR/queue.txt" "$STATE_DIR/queue_songs.txt" "$STATE_DIR/day_queue.txt" ;;
    battery)     cmd_battery ;;
    cast-time)
        cast_retry status
        ;;
    status)
        echo "folder: $(cat "$FOLDER_FILE")"
        echo "index: $(cat "$INDEX_FILE")"
        echo "file: $(cat "$FILE_FILE")"
        echo "playing: $(get_playing)"
        echo "paused: $([ -f "$PAUSED_FILE" ] && echo 1 || echo 0)"
        echo "volume: $(get_volume)"
        ;;
    _run_day_queue)
        DAYQ="$STATE_DIR/day_queue.txt"
        [ ! -s "$DAYQ" ] && { set_playing 0; exit 0; }
        
        # Read the tab-separated file into an array
        mapfile -t lines < <(shuf "$DAYQ")
        # Persist the shuffled Day Collection order for Upcoming Songs.
        printf '%s\n' "${lines[@]}" > "$STATE_DIR/active_playlist.tsv"
        printf "day\n" > "$STATE_DIR/active_playlist_mode"
        printf '0\n' > "$STATE_DIR/current_position"
        total=${#lines[@]}
        [ "$total" -eq 0 ] && { set_playing 0; exit 0; }
        
        rm -f "$SIG_STOP"
        i=0
        while [ "$i" -ge 0 ] && [ "$i" -lt "$total" ]; do
            if [ -f "$SIG_STOP" ]; then rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"; cast_stop; set_playing 0; exit 0; fi
            if consume_control "$SIG_NEXT"; then
                i=$((i+1))
                [ "$i" -ge "$total" ] && cast_stop
                continue
            fi
            if consume_control "$SIG_PREV"; then
                i=$((i-1)); [ "$i" -lt 0 ] && i=0
                continue
            fi

            while [ -f "$PAUSED_FILE" ]; do
                [ -f "$SIG_STOP" ] && break
                if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then break; fi
                sleep 1
            done
            if [ -f "$SIG_STOP" ]; then continue; fi
            if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then continue; fi

            entry="${lines[$i]}"
            fld=$(printf '%s' "$entry" | cut -f1)
            url=$(printf '%s' "$entry" | cut -f2)
            name=$(basename "$url")

            echo "$fld" > "$FOLDER_FILE"; echo "$i" > "$INDEX_FILE"; echo "$name" > "$FILE_FILE"
            echo "$i" > "$STATE_DIR/current_position"
            set_playing 1
            rm -f "$PAUSED_FILE"

            echo "[$(date '+%H:%M:%S')] DayAll [$((i+1))/$total]: $name" >> "$STATE_DIR/loop.log"
            
            if ! cast_play_fast "$url"; then
                player_log "DAY QUEUE LOAD WARNING: '$name' did not become active; retrying once"
                if ! cast_play_fast "$url"; then
                    player_log "DAY QUEUE LOAD FAILED TWICE: $name"
                    i=$((i+1))
                    continue
                fi
            fi

            seen_active=0; misses=0; startup_checks=0; load_retries=0; status=""
            remaining=""; end_checks=0
            while true; do
                if [ -f "$SIG_STOP" ]; then
                    rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
                    cast_stop; set_playing 0; exit 0
                fi
                if consume_control "$SIG_NEXT"; then
                    i=$((i+1))
                    [ "$i" -ge "$total" ] && cast_stop
                    break
                fi
                if consume_control "$SIG_PREV"; then
                    i=$((i-1)); [ "$i" -lt 0 ] && i=0
                    break
                fi
                if [ -f "$PAUSED_FILE" ]; then sleep 1; continue; fi

                status="$(cast_status)"
                if printf '%s' "$status" | grep -Eiq 'PLAYING|BUFFERING|PAUSED'; then
                    seen_active=1; misses=0; startup_checks=0
                    remaining="$(cast_remaining_seconds "$status")"
                    if printf '%s' "$status" | grep -Fq '(PLAYING)' && [[ "$remaining" =~ ^[0-9]+$ ]]; then
                        if [ "$remaining" -le 1 ]; then
                            end_checks=$((end_checks+1))
                            if [ "$end_checks" -ge 2 ]; then
                                player_log "DAY QUEUE TRACK END: Google Home reports ${remaining}s remaining; advancing"
                                i=$((i+1)); break
                            fi
                        else
                            end_checks=0
                        fi
                    else
                        end_checks=0
                    fi
                elif [ "$seen_active" -eq 1 ]; then
                    misses=$((misses+1))
                    if [ "$misses" -ge 3 ]; then i=$((i+1)); break; fi
                else
                    startup_checks=$((startup_checks+1))
                    if [ "$startup_checks" -ge 15 ]; then
                        load_retries=$((load_retries+1))
                        if [ "$load_retries" -le 2 ] && cast_play_fast "$url"; then
                            startup_checks=0
                        else
                            echo "[$(date '+%H:%M:%S')] Day queue track never became active: $name" >> "$STATE_DIR/loop.log"
                            i=$((i+1)); break
                        fi
                    fi
                fi
                sleep 1
            done
        done
        rm -f "$DAYQ"
        set_playing 0
        ;;
    kill-loop)   kill_loop ;;
esac
\r'/}"
    if [[ ! "$url" =~ ^https?://[^[:space:]]+$ ]]; then
        player_log "CAST LOAD ERROR: invalid stream URL"
        return 2
    fi

    # Refresh the speaker's DHCP address by its stable MAC before every
    # load. Otherwise a stale saved IP can make Cast load silently hang.
    refreshed_ip="$(find_google_home_ip_by_mac 2>/dev/null)" || refreshed_ip=""
    if [ -n "$refreshed_ip" ] && [ "$refreshed_ip" != "$DEVICE_IP" ]; then
        player_log "CAST RECOVERY: refreshing Google Home IP $DEVICE_IP -> $refreshed_ip before load"
        save_device_ip "$refreshed_ip"
    fi

    cancel_pending_cast_load
    cast_retry load "$url" >/dev/null 2>&1 &
    CAST_LOAD_PID=$!
    # Give the CLI a brief opportunity to send the Cast request, but never
    # wait for its slow response. The playback loop monitors actual status.
    sleep 0.25
    if ! kill -0 "$CAST_LOAD_PID" 2>/dev/null; then
        wait "$CAST_LOAD_PID"
        rc=$?
        CAST_LOAD_PID=""
        return "$rc"
    fi
    player_log "CAST LOAD: request dispatched; monitoring playback asynchronously"
    return 0
}

cast_pause()  { cast_retry pause >/dev/null 2>&1; }
cast_resume() { cast_retry unpause >/dev/null 2>&1; }
cast_stop()   { cast_retry stop >/dev/null 2>&1; }
cast_status() { cast_retry status 2>&1; }

# go-chromecast reports live playback time as remaining/total seconds.
cast_remaining_seconds() {
    printf '%s\n' "$1" | sed -nE 's/.*time remaining=([0-9]+)s\/[0-9]+s.*/\1/p' | head -1
}

is_playing() {
    cast_status | grep -q "(PLAYING)"
}

cast_vol() {
    local v=$1
    local f=$(python3 -c "print(f'{$v/100:.2f}')")
    cast_retry volume "$f"
}

key_of() { echo -n "$1" | md5sum | cut -d' ' -f1; }

get_stream_base_url() {
    local local_ip=""
    if [ -n "$DEVICE_IP" ] && command -v ip >/dev/null 2>&1; then
        local_ip=$(ip route get "$DEVICE_IP" 2>/dev/null | awk '{
            for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}
        }')
    fi
    if [ -z "$local_ip" ] && command -v ip >/dev/null 2>&1; then
        local_ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{
            for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}
        }')
    fi
    if [[ "$local_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf 'http://%s:%s' "$local_ip" "${PLAYER_RCLONE_HTTP_PORT:-8080}"
    else
        printf '%s' "$BASE_URL"
    fi
}

build_cache() {
    local folder="$1" key out tmp rpath
    key=$(key_of "$folder")
    out="$CACHE_DIR/songs_${key}.tsv"
    tmp="${out}.tmp.$$"
    rpath="$(rclone_path "$folder")/"
    [ "$folder" = "$ROOT_LABEL" ] && rpath="$(rclone_path)/"

    local stream_base stream_prefix
    stream_base="$(get_stream_base_url)"
    if [[ "$stream_base" == http://* ]]; then
        stream_prefix=""
    else
        stream_prefix="$BASE_PATH"
    fi
    if ! rclone --config "$RCLONE_CFG" lsf "$rpath" --files-only 2>/dev/null | \
        FOLDER="$folder" BASE_URL="$stream_base" URL_PATH_PREFIX="$stream_prefix" ROOT_LABEL="$ROOT_LABEL" python3 -c '
import os, sys, urllib.parse, re
folder = os.environ["FOLDER"]
base = os.environ["BASE_URL"]
prefix = os.environ["URL_PATH_PREFIX"].strip("/")
root = os.environ["ROOT_LABEL"]
rows = []
for line in sys.stdin:
    name = line.rstrip("\n")
    if not name: continue
    encoded_name = urllib.parse.quote(name, safe="")
    path_prefix = f"/{prefix}" if prefix else ""
    if folder == root:
        url = f"{base}{path_prefix}/{encoded_name}"
    else:
        encoded_folder = urllib.parse.quote(folder, safe="")
        url = f"{base}{path_prefix}/{encoded_folder}/{encoded_name}"
    def natural_key(value):
        return [int(part) if part.isdigit() else part.casefold()
                for part in re.split(r"(\d+)", value)]
    rows.append((name, url))
rows.sort(key=lambda row: natural_key(row[0]))
for name, url in rows:
    print(f"{name}\t{url}")
' > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$out"
}
ensure_cache() {
    local folder="$1" force="$2"
    local out="$CACHE_DIR/songs_$(key_of "$folder").tsv"
    local stream_base previous_stream_base age refresh_lock
    stream_base="$(get_stream_base_url)"
    previous_stream_base="$(cat "$STATE_DIR/stream_base_url" 2>/dev/null)"
    if [ "$stream_base" != "$previous_stream_base" ]; then
        # URLs contain the LAN server address; never serve an old cache after it changes.
        force="refresh"
        printf '%s\n' "$stream_base" > "$STATE_DIR/stream_base_url"
    fi

    if [ "$force" = "refresh" ] || [ ! -s "$out" ]; then
        if ! build_cache "$folder"; then
            [ -s "$out" ] && return 0
            return 1
        fi
        return 0
    fi

    age=$(( $(date +%s) - $(stat -c %Y "$out" 2>/dev/null || echo 0) ))
    if [ "$age" -gt "$CACHE_TTL" ]; then
        # Serve the last complete playlist immediately; refresh it atomically in background.
        refresh_lock="${out}.refresh.lock"
        if mkdir "$refresh_lock" 2>/dev/null; then
            (
                if ! build_cache "$folder"; then
                    player_log "CACHE REFRESH WARNING: keeping previous playlist for '$folder'"
                fi
                rmdir "$refresh_lock" 2>/dev/null
            ) >/dev/null 2>&1 </dev/null &
        fi
    fi
    return 0
}

cmd_folders() {
    local out="$CACHE_DIR/folders.txt" force="$1"
    if [ "$force" = "refresh" ] || [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt "$CACHE_TTL" ]; then
        local dirs_tmp="${out}.dirs.$$" files_tmp="${out}.files.$$" sorted_tmp="${out}.sorted.$$"
        if ! rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --dirs-only 2>/dev/null > "$dirs_tmp"; then
            rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
            [ -f "$out" ] && cat "$out"
            return 0
        fi
        if ! rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --files-only 2>/dev/null > "$files_tmp"; then
            rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
            [ -f "$out" ] && cat "$out"
            return 0
        fi
        sed -i 's|/$||' "$dirs_tmp"
        sort -f -V "$dirs_tmp" > "$sorted_tmp"
        if [ -s "$files_tmp" ]; then
            { printf '%s\n' "$ROOT_LABEL"; cat "$sorted_tmp"; } > "${out}.tmp.$$"
        else
            cat "$sorted_tmp" > "${out}.tmp.$$"
        fi
        mv "${out}.tmp.$$" "$out"
        rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
    fi
    cat "$out"
}

cmd_playlist() {
    local folder="$1"
    ensure_cache "$folder" "$2" || return 1
    python3 -c '
import json,sys
rows=[]
with open(sys.argv[1], encoding="utf-8") as f:
    for index,line in enumerate(f):
        parts=line.rstrip("\n").split("\t",1)
        if len(parts)==2:
            rows.append({"index":index,"name":parts[0],"url":parts[1]})
print(json.dumps(rows, ensure_ascii=False))
' "$CACHE_DIR/songs_$(key_of "$folder").tsv"
}

cmd_songs() { ensure_cache "$1" "$2"; cut -f1 "$CACHE_DIR/songs_$(key_of "$1").tsv"; }
cmd_urls()  { ensure_cache "$1" "$2"; cut -f2 "$CACHE_DIR/songs_$(key_of "$1").tsv"; }

cmd_search() {
    local out="$CACHE_DIR/all.txt" tmp="${CACHE_DIR}/all.txt.tmp.$$"
    if [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt 1800 ]; then
        if rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --recursive --files-only 2>/dev/null > "$tmp"; then
            mv "$tmp" "$out"
        else
            rm -f "$tmp"
            [ -f "$out" ] || return 1
        fi
    fi
    grep -iF -- "$1" "$out"
}


cmd_battery() {
    local out=$(termux-battery-status 2>/dev/null)
    if [ -z "$out" ]; then
        echo '{"percentage":0,"status":"UNKNOWN","plugged":"UNPLUGGED"}'
        return
    fi
    echo "$out"
}


set_device_ip() {
    local newip="$1"
    if ! python3 -c 'import ipaddress,sys; ip=ipaddress.ip_address(sys.argv[1]); assert ip.version == 4 and ip.is_private' "$newip" >/dev/null 2>&1; then
        echo "ERROR: enter a valid private IPv4 address"
        return 1
    fi
    save_device_ip "$newip"
    echo "IP set to $newip"
}

get_device_ip() {
    if discover_cast_ip; then
        echo "$DEVICE_IP"
    else
        echo "Not Found"
        return 1
    fi
}

auto_detect_ip() {
    discover_cast_ip || true
}

cmd_duration() {
    local url="$1"
    # Use ffprobe to read the length of the audio file remotely without downloading it
    local dur=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$url" 2>/dev/null)
    if [ -n "$dur" ]; then
        echo "$dur"
    else
        echo "0"
    fi
}

set_playing() { echo "$1" > "$PLAYING_FILE"; }
get_playing() { cat "$PLAYING_FILE" 2>/dev/null || echo "0"; }
get_volume()  { cat "$VOLUME_FILE" 2>/dev/null || echo "60"; }
set_volume() {
    local value="$1"
    if ! [[ "$value" =~ ^[0-9]+$ ]] || [ "$value" -lt 0 ] || [ "$value" -gt 100 ]; then
        echo "ERROR: volume must be a whole number from 0 to 100" >&2
        return 2
    fi
    if cast_vol "$value"; then
        printf '%s\n' "$value" > "$VOLUME_FILE"
        echo "Volume set to ${value}%"
    else
        echo "ERROR: Google Home volume update failed; saved volume was not changed" >&2
        return 1
    fi
}

# Count navigation presses instead of touch flags, which collapse rapid taps.
request_control() {
    local file="$1" lock="${1}.lock" owner n tries=0
    while ! mkdir "$lock" 2>/dev/null; do
        owner=$(cat "$lock/pid" 2>/dev/null)
        if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$lock" 2>/dev/null; continue; fi
        tries=$((tries+1)); [ "$tries" -gt 200 ] && { player_log "CONTROL ERROR: timed out acquiring request lock for $file"; return 1; }
        sleep 0.01
    done
    printf '%s\n' "$$" > "$lock/pid"
    n=$(cat "$file" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] || n=0
    printf '%s\n' "$((n+1))" > "${file}.tmp.$$"
    mv "${file}.tmp.$$" "$file"
    rm -f "$lock/pid"
    rmdir "$lock" 2>/dev/null
}
has_control() {
    local n
    n=$(cat "$1" 2>/dev/null)
    [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt 0 ]
}
consume_control() {
    local file="$1" lock="${1}.lock" owner n result=1 tries=0
    while ! mkdir "$lock" 2>/dev/null; do
        owner=$(cat "$lock/pid" 2>/dev/null)
        if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$lock" 2>/dev/null; continue; fi
        tries=$((tries+1)); [ "$tries" -gt 100 ] && return 1
        sleep 0.01
    done
    printf '%s\n' "$$" > "$lock/pid"
    n=$(cat "$file" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] || n=0
    if [ "$n" -gt 0 ]; then
        n=$((n-1))
        printf '%s\n' "$n" > "${file}.tmp.$$"
        mv "${file}.tmp.$$" "$file"
        result=0
    fi
    rm -f "$lock/pid"
    rmdir "$lock" 2>/dev/null
    return "$result"
}
kill_loop() {
    local pid=""
    if [ -f "$LOOP_PID_FILE" ]; then
        pid=$(cat "$LOOP_PID_FILE" 2>/dev/null)
        [ -n "$pid" ] && kill "$pid" 2>/dev/null
        [ -n "$pid" ] && pkill -P "$pid" 2>/dev/null
    fi
    rm -f "$LOOP_PID_FILE" "$SIG_NEXT" "$SIG_PREV" "$SIG_STOP" "$PAUSED_FILE"
}

run_loop() {
    local folder="$1" start="$2" single="${3:-0}" no_queue="${4:-0}"
    ensure_cache "$folder" || {
        player_log "ERROR: Could not refresh song list for folder: $folder"
        set_playing 0
        return 1
    }
    local tsv="$CACHE_DIR/songs_$(key_of "$folder").tsv"
    [ -s "$tsv" ] || { set_playing 0; return 0; }
    mapfile -t lines < "$tsv"
    local -a display_indices=()
    local total=${#lines[@]}

    # Shuffle exactly once, retaining original indexes for correct UI highlighting.
    if [ "$start" = "random" ]; then
        local -a original_lines=() order=()
        original_lines=("${lines[@]}")
        mapfile -t order < <(shuf -i 0-$((total-1)))
        lines=()
        for original_index in "${order[@]}"; do
            lines+=("${original_lines[$original_index]}")
            display_indices+=("$original_index")
        done
        start=0
    else
        for ((n=0; n<total; n++)); do display_indices+=("$n"); done
    fi
    [ "$total" -eq 0 ] && { set_playing 0; return 0; }
    # Persist exact order for Upcoming Songs, including random mode.
    printf '%s\n' "${lines[@]}" > "$STATE_DIR/active_playlist.tsv"
    printf "folder\n" > "$STATE_DIR/active_playlist_mode"
    printf '0\n' > "$STATE_DIR/current_position"
    [[ "$start" =~ ^[0-9]+$ ]] || start=0
    [ "$start" -lt "$total" ] || { set_playing 0; return 0; }

    rm -f "$SIG_STOP"
    local i="$start"
    while [ "$i" -ge 0 ] && [ "$i" -lt "$total" ]; do
        if [ -f "$SIG_STOP" ]; then
            rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
            cast_stop; set_playing 0; return 0
        fi
        if consume_control "$SIG_NEXT"; then
            player_log "NEXT consumed before track start; moving from index $i to $((i+1))"
            i=$((i+1)); continue
        fi
        if consume_control "$SIG_PREV"; then
            local old_i="$i"
            i=$((i-1)); [ "$i" -lt 0 ] && i=0
            player_log "PREVIOUS consumed before track start; moving from index $old_i to $i"
            continue
        fi

        while [ -f "$PAUSED_FILE" ]; do
            [ -f "$SIG_STOP" ] && break
            if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then break; fi
            sleep 1
        done
        [ -f "$SIG_STOP" ] && continue
        if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then continue; fi

        local entry name url
        entry="${lines[$i]}"
        name=$(printf '%s' "$entry" | cut -f1)
        url=$(printf '%s' "$entry" | cut -f2-)
        if [ -z "$name" ] || [ -z "$url" ]; then
            echo "[$(date '+%H:%M:%S')] Invalid playlist entry at index $i" >> "$STATE_DIR/loop.log"
            i=$((i+1)); continue
        fi

        printf '%s\n' "$folder" > "$FOLDER_FILE"
        printf '%s\n' "${display_indices[$i]}" > "$INDEX_FILE"
        printf '%s\n' "$i" > "$STATE_DIR/current_position"
        printf '%s\n' "$name" > "$FILE_FILE"
        set_playing 1
        rm -f "$PAUSED_FILE"
        player_log "NOW PLAYING [$((i+1))/$total] folder='$folder' track='$name'"
        player_log "CAST LOAD: sending track to Google Home"

        if ! cast_play_fast "$url"; then
            player_log "CAST LOAD WARNING: '$name' did not become active; retrying once"
            if ! cast_play_fast "$url"; then
                player_log "CAST LOAD FAILED TWICE: $name"
                i=$((i+1)); [ "$single" = "1" ] && break
                continue
            fi
        fi

        local seen_active=0 misses=0 startup_checks=0 load_retries=0 status
        local remaining="" end_checks=0
        while true; do
            if [ -f "$SIG_STOP" ]; then
                rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
                cast_stop; set_playing 0; return 0
            fi
            if consume_control "$SIG_NEXT"; then
                local old_i="$i"
                i=$((i+1))
                cancel_pending_cast_load
                player_log "NEXT received during playback: index $old_i -> $i"
                if [ "$i" -ge "$total" ]; then
                    player_log "NEXT: end of playlist reached; stopping Google Home"
                    cast_stop
                fi
                break
            fi
            if consume_control "$SIG_PREV"; then
                local old_i="$i"
                i=$((i-1)); [ "$i" -lt 0 ] && i=0
                cancel_pending_cast_load
                player_log "PREVIOUS received during playback: index $old_i -> $i"
                break
            fi
            if [ -f "$PAUSED_FILE" ]; then sleep 0.2; continue; fi

            status="$(cast_status)"
            if [ -z "$status" ]; then
                player_log "CAST STATUS: empty response; waiting for Google Home"
            elif printf '%s' "$status" | grep -Eiq 'PLAYING|BUFFERING|PAUSED'; then
                seen_active=1; misses=0; startup_checks=0
                remaining="$(cast_remaining_seconds "$status")"
                if printf '%s' "$status" | grep -Fq '(PLAYING)' && [[ "$remaining" =~ ^[0-9]+$ ]]; then
                    if [ "$remaining" -le 1 ]; then
                        end_checks=$((end_checks+1))
                        if [ "$end_checks" -ge 2 ]; then
                            player_log "TRACK END: Google Home reports ${remaining}s remaining; advancing from '$name'"
                            i=$((i+1)); break
                        fi
                    else
                        end_checks=0
                    fi
                else
                    end_checks=0
                fi
            elif [ "$seen_active" -eq 1 ]; then
                misses=$((misses+1))
                if [ "$misses" -ge 3 ]; then i=$((i+1)); break; fi
            else
                startup_checks=$((startup_checks+1))
                if [ "$startup_checks" -ge 15 ]; then
                    load_retries=$((load_retries+1))
                    if [ "$load_retries" -le 2 ] && cast_play_fast "$url"; then
                        startup_checks=0
                    else
                        player_log "PLAYBACK ERROR: track never became active after retries: $name"
                        i=$((i+1)); break
                    fi
                fi
            fi
            sleep 0.1
        done
        [ "$single" = "1" ] && break
    done

    # Scheduled playback must stay inside its selected folder/song.
    # Do not hand off to manual folder/song queues when this run completes.
    if [ "$no_queue" = "1" ]; then
        player_log "SCHEDULE PLAYBACK COMPLETE: queue handoff suppressed"
        set_playing 0
        return 0
    fi

    local qfile="$STATE_DIR/queue.txt"
    if [ -s "$qfile" ]; then
        local next_folder
        next_folder=$(head -1 "$qfile")
        sed -i '1d' "$qfile"
        if [ -n "$next_folder" ]; then run_loop "$next_folder" 0; return; fi
    fi

    local qsfile="$STATE_DIR/queue_songs.txt"
    if [ -s "$qsfile" ]; then
        local queued entry_folder entry_index
        queued=$(head -1 "$qsfile")
        sed -i '1d' "$qsfile"
        entry_folder=$(printf '%s' "$queued" | cut -f1)
        entry_index=$(printf '%s' "$queued" | cut -f2)
        if [ -n "$entry_folder" ] && [[ "$entry_index" =~ ^[0-9]+$ ]]; then
            run_loop "$entry_folder" "$entry_index" 1
            return
        fi
    fi
    set_playing 0
}
case "$1" in
    folders)     cmd_folders "$2" ;;
    songs)       cmd_songs "$2" "$3" ;;
    playlist)    cmd_playlist "$2" "$3" ;;
    urls)        cmd_urls "$2" "$3" ;;
    search)      cmd_search "$2" ;;
    play-one)    
        kill_loop
        : > "$STATE_DIR/queue.txt"
        setsid bash "$0" _run "$2" "$3" >/dev/null 2>&1 < /dev/null & echo $! > "$LOOP_PID_FILE" 
        ;;
    play-folder) 
        kill_loop
        : > "$STATE_DIR/queue.txt"
        setsid bash "$0" _run "$2" 0 >/dev/null 2>&1 < /dev/null & echo $! > "$LOOP_PID_FILE" 
        ;;
    _run)        run_loop "$2" "$3" "${4:-0}" ;;
    _loop)       run_loop "$2" 0 ;;
    _multi)      
        while IFS= read -r fld; do
            [ -z "$fld" ] && continue
            run_loop "$fld" 0
        done < "$2"
        ;;
    next)
        if request_control "$SIG_NEXT"; then player_log "CONTROL REQUEST: NEXT button/command received"; echo "next requested"; else player_log "CONTROL ERROR: could not queue NEXT"; echo "next request failed"; exit 1; fi
        ;;
    prev)
        if request_control "$SIG_PREV"; then player_log "CONTROL REQUEST: PREVIOUS button/command received"; echo "prev requested"; else player_log "CONTROL ERROR: could not queue PREVIOUS"; echo "prev request failed"; exit 1; fi
        ;;
    pause)
        if ! cast_pause; then
            player_log "CONTROL FAILED: PAUSE command was not accepted by Google Home"
            echo "Google Home pause command failed"
            exit 1
        fi
        set_playing 0
        touch "$PAUSED_FILE"
        echo "paused"
        ;;
    resume)
        if [ -f "$LOOP_PID_FILE" ] && kill -0 "$(cat "$LOOP_PID_FILE")" 2>/dev/null; then
            if ! cast_resume; then
                player_log "CONTROL FAILED: RESUME command was not accepted by Google Home"
                echo "Google Home resume command failed"
                exit 1
            fi
            set_playing 1
            rm -f "$PAUSED_FILE"
            echo "resumed"
        else
            echo "no active loop; use play-folder/play-one"
            exit 1
        fi
        ;;
    stop)
        if [ -f "$LOOP_PID_FILE" ] && kill -0 "$(cat "$LOOP_PID_FILE" 2>/dev/null)" 2>/dev/null; then
            touch "$SIG_STOP"
            echo "stop requested"
        else
            cast_stop
            set_playing 0
            rm -f "$SIG_STOP"
            echo "stopped"
        fi
        ;;
    queue)       cat "$STATE_DIR/queue.txt" 2>/dev/null || echo "" ;;
    setvol)      set_volume "$2" ;;
    getvol)      cast_retry volume ;;
    setip)       set_device_ip "$2" ;;
    getip)       get_device_ip ;;
    duration)    cmd_duration "$2" ;;
    clear-queue) rm -f "$STATE_DIR/queue.txt" "$STATE_DIR/queue_songs.txt" "$STATE_DIR/day_queue.txt" ;;
    battery)     cmd_battery ;;
    cast-time)
        cast_retry status
        ;;
    status)
        echo "folder: $(cat "$FOLDER_FILE")"
        echo "index: $(cat "$INDEX_FILE")"
        echo "file: $(cat "$FILE_FILE")"
        echo "playing: $(get_playing)"
        echo "paused: $([ -f "$PAUSED_FILE" ] && echo 1 || echo 0)"
        echo "volume: $(get_volume)"
        ;;
    _run_day_queue)
        DAYQ="$STATE_DIR/day_queue.txt"
        [ ! -s "$DAYQ" ] && { set_playing 0; exit 0; }
        
        # Read the tab-separated file into an array
        mapfile -t lines < <(shuf "$DAYQ")
        # Persist the shuffled Day Collection order for Upcoming Songs.
        printf '%s\n' "${lines[@]}" > "$STATE_DIR/active_playlist.tsv"
        printf "day\n" > "$STATE_DIR/active_playlist_mode"
        printf '0\n' > "$STATE_DIR/current_position"
        total=${#lines[@]}
        [ "$total" -eq 0 ] && { set_playing 0; exit 0; }
        
        rm -f "$SIG_STOP"
        i=0
        while [ "$i" -ge 0 ] && [ "$i" -lt "$total" ]; do
            if [ -f "$SIG_STOP" ]; then rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"; cast_stop; set_playing 0; exit 0; fi
            if consume_control "$SIG_NEXT"; then
                i=$((i+1))
                [ "$i" -ge "$total" ] && cast_stop
                continue
            fi
            if consume_control "$SIG_PREV"; then
                i=$((i-1)); [ "$i" -lt 0 ] && i=0
                continue
            fi

            while [ -f "$PAUSED_FILE" ]; do
                [ -f "$SIG_STOP" ] && break
                if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then break; fi
                sleep 1
            done
            if [ -f "$SIG_STOP" ]; then continue; fi
            if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then continue; fi

            entry="${lines[$i]}"
            fld=$(printf '%s' "$entry" | cut -f1)
            url=$(printf '%s' "$entry" | cut -f2)
            name=$(basename "$url")

            echo "$fld" > "$FOLDER_FILE"; echo "$i" > "$INDEX_FILE"; echo "$name" > "$FILE_FILE"
            echo "$i" > "$STATE_DIR/current_position"
            set_playing 1
            rm -f "$PAUSED_FILE"

            echo "[$(date '+%H:%M:%S')] DayAll [$((i+1))/$total]: $name" >> "$STATE_DIR/loop.log"
            
            if ! cast_play_fast "$url"; then
                player_log "DAY QUEUE LOAD WARNING: '$name' did not become active; retrying once"
                if ! cast_play_fast "$url"; then
                    player_log "DAY QUEUE LOAD FAILED TWICE: $name"
                    i=$((i+1))
                    continue
                fi
            fi

            seen_active=0; misses=0; startup_checks=0; load_retries=0; status=""
            remaining=""; end_checks=0
            while true; do
                if [ -f "$SIG_STOP" ]; then
                    rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
                    cast_stop; set_playing 0; exit 0
                fi
                if consume_control "$SIG_NEXT"; then
                    i=$((i+1))
                    [ "$i" -ge "$total" ] && cast_stop
                    break
                fi
                if consume_control "$SIG_PREV"; then
                    i=$((i-1)); [ "$i" -lt 0 ] && i=0
                    break
                fi
                if [ -f "$PAUSED_FILE" ]; then sleep 1; continue; fi

                status="$(cast_status)"
                if printf '%s' "$status" | grep -Eiq 'PLAYING|BUFFERING|PAUSED'; then
                    seen_active=1; misses=0; startup_checks=0
                    remaining="$(cast_remaining_seconds "$status")"
                    if printf '%s' "$status" | grep -Fq '(PLAYING)' && [[ "$remaining" =~ ^[0-9]+$ ]]; then
                        if [ "$remaining" -le 1 ]; then
                            end_checks=$((end_checks+1))
                            if [ "$end_checks" -ge 2 ]; then
                                player_log "DAY QUEUE TRACK END: Google Home reports ${remaining}s remaining; advancing"
                                i=$((i+1)); break
                            fi
                        else
                            end_checks=0
                        fi
                    else
                        end_checks=0
                    fi
                elif [ "$seen_active" -eq 1 ]; then
                    misses=$((misses+1))
                    if [ "$misses" -ge 3 ]; then i=$((i+1)); break; fi
                else
                    startup_checks=$((startup_checks+1))
                    if [ "$startup_checks" -ge 15 ]; then
                        load_retries=$((load_retries+1))
                        if [ "$load_retries" -le 2 ] && cast_play_fast "$url"; then
                            startup_checks=0
                        else
                            echo "[$(date '+%H:%M:%S')] Day queue track never became active: $name" >> "$STATE_DIR/loop.log"
                            i=$((i+1)); break
                        fi
                    fi
                fi
                sleep 1
            done
        done
        rm -f "$DAYQ"
        set_playing 0
        ;;
    kill-loop)   kill_loop ;;
esac
\r'/}"
    if [[ ! "$url" =~ ^https?://[^[:space:]]+$ ]]; then
        player_log "CAST LOAD ERROR: invalid stream URL"
        return 2
    fi

    # Refresh the speaker's DHCP address by its stable MAC before every
    # load. Otherwise a stale saved IP can make Cast load silently hang.
    refreshed_ip="$(find_google_home_ip_by_mac 2>/dev/null)" || refreshed_ip=""
    if [ -n "$refreshed_ip" ] && [ "$refreshed_ip" != "$DEVICE_IP" ]; then
        player_log "CAST RECOVERY: refreshing Google Home IP $DEVICE_IP -> $refreshed_ip before load"
        save_device_ip "$refreshed_ip"
    fi

    cancel_pending_cast_load
    cast_retry load "$url" >/dev/null 2>&1 &
    CAST_LOAD_PID=$!
    # Give the CLI a brief opportunity to send the Cast request, but never
    # wait for its slow response. The playback loop monitors actual status.
    sleep 0.25
    if ! kill -0 "$CAST_LOAD_PID" 2>/dev/null; then
        wait "$CAST_LOAD_PID"
        rc=$?
        CAST_LOAD_PID=""
        return "$rc"
    fi
    player_log "CAST LOAD: request dispatched; monitoring playback asynchronously"
    return 0
}

cast_pause()  { cast_retry pause >/dev/null 2>&1; }
cast_resume() { cast_retry unpause >/dev/null 2>&1; }
cast_stop()   { cast_retry stop >/dev/null 2>&1; }
cast_status() { cast_retry status 2>&1; }

# go-chromecast reports live playback time as remaining/total seconds.
cast_remaining_seconds() {
    printf '%s\n' "$1" | sed -nE 's/.*time remaining=([0-9]+)s\/[0-9]+s.*/\1/p' | head -1
}

is_playing() {
    cast_status | grep -q "(PLAYING)"
}

cast_vol() {
    local v=$1
    local f
    f=$(awk -v v="$v" 'BEGIN {printf "%.2f", v/100}')
    cast_retry volume "$f"
}

key_of() { echo -n "$1" | md5sum | cut -d' ' -f1; }

get_stream_base_url() {
    local local_ip=""
    if [ -n "$DEVICE_IP" ] && command -v ip >/dev/null 2>&1; then
        local_ip=$(ip route get "$DEVICE_IP" 2>/dev/null | awk '{
            for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}
        }')
    fi
    if [ -z "$local_ip" ] && command -v ip >/dev/null 2>&1; then
        local_ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{
            for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}
        }')
    fi
    if [[ "$local_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf 'http://%s:%s' "$local_ip" "${PLAYER_RCLONE_HTTP_PORT:-8080}"
    else
        printf '%s' "$BASE_URL"
    fi
}

build_cache() {
    local folder="$1" key out tmp rpath
    key=$(key_of "$folder")
    out="$CACHE_DIR/songs_${key}.tsv"
    tmp="${out}.tmp.$$"
    rpath="$(rclone_path "$folder")/"
    [ "$folder" = "$ROOT_LABEL" ] && rpath="$(rclone_path)/"

    local stream_base stream_prefix
    stream_base="$(get_stream_base_url)"
    if [[ "$stream_base" == http://* ]]; then
        stream_prefix=""
    else
        stream_prefix="$BASE_PATH"
    fi
    if ! rclone --config "$RCLONE_CFG" lsf "$rpath" --files-only 2>/dev/null | \
        FOLDER="$folder" BASE_URL="$stream_base" URL_PATH_PREFIX="$stream_prefix" ROOT_LABEL="$ROOT_LABEL" python3 -c '
import os, sys, urllib.parse, re
folder = os.environ["FOLDER"]
base = os.environ["BASE_URL"]
prefix = os.environ["URL_PATH_PREFIX"].strip("/")
root = os.environ["ROOT_LABEL"]
rows = []
for line in sys.stdin:
    name = line.rstrip("\n")
    if not name: continue
    encoded_name = urllib.parse.quote(name, safe="")
    path_prefix = f"/{prefix}" if prefix else ""
    if folder == root:
        url = f"{base}{path_prefix}/{encoded_name}"
    else:
        encoded_folder = urllib.parse.quote(folder, safe="")
        url = f"{base}{path_prefix}/{encoded_folder}/{encoded_name}"
    def natural_key(value):
        return [int(part) if part.isdigit() else part.casefold()
                for part in re.split(r"(\d+)", value)]
    rows.append((name, url))
rows.sort(key=lambda row: natural_key(row[0]))
for name, url in rows:
    print(f"{name}\t{url}")
' > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$out"
}
ensure_cache() {
    local folder="$1" force="$2"
    local out="$CACHE_DIR/songs_$(key_of "$folder").tsv"
    local stream_base previous_stream_base age refresh_lock
    stream_base="$(get_stream_base_url)"
    previous_stream_base="$(cat "$STATE_DIR/stream_base_url" 2>/dev/null)"
    if [ "$stream_base" != "$previous_stream_base" ]; then
        # URLs contain the LAN server address; never serve an old cache after it changes.
        force="refresh"
        printf '%s\n' "$stream_base" > "$STATE_DIR/stream_base_url"
    fi

    if [ "$force" = "refresh" ] || [ ! -s "$out" ]; then
        if ! build_cache "$folder"; then
            [ -s "$out" ] && return 0
            return 1
        fi
        return 0
    fi

    age=$(( $(date +%s) - $(stat -c %Y "$out" 2>/dev/null || echo 0) ))
    if [ "$age" -gt "$CACHE_TTL" ]; then
        # Serve the last complete playlist immediately; refresh it atomically in background.
        refresh_lock="${out}.refresh.lock"
        if mkdir "$refresh_lock" 2>/dev/null; then
            (
                if ! build_cache "$folder"; then
                    player_log "CACHE REFRESH WARNING: keeping previous playlist for '$folder'"
                fi
                rmdir "$refresh_lock" 2>/dev/null
            ) >/dev/null 2>&1 </dev/null &
        fi
    fi
    return 0
}

cmd_folders() {
    local out="$CACHE_DIR/folders.txt" force="$1"
    if [ "$force" = "refresh" ] || [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt "$CACHE_TTL" ]; then
        local dirs_tmp="${out}.dirs.$$" files_tmp="${out}.files.$$" sorted_tmp="${out}.sorted.$$"
        if ! rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --dirs-only 2>/dev/null > "$dirs_tmp"; then
            rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
            [ -f "$out" ] && cat "$out"
            return 0
        fi
        if ! rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --files-only 2>/dev/null > "$files_tmp"; then
            rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
            [ -f "$out" ] && cat "$out"
            return 0
        fi
        sed -i 's|/$||' "$dirs_tmp"
        sort -f -V "$dirs_tmp" > "$sorted_tmp"
        if [ -s "$files_tmp" ]; then
            { printf '%s\n' "$ROOT_LABEL"; cat "$sorted_tmp"; } > "${out}.tmp.$$"
        else
            cat "$sorted_tmp" > "${out}.tmp.$$"
        fi
        mv "${out}.tmp.$$" "$out"
        rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
    fi
    cat "$out"
}

cmd_playlist() {
    local folder="$1"
    ensure_cache "$folder" "$2" || return 1
    python3 -c '
import json,sys
rows=[]
with open(sys.argv[1], encoding="utf-8") as f:
    for index,line in enumerate(f):
        parts=line.rstrip("\n").split("\t",1)
        if len(parts)==2:
            rows.append({"index":index,"name":parts[0],"url":parts[1]})
print(json.dumps(rows, ensure_ascii=False))
' "$CACHE_DIR/songs_$(key_of "$folder").tsv"
}

cmd_songs() { ensure_cache "$1" "$2"; cut -f1 "$CACHE_DIR/songs_$(key_of "$1").tsv"; }
cmd_urls()  { ensure_cache "$1" "$2"; cut -f2 "$CACHE_DIR/songs_$(key_of "$1").tsv"; }

cmd_search() {
    local out="$CACHE_DIR/all.txt" tmp="${CACHE_DIR}/all.txt.tmp.$$"
    if [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt 1800 ]; then
        if rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --recursive --files-only 2>/dev/null > "$tmp"; then
            mv "$tmp" "$out"
        else
            rm -f "$tmp"
            [ -f "$out" ] || return 1
        fi
    fi
    grep -iF -- "$1" "$out"
}


cmd_battery() {
    local out=$(termux-battery-status 2>/dev/null)
    if [ -z "$out" ]; then
        echo '{"percentage":0,"status":"UNKNOWN","plugged":"UNPLUGGED"}'
        return
    fi
    echo "$out"
}


set_device_ip() {
    local newip="$1"
    if ! python3 -c 'import ipaddress,sys; ip=ipaddress.ip_address(sys.argv[1]); assert ip.version == 4 and ip.is_private' "$newip" >/dev/null 2>&1; then
        echo "ERROR: enter a valid private IPv4 address"
        return 1
    fi
    save_device_ip "$newip"
    echo "IP set to $newip"
}

get_device_ip() {
    if discover_cast_ip; then
        echo "$DEVICE_IP"
    else
        echo "Not Found"
        return 1
    fi
}

auto_detect_ip() {
    discover_cast_ip || true
}

cmd_duration() {
    local url="$1"
    # Use ffprobe to read the length of the audio file remotely without downloading it
    local dur=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$url" 2>/dev/null)
    if [ -n "$dur" ]; then
        echo "$dur"
    else
        echo "0"
    fi
}

set_playing() { echo "$1" > "$PLAYING_FILE"; }
get_playing() { cat "$PLAYING_FILE" 2>/dev/null || echo "0"; }
get_volume()  { cat "$VOLUME_FILE" 2>/dev/null || echo "60"; }
set_volume() {
    local value="$1"
    if ! [[ "$value" =~ ^[0-9]+$ ]] || [ "$value" -lt 0 ] || [ "$value" -gt 100 ]; then
        echo "ERROR: volume must be a whole number from 0 to 100" >&2
        return 2
    fi
    if cast_vol "$value"; then
        printf '%s\n' "$value" > "$VOLUME_FILE"
        echo "Volume set to ${value}%"
    else
        echo "ERROR: Google Home volume update failed; saved volume was not changed" >&2
        return 1
    fi
}

# Count navigation presses instead of touch flags, which collapse rapid taps.
request_control() {
    local file="$1" lock="${1}.lock" owner n tries=0
    while ! mkdir "$lock" 2>/dev/null; do
        owner=$(cat "$lock/pid" 2>/dev/null)
        if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$lock" 2>/dev/null; continue; fi
        tries=$((tries+1)); [ "$tries" -gt 200 ] && { player_log "CONTROL ERROR: timed out acquiring request lock for $file"; return 1; }
        sleep 0.01
    done
    printf '%s\n' "$$" > "$lock/pid"
    n=$(cat "$file" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] || n=0
    printf '%s\n' "$((n+1))" > "${file}.tmp.$$"
    mv "${file}.tmp.$$" "$file"
    rm -f "$lock/pid"
    rmdir "$lock" 2>/dev/null
}
has_control() {
    local n
    n=$(cat "$1" 2>/dev/null)
    [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt 0 ]
}
consume_control() {
    local file="$1" lock="${1}.lock" owner n result=1 tries=0
    while ! mkdir "$lock" 2>/dev/null; do
        owner=$(cat "$lock/pid" 2>/dev/null)
        if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$lock" 2>/dev/null; continue; fi
        tries=$((tries+1)); [ "$tries" -gt 100 ] && return 1
        sleep 0.01
    done
    printf '%s\n' "$$" > "$lock/pid"
    n=$(cat "$file" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] || n=0
    if [ "$n" -gt 0 ]; then
        n=$((n-1))
        printf '%s\n' "$n" > "${file}.tmp.$$"
        mv "${file}.tmp.$$" "$file"
        result=0
    fi
    rm -f "$lock/pid"
    rmdir "$lock" 2>/dev/null
    return "$result"
}
kill_loop() {
    local pid=""
    if [ -f "$LOOP_PID_FILE" ]; then
        pid=$(cat "$LOOP_PID_FILE" 2>/dev/null)
        [ -n "$pid" ] && kill "$pid" 2>/dev/null
        [ -n "$pid" ] && pkill -P "$pid" 2>/dev/null
    fi
    rm -f "$LOOP_PID_FILE" "$SIG_NEXT" "$SIG_PREV" "$SIG_STOP" "$PAUSED_FILE"
}

run_loop() {
    local folder="$1" start="$2" single="${3:-0}" no_queue="${4:-0}"
    ensure_cache "$folder" || {
        player_log "ERROR: Could not refresh song list for folder: $folder"
        set_playing 0
        return 1
    }
    local tsv="$CACHE_DIR/songs_$(key_of "$folder").tsv"
    [ -s "$tsv" ] || { set_playing 0; return 0; }
    mapfile -t lines < "$tsv"
    local -a display_indices=()
    local total=${#lines[@]}

    # Shuffle exactly once, retaining original indexes for correct UI highlighting.
    if [ "$start" = "random" ]; then
        local -a original_lines=() order=()
        original_lines=("${lines[@]}")
        mapfile -t order < <(shuf -i 0-$((total-1)))
        lines=()
        for original_index in "${order[@]}"; do
            lines+=("${original_lines[$original_index]}")
            display_indices+=("$original_index")
        done
        start=0
    else
        for ((n=0; n<total; n++)); do display_indices+=("$n"); done
    fi
    [ "$total" -eq 0 ] && { set_playing 0; return 0; }
    # Persist exact order for Upcoming Songs, including random mode.
    printf '%s\n' "${lines[@]}" > "$STATE_DIR/active_playlist.tsv"
    printf "folder\n" > "$STATE_DIR/active_playlist_mode"
    printf '0\n' > "$STATE_DIR/current_position"
    [[ "$start" =~ ^[0-9]+$ ]] || start=0
    [ "$start" -lt "$total" ] || { set_playing 0; return 0; }

    rm -f "$SIG_STOP"
    local i="$start"
    while [ "$i" -ge 0 ] && [ "$i" -lt "$total" ]; do
        if [ -f "$SIG_STOP" ]; then
            rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
            cast_stop; set_playing 0; return 0
        fi
        if consume_control "$SIG_NEXT"; then
            player_log "NEXT consumed before track start; moving from index $i to $((i+1))"
            i=$((i+1)); continue
        fi
        if consume_control "$SIG_PREV"; then
            local old_i="$i"
            i=$((i-1)); [ "$i" -lt 0 ] && i=0
            player_log "PREVIOUS consumed before track start; moving from index $old_i to $i"
            continue
        fi

        while [ -f "$PAUSED_FILE" ]; do
            [ -f "$SIG_STOP" ] && break
            if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then break; fi
            sleep 1
        done
        [ -f "$SIG_STOP" ] && continue
        if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then continue; fi

        local entry name url
        entry="${lines[$i]}"
        name=$(printf '%s' "$entry" | cut -f1)
        url=$(printf '%s' "$entry" | cut -f2-)
        if [ -z "$name" ] || [ -z "$url" ]; then
            echo "[$(date '+%H:%M:%S')] Invalid playlist entry at index $i" >> "$STATE_DIR/loop.log"
            i=$((i+1)); continue
        fi

        printf '%s\n' "$folder" > "$FOLDER_FILE"
        printf '%s\n' "${display_indices[$i]}" > "$INDEX_FILE"
        printf '%s\n' "$i" > "$STATE_DIR/current_position"
        printf '%s\n' "$name" > "$FILE_FILE"
        set_playing 1
        rm -f "$PAUSED_FILE"
        player_log "NOW PLAYING [$((i+1))/$total] folder='$folder' track='$name'"
        player_log "CAST LOAD: sending track to Google Home"

        if ! cast_play_fast "$url"; then
            player_log "CAST LOAD WARNING: '$name' did not become active; retrying once"
            if ! cast_play_fast "$url"; then
                player_log "CAST LOAD FAILED TWICE: $name"
                i=$((i+1)); [ "$single" = "1" ] && break
                continue
            fi
        fi

        local seen_active=0 misses=0 startup_checks=0 load_retries=0 status
        local remaining="" end_checks=0
        while true; do
            if [ -f "$SIG_STOP" ]; then
                rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
                cast_stop; set_playing 0; return 0
            fi
            if consume_control "$SIG_NEXT"; then
                local old_i="$i"
                i=$((i+1))
                cancel_pending_cast_load
                player_log "NEXT received during playback: index $old_i -> $i"
                if [ "$i" -ge "$total" ]; then
                    player_log "NEXT: end of playlist reached; stopping Google Home"
                    cast_stop
                fi
                break
            fi
            if consume_control "$SIG_PREV"; then
                local old_i="$i"
                i=$((i-1)); [ "$i" -lt 0 ] && i=0
                cancel_pending_cast_load
                player_log "PREVIOUS received during playback: index $old_i -> $i"
                break
            fi
            if [ -f "$PAUSED_FILE" ]; then sleep 0.2; continue; fi

            status="$(cast_status)"
            if [ -z "$status" ]; then
                player_log "CAST STATUS: empty response; waiting for Google Home"
            elif printf '%s' "$status" | grep -Eiq 'PLAYING|BUFFERING|PAUSED'; then
                seen_active=1; misses=0; startup_checks=0
                remaining="$(cast_remaining_seconds "$status")"
                if printf '%s' "$status" | grep -Fq '(PLAYING)' && [[ "$remaining" =~ ^[0-9]+$ ]]; then
                    if [ "$remaining" -le 1 ]; then
                        end_checks=$((end_checks+1))
                        if [ "$end_checks" -ge 2 ]; then
                            player_log "TRACK END: Google Home reports ${remaining}s remaining; advancing from '$name'"
                            i=$((i+1)); break
                        fi
                    else
                        end_checks=0
                    fi
                else
                    end_checks=0
                fi
            elif [ "$seen_active" -eq 1 ]; then
                misses=$((misses+1))
                if [ "$misses" -ge 3 ]; then i=$((i+1)); break; fi
            else
                startup_checks=$((startup_checks+1))
                if [ "$startup_checks" -ge 15 ]; then
                    load_retries=$((load_retries+1))
                    if [ "$load_retries" -le 2 ] && cast_play_fast "$url"; then
                        startup_checks=0
                    else
                        player_log "PLAYBACK ERROR: track never became active after retries: $name"
                        i=$((i+1)); break
                    fi
                fi
            fi
            sleep 0.1
        done
        [ "$single" = "1" ] && break
    done

    # Scheduled playback must stay inside its selected folder/song.
    # Do not hand off to manual folder/song queues when this run completes.
    if [ "$no_queue" = "1" ]; then
        player_log "SCHEDULE PLAYBACK COMPLETE: queue handoff suppressed"
        set_playing 0
        return 0
    fi

    local qfile="$STATE_DIR/queue.txt"
    if [ -s "$qfile" ]; then
        local next_folder
        next_folder=$(head -1 "$qfile")
        sed -i '1d' "$qfile"
        if [ -n "$next_folder" ]; then run_loop "$next_folder" 0; return; fi
    fi

    local qsfile="$STATE_DIR/queue_songs.txt"
    if [ -s "$qsfile" ]; then
        local queued entry_folder entry_index
        queued=$(head -1 "$qsfile")
        sed -i '1d' "$qsfile"
        entry_folder=$(printf '%s' "$queued" | cut -f1)
        entry_index=$(printf '%s' "$queued" | cut -f2)
        if [ -n "$entry_folder" ] && [[ "$entry_index" =~ ^[0-9]+$ ]]; then
            run_loop "$entry_folder" "$entry_index" 1
            return
        fi
    fi
    set_playing 0
}
case "$1" in
    folders)     cmd_folders "$2" ;;
    songs)       cmd_songs "$2" "$3" ;;
    playlist)    cmd_playlist "$2" "$3" ;;
    urls)        cmd_urls "$2" "$3" ;;
    search)      cmd_search "$2" ;;
    play-one)    
        kill_loop
        : > "$STATE_DIR/queue.txt"
        setsid bash "$0" _run "$2" "$3" >/dev/null 2>&1 < /dev/null & echo $! > "$LOOP_PID_FILE" 
        ;;
    play-folder) 
        kill_loop
        : > "$STATE_DIR/queue.txt"
        setsid bash "$0" _run "$2" 0 >/dev/null 2>&1 < /dev/null & echo $! > "$LOOP_PID_FILE" 
        ;;
    _run)        run_loop "$2" "$3" "${4:-0}" ;;
    _loop)       run_loop "$2" 0 ;;
    _multi)      
        while IFS= read -r fld; do
            [ -z "$fld" ] && continue
            run_loop "$fld" 0
        done < "$2"
        ;;
    next)
        if request_control "$SIG_NEXT"; then player_log "CONTROL REQUEST: NEXT button/command received"; echo "next requested"; else player_log "CONTROL ERROR: could not queue NEXT"; echo "next request failed"; exit 1; fi
        ;;
    prev)
        if request_control "$SIG_PREV"; then player_log "CONTROL REQUEST: PREVIOUS button/command received"; echo "prev requested"; else player_log "CONTROL ERROR: could not queue PREVIOUS"; echo "prev request failed"; exit 1; fi
        ;;
    pause)
        if ! cast_pause; then
            player_log "CONTROL FAILED: PAUSE command was not accepted by Google Home"
            echo "Google Home pause command failed"
            exit 1
        fi
        set_playing 0
        touch "$PAUSED_FILE"
        echo "paused"
        ;;
    resume)
        if [ -f "$LOOP_PID_FILE" ] && kill -0 "$(cat "$LOOP_PID_FILE")" 2>/dev/null; then
            if ! cast_resume; then
                player_log "CONTROL FAILED: RESUME command was not accepted by Google Home"
                echo "Google Home resume command failed"
                exit 1
            fi
            set_playing 1
            rm -f "$PAUSED_FILE"
            echo "resumed"
        else
            echo "no active loop; use play-folder/play-one"
            exit 1
        fi
        ;;
    stop)
        if [ -f "$LOOP_PID_FILE" ] && kill -0 "$(cat "$LOOP_PID_FILE" 2>/dev/null)" 2>/dev/null; then
            touch "$SIG_STOP"
            echo "stop requested"
        else
            cast_stop
            set_playing 0
            rm -f "$SIG_STOP"
            echo "stopped"
        fi
        ;;
    queue)       cat "$STATE_DIR/queue.txt" 2>/dev/null || echo "" ;;
    setvol)      set_volume "$2" ;;
    getvol)      cast_retry volume ;;
    setip)       set_device_ip "$2" ;;
    getip)       get_device_ip ;;
    duration)    cmd_duration "$2" ;;
    clear-queue) rm -f "$STATE_DIR/queue.txt" "$STATE_DIR/queue_songs.txt" "$STATE_DIR/day_queue.txt" ;;
    battery)     cmd_battery ;;
    cast-time)
        cast_retry status
        ;;
    status)
        echo "folder: $(cat "$FOLDER_FILE")"
        echo "index: $(cat "$INDEX_FILE")"
        echo "file: $(cat "$FILE_FILE")"
        echo "playing: $(get_playing)"
        echo "paused: $([ -f "$PAUSED_FILE" ] && echo 1 || echo 0)"
        echo "volume: $(get_volume)"
        ;;
    _run_day_queue)
        DAYQ="$STATE_DIR/day_queue.txt"
        [ ! -s "$DAYQ" ] && { set_playing 0; exit 0; }
        
        # Read the tab-separated file into an array
        mapfile -t lines < <(shuf "$DAYQ")
        # Persist the shuffled Day Collection order for Upcoming Songs.
        printf '%s\n' "${lines[@]}" > "$STATE_DIR/active_playlist.tsv"
        printf "day\n" > "$STATE_DIR/active_playlist_mode"
        printf '0\n' > "$STATE_DIR/current_position"
        total=${#lines[@]}
        [ "$total" -eq 0 ] && { set_playing 0; exit 0; }
        
        rm -f "$SIG_STOP"
        i=0
        while [ "$i" -ge 0 ] && [ "$i" -lt "$total" ]; do
            if [ -f "$SIG_STOP" ]; then rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"; cast_stop; set_playing 0; exit 0; fi
            if consume_control "$SIG_NEXT"; then
                i=$((i+1))
                [ "$i" -ge "$total" ] && cast_stop
                continue
            fi
            if consume_control "$SIG_PREV"; then
                i=$((i-1)); [ "$i" -lt 0 ] && i=0
                continue
            fi

            while [ -f "$PAUSED_FILE" ]; do
                [ -f "$SIG_STOP" ] && break
                if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then break; fi
                sleep 1
            done
            if [ -f "$SIG_STOP" ]; then continue; fi
            if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then continue; fi

            entry="${lines[$i]}"
            fld=$(printf '%s' "$entry" | cut -f1)
            url=$(printf '%s' "$entry" | cut -f2)
            name=$(basename "$url")

            echo "$fld" > "$FOLDER_FILE"; echo "$i" > "$INDEX_FILE"; echo "$name" > "$FILE_FILE"
            echo "$i" > "$STATE_DIR/current_position"
            set_playing 1
            rm -f "$PAUSED_FILE"

            echo "[$(date '+%H:%M:%S')] DayAll [$((i+1))/$total]: $name" >> "$STATE_DIR/loop.log"
            
            if ! cast_play_fast "$url"; then
                player_log "DAY QUEUE LOAD WARNING: '$name' did not become active; retrying once"
                if ! cast_play_fast "$url"; then
                    player_log "DAY QUEUE LOAD FAILED TWICE: $name"
                    i=$((i+1))
                    continue
                fi
            fi

            seen_active=0; misses=0; startup_checks=0; load_retries=0; status=""
            remaining=""; end_checks=0
            while true; do
                if [ -f "$SIG_STOP" ]; then
                    rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
                    cast_stop; set_playing 0; exit 0
                fi
                if consume_control "$SIG_NEXT"; then
                    i=$((i+1))
                    [ "$i" -ge "$total" ] && cast_stop
                    break
                fi
                if consume_control "$SIG_PREV"; then
                    i=$((i-1)); [ "$i" -lt 0 ] && i=0
                    break
                fi
                if [ -f "$PAUSED_FILE" ]; then sleep 1; continue; fi

                status="$(cast_status)"
                if printf '%s' "$status" | grep -Eiq 'PLAYING|BUFFERING|PAUSED'; then
                    seen_active=1; misses=0; startup_checks=0
                    remaining="$(cast_remaining_seconds "$status")"
                    if printf '%s' "$status" | grep -Fq '(PLAYING)' && [[ "$remaining" =~ ^[0-9]+$ ]]; then
                        if [ "$remaining" -le 1 ]; then
                            end_checks=$((end_checks+1))
                            if [ "$end_checks" -ge 2 ]; then
                                player_log "DAY QUEUE TRACK END: Google Home reports ${remaining}s remaining; advancing"
                                i=$((i+1)); break
                            fi
                        else
                            end_checks=0
                        fi
                    else
                        end_checks=0
                    fi
                elif [ "$seen_active" -eq 1 ]; then
                    misses=$((misses+1))
                    if [ "$misses" -ge 3 ]; then i=$((i+1)); break; fi
                else
                    startup_checks=$((startup_checks+1))
                    if [ "$startup_checks" -ge 15 ]; then
                        load_retries=$((load_retries+1))
                        if [ "$load_retries" -le 2 ] && cast_play_fast "$url"; then
                            startup_checks=0
                        else
                            echo "[$(date '+%H:%M:%S')] Day queue track never became active: $name" >> "$STATE_DIR/loop.log"
                            i=$((i+1)); break
                        fi
                    fi
                fi
                sleep 1
            done
        done
        rm -f "$DAYQ"
        set_playing 0
        ;;
    kill-loop)   kill_loop ;;
esac
\r'/}"
    if [[ ! "$url" =~ ^https?://[^[:space:]]+$ ]]; then
        player_log "CAST LOAD ERROR: invalid stream URL"
        return 2
    fi

    # Refresh the speaker's DHCP address by its stable MAC before every
    # load. Otherwise a stale saved IP can make Cast load silently hang.
    refreshed_ip="$(find_google_home_ip_by_mac 2>/dev/null)" || refreshed_ip=""
    if [ -n "$refreshed_ip" ] && [ "$refreshed_ip" != "$DEVICE_IP" ]; then
        player_log "CAST RECOVERY: refreshing Google Home IP $DEVICE_IP -> $refreshed_ip before load"
        save_device_ip "$refreshed_ip"
    fi

    cancel_pending_cast_load
    cast_retry load "$url" >/dev/null 2>&1 &
    CAST_LOAD_PID=$!
    # Give the CLI a brief opportunity to send the Cast request, but never
    # wait for its slow response. The playback loop monitors actual status.
    sleep 0.25
    if ! kill -0 "$CAST_LOAD_PID" 2>/dev/null; then
        wait "$CAST_LOAD_PID"
        rc=$?
        CAST_LOAD_PID=""
        return "$rc"
    fi
    player_log "CAST LOAD: request dispatched; monitoring playback asynchronously"
    return 0
}

cast_pause()  { cast_retry pause >/dev/null 2>&1; }
cast_resume() { cast_retry unpause >/dev/null 2>&1; }
cast_stop()   { cast_retry stop >/dev/null 2>&1; }
cast_status() { cast_retry status 2>&1; }

# go-chromecast reports live playback time as remaining/total seconds.
cast_remaining_seconds() {
    printf '%s\n' "$1" | sed -nE 's/.*time remaining=([0-9]+)s\/[0-9]+s.*/\1/p' | head -1
}

is_playing() {
    cast_status | grep -q "(PLAYING)"
}

cast_vol() {
    local v=$1
    local f=$(python3 -c "print(f'{$v/100:.2f}')")
    cast_retry volume "$f"
}

key_of() { echo -n "$1" | md5sum | cut -d' ' -f1; }

get_stream_base_url() {
    local local_ip=""
    if [ -n "$DEVICE_IP" ] && command -v ip >/dev/null 2>&1; then
        local_ip=$(ip route get "$DEVICE_IP" 2>/dev/null | awk '{
            for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}
        }')
    fi
    if [ -z "$local_ip" ] && command -v ip >/dev/null 2>&1; then
        local_ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{
            for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}
        }')
    fi
    if [[ "$local_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf 'http://%s:%s' "$local_ip" "${PLAYER_RCLONE_HTTP_PORT:-8080}"
    else
        printf '%s' "$BASE_URL"
    fi
}

build_cache() {
    local folder="$1" key out tmp rpath
    key=$(key_of "$folder")
    out="$CACHE_DIR/songs_${key}.tsv"
    tmp="${out}.tmp.$$"
    rpath="$(rclone_path "$folder")/"
    [ "$folder" = "$ROOT_LABEL" ] && rpath="$(rclone_path)/"

    local stream_base stream_prefix
    stream_base="$(get_stream_base_url)"
    if [[ "$stream_base" == http://* ]]; then
        stream_prefix=""
    else
        stream_prefix="$BASE_PATH"
    fi
    if ! rclone --config "$RCLONE_CFG" lsf "$rpath" --files-only 2>/dev/null | \
        FOLDER="$folder" BASE_URL="$stream_base" URL_PATH_PREFIX="$stream_prefix" ROOT_LABEL="$ROOT_LABEL" python3 -c '
import os, sys, urllib.parse, re
folder = os.environ["FOLDER"]
base = os.environ["BASE_URL"]
prefix = os.environ["URL_PATH_PREFIX"].strip("/")
root = os.environ["ROOT_LABEL"]
rows = []
for line in sys.stdin:
    name = line.rstrip("\n")
    if not name: continue
    encoded_name = urllib.parse.quote(name, safe="")
    path_prefix = f"/{prefix}" if prefix else ""
    if folder == root:
        url = f"{base}{path_prefix}/{encoded_name}"
    else:
        encoded_folder = urllib.parse.quote(folder, safe="")
        url = f"{base}{path_prefix}/{encoded_folder}/{encoded_name}"
    def natural_key(value):
        return [int(part) if part.isdigit() else part.casefold()
                for part in re.split(r"(\d+)", value)]
    rows.append((name, url))
rows.sort(key=lambda row: natural_key(row[0]))
for name, url in rows:
    print(f"{name}\t{url}")
' > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$out"
}
ensure_cache() {
    local folder="$1" force="$2"
    local out="$CACHE_DIR/songs_$(key_of "$folder").tsv"
    local stream_base previous_stream_base age refresh_lock
    stream_base="$(get_stream_base_url)"
    previous_stream_base="$(cat "$STATE_DIR/stream_base_url" 2>/dev/null)"
    if [ "$stream_base" != "$previous_stream_base" ]; then
        # URLs contain the LAN server address; never serve an old cache after it changes.
        force="refresh"
        printf '%s\n' "$stream_base" > "$STATE_DIR/stream_base_url"
    fi

    if [ "$force" = "refresh" ] || [ ! -s "$out" ]; then
        if ! build_cache "$folder"; then
            [ -s "$out" ] && return 0
            return 1
        fi
        return 0
    fi

    age=$(( $(date +%s) - $(stat -c %Y "$out" 2>/dev/null || echo 0) ))
    if [ "$age" -gt "$CACHE_TTL" ]; then
        # Serve the last complete playlist immediately; refresh it atomically in background.
        refresh_lock="${out}.refresh.lock"
        if mkdir "$refresh_lock" 2>/dev/null; then
            (
                if ! build_cache "$folder"; then
                    player_log "CACHE REFRESH WARNING: keeping previous playlist for '$folder'"
                fi
                rmdir "$refresh_lock" 2>/dev/null
            ) >/dev/null 2>&1 </dev/null &
        fi
    fi
    return 0
}

cmd_folders() {
    local out="$CACHE_DIR/folders.txt" force="$1"
    if [ "$force" = "refresh" ] || [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt "$CACHE_TTL" ]; then
        local dirs_tmp="${out}.dirs.$$" files_tmp="${out}.files.$$" sorted_tmp="${out}.sorted.$$"
        if ! rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --dirs-only 2>/dev/null > "$dirs_tmp"; then
            rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
            [ -f "$out" ] && cat "$out"
            return 0
        fi
        if ! rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --files-only 2>/dev/null > "$files_tmp"; then
            rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
            [ -f "$out" ] && cat "$out"
            return 0
        fi
        sed -i 's|/$||' "$dirs_tmp"
        sort -f -V "$dirs_tmp" > "$sorted_tmp"
        if [ -s "$files_tmp" ]; then
            { printf '%s\n' "$ROOT_LABEL"; cat "$sorted_tmp"; } > "${out}.tmp.$$"
        else
            cat "$sorted_tmp" > "${out}.tmp.$$"
        fi
        mv "${out}.tmp.$$" "$out"
        rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
    fi
    cat "$out"
}

cmd_playlist() {
    local folder="$1"
    ensure_cache "$folder" "$2" || return 1
    python3 -c '
import json,sys
rows=[]
with open(sys.argv[1], encoding="utf-8") as f:
    for index,line in enumerate(f):
        parts=line.rstrip("\n").split("\t",1)
        if len(parts)==2:
            rows.append({"index":index,"name":parts[0],"url":parts[1]})
print(json.dumps(rows, ensure_ascii=False))
' "$CACHE_DIR/songs_$(key_of "$folder").tsv"
}

cmd_songs() { ensure_cache "$1" "$2"; cut -f1 "$CACHE_DIR/songs_$(key_of "$1").tsv"; }
cmd_urls()  { ensure_cache "$1" "$2"; cut -f2 "$CACHE_DIR/songs_$(key_of "$1").tsv"; }

cmd_search() {
    local out="$CACHE_DIR/all.txt" tmp="${CACHE_DIR}/all.txt.tmp.$$"
    if [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt 1800 ]; then
        if rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --recursive --files-only 2>/dev/null > "$tmp"; then
            mv "$tmp" "$out"
        else
            rm -f "$tmp"
            [ -f "$out" ] || return 1
        fi
    fi
    grep -iF -- "$1" "$out"
}


cmd_battery() {
    local out=$(termux-battery-status 2>/dev/null)
    if [ -z "$out" ]; then
        echo '{"percentage":0,"status":"UNKNOWN","plugged":"UNPLUGGED"}'
        return
    fi
    echo "$out"
}


set_device_ip() {
    local newip="$1"
    if ! python3 -c 'import ipaddress,sys; ip=ipaddress.ip_address(sys.argv[1]); assert ip.version == 4 and ip.is_private' "$newip" >/dev/null 2>&1; then
        echo "ERROR: enter a valid private IPv4 address"
        return 1
    fi
    save_device_ip "$newip"
    echo "IP set to $newip"
}

get_device_ip() {
    if discover_cast_ip; then
        echo "$DEVICE_IP"
    else
        echo "Not Found"
        return 1
    fi
}

auto_detect_ip() {
    discover_cast_ip || true
}

cmd_duration() {
    local url="$1"
    # Use ffprobe to read the length of the audio file remotely without downloading it
    local dur=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$url" 2>/dev/null)
    if [ -n "$dur" ]; then
        echo "$dur"
    else
        echo "0"
    fi
}

set_playing() { echo "$1" > "$PLAYING_FILE"; }
get_playing() { cat "$PLAYING_FILE" 2>/dev/null || echo "0"; }
get_volume()  { cat "$VOLUME_FILE" 2>/dev/null || echo "60"; }
set_volume() {
    local value="$1"
    if ! [[ "$value" =~ ^[0-9]+$ ]] || [ "$value" -lt 0 ] || [ "$value" -gt 100 ]; then
        echo "ERROR: volume must be a whole number from 0 to 100" >&2
        return 2
    fi
    if cast_vol "$value"; then
        printf '%s\n' "$value" > "$VOLUME_FILE"
        echo "Volume set to ${value}%"
    else
        echo "ERROR: Google Home volume update failed; saved volume was not changed" >&2
        return 1
    fi
}

# Count navigation presses instead of touch flags, which collapse rapid taps.
request_control() {
    local file="$1" lock="${1}.lock" owner n tries=0
    while ! mkdir "$lock" 2>/dev/null; do
        owner=$(cat "$lock/pid" 2>/dev/null)
        if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$lock" 2>/dev/null; continue; fi
        tries=$((tries+1)); [ "$tries" -gt 200 ] && { player_log "CONTROL ERROR: timed out acquiring request lock for $file"; return 1; }
        sleep 0.01
    done
    printf '%s\n' "$$" > "$lock/pid"
    n=$(cat "$file" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] || n=0
    printf '%s\n' "$((n+1))" > "${file}.tmp.$$"
    mv "${file}.tmp.$$" "$file"
    rm -f "$lock/pid"
    rmdir "$lock" 2>/dev/null
}
has_control() {
    local n
    n=$(cat "$1" 2>/dev/null)
    [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt 0 ]
}
consume_control() {
    local file="$1" lock="${1}.lock" owner n result=1 tries=0
    while ! mkdir "$lock" 2>/dev/null; do
        owner=$(cat "$lock/pid" 2>/dev/null)
        if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$lock" 2>/dev/null; continue; fi
        tries=$((tries+1)); [ "$tries" -gt 100 ] && return 1
        sleep 0.01
    done
    printf '%s\n' "$$" > "$lock/pid"
    n=$(cat "$file" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] || n=0
    if [ "$n" -gt 0 ]; then
        n=$((n-1))
        printf '%s\n' "$n" > "${file}.tmp.$$"
        mv "${file}.tmp.$$" "$file"
        result=0
    fi
    rm -f "$lock/pid"
    rmdir "$lock" 2>/dev/null
    return "$result"
}
kill_loop() {
    local pid=""
    if [ -f "$LOOP_PID_FILE" ]; then
        pid=$(cat "$LOOP_PID_FILE" 2>/dev/null)
        [ -n "$pid" ] && kill "$pid" 2>/dev/null
        [ -n "$pid" ] && pkill -P "$pid" 2>/dev/null
    fi
    rm -f "$LOOP_PID_FILE" "$SIG_NEXT" "$SIG_PREV" "$SIG_STOP" "$PAUSED_FILE"
}

run_loop() {
    local folder="$1" start="$2" single="${3:-0}" no_queue="${4:-0}"
    ensure_cache "$folder" || {
        player_log "ERROR: Could not refresh song list for folder: $folder"
        set_playing 0
        return 1
    }
    local tsv="$CACHE_DIR/songs_$(key_of "$folder").tsv"
    [ -s "$tsv" ] || { set_playing 0; return 0; }
    mapfile -t lines < "$tsv"
    local -a display_indices=()
    local total=${#lines[@]}

    # Shuffle exactly once, retaining original indexes for correct UI highlighting.
    if [ "$start" = "random" ]; then
        local -a original_lines=() order=()
        original_lines=("${lines[@]}")
        mapfile -t order < <(shuf -i 0-$((total-1)))
        lines=()
        for original_index in "${order[@]}"; do
            lines+=("${original_lines[$original_index]}")
            display_indices+=("$original_index")
        done
        start=0
    else
        for ((n=0; n<total; n++)); do display_indices+=("$n"); done
    fi
    [ "$total" -eq 0 ] && { set_playing 0; return 0; }
    # Persist exact order for Upcoming Songs, including random mode.
    printf '%s\n' "${lines[@]}" > "$STATE_DIR/active_playlist.tsv"
    printf "folder\n" > "$STATE_DIR/active_playlist_mode"
    printf '0\n' > "$STATE_DIR/current_position"
    [[ "$start" =~ ^[0-9]+$ ]] || start=0
    [ "$start" -lt "$total" ] || { set_playing 0; return 0; }

    rm -f "$SIG_STOP"
    local i="$start"
    while [ "$i" -ge 0 ] && [ "$i" -lt "$total" ]; do
        if [ -f "$SIG_STOP" ]; then
            rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
            cast_stop; set_playing 0; return 0
        fi
        if consume_control "$SIG_NEXT"; then
            player_log "NEXT consumed before track start; moving from index $i to $((i+1))"
            i=$((i+1)); continue
        fi
        if consume_control "$SIG_PREV"; then
            local old_i="$i"
            i=$((i-1)); [ "$i" -lt 0 ] && i=0
            player_log "PREVIOUS consumed before track start; moving from index $old_i to $i"
            continue
        fi

        while [ -f "$PAUSED_FILE" ]; do
            [ -f "$SIG_STOP" ] && break
            if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then break; fi
            sleep 1
        done
        [ -f "$SIG_STOP" ] && continue
        if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then continue; fi

        local entry name url
        entry="${lines[$i]}"
        name=$(printf '%s' "$entry" | cut -f1)
        url=$(printf '%s' "$entry" | cut -f2-)
        if [ -z "$name" ] || [ -z "$url" ]; then
            echo "[$(date '+%H:%M:%S')] Invalid playlist entry at index $i" >> "$STATE_DIR/loop.log"
            i=$((i+1)); continue
        fi

        printf '%s\n' "$folder" > "$FOLDER_FILE"
        printf '%s\n' "${display_indices[$i]}" > "$INDEX_FILE"
        printf '%s\n' "$i" > "$STATE_DIR/current_position"
        printf '%s\n' "$name" > "$FILE_FILE"
        set_playing 1
        rm -f "$PAUSED_FILE"
        player_log "NOW PLAYING [$((i+1))/$total] folder='$folder' track='$name'"
        player_log "CAST LOAD: sending track to Google Home"

        if ! cast_play_fast "$url"; then
            player_log "CAST LOAD WARNING: '$name' did not become active; retrying once"
            if ! cast_play_fast "$url"; then
                player_log "CAST LOAD FAILED TWICE: $name"
                i=$((i+1)); [ "$single" = "1" ] && break
                continue
            fi
        fi

        local seen_active=0 misses=0 startup_checks=0 load_retries=0 status
        local remaining="" end_checks=0
        while true; do
            if [ -f "$SIG_STOP" ]; then
                rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
                cast_stop; set_playing 0; return 0
            fi
            if consume_control "$SIG_NEXT"; then
                local old_i="$i"
                i=$((i+1))
                cancel_pending_cast_load
                player_log "NEXT received during playback: index $old_i -> $i"
                if [ "$i" -ge "$total" ]; then
                    player_log "NEXT: end of playlist reached; stopping Google Home"
                    cast_stop
                fi
                break
            fi
            if consume_control "$SIG_PREV"; then
                local old_i="$i"
                i=$((i-1)); [ "$i" -lt 0 ] && i=0
                cancel_pending_cast_load
                player_log "PREVIOUS received during playback: index $old_i -> $i"
                break
            fi
            if [ -f "$PAUSED_FILE" ]; then sleep 0.2; continue; fi

            status="$(cast_status)"
            if [ -z "$status" ]; then
                player_log "CAST STATUS: empty response; waiting for Google Home"
            elif printf '%s' "$status" | grep -Eiq 'PLAYING|BUFFERING|PAUSED'; then
                seen_active=1; misses=0; startup_checks=0
                remaining="$(cast_remaining_seconds "$status")"
                if printf '%s' "$status" | grep -Fq '(PLAYING)' && [[ "$remaining" =~ ^[0-9]+$ ]]; then
                    if [ "$remaining" -le 1 ]; then
                        end_checks=$((end_checks+1))
                        if [ "$end_checks" -ge 2 ]; then
                            player_log "TRACK END: Google Home reports ${remaining}s remaining; advancing from '$name'"
                            i=$((i+1)); break
                        fi
                    else
                        end_checks=0
                    fi
                else
                    end_checks=0
                fi
            elif [ "$seen_active" -eq 1 ]; then
                misses=$((misses+1))
                if [ "$misses" -ge 3 ]; then i=$((i+1)); break; fi
            else
                startup_checks=$((startup_checks+1))
                if [ "$startup_checks" -ge 15 ]; then
                    load_retries=$((load_retries+1))
                    if [ "$load_retries" -le 2 ] && cast_play_fast "$url"; then
                        startup_checks=0
                    else
                        player_log "PLAYBACK ERROR: track never became active after retries: $name"
                        i=$((i+1)); break
                    fi
                fi
            fi
            sleep 0.1
        done
        [ "$single" = "1" ] && break
    done

    # Scheduled playback must stay inside its selected folder/song.
    # Do not hand off to manual folder/song queues when this run completes.
    if [ "$no_queue" = "1" ]; then
        player_log "SCHEDULE PLAYBACK COMPLETE: queue handoff suppressed"
        set_playing 0
        return 0
    fi

    local qfile="$STATE_DIR/queue.txt"
    if [ -s "$qfile" ]; then
        local next_folder
        next_folder=$(head -1 "$qfile")
        sed -i '1d' "$qfile"
        if [ -n "$next_folder" ]; then run_loop "$next_folder" 0; return; fi
    fi

    local qsfile="$STATE_DIR/queue_songs.txt"
    if [ -s "$qsfile" ]; then
        local queued entry_folder entry_index
        queued=$(head -1 "$qsfile")
        sed -i '1d' "$qsfile"
        entry_folder=$(printf '%s' "$queued" | cut -f1)
        entry_index=$(printf '%s' "$queued" | cut -f2)
        if [ -n "$entry_folder" ] && [[ "$entry_index" =~ ^[0-9]+$ ]]; then
            run_loop "$entry_folder" "$entry_index" 1
            return
        fi
    fi
    set_playing 0
}
case "$1" in
    folders)     cmd_folders "$2" ;;
    songs)       cmd_songs "$2" "$3" ;;
    playlist)    cmd_playlist "$2" "$3" ;;
    urls)        cmd_urls "$2" "$3" ;;
    search)      cmd_search "$2" ;;
    play-one)    
        kill_loop
        : > "$STATE_DIR/queue.txt"
        setsid bash "$0" _run "$2" "$3" >/dev/null 2>&1 < /dev/null & echo $! > "$LOOP_PID_FILE" 
        ;;
    play-folder) 
        kill_loop
        : > "$STATE_DIR/queue.txt"
        setsid bash "$0" _run "$2" 0 >/dev/null 2>&1 < /dev/null & echo $! > "$LOOP_PID_FILE" 
        ;;
    _run)        run_loop "$2" "$3" "${4:-0}" ;;
    _loop)       run_loop "$2" 0 ;;
    _multi)      
        while IFS= read -r fld; do
            [ -z "$fld" ] && continue
            run_loop "$fld" 0
        done < "$2"
        ;;
    next)
        if request_control "$SIG_NEXT"; then player_log "CONTROL REQUEST: NEXT button/command received"; echo "next requested"; else player_log "CONTROL ERROR: could not queue NEXT"; echo "next request failed"; exit 1; fi
        ;;
    prev)
        if request_control "$SIG_PREV"; then player_log "CONTROL REQUEST: PREVIOUS button/command received"; echo "prev requested"; else player_log "CONTROL ERROR: could not queue PREVIOUS"; echo "prev request failed"; exit 1; fi
        ;;
    pause)
        if ! cast_pause; then
            player_log "CONTROL FAILED: PAUSE command was not accepted by Google Home"
            echo "Google Home pause command failed"
            exit 1
        fi
        set_playing 0
        touch "$PAUSED_FILE"
        echo "paused"
        ;;
    resume)
        if [ -f "$LOOP_PID_FILE" ] && kill -0 "$(cat "$LOOP_PID_FILE")" 2>/dev/null; then
            if ! cast_resume; then
                player_log "CONTROL FAILED: RESUME command was not accepted by Google Home"
                echo "Google Home resume command failed"
                exit 1
            fi
            set_playing 1
            rm -f "$PAUSED_FILE"
            echo "resumed"
        else
            echo "no active loop; use play-folder/play-one"
            exit 1
        fi
        ;;
    stop)
        if [ -f "$LOOP_PID_FILE" ] && kill -0 "$(cat "$LOOP_PID_FILE" 2>/dev/null)" 2>/dev/null; then
            touch "$SIG_STOP"
            echo "stop requested"
        else
            cast_stop
            set_playing 0
            rm -f "$SIG_STOP"
            echo "stopped"
        fi
        ;;
    queue)       cat "$STATE_DIR/queue.txt" 2>/dev/null || echo "" ;;
    setvol)      set_volume "$2" ;;
    getvol)      cast_retry volume ;;
    setip)       set_device_ip "$2" ;;
    getip)       get_device_ip ;;
    duration)    cmd_duration "$2" ;;
    clear-queue) rm -f "$STATE_DIR/queue.txt" "$STATE_DIR/queue_songs.txt" "$STATE_DIR/day_queue.txt" ;;
    battery)     cmd_battery ;;
    cast-time)
        cast_retry status
        ;;
    status)
        echo "folder: $(cat "$FOLDER_FILE")"
        echo "index: $(cat "$INDEX_FILE")"
        echo "file: $(cat "$FILE_FILE")"
        echo "playing: $(get_playing)"
        echo "paused: $([ -f "$PAUSED_FILE" ] && echo 1 || echo 0)"
        echo "volume: $(get_volume)"
        ;;
    _run_day_queue)
        DAYQ="$STATE_DIR/day_queue.txt"
        [ ! -s "$DAYQ" ] && { set_playing 0; exit 0; }
        
        # Read the tab-separated file into an array
        mapfile -t lines < <(shuf "$DAYQ")
        # Persist the shuffled Day Collection order for Upcoming Songs.
        printf '%s\n' "${lines[@]}" > "$STATE_DIR/active_playlist.tsv"
        printf "day\n" > "$STATE_DIR/active_playlist_mode"
        printf '0\n' > "$STATE_DIR/current_position"
        total=${#lines[@]}
        [ "$total" -eq 0 ] && { set_playing 0; exit 0; }
        
        rm -f "$SIG_STOP"
        i=0
        while [ "$i" -ge 0 ] && [ "$i" -lt "$total" ]; do
            if [ -f "$SIG_STOP" ]; then rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"; cast_stop; set_playing 0; exit 0; fi
            if consume_control "$SIG_NEXT"; then
                i=$((i+1))
                [ "$i" -ge "$total" ] && cast_stop
                continue
            fi
            if consume_control "$SIG_PREV"; then
                i=$((i-1)); [ "$i" -lt 0 ] && i=0
                continue
            fi

            while [ -f "$PAUSED_FILE" ]; do
                [ -f "$SIG_STOP" ] && break
                if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then break; fi
                sleep 1
            done
            if [ -f "$SIG_STOP" ]; then continue; fi
            if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then continue; fi

            entry="${lines[$i]}"
            fld=$(printf '%s' "$entry" | cut -f1)
            url=$(printf '%s' "$entry" | cut -f2)
            name=$(basename "$url")

            echo "$fld" > "$FOLDER_FILE"; echo "$i" > "$INDEX_FILE"; echo "$name" > "$FILE_FILE"
            echo "$i" > "$STATE_DIR/current_position"
            set_playing 1
            rm -f "$PAUSED_FILE"

            echo "[$(date '+%H:%M:%S')] DayAll [$((i+1))/$total]: $name" >> "$STATE_DIR/loop.log"
            
            if ! cast_play_fast "$url"; then
                player_log "DAY QUEUE LOAD WARNING: '$name' did not become active; retrying once"
                if ! cast_play_fast "$url"; then
                    player_log "DAY QUEUE LOAD FAILED TWICE: $name"
                    i=$((i+1))
                    continue
                fi
            fi

            seen_active=0; misses=0; startup_checks=0; load_retries=0; status=""
            remaining=""; end_checks=0
            while true; do
                if [ -f "$SIG_STOP" ]; then
                    rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
                    cast_stop; set_playing 0; exit 0
                fi
                if consume_control "$SIG_NEXT"; then
                    i=$((i+1))
                    [ "$i" -ge "$total" ] && cast_stop
                    break
                fi
                if consume_control "$SIG_PREV"; then
                    i=$((i-1)); [ "$i" -lt 0 ] && i=0
                    break
                fi
                if [ -f "$PAUSED_FILE" ]; then sleep 1; continue; fi

                status="$(cast_status)"
                if printf '%s' "$status" | grep -Eiq 'PLAYING|BUFFERING|PAUSED'; then
                    seen_active=1; misses=0; startup_checks=0
                    remaining="$(cast_remaining_seconds "$status")"
                    if printf '%s' "$status" | grep -Fq '(PLAYING)' && [[ "$remaining" =~ ^[0-9]+$ ]]; then
                        if [ "$remaining" -le 1 ]; then
                            end_checks=$((end_checks+1))
                            if [ "$end_checks" -ge 2 ]; then
                                player_log "DAY QUEUE TRACK END: Google Home reports ${remaining}s remaining; advancing"
                                i=$((i+1)); break
                            fi
                        else
                            end_checks=0
                        fi
                    else
                        end_checks=0
                    fi
                elif [ "$seen_active" -eq 1 ]; then
                    misses=$((misses+1))
                    if [ "$misses" -ge 3 ]; then i=$((i+1)); break; fi
                else
                    startup_checks=$((startup_checks+1))
                    if [ "$startup_checks" -ge 15 ]; then
                        load_retries=$((load_retries+1))
                        if [ "$load_retries" -le 2 ] && cast_play_fast "$url"; then
                            startup_checks=0
                        else
                            echo "[$(date '+%H:%M:%S')] Day queue track never became active: $name" >> "$STATE_DIR/loop.log"
                            i=$((i+1)); break
                        fi
                    fi
                fi
                sleep 1
            done
        done
        rm -f "$DAYQ"
        set_playing 0
        ;;
    kill-loop)   kill_loop ;;
esac
\r'/}"
    if [[ ! "$url" =~ ^https?://[^[:space:]]+$ ]]; then
        player_log "CAST LOAD ERROR: invalid stream URL"
        return 2
    fi

    # Refresh the speaker's DHCP address by its stable MAC before every
    # load. Otherwise a stale saved IP can make Cast load silently hang.
    refreshed_ip="$(find_google_home_ip_by_mac 2>/dev/null)" || refreshed_ip=""
    if [ -n "$refreshed_ip" ] && [ "$refreshed_ip" != "$DEVICE_IP" ]; then
        player_log "CAST RECOVERY: refreshing Google Home IP $DEVICE_IP -> $refreshed_ip before load"
        save_device_ip "$refreshed_ip"
    fi

    cancel_pending_cast_load
    cast_retry load "$url" >/dev/null 2>&1 &
    CAST_LOAD_PID=$!
    # Give the CLI a brief opportunity to send the Cast request, but never
    # wait for its slow response. The playback loop monitors actual status.
    sleep 0.25
    if ! kill -0 "$CAST_LOAD_PID" 2>/dev/null; then
        wait "$CAST_LOAD_PID"
        rc=$?
        CAST_LOAD_PID=""
        return "$rc"
    fi
    player_log "CAST LOAD: request dispatched; monitoring playback asynchronously"
    return 0
}

cast_pause()  { cast_retry pause >/dev/null 2>&1; }
cast_resume() { cast_retry unpause >/dev/null 2>&1; }
cast_stop()   { cast_retry stop >/dev/null 2>&1; }
cast_status() { cast_retry status 2>&1; }

# go-chromecast reports live playback time as remaining/total seconds.
cast_remaining_seconds() {
    printf '%s\n' "$1" | sed -nE 's/.*time remaining=([0-9]+)s\/[0-9]+s.*/\1/p' | head -1
}

is_playing() {
    cast_status | grep -q "(PLAYING)"
}

cast_vol() {
    local v=$1
    local f=$(python3 -c "print(f'{$v/100:.2f}')")
    cast_retry volume "$f"
}

key_of() { echo -n "$1" | md5sum | cut -d' ' -f1; }

get_stream_base_url() {
    local local_ip=""
    if [ -n "$DEVICE_IP" ] && command -v ip >/dev/null 2>&1; then
        local_ip=$(ip route get "$DEVICE_IP" 2>/dev/null | awk '{
            for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}
        }')
    fi
    if [ -z "$local_ip" ] && command -v ip >/dev/null 2>&1; then
        local_ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{
            for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}
        }')
    fi
    if [[ "$local_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf 'http://%s:%s' "$local_ip" "${PLAYER_RCLONE_HTTP_PORT:-8080}"
    else
        printf '%s' "$BASE_URL"
    fi
}

build_cache() {
    local folder="$1" key out tmp rpath
    key=$(key_of "$folder")
    out="$CACHE_DIR/songs_${key}.tsv"
    tmp="${out}.tmp.$$"
    rpath="$(rclone_path "$folder")/"
    [ "$folder" = "$ROOT_LABEL" ] && rpath="$(rclone_path)/"

    local stream_base stream_prefix
    stream_base="$(get_stream_base_url)"
    if [[ "$stream_base" == http://* ]]; then
        stream_prefix=""
    else
        stream_prefix="$BASE_PATH"
    fi
    if ! rclone --config "$RCLONE_CFG" lsf "$rpath" --files-only 2>/dev/null | \
        FOLDER="$folder" BASE_URL="$stream_base" URL_PATH_PREFIX="$stream_prefix" ROOT_LABEL="$ROOT_LABEL" python3 -c '
import os, sys, urllib.parse, re
folder = os.environ["FOLDER"]
base = os.environ["BASE_URL"]
prefix = os.environ["URL_PATH_PREFIX"].strip("/")
root = os.environ["ROOT_LABEL"]
rows = []
for line in sys.stdin:
    name = line.rstrip("\n")
    if not name: continue
    encoded_name = urllib.parse.quote(name, safe="")
    path_prefix = f"/{prefix}" if prefix else ""
    if folder == root:
        url = f"{base}{path_prefix}/{encoded_name}"
    else:
        encoded_folder = urllib.parse.quote(folder, safe="")
        url = f"{base}{path_prefix}/{encoded_folder}/{encoded_name}"
    def natural_key(value):
        return [int(part) if part.isdigit() else part.casefold()
                for part in re.split(r"(\d+)", value)]
    rows.append((name, url))
rows.sort(key=lambda row: natural_key(row[0]))
for name, url in rows:
    print(f"{name}\t{url}")
' > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$out"
}
ensure_cache() {
    local folder="$1" force="$2"
    local out="$CACHE_DIR/songs_$(key_of "$folder").tsv"
    local stream_base previous_stream_base age refresh_lock
    stream_base="$(get_stream_base_url)"
    previous_stream_base="$(cat "$STATE_DIR/stream_base_url" 2>/dev/null)"
    if [ "$stream_base" != "$previous_stream_base" ]; then
        # URLs contain the LAN server address; never serve an old cache after it changes.
        force="refresh"
        printf '%s\n' "$stream_base" > "$STATE_DIR/stream_base_url"
    fi

    if [ "$force" = "refresh" ] || [ ! -s "$out" ]; then
        if ! build_cache "$folder"; then
            [ -s "$out" ] && return 0
            return 1
        fi
        return 0
    fi

    age=$(( $(date +%s) - $(stat -c %Y "$out" 2>/dev/null || echo 0) ))
    if [ "$age" -gt "$CACHE_TTL" ]; then
        # Serve the last complete playlist immediately; refresh it atomically in background.
        refresh_lock="${out}.refresh.lock"
        if mkdir "$refresh_lock" 2>/dev/null; then
            (
                if ! build_cache "$folder"; then
                    player_log "CACHE REFRESH WARNING: keeping previous playlist for '$folder'"
                fi
                rmdir "$refresh_lock" 2>/dev/null
            ) >/dev/null 2>&1 </dev/null &
        fi
    fi
    return 0
}

cmd_folders() {
    local out="$CACHE_DIR/folders.txt" force="$1"
    if [ "$force" = "refresh" ] || [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt "$CACHE_TTL" ]; then
        local dirs_tmp="${out}.dirs.$$" files_tmp="${out}.files.$$" sorted_tmp="${out}.sorted.$$"
        if ! rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --dirs-only 2>/dev/null > "$dirs_tmp"; then
            rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
            [ -f "$out" ] && cat "$out"
            return 0
        fi
        if ! rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --files-only 2>/dev/null > "$files_tmp"; then
            rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
            [ -f "$out" ] && cat "$out"
            return 0
        fi
        sed -i 's|/$||' "$dirs_tmp"
        sort -f -V "$dirs_tmp" > "$sorted_tmp"
        if [ -s "$files_tmp" ]; then
            { printf '%s\n' "$ROOT_LABEL"; cat "$sorted_tmp"; } > "${out}.tmp.$$"
        else
            cat "$sorted_tmp" > "${out}.tmp.$$"
        fi
        mv "${out}.tmp.$$" "$out"
        rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
    fi
    cat "$out"
}

cmd_playlist() {
    local folder="$1"
    ensure_cache "$folder" "$2" || return 1
    python3 -c '
import json,sys
rows=[]
with open(sys.argv[1], encoding="utf-8") as f:
    for index,line in enumerate(f):
        parts=line.rstrip("\n").split("\t",1)
        if len(parts)==2:
            rows.append({"index":index,"name":parts[0],"url":parts[1]})
print(json.dumps(rows, ensure_ascii=False))
' "$CACHE_DIR/songs_$(key_of "$folder").tsv"
}

cmd_songs() { ensure_cache "$1" "$2"; cut -f1 "$CACHE_DIR/songs_$(key_of "$1").tsv"; }
cmd_urls()  { ensure_cache "$1" "$2"; cut -f2 "$CACHE_DIR/songs_$(key_of "$1").tsv"; }

cmd_search() {
    local out="$CACHE_DIR/all.txt" tmp="${CACHE_DIR}/all.txt.tmp.$$"
    if [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt 1800 ]; then
        if rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --recursive --files-only 2>/dev/null > "$tmp"; then
            mv "$tmp" "$out"
        else
            rm -f "$tmp"
            [ -f "$out" ] || return 1
        fi
    fi
    grep -iF -- "$1" "$out"
}


cmd_battery() {
    local out=$(termux-battery-status 2>/dev/null)
    if [ -z "$out" ]; then
        echo '{"percentage":0,"status":"UNKNOWN","plugged":"UNPLUGGED"}'
        return
    fi
    echo "$out"
}


set_device_ip() {
    local newip="$1"
    if ! python3 -c 'import ipaddress,sys; ip=ipaddress.ip_address(sys.argv[1]); assert ip.version == 4 and ip.is_private' "$newip" >/dev/null 2>&1; then
        echo "ERROR: enter a valid private IPv4 address"
        return 1
    fi
    save_device_ip "$newip"
    echo "IP set to $newip"
}

get_device_ip() {
    if discover_cast_ip; then
        echo "$DEVICE_IP"
    else
        echo "Not Found"
        return 1
    fi
}

auto_detect_ip() {
    discover_cast_ip || true
}

cmd_duration() {
    local url="$1"
    # Use ffprobe to read the length of the audio file remotely without downloading it
    local dur=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$url" 2>/dev/null)
    if [ -n "$dur" ]; then
        echo "$dur"
    else
        echo "0"
    fi
}

set_playing() { echo "$1" > "$PLAYING_FILE"; }
get_playing() { cat "$PLAYING_FILE" 2>/dev/null || echo "0"; }
get_volume()  { cat "$VOLUME_FILE" 2>/dev/null || echo "60"; }
set_volume() {
    local value="$1"
    if ! [[ "$value" =~ ^[0-9]+$ ]] || [ "$value" -lt 0 ] || [ "$value" -gt 100 ]; then
        echo "ERROR: volume must be a whole number from 0 to 100" >&2
        return 2
    fi
    if cast_vol "$value"; then
        printf '%s\n' "$value" > "$VOLUME_FILE"
        echo "Volume set to ${value}%"
    else
        echo "ERROR: Google Home volume update failed; saved volume was not changed" >&2
        return 1
    fi
}

# Count navigation presses instead of touch flags, which collapse rapid taps.
request_control() {
    local file="$1" lock="${1}.lock" owner n tries=0
    while ! mkdir "$lock" 2>/dev/null; do
        owner=$(cat "$lock/pid" 2>/dev/null)
        if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$lock" 2>/dev/null; continue; fi
        tries=$((tries+1)); [ "$tries" -gt 200 ] && { player_log "CONTROL ERROR: timed out acquiring request lock for $file"; return 1; }
        sleep 0.01
    done
    printf '%s\n' "$$" > "$lock/pid"
    n=$(cat "$file" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] || n=0
    printf '%s\n' "$((n+1))" > "${file}.tmp.$$"
    mv "${file}.tmp.$$" "$file"
    rm -f "$lock/pid"
    rmdir "$lock" 2>/dev/null
}
has_control() {
    local n
    n=$(cat "$1" 2>/dev/null)
    [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt 0 ]
}
consume_control() {
    local file="$1" lock="${1}.lock" owner n result=1 tries=0
    while ! mkdir "$lock" 2>/dev/null; do
        owner=$(cat "$lock/pid" 2>/dev/null)
        if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$lock" 2>/dev/null; continue; fi
        tries=$((tries+1)); [ "$tries" -gt 100 ] && return 1
        sleep 0.01
    done
    printf '%s\n' "$$" > "$lock/pid"
    n=$(cat "$file" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] || n=0
    if [ "$n" -gt 0 ]; then
        n=$((n-1))
        printf '%s\n' "$n" > "${file}.tmp.$$"
        mv "${file}.tmp.$$" "$file"
        result=0
    fi
    rm -f "$lock/pid"
    rmdir "$lock" 2>/dev/null
    return "$result"
}
kill_loop() {
    local pid=""
    if [ -f "$LOOP_PID_FILE" ]; then
        pid=$(cat "$LOOP_PID_FILE" 2>/dev/null)
        [ -n "$pid" ] && kill "$pid" 2>/dev/null
        [ -n "$pid" ] && pkill -P "$pid" 2>/dev/null
    fi
    rm -f "$LOOP_PID_FILE" "$SIG_NEXT" "$SIG_PREV" "$SIG_STOP" "$PAUSED_FILE"
}

run_loop() {
    local folder="$1" start="$2" single="${3:-0}" no_queue="${4:-0}"
    ensure_cache "$folder" || {
        player_log "ERROR: Could not refresh song list for folder: $folder"
        set_playing 0
        return 1
    }
    local tsv="$CACHE_DIR/songs_$(key_of "$folder").tsv"
    [ -s "$tsv" ] || { set_playing 0; return 0; }
    mapfile -t lines < "$tsv"
    local -a display_indices=()
    local total=${#lines[@]}

    # Shuffle exactly once, retaining original indexes for correct UI highlighting.
    if [ "$start" = "random" ]; then
        local -a original_lines=() order=()
        original_lines=("${lines[@]}")
        mapfile -t order < <(shuf -i 0-$((total-1)))
        lines=()
        for original_index in "${order[@]}"; do
            lines+=("${original_lines[$original_index]}")
            display_indices+=("$original_index")
        done
        start=0
    else
        for ((n=0; n<total; n++)); do display_indices+=("$n"); done
    fi
    [ "$total" -eq 0 ] && { set_playing 0; return 0; }
    # Persist exact order for Upcoming Songs, including random mode.
    printf '%s\n' "${lines[@]}" > "$STATE_DIR/active_playlist.tsv"
    printf "folder\n" > "$STATE_DIR/active_playlist_mode"
    printf '0\n' > "$STATE_DIR/current_position"
    [[ "$start" =~ ^[0-9]+$ ]] || start=0
    [ "$start" -lt "$total" ] || { set_playing 0; return 0; }

    rm -f "$SIG_STOP"
    local i="$start"
    while [ "$i" -ge 0 ] && [ "$i" -lt "$total" ]; do
        if [ -f "$SIG_STOP" ]; then
            rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
            cast_stop; set_playing 0; return 0
        fi
        if consume_control "$SIG_NEXT"; then
            player_log "NEXT consumed before track start; moving from index $i to $((i+1))"
            i=$((i+1)); continue
        fi
        if consume_control "$SIG_PREV"; then
            local old_i="$i"
            i=$((i-1)); [ "$i" -lt 0 ] && i=0
            player_log "PREVIOUS consumed before track start; moving from index $old_i to $i"
            continue
        fi

        while [ -f "$PAUSED_FILE" ]; do
            [ -f "$SIG_STOP" ] && break
            if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then break; fi
            sleep 1
        done
        [ -f "$SIG_STOP" ] && continue
        if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then continue; fi

        local entry name url
        entry="${lines[$i]}"
        name=$(printf '%s' "$entry" | cut -f1)
        url=$(printf '%s' "$entry" | cut -f2-)
        if [ -z "$name" ] || [ -z "$url" ]; then
            echo "[$(date '+%H:%M:%S')] Invalid playlist entry at index $i" >> "$STATE_DIR/loop.log"
            i=$((i+1)); continue
        fi

        printf '%s\n' "$folder" > "$FOLDER_FILE"
        printf '%s\n' "${display_indices[$i]}" > "$INDEX_FILE"
        printf '%s\n' "$i" > "$STATE_DIR/current_position"
        printf '%s\n' "$name" > "$FILE_FILE"
        set_playing 1
        rm -f "$PAUSED_FILE"
        player_log "NOW PLAYING [$((i+1))/$total] folder='$folder' track='$name'"
        player_log "CAST LOAD: sending track to Google Home"

        if ! cast_play_fast "$url"; then
            player_log "CAST LOAD WARNING: '$name' did not become active; retrying once"
            if ! cast_play_fast "$url"; then
                player_log "CAST LOAD FAILED TWICE: $name"
                i=$((i+1)); [ "$single" = "1" ] && break
                continue
            fi
        fi

        local seen_active=0 misses=0 startup_checks=0 load_retries=0 status
        local remaining="" end_checks=0
        while true; do
            if [ -f "$SIG_STOP" ]; then
                rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
                cast_stop; set_playing 0; return 0
            fi
            if consume_control "$SIG_NEXT"; then
                local old_i="$i"
                i=$((i+1))
                cancel_pending_cast_load
                player_log "NEXT received during playback: index $old_i -> $i"
                if [ "$i" -ge "$total" ]; then
                    player_log "NEXT: end of playlist reached; stopping Google Home"
                    cast_stop
                fi
                break
            fi
            if consume_control "$SIG_PREV"; then
                local old_i="$i"
                i=$((i-1)); [ "$i" -lt 0 ] && i=0
                cancel_pending_cast_load
                player_log "PREVIOUS received during playback: index $old_i -> $i"
                break
            fi
            if [ -f "$PAUSED_FILE" ]; then sleep 0.2; continue; fi

            status="$(cast_status)"
            if [ -z "$status" ]; then
                player_log "CAST STATUS: empty response; waiting for Google Home"
            elif printf '%s' "$status" | grep -Eiq 'PLAYING|BUFFERING|PAUSED'; then
                seen_active=1; misses=0; startup_checks=0
                remaining="$(cast_remaining_seconds "$status")"
                if printf '%s' "$status" | grep -Fq '(PLAYING)' && [[ "$remaining" =~ ^[0-9]+$ ]]; then
                    if [ "$remaining" -le 1 ]; then
                        end_checks=$((end_checks+1))
                        if [ "$end_checks" -ge 2 ]; then
                            player_log "TRACK END: Google Home reports ${remaining}s remaining; advancing from '$name'"
                            i=$((i+1)); break
                        fi
                    else
                        end_checks=0
                    fi
                else
                    end_checks=0
                fi
            elif [ "$seen_active" -eq 1 ]; then
                misses=$((misses+1))
                if [ "$misses" -ge 3 ]; then i=$((i+1)); break; fi
            else
                startup_checks=$((startup_checks+1))
                if [ "$startup_checks" -ge 15 ]; then
                    load_retries=$((load_retries+1))
                    if [ "$load_retries" -le 2 ] && cast_play_fast "$url"; then
                        startup_checks=0
                    else
                        player_log "PLAYBACK ERROR: track never became active after retries: $name"
                        i=$((i+1)); break
                    fi
                fi
            fi
            sleep 0.1
        done
        [ "$single" = "1" ] && break
    done

    # Scheduled playback must stay inside its selected folder/song.
    # Do not hand off to manual folder/song queues when this run completes.
    if [ "$no_queue" = "1" ]; then
        player_log "SCHEDULE PLAYBACK COMPLETE: queue handoff suppressed"
        set_playing 0
        return 0
    fi

    local qfile="$STATE_DIR/queue.txt"
    if [ -s "$qfile" ]; then
        local next_folder
        next_folder=$(head -1 "$qfile")
        sed -i '1d' "$qfile"
        if [ -n "$next_folder" ]; then run_loop "$next_folder" 0; return; fi
    fi

    local qsfile="$STATE_DIR/queue_songs.txt"
    if [ -s "$qsfile" ]; then
        local queued entry_folder entry_index
        queued=$(head -1 "$qsfile")
        sed -i '1d' "$qsfile"
        entry_folder=$(printf '%s' "$queued" | cut -f1)
        entry_index=$(printf '%s' "$queued" | cut -f2)
        if [ -n "$entry_folder" ] && [[ "$entry_index" =~ ^[0-9]+$ ]]; then
            run_loop "$entry_folder" "$entry_index" 1
            return
        fi
    fi
    set_playing 0
}
case "$1" in
    folders)     cmd_folders "$2" ;;
    songs)       cmd_songs "$2" "$3" ;;
    playlist)    cmd_playlist "$2" "$3" ;;
    urls)        cmd_urls "$2" "$3" ;;
    search)      cmd_search "$2" ;;
    play-one)    
        kill_loop
        : > "$STATE_DIR/queue.txt"
        setsid bash "$0" _run "$2" "$3" >/dev/null 2>&1 < /dev/null & echo $! > "$LOOP_PID_FILE" 
        ;;
    play-folder) 
        kill_loop
        : > "$STATE_DIR/queue.txt"
        setsid bash "$0" _run "$2" 0 >/dev/null 2>&1 < /dev/null & echo $! > "$LOOP_PID_FILE" 
        ;;
    _run)        run_loop "$2" "$3" "${4:-0}" ;;
    _loop)       run_loop "$2" 0 ;;
    _multi)      
        while IFS= read -r fld; do
            [ -z "$fld" ] && continue
            run_loop "$fld" 0
        done < "$2"
        ;;
    next)
        if request_control "$SIG_NEXT"; then player_log "CONTROL REQUEST: NEXT button/command received"; echo "next requested"; else player_log "CONTROL ERROR: could not queue NEXT"; echo "next request failed"; exit 1; fi
        ;;
    prev)
        if request_control "$SIG_PREV"; then player_log "CONTROL REQUEST: PREVIOUS button/command received"; echo "prev requested"; else player_log "CONTROL ERROR: could not queue PREVIOUS"; echo "prev request failed"; exit 1; fi
        ;;
    pause)
        if ! cast_pause; then
            player_log "CONTROL FAILED: PAUSE command was not accepted by Google Home"
            echo "Google Home pause command failed"
            exit 1
        fi
        set_playing 0
        touch "$PAUSED_FILE"
        echo "paused"
        ;;
    resume)
        if [ -f "$LOOP_PID_FILE" ] && kill -0 "$(cat "$LOOP_PID_FILE")" 2>/dev/null; then
            if ! cast_resume; then
                player_log "CONTROL FAILED: RESUME command was not accepted by Google Home"
                echo "Google Home resume command failed"
                exit 1
            fi
            set_playing 1
            rm -f "$PAUSED_FILE"
            echo "resumed"
        else
            echo "no active loop; use play-folder/play-one"
            exit 1
        fi
        ;;
    stop)
        if [ -f "$LOOP_PID_FILE" ] && kill -0 "$(cat "$LOOP_PID_FILE" 2>/dev/null)" 2>/dev/null; then
            touch "$SIG_STOP"
            echo "stop requested"
        else
            cast_stop
            set_playing 0
            rm -f "$SIG_STOP"
            echo "stopped"
        fi
        ;;
    queue)       cat "$STATE_DIR/queue.txt" 2>/dev/null || echo "" ;;
    setvol)      set_volume "$2" ;;
    getvol)      cast_retry volume ;;
    setip)       set_device_ip "$2" ;;
    getip)       get_device_ip ;;
    duration)    cmd_duration "$2" ;;
    clear-queue) rm -f "$STATE_DIR/queue.txt" "$STATE_DIR/queue_songs.txt" "$STATE_DIR/day_queue.txt" ;;
    battery)     cmd_battery ;;
    cast-time)
        cast_retry status
        ;;
    status)
        echo "folder: $(cat "$FOLDER_FILE")"
        echo "index: $(cat "$INDEX_FILE")"
        echo "file: $(cat "$FILE_FILE")"
        echo "playing: $(get_playing)"
        echo "paused: $([ -f "$PAUSED_FILE" ] && echo 1 || echo 0)"
        echo "volume: $(get_volume)"
        ;;
    _run_day_queue)
        DAYQ="$STATE_DIR/day_queue.txt"
        [ ! -s "$DAYQ" ] && { set_playing 0; exit 0; }
        
        # Read the tab-separated file into an array
        mapfile -t lines < <(shuf "$DAYQ")
        # Persist the shuffled Day Collection order for Upcoming Songs.
        printf '%s\n' "${lines[@]}" > "$STATE_DIR/active_playlist.tsv"
        printf "day\n" > "$STATE_DIR/active_playlist_mode"
        printf '0\n' > "$STATE_DIR/current_position"
        total=${#lines[@]}
        [ "$total" -eq 0 ] && { set_playing 0; exit 0; }
        
        rm -f "$SIG_STOP"
        i=0
        while [ "$i" -ge 0 ] && [ "$i" -lt "$total" ]; do
            if [ -f "$SIG_STOP" ]; then rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"; cast_stop; set_playing 0; exit 0; fi
            if consume_control "$SIG_NEXT"; then
                i=$((i+1))
                [ "$i" -ge "$total" ] && cast_stop
                continue
            fi
            if consume_control "$SIG_PREV"; then
                i=$((i-1)); [ "$i" -lt 0 ] && i=0
                continue
            fi

            while [ -f "$PAUSED_FILE" ]; do
                [ -f "$SIG_STOP" ] && break
                if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then break; fi
                sleep 1
            done
            if [ -f "$SIG_STOP" ]; then continue; fi
            if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then continue; fi

            entry="${lines[$i]}"
            fld=$(printf '%s' "$entry" | cut -f1)
            url=$(printf '%s' "$entry" | cut -f2)
            name=$(basename "$url")

            echo "$fld" > "$FOLDER_FILE"; echo "$i" > "$INDEX_FILE"; echo "$name" > "$FILE_FILE"
            echo "$i" > "$STATE_DIR/current_position"
            set_playing 1
            rm -f "$PAUSED_FILE"

            echo "[$(date '+%H:%M:%S')] DayAll [$((i+1))/$total]: $name" >> "$STATE_DIR/loop.log"
            
            if ! cast_play_fast "$url"; then
                player_log "DAY QUEUE LOAD WARNING: '$name' did not become active; retrying once"
                if ! cast_play_fast "$url"; then
                    player_log "DAY QUEUE LOAD FAILED TWICE: $name"
                    i=$((i+1))
                    continue
                fi
            fi

            seen_active=0; misses=0; startup_checks=0; load_retries=0; status=""
            remaining=""; end_checks=0
            while true; do
                if [ -f "$SIG_STOP" ]; then
                    rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
                    cast_stop; set_playing 0; exit 0
                fi
                if consume_control "$SIG_NEXT"; then
                    i=$((i+1))
                    [ "$i" -ge "$total" ] && cast_stop
                    break
                fi
                if consume_control "$SIG_PREV"; then
                    i=$((i-1)); [ "$i" -lt 0 ] && i=0
                    break
                fi
                if [ -f "$PAUSED_FILE" ]; then sleep 1; continue; fi

                status="$(cast_status)"
                if printf '%s' "$status" | grep -Eiq 'PLAYING|BUFFERING|PAUSED'; then
                    seen_active=1; misses=0; startup_checks=0
                    remaining="$(cast_remaining_seconds "$status")"
                    if printf '%s' "$status" | grep -Fq '(PLAYING)' && [[ "$remaining" =~ ^[0-9]+$ ]]; then
                        if [ "$remaining" -le 1 ]; then
                            end_checks=$((end_checks+1))
                            if [ "$end_checks" -ge 2 ]; then
                                player_log "DAY QUEUE TRACK END: Google Home reports ${remaining}s remaining; advancing"
                                i=$((i+1)); break
                            fi
                        else
                            end_checks=0
                        fi
                    else
                        end_checks=0
                    fi
                elif [ "$seen_active" -eq 1 ]; then
                    misses=$((misses+1))
                    if [ "$misses" -ge 3 ]; then i=$((i+1)); break; fi
                else
                    startup_checks=$((startup_checks+1))
                    if [ "$startup_checks" -ge 15 ]; then
                        load_retries=$((load_retries+1))
                        if [ "$load_retries" -le 2 ] && cast_play_fast "$url"; then
                            startup_checks=0
                        else
                            echo "[$(date '+%H:%M:%S')] Day queue track never became active: $name" >> "$STATE_DIR/loop.log"
                            i=$((i+1)); break
                        fi
                    fi
                fi
                sleep 1
            done
        done
        rm -f "$DAYQ"
        set_playing 0
        ;;
    kill-loop)   kill_loop ;;
esac
\r'/}"
    if [[ ! "$url" =~ ^https?://[^[:space:]]+$ ]]; then
        player_log "CAST LOAD ERROR: invalid stream URL"
        return 2
    fi

    # Refresh the speaker's DHCP address by its stable MAC before every
    # load. Otherwise a stale saved IP can make Cast load silently hang.
    refreshed_ip="$(find_google_home_ip_by_mac 2>/dev/null)" || refreshed_ip=""
    if [ -n "$refreshed_ip" ] && [ "$refreshed_ip" != "$DEVICE_IP" ]; then
        player_log "CAST RECOVERY: refreshing Google Home IP $DEVICE_IP -> $refreshed_ip before load"
        save_device_ip "$refreshed_ip"
    fi

    cancel_pending_cast_load
    cast_retry load "$url" >/dev/null 2>&1 &
    CAST_LOAD_PID=$!
    # Give the CLI a brief opportunity to send the Cast request, but never
    # wait for its slow response. The playback loop monitors actual status.
    sleep 0.25
    if ! kill -0 "$CAST_LOAD_PID" 2>/dev/null; then
        wait "$CAST_LOAD_PID"
        rc=$?
        CAST_LOAD_PID=""
        return "$rc"
    fi
    player_log "CAST LOAD: request dispatched; monitoring playback asynchronously"
    return 0
}

cast_pause()  { cast_retry pause >/dev/null 2>&1; }
cast_resume() { cast_retry unpause >/dev/null 2>&1; }
cast_stop()   { cast_retry stop >/dev/null 2>&1; }
cast_status() { cast_retry status 2>&1; }

# go-chromecast reports live playback time as remaining/total seconds.
cast_remaining_seconds() {
    printf '%s\n' "$1" | sed -nE 's/.*time remaining=([0-9]+)s\/[0-9]+s.*/\1/p' | head -1
}

is_playing() {
    cast_status | grep -q "(PLAYING)"
}

cast_vol() {
    local v=$1
    local f=$(python3 -c "print(f'{$v/100:.2f}')")
    cast_retry volume "$f"
}

key_of() { echo -n "$1" | md5sum | cut -d' ' -f1; }

get_stream_base_url() {
    local local_ip=""
    if [ -n "$DEVICE_IP" ] && command -v ip >/dev/null 2>&1; then
        local_ip=$(ip route get "$DEVICE_IP" 2>/dev/null | awk '{
            for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}
        }')
    fi
    if [ -z "$local_ip" ] && command -v ip >/dev/null 2>&1; then
        local_ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{
            for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}
        }')
    fi
    if [[ "$local_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf 'http://%s:%s' "$local_ip" "${PLAYER_RCLONE_HTTP_PORT:-8080}"
    else
        printf '%s' "$BASE_URL"
    fi
}

build_cache() {
    local folder="$1" key out tmp rpath
    key=$(key_of "$folder")
    out="$CACHE_DIR/songs_${key}.tsv"
    tmp="${out}.tmp.$$"
    rpath="$(rclone_path "$folder")/"
    [ "$folder" = "$ROOT_LABEL" ] && rpath="$(rclone_path)/"

    local stream_base stream_prefix
    stream_base="$(get_stream_base_url)"
    if [[ "$stream_base" == http://* ]]; then
        stream_prefix=""
    else
        stream_prefix="$BASE_PATH"
    fi
    if ! rclone --config "$RCLONE_CFG" lsf "$rpath" --files-only 2>/dev/null | \
        FOLDER="$folder" BASE_URL="$stream_base" URL_PATH_PREFIX="$stream_prefix" ROOT_LABEL="$ROOT_LABEL" python3 -c '
import os, sys, urllib.parse, re
folder = os.environ["FOLDER"]
base = os.environ["BASE_URL"]
prefix = os.environ["URL_PATH_PREFIX"].strip("/")
root = os.environ["ROOT_LABEL"]
rows = []
for line in sys.stdin:
    name = line.rstrip("\n")
    if not name: continue
    encoded_name = urllib.parse.quote(name, safe="")
    path_prefix = f"/{prefix}" if prefix else ""
    if folder == root:
        url = f"{base}{path_prefix}/{encoded_name}"
    else:
        encoded_folder = urllib.parse.quote(folder, safe="")
        url = f"{base}{path_prefix}/{encoded_folder}/{encoded_name}"
    def natural_key(value):
        return [int(part) if part.isdigit() else part.casefold()
                for part in re.split(r"(\d+)", value)]
    rows.append((name, url))
rows.sort(key=lambda row: natural_key(row[0]))
for name, url in rows:
    print(f"{name}\t{url}")
' > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$out"
}
ensure_cache() {
    local folder="$1" force="$2"
    local out="$CACHE_DIR/songs_$(key_of "$folder").tsv"
    local stream_base previous_stream_base age refresh_lock
    stream_base="$(get_stream_base_url)"
    previous_stream_base="$(cat "$STATE_DIR/stream_base_url" 2>/dev/null)"
    if [ "$stream_base" != "$previous_stream_base" ]; then
        # URLs contain the LAN server address; never serve an old cache after it changes.
        force="refresh"
        printf '%s\n' "$stream_base" > "$STATE_DIR/stream_base_url"
    fi

    if [ "$force" = "refresh" ] || [ ! -s "$out" ]; then
        if ! build_cache "$folder"; then
            [ -s "$out" ] && return 0
            return 1
        fi
        return 0
    fi

    age=$(( $(date +%s) - $(stat -c %Y "$out" 2>/dev/null || echo 0) ))
    if [ "$age" -gt "$CACHE_TTL" ]; then
        # Serve the last complete playlist immediately; refresh it atomically in background.
        refresh_lock="${out}.refresh.lock"
        if mkdir "$refresh_lock" 2>/dev/null; then
            (
                if ! build_cache "$folder"; then
                    player_log "CACHE REFRESH WARNING: keeping previous playlist for '$folder'"
                fi
                rmdir "$refresh_lock" 2>/dev/null
            ) >/dev/null 2>&1 </dev/null &
        fi
    fi
    return 0
}

cmd_folders() {
    local out="$CACHE_DIR/folders.txt" force="$1"
    if [ "$force" = "refresh" ] || [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt "$CACHE_TTL" ]; then
        local dirs_tmp="${out}.dirs.$$" files_tmp="${out}.files.$$" sorted_tmp="${out}.sorted.$$"
        if ! rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --dirs-only 2>/dev/null > "$dirs_tmp"; then
            rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
            [ -f "$out" ] && cat "$out"
            return 0
        fi
        if ! rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --files-only 2>/dev/null > "$files_tmp"; then
            rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
            [ -f "$out" ] && cat "$out"
            return 0
        fi
        sed -i 's|/$||' "$dirs_tmp"
        sort -f -V "$dirs_tmp" > "$sorted_tmp"
        if [ -s "$files_tmp" ]; then
            { printf '%s\n' "$ROOT_LABEL"; cat "$sorted_tmp"; } > "${out}.tmp.$$"
        else
            cat "$sorted_tmp" > "${out}.tmp.$$"
        fi
        mv "${out}.tmp.$$" "$out"
        rm -f "$dirs_tmp" "$files_tmp" "$sorted_tmp"
    fi
    cat "$out"
}

cmd_playlist() {
    local folder="$1"
    ensure_cache "$folder" "$2" || return 1
    python3 -c '
import json,sys
rows=[]
with open(sys.argv[1], encoding="utf-8") as f:
    for index,line in enumerate(f):
        parts=line.rstrip("\n").split("\t",1)
        if len(parts)==2:
            rows.append({"index":index,"name":parts[0],"url":parts[1]})
print(json.dumps(rows, ensure_ascii=False))
' "$CACHE_DIR/songs_$(key_of "$folder").tsv"
}

cmd_songs() { ensure_cache "$1" "$2"; cut -f1 "$CACHE_DIR/songs_$(key_of "$1").tsv"; }
cmd_urls()  { ensure_cache "$1" "$2"; cut -f2 "$CACHE_DIR/songs_$(key_of "$1").tsv"; }

cmd_search() {
    local out="$CACHE_DIR/all.txt" tmp="${CACHE_DIR}/all.txt.tmp.$$"
    if [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt 1800 ]; then
        if rclone --config "$RCLONE_CFG" lsf "$(rclone_path)/" --recursive --files-only 2>/dev/null > "$tmp"; then
            mv "$tmp" "$out"
        else
            rm -f "$tmp"
            [ -f "$out" ] || return 1
        fi
    fi
    grep -iF -- "$1" "$out"
}


cmd_battery() {
    local out=$(termux-battery-status 2>/dev/null)
    if [ -z "$out" ]; then
        echo '{"percentage":0,"status":"UNKNOWN","plugged":"UNPLUGGED"}'
        return
    fi
    echo "$out"
}


set_device_ip() {
    local newip="$1"
    if ! python3 -c 'import ipaddress,sys; ip=ipaddress.ip_address(sys.argv[1]); assert ip.version == 4 and ip.is_private' "$newip" >/dev/null 2>&1; then
        echo "ERROR: enter a valid private IPv4 address"
        return 1
    fi
    save_device_ip "$newip"
    echo "IP set to $newip"
}

get_device_ip() {
    if discover_cast_ip; then
        echo "$DEVICE_IP"
    else
        echo "Not Found"
        return 1
    fi
}

auto_detect_ip() {
    discover_cast_ip || true
}

cmd_duration() {
    local url="$1"
    # Use ffprobe to read the length of the audio file remotely without downloading it
    local dur=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 "$url" 2>/dev/null)
    if [ -n "$dur" ]; then
        echo "$dur"
    else
        echo "0"
    fi
}

set_playing() { echo "$1" > "$PLAYING_FILE"; }
get_playing() { cat "$PLAYING_FILE" 2>/dev/null || echo "0"; }
get_volume()  { cat "$VOLUME_FILE" 2>/dev/null || echo "60"; }
set_volume() {
    local value="$1"
    if ! [[ "$value" =~ ^[0-9]+$ ]] || [ "$value" -lt 0 ] || [ "$value" -gt 100 ]; then
        echo "ERROR: volume must be a whole number from 0 to 100" >&2
        return 2
    fi
    if cast_vol "$value"; then
        printf '%s\n' "$value" > "$VOLUME_FILE"
        echo "Volume set to ${value}%"
    else
        echo "ERROR: Google Home volume update failed; saved volume was not changed" >&2
        return 1
    fi
}

# Count navigation presses instead of touch flags, which collapse rapid taps.
request_control() {
    local file="$1" lock="${1}.lock" owner n tries=0
    while ! mkdir "$lock" 2>/dev/null; do
        owner=$(cat "$lock/pid" 2>/dev/null)
        if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$lock" 2>/dev/null; continue; fi
        tries=$((tries+1)); [ "$tries" -gt 200 ] && { player_log "CONTROL ERROR: timed out acquiring request lock for $file"; return 1; }
        sleep 0.01
    done
    printf '%s\n' "$$" > "$lock/pid"
    n=$(cat "$file" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] || n=0
    printf '%s\n' "$((n+1))" > "${file}.tmp.$$"
    mv "${file}.tmp.$$" "$file"
    rm -f "$lock/pid"
    rmdir "$lock" 2>/dev/null
}
has_control() {
    local n
    n=$(cat "$1" 2>/dev/null)
    [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt 0 ]
}
consume_control() {
    local file="$1" lock="${1}.lock" owner n result=1 tries=0
    while ! mkdir "$lock" 2>/dev/null; do
        owner=$(cat "$lock/pid" 2>/dev/null)
        if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$lock" 2>/dev/null; continue; fi
        tries=$((tries+1)); [ "$tries" -gt 100 ] && return 1
        sleep 0.01
    done
    printf '%s\n' "$$" > "$lock/pid"
    n=$(cat "$file" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] || n=0
    if [ "$n" -gt 0 ]; then
        n=$((n-1))
        printf '%s\n' "$n" > "${file}.tmp.$$"
        mv "${file}.tmp.$$" "$file"
        result=0
    fi
    rm -f "$lock/pid"
    rmdir "$lock" 2>/dev/null
    return "$result"
}
kill_loop() {
    local pid=""
    if [ -f "$LOOP_PID_FILE" ]; then
        pid=$(cat "$LOOP_PID_FILE" 2>/dev/null)
        [ -n "$pid" ] && kill "$pid" 2>/dev/null
        [ -n "$pid" ] && pkill -P "$pid" 2>/dev/null
    fi
    rm -f "$LOOP_PID_FILE" "$SIG_NEXT" "$SIG_PREV" "$SIG_STOP" "$PAUSED_FILE"
}

run_loop() {
    local folder="$1" start="$2" single="${3:-0}" no_queue="${4:-0}"
    ensure_cache "$folder" || {
        player_log "ERROR: Could not refresh song list for folder: $folder"
        set_playing 0
        return 1
    }
    local tsv="$CACHE_DIR/songs_$(key_of "$folder").tsv"
    [ -s "$tsv" ] || { set_playing 0; return 0; }
    mapfile -t lines < "$tsv"
    local -a display_indices=()
    local total=${#lines[@]}

    # Shuffle exactly once, retaining original indexes for correct UI highlighting.
    if [ "$start" = "random" ]; then
        local -a original_lines=() order=()
        original_lines=("${lines[@]}")
        mapfile -t order < <(shuf -i 0-$((total-1)))
        lines=()
        for original_index in "${order[@]}"; do
            lines+=("${original_lines[$original_index]}")
            display_indices+=("$original_index")
        done
        start=0
    else
        for ((n=0; n<total; n++)); do display_indices+=("$n"); done
    fi
    [ "$total" -eq 0 ] && { set_playing 0; return 0; }
    # Persist exact order for Upcoming Songs, including random mode.
    printf '%s\n' "${lines[@]}" > "$STATE_DIR/active_playlist.tsv"
    printf "folder\n" > "$STATE_DIR/active_playlist_mode"
    printf '0\n' > "$STATE_DIR/current_position"
    [[ "$start" =~ ^[0-9]+$ ]] || start=0
    [ "$start" -lt "$total" ] || { set_playing 0; return 0; }

    rm -f "$SIG_STOP"
    local i="$start"
    while [ "$i" -ge 0 ] && [ "$i" -lt "$total" ]; do
        if [ -f "$SIG_STOP" ]; then
            rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
            cast_stop; set_playing 0; return 0
        fi
        if consume_control "$SIG_NEXT"; then
            player_log "NEXT consumed before track start; moving from index $i to $((i+1))"
            i=$((i+1)); continue
        fi
        if consume_control "$SIG_PREV"; then
            local old_i="$i"
            i=$((i-1)); [ "$i" -lt 0 ] && i=0
            player_log "PREVIOUS consumed before track start; moving from index $old_i to $i"
            continue
        fi

        while [ -f "$PAUSED_FILE" ]; do
            [ -f "$SIG_STOP" ] && break
            if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then break; fi
            sleep 1
        done
        [ -f "$SIG_STOP" ] && continue
        if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then continue; fi

        local entry name url
        entry="${lines[$i]}"
        name=$(printf '%s' "$entry" | cut -f1)
        url=$(printf '%s' "$entry" | cut -f2-)
        if [ -z "$name" ] || [ -z "$url" ]; then
            echo "[$(date '+%H:%M:%S')] Invalid playlist entry at index $i" >> "$STATE_DIR/loop.log"
            i=$((i+1)); continue
        fi

        printf '%s\n' "$folder" > "$FOLDER_FILE"
        printf '%s\n' "${display_indices[$i]}" > "$INDEX_FILE"
        printf '%s\n' "$i" > "$STATE_DIR/current_position"
        printf '%s\n' "$name" > "$FILE_FILE"
        set_playing 1
        rm -f "$PAUSED_FILE"
        player_log "NOW PLAYING [$((i+1))/$total] folder='$folder' track='$name'"
        player_log "CAST LOAD: sending track to Google Home"

        if ! cast_play_fast "$url"; then
            player_log "CAST LOAD WARNING: '$name' did not become active; retrying once"
            if ! cast_play_fast "$url"; then
                player_log "CAST LOAD FAILED TWICE: $name"
                i=$((i+1)); [ "$single" = "1" ] && break
                continue
            fi
        fi

        local seen_active=0 misses=0 startup_checks=0 load_retries=0 status
        local remaining="" end_checks=0
        while true; do
            if [ -f "$SIG_STOP" ]; then
                rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
                cast_stop; set_playing 0; return 0
            fi
            if consume_control "$SIG_NEXT"; then
                local old_i="$i"
                i=$((i+1))
                cancel_pending_cast_load
                player_log "NEXT received during playback: index $old_i -> $i"
                if [ "$i" -ge "$total" ]; then
                    player_log "NEXT: end of playlist reached; stopping Google Home"
                    cast_stop
                fi
                break
            fi
            if consume_control "$SIG_PREV"; then
                local old_i="$i"
                i=$((i-1)); [ "$i" -lt 0 ] && i=0
                cancel_pending_cast_load
                player_log "PREVIOUS received during playback: index $old_i -> $i"
                break
            fi
            if [ -f "$PAUSED_FILE" ]; then sleep 0.2; continue; fi

            status="$(cast_status)"
            if [ -z "$status" ]; then
                player_log "CAST STATUS: empty response; waiting for Google Home"
            elif printf '%s' "$status" | grep -Eiq 'PLAYING|BUFFERING|PAUSED'; then
                seen_active=1; misses=0; startup_checks=0
                remaining="$(cast_remaining_seconds "$status")"
                if printf '%s' "$status" | grep -Fq '(PLAYING)' && [[ "$remaining" =~ ^[0-9]+$ ]]; then
                    if [ "$remaining" -le 1 ]; then
                        end_checks=$((end_checks+1))
                        if [ "$end_checks" -ge 2 ]; then
                            player_log "TRACK END: Google Home reports ${remaining}s remaining; advancing from '$name'"
                            i=$((i+1)); break
                        fi
                    else
                        end_checks=0
                    fi
                else
                    end_checks=0
                fi
            elif [ "$seen_active" -eq 1 ]; then
                misses=$((misses+1))
                if [ "$misses" -ge 3 ]; then i=$((i+1)); break; fi
            else
                startup_checks=$((startup_checks+1))
                if [ "$startup_checks" -ge 15 ]; then
                    load_retries=$((load_retries+1))
                    if [ "$load_retries" -le 2 ] && cast_play_fast "$url"; then
                        startup_checks=0
                    else
                        player_log "PLAYBACK ERROR: track never became active after retries: $name"
                        i=$((i+1)); break
                    fi
                fi
            fi
            sleep 0.1
        done
        [ "$single" = "1" ] && break
    done

    # Scheduled playback must stay inside its selected folder/song.
    # Do not hand off to manual folder/song queues when this run completes.
    if [ "$no_queue" = "1" ]; then
        player_log "SCHEDULE PLAYBACK COMPLETE: queue handoff suppressed"
        set_playing 0
        return 0
    fi

    local qfile="$STATE_DIR/queue.txt"
    if [ -s "$qfile" ]; then
        local next_folder
        next_folder=$(head -1 "$qfile")
        sed -i '1d' "$qfile"
        if [ -n "$next_folder" ]; then run_loop "$next_folder" 0; return; fi
    fi

    local qsfile="$STATE_DIR/queue_songs.txt"
    if [ -s "$qsfile" ]; then
        local queued entry_folder entry_index
        queued=$(head -1 "$qsfile")
        sed -i '1d' "$qsfile"
        entry_folder=$(printf '%s' "$queued" | cut -f1)
        entry_index=$(printf '%s' "$queued" | cut -f2)
        if [ -n "$entry_folder" ] && [[ "$entry_index" =~ ^[0-9]+$ ]]; then
            run_loop "$entry_folder" "$entry_index" 1
            return
        fi
    fi
    set_playing 0
}
case "$1" in
    folders)     cmd_folders "$2" ;;
    songs)       cmd_songs "$2" "$3" ;;
    playlist)    cmd_playlist "$2" "$3" ;;
    urls)        cmd_urls "$2" "$3" ;;
    search)      cmd_search "$2" ;;
    play-one)    
        kill_loop
        : > "$STATE_DIR/queue.txt"
        setsid bash "$0" _run "$2" "$3" >/dev/null 2>&1 < /dev/null & echo $! > "$LOOP_PID_FILE" 
        ;;
    play-folder) 
        kill_loop
        : > "$STATE_DIR/queue.txt"
        setsid bash "$0" _run "$2" 0 >/dev/null 2>&1 < /dev/null & echo $! > "$LOOP_PID_FILE" 
        ;;
    _run)        run_loop "$2" "$3" "${4:-0}" ;;
    _loop)       run_loop "$2" 0 ;;
    _multi)      
        while IFS= read -r fld; do
            [ -z "$fld" ] && continue
            run_loop "$fld" 0
        done < "$2"
        ;;
    next)
        if request_control "$SIG_NEXT"; then player_log "CONTROL REQUEST: NEXT button/command received"; echo "next requested"; else player_log "CONTROL ERROR: could not queue NEXT"; echo "next request failed"; exit 1; fi
        ;;
    prev)
        if request_control "$SIG_PREV"; then player_log "CONTROL REQUEST: PREVIOUS button/command received"; echo "prev requested"; else player_log "CONTROL ERROR: could not queue PREVIOUS"; echo "prev request failed"; exit 1; fi
        ;;
    pause)
        if ! cast_pause; then
            player_log "CONTROL FAILED: PAUSE command was not accepted by Google Home"
            echo "Google Home pause command failed"
            exit 1
        fi
        set_playing 0
        touch "$PAUSED_FILE"
        echo "paused"
        ;;
    resume)
        if [ -f "$LOOP_PID_FILE" ] && kill -0 "$(cat "$LOOP_PID_FILE")" 2>/dev/null; then
            if ! cast_resume; then
                player_log "CONTROL FAILED: RESUME command was not accepted by Google Home"
                echo "Google Home resume command failed"
                exit 1
            fi
            set_playing 1
            rm -f "$PAUSED_FILE"
            echo "resumed"
        else
            echo "no active loop; use play-folder/play-one"
            exit 1
        fi
        ;;
    stop)
        if [ -f "$LOOP_PID_FILE" ] && kill -0 "$(cat "$LOOP_PID_FILE" 2>/dev/null)" 2>/dev/null; then
            touch "$SIG_STOP"
            echo "stop requested"
        else
            cast_stop
            set_playing 0
            rm -f "$SIG_STOP"
            echo "stopped"
        fi
        ;;
    queue)       cat "$STATE_DIR/queue.txt" 2>/dev/null || echo "" ;;
    setvol)      set_volume "$2" ;;
    getvol)      cast_retry volume ;;
    setip)       set_device_ip "$2" ;;
    getip)       get_device_ip ;;
    duration)    cmd_duration "$2" ;;
    clear-queue) rm -f "$STATE_DIR/queue.txt" "$STATE_DIR/queue_songs.txt" "$STATE_DIR/day_queue.txt" ;;
    battery)     cmd_battery ;;
    cast-time)
        cast_retry status
        ;;
    status)
        echo "folder: $(cat "$FOLDER_FILE")"
        echo "index: $(cat "$INDEX_FILE")"
        echo "file: $(cat "$FILE_FILE")"
        echo "playing: $(get_playing)"
        echo "paused: $([ -f "$PAUSED_FILE" ] && echo 1 || echo 0)"
        echo "volume: $(get_volume)"
        ;;
    _run_day_queue)
        DAYQ="$STATE_DIR/day_queue.txt"
        [ ! -s "$DAYQ" ] && { set_playing 0; exit 0; }
        
        # Read the tab-separated file into an array
        mapfile -t lines < <(shuf "$DAYQ")
        # Persist the shuffled Day Collection order for Upcoming Songs.
        printf '%s\n' "${lines[@]}" > "$STATE_DIR/active_playlist.tsv"
        printf "day\n" > "$STATE_DIR/active_playlist_mode"
        printf '0\n' > "$STATE_DIR/current_position"
        total=${#lines[@]}
        [ "$total" -eq 0 ] && { set_playing 0; exit 0; }
        
        rm -f "$SIG_STOP"
        i=0
        while [ "$i" -ge 0 ] && [ "$i" -lt "$total" ]; do
            if [ -f "$SIG_STOP" ]; then rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"; cast_stop; set_playing 0; exit 0; fi
            if consume_control "$SIG_NEXT"; then
                i=$((i+1))
                [ "$i" -ge "$total" ] && cast_stop
                continue
            fi
            if consume_control "$SIG_PREV"; then
                i=$((i-1)); [ "$i" -lt 0 ] && i=0
                continue
            fi

            while [ -f "$PAUSED_FILE" ]; do
                [ -f "$SIG_STOP" ] && break
                if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then break; fi
                sleep 1
            done
            if [ -f "$SIG_STOP" ]; then continue; fi
            if has_control "$SIG_NEXT" || has_control "$SIG_PREV"; then continue; fi

            entry="${lines[$i]}"
            fld=$(printf '%s' "$entry" | cut -f1)
            url=$(printf '%s' "$entry" | cut -f2)
            name=$(basename "$url")

            echo "$fld" > "$FOLDER_FILE"; echo "$i" > "$INDEX_FILE"; echo "$name" > "$FILE_FILE"
            echo "$i" > "$STATE_DIR/current_position"
            set_playing 1
            rm -f "$PAUSED_FILE"

            echo "[$(date '+%H:%M:%S')] DayAll [$((i+1))/$total]: $name" >> "$STATE_DIR/loop.log"
            
            if ! cast_play_fast "$url"; then
                player_log "DAY QUEUE LOAD WARNING: '$name' did not become active; retrying once"
                if ! cast_play_fast "$url"; then
                    player_log "DAY QUEUE LOAD FAILED TWICE: $name"
                    i=$((i+1))
                    continue
                fi
            fi

            seen_active=0; misses=0; startup_checks=0; load_retries=0; status=""
            remaining=""; end_checks=0
            while true; do
                if [ -f "$SIG_STOP" ]; then
                    rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
                    cast_stop; set_playing 0; exit 0
                fi
                if consume_control "$SIG_NEXT"; then
                    i=$((i+1))
                    [ "$i" -ge "$total" ] && cast_stop
                    break
                fi
                if consume_control "$SIG_PREV"; then
                    i=$((i-1)); [ "$i" -lt 0 ] && i=0
                    break
                fi
                if [ -f "$PAUSED_FILE" ]; then sleep 1; continue; fi

                status="$(cast_status)"
                if printf '%s' "$status" | grep -Eiq 'PLAYING|BUFFERING|PAUSED'; then
                    seen_active=1; misses=0; startup_checks=0
                    remaining="$(cast_remaining_seconds "$status")"
                    if printf '%s' "$status" | grep -Fq '(PLAYING)' && [[ "$remaining" =~ ^[0-9]+$ ]]; then
                        if [ "$remaining" -le 1 ]; then
                            end_checks=$((end_checks+1))
                            if [ "$end_checks" -ge 2 ]; then
                                player_log "DAY QUEUE TRACK END: Google Home reports ${remaining}s remaining; advancing"
                                i=$((i+1)); break
                            fi
                        else
                            end_checks=0
                        fi
                    else
                        end_checks=0
                    fi
                elif [ "$seen_active" -eq 1 ]; then
                    misses=$((misses+1))
                    if [ "$misses" -ge 3 ]; then i=$((i+1)); break; fi
                else
                    startup_checks=$((startup_checks+1))
                    if [ "$startup_checks" -ge 15 ]; then
                        load_retries=$((load_retries+1))
                        if [ "$load_retries" -le 2 ] && cast_play_fast "$url"; then
                            startup_checks=0
                        else
                            echo "[$(date '+%H:%M:%S')] Day queue track never became active: $name" >> "$STATE_DIR/loop.log"
                            i=$((i+1)); break
                        fi
                    fi
                fi
                sleep 1
            done
        done
        rm -f "$DAYQ"
        set_playing 0
        ;;
    kill-loop)   kill_loop ;;
esac
