"""
Spotify Car bridge - runs on your PC next to BeamNG.drive.

Everything stays on 127.0.0.1 (nothing leaves your computer):
  1. Records the audio of ONE Windows output device (the one you point Spotify
     at) and encodes it to MP3 (LAME, built in - no ffmpeg needed).
  2. Serves that MP3 live on port 8499. The Spotify Car mod in BeamNG reads it.
  3. Serves "now playing" text and accepts play/pause/next/previous commands on
     port 8498. Commands are sent to Spotify as the Windows media keys.

Normal use is hands-off: install once, it starts with Windows and reconnects
by itself. Settings live in %APPDATA%\\SpotifyCar\\config.json, the log in
%APPDATA%\\SpotifyCar\\bridge.log.

Command line (running from source):
  python spotify_bridge.py --setup           pick the device, saved to config
  python spotify_bridge.py --list            list output devices
  python spotify_bridge.py --device "Name"   override the saved device
Needs: Python 3, numpy, SoundCard, psutil, lameenc.
"""
import argparse
import ctypes
import ctypes.wintypes as wt
import hashlib
import json
import os
import queue
import shutil
import socket
import subprocess
import sys
import threading
import time
import urllib.request
import warnings
import zipfile

import lameenc
import numpy as np
import psutil
sys.coinit_flags = 0  # multithreaded COM for SoundCard, comtypes and pycaw alike
import soundcard as sc

warnings.filterwarnings("ignore", category=sc.SoundcardRuntimeWarning)

VERSION = "1.4.0"
# Where the updater looks for version.json (see build_update.ps1). Empty = updates
# stay off until "update_url" is set in config.json. https only (http on localhost
# is allowed for testing).
DEFAULT_UPDATE_URL = "https://github.com/Racoon888/spotify-car-beamng/releases/latest/download/version.json"
RATE = 44100
CHANNELS = 2
BLOCK = 2048  # frames per capture block (~46 ms)
AUDIO_PORT = 8499
CTRL_PORT = 8498
HOST = "127.0.0.1"
VK = {"playpause": 0xB3, "next": 0xB0, "prev": 0xB1}

DATA_DIR = os.path.join(os.environ.get("APPDATA", os.path.expanduser("~")), "SpotifyCar")
CONFIG = os.path.join(DATA_DIR, "config.json")
LOGFILE = os.path.join(DATA_DIR, "bridge.log")
# Names that usually mean "virtual cable": preferred when choosing automatically.
VIRTUAL_HINTS = ("steam streaming", "cable", "vb-audio", "voicemeeter", "virtual")


# ---------------------------------------------------------------- logging / config
def log(*a):
    msg = time.strftime("%Y-%m-%d %H:%M:%S ") + " ".join(str(x) for x in a)
    try:
        os.makedirs(DATA_DIR, exist_ok=True)
        if os.path.exists(LOGFILE) and os.path.getsize(LOGFILE) > 500_000:
            os.replace(LOGFILE, LOGFILE + ".old")
        with open(LOGFILE, "a", encoding="utf8") as f:
            f.write(msg + "\n")
    except OSError:
        pass
    if sys.stdout:
        try:
            print(msg)
        except (OSError, UnicodeError):
            pass


def load_config():
    try:
        with open(CONFIG, encoding="utf8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save_config(cfg):
    os.makedirs(DATA_DIR, exist_ok=True)
    with open(CONFIG, "w", encoding="utf8") as f:
        json.dump(cfg, f, indent=2)


# ---------------------------------------------------------------- updater
# version.json: {"version": "1.0.1", "url": "https://.../SpotifyCar-update-1.0.1.zip",
#                "sha256": "<hex of that zip>", "notes": "..."}
# The update zip holds SpotifyCarBridge.exe, SpotifyCarSetup.exe, spotify_car.zip.
# A new version is downloaded and checked in the background, then applied the
# next time the bridge starts (never in the middle of a drive).
INSTALL_DIR = os.path.dirname(sys.executable) if getattr(sys, "frozen", False) else None
UPD_DIR = os.path.join(DATA_DIR, "update")
UPD_FILES = ("SpotifyCarBridge.exe", "SpotifyCarSetup.exe", "SpotifyCarLauncher.exe", "spotify_car.zip")
UPD_PS1 = r"""param([int]$BridgePid, [string]$Install, [string]$New, [string]$Upd)
$ErrorActionPreference = 'SilentlyContinue'
try { Wait-Process -Id $BridgePid -Timeout 20 } catch {}
Start-Sleep -Milliseconds 500
$hadLauncher = [bool](Get-Process SpotifyCarLauncher)
Get-Process SpotifyCarLauncher | Stop-Process -Force
Start-Sleep -Milliseconds 500
foreach ($n in 'SpotifyCarBridge.exe','SpotifyCarSetup.exe','SpotifyCarLauncher.exe') {
  $src = Join-Path $New $n
  if (Test-Path $src) {
    for ($i=0; $i -lt 10; $i++) {
      Copy-Item $src (Join-Path $Install $n) -Force -ErrorAction SilentlyContinue
      if ($?) { break }
      Start-Sleep -Seconds 1
    }
  }
}
$mod = Join-Path $New 'spotify_car.zip'
if (Test-Path $mod) {
  $mods = Join-Path $env:LOCALAPPDATA 'BeamNG\BeamNG.drive\current\mods'
  if (Test-Path $mods) { Copy-Item $mod (Join-Path $mods 'spotify_car.zip') -Force }
}
Remove-Item $Upd -Recurse -Force
Start-Process (Join-Path $Install 'SpotifyCarBridge.exe')
if ($hadLauncher) { Start-Process (Join-Path $Install 'SpotifyCarLauncher.exe') -ArgumentList '--minimized' }
"""


def vtuple(v):
    try:
        return tuple(int(x) for x in str(v).strip().lstrip("v").split("."))
    except ValueError:
        return (0,)


def url_ok(u):
    u = (u or "").lower()
    return u.startswith("https://") or u.startswith("http://127.0.0.1") or u.startswith("http://localhost")


def fetch(url, limit):
    req = urllib.request.Request(url, headers={"User-Agent": "SpotifyCar-updater/" + VERSION})
    with urllib.request.urlopen(req, timeout=20) as r:
        data = r.read(limit + 1)
    if len(data) > limit:
        raise ValueError("download too large")
    return data


def check_update(cfg):
    """Downloads and verifies a newer version into UPD_DIR. Returns its version or None."""
    url = cfg.get("update_url", DEFAULT_UPDATE_URL)
    if not url or cfg.get("auto_update") is False or not INSTALL_DIR:
        return None
    if not url_ok(url):
        log("update_url must be https - ignored.")
        return None
    m = json.loads(fetch(url, 65536).decode("utf8"))
    ver, zurl, want = m.get("version"), m.get("url"), str(m.get("sha256", "")).lower()
    if vtuple(ver) <= vtuple(VERSION) or not url_ok(zurl) or len(want) != 64:
        return None
    ready = os.path.join(UPD_DIR, "ready.json")
    if os.path.exists(ready):
        try:
            if json.load(open(ready))["version"] == ver:
                return ver  # already staged
        except (OSError, ValueError, KeyError):
            pass
    log("Update %s found, downloading." % ver)
    blob = fetch(zurl, 120 * 1024 * 1024)
    if hashlib.sha256(blob).hexdigest() != want:
        log("Update %s rejected: checksum mismatch." % ver)
        return None
    shutil.rmtree(UPD_DIR, ignore_errors=True)
    new = os.path.join(UPD_DIR, "new")
    os.makedirs(new)
    pkg = os.path.join(UPD_DIR, "pkg.zip")
    with open(pkg, "wb") as f:
        f.write(blob)
    with zipfile.ZipFile(pkg) as z:
        for name in z.namelist():
            base = os.path.basename(name)
            if base in UPD_FILES:  # only known files, flat: no path tricks
                with z.open(name) as src, open(os.path.join(new, base), "wb") as dst:
                    shutil.copyfileobj(src, dst)
    if not os.path.exists(os.path.join(new, "SpotifyCarBridge.exe")):
        log("Update %s rejected: no bridge in package." % ver)
        shutil.rmtree(UPD_DIR, ignore_errors=True)
        return None
    os.remove(pkg)
    with open(ready, "w") as f:
        json.dump({"version": ver, "notes": m.get("notes", "")}, f)
    log("Update %s ready; it installs the next time the bridge starts." % ver)
    return ver


def apply_staged():
    """If a verified update is waiting, hand over to the apply script and return True."""
    ready = os.path.join(UPD_DIR, "ready.json")
    if not INSTALL_DIR or not os.path.exists(ready):
        return False
    try:
        ver = json.load(open(ready))["version"]
    except (OSError, ValueError, KeyError):
        shutil.rmtree(UPD_DIR, ignore_errors=True)
        return False
    if vtuple(ver) <= vtuple(VERSION):
        shutil.rmtree(UPD_DIR, ignore_errors=True)
        return False
    ps1 = os.path.join(UPD_DIR, "apply.ps1")
    with open(ps1, "w", encoding="utf8") as f:
        f.write(UPD_PS1)
    log("Installing update %s (from %s)." % (ver, VERSION))
    subprocess.Popen(
        ["powershell", "-NoProfile", "-WindowStyle", "Hidden", "-ExecutionPolicy", "Bypass", "-File", ps1,
         "-BridgePid", str(os.getpid()), "-Install", INSTALL_DIR,
         "-New", os.path.join(UPD_DIR, "new"), "-Upd", UPD_DIR],
        # no window, own process group (DETACHED_PROCESS + NO_WINDOW is not a valid pair).
        # PYINSTALLER_RESET_ENVIRONMENT stops the restarted exe reusing our temp folder.
        env=dict(os.environ, PYINSTALLER_RESET_ENVIRONMENT="1"),
        creationflags=0x08000000 | 0x00000200)
    return True


def update_loop():
    time.sleep(30)
    while True:
        try:
            check_update(load_config())
        except Exception as e:
            log("Update check failed:", e)
        time.sleep(24 * 3600)


# ---------------------------------------------------------------- Spotify side
def press_media_key(name):
    code = VK.get(name)
    if code is None:
        return False
    user32 = ctypes.windll.user32
    user32.keybd_event(code, 0, 0, 0)
    user32.keybd_event(code, 0, 2, 0)  # KEYEVENTF_KEYUP
    return True


def spotify_title():
    """Window title of the Spotify desktop app, or None. While a track plays
    the title is 'Artist - Title'; paused it is just 'Spotify ...'."""
    user32 = ctypes.windll.user32
    pids = {p.pid for p in psutil.process_iter(["name"])
            if (p.info["name"] or "").lower() == "spotify.exe"}
    found = []

    @ctypes.WINFUNCTYPE(wt.BOOL, wt.HWND, wt.LPARAM)
    def cb(hwnd, _):
        pid = wt.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
        if pid.value in pids:
            n = user32.GetWindowTextLengthW(hwnd)
            if n:
                buf = ctypes.create_unicode_buffer(n + 1)
                user32.GetWindowTextW(hwnd, buf, n + 1)
                found.append(buf.value)
        return True

    user32.EnumWindows(cb, 0)
    for t in found:
        if " - " in t:
            return t
    for t in found:
        if t.lower().startswith("spotify"):
            return t
    return None


# ---------------------------------------------------------------- devices
def default_name():
    try:
        return sc.default_speaker().name
    except Exception:
        return None


def candidates():
    d = default_name()
    return [s for s in sc.all_speakers() if s.name != d]


def choose_device(wanted):
    """Device by saved/typed name, else the only/obvious virtual device."""
    if wanted:
        for s in sc.all_speakers():
            if wanted.lower() in s.name.lower():
                return s
        return None
    c = candidates()
    virt = [s for s in c if any(h in s.name.lower() for h in VIRTUAL_HINTS)]
    pool = virt or c
    return pool[0] if len(pool) == 1 else None


def setup():
    print("Spotify Car - choose where Spotify plays")
    print()
    print("Spotify must play to a DIFFERENT output than the game, otherwise the")
    print("game would record itself. Any second output works: a virtual cable")
    print("(VB-Cable is free), 'Steam Streaming Microphone' if Steam is installed,")
    print("or a second sound device.")
    print()
    c = candidates()
    if not c:
        print("No second output device found. Install a virtual audio cable")
        print("(for example VB-Cable, vb-audio.com/Cable) and run this again.")
        input("\nPress Enter to close.")
        return
    print("Your game plays on:", default_name(), "(do not pick that)")
    print()
    for i, s in enumerate(c, 1):
        print("  %d) %s" % (i, s.name))
    print()
    while True:
        a = input("Number of the device for Spotify: ").strip()
        if a.isdigit() and 1 <= int(a) <= len(c):
            break
        print("Type one of the numbers above.")
    save_config({"device": c[int(a) - 1].name})
    print()
    print("Saved:", c[int(a) - 1].name)
    print()
    print("Last step, in Windows: Settings > System > Sound > Volume mixer")
    print("(App volume and device preferences). Set Spotify's Output to that")
    print("device. Then start BeamNG; the bridge is already running.")
    input("\nPress Enter to close.")


# ---------------------------------------------------------------- audio pipeline
class Hub:
    """Fan-out of encoded MP3 bytes to every connected game client."""

    def __init__(self):
        self.clients = []
        self.lock = threading.Lock()

    def add(self, conn):
        conn.setblocking(False)
        with self.lock:
            self.clients.append(conn)

    def send(self, data):
        with self.lock:
            alive = []
            for c in self.clients:
                try:
                    c.send(data)
                    alive.append(c)
                except (BlockingIOError, InterruptedError):
                    alive.append(c)  # slow client: drop this chunk, keep it
                except OSError:
                    try:
                        c.close()
                    except OSError:
                        pass
            self.clients = alive


def new_encoder(kbps):
    e = lameenc.Encoder()
    e.set_bit_rate(kbps)
    e.set_in_sample_rate(RATE)
    e.set_channels(CHANNELS)
    e.set_quality(2)
    return e


def capture_loop(get_speaker, pcm_q, stop):
    """Records the device; if it vanishes or errors, waits and tries again."""
    warned = None
    while not stop.is_set():
        sp = get_speaker()
        if sp is None:
            if warned != "none":
                log("Waiting for the output device (run SpotifyCarSetup to choose one).")
                warned = "none"
            time.sleep(3)
            continue
        if sp.name == default_name():
            if warned != "default":
                log("'%s' is your default output - the game plays there too. Pick another." % sp.name)
                warned = "default"
            time.sleep(3)
            continue
        try:
            mic = sc.get_microphone(sp.name, include_loopback=True)
            with mic.recorder(samplerate=RATE, channels=CHANNELS, blocksize=BLOCK) as rec:
                log("Capturing:", sp.name)
                warned = None
                while not stop.is_set():
                    pcm_q.put(rec.record(numframes=BLOCK))
        except Exception as e:  # device unplugged, driver reset, ...
            log("Capture stopped (%s). Retrying." % e)
            time.sleep(3)


# ---------------------------------------------------------------- direct app capture
# Windows 10 2004+ can record one program's audio wherever it plays ("process
# loopback"), so no virtual cable or routing is needed. To keep Spotify off the
# speakers meanwhile, its Windows volume is turned down while the bridge runs and
# an automatic gain brings the captured signal back up; the volume is restored
# when the bridge stops (launcher sends "quit").
QUIET_VOL = 0.02
_quiet = {"on": False, "saved": None}


def app_capture_supported():
    return sys.getwindowsversion().build >= 19041


def spotify_sessions():
    from pycaw.pycaw import AudioUtilities
    return [s for s in AudioUtilities.GetAllSessions()
            if s.Process and s.Process.name().lower() == "spotify.exe"]


def quiet_spotify(on):
    """Turn Spotify's own Windows volume down (on) or back to what it was (off)."""
    try:
        cfg = load_config()
        for s in spotify_sessions():
            v = s.SimpleAudioVolume
            if on:
                cur = v.GetMasterVolume()
                if cur > QUIET_VOL * 1.5:
                    if not cfg.get("spotify_vol"):
                        cfg["spotify_vol"] = round(cur, 3)
                        save_config(cfg)
                    v.SetMasterVolume(QUIET_VOL, None)
            else:
                v.SetMasterVolume(float(cfg.get("spotify_vol") or 1.0), None)
        if not on and cfg.get("spotify_vol"):
            cfg.pop("spotify_vol", None)
            save_config(cfg)
        _quiet["on"] = on
    except Exception as e:
        log("Spotify volume change failed:", e)


def app_capture_loop(pcm_q, stop):
    import proc_capture
    gain, env, last_check, quiet = 30.0, 0.0, 0.0, load_config().get("quiet_spotify", True) is not False
    while not stop.is_set():
        pid = proc_capture.root_pid("spotify.exe")
        if not pid:
            time.sleep(2)
            continue
        cap = proc_capture.ProcessCapture(pid)
        try:
            cap.start()
            log("Capturing Spotify directly (pid %d)." % pid)
            while not stop.is_set():
                x = cap.read(0.1)
                now = time.time()
                if now - last_check > 2:
                    last_check = now
                    if not psutil.pid_exists(pid):
                        break  # Spotify restarted: attach to the new one
                    if quiet:
                        quiet_spotify(True)  # also catches sessions that appeared later
                if x is None:
                    continue
                if quiet:
                    # slow automatic gain: Spotify's own volume curve makes the exact
                    # attenuation unknown, so level the signal like a radio station
                    r = float(np.sqrt((x ** 2).mean()))
                    if r > 1e-5:
                        env = env * 0.995 + r * 0.005 if env else r
                        want = min(400.0, max(1.0, 0.12 / env))
                        gain += (want - gain) * 0.02
                    x = np.clip(x * gain, -1, 1)
                pcm_q.put(x)
        except Exception as e:
            log("Direct capture stopped (%s). Retrying." % e)
            time.sleep(2)
        finally:
            cap.stop()


def encode_loop(pcm_q, hub, kbps, stop):
    """Real-time pace. WASAPI loopback delivers nothing while the device is
    silent, so silence is inserted to keep the stream flowing."""
    enc = new_encoder(kbps)
    block_s = BLOCK / RATE
    silence = np.zeros((BLOCK, CHANNELS), dtype=np.int16).tobytes()
    while not stop.is_set():
        try:
            data = pcm_q.get(timeout=block_s * 2)
            pcm = (np.clip(data, -1, 1) * 32767).astype(np.int16).tobytes()
        except queue.Empty:
            pcm = silence
        out = enc.encode(pcm)
        if out:
            hub.send(out)


def accept_audio(srv, hub):
    while True:
        conn, _ = srv.accept()
        hub.add(conn)
        log("game connected to audio")


def control_client(conn):
    conn.settimeout(0.5)
    buf = b""
    last = 0.0
    while True:
        try:
            part = conn.recv(256)
            if not part:
                return
            buf += part
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                cmd = line.decode("ascii", "ignore").strip()
                if cmd == "quit":
                    # sent by the launcher when BeamNG closes: give Spotify its volume back first
                    if _quiet["on"]:
                        quiet_spotify(False)
                    log("Quit requested.")
                    os._exit(0)
                if cmd != "ping" and not press_media_key(cmd):
                    log("unknown command:", cmd)
                last = 0.0  # refresh now-playing straight away
        except socket.timeout:
            pass
        except OSError:
            return
        if time.time() - last >= 1.0:
            last = time.time()
            title = spotify_title()
            msg = json.dumps({"title": title, "playing": bool(title and " - " in title)}) + "\n"
            try:
                conn.sendall(msg.encode("utf8"))
            except OSError:
                return


def accept_ctrl(srv):
    while True:
        conn, _ = srv.accept()
        threading.Thread(target=control_client, args=(conn,), daemon=True).start()


def listen(port):
    # No SO_REUSEADDR on purpose: a second copy must fail instead of sharing the port.
    s = socket.socket()
    s.bind((HOST, port))
    s.listen(4)
    return s


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--setup", action="store_true", help="choose the device interactively")
    ap.add_argument("--list", action="store_true", help="list output devices")
    ap.add_argument("--check-update", action="store_true", help="look for an update now and exit")
    ap.add_argument("--list-ids", action="store_true", help="print output devices as JSON (name + endpoint id)")
    ap.add_argument("--restore-volume", action="store_true", help="give Spotify its Windows volume back and exit")
    ap.add_argument("--device", help="part of the output device name (overrides config)")
    ap.add_argument("--bitrate", type=int, default=192)
    args = ap.parse_args()

    exe = os.path.splitext(os.path.basename(sys.executable if getattr(sys, "frozen", False) else sys.argv[0]))[0]
    if args.restore_volume:
        quiet_spotify(False)
        return
    if args.list_ids:
        print(json.dumps({"default": default_name(),
                          "devices": [{"name": s.name, "id": s.id} for s in sc.all_speakers()]}))
        return
    if args.check_update:
        try:
            v = check_update(load_config())
            print("UPDATE %s" % v if v else "UPTODATE %s" % VERSION)
        except Exception as e:
            print("ERROR %s" % e)
        return
    if args.setup or (exe.lower().endswith("setup") and not args.list):
        return setup()
    if args.list:
        print("Output devices:")
        for s in sc.all_speakers():
            print("  ", s.name)
        print("Default (the game plays here, do NOT pick it):", default_name())
        return

    try:
        a_srv, c_srv = listen(AUDIO_PORT), listen(CTRL_PORT)
    except OSError:
        log("Ports %d/%d busy - the bridge is already running. Exiting." % (AUDIO_PORT, CTRL_PORT))
        return
    if apply_staged():
        return  # the apply script restarts the new version
    threading.Thread(target=update_loop, daemon=True).start()

    cfg = load_config()
    wanted = args.device or cfg.get("device") or ""

    def get_speaker():
        # Re-read the config each time so running SpotifyCarSetup takes effect
        # without a restart.
        w = args.device or load_config().get("device") or wanted
        return choose_device(w)

    stop = threading.Event()
    hub = Hub()
    pcm_q = queue.Queue(maxsize=64)
    # Direct capture of Spotify (no cable) unless a device was forced or Windows is too old.
    use_app = app_capture_supported() and not args.device and load_config().get("capture", "app") == "app"
    first = (app_capture_loop, (pcm_q, stop)) if use_app else (capture_loop, (get_speaker, pcm_q, stop))
    if not use_app:
        log("Recording an output device (direct app capture %s)." %
            ("turned off" if app_capture_supported() else "needs Windows 10 2004 or newer"))
    for fn, a in (first, (encode_loop, (pcm_q, hub, args.bitrate, stop))):
        threading.Thread(target=fn, args=a, daemon=True).start()
    threading.Thread(target=accept_audio, args=(a_srv, hub), daemon=True).start()
    threading.Thread(target=accept_ctrl, args=(c_srv,), daemon=True).start()
    log("Spotify Car bridge %s. Ready. Audio on %s:%d, control on %s:%d." % (VERSION, HOST, AUDIO_PORT, HOST, CTRL_PORT))
    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        pass
    if _quiet["on"]:
        quiet_spotify(False)
    stop.set()


if __name__ == "__main__":
    main()
