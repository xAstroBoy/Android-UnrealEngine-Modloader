-- ============================================================================
-- PFX_NoTilt v3 — UNLIMITED table nudge/shake, the table NEVER goes TILT
-- ============================================================================
-- v1/v2 forced PFXVRTableInfo.TiltSensitivity=0 — which the tilt engine never
-- reads, so it did nothing. This version drives the REAL native tilt manager.
--
-- Reverse-engineered from libUnreal.so (YUP table-script VM). The tilt manager is
-- a 168-byte object (vtable located and verified below) with the game's own tilt primitives:
--     disableTiltCounting  ->  mgr.byte[0x4A] = 0     (stop counting nudges)
--     enableTiltCounting   ->  mgr.byte[0x4A] = 1
--     resetTiltCounter     ->  mgr.qword[0x50] = 0    (the "danger" counter)
--     isTiltReached()      ->  return limit(0x58) >= 1 && counter(0x50) >= limit
--     ball-start re-arm     ->  counter=0, 0x4A=1, 0x48=1  (vtable[20])
--
-- So "3 dangers then TILT" = counter climbs on hard nudges; when counter>=limit
-- the table tilts out. We do EXACTLY what a table script does to suppress tilt
-- (disableTiltCounting + resetTiltCounter) — continuously — so it can never fire.
-- These are the game's own operations => zero glitch risk, no code patching.
--
-- We capture the live tilt-mgr by hooking its init (per table) + re-arm (per ball),
-- both of which pass the mgr in x0; validated against its vtable.
-- ============================================================================
local TAG = "PFX_NoTilt"
Log(TAG .. ": loading v3 — real native tilt-manager suppression")

-- Reload generation: old LoopAsync callbacks self-terminate on hot-reload.
_G._NOTILT_GEN = (_G._NOTILT_GEN or 0) + 1
local MY_GEN = _G._NOTILT_GEN

-- ── Native locations: shape signatures owned by PFX_0_Core ──────────────────
-- (init/check/rearm = tilt-manager vtable slots 8/17/20, the vtable itself via
-- its constructor's ADRP, swset = the WPC switch setter). Unresolved => no hook.
local TARGETS = { init = "notilt_init", rearm = "notilt_rearm", check = "notilt_check", swset = "wpc_swset" }
local OFF_ENAQ    = 0x48        -- qword: +48 enabled, +49 latch, +4A counting...
local MASK_CLR_4A = 0xFFFFFFFFFF00FFFF  -- clears only the +0x4A byte (counting)
local OFF_COUNTER = 0x50        -- qword: the tilt/"danger" counter
local OFF_LIMIT   = 0x58        -- qword: tilt limit (counter>=limit => tilt)

-- ── WPC/Williams ROM plumb-bob tilt ─────────────────────────────────────────
-- The tilt-mgr above is the HOST tilt (Zen tables). On real Williams/Bally ROM
-- tables the DANGER/TILT is the emulated machine's mechanical plumb-bob SWITCH,
-- which the host tilt-mgr can't touch. TARGETS.swset is the native switch-setter
-- into the emulator: a2+0 = WPC switch number (int), a2+4 = on/off (byte). We keep
-- the plumb-bob — WPC-standard switch #14 — OPEN, so the ROM never counts a tilt
-- warning. Race-proof (the counter lives in guest RAM and the ROM increments+checks
-- it faster than any Lua pin; this stops it at the source). Verified live: switch
-- #14 fired exactly once per DANGER, 3 -> TILT.
local TILT_SW   = 14

local ENABLED = true            -- default ON: tilt suppressed (unlimited nudge)

-- ── base + unharden (prefer PFX_0_Core; fall back if it isn't loaded) ────────
local function base()
  if _G.PFXCore then return _G.PFXCore.base() end
  local b = YUP.GetLibBase(); return (type(b) == "number") and b or PtrToInt(b)
end
local function unharden()
  if _G.PFXCore then _G.PFXCore.unharden()
  else pcall(function() CallNativeBySymbol("prctl", "iuuuuu", 4, 1, 0, 0, 0) end) end
end
local function resolve_target(name)
  local core = _G.PFXCore
  if not (TARGETS[name] and core and core.addr) then return 0 end
  return core.addr(TARGETS[name])
end
local function vtable()
  local core = _G.PFXCore
  return (core and core.addr) and core.addr("notilt_vt") or 0
end

-- Slot indices are NOT fixed across builds (v1.13 inserted two virtuals:
-- check 17->19, rearm 20->22). Verify layout-independently: init, check and
-- rearm must all be present in the vtable, in that order. Result is cached.
local _vt_ok = nil
local function current_vtable_valid()
  if _vt_ok ~= nil then return _vt_ok end
  local vt = vtable()
  if vt == 0 then return false end
  local want = { resolve_target("init"), resolve_target("check"), resolve_target("rearm") }
  if want[1] == 0 or want[2] == 0 or want[3] == 0 then return false end
  local ok, valid = pcall(function()
    local k = 1
    for i = 0, 63 do
      local v = MemReadU64(vt + i * 8)
      if v == 0 then break end
      if v == want[k] then k = k + 1; if k > 3 then return true end end
    end
    return false
  end)
  _vt_ok = ok and valid or false
  return _vt_ok
end

local function valid_mgr(m)
  if not m or m == 0 then return false end
  local vp = 0; local ok = pcall(function() vp = MemReadU64(m) end)
  return ok and vp ~= 0 and vp == vtable() and current_vtable_valid()
end

-- ── Capture the live tilt manager (x0 of init / re-arm) ─────────────────────
-- Per-hook registry so hot-reloads only add hooks that aren't already installed.
_G._NOTILT_HOOKS = _G._NOTILT_HOOKS or {}
_G._TILTMGR = 0
local function hook_once(target, name, fn)
  if _G._NOTILT_HOOKS[name] == MY_GEN then return true end
  local address = resolve_target(target)
  if not address or address == 0 then return false end
  local ok = false
  pcall(function() ok = RegisterNativeHookAt(IntToPtr(address), name, fn, nil) end)
  if ok then _G._NOTILT_HOOKS[name] = MY_GEN end
  return ok
end

-- One shared byte the NATIVE arg-filter reads each call: 1 = suppress the plumb-bob,
-- 0 = let it through. Lets /notilt_on|off toggle the C++ filter live without
-- reinstalling. malloc'd, tag stripped (TBI-safe for both the C++ read and our write).
local function ensure_enable_byte()
  if _G._NOTILT_EN then return _G._NOTILT_EN end
  local p; pcall(function() p = CallNativeBySymbol("malloc", "pp", 8) end)
  if not p then return 0 end
  local buf = (type(p) == "number") and p or PtrToInt(p)
  local en  = buf & 0x00FFFFFFFFFFFFFF
  pcall(function() MemWriteU8(en, ENABLED and 1 or 0) end)
  _G._NOTILT_EN = en
  return en
end

local function install()
  local function cap(x0)
    pcall(function()
      local m = PtrToInt(x0)
      if valid_mgr(m) then _G._TILTMGR = m end
    end)
  end
  -- isTiltReached fires during active play => captures the mgr instantly even if
  -- we loaded mid-table; it also gates suppression right at the decision point.
  local function cap_check(x0)
    pcall(function()
      local m = PtrToInt(x0)
      if valid_mgr(m) then
        _G._TILTMGR = m
        -- pin at the exact moment the game asks "is it tilted?" — counter/limit 0
        if ENABLED then
          if MemReadU64(m + OFF_COUNTER) ~= 0 then MemWriteU64(m + OFF_COUNTER, 0) end
          if MemReadU64(m + OFF_LIMIT) ~= 0 then MemWriteU64(m + OFF_LIMIT, 0) end
        end
      end
    end)
  end
  local vt_ok = current_vtable_valid()
  if vt_ok then
    hook_once("rearm", "notilt_rearm", cap)
    hook_once("init",  "notilt_init",  cap)
    hook_once("check", "notilt_check", cap_check)
  else
    Log(TAG .. ": tilt-manager vtable not verified; native hooks deferred")
  end

  -- WPC/Williams ROM plumb-bob: PURE-C++ arg-filter on the native switch-setter.
  -- On each call: if switch number (a2+0) == TILT_SW, zero the on/off byte (a2+4)
  -- so switch #14 never closes -> the ROM never registers a tilt. This is a HOT,
  -- often-NESTED function; it only became crash-safe after the modloader's hook
  -- guard was made re-entrant (native_hooks dispatch_full save/restore). Use the
  -- The current function is verified by signature before installing the filter.
  -- The earlier signature was a Dobby trampoline captured while hooked.
  -- Gated by the enable byte for /notilt_on|off.
  if _G._NOTILT_HOOKS["notilt_swset"] ~= MY_GEN and rawget(_G, "RegisterNativeArgFilter") then
    local en = ensure_enable_byte()
    local swset = resolve_target("swset")
    local ok = false
    if swset and swset ~= 0 and en ~= 0 then
      pcall(function()
        ok = RegisterNativeArgFilter(IntToPtr(swset), "notilt_swset", 1, 0, TILT_SW, 4, 1, IntToPtr(en))
      end)
    end
    if ok then _G._NOTILT_HOOKS["notilt_swset"] = MY_GEN end
    Log(TAG .. ": WPC plumb-bob(#14) native filter = " .. tostring(ok))
  end
  Log(TAG .. ": tilt-mgr capture hooks: rearm=" .. tostring(_G._NOTILT_HOOKS.notilt_rearm == MY_GEN)
    .. " init=" .. tostring(_G._NOTILT_HOOKS.notilt_init == MY_GEN)
    .. " check=" .. tostring(_G._NOTILT_HOOKS.notilt_check == MY_GEN))
end

-- ── The suppression: mirror disableTiltCounting + resetTiltCounter each tick ─
local function suppress()
  -- keep the native WPC plumb-bob filter's enable byte in sync with ENABLED
  if _G._NOTILT_EN then pcall(function() MemWriteU8(_G._NOTILT_EN, ENABLED and 1 or 0) end) end
  local m = _G._TILTMGR
  if not (ENABLED and valid_mgr(m)) then return end
  pcall(function()
    -- disableTiltCounting: clear only the +0x4A counting-enabled byte
    local q = MemReadU64(m + OFF_ENAQ)
    local q2 = q & MASK_CLR_4A
    if q2 ~= q then MemWriteU64(m + OFF_ENAQ, q2) end
    -- resetTiltCounter: keep the danger counter pinned at 0
    if MemReadU64(m + OFF_COUNTER) ~= 0 then MemWriteU64(m + OFF_COUNTER, 0) end
    -- belt & suspenders: limit 0 => isTiltReached() is always false
    if MemReadU64(m + OFF_LIMIT) ~= 0 then MemWriteU64(m + OFF_LIMIT, 0) end
  end)
end

unharden()
install()
LoopAsync(5000, function()
  if _G._NOTILT_GEN ~= MY_GEN then return true end
  if _G._NOTILT_HOOKS.notilt_rearm ~= MY_GEN
     or _G._NOTILT_HOOKS.notilt_init ~= MY_GEN
     or _G._NOTILT_HOOKS.notilt_check ~= MY_GEN
     or (rawget(_G, "RegisterNativeArgFilter")
         and _G._NOTILT_HOOKS.notilt_swset ~= MY_GEN) then
    install()
  end
  return false
end)
LoopAsync(120, function()
  if _G._NOTILT_GEN ~= MY_GEN then return true end   -- superseded by a reload
  unharden(); suppress()
  return false
end)

-- ── Bridge commands ─────────────────────────────────────────────────────────
pcall(function() RegisterCommand("notilt_off", function()
  ENABLED = true; return TAG .. ": TILT SUPPRESSED — nudge/shake all you want"
end) end)
pcall(function() RegisterCommand("notilt_on", function()
  ENABLED = false; return TAG .. ": tilt RESTORED to game default"
end) end)
pcall(function() RegisterCommand("notilt_status", function()
  local m = _G._TILTMGR or 0
  local ok = valid_mgr(m)
  local cnt, lim, en = -1, -1, -1
  if ok then pcall(function()
    cnt = MemReadU64(m + OFF_COUNTER); lim = MemReadU64(m + OFF_LIMIT)
    en  = (MemReadU64(m + OFF_ENAQ) >> 16) & 0xFF
  end) end
  return string.format("%s: suppress=%s mgr=0x%X valid=%s | counter=%d limit=%d counting=%d",
    TAG, tostring(ENABLED), m, tostring(ok), cnt, lim, en)
end) end)

_G.PFX_NoTilt = {
  set_enabled = function(v) ENABLED = v and true or false end,
  is_enabled = function() return ENABLED end,
  mgr = function() return _G._TILTMGR or 0 end,
}

Log(TAG .. ": v3 ready — capturing native tilt-mgr; nudge freely, no tilt-out")
