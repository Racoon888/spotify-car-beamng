# Spotify Car for BeamNG.drive

Play your PC's Spotify through your BeamNG.drive car speakers, controlled only with keys (no HUD).
A BeamNG mod plus a small background program ("the bridge") that records one Windows output
device and streams it to the game on 127.0.0.1. Nothing leaves your PC; no Spotify login or API.

Features: cabin acoustics (Resonance Audio), 50 radios, 50 speaker sets, speed-sensitive volume,
open windows, ignition pause/resume, bass shake, per-car memory, auto-start bridge, self-updater.

## Install (users)
Download **SpotifyCar-1.0.zip** from [Releases](../../releases/latest), unzip, run `Install.bat`.
Needs Windows 10/11, the Spotify desktop app, and a second audio output (VB-Cable, Steam Streaming
Microphone, or another device). Controls and troubleshooting are in the README.txt inside the zip.

## Layout
- `mod/` - the BeamNG mod (Lua extension, input actions, audio data, bundled Resonance Audio)
- `spotify_bridge.py` - the bridge (numpy, SoundCard, psutil, lameenc); also the updater
- `installer/` - Install/Uninstall scripts
- `build_update.ps1` - builds the exes and an update package + `version.json`

## Updates
The bridge reads `releases/latest/download/version.json` (`{version,url,sha256,notes}`), downloads
the package, verifies SHA-256 and installs on next start. To ship a version: zip `mod/` as
`release\SpotifyCar\spotify_car.zip`, run `build_update.ps1 -Version X -BaseUrl
https://github.com/Racoon888/spotify-car-beamng/releases/download/vX`, and attach the two files
from `updates\` (and the full installer zip) to a new release.

## Notes
Unsigned exes can trigger antivirus warnings; you can run the bridge from source instead.
Not affiliated with Spotify AB or BeamNG GmbH. MIT licensed, see LICENSE and THIRD_PARTY_NOTICES.txt.
