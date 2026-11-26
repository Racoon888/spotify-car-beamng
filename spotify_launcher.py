"""
Spotify Car - the app. A window (and tray icon) that:
  * starts the bridge when BeamNG.drive opens and stops it when it closes,
  * launches BeamNG through Steam,
  * shows game / bridge / now-playing status live,
  * lets you pick the audio device and the options,
  * installs / repairs the mod and checks for updates.
Starts with Windows (minimised to the tray) if you leave that option on.
"""
import json
import os
import queue
import random
import shutil
import socket
import subprocess
import sys
import threading
import time
import tkinter as tk
import winreg
from tkinter import messagebox

import customtkinter as ctk
import psutil

try:
    import pystray
except Exception:  # tray is optional
    pystray = None
from PIL import Image, ImageDraw

APP = "Spotify Car"
APP_VERSION = "1.4.1"
DATA_DIR = os.path.join(os.environ.get("APPDATA", os.path.expanduser("~")), "SpotifyCar")
CONFIG = os.path.join(DATA_DIR, "config.json")
LOGFILE = os.path.join(DATA_DIR, "launcher.log")
HERE = os.path.dirname(sys.executable if getattr(sys, "frozen", False) else os.path.abspath(__file__))
RES = getattr(sys, "_MEIPASS", HERE)
BRIDGE = os.path.join(HERE, "SpotifyCarBridge.exe")
CLI = os.path.join(HERE, "SpotifyCarSetup.exe")  # console build: used for --list / --check-update
MODZIP = os.path.join(HERE, "spotify_car.zip")
GAMES = ("beamng.drive", "beamng.tech")
LOCK_PORT = 8497
RUN_KEY = r"Software\Microsoft\Windows\CurrentVersion\Run"
NOWIN = 0x08000000

# palette
BG, CARD, EDGE = "#0d0f14", "#161a22", "#232836"
TXT, MUTED = "#e9ecf3", "#8a93a8"
ACC, ACC_HI = "#2ee59d", "#5df0b8"
WARN, OFF, BAD = "#f5a524", "#4a5164", "#ff5d6c"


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


def stop_bridge():
    """Ask the bridge to quit (it restores Spotify's volume); force it if it does not."""
    try:
        with socket.create_connection(("127.0.0.1", 8498), timeout=2) as s:
            s.sendall(b"quit\n")
    except OSError:
        pass
    for _ in range(30):
        if not procs(("spotifycarbridge",)):
            return
        time.sleep(0.1)
    for p in procs(("spotifycarbridge",)):
        try:
            p.terminate()
        except psutil.Error:
            pass
    if os.path.exists(CLI):
        run_hidden([CLI, "--restore-volume"], 20)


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
    """(title, playing) from the bridge's control port, or (None, False)."""
    try:
        with socket.create_connection(("127.0.0.1", 8498), timeout=1) as s:
            s.settimeout(2)
            t = json.loads(s.recv(1024).decode("utf8", "ignore").split("\n")[0])
            return t.get("title") or "", bool(t.get("playing"))
    except Exception:
        return None, False


def make_icon(size):
    s = size * 4
    im = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    d.ellipse((s * .03, s * .03, s * .97, s * .97), fill=(46, 229, 157, 255))
    for i, h in enumerate((.26, .46, .34)):
        x = s * (.27 + i * .17)
        d.rounded_rectangle((x, s * .69 - s * h, x + s * .11, s * .69), radius=s * .04, fill=(13, 15, 20, 255))
    return im.resize((size, size), Image.LANCZOS)


# ---------------------------------------------------------------- widgets
class Dot(tk.Canvas):
    def __init__(self, master, **kw):
        super().__init__(master, width=14, height=14, bg=CARD, highlightthickness=0, **kw)
        self.o = self.create_oval(3, 3, 11, 11, fill=OFF, outline="")

    def set(self, color):
        self.itemconfig(self.o, fill=color)


class Eq(tk.Canvas):
    """Little equaliser that dances while music plays."""
    N, W, GAP, H = 7, 5, 4, 34

    def __init__(self, master):
        w = self.N * self.W + (self.N - 1) * self.GAP
        super().__init__(master, width=w, height=self.H, bg=CARD, highlightthickness=0)
        self.bars = [self.create_rectangle(0, 0, 0, 0, fill=ACC, outline="") for _ in range(self.N)]
        self.h = [4.0] * self.N
        self.active = False
        self.step()

    def step(self):
        for i, b in enumerate(self.bars):
            target = random.uniform(6, self.H) if self.active else (8, 14, 10, 18, 10, 14, 8)[i]
            self.h[i] += (target - self.h[i]) * (0.45 if self.active else 0.25)
            x = i * (self.W + self.GAP)
            self.coords(b, x, self.H - self.h[i], x + self.W, self.H)
            self.itemconfig(b, fill=ACC if self.active else OFF)
        self.after(110, self.step)


def card(master, **kw):
    return ctk.CTkFrame(master, fg_color=CARD, corner_radius=14, border_width=1, border_color=EDGE, **kw)


# ---------------------------------------------------------------- app
class App:
    def __init__(self, minimized):
        ctk.set_appearance_mode("dark")
        self.q = queue.Queue()
        self.root = ctk.CTk(fg_color=BG)
        self.root.title(APP)
        # Fit the screen: never taller than the work area; content scrolls if needed.
        sh = self.root.winfo_screenheight()
        h = max(420, min(760, sh - 120))
        self.root.geometry("540x%d" % h)
        self.root.minsize(540, 420)
        self.root.resizable(False, True)
        self.root.protocol("WM_DELETE_WINDOW", self.hide)
        ico = os.path.join(RES, "app.ico")
        if os.path.exists(ico):
            self.root.after(250, lambda: self.root.iconbitmap(ico))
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
        r = ctk.CTkScrollableFrame(self.root, fg_color=BG, scrollbar_button_color=EDGE,
                                   scrollbar_button_hover_color=OFF)
        r.pack(fill="both", expand=True)
        W = {"padx": 20}
        head = ctk.CTkFrame(r, fg_color="transparent")
        head.pack(fill="x", padx=20, pady=(20, 6))
        self.logo = ctk.CTkImage(make_icon(96), size=(44, 44))
        ctk.CTkLabel(head, image=self.logo, text="").pack(side="left")
        tbox = ctk.CTkFrame(head, fg_color="transparent")
        tbox.pack(side="left", padx=12)
        ctk.CTkLabel(tbox, text=APP, font=("Segoe UI Semibold", 22), text_color=TXT).pack(anchor="w")
        ctk.CTkLabel(tbox, text="Your music, in your car's speakers", font=("Segoe UI", 12),
                     text_color=MUTED).pack(anchor="w")
        ctk.CTkLabel(head, text="v" + APP_VERSION, font=("Segoe UI", 11), text_color=MUTED,
                     fg_color=CARD, corner_radius=8, width=54, height=24).pack(side="right")

        # now playing
        np = card(r)
        np.pack(fill="x", pady=(10, 8), **W)
        top = ctk.CTkFrame(np, fg_color="transparent")
        top.pack(fill="x", padx=18, pady=(16, 4))
        self.eq = Eq(top)
        self.eq.pack(side="left")
        self.v_state = ctk.CTkLabel(top, text="NOT CONNECTED", font=("Segoe UI Semibold", 11),
                                    text_color=MUTED)
        self.v_state.pack(side="left", padx=12)
        self.v_song = ctk.CTkLabel(np, text="Waiting for BeamNG", font=("Segoe UI Semibold", 18),
                                   text_color=TXT, anchor="w", justify="left", wraplength=420)
        self.v_song.pack(fill="x", padx=18, pady=(2, 16))

        # status row
        st = card(r)
        st.pack(fill="x", pady=8, **W)
        self.dots = {}
        self.vals = {}
        for key, name in (("game", "BeamNG"), ("bridge", "Bridge"), ("spotify", "Spotify")):
            f = ctk.CTkFrame(st, fg_color="transparent")
            f.pack(side="left", expand=True, pady=12)
            line = ctk.CTkFrame(f, fg_color="transparent")
            line.pack()
            d = Dot(line)
            d.pack(side="left", padx=(0, 6))
            ctk.CTkLabel(line, text=name, font=("Segoe UI Semibold", 13), text_color=TXT).pack(side="left")
            v = ctk.CTkLabel(f, text="-", font=("Segoe UI", 11), text_color=MUTED)
            v.pack()
            self.dots[key], self.vals[key] = d, v

        # setup + launch
        btns = ctk.CTkFrame(r, fg_color="transparent")
        btns.pack(fill="x", pady=(8, 8), **W)
        self.b_setup = ctk.CTkButton(btns, text="Setup", width=130, height=48, corner_radius=12,
                                     font=("Segoe UI Semibold", 15), fg_color="#252b3c", hover_color="#2e3548",
                                     text_color=TXT, border_width=1, border_color=ACC, command=self.setup)
        self.b_setup.pack(side="left")
        ctk.CTkButton(btns, text="Launch BeamNG", height=48, corner_radius=12, font=("Segoe UI Semibold", 15),
                      fg_color=ACC, hover_color=ACC_HI, text_color="#06120d",
                      command=self.launch).pack(side="left", fill="x", expand=True, padx=(10, 0))

        # device
        dv = card(r)
        dv.pack(fill="x", pady=8, **W)
        ctk.CTkLabel(dv, text="How Spotify gets into the game", font=("Segoe UI Semibold", 13),
                     text_color=TXT).pack(anchor="w", padx=18, pady=(14, 0))
        cfg0 = load_cfg()
        self.o_direct = ctk.BooleanVar(value=(sys.getwindowsversion().build >= 19041) and cfg0.get("capture", "app") == "app")
        self.o_quiet = ctk.BooleanVar(value=cfg0.get("quiet_spotify", True) is not False)
        sw = dict(progress_color=ACC, button_color="#cfd5e3", button_hover_color="#ffffff", fg_color=OFF,
                  font=("Segoe UI", 12), text_color=TXT)
        ctk.CTkSwitch(dv, text="Capture Spotify directly (no virtual cable needed)", variable=self.o_direct,
                      command=lambda: save_cfg(capture="app" if self.o_direct.get() else "device"),
                      state="normal" if (sys.getwindowsversion().build >= 19041) else "disabled", **sw).pack(anchor="w", padx=18, pady=(10, 2))
        ctk.CTkSwitch(dv, text="Keep Spotify off my speakers while BeamNG runs", variable=self.o_quiet,
                      command=lambda: save_cfg(quiet_spotify=self.o_quiet.get()), **sw).pack(anchor="w", padx=18, pady=(6, 4))
        self.v_hint = ctk.CTkLabel(dv, text="Fallback device (only used when direct capture is off):",
                                   font=("Segoe UI", 11), text_color=MUTED, anchor="w", wraplength=420, justify="left")
        self.v_hint.pack(fill="x", padx=18)
        row = ctk.CTkFrame(dv, fg_color="transparent")
        row.pack(fill="x", padx=18, pady=(8, 16))
        self.v_dev = ctk.StringVar(value=load_cfg().get("device") or "Loading...")
        self.dd = ctk.CTkOptionMenu(row, variable=self.v_dev, values=[self.v_dev.get()], height=34,
                                    corner_radius=9, fg_color="#1d2230", button_color="#252b3c",
                                    button_hover_color="#2e3548", dropdown_fg_color="#1d2230",
                                    dropdown_hover_color="#2e3548", text_color=TXT, font=("Segoe UI", 12),
                                    dropdown_font=("Segoe UI", 12), command=lambda _v: self.save_device())
        self.dd.pack(side="left", fill="x", expand=True)
        ctk.CTkButton(row, text="Refresh", width=76, height=34, corner_radius=9, fg_color="#252b3c",
                      hover_color="#2e3548", text_color=TXT, command=self.refresh_devices).pack(side="left", padx=(8, 0))

        # options
        op = card(r)
        op.pack(fill="x", pady=8, **W)
        cfg = load_cfg()
        self.o_auto = ctk.BooleanVar(value=autostart_get())
        self.o_stop = ctk.BooleanVar(value=cfg.get("stop_with_game", True) is not False)
        self.o_upd = ctk.BooleanVar(value=cfg.get("auto_update", True) is not False)
        for i, (txt, var, cmd) in enumerate((
                ("Start with Windows (in the tray)", self.o_auto, lambda: autostart_set(self.o_auto.get())),
                ("Stop the bridge when BeamNG closes", self.o_stop, lambda: save_cfg(stop_with_game=self.o_stop.get())),
                ("Download updates automatically", self.o_upd, lambda: save_cfg(auto_update=self.o_upd.get())))):
            ctk.CTkSwitch(op, text=txt, variable=var, command=cmd, progress_color=ACC, button_color="#cfd5e3",
                          button_hover_color="#ffffff", fg_color=OFF, font=("Segoe UI", 12),
                          text_color=TXT).pack(anchor="w", padx=18, pady=(14 if i == 0 else 6, 14 if i == 2 else 0))

        # actions
        act = ctk.CTkFrame(r, fg_color="transparent")
        act.pack(fill="x", pady=(8, 0), **W)
        for txt, cmd in (("Check for updates", self.check_updates), ("Install / repair mod", self.install_mod),
                         ("Open log", self.open_log)):
            ctk.CTkButton(act, text=txt, height=34, corner_radius=9, fg_color="transparent", border_width=1,
                          border_color=EDGE, hover_color=CARD, text_color=TXT, font=("Segoe UI", 12),
                          command=cmd).pack(side="left", expand=True, fill="x", padx=3)

        self.v_msg = ctk.CTkLabel(r, text="", font=("Segoe UI", 11), text_color=MUTED, wraplength=450,
                                  justify="left", anchor="w")
        self.v_msg.pack(fill="x", padx=22, pady=(10, 0))

    def msg(self, text, bad=False):
        self.v_msg.configure(text=text, text_color=BAD if bad else MUTED)

    # ---- tray
    def make_tray(self):
        menu = pystray.Menu(
            pystray.MenuItem("Open", lambda: self.q.put("show"), default=True),
            pystray.MenuItem("Launch BeamNG", lambda: self.q.put("launch")),
            pystray.MenuItem("Quit", lambda: self.q.put("quit")))
        self.icon = pystray.Icon("spotifycar", make_icon(64), APP, menu)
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
            self.msg("Could not start Steam: %s" % e, True)

    def open_log(self):
        p = os.path.join(DATA_DIR, "bridge.log")
        if os.path.exists(p):
            os.startfile(p)
        else:
            self.msg("No log yet. It appears after the bridge has run once.")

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
        self.msg("Saved. Now set Spotify's output to it: Windows Settings > Sound > Volume mixer.")

    def install_mod(self):
        d = mods_dir()
        if not d or not os.path.exists(MODZIP):
            self.msg("Could not find the BeamNG user folder or the mod file. Start BeamNG once and retry.", True)
            return
        try:
            os.makedirs(d, exist_ok=True)
            shutil.copyfile(MODZIP, os.path.join(d, "spotify_car.zip"))
            self.msg("Mod installed. Restart BeamNG if it was open.")
        except OSError as e:
            self.msg("Could not copy the mod (close BeamNG and retry): %s" % e, True)

    def check_updates(self):
        self.msg("Checking for updates...")

        def work():
            out = run_hidden([CLI, "--check-update"], 120).strip().splitlines()
            last = out[-1] if out else "ERROR no answer"
            if last.startswith("UPDATE"):
                self.q.put(("msg", "Update %s downloaded. It installs the next time the bridge starts "
                                   "(next BeamNG launch)." % last.split()[1], False))
            elif last.startswith("UPTODATE"):
                self.q.put(("msg", "You are up to date (%s)." % last.split()[1], False))
            else:
                self.q.put(("msg", "Update check failed: %s" % last, True))
        threading.Thread(target=work, daemon=True).start()

    # ---- one-click setup
    def setup(self):
        ok = messagebox.askyesno(
            "Spotify Car setup",
            "Setup will:\n\n"
            "1. Install the Spotify Car mod into BeamNG.\n"
            "On Windows 10 (2004+) / 11 that is all: Spotify is captured directly.\n"
            "Only on older Windows:\n"
            "2. Find a virtual audio cable. If there is none, download VB-Cable (free, by VB-Audio) "
            "from vb-audio.com and install it. Windows will ask for admin permission.\n"
            "3. Save that device for the bridge and turn on start-with-Windows.\n"
            "4. Open the Windows sound page so you can point Spotify at the cable.\n\n"
            "Continue?")
        if not ok:
            return
        self.b_setup.configure(state="disabled", text="Working...")
        threading.Thread(target=self._setup_work, daemon=True).start()

    def _devices(self):
        try:
            return json.loads(run_hidden([CLI, "--list-ids"]).strip().splitlines()[-1])
        except Exception:
            return {"default": None, "devices": []}

    def _virtual(self, info):
        prefs = ("cable input", "vb-audio", "voicemeeter input", "steam streaming microphone",
                 "steam streaming speakers", "virtual")
        names = [d["name"] for d in info["devices"] if d["name"] != info.get("default")]
        for p in prefs:
            for n in names:
                if p in n.lower():
                    return n
        return None

    def _install_vbcable(self):
        say = lambda m: self.q.put(("msg", m, False))
        tmp = os.path.join(os.environ.get("TEMP", DATA_DIR), "SpotifyCar_vbcable")
        shutil.rmtree(tmp, ignore_errors=True)
        os.makedirs(tmp)
        zp = os.path.join(tmp, "pack.zip")
        say("Downloading VB-Cable from vb-audio.com...")
        import urllib.request
        import zipfile
        req = urllib.request.Request("https://download.vb-audio.com/Download_CABLE/VBCABLE_Driver_Pack43.zip",
                                     headers={"User-Agent": "SpotifyCar-setup"})
        with urllib.request.urlopen(req, timeout=60) as r, open(zp, "wb") as f:
            f.write(r.read(20 * 1024 * 1024))
        with zipfile.ZipFile(zp) as z:
            z.extractall(os.path.join(tmp, "x"))
        exe = os.path.join(tmp, "x", "VBCABLE_Setup_x64.exe")
        # Only run it if Windows says the file is signed by VB-Audio's author and unmodified.
        sig = run_hidden(["powershell", "-NoProfile", "-Command",
                          "$s=Get-AuthenticodeSignature '%s'; \"$($s.Status)|$($s.SignerCertificate.Subject)\"" % exe])
        if not sig.startswith("Valid|") or "Vincent Burel" not in sig:
            raise RuntimeError("VB-Cable installer signature check failed (%s)" % sig.strip())
        say("Installing VB-Cable. Accept the Windows permission prompt...")
        run_hidden(["powershell", "-NoProfile", "-Command",
                    "Start-Process -FilePath '%s' -ArgumentList '-i','-h' -Verb RunAs -Wait" % exe], 300)
        shutil.rmtree(tmp, ignore_errors=True)

    def _setup_work(self):
        say = lambda m, bad=False: self.q.put(("msg", m, bad))
        try:
            # 1. mod
            d = mods_dir()
            if d and os.path.exists(MODZIP):
                os.makedirs(d, exist_ok=True)
                try:
                    shutil.copyfile(MODZIP, os.path.join(d, "spotify_car.zip"))
                except OSError:
                    pass  # in use by a running game: it is already installed
            # 2. direct capture needs nothing else
            if sys.getwindowsversion().build >= 19041:
                save_cfg(capture="app", quiet_spotify=True, stop_with_game=True)
                autostart_set(True)
                self.q.put(("setdev", load_cfg().get("device", "")))
                say("Done. Spotify is captured directly: no cable or routing needed. "
                    "Press Launch BeamNG and play something in Spotify.")
                return
            # older Windows: virtual device
            say("Looking for a virtual audio cable...")
            dev = self._virtual(self._devices())
            if not dev:
                self._install_vbcable()
                for _ in range(10):
                    time.sleep(2)
                    dev = self._virtual(self._devices())
                    if dev:
                        break
            if not dev:
                say("VB-Cable was installed but Windows has not shown it yet. Restart Windows, "
                    "then press Setup again.", True)
                return
            # 3. config
            save_cfg(device=dev, stop_with_game=True)
            autostart_set(True)
            self.q.put(("setdev", dev))
            # 4. Spotify output (Windows has no public API for this; open the page)
            os.startfile("ms-settings:apps-volume")
            say("Done. In the Windows page that just opened, set Spotify's Output to \"%s\". "
                "Then press Launch BeamNG." % dev)
        except Exception as e:
            say("Setup stopped: %s" % e, True)
        finally:
            self.q.put(("setup_done",))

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
                        stop_bridge()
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
                    names = it[1] or ["No other output device found"]
                    self.dd.configure(values=names)
                    cur = load_cfg().get("device", "")
                    match = next((n for n in names if cur and cur.lower() in n.lower()), None)
                    self.v_dev.set(match or "Choose a device")
                    if it[2]:
                        self.v_hint.configure(text="Your game plays on %s. Pick a different output." % it[2])
                elif it[0] == "msg":
                    self.msg(it[1], it[2])
                elif it[0] == "setdev":
                    self.v_dev.set(it[1])
                    self.o_auto.set(True)
                    self.o_stop.set(True)
                    self.refresh_devices()
                elif it[0] == "setup_done":
                    self.b_setup.configure(state="normal", text="Setup")
        except queue.Empty:
            pass
        s = self.status
        stop = load_cfg().get("stop_with_game", True) is not False
        self.dots["game"].set(ACC if s["game"] else OFF)
        self.vals["game"].configure(text="running" if s["game"] else "not running")
        self.dots["bridge"].set(ACC if s["bridge"] else (WARN if stop else OFF))
        self.vals["bridge"].configure(text="running" if s["bridge"] else ("waits for BeamNG" if stop else "stopped"))
        if s["bridge"] and s["title"] is not None:
            sp_on = " - " in s["title"] or s["title"].lower().startswith("spotify")
            self.dots["spotify"].set(ACC if s["playing"] else (WARN if sp_on else BAD))
            self.vals["spotify"].configure(text="playing" if s["playing"] else ("paused" if sp_on else "not open"))
        else:
            self.dots["spotify"].set(OFF)
            self.vals["spotify"].configure(text="-")
        if s["bridge"] and s["playing"]:
            self.eq.active = True
            self.v_state.configure(text="NOW PLAYING", text_color=ACC)
            self.v_song.configure(text=s["title"])
        elif s["bridge"] and s["title"] is not None:
            self.eq.active = False
            self.v_state.configure(text="PAUSED", text_color=WARN)
            self.v_song.configure(text=s["title"] or "Spotify is not open")
        else:
            self.eq.active = False
            self.v_state.configure(text="NOT CONNECTED", text_color=MUTED)
            self.v_song.configure(text="Open BeamNG to start the bridge" if not s["game"] else "Starting the bridge...")
        self.root.after(700, self.tick)


def main():
    minimized = "--minimized" in sys.argv
    lock = socket.socket()
    try:
        lock.bind(("127.0.0.1", LOCK_PORT))
        lock.listen(2)
    except OSError:
        try:  # already running: ask it to show its window
            with socket.create_connection(("127.0.0.1", LOCK_PORT), timeout=1) as s:
                s.sendall(b"show\n")
        except OSError:
            pass
        return
    app = App(minimized)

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
