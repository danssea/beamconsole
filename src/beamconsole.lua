--[[----------------------------------------------------------------------------
  Beam Console - a tablet button console (Stream Deck style) for BeamNG.drive.

  Runs a tiny HTTP server inside the game process. A tablet on the same Wi-Fi
  opens http://<pc-ip>:8099/ and gets a grid of car buttons: headlights, hazard,
  indicators, horn, ignition, and every extra feature the current car actually
  has (lightbar, ESC modes, diff locks, nitrous, ...).

  Why inside the game process:
    * no extra program to start, no relay, no ADB
    * the game already has a firewall rule on most machines (BeamMP needs it)
    * vehicle data is read straight from the running car

  Input path: the exact same route the keyboard uses -
  core_input_actions.executeCommand() -> veh:queueLuaCommand() -> electrics.*
  So nothing here breaks when the game updates its action list.

  State path: every POLL_PERIOD seconds we queue one line of vehicle Lua that
  reads electrics.values and posts the result back with queueGameEngineLua().

  No vehicle-side files, no custom protocol, no key rebinding.
-------------------------------------------------------------------------------]]

local M = {}
M.dependencies = {}

local logTag      = 'beamconsole'
local HTTP_PORT   = 8099
local BIND_HOST   = '0.0.0.0'
local POLL_PERIOD = 0.20
local STALE_AFTER = 1.5

--@@UI@@--

-- ---------------------------------------------------------------------------
-- luasocket. BeamNG exposes it as the global `socket`, and it is also
-- reachable through package.path as socket.socket (lua/ge/main.lua sets
-- 'lua/common/libs/luasocket/?.lua'). Try the require first, fall back to the
-- global so we survive either being unavailable.
-- ---------------------------------------------------------------------------
local socket = (function()
  local ok, mod = pcall(require, 'socket.socket')
  if ok and type(mod) == 'table' and type(mod.tcp) == 'function' then return mod end
  local g = _G.socket
  if type(g) == 'table' and type(g.tcp) == 'function' then return g end
  return nil
end)()

local server   = nil          -- listening socket
local clients  = {}           -- conn -> { buf = "..." }
local outq     = {}           -- conn -> { data = "...", sent = 0 }
local startErr = nil

-- ---------------------------------------------------------------------------
-- live vehicle state, filled by onVehState()
-- ---------------------------------------------------------------------------
local state = {
  live  = false,
  car   = '',
  name  = '',
  avail = {},
  extra = {},
  st    = {},
  stamp = -100,
}

-- wall clock. os.clock() is CPU time in plain Lua, so keep our own counter,
-- advanced by dtReal in onUpdate.
local clock    = 0
local lastPoll = -100

-- ===========================================================================
-- HTTP plumbing
-- ===========================================================================

local function httpResponse(code, ctype, body)
  body = body or ''
  return 'HTTP/1.1 ' .. code .. '\r\n'
      .. 'Content-Type: ' .. ctype .. '\r\n'
      .. 'Content-Length: ' .. tostring(#body) .. '\r\n'
      .. 'Connection: close\r\n'
      .. 'Cache-Control: no-store, no-cache, must-revalidate\r\n'
      .. 'Access-Control-Allow-Origin: *\r\n'
      .. 'Pragma: no-cache\r\n'
      .. '\r\n'
      .. body
end

local function urlDecode(s)
  if not s then return '' end
  s = s:gsub('+', ' ')
  s = s:gsub('%%(%x%x)', function(h) return string.char(tonumber(h, 16)) end)
  return s
end

local function queryGet(qs, key)
  if not qs or qs == '' then return nil end
  local pat = '[?&]?' .. key .. '=([^&]*)'
  local v = qs:match(pat)
  if v == nil then return nil end
  return urlDecode(v)
end

-- ---------------------------------------------------------------------------
-- action dispatch: same code path the keyboard bindings use
-- ---------------------------------------------------------------------------
-- insurance only - these are reached when the game's action table somehow does
-- not carry the action. Every one of these exists in
-- lua/ge/extensions/core/input/actions/vehicle.json in a stock install.
local FALLBACK = {
  toggle_headlights     = { down = 'electrics.toggle_lights()' },
  highbeam              = { down = 'electrics.light_flash_highbeams(true)',
                            up   = 'electrics.light_flash_highbeams(false)' },
  toggle_foglights      = { down = 'electrics.toggle_fog_lights()' },
  toggle_left_signal    = { down = 'electrics.toggle_left_signal()' },
  toggle_right_signal   = { down = 'electrics.toggle_right_signal()' },
  toggle_hazard_signal  = { down = 'electrics.toggle_warn_signal()' },
  toggle_lightbar_signal= { down = 'electrics.toggle_lightbar_signal()' },
  toggle_underglow      = { down = 'electrics.values.underglow = 1 - (electrics.values.underglow or 0)' },
  horn                  = { down = 'electrics.horn(true)', up = 'electrics.horn(false)' },
  activateStarterMotor  = { down = 'electrics.toggleIgnitionLevelOnDown()',
                            up   = 'electrics.toggleIgnitionLevelOnUp()' },
  setIgnitionLevel0     = { down = 'electrics.setIgnitionLevel(0)' },
  setIgnitionLevel1     = { down = 'electrics.setIgnitionLevel(1)' },
  setIgnitionLevel2     = { down = 'electrics.setIgnitionLevel(2)' },
  setIgnitionLevel3     = { down = 'electrics.setIgnitionLevel(3)' },
  parkingbrake_toggle   = { down = "input.toggleEvent('parkingbrake')" },
  shiftUp               = { down = 'controller.mainController.shiftUp()' },
  shiftDown             = { down = 'controller.mainController.shiftDown()' },
  gearR                 = { down = 'controller.mainController.shiftToGearIndex(-1)',
                            up   = 'controller.mainController.shiftToGearIndex(0)' },
  gearN                 = { down = 'controller.mainController.shiftToGearIndex(0)' },
  toggleDiffMode        = { down = "if #controller.getControllersByType('4wd') > 0 then for _,v in pairs(controller.getControllersByType('4wd')) do v.toggleDiffs() end else powertrain.toggleDefaultDiffs() end" },
  toggle4WDStatus       = { down = "for _,v in pairs(controller.getControllersByType('4wd')) do v.toggle4WD() end" },
  toggleRangeStatus     = { down = "for _,v in pairs(controller.getControllersByType('4wd')) do v.toggleRange() end" },
  toggleNitrousOxide    = { down = "for _,v in pairs(controller.getControllersByType('nitrousOxideInjection')) do v.toggleActive() end" },
  toggleLineLock        = { down = "for _,v in pairs(controller.getControllersByType('lineLock')) do v.toggleLineLock() end" },
  toggleTransbrake      = { down = "for _,v in pairs(controller.getControllersByType('braking/transbrake')) do v.toggleTransbrake() end" },
  toggleTwoStep         = { down = "controller.getControllerSafe('twoStepLaunch').toggleTwoStep()" },
  toggleLightbarMode    = { down = "for _,v in pairs(controller.getControllersByType('lightbar')) do v.toggleMode() end" },
  toggleESCMode         = { down = "if controller.getController('driveModes') then controller.getController('driveModes').nextDriveMode() else controller.getControllerSafe('esc').toggleESCMode() end" },
  set_cc_speed          = { down = "extensions.use('cruiseControl').holdCurrentSpeed()" },
  reset_cc_speed        = { down = "extensions.use('cruiseControl').setEnabled(true)" },
  increase_cc_speed     = { down = "extensions.use('cruiseControl').changeSpeed( 1/3.6)" },
  decrease_cc_speed     = { down = "extensions.use('cruiseControl').changeSpeed(-1/3.6)" },
  disable_cc            = { down = "extensions.use('cruiseControl').setEnabled(false)" },
}

local function pressAction(act, val)
  local vid = be:getPlayerVehicleID(0)
  if not vid then return false, 'no vehicle' end

  local cia = extensions.core_input_actions
  local acts = cia and cia.getActiveActions and cia.getActiveActions()
  local evt = acts and acts[act]
  if evt and cia.executeCommand then
    local ok = pcall(cia.executeCommand, evt, val, vid)
    if ok then return true, 'action' end
  end

  local fb = FALLBACK[act]
  if fb then
    local cmd = (val == 1) and fb.down or fb.up
    if cmd then
      local obj = getObjectByID(vid)
      if obj then
        obj:queueLuaCommand(cmd)
        return true, 'fallback'
      end
    end
    -- momentary action, released: nothing to undo
    if val == 0 and not fb.up then return true, 'fallback-noop' end
  end
  return false, 'unknown action'
end

-- ---------------------------------------------------------------------------
-- per-vehicle action list (input_actions*.json shipped by vehicle mods)
-- ---------------------------------------------------------------------------
local function vehicleExtraActions(carJBeam)
  local out = {}
  if not carJBeam or carJBeam == '' then return out end
  local ok, res = pcall(function()
    local cia = extensions.core_input_actions
    local acts = cia and cia.getActiveActions and cia.getActiveActions()
    if not acts then return out end
    local prefix = carJBeam .. '__'
    for name, a in pairs(acts) do
      -- only real per-vehicle action files, not the jbeam interaction actions
      if a.source and tostring(a.source):find('input_actions', 1, true)
         and tostring(name):sub(1, #prefix) == prefix then
        table.insert(out, {
          id    = name,
          title = (a.title and not tostring(a.title):find('^ui%.')) and tostring(a.title) or '',
        })
      end
    end
    return out
  end)
  if not ok then return {} end
  table.sort(res, function(x, y) return x.id < y.id end)
  if #res > 24 then
    local cut = {}
    for i = 1, 24 do cut[i] = res[i] end
    res = cut
  end
  return res
end

-- ===========================================================================
-- routes
-- ===========================================================================
local function route(path, qs)
  if path == '/' or path == '/index.html' then
    return httpResponse('200 OK', 'text/html; charset=utf-8', UI_HTML)
  end

  if path == '/api/poll' then
    local vid = be:getPlayerVehicleID(0)
    local live = state.live and (clock - state.stamp) < STALE_AFTER
    if not vid then live = false end
    local payload = {
      ok    = true,
      live  = live,
      car   = state.car,
      name  = state.name,
      avail = state.avail,
      extra = state.extra,
      st    = state.st,
      t     = clock,
    }
    return httpResponse('200 OK', 'application/json; charset=utf-8', jsonEncode(payload))
  end

  if path == '/api/press' then
    local act = queryGet(qs, 'act')
    local val = tonumber(queryGet(qs, 'v') or '1') or 1
    if not act or act == '' then
      return httpResponse('400 Bad Request', 'application/json; charset=utf-8',
                          jsonEncode({ ok = false, err = 'no act' }))
    end
    local ok, how = pressAction(act, val)
    if not ok then log('W', logTag, 'press failed: ' .. tostring(act) .. ' -> ' .. tostring(how)) end
    return httpResponse('200 OK', 'application/json; charset=utf-8',
                        jsonEncode({ ok = ok, how = how }))
  end

  if path == '/api/ping' then
    return httpResponse('200 OK', 'application/json; charset=utf-8', jsonEncode({ ok = true }))
  end

  if path == '/favicon.ico' then
    return httpResponse('204 No Content', 'image/x-icon', '')
  end

  return httpResponse('404 Not Found', 'text/plain; charset=utf-8', 'not found')
end

-- ===========================================================================
-- server loop
-- ===========================================================================
local function closeClient(conn)
  clients[conn] = nil
  outq[conn]    = nil
  pcall(function() conn:close() end)
end

local function queueResponse(conn, text)
  outq[conn] = { data = text, sent = 0 }
end

local function drainOut()
  -- snapshot the keys first: closeClient() mutates outq, and mutating a table
  -- while pairs() walks it is undefined behaviour
  local pending = {}
  for conn in pairs(outq) do pending[#pending + 1] = conn end
  for i = 1, #pending do
    local conn = pending[i]
    local o = outq[conn]
    if o then
      if o.sent >= #o.data then
        closeClient(conn)
      else
        local sent, err, last = conn:send(o.data, o.sent + 1)
        if sent then
          o.sent = sent
          if o.sent >= #o.data then closeClient(conn) end
        elseif err == 'timeout' then
          if last and last > o.sent then o.sent = last end
        else
          closeClient(conn)
        end
      end
    end
  end
end

local function readClient(conn)
  local st = clients[conn]
  if not st then return end

  local chunk, err, partial = conn:receive(4096)
  if chunk then
    st.buf = st.buf .. chunk
  elseif partial and #partial > 0 then
    st.buf = st.buf .. partial
  end

  if err == 'closed' and #st.buf == 0 then
    closeClient(conn)
    return
  end

  -- requests are tiny and arrive in one go on a LAN; wait for the full header
  -- block, and treat an over-long buffer as garbage rather than growing forever
  local hdrEnd = st.buf:find('\r\n\r\n', 1, true)
  if not hdrEnd then
    if #st.buf > 8192 then closeClient(conn) end
    return
  end

  local head = st.buf:sub(1, hdrEnd - 1)
  local firstLine = head:match('^([^\r\n]*)') or ''
  local method, rawpath = firstLine:match('^(%u+)%s+(%S+)')

  if not method or not rawpath then
    queueResponse(conn, httpResponse('400 Bad Request', 'text/plain; charset=utf-8', 'bad request'))
    return
  end

  local path, qs = rawpath:match('^([^?]*)%??(.*)$')
  path = path or rawpath
  qs   = qs or ''

  if method ~= 'GET' and method ~= 'HEAD' then
    queueResponse(conn, httpResponse('405 Method Not Allowed', 'text/plain; charset=utf-8', 'GET only'))
    return
  end

  local ok, resp = pcall(route, path, qs)
  if not ok then
    log('E', logTag, 'route error on ' .. tostring(path) .. ': ' .. tostring(resp))
    resp = httpResponse('500 Internal Server Error', 'text/plain; charset=utf-8', 'internal error')
  end
  queueResponse(conn, resp)
end

local function serverUpdate()
  if not server then return end

  while true do
    local conn = server:accept()
    if not conn then break end
    conn:settimeout(0, 't')
    clients[conn] = { buf = '' }
  end

  local readable, writable = {}, {}
  for conn in pairs(clients) do
    if outq[conn] == nil then readable[#readable + 1] = conn end
  end
  for conn in pairs(outq) do writable[#writable + 1] = conn end

  if #readable > 0 or #writable > 0 then
    local r, w = socket.select(readable, writable, 0)
    for _, conn in ipairs(r or {}) do readClient(conn) end
    -- note: drainOut() handles every pending client, so `w` is advisory only
    drainOut()
  end
end

-- ---------------------------------------------------------------------------
-- Which address should the tablet use?
--
-- The clean way is the UDP trick: point a UDP socket at a public address, let
-- the OS pick the outgoing interface, then ask getsockname() which local address
-- that is. Nothing is actually sent. But the luasocket build shipped with the
-- game does not necessarily expose udp (the game itself only needs tcp), so
-- fall back to a real TCP connect and finally to resolving our own hostname.
-- ---------------------------------------------------------------------------
local function usableAddr(a)
  if type(a) ~= 'string' or a == '' then return nil end
  if a == '0.0.0.0' or a:sub(1, 4) == '127.' then return nil end
  return a
end

local function detectLanIP()
  local ip

  -- 1) UDP trick - nothing leaves the machine
  pcall(function()
    local u = socket.udp()
    if not u then return end
    u:setpeername('8.8.8.8', 53)
    ip = usableAddr(u:getsockname())
    u:close()
  end)
  if ip then return ip, 'udp' end

  -- 2) real TCP connect; bounded so a blocked port cannot stall the game
  pcall(function()
    local t = socket.tcp()
    if not t then return end
    t:settimeout(1)
    if t:connect('8.8.8.8', 53) then ip = usableAddr(t:getsockname()) end
    t:close()
  end)
  if ip then return ip, 'tcp' end

  -- 3) resolve our own hostname and prefer a home-LAN address over a
  --    virtual adapter (Hyper-V / WSL / VPN all show up here as well)
  pcall(function()
    local d = socket.dns
    if type(d) ~= 'table' or type(d.gethostname) ~= 'function' then return end
    local h = d.gethostname()
    if not h then return end
    local found = {}
    local okd, r1, r2 = pcall(d.toip, h)   -- 3.x returns a table, 2.x returns ip, name
    if okd then
      if type(r1) == 'table' then
        for _, v in pairs(r1) do found[#found + 1] = v end
      else
        if type(r1) == 'string' then found[#found + 1] = r1 end
        if type(r2) == 'string' then found[#found + 1] = r2 end
      end
    end
    local fallback
    for _, a in ipairs(found) do
      a = usableAddr(a)
      if a then
        if a:sub(1, 8) == '192.168.' then ip = a break end
        if not fallback then fallback = a end
      end
    end
    ip = ip or fallback
  end)
  if ip then return ip, 'dns' end

  return nil, 'none'
end

local function startServer()
  if server then return true end          -- already listening; safe to call twice
  if not socket then
    startErr = 'luasocket not available'
    log('E', logTag, startErr)
    return false
  end
  local ok, err = pcall(function()
    server = socket.tcp()
    server:setoption('reuseaddr', true)
    local res, berr = server:bind(BIND_HOST, HTTP_PORT)
    if res == nil then error('bind failed: ' .. tostring(berr)) end
    server:settimeout(0, 't')
    server:listen(16)
  end)
  if not ok then
    startErr = tostring(err)
    log('E', logTag, 'HTTP server failed: ' .. startErr)
    if server then pcall(function() server:close() end) end
    server = nil
    return false
  end

  local ip, ipHow = detectLanIP()
  if not ip then ip = '?' end

  local url = 'http://' .. ip .. ':' .. HTTP_PORT .. '/'
  log('I', logTag, 'Beam Console ready ->  ' .. url .. '   [address found via ' .. ipHow .. ']')
  print('Beam Console ready ->  ' .. url)

  -- also drop the address next to the game log, so it can be found without
  -- hunting through the console. writeFile is relative to the user folder.
  local hint = ''
  if ip == '?' then
    hint = '\r\nCould not work out this PC\'s own address automatically.\r\n' ..
           'Open a command prompt (Win+R, then cmd) and run:\r\n\r\n' ..
           '    ipconfig\r\n\r\n' ..
           'Use the IPv4 Address of the active adapter, for example:\r\n' ..
           '    http://192.168.0.10:' .. HTTP_PORT .. '/\r\n'
  end
  pcall(function()
    writeFile('beamconsole-address.txt',
      'Beam Console\r\n\r\nOpen this on the tablet:\r\n\r\n' .. url .. '\r\n' .. hint)
  end)

  return true
end

-- ===========================================================================
-- vehicle state collection
-- ===========================================================================
local COLLECT_CMD = table.concat({
  'if not electrics or not electrics.values then obj:queueGameEngineLua("beamconsole.onVehState(nil)") return end',
  'local e = electrics.values',
  'local a = {}',
  "if controller.getController('driveModes') or controller.getController('esc') then a[#a+1] = 'esc' end",
  "if #controller.getControllersByType('lightbar') > 0 then a[#a+1] = 'lightbar' end",
  "if #controller.getControllersByType('4wd') > 0 then a[#a+1] = 'diffs' a[#a+1] = 'fourwd' a[#a+1] = 'range' end",
  "if #controller.getControllersByType('nitrousOxideInjection') > 0 then a[#a+1] = 'nos' end",
  "if #controller.getControllersByType('lineLock') > 0 then a[#a+1] = 'linelock' end",
  "if #controller.getControllersByType('braking/transbrake') > 0 then a[#a+1] = 'transbrake' end",
  "if controller.getController('twoStepLaunch') then a[#a+1] = 'twostep' end",
  "pcall(function() if extensions.use('cruiseControl') then a[#a+1] = 'cruise' end end)",
  'local t = {',
  'ls = e.lights_state, hb = e.highbeam, lb = e.lowbeam, fog = e.fog, lbar = e.lightbar,',
  'ug = e.underglow, sl = e.signal_left_input, sr = e.signal_right_input,',
  'hz = e.hazard_enabled, ign = e.ignitionLevel, eng = e.engineRunning, pb = e.parkingbrake,',
  'rpm = e.rpm, spd = e.wheelspeed, air = e.airspeed, fuel = e.fuel,',
  'wt = e.watertemp, ot = e.oiltemp, gear = e.gearIndex,',
  'chk = e.checkengine, escv = e.esc, tcsv = e.tcs, absv = e.absActive,',
  'hasabs = e.hasABS, hasesc = e.hasESC, brk = e.brake, thr = e.throttle }',
  "obj:queueGameEngineLua('beamconsole.onVehState(' .. serialize({s = t, a = a}) .. ')')",
}, ' ')

-- the folder name ("etk800") is not what the game shows in its menus. The
-- vehicle's info.json carries a translation key for the real name; resolve it
-- when we can and fall back to the folder name otherwise.
local function niceVehicleName(car)
  if not car or car == '' then return '' end
  local ok, name = pcall(function()
    local info = jsonReadFile('vehicles/' .. car .. '/info.json')
    if type(info) ~= 'table' then return '' end
    local key = info.Name
    if type(key) ~= 'string' or key == '' then return '' end
    if core_locales and core_locales.translateWithOrWithoutContext then
      local t = core_locales.translateWithOrWithoutContext(key)
      if type(t) == 'string' and t ~= '' and t ~= key then return t end
    end
    return ''
  end)
  if ok and type(name) == 'string' then return name end
  return ''
end

function M.onVehState(d)
  if type(d) ~= 'table' then
    state.live = false
    state.avail = {}
    state.st = {}
    state.stamp = clock
    return
  end
  local vid = be:getPlayerVehicleID(0)
  local car = ''
  if vid then
    local ok, obj = pcall(getObjectByID, vid)
    if ok and obj then
      local ok2, n = pcall(function() return obj:getJBeamFilename() end)
      if ok2 and n then car = tostring(n) end
    end
  end
  if car ~= state.car then
    state.car   = car
    state.name  = niceVehicleName(car)
    state.extra = vehicleExtraActions(car)
    if car ~= '' then
      log('I', logTag, 'vehicle: ' .. car .. ' | name: ' .. state.name .. ' | extra actions: ' .. #state.extra)
    end
  end
  state.avail = d.a or {}
  state.st    = d.s or {}
  state.live  = true
  state.stamp = os.clock()
end

-- ===========================================================================
-- extension hooks
-- ===========================================================================
local function onExtensionLoaded()
  log('I', logTag, 'loaded (socket=' .. tostring(socket ~= nil) .. ')')
  -- Start here rather than only in onFirstUpdate: if the extension is loaded by
  -- hand from the console, or after the first frame has already passed, waiting
  -- for onFirstUpdate would mean the server never comes up. startServer() is
  -- idempotent, so calling it from both places is fine.
  startServer()
end

local function onFirstUpdate()
  startServer()
end

local function onUpdate(dtReal, dtSim, dtRaw)
  clock = clock + (dtReal or 0)
  serverUpdate()

  if clock - lastPoll < POLL_PERIOD then return end
  lastPoll = clock

  local vid = be:getPlayerVehicleID(0)
  if not vid then
    state.live = false
    return
  end
  local obj = getObjectByID(vid)
  if not obj then
    state.live = false
    return
  end
  pcall(function() obj:queueLuaCommand(COLLECT_CMD) end)
end

local function onExtensionUnloaded()
  for conn in pairs(clients) do closeClient(conn) end
  clients, outq = {}, {}
  if server then
    pcall(function() server:close() end)
    server = nil
  end
end

M.onExtensionLoaded   = onExtensionLoaded
M.onFirstUpdate       = onFirstUpdate
M.onUpdate            = onUpdate
M.onExtensionUnloaded = onExtensionUnloaded

return M
