-- Spotify Car entry point. Runs when the game starts or the mod is activated.
local ok, err = pcall(function() extensions.load('spotifyCar') end)
if not ok then
  log('E', 'spotifyCar', 'failed to load: ' .. tostring(err))
  return
end
-- Without this the extension is dropped on the first level change.
if setExtensionUnloadMode then
  pcall(setExtensionUnloadMode, 'spotifyCar', 'manual')
end
log('I', 'spotifyCar', 'mod script executed')
