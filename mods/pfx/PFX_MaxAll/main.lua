-- ============================================================================
-- PFX_MaxAll v27 — Max All Progress + Unlock All + GRABBABLE Trophy Fix
-- ============================================================================
-- v27 TROPHY GRAB FIX:
--   Root cause: GrabComponent::CanGrab() calls IsGrabDisabled() via
--   IPFXGrabContextInterface on the trophy actor → dispatches to
--   BP_Collectible_Trophy_Base_C:IsGrabDisabled() → returns true for holos.
--   The v25/v26 hooks targeted IsHologramByCollectibleEntry (one layer deeper),
--   but binary patch BINJA offset bias and native dispatch paths meant they
--   could still be bypassed.
--
--   FIX: HOOK 0 hooks BP_Collectible_Trophy_Base_C:IsGrabDisabled directly
--   at ProcessEvent level → writes ReturnValue=false + BLOCK. This is the
--   EXACT function called by the grab system, with zero indirect paths.
--   Also added a deferred GrabComponent IsLocked=false unlock 6s after the
--   trophy respawn to ensure IsLocked never pre-empts the IsGrabDisabled check.
--
-- v25 ROOT CAUSE FIX:
--   Binary analysis of exec thunk at 0x4E62E30 revealed the REAL impl of
--   IsAchievementUnlocked is sub_4F6272C. It reads element[0x78] from the
--   AchievementsManager's INTERNAL TMap (not PFXCollectibleEntry.bIsUnlocked).
--   This TMap was never touched by our unlock_all_entries() — so IsAchievement-
--   Unlocked kept returning false at NATIVE C++ level, bypassing all PE hooks.
--
--   FIX: Binary patch sub_4F6272C → MOV W0,#1; RET (always return true).
--   This mirrors exactly what the working Frida script does via onLeave hook.
--   Combined with the existing IsHologram patch (0x4F631A0 → return false),
--   the game can never see any trophy as a hologram from ANY code path.
--
--   Also removed overly-aggressive BLOCKs on HandleOnSlotEntryChanged,
--   RemoveIfTrophyIsHologram, RestoreIfTrophyIsHologram, FindAndSetUnusedTrophy
--   — these are now safe to run since both check functions return correct values.
--
-- v24: Added BLOCK on Remove/Restore/Find/HandleOnSlotEntryChanged.
-- v23: Hooks 3+4 converted to PRE-BLOCK for trophy slots.
-- v22.2: Sweep made data-only.
-- v22: Binary patch MOV W0,#0; RET on IsHologram at 0x4F631A0.
-- ============================================================================
local TAG = "PFX_MaxAll"
local VERBOSE = true
local function V(...) if VERBOSE then Log(TAG .. " [V] " .. string.format(...)) end end

-- Reload generation: older LoopAsync callbacks compare this and self-terminate, so
-- a hot-reload cleanly supersedes the previous loops instead of stacking them.
_G._MAXALL_GEN = (_G._MAXALL_GEN or 0) + 1
local MY_GEN = _G._MAXALL_GEN
local save_dirty = false

Log(TAG .. ": Loading v27...")

-- ============================================================================
-- STATE
-- ============================================================================
local state = {
    perks = 0,
    perks_fail = 0,
    masteries = 0,
    table_prog = 0,
    achievements_save = 0,
    entries_unlocked = 0,
    entries_unlock_fail = 0,
    entries_cm_unlock = 0,
    entries_scanned = 0,
    entries_total = 0,
    entries_done = false,
    brandnew_cleared = 0,
    trophy_seen = 0,
    leagues = 0,
    match_progress_save = 0,
    holo_hook = false,
    holo_native_hook = false,
    achi_hook = false,
    restore_hook = false,
    change_hook = false,
    grab_hook = false,
    trophy_initial_swaps = 0,
    trophy_hook_swaps = 0,
    trophy_respawned = 0,
    trophy_sweep_fixes = 0,
    trophy_actors_spawned = 0,
    saved = false,
    ran = false,
    slots_ready = false,
    -- Championship batch state (v19)
    champ_total = 0,       -- total matches needing progress
    champ_set = 0,         -- matches set so far
    champ_done = false,    -- true only when every match has save progress
    champ_attempted = false,
    benefits_set = 0,      -- benefits maxed
    errors = {},
}
local function add_error(msg)
    state.errors[#state.errors + 1] = msg
    Log(TAG .. " ERROR: " .. msg)
end

-- ============================================================================
-- HELPERS
-- ============================================================================
local function is_live(obj)
    if not obj then return false end
    local ok, valid = pcall(function() return obj:IsValid() end)
    if not ok or not valid then return false end
    local ok2, name = pcall(function() return obj:GetName() end)
    if not ok2 or not name then return false end
    return not name:match("^Default__") and not name:match("^REINST_") and not name:match("^SKEL_")
end

local _tw_cache, _tw_retry_after = nil, 0

-- Memoized "is this slot component owned by a trophy slot?" check.
-- HOOK 3 (RestoreSlotEntryFromProfile) and HOOK 4 (ChangeSlotEntry) fire for
-- EVERY slot on EVERY hub/level load — hundreds of calls in a burst. Resolving
-- the outer's class NAME via reflection each time (is_live x2 => two GetName()
-- resolves, plus GetClass():GetName()) made get_short_name/fname_to_string/
-- is_readable_ptr the dominant modloader cost and produced the per-level-load
-- lag spike. A slot's owner class never changes, so cache the answer by slot
-- identity: the first call per slot pays the reflection, the rest of the flood
-- is a single table lookup. Cache is pointer-keyed and cleared wholesale when it
-- grows large (guards against pointer reuse across reloads).
local _trophy_cache = {}
local _trophy_cache_n = 0
local function is_trophy_slot(self)
    if not self then return false end
    local key = self:ToHex()
    local cached = _trophy_cache[key]
    if cached ~= nil then return cached end
    local result = false
    local resolved = false
    pcall(function()
        if not is_live(self) then return end
        local outer = self:GetOuter()
        if not outer or not is_live(outer) then return end
        local cls = outer:GetClass()
        if not cls then return end
        local name = cls:GetName()
        if not name or name == "" then return end
        result = name == "BP_TrophyCollectibleSlot_C"
        resolved = true
    end)
    -- A streaming slot can exist before its owner/class is initialized.
    -- Caching that provisional false permanently prevents grab protection.
    if not resolved then return false end
    if _trophy_cache_n > 4096 then _trophy_cache = {}; _trophy_cache_n = 0 end
    _trophy_cache[key] = result
    _trophy_cache_n = _trophy_cache_n + 1
    return result
end

-- A trophy taken from the wall remains a live collectible. The slot's delayed
-- cleanup must not destroy it while its GrabComponent is held by a controller.
local _taken_trophy_slots = {}
local function slot_has_held_trophy(csr)
    if not csr or not is_trophy_slot(csr) then return false end
    if _taken_trophy_slots[csr:ToHex()] then return true end
    local held = false
    pcall(function()
        local actor = csr:Get("SpawnedActor")
        if actor and is_live(actor) then
            local gc = actor:Get("GrabComponent")
            if gc and is_live(gc) and (gc:Get("bIsGrabbing") or gc:Get("Grabbing")) then
                held = true
                return
            end
        end
        local components = csr:Get("GrabComponents")
        if not components then return end
        for i = 1, #components do
            local gc = components[i]
            if gc and is_live(gc) then
                local grabbing = gc:Get("bIsGrabbing")
                local controller = gc:Get("Grabbing")
                if grabbing or controller then held = true; break end
            end
        end
    end)
    return held
end

-- Record the grab before Blueprint clears the slot's SpawnedActor pointer.
-- Looking only at GrabComponents was insufficient: on trophy actors the active
-- GrabComponent can belong to SpawnedActor, and delayed cleanup then destroyed
-- the trophy already in the player's hand.
pcall(function()
    RegisterPreHook("AC_CollectibleSlot_C:OnActiveItemGrabbed", function(self)
        if is_trophy_slot(self) then
            _taken_trophy_slots[self:ToHex()] = true
        end
    end)
end)

local _held_trophy_actors = {}
local request_trophy_maintenance
pcall(function()
    RegisterPreHook("BP_Collectible_Trophy_Base_C:OnGrabStart", function(self)
        _held_trophy_actors[self:ToHex()] = true
    end)
    RegisterPreHook("BP_Collectible_Trophy_Base_C:OnGrabEnd", function(self)
        _held_trophy_actors[self:ToHex()] = nil
        if request_trophy_maintenance then request_trophy_maintenance(1500) end
    end)
    for _, fn in ipairs({"StartReturnTimer", "ReturnToOriginalPlace"}) do
        RegisterPreHook("BP_Collectible_Trophy_Base_C:" .. fn, function(self)
            if _held_trophy_actors[self:ToHex()] then
                Log(TAG .. ": blocked " .. fn .. " for held trophy")
                return "BLOCK"
            end
        end)
    end
end)

local _find_live_cache = {}
local function find_live(...)
    for _, cls in ipairs({...}) do
        local cached = _find_live_cache[cls]
        if cached and is_live(cached) then return cached end
        _find_live_cache[cls] = nil
        local first = nil
        pcall(function() first = FindFirstOf(cls) end)
        if first and is_live(first) then
            _find_live_cache[cls] = first
            return first
        end
        local all = nil
        pcall(function() all = FindAllOf(cls) end)
        if all then
            for _, obj in ipairs(all) do
                if is_live(obj) then
                    _find_live_cache[cls] = obj
                    return obj
                end
            end
        end
    end
    return nil
end

local _hub_wall_cache, _hub_wall_retry_after = nil, 0
pcall(function()
    NotifyOnNewObject("BP_Hub_TrophyWall_C_C", function(obj)
        if obj and is_live(obj) then
            _hub_wall_cache = obj
            if request_trophy_maintenance then request_trophy_maintenance(2000) end
        end
    end)
end)
local function find_hub_wall()
    if _hub_wall_cache and is_live(_hub_wall_cache) then return _hub_wall_cache end
    _hub_wall_cache = nil
    if os.time() < _hub_wall_retry_after then return nil end
    _hub_wall_retry_after = os.time() + 10
    local wall = nil
    pcall(function() wall = FindFirstOf("BP_Hub_TrophyWall_C_C") end)
    if wall and is_live(wall) then _hub_wall_cache = wall end
    return _hub_wall_cache
end

-- ============================================================================
-- CONSTANTS — dynamic table ID discovery
-- ============================================================================
-- Fallback list (used only if live discovery fails)
local TABLE_IDS_FALLBACK = {
    91, 90, 92, 153, 160, 158, 181, 167, 177, 170, 156, 197,
    130, 131, 198, 163, 162, 109, 111, 120, 118, 119, 117, 122,
    121, 196, 194, 195, 157, 113, 123, 100, 101, 105, 103, 108
}

-- Discover all table IDs from the live YUPTableInfoHolder.
-- Each entry is a PFXVRTableInfo with PitID (int32) = the numeric table ID.
-- Returns a deduplicated sorted array.
local function get_all_table_ids()
    local ids = {}
    local seen = {}
    pcall(function()
        local holder = FindFirstOf("YUPTableInfoHolder")
        if not holder then return end
        local tables = holder:Get("m_Tables")
        if not tables then return end
        for i = 1, #tables do
            pcall(function()
                local entry = tables[i]
                if not entry then return end
                local id = nil
                -- Primary: PitID field
                pcall(function() id = entry:Get("PitID") end)
                -- Fallback: GetPITId() function
                if not id then pcall(function() id = entry:Call("GetPITId") end) end
                if type(id) == "number" and id > 0 and not seen[id] then
                    seen[id] = true
                    ids[#ids + 1] = id
                end
            end)
        end
    end)
    if #ids == 0 then
        Log(TAG .. ": WARN: YUPTableInfoHolder discovery failed — using fallback list")
        return TABLE_IDS_FALLBACK
    end
    table.sort(ids)
    Log(TAG .. ": Discovered " .. #ids .. " tables from YUPTableInfoHolder")
    return ids
end

-- TABLE_IDS is populated lazily on first use
local _TABLE_IDS_CACHE = nil
local function TABLE_IDS()
    if not _TABLE_IDS_CACHE then
        _TABLE_IDS_CACHE = get_all_table_ids()
    end
    return _TABLE_IDS_CACHE
end

local ENTRY_CLASSES = {
    "PFXCollectibleEntry_Arm",
    "PFXCollectibleEntry_BallSkin",
    "PFXCollectibleEntry_BallTrail",
    "PFXCollectibleEntry_Cabinet",
    "PFXCollectibleEntry_Door",
    "PFXCollectibleEntry_Floor",
    "PFXCollectibleEntry_FlipperArm",
    "PFXCollectibleEntry_Gadget",
    "PFXCollectibleEntry_HubInterior",
    "PFXCollectibleEntry_Music",
    "PFXCollectibleEntry_Poster",
    "PFXCollectibleEntry_SkinTone",
    "PFXCollectibleEntry_Statue",
    "PFXCollectibleEntry_Trophie",
    "PFXCollectibleEntry_Wall",
}

-- ============================================================================
-- GAME READINESS CHECK
-- ============================================================================
local _ballskin_entries_cache = nil
local function is_game_ready()
    local pm = find_live("BP_PerkManager_C", "PFXPerkManager")
    local sm = find_live("BP_SaveManager_C", "PFXSaveManager")
    local cm = find_live("BP_CollectiblesManager_C", "PFXCollectiblesManager")
    if not pm or not sm or not cm then return false, "managers missing" end

    local profile = nil
    pcall(function() profile = sm:Get("m_profile") end)
    if not profile then return false, "profile nil" end

    local entries = _ballskin_entries_cache
    if not entries or #entries == 0 then
        pcall(function() entries = FindAllOf("PFXCollectibleEntry_BallSkin") end)
        if entries and #entries > 0 then _ballskin_entries_cache = entries end
    end
    if not entries or #entries == 0 then return false, "no entry UObjects yet" end

    local masteryCount = 0
    pcall(function()
        local mmap = profile.MasteryProgress.MasteryProgress
        mmap:ForEach(function(k, v) masteryCount = masteryCount + 1 end)
    end)
    if masteryCount == 0 then return false, "profile empty (0 masteries)" end

    return true, "ready (" .. #entries .. " entries, " .. masteryCount .. " masteries)"
end

-- ============================================================================
-- COUNT REGISTERED SLOTS
-- ============================================================================
local function count_registered_slots()
    local cm = find_live("BP_CollectiblesManager_C", "PFXCollectiblesManager")
    if not cm then return 0, nil end
    local regSlots = nil
    pcall(function() regSlots = cm:Get("RegisteredSlots") end)
    if not regSlots then return 0, nil end
    local count = 0
    pcall(function()
        regSlots:ForEach(function(k, v) count = count + 1 end)
    end)
    return count, regSlots
end

-- ============================================================================
-- TROPHY HOLO → PHYSICAL MAP
-- ============================================================================
local holoToPhysical = {}  -- holo entry name (string) → physical entry (UObject)
local trophyMapReady = false
local _trophy_entry_cache = nil

local function build_trophy_map()
    local entries = _trophy_entry_cache
    if not entries then entries = FindAllOf("PFXCollectibleEntry_Trophie") end
    if not entries then return false end

    local byNum = { phys = {}, holo = {} }
    for _, e in ipairs(entries) do
        if not is_live(e) then goto cont end
        local tag = ""
        pcall(function()
            local eid = e:Get("CollectibleEntryID")
            if eid then tag = tostring(eid.TagName) end
        end)
        local hn = tag:match("HoloTrophy(%d+)")
        local pn = tag:match("^Collectibles%.Trophies%.Trophy(%d+)$")
        if hn then byNum.holo[tonumber(hn)] = e end
        if pn then byNum.phys[tonumber(pn)] = e end
        ::cont::
    end

    holoToPhysical = {}
    local count = 0
    for num, holoEntry in pairs(byNum.holo) do
        local physEntry = byNum.phys[num]
        if physEntry then
            local holoName = nil
            pcall(function() holoName = holoEntry:GetName() end)
            if holoName then
                holoToPhysical[holoName] = physEntry
                count = count + 1
            end
        end
    end

    trophyMapReady = count > 0
    Log(TAG .. ": Trophy map: " .. count .. " holo→physical pairs")
    return trophyMapReady
end

-- ============================================================================
-- SWAP SINGLE SLOT: data layer + deferred AC_CollectibleSlot_C respawn
-- Used by hook callbacks when game tries to set a holo entry at runtime.
-- ============================================================================
local swapping = false  -- re-entrancy guard for hooks

local function swap_slot_to_physical(component, actor, physEntry)
    if not component or not physEntry then return false end
    -- Step 1: Swap entry on the PFXCollectibleSlotComponent (data layer)
    -- NOTE: Do NOT call OnSlotEntryChanged — it fires HandleOnSlotEntryChanged
    -- which triggers a destroy+respawn cascade that kills trophy actors.
    local ok1 = pcall(function() component:Set("m_slotEntry", physEntry) end)
    -- Step 2: Deferred AC_CollectibleSlot_C destroy + respawn (visual layer)
    -- Deferred via LoopAsync(200ms) to avoid re-entrancy and let the game
    -- finish its current operation before we destroy/spawn actors.
    if actor and is_live(actor) then
        ExecuteWithDelay(200, function()
            pcall(function()
                if not is_live(actor) then return end
                local csr = actor:Get("CollectibleSlotRoot")
                if not csr then return end
                -- Set entry on AC component
                pcall(function() csr:Set("m_slotEntry", physEntry) end)
                -- Destroy holo actor + respawn physical
                pcall(function() csr:Call("DestroyPreviousCollectible") end)
                pcall(function() csr:Call("SetupWithCollectibleEntry", physEntry) end)
            end)
        end)
    end
    return ok1
end

-- ============================================================================
-- TROPHY FIX v21 — Destroy holo actors + respawn with physical entries
-- The correct approach:
--   1. Swap holo→physical entries in RegisteredSlots (data consistency)
--   2. For each trophy wall slot's AC_CollectibleSlot_C component:
--      - Call DestroyPreviousCollectible → removes holo actor
--      - Call SetupWithCollectibleEntry(physEntry) → async-spawns physical actor
--   3. Wait for async spawns (~3-8s for all 30)
--   4. Call ShowSlot on each BP_TrophyCollectibleSlot_C to ensure visibility
-- ============================================================================
local function fix_all_trophies()
    V("fix_all_trophies")
    -- Step 1: Build trophy map if not already built
    if not trophyMapReady then
        build_trophy_map()
    end

    -- Step 2: Swap holo→physical entries in RegisteredSlots (data layer)
    local slotCount, regSlots = count_registered_slots()
    local dataSwapped = 0
    if trophyMapReady and regSlots then
        regSlots:ForEach(function(slotKey, slot)
            pcall(function()
                if not is_live(slot) then return end
                local entry = nil
                pcall(function() entry = slot:Get("m_slotEntry") end)
                if not entry or not is_live(entry) then return end
                local entryName = nil
                pcall(function() entryName = entry:GetName() end)
                if not entryName then return end
                local physEntry = holoToPhysical[entryName]
                if not physEntry then return end
                local swapped = pcall(function() slot:Set("m_slotEntry", physEntry) end)
                -- NOTE: Do NOT call OnSlotEntryChanged — it triggers destroy+respawn cascade
                if swapped then dataSwapped = dataSwapped + 1; save_dirty = true end
            end)
        end)
    end
    state.trophy_initial_swaps = dataSwapped

    -- Step 3: Find trophy wall and slots
    local tw = nil
    pcall(function() tw = FindFirstOf("BP_Hub_TrophyWall_C_C") end)
    if not tw or not is_live(tw) then
        Log(TAG .. ": Trophy fix: no TrophyWall found")
        return dataSwapped
    end
    _tw_cache = tw

    local slots = nil
    pcall(function() slots = tw:Get("TrophySlots") end)
    if not slots then
        Log(TAG .. ": Trophy fix: no TrophySlots")
        return dataSwapped
    end

    -- Step 4: Destroy holo actors + respawn with physical entries
    -- For each slot: get AC_CollectibleSlot_C → read m_slotEntry →
    -- look up physical entry in holoToPhysical map → swap entry on AC component →
    -- DestroyPreviousCollectible → SetupWithCollectibleEntry with physical entry
    local respawned, skipped, fail = 0, 0, 0
    for i = 1, #slots do
        local s = slots[i]
        -- Each spawn can initialize physics. Spread them over frames so the
        -- trophy wall does not create several colliding actors in one tick.
        ExecuteWithDelay((i - 1) * 350, function()
          local ok = pcall(function()
            if not s or not is_live(s) then return end
            local csr = s:Get("CollectibleSlotRoot")
            if not csr then fail = fail + 1; return end

            -- Get the entry currently assigned
            local entry = csr:Get("m_slotEntry")
            if not entry then fail = fail + 1; return end

            -- Check if spawned actor is already physical (skip if so)
            local sa = nil
            pcall(function() sa = csr:Get("SpawnedActor") end)
            if sa then
                local saClass = ""
                pcall(function() saClass = sa:GetClass():GetName() end)
                if saClass ~= "" and not saClass:match("Holo") then
                    skipped = skipped + 1
                    return  -- Already physical, no need to respawn
                end
            end

            -- Look up the physical entry for this holo entry
            local entryName = entry:GetName()
            local physEntry = holoToPhysical[entryName]
            if physEntry then
                -- Swap entry on AC component to physical
                entry = physEntry
                pcall(function() csr:Set("m_slotEntry", physEntry) end)
            end
            -- If no mapping found, entry is already physical — use as-is

            -- Destroy the holo actor
            pcall(function() csr:Call("DestroyPreviousCollectible") end)

            -- Setup with physical entry → triggers async spawn chain
            pcall(function() csr:Call("SetupWithCollectibleEntry", entry) end)
            respawned = respawned + 1
            state.trophy_respawned = respawned
          end)
          if not ok then fail = fail + 1 end
        end)
    end

    state.trophy_respawned = respawned

    -- Set trophy wall hologram hidden flag
    pcall(function()
        if tw:Get("IsHologramTrophiesHidden") ~= true then
            tw:Set("IsHologramTrophiesHidden", true)
        end
    end)

    Log(TAG .. ": Trophy fix: dataSwapped=" .. dataSwapped
        .. " respawned=" .. respawned
        .. " skipped=" .. skipped
        .. " fail=" .. fail
        .. " total=" .. #slots)

    -- Deferred GrabComponent unlock: trophy actors may not be spawned yet when
    -- SetupWithCollectibleEntry is called (async spawn chain). Wait 6s for the
    -- last actor to appear, then clear IsLocked on every GrabComponent so the
    -- grab system can reach the IsGrabDisabled() check (HOOK 0 handles that).
    ExecuteWithDelay(6000, function()
        local unlocked = 0
        local actors, gcClass
        local ok = pcall(function()
            -- Wall trophies are concrete Blueprint subclasses of this base.
            -- Exact-class lookup misses them and leaves every GrabComponent
            -- locked (the previous run reported 0 unlocked components).
            actors = FindAllOf("BP_Collectible_Trophy_Base_C", true)
            gcClass = FindClass("GrabComponent_C")
        end)
        if not ok or not actors then return end
        local actor_index = 1
        local function unlock_next()
            if _G._MAXALL_GEN ~= MY_GEN then return end
            local actor = actors[actor_index]
            if not actor then
                state.trophy_actors_spawned = unlocked
                Log(TAG .. ": GrabComponent unlock: " .. unlocked .. " trophy grab components unlocked")
                return
            end
            actor_index = actor_index + 1
            -- One actor per game-thread turn keeps reflection and component
            -- writes from producing a multi-second stall on the hub wall.
            pcall(function()
                pcall(function()
                    if not is_live(actor) then return end
                    if gcClass then
                        local comps = actor:Call("K2_GetComponentsByClass", gcClass)
                        if comps then
                            for _, gc in ipairs(comps) do
                                pcall(function()
                                    gc:Set("IsLocked", false)
                                    unlocked = unlocked + 1
                                end)
                            end
                        end
                    else
                        -- Fallback: set IsPhysicsEnabled on the actor itself
                        pcall(function() actor:Set("IsPhysicsEnabled", false) end)
                    end
                end)
            end)
            ExecuteWithDelay(16, unlock_next)
        end
        unlock_next()
    end)

    return dataSwapped + respawned
end

-- ============================================================================
-- TROPHY ACTOR VERIFY — count spawned physical trophy actors
-- ============================================================================
local function count_trophy_actors()
    local actors = nil
    pcall(function() actors = FindAllOf("BP_Collectible_Trophy_Base_C") end)
    return actors and #actors or 0
end

-- ============================================================================
-- BACKGROUND TROPHY SWEEP — Lightweight data-only entry swap
-- Runs every 2s after initial trophy fix. Scans all 30 wall slots and silently
-- re-swaps any entries the game reverted to holo. DATA ONLY — never touches
-- actors (no DestroyPreviousCollectible, no SetupWithCollectibleEntry).
-- The binary patch handles IsHologram, so even if the actor class is "Holo",
-- it won't get hologram treatment. The physical actors from initial spawn stay.
-- ============================================================================
local trophySweepStarted = false
local trophyWatchdogStarted = false

local perf = {
    sweep_runs = 0,
    sweep_ms_total = 0,
    sweep_ms_max = 0,
    watchdog_runs = 0,
    watchdog_ms_total = 0,
    watchdog_ms_max = 0,
}

local _play_table_cache, _play_table_retry_after = nil, 0
local function in_table_gameplay()
    local pt = _play_table_cache
    if not pt or not is_live(pt) then
        pt = nil
        if os.time() >= _play_table_retry_after then
            pcall(function() pt = FindFirstOf("GFO_PlayTable_C") end)
            _play_table_cache = pt
            _play_table_retry_after = os.time() + 5
        end
    end
    if not pt or not is_live(pt) then return false end

    local paused = false
    pcall(function() paused = pt:Call("IsPaused") end)

    local tr = nil
    pcall(function() tr = pt:Get("m_tableReference") end)
    if tr and is_live(tr) then
        local running = false
        pcall(function() running = tr:Call("IsTableGameRunning") end)
        if running == true and not paused then return true end
    end

    return false
end

local function start_trophy_sweep()
    if trophySweepStarted then return end
    trophySweepStarted = true
    Log(TAG .. ": Starting incremental trophy sweep (data-only, hub-only)")

    local sweep_wall, sweep_cursor, sweep_retry_after = nil, 1, 0
    local clean_slots = 0
    LoopAsync(500, function()
        if _G._MAXALL_GEN ~= MY_GEN then trophySweepStarted = false; return true end
        local t0 = os.clock()
        if not trophyMapReady then return false end  -- keep waiting

        local fixed, inspected_slots = 0, 0
        pcall(function()
            local tw = sweep_wall
            if not tw or not is_live(tw) then
                if os.time() < sweep_retry_after then return end
                tw = FindFirstOf("BP_Hub_TrophyWall_C_C")
                sweep_wall = tw
                sweep_cursor = 1
                clean_slots = 0
                sweep_retry_after = os.time() + 5
            end
            if not tw then return end  -- not in hub, skip
            local slots = tw:Get("TrophySlots")
            if not slots then return end

            local slot_count = #slots
            if slot_count == 0 then return end
            for _ = 1, math.min(5, slot_count) do
                inspected_slots = inspected_slots + 1
                local i = sweep_cursor
                if i > slot_count then i = 1 end
                sweep_cursor = (i % slot_count) + 1
                pcall(function()
                    local slot = slots[i]
                    if not slot or not is_live(slot) then return end

                    -- Check AC_CollectibleSlot_C entry
                    local csr = slot:Get("CollectibleSlotRoot")
                    if not csr then return end
                    local entry = csr:Get("m_slotEntry")
                    if not entry or not is_live(entry) then return end
                    local entryName = entry:GetName()
                    local physEntry = holoToPhysical[entryName]
                    if not physEntry then return end  -- not a holo entry, skip

                    -- DATA ONLY: swap entry references on this slot's CSR
                    pcall(function() csr:Set("m_slotEntry", physEntry) end)
                    fixed = fixed + 1
                end)
            end
        end)

        local dt = (os.clock() - t0) * 1000.0
        perf.sweep_runs = perf.sweep_runs + 1
        perf.sweep_ms_total = perf.sweep_ms_total + dt
        if dt > perf.sweep_ms_max then perf.sweep_ms_max = dt end
        if dt > 100 then Log(TAG .. ": slow trophy sweep " .. string.format("%.2f", dt) .. "ms") end

        if fixed > 0 then
            clean_slots = 0
            state.trophy_sweep_fixes = state.trophy_sweep_fixes + fixed
            Log(TAG .. ": Trophy sweep fixed=" .. fixed .. " dt_ms=" .. string.format("%.2f", dt))
        else
            clean_slots = clean_slots + inspected_slots
        end
        if not sweep_wall and sweep_retry_after > 0 then
            trophySweepStarted = false
            return true
        end
        local slots = nil
        pcall(function() if sweep_wall and is_live(sweep_wall) then slots = sweep_wall:Get("TrophySlots") end end)
        if slots and #slots > 0 and clean_slots >= #slots then
            trophySweepStarted = false
            Log(TAG .. ": Trophy sweep complete; waiting for wall/grab event")
            return true
        end
        return false
    end)
end

-- ============================================================================
-- TROPHY WATCHDOG — visibility/collision self-heal (every 1s)
-- Fixes cases where grabbed trophies come back holo/hidden/invisible.
-- Keeps slots visible, restores physical entries, and re-enables collision.
-- ============================================================================
-- Cap the EXPENSIVE actor respawns per tick so a full-wall respawn storm can't
-- stall the main thread (was up to ~700ms). Leftover broken slots heal on the next
-- ticks — a few seconds to clear a backlog, then it settles to cheap checks.
local MAX_RESPAWN_PER_TICK = 1
local RESPAWN_SETTLE_SECONDS = 8

-- Cached trophy wall — FindFirstOf walks the whole 43k+ GUObjectArray; the
-- watchdog called it EVERY tick (every 350ms in the hub). The wall is a long-lived
-- hub actor, so cache it and only re-scan when the cached one dies.
local function get_trophy_wall()
    if _tw_cache and is_live(_tw_cache) then return _tw_cache end
    _tw_cache = nil
    if os.time() < _tw_retry_after then return nil end
    pcall(function() local w = FindFirstOf("BP_Hub_TrophyWall_C_C"); if w and is_live(w) then _tw_cache = w end end)
    _tw_retry_after = os.time() + 5
    return _tw_cache
end

-- Per-slot "already healed" set (keyed by slot-component identity). A healed slot
-- has a physical, visible, collidable actor — and it CANNOT regress: HOOK 3/4 block
-- the game from re-holo-ing a trophy slot and IsHologram is patched false. So once
-- healed we do only a cheap actor-validity re-check and SKIP the ~6 ProcessEvent
-- Call()s/writes per slot. That turns the steady watchdog from ~17ms/tick (a dropped
-- frame every 350ms) into a light validity sweep. Cleared on reload (fresh table).
local _slot_healed = {}
local _slot_respawn_retry_after = {}
local _watchdog_slot_cursor = 1
local WATCHDOG_SLOTS_PER_TICK = 3
local watchdog_clean_slots = 0
local watchdog_last_respawn_at = 0

local function heal_trophy_visibility_once()
    if not trophyMapReady then return 0, 0 end

    local healed = 0
    local respawn = 0
    local inspected_slots = 0
    local total_slots = 0
    local timing = {wall = 0, slots = 0, held = 0, body = 0}
    pcall(function()
        local t = os.clock()
        local tw = get_trophy_wall()
        timing.wall = (os.clock() - t) * 1000
        if not tw then return end
        t = os.clock()
        local slots = tw:Get("TrophySlots")
        timing.slots = (os.clock() - t) * 1000
        if not slots then return end

        local slot_count = #slots
        total_slots = slot_count
        if slot_count == 0 then return end
        for _ = 1, math.min(WATCHDOG_SLOTS_PER_TICK, slot_count) do
            inspected_slots = inspected_slots + 1
            local i = _watchdog_slot_cursor
            if i > slot_count then i = 1 end
            _watchdog_slot_cursor = (i % slot_count) + 1
            local slot_started = os.clock()
            pcall(function()
                local slot = slots[i]
                if not slot or not is_live(slot) then return end

                local csr = slot:Get("CollectibleSlotRoot")
                if not csr then return end
                -- The grab hooks already record held slots. Polling every
                -- GrabComponent here cost 136ms in one watchdog tick.
                if _taken_trophy_slots[csr:ToHex()] then return end

                -- Fast path: a slot healed on a previous tick stays healed as long
                -- as its physical actor is still alive — skip all the re-apply work.
                local hkey = csr:ToHex()
                if _slot_healed[hkey] then
                    local sa0 = nil
                    pcall(function() sa0 = csr:Get("SpawnedActor") end)
                    if sa0 and is_live(sa0) then
                        healed = healed + 1
                        return
                    end
                    _slot_healed[hkey] = nil   -- actor gone → re-heal below
                end

                -- Keep entry physical (never holo)
                local entry = csr:Get("m_slotEntry")
                if entry and is_live(entry) then
                    local en = entry:GetName()
                    local phys = holoToPhysical[en]
                    if phys then
                        pcall(function() csr:Set("m_slotEntry", phys) end)
                        entry = phys
                    end
                end

                -- Validate spawned actor
                local sa = nil
                pcall(function() sa = csr:Get("SpawnedActor") end)
                if sa and _held_trophy_actors[sa:ToHex()] then return end
                if not sa or not is_live(sa) then
                    -- Rebuild the wall UI only when its actor is actually gone.
                    pcall(function() slot:Call("ShowSlot") end)
                    -- SetupWithCollectibleEntry spawns asynchronously. Wait for it
                    -- before retrying, or each watchdog tick starts another spawn.
                    if entry and is_live(entry) and respawn < MAX_RESPAWN_PER_TICK
                        and os.time() >= (_slot_respawn_retry_after[hkey] or 0) then
                        pcall(function() csr:Call("SetupWithCollectibleEntry", entry) end)
                        _slot_respawn_retry_after[hkey] = os.time() + RESPAWN_SETTLE_SECONDS
                        respawn = respawn + 1
                    end
                    return
                end

                -- If holo actor slipped through, force respawn with physical entry
                local cls = ""
                pcall(function() cls = sa:GetClass():GetName() end)
                if cls ~= "" and cls:match("Holo") and entry and is_live(entry) then
                    pcall(function() slot:Call("ShowSlot") end)
                    if respawn < MAX_RESPAWN_PER_TICK
                        and os.time() >= (_slot_respawn_retry_after[hkey] or 0) then
                        pcall(function() csr:Call("DestroyPreviousCollectible") end)
                        pcall(function() csr:Call("SetupWithCollectibleEntry", entry) end)
                        _slot_respawn_retry_after[hkey] = os.time() + RESPAWN_SETTLE_SECONDS
                        respawn = respawn + 1
                    end
                    return
                end

                -- A settled physical actor needs no repeated native setters.
                pcall(function()
                    if sa:Get("bHidden") == true then
                        sa:Call("SetActorHiddenInGame", false)
                        sa:Set("bHidden", false)
                    end
                end)
                pcall(function()
                    if sa:Call("GetActorEnableCollision") == false then
                        sa:Call("SetActorEnableCollision", true)
                    end
                end)

                pcall(function()
                    local gc = sa:Get("GrabComponent")
                    if gc and gc:Get("IsLocked") == true then
                        gc:Set("IsLocked", false)
                    end
                end)

                -- Physical, visible, collidable → mark healed so subsequent ticks
                -- skip the re-apply (only a cheap SpawnedActor validity check).
                _slot_healed[hkey] = true
                _slot_respawn_retry_after[hkey] = nil
                healed = healed + 1
            end)
            timing.body = timing.body + (os.clock() - slot_started) * 1000
        end
    end)

    return healed, respawn, timing, inspected_slots, total_slots
end

-- The Blueprint schedules destruction after a wall item is grabbed. Keep the
-- taken trophy alive; the slot can repopulate once it has been released.
for _, fn in ipairs({"DelayedDestroyPreviousActor", "HandleDelayedDestroyTimeout", "RemovePreviousCollectible", "DestroyPreviousCollectible"}) do
    pcall(function()
        RegisterPreHook("AC_CollectibleSlot_C:" .. fn, function(self)
            if slot_has_held_trophy(self) then
                Log(TAG .. ": kept taken trophy alive during " .. fn)
                return "BLOCK"
            end
        end)
    end)
end

-- ADAPTIVE watchdog: when there's a respawn backlog (e.g. just entered the hub and
-- the game spawned holo actors), tick FAST with a small per-tick budget so the wall
-- heals to physical in a few seconds WITHOUT the old ~700ms full-storm freeze. Once
-- healed (no respawns needed), drop to a slow maintenance tick so it costs ~nothing
-- and never causes a walking-in-the-hub spike. Self-reschedules via ExecuteWithDelay
-- so the interval can change between ticks (LoopAsync can't).
local WD_FAST_MS = 1000    -- one async respawn per tick while healing a backlog
local WD_SLOW_MS = 500     -- three slots per tick; full wall checked in about 5s
local function watchdog_tick()
    if _G._MAXALL_GEN ~= MY_GEN then trophyWatchdogStarted = false; return end
    local nextMs = WD_SLOW_MS
    -- A cached wall is safe to inspect even while a table is active. Calling
    -- FindFirstOf(GFO_PlayTable) to decide whether to skip cost 350+ ms every
    -- five seconds in the hub; the bounded wall work costs only a few ms.
    local t0 = os.clock()
    local healed, respawn, timing, inspected, total = heal_trophy_visibility_once()
    local dt = (os.clock() - t0) * 1000.0
    perf.watchdog_runs = perf.watchdog_runs + 1
    perf.watchdog_ms_total = perf.watchdog_ms_total + dt
    if dt > perf.watchdog_ms_max then perf.watchdog_ms_max = dt end
    if dt > 50 then
        Log(TAG .. string.format(": watchdog %.2fms wall=%.2f slots=%.2f held=%.2f body=%.2f",
            dt, timing.wall, timing.slots, timing.held, timing.body))
    end
    if respawn >= MAX_RESPAWN_PER_TICK then
        watchdog_clean_slots = 0
        watchdog_last_respawn_at = os.time()
        nextMs = WD_FAST_MS
        Log(TAG .. ": Trophy heal burst respawned=" .. respawn .. " dt_ms=" .. string.format("%.2f", dt))
    else
        watchdog_clean_slots = watchdog_clean_slots + inspected
    end
    if total > 0 and watchdog_clean_slots >= total then
        trophyWatchdogStarted = false
        watchdog_clean_slots = 0
        local remaining = RESPAWN_SETTLE_SECONDS + 1 - (os.time() - watchdog_last_respawn_at)
        if watchdog_last_respawn_at > 0 and remaining > 0 and request_trophy_maintenance then
            request_trophy_maintenance(remaining * 1000)
        end
        Log(TAG .. ": Trophy wall settled; waiting for wall/grab event")
        return
    end
    ExecuteWithDelay(nextMs, watchdog_tick)
end

local function start_trophy_watchdog()
    if trophyWatchdogStarted then return end
    trophyWatchdogStarted = true
    watchdog_clean_slots = 0
    Log(TAG .. ": Starting trophy watchdog (adaptive: fast-heal backlog, slow maintenance)")
    ExecuteWithDelay(WD_SLOW_MS, watchdog_tick)
end

local trophy_maintenance_pending = false
request_trophy_maintenance = function(delay_ms)
    if trophy_maintenance_pending then return end
    trophy_maintenance_pending = true
    ExecuteWithDelay(delay_ms or 1500, function()
        trophy_maintenance_pending = false
        if _G._MAXALL_GEN ~= MY_GEN or not trophyMapReady then return end
        start_trophy_sweep()
        start_trophy_watchdog()
    end)
end

-- ============================================================================
-- HOOKS — Registered IMMEDIATELY at load time
-- ============================================================================

-- HOOK 1: IsHologramByCollectibleEntry → always false (ProcessEvent level)
-- Prevents game from applying hologram visual effects to any trophy.
pcall(function()
    RegisterPreHook(
        "/Script/PFXVRQuest.PFXAchievementsManager:IsHologramByCollectibleEntry",
        function(self, funcPtr, parms)
            if SetHookReturnBool(funcPtr, parms, false) then return "BLOCK" end
        end
    )
    state.holo_hook = true
    Log(TAG .. ": Hook: IsHologramByCollectibleEntry → false (ProcessEvent)")
end)

local function verified_native_entry(addr)
    if not addr or addr == 0 then return false end
    local ok, insn = pcall(function() return MemReadU32(addr) end)
    if not ok or type(insn) ~= "number" then return false end
    -- Only patch a recognizable AArch64 function entry. Profile RVAs from an
    -- older game build now point into unrelated functions.
    return (insn & 0xFFC003FF) == 0xD10003FF -- sub sp, sp, #imm
        or (insn & 0xFFC07FFF) == 0xA9807BFD -- stp x29,x30,[sp,#-imm]!
        or insn == 0xD503233F                -- paciasp
end

-- Follow the live UFunction's exec thunk to its bool implementation. The
-- thunk stores the callee's low return bit into the reflected ReturnValue;
-- this identifies the call without relying on a libUnreal RVA from an old APK.
pcall(function()
    local func = StaticFindObject(
        "/Script/PinballFX_VR.PFXAchievementsManager.IsHologramByCollectibleEntry")
    if not func or not UFunctionMethods or not UFunctionMethods.GetNativeFunc then
        Log(TAG .. ": native hologram implementation pending (UFunction unavailable)")
        return
    end
    local thunk = PtrToInt(UFunctionMethods.GetNativeFunc(func))
    local base = (_G.PFXCore and _G.PFXCore.base and _G.PFXCore.base()) or 0
    if type(thunk) ~= "number" or thunk < base or base < 0x1000 then return end
    local target, matches = nil, 0
    for off = 0, 0x100, 4 do
        local call = MemReadU32(thunk + off)
        if (call & 0xFC000000) == 0x94000000
            and MemReadU32(thunk + off + 4) == 0x12000008
            and MemReadU32(thunk + off + 8) == 0x39000268 then
            local imm = call & 0x03FFFFFF
            if imm >= 0x02000000 then imm = imm - 0x04000000 end
            local candidate = thunk + off + imm * 4
            if candidate >= base and candidate < base + 0x8000000
                and verified_native_entry(candidate) then
                target, matches = candidate, matches + 1
            end
        end
    end
    if matches ~= 1 then
        Log(TAG .. ": native hologram implementation unresolved (validated candidates=" .. matches .. ")")
        return
    end
    state.holo_native_hook = RegisterNativeHookAt(IntToPtr(target),
        "PFX_IsHologramByCollectibleEntry_native", nil,
        function() return false end, "pp")
    Log(TAG .. string.format(": native hologram return hook=%s at +0x%X",
        tostring(state.holo_native_hook), target - base))
end)

-- PATCH 2: BINARY PATCH IsAchievementUnlocked → always return true
pcall(function()
    -- IDA: the native implementation reads the manager's local TMap and
    -- returns its unlocked byte. Blueprint callers may go through the
    -- ProcessEvent hook below, but native C++ callers reach this function
    -- directly. Preserve the original map read and override only its return.
    -- Located by PFX_0_Core's "maxall_achi" shape signature (update-proof).
    local core = _G.PFXCore
    local addr = (core and core.addr) and core.addr("maxall_achi") or 0
    if addr ~= 0 and MemReadU32(addr) == 0xB9407008
        and MemReadU32(addr + 4) == 0xB9409C09 then
        local hooked = RegisterNativeHookAt(IntToPtr(addr),
            "PFX_IsAchievementUnlocked_local", nil,
            function() return true end, "pi")
        Log(TAG .. ": native local achievement read → unlocked: " .. tostring(hooked))
    else
        Log(TAG .. ": native local achievement read skipped (build signature changed)")
    end
end)

-- HOOK 2: IsAchievementUnlocked → always true
-- FPFXAchievementId is one byte in this game's generated SDK. The bool return
-- follows it at offset 1; writing farther into the param frame corrupts memory.
pcall(function()
    RegisterPreHook(
        "/Script/PFXVRQuest.PFXAchievementsManager:IsAchievementUnlocked",
        function(self, funcPtr, parms)
            if SetHookReturnBool(funcPtr, parms, true) then return "BLOCK" end
        end
    )
    state.achi_hook = true
    Log(TAG .. ": Hook: IsAchievementUnlocked → true (reflected return offset)")
end)

pcall(function()
    RegisterPreHook("BP_Collectible_Trophy_Base_C:IsGrabDisabled", function(self, funcPtr, parms)
        if SetHookReturnBool(funcPtr, parms, false) then return "BLOCK" end
    end)
    Log(TAG .. ": Hook: trophy IsGrabDisabled → false (reflected return offset)")
end)

-- HOOK 3: RestoreSlotEntryFromProfile → PRE-hook BLOCK for trophy slots
-- The game's native implementation reads the holo entry from save profile and
-- calls ChangeSlotEntry internally, which DESTROYS the physical actor and
-- respawns with the holo entry. Our POST-hook was too late to prevent this.
-- FIX: PRE-hook BLOCK prevents the native code from ever running on trophy
-- slots. Our initial fix already set up physical entries + actors.
pcall(function()
    RegisterPreHook(
        "/Script/PFXVRQuest.PFXCollectibleSlotComponent:RestoreSlotEntryFromProfile",
        function(self, funcPtr, parms)
            if is_trophy_slot(self) then
                state.trophy_hook_swaps = state.trophy_hook_swaps + 1
                return "BLOCK"
            end
        end
    )
    state.restore_hook = true
    Log(TAG .. ": Hook: RestoreSlotEntryFromProfile → BLOCK for trophy slots")
end)

-- HOOK 4: ChangeSlotEntry → PRE-hook BLOCK for trophy slots
-- Same reasoning as Hook 3. The native ChangeSlotEntry destroys the old actor
-- and spawns a new one based on the entry. If the game passes a holo entry,
-- it would spawn a holo actor. BLOCK prevents this entirely for trophy slots.
pcall(function()
    RegisterPreHook(
        "/Script/PFXVRQuest.PFXCollectibleSlotComponent:ChangeSlotEntry",
        function(self, funcPtr, parms)
            if is_trophy_slot(self) then
                state.trophy_hook_swaps = state.trophy_hook_swaps + 1
                return "BLOCK"
            end
        end
    )
    state.change_hook = true
    Log(TAG .. ": Hook: ChangeSlotEntry → BLOCK for trophy slots")
end)

-- HOOKS 5, 5b, 6, 7 REMOVED in v25:
-- With both binary patches active (IsHologram→false, IsAchievementUnlocked→true),
-- RemoveIfTrophyIsHologram, RestoreIfTrophyIsHologram, FindAndSetUnusedTrophy,
-- and HandleOnSlotEntryChanged are SAFE to run — they will all see IsHologram=false
-- and never hide or replace physical trophy actors.
-- Blocking them was preventing normal slot state updates on grab/place.

-- ============================================================================
-- PHASE 1: UNLOCK ALL COLLECTIBLE ENTRIES
-- ============================================================================
local save_profile
local _all_entry_objects_cache = nil
local _entry_scan_waiters = nil
local function all_entry_objects_async(done)
    if _all_entry_objects_cache then done(_all_entry_objects_cache); return end
    if _entry_scan_waiters then
        _entry_scan_waiters[#_entry_scan_waiters + 1] = done
        return
    end
    _entry_scan_waiters = { done }
    local entries, cursor = {}, 0
    local function finish()
        local trophies = {}
        local index = 1
        local function classify()
            if _G._MAXALL_GEN ~= MY_GEN then return end
            for _ = 1, 24 do
                if index > #entries then break end
                local entry = entries[index]
                pcall(function()
                    if entry:GetClass():GetName() == "PFXCollectibleEntry_Trophie" then
                        trophies[#trophies + 1] = entry
                    end
                end)
                index = index + 1
            end
            if index <= #entries then ExecuteWithDelay(16, classify); return end
            if #entries > 0 then _all_entry_objects_cache = entries end
            _trophy_entry_cache = trophies
            Log(TAG .. ": collectible cache: " .. #entries .. " entries across all subclasses")
            local waiters = _entry_scan_waiters
            _entry_scan_waiters = nil
            for _, callback in ipairs(waiters or {}) do pcall(callback, entries) end
        end
        ExecuteWithDelay(16, classify)
    end
    local function step()
        if _G._MAXALL_GEN ~= MY_GEN then return end
        if FindAllOfSlice then
            local part = FindAllOfSlice("PFXCollectibleEntry", cursor, 512, true)
            for _, entry in ipairs(part.items or {}) do entries[#entries + 1] = entry end
            cursor = part.next
            if part.done then finish() else ExecuteWithDelay(16, step) end
        else
            entries = FindAllOf("PFXCollectibleEntry", true) or {}
            finish()
        end
    end
    ExecuteWithDelay(16, step)
end
local function unlock_all_entries()
    local cm = find_live("BP_CollectiblesManager_C", "PFXCollectiblesManager")
    local ok_count, fail_count, cm_count = 0, 0, 0
    local changed_count, already_count = 0, 0
    local entries, entryIndex = nil, 1
    local function tick()
        if _G._MAXALL_GEN ~= MY_GEN then return end
        if not entries then
            all_entry_objects_async(function(found)
                -- Hub statues are visible immediately after load. Process
                -- them first so their inventory rows do not spend the entire
                -- catalog pass showing locks.
                local statues, others = {}, {}
                for _, candidate in ipairs(found) do
                    local is_statue = false
                    pcall(function()
                        is_statue = candidate:GetClass():GetName() == "PFXCollectibleEntry_Statue"
                    end)
                    local target = is_statue and statues or others
                    target[#target + 1] = candidate
                end
                for _, candidate in ipairs(others) do statues[#statues + 1] = candidate end
                entries = statues
                state.entries_total = #found
                ExecuteWithDelay(16, tick)
            end)
            return
        end
        if entryIndex > #entries then
            state.entries_unlocked = ok_count
            state.entries_unlock_fail = fail_count
            state.entries_cm_unlock = cm_count
            state.entries_scanned = #entries
            state.entries_done = true
            Log(TAG .. ": Entries: " .. ok_count .. " unlocked (" .. changed_count .. " changed, " .. already_count .. " already), " .. fail_count .. " fail, " .. cm_count .. " CM")
            pcall(save_profile)
            return
        end
        -- Only mutate entries that are still locked. ProcessEvent setters can
        -- take several milliseconds; most entries need no write on later runs.
        local entry = entries[entryIndex]
        local changed = false
        if entry then
            if is_live(entry) then
                local ud = nil
                pcall(function() ud = entry:Get("UnlockData") end)
                if ud then
                    local unlocked = false
                    local checked = pcall(function() unlocked = entry:Call("IsUnlocked") == true end)
                    if checked and not unlocked then
                        local ok = pcall(function() entry:Call("SetUnlocked", true) end)
                        if ok then changed = true; changed_count = changed_count + 1; save_dirty = true else fail_count = fail_count + 1 end
                    elseif checked and unlocked then
                        already_count = already_count + 1
                    elseif not checked then
                        fail_count = fail_count + 1
                    end
                    if checked and unlocked or changed then ok_count = ok_count + 1 end
                else
                    fail_count = fail_count + 1
                end
                if cm then cm_count = cm_count + 1 end
            end
            entryIndex = entryIndex + 1
            if (entryIndex - 1) % 50 == 0 then
                state.entries_scanned = entryIndex - 1
                Log(TAG .. ": Entries checkpoint " .. (entryIndex - 1) .. "/" .. #entries)
            end
        end
        -- One entry per tick keeps work bounded without leaving customization
        -- locked for several minutes after the hub becomes playable.
        ExecuteWithDelay(50, tick)
    end
    ExecuteWithDelay(250, tick)
end

-- ============================================================================
-- PHASE 2: MAX PERKS
-- ============================================================================
local function max_perks()
    local pm = find_live("BP_PerkManager_C", "PFXPerkManager")
    if not pm then add_error("PerkManager NOT FOUND"); return end

    -- Read each current level first. The native all-at-once cheat rewrites
    -- already-maxed perks and produces a large startup spike.
    local cheat_ok = false
    -- Manual loop — perkType 0-8 (type 0 was previously missed!)
    local table_ids = {}
    local pres = _G.PFX_Preservation
    if pres and pres.get_tables then
        local ok, tables = pcall(pres.get_tables)
        if ok and tables then
            local seen = {}
            for _, entry in ipairs(tables) do
                local id = tonumber(entry.pitId)
                if id and id > 0 and not seen[id] then
                    seen[id] = true
                    table_ids[#table_ids + 1] = id
                end
            end
            table.sort(table_ids)
        end
    end
    if #table_ids == 0 then table_ids = TABLE_IDS() end
    local table_index, perk_type = 1, 0
    local ok_count, fail_count = 0, 0
    local function step()
        if _G._MAXALL_GEN ~= MY_GEN then return end
        if not is_live(pm) then
            add_error("PerkManager lost while applying perks")
            return
        end
        -- Four native calls per tick keep the original 0..8 coverage while
        -- avoiding the measured ~770 ms single-frame stall.
        for _ = 1, 4 do
            if table_index > #table_ids then break end
            local table_id = table_ids[table_index]
            local current_type = perk_type
            local read_ok, level = pcall(function()
                return pm:Call("GetPerkLevelOnTable", table_id, current_type)
            end)
            if read_ok and type(level) == "number" and level >= 10 then
                ok_count = ok_count + 1
            elseif read_ok and type(level) == "number" then
                local ok = pcall(function()
                    pm:Call("SetPerkLevelOnTable", table_id, current_type, 10, true)
                end)
                if ok then ok_count = ok_count + 1; save_dirty = true
                else fail_count = fail_count + 1 end
            else
                fail_count = fail_count + 1
            end
            perk_type = perk_type + 1
            if perk_type > 8 then
                perk_type = 0
                table_index = table_index + 1
            end
        end
        state.perks, state.perks_fail = ok_count, fail_count
        if table_index <= #table_ids then
            ExecuteWithDelay(50, step)
        else
            pcall(save_profile)
            Log(TAG .. ": Perks: " .. ok_count .. " ok, " .. fail_count .. " fail (cheat=" .. tostring(cheat_ok) .. ")")
        end
    end
    ExecuteWithDelay(50, step)
end

-- ============================================================================
-- PHASE 3: SAVE DATA (masteries, table progress, achievements, championship)
-- ============================================================================
local function max_save_data()
    local sm = find_live("BP_SaveManager_C", "PFXSaveManager")
    if not sm then add_error("SaveManager NOT FOUND"); return end
    local profile = nil
    pcall(function() profile = sm:Get("m_profile") end)
    if not profile then add_error("m_profile nil"); return end

    -- Masteries → level 5
    pcall(function()
        local mmap = profile.MasteryProgress.MasteryProgress
        local count = 0
        mmap:ForEach(function(key, val)
            pcall(function()
                if (tonumber(val.Level) or 0) < 5 then
                    val.Level = 5
                    val.HitCountProgressToNext = 0
                    save_dirty = true
                end
                count = count + 1
            end)
        end)
        state.masteries = count
        Log(TAG .. ": Masteries: " .. count .. " → level 5")
    end)

    -- Table Progress → max XP + level
    pcall(function()
        local tmap = profile.TableProgress.TableProgressMap
        local count = 0
        -- Tables never played have no entry yet (seen: 150/151/152). The key is
        -- the int32 PitID, so TMap:Add can rebuild the engine hash exactly; it
        -- refuses (no write) if the hash cannot be confirmed on the map.
        local have = {}
        tmap:ForEach(function(key) have[tonumber(tostring(key))] = true end)
        local added, refused = 0, 0
        for _, id in ipairs(TABLE_IDS()) do
            if not have[id] then
                local ok, res = pcall(function()
                    return tmap:Add(id, {ReceivedTableProgressLevel = 7,
                                         ReceivedTableXp = 99999, SeenTableXp = 99999})
                end)
                if ok and res then added = added + 1; save_dirty = true
                else refused = refused + 1 end
            end
        end
        if added + refused > 0 then
            Log(TAG .. ": Table Progress: " .. added .. " missing tables added, " .. refused .. " refused")
        end
        tmap:ForEach(function(key, val)
            pcall(function()
                if (tonumber(val.ReceivedTableProgressLevel) or 0) < 7 then
                    val.ReceivedTableProgressLevel = 7; save_dirty = true
                end
                if (tonumber(val.ReceivedTableXp) or 0) < 99999 then
                    val.ReceivedTableXp = 99999; save_dirty = true
                end
                if (tonumber(val.SeenTableXp) or 0) < 99999 then
                    val.SeenTableXp = 99999; save_dirty = true
                end
                count = count + 1
            end)
        end)
        state.table_prog = count
        Log(TAG .. ": Table Progress: " .. count .. " maxed")
    end)

    -- Achievement Progress → unlocked + max progress
    pcall(function()
        local amap = profile.achievements.AchievementProgress
        local count = 0
        amap:ForEach(function(key, val)
            pcall(function()
                if val.m_IsUnlocked ~= true then
                    val.m_IsUnlocked = true; save_dirty = true
                end
                if (tonumber(val.m_AchievementProgress) or 0) < 9999 then
                    val.m_AchievementProgress = 9999; save_dirty = true
                end
                count = count + 1
            end)
        end)
        state.achievements_save = count
        Log(TAG .. ": Achievements (save): " .. count .. " unlocked")
    end)

    -- Championship save data — max existing league/match progress in save profile
    -- NOTE: This updates EXISTING entries via ForEach.
    -- Phase 6b re-confirms all entries and sets LastSeenLeagueMapLevel.
    pcall(function()
        local cp = profile.ChampionshipProgress
        pcall(function()
            if (tonumber(cp.LastSeenTotalTrophyGained) or 0) < 9999 then
                cp:CopyFrom({LastSeenTotalTrophyGained = 9999})
                save_dirty = true
            end
        end)

        local lmap = cp.LeagueProgress
        local leagueCount = 0
        local matchCount = 0
        lmap:ForEach(function(lKey, lVal)
            pcall(function()
                if (tonumber(lVal.LastSeenLeagueMapLevel) or 0) < 99 then
                    lVal.LastSeenLeagueMapLevel = 99; save_dirty = true
                end
                leagueCount = leagueCount + 1
                pcall(function()
                    local mmap = lVal.MatchProgress
                    mmap:ForEach(function(mKey, mVal)
                        pcall(function()
                            if (tonumber(mVal.progress) or 0) < 3 then
                                mVal.progress = 3; save_dirty = true
                            end
                            if (tonumber(mVal.Score) or 0) < 999999999 then
                                mVal.Score = 999999999; save_dirty = true
                            end
                            matchCount = matchCount + 1
                        end)
                    end)
                end)
            end)
        end)

        state.leagues = leagueCount
        state.match_progress_save = matchCount
        Log(TAG .. ": Championship save: " .. leagueCount .. " leagues, "
            .. matchCount .. " matches maxed (existing entries only)")
    end)
end

-- ============================================================================
-- PHASE 3b: MAX CHAMPIONSHIP BENEFITS
-- AddBenefit doesn't crash (confirmed working). 6 benefits × up to 99 each.
-- ============================================================================
local function max_benefits()
    Log(TAG .. ": Benefits: begin")
    local chm = find_live("BP_ChampionshipManager_C", "PFXChampionshipManager")
    if not chm then Log(TAG .. ": CHM not found for benefits"); return end
    local cd = nil
    pcall(function() cd = chm:Get("ChampionshipData") end)
    if not cd then Log(TAG .. ": No ChampionshipData for benefits"); return end
    local bl = nil
    pcall(function() bl = cd:Get("BenefitList") end)
    if not bl then Log(TAG .. ": No BenefitList"); return end

    local index, remaining, total_added = 1, nil, 0
    local selecting, selected, cleared = false, 0, false
    local function step()
        if _G._MAXALL_GEN ~= MY_GEN then return end
        -- ChampionshipData can be rebuilt while the profile loads. Never keep
        -- its array wrapper across delayed game-thread callbacks.
        if not is_live(chm) then return end
        local live_cd, live_bl
        local got_list = pcall(function()
            live_cd = chm:Get("ChampionshipData")
            if live_cd then live_bl = live_cd:Get("BenefitList") end
        end)
        if not got_list or not live_bl then return end
        local count = #live_bl

        if not selecting and index > count then
            if total_added == 0 then
                local selected_now = nil
                pcall(function() selected_now = chm:Call("GetSelectedBenefits") end)
                local selection_ok, complete = pcall(function()
                    return selected_now and #selected_now >= count
                end)
                if selection_ok and complete then
                    state.benefits_set = 0
                    Log(TAG .. ": Benefits already maxed and selected; no writes")
                    return
                end
            end
            selecting, index = true, 1
            Log(TAG .. ": Benefits: selecting " .. count .. " types")
        end
        if selecting then
            if not cleared then
                Log(TAG .. ": Benefits: clear selection")
                pcall(function() chm:Call("ClearSelectedBenefits") end)
                cleared = true
                ExecuteWithDelay(50, step)
                return
            end
            if index <= count then
                local benefit = live_bl[index]
                Log(TAG .. ": Benefits: select " .. index .. "/" .. count)
                if is_live(benefit) then
                    local ok = pcall(function() chm:Call("ForceSelectBenefit", benefit) end)
                    if ok then selected = selected + 1 end
                end
                index = index + 1
                ExecuteWithDelay(50, step)
                return
            end
            Log(TAG .. ": Benefits: finalize selection")
            pcall(function() chm:Call("FinalizeBenefitSelection") end)
            state.benefits_set = total_added
            pcall(save_profile)
            Log(TAG .. ": Benefits: " .. total_added .. " added, " .. selected .. " selected across " .. count .. " types")
            return
        end

        local benefit = live_bl[index]
        if not is_live(benefit) then
            index, remaining = index + 1, nil
        else
            if remaining == nil then
                local current = 0
                pcall(function() current = chm:Call("GetBenefitAmount", benefit) end)
                if type(current) ~= "number" then current = 0 end
                remaining = math.max(0, 99 - math.floor(current))
                Log(TAG .. ": Benefits: item " .. index .. "/" .. count .. " needs " .. remaining)
            end
            if remaining > 0 then
                local ok = pcall(function() chm:Call("AddBenefit", benefit, false) end)
                if ok then total_added = total_added + 1; save_dirty = true end
                remaining = remaining - 1
            else
                index, remaining = index + 1, nil
            end
        end
        ExecuteWithDelay(50, step)
    end
    ExecuteWithDelay(50, step)
end

-- ============================================================================
-- PHASE 4: CLEAR BRAND-NEW FLAGS
-- ============================================================================
local _brandnew_active, _brandnew_done = false, false
local function clear_brandnew()
    if _brandnew_active or _brandnew_done then return end
    _brandnew_active = true
    local bn_count, entries, entryIndex = 0, nil, 1
    local function tick()
        if _G._MAXALL_GEN ~= MY_GEN then return end
        if not entries then
            all_entry_objects_async(function(found) entries = found; ExecuteWithDelay(16, tick) end)
            return
        end
        if entryIndex > #entries then
            _brandnew_active, _brandnew_done = false, true
            state.brandnew_cleared = bn_count
            Log(TAG .. ": BrandNew cleared: " .. bn_count)
            pcall(save_profile)
            return
        end
        local entry = entries[entryIndex]
        local changed = false
        if entry then
            if is_live(entry) then
                -- Both assets must exist before the native setter dereferences them.
                local ud, cd = nil, nil
                pcall(function() ud = entry:Get("UnlockData") end)
                pcall(function() cd = entry:Get("CategoryData") end)
                if ud and cd then
                    local is_new = false
                    local checked = pcall(function() is_new = entry:Call("IsBrandNewUnlock") == true end)
                    if checked and is_new then
                        pcall(function() entry:Call("SetBrandNewUnlock", false); bn_count = bn_count + 1; changed = true; save_dirty = true end)
                    end
                end
            end
            entryIndex = entryIndex + 1
            if (entryIndex - 1) % 50 == 0 then
                Log(TAG .. ": BrandNew checkpoint " .. (entryIndex - 1) .. "/" .. #entries)
            end
        end
        ExecuteWithDelay(changed and 250 or 50, tick)
    end
    ExecuteWithDelay(250, tick)
end

-- ============================================================================
-- PHASE 5: MARK TROPHIES SEEN
-- ============================================================================
local function mark_trophies_seen()
    local am = find_live("BP_AchievementsManager_C", "PFXAchievementsManager")
    if not am then Log(TAG .. ": AchievementsManager not found"); return false end
    -- The 1.10 SDK has no PFXTrophyActor class or bHasBeenSeen field. Resolve
    -- the game's achievement ID from each collectible and use its native API.
    -- Live test: id 30 changed HasTrophyBeenSeen from false to true.
    local entries = _trophy_entry_cache or FindAllOf("PFXCollectibleEntry_Trophie") or {}
    local seen_ids, seen_count, changed, failed = {}, 0, 0, 0
    for _, entry in ipairs(entries) do
        if is_live(entry) then
            local ok, id = pcall(function()
                return am:Call("GetAchievementIdByCollectibleEntry", entry)
            end)
            if ok and type(id) == "number" and id >= 0 and not seen_ids[id] then
                seen_ids[id] = true
                local read_ok, already = pcall(function()
                    return am:Call("HasTrophyBeenSeen", id)
                end)
                if read_ok and already == true then
                    seen_count = seen_count + 1
                elseif read_ok then
                    local write_ok = pcall(function()
                        am:Call("SetTrophyBeenSeen", id, true)
                    end)
                    if write_ok then seen_count = seen_count + 1; changed = changed + 1; save_dirty = true
                    else failed = failed + 1 end
                else
                    failed = failed + 1
                end
            end
        end
    end
    state.trophy_seen = seen_count
    Log(TAG .. ": TrophySeen: " .. seen_count .. " achievement IDs (" .. changed
        .. " newly marked, " .. failed .. " failed)")
    if changed > 0 then pcall(save_profile) end
    return seen_count > 0
end

-- ============================================================================
-- PHASE 6: CHAMPIONSHIP SYNC
-- ============================================================================
local function sync_championship()
    local chm = find_live("BP_ChampionshipManager_C", "PFXChampionshipManager")
    if not chm then Log(TAG .. ": ChampionshipManager not found"); return false end
    pcall(function() chm:Call("SetLastSeenTotalTrophyGainedToCurrent") end)
    Log(TAG .. ": Championship synced")
    return true
end

-- ============================================================================
-- PHASE 6b: CHAMPIONSHIP BATCH — SetMatchProgress for EVERY match in every league
--
-- SDK: PFXChampionshipManager:SetMatchProgress(
--        iMatchID  GameplayTag {TagName=FName},
--        iProgress int32,
--        iScore    int64,
--        iHigherScoreBetter boolean,
--        iSaveProfile       boolean)
--
-- League hierarchy (from SDK):
--   ChampionshipData.LeagueList → PFXChampionshipLeague[]
--     league.ID           = GameplayTag (pass to SetLeagueLastSeenMapLevelToCurrent)
--     league.RoundList    = TMap<EPFXChampionshipRoundType, PFXChampionshipRound>
--       round.MatchList   = TArray<PFXChampionshipMatch>
--         match.ID        = GameplayTag (pass to SetMatchProgress)
-- ============================================================================
local function run_championship_batch()
    -- Direct TMap write approach — bypasses SetMatchProgress entirely.
    -- SetMatchProgress fires UI delegates that crash when called before
    -- all widgets are loaded. Writing directly to save data is safe.

    local chm = find_live("BP_ChampionshipManager_C", "PFXChampionshipManager")
    if not chm then Log(TAG .. ": CHM not found for batch"); return end
    local cd = nil
    pcall(function() cd = chm:Get("ChampionshipData") end)
    if not cd then Log(TAG .. ": No ChampionshipData for batch"); return end
    local leagues = nil
    pcall(function() leagues = cd:Get("LeagueList") end)
    if not leagues or #leagues == 0 then Log(TAG .. ": No LeagueList for batch"); return end

    -- Get save data
    local sm = find_live("BP_SaveManager_C", "PFXSaveManager")
    if not sm then Log(TAG .. ": No SaveManager for batch"); return end
    local profile = nil
    pcall(function() profile = sm:Get("m_profile") end)
    if not profile then Log(TAG .. ": No profile for batch"); return end
    local cp = profile.ChampionshipProgress
    if not cp then Log(TAG .. ": No ChampionshipProgress for batch"); return end
    local leagueProgressMap = cp.LeagueProgress
    if not leagueProgressMap then Log(TAG .. ": No LeagueProgress TMap"); return end

    -- Pre-build: TagName string → LeagueProgress LuaUStruct
    -- TMap key is FGameplayTag (struct with FName TagName).
    -- lKey.TagName returns the FName as a plain Lua string via fname_to_string.
    local leagueProgressByTag = {}
    local savedMatchByTag = {}
    local lpCount = 0
    leagueProgressMap:ForEach(function(lKey, lVal)
        pcall(function()
            local tagName = lKey.TagName  -- string, e.g. "Championship.League.Pro"
            if tagName and tagName ~= "" then
                leagueProgressByTag[tagName] = lVal
                lpCount = lpCount + 1
            end
            local existing = lVal.MatchProgress
            if existing then existing:ForEach(function(mKey, _)
                local matchTag = mKey.TagName
                if matchTag then savedMatchByTag[matchTag] = true end
            end) end
        end)
    end)
    Log(TAG .. ": Batch: " .. lpCount .. " league save entries indexed")
    -- Read-only: confirm the loader reproduces the engine's gameplay-tag hash
    -- on the populated maps. This is what allows Add into a league whose
    -- MatchProgress is still empty; without it every Add is refused unchanged.
    local verified = 0
    pcall(function() if leagueProgressMap:VerifyHash() then verified = verified + 1 end end)
    leagueProgressMap:ForEach(function(_, lVal)
        pcall(function()
            local m = lVal.MatchProgress
            if m and m:Num() >= 4 and m:VerifyHash() then verified = verified + 1 end
        end)
    end)
    Log(TAG .. ": Batch: gameplay-tag hash confirmed on " .. verified .. " maps")

    local total_matches = 0
    local added_matches = 0
    local changed_matches = 0
    local fail_matches  = 0
    local no_lp_count   = 0  -- matches whose league had no save entry
    local add_unavailable = false

    for _, league in ipairs(leagues) do
        if not is_live(league) then goto next_league end

        -- Get league ID (FGameplayTag) for lookup and for SetLeagueLastSeenMapLevelToCurrent
        local leagueID = nil
        pcall(function() leagueID = league:Get("ID") end)

        -- Find the corresponding LeagueProgress entry in save data
        local lVal = nil
        if leagueID then
            pcall(function()
                local tagName = leagueID.TagName
                if tagName then lVal = leagueProgressByTag[tagName] end
            end)
        end
        if lVal then
            pcall(function()
                if (tonumber(lVal.LastSeenLeagueMapLevel) or 0) < 99 then
                    lVal.LastSeenLeagueMapLevel = 99
                    save_dirty = true
                end
            end)
        end

        -- Iterate all rounds → all matches
        local roundMap = nil
        pcall(function() roundMap = league:Get("RoundList") end)
        if not roundMap then goto next_league end

        roundMap:ForEach(function(_, round)
            if not is_live(round) then return end
            local matchList = nil
            pcall(function() matchList = round:Get("MatchList") end)
            if not matchList or #matchList == 0 then return end

            for _, match in ipairs(matchList) do
                if not is_live(match) then goto next_match end
                local matchID = nil
                pcall(function() matchID = match:Get("ID") end)
                if not matchID then goto next_match end
                total_matches = total_matches + 1

                -- Ask the game, not the tag text: tags such as MATCH_10..MATCH_18
                -- differ only in the FName number, so a string lookup treated 8
                -- matches per league as saved (Gearbox/WMS_Vol11 stuck at 30/54).
                local progress = nil
                pcall(function() progress = tonumber(chm:Call("GetMatchProgress", matchID).progress) end)
                if progress and progress >= 3 then
                    -- Complete. The final sweep below still maxes its score.
                else
                    -- Write the save map directly (SetMatchProgress fires UI code
                    -- that faults). The key is the match's own FGameplayTag bytes;
                    -- the loader refuses the Add unless it reproduces the engine's
                    -- bucket for every existing entry, so a refused Add leaves the
                    -- map untouched.
                    local mmap = nil
                    if lVal then pcall(function() mmap = lVal.MatchProgress end) end
                    local ok = false
                    if mmap then
                        ok = pcall(function()
                            ok = mmap:Add(matchID, { progress = 3, Score = 999999999 })
                        end) and ok
                    end
                    local after = nil
                    pcall(function() after = tonumber(chm:Call("GetMatchProgress", matchID).progress) end)
                    if ok and after and after >= 3 then
                        added_matches = added_matches + 1
                        save_dirty = true
                    else
                        if not mmap then no_lp_count = no_lp_count + 1 end
                        fail_matches = fail_matches + 1
                    end
                end
                ::next_match::
            end
        end)

        ::next_league::
    end

    -- Also sweep existing MatchProgress entries to guarantee max values
    -- (covers entries already in the TMap before our Add calls)
    leagueProgressMap:ForEach(function(_, lVal)
        pcall(function()
            if (tonumber(lVal.LastSeenLeagueMapLevel) or 0) < 99 then
                lVal.LastSeenLeagueMapLevel = 99; save_dirty = true
            end
            local mmap = lVal.MatchProgress
            if not mmap then return end
            mmap:ForEach(function(_, mVal)
                pcall(function()
                    local changed = false
                    if (tonumber(mVal.progress) or 0) < 3 then
                        mVal.progress = 3; changed = true
                    end
                    if (tonumber(mVal.Score) or 0) < 999999999 then
                        mVal.Score = 999999999; changed = true
                    end
                    if changed then changed_matches = changed_matches + 1; save_dirty = true end
                end)
            end)
        end)
    end)

    if save_dirty then
        pcall(function() chm:Call("SetLastSeenTotalTrophyGainedToCurrent") end)
    end

    state.champ_set   = added_matches
    state.champ_total = #leagues
    state.champ_attempted = true
    state.champ_done  = (fail_matches == 0 and no_lp_count == 0)
    Log(TAG .. ": Championship batch: " .. total_matches .. " matches found, "
        .. added_matches .. " added, " .. changed_matches .. " updated, " .. fail_matches .. " failed, "
        .. no_lp_count .. " no-save-entry, " .. #leagues .. " leagues")
end

-- ============================================================================
-- PHASE 6c: TABLE AWARDS
--   Each table has 3 awards. PFXTableProgressUtils:GetTableAwardProgressData
--   reports them; PFXCheatManager:PFXDebug_TableAwardUnlockAll (native exec)
--   unlocks all of them. The controller's CheatManager is created by
--   PFX_NativeCheats; until it exists this returns false and is retried.
-- ============================================================================
local award_attempts = 0
local function count_table_awards()
    local utils = GetCDO("PFXTableProgressUtils")
    if not utils then return nil end
    local total, unlocked = 0, 0
    for _, ti in ipairs(FindAllOf("PFXVRTableInfo") or {}) do
        if is_live(ti) then
            local ok, list = pcall(function() return utils:Call("GetTableAwardProgressData", ti) end)
            if ok and type(list) == "table" then
                for _, a in pairs(list) do
                    total = total + 1
                    if a.AwardUnlocked then unlocked = unlocked + 1 end
                end
            end
        end
    end
    return total, unlocked
end

function unlock_table_awards()
    local total, unlocked = count_table_awards()
    if not total or total == 0 then return false end
    if unlocked >= total then
        Log(TAG .. ": Table awards: " .. unlocked .. "/" .. total .. " already unlocked")
        return true
    end
    award_attempts = award_attempts + 1
    if award_attempts > 30 then
        add_error("Table awards: no CheatManager after 30 polls")
        return true
    end
    local cm = nil
    pcall(function()
        local pc = FindFirstOf("BP_PlayerController_C")
        if is_live(pc) then cm = pc:Get("CheatManager") end
    end)
    if not is_live(cm) then return false end
    local ok = pcall(function() cm:Call("PFXDebug_TableAwardUnlockAll") end)
    local _, after = count_table_awards()
    Log(TAG .. ": Table awards: " .. tostring(unlocked) .. " -> " .. tostring(after) .. "/" .. total
        .. (ok and "" or " (call failed)"))
    if ok and after and after > unlocked then save_dirty = true end
    return ok and after == total
end

-- ============================================================================
-- PHASE 7: SAVE PROFILE
-- ============================================================================
save_profile = function()
    if not save_dirty then
        state.saved = true
        return true
    end
    local pm = find_live("BP_PerkManager_C", "PFXPerkManager")
    if pm then
        local ok = pcall(function() pm:Call("SetPerkLevelOnTable", 91, 1, 10, false) end)
        if ok then
            save_dirty = false
            state.saved = true
            Log(TAG .. ": Profile saved via perk system")
            return true
        end
    end
    add_error("Could not save")
    return false
end

-- ============================================================================
-- MAIN: Run all phases
-- ============================================================================
local function run_maxall()
    V("run_maxall")
    if state.ran then return end
    state.ran = true
    Log(TAG .. ": ========== STARTING MaxAll v24 ==========")

    -- Keep each expensive phase on a separate game-thread tick. Running the
    -- entire sequence in this poll produced a measured 1.97 s frame stall.
    -- The trophy actors are not ready here. Phase B marks them after the wall
    -- stabilizes; scanning all UObject instances at both points cost ~1 second.
    local phases = {unlock_all_entries, max_perks, max_save_data,
                    build_trophy_map, save_profile}
    for i, phase in ipairs(phases) do
        ExecuteWithDelay((i - 1) * 500, function()
            if _G._MAXALL_GEN ~= MY_GEN then return end
            local t0 = os.clock()
            local ok, err = pcall(phase)
            Log(TAG .. ": Initial phase " .. i .. " took " .. string.format("%.2f", (os.clock() - t0) * 1000) .. "ms"
                .. (ok and "" or (" ERROR " .. tostring(err))))
        end)
    end
    -- max_benefits() intentionally NOT called here (Phase A).
    -- BP_ChampionshipManager_C sub-objects (BenefitList entries' data fields) are
    -- still loading at T≈24s. AddBenefit/GetBenefitAmount/ForceSelectBenefit all
    -- crash with fault_addr=0xffffff80000000 (dangling sub-object ptr).
    -- max_benefits() and sync_championship() are called in Phase B (T≈35-60s,
    -- after slots≥100 and TrophyWall loaded) when all assets are initialized.
    --
    -- clear_brandnew() intentionally NOT called here either (Phase A).
    -- PrimaryDataAsset sub-objects (CategoryData, UnlockData) are still loading.
    -- clear_brandnew() is called in Phase B.
    ExecuteWithDelay(#phases * 500, function()
      if _G._MAXALL_GEN ~= MY_GEN then return end
      Log(TAG .. ": ========== MaxAll v24 initial phases COMPLETE ==========")
      Log(TAG .. string.format(
        ": E=%d/%d CM=%d P=%d M=%d T=%d A=%d BN=%d TS=%d L=%d MPS=%d BEN=%d S=%s",
        state.entries_unlocked, state.entries_unlocked + state.entries_unlock_fail,
        state.entries_cm_unlock,
        state.perks, state.masteries, state.table_prog,
        state.achievements_save, state.brandnew_cleared,
        state.trophy_seen, state.leagues, state.match_progress_save,
        state.benefits_set,
        tostring(state.saved)
      ))
    end)
end

-- ============================================================================
-- INIT: LoopAsync poll — multi-phase approach:
--   Phase A: Run MaxAll when game ready (perks, entries, save data)
--   Phase B: Wait for RegisteredSlots >= 100 → trophy fix + actor spawn
--   Phase C: Verify trophy actors spawned (with retry)
--   Phase D: Championship batch (10 matches per cycle)
-- ============================================================================
local MAX_POLLS = 90
local initDone = false
local trophyDataDone = false
local previousSlotCount = -1
local stableSlotPolls = 0
local initialReadyPolls = 0
local trophyVerifyRetries = 0
local trophyVerifyDone = false
local allDone = false
local pollCount = 0
local main_poll_handle = nil
local first_reflection_at = os.time() + 20
local next_wall_probe_at = 0

main_poll_handle = LoopAsync(5000, function()
    if _G._MAXALL_GEN ~= MY_GEN then return true end
    -- Startup races native UObject construction for roughly the first 15 s
    -- after mods load. Do no reflected reads until the hub has settled.
    if os.time() < first_reflection_at then return false end
    -- The TrophyWall does not exist while a table is active. Avoid walking the
    -- slot registry every five seconds until the hub constructs it again.
    if not initDone and not _hub_wall_cache and os.time() < next_wall_probe_at then
        return false
    end
    if pollCount < 10 or (pollCount % 6 == 0) then
        Log(TAG .. ": DIAG: LoopAsync tick #" .. pollCount .. " — initDone=" .. tostring(initDone) .. " allDone=" .. tostring(allDone))
    end
    pollCount = pollCount + 1

    if allDone then
        if main_poll_handle then pcall(function() CancelDelayedAction(main_poll_handle) end) end
        return false
    end

    -- Poll limit only applies to initial wait phases (A + B + C), not championship batch
    if pollCount > MAX_POLLS and not trophyVerifyDone then
        Log(TAG .. ": GAVE UP after " .. MAX_POLLS .. " polls")
        if main_poll_handle then pcall(function() CancelDelayedAction(main_poll_handle) end) end
        return false
    end

    -- Phase A: Run MaxAll once when game is ready
    if not initDone then
        -- The save profile is still being assembled during the first hub
        -- frames. Probe the wall and slot registry before dereferencing it.
        local tw = nil
        pcall(function() tw = find_hub_wall() end)
        local wallCount = 0
        if tw and is_live(tw) then
            pcall(function() local slots = tw:Get("TrophySlots"); wallCount = slots and #slots or 0 end)
        end
        if wallCount == 0 then next_wall_probe_at = os.time() + 30 end
        local slotCount = count_registered_slots()
        -- Save data (masteries, table levels, campaign) does not need the hub's
        -- trophy wall: gating on it left every save phase unrun whenever the
        -- wall was not reported (wall=0 for a whole session). A settled slot
        -- registry is enough; the wall still gates the trophy phases below.
        if slotCount >= 100 and slotCount == previousSlotCount then
            initialReadyPolls = initialReadyPolls + 1
        else
            initialReadyPolls = 0
        end
        previousSlotCount = slotCount
        if initialReadyPolls >= 2 then
            local ready, reason = is_game_ready()
            Log(TAG .. ": Poll #" .. pollCount .. " — " .. reason)
            if ready then
                initDone = true
                pcall(run_maxall)
            end
        else
            Log(TAG .. ": waiting for stable hub wall=" .. wallCount
                .. " slots=" .. slotCount .. " stable=" .. initialReadyPolls .. "/2")
        end
        return false
    end

    -- Phase B: Trophy fix (needs slots >= 100 AND trophy wall present)
    if not trophyDataDone then
        if not _trophy_entry_cache then
            all_entry_objects_async(function() end)
            return false
        end
        local slotCount = count_registered_slots()
        if slotCount < 100 then
            Log(TAG .. ": Poll #" .. pollCount .. " — waiting for slots (" .. slotCount .. "/100)")
            return false
        end

        -- Also wait for trophy wall to be spawned
        local tw = nil
        pcall(function() tw = find_hub_wall() end)
        if not tw or not is_live(tw) then
            Log(TAG .. ": Poll #" .. pollCount .. " — waiting for TrophyWall (slots=" .. slotCount .. ")")
            return false
        end

        -- Check trophy wall has slots populated
        local trophySlots = nil
        pcall(function() trophySlots = tw:Get("TrophySlots") end)
        if not trophySlots or #trophySlots == 0 then
            Log(TAG .. ": Poll #" .. pollCount .. " — waiting for TrophySlots (tw exists)")
            return false
        end

        if slotCount == previousSlotCount then
            stableSlotPolls = stableSlotPolls + 1
        else
            previousSlotCount = slotCount
            stableSlotPolls = 0
        end
        if stableSlotPolls < 2 then
            Log(TAG .. ": Poll #" .. pollCount .. " — stabilizing slots (" .. slotCount .. ", " .. stableSlotPolls .. "/2)")
            return false
        end

        Log(TAG .. ": Poll #" .. pollCount .. " — slots ready! (" .. slotCount .. ")")
        state.slots_ready = true

        -- Trophy entry swap + destroy holo actors + respawn physical (v21)
        local trophyPhases = {
            fix_all_trophies,
            function() if state.trophy_seen == 0 then mark_trophies_seen() end end,
            max_benefits,
            sync_championship,
            clear_brandnew,
            save_profile,
        }
        for i, phase in ipairs(trophyPhases) do
            ExecuteWithDelay((i - 1) * 500, function()
                if _G._MAXALL_GEN ~= MY_GEN then return end
                local t0 = os.clock()
                local ok, err = pcall(phase)
                Log(TAG .. ": Trophy phase " .. i .. " took " .. string.format("%.2f", (os.clock() - t0) * 1000) .. "ms"
                    .. (ok and "" or (" ERROR " .. tostring(err))))
            end)
        end

        trophyDataDone = true
        Log(TAG .. ": Trophy fix done (swapped=" .. state.trophy_initial_swaps
            .. " respawned=" .. state.trophy_respawned .. ")")
        return false
    end

    -- Phase C: Verify trophy actors + ShowSlot (2 retries × 5s = 10s for async)
    if not trophyVerifyDone then
        trophyVerifyRetries = trophyVerifyRetries + 1
        local actorCount = count_trophy_actors()
        state.trophy_actors_spawned = actorCount
        Log(TAG .. ": Trophy verify #" .. trophyVerifyRetries
            .. ": actors=" .. actorCount .. "/30")

        -- Call ShowSlot on all trophy slots to ensure visibility
        pcall(function()
            local tw = FindFirstOf("BP_Hub_TrophyWall_C_C")
            if tw then
                local slots = tw:Get("TrophySlots")
                if slots then
                    local showOk = 0
                    for i = 1, #slots do
                        local ok = pcall(function() slots[i]:Call("ShowSlot") end)
                        if ok then showOk = showOk + 1 end
                    end
                    Log(TAG .. ": ShowSlot called on " .. showOk .. "/" .. #slots)
                end
            end
        end)

        -- Count physical vs holo actors on slots
        local physCount, holoCount = 0, 0
        pcall(function()
            local tw = FindFirstOf("BP_Hub_TrophyWall_C_C")
            if tw then
                local slots = tw:Get("TrophySlots")
                if slots then
                    for i = 1, #slots do
                        pcall(function()
                            local csr = slots[i]:Get("CollectibleSlotRoot")
                            if csr then
                                local sa = csr:Get("SpawnedActor")
                                if sa then
                                    local cls = sa:GetClass():GetName()
                                    if cls:match("Holo") then
                                        holoCount = holoCount + 1
                                    else
                                        physCount = physCount + 1
                                    end
                                end
                            end
                        end)
                    end
                end
            end
        end)
        Log(TAG .. ": Slot check: physical=" .. physCount .. " holo=" .. holoCount)

        if physCount >= 25 or trophyVerifyRetries >= 3 then
            trophyVerifyDone = true
            -- Retry clear_brandnew here — Phase C fires ~10s after Phase B.
            -- Any PrimaryDataAsset entries still loading during Phase B will now
            -- be fully initialized, giving zero-crash coverage.
            if state.brandnew_cleared < 900 then
                pcall(clear_brandnew)
            end
            -- Start background trophy sweep for ongoing grab/place protection
            pcall(start_trophy_sweep)
            pcall(start_trophy_watchdog)
            if holoCount > 0 and physCount < 25 then
                -- Some slots still have holos, retry respawn on those
                Log(TAG .. ": Retrying respawn on remaining holo slots...")
                pcall(function()
                    local tw = FindFirstOf("BP_Hub_TrophyWall_C_C")
                    if tw then
                        local slots = tw:Get("TrophySlots")
                        if slots then
                            for i = 1, #slots do
                                pcall(function()
                                    local csr = slots[i]:Get("CollectibleSlotRoot")
                                    if not csr then return end
                                    local sa = csr:Get("SpawnedActor")
                                    if not sa then return end
                                    local cls = sa:GetClass():GetName()
                                    if not cls:match("Holo") then return end
                                    local entry = csr:Get("m_slotEntry")
                                    if not entry then return end
                                    pcall(function() csr:Call("DestroyPreviousCollectible") end)
                                    pcall(function() csr:Call("SetupWithCollectibleEntry", entry) end)
                                end)
                            end
                        end
                    end
                end)
            end
        end
        return false
    end

    -- Phase D: Championship batch (runs after trophy verify when game is fully loaded)
    if not state.champ_attempted then
        Log(TAG .. ": Phase D: running championship batch (direct TMap write + rehash)")
        pcall(run_championship_batch)
        pcall(save_profile)
    end

    -- Phase E: table awards (3 per table) through the game's own exec cheat.
    if not state.awards_done then
        local ok, done = pcall(unlock_table_awards)
        if ok and done then state.awards_done = true; pcall(save_profile) end
    end

    -- The entry unlock and brand-new passes run in delayed slices. Do not
    -- report completion while customization content is still locked.
    if not state.entries_done or not _brandnew_done then
        return false
    end

    allDone = true
    Log(TAG .. ": === All phases complete (v24) ===")
    if main_poll_handle then pcall(function() CancelDelayedAction(main_poll_handle) end) end
    return false
end)

-- ============================================================================
-- BRIDGE COMMANDS
-- ============================================================================
pcall(function()
    RegisterCommand("maxall_status", function()
        V("maxall_status command fired")
        local slotCount = count_registered_slots()
        local actorCount = count_trophy_actors()
        return string.format(
            "%s v24: holo=%s holoNat=%s achi=%s restore=%s change=%s E=%d/%d CM=%d P=%d/%d M=%d T=%d A=%d"
            .. " BN=%d TS=%d L=%d MPS=%d BEN=%d S=%s TInit=%d THook=%d TResp=%d TSweep=%d TActors=%d TMap=%s"
            .. " slots=%d polls=%d/%d done=%s/%s entries=%d/%d/%s brandnew=%s champ=%d/%s Err=%d",
            TAG,
            tostring(state.holo_hook),
            tostring(state.holo_native_hook),
            tostring(state.achi_hook),
            tostring(state.restore_hook), tostring(state.change_hook),
            state.entries_unlocked, state.entries_unlocked + state.entries_unlock_fail,
            state.entries_cm_unlock,
            state.perks, #TABLE_IDS() * 8,
            state.masteries, state.table_prog,
            state.achievements_save, state.brandnew_cleared,
            state.trophy_seen, state.leagues,
            state.match_progress_save, state.benefits_set,
            tostring(state.saved),
            state.trophy_initial_swaps, state.trophy_hook_swaps,
            state.trophy_respawned, state.trophy_sweep_fixes,
            actorCount, tostring(trophyMapReady),
            slotCount, pollCount, MAX_POLLS,
            tostring(initDone), tostring(trophyDataDone),
            state.entries_scanned, state.entries_total, tostring(state.entries_done),
            tostring(_brandnew_done),
            state.champ_set, tostring(state.champ_done),
            #state.errors
        )
    end)
end)

pcall(function()
    RegisterCommand("maxall_perf", function()
        local sAvg = (perf.sweep_runs > 0) and (perf.sweep_ms_total / perf.sweep_runs) or 0
        local wAvg = (perf.watchdog_runs > 0) and (perf.watchdog_ms_total / perf.watchdog_runs) or 0
        return string.format(
            "%s perf: sweep runs=%d avg=%.2fms max=%.2fms | watchdog runs=%d avg=%.2fms max=%.2fms",
            TAG,
            perf.sweep_runs, sAvg, perf.sweep_ms_max,
            perf.watchdog_runs, wAvg, perf.watchdog_ms_max
        )
    end)
end)

pcall(function()
    RegisterCommand("maxall_run", function()
        V("maxall_run command fired")
        state.ran = false
        pcall(run_maxall)
        return "re-ran maxall v24"
    end)
end)

pcall(function()
    RegisterCommand("maxall_trophy_fix", function()
        if not trophyMapReady then pcall(build_trophy_map) end
        local count = fix_all_trophies()
        return TAG .. ": trophy fix=" .. count
            .. " (swaps=" .. state.trophy_initial_swaps
            .. " respawned=" .. state.trophy_respawned
            .. " hooks=" .. state.trophy_hook_swaps .. ")"
    end)
end)

pcall(function()
    RegisterCommand("maxall_trophy_verify", function()
        -- Check wall slot actors (the actual visual state)
        local tw = nil
        pcall(function() tw = FindFirstOf("BP_Hub_TrophyWall_C_C") end)
        if not tw then return "no trophy wall" end
        local slots = nil
        pcall(function() slots = tw:Get("TrophySlots") end)
        if not slots then return "no trophy slots" end

        local phys, holo, noActor, withGrab = 0, 0, 0, 0
        for i = 1, #slots do
            pcall(function()
                local csr = slots[i]:Get("CollectibleSlotRoot")
                if not csr then noActor = noActor + 1; return end
                local sa = csr:Get("SpawnedActor")
                if not sa then noActor = noActor + 1; return end
                local cls = sa:GetClass():GetName()
                if cls:match("Holo") then
                    holo = holo + 1
                else
                    phys = phys + 1
                    pcall(function()
                        local gc = sa:Get("GrabComponent")
                        if gc then withGrab = withGrab + 1 end
                    end)
                end
            end)
        end
        return string.format("physical=%d (grab=%d) holo=%d noActor=%d total=%d map=%s",
            phys, withGrab, holo, noActor, #slots, tostring(trophyMapReady))
    end)
end)

pcall(function()
    RegisterCommand("maxall_trophy_heal", function()
        local healed, respawn = heal_trophy_visibility_once()
        return TAG .. ": trophy heal -> healed=" .. healed .. " respawn=" .. respawn
    end)
end)

-- ============================================================================
-- GLOBAL EXPORTS — callable by other mods (e.g. PFX_ModMenu)
-- ============================================================================
PFX_Max = nil  -- will be set below
_G.PFX_Max = {
    fix_trophies = fix_all_trophies,
    run          = run_maxall,
    max_perks    = max_perks,
    entries      = function() return _all_entry_objects_cache end,
}
Log(TAG .. ": PFX_Max global exported")

Log(TAG .. ": v24 loaded — hooks: holo=" .. tostring(state.holo_hook)
    .. " holoPatch=" .. tostring(state.holo_native_hook)
    .. " achi=" .. tostring(state.achi_hook)
    .. " restore=" .. tostring(state.restore_hook)
    .. " change=" .. tostring(state.change_hook))
