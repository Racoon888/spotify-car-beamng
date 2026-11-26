# Builds an update package + version.json for the updater.
#   .\build_update.ps1 -Version 1.0.1 -BaseUrl https://example.com/spotifycar [-Notes "what changed"]
# Upload both output files (in .\updates\) to BaseUrl. Users' bridges fetch
# BaseUrl/version.json (set "update_url" in their config.json, or put it in
# DEFAULT_UPDATE_URL in spotify_bridge.py before building).
param([Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)][string]$BaseUrl, [string]$Notes = '')
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$py = 'C:\Users\Racoon\.agent-reach-venv\Scripts\python.exe'

# 1. stamp version, rebuild the exes
$lsrc = Join-Path $root 'spotify_launcher.py'
(Get-Content $lsrc -Raw) -replace 'APP_VERSION = "[^"]*"', "APP_VERSION = `"$Version`"" | Set-Content $lsrc -Encoding utf8 -NoNewline
$src = Join-Path $root 'spotify_bridge.py'
(Get-Content $src -Raw) -replace 'VERSION = "[^"]*"', "VERSION = `"$Version`"" | Set-Content $src -Encoding utf8 -NoNewline
Push-Location (Join-Path $root 'build_tmp')
$ErrorActionPreference = 'Continue'   # PyInstaller logs to stderr; judge by exit code instead
& $py -m PyInstaller --noconfirm --onefile --noconsole --name SpotifyCarBridge --collect-all soundcard --hidden-import proc_capture --collect-submodules pycaw --collect-submodules comtypes --distpath ..\dist --workpath wk1 --specpath . ..\spotify_bridge.py *> $null
if ($LASTEXITCODE -ne 0) { throw 'bridge build failed' }
& $py -m PyInstaller --noconfirm --onefile --console   --name SpotifyCarSetup  --collect-all soundcard --hidden-import proc_capture --collect-submodules pycaw --collect-submodules comtypes --distpath ..\dist --workpath wk2 --specpath . ..\spotify_bridge.py *> $null
if ($LASTEXITCODE -ne 0) { throw 'setup build failed' }
& $py -m PyInstaller --noconfirm --onefile --noconsole --name SpotifyCarLauncher --icon ..\app.ico --hidden-import pystray._win32 --collect-all customtkinter --add-data "..\app.ico;." --distpath ..\dist --workpath wk3 --specpath . ..\spotify_launcher.py *> $null
if ($LASTEXITCODE -ne 0) { throw 'launcher build failed' }
$ErrorActionPreference = 'Stop'
Pop-Location

# 2. package
$out = Join-Path $root 'updates'; New-Item -ItemType Directory -Force $out | Out-Null
$stage = Join-Path $out 'stage'; Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory $stage | Out-Null
Copy-Item (Join-Path $root 'dist\*.exe') $stage
Copy-Item (Join-Path $root 'release\SpotifyCar\spotify_car.zip') $stage
$zip = Join-Path $out "SpotifyCar-update-$Version.zip"
Remove-Item $zip -ErrorAction SilentlyContinue
Compress-Archive -Path "$stage\*" -DestinationPath $zip
Remove-Item $stage -Recurse -Force

# 3. manifest
$hash = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLower()
@{ version = $Version; url = ($BaseUrl.TrimEnd('/') + "/SpotifyCar-update-$Version.zip"); sha256 = $hash; notes = $Notes } |
    ConvertTo-Json | Set-Content (Join-Path $out 'version.json') -Encoding ascii
Write-Host "Built $zip"
Write-Host "sha256 $hash"
