--[[----------------------------------------------------------------------------
  Mod entry point - loads the beamconsole extension.

  NOTE ON THE PATH. BeamNG runs every modScript.lua it can find, and it finds
  them by scanning the *shared* virtual filesystem:

      FS:findFiles('/scripts/', 'modScript.lua', -1, true, false)

  Every mod is mounted into the same layer, so any mod that ships
  /scripts/modScript.lua occupies that one single path. When two mods do it,
  only one of them wins and the others are silently never executed - no error,
  no warning, nothing in the log.

  That is exactly what happened here: garage_doors_wcusa_house.zip and
  real_engine_sounds_v1.zip both ship /scripts/modScript.lua, and they shadowed
  this mod completely. It showed up as mounted and active in the mod manager and
  in db.json, and its code never ran once.

  So this file lives in its own subfolder instead. findFiles() recurses
  (-1 = unlimited depth), so it is still discovered, but the path is unique and
  nothing can shadow it.
-------------------------------------------------------------------------------]]

if type(log) == 'function' then
  log('I', 'beamconsole', 'modScript ran (scripts/beamconsole/modScript.lua)')
end

extensions.load('beamconsole')

-- Keep it alive across level changes and vehicle switches. Without this the
-- engine may unload it when the level changes and the HTTP server would go away
-- with it.
setExtensionUnloadMode('beamconsole', 'manual')
