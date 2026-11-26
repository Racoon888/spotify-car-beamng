$ErrorActionPreference = 'SilentlyContinue'
$dest = Join-Path $env:LOCALAPPDATA 'SpotifyCar'
$run  = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'

Get-Process SpotifyCarBridge | Stop-Process -Force
Remove-ItemProperty -Path $run -Name 'SpotifyCarBridge'
Remove-Item $dest -Recurse -Force
Remove-Item (Join-Path $env:APPDATA 'SpotifyCar') -Recurse -Force
Get-ChildItem (Join-Path $env:LOCALAPPDATA 'BeamNG\BeamNG.drive') -Recurse -Filter 'spotify_car.zip' -Depth 3 |
    Where-Object { $_.DirectoryName -like '*\mods' } | Remove-Item -Force
Remove-Item (Join-Path $env:LOCALAPPDATA 'BeamNG\BeamNG.drive\current\settings\spotifyCar.json') -Force

Write-Host 'Spotify Car removed (mod, bridge, autostart, settings).' -ForegroundColor Green
Read-Host 'Press Enter to close'
