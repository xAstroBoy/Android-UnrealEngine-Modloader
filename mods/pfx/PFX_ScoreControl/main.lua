-- ============================================================================
-- PFX_ScoreControl v3 — add/subtract score on ANY table
--   Zen  +  Williams SYSTEM-11 (Elvira…)  +  Williams WPC (Addams, TZ, …)
-- ============================================================================
-- Addresses are resolved by AOB SIGNATURE (PFXCore.resolve) with a hardcoded-RVA
-- fallback, so a game update that only shifts code doesn't break the mod.
--
-- THREE score engines, auto-detected per table (tried in order, fall through):
--
--  • WPC Williams (Addams Family, Twilight Zone, …): the game exposes a native
--    "WPCScoreboard" class whose addScore (sub_4A2DA90, Px::s64) is the ROM-backed
--    score-add — the WPC twin of the Zen sub_497F7C4. It delegates into the
--    emulated ROM machine, so the AUTHENTIC ROM score changes and the table DMD
--    AND the central HUD update together (both derive from the ROM). Raw writes to
--    the ScoreBoard/A0 mirrors do NOT move the HUD — it only refreshes on real ROM
--    events, which is exactly what addScore raises. We capture the machine object
--    (sub_4A05C08's X0 == WPCScoreboard+248), then call sub_4A2DA90(wpcSB, &points).
--    ONE game-native call = every WPC table, no per-table address hunting, no pin.
--    Read total = A0+B0 (obj+27656 / +27720). Found by tracing the WPCScoreboard
--    script registrar (sub_4A2D06C) in IDA.
--
--  • ZEN tables (Godzilla, Kong, Tomb Raider, Peanuts, Wrath, …): the native
--    ScoreBoard is the live score. We add through the game's OWN add path —
--    wrapper sub_4941980 (sets X8 itself) -> sub_497F7C4: total (XOR-obfuscated
--    s64 @ sb+0x58) += points, fires events, updates DMD. ScoreBoard captured by
--    hooking the core add (its X0). See [[pfx-score-add-path]].
--
--  • WILLIAMS SYSTEM-11 ROM (Elvira, …): visible score = emulated ROM dot-matrix,
--    BCD in the emulator's memBANK guest RAM. sub_49BE5D0 reads it; layout from
--    the display-manager (rm, captured via ROM refresh sub_4A1F604):
--      base=*(rm+152) nBytes=*(rm+1740) stride=*(rm+1741) rows=*(rm+10344)
--    memModel captured from the ROM reader (its X0). [[modloader-memtools]]
-- ============================================================================
local TAG = "PFX_ScoreControl"
Log(TAG .. ": loading v3 — WPC + Zen + System-11, AOB-resolved")

_G._SCTL_GEN = (_G._SCTL_GEN or 0) + 1
local MY_GEN = _G._SCTL_GEN

-- ── Current-build signatures, each unique in the extracted ELF ───────────────
-- The old function locations were matched to this build by shared instruction
-- islands, then checked against their ARM64 control flow and data accesses.
-- Core validates the signature before a native capture/call is armed.
local SIG = {
  add_core    = { "FF 83 02 D1 E8 1B 00 FD FD 7B 04 A9 FC 6F 05 A9 FA 67 06 A9 F8 5F 07 A9 F6 57 08 A9 F4 4F 09 A9 FD 03 01 91 5B D0 3B D5 08 10 2E 1E FC 03 03 2A", 0x59F3FE0 },
  add_wrap    = { "FF 03 01 D1 FD 7B 02 A9 F3 1B 00 F9 FD 83 00 91 53 D0 3B D5 68 16 40 F9 A8 83 1F F8 E8 23 00 91 00 D4 42 F9 77 F4 00 94", 0x59B6DE0 },
  rom_read    = { "FD 7B BC A9 F8 5F 01 A9 F6 57 02 A9 F4 4F 03 A9 FD 03 00 91 5F 04 00 71 6B 04 00 54 F3 03 02 2A", 0x5A39708 },
  rom_refresh = { "FD 7B BD A9 F6 57 01 A9 F4 4F 02 A9 FD 03 00 91 01 E0 40 BD 08 6C 40 F9", 0x5AA3FC4 },
  -- WPC: sub_4A05C08(machine,player) = *(m+8p+27720)+*(m+8p+27656); its X0 = machine obj
  -- (= WPCScoreboard+248). Hooked only to capture that object per table.
  wpc_read    = { "08 CC 21 8B 09 05 76 F9 08 25 76 F9 00 01 09 8B C0 03 5F D6 FD 7B BA A9", 0x5A82FE8 },
  -- WPC: WPCScoreboard::addScore(this, &s64 points) — the game's OWN Williams score-add.
  -- Delegates into the emulated ROM machine, so the authentic ROM score moves and BOTH
  -- the table dot-matrix AND the central HUD update together. this = capturedV6 - 248.
  wpc_addscore= { "08 04 40 F9 21 00 40 F9 E2 03 1F AA E3 03 1F 2A 00 95 48 F9 08 00 40 F9", 0x5AA9D94 },
}
local RVA_XORKEY = 0x74476A0     -- data global (kept as RVA; not code-scannable)

-- ── Offsets ─────────────────────────────────────────────────────────────────
local A1_SB    = 0x5A8           -- add_wrap reads ScoreBoard at fakeA1+0x5A8
local SB_TOTAL = 0x58            -- ScoreBoard XOR-obfuscated total
-- System-11 ROM display manager (rm) fields:
local RM_BASE  = 152             -- guest base address of score digits
local RM_NDIG  = 1740            -- BCD byte count
local RM_STRIDE= 1741            -- per-row stride
local RM_ROWS  = 10344           -- number of score rows (players)
-- System-11 ROM memModel fields:
local MM_SHIFT = 656
local MM_BANKS = 640
local BANK_BUF = 0x20
-- WPC machine-object fields:
local WPC_A0     = 27656         -- extracted total, player 0 (read via sub_4A05C08 = A0+B0)
local WPC_B_OFF  = 64            -- B0 = A0 + 64  (v6+27720)
local WPC_SB_OFF = 248           -- WPCScoreboard = capturedV6 - 248 (sub_4A05C08 arg = SB+248)

-- ── base / unharden / heap ──────────────────────────────────────────────────
local function base()
  if _G.PFXCore then return _G.PFXCore.base() end
  local b = YUP.GetLibBase(); return (type(b) == "number") and b or PtrToInt(b)
end
local function unharden()
  if _G.PFXCore then _G.PFXCore.unharden()
  else pcall(function() CallNativeBySymbol("prctl", "iuuuuu", 4, 1, 0, 0, 0) end) end
end
-- Game heap floor was 0x7000000000, but the heap base VARIES per launch (ASLR +
-- memory pressure): some sessions it lands at 0x6F.. (verified this device), which
-- a 0x70 floor wrongly rejects → nothing captured (mode wrongly falls back to ZEN).
-- 0x60 covers the observed 0x6F–0x7F game heap; downstream structure checks validate.
local HEAP_LO = 0x6000000000
local function heap(p) return p and p > HEAP_LO and p < 0x8000000000 end
local function resolve(name)
  local s = SIG[name]
  if _G.PFXCore and _G.PFXCore.resolve then return _G.PFXCore.resolve(name, s[1], s[2]) end
  return 0 -- Core owns signature validation; an unchecked native call can crash UE.
end

-- ── State ────────────────────────────────────────────────────────────────────
_G._SCTL = _G._SCTL or { sb = 0, rm = 0, mm = 0, buf = 0, hits = 0, romhits = 0, wpc = 0 }
local ST = _G._SCTL
ST.sb, ST.rm, ST.mm, ST.wpc = 0, 0, 0, 0

-- ── Capture hooks: sb (Zen), rm/mm (System-11), wpc (WPC machine) ────────────
-- CRITICAL: these hook HOT functions. rom_read / rom_refresh fire THOUSANDS of
-- times/sec on the ROM EMULATION thread (every hub cabinet runs its table ROM to
-- drive the live DMD preview). A Lua-callback hook there (the old RegisterNativeHookAt)
-- runs the SHARED lua_State off the game thread — racing the game thread's Lua and
-- corrupting a live closure → the intermittent "garbage-Proto" luaV_execute crash
-- (tick_game_thread, tiny fault addr) that plagued boot AND gameplay all along.
-- FIX: capture the object pointers with PURE-C++ RegisterNativeCapture into malloc'd
-- slots (no Lua on the emulation thread, no syscall, never derefs the ptr), then read
-- them back safely ON THE GAME THREAD with MemReadU64 via refresh_captures().
local function alloc_slots()
  if ST.cap and ST.cap ~= 0 then
    if ST.slot then
      for _, address in pairs(ST.slot) do pcall(function() MemWriteU64(address, 0) end) end
    end
    return true
  end
  local p; pcall(function() p = CallNativeBySymbol("malloc", "pp", 64) end)
  if not p then return false end
  ST.cap  = (type(p) == "number") and p or PtrToInt(p)
  ST.capr = ST.cap & 0x00FFFFFFFFFFFFFF                    -- tag-stripped, for MemRead/Write
  for i = 0, 3 do pcall(function() MemWriteU64(ST.capr + i * 8, 0) end) end
  ST.slot = { sb = ST.capr, rm = ST.capr + 8, mm = ST.capr + 16, wpc = ST.capr + 24 }
  return true
end
local function refresh_captures()
  if not ST.slot then return end
  local s, r, m, w = 0, 0, 0, 0
  pcall(function() s = MemReadU64(ST.slot.sb)  end)
  pcall(function() r = MemReadU64(ST.slot.rm)  end)
  pcall(function() m = MemReadU64(ST.slot.mm)  end)
  pcall(function() w = MemReadU64(ST.slot.wpc) end)
  if heap(s) then ST.sb  = s end
  if heap(r) then ST.rm  = r end
  if heap(m) then ST.mm  = m end
  if heap(w) then ST.wpc = w end
end
local function install()
  -- Gate on MY_GEN, not a bare bool: ST persists in _G across a hot-reload, so a
  -- plain `if ST.hooked` skips re-registration after a reload, leaving the OLD
  -- capture closures (old heap range / freed slots) live. Re-arm once per (re)load.
  if ST.hooked == MY_GEN or ST.installing == MY_GEN then return end
  if not alloc_slots() then Log(TAG .. ": capture-slot alloc FAILED — score control disabled"); return end
  local function cap(rva_addr, name, slot)
    if not rva_addr or rva_addr == 0 then return false end
    local ok = false
    pcall(function()
      -- capture x0 (the object ptr) into `slot` when it's a heap ptr [HEAP_LO,0x80..)
      ok = RegisterNativeCapture(IntToPtr(rva_addr), name, 0, IntToPtr(slot), HEAP_LO, 0x8000000000)
    end)
    return ok ~= false
  end
  -- Each signature search can walk all of libUnreal. Run one capture per
  -- game tick so four unresolved signatures cannot consume ~900 ms at once.
  ST.installing = MY_GEN
  local captures = {
    {"add_core",    "sctl_sb",  ST.slot.sb},
    {"rom_refresh", "sctl_rm",  ST.slot.rm},
    {"rom_read",    "sctl_mm",  ST.slot.mm},
    {"wpc_read",    "sctl_wpc", ST.slot.wpc},
  }
  for i, item in ipairs(captures) do
    ExecuteWithDelay((i - 1) * 500, function()
      if _G._SCTL_GEN ~= MY_GEN then return end
      cap(resolve(item[1]), item[2], item[3])
      if i == #captures then
        ST.hooked = MY_GEN
        ST.installing = nil
        Log(TAG .. ": capture hooks armed (PURE-C++, no Lua on ROM thread) — Zen sb + S11 rm/mm + WPC")
      end
    end)
  end
end

-- ── shared BCD helpers (packed, MSB first; nibble 0xF = blank -> 0) ──────────
local function bcd_read(addr, nb)
  local v = 0
  for i = 0, nb - 1 do
    local b = MemReadU64(addr + i) & 0xFF
    local hi = (b >> 4); if hi == 0xF then hi = 0 end
    local lo = (b & 0xF); if lo == 0xF then lo = 0 end
    v = v * 100 + hi * 10 + lo
  end
  return v
end
local function bcd_write(addr, value, nb)
  local v = value
  for i = nb - 1, 0, -1 do
    local lo = v % 10; v = math.floor(v / 10)
    local hi = v % 10; v = math.floor(v / 10)
    MemWriteU8(addr + i, (hi << 4) | lo)
  end
end
local function ndigits(n) local d = 1; local x = math.floor(n); while x >= 10 do x = math.floor(x/10); d = d + 1 end; return d end

-- ── shared malloc scratch (Zen fake-a1 buffer + WPC points buffer) ──────────
local function ensure_buf()
  if ST.buf ~= 0 then return true end
  local p; pcall(function() p = CallNativeBySymbol("malloc", "pp", 2048) end)
  if not p then return false end
  ST.buf = (type(p) == "number") and p or PtrToInt(p)
  ST.bufr = ST.buf & 0x00FFFFFFFFFFFFFF
  return ST.buf ~= 0
end

-- ── WPC Williams engine — the game's OWN WPCScoreboard::addScore ─────────────
-- Capture stores V6 = WPCScoreboard+248 (sub_4A05C08's arg). We add through
-- sub_4A2DA90(wpcSB, &s64 points), which delegates into the emulated ROM machine:
-- the authentic ROM score changes, so the table DMD AND the central HUD move as
-- ONE (both derive from it — verified A0+B0 == displayed total). No per-table
-- address hunting, no pinning: a single game-native call, works on every WPC table.
-- A capture slot keeps the LAST machine seen. After leaving a WPC table (or a
-- hub WPC preview being torn down) it still holds the freed machine, whose
-- memory is reused: on Radical (S11) that produced a "WPC" total of
-- 1054175804228. Trust it only while the scoreboard's first qword is still a
-- live pointer (module vtable or owned heap object); otherwise drop it.
local function live_object(p)
    if not heap(p) then return false end
    local first = 0
    if not pcall(function() first = MemReadU64(p) end) then return false end
    local b = base()
    return (first > b and first < b + 0x10000000) or heap(first)
end
local function is_wpc()
    if not heap(ST.wpc) then return false end
    if live_object(ST.wpc - WPC_SB_OFF) then return true end
    ST.wpc = 0
    if ST.slot then pcall(function() MemWriteU64(ST.slot.wpc, 0) end) end
    return false
end
local function wpc_sb()
  if not heap(ST.wpc) then return 0 end
  local sb = ST.wpc - WPC_SB_OFF
  if MemReadU64(sb + 8) < HEAP_LO then return 0 end        -- *(sb+8) = S must be a heap ptr
  return sb
end
local function wpc_total()
  if not heap(ST.wpc) then return nil end
  return MemReadU64(ST.wpc + WPC_A0) + MemReadU64(ST.wpc + WPC_A0 + WPC_B_OFF)
end
local function wpc_add(amount)
  local sb = wpc_sb()
  if sb == 0 then return false, "no WPC scoreboard yet — score once" end
  local addscore = resolve("wpc_addscore")
  if not addscore or addscore == 0 then return false, "WPC score function unresolved for this build" end
  if not ensure_buf() then return false, "buf alloc failed" end
  unharden()
  local before = wpc_total() or 0
  MemWriteU64(ST.bufr, amount)                          -- s64 points at buf+0
  local ok = pcall(function()
    CallNative(IntToPtr(addscore), "vpp", IntToPtr(sb), IntToPtr(ST.buf))
  end)
  local after = wpc_total() or before
  return ok, string.format("WPC %s%d | %d -> %d", amount >= 0 and "+" or "", amount, before, after)
end

-- ── ZEN engine ──────────────────────────────────────────────────────────────
-- PFX VR 1.13: the obfuscated total at sb+0x58 is XORed with a PER-OBJECT key
-- stored right before it at sb+0x50 (verified live: 0xB282C269B469830E ^
-- 0xB282C269B4699C4E = 8000 = HUD score). No global key / RVA needed.
local SB_KEY = SB_TOTAL - 8
local function zen_key()
  local key = MemReadU64(ST.sb + SB_KEY)
  if key ~= 0 then
    local v = MemReadU64(ST.sb + SB_TOTAL) ~ key
    if v >= 0 and v <= 999999999999999 then return key end
  end
  -- older builds: global key
  local ok, g = pcall(function() return MemReadU64(base() + RVA_XORKEY) end)
  if ok and g then
    local v = MemReadU64(ST.sb + SB_TOTAL) ~ g
    if v >= 0 and v <= 999999999999999 then return g end
  end
  return nil
end
local function zen_total()
  if not heap(ST.sb) or not live_object(ST.sb) then return nil end
  local key = zen_key()
  if not key then return nil end
  return MemReadU64(ST.sb + SB_TOTAL) ~ key
end
-- add_wrap(a1, s64 points, src*, flags) = add_core(*(a1+OFF), points, src, flags)
-- with its own X8 result buffer. add_core applies the multiplier, updates the
-- encoded total AND notifies every score listener (DMD / HUD), so the display
-- moves — a raw total write does not. OFF moved 0x5A8 -> 0x5C8 on 1.13: decode it
-- from the wrapper's own `ldr x0, [x0, #imm]` instead of hard-coding it.
local function wrap_sb_offset(wrap)
  for i = 0, 15 do
    local ins = MemReadU32(wrap + i * 4)
    -- LDR Xt, [Xn, #imm12*8] with Rt = 0 and Rn = 0
    if (ins & 0xFFC003FF) == 0xF9400000 then
      local off = ((ins >> 10) & 0xFFF) * 8
      if off > 0 then return off end
    end
  end
  return nil
end
local function zen_add(amount)
  if not heap(ST.sb) then return false, "no ScoreBoard yet — score once" end
  local key = zen_total() and zen_key()
  if not key then return false, "Zen score layout unverified for this build" end
  local addwrap = resolve("add_wrap")
  local sboff = addwrap and addwrap ~= 0 and wrap_sb_offset(addwrap)
  if not sboff then return false, "Zen score function unresolved for this build" end
  if not ensure_buf() then return false, "buf alloc failed" end
  if sboff + 8 > 2048 then return false, "Zen wrapper offset out of range" end
  if not ST.src or ST.src == 0 then                       -- zeroed "score source" for listeners
    local p; pcall(function() p = CallNativeBySymbol("calloc", "ppp", 1, 512) end)
    ST.src = p and ((type(p) == "number") and p or PtrToInt(p)) or 0
    if ST.src == 0 then return false, "src alloc failed" end
  end
  unharden()
  local before = MemReadU64(ST.sb + SB_TOTAL) ~ key
  for i = 0, 2047, 8 do MemWriteU64(ST.bufr + i, 0) end
  MemWriteU64(ST.bufr + sboff, ST.sb)                   -- fake a1 -> ScoreBoard
  local ok = pcall(function()
    -- points must be a full s64 in X1: pass as 'p' (an 'i' leaves X1's top half undefined)
    CallNative(IntToPtr(addwrap), "vpppp", IntToPtr(ST.buf), IntToPtr(amount),
               IntToPtr(ST.src), IntToPtr(0))
  end)
  local after = zen_total() or before
  return ok and after ~= before, string.format("ZEN %s%d | %d -> %d", amount >= 0 and "+" or "", amount, before, after)
  --[[
  local addwrap = resolve("add_wrap")
  if not addwrap or addwrap == 0 then return false, "Zen score function unresolved for this build" end
  if not ensure_buf() then return false, "buf alloc failed" end
  unharden()
  local arg = amount
  if arg >  2147483647 then arg =  2147483647 end
  if arg < -2147483648 then arg = -2147483648 end
  local before = zen_total() or 0
  MemWriteU64(ST.bufr + A1_SB, ST.sb)                       -- fake a1
  local ok = pcall(function()
    CallNative(IntToPtr(addwrap), "vpiii", IntToPtr(ST.buf), arg, 0, 0)
  end)
  local after = zen_total() or before
  return ok, string.format("ZEN %s%d | %d -> %d", amount >= 0 and "+" or "", amount, before, after)
  ]]
end

-- ── WILLIAMS SYSTEM-11 ROM engine (BCD in memBANK guest RAM) ─────────────────
local function is_rom()
  return heap(ST.rm) and heap(ST.mm)
end
local function rom_cfg()
  local rm, mm = ST.rm, ST.mm
  local gb    = MemReadU64(rm + RM_BASE)   & 0xFFFFFFFF
  local nb    = MemReadU64(rm + RM_NDIG)   & 0xFF
  local stride= MemReadU64(rm + RM_STRIDE) & 0xFF
  local rows  = MemReadU64(rm + RM_ROWS)   & 0xFF
  local shift = MemReadU64(mm + MM_SHIFT)  & 0xFF
  local banks = MemReadU64(mm + MM_BANKS)
  if nb == 0 or nb > 8 or rows == 0 or rows > 8 or not heap(banks) then return nil end
  return { gb = gb, nb = nb, stride = stride, rows = rows, shift = shift, banks = banks }
end
local function rom_bufaddr(c, ga)
  local bankObj = MemReadU64(c.banks + 8 * (ga >> c.shift))
  if not heap(bankObj) then return 0 end
  local buf = MemReadU64(bankObj + BANK_BUF)
  return heap(buf) and (buf + ga) or 0
end
local function rom_score()
  local c = rom_cfg(); if not c then return nil end
  local a = rom_bufaddr(c, c.gb); if a == 0 then return nil end
  return bcd_read(a, c.nb)
end
local function rom_add(amount)
  local c = rom_cfg(); if not c then return false, "no ROM display cfg yet" end
  unharden()
  local first = rom_bufaddr(c, c.gb); if first == 0 then return false, "no guest buffer" end
  local cur = bcd_read(first, c.nb)
  local cap = 1
  for _ = 1, c.nb * 2 do cap = cap * 10 end
  local nv = cur + amount
  if nv < 0 then nv = 0 end
  if nv >= cap then nv = cap - 1 end
  for r = 0, c.rows - 1 do
    local a = rom_bufaddr(c, c.gb + r * c.stride)
    if a ~= 0 then bcd_write(a, nv, c.nb) end
  end
  return true, string.format("S11 %s%d | %d -> %d (%d row/s, %d digits)",
    amount >= 0 and "+" or "", amount, cur, nv, c.rows, c.nb * 2)
end

-- ── WILLIAMS SYSTEM-11 via the OS RAM layout (no display-manager capture) ────
-- PFX VR 1.13 never fires the rom_refresh shape, so rm (display manager) is
-- never captured. The S11 OS keeps the 4 player scores as 4-byte packed BCD at
-- guest $0200 + 4*player and the score being shown at $0220 (verified live on
-- Radical: both read 00 10 10 20 = 101,020 = DMD). The memModel (mm) IS captured,
-- so map guest RAM through its banks. Gate on OperatorMenu identifying the
-- running table as S11 (mm alone is also captured by hub cabinet previews) and
-- on every byte being valid BCD.
local S11_SCORES, S11_PLAYERS, S11_NB = 0x200, 4, 4
local function bcd_valid(addr, nb)
  for i = 0, nb - 1 do
    local b = MemReadU8(addr + i)
    local hi, lo = b >> 4, b & 0xF
    if (hi > 9 and hi ~= 0xF) or (lo > 9 and lo ~= 0xF) then return false end
  end
  return true
end
local function s11ram_ctx()
  if not heap(ST.mm) then return nil end
  local op = rawget(_G, "PFX_Operator")
  local okm, m = pcall(function() return op and op.mode and op.mode() end)
  if not okm or m ~= "S11" then return nil end
  local c = { shift = MemReadU64(ST.mm + MM_SHIFT) & 0xFF, banks = MemReadU64(ST.mm + MM_BANKS) }
  if c.shift < 8 or c.shift > 20 or not heap(c.banks) then return nil end
  local players = {}
  for p = 0, S11_PLAYERS - 1 do
    local a = rom_bufaddr(c, S11_SCORES + 4 * p)
    if a == 0 or not bcd_valid(a, S11_NB) then return nil end
    players[p] = a
  end
  -- $0220 is NOT a shown-score copy (read 0 while P1 = 30,000 live). Single
  -- player: P1. Multiplayer: the player whose score last changed.
  ST.s11_last = ST.s11_last or {}
  local active = ST.s11_active or 0
  for p = 0, S11_PLAYERS - 1 do
    local v = bcd_read(players[p], S11_NB)
    if ST.s11_last[p] ~= nil and v ~= ST.s11_last[p] then active = p end
    ST.s11_last[p] = v
  end
  ST.s11_active = active
  return { shown = players[active], player = players[active], active = active }
end
local function s11ram_score()
  local c = s11ram_ctx(); if not c then return nil end
  return bcd_read(c.player, S11_NB)
end
local function s11ram_add(amount)
  local c = s11ram_ctx(); if not c then return false, "no S11 RAM" end
  unharden()
  local cur = bcd_read(c.player, S11_NB)
  local cap = 1
  for _ = 1, S11_NB * 2 do cap = cap * 10 end
  local nv = cur + amount
  if nv < 0 then nv = 0 end
  if nv >= cap then nv = cap - 1 end
  bcd_write(c.player, nv, S11_NB)
  ST.s11_last[c.active] = nv
  return true, string.format("S11 %s%d | %d -> %d (player %d)",
    amount >= 0 and "+" or "", amount, cur, nv, c.active + 1)
end

-- ── Public add (auto-routes: WPC -> System-11 -> Zen, falling through) ───────
-- forward declaration: add() (below) calls total() in its subtract-clamp path, but
-- total() is defined further down. Without this local, that call hit the nil GLOBAL
-- `total` and every "-" score tap errored ("attempt to call a nil value"). "+" never
-- calls total(), which is why only minus failed.
local total
local function add(amount)
  refresh_captures()                       -- pull latest object ptrs from the C++ capture slots
  amount = math.floor(tonumber(amount) or 0)
  if amount == 0 then return false, "amount is 0" end
  -- Clamp subtraction so the score never goes below 0: a negative running total
  -- renders as garbage on the ROM reel/DMD (and is meaningless everywhere). We
  -- read the live total and cap the subtraction at exactly -total (-> lands on 0).
  if amount < 0 then
    local cur = total() or 0
    if cur <= 0 then return false, "already at 0" end
    if amount < -cur then amount = -cur end
  end
  if is_wpc() then local ok, m = wpc_add(amount); if ok then return ok, m end end
  if is_rom() then local ok, m = rom_add(amount); if ok then return ok, m end end
  if s11ram_ctx() then local ok, m = s11ram_add(amount); if ok then return ok, m end end
  return zen_add(amount)
end
total = function()
  refresh_captures()
  if is_wpc() then local t = wpc_total(); if t and t > 0 then return t end end
  if is_rom() then local t = rom_score(); if t then return t end end
  local s = s11ram_score(); if s then return s end
  return zen_total()
end
-- Set the score to an exact value by adding the delta through the same game-native
-- path (works everywhere add() does). set(0) = reset. Negative deltas rely on the
-- engine honouring subtraction (Zen: yes; WPC: the ROM add path; S11: BCD clamps>=0).
local function set(value)
  value = math.floor(tonumber(value) or 0)
  local cur = total() or 0
  if value == cur then return true, "already "..cur end
  return add(value - cur)
end
local function mode()
  refresh_captures()
  if is_wpc() then return "WPC" elseif is_rom() or s11ram_ctx() then return "S11" else return "ZEN" end
end

unharden()
-- Installing capture trampolines while the ROM preview and hub objects are
-- being constructed raced startup on this build. Arm them after the initial
-- hub load; subsequent polls only read the already-installed native slots.
ExecuteWithDelay(15000, function()
  if _G._SCTL_GEN ~= MY_GEN then return end
  install()
  LoopAsync(1500, function()
    if _G._SCTL_GEN ~= MY_GEN then return true end
    unharden(); install(); refresh_captures()
    return false
  end)
end)

-- ── Public API (menu / other mods) ──────────────────────────────────────────
_G.PFX_ScoreControl = {
  add        = add,
  set        = set,
  total      = total,
  mode       = mode,
  ready      = function() refresh_captures(); return is_wpc() or is_rom() or s11ram_ctx() ~= nil or zen_total() ~= nil end,
  is_rom     = function() refresh_captures(); return is_wpc() or is_rom() or s11ram_ctx() ~= nil end,
}

-- ── Bridge commands ─────────────────────────────────────────────────────────
local function cmd(n) return TAG .. ": " .. tostring(select(2, add(n))) end
pcall(function() RegisterCommand("sc_status", function()
  return string.format("%s: mode=%s ready=%s sb=0x%X rm=0x%X mm=0x%X wpc=0x%X total=%s",
    TAG, mode(), tostring(_G.PFX_ScoreControl.ready()),
    ST.sb or 0, ST.rm or 0, ST.mm or 0, ST.wpc or 0, tostring(total()))
end) end)
pcall(function() RegisterCommand("sc_add",  function(a) return cmd(tonumber(a) or 0) end) end)
pcall(function() RegisterCommand("sc_set",  function(a) return TAG..": "..tostring(select(2, set(tonumber(a) or 0))) end) end)
pcall(function() RegisterCommand("sc_zero", function() return TAG..": "..tostring(select(2, set(0))) end) end)
pcall(function() RegisterCommand("sc_p1m",  function() return cmd(1000000) end) end)
pcall(function() RegisterCommand("sc_m1m",  function() return cmd(-1000000) end) end)
pcall(function() RegisterCommand("sc_p10m", function() return cmd(10000000) end) end)
pcall(function() RegisterCommand("sc_m10m", function() return cmd(-10000000) end) end)
pcall(function() RegisterCommand("sc_p100m",function() return cmd(100000000) end) end)
pcall(function() RegisterCommand("sc_m100m",function() return cmd(-100000000) end) end)
pcall(function() RegisterCommand("sc_p1b",  function() return cmd(1000000000) end) end)
pcall(function() RegisterCommand("sc_m1b",  function() return cmd(-1000000000) end) end)

Log(TAG .. ": v3 ready — auto WPC/S11/Zen; bridge sc_status, sc_add <n>, sc_p1m..sc_m1b")
