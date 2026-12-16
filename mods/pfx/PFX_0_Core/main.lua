-- ============================================================================
-- PFX_0_Core — central runtime for PFX mods (name sorts first so it loads first)
-- ============================================================================
-- Two jobs:
--   1. ANTI-TAMPER UNBIND. The game hardens its own process to non-dumpable
--      (PR_SET_DUMPABLE=0), which makes /proc/self/mem root-owned and unreadable
--      by our own uid — so EVERY MemRead*/MemWrite* silently returns 0 and every
--      memory mod dies. We flip it back to dumpable at load AND on a loop, so it
--      survives the game re-hardening after a table load / update.
--   2. CENTRAL YUP ACCESS. Owns the game offsets + the physics-ball chain (S ->
--      holder array -> ball_struct) and exposes them as _G.PFXCore, so other mods
--      read live instances through ONE place. On a game update, fix the offsets
--      HERE and every mod follows — no per-mod adapting.
-- ============================================================================
local TAG = "PFX_0_Core"
Log(TAG .. ": loading — anti-tamper unbind + shared YUP access")

-- Reload generation: bumps on every (re)load so install() re-registers its native
-- hooks after a hot-reload instead of skipping (a bare bool guard left the old,
-- now-dead GetBall closure in place and S went stale across table reloads).
_G._CORE_GEN = (_G._CORE_GEN or 0) + 1
local MY_GEN = _G._CORE_GEN

-- ── 1. Anti-tamper: keep the process DUMPABLE ───────────────────────────────
local PR_SET_DUMPABLE = 4
local function unharden()
  -- prctl(PR_SET_DUMPABLE, 1) — reopens /proc/self/mem to our own uid.
  pcall(function() CallNativeBySymbol("prctl", "iuuuuu", PR_SET_DUMPABLE, 1, 0, 0, 0) end)
end
unharden()
LoopAsync(1500, function()
  if _G._CORE_GEN ~= MY_GEN then return true end
  unharden()
  return false
end)   -- survive re-hardening without stacking loops after a hot-swap

-- ── Base + heap check ────────────────────────────────────────────────────────
local function base()
  local b = YUP.GetLibBase()
  return (type(b) == "number") and b or PtrToInt(b)
end
-- Task graph finalization can receive an object whose virtual destructor
-- slot is null (observed tombstone at libUnreal+0x1DB2B58). Reject that task
-- before Unreal mutates its flags and calls through the missing slot.
pcall(function()
  local entry = base() + 0x1DB2B2C
  if (MemReadU64(entry) & 0xFFFFFFFF) == 0xA9BE7BFD
     and (MemReadU64(entry + 4) & 0xFFFFFFFF) == 0xA9014FF4 then
    Log(TAG .. ": task finalizer preflight = " .. tostring(
      InstallVTablePreflightGuard(IntToPtr(entry), 0,
        {0xB0}, "pfx_task_finalizer_preflight")))
  else
    Log(TAG .. ": task finalizer preflight skipped (binary signature changed)")
  end
end)
-- The finalizer preflight can reject an invalid task, but that task may still
-- be present in the scheduler's current array. Guard the scheduler's virtual
-- dispatch too: tombstone #22 reached this BLR with the same rejected object
-- and a null vtable slot (+0xB8). Verify the exact instructions in this build.
pcall(function()
  local site = base() + 0x1D50184
  if (MemReadU64(site - 4) & 0xFFFFFFFF) == 0xF9405D08
     and (MemReadU64(site) & 0xFFFFFFFF) == 0xD63F0100 then
    Log(TAG .. ": task scheduler null-vcall source fix = " .. tostring(
      InstallNullBLRX8Guard(IntToPtr(site), "pfx_task_scheduler_vcall_x8")))
  else
    Log(TAG .. ": task scheduler null-vcall guard skipped (binary signature changed)")
  end
end)
-- Repeated startup tombstones (same libUnreal.so build) end at 0x442D8C4:
-- an indirect virtual call through a null slot. Guard its containing function
-- at 0x442D518 so a bad transient object cannot terminate the GameThread.
-- Check the prologue before installing: other game builds must not hook this RVA.
pcall(function()
  local entry = base() + 0x442D518
  if (MemReadU64(entry) & 0xFFFFFFFF) == 0xD10683FF
     and (MemReadU64(entry + 4) & 0xFFFFFFFF) == 0xA9147BFD then
    Log(TAG .. ": startup null-vcall guard = "
      .. tostring(InstallCrashGuard(IntToPtr(entry), "pfx_startup_vcall")))
    local site = base() + 0x442D8C4
    Log(TAG .. ": startup null-vcall source guard = "
      .. tostring(InstallNullBLRX8Guard(IntToPtr(site), "pfx_startup_vcall_x8")))
  else
    Log(TAG .. ": startup null-vcall guard skipped (binary signature changed)")
  end
end)
-- The same build can also reach a null virtual slot while evaluating a menu
-- widget. Tombstone #26: GameThread LR 0x476C554, BLR X8 at 0x476C550.
-- Verify both the slot load and branch before guarding this call site.
-- Validate the UObject's required vtable slots before this destruction routine
-- mutates flags or detaches children. An instruction-level bypass later in the
-- routine leaves an invalid object half-destroyed and can crash at 0x476C7F8.
local preflight_ok, preflight_error = pcall(function()
  local entry = base() + 0x476C234
  if (MemReadU64(entry) & 0xFFFFFFFF) == 0xD10583FF
     and (MemReadU64(entry + 4) & 0xFFFFFFFF) == 0xA9107BFD then
    Log(TAG .. ": UObject destroy preflight = " .. tostring(
      InstallVTablePreflightGuard(IntToPtr(entry), 1,
        {0x210, 0x218, 0x5D0, 0x5F0}, "pfx_uobject_destroy_preflight")))
  else
    Log(TAG .. ": UObject destroy preflight skipped (binary signature changed)")
  end
end)
if not preflight_ok then Log(TAG .. ": UObject destroy preflight error: " .. tostring(preflight_error)) end
pcall(function()
  local site = base() + 0x476C550
  -- The loader may have installed this guard before Lua loads. The native
  -- installer validates the original BLR or returns true for an existing guard.
  Log(TAG .. ": menu null-vcall source guard = "
    .. tostring(InstallNullBLRX8Guard(IntToPtr(site), "pfx_menu_vcall_x8")))
end)
pcall(function()
  local site = base() + 0x476C748
  if (MemReadU64(site - 4) & 0xFFFFFFFF) == 0xF942E908
     and (MemReadU64(site) & 0xFFFFFFFF) == 0xD63F0100 then
    Log(TAG .. ": menu state null-vcall source fix = "
      .. tostring(InstallNullBLRX8Guard(IntToPtr(site), "pfx_menu_state_vcall_x8")))
  else
    Log(TAG .. ": menu state null-vcall source fix skipped (call site changed)")
  end
end)
-- A later virtual call in the same destroy routine can become null after
-- re-entrant cleanup, even when the object's vtable passed the entry
-- preflight. The observed GameThread tombstones return from this exact BLR.
pcall(function()
  local site = base() + 0x476C7F8
  if (MemReadU64(site - 4) & 0xFFFFFFFF) == 0xF942F908
     and (MemReadU64(site) & 0xFFFFFFFF) == 0xD63F0100 then
    Log(TAG .. ": destroy finalizer null-vcall source fix = " .. tostring(
      InstallNullBLRX8Guard(IntToPtr(site), "pfx_destroy_finalizer_vcall_x8")))
  else
    Log(TAG .. ": destroy finalizer null-vcall source fix skipped (call site changed)")
  end
end)
-- Game heap floor. Was 0x7000000000, but the heap base VARIES per launch (ASLR +
-- memory pressure): this session it landed at 0x6F.. (verified: ball array/holders/
-- structs in 0x6f21e04000-0x6f27215000). A 0x70 floor made each_ball() reject every
-- holder → 0 balls found → FingerMode "can't grab", score/operator captured nothing.
-- 0x60 covers the observed 0x6F–0x7F game heap; valid_S()'s vtable check (not this
-- floor) remains the strong validator, so a looser floor is safe. Exported as
-- PFXCore.heap and used by every PFX mod's pointer validation.
local function heap(p) return p and p > 0x6000000000 and p < 0x8000000000 end

-- ── UPDATE-RESISTANT address resolution (AOB signature → RVA fallback) ───────
-- Mods should NOT hardcode libUnreal.so RVAs (they rot every game update).
-- Instead: resolve(name, sig, rva) — AOBScan the byte signature first (survives
-- updates that only shift addresses), and fall back to base()+rva for the
-- current build. Result cached. sig = a UNIQUE raw/wildcarded pattern (generate
-- with the AOBUnique / aob_make_unique tool, or IDA make_signature). If the AOB
-- and the RVA disagree, the game moved the function → we log it and trust AOB.
local _res_cache = {}
local function signature_at(addr, sig)
  if not addr or addr == 0 or not sig or sig == "" then return false end
  local ok, matched = pcall(function()
    local offset = 0
    for byte in sig:gmatch("%S+") do
      if byte:match("^%x%x$") and MemReadU8(addr + offset) ~= tonumber(byte, 16) then
        return false
      end
      offset = offset + 1
    end
    return offset > 0
  end)
  return ok and matched or false
end
local function resolve(name, sig, rva)
  if _res_cache[name] then return _res_cache[name] end
  local addr = 0
  local rva_addr = rva and (base() + rva) or 0
  -- Most launches use the same binary. Validate the known address in-place
  -- first; a full libUnreal AOB walk can stall one VR frame for ~200 ms.
  if signature_at(rva_addr, sig) then
    addr = rva_addr
  elseif sig and sig ~= "" and rawget(_G, "AOBScan") then
    pcall(function()
      local m = AOBScan(sig, "libUnreal.so", 2)
      if m and #m == 1 then addr = m[1].abs end
    end)
  end
  if addr == 0 then
    Log(TAG .. string.format(": resolve('%s') failed signature validation; refusing stale RVA 0x%X",
      name, rva_addr))
  elseif rva_addr ~= 0 and addr ~= rva_addr then
    Log(TAG .. string.format(": resolve('%s') AOB=0x%X != RVA=0x%X — GAME UPDATED, trusting AOB",
      name, addr, rva_addr))
  end
  -- A failed lookup may be transient while the library is still being mapped.
  -- Cache only verified addresses so a later bounded retry can recover.
  if addr ~= 0 then _res_cache[name] = addr end
  return addr
end

-- ── 2. YUP offsets — THE single place to update on a game update ─────────────
-- (verified for the current build; the game APK bump grew the board struct +0x20)
local OFF = {
  GETBALL    = 0x59199E8,  -- GetBall(S, idx) = *(*(S+ARR) + 8*idx)  (hook x0 = S)
  VTABLE_S   = 0x6cba7c8,  -- S's vtable (validates a captured S)
  ARR        = 0x5E0,      -- S+ARR   = ball holder array
  COUNT      = 0x5E8,      -- S+COUNT = ball holder count (int)
  BALLSIM    = 0x4998F84,  -- ball-sim fn; its x0 = manager M, with *(M+8)==S
  HOLDER_BS  = 0xA8,       -- holder+HOLDER_BS  = ball_struct
  HOLDER_ACT = 0x90,       -- holder+HOLDER_ACT : 1 = simulating
  HOLDER_SKIP= 0x4A,       -- holder+HOLDER_SKIP: !=0 = held in a kicker/lock
  POS        = 0x0,        -- ball_struct+POS = x,y,z floats (table-local m)
  VEL        = 0x38,       -- ball_struct+VEL = vx,vy,vz floats
  RADIUS     = 0xB0,       -- ball_struct+RADIUS (default 0.0135)
  M_STASH    = 0x248,      -- manager+M_STASH : stash bitmask (held/gated balls)
}

-- ── S (board) + M (manager) capture via native hooks ─────────────────────────
_G._CORE_S = _G._CORE_S or 0
_G._CORE_M = _G._CORE_M or 0
local function capture_slots()
  if _G._CORE_CAPTURE_SLOT then return _G._CORE_CAPTURE_SLOT end
  local p; pcall(function() p = CallNativeBySymbol("malloc", "pp", 16) end)
  if not p then return nil end
  local raw = ((type(p) == "number") and p or PtrToInt(p)) & 0x00FFFFFFFFFFFFFF
  if not MemWriteU64(raw, 0) or not MemWriteU64(raw + 8, 0) then return nil end
  _G._CORE_CAPTURE_SLOT = raw
  return raw
end
local function install()
  if _G._CORE_SHOOK == MY_GEN then return end
  local slot = capture_slots()
  if not slot then Log(TAG .. ": S/M capture slot allocation failed"); return end
  local ok_s, ok_m = false, false
  pcall(function()
    ok_s = RegisterNativeCapture(IntToPtr(base() + OFF.GETBALL), "core_getS",
      0, IntToPtr(slot), 0x6000000000, 0x8000000000)
  end)
  pcall(function()
    ok_m = RegisterNativeCapture(IntToPtr(base() + OFF.BALLSIM), "core_getM",
      0, IntToPtr(slot + 8), 0x6000000000, 0x8000000000)
  end)
  if ok_s and ok_m then _G._CORE_SHOOK = MY_GEN end
  Log(TAG .. ": S/M pure-C++ capture hooks = " .. tostring(ok_s and ok_m))
end

local function valid_S(s)
  if not heap(s) then return false end
  local vp = 0; pcall(function() vp = MemReadU64(s) end)
  if vp == base() + OFF.VTABLE_S then return true end
  -- Some tables use a derived board with a different vtable. Validate its
  -- structure instead of rejecting every ball solely by an exact vtable.
  local b = base()
  if vp < b + 0x6000000 or vp >= b + 0xA000000 then return false end
  local n = MemReadU64(s + OFF.COUNT) & 0xFFFFFFFF
  if n < 1 or n > 16 then return false end
  local arr = MemReadU64(s + OFF.ARR)
  if not heap(arr) then return false end
  local holder = MemReadU64(arr)
  if not heap(holder) then return false end
  local bs = MemReadU64(holder + OFF.HOLDER_BS)
  if not heap(bs) then return false end
  local radius = MemReadFloat(bs + OFF.RADIUS)
  return radius and radius > 0.002 and radius < 0.2
end
-- get_S SELF-HEALS. The GetBall-captured _CORE_S goes stale across a table reload
-- (the board S is freed + realloc'd, and GetBall may not re-fire before a caller
-- needs S — that's the "can't grab after reload" bug). The manager M is long-lived
-- and *(M+8) always points at the CURRENT board, so when the fast-path S fails its
-- vtable check, re-derive from M+8, validate it, and re-seed the fast path.
local function get_S()
  local slot = _G._CORE_CAPTURE_SLOT
  local s = slot and MemReadU64(slot) or 0
  if valid_S(s) then return s end
  s = _G._CORE_S or 0
  if valid_S(s) then return s end
  local m = slot and MemReadU64(slot + 8) or 0
  if m ~= 0 then
    local s2 = 0; pcall(function() s2 = MemReadU64(m + 8) end)
    if valid_S(s2) then _G._CORE_S = s2; return s2 end
  end
  return 0
end
local function get_M()
  local slot = _G._CORE_CAPTURE_SLOT
  local m = slot and MemReadU64(slot + 8) or 0
  local s = get_S()
  if m ~= 0 and s ~= 0 and MemReadU64(m + 8) == s then
    _G._CORE_M = m
    return m
  end
  return 0
end

-- iterate the real in-array balls: fn(index, ball_struct, holder)
local function each_ball(fn)
  local s = get_S(); if s == 0 then return end
  local arr = MemReadU64(s + OFF.ARR); if not heap(arr) then return end
  local n = MemReadU64(s + OFF.COUNT) & 0xFFFFFFFF; if n > 16 then n = 16 end
  for i = 0, n - 1 do
    local h = MemReadU64(arr + i * 8)
    if heap(h) then
      local bs = MemReadU64(h + OFF.HOLDER_BS)
      if heap(bs) then fn(i, bs, h) end
    end
  end
end

local function ball_pos(bs) return MemReadFloat(bs + OFF.POS), MemReadFloat(bs + OFF.POS + 4), MemReadFloat(bs + OFF.POS + 8) end
local function ball_radius(bs) return MemReadFloat(bs + OFF.RADIUS) end
local function set_ball_radius(bs, r) pcall(function() MemWriteFloat(bs + OFF.RADIUS, r) end) end
-- simulating AND not held in a kicker/lock
local function ball_active(h)
  return (MemReadU64(h + OFF.HOLDER_ACT) & 0xFFFFFFFF) == 1
     and (MemReadU64(h + OFF.HOLDER_SKIP) & 0xFF) == 0
end
-- validated stash bitmask (nil when untrustworthy → caller falls back)
local function stash_mask()
  local M, s = get_M(), get_S()
  if M == 0 or s == 0 or MemReadU64(M + 8) ~= s then return nil end
  local cnt = MemReadU64(s + OFF.COUNT) & 0xFFFFFFFF
  if cnt == 0 or cnt > 16 then return nil end
  local mask = MemReadU64(M + OFF.M_STASH) & 0xFFFFFFFF
  if (mask >> cnt) ~= 0 then return nil end
  return mask
end

install()

_G.PFXCore = {
  base = base, heap = heap, OFF = OFF, unharden = unharden,
  resolve = resolve, signature_at = signature_at,
  get_S = get_S, get_M = get_M, each_ball = each_ball,
  ball_pos = ball_pos, ball_radius = ball_radius, set_ball_radius = set_ball_radius,
  ball_active = ball_active, stash_mask = stash_mask,
}

pcall(function() RegisterCommand("core_status", function()
  local s, m = get_S(), get_M()
  local slot = _G._CORE_CAPTURE_SLOT or 0
  local raw_s = slot ~= 0 and MemReadU64(slot) or 0
  local raw_m = slot ~= 0 and MemReadU64(slot + 8) or 0
  local vp = heap(raw_s) and MemReadU64(raw_s) or 0
  local count = heap(raw_s) and (MemReadU64(raw_s + OFF.COUNT) & 0xFFFFFFFF) or 0
  return string.format("%s: S=0x%X M=0x%X rawS=0x%X rawM=0x%X vtable=0x%X count=%d base=0x%X",
    TAG, s, m, raw_s, raw_m, vp, count, base())
end) end)

Log(TAG .. ": ready — _G.PFXCore exposed; /proc/self/mem unblocked")
