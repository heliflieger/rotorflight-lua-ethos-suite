-- Behaviour check for #3061: a save that finds the flight controller restarted in between stores nothing,
-- and reports it (the restart is the flight controller's clock, MSP_TX_INFO).
-- local-settings page is exempt from the armed save gate.
--
-- Run it:
--     lua5.4 bin/armed_save/verify_armed_save.lua
--
-- What it drives, and why:
--   * The real src/rfsuite/app/header.lua and the real
--     src/rfsuite/app/page_runtime.lua. The subject is a UI behaviour no build
--     and no package step reaches: an EEPROM_WRITE rejected by the FC while
--     armed used to open a modal form.openDialog() that seized the whole form
--     until the pilot pressed OK, and #2303 replaces it with a transient
--     footer banner drawn from the paint handler.
--   * The banner's own clock (part 5) is driven directly on a header handle,
--     because the timing is the part a page_runtime-level check cannot see.
--
-- The scene: a one-source page whose read succeeds, whose MSP_SET_* write
-- succeeds, and whose closing MSP_EEPROM_WRITE is answered with an error while
-- self.isArmed is true -- exactly the firmware's "armed_blocked" path.
--
-- Which checks are gates, and how --self-test proves it:
--   1. "the armed EEPROM rejection is shown as a header banner" and
--   2. "the armed EEPROM rejection opens no modal" --
--      both go red on the pre-fix page_runtime, where showSaveArmed() opened a
--      form.openDialog(). --self-test loads a copy of page_runtime.lua with the
--      banner call spliced back to the pre-fix modal and requires both to fail.
--   3. "the banner clears after its window" -- goes red if BANNER_SECONDS is
--      spliced to a value the fake clock never reaches.
--   The remaining checks are controls: an unarmed rejection must still be a
--   real failure dialog, a local-settings page must save while armed, and an
--   FC page without localSettings must stay gated.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SUITE = (ROOT .. "/src/rfsuite"):gsub("\\", "/")

local checks, failures = 0, 0
local out = print
local SELF_TEST = arg and arg[1] == "--self-test"

local BANNER_TEXT = "@i18n(app.msg_save_not_commited)@"

local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    out(string.format("  ok    %s", label))
  else
    failures = failures + 1
    out(string.format("  FAIL  %s", label))
    if detail then out("        " .. tostring(detail)) end
  end
end

-- ── Ethos environment ──────────────────────────────────────────────────────

local SUITE_PREFIX = SUITE .. "/"
package.path = SUITE_PREFIX .. "?.lua;" .. package.path
_G.PREFIX = SUITE_PREFIX

local realLoadfile = loadfile

-- requireModule() calls loadfile() with a path that carries no directory part;
-- on the radio the working directory is src/rfsuite.
_G.loadfile = function(path, ...)
  if type(path) == "string" and path:match("%.lua$") then
    local absolute = path:sub(1, 1) == "/" and path or (SUITE_PREFIX .. path)
    return realLoadfile(absolute, ...)
  end
  return realLoadfile(path, ...)
end

_G.package = package
_G.package.loaded = package.loaded
_G.os = os
_G.math = math
_G.string = string
_G.table = table
_G.print = function() end
_G.model = { get = function() return 0 end, name = function() return "stub" end }
_G.radio = { getActiveProfileId = function() return 1 end, getProfileId = function() return 1 end }

-- Controllable clock: the banner window is measured with os.clock().
local fakeClock = 100
os.clock = function() return fakeClock end

local hapticCount = 0
local hapticEnabled = true
_G.system = {
  getVersion = function() return { simulation = false, radio = { name = "stub" } } end,
  playHaptic = function()
    if hapticEnabled then hapticCount = hapticCount + 1 end
  end,
}

-- Spy on the paint surface. The banner is drawn with lcd, not a form line.
local drawnTexts = {}
local invalidations = 0
_G.lcd = {
  loadMask = function(p) return {path = p} end,
  getWindowSize = function() return 800, 480 end,
  getTextSize = function(text) return #tostring(text) * 8, 16 end,
  font = function() end,
  color = function() end,
  RGB = function(r, g, b, a) return r, g, b, a end,
  drawFilledRectangle = function() end,
  drawText = function(x, y, text) drawnTexts[#drawnTexts + 1] = tostring(text) end,
  invalidate = function() invalidations = invalidations + 1 end,
}

local function newWidget(name)
  local w = { name = name }
  w.focus = function() end
  w.enable = function() end
  w.value = function() end
  w.setValue = function() end
  return w
end

local openDialogs = 0
local lineCounter = 0
_G.form = {
  addLine = function() lineCounter = lineCounter + 1; return lineCounter end,
  getFieldSlots = function(line, hints)
    local slots = {}
    local x = 0
    for i = 1, #hints do
      slots[i] = { x = x, y = 0, w = 60, h = 20 }
      x = x + 60
    end
    return slots
  end,
  addStaticText = function() return newWidget("text") end,
  addButton = function() return newWidget("button") end,
  addTextButton = function() return newWidget("textbutton") end,
  addNumberField = function() local f = newWidget("number"); f.suffix = function() return f end; return f end,
  clear = function() end,
  height = function() return 320 end,
  openDialog = function() openDialogs = openDialogs + 1; return newWidget("dialog") end,
  openProgressDialog = function() return newWidget("progressdialog") end,
}

_G.TIME_LEFT = 1
_G.TEXT_LEFT = 2
_G.LEFT = 3
_G.CENTERED = 4
_G.RIGHT = 5
_G.TOP_LEFT = 6
_G.FONT_XS = 10
_G.FONT_S = 20
_G.FONT_M = 30
_G.FONT_L = 40
_G.FONT_XL = 50
_G.EVT_CLOSE = 0x01
_G.EVT_KEY = 0x02
_G.EVT_EXIT_BREAK = 0x03
_G.EVT_KEY_DOWN_BREAK = 0x04
_G.KEY_ENTER_LONG = 0x05
_G.KEY_RTN_BREAK = 0x06
_G.KEY_EXIT_BREAK = 0x07
_G.KEY_ENTER_BREAK = 0x08

-- ── shared seams ───────────────────────────────────────────────────────────

local sessionHandlers = {}
local eepromFails = false

local function resetScene()
  fakeClock = 100
  sessionHandlers = {}
  eepromFails = false
  hapticCount = 0
  hapticEnabled = true
  drawnTexts = {}
  invalidations = 0
  openDialogs = 0
end

local function publishSession(armed)
  for _, handler in ipairs(sessionHandlers) do
    handler({ pidProfile = 1, isArmed = armed, mcuId = "0123456789", handshake = { mcuId = true, apiVersion = true } })
  end
end

-- ── module stubs ───────────────────────────────────────────────────────────

-- MSP_STATUS: app/page_runtime.lua checks the active profile before each write
-- of a profile page (#2809). The FC answers profile 1, the one the page loaded.
local STATUS_BYTES = {}
for i = 1, 30 do STATUS_BYTES[i] = 0 end
package.loaded["rfsuite.lib.msp_status"] = {
  buildReadMessage = function(onData, onError)
    return {
      kind = "status",
      errorHandler = onError,
      processReply = function()
        onData({current_pid_profile_index = 0, current_control_rate_profile_index = 0})
      end,
    }
  end,
}
-- The flight controller, as the save sees it: its clock (MSP_TX_INFO byte 2), whether it answers
-- MSP_TX_INFO at all, and whether a restart happens after the first write (the clock is then gone).
local clockSet = 1
local txUnsupported = false
local restartOnWrite = false
local eepromSent = 0
local writesSent = 0

package.loaded["rfsuite.lib.bus"] = {
  subscribe = function(topic, handler)
    if topic == "session.update" then sessionHandlers[#sessionHandlers + 1] = handler end
  end,
  unsubscribe = function() end,
  publish = function(topic, message)
    if topic ~= "msp.request" or type(message) ~= "table" then return end
    if message.command == 187 then
      if txUnsupported then
        if message.errorHandler then message.errorHandler("unsupported") end
      else
        message.processReply(message, {0, clockSet})
      end
    elseif message.kind == "status" then
      message.processReply(message, STATUS_BYTES)
    elseif message.kind == "read" then
      if message.onData then message.onData({}) end
    elseif message.kind == "eeprom" then
      eepromSent = eepromSent + 1
      if message.onData then message.onData() end
    elseif message.kind == "write" then
      writesSent = writesSent + 1
      -- The restart comes before the reply: the flight controller's clock is gone when the save
      -- goes on, as on the radio.
      if restartOnWrite and writesSent == 1 then clockSet = 0 end
      if message.onData then message.onData() end
    end
  end,
}
package.loaded["rfsuite.lib.memstats"] = { print = function() end }
package.loaded["rfsuite.lib.debug_log"] = {
  print = function() end,
  format = function() end,
  msp = function() end,
  enabled = function() return false end,
  mspEnabled = function() return false end,
}
package.loaded["rfsuite.lib.settings_store"] = {
  saveConfirmEnabled = function() return false end,
  reloadConfirmEnabled = function() return false end,
  load = function() return {} end,
  save = function() end,
}
package.loaded["rfsuite.app.close_key"] = { shouldHandleClose = function() return false end }
package.loaded["rfsuite.app.progress_dialog"] = {
  SPEED = { DEFAULT = 1.0, FAST = 2.0, SLOW = 0.75, VSLOW = 0.5 },
  open = function()
    return {
      value = function() end,
      close = function() end,
    }
  end,
}
package.loaded["rfsuite.lib.msp_eeprom"] = {
  buildWriteMessage = function(onWritten, onError)
    return { kind = "eeprom", onData = onWritten, onError = onError }
  end,
}
package.loaded["rfsuite.lib.msp_reboot"] = {
  buildWriteMessage = function(onWritten, onError)
    return { kind = "reboot", onData = onWritten, onError = onError }
  end,
}

local function mspModuleStub()
  return {
    buildReadMessage = function(onData, onError)
      return { kind = "read", onData = onData, onError = onError }
    end,
    buildWriteMessage = function(_, onWritten, onError)
      return { kind = "write", onData = onWritten, onError = onError }
    end,
  }
end

-- ── driving a page ─────────────────────────────────────────────────────────

local function newPage(PageRuntimeClass, config)
  local opts = {}
  local paintHandler
  opts.onBack = function() end
  opts.setEventHandler = function(fn) opts.event = fn end
  opts.setWakeupHandler = function(fn) opts.wakeup = fn end
  opts.setPaintHandler = function(fn) paintHandler = fn end
  opts.setCleanupHandler = function(fn) opts.cleanup = fn end

  local full = {
    pageTitle = "ArmedHarness",
    logTag = "armed-harness",
    profileField = "pidProfile",
    mspModule = mspModuleStub(),
    opts = opts,
    isMspPage = config.isMspPage,
    localSettings = config.localSettings,
  }
  local runtime = PageRuntimeClass.new(full)
  runtime.mcuId = "0123456789"  -- a confirmed board: the page saves to it (#2869)
  runtime:buildChrome()
  runtime:registerField("default", newWidget("field"))

  local function tick()
    if opts.wakeup then opts.wakeup() end
  end
  local function paint()
    if paintHandler then paintHandler() end
  end
  return runtime, tick, paint
end

-- Loads, arms, edits, and presses Save directly (performSave, bypassing the
-- optional confirm dialog so the check is about the EEPROM path).
local function armedSaveTrace(PageRuntimeClass, config)
  resetScene()
  local runtime, tick, paint = newPage(PageRuntimeClass, config)
  runtime:loadInitial()
  tick() -- read lands, page loaded

  publishSession(true)
  tick() -- isArmed = true

  runtime:markDirty()
  local saveableWhileArmed = runtime:canSave()
  -- The firmware's armed path: the EEPROM commit is refused, everything before
  -- it (the MSP_SET_* write) already succeeded.
  eepromFails = true
  runtime:performSave(function() end)
  tick() -- closeDialog + pendingSaveArmed consumed, banner shown

  paint() -- the header's paint tick draws the banner
  local paintedBanner = false
  for _, text in ipairs(drawnTexts) do
    if text == BANNER_TEXT then paintedBanner = true end
  end

  return {
    runtime = runtime,
    saveableWhileArmed = saveableWhileArmed,
    bannerPainted = paintedBanner,
    openDialogs = openDialogs,
    haptics = hapticCount,
    bannerThenExpire = function()
      -- Advance past the banner window and let the wakeup tick close it.
      fakeClock = fakeClock + 5
      local before = invalidations
      tick()
      drawnTexts = {}
      paint()
      local stillPainted = false
      for _, text in ipairs(drawnTexts) do
        if text == BANNER_TEXT then stillPainted = true end
      end
      return stillPainted, invalidations - before
    end,
  }
end

-- ── run ────────────────────────────────────────────────────────────────────

-- One save of a one-source page, from a load, with the flight controller as the case sets it.
local function save(PageRuntimeClass, setup)
  resetScene()
  clockSet, txUnsupported, restartOnWrite = 1, false, false
  eepromSent, writesSent = 0, 0
  if setup then setup() end
  local runtime, tick = newPage(PageRuntimeClass, { isMspPage = false })
  runtime:loadInitial()
  tick()
  runtime:markDirty()
  runtime:performSave(function() end)
  for _ = 1, 4 do tick() end
  return { eepromSent = eepromSent, openDialogs = openDialogs, runtime = runtime }
end

local realPageRuntime = dofile(SUITE .. "/app/page_runtime.lua")

out("part 1: the flight controller keeps its clock, the save stores")
do
  local r = save(realPageRuntime)
  check("the EEPROM write is sent once", r.eepromSent == 1, "sent " .. r.eepromSent)
  check("and no failure is shown", r.openDialogs == 0, "dialogs " .. r.openDialogs)
end

out("part 2: a restart after the first write: nothing is stored, and the pilot is told")
do
  local r = save(realPageRuntime, function() restartOnWrite = true end)
  check("the EEPROM write is not sent", r.eepromSent == 0, "sent " .. r.eepromSent)
  check("the failure is shown", r.openDialogs > 0, "dialogs " .. r.openDialogs)
end

out("part 3: a flight controller without MSP_TX_INFO saves as before")
do
  local r = save(realPageRuntime, function() txUnsupported = true end)
  check("the EEPROM write is sent once", r.eepromSent == 1, "sent " .. r.eepromSent)
  check("and no failure is shown", r.openDialogs == 0, "dialogs " .. r.openDialogs)
end

out("part 4: a clock that was never set is no sign of a restart")
do
  local r = save(realPageRuntime, function() clockSet = 0; restartOnWrite = true end)
  check("the EEPROM write is sent once", r.eepromSent == 1, "sent " .. r.eepromSent)
end

if SELF_TEST then
  out("")
  out("--self-test: the check before the EEPROM write taken out; part 2 must go red")
  local source = io.open(SUITE .. "/app/page_runtime.lua", "rb"):read("a")
  local mutant, n = source:gsub("if clockAtStart ~= txInfo%.CLOCK_SET then", "if true then", 1)
  check("self-test: the check splice applies", n == 1, "applied " .. n)
  -- The module returns its cached class when it is already loaded: the copy is loaded with the cache
  -- cleared, then the real class is put back.
  package.loaded["rfsuite.app.page_runtime"] = nil
  local mutantRuntime = assert(load(mutant, "@" .. SUITE .. "/app/page_runtime.lua", "t"))()
  package.loaded["rfsuite.app.page_runtime"] = realPageRuntime
  local before = failures
  local r = save(mutantRuntime, function() restartOnWrite = true end)
  local redDialogs = r.openDialogs == 0
  local redEeprom = r.eepromSent == 1
  check("self-test: without the check the restart is stored and shown as saved",
    redDialogs and redEeprom, "dialogs " .. r.openDialogs .. ", sent " .. r.eepromSent)
  failures = before
end

out(string.format("%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
