-- ccsim.lua -- a small CC: Tweaked 1.120.2 (Minecraft 1.21.1) simulator for
-- the ring quarry. It runs the real programs of this repo, unchanged, in a
-- fake world and simulated time. See README.md in this folder.
--
-- Usage: luajit ccsim.lua <lanes> <depth> <rings>      (options: SIM_... variables)
--   lanes = chunk size too (4 = 4 lanes in 4x4 chunks; 16 = the real thing)
--   depth = blocks from the home row down to the bedrock floor (128 = y 64 to -64)

-- (helpers are globals: LuaJIT allows only 60 outside locals in one function)
local bit = require("bit")
if os.getenv("SIM_NOJIT") then jit.off() end

-- Watchdog: one event handed to one computer that runs over 50M instructions
-- means a program loops without waiting (CC stops it: "too long without yielding").
local watch_steps = 0
local WATCH_MAIN = setmetatable({}, { __mode = "k" })
local raw_resume = coroutine.resume
coroutine.resume = function(co, ...)
  if WATCH_MAIN[co] then watch_steps = 0 end
  return raw_resume(co, ...)
end
debug.sethook(function()
  watch_steps = watch_steps + 1
  if watch_steps > 500 then
    watch_steps = 0
    local tb = debug.traceback("SIM STUCK: a program loops without waiting", 2)
    io.stderr:write(tb .. "\n")
    error(tb, 0)
  end
end, "", 1e5)

---------------------------------------------------------------------------
-- Settings
---------------------------------------------------------------------------
function env(name) local v = os.getenv("SIM_" .. name); return v ~= "" and v or nil end
function envn(name, default) return tonumber(env(name)) or default end

local LANES = tonumber(arg[1]) or 4
local SIZE = LANES                 -- blocks per chunk side
local DEPTH = tonumber(arg[2]) or 20
local RINGS = tonumber(arg[3]) or 1
local FLOOR = -DEPTH               -- the solid bedrock layer; uneven for 4 more
local HOME_Y = DEPTH - 64          -- world y of the home row (world floor = -64)
local HOME_X, HOME_Z = 432, -209   -- world x / z of lane 0's start spot (north = -z)

local TIME_LIMIT = envn("TLIMIT", 200000)
local WALL = envn("WALL", 550)
local OUT = os.getenv("SIM_OUT") or ""
local FUEL = env("FUEL") or "coal_block"
local MAX_CHUNKS = envn("MAXCHUNKS", (2 * RINGS + 1) ^ 2)
local IDLE = envn("IDLE", 600)     -- watch the idle quarry this long after the run
local ORES = envn("ORES", 0.03)    -- share of rare ores (16 kinds)
local SPECIAL = envn("SPECIAL", 0.001) -- share of chests, spawners, unbreakable blocks...
local COBBLE = envn("COBBLE", 0.3) -- chance that stone forms where lava was next to a dug block
local AUTOSAVE = envn("AUTOSAVE", 45)
local CRASHMODE = env("CRASHMODE") or "whole" -- or "chunks", see save_chunk
local FROZEN = env("FROZENCLOCK")
local ATTACK = env("ATTACK")
local DIGSLOT1 = env("DIGSLOT1")   -- dug items land from slot 1 on
local NOTRASH = env("NOTRASH")
local STOP_AT, RECALL_AT, AGAIN_AT = envn("STOP"), envn("RECALL"), envn("AGAIN")
local EXPECT = env("EXPECT")       -- "refused": START must be refused
local DEPLOY = env("DEPLOY")       -- turtles start from the Join boot loader only
local UPDATE_AT = envn("UPDATE")   -- press U at this time (needs DEPLOY)
local TRASH = "trashcans:item_trash_can"
local TRASH_SLOT = 16
local HASH = string.rep("a1b2c3d4", 5) -- the commit the fake GitHub is at
local SEED = envn("SEED", 1)

---------------------------------------------------------------------------
-- Scheduler, log, load counters
---------------------------------------------------------------------------
local now = 0
local queue, qhead, qseq = {}, 1, 0
local fatal_errors = {}
local logf = assert(io.open(OUT .. "sim.log", "w"))

function log(who, text) logf:write(string.format("[%8.2f] %-8s %s\n", now, who, text)) end
function fatal(text)
  fatal_errors[#fatal_errors + 1] = string.format("t=%.1f %s", now, text)
  log("FATAL", text)
end

-- (binary heap: by time, then in the order things were scheduled)
local heap, hn = {}, 0
local function before(a, b) return a.t < b.t or (a.t == b.t and a.seq < b.seq) end
local function schedule(t, comp, ev)
  qseq = qseq + 1
  local e = { t = math.floor(t * 20 + 0.5) / 20, seq = qseq, comp = comp, ev = ev }
  hn = hn + 1
  local i = hn
  while i > 1 do
    local p = math.floor(i / 2)
    if before(e, heap[p]) then heap[i] = heap[p]; i = p else break end
  end
  heap[i] = e
  return e
end
local function pop()
  if hn == 0 then return nil end
  local top, last = heap[1], heap[hn]
  heap[hn] = nil
  hn = hn - 1
  if hn > 0 then
    local i = 1
    while true do
      local c = 2 * i
      if c > hn then break end
      if c < hn and before(heap[c + 1], heap[c]) then c = c + 1 end
      if before(heap[c], last) then heap[i] = heap[c]; i = c else break end
    end
    heap[i] = last
  end
  return top
end

-- kinds: net = messages sent (GPS too), recv = messages delivered, mon =
-- monitor calls, file = files written, turtle = turtle commands
local KINDS = { "net", "recv", "mon", "file", "turtle" }
local phase = "before" -- before the run / run / idle
local stats = {}       -- [phase][kind] = { total=, per={}, by={ [who]=n } }
function count(who, kind, n)
  stats[phase] = stats[phase] or {}
  local s = stats[phase][kind]
  if not s then s = { total = 0, per = {}, by = {} }; stats[phase][kind] = s end
  local sec = math.floor(now)
  n = n or 1
  s.total = s.total + n
  s.per[sec] = (s.per[sec] or 0) + n
  s.by[who] = (s.by[who] or 0) + n
end
local by_cmd, broadcasts = {}, {}
local sec_cmds = {}
local http_gets, http_unpinned = {}, 0

---------------------------------------------------------------------------
-- World: made up on the fly from a hash; only changes are stored
---------------------------------------------------------------------------
function key(x, y, z) return ((x + 512) * 1024 + (z + 512)) * 1024 + (y + 512) end
function unkey(k)
  local y = k % 1024; k = (k - y) / 1024
  local z = k % 1024
  return (k - z) / 1024 - 512, y - 512, z - 512
end
function kstr(k) return string.format("%d,%d,%d", unkey(k)) end
local function chunk_ab(x, z) return math.floor(x / SIZE), math.floor(z / SIZE) + 1 end
local function ring_of(a, b) return math.max(math.abs(a), math.abs(b)) end
function chunk_id(x, z) local a, b = chunk_ab(x, z); return a .. "," .. b end

function hash(x, y, z, salt)
  local h = bit.tobit(x * 73856093)
  h = bit.bxor(h, bit.tobit(y * 19349663))
  h = bit.bxor(h, bit.tobit(z * 83492791))
  h = bit.bxor(h, bit.tobit((salt + SEED * 101) * 2654435))
  h = bit.bxor(h, bit.rshift(h, 15)); h = bit.tobit(bit.band(h, 0x1fffff) * 1103515 + bit.rshift(h, 21) * 7919 + 12345)
  h = bit.bxor(h, bit.rshift(h, 13)); h = bit.tobit(bit.band(h, 0x1fffff) * 1664525 + bit.rshift(h, 21) * 104729 + 1013904)
  h = bit.bxor(h, bit.rshift(h, 16))
  return bit.band(h, 0xffffff) / 0x1000000
end

local ORE_KINDS = { "minecraft:iron_ore", "minecraft:copper_ore", "minecraft:gold_ore", "minecraft:redstone_ore",
  "minecraft:lapis_ore", "minecraft:diamond_ore", "minecraft:emerald_ore", "alltheores:tin_ore",
  "alltheores:lead_ore", "alltheores:osmium_ore", "alltheores:uranium_ore", "alltheores:nickel_ore",
  "alltheores:silver_ore", "alltheores:zinc_ore", "mysticalagriculture:prosperity_ore", "ae2:sky_stone_block" }
local DROPS = { ["minecraft:stone"] = "minecraft:cobblestone", ["minecraft:deepslate"] = "minecraft:cobbled_deepslate",
  ["minecraft:grass_block"] = "minecraft:dirt", ["minecraft:coal_ore"] = "minecraft:coal",
  ["minecraft:iron_ore"] = "minecraft:raw_iron", ["minecraft:copper_ore"] = "minecraft:raw_copper",
  ["minecraft:gold_ore"] = "minecraft:raw_gold", ["minecraft:redstone_ore"] = "minecraft:redstone",
  ["minecraft:lapis_ore"] = "minecraft:lapis_lazuli", ["minecraft:diamond_ore"] = "minecraft:diamond",
  ["minecraft:emerald_ore"] = "minecraft:emerald" }
local DROP_N = { ["minecraft:redstone_ore"] = 4, ["minecraft:lapis_ore"] = 6, ["minecraft:copper_ore"] = 3 }
local JUNK_KINDS = { "minecraft:dirt", "minecraft:gravel", "minecraft:tuff", "minecraft:granite",
  "minecraft:diorite", "minecraft:andesite", "minecraft:gravel" }
-- never = must never be dug; hard = breaks, but is destroyed without a drop
-- by a diamond pickaxe; solid = the turtle's dig fails
local SPECIALS = {
  { "minecraft:chest", never = true, tags = { ["c:chests"] = true } },
  { "minecraft:spawner", never = true },
  { "somemod:odd_box", never = true, tags = { ["c:barrels"] = true } }, -- (only its tag gives it away)
  { "othermod:item_vault", never = true },
  { "computercraft:monitor_advanced", never = true },
  { "minecraft:reinforced_deepslate", solid = true },
  { "allthemodium:allthemodium_ore", solid = true, tags = { ["minecraft:incorrect_for_diamond_tool"] = true } },
  { "othermod:titanite_ore", hard = true, tags = { ["minecraft:incorrect_for_diamond_tool"] = true } },
}
local SPEC = { ["minecraft:bedrock"] = { solid = true } }
for _, s in ipairs(SPECIALS) do SPEC[s[1]] = s end
local FLUID = { ["minecraft:water"] = true, ["minecraft:lava"] = true }
local FALLS = { ["minecraft:gravel"] = true, ["minecraft:sand"] = true }
local CONTAINER = { ["minecraft:chest"] = true }

function in_control(x, z) return x >= 0 and x < SIZE and z < 0 and z >= -SIZE end
-- never dug or entered by a miner: control chunk, service home and marker columns
function protected(x, z) return in_control(x, z) or (x == -1 and (z == -1 or z == 0)) end
function in_plan(x, z)
  local r = ring_of(chunk_ab(x, z))
  return r >= 1 and r <= RINGS and not protected(x, z)
end

local placed = {} -- test blocks: SIM_PLACE="x,y,z=name;..."
for x, y, z, n in (env("PLACE") or ""):gmatch("(%-?%d+),(%-?%d+),(%-?%d+)=([%w_:]+)") do
  placed[key(tonumber(x), tonumber(y), tonumber(z))] = n
end
local premined = {}
for a, b in (env("PREMINED") or ""):gmatch("(%-?%d+),(%-?%d+)") do premined[a .. "," .. b] = true end

local function gen(x, y, z)
  if x == -1 and z == -1 then -- the service turtle's home
    if y == 0 then return nil end
    if y == 1 or y == -1 then return "minecraft:chest" end
  end
  if x == -1 and z == 0 and y == 0 then return "minecraft:stone_bricks" end -- the marker
  local p = placed[key(x, y, z)]
  if p then return p ~= "air" and p or nil end
  if y <= FLOOR then return "minecraft:bedrock" end
  if y > 0 then -- sand heaps on the surface: they fall in
    if y <= 2 and in_plan(x, z) and hash(x, 0, z, 7) < 0.04 then return "minecraft:sand" end
    return nil
  end
  if y == 0 and (in_control(x, z) or (z == 0 and x >= 0 and x < SIZE)) then return nil end
  if y < FLOOR + 5 and hash(x, y, z, 1) < (FLOOR + 5 - y) / 5 then return "minecraft:bedrock" end
  if premined[chunk_id(x, z)] then return nil end
  if y == 0 then return hash(x, y, z, 2) < 0.1 and "minecraft:gravel" or "minecraft:grass_block" end
  if hash(x, y, z, 3) < SPECIAL then
    return SPECIALS[math.floor(hash(x, y, z, 4) * #SPECIALS) + 1][1]
  end
  -- caves, water and lava pockets
  local cave = hash(math.floor(x / 5), math.floor(y / 4), math.floor(z / 5), 5)
  if cave < 0.03 then return nil elseif cave < 0.05 then return "minecraft:water" elseif cave < 0.08 then return "minecraft:lava" end
  local r = hash(x, y, z, 6)
  if r < 0.02 then return "minecraft:coal_ore" end
  if r < 0.02 + ORES then return ORE_KINDS[math.floor((r - 0.02) / ORES * #ORE_KINDS) + 1] end
  if r > 0.9 then return JUNK_KINDS[math.floor((r - 0.9) * 10 * #JUNK_KINDS) + 1] end
  return y < FLOOR * 0.55 and "minecraft:deepslate" or "minecraft:stone"
end

local blocks = {} -- [key] = name or false (air): what differs from gen
function get_block(k)
  local b = blocks[k]
  if b ~= nil then return b or nil end
  return gen(unkey(k))
end
local undo = {}   -- [chunk id] = { [key] = old }: since that chunk was last saved
function set_block(k, v)
  local x, _, z = unkey(k)
  local ch = chunk_id(x, z)
  local u = undo[ch]
  if not u then u = {}; undo[ch] = u end
  if u[k] == nil then local old = blocks[k]; u[k] = { old = old } end
  blocks[k] = v or false
end
local formed = {}  -- cells where stone formed after mining (lava + water)
local turtles_at = {}

-- Force-loaded chunks: the whole square, less SIM_UNLOADED="a,b@T1-T2;..."
local unloaded = {}
for a, b, t1, t2 in (env("UNLOADED") or ""):gmatch("(%-?%d+),(%-?%d+)@(%d+)%-(%d+)") do
  unloaded[#unloaded + 1] = { ch = a .. "," .. b, from = tonumber(t1), to = tonumber(t2) }
end
function is_loaded(x, z)
  local a, b = chunk_ab(x, z)
  if ring_of(a, b) > RINGS then return false end
  for _, u in ipairs(unloaded) do
    if u.ch == a .. "," .. b and now >= u.from and now < u.to then return false end
  end
  return true
end

-- Inventories: CC's InventoryUtil.storeItems: from `start`, wrapping round,
-- into the first empty or matching slot
function insert(inv, size, name, n, start)
  for k = 0, size - 1 do
    local i = (start - 1 + k) % size + 1
    local s = inv[i]
    if not s then
      local add = math.min(64, n)
      inv[i] = { name = name, count = add }
      n = n - add
    elseif s.name == name and s.count < 64 then
      local add = math.min(64 - s.count, n)
      s.count = s.count + add
      n = n - add
    end
    if n == 0 then return 0 end
  end
  return n
end
function copy_inv(inv)
  local t = {}
  for i, st in pairs(inv) do t[i] = { name = st.name, count = st.count } end
  return t
end

local OUTPUT_K, FUEL_K = key(-1, 1, -1), key(-1, -1, -1)
local FUEL_VALUE = { ["minecraft:coal"] = 80, ["minecraft:coal_block"] = 800, ["minecraft:charcoal"] = 80 }
FUEL = "minecraft:" .. FUEL
local chests = { [OUTPUT_K] = { inv = {}, size = 100000 }, [FUEL_K] = { inv = {}, size = 27, endless = true } }
for i = 1, 27 do chests[FUEL_K].inv[i] = { name = FUEL, count = 64 } end
-- SIM_FUELCHEST="N@T": only N fuel items; the player refills it at T
local fc_n, fc_t = (env("FUELCHEST") or ""):match("^(%d+)@(%d+)$")
if fc_n then
  local c = chests[FUEL_K]
  c.inv, c.endless, c.refill_at = {}, false, tonumber(fc_t)
  insert(c.inv, 27, FUEL, tonumber(fc_n), 1)
end
-- SIM_NOOUTPUT="T1-T2": something that isn't an inventory sits above the service turtle
local no1, no2 = (env("NOOUTPUT") or ""):match("^(%d+)%-(%d+)$")
local function output_gone() return no1 and now >= tonumber(no1) and now < tonumber(no2) end

---------------------------------------------------------------------------
-- textutils, like CC: Tweaked's (repeated tables are an error)
---------------------------------------------------------------------------
function serialize(v, opts, seen)
  local t = type(v)
  seen = seen or {}
  if t == "table" then
    if seen[v] then error("Cannot serialize table with " .. (seen[v] == 1 and "recursive" or "repeated") .. " entries", 0) end
    seen[v] = 1
    local parts = {}
    for k, x in pairs(v) do
      parts[#parts + 1] = (type(k) == "string" and string.format("[%q]", k) or ("[" .. tostring(k) .. "]"))
        .. "=" .. serialize(x, opts, seen)
    end
    if next(v) ~= nil then seen[v] = 2 else seen[v] = nil end
    return "{" .. table.concat(parts, ",") .. "}"
  elseif t == "string" then return string.format("%q", v)
  elseif t == "number" then return string.format("%.17g", v)
  elseif t == "boolean" or t == "nil" then return tostring(v) end
  error("Cannot serialize type " .. t, 0)
end
function unserialize(text)
  local fn = load("return " .. text, "unserialize", "t", {})
  if not fn then return nil end
  local ok, r = pcall(fn)
  if ok then return r end
end
function deepcopy(v)
  if type(v) ~= "table" then
    if type(v) == "function" then return nil end
    return v
  end
  local r = {}
  for k, x in pairs(v) do r[deepcopy(k)] = deepcopy(x) end
  return r
end

---------------------------------------------------------------------------
-- Advanced Monitor: remembers text and colors, checks the redraw rules
---------------------------------------------------------------------------
local COLORS = { white = 1, orange = 2, magenta = 4, lightBlue = 8, yellow = 16, lime = 32,
  pink = 64, gray = 128, lightGray = 256, cyan = 512, purple = 1024, blue = 2048, brown = 4096,
  green = 8192, red = 16384, black = 32768 }
local HEX = {}
do local i = 0; for _, n in ipairs({ "white", "orange", "magenta", "lightBlue", "yellow", "lime", "pink", "gray",
  "lightGray", "cyan", "purple", "blue", "brown", "green", "red", "black" }) do HEX[COLORS[n]] = string.format("%x", i); i = i + 1 end end

local redraw = { last = -math.huge, too_soon = 0, wasted = 0, batches = 0, rows = 0 }
function make_monitor(bw, bh)
  local m, scale, w, h = {}, 1, 0, 0
  local buf, cx, cy, fg, bg = {}, 1, 1, "0", "f"
  local touched, cleared = {}, false -- rows written in this batch: [y] = the row before
  m.overflows = 0
  local function blank() return { t = string.rep(" ", w), f = string.rep("0", w), b = string.rep("f", w) } end
  local function resize()
    w = math.floor((bw - 0.3125) * 64 / (6 * scale) + 0.5)
    h = math.floor((bh - 0.3125) * 64 / (9 * scale) + 0.5)
    buf = {}
    for y = 1, h do buf[y] = blank() end
  end
  resize()
  local function row_sig(y) local r = buf[y]; return r and (r.t .. r.f .. r.b) or "" end
  -- all monitor calls made at one moment are one redraw
  local function batch()
    if redraw.at ~= now then
      m.finish()
      if now - redraw.last < 0.99 then
        redraw.too_soon = redraw.too_soon + 1
        log("MONITOR", string.format("redraw only %.2f s after the last one", now - redraw.last))
      end
      redraw.last, redraw.at = now, now
      redraw.batches = redraw.batches + 1
    end
  end
  function m.finish()
    for y, old in pairs(touched) do
      redraw.rows = redraw.rows + 1
      if not cleared and old == row_sig(y) then
        redraw.wasted = redraw.wasted + 1
        log("MONITOR", "row " .. y .. " redrawn without a change: " .. buf[y].t)
      end
    end
    touched, cleared = {}, false
  end
  function m.setTextScale(s)
    assert(s >= 0.5 and s <= 5 and s * 2 == math.floor(s * 2), "bad text scale")
    if s ~= scale then scale = s; resize(); cleared = true end
  end
  function m.getSize() return w, h end
  function m.isColor() return true end
  function m.setCursorPos(x, y) cx, cy = x, y end
  function m.setTextColor(c) fg = assert(HEX[c], "bad color") end
  function m.setBackgroundColor(c) bg = assert(HEX[c], "bad color") end
  function m.write(s)
    s = tostring(s)
    if cx + #s - 1 > w then m.overflows = m.overflows + 1 end
    local r = buf[cy]
    if r and cx >= 1 then
      touched[cy] = touched[cy] or row_sig(cy)
      s = s:sub(1, math.max(0, w - cx + 1))
      local function put(line, x) return line:sub(1, cx - 1) .. x .. line:sub(cx + #x) end
      r.t, r.f, r.b = put(r.t, s), put(r.f, fg:rep(#s)), put(r.b, bg:rep(#s))
    end
    cx = cx + #s
  end
  function m.clear() cleared = true; for y = 1, h do buf[y] = blank() end end
  for _, name in ipairs({ "setTextScale", "setCursorPos", "setTextColor", "setBackgroundColor", "write", "clear" }) do
    local fn = m[name]
    m[name] = function(...) batch(); count("control", "mon"); return fn(...) end
  end
  function m.find(label, nth)
    nth = nth or 1
    for y = 1, h do
      local from = 1
      while true do
        local i = buf[y].t:find(label, from, true)
        if not i then break end
        nth = nth - 1
        if nth == 0 then return i + math.floor(#label / 2), y end
        from = i + 1
      end
    end
  end
  function m.dump()
    local out = { string.format("monitor %dx%d blocks, text scale %s -> %dx%d characters", bw, bh, tostring(scale), w, h),
      "+" .. string.rep("-", w) .. "+" }
    for y = 1, h do out[#out + 1] = "|" .. buf[y].t .. "|" end
    out[#out + 1] = out[2]
    return table.concat(out, "\n")
  end
  return m
end
local mw, mh = (env("MONITOR") or "6x5"):match("(%d+)x(%d+)")
local monitor = make_monitor(tonumber(mw), tonumber(mh))

---------------------------------------------------------------------------
-- Computers
---------------------------------------------------------------------------
local computers, by_name = {}, {}
local DIRS = { [0] = { 0, 1 }, [1] = { 1, 0 }, [2] = { 0, -1 }, [3] = { -1, 0 } }
local KEYS = { enter = 257, s = 83, q = 81, u = 85, c = 67, l = 76 }

function read_host(name)
  local h = assert(io.open("../" .. name, "rb"))
  local text = h:read("*a")
  h:close()
  -- (the chunk size is fixed at 16; tests use smaller ones)
  text = text:gsub("local CHUNK = 16", "local CHUNK = " .. SIZE)
  return text
end
local UPDATE_MARK = "\n-- simulated update\n"

-- World clock: saved with the world, stands still while the game is closed
local world_offset = 0
local function world_now() return now - world_offset + 3000 end

local fell = 0
local ground = 0
local trashed, trash_dumps, dug_by_name = {}, {}, {}
local attacks, mobs, mob_plan = 0, {}, {}
-- SIM_MOB="lane1@600@200": at 600 s something that can't be pushed is in the
-- way of lane 1, for 200 s (no second time = until it's killed)
for name, at, life in (env("MOB") or ""):gmatch("(%w+)@(%d+)@?(%d*)") do
  mob_plan[name] = { at = tonumber(at), life = tonumber(life) }
end
local entered = {}       -- chunks a turtle has been in
local fuel_wasted = 0
local refused_moves = 0
local save_chunk         -- (below)

-- gravel and sand: fall into an emptied cell a moment later
local WORLD = { name = "WORLD" }
function settle(k)
  local x, y, z = unkey(k)
  schedule(now + 0.3, WORLD, { function()
    local low = y
    if get_block(k) or turtles_at[k] then return end
    while low > FLOOR do
      local b, kk = get_block(key(x, low - 1, z)), key(x, low - 1, z)
      if (b and not FLUID[b]) or turtles_at[kk] then break end
      low = low - 1
    end
    local from = y + 1
    while FALLS[get_block(key(x, from, z)) or ""] do
      set_block(key(x, low, z), get_block(key(x, from, z)))
      set_block(key(x, from, z), nil)
      fell = fell + 1
      low, from = low + 1, from + 1
    end
  end })
end

function make_parallel(os_api)
  local function run_until(routines, limit)
    local filters, event, living, n = {}, {}, #routines, #routines
    while true do
      for i = 1, n do
        local r = routines[i]
        if r and (filters[r] == nil or filters[r] == event[1] or event[1] == "terminate") then
          local ok, param = coroutine.resume(r, unpack(event, 1, event.n or #event))
          if not ok then error(param, 0) end
          filters[r] = param
          if coroutine.status(r) == "dead" then
            routines[i] = nil
            living = living - 1
            if living <= limit then return i end
          end
        end
      end
      event = { os_api.pullEventRaw() }
      event.n = table.maxn(event)
    end
  end
  local function make(fns)
    local rs = {}
    for i, f in ipairs(fns) do rs[i] = coroutine.create(f) end
    return rs
  end
  return {
    waitForAny = function(...) local rs = make({ ... }); return run_until(rs, #rs - 1) end,
    waitForAll = function(...) run_until(make({ ... }), 0) end,
  }
end

local GPS_HOSTS = {}
for i = 1, 4 do GPS_HOSTS[i] = { name = "gps" .. i } end
-- SIM_NOGPS="T1-T2": the GPS computers don't answer in that time
local ng1, ng2 = (env("NOGPS") or ""):match("^(%d+)%-(%d+)$")

-- every radio transmission: nobody may send twice within a second
function transmitted(c, what)
  count(c.name, "net")
  if c.last_net and now - c.last_net < 0.99 then
    fatal(string.format("%s sent %s only %.2f s after its last message (%s)", c.name, what, now - c.last_net, c.last_what))
  end
  c.last_net, c.last_what = now, what
  by_cmd[what] = (by_cmd[what] or 0) + 1
  local sec = math.floor(now)
  sec_cmds[sec] = sec_cmds[sec] or {}
  table.insert(sec_cmds[sec], c.name .. ":" .. what)
end

local function new_computer(o)
  local c = { id = #computers + 1, name = o.name, is_turtle = o.turtle, x = o.x, y = o.y, z = o.z,
    facing = o.facing or 0, inv = o.inv or {}, slot = 1, fuel = 0, files = o.files or {}, input = o.input or {},
    gen = 0, moves = 0, dropped = 0, settings = o.settings or {}, lane = o.lane, boots = 0 }
  c.saved_settings = deepcopy(c.settings)
  computers[c.id], by_name[c.name] = c, c
  if c.is_turtle then turtles_at[key(c.x, c.y, c.z)] = c end

  local timer_id = 0
  local os_api = {}
  function os_api.startTimer(t)
    timer_id = timer_id + 1
    timers[timer_id] = schedule(now + math.max(math.ceil(t * 20 - 0.001) / 20, 0.05), c, { "timer", timer_id, gen = c.gen })
    timers[timer_id - 200] = nil
    return timer_id
  end
  local timers = {}
  function os_api.cancelTimer(id) if timers[id] then timers[id].comp = { gen = -1 } end end
  function os_api.pullEventRaw(filter) return coroutine.yield(filter) end
  function os_api.pullEvent(filter) return coroutine.yield(filter) end
  function os_api.clock() return math.floor((now - (c.boot_at or 0)) * 20 + 0.5) / 20 end
  function os_api.time() return FROZEN and 7.25 or (world_now() / 50) % 24 end
  function os_api.day() return FROZEN and 3 or math.floor(world_now() / 1200) + 1 end
  function os_api.epoch(what) assert(what == "utc"); return 1.7e12 + math.floor(now * 1000) end
  function os_api.getComputerID() return c.id end
  function os_api.reboot()
    log(c.name, "<reboots itself>")
    schedule(now + 0.05, c, { "__reboot", 1 })
    while true do coroutine.yield("__never") end
  end
  function os_api.queueEvent(...) schedule(now, c, { gen = c.gen, ... }) end
  local function sleep(t)
    local id = os_api.startTimer(t or 0)
    repeat local _, p = os_api.pullEvent("timer") until p == id
  end
  os_api.sleep = sleep

  local rednet = {}
  function rednet.open() c.radio = true end
  function rednet.isOpen() return c.radio end
  local function deliver(target, msg, proto)
    if target and target ~= c and target.running_now and target.radio then
      count(target.name, "recv")
      if env("LOSE") and hash(qseq, math.floor(now * 20), c.id, 9) < tonumber(env("LOSE")) then
        log("RADIO", "lost " .. tostring(msg.cmd) .. " from " .. c.name .. " to " .. target.name)
        return
      end
      schedule(now + 0.05, target, { "rednet_message", c.id, deepcopy(msg), proto, gen = target.gen })
    end
  end
  function rednet.send(id, msg, proto)
    assert(c.radio, "No open modem")
    transmitted(c, tostring(msg.cmd))
    deliver(computers[id], msg, proto)
    return true
  end
  function rednet.broadcast(msg, proto)
    assert(c.radio, "No open modem")
    transmitted(c, tostring(msg.cmd) .. "*")
    broadcasts[#broadcasts + 1] = { t = now, who = c.name, cmd = tostring(msg.cmd), hello = msg.hello ~= nil }
    for _, t in ipairs(computers) do deliver(t, msg, proto) end
  end
  function rednet.receive(proto, timeout)
    if type(proto) == "number" and timeout == nil then proto, timeout = nil, proto end
    local timer = timeout and os_api.startTimer(timeout)
    while true do
      local ev, p1, p2, p3 = os_api.pullEvent(not timer and "rednet_message" or nil)
      if ev == "rednet_message" then
        if proto == nil or p3 == proto then return p1, p2, p3 end
      elseif ev == "timer" and p1 == timer then return nil end
    end
  end

  local gps = {}
  function gps.locate(timeout)
    transmitted(c, "GPS ping")
    if ng1 and now >= tonumber(ng1) and now < tonumber(ng2) then sleep(timeout or 2) return nil end
    for _, h in ipairs(GPS_HOSTS) do
      count(h.name, "recv")
      transmitted(h, "GPS answer")
      count(c.name, "recv")
    end
    local x, y, z = c.x + HOME_X, c.y + HOME_Y, HOME_Z - c.z
    sleep(0.1)
    return x, y, z
  end

  -- Turtle: a command takes effect one tick after it's issued; the program
  -- hears back when it's done. A restart before the effect loses it.
  local op_id = 0
  local function op(duration, fn)
    count(c.name, "turtle")
    op_id = op_id + 1
    local my = op_id
    schedule(now + 0.05, c, { "__effect", fn, my, math.max(duration - 0.05, 0), gen = c.gen })
    while true do
      local ev = { coroutine.yield("turtle_response") }
      if ev[2] == my then return ev[3], ev[4] end
    end
  end
  local function front(dir)
    if dir == "u" then return c.x, c.y + 1, c.z end
    if dir == "d" then return c.x, c.y - 1, c.z end
    local d = DIRS[dir == "b" and (c.facing + 2) % 4 or c.facing]
    return c.x + d[1], c.y, c.z + d[2]
  end
  -- In CC: Tweaked everything except a move LOADS the chunk it looks at
  local function no_peeking(x, z, what)
    if not is_loaded(x, z) then
      fatal(c.name .. " " .. what .. " into chunk " .. chunk_id(x, z) .. ", which isn't loaded: the game would load it")
    end
  end

  local function move(dir)
    return op(0.4, function() -- (the order of the checks: TurtleMoveCommand)
      local nx, ny, nz = front(dir)
      local k = key(nx, ny, nz)
      if ny < FLOOR then return false, "Too low to move" end
      if not is_loaded(nx, nz) then
        refused_moves = refused_moves + 1
        return false, "Cannot leave loaded world"
      end
      local plan = mob_plan[c.name]
      if plan and not plan.done and now >= plan.at and dir == "f" and ny < -5 and not get_block(k) and not turtles_at[k] then
        plan.done = true
        mobs[k] = { hp = 4, gone = plan.life and now + plan.life }
        log("MOB", "in the way of " .. c.name .. " at " .. kstr(k))
      end
      local mob = mobs[k]
      if mob and mob.gone and now >= mob.gone then mobs[k], mob = nil, nil end
      local b = get_block(k)
      if (b and not FLUID[b]) or turtles_at[k] or mob then return false, "Movement obstructed" end
      if c.fuel < 1 then return false, "Out of fuel" end
      if c.name == "service" then
        if not in_control(nx, nz) and not (nz <= 0) then fatal("service left the home row: " .. kstr(k)) end
      elseif protected(nx, nz) then
        fatal(c.name .. " entered a PROTECTED spot " .. kstr(k))
      elseif not in_plan(nx, nz) then
        fatal(c.name .. " left the planned rings: " .. kstr(k))
      end
      if ny > 0 then fatal(c.name .. " went above the home row: " .. kstr(k)) end
      local from = chunk_id(c.x, c.z)
      turtles_at[key(c.x, c.y, c.z)] = nil
      c.x, c.y, c.z = nx, ny, nz
      turtles_at[k] = c
      if b then set_block(k, nil) end
      c.fuel = c.fuel - 1
      c.moves = c.moves + 1
      entered[chunk_id(nx, nz)] = true
      if env("TRACE") == c.name then log(c.name, "at " .. kstr(k)) end
      if CRASHMODE == "chunks" and chunk_id(nx, nz) ~= from then save_chunk(from); save_chunk(chunk_id(nx, nz)) end
      return true
    end)
  end
  local function turn(by)
    return op(0.4, function() c.facing = (c.facing + by) % 4; return true end)
  end
  local function detect(dir)
    return op(0.05, function()
      local x, y, z = front(dir)
      no_peeking(x, z, "looked")
      local b = get_block(key(x, y, z))
      return (b ~= nil and not FLUID[b]) or turtles_at[key(x, y, z)] ~= nil
    end)
  end
  local function inspect(dir)
    return op(0.05, function()
      local x, y, z = front(dir)
      no_peeking(x, z, "looked")
      local k = key(x, y, z)
      if turtles_at[k] then return true, { name = "computercraft:turtle_advanced", state = {}, tags = {} } end
      local b = get_block(k)
      if not b then return false, "No block to inspect" end
      return true, { name = b, state = {}, tags = deepcopy(SPEC[b] and SPEC[b].tags or {}) }
    end)
  end
  local function dig(dir)
    return op(0.4, function()
      local x, y, z = front(dir)
      local k = key(x, y, z)
      if c.name == "service" then fatal("the service turtle has no pickaxe but tried to dig") end
      no_peeking(x, z, "dug")
      if turtles_at[k] then fatal(c.name .. " DUG TURTLE " .. turtles_at[k].name) return true end
      local b = get_block(k)
      if not b or FLUID[b] then return false, "Nothing to dig here" end
      local spec = SPEC[b]
      if spec and spec.solid then return false, "Cannot break unbreakable block" end
      if env("CLAIMED") then
        local t1, t2 = env("CLAIMED"):match("(%d+)%-(%d+)")
        if now >= tonumber(t1) and now < tonumber(t2) then return false, "Cannot break protected block" end
      end
      if spec and spec.never then fatal(c.name .. " DUG " .. b .. " at " .. kstr(k)) end
      if spec and spec.hard then fatal(c.name .. " DESTROYED " .. b .. " (no drop with this pickaxe) at " .. kstr(k)) end
      if b ~= TRASH and (not in_plan(x, z) or y > 0) then fatal(c.name .. " dug outside the planned rings: " .. b .. " at " .. kstr(k)) end
      set_block(k, nil)
      if env("TRACE") == c.name then log(c.name, "dug " .. b .. " " .. kstr(k)) end
      dug_by_name[b] = (dug_by_name[b] or 0) + 1
      local left = insert(c.inv, 16, DROPS[b] or b, DROP_N[b] or 1, DIGSLOT1 and 1 or c.slot)
      if left > 0 then
        ground = ground + left
        fatal(c.name .. " dug with a full inventory: " .. b .. " fell on the ground")
      end
      if FALLS[get_block(key(x, y + 1, z)) or ""] then settle(k) end
      -- next to lava: stone may form here (lava meets water)
      if COBBLE > 0 and b ~= TRASH and not formed[k] and hash(x, y, z, 8) < COBBLE then
        for _, d in ipairs({ { 1, 0, 0 }, { -1, 0, 0 }, { 0, 1, 0 }, { 0, 0, 1 }, { 0, 0, -1 } }) do
          if get_block(key(x + d[1], y + d[2], z + d[3])) == "minecraft:lava" then
            formed[k] = true
            schedule(now + 1.5 + hash(x, y, z, 10) * 20, WORLD, { function()
              if not get_block(k) and not turtles_at[k] then set_block(k, "minecraft:cobblestone") end
            end })
            break
          end
        end
      end
      return true
    end)
  end
  local function container(x, y, z)
    local k = key(x, y, z)
    if turtles_at[k] then return turtles_at[k].inv, 16 end
    if chests[k] and not (k == OUTPUT_K and output_gone()) then return chests[k].inv, chests[k].size, chests[k] end
    if get_block(k) == TRASH then return "trash" end
  end
  local function drop(dir, n)
    return op(0.05, function()
      local s = c.inv[c.slot]
      if not s then return false, "No items to drop" end
      n = math.min(n or s.count, s.count)
      local x, y, z = front(dir)
      no_peeking(x, z, "dropped")
      local inv, size = container(x, y, z)
      local left = 0
      if inv == "trash" then
        trashed[s.name] = (trashed[s.name] or 0) + n
      elseif inv then
        if c.name == "service" and dir == "f" and not FUEL_VALUE[s.name] and s.name ~= TRASH then fatal("service gave a miner " .. s.name) end
        left = insert(inv, size, s.name, n, 1)
      else
        ground = ground + n
        fatal(c.name .. " dropped " .. n .. " " .. s.name .. " on the ground at " .. kstr(key(x, y, z)))
      end
      s.count = s.count - (n - left)
      if s.count == 0 then c.inv[c.slot] = nil end
      if n == left then return false, "No space for items" end
      return true
    end)
  end
  local function suck(dir)
    return op(0.05, function() -- (ForgeContainerTransfer.moveItem)
      local x, y, z = front(dir)
      no_peeking(x, z, "sucked")
      local src, size, chest = container(x, y, z)
      if not src or src == "trash" then return false, "No items to take" end
      if chest and chest.refill_at and now >= chest.refill_at then
        chest.refill_at, chest.endless = nil, true
        for i = 1, 27 do chest.inv[i] = { name = FUEL, count = 64 } end
      end
      local name, moved
      for i = 1, size do
        local st = src[i]
        if st and (not name or st.name == name) then
          name, moved = st.name, moved or 0
          local want = math.min(64 - moved, st.count)
          local left = insert(c.inv, 16, name, want, c.slot)
          moved = moved + want - left
          if not (chest and chest.endless) then
            st.count = st.count - (want - left)
            if st.count == 0 then src[i] = nil end
          end
          if left > 0 or moved >= 64 then break end
        end
      end
      if not name then return false, "No items to take" end
      if moved == 0 then return false, "No space for items" end
      return true
    end)
  end
  local function attack(dir)
    return op(0.4, function()
      local k = key(front(dir))
      attacks = attacks + 1
      if not ATTACK then fatal(c.name .. " attacked, but attacking is off") end
      local mob = mobs[k]
      if not mob then return false, "Nothing to attack here" end
      mob.hp = mob.hp - 1
      if mob.hp <= 0 then mobs[k] = nil end
      return true
    end)
  end
  local function place(dir)
    return op(0.05, function()
      local s = c.inv[c.slot]
      local x, y, z = front(dir)
      no_peeking(x, z, "placed")
      local k = key(x, y, z)
      local b = get_block(k)
      if not s then return false, "No items to place" end
      if (b and not FLUID[b]) or turtles_at[k] or mobs[k] then return false, "Cannot place block here" end
      if s.name ~= TRASH then fatal(c.name .. " placed " .. s.name) end
      set_block(k, s.name)
      trash_dumps[c.name] = (trash_dumps[c.name] or 0) + 1
      s.count = s.count - 1
      if s.count == 0 then c.inv[c.slot] = nil end
      return true
    end)
  end

  local function slot_ok(n) assert(n == math.floor(n) and n >= 1 and n <= 16, "Slot number " .. tostring(n) .. " out of range") return n end
  local turtle = {
    forward = function() return move("f") end, back = function() return move("b") end,
    up = function() return move("u") end, down = function() return move("d") end,
    turnRight = function() return turn(1) end, turnLeft = function() return turn(3) end,
    select = function(n) slot_ok(n); return op(0.05, function() c.slot = n; return true end) end,
    getSelectedSlot = function() return c.slot end,
    getItemCount = function(n) local s = c.inv[slot_ok(n or c.slot)]; return s and s.count or 0 end,
    getItemSpace = function(n) local s = c.inv[slot_ok(n or c.slot)]; return s and 64 - s.count or 64 end,
    getItemDetail = function(n) local s = c.inv[slot_ok(n or c.slot)]; return s and { name = s.name, count = s.count } or nil end,
    getFuelLevel = function() return c.fuel end, getFuelLimit = function() return 100000 end,
    transferTo = function(to, n)
      slot_ok(to)
      return op(0.05, function()
        local s = c.inv[c.slot]
        if not s then return false end
        local want = math.min(n or s.count, s.count)
        local t = c.inv[to]
        if to == c.slot then return true end
        if t and (t.name ~= s.name or t.count >= 64) then return false, "No space for items" end
        local mv = math.min(want, t and 64 - t.count or 64)
        if t then t.count = t.count + mv else c.inv[to] = { name = s.name, count = mv } end
        s.count = s.count - mv
        if s.count == 0 then c.inv[c.slot] = nil end
        return true
      end)
    end,
    refuel = function(n)
      return op(0.05, function()
        local s = c.inv[c.slot]
        if not s then return false, "No items to combust" end
        if not FUEL_VALUE[s.name] then return false, "Items not combustible" end
        n = math.min(n or s.count, s.count)
        c.fuel = c.fuel + n * FUEL_VALUE[s.name]
        if c.fuel > 100000 then fuel_wasted = fuel_wasted + c.fuel - 100000; c.fuel = 100000 end
        s.count = s.count - n
        if s.count == 0 then c.inv[c.slot] = nil end
        return true
      end)
    end,
  }
  for suffix, dir in pairs({ [""] = "f", Up = "u", Down = "d" }) do
    turtle["dig" .. suffix] = function() return dig(dir) end
    turtle["detect" .. suffix] = function() return detect(dir) end
    turtle["inspect" .. suffix] = function() return inspect(dir) end
    turtle["drop" .. suffix] = function(n) return drop(dir, n) end
    turtle["suck" .. suffix] = function() return suck(dir) end
    turtle["place" .. suffix] = function() return place(dir) end
    turtle["attack" .. suffix] = function() return attack(dir) end
  end

  local function out(...)
    local parts = {}
    for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
    log(c.name, table.concat(parts, " "))
  end
  local term = setmetatable({ getSize = function() return 51, 19 end, isColor = function() return true end },
    { __index = function() return function() end end })
  local function modem_type(side) return side == "right" end
  local function types(side) -- CC: Tweaked: a block can have several types
    if modem_type(side) then return { "modem" } end
    if o.monitor and side == "top" then return { "monitor" } end
    if c.is_turtle and (side == "top" or side == "bottom" or side == "front") then
      local x, y, z = front(({ top = "u", bottom = "d", front = "f" })[side])
      local k = key(x, y, z)
      if turtles_at[k] then return { "turtle" } end
      if k == OUTPUT_K and output_gone() then return {} end
      if chests[k] then return { "minecraft:chest", "inventory" } end
    end
    return {}
  end
  local peripheral = {
    getNames = function() return o.monitor and { "right", "top" } or { "right" } end,
    getType = function(side) return unpack(types(side)) end,
    hasType = function(side, t)
      local ts = types(side)
      if #ts == 0 then return nil end
      for _, x in ipairs(ts) do if x == t then return true end end
      return false
    end,
    wrap = function(side) if o.monitor and side == "top" then return monitor end end,
    call = function(side, method)
      if modem_type(side) and method == "isWireless" then return true end
      error("sim: peripheral.call " .. tostring(method))
    end,
  }

  local fs = {}
  function fs.exists(p)
    if c.files[p] then return true end
    for name in pairs(c.files) do if name:sub(1, #p + 1) == p .. "/" then return true end end
    return false
  end
  function fs.delete(p)
    c.files[p] = nil
    for name in pairs(deepcopy(c.files)) do if name:sub(1, #p + 1) == p .. "/" then c.files[name] = nil end end
  end
  function fs.makeDir() end
  function fs.getSize(p) return #assert(c.files[p], "No such file") end
  function fs.getName(p) return p:match("([^/]+)$") or p end
  function fs.move(a, b)
    assert(c.files[a], "No such file"); assert(not c.files[b], "File exists")
    c.files[b], c.files[a] = c.files[a], nil
  end
  function fs.copy(a, b)
    assert(c.files[a], "No such file"); assert(not c.files[b], "File exists")
    count(c.name, "file")
    c.files[b] = c.files[a]
  end
  function fs.open(path, mode)
    if mode == "r" then
      local content = c.files[path]
      if not content then return nil, "No such file" end
      local pos = 1
      return {
        readLine = function()
          if pos > #content then return nil end
          local nl = content:find("\n", pos, true) or (#content + 1)
          local line = content:sub(pos, nl - 1)
          pos = nl + 1
          return line
        end,
        readAll = function() local r = content:sub(pos); pos = #content + 1; return r end,
        close = function() end,
      }
    end
    assert(mode == "w" or mode == "a", "Unsupported mode")
    count(c.name, "file")
    if os.getenv("SIM_DEBUGFILES") then log("FILE", c.name .. " " .. path) end
    local parts = { mode == "a" and c.files[path] or "" }
    c.files[path] = parts[1]
    local function add(s)
      c.files[path] = c.files[path] .. s
      local used = 0
      for _, text in pairs(c.files) do used = used + #text end
      if used > 1000000 then error("Out of space", 0) end
      if c.name == "control" and path == "quarry.log" then
        local hf = io.open(OUT .. "quarry.log", "a"); hf:write(s); hf:close()
      end
    end
    return { write = function(s) add(tostring(s)) end, writeLine = function(s) add(tostring(s) .. "\n") end,
      flush = function() end, close = function() end }
  end

  -- the fake GitHub: this repo at commit HASH (SIM_UPDATE: with a mark added)
  local http = {}
  function http.get(url)
    http_gets[#http_gets + 1] = { t = now, who = c.name, url = url }
    sleep(0.2)
    local text
    if url:find("^https://api%.github%.com/repos/[^/]+/[^/]+/commits/atm10$") then
      text = HASH
    else
      local ref, name = url:match("^https://raw%.githubusercontent%.com/[^/]+/[^/]+/([^/]+)/([%w_]+)$")
      if not ref then return nil, "Not Found" end
      if ref ~= HASH then http_unpinned = http_unpinned + 1 end
      local ok, body = pcall(read_host, name)
      if not ok then return nil, "Not Found" end
      text = body .. ((UPDATE_AT and name ~= "Lists") and UPDATE_MARK or "")
    end
    return { readAll = function() return text end, close = function() end, getResponseCode = function() return 200 end }
  end
  function http.post(url, data)
    http_gets[#http_gets + 1] = { t = now, who = c.name, url = url }
    sleep(0.2)
    return { readAll = function() return "https://paste.rs/sim" end, close = function() end }
  end

  local settings = {}
  function settings.define() end
  function settings.get(name, default) local v = c.settings[name]; if v == nil then return default end return v end
  function settings.set(name, v) c.settings[name] = v end
  function settings.save() count(c.name, "file"); c.saved_settings = deepcopy(c.settings) return true end

  local shell = {}
  c.running = {}
  function shell.getRunningProgram() return c.running[#c.running] end
  local fenv
  local function run_program(p, ...)
    local code = c.files[p]
    if not code then log(c.name, "No such program " .. tostring(p)) return false end
    local fn, err = load(code, "=" .. p, "t", fenv)
    if not fn then fatal(c.name .. ": " .. err) return false end
    c.running[#c.running + 1] = p
    local ok, e = xpcall(fn, function(e) return tostring(e) .. "\n" .. debug.traceback("", 2) end, ...)
    c.running[#c.running] = nil
    if not ok then fatal(c.name .. " program '" .. p .. "' crashed: " .. tostring(e)) end
    return ok
  end
  shell.run = run_program

  -- Only what CC: Tweaked really has (Lua 5.2: no setfenv; use load, table.unpack)
  local tbl = {}
  for k, v in pairs(table) do tbl[k] = v end
  tbl.unpack, tbl.maxn, tbl.getn = unpack, nil, nil
  fenv = { turtle = c.is_turtle and turtle or nil, rednet = rednet, os = os_api, sleep = sleep,
    parallel = make_parallel(os_api), print = out, printError = out, write = function() end, term = term, read = function()
      return table.remove(c.input, 1) or "" end,
    redstone = { getSides = function() return { "top", "bottom", "left", "right", "front", "back" } end },
    peripheral = peripheral, colors = COLORS, keys = KEYS, gps = gps, http = http, fs = fs, shell = shell, settings = settings,
    textutils = { serialize = function(v, op_) return serialize(v, op_) end, unserialize = unserialize,
      formatTime = function(t) return string.format("%d:%02d", math.floor(t), math.floor((t % 1) * 60)) end,
      urlEncode = function(s) return (s:gsub("[^%w%-_%.~]", function(ch) return string.format("%%%02X", ch:byte()) end)) end },
    load = load, math = math, string = string, table = tbl, coroutine = coroutine, ipairs = ipairs, pairs = pairs,
    next = next, type = type, select = select, tostring = tostring, tonumber = tonumber, error = error, assert = assert,
    pcall = pcall, setmetatable = setmetatable, getmetatable = getmetatable }
  fenv.rs, fenv._G = fenv.redstone, fenv

  function c.stop()
    c.running_now, c.radio, c.filter = false, false, nil
    c.gen = c.gen + 1 -- commands, timers and messages under way are lost
  end
  function c.start()
    c.stop()
    c.boot_at, c.running_now, c.boots, c.running = now, true, c.boots + 1, {}
    c.last_net = c.last_net -- (the limit counts across a reboot)
    c.settings = deepcopy(c.saved_settings)
    c.co = coroutine.create(function() return run_program(unpack(o.boot)) end)
    WATCH_MAIN[c.co] = true
  end
  return c
end

local function resume(c, ...)
  local ok, filter = coroutine.resume(c.co, ...)
  if not ok then
    fatal(c.name .. " CRASHED: " .. tostring(filter))
    c.running_now = false
  elseif coroutine.status(c.co) == "dead" then
    c.running_now = false
    log(c.name, "<program ended>")
  else c.filter = filter end
end

---------------------------------------------------------------------------
-- Scenario
---------------------------------------------------------------------------
os.remove(OUT .. "quarry.log")
local JOIN = read_host("Join")
local service = new_computer({ name = "service", turtle = true, x = -1, y = 0, z = -1,
  files = DEPLOY and { boot = JOIN } or { s = read_host("ServiceTurtle") },
  boot = DEPLOY and { "boot", "service" } or { "s" } })
local miners = {}
for lane = 0, LANES - 1 do
  local inv = {}
  -- (the player may put the trash can in any slot)
  if not NOTRASH then inv[lane % 2 == 0 and 16 or 3] = { name = TRASH, count = 1 } end
  miners[#miners + 1] = new_computer({ name = "lane" .. lane, turtle = true, x = lane, y = 0, z = 0, lane = lane, inv = inv,
    files = DEPLOY and { boot = JOIN } or { m = read_host("TurtleTest1") },
    boot = DEPLOY and { "boot", "miner", tostring(lane) } or { "m", tostring(lane) } })
end
local control = new_computer({ name = "control", monitor = true, boot = { "c" },
  files = { c = read_host("ControlCPU"), ["live/m"] = read_host("TurtleTest1"), ["live/s"] = read_host("ServiceTurtle"),
    lists = read_host("Lists") },
  settings = { ["quarry.rings"] = RINGS, ["quarry.max_chunks"] = MAX_CHUNKS, ["quarry.attack"] = ATTACK and true or false } })
for _, c in ipairs(computers) do entered[chunk_id(c.x or 0, c.z or -1)] = true end

for _, c in ipairs(computers) do schedule(0, c, { "__start" }) end
local START_AT = envn("START", 60)
local function press(t, k) schedule(t, control, { "key", k, false }) end
press(START_AT, KEYS.enter)
if AGAIN_AT then press(AGAIN_AT, KEYS.enter) end
if STOP_AT then press(STOP_AT, KEYS.s) end
if UPDATE_AT then press(UPDATE_AT, KEYS.u); press(UPDATE_AT + 120, KEYS.enter) end
if env("LKEY") then press(envn("LKEY"), KEYS.l) end
local touch_misses = 0
local function touch(t, label, nth) schedule(t, control, { "__touch", label, nth or 1 }) end
if RECALL_AT then touch(RECALL_AT, " RECALL "); touch(RECALL_AT + 2, "RECALL?") end
for t, label, nth in (env("TOUCH") or ""):gmatch("([%d%.]+):([^,#]+)#?(%d*)") do touch(tonumber(t), label, tonumber(nth)) end

-- SIM_EVENTS="who@T,...": who = a computer (restarts alone), all (the player
-- leaves the world and rejoins) or crash (the game crashes)
local events, crashes = 0, 0
for who, at in (env("EVENTS") or ""):gmatch("(%w+)@([%d%.]+)") do
  events = events + 1
  assert(who == "all" or who == "crash" or by_name[who], "no computer named " .. who)
  schedule(tonumber(at), WORLD, { "__event", who })
end
for _, u in ipairs(unloaded) do -- turtles in a chunk that unloads stop; they boot when it's back
  schedule(u.from, WORLD, { function()
    for _, c in ipairs(computers) do
      if c.x and chunk_id(c.x, c.z) == u.ch and now > 0 then c.stop(); c.frozen = true; log(c.name, "<chunk unloaded>") end
    end
  end })
  schedule(u.to, WORLD, { function()
    for _, c in ipairs(computers) do if c.frozen then c.frozen = nil; schedule(now, c, { "__start" }) end end
  end })
end

---------------------------------------------------------------------------
-- Saving the world, crashing, restarting
---------------------------------------------------------------------------
-- CRASHMODE "whole": everything goes back to one autosave (every AUTOSAVE s).
-- "chunks": like today's Minecraft: every changed chunk is written about
-- every 10 s, each at its own time, but the clock (level.dat) only every 5
-- minutes: after a crash the clock is far behind the blocks.
local saved_clock = world_now()
function save_chunk(ch)
  undo[ch] = nil
  for _, c in ipairs(computers) do
    if c.is_turtle and chunk_id(c.x, c.z) == ch then
      c.snap = { x = c.x, y = c.y, z = c.z, facing = c.facing, fuel = c.fuel, inv = copy_inv(c.inv), slot = c.slot }
    end
  end
  for k, chest in pairs(chests) do
    local x, _, z = unkey(k)
    if chunk_id(x, z) == ch then
      if k == OUTPUT_K then chest.snap = nil end
      chest.snap = { inv = copy_inv(chest.inv), endless = chest.endless }
    end
  end
end
local function save_all()
  local all = {}
  for ch in pairs(undo) do all[ch] = true end
  for _, c in ipairs(computers) do if c.is_turtle then all[chunk_id(c.x, c.z)] = true end end
  all[chunk_id(-1, -1)] = true
  for ch in pairs(all) do save_chunk(ch) end
end
save_all()
local function autosave_tick()
  if CRASHMODE == "whole" then
    save_all()
    saved_clock = world_now()
    schedule(now + AUTOSAVE, WORLD, { autosave_tick })
  else
    local s = math.floor(now)
    for a = -RINGS, RINGS do for b = -RINGS, RINGS do
      if (s + a * 3 + b * 7) % 10 == 0 then save_chunk(a .. "," .. b) end
    end end
    if s % 300 == 0 then saved_clock = world_now() end
    schedule(now + 1, WORLD, { autosave_tick })
  end
end
schedule(AUTOSAVE, WORLD, { autosave_tick })

local DOWN = 20
local function reboot_all()
  -- everything boots in the same tick once the world is back
  for _, c in ipairs(computers) do c.stop(); schedule(now + DOWN, c, { "__start" }) end
  for i = hn, 1, -1 do -- (nothing in the world happens meanwhile)
    if heap[i].comp == WORLD then heap[i].t = heap[i].t end
  end
end
local function world_event(who)
  if who == "all" then
    log("SIM", "*** the player leaves the world and rejoins ***")
    world_offset = world_offset + DOWN
    reboot_all()
  elseif who == "crash" then
    crashes = crashes + 1
    log("SIM", "*** THE GAME CRASHES (" .. CRASHMODE .. ") ***")
    world_offset = now + DOWN + 3000 - saved_clock
    for _, u in pairs(undo) do for k, v in pairs(u) do blocks[k] = v.old end end
    undo = {}
    for k in pairs(turtles_at) do turtles_at[k] = nil end
    for _, c in ipairs(computers) do
      if c.is_turtle then
        local s = c.snap
        c.x, c.y, c.z, c.facing, c.fuel, c.slot, c.inv = s.x, s.y, s.z, s.facing, s.fuel, s.slot, copy_inv(s.inv)
        turtles_at[key(c.x, c.y, c.z)] = c
      end
    end
    for _, chest in pairs(chests) do chest.inv, chest.endless = copy_inv(chest.snap.inv), chest.snap.endless end
    reboot_all()
    save_all()
  else
    schedule(now, by_name[who], { "__reboot", 1 })
  end
end

---------------------------------------------------------------------------
-- Run
---------------------------------------------------------------------------
local function quarry_log() return control.files["quarry.log"] or "" end
local function runs_done() return select(2, quarry_log():gsub("All lanes are home", "")) end
local function miner_home(m)
  return m.x == m.lane and m.y == 0 and m.z == 0 and m.facing == 0
    and not m.files[".quarry_state_a"] and not m.files[".quarry_state_b"]
end
local function updated(c, f) local t = c.files[f]; return t and t:sub(-#UPDATE_MARK) == UPDATE_MARK end
local last_event = 0
for at in (env("EVENTS") or ""):gmatch("@([%d%.]+)") do last_event = math.max(last_event, tonumber(at) + DOWN + 120) end
local function finished()
  if now < last_event then return false end
  if EXPECT == "refused" then return now > START_AT + 60 end
  if AGAIN_AT and runs_done() < 2 then return false end
  if runs_done() < 1 then return false end
  for _, m in ipairs(miners) do if not miner_home(m) then return false end end
  local a = unserialize(control.files[".quarry_run_a"] or "{}") or {}
  local b = unserialize(control.files[".quarry_run_b"] or "{}") or {}
  return not ((a.seq or 0) > (b.seq or 0) and a or b).started
end
local function snapshot(name)
  local f = io.open(OUT .. "monitor_" .. name .. ".txt", "w")
  f:write(monitor.dump(), "\n")
  f:close()
end
local snaps = { START_AT + 5, 300, 1000, 3000 }
local run_from, idle_from, done_at
local wall0, processed = os.clock(), 0

while #fatal_errors == 0 do
  processed = processed + 1
  if processed % 5000 == 0 and os.clock() - wall0 > WALL then fatal("gave up after " .. WALL .. " s of real time") break end
  local e = pop()
  if not e then break end
  now = e.t
  if snaps[1] and now >= snaps[1] then snapshot(table.remove(snaps, 1)) end
  if now > TIME_LIMIT then fatal("not finished after " .. TIME_LIMIT .. " s") break end
  if not run_from and now >= START_AT then run_from = now; phase = "run" end
  local c, ev = e.comp, e.ev
  if c == WORLD then
    if type(ev[1]) == "function" then ev[1]() else world_event(ev[2]) end
  elseif ev.gen and ev.gen ~= c.gen then -- (from before a restart: lost)
  elseif ev[1] == "__start" then
    if not c.frozen then c.start(); resume(c) end
  elseif ev[1] == "__reboot" then
    log(c.name, string.format("<RESTART at %s,%s,%s>", tostring(c.x), tostring(c.y), tostring(c.z)))
    c.stop()
    schedule(now + ev[2], c, { "__start" })
  elseif ev[1] == "__effect" then
    local a, b = ev[2]()
    schedule(now + ev[4], c, { "turtle_response", ev[3], a, b, gen = c.gen })
  else
    if ev[1] == "__touch" then
      local x, y = monitor.find(ev[2], ev[3])
      if x then ev = { "monitor_touch", "top", x, y } else
        touch_misses = touch_misses + 1
        log("SIM", "no '" .. ev[2] .. "' on the monitor to touch")
        ev = { "__none" }
      end
    end
    if c.running_now and (c.filter == nil or c.filter == ev[1]) then
      if phase == "idle" then c.wakes = (c.wakes or 0) + 1 end
      resume(c, unpack(ev, 1, table.maxn(ev)))
    end
  end
  if not idle_from then
    if (processed % 20 == 0) and finished() then
      idle_from, phase, done_at = now, "settling", now
    end
  elseif phase == "settling" and now >= idle_from + 60 then -- (last messages, going idle)
    idle_from, phase = now, "idle"
  elseif phase == "idle" and now >= idle_from + IDLE then break end
end
monitor.finish()
snapshot("final")

---------------------------------------------------------------------------
-- Report
---------------------------------------------------------------------------
local ok = #fatal_errors == 0
local function bad(text) ok = false; print("    ^ " .. text) end
print(string.format("Scenario: %d lanes, %d deep, rings 1-%d", LANES, DEPTH, RINGS))
print(string.format("Simulated: %.0f s, run %.0f s", now, (done_at or now) - (run_from or 0)))
for _, f in ipairs(fatal_errors) do print("    ^ FATAL: " .. f) end

for _, m in ipairs(miners) do
  local cargo, can, lines = 0, 0, {}
  for i = 1, 16 do
    local s = m.inv[i]
    if s then
      lines[#lines + 1] = i .. ":" .. s.name .. "x" .. s.count
      if s.name == TRASH then can = can + s.count elseif not FUEL_VALUE[s.name] then cargo = cargo + s.count end
    end
  end
  if not miner_home(m) then
    bad(string.format("%s is not home and done: at %d,%d,%d facing %d", m.name, m.x, m.y, m.z, m.facing))
  end
  -- (a crash can bring back what was unloaded in the last minute)
  if cargo > 0 and crashes == 0 and EXPECT ~= "refused" then bad(m.name .. " still holds " .. table.concat(lines, " ")) end
  if not NOTRASH and can ~= 1 then bad(m.name .. " has " .. can .. " trash cans") end
end
for k in pairs(blocks) do if blocks[k] == TRASH then bad("a trash can was left at " .. kstr(k)) end end

-- What should be gone: every block a lane can get at from its own first cell
-- going forward, up or down (never backward, never turning), past walls.
local function wall(b) return b == "minecraft:bedrock" or (b and SPEC[b] ~= nil) end
local left_n, unreachable, walls_seen = 0, 0, {}
local complete = ok and not (STOP_AT or RECALL_AT) or AGAIN_AT
if EXPECT == "refused" then complete = false end
local function lane_cell(a, b, d, lane, k)
  local e0, n0 = a * SIZE, (b - 1) * SIZE
  if d == 0 then return e0 + lane, n0 + k end
  if d == 1 then return e0 + k, n0 + SIZE - 1 - lane end
  if d == 2 then return e0 + SIZE - 1 - lane, n0 + SIZE - 1 - k end
  return e0 + SIZE - 1 - k, n0 + lane
end
if complete then
  for r = 1, RINGS do
    local order = { { 0, r, 0 } }
    for a = 1, r do order[#order + 1] = { a, r, 1 } end
    for b = r - 1, -r, -1 do order[#order + 1] = { r, b, 2 } end
    for a = r - 1, -r, -1 do order[#order + 1] = { a, -r, 3 } end
    for b = -r + 1, r do order[#order + 1] = { -r, b, 0 } end
    for a = -r + 1, -1 do order[#order + 1] = { a, r, 1 } end
    for _, c in ipairs(order) do
      for lane = 0, SIZE - 1 do
        local cells = {}
        for k = 0, SIZE - 1 do
          local x, z = lane_cell(c[1], c[2], c[3], lane, k)
          if not protected(x, z) then cells[#cells + 1] = { x, z } end
        end
        local seen, todo = {}, {}
        local function at(k, y) return key(cells[k][1], y, cells[k][2]) end
        local y0 = 0
        while y0 > -12 and wall(gen(cells[1][1], y0, cells[1][2])) do y0 = y0 - 1 end
        todo[1] = { 1, y0 }
        seen[y0 * 64 + 1] = true
        while #todo > 0 do
          local p = table.remove(todo)
          local b = get_block(at(p[1], p[2]))
          if b and not FLUID[b] and not formed[at(p[1], p[2])] then
            left_n = left_n + 1
            if left_n <= 5 then print("  left: " .. b .. " at " .. kstr(at(p[1], p[2])) .. " chunk " .. c[1] .. "," .. c[2] .. " lane " .. lane) end
          end
          for _, d in ipairs({ { 1, 0 }, { 0, 1 }, { 0, -1 } }) do
            local k, y = p[1] + d[1], p[2] + d[2]
            if k <= #cells and y <= 0 and not seen[y * 64 + k] then
              seen[y * 64 + k] = true
              local w = get_block(at(k, y))
              if wall(w) then
                if w ~= "minecraft:bedrock" then walls_seen[#walls_seen + 1] = { at(k, y), w } end
              else todo[#todo + 1] = { k, y } end
            end
          end
        end
        for k = 1, #cells do
          for y = 0, FLOOR, -1 do
            local b = get_block(at(k, y))
            if b and not seen[y * 64 + k] and not wall(b) then unreachable = unreachable + 1 end
          end
        end
      end
    end
  end
  print("Reachable blocks left: " .. left_n .. "   behind bedrock or other walls: " .. unreachable)
  if left_n > 0 then bad("the quarry skipped blocks it could have reached") end
  -- every wall it met must be in the main computer's list, by name and place
  local listed = control.files["quarry.skipped"] or ""
  local missing = 0
  for _, w in ipairs(walls_seen) do
    local x, y, z = unkey(w[1])
    local line = string.format("%d %d %d %s", x + HOME_X, y + HOME_Y, HOME_Z - z, w[2])
    if not listed:find(line, 1, true) then
      missing = missing + 1
      if missing <= 3 then print("  not reported: " .. line) end
    end
  end
  print("Blocks left standing on purpose: " .. #walls_seen .. " (not reported: " .. missing .. ")")
  if missing > 0 then bad("skipped blocks missing from the list") end
end
for _, k in ipairs({ OUTPUT_K, FUEL_K, key(-1, 0, 0) }) do if not get_block(k) then bad("base block gone: " .. kstr(k)) end end

local names, total = {}, 0
for _, s in pairs(chests[OUTPUT_K].inv) do names[s.name] = (names[s.name] or 0) + s.count; total = total + s.count end
print("Output chest: " .. total .. " items")
if chests[OUTPUT_K].inv and complete and not NOTRASH then
  -- nothing valuable may vanish (a crash can double or lose a few)
  for block, n in pairs(dug_by_name) do
    local item = DROPS[block] or block
    if block:find("_ore") and block ~= "minecraft:coal_ore" and crashes == 0 then
      local want = n * (DROP_N[block] or 1)
      if (names[item] or 0) < want then bad((names[item] or 0) .. " of " .. want .. " " .. item .. " reached the output chest") end
    end
  end
end
local dumps = 0
for _, n in pairs(trash_dumps) do dumps = dumps + n end
local tn, keep_bad = 0, nil
for name, n in pairs(trashed) do
  tn = tn + n
  if name:find("ore") or name:find("raw_") or name:find("coal") or name:find("alltheores") or name:find("ae2") then keep_bad = name end
end
print("Junk thrown in trash cans: " .. tn .. " items, " .. dumps .. " times")
if keep_bad then bad("threw away " .. keep_bad) end
if ground > 0 then bad(ground .. " items on the ground") end
if fuel_wasted > 0 then bad("burned " .. fuel_wasted .. " fuel over the limit") end
for name, plan in pairs(mob_plan) do if not plan.done then bad("the mob for " .. name .. " never came") end end
if attacks > 0 then print("Attacks: " .. attacks) end

-- the hard limits
local n_chunks = 0
for _ in pairs(entered) do n_chunks = n_chunks + 1 end
print("Chunks turtles were in: " .. n_chunks .. " of at most " .. MAX_CHUNKS .. "; moves refused at an unloaded chunk: " .. refused_moves)
if n_chunks > MAX_CHUNKS then bad("more chunks than the limit") end
if http_unpinned > 0 then bad("downloaded something not pinned to a commit") end
for _, g in ipairs(http_gets) do
  if g.url:find("github") and g.who ~= "control" then bad(g.who .. " downloaded from GitHub") end
end
-- Broadcasts are for first contact and for finding each other after a
-- restart: at most 2 per computer per boot, and never a run order
local ALLOWED = { status = true, service = true, want = true, who = true, service_request = true }
local bc = {}
for _, b in ipairs(broadcasts) do
  bc[b.who] = (bc[b.who] or 0) + 1
  if not ALLOWED[b.cmd] then bad("broadcast '" .. b.cmd .. "' from " .. b.who) end
end
for who, n in pairs(bc) do
  if n > 3 * by_name[who].boots then bad(who .. " broadcast " .. n .. " times in " .. by_name[who].boots .. " boots") end
end
local function per_sec(ph, kind, secs) local s = stats[ph] and stats[ph][kind]; return s and s.total / secs or 0, s and s.total or 0 end
local function worst(ph, kind) local w = 0; local s = stats[ph] and stats[ph][kind]; if s then for _, n in pairs(s.per) do w = math.max(w, n) end end return w end
local run_secs = math.max(1, (done_at or now) - (run_from or 0))
if per_sec("run", "net", run_secs) >= 1 then bad(string.format("the fleet averaged %.2f messages a second", (per_sec("run", "net", run_secs)))) end
-- bursts: the slots allow one miner, the service turtle, the main computer
-- and one GPS question with its 4 answers in the same second
for _, ph in ipairs({ "before", "run", "settling" }) do
  if worst(ph, "net") > 8 then bad(worst(ph, "net") .. " messages in one second (" .. ph .. ")") end
  if worst(ph, "file") > 2 * LANES + 6 then bad(worst(ph, "file") .. " files written in one second (" .. ph .. ")") end
end
if phase == "idle" then
  local _, net = per_sec("idle", "net", IDLE)
  local _, tc = per_sec("idle", "turtle", IDLE)
  local _, fw = per_sec("idle", "file", IDLE)
  local _, mc = per_sec("idle", "mon", IDLE)
  local wakes = 0
  if env("STATS") then for _, c in ipairs(computers) do print("  wake-ups " .. c.name .. ": " .. (c.wakes or 0)) end end
  for _, c in ipairs(computers) do wakes = wakes + (c.wakes or 0) end
  print(string.format("Idle for %d s: %d messages, %d turtle commands, %d files written, %d monitor calls, %d wake-ups", IDLE, net, tc, fw, mc, wakes))
  if net > 5 * IDLE / 600 then bad("not quiet when idle") end
  if tc > 0 or fw > 0 then bad("still working when idle") end
  if wakes > 60 * IDLE / 600 then bad("something polls when idle") end
elseif ok then bad("never went idle") end
print(string.format("Dashboard: %d redraws, %d rows, %d less than 1 s after the last, %d rows redrawn without a change",
  redraw.batches, redraw.rows, redraw.too_soon, redraw.wasted))
if redraw.too_soon > 0 then bad("the dashboard redraws more than once a second") end
if redraw.wasted > 0 then bad("the dashboard redraws rows that didn't change") end
if monitor.overflows > 0 then bad("text past the monitor's edge: " .. monitor.overflows) end
if touch_misses > 0 then bad(touch_misses .. " touches missed their button") end

if EXPECT == "refused" then
  if not quarry_log():find("NOT STARTED", 1, true) then bad("START wasn't refused") end
  for _, m in ipairs(miners) do if m.moves > 0 then bad(m.name .. " moved") end end
end
-- SIM_SEE / SIM_NOTSEE="text;text": must (not) be in the main computer's log ("_" = any character)
for text in (env("SEE") or ""):gmatch("[^;]+") do
  if not quarry_log():find((text:gsub("[%-%(%)%+]", "%%%1"):gsub("_", "."))) then bad("'" .. text .. "' isn't in the log") end
end
local lost = quarry_log():match("[^\n]*LOST[^\n]*") or quarry_log():match("[^\n]*Display error[^\n]*")
if lost then bad(lost) end
if DEPLOY and UPDATE_AT then
  for _, c in ipairs(computers) do
    if not updated(c, c == control and "c" or c == service and "s" or "m") then bad(c.name .. " didn't get the update") end
  end
end
if env("STATS") then
  local secs = { run = run_secs, idle = IDLE }
  print(string.format("\n%-6s %-8s %10s %8s   %s", "", "", "per second", "worst s", "busiest computer"))
  for _, ph in ipairs({ "run", "idle" }) do
    for _, kind in ipairs(KINDS) do
      local top, tn_ = "-", 0
      local s = stats[ph] and stats[ph][kind]
      if s then for who, n in pairs(s.by) do if n > tn_ then top, tn_ = who, n end end end
      print(string.format("%-6s %-8s %10.3f %8d   %s %.3f/s", ph, kind, (per_sec(ph, kind, secs[ph])), worst(ph, kind), top, tn_ / secs[ph]))
    end
  end
  local parts = {}
  for k, n in pairs(by_cmd) do parts[#parts + 1] = { k, n } end
  table.sort(parts, function(a, b) return a[2] > b[2] end)
  for i, p in ipairs(parts) do parts[i] = p[1] .. " " .. p[2] end
  print("messages (*=broadcast): " .. table.concat(parts, ", "))
  local list = {}
  for _, l in pairs(sec_cmds) do list[#list + 1] = l end
  table.sort(list, function(a, b) return #a > #b end)
  if list[1] then print("busiest second: " .. table.concat(list[1], " ")) end
end
if env("DUMPFILES") then
  for _, c in ipairs(computers) do
    for name, text in pairs(c.files) do
      if #text < 200000 and name ~= "m" and name ~= "s" and name ~= "c" then
        local h = io.open(OUT .. c.name .. "_" .. name:gsub("[/%.]", "_"), "w")
        if h then h:write(text); h:close() end
      end
    end
  end
end
print(ok and "RESULT: PASS" or "RESULT: FAIL")
logf:close()
os.exit(ok and 0 or 1)
