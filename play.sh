#!/data/data/com.termux/files/usr/bin/bash
export LANG=en_US.UTF-8
export LC_ALL=en_US.UTF-8

# Google Home identity is stable; its DHCP IP may change.
GOOGLE_HOME_MAC="${GOOGLE_HOME_MAC:-ac:67:84:3a:57:ce}"
DEVICE_IP=""
RCLONE_CFG="/sdcard/Download/rclone.conf"
REMOTE="4"
BASE_PATH="4/songs"
BASE_URL="https://rclone-proxy.render-left067.workers.dev"
ROOT_LABEL="🎵 (Root Songs)"

STATE_DIR="$HOME/.player"
CACHE_DIR="$STATE_DIR/cache"
mkdir -p "$CACHE_DIR"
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
        printf '%s\\n' "$found"
        return 0
    fi
    return 1
}

save_device_ip() {
    local ip="$1"
    [ -n "$ip" ] || return 1
    DEVICE_IP="$ip"
    printf '%s\\n' "$DEVICE_IP" > "$STATE_DIR/device_ip"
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
    local rc
    if [ -z "$DEVICE_IP" ]; then
        discover_cast_ip || return 1
    fi
    "$GC" -a "$DEVICE_IP" "$@"
    rc=$?
    if [ "$rc" -ne 0 ] && discover_cast_ip; then
        "$GC" -a "$DEVICE_IP" "$@"
        return $?
    fi
    return "$rc"
}

cast_play()   { cast_retry load "$1" >/dev/null 2>&1; }
cast_pause()  { cast_retry pause >/dev/null 2>&1; }
cast_resume() { cast_retry unpause >/dev/null 2>&1; }
cast_stop()   { cast_retry stop >/dev/null 2>&1; }
cast_status() { cast_retry status 2>&1; }

is_playing() {
    cast_status | grep -q "(PLAYING)"
}

cast_vol() {
    local v=$1
    local f=$(python3 -c "print(f'{$v/100:.2f}')")
    cast_retry volume "$f"
}

key_of() { echo -n "$1" | md5sum | cut -d' ' -f1; }

build_cache() {
    local folder="$1"
    local key=$(key_of "$folder")
    local out="$CACHE_DIR/songs_${key}.tsv"
    local rpath="${REMOTE}:${BASE_PATH}/${folder}/"
    [ "$folder" = "$ROOT_LABEL" ] && rpath="${REMOTE}:${BASE_PATH}/"
    
    rclone --config "$RCLONE_CFG" lsf "$rpath" --files-only 2>/dev/null | \
    python3 -c "
import sys, urllib.parse
folder = '''$folder'''
base = '$BASE_URL'
prefix = '$BASE_PATH'
root = '''$ROOT_LABEL'''
for line in sys.stdin:
    fname = line.rstrip('\n')
    if not fname: continue
    ef = urllib.parse.quote(fname, safe='')
    if folder == root:
        url = f'{base}/{prefix}/{ef}'
    else:
        ec = urllib.parse.quote(folder, safe='')
        url = f'{base}/{prefix}/{ec}/{ef}'
    print(f'{fname}\t{url}')
" > "$out"
}

ensure_cache() {
    local folder="$1" force="$2"
    local out="$CACHE_DIR/songs_$(key_of "$folder").tsv"
    if [ "$force" = "refresh" ] || [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt $CACHE_TTL ]; then
        build_cache "$folder"
    fi
}

cmd_folders() {
    local out="$CACHE_DIR/folders.txt" force="$1"
    if [ "$force" = "refresh" ] || [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt $CACHE_TTL ]; then
        rclone --config "$RCLONE_CFG" lsf "${REMOTE}:${BASE_PATH}/" --dirs-only 2>/dev/null | sed 's|/$||' > "$out"
        local rson=$(rclone --config "$RCLONE_CFG" lsf "${REMOTE}:${BASE_PATH}/" --files-only 2>/dev/null | head -1)
        [ -n "$rson" ] && sed -i "1i $ROOT_LABEL" "$out"
    fi
    cat "$out"
}

cmd_songs() { ensure_cache "$1" "$2"; cut -f1 "$CACHE_DIR/songs_$(key_of "$1").tsv"; }
cmd_urls()  { ensure_cache "$1" "$2"; cut -f2 "$CACHE_DIR/songs_$(key_of "$1").tsv"; }

cmd_search() {
    local out="$CACHE_DIR/all.txt"
    if [ ! -f "$out" ] || [ $(( $(date +%s) - $(stat -c %Y "$out") )) -gt 1800 ]; then
        rclone --config "$RCLONE_CFG" lsf "${REMOTE}:${BASE_PATH}/" --recursive --files-only 2>/dev/null > "$out"
    fi
    grep -i -- "$1" "$out"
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
    if ! echo "$newip" | grep -qE '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$'; then
        echo "ERROR: invalid IP"
        return 1
    fi
    echo "$newip" > "$STATE_DIR/device_ip"
    sed -i "s/^DEVICE_IP=.*/DEVICE_IP=\"$newip\"/" "$0"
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
set_volume()  { echo "$1" > "$VOLUME_FILE"; cast_vol "$1"; }

kill_loop() {
    [ -f "$LOOP_PID_FILE" ] || return
    local pid=$(cat "$LOOP_PID_FILE" 2>/dev/null)
    kill "$pid" 2>/dev/null
    pkill -P "$pid" 2>/dev/null
    rm -f "$LOOP_PID_FILE" "$SIG_NEXT" "$SIG_PREV" "$SIG_STOP" "$PAUSED_FILE"
}

run_loop() {
    # Only rediscover if we don't already have a saved IP.
    # cast_retry() will rediscover on the fly if a cast command fails.
    if [ ! -s "$STATE_DIR/device_ip" ]; then
        auto_detect_ip
    fi
    local folder="$1" start="$2"
    ensure_cache "$folder"
    local tsv="$CACHE_DIR/songs_$(key_of "$folder").tsv"
    mapfile -t lines < "$tsv"
    local is_random=0
    if [ "$start" = "random" ]; then
        is_random=1
        start=0
        # Shuffle the whole list so songs don't repeat until all are played
        mapfile -t lines < <(printf '%s\n' "${lines[@]}" | shuf)
    fi
    local total=${#lines[@]}
    [ "$total" -eq 0 ] && { set_playing 0; return; }
    
    rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
    local i=$start
    
    while [ "$i" -ge 0 ] && [ "$i" -lt "$total" ]; do
        if [ "$is_random" -eq 1 ]; then
            # Pick a random index for the next song
            i=$(( RANDOM % total ))
        fi
        if [ -f "$SIG_STOP" ]; then rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"; set_playing 0; return; fi
        if [ -f "$SIG_NEXT" ]; then 
            rm -f "$SIG_NEXT"; cast_stop; sleep 1; i=$((i+1)); continue
        fi
        if [ -f "$SIG_PREV" ]; then 
            rm -f "$SIG_PREV"; cast_stop; sleep 1
            if [ "$is_random" -eq 1 ]; then continue; else i=$((i-1)); [ "$i" -lt 0 ] && i=0; continue; fi
        fi

        # Do not start another song while paused.
        while [ -f "$PAUSED_FILE" ]; do
            [ -f "$SIG_STOP" ] && break
            sleep 1
        done

        local name=$(echo "${lines[$i]}" | cut -f1)
        local url=$(echo "${lines[$i]}" | cut -f2)
        
        echo "$folder" > "$FOLDER_FILE"; echo "$i" > "$INDEX_FILE"; echo "$name" > "$FILE_FILE"
        set_playing 1
        
        rm -f "$PAUSED_FILE"

        echo "[$(date '+%H:%M:%S')] Playing [$((i+1))/$total]: $name" >> "$STATE_DIR/loop.log"
        cast_play "$url"

        # Short startup grace period for the speaker.
        sleep 3

        # Poll more frequently to detect track completion sooner.
        local miss=0
        while true; do
            # Check for skip buttons
            if [ -f "$SIG_STOP" ]; then rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"; cast_stop; set_playing 0; return; fi
            if [ -f "$SIG_NEXT" ]; then 
                rm -f "$SIG_NEXT"; cast_stop; sleep 1; i=$((i+1)); break
            fi
            if [ -f "$SIG_PREV" ]; then 
                rm -f "$SIG_PREV"; cast_stop; sleep 1
                if [ "$is_random" -eq 1 ]; then break; else i=$((i-1)); [ "$i" -lt 0 ] && i=0; break; fi
            fi
            
            # Check if it's actually playing. 
            # We require 4 'misses' (12 seconds of silence) before skipping.
            # This prevents skipping if the speaker buffers.
            if is_playing; then 
                miss=0 
            else
                miss=$((miss+1))
                if [ -f "$PAUSED_FILE" ]; then
                    miss=0
                    sleep 1
                    continue
                fi
                if [ "$miss" -ge 4 ]; then 
                    i=$((i+1)); break
                fi
            fi
            sleep 1
        done
    done
    
    # Queue check — folders first, then individual songs
    qfile="$STATE_DIR/queue.txt"
    if [ -f "$qfile" ]; then
        sed -i '1d' "$qfile"
        if [ -s "$qfile" ]; then
            local next_folder=$(head -1 "$qfile")
            if [ -n "$next_folder" ]; then
                run_loop "$next_folder" 0
                return
            fi
        fi
    fi
    # Individual song queue: "folder<TAB>index"
    qsfile="$STATE_DIR/queue_songs.txt"
    if [ -f "$qsfile" ] && [ -s "$qsfile" ]; then
        local entry=$(head -1 "$qsfile")
        sed -i '1d' "$qsfile"
        local qfolder=$(printf '%s' "$entry" | cut -f1)
        local qidx=$(printf '%s' "$entry" | cut -f2)
        if [ -n "$qfolder" ] && [ -n "$qidx" ]; then
            run_loop "$qfolder" "$qidx"
            return
        fi
    fi
    set_playing 0
}

case "$1" in
    folders)     cmd_folders "$2" ;;
    songs)       cmd_songs "$2" "$3" ;;
    urls)        cmd_urls "$2" "$3" ;;
    search)      cmd_search "$2" ;;
    play-one)    
        kill_loop
        echo "$2" > "$STATE_DIR/queue.txt"
        setsid bash "$0" _run "$2" "$3" >/dev/null 2>&1 < /dev/null & echo $! > "$LOOP_PID_FILE" 
        ;;
    play-folder) 
        kill_loop
        echo "$2" > "$STATE_DIR/queue.txt"
        setsid bash "$0" _run "$2" 0 >/dev/null 2>&1 < /dev/null & echo $! > "$LOOP_PID_FILE" 
        ;;
    _run)        run_loop "$2" "$3" ;;
    _loop)       run_loop "$2" 0 ;;
    _multi)      
        while IFS= read -r fld; do
            [ -z "$fld" ] && continue
            run_loop "$fld" 0
        done < "$2"
        ;;
    next)        touch "$SIG_NEXT"; echo "next requested" ;;
    prev)        touch "$SIG_PREV"; echo "prev requested" ;;
    pause)
        cast_pause
        set_playing 0
        touch "$PAUSED_FILE"
        echo "paused"
        ;;
    resume)
        if [ -f "$LOOP_PID_FILE" ] && kill -0 "$(cat "$LOOP_PID_FILE")" 2>/dev/null; then
            cast_resume
            set_playing 1
            rm -f "$PAUSED_FILE"
            echo "resumed"
        else
            echo "no active loop; use play-folder/play-one"
        fi
        ;;
    stop)        cast_stop; set_playing 0; touch "$SIG_STOP" ;;
    queue)       cat "$STATE_DIR/queue.txt" 2>/dev/null || echo "" ;;
    setvol)      set_volume "$2" ;;
    setip)       set_device_ip "$2" ;;
    getip)       get_device_ip ;;
    duration)    cmd_duration "$2" ;;
    clear-queue) rm -f "$STATE_DIR/queue.txt" ;;
    battery)     cmd_battery ;;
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
        total=${#lines[@]}
        [ "$total" -eq 0 ] && { set_playing 0; exit 0; }
        
        rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"
        i=0
        while [ "$i" -ge 0 ] && [ "$i" -lt "$total" ]; do
            if [ -f "$SIG_STOP" ]; then rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"; cast_stop; set_playing 0; exit 0; fi
            if [ -f "$SIG_NEXT" ]; then rm -f "$SIG_NEXT"; cast_stop; sleep 1; i=$((i+1)); continue; fi
            if [ -f "$SIG_PREV" ]; then rm -f "$SIG_PREV"; cast_stop; sleep 1; i=$((i-1)); [ "$i" -lt 0 ] && i=0; continue; fi

            while [ -f "$PAUSED_FILE" ]; do
                [ -f "$SIG_STOP" ] && break
                [ -f "$SIG_NEXT" ] && { rm -f "$PAUSED_FILE"; break; }
                [ -f "$SIG_PREV" ] && { rm -f "$PAUSED_FILE"; break; }
                sleep 1
            done

            entry="${lines[$i]}"
            fld=$(printf '%s' "$entry" | cut -f1)
            url=$(printf '%s' "$entry" | cut -f2)
            name=$(basename "$url")

            echo "$fld" > "$FOLDER_FILE"; echo "$i" > "$INDEX_FILE"; echo "$name" > "$FILE_FILE"
            set_playing 1
            rm -f "$PAUSED_FILE"

            echo "[$(date '+%H:%M:%S')] DayAll [$((i+1))/$total]: $name" >> "$STATE_DIR/loop.log"
            
            # Use cast_retry with content-type
            if ! cast_play "$url"; then
                echo "[$(date '+%H:%M:%S')] Cast failed. Retrying in 3s..." >> "$STATE_DIR/loop.log"
                sleep 3
                cast_play "$url"
            fi

            sleep 3 # Grace period for buffer
            miss=0
            while true; do
                if [ -f "$SIG_STOP" ]; then rm -f "$SIG_STOP" "$SIG_NEXT" "$SIG_PREV"; cast_stop; set_playing 0; exit 0; fi
                if [ -f "$SIG_NEXT" ]; then rm -f "$SIG_NEXT"; cast_stop; sleep 1; i=$((i+1)); break; fi
                if [ -f "$SIG_PREV" ]; then rm -f "$SIG_PREV"; cast_stop; sleep 1; i=$((i-1)); [ "$i" -lt 0 ] && i=0; break; fi
                
                if is_playing; then 
                    miss=0 
                else
                    miss=$((miss+1))
                    if [ -f "$PAUSED_FILE" ]; then miss=0; sleep 1; continue; fi
                    if [ "$miss" -ge 4 ]; then i=$((i+1)); break; fi
                fi
                sleep 1
            done
        done
        rm -f "$DAYQ"
        set_playing 0
        ;;
    kill-loop)   kill_loop ;;
esac
