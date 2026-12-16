from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs
import subprocess, json, urllib.request, urllib.parse
import sys, os, time, http.client, signal, threading, datetime, re

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
PLAY = os.path.join(BASE_DIR, "play.sh")
PORT = 47820
HTML_PATH = os.path.join(BASE_DIR, "player.html")
ADMIN_PASSWORD_PATH = os.path.expanduser("~/.player/admin_password")

def _load_admin_password():
    # An environment override is useful for managed deployments. Otherwise keep
    # a random password in the private player state directory across restarts.
    override = os.environ.get("PLAYER_ADMIN_PASSWORD", "").strip()
    if override:
        return override, False
    os.makedirs(os.path.dirname(ADMIN_PASSWORD_PATH), exist_ok=True)
    try:
        with open(ADMIN_PASSWORD_PATH, "r", encoding="utf-8") as f:
            saved = f.read().strip()
        if saved:
            try: os.chmod(ADMIN_PASSWORD_PATH, 0o600)
            except OSError: pass
            return saved, False
    except FileNotFoundError:
        pass
    import secrets
    password = secrets.token_urlsafe(18)
    fd = os.open(ADMIN_PASSWORD_PATH, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(password + "\n")
    return password, True

ADMIN_PASS, ADMIN_PASSWORD_CREATED = _load_admin_password()
SCHEDULE_PATH = os.path.expanduser("~/.player/schedule.json")
FAVORITES_PATH = os.path.expanduser("~/.player/favorites.json")
def _read_favorites():
    try:
        with open(FAVORITES_PATH,encoding="utf-8") as f:data=json.load(f)
        return data if isinstance(data,dict) and isinstance(data.get("folders"),list) else {"folders":[]}
    except Exception:return {"folders":[]}
def _write_favorites(data):
    os.makedirs(os.path.dirname(FAVORITES_PATH),exist_ok=True)
    tmp=FAVORITES_PATH+".tmp"
    with open(tmp,"w",encoding="utf-8") as f:
        json.dump(data,f,ensure_ascii=False,indent=2);f.flush();os.fsync(f.fileno())
    os.replace(tmp,FAVORITES_PATH)
ADMIN_TOKENS = set()  # in-memory valid session tokens
spawn_lock = threading.Lock()

def _read_schedule():
    try:
        with open(SCHEDULE_PATH, encoding='utf-8') as f:
            return json.load(f)
    except Exception:
        return {"monday":[],"tuesday":[],"wednesday":[],"thursday":[],
                "friday":[],"saturday":[],"extra":{"label":"Others","folders":[]}}

def _write_schedule(d):
    os.makedirs(os.path.dirname(SCHEDULE_PATH), exist_ok=True)
    tmp = SCHEDULE_PATH + ".tmp"
    with open(tmp, 'w', encoding='utf-8') as f:
        json.dump(d, f, ensure_ascii=False, indent=2)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, SCHEDULE_PATH)

SCHEDULE_RUN_PATH = os.path.expanduser("~/.player/schedule_runs.json")
schedule_rule_lock = threading.Lock()

def _read_schedule_runs():
    try:
        with open(SCHEDULE_RUN_PATH, encoding="utf-8") as f:
            data = json.load(f)
            return data if isinstance(data, dict) else {}
    except Exception:
        return {}

def _write_schedule_runs(data):
    os.makedirs(os.path.dirname(SCHEDULE_RUN_PATH), exist_ok=True)
    tmp = SCHEDULE_RUN_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, SCHEDULE_RUN_PATH)

def _scheduled_playback_loop():
    try:
        from zoneinfo import ZoneInfo
        tz = ZoneInfo("Asia/Kolkata")
    except Exception:
        tz = datetime.timezone(datetime.timedelta(hours=5, minutes=30))
    weekdays = ("monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday")
    while True:
        try:
            now = datetime.datetime.now(tz)
            day, clock, run_key = weekdays[now.weekday()], now.strftime("%H:%M"), now.strftime("%Y-%m-%d")
            rules = _read_schedule().get("playback_rules", [])
            if isinstance(rules, list):
                for rule in rules:
                    if not isinstance(rule, dict) or not rule.get("enabled", True):
                        continue
                    if rule.get("time") != clock or rule.get("day") not in (day, "everyday"):
                        continue
                    rule_id = str(rule.get("id", ""))
                    if not rule_id:
                        continue
                    with schedule_rule_lock:
                        runs = _read_schedule_runs()
                        if runs.get(rule_id) == run_key:
                            continue
                        runs[rule_id] = run_key
                        _write_schedule_runs(runs)
                    folder, index = str(rule.get("folder", "")).strip(), str(rule.get("index", "0"))
                    if rule.get("mode") in ("day_collection", "selected_folders"):
                        if rule.get("mode") == "day_collection":
                            collection_day = day if rule.get("day") == "everyday" else str(rule.get("day", day))
                            sched = _read_schedule()
                            folders = sched.get(collection_day, [])
                            collection_label = collection_day + " assigned folders"
                        else:
                            folders = rule.get("folders", [])
                            collection_label = "selected folders"
                        available = [x for x in run_out(["folders"], 20).splitlines() if x]
                        folders = [str(x).strip() for x in folders if str(x).strip() in available]
                        if not folders:
                            log(f"SCHEDULE SKIPPED: no valid folders for {collection_label}")
                            continue
                        all_urls = []
                        for fld in folders:
                            urls = run_out(["urls", fld], timeout=20).strip().splitlines()
                            for url in urls:
                                if url.strip():
                                    all_urls.append((fld, url.strip()))
                        if not all_urls:
                            log(f"SCHEDULE SKIPPED: no songs found in {collection_label}")
                            continue
                        import random as _random
                        _random.shuffle(all_urls)
                        os.makedirs(os.path.expanduser("~/.player"), exist_ok=True)
                        dayq = os.path.expanduser("~/.player/day_queue.txt")
                        with open(dayq, "w", encoding="utf-8") as f:
                            for fld, url in all_urls:
                                f.write(f"{fld}\t{url}\n")
                        log(f"SCHEDULE TRIGGER: {collection_label} — {len(all_urls)} songs from {len(folders)} folders at {clock} IST — interrupting current playback")
                        try:
                            _spawn(["_run_day_queue"], clear_queues=True)
                        except Exception as exc:
                            log(f"SCHEDULE START FAILED: {type(exc).__name__}: {exc}")
                        continue
                    if not folder or not index.isdigit():
                        log("SCHEDULE SKIPPED: invalid rule " + rule_id)
                        continue
                    single = "1" if rule.get("single") else "0"
                    log("SCHEDULE TRIGGER: " + folder + " at " + clock + " IST — interrupting current playback")
                    try:
                        _spawn(["_run", folder, index, single, "1"], clear_queues=True)
                    except Exception as exc:
                        log(f"SCHEDULE START FAILED: {type(exc).__name__}: {exc}")
        except Exception as exc:
            log(f"SCHEDULER WARNING: {type(exc).__name__}: {exc}")
        time.sleep(2)

def _is_admin(handler):
    tok = handler.headers.get('X-Admin-Token') or ''
    return tok and tok in ADMIN_TOKENS

WORKER_URL = "https://rclone-proxy.render-left067.workers.dev"
RCLONE_HTTP_PORT = int(os.environ.get("PLAYER_RCLONE_HTTP_PORT", "8080"))
RCLONE_CONFIG = os.environ.get("RCLONE_CONFIG", "/sdcard/Download/rclone.conf")
RCLONE_REMOTE = os.environ.get("PLAYER_RCLONE_REMOTE", "box").strip() or "box"
RCLONE_PATH = os.environ.get("PLAYER_RCLONE_PATH", "").strip("/")
RCLONE_ROOT = f"{RCLONE_REMOTE}:{RCLONE_PATH}"
_RCLONE_HTTP_PROC = None
ROOT_LABEL = "🎵 (Root Songs)"
ENV = {**os.environ, "PATH": "/data/data/com.termux/files/usr/bin:" + os.path.expanduser("~/go/bin") + ":" + os.environ.get("PATH","")}

def log(msg): print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)

# Mirror the playback loop log into this same terminal while web.py is running.
PLAYER_LOG = os.path.expanduser("~/.player/loop.log")

def tail_player_log():
    last_inode = None
    stream = None
    try:
        while True:
            try:
                if not os.path.exists(PLAYER_LOG):
                    time.sleep(0.5)
                    continue
                stat = os.stat(PLAYER_LOG)
                if stream is None or stat.st_ino != last_inode or stat.st_size < stream.tell():
                    if stream:
                        stream.close()
                    stream = open(PLAYER_LOG, "r", encoding="utf-8", errors="replace")
                    last_inode = stat.st_ino
                    # Start at the end of the existing log. Historical entries
                    # remain in loop.log but are not replayed in the live terminal.
                    stream.seek(0, os.SEEK_END)
                line = stream.readline()
                if line:
                    print(f"[PLAYBACK] {line.rstrip()}", flush=True)
                else:
                    time.sleep(0.25)
            except Exception as exc:
                log(f"LOG READER WARNING: {type(exc).__name__}: {exc}")
                time.sleep(1)
    finally:
        if stream:
            stream.close()


def run_sync(args, timeout=15):
    try:
        r = subprocess.run(["bash", PLAY] + args, capture_output=True, text=True, timeout=timeout, env=ENV, cwd=os.path.expanduser("~"))
        return r.returncode == 0, r.stdout, r.stderr
    except subprocess.TimeoutExpired:
        return False, "", f"Command timed out after {timeout}s: {' '.join(args)}"
    except Exception as e:
        return False, "", f"{type(e).__name__}: {e}"

def run_out(args, timeout=15): return run_sync(args, timeout)[1]

def _spawn(args, clear_queues=False):
    # Serialize starts and invalidate controls queued for the previous playlist.
    global control_generation
    with spawn_lock, control_lock:
        control_generation += 1
        while True:
            try:
                pending = control_queue.get_nowait()
                if len(pending) > 2 and pending[2] is not None:
                    try: pending[2].put_nowait((False, "", "Cancelled because a new playlist started"))
                    except queue.Full: pass
                control_queue.task_done()
            except queue.Empty:
                break
        log(f"Spawning: play.sh {' '.join(args)}")
        os.makedirs(os.path.expanduser("~/.player"), exist_ok=True)
        # Only stop the Cast device when a previous playback loop is genuinely alive.
        # On a fresh/idle start, a STOP request can add several seconds of needless delay.
        pid_path = os.path.expanduser("~/.player/loop_pid")
        old_loop_running = False
        try:
            with open(pid_path, "r") as pid_file:
                old_pid = int(pid_file.read().strip())
            os.kill(old_pid, 0)
            old_loop_running = True
        except (OSError, ValueError):
            old_loop_running = False

        if old_loop_running:
            subprocess.run(["bash", PLAY, "kill-loop"], stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=5, env=ENV,
                           cwd=os.path.expanduser("~"))
            subprocess.run(["bash", PLAY, "stop"], stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, timeout=8, env=ENV,
                           cwd=os.path.expanduser("~"))
        else:
            try: os.remove(pid_path)
            except FileNotFoundError: pass

        if clear_queues:
            # Keep the freshly prepared day playlist when starting scheduled day playback.
            queue_names = ("queue.txt", "queue_songs.txt") if args and args[0] == "_run_day_queue" else ("queue.txt", "queue_songs.txt", "day_queue.txt")
            for queue_name in queue_names:
                queue_path = os.path.expanduser("~/.player/" + queue_name)
                try: os.remove(queue_path)
                except FileNotFoundError: pass
        if old_loop_running:
            time.sleep(0.15)
        log_path = os.path.expanduser("~/.player/loop.log")
        with open(log_path, "ab") as logf:
            proc = subprocess.Popen(["bash", PLAY] + args, start_new_session=True,
                                    stdout=logf, stderr=subprocess.STDOUT,
                                    stdin=subprocess.DEVNULL, env=ENV,
                                    cwd=os.path.expanduser("~"))
        with open(os.path.expanduser("~/.player/loop_pid"), "w") as f:
            f.write(str(proc.pid))
        log(f"Started PID {proc.pid}")
_rclone_port = {"port": None, "ts": 0}
def find_rclone_port():
    now = time.time()
    if _rclone_port["port"] and (now - _rclone_port["ts"]) < 60: return _rclone_port["port"]
    try:
        out = subprocess.run(["ss", "-tlnp"], capture_output=True, text=True, timeout=5).stdout
        for line in out.splitlines():
            if "rclone" in line:
                for p in line.split():
                    if ":" in p and p.split(":")[-1].isdigit():
                        port = int(p.split(":")[-1])
                        if port > 1024:
                            _rclone_port["port"] = port; _rclone_port["ts"] = now; return port
    except: pass
    return _rclone_port["port"] or 58080

import queue

control_queue = queue.Queue()
control_lock = threading.Lock()
control_generation = 0

def control_worker():
    while True:
        generation, args, result_queue = control_queue.get()
        try:
            with control_lock:
                if generation != control_generation:
                    if result_queue is not None:
                        result_queue.put((False, "", "Control cancelled because playback changed"))
                    continue
                command_timeout = 13 if args and args[0] == "setvol" else 15
                ok, out, err = run_sync(args, timeout=command_timeout)
                if not ok:
                    log(f"CONTROL FAILED: {args[0]}: {(err or out).strip()}")
                else:
                    detail = (out or "").strip()
                    log(f"CONTROL OK: {args[0]}" + (f" — {detail}" if detail else ""))
                if result_queue is not None:
                    result_queue.put((ok, out, err))
        finally:
            control_queue.task_done()

threading.Thread(target=control_worker, daemon=True).start()


class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    
    def _json(self, obj, code=200):
        try:
            data = json.dumps(obj, ensure_ascii=False).encode('utf-8')
            self.send_response(code); self.send_header('Content-Type','application/json; charset=utf-8')
            self.send_header('Content-Length', str(len(data))); self.end_headers(); self.wfile.write(data)
        except: pass

    def _html(self, text, code=200):
        try:
            data = text.encode('utf-8')
            self.send_response(code); self.send_header('Content-Type','text/html; charset=utf-8')
            self.send_header('Cache-Control', 'no-cache, no-store, must-revalidate')
            self.send_header('Pragma', 'no-cache')
            self.send_header('Expires', '0')
            self.send_header('Content-Length', str(len(data))); self.end_headers(); self.wfile.write(data)
        except: pass

    def proxy_rclone(self):
        port = find_rclone_port()
        if not port: return self.send_error(502, "rclone port not found")
        try:
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=120)
            headers = {h: self.headers[h] for h in ('Range','User-Agent','Accept') if h in self.headers}
            parsed = urlparse(self.path)
            rpath = parsed.path
            for prefix in ("/4/songs", "/songs"):
                if rpath == prefix:
                    rpath = "/"
                    break
                if rpath.startswith(prefix + "/"):
                    rpath = rpath[len(prefix):]
                    break
            if parsed.query:
                rpath += "?" + parsed.query
            conn.request(self.command, rpath, headers=headers)
            resp = conn.getresponse()
            self.send_response(resp.status)
            for k, v in resp.getheaders():
                if k.lower() not in ('transfer-encoding','connection','keep-alive'): self.send_header(k, v)
            self.end_headers()
            while True:
                chunk = resp.read(65536)
                if not chunk: break
                try: self.wfile.write(chunk)
                except: break
            conn.close()
        except Exception as e: self.send_error(502, str(e))

    def do_POST(self):
        try:
            p = urlparse(self.path).path
            # Playback is a normal player action and must not require a password.
            # Keep authentication only on administrative changes.
            public_playback_routes = {
                '/api/queue-folder', '/api/queue-song', '/api/day-play-all',
                '/api/clear-queue', '/api/random', '/api/play-one',
                '/api/play-folder', '/api/setvol', '/api/next', '/api/prev',
                '/api/pause', '/api/resume', '/api/stop'
            }
            admin_routes = {
                '/api/setip', '/api/admin/logout', '/api/schedule/rule-add',
                '/api/schedule/rule-toggle', '/api/schedule/rule-delete',
                '/api/schedule/add', '/api/schedule/remove', '/api/schedule/label',
                '/api/favorites/create', '/api/favorites/add', '/api/favorites/remove-song',
                '/api/favorites/delete'
            }
            if p in admin_routes and not _is_admin(self):
                return self._json({'ok': False, 'error': 'Admin authentication required'}, 401)
            if p not in public_playback_routes and p not in admin_routes and p != '/api/admin/login':
                return self._json({'ok': False, 'error': 'Unknown API endpoint'}, 404)
            form = parse_qs(self.rfile.read(int(self.headers.get('Content-Length') or 0)).decode())
            
            if p == '/api/setip':
                ip = form.get('ip',[''])[0].strip()
                import ipaddress
                try:
                    parsed_ip = ipaddress.ip_address(ip)
                    if parsed_ip.version != 4 or not parsed_ip.is_private:
                        return self._json({'ok': False, 'msg': 'Enter a valid private IPv4 address'}, 400)
                    ok, out, err = run_sync(['setip', str(parsed_ip)], timeout=5)
                    return self._json({'ok': ok, 'msg': out.strip() if ok else err.strip()}, 200 if ok else 400)
                except ValueError:
                    return self._json({'ok': False, 'msg': 'Invalid IPv4 address'}, 400)
            if p == '/api/queue-folder':
                folder = form.get('folder',[''])[0].strip()
                if not folder:
                    return self._json({'error': 'folder required'}, 400)
                available = [x for x in run_out(['folders'], 20).splitlines() if x]
                if folder not in available:
                    return self._json({'error': 'folder not found'}, 404)
                os.makedirs(os.path.expanduser("~/.player"), exist_ok=True)
                qfile = os.path.expanduser("~/.player/queue.txt")
                with open(qfile, "a", encoding="utf-8") as f:
                    f.write(folder + "\n")
                return self._json({'msg':'Queued'})

            if p == '/api/queue-song':
                folder = form.get('folder',[''])[0].strip()
                idx = form.get('index',['0'])[0]
                if not folder or not idx.isdigit():
                    return self._json({'error': 'folder and numeric index required'}, 400)
                names = [x for x in run_out(['songs', folder], 20).splitlines() if x]
                if int(idx) >= len(names):
                    return self._json({'error': 'song index is out of range'}, 404)
                os.makedirs(os.path.expanduser("~/.player"), exist_ok=True)
                qsfile = os.path.expanduser("~/.player/queue_songs.txt")
                with open(qsfile, "a", encoding="utf-8") as f:
                    f.write(f"{folder}\t{idx}\n")
                return self._json({'msg':'Song queued'})
            if p == '/api/favorites/create':
                name=form.get('name',[''])[0].strip()
                if not name or len(name)>60:return self._json({'ok':False,'error':'Folder name must be 1–60 characters'},400)
                data=_read_favorites()
                if any(x.get('name','').casefold()==name.casefold() for x in data['folders']):return self._json({'ok':False,'error':'Favorite folder already exists'},409)
                data['folders'].append({'name':name,'songs':[]});_write_favorites(data)
                return self._json({'ok':True})
            if p == '/api/favorites/add':
                name=form.get('favorite',[''])[0].strip();folder=form.get('folder',[''])[0].strip();raw_index=form.get('index',[''])[0];song_name=form.get('name',[''])[0].strip()
                if not name or not folder or not raw_index.isdigit():return self._json({'ok':False,'error':'Favorite folder and valid song are required'},400)
                available=[x for x in run_out(['folders'],20).splitlines() if x]
                if folder not in available:return self._json({'ok':False,'error':'Source music folder not found'},404)
                songs=[x for x in run_out(['songs',folder],20).splitlines() if x];idx=int(raw_index)
                if idx>=len(songs):return self._json({'ok':False,'error':'Song no longer exists in source folder'},404)
                actual=songs[idx]
                if song_name and song_name!=actual:return self._json({'ok':False,'error':'Song list changed; refresh Music Library and try again'},409)
                data=_read_favorites();target=next((x for x in data['folders'] if x.get('name')==name),None)
                if not target:return self._json({'ok':False,'error':'Favorite folder not found'},404)
                entry={'folder':folder,'index':idx,'name':actual}
                if not any(x.get('folder')==folder and x.get('index')==idx for x in target.get('songs',[])):target.setdefault('songs',[]).append(entry)
                _write_favorites(data);return self._json({'ok':True})
            if p == '/api/favorites/remove-song':
                data=_read_favorites();fi=form.get('favorite_index',[''])[0];si=form.get('song_index',[''])[0]
                if not fi.isdigit() or not si.isdigit() or int(fi)>=len(data['folders']):return self._json({'ok':False,'error':'Invalid favorite selection'},400)
                songs=data['folders'][int(fi)].get('songs',[])
                if int(si)>=len(songs):return self._json({'ok':False,'error':'Song not found'},404)
                songs.pop(int(si));_write_favorites(data);return self._json({'ok':True})
            if p == '/api/favorites/delete':
                data=_read_favorites();fi=form.get('favorite_index',[''])[0]
                if not fi.isdigit() or int(fi)>=len(data['folders']):return self._json({'ok':False,'error':'Favorite folder not found'},404)
                data['folders'].pop(int(fi));_write_favorites(data);return self._json({'ok':True})
            if p == '/api/admin/login':
                pw = form.get('password',[''])[0]
                if pw == ADMIN_PASS:
                    import secrets
                    tok = secrets.token_hex(16)
                    ADMIN_TOKENS.add(tok)
                    return self._json({'ok': True, 'token': tok})
                return self._json({'ok': False, 'error': 'wrong password'}, 401)

            if p == '/api/admin/logout':
                tok = self.headers.get('X-Admin-Token') or ''
                ADMIN_TOKENS.discard(tok)
                return self._json({'ok': True})

            if p == '/api/schedule/rule-add':
                selected_folders = list(dict.fromkeys(x.strip() for x in form.get('folder', []) if x.strip()))
                folder = selected_folders[0] if selected_folders else ''
                day = form.get('day', [''])[0].strip().lower()
                clock = form.get('time', [''])[0].strip()
                raw_index = form.get('index', ['folder'])[0].strip()
                day_collection = selected_folders == ['__day_folders__']
                multi_folders = len(selected_folders) > 1
                selected_mode = multi_folders and '__day_folders__' not in selected_folders
                single = raw_index != 'folder' and not day_collection and not selected_mode
                index = raw_index if single else '0'
                if not selected_folders or day not in ('everyday','monday','tuesday','wednesday','thursday','friday','saturday','sunday'):
                    return self._json({'ok': False, 'error': 'Choose one or more folders and a valid day'}, 400)
                if '__day_folders__' in selected_folders and not day_collection:
                    return self._json({'ok': False, 'error': 'Use the day-folder option by itself, not with other folders'}, 400)
                if not re.fullmatch(r'(?:[01]\d|2[0-3]):[0-5]\d', clock):
                    return self._json({'ok': False, 'error': 'Time must be HH:MM'}, 400)
                available = [x for x in run_out(['folders'], 20).splitlines() if x]
                if day_collection:
                    sched = _read_schedule()
                    check_days = ('monday','tuesday','wednesday','thursday','friday','saturday','sunday') if day == 'everyday' else (day,)
                    if not any(isinstance(sched.get(d), list) and sched.get(d) for d in check_days):
                        return self._json({'ok': False, 'error': 'No folders are assigned to the selected day'}, 400)
                    songs = []
                elif selected_mode:
                    if raw_index != 'folder':
                        return self._json({'ok': False, 'error': 'Multiple folders always play all songs shuffled'}, 400)
                    if any(f not in available for f in selected_folders):
                        return self._json({'ok': False, 'error': 'One or more selected folders were not found'}, 404)
                    songs = []
                else:
                    if folder not in available:
                        return self._json({'ok': False, 'error': 'Folder not found'}, 404)
                    if not index.isdigit():
                        return self._json({'ok': False, 'error': 'Invalid song selection'}, 400)
                    songs = [x for x in run_out(['songs', folder], 20).splitlines() if x]
                    if not songs or int(index) >= len(songs):
                        return self._json({'ok': False, 'error': 'Selected song is not available'}, 404)
                import secrets
                sched = _read_schedule()
                rules = sched.setdefault('playback_rules', [])
                if not isinstance(rules, list): rules = sched['playback_rules'] = []
                all_days = {'monday','tuesday','wednesday','thursday','friday','saturday','sunday'}
                requested_days = all_days if day == 'everyday' else {day}
                for existing in rules:
                    if not isinstance(existing, dict) or not existing.get('enabled', True):
                        continue
                    existing_days = all_days if existing.get('day') == 'everyday' else {existing.get('day')}
                    if existing.get('time') == clock and requested_days.intersection(existing_days):
                        return self._json({'ok': False, 'error': 'Another enabled schedule already uses this time on an overlapping day'}, 409)
                rule = {'id': secrets.token_hex(6), 'day': day, 'time': clock,
                        'folder': folder, 'folders': selected_folders if selected_mode else [],
                        'index': index,
                        'song': ('All assigned day folders — shuffled' if day_collection else
                                 (' + '.join(selected_folders) + ' — all songs shuffled' if selected_mode else songs[int(index)])),
                        'mode': 'day_collection' if day_collection else ('selected_folders' if selected_mode else 'single_folder'),
                        'single': single, 'enabled': True}
                rules.append(rule)
                _write_schedule(sched)
                return self._json({'ok': True, 'rule': rule})

            if p == '/api/schedule/rule-toggle':
                rule_id = form.get('id', [''])[0].strip()
                enabled = form.get('enabled', [''])[0].strip().lower() in ('1','true','yes')
                sched = _read_schedule()
                for rule in sched.get('playback_rules', []):
                    if str(rule.get('id')) == rule_id:
                        rule['enabled'] = enabled
                        _write_schedule(sched)
                        return self._json({'ok': True})
                return self._json({'ok': False, 'error': 'Schedule not found'}, 404)

            if p == '/api/schedule/rule-delete':
                rule_id = form.get('id', [''])[0].strip()
                sched = _read_schedule()
                old = sched.get('playback_rules', [])
                new = [r for r in old if str(r.get('id')) != rule_id]
                if len(new) == len(old):
                    return self._json({'ok': False, 'error': 'Schedule not found'}, 404)
                sched['playback_rules'] = new
                _write_schedule(sched)
                runs = _read_schedule_runs()
                runs.pop(rule_id, None)
                _write_schedule_runs(runs)
                return self._json({'ok': True})

            if p == '/api/schedule/add':
                if not _is_admin(self): return self._json({'error':'unauthorized'}, 401)
                day = form.get('day',[''])[0]
                folder = form.get('folder',[''])[0]
                if not day or not folder:
                    return self._json({'error':'day and folder required'}, 400)
                sched = _read_schedule()
                if day == 'extra':
                    e = sched.setdefault('extra', {"label":"Others","folders":[]})
                    if folder not in e['folders']: e['folders'].append(folder)
                else:
                    if day not in sched: sched[day] = []
                    if folder not in sched[day]: sched[day].append(folder)
                _write_schedule(sched)
                return self._json({'ok': True})

            if p == '/api/schedule/remove':
                if not _is_admin(self): return self._json({'error':'unauthorized'}, 401)
                day = form.get('day',[''])[0]
                folder = form.get('folder',[''])[0]
                sched = _read_schedule()
                if day == 'extra':
                    e = sched.get('extra', {})
                    if folder in e.get('folders', []): e['folders'].remove(folder)
                else:
                    if folder in sched.get(day, []): sched[day].remove(folder)
                _write_schedule(sched)
                return self._json({'ok': True})

            if p == '/api/schedule/label':
                if not _is_admin(self): return self._json({'error':'unauthorized'}, 401)
                label = form.get('label',[''])[0].strip() or 'Others'
                sched = _read_schedule()
                sched.setdefault('extra', {"label":"Others","folders":[]})['label'] = label
                _write_schedule(sched)
                return self._json({'ok': True})

            if p == '/api/day-play-all':
                day = form.get('day',[''])[0]
                sched = _read_schedule()
                if day == 'extra':
                    folders = sched.get('extra', {}).get('folders', [])
                else:
                    folders = sched.get(day, [])
                if not folders:
                    return self._json({'error':'no folders for this day'}, 400)
                
                import random as _r
                all_urls = []
                for fld in folders:
                    urls = run_out(['urls', fld], timeout=20).strip().split('\n')
                    for u in urls:
                        if u.strip(): all_urls.append((fld, u.strip()))
                if not all_urls:
                    return self._json({'error':'no songs found'}, 400)
                _r.shuffle(all_urls)
                
                os.makedirs(os.path.expanduser("~/.player"), exist_ok=True)
                dayq = os.path.expanduser("~/.player/day_queue.txt")
                with open(dayq, 'w', encoding='utf-8') as f:
                    for fld, u in all_urls:
                        f.write(f"{fld}\t{u}\n")
                _spawn(['_run_day_queue'])
                return self._json({'msg': 'Playing all folders shuffled', 'count': len(all_urls)})

            if p == '/api/clear-queue':
                for name in ('queue.txt', 'queue_songs.txt', 'day_queue.txt'):
                    path = os.path.expanduser("~/.player/" + name)
                    if os.path.exists(path):
                        os.remove(path)
                return self._json({'msg':'Cleared'})

            if p == '/api/random':
                folder = form.get('folder', [''])[0]
                if not folder:
                    return self._json({'error': 'folder required'}, 400)
                # Mirror play-folder: clear the queue so stale entries don't replay after shuffle ends
                os.makedirs(os.path.expanduser("~/.player"), exist_ok=True)
                qfile = os.path.expanduser("~/.player/queue.txt")
                with open(qfile, "w") as f: f.write("")
                _spawn(['_run', folder, 'random'])
                return self._json({'msg': 'Shuffled playback started'})

            if p == '/api/play-one':
                folder = form.get('folder',[''])[0].strip()
                idx = form.get('index',['0'])[0]
                if not folder or not idx.isdigit():
                    return self._json({'error': 'folder and numeric index required'}, 400)
                names = [x for x in run_out(['songs', folder], 20).splitlines() if x]
                if int(idx) >= len(names):
                    return self._json({'error': 'song index is out of range'}, 404)
                qfile = os.path.expanduser("~/.player/queue.txt")
                os.makedirs(os.path.dirname(qfile), exist_ok=True)
                with open(qfile, "w", encoding="utf-8") as f:
                    f.write("")
                _spawn(['_run', folder, idx])
                return self._json({'msg':'Playing'})
                
            if p == '/api/play-folder': 
                folder = form.get('folder',[''])[0]
                if not folder:
                    return self._json({'error': 'folder required'}, 400)
                os.makedirs(os.path.expanduser("~/.player"), exist_ok=True)
                qfile = os.path.expanduser("~/.player/queue.txt")
                with open(qfile, "w") as f: f.write("")
                _spawn(['_run', folder, '0'])
                return self._json({'msg':'Started'})
                
            if p in ('/api/setvol','/api/next','/api/prev','/api/pause','/api/resume','/api/stop'):
                cmd = p.split('/')[-1]
                log(f"WEB REQUEST: {cmd.upper()}" + (f" value={form.get('value',[''])[0]}" if cmd == 'setvol' else ""))
                if cmd == 'setvol':
                    raw_value = form.get('value', [''])[0]
                    try:
                        value = int(raw_value)
                        if value < 0 or value > 100: raise ValueError()
                    except (TypeError, ValueError):
                        return self._json({'ok': False, 'error': 'Volume must be a whole number from 0 to 100'}, 400)
                    result_queue = queue.Queue(maxsize=1)
                    control_queue.put((control_generation, ['setvol', str(value)], result_queue))
                    try:
                        ok, out, err = result_queue.get(timeout=16)
                    except queue.Empty:
                        return self._json({'ok': False, 'error': 'Google Home volume command timed out. Check speaker connection and player logs.'}, 504)
                    if not ok:
                        detail = (err or out or 'Google Home rejected the volume command').strip()
                        return self._json({'ok': False, 'error': detail}, 502)
                    return self._json({'ok': True, 'volume': value, 'msg': out.strip() or f'Volume set to {value}%'})
                # Next/Previous only write a local control flag; they do not
                # need a Cast network round-trip. Run them directly so a slow
                # pause/volume command cannot block navigation behind the worker.
                if cmd in ("next", "prev"):
                    ok, out, err = run_sync([cmd], timeout=6)
                    if not ok:
                        detail = (err or out or f'{cmd} request failed').strip()
                        log(f"WEB CONTROL FAILED: {cmd.upper()}: {detail}")
                        return self._json({'ok': False, 'error': detail}, 502)
                    log(f"WEB CONTROL ACCEPTED: {cmd.upper()}")
                    return self._json({'ok': True, 'msg': cmd, 'detail': (out or '').strip()})

                # Wait for the real Cast result for pause/resume. Returning
                # "queued" made the UI appear successful even if the speaker
                # rejected the command or the worker timed out.
                result_queue = queue.Queue(maxsize=1)
                control_queue.put((control_generation, [cmd], result_queue))
                try:
                    ok, out, err = result_queue.get(timeout=16)
                except queue.Empty:
                    return self._json({'ok': False, 'error': f'Google Home {cmd} command timed out. Check speaker connection and player logs.'}, 504)
                if not ok:
                    detail = (err or out or f'Google Home {cmd} command failed').strip()
                    return self._json({'ok': False, 'error': detail}, 502)
                return self._json({'ok': True, 'msg': cmd, 'detail': (out or '').strip()})

            return self._json({'ok': False, 'error':'Unknown API endpoint'}, 404)
        except Exception as e:
            log(f"POST {self.path} failed: {type(e).__name__}: {e}")
            return self._json({'ok': False, 'error': f"{type(e).__name__}: {e}"}, 500)

    def do_GET(self):
        try:
            u = urlparse(self.path); p = u.path; q = parse_qs(u.query)

            # Legacy GET setter is also protected in case an older client uses it.
            if p == '/api/setip' and not _is_admin(self):
                return self._json({'ok': False, 'error': 'Admin authentication required'}, 401)

            if p.startswith('/4/songs') or p.startswith('/songs'): return self.proxy_rclone()

            if p == '/manifest.webmanifest':
                body = open(os.path.join(BASE_DIR, 'manifest.webmanifest'), 'rb').read()
                self.send_response(200)
                self.send_header('Content-Type', 'application/manifest+json; charset=utf-8')
                self.send_header('Cache-Control', 'no-cache')
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if p == '/service-worker.js':
                body = open(os.path.join(BASE_DIR, 'service-worker.js'), 'rb').read()
                self.send_response(200)
                self.send_header('Content-Type', 'application/javascript; charset=utf-8')
                self.send_header('Service-Worker-Allowed', '/')
                self.send_header('Cache-Control', 'no-cache')
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if p == '/app-icon.svg':
                body = open(os.path.join(BASE_DIR, 'app-icon.svg'), 'rb').read()
                self.send_response(200)
                self.send_header('Content-Type', 'image/svg+xml')
                self.send_header('Cache-Control', 'public, max-age=86400')
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return

            if p == '/': return self._html(open(HTML_PATH).read().replace("__WORKER_URL__", WORKER_URL))
            
            if p == '/api/duration':
                folder = q.get('folder',[''])[0]
                idx = q.get('index',['0'])[0]
                
                # Get the URL for this specific song
                urls = run_out(['urls', folder]).strip().split('\n')
                if idx.isdigit() and int(idx) < len(urls):
                    url = urls[int(idx)]
                    dur = run_out(['duration', url]).strip()
                    return self._json({'duration': float(dur or 0)})
                return self._json({'duration': 0})

            if p == '/api/favorites':
                return self._json(_read_favorites())

            if p == '/api/queue-status':
                qfile = os.path.expanduser("~/.player/queue.txt")
                qsfile = os.path.expanduser("~/.player/queue_songs.txt")
                queued = []
                folder_items = []
                if os.path.exists(qfile):
                    with open(qfile, encoding="utf-8") as f:
                        folder_items = [line.strip() for line in f if line.strip()]
                queued.extend(["Folder: " + folder for folder in folder_items])
                if os.path.exists(qsfile):
                    with open(qsfile, encoding="utf-8") as f:
                        entries = [line.rstrip("\n").split("\t", 1) for line in f if line.strip()]
                    for parts in entries:
                        if len(parts) != 2:
                            continue
                        folder, idx = parts
                        try:
                            names = [x for x in run_out(['songs', folder], 20).splitlines() if x]
                            song_index = int(idx)
                            label = names[song_index] if 0 <= song_index < len(names) else "Unknown song"
                        except Exception:
                            label = "Unknown song"
                        queued.append(f"Song: {label} — {folder}")
                return self._json({'queue': queued})
            if p == '/api/schedule':
                return self._json(_read_schedule())

            if p == '/api/battery':
                out = run_out(['battery'], timeout=5)
                try: d = json.loads(out.strip() or '{}')
                except: d = {}
                return self._json(d)
                
            if p == '/api/getip':
                ip_file = os.path.expanduser("~/.player/device_ip")
                if q.get('refresh'):
                    # Do not return a stale saved address when discovery fails.
                    ok, out, err = run_sync(['getip'], timeout=12)
                    ip = out.strip()
                    if ok and ip and ip != 'Not Found':
                        return self._json({'ip': ip, 'source': 'discovery'})
                    return self._json({'ip': 'Not Found', 'error': (err or 'Google Home not discovered').strip()})
                if os.path.exists(ip_file):
                    with open(ip_file, 'r') as f:
                        ip = f.read().strip()
                    if ip:
                        return self._json({'ip': ip, 'source': 'saved'})
                return self._json({'ip': 'Not Found'})
            if p == '/api/setip':
                ip = q.get('ip',[''])[0].strip()
                import ipaddress
                try:
                    parsed_ip = ipaddress.ip_address(ip)
                    if parsed_ip.version != 4 or not parsed_ip.is_private:
                        return self._json({'ok': False, 'msg': 'Enter a valid private IPv4 address'}, 400)
                except ValueError:
                    return self._json({'ok': False, 'msg': 'Invalid IPv4 address'}, 400)
                ok, out, err = run_sync(['setip', str(parsed_ip)], timeout=5)
                return self._json({'ok': ok, 'msg': out.strip() if ok else err.strip()}, 200 if ok else 400)
            if p == '/api/search':
                term = q.get('q',[''])[0].strip()
                if not term:
                    return self._json([])
                out = run_out(['search', term], timeout=35)
                paths = [line for line in out.splitlines() if line][:200]
                grouped = {}
                for relpath in paths:
                    if '/' in relpath:
                        folder, name = relpath.rsplit('/', 1)
                        # The current browser player exposes root and first-level folders.
                        if '/' in folder:
                            continue
                    else:
                        folder, name = ROOT_LABEL, relpath
                    grouped.setdefault(folder, []).append(name)
                results = []
                for folder, wanted in grouped.items():
                    names = run_out(['songs', folder], timeout=20).splitlines()
                    positions = {}
                    for idx, name in enumerate(names):
                        positions.setdefault(name, idx)
                    for name in wanted:
                        if name in positions:
                            results.append({'folder': folder, 'index': positions[name], 'name': name})
                return self._json(results)
            if p == '/api/folders': return self._json([x for x in run_out(['folders'], 20).strip().split('\n') if x])
            if p == '/api/playlist':
                folder = q.get('folder',[''])[0]
                ok, out, err = run_sync(['playlist', folder], timeout=25)
                if not ok:
                    return self._json({'error': (err or 'Unable to load playlist').strip()}, 502)
                try:
                    return self._json(json.loads(out))
                except Exception:
                    return self._json({'error': 'Invalid playlist response'}, 502)
            if p == '/api/songs': return self._json([x for x in run_out(['songs', q.get('folder',[''])[0]], 20).strip().split('\n') if x])
            if p == '/api/urls': return self._json([x for x in run_out(['urls', q.get('folder',[''])[0]], 20).strip().split('\n') if x])
            if p == '/api/volume':
                ok, out, err = run_sync(['getvol'], timeout=8)
                if not ok:
                    return self._json({'ok': False, 'error': (err or out or 'Unable to read Google Home volume').strip()}, 502)
                import re
                match = re.search(r'(?<![0-9.])(1(?:\.0+)?|0(?:\.\d+)?)(?![0-9.])', out.strip())
                if not match:
                    return self._json({'ok': False, 'error': f"Could not understand speaker volume response: {out.strip()[:160]}"}, 502)
                level = max(0.0, min(1.0, float(match.group(1))))
                return self._json({'ok': True, 'volume': round(level * 100), 'raw': out.strip()})

            if p == '/api/progress':
                # Google Home reports its own live media clock as remaining/total.
                ok, out, err = run_sync(['cast-time'], timeout=6)
                if not ok:
                    return self._json({'ok': False, 'error': (err or out or 'Unable to read Cast playback clock').strip()}, 502)
                import re
                # go-chromecast versions may report either integer seconds
                # (e.g. 158s/454s) or clock values (e.g. 38:58/39:33).
                match = re.search(r'time remaining=(\d+)s/(\d+)s', out)
                if match:
                    remaining, total = int(match.group(1)), int(match.group(2))
                else:
                    clock_match = re.search(r'time remaining=(\d{1,2}:\d{2})/(\d{1,2}:\d{2})', out)
                    if not clock_match:
                        return self._json({'ok': False, 'available': False, 'raw': out.strip()[:240]})
                    def _clock_seconds(value):
                        minutes, seconds = value.split(':', 1)
                        return int(minutes) * 60 + int(seconds)
                    remaining = _clock_seconds(clock_match.group(1))
                    total = _clock_seconds(clock_match.group(2))
                state_match = re.search(r'\((PLAYING|PAUSED|BUFFERING|IDLE)\)', out)
                state = state_match.group(1) if state_match else 'UNKNOWN'
                elapsed = max(0, total - remaining)
                if state not in ('PLAYING','PAUSED','BUFFERING'):
                    return self._json({'ok': True, 'available': False, 'state': state, 'raw': out.strip()[:240]})
                return self._json({'ok': True, 'available': True, 'remaining': remaining, 'duration': total, 'elapsed': elapsed, 'position': elapsed, 'state': state, 'raw': out.strip()[:240]})

            if p == '/api/status':
                ok, out, err = run_sync(['status'], timeout=8)
                if not ok:
                    return self._json({'ok': False, 'error': (err or out or 'Unable to read player status').strip()}, 502)
                d = {}
                for line in out.strip().split('\n'):
                    if ':' in line: k,v = line.split(':',1); d[k.strip()] = v.strip()
                
                # Read exact index directly from state file for perfect highlighting
                idx_file = os.path.expanduser("~/.player/current_index")
                if os.path.exists(idx_file):
                    try:
                        with open(idx_file, 'r') as f:
                            d['index'] = f.read().strip()
                    except Exception:
                        pass
                # Upcoming Songs is derived from the exact order persisted by play.sh.
                # This also preserves the already-shuffled Day Collection sequence.
                upcoming = []
                try:
                    state_dir = os.path.expanduser("~/.player")
                    if d.get('playing') == '1' or d.get('paused') == '1':
                        playlist_path = os.path.join(state_dir, "active_playlist.tsv")
                        position_path = os.path.join(state_dir, "current_position")
                        mode_path = os.path.join(state_dir, "active_playlist_mode")
                        with open(position_path, "r", encoding="utf-8") as f:
                            current_pos = int(f.read().strip())
                        with open(mode_path, "r", encoding="utf-8") as f:
                            playlist_mode = f.read().strip()
                        with open(playlist_path, "r", encoding="utf-8") as f:
                            rows = f.read().splitlines()
                        for row in rows[current_pos + 1:current_pos + 11]:
                            parts = row.split("\t", 1)
                            if len(parts) != 2:
                                continue
                            if playlist_mode == "day":
                                song_folder, song_url = parts
                                song_name = urllib.parse.unquote(os.path.basename(urllib.parse.urlparse(song_url).path))
                            else:
                                song_name, song_url = parts
                                song_folder = d.get('folder', '')
                            upcoming.append({"name": song_name, "folder": song_folder})
                except (OSError, ValueError):
                    upcoming = []
                d['upcoming'] = upcoming
                return self._json(d)
            self.send_error(404)
        except Exception as e:
            log(f"GET {self.path} failed: {type(e).__name__}: {e}")
            return self._json({'ok': False, 'error': f"{type(e).__name__}: {e}"}, 500)

def _shutdown(s, f):
    global _RCLONE_HTTP_PROC
    print("\n🛑 Shutting down...")
    run_sync(['kill-loop'], 3)
    if _RCLONE_HTTP_PROC is not None and _RCLONE_HTTP_PROC.poll() is None:
        _RCLONE_HTTP_PROC.terminate()
        try: _RCLONE_HTTP_PROC.wait(timeout=4)
        except subprocess.TimeoutExpired: _RCLONE_HTTP_PROC.kill()
    sys.exit(0)

def start_local_rclone_server():
    """Expose the configured rclone music root directly to Chromecast devices on the LAN."""
    global _RCLONE_HTTP_PROC
    os.makedirs(os.path.expanduser("~/.player"), exist_ok=True)
    try:
        probe = http.client.HTTPConnection("127.0.0.1", RCLONE_HTTP_PORT, timeout=1.5)
        probe.request("HEAD", "/")
        response = probe.getresponse()
        response.read()
        probe.close()
        if response.status < 500:
            log(f"LOCAL AUDIO SERVER READY — reusing HTTP listener on port {RCLONE_HTTP_PORT}")
            return True
    except Exception:
        pass

    log(f"Starting local rclone audio server on 0.0.0.0:{RCLONE_HTTP_PORT} (root {RCLONE_ROOT})")
    log_path = os.path.expanduser("~/.player/rclone-http.log")
    log_file = open(log_path, "ab")
    try:
        _RCLONE_HTTP_PROC = subprocess.Popen(
            ["rclone", "--config", RCLONE_CONFIG, "serve", "http", RCLONE_ROOT,
             "--addr", f"0.0.0.0:{RCLONE_HTTP_PORT}", "--read-only"],
            stdin=subprocess.DEVNULL, stdout=log_file, stderr=subprocess.STDOUT,
            env=ENV, cwd=os.path.expanduser("~"), start_new_session=True
        )
    except Exception:
        log_file.close()
        raise
    log_file.close()
    for _ in range(30):
        if _RCLONE_HTTP_PROC.poll() is not None:
            log(f"LOCAL AUDIO SERVER FAILED — see {log_path}")
            return False
        try:
            probe = http.client.HTTPConnection("127.0.0.1", RCLONE_HTTP_PORT, timeout=1)
            probe.request("HEAD", "/")
            response = probe.getresponse()
            response.read()
            probe.close()
            if response.status < 500:
                log(f"LOCAL AUDIO SERVER READY — port {RCLONE_HTTP_PORT}")
                return True
        except Exception:
            pass
        time.sleep(0.5)
    log(f"LOCAL AUDIO SERVER NOT READY — check {log_path}")
    return False


if __name__ == '__main__':
    signal.signal(signal.SIGINT, _shutdown); signal.signal(signal.SIGTERM, _shutdown)
    print(f"🕉️ Server running on port {PORT}", flush=True)
    if ADMIN_PASSWORD_CREATED:
        print("🔐 First-run admin password (save it now): " + ADMIN_PASS, flush=True)
        print("   It is stored privately at ~/.player/admin_password", flush=True)
    elif os.environ.get("PLAYER_ADMIN_PASSWORD"):
        print("🔐 Admin password loaded from PLAYER_ADMIN_PASSWORD", flush=True)
    print(f"📡 Live playback log: {PLAYER_LOG}", flush=True)
    try:
        start_local_rclone_server()
    except Exception as exc:
        log(f"LOCAL AUDIO SERVER START FAILED: {type(exc).__name__}: {exc}")
    threading.Thread(target=tail_player_log, daemon=True, name="player-log-tail").start()
    threading.Thread(target=_scheduled_playback_loop, daemon=True, name="scheduled-playback").start()
    log("SCHEDULER READY — Asia/Kolkata time; scheduled playback interrupts current playback")
    log("WEB SERVER READY — web requests and playback logs will appear here")
    try: ThreadingHTTPServer(('0.0.0.0', PORT), H).serve_forever()
    except KeyboardInterrupt: _shutdown(None, None)

