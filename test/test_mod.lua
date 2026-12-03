--[[----------------------------------------------------------------------------
  Offline harness for beamconsole.lua.

  Runs the real extension file against a fake luasocket and a fake BeamNG, so
  the whole chain can be exercised without launching the game:

      HTTP request  ->  route()  ->  pressAction()  ->  queueLuaCommand()
                                                              |
                        onVehState()  <-  queueGameEngineLua() <-+

  Any failure is collected in FAILURES and printed by the Python runner.
-------------------------------------------------------------------------------]]

local FAILURES = {}
local PASSES = 0

local function ok(cond, msg)
  if cond then
    PASSES = PASSES + 1
  else
    FAILURES[#FAILURES + 1] = msg
  end
end

local function eq(a, b, msg)
  ok(a == b, msg .. ' (got ' .. tostring(a) .. ', want ' .. tostring(b) .. ')')
end

-- ===========================================================================
-- tiny json encoder (stand-in for BeamNG's jsonEncode)
-- ===========================================================================
local function jsonEncode(v)
  local t = type(v)
  if v == nil then return 'null' end
  if t == 'boolean' then return tostring(v) end
  if t == 'number' then return tostring(v) end
  if t == 'string' then return '"' .. v:gsub('[%c"\\]', function(c)
      if c == '"' then return '\\"' end
      if c == '\\' then return '\\\\' end
      return string.format('\\u%04x', c:byte())
    end) .. '"' end
  if t == 'table' then
    if #v > 0 then
      local out = {}
      for i = 1, #v do out[i] = jsonEncode(v[i]) end
      return '[' .. table.concat(out, ',') .. ']'
    end
    local out = {}
    for k, val in pairs(v) do out[#out + 1] = jsonEncode(tostring(k)) .. ':' .. jsonEncode(val) end
    return '{' .. table.concat(out, ',') .. '}'
  end
  return 'null'
end

local function serialize(v)
  local t = type(v)
  if t == 'string' then return string.format('%q', v) end
  if t ~= 'table' then return tostring(v) end
  local out = {}
  if #v > 0 then
    for i = 1, #v do out[#out + 1] = serialize(v[i]) end
    return '{' .. table.concat(out, ',') .. '}'
  end
  for k, val in pairs(v) do out[#out + 1] = '[' .. string.format('%q', tostring(k)) .. ']=' .. serialize(val) end
  return '{' .. table.concat(out, ',') .. '}'
end

-- ===========================================================================
-- fake luasocket
-- ===========================================================================
local queue = {}          -- connections waiting for accept()
local sent  = {}          -- every byte the server wrote, per connection
local selectCalls = 0

local function newConn(request)
  local c
  c = {
    req    = request,
    served = false,
    buf    = '',
    closed = false,
    settimeout = function() end,
    setoption  = function() end,
    close      = function(self) self.closed = true end,
    receive    = function(self, n)
      if not self.served and self.req then
        self.served = true
        return self.req
      end
      return nil, 'timeout', ''
    end,
    send = function(self, data, i)
      i = i or 1
      self.buf = self.buf .. data:sub(i)
      return #data
    end,
  }
  return c
end

local serverSock = {
  settimeout = function() end,
  setoption  = function() end,
  bind       = function() return 1 end,
  listen     = function() end,
  close      = function() end,
  accept     = function()
    if #queue > 0 then return table.remove(queue, 1) end
    return nil
  end,
}

local fakeSocket = {
  tcp = function() return serverSock end,
  udp = function()
    return { setpeername = function() end, getsockname = function() return '192.168.1.50' end, close = function() end }
  end,
  select = function(r, w, t)
    selectCalls = selectCalls + 1
    return r or {}, w or {}
  end,
}

package.preload['socket.socket'] = function() return fakeSocket end

-- ===========================================================================
-- fake BeamNG (game engine side)
-- ===========================================================================
local LOGS = {}
_G.log = function(lvl, tag, msg) LOGS[#LOGS + 1] = tostring(lvl) .. '/' .. tostring(tag) .. ': ' .. tostring(msg) end
_G.print = function(...) end
_G.jsonEncode = jsonEncode
_G.serialize = serialize
_G.nop = function() end
_G.FS = {}

local queuedToVehicle = {}
_G.be = { getPlayerVehicleID = function() return 7 end }
_G.getObjectByID = function(id)
  if id ~= 7 then return nil end
  return {
    getJBeamFilename = function() return 'etk800' end,
    queueLuaCommand = function(self, cmd) queuedToVehicle[#queuedToVehicle + 1] = cmd end,
  }
end

-- record every action the extension dispatches to the game
local dispatched = {}
_G.extensions = {
  core_input_actions = {
    getActiveActions = function()
      return {
        toggle_hazard_signal = { ctx = 'vlua', onDown = 'electrics.toggle_warn_signal()' },
        toggle_headlights    = { ctx = 'vlua', onDown = 'electrics.toggle_lights()' },
        horn                 = { ctx = 'vlua', onDown = 'electrics.horn(true)', onUp = 'electrics.horn(false)' },
        ['etk800__siren']    = { ctx = 'vlua', onDown = 'x()', source = '/vehicles/etk800/input_actions.json', title = 'Siren' },
        ['etk800__door']     = { ctx = 'vlua', onDown = 'y()', source = '/vehicles/etk800/input_actions.json', title = '' },
        switch_camera_next   = { ctx = 'tlua', onDown = 'x()' },
      }
    end,
    executeCommand = function(evt, value, vehId)
      dispatched[#dispatched + 1] = { onDown = evt.onDown, onUp = evt.onUp, value = value, veh = vehId }
    end,
  },
}

-- ===========================================================================
-- load the real extension
-- ===========================================================================
local M = dofile((...) or 'build/beamconsole.lua')
ok(type(M) == 'table', 'extension returns a table')

M.onExtensionLoaded()
M.onFirstUpdate()

local serverUp = false
for _, l in ipairs(LOGS) do if l:find('Beam Console ready', 1, true) then serverUp = true end end
ok(serverUp, 'server reports itself ready in the log')

-- ===========================================================================
-- helpers to drive one HTTP request through the real code path
-- ===========================================================================
local function request(raw)
  local c = newConn(raw)
  queue[#queue + 1] = c
  for _ = 1, 4 do M.onUpdate(0.016, 0.016, 0.016) end
  return c.buf
end

local function body(resp)
  local i = resp:find('\r\n\r\n', 1, true)
  return i and resp:sub(i + 4) or ''
end

local function status(resp)
  return resp:match('^HTTP/1%.1 (%d+)')
end

-- ===========================================================================
-- 1. static page
-- ===========================================================================
local r = request('GET / HTTP/1.1\r\nHost: 192.168.1.50:8099\r\nConnection: close\r\n\r\n')
eq(status(r), '200', 'GET / returns 200')
ok(body(r):find('<!DOCTYPE html>', 1, true) ~= nil, 'GET / serves the console HTML')
ok(body(r):find('Beam Console', 1, true) ~= nil, 'served page is the right one')
local declared = tonumber(r:match('Content%-Length: (%d+)'))
eq(declared, #body(r), 'Content-Length matches the real body length')
ok(r:find('text/html; charset=utf-8', 1, true) ~= nil, 'HTML is served as utf-8')

-- ===========================================================================
-- 2. no vehicle yet
-- ===========================================================================
r = request('GET /api/poll HTTP/1.1\r\nHost: x\r\n\r\n')
eq(status(r), '200', 'GET /api/poll returns 200')
local p = body(r)
ok(p:find('"live":false', 1, true) ~= nil, 'poll says not live before any vehicle state arrives')

-- ===========================================================================
-- 3. the vehicle -> GE state path
-- ===========================================================================
eq(#queuedToVehicle > 0, true, 'onUpdate queues a command into the vehicle')
local COLLECT = queuedToVehicle[#queuedToVehicle]
ok(COLLECT:find('electrics.values', 1, true) ~= nil, 'queued command reads electrics.values')

-- run that command the way the vehicle would, with a fake car
local pushedToGE = {}
local vehicleEnv = {
  electrics = { values = {
    lights_state = 1, highbeam = 0, lowbeam = 1, fog = 0, lightbar = 0, underglow = nil,
    signal_left_input = 1, signal_right_input = 0, hazard_enabled = 0,
    ignitionLevel = 2, engineRunning = 1, parkingbrake = 0,
    rpm = 2400.5, wheelspeed = 12.5, airspeed = 12.4, fuel = 0.62,
    watertemp = 89, oiltemp = 95, gearIndex = 3,
    checkengine = 0, esc = 0, tcs = 0, absActive = 0, hasABS = 1, hasESC = 1,
    brake = 0, throttle = 0.3,
  } },
  controller = {
    getController = function(name)
      if name == 'esc' then return { name = 'esc' } end
      return nil
    end,
    getControllersByType = function(t)
      if t == 'lightbar' then return { { name = 'lb' } } end
      return {}
    end,
  },
  extensions = { use = function() return nil end },
  obj = { queueGameEngineLua = function(self, code) pushedToGE[#pushedToGE + 1] = code end },
  serialize = serialize,
}
-- the vehicle Lua state has all the normal stdlib globals; fall back to them
setmetatable(vehicleEnv, { __index = _G })

local chunk, lerr = load(COLLECT, 'COLLECT_CMD', 't', vehicleEnv)
ok(chunk ~= nil, 'vehicle command compiles: ' .. tostring(lerr))
local ranOk, err = false, 'no chunk'
if chunk then ranOk, err = pcall(chunk) end
ok(ranOk, 'the queued vehicle command executes without error: ' .. tostring(err))
eq(#pushedToGE, 1, 'vehicle command pushes exactly one message back to the engine')
if pushedToGE[1] then
  ok(pushedToGE[1]:find('beamconsole.onVehState', 1, true) ~= nil, 'message targets onVehState')
else
  ok(false, 'no message reached the engine (vehicle chunk error: ' .. tostring(err) .. ')')
  pushedToGE[1] = ''
end

-- run the callback the way the game engine would
local geEnv = {
  beamconsole = M,
  serialize = serialize,
}
local cb = assert(load(pushedToGE[1], 'VEH_STATE', 't', geEnv))
local cbOk, cbErr = pcall(cb)
ok(cbOk, 'onVehState callback executes: ' .. tostring(cbErr))

r = request('GET /api/poll HTTP/1.1\r\nHost: x\r\n\r\n')
p = body(r)
ok(p:find('"live":true', 1, true) ~= nil, 'poll is live after a state round trip')
ok(p:find('"car":"etk800"', 1, true) ~= nil, 'poll carries the car name')
ok(p:find('"ls":1', 1, true) ~= nil, 'poll carries lights_state')
ok(p:find('"gear":3', 1, true) ~= nil, 'poll carries the gear index')
ok(p:find('"esc"', 1, true) ~= nil, 'poll advertises the esc feature (controller present)')
ok(p:find('"lightbar"', 1, true) ~= nil, 'poll advertises the lightbar feature')
ok(p:find('"nos"', 1, true) == nil, 'poll does NOT advertise features the car lacks')

-- ===========================================================================
-- 4. per-vehicle extra actions
-- ===========================================================================
ok(p:find('etk800__siren', 1, true) ~= nil, 'per-vehicle action files show up as extras')
ok(p:find('"title":"Siren"', 1, true) ~= nil, 'extra action keeps its title')

-- ===========================================================================
-- 5. pressing buttons
-- ===========================================================================
dispatched = {}
r = request('GET /api/press?act=toggle_hazard_signal&v=1 HTTP/1.1\r\nHost: x\r\n\r\n')
eq(status(r), '200', 'press returns 200')
eq(#dispatched, 1, 'press dispatches exactly one action')
eq(dispatched[1].onDown, 'electrics.toggle_warn_signal()', 'hazard maps to the game action')
eq(dispatched[1].veh, 7, 'action is sent to the player vehicle')

-- a hold button sends down then up
dispatched = {}
request('GET /api/press?act=horn&v=1 HTTP/1.1\r\nHost: x\r\n\r\n')
request('GET /api/press?act=horn&v=0 HTTP/1.1\r\nHost: x\r\n\r\n')
eq(#dispatched, 2, 'hold button dispatches down and up')
eq(dispatched[1].value, 1, 'first horn event is a press')
eq(dispatched[2].value, 0, 'second horn event is a release')

-- unknown action must not crash and must report failure
r = request('GET /api/press?act=nope_not_real&v=1 HTTP/1.1\r\nHost: x\r\n\r\n')
eq(status(r), '200', 'unknown action still answers 200')
ok(body(r):find('"ok":false', 1, true) ~= nil, 'unknown action reports ok:false')

-- missing parameter
r = request('GET /api/press HTTP/1.1\r\nHost: x\r\n\r\n')
eq(status(r), '400', 'press without act is a 400')

-- ===========================================================================
-- 6. odd requests
-- ===========================================================================
eq(status(request('GET /nope HTTP/1.1\r\nHost: x\r\n\r\n')), '404', 'unknown path is 404')
eq(status(request('GET /favicon.ico HTTP/1.1\r\nHost: x\r\n\r\n')), '204', 'favicon is a 204')
eq(status(request('POST /api/poll HTTP/1.1\r\nHost: x\r\n\r\n')), '405', 'POST is rejected')
eq(status(request('GARBAGE\r\n\r\n')), '400', 'a malformed request line is a 400')
eq(status(request('GET /api/ping HTTP/1.1\r\nHost: x\r\n\r\n')), '200', 'ping works')

-- the server must not grow forever when a client sends nothing
local dead = newConn(nil)
queue[#queue + 1] = dead
for _ = 1, 4 do M.onUpdate(0.016, 0.016, 0.016) end
ok(dead.closed == false, 'an idle connection is kept (not closed) until it times out')

-- ===========================================================================
-- 7. vehicle disappears
-- ===========================================================================
_G.be.getPlayerVehicleID = function() return nil end
for i = 1, 40 do M.onUpdate(2.0, 2.0, 2.0) end
p = body(request('GET /api/poll HTTP/1.1\r\nHost: x\r\n\r\n'))
ok(p:find('"live":false', 1, true) ~= nil, 'poll goes dead when the vehicle is gone')

M.onExtensionUnloaded()

-- ===========================================================================
-- 8. working out the tablet address
--    The game ships a luasocket build that may or may not expose udp/dns, so
--    every fallback has to be exercised: the extension must never crash and
--    must always still come up, even when it cannot work out the address.
-- ===========================================================================
local modpath = (...) or 'build/beamconsole.lua'

local function sockFactory(o)
  o = o or {}
  local s = { select = function(r, w) return r or {}, w or {} end }
  s.tcp = function()
    return {
      settimeout = function() end, setoption = function() end,
      bind = function() return 1 end, listen = function() end,
      close = function() end, accept = function() return nil end,
      connect = function() if o.tcpConnect then return 1 end return nil, 'refused' end,
      getsockname = function() return o.tcpIP end,
    }
  end
  if o.udp then
    s.udp = function()
      if o.udpRaises then error('udp not supported in this build') end
      return { setpeername = function() end, close = function() end,
               getsockname = function() return o.udpIP end }
    end
  end
  if o.dns then
    s.dns = { gethostname = function() return 'PC' end, toip = function() return o.dnsIPs end }
  end
  return s
end

local function readyURL(sock)
  package.loaded['socket.socket'] = nil
  package.preload['socket.socket'] = function() return sock end
  LOGS = {}
  local okLoad, m = pcall(dofile, modpath)
  if not okLoad then return nil, 'load error: ' .. tostring(m) end
  pcall(m.onExtensionLoaded)
  for _, l in ipairs(LOGS) do
    local u = l:match('Beam Console ready %->%s+(%S+)')
    if u then return u end
  end
  return nil, 'no ready line'
end

local u
u = readyURL(sockFactory({ udp = true, udpIP = '192.168.1.50' }))
eq(u, 'http://192.168.1.50:8099/', 'address comes from the udp trick when udp exists')

u = readyURL(sockFactory({ udpRaises = true, tcpConnect = true, tcpIP = '10.0.0.7' }))
eq(u, 'http://10.0.0.7:8099/', 'udp raising falls back to a tcp connect')

u = readyURL(sockFactory({ tcpConnect = true, tcpIP = '10.0.0.7' }))
eq(u, 'http://10.0.0.7:8099/', 'no udp at all still works via tcp')

u = readyURL(sockFactory({ tcpConnect = false,
                           dns = true, dnsIPs = { '127.0.0.1', '172.27.176.1', '192.168.0.9' } }))
eq(u, 'http://192.168.0.9:8099/', 'dns fallback prefers a 192.168 address over a virtual adapter')

u = readyURL(sockFactory({ tcpConnect = false }))
eq(u, 'http://?:8099/', 'with no way to detect, it still comes up and says ?')

-- the tcp fallback must not be able to hang the game: settimeout is called on it
local sawTimeout = false
local probe = sockFactory({ tcpConnect = true, tcpIP = '10.0.0.7' })
local realTcp = probe.tcp
probe.tcp = function()
  local t = realTcp()
  t.settimeout = function(v) sawTimeout = true end
  return t
end
readyURL(probe)
ok(sawTimeout, 'the tcp probe sets a timeout so it cannot stall')

-- ===========================================================================
local lines = { 'PASS=' .. PASSES, 'FAIL=' .. #FAILURES }
for _, f in ipairs(FAILURES) do lines[#lines + 1] = '  x ' .. f end
_G.__RESULT_TEXT = table.concat(lines, '\n')
return M
