-- ============================================================================
-- PFX_Cheats v1 — In-game Cheat Menu + Infinite Ball Save
-- ============================================================================
-- Features:
--   1. Infinite Ball Save — hooks OnGameStateChanged on PFXGameflowObject_PlayTable
--      and calls SkipPrepareGameEnd() to cancel drain. Logs all state transitions
--      so we can tune the exact state number.
--   2. Bridge commands — toggle cheats at runtime via TCP bridge console
--   3. Wrist-menu stub — hooks BP_WristMenu_C:Open to inject cheat entries
-- ============================================================================
local TAG = "PFX_Cheats"
_G._PFX_CHEATS_GEN = (_G._PFX_CHEATS_GEN or 0) + 1
local CHEATS_GEN = _G._PFX_CHEATS_GEN
local VERBOSE = true
local function V(...) if VERBOSE then Log(TAG .. " [V] " .. string.format(...)) end end
Log(TAG .. ": Loading v1...")

-- ============================================================================
-- STATE
-- ============================================================================
local cheats = {
    infinite_ball_save  = true,   -- toggle via bridge: cheats_ballsave 0|1
    log_game_states     = true,   -- log every OnGameStateChanged transition
    big_ball            = false,  -- scale active table ball up
    large_flippers      = false,  -- scale flipper actors up
}

local stats = {
    ball_saves          = 0,
    state_changes       = 0,
    game_end_blocked    = 0,
    big_ball_applies    = 0,
    flipper_applies     = 0,
}

-- Ball scales uniformly. Flippers now scale on actor Y (table width axis)
-- so collider + visible mesh widen together.
local BIG_BALL_SCALE   = 2.50
-- Flipper Y-stretch. 10x SCALED THE ACTOR COLLIDER/PIVOT so hard the flippers stopped
-- working (ball glitched through / stuck). 1.6x is a visible-but-safe enlargement that
-- keeps the pivot + collision usable. Clamp the slider to this sane band too.
local FLIPPER_SCALE_X  = 1.60   -- was 10.00 (broke flippers)
local FLIPPER_SCALE_MAX = 2.50  -- hard cap so a slider/command can't re-break them
local FLIPPER_SCALE_DEFAULT = 1.60
-- Local axis of the rendered obj_flipper mesh that is its LENGTH. Verified live
-- on Radical (PFX VR 1.13): Y only thickened the flipper, X lengthened it.
local FLIPPER_LENGTH_AXIS = "X"
local function flipper_scale_vec(s)
    local v = { X = 1.0, Y = 1.0, Z = 1.0 }
    v[FLIPPER_LENGTH_AXIS] = s
    return v
end

-- Cache of original BoxComponent half-extents (populated on first scale).
-- Allows restoring the exact original collision shape before each re-scale
-- so actor-level (sx,1,1) scale never compounds with direct BoxExtent calls.
local flipper_box_extents_cache = {}
local flipper_mesh_scales_cache = {}
local flipper_axis_cache = {}

local TABLE_FOLDER_TO_FLIPPER_PREFIX = {
    BALLY_Attack_from_Mars = "119_AttackFromMars",
    BALLY_Black_Lagoon = "131_BlackLagoon",
    BALLY_Black_Rose = "118_BlackRose",
    BALLY_Champion_Pub = "121_ChampionPub",
    BALLY_Elvira_and_the_Party_Monsters = "197_Elvira",
    BALLY_Party_Zone = "120_PartyZone",
    BALLY_Safe_Cracker = "122_SafeCracker",
    BALLY_Scared_Stiff = "198_ScaredStiff",
    BALLY_TheatreOfMagic = "117_TheatreOfMagic",
    BALLY_Twilight_Zone = "162_TwilightZone",
    BALLY_WHO_Dunnit = "195_WhoDunnit",
    BALLY_World_Cup_Soccer = "157_WorldCup",
    BETHESDA_Fallout = "90_Fallout",
    Bally_Addams_Family = "156_AddamsFamily",
    Bethesda_Doom = "92_Doom",
    Bethesda_Skyrim = "91_Skyrim",
    CD_Tomb_Raider_Chronicles = "182_TombRaider_Chronicles",
    CD_Tomb_Raider_Croft_Manor = "192_TombRaider_Manor",
    LEGENDARY_Godzilla = "158_Godzilla",
    LEGENDARY_Godzilla_vs_Kong = "160_GvK",
    LEGENDARY_Kong = "153_Kong",
    PEANUTS_Charlie_Brown_CS = "181_CharlieBrown",
    UNIVERSAL_BSG = "170_BattlestarGalactica",
    UNIVERSAL_Knight_Rider = "177_KnightRider",
    UNIVERSAL_Xena = "167_Xena",
    WMS_Comet = "199_Comet",
    WMS_Diner = "201_Diner",
    WMS_Fire = "200_Fire",
    WMS_Getaway = "111_Getaway",
    WMS_Indiana_Jones = "133_IndianaJones",
    WMS_Junkyard = "110_Junkyard",
    WMS_Medieval_Madness = "109_MedievalMadness",
    WMS_Monster_Bash = "130_MonsterBash",
    WMS_Pinbot = "194_PinBot",
    WMS_Start_Trek_TNG = "163_StarTrekTNG",
    WMS_Taxi = "196_Taxi",
    ZEN_Egypt = "112_CurseOfTheMummy",
    ZEN_Noir = "123_PinballNoir",
    ZEN_Pirates = "113_SkyPirates",
}

-- Flipper actors are table-specific subclasses of BP_Collectible_FlipperArm_Base_C
-- (e.g. BP_113_SkyPirates_Flippers0_C). They live in LVL_VR_Main.PersistentLevel.
-- Avoid broad ForEachUObject bridge scans here; they are expensive on the live game thread.
-- Prefer direct current-table class probes and exact/subclass lookups instead.




-- Known game state values (discovered via live logging — expand as needed)
-- State 3 = "PrepareBallEnd" / drain in most YUP pinball builds
-- We block on any state > 1 that is not "Paused" (usually 2)
local DRAIN_STATES = { [3]=true, [5]=true, [6]=true, [7]=true }
local PAUSE_STATE  = 2

-- ============================================================================
-- HELPERS
-- ============================================================================
local function is_live(obj)
    if not obj then return false end
    local ok, valid = pcall(function() return obj:IsValid() end)
    if not ok or not valid then return false end
    local ok2, name = pcall(function() return obj:GetName() end)
    if not ok2 or not name then return false end
    return not name:match("^Default__") and not name:match("^REINST_")
end

local function find_live(...)
    for _, cls in ipairs({...}) do
        local all = nil
        pcall(function() all = FindAllOf(cls) end)
        if all then
            for _, obj in ipairs(all) do
                if is_live(obj) then return obj end
            end
        end
    end
    return nil
end

local function get_play_table()
    return find_live("PFXGameflowObject_PlayTable")
end

local function in_table_gameplay()
    local pt = find_live("GFO_PlayTable_C", "PFXGameflowObject_PlayTable")
    if not pt then return false end

    local paused = false
    pcall(function() paused = pt:Call("IsPaused") end)

    local tr = nil
    pcall(function() tr = pt:Get("m_tableReference") end)
    if tr and is_live(tr) then
        local running = false
        pcall(function() running = tr:Call("IsTableGameRunning") end)
        return running == true and not paused
    end

    return not paused
end

local wrist_guard = {
    enabled = true,
    last_open_t = 0,
    blocked_close = 0,
}

local function force_wrist_menu_open_short(wm)
    if not wrist_guard.enabled then return end
    if not is_live(wm) then return end
    if not in_table_gameplay() then return end

    local t0 = os.clock()
    wrist_guard.last_open_t = t0

    for i = 1, 16 do
        ExecuteWithDelay(i * 120, function()
            if not is_live(wm) then return end
            local dt = os.clock() - (wrist_guard.last_open_t or 0)
            if dt > 2.2 then return end
            pcall(function() wm:Call("SetOpenState", true, false) end)
            pcall(function() wm:Call("SetOpenState", true) end)
        end)
    end
end

local function cheats_set_ballsave(enable)
    V("cheats_set_ballsave enable=%s", tostring(enable))
    cheats.infinite_ball_save = not not enable
    Log(TAG .. ": infinite_ball_save = " .. tostring(cheats.infinite_ball_save))
    return cheats.infinite_ball_save
end

local function cheats_toggle_ballsave()
    V("cheats_toggle_ballsave")
    return cheats_set_ballsave(not cheats.infinite_ball_save)
end

local function cheats_set_logstates(enable)
    V("cheats_set_logstates enable=%s", tostring(enable))
    cheats.log_game_states = not not enable
    return cheats.log_game_states
end

local function cheats_toggle_logstates()
    V("cheats_toggle_logstates")
    return cheats_set_logstates(not cheats.log_game_states)
end

local function cheats_saveball()
    V("cheats_saveball")
    local pt = get_play_table()
    if not pt then return false, "not in game" end
    local ok = pcall(function() pt:Call("SkipPrepareGameEnd") end)
    if ok then
        stats.ball_saves = stats.ball_saves + 1
        return true, "ball saved (total=" .. stats.ball_saves .. ")"
    end
    return false, "SkipPrepareGameEnd failed"
end

local function cheats_restartball()
    V("cheats_restartball")
    local pt = get_play_table()
    if not pt then return false, "not in game" end
    local ok = pcall(function() pt:Call("RestartGame") end)
    return ok, "RestartGame ok=" .. tostring(ok)
end

local function cheats_pause_resume()
    V("cheats_pause_resume")
    local pt = get_play_table()
    if not pt then return false, "not in game" end
    local paused = false
    pcall(function() paused = pt:Call("IsPaused") end)
    if paused then
        pcall(function() pt:Call("ResumeGame") end)
        return true, "Game RESUMED"
    else
        pcall(function() pt:Call("PauseGame") end)
        return true, "Game PAUSED"
    end
end

-- ============================================================================
-- SCALE CHEATS (Big Ball / Large Flippers)
-- Collision-safe approach:
--   * Actor scale is applied via SetActorScale3D
--   * Collision is explicitly re-enabled on actor and root primitive
-- ============================================================================

-- scale_vec: {X, Y, Z} table for non-uniform scale, or nil to use {sx, sx, sx}
local function apply_actor_scale_with_collision(actor, sx, scale_vec)
    if not is_live(actor) then return false end
    local sv = scale_vec or { X = sx, Y = sx, Z = sx }

    local ok_scale = false
    pcall(function()
        actor:Call("SetActorScale3D", sv)
        ok_scale = true
    end)

    pcall(function() actor:Call("SetActorEnableCollision", true) end)

    local root = nil
    pcall(function() root = actor:Call("K2_GetRootComponent") end)
    if root and is_live(root) then
        pcall(function() root:Set("CollisionEnabled", 3) end) -- QueryAndPhysics
        pcall(function() root:Call("SetCollisionEnabled", 3) end)
        pcall(function() root:Call("SetGenerateOverlapEvents", true) end)
        pcall(function() root:Call("SetWorldScale3D", sv) end)
    end

    -- Some gameplay visuals do not visibly resize from actor/root scale alone.
    -- Force primitive component scaling as well.
    pcall(function()
        local pcls = FindClass("PrimitiveComponent")
        if not pcls then return end
        local comps = actor:Call("K2_GetComponentsByClass", pcls)
        if not comps then return end
        for i = 1, #comps do
            local comp = comps[i]
            if is_live(comp) then
                pcall(function() comp:Call("SetRelativeScale3D", sv) end)
                pcall(function() comp:Call("SetWorldScale3D", sv) end)
            end
        end
    end)

    return ok_scale
end

local function refresh_collision_components(actor, component_class_name)
    if not is_live(actor) then return 0 end

    local cls = nil
    pcall(function() cls = FindClass(component_class_name) end)
    if not cls then return 0 end

    local comps = nil
    pcall(function() comps = actor:Call("K2_GetComponentsByClass", cls) end)
    if not comps or #comps == 0 then return 0 end

    local count = 0
    for i = 1, #comps do
        local comp = comps[i]
        if is_live(comp) then
            pcall(function() comp:Call("SetCollisionEnabled", 3) end)
            pcall(function() comp:Call("SetGenerateOverlapEvents", true) end)
            count = count + 1
        end
    end
    return count
end

local function find_active_ball()
    -- ball_C only: a lookup of a class that does not exist ("ball") walks the
    -- whole object array each call.
    local candidates = { "ball_C" }

    for _, class_name in ipairs(candidates) do
        local balls = nil
        pcall(function() balls = FindAllOf(class_name) end)
        if balls then
            for _, b in ipairs(balls) do
                if is_live(b) then return b end
            end
        end
    end

    local fallback = nil
    pcall(function()
        local smas = FindAllOf("StaticMeshActor")
        if not smas then return end
        for _, sma in ipairs(smas) do
            if is_live(sma) then
                local n = ""
                pcall(function() n = sma:GetName() end)
                local nn = n:lower()
                if nn:find("ball", 1, true) and not nn:find("flipper", 1, true) then
                    fallback = sma
                    return
                end
            end
        end
    end)
    return fallback
end

local function get_active_table_folder_from_ball_class()
    local ball = find_active_ball()
    if ball == nil then return nil end
    if not is_live(ball) then return nil end
    local live_ball = ball
    local class_full = ""
    local ok_cls, cls = pcall(function() return live_ball:GetClass() end)
    if ok_cls and cls then
        local ok_name, full_name = pcall(function() return cls:GetFullName() end)
        if ok_name and full_name then
            class_full = tostring(full_name)
        end
    end
    if class_full == "" then return nil end
    return class_full:match("/Game/Tables/([^/]+)/")
end

local function get_active_table_level_name()
    local folder = get_active_table_folder_from_ball_class()
    if not folder then return nil, nil end
    local level = folder:match("^[^_]+_(.+)$") or folder
    if level == "" then return nil, nil end
    return folder, level
end

local function get_active_table_folder_path()
    local folder = get_active_table_folder_from_ball_class()
    if not folder then return nil end
    return "/Game/Tables/" .. folder .. "/"
end

local function get_active_table_level_prefix()
    local ball = find_active_ball()
    if not ball or not is_live(ball) then return nil end

    local fn = ""
    pcall(function() fn = tostring(ball:GetFullName() or "") end)
    if fn == "" then return nil end

    local prefix = fn:match("^(.-%.PersistentLevel%.)")
    if prefix and prefix ~= "" then
        return prefix
    end
    return nil
end

local function get_active_table_reference()
    local pt = find_live("GFO_PlayTable_C", "PFXGameflowObject_PlayTable")
    if not pt then return nil end

    local tr = nil
    pcall(function() tr = pt:Get("m_tableReference") end)
    if tr and is_live(tr) then return tr end

    pcall(function() tr = pt:Call("GetTableReference") end)
    if tr and is_live(tr) then return tr end

    tr = find_live("PFXTableReference", "YUPTableReference")
    if tr and is_live(tr) then return tr end

    return nil
end

local function collect_table_level_actors()
    local tr = get_active_table_reference()
    if not tr then return nil end

    local actors = nil
    pcall(function()
        actors = tr:Call("GetTableLevelActors")
    end)

    if type(actors) == "table" and #actors > 0 then
        return actors
    end
    return nil
end

-- Every table's ball is a ball_C blueprint. Never ask for "ball"/"Ball": no
-- such class exists, and each miss walked the whole object array (~0.8 s), so
-- the 400 ms Big Ball loop froze the game thread.
local live_balls_cache = { list = nil, t = -1 }
local function collect_live_balls()
    local now = os.clock()
    if live_balls_cache.list and (now - live_balls_cache.t) < 1.0 then
        local alive = {}
        for _, b in ipairs(live_balls_cache.list) do
            if is_live(b) then alive[#alive + 1] = b end
        end
        -- An empty result is cached too: a miss is the expensive lookup.
        if #alive > 0 or #live_balls_cache.list == 0 then return alive end
    end
    local out = {}
    local seen = {}
    local candidates = { "ball_C" }

    for _, class_name in ipairs(candidates) do
        local balls = nil
        pcall(function() balls = FindAllOf(class_name) end)
        if balls then
            for _, b in ipairs(balls) do
                if is_live(b) then
                    local n = ""
                    pcall(function() n = b:GetName() end)
                    if n ~= "" and not seen[n] then
                        seen[n] = true
                        out[#out + 1] = b
                    end
                end
            end
        end
    end

    live_balls_cache.list = out
    live_balls_cache.t = now
    return out
end

-- User-configurable flipper class (set via cheats_set_flipper_class bridge command).
-- Empty = auto-detect via ForEachUObject class-name scan.
local flipper_class_override = ""
local flipper_class_pattern_cache = {
    classes = nil,
    last_t = 0,
}
local flipper_actor_cache = {
    actors = nil,
    last_t = 0,
}

local function collect_flipper_actors()
    local now = os.clock()
    if flipper_actor_cache.actors and (now - flipper_actor_cache.last_t) < 2.0 then
        local cached = {}
        for _, a in ipairs(flipper_actor_cache.actors) do
            if is_live(a) then
                cached[#cached + 1] = a
            end
        end
        if #cached > 0 then
            return cached
        end
    end

    local out = {}
    local seen = {}

    local function add_from_table_level_flippers()
        local level_prefix = get_active_table_level_prefix()
        if not level_prefix then
            level_prefix = get_active_table_folder_path()
        end
        if not level_prefix then return end
        V("collect_flipper_actors(level_prefix=%s)", tostring(level_prefix))

        local actors = nil
        pcall(function()
            actors = FindAllOf("StaticMeshActor", true)
        end)
        if not actors then return end

        local function add_visible_flipper(a, n, fn)
            local key = fn ~= "" and fn or n
            if key == "" or seen[key] then return end
            seen[key] = true
            out[#out + 1] = a
        end

        -- Pass 1: the obj_flipper_* actors are the RENDERED flipper meshes. They are
        -- attached to the plain flipper_* pivot actors, which carry no visible mesh
        -- (WasRecentlyRendered=false on PFX VR 1.13). Flipper physics is native YUP,
        -- so UE actor scale is visual only: scale the actors the player sees.
        for _, a in ipairs(actors) do
            if is_live(a) then
                local n = ""
                local fn = ""
                pcall(function() n = tostring(a:GetName() or "") end)
                pcall(function() fn = tostring(a:GetFullName() or "") end)
                local nn = n:lower()
                if fn:find(level_prefix, 1, true)
                    and nn:find("obj_flipper_", 1, true)
                then
                    add_visible_flipper(a, n, fn)
                end
            end
        end

        if #out > 0 then return end

        -- Pass 2: tables without obj_flipper proxies render the plain flipper_* actors.
        for _, a in ipairs(actors) do
            if is_live(a) then
                local n = ""
                local fn = ""
                pcall(function() n = tostring(a:GetName() or "") end)
                pcall(function() fn = tostring(a:GetFullName() or "") end)

                local nn = n:lower()
                if fn:find(level_prefix, 1, true)
                    and nn:find("flipper_", 1, true)
                    and not nn:find("sensor_", 1, true)
                then
                    add_visible_flipper(a, n, fn)
                end
            end
        end
    end

    local function is_actor_instance(obj)
        local ok_isa, isa_actor = pcall(function() return IsA(obj, "Actor") end)
        if not ok_isa or not isa_actor then return false end
        local ofn = ""
        pcall(function() ofn = tostring(obj:GetFullName() or "") end)
        if ofn == "" then return false end
        return ofn:find(".PersistentLevel.", 1, true) ~= nil
    end

    local function in_valid_table_path(a)
        local af = ""
        pcall(function() af = tostring(a:GetFullName() or "") end)
        local afl = af:lower()

        -- IMPORTANT: Do NOT reject by class path under /TableRewards/.
        -- Many valid flipper classes are defined there but instantiated in
        -- /Game/Hub/LVL_VR_Main.PersistentLevel during gameplay.
        -- Keep only runtime level instances.
        if not afl:find(".persistentlevel.", 1, true) then
            return false
        end
        return true
    end

    local function has_flipper_components(a)
        local has_box = false
        pcall(function()
            local bcls = FindClass("BoxComponent")
            if not bcls then return end
            local arr = a:Call("K2_GetComponentsByClass", bcls)
            has_box = arr and #arr > 0
        end)
        if has_box then return true end

        local has_mesh = false
        pcall(function()
            local mcls = FindClass("StaticMeshComponent")
            if not mcls then return end
            local arr = a:Call("K2_GetComponentsByClass", mcls)
            has_mesh = arr and #arr > 0
        end)
        return has_mesh
    end

    local function add(a)
        if not is_live(a) then return end
        if not is_actor_instance(a) then return end
        if not in_valid_table_path(a) then return end
        if not has_flipper_components(a) then return end

        local n = ""
        local fn = ""
        pcall(function() n = tostring(a:GetName() or "") end)
        pcall(function() fn = tostring(a:GetFullName() or "") end)

        local cn = ""
        pcall(function() cn = tostring(a:GetClass():GetName() or "") end)
        local is_flipper_base_subclass = false
        pcall(function() is_flipper_base_subclass = IsA(a, "BP_Collectible_FlipperArm_Base_C") end)
        if not is_flipper_base_subclass then
            pcall(function() is_flipper_base_subclass = IsA(a, "ABP_Collectible_FlipperArm_Base_C") end)
        end
        local is_table_flipper_bp = (cn:match("^BP_.-_Flippers%d+_C$") ~= nil)
        local key_text = (n .. " " .. cn):lower()
        if not is_table_flipper_bp and not is_flipper_base_subclass then
            if not key_text:find("flipper", 1, true) then return end
            if key_text:find("button", 1, true) then return end
            if key_text:find("widget", 1, true) then return end
            if key_text:find("entry", 1, true) then return end
            if key_text:find("light", 1, true) then return end
            if key_text:find("manager", 1, true) then return end
            if key_text:find("controller", 1, true) then return end
        end

        local key = fn ~= "" and fn or n
        if key == "" or seen[key] then return end
        seen[key] = true
        out[#out + 1] = a
        V("collect_flipper: %s cls=%s", n,
            (function() local c="?"; pcall(function() c=a:GetClass():GetName() end); return c end)())
    end

    local function add_all(arr)
        if not arr then return end
        for _, a in ipairs(arr) do
            add(a)
        end
    end

    -- Primary runtime path: exact playfield flipper actors from the current
    -- table level. These are the visible in-table flippers the player sees.
    pcall(add_from_table_level_flippers)
    if #out > 0 then
        V("collect_flipper_actors(table-playfield flippers): found=%d", #out)
        flipper_actor_cache.actors = out
        flipper_actor_cache.last_t = os.clock()
        return out
    end

    -- Primary runtime path: use the current table reference's actor list.
    -- This is the actual gameplay table actor set and is far smaller than a full
    -- GUObjectArray walk, so it avoids bridge lag/timeouts.
    pcall(function()
        add_all(collect_table_level_actors())
    end)
    if #out > 0 then
        V("collect_flipper_actors(table-level actors): found=%d", #out)
        flipper_actor_cache.actors = out
        flipper_actor_cache.last_t = os.clock()
        return out
    end

    -- Deterministic current-table path: derive the exact flipper class prefix from
    -- the active ball's table folder, then probe Flippers0/1/2 directly.
    pcall(function()
        local folder = get_active_table_folder_from_ball_class()
        local prefix = folder and TABLE_FOLDER_TO_FLIPPER_PREFIX[folder] or nil
        if not prefix then return end
        for i = 0, 2 do
            local cn = string.format("BP_%s_Flippers%d_C", prefix, i)
            add(FindObjectByType(cn, true))
        end
    end)
    if #out > 0 then
        V("collect_flipper_actors(table-prefix-direct): found=%d", #out)
        flipper_actor_cache.actors = out
        flipper_actor_cache.last_t = os.clock()
        return out
    end

    -- Fast fallback after exact table-prefix probing: grab live subclasses of the
    -- flipper base class directly. This can include other loaded tables, so it is
    -- only used when the current-table path fails to produce any results.
    pcall(function()
        add_all(FindAllOf("BP_Collectible_FlipperArm_Base_C", true))
    end)
    pcall(function()
        add_all(FindAllOf("ABP_Collectible_FlipperArm_Base_C", true))
    end)
    if #out > 0 then
        V("collect_flipper_actors(base-subclass-scan): found=%d", #out)
        flipper_actor_cache.actors = out
        flipper_actor_cache.last_t = os.clock()
        return out
    end

    local function get_cached_table_flipper_classes()
        local now = os.clock()
        if flipper_class_pattern_cache.classes and (now - flipper_class_pattern_cache.last_t) < 30 then
            return flipper_class_pattern_cache.classes
        end

        local classes = {}
        flipper_class_pattern_cache.classes = classes
        flipper_class_pattern_cache.last_t = now
        return classes
    end

    -- Explicit override: user identified the class via dump_actor_classes.
    if flipper_class_override ~= "" then
        pcall(function()
            add_all(FindAllOf(flipper_class_override, true))
        end)
        if #out == 0 then
            pcall(function()
                add(FindObjectByType(flipper_class_override, true))
            end)
        end
        if #out == 0 then
            pcall(function()
                ForEachUObject(function(obj, _)
                    if IsA(obj, flipper_class_override) then add(obj) end
                end)
            end)
        end
        V("collect_flipper_actors(override=%s): found=%d", flipper_class_override, #out)
        flipper_actor_cache.actors = out
        flipper_actor_cache.last_t = os.clock()
        return out
    end

    -- Preferred auto path: class names discovered from BlueprintGeneratedClass
    -- objects, then resolved exactly like the manual override path.
    pcall(function()
        local classes = get_cached_table_flipper_classes()
        if not classes then return end
        for _, cn in ipairs(classes) do
            pcall(function() add_all(FindAllOf(cn, true)) end)
            if #out == 0 then
                pcall(function() add(FindObjectByType(cn, true)) end)
            end
        end
    end)
    if #out > 0 then
        V("collect_flipper_actors(class-override-auto): found=%d", #out)
        flipper_actor_cache.actors = out
        flipper_actor_cache.last_t = os.clock()
        return out
    end

    -- Fast table-agnostic path: scan live Actor instances only.
    -- This avoids heavy BlueprintGeneratedClass + FindAllOf-per-class scans.
    pcall(function()
        local actors = FindAllOf("Actor", true)
        if not actors then return end
        for _, a in ipairs(actors) do
            if is_live(a) then
                local cn = ""
                local an = ""
                pcall(function() cn = tostring(a:GetClass():GetName() or "") end)
                pcall(function() an = tostring(a:GetName() or "") end)
                local t = (cn .. " " .. an):lower()
                local is_table_flipper_bp = (cn:match("^BP_.-_Flippers%d+_C$") ~= nil)
                if is_table_flipper_bp
                    or (t:find("flipper", 1, true)
                        and not t:find("button", 1, true)
                        and not t:find("widget", 1, true)
                        and not t:find("entry", 1, true)
                        and not t:find("manager", 1, true)
                        and not t:find("controller", 1, true))
                then
                    add(a)
                end
            end
        end
    end)
    if #out > 0 then
        V("collect_flipper_actors(actor-scan): found=%d", #out)
        flipper_actor_cache.actors = out
        flipper_actor_cache.last_t = os.clock()
        return out
    end

    -- Subclass path: FindAllOf("Actor") is exact-class only on this runtime,
    -- so walk UObject instances and keep only Actor subclasses with flipper-like class names.
    pcall(function()
        for _, obj in ipairs(collect_table_level_actors() or {}) do
            add(obj)
        end
    end)
    if #out > 0 then
        V("collect_flipper_actors(table-level subclass-scan): found=%d", #out)
        flipper_actor_cache.actors = out
        flipper_actor_cache.last_t = os.clock()
        return out
    end

    -- NOTE: Deliberately no full ForEachUObject fallback here.
    -- It's too expensive for bridge-driven interactive calls.
    V("collect_flipper_actors: found=%d", #out)
    flipper_actor_cache.actors = out
    flipper_actor_cache.last_t = os.clock()
    return out
end

local function probe_scale_targets()
    local lines = {}

    local ball = find_active_ball()
    if ball and is_live(ball) then
        local bname = "?"
        local bclass = "?"
        pcall(function() bname = tostring(ball:GetName()) end)
        pcall(function() bclass = tostring(ball:GetClass():GetFullName()) end)
        lines[#lines + 1] = "ball=" .. bname
        lines[#lines + 1] = "ball_class=" .. bclass
    else
        lines[#lines + 1] = "ball=none"
    end

    local flippers = collect_flipper_actors()
    lines[#lines + 1] = "flippers_found=" .. tostring(flippers and #flippers or 0)

    if flippers then
        for i = 1, math.min(#flippers, 6) do
            local f = flippers[i]
            local n = "?"
            local c = "?"
            local s = "?"
            local box_count = 0
            local mesh_count = 0
            pcall(function() n = tostring(f:GetName()) end)
            pcall(function() c = tostring(f:GetClass():GetFullName()) end)
            pcall(function()
                local rc = f:Call("K2_GetRootComponent")
                local rs = rc and rc:Get("RelativeScale3D") or nil
                if rs then
                    s = string.format("(%.2f,%.2f,%.2f)", rs.X, rs.Y, rs.Z)
                end
            end)
            pcall(function()
                local bcls = FindClass("BoxComponent")
                local arr = bcls and f:Call("K2_GetComponentsByClass", bcls) or nil
                box_count = arr and #arr or 0
            end)
            pcall(function()
                local mcls = FindClass("StaticMeshComponent")
                local arr = mcls and f:Call("K2_GetComponentsByClass", mcls) or nil
                mesh_count = arr and #arr or 0
            end)
            lines[#lines + 1] = string.format("f%d=%s|%s|scale=%s|box=%d|mesh=%d", i, n, c, s, box_count, mesh_count)
        end
    end

    return table.concat(lines, " || ")
end

-- The physics radius belongs to the YUP ball struct. Resolve it through Core's
-- validated current-table array; the old private FingerMode pointer and 0x5C0
-- array offset belonged to the previous APK and made Big Ball a visual-only toggle.
local BALL_RADIUS_OFF, BASE_BALL_RADIUS = 0xB0, 0.0135
local function apply_ball_radius(scale)
    local core = rawget(_G, "PFXCore")
    if not core or core.get_S() == 0 then return 0 end
    local n = 0
    core.each_ball(function(_, bs)
        local x, y, z = core.ball_pos(bs)
        local radius = core.ball_radius(bs)
        if x and y and z and radius and x == x and y == y and z == z
            and math.abs(x) < 100 and math.abs(y) < 100 and math.abs(z) < 100
            and radius > 0.002 and radius < 0.2 then
            core.set_ball_radius(bs, BASE_BALL_RADIUS * scale)
            n = n + 1
        end
    end)
    return n
end

-- VISUAL ball size. The game rewrites the ball ACTOR transform (scale 1) every
-- tick from the native sim, so actor scale never shows. The child mesh
-- components keep a written RelativeScale3D (verified live on 1.13), so scale
-- those via the property — UFunction FVector setters are no-ops through Call().
local function apply_ball_visual(scale)
    local balls = collect_live_balls()
    if not balls or #balls == 0 then
        local one = find_active_ball()
        balls = one and { one } or {}
    end
    local mcls = FindClass("StaticMeshComponent")
    if not mcls then return 0 end
    local n = 0
    for _, ball in ipairs(balls) do
        if is_live(ball) then
            pcall(function()
                local comps = ball:Call("K2_GetComponentsByClass", mcls)
                if not comps then return end
                for i = 1, #comps do
                    local mc = comps[i]
                    local cur = mc:Get("RelativeScale3D")
                    if cur and math.abs(cur.X - scale) > 0.01 then
                        mc:Set("RelativeScale3D", { X = scale, Y = scale, Z = scale })
                    end
                    n = n + 1
                end
            end)
        end
    end
    return n
end

-- Keep enforcing the radius (new balls spawn at the default size, and we want the
-- toggle to survive multiball/respawns). Cheap memory writes; runs only while big.
local big_ball_loop_on = false
local function start_big_ball_loop()
    if big_ball_loop_on then return end
    big_ball_loop_on = true
    LoopAsync(400, function()
        if _G._PFX_CHEATS_GEN ~= CHEATS_GEN or not cheats.big_ball then
            big_ball_loop_on = false
            return true
        end
        -- No sim balls (hub, loading): skip the visual pass. Its FindAllOf of a
        -- class that is not loaded walks the whole object array (~300 ms).
        local ok, n = pcall(apply_ball_radius, BIG_BALL_SCALE)
        if ok and n and n > 0 then
            pcall(function() apply_ball_visual(BIG_BALL_SCALE) end)
        end
        return false
    end)
end

local function apply_big_ball()
    local target_scale = cheats.big_ball and BIG_BALL_SCALE or 1.0

    -- 1) PHYSICS: the part that actually changes ball size and persists.
    local radius_n = apply_ball_radius(target_scale)

    -- 2) VISUAL: scale the ball's mesh components (the actor scale is re-synced).
    -- Only with sim balls present: off-table the ball class lookup is a full scan.
    local ok_count = radius_n > 0 and apply_ball_visual(target_scale) or 0

    stats.big_ball_applies = stats.big_ball_applies + radius_n
    if radius_n > 0 then
        return true, string.format("radius x%.2f on %d balls (mesh comps=%d)", target_scale, radius_n, ok_count)
    end
    if ok_count > 0 then
        return true, "skin scale=" .. string.format("%.2f", target_scale) .. " (no physics: S not captured yet)"
    end
    return false, "no active ball / S not captured (roll a ball first)"
end

-- Writing RelativeScale3D only changes the property: the component's world
-- transform (what renders) is rebuilt only when something calls
-- UpdateComponentToWorld. A flipper at rest never moves, so the stretch never
-- showed until the user flipped. SetAbsolute(...) takes only bools (FVector
-- params are no-ops through Call) and ends in UpdateComponentToWorld; pass the
-- component's current flags so nothing else changes.
local function refresh_component_transform(comp)
    local al, ar, as = false, false, false
    pcall(function() al = comp:Get("bAbsoluteLocation") == true end)
    pcall(function() ar = comp:Get("bAbsoluteRotation") == true end)
    pcall(function() as = comp:Get("bAbsoluteScale") == true end)
    return pcall(function() comp:Call("SetAbsolute", al, ar, as) end)
end

-- ============================================================================
-- NATIVE FLIPPER COLLIDER STRETCH (PFX VR 1.13, verified live)
-- The UE flipper actors are visual only. Collision is the YUP sim's own body:
--   S+0x280  {flippers**, u32 num, u32 max}      one entry per table flipper
--   flipper+0x78 -> body (stride 0x1C0 array): +0x10 rotation, +0x34 pivot,
--     +0x40 bound radius, +0x48 collider, +0x50 triangles, +0x58 1/cell,
--     +0x5C grid dims, +0x68 grid min (copies of the collider's)
--   collider: +0x08 radius, +0x10 tris, +0x18 ntri, +0x20 cell, +0x24 1/cell,
--     +0x28 dims, +0x34 min xyz, +0x40 max xyz, +0x50 cell lists
--   triangle record, 29 floats, local frame (X = length from the pivot):
--     V0, e1, e2 | A,B in-plane dual of e1,e2 | e1/|e1|^2 | e2/|e2|^2 |
--     (e1-e2)/|e1-e2|^2 | 0 | normal | normal.V0
-- Length stretch k: rebuild every record from (V0, e1, e2, normal) with X*k
-- (formulas checked against all 40 shipped records), and scale the grid
-- uniformly by k so each stretched triangle stays inside its cell lists.
-- Originals are kept per body and written back exactly at k = 1.
local FLIP_ARR_OFF, FLIP_BODY_OFF, TRI_FLOATS = 0x280, 0x78, 29
local flip_orig = {} -- [body] = snapshot

local function heap_ptr(p) return p and p > 0x1000000000 and p < 0x8000000000 and p % 8 == 0 end

local function body_parts(b)
    if not heap_ptr(b) then return nil end
    local g, tri = MemReadU64(b + 0x48), MemReadU64(b + 0x50)
    if not heap_ptr(g) or not heap_ptr(tri) or MemReadU64(g + 0x10) ~= tri then return nil end
    local n = MemReadU32(g + 0x18)
    if n < 1 or n > 4096 then return nil end
    local cell, inv = MemReadFloat(g + 0x20), MemReadFloat(g + 0x24)
    if not (cell > 0 and math.abs(cell * inv - 1) < 0.01) then return nil end
    return g, tri, n
end

local function find_flipper_bodies()
    local core = rawget(_G, "PFXCore")
    local S = core and core.get_S() or 0
    if S == 0 then return {} end
    local function at(off)
        local arr, n, cap = MemReadU64(S + off), MemReadU32(S + off + 8), MemReadU32(S + off + 12)
        if not heap_ptr(arr) or n < 1 or n > 8 or cap < n or cap > 64 then return nil end
        local out = {}
        for i = 0, n - 1 do
            local f = MemReadU64(arr + i * 8)
            if not heap_ptr(f) then return nil end
            local b = MemReadU64(f + FLIP_BODY_OFF)
            if not body_parts(b) then return nil end
            out[#out + 1] = b
        end
        return out
    end
    local ok, r = pcall(at, FLIP_ARR_OFF)
    if ok and r then return r end
    -- Layout moved (another build): find the array by its contents.
    for off = 0, 0x1000, 8 do
        ok, r = pcall(at, off)
        if ok and r then
            Log(string.format("%s: flipper array found at S+0x%X (was 0x%X)", TAG, off, FLIP_ARR_OFF))
            FLIP_ARR_OFF = off
            return r
        end
    end
    return {}
end

local function snapshot_body(b)
    local g, tri, n = body_parts(b)
    if not g then return nil end
    local s = { g = g, tri = tri, n = n, recs = {} }
    for i = 0, n * TRI_FLOATS - 1 do s.recs[i] = MemReadFloat(tri + i * 4) end
    s.g_r = MemReadFloat(g + 0x08)
    s.g_cell, s.g_inv = MemReadFloat(g + 0x20), MemReadFloat(g + 0x24)
    s.g_box = {}
    for i = 0, 5 do s.g_box[i] = MemReadFloat(g + 0x34 + i * 4) end
    s.b_r, s.b_inv = MemReadFloat(b + 0x40), MemReadFloat(b + 0x58)
    s.b_min = {}
    for i = 0, 2 do s.b_min[i] = MemReadFloat(b + 0x68 + i * 4) end
    return s
end

local function write_record(base, o, k)
    local V0 = { o[0] * k, o[1], o[2] }
    local e1 = { o[3] * k, o[4], o[5] }
    local e2 = { o[6] * k, o[7], o[8] }
    local nx, ny, nz = o[25] / k, o[26], o[27]
    local nl = math.sqrt(nx * nx + ny * ny + nz * nz)
    nx, ny, nz = nx / nl, ny / nl, nz / nl
    local function dot(a, b) return a[1] * b[1] + a[2] * b[2] + a[3] * b[3] end
    local a, bb, c = dot(e1, e1), dot(e1, e2), dot(e2, e2)
    local det = a * c - bb * bb
    if det == 0 then return end
    local w = { e1[1] - e2[1], e1[2] - e2[2], e1[3] - e2[3] }
    local ww = dot(w, w)
    local v = {}
    for i = 1, 3 do
        v[#v + 1] = V0[i]
    end
    for i = 1, 3 do v[#v + 1] = e1[i] end
    for i = 1, 3 do v[#v + 1] = e2[i] end
    for i = 1, 3 do v[#v + 1] = (c * e1[i] - bb * e2[i]) / det end
    for i = 1, 3 do v[#v + 1] = (a * e2[i] - bb * e1[i]) / det end
    for i = 1, 3 do v[#v + 1] = e1[i] / a end
    for i = 1, 3 do v[#v + 1] = e2[i] / c end
    for i = 1, 3 do v[#v + 1] = w[i] / ww end
    for i = 0, 23 do MemWriteFloat(base + i * 4, v[i + 1]) end
    MemWriteFloat(base + 25 * 4, nx)
    MemWriteFloat(base + 26 * 4, ny)
    MemWriteFloat(base + 27 * 4, nz)
    MemWriteFloat(base + 28 * 4, nx * V0[1] + ny * V0[2] + nz * V0[3])
end

local function stretch_body(b, k)
    local s = flip_orig[b]
    local g, tri = body_parts(b)
    if s and (s.g ~= g or s.tri ~= tri) then s = nil; flip_orig[b] = nil end -- reused memory
    if not s then
        if k == 1.0 then return true end
        s = snapshot_body(b)
        if not s then return false end
        flip_orig[b] = s
    end
    s.k = k
    local g = s.g
    for r = 0, s.n - 1 do
        local base = s.tri + r * TRI_FLOATS * 4
        if k == 1.0 then
            for i = 0, TRI_FLOATS - 1 do MemWriteFloat(base + i * 4, s.recs[r * TRI_FLOATS + i]) end
        else
            local o = {}
            for i = 0, TRI_FLOATS - 1 do o[i] = s.recs[r * TRI_FLOATS + i] end
            write_record(base, o, k)
        end
    end
    MemWriteFloat(g + 0x08, s.g_r * k)
    MemWriteFloat(g + 0x20, s.g_cell * k)
    MemWriteFloat(g + 0x24, s.g_inv / k)
    for i = 0, 5 do MemWriteFloat(g + 0x34 + i * 4, s.g_box[i] * k) end
    MemWriteFloat(b + 0x40, s.b_r * k)
    MemWriteFloat(b + 0x58, s.b_inv / k)
    for i = 0, 2 do MemWriteFloat(b + 0x68 + i * 4, s.b_min[i] * k) end
    if k == 1.0 then flip_orig[b] = nil end
    return true
end

-- Stretch every flipper of the current table to length factor k (1 = stock).
local function stretch_flipper_colliders(k)
    local bodies = find_flipper_bodies()
    local live, n = {}, 0
    for _, b in ipairs(bodies) do
        live[b] = true
        local cur = flip_orig[b]
        local holds = cur and cur.k == k and math.abs(MemReadFloat(b + 0x40) - cur.b_r * k) < 1e-5
        if not holds then
            local ok, done = pcall(stretch_body, b, k)
            if ok and done then n = n + 1 end
        else
            n = n + 1
        end
    end
    for b in pairs(flip_orig) do
        if not live[b] then flip_orig[b] = nil end -- table changed: bodies gone
    end
    return n, #bodies
end

local function apply_large_flippers()
    local sx_phys = cheats.large_flippers and FLIPPER_SCALE_X or 1.0
    local phys_n, phys_total = stretch_flipper_colliders(sx_phys)
    local flippers = collect_flipper_actors()

    if not flippers or #flippers == 0 then
        return false, "no flipper actors"
    end

    local sx = cheats.large_flippers and FLIPPER_SCALE_X or 1.0
    local scale = flipper_scale_vec(sx)

    -- Write the root's RelativeScale3D property directly. The game rotates the
    -- parent pivot every tick but never rewrites this child scale, so the
    -- property write persists and propagates on the next transform update.
    -- (UFunction setters taking an FVector, e.g. SetActorScale3D, are no-ops
    -- through Call() on this build — see the loader struct-param fix.)
    local ok_count = 0
    for _, f in ipairs(flippers) do
        if is_live(f) then
            pcall(function()
                local root = f:Call("K2_GetRootComponent")
                if not root then return end
                root:Set("RelativeScale3D", scale)
                refresh_component_transform(root)
                local actual = root:Get("RelativeScale3D")
                if actual and math.abs(actual[FLIPPER_LENGTH_AXIS] - sx) < 0.02 then
                    ok_count = ok_count + 1
                end
            end)
        end
    end

    stats.flipper_applies = stats.flipper_applies + ok_count
    return ok_count > 0 or phys_n > 0, string.format("flippers scaled=%d colliders=%d/%d %s=%.2f",
        ok_count, phys_n, phys_total, FLIPPER_LENGTH_AXIS, sx)
end

local function schedule_large_flipper_reapply_burst()
    if not cheats.large_flippers then return end
    local delays = { 100, 250, 500, 900, 1500 }
    for _, delay_ms in ipairs(delays) do
        ExecuteWithDelay(delay_ms, function()
            if cheats.large_flippers then
                pcall(apply_large_flippers)
            end
        end)
    end
end

-- The rendered obj_flipper roots keep a written scale (verified live), so this
-- is only a cheap safety net for table restarts that rebuild the actors. It
-- touches the four cached roots; never a UObject scan. Was a 16 ms loop that
-- cost up to ~2 s of game-thread time per 15 s.
local flipper_hold_active = false
local function start_flipper_hold()
    if flipper_hold_active then return end
    flipper_hold_active = true
    LoopAsync(500, function()
        if _G._PFX_CHEATS_GEN ~= CHEATS_GEN or not cheats.large_flippers then
            flipper_hold_active = false
            return true
        end
        -- Restarts rebuild the sim bodies at stock length; a few reads when unchanged.
        pcall(stretch_flipper_colliders, FLIPPER_SCALE_X)
        local actors = flipper_actor_cache.actors
        if not actors then return false end
        for _, f in ipairs(actors) do
            if is_live(f) then
                pcall(function()
                    local root = f:Call("K2_GetRootComponent")
                    if root then
                        local scale = root:Get("RelativeScale3D")
                        if scale and math.abs(scale[FLIPPER_LENGTH_AXIS] - FLIPPER_SCALE_X) > 0.01 then
                            root:Set("RelativeScale3D", flipper_scale_vec(FLIPPER_SCALE_X))
                            refresh_component_transform(root)
                        end
                    end
                end)
            end
        end
        return false
    end)
end

local function cheats_set_big_ball(enable)
    cheats.big_ball = not not enable
    if cheats.big_ball then start_big_ball_loop() end
    local ok, msg = apply_big_ball()
    return cheats.big_ball, (ok and msg) or ("pending: " .. tostring(msg))
end

local function cheats_toggle_big_ball()
    return cheats_set_big_ball(not cheats.big_ball)
end

local function cheats_set_large_flippers(enable)
    cheats.large_flippers = not not enable
    -- A length slider at 1.0 left FLIPPER_SCALE_X at 1.0, so turning the toggle
    -- on afterwards "succeeded" with no visible change. Enabling always means bigger.
    if cheats.large_flippers and FLIPPER_SCALE_X <= 1.0 then
        FLIPPER_SCALE_X = FLIPPER_SCALE_DEFAULT
    end
    if not cheats.large_flippers then
        -- HARD RESET: drop the actor cache so we re-find the CURRENT flippers before
        -- restoring scale 1.0. A stale cache (2s TTL) could miss flippers recreated by a
        -- table change and leave them stuck scaled = the "flippers broken" the user hit.
        flipper_actor_cache.actors = nil
    end
    local ok, msg = apply_large_flippers()
    if cheats.large_flippers then
        start_flipper_hold()
        schedule_large_flipper_reapply_burst()
    end
    return cheats.large_flippers, (ok and msg) or ("pending: " .. tostring(msg))
end

local function cheats_toggle_large_flippers()
    return cheats_set_large_flippers(not cheats.large_flippers)
end

local function get_flipper_scale_x()
    return FLIPPER_SCALE_X
end

-- Set flipper length (X scale, 1.0 = none/default, up to 5.0).
-- Immediately re-applies flipper scale if flippers are currently active.
local function set_flipper_length_x(val)
    val = math.max(1.0, math.min(FLIPPER_SCALE_MAX, tonumber(val) or 1.6))
    FLIPPER_SCALE_X = val
    if val > 1.0 then
        cheats.large_flippers = true
    else
        cheats.large_flippers = false
    end
    local ok, msg = apply_large_flippers()
    if cheats.large_flippers then start_flipper_hold() end
    return val, (ok and msg) or ("pending: " .. tostring(msg))
end

local function cheats_reset_scale()
    cheats.big_ball = false
    cheats.large_flippers = false
    flipper_actor_cache.actors = nil        -- re-find current flippers before restoring
    FLIPPER_SCALE_X = FLIPPER_SCALE_DEFAULT  -- back to the safe default
    local bok, bmsg = apply_big_ball()
    local fok, fmsg = apply_large_flippers()
    return (bok and fok), "reset ball=" .. tostring(bmsg) .. " flippers=" .. tostring(fmsg)
end

local function cheats_status_line()
    local drain_list = {}
    for k in pairs(DRAIN_STATES) do drain_list[#drain_list+1] = k end
    table.sort(drain_list)
    return string.format(
        "%s v1: ballsave=%s logstates=%s big_ball=%s large_flippers=%s | saves=%d end_blocked=%d states_seen=%d | apply(ball=%d,flipper=%d) | drain_states={%s}",
        TAG,
        tostring(cheats.infinite_ball_save),
        tostring(cheats.log_game_states),
        tostring(cheats.big_ball),
        tostring(cheats.large_flippers),
        stats.ball_saves,
        stats.game_end_blocked,
        stats.state_changes,
        stats.big_ball_applies,
        stats.flipper_applies,
        table.concat(drain_list, ",")
    )
end

-- ============================================================================
-- INFINITE BALL SAVE
-- Hook: PFXGameflowObject_PlayTable:OnGameStateChanged (BlueprintEvent)
-- Pre-hook fires BEFORE the BP graph runs — we can inspect the new state
-- and call SkipPrepareGameEnd() to cancel drain sequences.
-- ============================================================================

-- GFO_PlayTable_C OVERRIDES OnGameStateChanged/OnGameEnd with its own UFunctions,
-- so ProcessEvent dispatches the Blueprint override and a hook on the parent
-- PFXGameflowObject_PlayTable function never fires (states_seen stayed 0 on
-- PFX VR 1.13 for a whole session). Hook both; a short window de-duplicates a
-- transition reported through both functions.
local last_state_evt = { t = -1, s = -1 }
local function first_report(state)
    local now = os.clock()
    if state == last_state_evt.s and (now - last_state_evt.t) < 0.05 then return false end
    last_state_evt.t, last_state_evt.s = now, state
    return true
end
local last_end_evt = -1

local function on_game_state_changed(ctx, state_raw)
        V("OnGameStateChanged hook fired")
        local newState = 0
        pcall(function() newState = ReadU8(state_raw) end)
        if not first_report(newState) then return end
        stats.state_changes = stats.state_changes + 1

        if cheats.log_game_states then
            Log(TAG .. ": [GameState] -> " .. tostring(newState))
        end

        if cheats.infinite_ball_save and DRAIN_STATES[newState] then
            -- Try to skip prepare-game-end (cancels the drain sequence)
            local pt = nil
            pcall(function() pt = ctx end)
            if pt and is_live(pt) then
                local ok = pcall(function() pt:Call("SkipPrepareGameEnd") end)
                if ok then
                    -- Not a ball save: it only skips the game-end prompt. Real
                    -- saves are counted by the physics ball save.
                    stats.game_end_blocked = stats.game_end_blocked + 1
                    Log(TAG .. ": SkipPrepareGameEnd at state=" .. newState)
                end
            end
        end

        -- Reapply scale cheats after state transitions / ball respawns
        if cheats.big_ball then pcall(apply_big_ball) end
        if cheats.large_flippers then pcall(apply_large_flippers) end
end

for _, cls in ipairs({ "GFO_PlayTable_C", "PFXGameflowObject_PlayTable" }) do
    local ok = pcall(function()
        RegisterHook(cls .. ":OnGameStateChanged", on_game_state_changed)
    end)
    Log(TAG .. ": OnGameStateChanged hook on " .. cls .. ": " .. tostring(ok))
end

pcall(function()
    RegisterHook("GFO_PlayTable_C:OnTableRestart__DelegateSignature", function()
        -- Table restart recreates actors; re-apply active scale cheats shortly after
        ExecuteWithDelay(1200, function()
            if cheats.big_ball then pcall(apply_big_ball) end
            if cheats.large_flippers then pcall(apply_large_flippers) end
        end)
    end)
    Log(TAG .. ": OnTableRestart hook registered (scale reapply)")
end)

pcall(function()
    RegisterHook("GFO_PlayTable_C:OnTableStartBegin", function()
        -- BP table-start path (decompiled) recreates runtime actors; reapply shortly after
        ExecuteWithDelay(900, function()
            if cheats.big_ball then pcall(apply_big_ball) end
            if cheats.large_flippers then pcall(apply_large_flippers) end
        end)
    end)
    Log(TAG .. ": OnTableStartBegin hook registered (scale reapply)")
end)

pcall(function()
    RegisterHook("GFO_PlayTable_C:OnGameResumed", function()
        -- Resume path can rebuild/correct actor state; reapply active scales
        ExecuteWithDelay(400, function()
            if cheats.big_ball then pcall(apply_big_ball) end
            if cheats.large_flippers then pcall(apply_large_flippers) end
        end)
    end)
    Log(TAG .. ": OnGameResumed hook registered (scale reapply)")
end)

pcall(function()
    RegisterHook("GFO_PlayTable_C:BP_OnActivated", function()
        -- PlayTable activation grabs handlers and initializes runtime actors
        ExecuteWithDelay(1600, function()
            if cheats.big_ball then pcall(apply_big_ball) end
            if cheats.large_flippers then pcall(apply_large_flippers) end
        end)
    end)
    Log(TAG .. ": BP_OnActivated hook registered (scale reapply)")
end)

-- ============================================================================
-- PHYSICS BALL SAVE
-- SkipPrepareGameEnd only skips the game-over screen; it never returns a drained
-- ball (saves stayed 0 on PFX VR 1.13). This catches the ball itself: once an
-- in-play ball falls past the bottom flippers, between their pivots, it is put
-- back at the centre of the playfield before it reaches the outhole.
-- The zone comes from the table's own flipper actors, mapped into ball-struct
-- space through FingerMode's calibrated cabinet transform, so it works on any
-- table. Verified layout on Goat Simulator: pivots z=0.445, x -0.096..0.075;
-- drained balls cross z 0.55-0.62 at x ~ -0.01; trough balls sit at y -0.116.
-- ============================================================================
local DRAIN_MARGIN   = 0.09   -- m below the bottom flipper pivots = past the tips
local drain_zone     = { S = 0, next_try = 0, z = nil, xl = nil, xr = nil }
local save_cooldown  = {}     -- [ball_struct] = os.clock() of its last save

local function compute_drain_zone()
    local fm = rawget(_G, "PFX_FingerMode")
    if not fm or not fm.world_to_struct or not fm.is_calibrated then return nil end
    if not fm.is_calibrated() then return nil end
    local prefix = get_active_table_level_prefix()
    if not prefix then return nil end
    local pts = {}
    for _, a in ipairs(FindAllOf("StaticMeshActor", true) or {}) do
        local n, fn = "", ""
        pcall(function() n = tostring(a:GetName() or ""):lower() end)
        if n:find("flipper", 1, true) and not n:find("sensor", 1, true) then
            pcall(function() fn = tostring(a:GetFullName() or "") end)
            if fn:find(prefix, 1, true) then
                local w
                pcall(function() w = a:Call("K2_GetActorLocation") end)
                if w then
                    local x, _, z = fm.world_to_struct(w)
                    if x and math.abs(x) < 1 and math.abs(z) < 2 then pts[#pts + 1] = { x, z } end
                end
            end
        end
    end
    if #pts < 2 then return nil end
    local maxz = -1e9
    for _, p in ipairs(pts) do if p[2] > maxz then maxz = p[2] end end
    local xl, xr, n = 1e9, -1e9, 0
    for _, p in ipairs(pts) do
        if p[2] >= maxz - 0.03 then
            n = n + 1
            if p[1] < xl then xl = p[1] end
            if p[1] > xr then xr = p[1] end
        end
    end
    -- Need a left and a right flipper with a real gap between them.
    if n < 2 or (xr - xl) < 0.05 then return nil end
    return maxz + DRAIN_MARGIN, xl, xr
end

local physics_save_on = false
local function start_physics_ball_save()
    if physics_save_on then return end
    physics_save_on = true
    LoopAsync(16, function()
        if _G._PFX_CHEATS_GEN ~= CHEATS_GEN then physics_save_on = false; return true end
        if not cheats.infinite_ball_save then return false end
        local core = rawget(_G, "PFXCore")
        if not core then return false end
        local S = core.get_S()
        if not S or S == 0 then return false end
        local now = os.clock()
        if drain_zone.S ~= S then
            drain_zone.z = nil
            if now >= drain_zone.next_try then
                drain_zone.next_try = now + 2.0
                local z, xl, xr = compute_drain_zone()
                if z then
                    drain_zone.S, drain_zone.z, drain_zone.xl, drain_zone.xr = S, z, xl, xr
                    save_cooldown = {}
                    Log(string.format("%s: [BallSave] drain zone z>%.3f x %.3f..%.3f", TAG, z, xl, xr))
                end
            end
        end
        local zone_z = drain_zone.z
        if not zone_z then return false end
        core.each_ball(function(_, bs, h)
            if (MemReadU8(bs + 0xE2) & 0xFF) == 0 then return end   -- not the in-play ball
            if (MemReadU8(h + 0x4A) & 0xFF) ~= 0 then return end    -- held by a kicker
            local x, y, z = MemReadFloat(bs), MemReadFloat(bs + 4), MemReadFloat(bs + 8)
            if not (x == x and y == y and z == z) then return end
            if y < -0.05 then return end                               -- already in the trough
            if z < zone_z or x < drain_zone.xl - 0.01 or x > drain_zone.xr + 0.01 then return end
            if (now - (save_cooldown[bs] or -10)) < 0.5 then return end
            save_cooldown[bs] = now
            local vx0, vz0 = MemReadFloat(bs + 0x38), MemReadFloat(bs + 0x40)
            MemWriteFloat(bs + 0, 0.0)
            MemWriteFloat(bs + 4, y + 0.03)
            MemWriteFloat(bs + 8, 0.0)
            MemWriteFloat(bs + 0x38, 0.0)
            MemWriteFloat(bs + 0x3C, 0.0)
            MemWriteFloat(bs + 0x40, 0.0)
            stats.ball_saves = stats.ball_saves + 1
            local msg = string.format("t=%.2f bs=%X caught at (%.3f,%.3f,%.3f) v=(%.2f,%.2f)",
                now, bs, x, y, z, vx0, vz0)
            local ring = _G._PFX_BALLSAVE_LOG or {}
            _G._PFX_BALLSAVE_LOG = ring
            ring[#ring + 1] = msg
            if #ring > 50 then table.remove(ring, 1) end
            Log(TAG .. ": [BallSave] " .. msg .. " saves=" .. stats.ball_saves)
        end)
        return false
    end)
end
start_physics_ball_save()

-- Post-hook on OnGameEnd: if ball save enabled and game ends, restart
-- (catches cases where drain slipped through state hook)
for _, cls in ipairs({ "GFO_PlayTable_C", "PFXGameflowObject_PlayTable" }) do
pcall(function()
    RegisterHook(cls .. ":OnGameEnd", function(ctx)
        V("OnGameEnd hook fired, ballsave=%s", tostring(cheats.infinite_ball_save))
        if not cheats.infinite_ball_save then return end
        local now = os.clock()
        if (now - last_end_evt) < 0.05 then return end
        last_end_evt = now
        local pt = nil
        pcall(function() pt = ctx end)
        if pt and is_live(pt) then
            local ok = pcall(function() pt:Call("SkipPrepareGameEnd") end)
            if ok then
                stats.game_end_blocked = stats.game_end_blocked + 1
                Log(TAG .. ": [BallSave] OnGameEnd blocked (total=" .. stats.game_end_blocked .. ")")
            end
        end
    end)
    Log(TAG .. ": OnGameEnd hook registered on " .. cls)
end)
end

-- ============================================================================
-- WRIST MENU INJECTION (stub — hooks BP_WristMenu_C when it opens in-game)
-- This logs available entries and attempts to inject a Cheats tab.
-- ============================================================================
pcall(function()
    RegisterHook("BP_WristMenu_C:Open", function(ctx)
        V("BP_WristMenu_C:Open hook fired")
        Log(TAG .. ": [WristMenu] Opened — cheats available via bridge commands")
        -- Future: inject cheat entries into the wrist menu entries array
        -- For now just log so we can probe the menu structure
        pcall(function()
            local wm = ctx
            if not is_live(wm) then return end
            local wn = "?"
            pcall(function() wn = wm:GetName() end)
            Log(TAG .. ": [WristMenu] instance=" .. wn)
            force_wrist_menu_open_short(wm)
        end)
    end)
    Log(TAG .. ": WristMenu:Open hook registered")
end)

pcall(function()
    RegisterPreHook("BP_Pawn_Base_C:SetWristMenuEnabled", function(self, funcPtr, parms)
        if not wrist_guard.enabled then return end
        if not in_table_gameplay() then return end

        local now = os.clock()
        local dt = now - (wrist_guard.last_open_t or 0)
        if dt < 0 or dt > 2.2 then return end

        local bEnable = 1
        pcall(function() bEnable = ReadU8(parms) end)
        if bEnable == 0 then
            wrist_guard.blocked_close = wrist_guard.blocked_close + 1
            return "BLOCK"
        end
    end)
    Log(TAG .. ": Wrist menu close guard hook registered")
end)

-- ============================================================================
-- BRIDGE COMMANDS
-- ============================================================================

-- Toggle infinite ball save
pcall(function()
    RegisterCommand("cheats_ballsave", function(args)
        local enable = (args == nil or args == "" or args == "1" or args == "true")
        cheats_set_ballsave(enable)
        return TAG .. ": infinite_ball_save = " .. tostring(cheats.infinite_ball_save)
    end)
end)

-- Toggle state logging
pcall(function()
    RegisterCommand("cheats_logstates", function(args)
        local enable = (args == nil or args == "" or args == "1" or args == "true")
        cheats_set_logstates(enable)
        return TAG .. ": log_game_states = " .. tostring(cheats.log_game_states)
    end)
end)

-- Add/remove drain state numbers
pcall(function()
    RegisterCommand("cheats_drainstate", function(args)
        local n = tonumber(args)
        if not n then return "usage: cheats_drainstate <number>" end
        DRAIN_STATES[math.floor(n)] = true
        Log(TAG .. ": Added drain state " .. n)
        local states = {}
        for k in pairs(DRAIN_STATES) do states[#states+1] = k end
        table.sort(states)
        return TAG .. ": drain states = {" .. table.concat(states, ",") .. "}"
    end)
end)

-- Manual ball save trigger (call while in game if auto-hook misses)
pcall(function()
    RegisterCommand("cheats_saveball", function()
        local ok, msg = cheats_saveball()
        if ok then return TAG .. ": " .. msg end
        return TAG .. ": " .. msg
    end)
end)

-- Force restart current ball (if drain already happened)
pcall(function()
    RegisterCommand("cheats_restartball", function()
        local _, msg = cheats_restartball()
        return TAG .. ": " .. msg
    end)
end)

-- Pause/resume game
pcall(function()
    RegisterCommand("cheats_pause", function()
        local _, msg = cheats_pause_resume()
        return TAG .. ": " .. msg
    end)
end)

pcall(function()
    RegisterCommand("cheats_bigball", function(args)
        local enable = (args == nil or args == "" or args == "1" or args == "true")
        local on, msg = cheats_set_big_ball(enable)
        return TAG .. ": big_ball=" .. tostring(on) .. " | " .. tostring(msg)
    end)
end)

pcall(function()
    RegisterCommand("cheats_flippers", function(args)
        local enable = (args == nil or args == "" or args == "1" or args == "true")
        local on, msg = cheats_set_large_flippers(enable)
        return TAG .. ": large_flippers=" .. tostring(on) .. " | " .. tostring(msg)
    end)
end)

pcall(function()
    RegisterCommand("cheats_reapply_scale", function()
        local aok, amsg = apply_big_ball()
        local fok, fmsg = apply_large_flippers()
        return TAG .. ": reapply big_ball=" .. tostring(aok) .. "(" .. tostring(amsg) .. ")"
            .. " flippers=" .. tostring(fok) .. "(" .. tostring(fmsg) .. ")"
    end)
end)

pcall(function()
    RegisterCommand("cheats_reset_scale", function()
        local ok, msg = cheats_reset_scale()
        return TAG .. ": reset_scale ok=" .. tostring(ok) .. " | " .. tostring(msg)
    end)
end)

pcall(function()
    RegisterCommand("cheats_flipper_length", function(args)
        local val, msg = set_flipper_length_x(tonumber(args) or 1.0)
        return TAG .. ": flipper_length=" .. string.format("%.2f", val) .. " | " .. tostring(msg)
    end)
end)

pcall(function()
    RegisterCommand("cheats_probe_scale", function()
        return TAG .. ": " .. probe_scale_targets()
    end)
end)

-- Dump all unique actor class names present in GUObjectArray (run while in a table).
-- Use this to identify the real flipper actor class, then call cheats_set_flipper_class.
pcall(function()
    RegisterCommand("dump_actor_classes", function()
        local counts = {}
        local lines = {}
        local actors = collect_flipper_actors()
        if not actors or #actors == 0 then
            return "actor_classes(0): no flipper actors found"
        end

        for _, obj in ipairs(actors) do
            local cn = "?"
            local fn = "?"
            pcall(function() cn = tostring(obj:GetClass():GetName() or "?") end)
            pcall(function() fn = tostring(obj:GetFullName() or "?") end)
            counts[cn] = (counts[cn] or 0) + 1
            lines[#lines + 1] = string.format("%s :: %s", cn, fn)
        end

        local sorted = {}
        for cn, c in pairs(counts) do sorted[#sorted+1] = {cn, c} end
        table.sort(sorted, function(a, b) return a[1] < b[1] end)
        local summary = {}
        for _, v in ipairs(sorted) do
            summary[#summary+1] = string.format("%s x%d", v[1], v[2])
        end
        return "actor_classes(" .. #sorted .. "):\n"
            .. table.concat(summary, "\n")
            .. "\n---\n"
            .. table.concat(lines, "\n")
    end)
end)

-- Override the flipper class used by collect_flipper_actors().
-- Run dump_actor_classes first to find the right class name.
pcall(function()
    RegisterCommand("cheats_set_flipper_class", function(args)
        flipper_class_override = tostring(args or "")
        return TAG .. ": flipper_class_override=" .. tostring(flipper_class_override)
    end)
end)

-- Status dump
pcall(function()
    RegisterCommand("cheats_status", function()
        return cheats_status_line()
            .. string.format(" | wrist_guard=%s blocked=%d", tostring(wrist_guard.enabled), wrist_guard.blocked_close)
    end)
end)

pcall(function()
    RegisterCommand("cheats_wristguard", function(args)
        if args == "0" or args == "false" or args == "off" then
            wrist_guard.enabled = false
        elseif args == "1" or args == "true" or args == "on" or args == nil or args == "" then
            wrist_guard.enabled = true
        else
            wrist_guard.enabled = not wrist_guard.enabled
        end
        return TAG .. ": wrist_guard=" .. tostring(wrist_guard.enabled)
            .. " blocked=" .. tostring(wrist_guard.blocked_close)
    end)
end)

-- Global API for other mods (e.g. PFX_ModMenu)
PFX_Cheats = nil
_G.PFX_Cheats = {
    cheats = cheats,
    stats = stats,
    set_ball_save = cheats_set_ballsave,
    toggle_ball_save = cheats_toggle_ballsave,
    set_log_states = cheats_set_logstates,
    toggle_log_states = cheats_toggle_logstates,
    set_big_ball = cheats_set_big_ball,
    toggle_big_ball = cheats_toggle_big_ball,
    set_large_flippers = cheats_set_large_flippers,
    toggle_large_flippers = cheats_toggle_large_flippers,
    get_flipper_scale_x = get_flipper_scale_x,
    set_flipper_length_x = set_flipper_length_x,
    reset_scale = cheats_reset_scale,
    apply_big_ball = apply_big_ball,
    apply_large_flippers = apply_large_flippers,
    probe_scale_targets = probe_scale_targets,
    save_ball = cheats_saveball,
    restart_ball = cheats_restartball,
    pause_resume = cheats_pause_resume,
    status = cheats_status_line,
}
Log(TAG .. ": global API exported (_G.PFX_Cheats)")

-- Max all perks right now via CheatManager (works in-game)
pcall(function()
    RegisterCommand("cheats_maxperks", function()
        local cm = find_live("PFXCheatManager")
        if not cm then return "PFXCheatManager not found" end
        local ok = pcall(function() cm:Call("PFXDebug_TablePerkMaxAll") end)
        return TAG .. ": PFXDebug_TablePerkMaxAll ok=" .. tostring(ok)
    end)
end)

-- Max all masteries via CheatManager
pcall(function()
    RegisterCommand("cheats_maxmasteries", function()
        local cm = find_live("PFXCheatManager")
        if not cm then return "PFXCheatManager not found" end
        local ok = pcall(function() cm:Call("PFXDebug_TableMasteryMaxAll") end)
        return TAG .. ": PFXDebug_TableMasteryMaxAll ok=" .. tostring(ok)
    end)
end)

-- Unlock all collectibles via CheatManager
pcall(function()
    RegisterCommand("cheats_unlockall", function()
        local cm = find_live("PFXCheatManager")
        if not cm then return "PFXCheatManager not found" end
        local ok = pcall(function() cm:Call("PFXDebug_Collectibles_UnlockAll", false) end)
        return TAG .. ": PFXDebug_Collectibles_UnlockAll ok=" .. tostring(ok)
    end)
end)

-- Max all championship via CheatManager
pcall(function()
    RegisterCommand("cheats_maxchamp", function()
        local cm = find_live("PFXCheatManager")
        if not cm then return "PFXCheatManager not found" end
        local ok = pcall(function() cm:Call("PFXDebug_Championship_MaxAll") end)
        return TAG .. ": PFXDebug_Championship_MaxAll ok=" .. tostring(ok)
    end)
end)

Log(TAG .. ": v1 loaded — ball_save=" .. tostring(cheats.infinite_ball_save)
    .. " log_states=" .. tostring(cheats.log_game_states)
    .. " big_ball=" .. tostring(cheats.big_ball)
    .. " large_flippers=" .. tostring(cheats.large_flippers))
Log(TAG .. ": Bridge cmds: cheats_status, cheats_ballsave, cheats_saveball, cheats_restartball")
Log(TAG .. ": Bridge cmds: cheats_pause, cheats_logstates, cheats_drainstate <n>")
Log(TAG .. ": Bridge cmds: cheats_bigball 0|1, cheats_flippers 0|1, cheats_reapply_scale")
Log(TAG .. ": Bridge cmds: cheats_maxperks, cheats_maxmasteries, cheats_unlockall, cheats_maxchamp")
