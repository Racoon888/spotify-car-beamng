SPOTIFY CAR  -  play your PC's Spotify through your BeamNG.drive car speakers
=============================================================================

What it is
  A BeamNG.drive mod plus a small background program ("the bridge"). The
  bridge records the audio of one Windows output device and hands it to the
  mod, which plays it from the car: cabin reflections, 50 radios, 50 speaker
  sets, speed-sensitive volume, open windows, ignition pause/resume.
  It is controlled only with keys. No HUD.

  Everything runs on your own PC (127.0.0.1). Nothing is uploaded anywhere.
  It does not log in to Spotify, does not use the Spotify API, and does not
  copy or download music: it records what your own Spotify app is already
  playing on your own computer, for your own listening.

Requirements
  - Windows 10 / 11, BeamNG.drive
  - The Spotify desktop app (Windows)
  - Windows 10 version 2004 or newer: nothing else. Spotify is captured directly.
  - Older Windows only: a SECOND audio output besides the one the game uses. Any of:
      * Steam Streaming Microphone  (appears if Steam is installed)
      * VB-Cable (free, vb-audio.com/Cable)
      * a second sound card / headset / HDMI output
    Spotify plays to that second output; the game plays to your normal one.

Install (about a minute)
  1. Unzip this folder anywhere.
  2. Double-click Install.bat
  3. When asked, type the number of the second output device.
  4. Windows Settings > System > Sound > Volume mixer: set Spotify's
     Output to that same device.
  5. Start BeamNG, spawn a car, press Shift+I.

  Open the Spotify Car app (Start Menu / Desktop shortcut) any time: it launches BeamNG, shows
  game / bridge / now-playing status, lets you change the audio device and options, and
  installs or repairs the mod. It also sits in the tray, starts with Windows, starts the
  bridge when BeamNG opens and stops it when BeamNG closes.

Controls (change them in BeamNG: Options > Controls > Gameplay)
  Shift+I   mod on / off            Shift+G   play / pause
  Shift+U   next track              Shift+Y   previous track
  Shift+0   volume up               Shift+9   volume down
  Shift+O   next radio              Shift+K   previous radio
  Shift+P   next speakers           Shift+L   previous speakers
  Shift+W   windows closed / open   Shift+E   pause when the car is off
  Shift+B   bass shake off/light/medium/heavy   Shift+R   cabin simulation on/off

  The music belongs to the car you last drove, and each car remembers its own
  radio and speakers.

Troubleshooting
  No sound:
    - Is Spotify's output set to the second device? (step 4)
    - The second device must NOT be your default output.
    - The first sound can take a click or key press inside the game window
      (a browser rule inside BeamNG). Press any key once.
  Check the log:  %APPDATA%\SpotifyCar\bridge.log
  Change device:  run  %LOCALAPPDATA%\SpotifyCar\SpotifyCarSetup.exe
  Antivirus warning: the program is a Python script packed with PyInstaller
    and is not code-signed, so some scanners complain. The full source is in
    the "source" folder; you can run it with Python instead.

Updates
  The bridge can update itself. If the publisher gave you an update address, put it
  in %APPDATA%\SpotifyCar\config.json as  "update_url": "https://.../version.json".
  It downloads in the background, checks a SHA-256, and installs the next time the bridge
  starts. Set "auto_update": false to turn it off.

Uninstall
  Double-click Uninstall.bat (removes the mod, the bridge, autostart and
  settings).

Not affiliated with Spotify AB, BeamNG GmbH or any other company. "Spotify"
is a trademark of Spotify AB, "BeamNG.drive" of BeamNG GmbH. Use at your own
risk. See LICENSE.txt and THIRD_PARTY_NOTICES.txt.



