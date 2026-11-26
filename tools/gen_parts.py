"""
Generates the Spotify Car parts from the installed game's vehicles.

For every car it clones:
  * each door panel (or, if a car has no separate panels, each door) into a
    "(speaker mount)" variant with an extra slot  spotifycar_speaker_<FL|FR|RL|RR>,
  * each dashboard into a "(Spotify head unit)" variant with an extra slot
    spotifycar_radio.
The clones are identical to the originals apart from the extra slot, so they
look and behave the same. Shared parts (10 speaker types x 4 door positions and
50 radios) go to vehicles/common/spotifycar/.

  python gen_parts.py <game vehicles dir> <mod root> <audio_data.json>
"""
import copy
import json
import os
import re
import sys
import zipfile

sys.path.insert(0, os.path.dirname(__file__))
import jbeam

VEH, MOD, DATA = sys.argv[1], sys.argv[2], sys.argv[3]
POSITIONS = ("FL", "FR", "RL", "RR")
POS_NAMES = {"FL": "front left", "FR": "front right", "RL": "rear left", "RR": "rear right"}
DEFAULT_SPK = "coax65"
DEFAULT_RADIO = "stock"
SPK_PRICE = {"paper4": 40, "coax65": 90, "oval69": 120, "comp": 260, "ribbon": 420, "horn": 300,
             "subcombo": 380, "fullrange": 150, "factory": 30, "monitor": 600}

DOOR_RE = re.compile(r"(?:^|_)door_?(FL|FR|RL|RR|L|R)(?:_|$)", re.I)
PANEL_RE = re.compile(r"door_?panel|door_?card|doortrim|door_trim|interior_door", re.I)
PANEL_POS_RE = re.compile(r"(?:door_?panel|door_?card|doortrim|door_trim|interior_door)_?(FL|FR|RL|RR|L|R)(?:_|$)", re.I)
NOT_DOOR = re.compile(r"glass|detent|handle|mirror|latch|hinge|window|lock|seal|speaker|sticker|frame|strut|bar|panel|card|trim", re.I)
DASH_RE = re.compile(r"(?:^|_)dash(?:board)?(?:_[a-z0-9]+)?$", re.I)
NOT_DASH = re.compile(r"dashcam|dashpad|dash_trim|dashtrim|cluster|gauge|_dash_(?:light|cover)", re.I)
# Cars without a separate dashboard part have it inside "<car>_interior".
INTERIOR_RE = re.compile(r"(?:^|_)interior(?:_[a-z0-9]+)?$", re.I)
NOT_INTERIOR = re.compile(r"accessory|accessories|skin|light|trim", re.I)
SKIP_CARS = {"eu_trailers"}  # trailers: their "doors" are cargo doors


def norm_pos(p):
    p = p.upper()
    return {"L": "FL", "R": "FR"}.get(p, p)


def add_slot(part, stype, default, desc):
    """Add a child slot to a part in whatever slot format it uses."""
    if isinstance(part.get("slots2"), list) and part["slots2"]:
        hdr = part["slots2"][0]
        row = {"name": stype, "allowTypes": [stype], "denyTypes": [], "default": default, "description": desc}
        part["slots2"].append([row.get(h, "") for h in hdr])
        return
    slots = part.get("slots")
    if not isinstance(slots, list) or not slots or not isinstance(slots[0], list):
        part["slots"] = slots = [["type", "default", "description"]]
    hdr = slots[0]
    row = {"type": stype, "default": default, "description": desc}
    slots.append([row.get(h, "") for h in hdr])


def rename(part, suffix):
    info = part.setdefault("information", {})
    info["name"] = (info.get("name") or "Part") + suffix
    return part


def scan_car(zpath):
    """{part name: (part dict, slotType)} for every jbeam part of one vehicle zip."""
    parts = {}
    car = os.path.splitext(os.path.basename(zpath))[0]
    with zipfile.ZipFile(zpath) as z:
        for n in z.namelist():
            # only this car's own folder (common parts are handled separately)
            if not n.endswith(".jbeam") or not n.lower().startswith("vehicles/%s/" % car.lower()):
                continue
            try:
                data = jbeam.loads(z.read(n).decode("utf8", "ignore"))
            except Exception:
                continue
            if not isinstance(data, dict):
                continue
            for pname, part in data.items():
                if isinstance(part, dict) and isinstance(part.get("slotType"), str):
                    parts[pname] = part
    return car, parts


def has_gps_slot(parts):
    for part in parts.values():
        for key in ("slots", "slots2"):
            rows = part.get(key)
            if isinstance(rows, list) and len(rows) > 1 and isinstance(rows[0], list):
                hdr = rows[0]
                for r in rows[1:]:
                    if not isinstance(r, list):
                        continue
                    row = dict(zip(hdr, r))
                    if row.get("type") == "gps" or row.get("name") == "gps" or "gps" in (row.get("allowTypes") or []):
                        return True
    return False


def build_car(car, parts):
    out = {}
    panels = {p: [] for p in POSITIONS}
    doors = {p: [] for p in POSITIONS}
    dashes = []
    interiors = []
    for name, part in parts.items():
        if INTERIOR_RE.search(part["slotType"]) and not NOT_INTERIOR.search(part["slotType"]) \
                and part["slotType"].lower().startswith(car.lower()):
            interiors.append(name)
        st = part["slotType"]
        if PANEL_RE.search(st):
            m = PANEL_POS_RE.search(st)
            if m:
                panels[norm_pos(m.group(1))].append(name)
            continue
        m = DOOR_RE.search(st)
        if m and not NOT_DOOR.search(st):
            doors[norm_pos(m.group(1))].append(name)
            continue
        if DASH_RE.search(st) and not NOT_DASH.search(st):
            dashes.append(name)
    if not dashes:
        dashes = interiors
    if has_gps_slot(parts):
        dashes = []  # the radio goes in the Navigation unit slot instead (shared parts)
    used = {}
    for pos in POSITIONS:
        src = panels[pos] or doors[pos]
        for name in src:
            c = rename(copy.deepcopy(parts[name]), " (speaker mount)")
            add_slot(c, "spotifycar_speaker_" + pos, "spotifycar_spk_%s_%s" % (pos, DEFAULT_SPK),
                     "Speaker, %s door" % POS_NAMES[pos])
            out[name + "_spc"] = c
            used[pos] = used.get(pos, 0) + 1
    for name in dashes:
        c = rename(copy.deepcopy(parts[name]), " (Spotify head unit)")
        add_slot(c, "spotifycar_radio", "spotifycar_radio_" + DEFAULT_RADIO, "Head unit (radio)")
        out[name + "_spc"] = c
    return out, used, len(dashes)


def shared_parts():
    d = json.load(open(DATA, encoding="utf8"))
    out = {}
    types = {}
    for s in d["speakers"]:
        t = s["id"].split("_")[0]
        types.setdefault(t, s["name"].split(" - ")[0])
    for pos in POSITIONS:
        for t, nm in types.items():
            out["spotifycar_spk_%s_%s" % (pos, t)] = {
                "information": {"authors": "Spotify Car", "name": "%s (%s door)" % (nm, POS_NAMES[pos]),
                                "value": SPK_PRICE.get(t, 100)},
                "slotType": "spotifycar_speaker_" + pos,
            }
    for r in d["radios"]:
        out["spotifycar_radio_" + r["id"]] = {
            "information": {"authors": "Spotify Car", "name": "Head unit: " + r["name"], "value": 150},
            "slotType": "spotifycar_radio",
        }
    # Navigation-unit versions: a copy of the game's own navigation unit (screen and
    # all) per radio, so the radio is picked in the car's "Navigation" slot.
    gps = common_gps()
    if gps:
        for r in d["radios"]:
            g = copy.deepcopy(gps)
            g["information"] = {"authors": "Spotify Car", "name": "Nav / head unit: " + r["name"],
                                "value": 150 + int(gps.get("information", {}).get("value", 0))}
            out["spotifycar_nav_" + r["id"]] = g
    return out


def common_gps():
    zp = os.path.join(VEH, "common.zip")
    if not os.path.exists(zp):
        return None
    with zipfile.ZipFile(zp) as z:
        for n in z.namelist():
            if n.lower().endswith("/gps.jbeam"):
                data = jbeam.loads(z.read(n).decode("utf8", "ignore"))
                p = data.get("gps")
                if isinstance(p, dict) and p.get("slotType") == "gps":
                    return p
    return None


def main():
    total = 0
    report = []
    for f in sorted(os.listdir(VEH)):
        if not f.endswith(".zip") or f.lower() == "common.zip" or f[:-4].lower() in SKIP_CARS:
            continue
        car, parts = scan_car(os.path.join(VEH, f))
        if not parts:
            continue
        out, used, nd = build_car(car, parts)
        if not out:
            report.append("%-16s nothing found" % car)
            continue
        dst = os.path.join(MOD, "vehicles", car)
        os.makedirs(dst, exist_ok=True)
        with open(os.path.join(dst, "spotifycar_%s.jbeam" % car), "w", encoding="utf8") as fh:
            json.dump(out, fh, separators=(",", ":"))
        total += len(out)
        report.append("%-16s doors %-28s dashes %d" % (car, json.dumps(used), nd))
    dst = os.path.join(MOD, "vehicles", "common", "spotifycar")
    os.makedirs(dst, exist_ok=True)
    sh = shared_parts()
    with open(os.path.join(dst, "spotifycar_parts.jbeam"), "w", encoding="utf8") as fh:
        json.dump(sh, fh, indent=1)
    print("\n".join(report))
    print("cloned parts: %d, shared parts: %d" % (total, len(sh)))


if __name__ == "__main__":
    main()
