-- ============================================================================
-- PFX_DevCheats — drive the game's OWN developer cheats (PFXCheatManager)
-- ============================================================================
-- The devs left a full UPFXCheatManager with unlock/max cheats. Shipping builds
-- don't create a cheat-manager instance (EnableCheats is a no-op), so we construct
-- one the correct way via EnableCheatsAsync — which now works because the modloader's
-- UE5 object construction was fixed (StaticConstructObject_Internal params-struct ABI +
-- correct resolver). A REAL instance (outer = PlayerController) has full game/player
-- context AND is GUObjectArray-resident, so param-cheats (o:Call) run on it.
--
-- Falls back to the class CDO (also now callable, via the CDO guard relaxation) if a
-- real instance can't be made yet.
-- ============================================================================
local TAG = "PFX_DevCheats"
Log(TAG .. ": loading — real cheat-manager construction + game-thread dispatch")

local _cached_pc = nil
local function find_pc()
  if _cached_pc and _cached_pc.IsValid and _cached_pc:IsValid() then return _cached_pc end
  for _, cn in ipairs({ "BP_PlayerController_C", "PlayerController" }) do
    local o = FindFirstOf(cn); if o and o.IsValid and o:IsValid() then _cached_pc = o; return o end
  end
end

-- Ensure a real cheat manager exists (construct once), return the best callable target.
local _enabled = false
local function get_cm()
  local cm = FindFirstOf("BP_CheatManager_C")
  if cm and cm.IsValid and cm:IsValid() then return cm, true end
  if not _enabled then
    local pc = find_pc()
    if pc then pcall(function() EnableCheatsAsync(pc) end); _enabled = true end
  end
  cm = FindFirstOf("BP_CheatManager_C")
  if cm and cm.IsValid and cm:IsValid() then return cm, true end
  -- fallback: class default object (callable via CDO guard relaxation)
  local cdo = GetCDO("PFXCheatManager")
  if cdo and cdo.IsValid and cdo:IsValid() then return cdo, false end
  return nil, false
end

-- Fire a PFXCheatManager cheat by name. Parameterless -> CallAsync (game thread);
-- with args -> o:Call (marshals params + game thread + crash-guarded).
local function cheat(name, ...)
  local cm = get_cm()
  if not cm then Log(TAG .. ": no cheat manager"); return false end
  local args = { ... }
  local ok = false
  if #args > 0 then
    pcall(function() ok = cm:Call(name, table.unpack(args)) end)
  else
    pcall(function() ok = CallAsync(cm, name) end)
  end
  Log(TAG .. ": fired " .. name .. " -> " .. tostring(ok))
  return ok
end
_G.PFXCheat = cheat

-- SAFE parameterless cheats (run from any state)
local SAFE = {
  unlock_trophies = "PFXDebug_TableAwardUnlockAll",
  unlock_tables   = "PFXDebug_UserInventory_UnLockAllTables",
}
-- CONTEXT-SENSITIVE (championship/mastery must be loaded — championship menu)
local CTX = {
  max_championship  = "PFXDebug_Championship_MaxAll",
  max_champ_mastery = "PFXDebug_Championship_MasteryMaxAll",
  max_table_mastery = "PFXDebug_TableMasteryMaxAll",
  max_table_perks   = "PFXDebug_TablePerkMaxAll",
}
for cmd, fn in pairs(SAFE) do
  pcall(function() RegisterCommand(cmd, function() cheat(fn); return TAG .. ": " .. fn end) end)
end
for cmd, fn in pairs(CTX) do
  pcall(function() RegisterCommand(cmd, function() cheat(fn); return TAG .. ": " .. fn .. " (championship menu only!)" end) end)
end

-- Unlock all collectibles in a named bundle (e.g. the hub Trophy Wall). Param cheat.
pcall(function() RegisterCommand("unlock_bundle", function(bundle)
  if not bundle or bundle == "" then return TAG .. ": usage: unlock_bundle <BundleName>" end
  cheat("PFXDebug_Collectibles_UnlockAllEntriesInBundle", bundle)
  return TAG .. ": unlocked bundle " .. bundle
end) end)

-- Arbitrary cheat by name + optional args: cheat_run <Name> [arg]
pcall(function() RegisterCommand("cheat_run", function(name, a1)
  if not name or name == "" then return TAG .. ": usage: cheat_run <PFXDebug_Name> [arg]" end
  if a1 and a1 ~= "" then cheat(name, a1) else cheat(name) end
  return TAG .. ": fired " .. name
end) end)

-- Unlock trophies + all tables (safe set) in one go.
pcall(function() RegisterCommand("unlock_all", function()
  for _, fn in pairs(SAFE) do cheat(fn) end
  return TAG .. ": fired safe unlock cheats (trophies + tables)"
end) end)

-- ============================================================================
-- ZEN HIDDEN / DEV ENGINE CONTROLS (reverse-engineered from libUnreal.so 1.13)
--   * Native Zen God Mode:  S + 0x9E7 (u8, OR'd with TableContext+0x7A4) +
--                           godModeSaveChance @ lib+0x8fc9308 (float -> 100.0)
--                           DEBUG_godMode_scale @ lib+0x8fc9248 (float)
--   * Native Table Speed:   S + 0x544 (float) + (*(S+0x3D8))->vtable[0xD8](clk, spd * *(S+0xA14))
--   * HMD Debug HUD:        WBP_DebugLogHmd_C:ShowShippingDebugText / HideShippingDebugText
--   * Hidden BP_CheatManager_C dev actions: PinWristMenu, ToggleCapsuleVisibility,
--                           ToggleTestCameraViewMR, TableIsolation, ToggleROMDebug
-- ============================================================================
local OFF_S_SPEED     = 0x544
local OFF_S_BASEMULT  = 0xA14
local OFF_S_CLOCK     = 0x3D8
local OFF_S_GODMODE   = 0x9E7
local OFF_LIB_GMSCALE = 0x8FC9248
local OFF_LIB_GMCHANCE= 0x8FC9308

local zen_god_on   = false
local zen_speed    = 1.0
local zen_hud_on   = false
local zen_iso_on   = false

local function get_S()
  return (_G.PFXCore and _G.PFXCore.get_S and _G.PFXCore.get_S()) or 0
end

local function is_heap_ptr(p)
  return p and p > 0x6000000000 and p < 0x8000000000
end

local function set_god_mode(on)
  zen_god_on = not not on
  local s = get_S()
  local base = YUP and YUP.GetLibBase and YUP.GetLibBase() or 0
  if base ~= 0 then
    pcall(function() MemWriteFloat(base + OFF_LIB_GMCHANCE, zen_god_on and 100.0 or 99.5) end)
  end
  if s ~= 0 then
    pcall(function() MemWriteU8(s + OFF_S_GODMODE, zen_god_on and 1 or 0) end)
  end
  Log(TAG .. ": Zen GodMode -> " .. (zen_god_on and "ON (S+0x9E7=1, chance=100%)" or "OFF"))
  return zen_god_on
end

local function set_table_speed(spd)
  spd = tonumber(spd) or 1.0
  if spd < 0.25 then spd = 0.25 elseif spd > 2.5 then spd = 2.5 end
  zen_speed = spd
  local s = get_S()
  if s == 0 then return false, "no table" end
  local ok = false
  pcall(function()
    local clk = MemReadU64(s + OFF_S_CLOCK)
    if not is_heap_ptr(clk) then return end
    local vt = MemReadU64(clk)
    local fn = (vt > 0x1000000000) and MemReadU64(vt + 0xD8) or 0
    if fn == 0 then return end
    local mult = MemReadFloat(s + OFF_S_BASEMULT)
    if not mult or mult <= 0.01 or mult > 10.0 then mult = 1.0 end
    MemWriteFloat(s + OFF_S_SPEED, spd)
    CallNative(IntToPtr(fn), "vpf", IntToPtr(clk), spd * mult)
    ok = true
  end)
  Log(TAG .. string.format(": TableSpeed -> %.2fx (ok=%s)", spd, tostring(ok)))
  return ok, string.format("%.2fx", spd)
end

local function update_debug_hud()
  local hud = FindFirstOf("WBP_DebugLogHmd_C")
  if not (hud and hud.IsValid and hud:IsValid()) then return false end
  if not zen_hud_on then
    pcall(function() hud:Call("HideShippingDebugText") end)
    return true
  end
  local s = get_S()
  local score_txt = "--"
  pcall(function()
    if _G.PFX_ScoreControl and _G.PFX_ScoreControl.total then
      local v = _G.PFX_ScoreControl.total()
      if v then score_txt = tostring(v) end
    end
  end)
  local msg = string.format("ZEN DEV | GodMode:%s | Speed:%.2fx | Score:%s | S:%s",
    zen_god_on and "ON" or "OFF", zen_speed, score_txt, s ~= 0 and "LIVE" or "HUB")
  pcall(function() hud:Call("ShowShippingDebugText", msg) end)
  return true
end

local function set_debug_hud(on)
  zen_hud_on = not not on
  update_debug_hud()
  Log(TAG .. ": HMD Debug HUD -> " .. (zen_hud_on and "ON" or "OFF"))
  return zen_hud_on
end

-- Keep GodMode & Debug HUD refreshed on table load/switch
_G._ZENDEV_GEN = (_G._ZENDEV_GEN or 0) + 1
local my_gen = _G._ZENDEV_GEN
LoopAsync(1500, function()
  if _G._ZENDEV_GEN ~= my_gen then return true end
  if zen_god_on then
    local s = get_S()
    if s ~= 0 and (MemReadU8(s + OFF_S_GODMODE) & 0xFF) == 0 then
      pcall(function() MemWriteU8(s + OFF_S_GODMODE, 1) end)
    end
  end
  if zen_hud_on then pcall(update_debug_hud) end
  return false
end)

_G.PFX_ZenDev = {
  set_god_mode = set_god_mode,
  is_god_mode  = function() return zen_god_on end,
  set_table_speed = set_table_speed,
  get_table_speed = function() return zen_speed end,
  set_debug_hud = set_debug_hud,
  is_debug_hud  = function() return zen_hud_on end,
  pin_wrist_menu = function() return cheat("PFXDEBUG_PinWristMenu"), "WristMenu pinned" end,
  toggle_capsule = function() return cheat("PFXDebug_Pawn_ToggleCapsuleVisibility"), "Capsule toggled" end,
  toggle_mr_cam  = function() return cheat("PFXDEBUG_ToggleTestCameraViewMR"), "MR Cam toggled" end,
  toggle_isolation = function()
    zen_iso_on = not zen_iso_on
    cheat("PFXDebug_Performance_TableIsolation", zen_iso_on)
    return zen_iso_on, "Isolation: " .. (zen_iso_on and "ON" or "OFF")
  end,
  toggle_rom_debug = function() return cheat("ToggleROMDebug"), "ROM Debug toggled" end,
}

pcall(function() RegisterCommand("zendev_god", function(v)
  local on = (v == "1" or v == "true" or v == "on")
  set_god_mode(on)
  return TAG .. ": Zen GodMode = " .. tostring(zen_god_on)
end) end)
pcall(function() RegisterCommand("zendev_speed", function(v)
  local ok, msg = set_table_speed(tonumber(v) or 1.0)
  return TAG .. ": TableSpeed = " .. tostring(msg) .. " (ok=" .. tostring(ok) .. ")"
end) end)
pcall(function() RegisterCommand("zendev_hud", function(v)
  local on = (v == "1" or v == "true" or v == "on")
  set_debug_hud(on)
  return TAG .. ": HMD Debug HUD = " .. tostring(zen_hud_on)
end) end)
pcall(function() RegisterCommand("zendev_status", function()
  local s = get_S()
  return string.format("%s: god=%s speed=%.2fx hud=%s S=0x%X", TAG, tostring(zen_god_on), zen_speed, tostring(zen_hud_on), s)
end) end)

-- ============================================================================
-- ZEN TABLE-SPECIFIC DEBUG & OPERATOR MENU (dynamic per-table discovery!)
-- Discovered in libUnreal.so 1.13 + verified live on Brothers in Arms:
--   * S+0x5B8 -> OperatorMenu* (built-in Zen DMD Operator Menu: Adjustments,
--                Bookkeeping, Test [Lamp/Flasher/Sound/DMD Anim], Utilities)
--   * S::enterOperatorMenu(S) = base + 0x59A47D8
--   * S::exitOperatorMenu(S)  = base + 0x59A467C
--   * Active GUI nav: gui = *(opm+0xA8); enter=+0xD8, left=+0xE0, right=+0xE8, back=+0xF0
--   * Direct tester jump: tester->vtable[0xD0](tester) after enterOperatorMenu
--   * S+0x68/0x70 -> All live YUP script objects ({u32 oid, u32 cid, u64 obj} x16B)
--   * DebugKeys::trigger(obj) = base + 0x59AE4E4 (fires pressed signal live!)
--   * TableDebugInterface: debugSave = base + 0x59AF254, debugLoad = base + 0x59AF19C
-- ============================================================================
local RVA_OPM_ENTER  = 0x59A47D8
local RVA_OPM_EXIT   = 0x59A467C
local RVA_S_RESET    = 0x5932E4C
local RVA_LM_STOPALL = 0x59F96D8
local RVA_LM_CLEAR   = 0x59F999C
local RVA_FLASHER_VT = 0x865BF98
local RVA_DK_TRIGGER = 0x59AE4E4
local RVA_DK_VTABLE  = 0x8656E10
local RVA_TDI_SAVE   = 0x59AF254
local RVA_TDI_LOAD   = 0x59AF19C
local RVA_CLASSTABLE = 0x8FC50C8
local OFF_S_OBJS     = 0x68
local OFF_S_OBJCNT   = 0x70
local OFF_S_OPM      = 0x5B8
local OFF_OPM_GUI    = 0xA8
local OFF_OPM_CORE   = 0xB8

local _class_id_cache = nil

local function read_yup_str(addr)
  if not addr or addr < 0x100000000 then return "" end
  local p = MemReadU64(addr)
  local n = MemReadU32(addr + 8)
  if not p or p < 0x100000000 or not n or n <= 0 or n > 256 then return "" end
  local bytes = {}
  for i = 0, n - 1 do
    local b = MemReadU8(p + i)
    if not b or b == 0 then break end
    bytes[#bytes + 1] = string.char(b)
  end
  return table.concat(bytes)
end

local function get_class_map()
  if _class_id_cache then return _class_id_cache end
  local base = YUP and YUP.GetLibBase and YUP.GetLibBase() or 0
  if base == 0 then return {} end
  local ctab_ptr = MemReadU64(base + RVA_CLASSTABLE)
  local ctab_cnt = MemReadU32(base + RVA_CLASSTABLE + 8)
  if not ctab_ptr or ctab_ptr < 0x100000000 or not ctab_cnt or ctab_cnt <= 0 or ctab_cnt > 5000 then
    return {}
  end
  local id2name, name2id = {}, {}
  for i = 0, ctab_cnt - 1 do
    local e = ctab_ptr + i * 0x18
    local cname = read_yup_str(e)
    local meta = MemReadU64(e + 0x10)
    if meta and meta > 0x100000000 and cname ~= "" then
      local cid = MemReadU32(meta + 8)
      id2name[cid] = cname
      name2id[cname] = cid
    end
  end
  _class_id_cache = { id2name = id2name, name2id = name2id }
  return _class_id_cache
end

local function find_objects_by_class(class_name)
  local s = get_S()
  if s == 0 then return {} end
  local cmap = get_class_map()
  local target_cid = cmap.name2id and cmap.name2id[class_name]
  if not target_cid then return {} end
  local arr = MemReadU64(s + OFF_S_OBJS)
  local cnt = MemReadU32(s + OFF_S_OBJCNT)
  if not arr or arr < 0x100000000 or not cnt or cnt <= 0 or cnt > 60000 then return {} end
  local res, seen = {}, {}
  for i = 0, cnt - 1 do
    local e = arr + i * 16
    local cid = MemReadU32(e + 4)
    if cid == target_cid then
      local obj = MemReadU64(e + 8)
      if obj and obj > 0x100000000 and not seen[obj] then
        seen[obj] = true
        res[#res + 1] = obj
      end
    end
  end
  return res
end

local function opmenu_ptr()
  local s = get_S()
  if s == 0 then return 0, 0 end
  local opm = MemReadU64(s + OFF_S_OPM)
  if not is_heap_ptr(opm) then return 0, s end
  return opm, s
end

local function opmenu_is_open()
  local opm = opmenu_ptr()
  if opm == 0 then return false end
  local active = MemReadU64(opm + OFF_OPM_CORE)
  return is_heap_ptr(active)
end

local function opmenu_current()
  local opm = opmenu_ptr()
  if opm == 0 then return nil end
  local gui = MemReadU64(opm + OFF_OPM_GUI)
  if not is_heap_ptr(gui) then return nil end
  local lbl = read_yup_str(gui + 0x68)
  local nm  = read_yup_str(gui + 0x28)
  return (lbl ~= "" and lbl) or (nm ~= "" and nm) or "Active"
end

-- Native Zen DotMatrix Texture Display (100% Zen's real 512x128 Texture2D,
-- cropped to Zen's exact active 390x102 region via UImage RenderTransform,
-- ZERO mesh scaling -> ZERO clipping, ZERO FindAllOf in loops -> ZERO lag!)
local RVA_GH_GET_DMD_TEX = 0x5EB1E68
local RVA_SUB_GET_DMD    = 0x5AE407C
local RVA_SET_OPMODE_STR = 0x5AE13FC
local OP_SET_OPMODE_ORIG = 0xB9229001 -- str w1, [x0, #0x2290]
local OP_ARM64_NOP       = 0xD503201F
local RVA_SKIP_GAME_DMD  = 0x59A36B0
local OP_GAME_DMD_ORIG   = 0xF942EA74 -- ldr x20, [x19, #0x5d0]
local OP_GAME_DMD_SKIP   = 0x14000013 -- b #0x59a36fc (skip gameplay DMD tick/clear/render)
local RVA_SKIP_RT_RESIZE = 0x5EA31D0
local OP_RT_RESIZE_ORIG  = 0x394FE668 -- ldrb w8, [x19, #0x3f9]
local OP_RT_RESIZE_SKIP  = 0x14000042 -- b #0x5ea32d8 (skip CanvasRenderTarget2D::ResizeTarget per-frame flicker!)
local _opmode_locked     = false

-- Lock/unlock sub+0x2290 = 1, skip S::tick's gameplay DMD clear/render block,
-- and skip WidgetDisplay's per-frame CanvasRenderTarget2D::ResizeTarget while
-- OperatorMenu is open so LCD tables render at full FPS with ZERO flicker!
local function patch_u32_toggle(addr, want, orig, alt)
  local cur = MemReadU32(addr)
  if cur ~= want and (cur == orig or cur == alt) then
    local page = addr & (~0xFFF)
    if CallNativeBySymbol("mprotect", "ipii", IntToPtr(page), 4096, 7) == 0 then
      MemWriteU32(addr, want)
      CallNativeBySymbol("mprotect", "ipii", IntToPtr(page), 4096, 5)
    end
  end
end

local function set_opmode_lock(lock, sub)
  local base = YUP and YUP.GetLibBase and YUP.GetLibBase() or 0
  if base == 0 then return end
  patch_u32_toggle(base + RVA_SET_OPMODE_STR, lock and OP_ARM64_NOP or OP_SET_OPMODE_ORIG, OP_SET_OPMODE_ORIG, OP_ARM64_NOP)
  patch_u32_toggle(base + RVA_SKIP_GAME_DMD,  lock and OP_GAME_DMD_SKIP or OP_GAME_DMD_ORIG, OP_GAME_DMD_ORIG, OP_GAME_DMD_SKIP)
  patch_u32_toggle(base + RVA_SKIP_RT_RESIZE, lock and OP_RT_RESIZE_SKIP or OP_RT_RESIZE_ORIG, OP_RT_RESIZE_ORIG, OP_RT_RESIZE_SKIP)
  _opmode_locked = lock
  if is_heap_ptr(sub) then
    pcall(function() MemWriteU32(sub + 0x2290, lock and 1 or 0) end)
  end
end
-- Persist DMD overlay state in _G so hot-reloads NEVER orphan an Image or hidden siblings!
_G._ZEN_DMD_STATE = _G._ZEN_DMD_STATE or { img = nil, hidden = {} }
local _dmd_tex_cache = {} -- [addr] = UTexture2D
local _dmd_last_ptr  = 0
local _dmd_bound     = (_G._ZEN_DMD_STATE.img ~= nil)
local _cached_S      = 0
local _cached_gh     = nil
local _cached_canvas = nil
local _canvas_looked = false

-- Exact active pixel area from Zen's DMDSizeMap (key=3: 390.0 x 102.0 inside 512x128)
local DMD_SCALE_X = 512.0 / 390.0
local DMD_SCALE_Y = 128.0 / 102.0

local function reset_dmd_caches(cur_s)
  _cached_S = cur_s
  _cached_gh = nil
  _cached_canvas = nil
  _canvas_looked = false
  _dmd_tex_cache = {}
  _dmd_last_ptr = 0
end

local function get_cached_gh()
  if _cached_gh and _cached_gh.IsValid and _cached_gh:IsValid() then
    local a = PtrToInt(_cached_gh:GetAddress())
    if is_heap_ptr(MemReadU64(a + 0x2A0)) then return _cached_gh end
    _cached_gh = nil
  end
  local ok, all = pcall(function() return FindAllOf("PFXGameHandler") end)
  if not ok or not all then return nil end
  for i = #all, 1, -1 do
    local gh = all[i]
    if gh and gh.IsValid and gh:IsValid() then
      local a = PtrToInt(gh:GetAddress())
      if is_heap_ptr(MemReadU64(a + 0x2A0)) then
        _cached_gh = gh
        return gh
      end
    end
  end
  return nil
end

local function find_lcd_canvas()
  if _cached_canvas and _cached_canvas.IsValid and _cached_canvas:IsValid() then return _cached_canvas end
  if _canvas_looked then return nil end
  _canvas_looked = true
  local ok, cps = pcall(function() return FindAllOf("CanvasPanel") end)
  if not ok or not cps then return nil end
  for _, cp in ipairs(cps) do
    if cp and cp.IsValid and cp:IsValid() then
      local fn = ""
      pcall(function() fn = cp:GetFullName() end)
      local lo = fn:lower()
      if lo:find("/engine/transient", 1, true)
         and lo:sub(-11) == ".maincanvas"
         and not lo:find(".wbp_", 1, true)
         and not lo:find(".wb_", 1, true) then
        local par = nil
        pcall(function() par = cp:Call("GetParent") end)
        if not (par and par.IsValid and par:IsValid()) then
          _cached_canvas = cp
          return cp
        end
      end
    end
  end
  return nil
end

local function resolve_texture2d(addr)
  if not addr or addr < 0x100000000 then return nil end
  local cached = _dmd_tex_cache[addr]
  if cached and cached.IsValid and cached:IsValid() then return cached end
  local ok, all = pcall(function() return FindAllOf("Texture2D") end)
  if not ok or not all then return nil end
  for _, t in ipairs(all) do
    if t and t.IsValid and t:IsValid() and PtrToInt(t:GetAddress()) == addr then
      _dmd_tex_cache[addr] = t
      return t
    end
  end
  return nil
end

local function restore_native_dmd_texture()
  if _opmode_locked then
    local gh = get_cached_gh()
    local sub = gh and MemReadU64(PtrToInt(gh:GetAddress()) + 0x2A0) or 0
    pcall(set_opmode_lock, false, sub)
  end
  local st = _G._ZEN_DMD_STATE
  if not _dmd_bound and not (st and st.img) then return end
  _dmd_bound = false
  _dmd_last_ptr = 0
  local img = st and st.img or nil
  local hid = st and st.hidden or {}
  if st then st.img = nil; st.hidden = {} end
  ExecuteInGameThread(function()
    if img and img.IsValid and img:IsValid() then
      pcall(function() img:Call("RemoveFromParent") end)
    end
    for _, item in ipairs(hid) do
      if item.w and item.w.IsValid and item.w:IsValid() then
        pcall(function() item.w:Call("SetVisibility", item.vis) end)
        pcall(function() item.w:Call("SetRenderOpacity", item.opa or 1.0) end)
      end
    end
  end)
end

local function sync_native_dmd_texture()
  local st = _G._ZEN_DMD_STATE
  if not opmenu_is_open() then
    if _dmd_bound or (st and st.img) then restore_native_dmd_texture() end
    return
  end
  local s = get_S()
  if s ~= _cached_S then reset_dmd_caches(s) end
  local base = YUP and YUP.GetLibBase and YUP.GetLibBase() or 0
  if base == 0 then return end
  local gh = get_cached_gh()
  if not gh then return end
  local gha = PtrToInt(gh:GetAddress())
  -- Lock sub+0x2290 = 1 while OperatorMenu is open so Zen's display tick
  -- updates dmd3 at full frame rate (smooth blinking text, zero freezes!).
  local sub = MemReadU64(gha + 0x2A0)
  if is_heap_ptr(sub) and (not _opmode_locked or MemReadU32(sub + 0x2290) == 0) then
    pcall(set_opmode_lock, true, sub)
  end
  local vt = MemReadU64(gha)
  local fn_idx = (vt and vt > 0x1000000000) and MemReadU64(vt + 0x400) or 0
  if fn_idx == 0 then return end
  local idx = CallNative(IntToPtr(fn_idx), "ip", IntToPtr(gha))
  local ti = 0
  if idx and idx >= 1 and idx <= 3 then
    local tex_ptr = CallNative(IntToPtr(base + RVA_GH_GET_DMD_TEX), "ppi", IntToPtr(gha), idx)
    ti = tex_ptr and PtrToInt(tex_ptr) or 0
  end
  local tex = (ti ~= 0) and resolve_texture2d(ti) or nil
  -- Fallback for WidgetDisplay / LCD tables (e.g. Godzilla) where GetDotMatrixIndex() == -1
  -- or GetDotMatrixTexture() returns the widget RT instead of the 512x128 DMD UTexture2D:
  -- bypass IsWidgetDisplay() by calling sub->GetDMD(sub, 3) directly!
  if not tex then
    local sub = MemReadU64(gha + 0x2A0)
    if is_heap_ptr(sub) then
      local dmd = CallNative(IntToPtr(base + RVA_SUB_GET_DMD), "ppi", IntToPtr(sub), 3)
      local da = dmd and PtrToInt(dmd) or 0
      if is_heap_ptr(da) then
        ti = MemReadU64(da + 0x20) or 0
        if ti ~= 0 then tex = resolve_texture2d(ti) end
      end
    end
  end
  local cur_img = st and st.img or nil
  if not tex or ti == 0 or (ti == _dmd_last_ptr and _dmd_bound) then return end

  _dmd_last_ptr = ti
  _dmd_bound = true

  if cur_img and cur_img.IsValid and cur_img:IsValid() then
    -- Re-read the active front buffer synchronously ON the GameThread right before
    -- SetBrushFromTexture so we never bind a stale backbuffer that already swapped!
    ExecuteInGameThread(function()
      if not (cur_img and cur_img.IsValid and cur_img:IsValid()) then return end
      local live_tex = tex
      if is_heap_ptr(sub) then
        local dmd = CallNative(IntToPtr(base + RVA_SUB_GET_DMD), "ppi", IntToPtr(sub), 3)
        local da = dmd and PtrToInt(dmd) or 0
        local lti = is_heap_ptr(da) and (MemReadU64(da + 0x20) or 0) or 0
        if lti ~= 0 then
          local lt = _dmd_tex_cache[lti]
          if lt and lt.IsValid and lt:IsValid() then live_tex = lt; _dmd_last_ptr = lti end
        end
      end
      pcall(function() cur_img:Call("SetBrushFromTexture", live_tex, false) end)
    end)
    return
  end

  -- If this table has no LCD MainCanvas (already looked once), skip!
  local canvas = find_lcd_canvas()
  if not canvas then return end
  local pc = find_pc()
  if not pc then return end
  ExecuteInGameThread(function()
    -- Hide underlying LCD widgets while Zen's native OperatorMenu DMD is shown
    st.hidden = {}
    local cnt = 0
    pcall(function() cnt = canvas:Call("GetChildrenCount") or 0 end)
    for i = 0, cnt - 1 do
      local ch = nil
      pcall(function() ch = canvas:Call("GetChildAt", i) end)
      if ch and ch.IsValid and ch:IsValid() then
        local vis = 0
        local opa = 1.0
        pcall(function() vis = ch:Call("GetVisibility") or 0 end)
        pcall(function() opa = ch:Call("GetRenderOpacity") or 1.0 end)
        if vis ~= 1 and vis ~= 2 then
          st.hidden[#st.hidden + 1] = { w = ch, vis = vis, opa = opa }
          pcall(function() ch:Call("SetVisibility", 2) end)
          pcall(function() ch:Call("SetRenderOpacity", 0.0) end)
        end
      end
    end
    local img = NewObject("Image", pc)
    if img and img:IsValid() then
      pcall(function() img:Call("SetBrushFromTexture", tex, false) end)
      pcall(function() img:Call("SetRenderTransformPivot", { X = 0.0, Y = 0.0 }) end)
      pcall(function() img:Call("SetRenderScale", { X = DMD_SCALE_X, Y = DMD_SCALE_Y }) end)
      local slot = canvas:Call("AddChildToCanvas", img)
      if slot and slot:IsValid() then
        pcall(function() slot:Call("SetAnchors", { Minimum = { X = 0.0, Y = 0.0 }, Maximum = { X = 1.0, Y = 1.0 } }) end)
        pcall(function() slot:Call("SetOffsets", { Left = 0, Top = 0, Right = 0, Bottom = 0 }) end)
        pcall(function() slot:Call("SetZOrder", 999) end)
      end
      st.img = img
    end
  end)
end

-- Direct Quest Touch controller navigation while Zen OperatorMenu is open
-- (Both Left & Right controllers work symmetrically, clean edge-triggered):
--   Left or Right Stick (Left/Up)    -> Left (-) / Prev
--   Left or Right Stick (Right/Down) -> Right (+) / Next
--   Right Trigger / A / X / L3 / R3  -> Enter / Confirm
--   Left Trigger / B / Y             -> Back / Esc
local _zovr = { fn = 0, buf = 0, rbuf = 0, ok = false }
local _zprev = { left = false, right = false, enter = false, back = false }
local function zovr_poll()
  if not _zovr.ok then
    if _zovr.fn == 0 and rawget(_G, "ResolveLibrarySymbol") then
      local p; pcall(function() p = ResolveLibrarySymbol("libOVRPlugin.so", "ovrp_GetControllerState6") end)
      if p then _zovr.fn = (type(p) == "number") and p or PtrToInt(p) end
    end
    if _zovr.fn == 0 then return nil end
    if _zovr.buf == 0 then
      local p; pcall(function() p = CallNativeBySymbol("malloc", "pp", 512) end)
      if p then _zovr.buf = (type(p) == "number") and p or PtrToInt(p) end
    end
    if not _zovr.buf or _zovr.buf == 0 then return nil end
    _zovr.rbuf = _zovr.buf & 0x00FFFFFFFFFFFFFF
    _zovr.ok = true
  end
  pcall(function() CallNative(IntToPtr(_zovr.fn), "iup", 0x03, IntToPtr(_zovr.buf)) end)
  local btn = MemReadU64(_zovr.rbuf + 4) & 0xFFFFFFFF
  local ltr = MemReadFloat(_zovr.rbuf + 16) or 0
  local rtr = MemReadFloat(_zovr.rbuf + 20) or 0
  local lsx = MemReadFloat(_zovr.rbuf + 32) or 0
  local lsy = MemReadFloat(_zovr.rbuf + 36) or 0
  local rsx = MemReadFloat(_zovr.rbuf + 40) or 0
  local rsy = MemReadFloat(_zovr.rbuf + 44) or 0
  return btn, ltr, rtr, lsx, lsy, rsx, rsy
end

local function any_opmenu_open()
  if opmenu_is_open() then return true end
  local oapi = rawget(_G, "PFX_Operator")
  if oapi and oapi.operator_on then
    local ok, v = pcall(oapi.operator_on)
    if ok and v then return true end
  end
  return false
end

-- Block B (IA_Back) and Pause from opening the Pause Menu while ANY OperatorMenu (Zen or Williams) is open!
for _, pause_fn in ipairs({
  "IH_PlayTable_Main_C:InpActEvt_IA_Back_K2Node_EnhancedInputActionEvent_1",
  "IH_PlayTable_Main_C:InpActEvt_IA_Back_K2Node_EnhancedInputActionEvent_2",
  "IH_PlayTable_Main_C:HandleMenuBack",
  "IH_PlayTable_Main_C:InpActEvt_IA_Pause_K2Node_EnhancedInputActionEvent_3",
  "IH_PlayTable_Main_C:SetCabinetPausedState",
  "PFXGameflowObject_PlayTable:PauseGame",
  "BP_FullPauseMenu_C:ShowPausePanels",
  "BP_UIManager_C:RequestPauseMenuForTable",
}) do
  pcall(function()
    RegisterPreHook(pause_fn, function()
      if any_opmenu_open() then return "BLOCK" end
    end)
  end)
end

-- Patch OperatorMenu::tick @ base+0x598EBC4 (ldr x8,[x19,#8] = 0xF9400668)
-- to `b #0x598EE64` (0x140000A8) so Zen's raw un-debounced flipper/trigger
-- polling in OperatorMenu::tick NEVER fights our clean VR controller driver!
local RVA_OPM_TICK_POLL = 0x598EBC4
local function patch_opmenu_raw_input()
  local base = YUP and YUP.GetLibBase and YUP.GetLibBase() or 0
  if base == 0 then return false end
  local addr = base + RVA_OPM_TICK_POLL
  local cur = MemReadU32(addr)
  if cur == 0x140000A8 then return true end -- already patched
  if cur ~= 0xF9400668 then return false end -- build mismatch guard
  local page = addr & (~0xFFF)
  local r = CallNativeBySymbol("mprotect", "ipii", IntToPtr(page), 4096, 7)
  if r == 0 then
    MemWriteU32(addr, 0x140000A8)
    CallNativeBySymbol("mprotect", "ipii", IntToPtr(page), 4096, 5)
    Log(TAG .. ": Patched OperatorMenu::tick raw flipper polling @ +0x598EBC4 -> b +0x598EE64")
    return true
  end
  return false
end
pcall(patch_opmenu_raw_input)

local opmenu_open, opmenu_exit, opmenu_nav
local pause_table_timers, resume_table_timers
local _opm_exiting = false
local _saved_gm70 = nil
local _zloop_n = 0
local _last_guide_dismiss = 0
local _xy_hold_start = nil
local _xy_fired = false
local XY_HOLD_SEC = 0.75

-- Auto-repeat state for holding joystick Up/Down/Left/Right
local REPEAT_DELAY = 0.35
local REPEAT_RATE  = 0.10
local _rep_l_next  = 0
local _rep_r_next  = 0

-- Real hardware Flasher Test driver (Zen left GUIFlasherTester without wiring
-- its SingleLightControllers; we resolve the active flasher's real lightId
-- from S+0x708/0x718 and drive Zen's own OM_Test.testFlash_Flash controllers!)
local _ft_cache_S   = 0
local _ft_ctrls     = {}   -- { testFlash_Flash, testFlash_Flash_Fast, testFlashFalshDefault }
local _ft_mode      = 1
local _ft_last_gui  = 0
local _ft_last_idx  = -1

local function get_flasher_ctrls(s)
  if _ft_cache_S == s and #_ft_ctrls > 0 then return _ft_ctrls end
  _ft_cache_S = s
  _ft_ctrls = {}
  local arr = MemReadU64(s + OFF_S_OBJS)
  local cnt = MemReadU32(s + OFF_S_OBJCNT)
  if not is_heap_ptr(arr) or not cnt or cnt <= 0 or cnt > 60000 then return _ft_ctrls end
  local by_name = {}
  for i = 0, cnt - 1 do
    local obj = MemReadU64(arr + i * 16 + 8)
    if is_heap_ptr(obj) then
      local p = MemReadU64(obj + 0x28)
      local l = MemReadU32(obj + 0x30)
      if is_heap_ptr(p) and l and l > 35 and l < 120
         and MemReadU8(p) == 79 and MemReadU8(p + 31) == 79 and MemReadU8(p + 34) == 84 then
        local nm = read_yup_str(obj + 0x28)
        if nm:find("OM_Test.testFlash", 1, true) then
          local tail = nm:match("([^%.]+)$")
          if tail then by_name[tail] = obj end
        end
      end
    end
  end
  for _, k in ipairs({ "testFlash_Flash", "testFlash_Flash_Fast", "testFlashFalshDefault", "testFlash" }) do
    if by_name[k] then _ft_ctrls[#_ft_ctrls + 1] = by_name[k] end
  end
  if _ft_mode > #_ft_ctrls then _ft_mode = 1 end
  return _ft_ctrls
end

local function trigger_active_flasher(cycle_mode)
  local opm, s = opmenu_ptr()
  local base = YUP and YUP.GetLibBase and YUP.GetLibBase() or 0
  if opm == 0 or s == 0 or base == 0 then return false end
  local gui = MemReadU64(opm + OFF_OPM_GUI)
  if not is_heap_ptr(gui) or MemReadU64(gui) ~= (base + RVA_FLASHER_VT) then return false end
  local f_arr = MemReadU64(gui + 0x80)
  local f_cnt = MemReadU32(gui + 0x88)
  local idx   = MemReadU32(gui + 0x90)
  if not is_heap_ptr(f_arr) or not f_cnt or f_cnt <= 0 or not idx or idx >= f_cnt then return false end
  local fl = MemReadU64(f_arr + idx * 8)
  if not is_heap_ptr(fl) then return false end

  local ctrls = get_flasher_ctrls(s)
  if #ctrls == 0 then return false end
  if cycle_mode then _ft_mode = (_ft_mode % #ctrls) + 1 end
  local tf = ctrls[_ft_mode]
  if not is_heap_ptr(tf) then return false end

  -- Resolve Light* -> lightId in S+0x708 / S+0x710 / S+0x718
  local id_arr  = MemReadU64(s + 0x708)
  local id_cnt  = MemReadU32(s + 0x710)
  local ptr_arr = MemReadU64(s + 0x718)
  if not is_heap_ptr(id_arr) or not is_heap_ptr(ptr_arr) or not id_cnt or id_cnt <= 0 or id_cnt > 4096 then return false end
  local light_id = -1
  for i = 0, id_cnt - 1 do
    local lid = MemReadU32(id_arr + i * 4)
    if MemReadU64(ptr_arr + lid * 8) == fl then light_id = lid; break end
  end
  if light_id < 0 then return false end

  local lm6f0 = MemReadU64(s + 0x6F0)
  local tf_vt = MemReadU64(tf)
  local fn_start = (tf_vt and tf_vt > 0x1000000000) and MemReadU64(tf_vt + 0xC0) or 0
  if not is_heap_ptr(lm6f0) or fn_start < 0x1000000000 then return false end

  _ft_last_gui = gui
  _ft_last_idx = idx
  ExecuteInGameThread(function()
    pcall(function() CallNative(IntToPtr(base + RVA_LM_CLEAR), "vp", IntToPtr(s + 0x6E8)) end)
    pcall(function() MemWriteU64(tf + 0x60, light_id) end)
    pcall(function() CallNative(IntToPtr(fn_start), "vppi", IntToPtr(tf), IntToPtr(lm6f0), 1) end)
  end)
  return true
end

local function toggle_any_operator_menu()
  -- 1. Williams ROM table (WPC or S11) FIRST so Williams tables always use their real ROM service menu!
  local oapi = rawget(_G, "PFX_Operator")
  if oapi and oapi.ready and oapi.ready() then
    local on = (oapi.operator_on and oapi.operator_on()) or false
    if on then
      if oapi.escape then pcall(oapi.escape) end
      if oapi.release_all then ExecuteWithDelay(120, function() pcall(oapi.release_all) end) end
      if oapi.operator_mode then pcall(oapi.operator_mode, false) end
      Log(TAG .. ": Williams ROM Operator Menu CLOSED via X+Y hold")
    else
      if oapi.door then pcall(oapi.door, true) end
      if oapi.operator_mode then pcall(oapi.operator_mode, true) end
      if oapi.enter then ExecuteWithDelay(180, function() pcall(oapi.enter) end) end
      Log(TAG .. ": Williams ROM Operator Menu OPENED via X+Y hold (" .. tostring(oapi.mode and oapi.mode()) .. ")")
    end
    return true
  end
  -- 2. Zen table with native OperatorMenu
  if opmenu_ptr() ~= 0 then
    if opmenu_is_open() then
      opmenu_exit()
    else
      opmenu_open()
    end
    return true
  end
  return false
end

LoopAsync(32, function()
  if _G._ZENDEV_GEN ~= my_gen then return true end
  _zloop_n = _zloop_n + 1
  local now = os.clock()
  local btn, ltr, rtr, lsx, lsy, rsx, rsy = zovr_poll()

  -- Global shortcut: hold X + Y together for 0.75s to toggle Operator Menu on ANY table!
  local xy_both = btn and ((btn & 0x00000300) == 0x00000300) or false
  if xy_both then
    if not _xy_hold_start then
      _xy_hold_start = now
      _xy_fired = false
    elseif not _xy_fired and (now - _xy_hold_start) >= XY_HOLD_SEC then
      _xy_fired = true
      pcall(toggle_any_operator_menu)
    end
  else
    _xy_hold_start = nil
    _xy_fired = false
  end

  if opmenu_is_open() and not _opm_exiting then
    pcall(sync_native_dmd_texture)
    -- Continuously keep non-OperatorMenu Group[8] attract/gameplay timers paused
    -- and GameManager attract flag cleared so NO table attract light show can
    -- ever start or re-trigger while OperatorMenu / Lamp / Flasher Test is open!
    do
      local s = get_S()
      if s ~= 0 then
        pcall(pause_table_timers, s)
        local gm = MemReadU64(s + 0x598)
        if is_heap_ptr(gm) and MemReadU8(gm + 0x70) ~= 0 then
          if _saved_gm70 == nil then _saved_gm70 = MemReadU8(gm + 0x70) end
          pcall(function() MemWriteU8(gm + 0x70, 0) end)
        end
      end
    end
    -- Keep Flasher Test flashing automatically when entered or index changes
    do
      local opm = opmenu_ptr()
      local base = YUP and YUP.GetLibBase and YUP.GetLibBase() or 0
      local gui = (opm ~= 0) and MemReadU64(opm + OFF_OPM_GUI) or 0
      if is_heap_ptr(gui) and base ~= 0 and MemReadU64(gui) == (base + RVA_FLASHER_VT) then
        local idx = MemReadU32(gui + 0x90)
        if gui ~= _ft_last_gui or idx ~= _ft_last_idx then
          pcall(trigger_active_flasher, false)
        end
      else
        _ft_last_gui = 0
        _ft_last_idx = -1
      end
    end
    -- Auto-dismiss guideMsg / Welcome splash so it lands straight on Main Menu
    if (now - _last_guide_dismiss) > 0.4 then
      local cur = opmenu_current() or ""
      if cur == "test2" or cur:lower():find("guide") then
        _last_guide_dismiss = now
        opmenu_nav("enter")
      elseif cur == "Welcome" then
        _last_guide_dismiss = now
        local opm = opmenu_ptr()
        local g = (opm ~= 0) and MemReadU64(opm + OFF_OPM_GUI) or 0
        local nxt = is_heap_ptr(g) and MemReadU64(g + 0xE8) or 0
        if is_heap_ptr(nxt) then
          local vt = MemReadU64(nxt)
          local fn = (vt and vt > 0x1000000000) and MemReadU64(vt + 0xD0) or 0
          if fn > 0x1000000000 then
            ExecuteInGameThread(function() pcall(function() CallNative(IntToPtr(fn), "vp", IntToPtr(nxt)) end) end)
          end
        end
      end
    end
    if btn and not xy_both then
      local cur_l = (lsx < -0.55) or (lsy >  0.55) or (rsx < -0.55) or (rsy >  0.55)
      local cur_r = (lsx >  0.55) or (lsy < -0.55) or (rsx >  0.55) or (rsy < -0.55)
      local cur_e = (rtr > 0.6) or ((btn & 0x00000505) ~= 0) -- R-Trigger / A(1) / R3(4) / X(0x100) / L3(0x400)
      local cur_b = (ltr > 0.6) or ((btn & 0x00000202) ~= 0) -- L-Trigger / B(2) / Y(0x200)
      if cur_l then
        if not _zprev.left then
          opmenu_nav("left")
          _rep_l_next = now + REPEAT_DELAY
        elseif now >= _rep_l_next then
          opmenu_nav("left")
          _rep_l_next = now + REPEAT_RATE
        end
      else
        _rep_l_next = 0
      end
      if cur_r then
        if not _zprev.right then
          opmenu_nav("right")
          _rep_r_next = now + REPEAT_DELAY
        elseif now >= _rep_r_next then
          opmenu_nav("right")
          _rep_r_next = now + REPEAT_RATE
        end
      else
        _rep_r_next = 0
      end
      if cur_e and not _zprev.enter then
        if not trigger_active_flasher(true) then
          opmenu_nav("enter")
        end
      end
      if cur_b and not _zprev.back  then opmenu_nav("back")  end
      _zprev.left, _zprev.right, _zprev.enter, _zprev.back = cur_l, cur_r, cur_e, cur_b
    elseif xy_both then
      -- Hold prev latched while X+Y chord is pressed so releasing doesn't false-fire
      _zprev.enter, _zprev.back = true, true
      _rep_l_next, _rep_r_next = 0, 0
    end
  else
    _ft_last_gui, _ft_last_idx = 0, -1
    -- Resume paused Group[8] timers & GameManager flag if user exited via Zen's own prompt
    if _G._ZEN_PAUSED_TIMERS and next(_G._ZEN_PAUSED_TIMERS) ~= nil then
      pcall(resume_table_timers)
    end
    if _saved_gm70 ~= nil then
      local s = get_S()
      local gm = (s ~= 0) and MemReadU64(s + 0x598) or 0
      if is_heap_ptr(gm) then pcall(function() MemWriteU8(gm + 0x70, _saved_gm70) end) end
      _saved_gm70 = nil
    end
    -- Check cheap boolean operator_on() FIRST — NEVER call oapi.ready() every 32ms!
    local oapi = rawget(_G, "PFX_Operator")
    local rom_open = oapi and oapi.operator_on and oapi.operator_on() and oapi.ready and oapi.ready()
    if rom_open and btn and not xy_both then
      local is_s11 = (oapi.mode and oapi.mode() == "S11")
      local cur_l = is_s11 and ((lsx < -0.55) or (lsy >  0.55) or (rsx < -0.55) or (rsy >  0.55))
                           or  ((lsx < -0.55) or (lsy >  0.55))
      local cur_r = is_s11 and ((lsx >  0.55) or (lsy < -0.55) or (rsx >  0.55) or (rsy < -0.55))
                           or  ((lsx >  0.55) or (lsy < -0.55))
      local cur_e = is_s11 and ((rtr > 0.6) or ((btn & 0x00000505) ~= 0)) or (rtr > 0.6)
      local cur_b = (ltr > 0.6) or ((btn & 0x00000202) ~= 0)
      if cur_l then
        if not _zprev.left then
          pcall(oapi.down)
          _rep_l_next = now + REPEAT_DELAY
        elseif now >= _rep_l_next then
          pcall(oapi.down)
          _rep_l_next = now + REPEAT_RATE
        end
      else
        _rep_l_next = 0
      end
      if cur_r then
        if not _zprev.right then
          pcall(oapi.up)
          _rep_r_next = now + REPEAT_DELAY
        elseif now >= _rep_r_next then
          pcall(oapi.up)
          _rep_r_next = now + REPEAT_RATE
        end
      else
        _rep_r_next = 0
      end
      if cur_e and not _zprev.enter then pcall(oapi.enter)  end
      if cur_b and not _zprev.back  then pcall(oapi.escape) end
      _zprev.left, _zprev.right, _zprev.enter, _zprev.back = cur_l, cur_r, cur_e, cur_b
    elseif rom_open and xy_both then
      _zprev.enter, _zprev.back = true, true
      _rep_l_next, _rep_r_next = 0, 0
    else
      _zprev.left, _zprev.right, _zprev.enter, _zprev.back = false, false, false, false
      _rep_l_next, _rep_r_next = 0, 0
    end
    if (_zloop_n % 4) == 0 then
      local s = get_S()
      if s == 0 and _cached_S ~= 0 then reset_dmd_caches(0) end
      local st = _G._ZEN_DMD_STATE
      if _dmd_bound or (st and st.img) then pcall(restore_native_dmd_texture) end
    end
  end
  return false
end)

_G._ZEN_PAUSED_TIMERS = _G._ZEN_PAUSED_TIMERS or {}

-- Pause/resume Group[8] (table attract/gameplay Timer nodes @ S+0x220) while
-- OperatorMenu is open so attract-mode light timers (e.g. StartLampFx01 /
-- LampFxChangeTime) never re-trigger table light shows over Lamp/Flasher Test!
-- Skips OperatorMenu's own timers so Welcome/splash screens work normally.
pause_table_timers = function(s)
  if not is_heap_ptr(s) then return end
  local grp = s + 0x120 + 8 * 0x20
  local ptr = MemReadU64(grp)
  local cnt = MemReadU32(grp + 8)
  if not is_heap_ptr(ptr) or not cnt or cnt <= 0 or cnt > 5000 then return end
  for i = 0, cnt - 1 do
    local node = MemReadU64(ptr + i * 8)
    if is_heap_ptr(node) and MemReadU8(node + 9) ~= 0 then
      local nm = read_yup_str(node - 0x48 + 0x28)
      if not nm:find("OperatorMenu", 1, true) then
        _G._ZEN_PAUSED_TIMERS[node] = MemReadU8(node + 9)
        pcall(function() MemWriteU8(node + 9, 0) end)
      end
    end
  end
end

resume_table_timers = function()
  local t = _G._ZEN_PAUSED_TIMERS
  if not t then return end
  for node, val in pairs(t) do
    if is_heap_ptr(node) then pcall(function() MemWriteU8(node + 9, val) end) end
  end
  _G._ZEN_PAUSED_TIMERS = {}
end

opmenu_open = function()
  local opm, s = opmenu_ptr()
  local base = YUP and YUP.GetLibBase and YUP.GetLibBase() or 0
  if opm == 0 or s == 0 or base == 0 then return false, "No Zen OpMenu" end
  ExecuteInGameThread(function()
    -- Pause Group[8] table timers + GameManager attract/game flag + stop all
    -- running LampHandlers/LightControllers so Lamp/Flasher Test has 100%
    -- exclusive control of playfield lights with zero interference!
    pcall(function() MemWriteU8(s + 0x1140, 0) end)
    local gm = MemReadU64(s + 0x598)
    if is_heap_ptr(gm) then
      if _saved_gm70 == nil then _saved_gm70 = MemReadU8(gm + 0x70) end
      pcall(function() MemWriteU8(gm + 0x70, 0) end)
    end
    pcall(function() CallNative(IntToPtr(base + RVA_OPM_ENTER), "vp", IntToPtr(s)) end)
    pcall(pause_table_timers, s)
    pcall(function() CallNative(IntToPtr(base + RVA_LM_STOPALL), "vp", IntToPtr(s + 0x6E8)) end)
  end)
  -- Auto-dismiss the initial guideMsg splash so it lands straight on Main Menu
  ExecuteWithDelay(180, function()
    local cur = opmenu_current() or ""
    if cur == "test2" or cur:lower():find("guide") then
      local o = opmenu_ptr()
      local g = (o ~= 0) and MemReadU64(o + OFF_OPM_GUI) or 0
      if is_heap_ptr(g) then
        local vt = MemReadU64(g)
        local fn = (vt and vt > 0x1000000000) and MemReadU64(vt + 0xD8) or 0
        if fn ~= 0 then
          ExecuteInGameThread(function() pcall(function() CallNative(IntToPtr(fn), "ip", IntToPtr(g)) end) end)
        end
      end
    end
    ExecuteWithDelay(50, function() pcall(sync_native_dmd_texture) end)
  end)
  Log(TAG .. ": Zen OperatorMenu OPEN (S=0x" .. string.format("%X", s) .. ")")
  return true, "OpMenu Opened"
end

opmenu_exit = function()
  local opm, s = opmenu_ptr()
  local base = YUP and YUP.GetLibBase and YUP.GetLibBase() or 0
  if s == 0 or base == 0 then return false, "No table" end
  _opm_exiting = true
  ExecuteInGameThread(function()
    pcall(resume_table_timers)
    if _saved_gm70 ~= nil then
      local gm = MemReadU64(s + 0x598)
      if is_heap_ptr(gm) then pcall(function() MemWriteU8(gm + 0x70, _saved_gm70) end) end
      _saved_gm70 = nil
    end
    pcall(function() CallNative(IntToPtr(base + RVA_OPM_EXIT), "vp", IntToPtr(s)) end)
    pcall(restore_native_dmd_texture)
    _opm_exiting = false
  end)
  Log(TAG .. ": Zen OperatorMenu EXIT")
  return true, "OpMenu Exited"
end

local NAV_VTABLE_OFF = { enter = 0xD8, left = 0xE0, right = 0xE8, back = 0xF0 }
opmenu_nav = function(dir)
  local voff = NAV_VTABLE_OFF[dir]
  if not voff then return false, "Bad dir" end
  local opm = opmenu_ptr()
  if opm == 0 then return false, "No OpMenu" end
  local gui = MemReadU64(opm + OFF_OPM_GUI)
  if not is_heap_ptr(gui) then return false, "Open OpMenu first" end
  -- If user confirms "EXIT" on Zen's exit-confirmation YesNo prompt
  -- (areyousure_install_05 / "biztos?"), run our full opmenu_exit() so
  -- opm+0xB8, Group[8] timers, and the LCD canvas all restore cleanly!
  if dir == "enter" then
    local gnm = read_yup_str(gui + 0x28)
    local glb = read_yup_str(gui + 0x68)
    if (gnm:find("areyousure_install_05", 1, true) or glb == "biztos?")
       and MemReadU8(gui + 0xD0) == MemReadU8(gui + 0xC0) then
      return opmenu_exit()
    end
  end
  local vt = MemReadU64(gui)
  if not vt or vt < 0x1000000000 then return false, "Bad vtable" end
  local fn = MemReadU64(vt + voff)
  if not fn or fn < 0x1000000000 then return false, "No nav fn" end
  ExecuteInGameThread(function()
    pcall(function() CallNative(IntToPtr(fn), "ip", IntToPtr(gui)) end)
  end)
  ExecuteWithDelay(40, function() pcall(sync_native_dmd_texture) end)
  return true, dir:upper()
end

local TESTER_CLASSES = {
  { class = "GUILightTester",         label = "Lamp Test"     },
  { class = "GUIFlasherTester",       label = "Flasher Test"  },
  { class = "GUISoundTester",         label = "Sound Test"    },
  { class = "GUIDotmatrixAnimTester", label = "DMD Anim Test" },
}

local function open_tester(class_name)
  local opm, s = opmenu_ptr()
  local base = YUP and YUP.GetLibBase and YUP.GetLibBase() or 0
  if opm == 0 or s == 0 or base == 0 then return false, "No Zen OpMenu" end
  local objs = find_objects_by_class(class_name)
  if #objs == 0 then return false, "No " .. class_name end
  local target = objs[1]
  local vt = MemReadU64(target)
  local fn_enter = (vt and vt > 0x1000000000) and MemReadU64(vt + 0xD0) or 0
  if fn_enter == 0 then return false, "Bad tester vt" end
  local lbl = read_yup_str(target + 0x68)
  if lbl == "" then lbl = class_name end
  ExecuteInGameThread(function()
    if not opmenu_is_open() then
      pcall(function() MemWriteU8(s + 0x1140, 0) end)
      pcall(pause_table_timers, s)
      local gm = MemReadU64(s + 0x598)
      if is_heap_ptr(gm) then
        _saved_gm70 = MemReadU8(gm + 0x70)
        pcall(function() MemWriteU8(gm + 0x70, 0) end)
      end
      pcall(function() CallNative(IntToPtr(base + RVA_LM_STOPALL), "vp", IntToPtr(s + 0x6E8)) end)
      pcall(function() CallNative(IntToPtr(base + RVA_OPM_ENTER), "vp", IntToPtr(s)) end)
    end
    pcall(function() CallNative(IntToPtr(fn_enter), "vp", IntToPtr(target)) end)
  end)
  Log(TAG .. ": Opened Zen tester " .. class_name .. " (" .. lbl .. ")")
  return true, lbl
end

local function clean_dk_label(full, key, seq)
  local s = full or ""
  s = s:gsub("^Game%.", "")
  s = s:gsub("^ballManager_Instance%.", "")
  s = s:gsub("^debugLaunchers_Instance%.", "")
  s = s:gsub("^DEBUG_Instance%.", "DBG.")
  s = s:gsub("^DebugExtraPoints%.", "")
  s = s:gsub("^special_scoredisplay%.", "")
  s = s:gsub("_Instance%.", ".")
  s = s:gsub("%.debugPosKey00$", "")
  s = s:gsub("_", " ")
  if #s > 24 then
    -- Keep the tail (most specific part)
    local tail = s:match("([^%.]+)$")
    if tail and #tail >= 3 then s = tail end
  end
  local tag = (seq and seq ~= "" and seq) or (key and key ~= "" and key) or ""
  if tag ~= "" and (#s + #tag + 3) <= 28 then
    return s .. " [" .. tag .. "]"
  end
  if #s > 26 then s = s:sub(1, 24) .. ".." end
  return s
end

local function list_debug_keys()
  local objs = find_objects_by_class("DebugKeys")
  local out = {}
  for _, obj in ipairs(objs) do
    local full = read_yup_str(obj + 0x28)
    local key  = read_yup_str(obj + 0x70)
    local seq  = read_yup_str(obj + 0x80)
    out[#out + 1] = {
      addr  = obj,
      name  = full,
      key   = key,
      seq   = seq,
      short = clean_dk_label(full, key, seq),
    }
  end
  table.sort(out, function(a, b) return a.name:lower() < b.name:lower() end)
  return out
end

local function fire_debug_key(addr)
  if not is_heap_ptr(addr) then return false, "Bad addr" end
  local base = YUP and YUP.GetLibBase and YUP.GetLibBase() or 0
  if base == 0 then return false, "No base" end
  -- Validate vtable is DebugKeys so stale pointers after table switch never crash!
  local vt = MemReadU64(addr)
  if vt ~= (base + RVA_DK_VTABLE) then return false, "Stale (Refresh!)" end
  local nm = read_yup_str(addr + 0x28)
  ExecuteInGameThread(function()
    pcall(function() CallNative(IntToPtr(base + RVA_DK_TRIGGER), "vp", IntToPtr(addr)) end)
  end)
  Log(TAG .. ": Fired DebugKey [" .. nm .. "] @ 0x" .. string.format("%X", addr))
  return true, "Fired!"
end

local function debug_save_load(is_load)
  local base = YUP and YUP.GetLibBase and YUP.GetLibBase() or 0
  if base == 0 then return false, "No base" end
  local objs = find_objects_by_class("TableDebugInterface")
  if #objs == 0 then return false, "No TableDebug" end
  local tdi = objs[1]
  local fn = base + (is_load and RVA_TDI_LOAD or RVA_TDI_SAVE)
  ExecuteInGameThread(function()
    pcall(function() CallNative(IntToPtr(fn), "vp", IntToPtr(tdi)) end)
  end)
  Log(TAG .. ": TableDebug " .. (is_load and "LOAD" or "SAVE") .. " State")
  return true, is_load and "State Loaded" or "State Saved"
end

_G.PFX_ZenTableDebug = {
  get_S            = get_S,
  has_opmenu       = function() return opmenu_ptr() ~= 0 end,
  opmenu_is_open   = opmenu_is_open,
  opmenu_current   = opmenu_current,
  opmenu_open      = opmenu_open,
  opmenu_exit      = opmenu_exit,
  opmenu_nav       = opmenu_nav,
  open_tester      = open_tester,
  tester_classes   = TESTER_CLASSES,
  list_debug_keys  = list_debug_keys,
  fire_debug_key   = fire_debug_key,
  debug_save       = function() return debug_save_load(false) end,
  debug_load       = function() return debug_save_load(true) end,
}

pcall(function() RegisterCommand("zen_opmenu", function() local _, m = opmenu_open(); return TAG .. ": " .. m end) end)
pcall(function() RegisterCommand("zen_opmenu_exit", function() local _, m = opmenu_exit(); return TAG .. ": " .. m end) end)
pcall(function() RegisterCommand("zen_opmenu_nav", function(d) local _, m = opmenu_nav(d or "enter"); return TAG .. ": " .. m end) end)
pcall(function() RegisterCommand("zen_tester", function(c) local _, m = open_tester(c or "GUILightTester"); return TAG .. ": " .. m end) end)
pcall(function() RegisterCommand("zen_debugkeys", function()
  local list = list_debug_keys()
  return string.format("%s: %d live DebugKeys on current table", TAG, #list)
end) end)
pcall(function() RegisterCommand("zen_save", function() local _, m = debug_save_load(false); return TAG .. ": " .. m end) end)
pcall(function() RegisterCommand("zen_load", function() local _, m = debug_save_load(true); return TAG .. ": " .. m end) end)

Log(TAG .. ": ready — construct real cheat mgr + ZenDev + ZenTableDebug (OpMenu, Testers, Dynamic DebugKeys)")
