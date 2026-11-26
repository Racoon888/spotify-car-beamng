"""
Spotify Car - the app. A small window (and tray icon) that:
  * starts the bridge when BeamNG.drive opens and stops it when it closes,
  * launches BeamNG through Steam,
  * shows what is going on (game, bridge, device, now playing),
  * lets you pick the audio device and the options,
  * installs / repairs the mod and checks for updates.
Starts with Windows (minimised to the tray) if you leave that option on.
"""
import json
import os
import queue
import socket
import subprocess
import sys
import threading
import time
import tkinter as tk
import winreg
from tkinter import messagebox, ttk

import psutil

try:
    import pystray
    from PIL import Image, ImageDraw
except Exception:  # tray is optional
    pystray = None

APP = "Spotify Car"
DATA_DIR = os.path.join(os.environ.get("APPDATA", os.path.expanduser("~")), "SpotifyCar")
CONFIG = os.path.join(DATA_DIR, "config.json")
LOGFILE = os.path.join(DATA_DIR, "launcher.log")
HERE = os.path.dirname(sys.executable if getattr(sys, "frozen", False) else os.path.abspath(__file__))
BRIDGE = os.path.join(HERE, "SpotifyCarBridge.exe")
CLI = os.path.join(HERE, "SpotifyCarSetup.exe")  # console build: used for --list / --check-update
MODZIP = os.path.join(HERE, "spotify_car.zip")
GAMES = ("beamng.drive", "beamng.tech")
LOCK_PORT = 8497
RUN_KEY = r"Software\Microsoft\Windows\CurrentVersion\Run"
NOWIN = 0x08000000


# ---------------------------------------------------------------- helpers
def log(msg):
    try:
        os.makedirs(DATA_DIR, exist_ok=True)
        if os.path.exists(LOGFILE) and os.path.getsize(LOGFILE) > 200_000:
            os.replace(LOGFILE, LOGFILE + ".old")
        with open(LOGFILE, "a", encoding="utf8") as f:
            f.write(time.strftime("%Y-%m-%d %H:%M:%S ") + msg + "\n")
    except OSError:
        pass


def load_cfg():
    try:
        with open(CONFIG, encoding="utf8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save_cfg(**kw):
    cfg = load_cfg()
    cfg.update(kw)
    os.makedirs(DATA_DIR, exist_ok=True)
    with open(CONFIG, "w", encoding="utf8") as f:
        json.dump(cfg, f, indent=2)


def procs(prefixes):
    return [p for p in psutil.process_iter(["name"])
            if any((p.info["name"] or "").lower().startswith(x) for x in prefixes)]


def run_hidden(args, timeout=30):
    try:
        r = subprocess.run(args, capture_output=True, text=True, timeout=timeout,
                           creationflags=NOWIN, env=dict(os.environ, PYINSTALLER_RESET_ENVIRONMENT="1"))
        return r.stdout
    except Exception as e:
        return "ERROR %s" % e


def start_bridge():
    if not os.path.exists(BRIDGE):
        log("bridge not found: " + BRIDGE)
        return
    subprocess.Popen([BRIDGE], cwd=HERE, env=dict(os.environ, PYINSTALLER_RESET_ENVIRONMENT="1"),
                     creationflags=NOWIN | 0x00000200)


def autostart_get():
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, RUN_KEY) as k:
            winreg.QueryValueEx(k, "SpotifyCarLauncher")
            return True
    except OSError:
        return False


def autostart_set(on):
    with winreg.OpenKey(winreg.HKEY_CURRENT_USER, RUN_KEY, 0, winreg.KEY_SET_VALUE) as k:
        if on:
            exe = sys.executable if getattr(sys, "frozen", False) else os.path.abspath(__file__)
            winreg.SetValueEx(k, "SpotifyCarLauncher", 0, winreg.REG_SZ, '"%s" --minimized' % exe)
        else:
            try:
                winreg.DeleteValue(k, "SpotifyCarLauncher")
            except OSError:
                pass


def mods_dir():
    base = os.path.join(os.environ.get("LOCALAPPDATA", ""), "BeamNG", "BeamNG.drive")
    cur = os.path.join(base, "current", "mods")
    if os.path.isdir(os.path.dirname(cur)):
        return cur
    try:
        vers = sorted((d for d in os.listdir(base) if d[:1].isdigit()), reverse=True)
        if vers:
            return os.path.join(base, vers[0], "mods")
    except OSError:
        pass
    return None


def bridge_status():
    """(now playing text or None) from the bridge's control port, quickly."""
    try:
        with socket.create_connection(("127.0.0.1", 8498), timeout=1) as s:
            s.settimeout(2)
            data = s.recv(1024).decode("utf8", "ignore").split("\n")[0]
            t = json.loads(data)
            return t.get("title") or "Spotify not open", bool(t.get("playing"))
    except Exception:
        return None, False


# ---------------------------------------------------------------- app
class App:
    def __init__(self, minimized):
        self.q = queue.Queue()
        self.root = tk.Tk()
        self.root.title(APP)
        self.root.geometry("470x470")
        self.root.resizable(False, False)
        self.root.protocol("WM_DELETE_WINDOW", self.hide)
        self.started_by_us = False
        self.game_was_up = False
        self.icon = None
        self.status = {"game": False, "bridge": False, "title": None, "playing": False}
        self.build_ui()
        self.refresh_devices()
        if pystray:
            self.make_tray()
        if minimized and pystray:
            self.root.withdraw()
        threading.Thread(target=self.watcher, daemon=True).start()
        self.tick()

    # ---- UI
    def build_ui(self):
        r = self.root
        pad = {"padx": 14, "pady": 4}
        ttk.Label(r, text=APP, font=("Segoe UI", 16, "bold")).pack(anchor="w", padx=14, pady=(12, 0))
        ttk.Label(r, text="Your PC's Spotify in the BeamNG car speakers").pack(anchor="w", padx=14)

        box = ttk.LabelFrame(r, text="Status")
        box.pack(fill="x", **pad)
        self.v_game = tk.StringVar()
        self.v_bridge = tk.StringVar()
        self.v_song = tk.StringVar()
        for v in (self.v_game, self.v_bridge, self.v_song):
            ttk.Label(box, textvariable=v).pack(anchor="w", padx=10, pady=1)

        row = ttk.Frame(r)
        row.pack(fill="x", **pad)
        ttk.Button(row, text="Launch BeamNG", command=self.launch).pack(side="left")
        ttk.Button(row, text="Install / repair mod", command=self.install_mod).pack(side="left", padx=8)
        ttk.Button(row, text="Check for updates", command=self.check_updates).pack(side="left")

        dev = ttk.LabelFrame(r, text="Spotify plays to (must not be your game's output)")
        dev.pack(fill="x", **pad)
        self.v_dev = tk.StringVar(value=load_cfg().get("device", ""))
        self.cb = ttk.Combobox(dev, textvariable=self.v_dev, state="readonly", width=48)
        self.cb.pack(side="left", padx=10, pady=8)
        self.cb.bind("<<ComboboxSelected>>", lambda e: self.save_device())
        ttk.Button(dev, text="Refresh", command=self.refresh_devices).pack(side="left")

        opt = ttk.LabelFrame(r, text="Options")
        opt.pack(fill="x", **pad)
        cfg = load_cfg()
        self.o_auto = tk.BooleanVar(value=autostart_get())
        self.o_stop = tk.BooleanVar(value=cfg.get("stop_with_game", True) is not False)
        self.o_upd = tk.BooleanVar(value=cfg.get("auto_update", True) is not False)
        ttk.Checkbutton(opt, text="Start with Windows (in the tray)", variable=self.o_auto,
                        command=lambda: autostart_set(self.o_auto.get())).pack(anchor="w", padx=10, pady=2)
        ttk.Checkbutton(opt, text="Stop the bridge when BeamNG closes", variable=self.o_stop,
                        command=lambda: save_cfg(stop_with_game=self.o_stop.get())).pack(anchor="w", padx=10, pady=2)
        ttk.Checkbutton(opt, text="Download updates automatically", variable=self.o_upd,
                        command=lambda: save_cfg(auto_update=self.o_upd.get())).pack(anchor="w", padx=10, pady=2)

        row2 = ttk.Frame(r)
        row2.pack(fill="x", **pad)
        ttk.Button(row2, text="Open log", command=lambda: os.startfile(os.path.join(DATA_DIR, "bridge.log"))
                   if os.path.exists(os.path.join(DATA_DIR, "bridge.log")) else None).pack(side="left")
        ttk.Button(row2, text="Hide to tray" if pystray else "Minimise", command=self.hide).pack(side="left", padx=8)
        ttk.Button(row2, text="Quit", command=self.quit).pack(side="right")
        self.v_msg = tk.StringVar()
        ttk.Label(r, textvariable=self.v_msg, foreground="#555", wraplength=440).pack(anchor="w", padx=14)

    def msg(self, text):
        self.v_msg.set(text)

    # ---- tray
    def make_tray(self):
        img = Image.new("RGBA", (64, 64), (0, 0, 0, 0))
        d = ImageDraw.Draw(img)
        d.ellipse((4, 4, 60, 60), fill=(29, 185, 84, 255))
        for i, h in enumerate((18, 30, 22)):
            d.rectangle((18 + i * 11, 44 - h, 25 + i * 11, 44), fill=(255, 255, 255, 255))
        menu = pystray.Menu(
            pystray.MenuItem("Open", lambda: self.q.put("show"), default=True),
            pystray.MenuItem("Launch BeamNG", lambda: self.q.put("launch")),
            pystray.MenuItem("Quit", lambda: self.q.put("quit")))
        self.icon = pystray.Icon("spotifycar", img, APP, menu)
        self.icon.run_detached()

    def hide(self):
        if pystray:
            self.root.withdraw()
        else:
            self.root.iconify()

    def show(self):
        self.root.deiconify()
        self.root.lift()
        self.root.focus_force()

    def quit(self):
        if self.icon:
            try:
                self.icon.stop()
            except Exception:
                pass
        self.root.destroy()
        os._exit(0)

    # ---- actions
    def launch(self):
        try:
            os.startfile("steam://rungameid/284160")  # BeamNG.drive on Steam
            self.msg("Starting BeamNG through Steam. The bridge starts by itself once the game is up.")
        except OSError as e:
            self.msg("Could not start Steam: %s" % e)

    def refresh_devices(self):
        def work():
            out = run_hidden([CLI, "--list"]) if os.path.exists(CLI) else ""
            names, on = [], False
            for line in out.splitlines():
                if line.startswith("Output devices"):
                    on = True
                elif line.startswith("Default"):
                    break
                elif on and line.strip():
                    names.append(line.strip())
            default = out.split("do NOT pick it):")[-1].strip() if "do NOT pick it" in out else ""
            self.q.put(("devices", names, default))
        threading.Thread(target=work, daemon=True).start()

    def save_device(self):
        save_cfg(device=self.v_dev.get())
        self.msg("Saved. The bridge uses it right away. Set Spotify's output to it in Windows "
                 "Settings > Sound > Volume mixer.")

    def install_mod(self):
        d = mods_dir()
        if not d or not os.path.exists(MODZIP):
            self.msg("Could not find the BeamNG user folder or the mod file. Start BeamNG once and retry.")
            return
        try:
            os.makedirs(d, exist_ok=True)
            import shutil
            shutil.copyfile(MODZIP, os.path.join(d, "spotify_car.zip"))
            self.msg("Mod installed. Restart BeamNG if it was open.")
        except OSError as e:
            self.msg("Could not copy the mod (is BeamNG using it? close it and retry): %s" % e)

    def check_updates(self):
        self.msg("Checking...")

        def work():
            out = run_hidden([CLI, "--check-update"], 120).strip().splitlines()
            last = out[-1] if out else "ERROR no answer"
            if last.startswith("UPDATE"):
                m = "Update %s downloaded. It installs the next time the bridge starts (next BeamNG launch)." % last.split()[1]
            elif last.startswith("UPTODATE"):
                m = "You are up to date (%s)." % last.split()[1]
            else:
                m = "Update check failed: %s" % last
            self.q.put(("msg", m))
        threading.Thread(target=work, daemon=True).start()

    # ---- background
    def watcher(self):
        while True:
            try:
                game = bool(procs(GAMES))
                bridge = bool(procs(("spotifycarbridge",)))
                if game and not self.game_was_up and not bridge:
                    start_bridge()
                    self.started_by_us = True
                    log("BeamNG is running: bridge started")
                elif game and not bridge and self.started_by_us:
                    start_bridge()  # it restarted itself for an update; bring it back
                if not game and self.game_was_up:
                    if load_cfg().get("stop_with_game", True) is not False:
                        for p in procs(("spotifycarbridge",)):
                            try:
                                p.terminate()
                            except psutil.Error:
                                pass
                        log("BeamNG closed: bridge stopped")
                    self.started_by_us = False
                self.game_was_up = game
                title, playing = bridge_status() if bridge else (None, False)
                self.status = {"game": game, "bridge": bridge, "title": title, "playing": playing}
            except Exception as e:
                log("error: %s" % e)
            time.sleep(3)

    def tick(self):
        try:
            while True:
                it = self.q.get_nowait()
                if it == "show":
                    self.show()
                elif it == "launch":
                    self.launch()
                elif it == "quit":
                    self.quit()
                elif it[0] == "devices":
                    self.cb["values"] = it[1]
                    if it[2]:
                        self.msg("Your game plays on: %s (do not pick that one)" % it[2])
                elif it[0] == "msg":
                    self.msg(it[1])
        except queue.Empty:
            pass
        s = self.status
        self.v_game.set("BeamNG:   " + ("running" if s["game"] else "not running"))
        self.v_bridge.set("Bridge:     " + ("running" if s["bridge"] else
                          ("waiting for BeamNG" if load_cfg().get("stop_with_game", True) is not False else "stopped")))
        if s["bridge"]:
            self.v_song.set("Spotify:   " + (("playing: " if s["playing"] else "paused: ") + s["title"]
                                              if s["title"] else "not detected"))
        else:
            self.v_song.set("Spotify:   -")
        self.root.after(700, self.tick)


def main():
    minimized = "--minimized" in sys.argv
    lock = socket.socket()
    try:
        lock.bind(("127.0.0.1", LOCK_PORT))
        lock.listen(2)
    except OSError:
        # already running: ask it to show its window, then leave
        try:
            with socket.create_connection(("127.0.0.1", LOCK_PORT), timeout=1) as s:
                s.sendall(b"show\n")
        except OSError:
            pass
        return
    app = App(minimized)
    app.lock = lock

    def listen():
        while True:
            try:
                c, _ = lock.accept()
                c.close()
                app.q.put("show")
            except OSError:
                return
    threading.Thread(target=listen, daemon=True).start()
    log("launcher started")
    app.root.mainloop()


if __name__ == "__main__":
    main()
