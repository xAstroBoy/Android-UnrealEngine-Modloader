-- ============================================================================
-- PFX_0_Core — central runtime for PFX mods (name sorts first so it loads first)
-- ============================================================================
-- Three jobs:
--   1. ANTI-TAMPER UNBIND. The game hardens its own process to non-dumpable
--      (PR_SET_DUMPABLE=0), which makes /proc/self/mem root-owned and unreadable
--      by our own uid — so EVERY MemRead*/MemWrite* silently returns 0 and every
--      memory mod dies. We flip it back to dumpable at load AND on a loop, so it
--      survives the game re-hardening after a table load / update.
--   2. UPDATE-PROOF NATIVE ADDRESSES. Every libUnreal.so location a PFX mod
--      touches is a SHAPE signature in the SHAPES registry below, resolved in ONE
--      pass by the loader's ShapeScan (ARM64 relocation-tolerant matching: branch,
--      ADRP and page-offset immediates are masked, struct-offset drift is scored
--      fuzzily, and only a unique high-scoring window is accepted). Results are
--      cached per engine build-id, so only the first launch of a new game build
--      pays for the scan. A game update needs NO new RVAs: specs keep matching.
--      Regenerate/verify a spec with tools/shapesig/shapesig.py.
--   3. CENTRAL YUP ACCESS. Owns the physics-ball chain (S -> holder array ->
--      ball_struct) and exposes it as _G.PFXCore, so other mods read live
--      instances through ONE place.
-- ============================================================================
local TAG = "PFX_0_Core"
Log(TAG .. ": loading — anti-tamper unbind + shape-resolved natives + shared YUP access")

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
-- Game heap floor. The heap base VARIES per launch (ASLR + memory pressure); it
-- has been observed at 0x6F.. as well as 0x7x... valid_S()'s structure checks
-- (not this floor) are the strong validator. Exported as PFXCore.heap.
local function heap(p) return p and p > 0x6000000000 and p < 0x8000000000 end
local function u32(a) return MemReadU64(a) & 0xFFFFFFFF end

-- ── 2. SHAPE registry — THE single list of native locations ─────────────────
-- Each spec: words = reference window (from the build the location was first
-- identified in, PFX VR 1.10 libUnreal md5 fc9f878f…), off = byte offset of the
-- wanted address inside that window, anchors = rare words that seed candidates,
-- ref = word index of an ADRP whose ADRP+ADD/LDR target is the result (data
-- globals / vtables), rva = the window's RVA in the reference build (exact-match
-- fast path). Verified offline against 1.10 and 1.13.0 (md5 7718b0d7…).
local SHAPES = {
  -- crash-source fixes (game null-vcall bugs) — see install_guards()
  task_fin       = { rva = 0x1DB2B2C, off = 0,  anchors = {5,3,10},  words = "A9BE7BFD A9014FF4 910003FD B9400814 37780114 52900001 AA0003F3 97FC0F6A F9400268 AA1303E0 F9405908 D63F0100" },
  sched_blr      = { rva = 0x1D50164, off = 32, anchors = {0,4,7},   words = "2A0A03FC F868D928 B9400909 36E00129 F9400115 F94002A8 AA1503E0 F9405D08 D63F0100 36000440 AA1503E0 94018A78" },
  startup_fn     = { rva = 0x442D518, off = 0,  anchors = {10,2,4},  words = "D10683FF A9147BFD F900ABFC A91667FA A9175FF8 A91857F6 A9194FF4 910503FD D53BD059 AA0003F3 91038020 F9401728" },
  startup_blr    = { rva = 0x442D8A4, off = 32, anchors = {9,7,11},  words = "37000320 AA1803E0 97F4E803 36000140 F9400308 AA1803E0 AA1703E1 F941DD08 D63F0100 91081300 AA1803E1 AA1703E2" },
  destroy_fn     = { rva = 0x476C234, off = 0,  anchors = {2,4,7},   words = "D10583FF A9107BFD A9116FFC A91267FA A9135FF8 A91457F6 A9154FF4 910403FD D53BD058 AA0003F4 AA0103E0 F9401708 2A0303F5 2A0203F6 AA0103F3 F81F03A8" },
  menu_blr       = { rva = 0x476C530, off = 32, anchors = {7,1,5},   words = "37000280 394002E8 35000248 940314EA 37000200 F9400268 AA1303E0 F9410908 D63F0100 36000160 F9400268 AA1303E0" },
  menustate_blr  = { rva = 0x476C728, off = 32, anchors = {3,7,10},  words = "2A1F03E1 974AE9BA 14000002 B9052688 F9400268 AA1303E0 2A1F03E1 F942E908 D63F0100 AA1303E0 52A80001 97552867" },
  destroyfin_blr = { rva = 0x476C7D8, off = 32, anchors = {7,0,11},  words = "6B14001F 54FFFF21 AA1303E0 975BFFF2 F9400268 AA1303E0 52800021 F942F908 D63F0100 AA1303E0 2A1F03E1 52800022" },
  -- physics ball chain
  getball        = { rva = 0x59199D8, off = 16, anchors = {4,11,7},  words = "A9417BFD 910103FF D65F03C0 948DE593 F942F008 F861D900 D65F03C0 D10103FF A9027BFD A9034FF4 910083FD D53BD053" },
  ballsim        = { rva = 0x4998F84, off = 0,  anchors = {5,2,0},   words = "2A0903FB 17FFFFCD F1000694 52800038 54000429 D37CEE99 F94002A8 8B190108 B85F8109 34FFFF29 F85F0100 B4FFFEE0" },
  -- PFX_NoTilt: host tilt manager + WPC switch setter
  notilt_init    = { rva = 0x597CFC8, off = 0,  anchors = {10,15,7}, words = "A9BA7BFD A9016FFC A90267FA A9035FF8 A90457F6 A9054FF4 910003FD D14007FF AA0003F3 D53BD048 F8150FE8 F9401508 F81F03A8 F9400400 F9003660 B9408808" },
  notilt_rearm   = { rva = 0x597DC08, off = 0,  anchors = {11,8,4},  words = "A9BE7BFD A9014FF4 910003FD F9403408 3901241F 52800034 AA0003F3 F9432108 3901711F F9403408 F942D508 39012114" },
  notilt_check   = { rva = 0x597DB48, off = 0,  anchors = {7,4,10},  words = "A9BE7BFD A9014FF4 910003FD F9403408 39412409 AA0003F3 F9432108 39017109 F9403408 F9432108 39417108 340001E8" },
  notilt_vt      = { rva = 0x597CF80, off = 0,  anchors = {9,4,2},   words = "F0016408 9138C108 F9000268 AA1303E0 AD040260 F9400BF3 A8C27BFD D65F03C0 F9403C08 91019001 AA0803E0 17FA8DD1", ref = 0 },
  wpc_swset      = { rva = 0x5AA1FDC, off = 0,  anchors = {4,10,0},  words = "528CCCE8 B9400029 1280000B 72ACCCC8 3940102C 9B287D28 7100019F D37FFD0A 9362FD08 0B0A0108 0B08090A 8B28C008" },
  -- PFX_ScoreControl
  add_core       = { rva = 0x59F3FE0, off = 0,  anchors = {11,1,3},  words = "D10283FF FD001BE8 A9047BFD A9056FFC A90667FA A9075FF8 A90857F6 A9094FF4 910103FD D53BD05B 1E2E1008 2A0303FC" },
  add_wrap       = { rva = 0x59B6DE0, off = 0,  anchors = {8,29,2},  words = "D10103FF A9027BFD F9001BF3 910083FD D53BD053 F9401668 F81F83A8 910023E8 F942D400 9400F477 910023E0 97FBB8DF F9401668 F85F83A9 EB09011F 540000A1 A9427BFD F9401BF3 910103FF D65F03C0 948B7080 D10103FF A9027BFD F9001BF3 910083FD D53BD053 F9401668 F81F83A8 910023E8 F940F400 9400F462 910023E0" },
  rom_read       = { rva = 0x5A39708, off = 0,  anchors = {11,5,7},  words = "A9BC7BFD A9015FF8 A90257F6 A9034FF4 910003FD 7100045F 5400046B 2A0203F3 2A0103F4 AA0003F5 AA1F03F6 52800C97" },
  rom_refresh    = { rva = 0x5AA3FC4, off = 0,  anchors = {10,4,6},  words = "A9BD7BFD A90157F6 A9024FF4 910003FD BD40E001 F9406C08 F9400414 1E203820 1E202008 BD00E000 FA40D904 54000140" },
  wpc_read       = { rva = 0x5A82FE8, off = 0,  anchors = {1,3,6},   words = "8B21CC08 F9760509 F9762508 8B090100 D65F03C0 A9BA7BFD F9000BFB A90267FA A9035FF8 A90457F6 A9054FF4 910003FD" },
  wpc_addscore   = { rva = 0x5AA9D94, off = 0,  anchors = {4,6,1},   words = "F9400408 F9400021 AA1F03E2 2A1F03E3 F9489500 F9400008 F9400104 D61F0080 D10143FF A9027BFD A90357F6 A9044FF4" },
  -- YUPCheatManager.ToggleROMDebug globals (PFX_NativeCheats, PFX_OperatorMenu)
  romdbg         = { rva = 0x5E48910, off = 0,  anchors = {3,9},     words = "D00188E8 91054108 39400109 52000129 39000109 D65F03C0 F0019C68 F9442500 D65F03C0 F9402C08 B4000068 F9402100", ref = 0 },
  romstate       = { rva = 0x5E488F8, off = 0,  anchors = {9},       words = "F0019C68 F9442908 F9402D08 B4000108 F9402108 B40000C8 D00188E8 91054108 39400109 52000129 39000109 D65F03C0", ref = 0 },
  -- PFX_OperatorMenu: Williams ROM coin door / debug natives. Reference build
  -- is 1.13.0 (rva = 1.13 window); every window was also verified to resolve
  -- uniquely in 1.10 at the same relative layout, so a relink keeps them.
  wpc_coindoor   = { rva = 0x5AADB2C, off = 0,  anchors = {2,15,8},  words = "B9400029 52800028 528C4BAA 3940102B 51000529 1AC92108 386A6809 7100017F 0A28012C 2A080128 1A880188 382A6808 D65F03C0 B9400029 52800028 528C4BCA" },
  wpc_dbgtoggle  = { rva = 0x5AADBA0, off = 0,  anchors = {27,31,29}, words = "D10103FF A9027BFD A9034FF4 910083FD D53BD054 AA0003F3 910023E0 F9401688 F81F83A8 9001A8C8 91368108 A900FFE8 97F7FFBA 910023E1 AA1303E0 940001CE 910023E0 97F5831F F9401688 F85F83A9 EB09011F 540000A1 A9434FF4 A9427BFD 910103FF D65F03C0 9488E0D2 52984549 52800028 72A00089 3907E008 3829681F" },
  wpc_playsound  = { rva = 0x5AADB94, off = 0,  anchors = {0,3,7},   words = "79400021 9103C000 17FFAF75 D10103FF A9027BFD A9034FF4 910083FD D53BD054 AA0003F3 910023E0 F9401688 F81F83A8" },
  s11_swset      = { rva = 0x5AA17C4, off = 0,  anchors = {10,5,8},  words = "A9BE7BFD A9014FF4 910003FD AA0103F4 AA0003F3 F9407C00 B9400021 97FE8E7E F9407E60 B9400281 39401282 97FE8E8A" },
  s11_coindoor   = { rva = 0x5AA1868, off = 0,  anchors = {2,7,0},   words = "B9400028 F9407C00 39401022 2A0803E1 17FE8E82 B9400028 F9407C00 39401022 2A0803E1 17FE8E87 D10103FF A9027BFD" },
  s11_dbgtoggle  = { rva = 0x5AA1890, off = 0,  anchors = {11,29,0}, words = "D10103FF A9027BFD A9034FF4 910083FD D53BD054 AA0003F3 910023E0 F9401688 F81F83A8 9001A928 91368108 A900FFE8 97F8307E 910023E1 AA1303E0 94000DC5 910023E0 97F5B3E3 F9401688 F85F83A9 EB09011F 540000A1 A9434FF4 A9427BFD 910103FF D65F03C0 94891196 D10183FF A9027BFD F9001BF7 A90457F6 A9054FF4" },
  s11_dbgtext    = { rva = 0x5AA1A20, off = 0,  anchors = {7,9,3},   words = "A9BE7BFD F9000BF3 910003FD F9400028 AA0003F3 B4000188 B9400821 528A2F09 AA0803E0 8B090262 52801003 97F56177" },
  s11_dbgclear   = { rva = 0x5AA1A38, off = 64, anchors = {1,7,11},  words = "B9400821 528A2F09 AA0803E0 8B090262 52801003 97F56177 528A2E88 B8286A60 F9400BF3 A8C27BFD D65F03C0 528A2E88" },
  -- PFX_MaxAll: local achievement-unlocked check
  maxall_achi    = { rva = 0x60A33D8, off = 32, anchors = {14,9,12}, words = "540000E1 A9454FF4 A94457F6 A9435FF8 A9427BFD 910183FF D65F03C0 946FBF0F B9407008 B9409C09 6B09011F 540002C0 B940B008 F9405409 9102800A 51000508" },
}

-- name -> absolute address (0 = unresolved); row details for diagnostics.
-- Per Lua load: a hot reload re-asks ShapeScan, which answers from the loader's
-- in-process cache without rescanning.
local _shape = nil
_G._CORE_SHAPE_ROWS = {}
local function shapes()
  if _shape then return _shape end
  local out = {}
  _shape = out
  if not rawget(_G, "ShapeScan") then
    Log(TAG .. ": ShapeScan unavailable (old loader) — native features stay disabled")
    return out
  end
  local batch = {}
  for name, s in pairs(SHAPES) do
    batch[#batch + 1] = { name = name, words = s.words, anchors = s.anchors,
                          off = s.off, ref = s.ref, rva = s.rva }
  end
  local t0 = os.clock()
  local ok, rows = pcall(ShapeScan, batch)
  if not ok or type(rows) ~= "table" then
    Log(TAG .. ": ShapeScan failed: " .. tostring(rows))
    return out
  end
  local hit, missing = 0, {}
  for name, row in pairs(rows) do
    _G._CORE_SHAPE_ROWS[name] = row
    if row.addr and row.addr ~= 0 then
      out[name] = row.addr
      hit = hit + 1
    else
      missing[#missing + 1] = name .. "(" .. tostring(row.source) .. ")"
    end
  end
  Log(TAG .. string.format(": %d/%d native shapes resolved in %.0f ms (build %s)%s",
    hit, #batch, (os.clock() - t0) * 1000, tostring(ShapeBuildKey and ShapeBuildKey() or "?"),
    #missing > 0 and (" — MISSING: " .. table.concat(missing, ", ")) or ""))
  return out
end
local function addr(name) return shapes()[name] or 0 end

-- ── Legacy AOB resolve (mods that predate the shape registry) ───────────────
-- resolve(name, sig, rva): a name present in SHAPES always wins. Otherwise the
-- old path: validate the byte signature at base+rva, else one AOBScan.
local _res_cache = {}
local function signature_at(addr_, sig)
  if not addr_ or addr_ == 0 or not sig or sig == "" then return false end
  local ok, matched = pcall(function()
    local offset = 0
    for byte in sig:gmatch("%S+") do
      if byte:match("^%x%x$") and MemReadU8(addr_ + offset) ~= tonumber(byte, 16) then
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
  local a = addr(name)
  if a ~= 0 then _res_cache[name] = a; return a end
  if SHAPES[name] then return 0 end -- known location, shape did not match: never guess
  local rva_addr = rva and (base() + rva) or 0
  if signature_at(rva_addr, sig) then
    a = rva_addr
  elseif sig and sig ~= "" and rawget(_G, "AOBScan") then
    pcall(function()
      local m = AOBScan(sig, "libUnreal.so", 2)
      if m and #m == 1 then a = m[1].abs end
    end)
  end
  if a == 0 then
    Log(TAG .. string.format(": resolve('%s') failed signature validation; refusing stale RVA 0x%X",
      name, rva_addr))
  else
    _res_cache[name] = a
  end
  return a
end

-- ── Crash-source fixes at shape-resolved sites ──────────────────────────────
-- Each site is re-checked instruction-exact before patching: the shape match
-- proves identity, the word check proves the patch is the one we expect.
local function words_at(a, w1, w2)
  if a == 0 then return false end
  local ok, good = pcall(function() return u32(a) == w1 and (not w2 or u32(a + 4) == w2) end)
  return ok and good
end
local function blr_site(name, slot_ldr)
  -- slot_ldr = the "ldr x8, [x8|x0, #slot]" right before the BLR X8
  local a = addr(name)
  return a ~= 0 and words_at(a - 4, slot_ldr, 0xD63F0100) and a or 0
end
local function guard_log(what, result)
  Log(TAG .. ": " .. what .. " = " .. tostring(result))
end
local function install_guards()
  if _G._CORE_GUARDS then return end -- natives persist across Lua hot-reloads
  _G._CORE_GUARDS = true
  -- Task graph finalization can receive an object whose virtual destructor
  -- slot is null. Reject that task before Unreal mutates its flags.
  pcall(function()
    local entry = addr("task_fin")
    if words_at(entry, 0xA9BE7BFD, 0xA9014FF4) then
      guard_log("task finalizer preflight", InstallVTablePreflightGuard(IntToPtr(entry), 0,
        {0xB0}, "pfx_task_finalizer_preflight"))
    else guard_log("task finalizer preflight", "skipped (shape unresolved)") end
  end)
  -- The rejected task may still sit in the scheduler's current array: guard its
  -- virtual dispatch (null slot +0xB8).
  pcall(function()
    local site = blr_site("sched_blr", 0xF9405D08)
    if site ~= 0 then
      guard_log("task scheduler null-vcall source fix",
        InstallNullBLRX8Guard(IntToPtr(site), "pfx_task_scheduler_vcall_x8"))
    else guard_log("task scheduler null-vcall source fix", "skipped (shape unresolved)") end
  end)
  -- Startup: an indirect virtual call through a null slot.
  pcall(function()
    local entry = addr("startup_fn")
    if words_at(entry, 0xD10683FF, 0xA9147BFD) then
      guard_log("startup null-vcall guard", InstallCrashGuard(IntToPtr(entry), "pfx_startup_vcall"))
      local site = blr_site("startup_blr", 0xF941DD08)
      if site ~= 0 then
        guard_log("startup null-vcall source guard",
          InstallNullBLRX8Guard(IntToPtr(site), "pfx_startup_vcall_x8"))
      end
    else guard_log("startup null-vcall guard", "skipped (shape unresolved)") end
  end)
  -- Validate the UObject's required vtable slots before the destruction routine
  -- mutates flags or detaches children.
  pcall(function()
    local entry = addr("destroy_fn")
    if words_at(entry, 0xD10583FF, 0xA9107BFD) then
      guard_log("UObject destroy preflight", InstallVTablePreflightGuard(IntToPtr(entry), 1,
        {0x210, 0x218, 0x5D0, 0x5F0}, "pfx_uobject_destroy_preflight"))
    else guard_log("UObject destroy preflight", "skipped (shape unresolved)") end
  end)
  local blrs = {
    { "menu_blr",       0xF9410908, "menu null-vcall source guard",        "pfx_menu_vcall_x8" },
    { "menustate_blr",  0xF942E908, "menu state null-vcall source fix",    "pfx_menu_state_vcall_x8" },
    { "destroyfin_blr", 0xF942F908, "destroy finalizer null-vcall source fix", "pfx_destroy_finalizer_vcall_x8" },
  }
  for _, g in ipairs(blrs) do
    pcall(function()
      local site = blr_site(g[1], g[2])
      if site ~= 0 then guard_log(g[3], InstallNullBLRX8Guard(IntToPtr(site), g[4]))
      else guard_log(g[3], "skipped (shape unresolved)") end
    end)
  end
end

-- ── 3. YUP offsets ───────────────────────────────────────────────────────────
-- ARR/COUNT follow the board struct, which grows between game builds (1.10:
-- 0x5E0, 1.13: 0x600). They are read from GetBall's own first instruction
-- (ldr x8, [x0, #ARR]) so a struct change needs no edit here.
local OFF = {
  ARR        = 0x600,      -- S+ARR   = ball holder array (derived at load)
  COUNT      = 0x608,      -- S+COUNT = ball holder count (int) = ARR + 8
  VTABLE_S   = 0,          -- board vtable, learned from the first validated S
  HOLDER_BS  = 0xA8,       -- holder+HOLDER_BS  = ball_struct
  HOLDER_ACT = 0x90,       -- holder+HOLDER_ACT : 1 = simulating
  HOLDER_SKIP= 0x4A,       -- holder+HOLDER_SKIP: !=0 = held in a kicker/lock
  POS        = 0x0,        -- ball_struct+POS = x,y,z floats (table-local m)
  VEL        = 0x38,       -- ball_struct+VEL = vx,vy,vz floats
  RADIUS     = 0xB0,       -- ball_struct+RADIUS (default 0.0135)
  M_STASH    = 0x248,      -- manager+M_STASH : stash bitmask (held/gated balls)
}
local function derive_offsets()
  -- After a hot reload GetBall's prologue is a hook trampoline: reuse the
  -- value derived from the pristine instruction on first load.
  if _G._CORE_ARR then OFF.ARR = _G._CORE_ARR
  else
    local gb = addr("getball")
    if gb ~= 0 then
      local w = u32(gb)
      -- LDR Xt, [X0, #imm12*8]  (Rn = x0)
      if (w & 0xFFC003E0) == 0xF9400000 then
        OFF.ARR = ((w >> 10) & 0xFFF) * 8
        _G._CORE_ARR = OFF.ARR
      else
        Log(TAG .. string.format(": GetBall first word 0x%08X unexpected; ARR stays 0x%X", w, OFF.ARR))
      end
    end
  end
  OFF.COUNT = OFF.ARR + 8
  OFF.VTABLE_S = _G._CORE_VTABLE_S or 0
end
local function offsets_log()
  Log(TAG .. string.format(": board offsets ARR=0x%X COUNT=0x%X", OFF.ARR, OFF.COUNT))
end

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
  local gb, bs = addr("getball"), addr("ballsim")
  if gb == 0 or bs == 0 then
    Log(TAG .. ": S/M capture not armed — GetBall/ball-sim shapes unresolved")
    _G._CORE_SHOOK = MY_GEN
    return
  end
  local ok_s, ok_m = false, false
  pcall(function()
    ok_s = RegisterNativeCapture(IntToPtr(gb), "core_getS",
      0, IntToPtr(slot), 0x6000000000, 0x8000000000)
  end)
  pcall(function()
    ok_m = RegisterNativeCapture(IntToPtr(bs), "core_getM",
      0, IntToPtr(slot + 8), 0x6000000000, 0x8000000000)
  end)
  if ok_s and ok_m then _G._CORE_SHOOK = MY_GEN end
  Log(TAG .. string.format(": S/M pure-C++ capture hooks = %s (GetBall rva 0x%X, ball-sim rva 0x%X)",
    tostring(ok_s and ok_m), gb - base(), bs - base()))
end

-- A board is accepted by its learned vtable, or structurally: a vtable inside
-- the module's data, a sane ball count, and a first ball with a sane radius.
-- The first structurally valid board teaches the vtable for the fast path.
local function valid_S(s)
  if not heap(s) then return false end
  local vp = 0; pcall(function() vp = MemReadU64(s) end)
  if OFF.VTABLE_S ~= 0 and vp == OFF.VTABLE_S then return true end
  local b = base()
  if vp < b + 0x6000000 or vp >= b + 0xA000000 then return false end
  local n = u32(s + OFF.COUNT)
  if n < 1 or n > 16 then return false end
  local arr = MemReadU64(s + OFF.ARR)
  if not heap(arr) then return false end
  local holder = MemReadU64(arr)
  if not heap(holder) then return false end
  local bs = MemReadU64(holder + OFF.HOLDER_BS)
  if not heap(bs) then return false end
  local radius = MemReadFloat(bs + OFF.RADIUS)
  if not (radius and radius > 0.002 and radius < 0.2) then return false end
  if OFF.VTABLE_S == 0 then
    OFF.VTABLE_S = vp
    _G._CORE_VTABLE_S = vp
    Log(TAG .. string.format(": learned board vtable rva 0x%X", vp - b))
  end
  return true
end
-- get_S SELF-HEALS. The GetBall-captured S goes stale across a table reload
-- (the board is freed + realloc'd, and GetBall may not re-fire before a caller
-- needs S). The manager M is long-lived and *(M+8) always points at the CURRENT
-- board, so when the fast-path S fails validation, re-derive from M+8.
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
  local n = u32(s + OFF.COUNT); if n > 16 then n = 16 end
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
  return u32(h + OFF.HOLDER_ACT) == 1
     and (MemReadU64(h + OFF.HOLDER_SKIP) & 0xFF) == 0
end
-- validated stash bitmask (nil when untrustworthy → caller falls back)
local function stash_mask()
  local M, s = get_M(), get_S()
  if M == 0 or s == 0 or MemReadU64(M + 8) ~= s then return nil end
  local cnt = u32(s + OFF.COUNT)
  if cnt == 0 or cnt > 16 then return nil end
  local mask = u32(M + OFF.M_STASH)
  if (mask >> cnt) ~= 0 then return nil end
  return mask
end

-- ── Boot sequence ────────────────────────────────────────────────────────────
shapes()
derive_offsets()
offsets_log()
install_guards()
install()

_G.PFXCore = {
  base = base, heap = heap, OFF = OFF, unharden = unharden,
  addr = addr, shapes = SHAPES,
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
  local count = heap(raw_s) and u32(raw_s + OFF.COUNT) or 0
  local n, hit = 0, 0
  for name in pairs(SHAPES) do n = n + 1; if addr(name) ~= 0 then hit = hit + 1 end end
  return string.format("%s: S=0x%X M=0x%X rawS=0x%X rawM=0x%X vtable=0x%X count=%d base=0x%X ARR=0x%X shapes=%d/%d",
    TAG, s, m, raw_s, raw_m, vp, count, base(), OFF.ARR, hit, n)
end) end)

pcall(function() RegisterCommand("core_shapes", function()
  local names = {}
  for name in pairs(SHAPES) do names[#names + 1] = name end
  table.sort(names)
  local b, lines = base(), { TAG .. ": build " .. tostring(ShapeBuildKey and ShapeBuildKey() or "?") }
  for _, name in ipairs(names) do
    local a, row = addr(name), _G._CORE_SHAPE_ROWS[name] or {}
    lines[#lines + 1] = string.format("  %-15s %s  %s best=%.3f second=%.3f",
      name, a ~= 0 and string.format("rva 0x%X", a - b) or "UNRESOLVED",
      tostring(row.source), row.best or 0, row.second or 0)
  end
  return table.concat(lines, "\n")
end) end)

Log(TAG .. ": ready — _G.PFXCore exposed; /proc/self/mem unblocked")
