$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$dest = Join-Path $env:LOCALAPPDATA 'SpotifyCar'
$run  = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'

Write-Host 'Spotify Car installer' -ForegroundColor Cyan
Write-Host ''

# 1. BeamNG mods folder
$mods = Join-Path $env:LOCALAPPDATA 'BeamNG\BeamNG.drive\current\mods'
if (-not (Test-Path $mods)) {
    $root = Join-Path $env:LOCALAPPDATA 'BeamNG\BeamNG.drive'
    $ver = $null
    if (Test-Path $root) {
        $ver = Get-ChildItem $root -Directory | Where-Object { $_.Name -match '^\d' } |
            Sort-Object { try { [version]$_.Name } catch { [version]'0.0' } } -Descending | Select-Object -First 1
    }
    if ($ver) { $mods = Join-Path $ver.FullName 'mods' }
}
if (-not (Test-Path (Split-Path $mods))) {
    Write-Host 'Could not find your BeamNG.drive user folder. Start the game once, then run this again.' -ForegroundColor Yellow
    Read-Host 'Press Enter to close'; exit 1
}
New-Item -ItemType Directory -Force $mods | Out-Null
Copy-Item (Join-Path $here 'spotify_car.zip') (Join-Path $mods 'spotify_car.zip') -Force
Write-Host "Mod installed:   $mods\spotify_car.zip"

# 2. Bridge program
Get-Process SpotifyCarBridge, SpotifyCarLauncher -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Milliseconds 500
New-Item -ItemType Directory -Force $dest | Out-Null
Copy-Item (Join-Path $here 'bridge\*.exe') $dest -Force
Write-Host "Bridge installed: $dest"

# 3. Start with Windows (current user only, no admin needed)
Copy-Item (Join-Path $here 'spotify_car.zip') (Join-Path $dest 'spotify_car.zip') -Force   # for "Install / repair mod"
Remove-ItemProperty -Path $run -Name 'SpotifyCarBridge' -ErrorAction SilentlyContinue   # older versions
Set-ItemProperty -Path $run -Name 'SpotifyCarLauncher' -Value ('"' + (Join-Path $dest 'SpotifyCarLauncher.exe') + '" --minimized')
Write-Host 'The Spotify Car app starts with Windows (tray) and starts the bridge whenever BeamNG opens.'

# Start Menu + Desktop shortcuts
$sh = New-Object -ComObject WScript.Shell
foreach ($dir in @([Environment]::GetFolderPath('Programs'), [Environment]::GetFolderPath('Desktop'))) {
    $lnk = $sh.CreateShortcut((Join-Path $dir 'Spotify Car.lnk'))
    $lnk.TargetPath = Join-Path $dest 'SpotifyCarLauncher.exe'
    $lnk.WorkingDirectory = $dest
    $lnk.Save()
}
Write-Host ''

# 4. Choose the output device
$cfg = Join-Path $env:APPDATA 'SpotifyCar\config.json'
if (-not (Test-Path $cfg)) {
    Write-Host 'Now choose the output device Spotify will play to.' -ForegroundColor Cyan
    & (Join-Path $dest 'SpotifyCarSetup.exe')
} else {
    Write-Host 'Keeping your saved device. To change it run SpotifyCarSetup from:'
    Write-Host "  $dest"
}

# 5. Start now (the launcher starts the bridge as soon as BeamNG is running)
Start-Process (Join-Path $dest 'SpotifyCarLauncher.exe')   # opens the app window
if (Get-Process 'BeamNG.drive*' -ErrorAction SilentlyContinue) { Start-Process (Join-Path $dest 'SpotifyCarBridge.exe') }
Write-Host ''
Write-Host 'Done. Start BeamNG, enable "Spotify Car" in the Repository/Mods list if it is not on,' -ForegroundColor Green
Write-Host 'then press Shift+I in game. Controls are listed in README.txt.' -ForegroundColor Green
Read-Host 'Press Enter to close'
