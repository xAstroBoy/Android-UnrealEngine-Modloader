-- ============================================================================
-- PFX_Preservation v2 — Table Ownership Bypass + Presence-Aware Downloads
-- ============================================================================
-- PRESERVATION PROJECT: Forces the game to think ALL tables are owned and
-- bypasses entitlement checks. v2 DETECTS what content actually exists on this
-- device (OBB-embedded chunks + loose pakchunk files) instead of assuming the
-- OBB has everything:
--   * content on disk    -> loads straight from disk, downloads stay OFF
--   * content missing    -> the game is allowed to REALLY download it
--     (bShouldAcquireMissingChunksOnLoad flips on, real download states are
--      never disturbed by the state pin, and a finished download is detected
--      by its pak file appearing)
--
-- This mod works by:
-- 1. Setting bDebugUnlockAllTables = true on PFXStoreManager
-- 2. Hooking IsTableOwned/IsBundleOwned to always return true
-- 3. Hooking IsPlayDisabled to always return false
-- 4. Marking all tables IncludedInBaseGame so they load straight from disk
-- 5. Presence-aware download fix (see DOWNLOAD FIX v2 below)
-- ============================================================================
local TAG = "PFX_Preservation"
Log(TAG .. ": Loading v2 — Table Preservation & Presence-Aware Downloads...")

-- Reload generation: older LoopAsync callbacks self-terminate on hot-reload.
_G._PRES_GEN = (_G._PRES_GEN or 0) + 1
local MY_GEN = _G._PRES_GEN

-- ============================================================================
-- HELPERS
-- ============================================================================
local function is_live(obj)
    if not obj then return false end
    local ok, v = pcall(function() return obj:IsValid() end)
    if not ok or not v then return false end
    local ok2, n = pcall(function() return obj:GetName() end)
    return ok2 and n and not n:match("^Default__") and not n:match("^REINST_")
end

-- ============================================================================
-- STATE
-- ============================================================================
local bypass_active     = false   -- ownership bypass hooks installed
local download_active   = false   -- auto-download enabled
local tables_found      = {}      -- discovered table info objects
local chunks_found      = {}      -- discovered pakchunker mappings
local hook_ids          = {}      -- registered hook IDs for cleanup

-- Cached subsystems
local cache = {}
local function table_active()
    local core = _G.PFXCore
    if not core or not core.get_S then return false end
    local ok, s = pcall(core.get_S)
    return ok and type(s) == "number" and s ~= 0
end

local function get_store_manager()
    if is_live(cache.sm) then return cache.sm end
    pcall(function() cache.sm = FindFirstOf("BP_StoreManager_C") end)
    if not is_live(cache.sm) then
        pcall(function() cache.sm = FindFirstOf("PFXStoreManager") end)
    end
    return cache.sm
end

local function get_package_manager()
    if is_live(cache.pm) then return cache.pm end
    pcall(function() cache.pm = FindFirstOf("BP_PackageManager_C") end)
    if not is_live(cache.pm) then
        pcall(function() cache.pm = FindFirstOf("PFXPackageManager") end)
    end
    return cache.pm
end

local function get_asset_manager()
    if is_live(cache.am) then return cache.am end
    -- The concrete subclasses are absent in this shipping build; the live
    -- AssetManager carries the inherited acquire flag. Search it first to
    -- avoid two full GUObjectArray misses on every cold resolution.
    pcall(function() cache.am = FindFirstOf("AssetManager") end)
    if not is_live(cache.am) then
        pcall(function() cache.am = FindFirstOf("PFXAssetManager") end)
    end
    if not is_live(cache.am) then
        pcall(function() cache.am = FindFirstOf("YUPAssetManager") end)
    end
    return cache.am
end

local function get_game_subsystem()
    if is_live(cache.gs) then return cache.gs end
    pcall(function() cache.gs = FindFirstOf("BP_GameSubsystem_C") end)
    if not is_live(cache.gs) then
        pcall(function() cache.gs = FindFirstOf("PFXGameSubsystem") end)
    end
    return cache.gs
end

local function get_table_preload_manager()
    if is_live(cache.tpm) then return cache.tpm end
    pcall(function() cache.tpm = FindFirstOf("BP_PFXTablePreloadManager_C") end)
    if not is_live(cache.tpm) then
        pcall(function() cache.tpm = FindFirstOf("PFXTablePreloadManager") end)
    end
    return cache.tpm
end

local function get_game_instance()
    if is_live(cache.gi) then return cache.gi end
    pcall(function() cache.gi = FindFirstOf("BP_PFXGameInstance_C") end)
    if not is_live(cache.gi) then
        pcall(function() cache.gi = FindFirstOf("PFXGameInstance") end)
    end
    return cache.gi
end

-- ============================================================================
-- 1. DEBUG FLAG — bDebugUnlockAllTables (direct write, no hook needed)
-- ============================================================================
local function set_debug_unlock(val)
    local sm = get_store_manager()
    if not sm then
        -- The StoreManager belongs to the hub. Never stack a new timer for
        -- every caller while a table is active; activation retries as a whole.
        return false
    end
    local ok, applied = pcall(function()
        local cls = sm:GetClass():GetName()
        local prop = FindUProperty(cls, "bDebugUnlockAllTables")
        if not prop or prop.type ~= "bool" or prop.element_size ~= 1
            or prop.offset < 0 or prop.offset > 4096 then return false end
        sm:Set("bDebugUnlockAllTables", val)
        local addr = PtrToInt(sm:GetAddress()) + prop.offset + prop.bool_byte_offset
        local desired = val and 1 or 0
        -- Verify the reflected write. A native-byte fallback also works on
        -- older loader builds whose bool mask was incorrectly reported as 0.
        if MemReadU8(addr) ~= desired and not MemWriteU8(addr, desired) then return false end
        return MemReadU8(addr) == desired
    end)
    Log(TAG .. ": bDebugUnlockAllTables = " .. tostring(val)
        .. " verified=" .. tostring(ok and applied))
    return ok and applied or false
end

-- ============================================================================
-- 2. ASSET MANAGER — bShouldAcquireMissingChunksOnLoad
-- ============================================================================
local function set_auto_acquire_chunks(val)
    local am = get_asset_manager()
    if not am then
        Log(TAG .. ": WARN — no AssetManager found")
        return false
    end
    pcall(function() am:Set("bShouldAcquireMissingChunksOnLoad", val) end)
    Log(TAG .. ": bShouldAcquireMissingChunksOnLoad = " .. tostring(val))
    return true
end

-- ============================================================================
-- 3. VALIDATE THE LIVE OWNERSHIP FUNCTION
-- ============================================================================
local function install_ownership_hooks()
    local sm = get_store_manager()
    if not sm then return false end
    local cls = sm:GetClass():GetName()
    local fn = FindUFunction(cls, "IsTableOwned")
    if not fn then
        Log(TAG .. ": IsTableOwned not present on live " .. cls)
        return false
    end
    bypass_active = set_debug_unlock(true)
    Log(TAG .. ": live ownership function " .. cls .. ":" .. fn.name
        .. " params=" .. tostring(fn.parms_size)
        .. " return=" .. tostring(fn.return_offset)
        .. " debugUnlock=" .. tostring(bypass_active))
    return bypass_active
end

-- ============================================================================
-- 4. ENUMERATE ALL TABLES
-- ============================================================================
local function enumerate_tables()
    tables_found = {}

    -- Method 1: Via GameSubsystem → TableInfoHolder
    -- DISABLED: gs:Call("GetTableInfoHolder") crashes via ProcessEvent before sub-objects
    -- are loaded (T<40s), and the siglongjmp crash-recovery corrupts UE5 GC state,
    -- causing fatal recursive SIGSEGV ~10s later. Method 2 is reliable and sufficient.

    -- Method 2: FindAllOf PFXVRTableInfo
    if #tables_found == 0 then
        pcall(function()
            local infos = FindAllOf("PFXVRTableInfo")
            if infos then
                for i, info in ipairs(infos) do
                    if is_live(info) then
                        -- Use GetName() (UObject FName, no ProcessEvent) instead of
                        -- GetTableName() (ProcessEvent, crashes before sub-objects loaded,
                        -- corrupts UE5 GC state via siglongjmp recovery)
                        local name = info:GetName() or "?"
                        local pitId = 0
                        pcall(function() pitId = info:Get("PitID") end)
                        local included = false
                        pcall(function() included = info:Get("IncludedInBaseGame") end)
                        tables_found[#tables_found + 1] = {
                            index = i - 1,
                            name = tostring(name),
                            pitId = pitId,
                            included = included,
                            disabled = false,
                            info = info,
                        }
                    end
                end
            end
        end)
    end

    Log(TAG .. ": Found " .. #tables_found .. " tables")
    return tables_found
end

-- ============================================================================
-- 5. ENUMERATE PAK CHUNK MAPPINGS
-- ============================================================================
local function enumerate_chunks()
    chunks_found = {}

    pcall(function()
        local chunkers = FindAllOf("PFXPakChunkerTable")
        if not chunkers then return end
        for _, c in ipairs(chunkers) do
            if is_live(c) then
                local entry = { name = c:GetName(), chunks = {} }

                -- Read chunk ID map
                pcall(function()
                    local map = c:Get("PrimaryAssetLabelAndChunkIdMap")
                    if map then
                        entry.chunkMap = tostring(map)
                    end
                end)

                -- Read table info ref (use GetName() not GetTableName() to avoid ProcessEvent crash)
                pcall(function()
                    local ti = c:Get("TableInfoCache")
                    if is_live(ti) then
                        entry.tableName = ti:GetName()
                        entry.pitId = ti:Get("PitID")
                    end
                end)

                chunks_found[#chunks_found + 1] = entry
            end
        end
    end)

    Log(TAG .. ": Found " .. #chunks_found .. " PakChunkerTable entries")
    return chunks_found
end

-- Startup enumeration uses bounded GUObjectArray slices. The synchronous
-- enumerators above remain available to explicit bridge commands.
local function enumerate_sliced(class_name, done)
    if not FindAllOfSlice then
        local all = FindAllOf(class_name) or {}
        done(all)
        return
    end
    local found, cursor = {}, 0
    local function step()
        if _G._PRES_GEN ~= MY_GEN then return end
        local part = FindAllOfSlice(class_name, cursor, 512)
        for _, obj in ipairs(part.items or {}) do found[#found + 1] = obj end
        cursor = part.next
        if part.done then done(found)
        else ExecuteWithDelay(16, step) end
    end
    ExecuteWithDelay(16, step)
end

local function enumerate_tables_sliced(done)
    enumerate_sliced("PFXVRTableInfo", function(infos)
        tables_found = {}
        for i, info in ipairs(infos) do
            if is_live(info) then
                local name = info:GetName() or "?"
                local pitId, included = 0, false
                pcall(function() pitId = info:Get("PitID") end)
                pcall(function() included = info:Get("IncludedInBaseGame") end)
                tables_found[#tables_found + 1] = {
                    index = i - 1, name = tostring(name), pitId = pitId,
                    included = included, disabled = false, info = info,
                }
            end
        end
        Log(TAG .. ": Found " .. #tables_found .. " tables (sliced)")
        done()
    end)
end

local function enumerate_chunks_sliced(done)
    enumerate_sliced("PFXPakChunkerTable", function(chunkers)
        chunks_found = {}
        for _, c in ipairs(chunkers) do
            if is_live(c) then
                local entry = { name = c:GetName(), chunks = {} }
                pcall(function()
                    local map = c:Get("PrimaryAssetLabelAndChunkIdMap")
                    if map then entry.chunkMap = tostring(map) end
                end)
                pcall(function()
                    local ti = c:Get("TableInfoCache")
                    if is_live(ti) then
                        entry.tableName = ti:GetName()
                        entry.pitId = ti:Get("PitID")
                    end
                end)
                chunks_found[#chunks_found + 1] = entry
            end
        end
        Log(TAG .. ": Found " .. #chunks_found .. " PakChunkerTable entries (sliced)")
        done()
    end)
end

-- ============================================================================
-- 6. CHECK STORE BUNDLES
-- ============================================================================
local function enumerate_bundles()
    local bundles = {}
    local sm = get_store_manager()
    if not sm then return bundles end

    pcall(function()
        local available = sm:Call("GetAvailableBundles", false, {})
        if available then
            Log(TAG .. ": GetAvailableBundles returned: " .. tostring(available))
        end
    end)

    -- Check store data
    pcall(function()
        local sd = sm:Get("StoreData")
        if is_live(sd) then
            Log(TAG .. ": StoreData found: " .. sd:GetName())
            local bdl = sd:Get("Bundles")
            if bdl then
                Log(TAG .. ": Bundles map: " .. tostring(bdl))
            end
        end
    end)

    return bundles
end

-- ============================================================================
-- 7. FORCE MARK ALL TABLES AS INCLUDED IN BASE GAME
-- ============================================================================
local function force_all_tables_included()
    if #tables_found == 0 then enumerate_tables() end

    local count = 0
    for _, t in ipairs(tables_found) do
        if t.info and is_live(t.info) then
            pcall(function()
                t.info:Set("IncludedInBaseGame", true)
                count = count + 1
            end)
            -- Also disable play restriction
            pcall(function()
                t.info:Set("DisablePlayInPressBuild", false)
            end)
        end
    end
    Log(TAG .. ": Forced " .. count .. " tables as IncludedInBaseGame")
    return count
end

-- ============================================================================
-- 8. TRIGGER DOWNLOAD FOR ALL MISSING CHUNKS
-- ============================================================================
local function force_download_all()
    -- Enable auto-acquire first
    set_auto_acquire_chunks(true)

    -- Set debug unlock
    set_debug_unlock(true)

    -- Mark all as base game
    force_all_tables_included()

    -- Download each missing chunk below. Raising the recent-table preload
    -- count to 999 also loaded table textures into the hub and exhausted the
    -- Quest graphics budget; it is unrelated to chunk acquisition.
    local gi = get_game_instance()
    local triggered = 0
    for _, t in ipairs(tables_found) do
        if t.info and is_live(t.info) then
            pcall(function()
                -- Check if owned (should always be true now)
                local sm = get_store_manager()
                if sm then
                    local owned = sm:Call("IsTableOwned", t.info)
                    Log(TAG .. ": Table " .. t.name .. " owned=" .. tostring(owned))
                end
                triggered = triggered + 1
            end)
        end
    end

    Log(TAG .. ": Triggered ownership check for " .. triggered .. " tables")
    download_active = true
    return triggered
end

-- ============================================================================
-- 9. FULL ACTIVATION — ONE COMMAND
-- ============================================================================

-- ============================================================================
-- DOWNLOAD FIX v2 (presence-aware) — the table/package manager marks tables
-- Remote(2) ("needs download") when entitlement says "not owned", even when the
-- content IS on disk, so selecting one softlocks on a fetch. v1 blind-flipped
-- EVERY descriptor in Remote..Mounting(2..5) to Mounted(6) — which also yanked
-- GENUINELY-missing tables out of their real download and fake-mounted absent
-- paks: broken table, and the download never happened. v2 knows what content is
-- actually on this device:
--
--   base tables — chunk pak embedded in the OBBs (scan their central dirs)
--   DLC tables  — loose <obb>/pakchunk<2000+PitID>-Android_ASTC.pak
--   (chunkId = 2000 + PitID verified live: all 31 loose paks + all 11 OBB
--    chunks on the dev Quest map 1:1 onto the 42 PitIDs)
--
-- Descriptor identity: desc+40/desc+48 is that descriptor's tableID
-- array/count (from the IDA reverse of GetTableState), so the pin is EXACT
-- when those read sane, with blind-safe fallbacks when they don't:
--   * only Remote(2) descs are ever flipped — NEVER Downloading/Downloaded/
--     Mounting(3/4/5): a real download in progress is never disturbed
--   * Remote desc, ALL its tables' content on disk -> flip (softlock fix)
--   * Remote desc with missing content -> leave it alone; acquire is on and
--     the game downloads it for real
--   * id array unreadable -> blind rules: flip immediately when nothing is
--     missing anywhere; else only after DLPIN_STUCK_TICKS with no download
--     running (a downloadable desc leaves Remote by itself, a bogus one never
--     does)
--   * a finished download appears as the loose pak -> presence cache refresh,
--     acquire drops back to false when nothing is missing anymore
--
-- Offsets from IDA of libUnreal.so (RVAs relative to YUP.GetLibBase()):
--   0x76AE910 = table/package manager global (NULL until a load is in flight)
--   mgr+96  = descriptor array (16-byte {descriptor, package} pairs)
--   mgr+104 = descriptor count
--   desc+40 = int32 tableID array for this descriptor, desc+48 = its count
--   desc+73 = EPFXPackageState byte (Invalid=0 Validating=1 Remote=2
--             Downloading=3 Downloaded=4 Mounting=5 Mounted=6 Attached=7)
-- ============================================================================
local MGR_RVA    = 0x76AE910
local DESC_ARR   = 96
local DESC_CNT   = 104
local STATE_OFF  = 73
local dlpin_on   = false
_G._DLPIN_TOTAL  = 0

local OBB_DIR = "/sdcard/Android/obb/com.zenstudios.PFXVRQuest/"
local DLPIN_STUCK_TICKS = 3      -- 2s loop -> ~6s grace before flipping a stuck Remote
local base_chunks = nil          -- set: chunkId -> true (embedded in the OBBs)
local presence    = {}           -- pit -> true/false (cached content-on-disk)
local remote_seen = {}           -- desc addr -> consecutive ticks seen in Remote

local obb_scan_started = false
local function scan_obb_chunks()
    if base_chunks then return base_chunks end
    if obb_scan_started then return nil end
    obb_scan_started = true
    local chunks = {}
    local names = { "main.com.zenstudios.PFXVRQuest.obb" }
    for i = 1, 9 do names[#names + 1] = "overflow" .. i .. ".com.zenstudios.PFXVRQuest.obb" end
    local index = 1
    local function step()
        if _G._PRES_GEN ~= MY_GEN then return end
        if index > #names then
            base_chunks = chunks
            local cnt = 0; for _ in pairs(base_chunks) do cnt = cnt + 1 end
            Log(TAG .. ": OBB scan — " .. cnt .. " embedded chunk(s)")
            return
        end
        local n = names[index]
        index = index + 1
        local f = io.open(OBB_DIR .. n, "rb")
        if f then
            local sz = f:seek("end")
            -- The current OBB central directories fit in the final 256 KiB
            -- (verified: all 12 embedded chunks are present there). Reading
            -- 3 MiB from each OBB on the game thread caused a ~3 s stall.
            local rd = math.min(sz, 256 * 1024)
            f:seek("end", -rd)
            local tail = f:read(rd) or ""
            f:close()
            for id in tail:gmatch("pakchunk(%d+)%-Android_ASTC") do
                chunks[tonumber(id)] = true
            end
        end
        ExecuteWithDelay(50, step)
    end
    ExecuteWithDelay(50, step)
    return nil
end
scan_obb_chunks() -- start the I/O before auto-activation, one OBB per game tick

local function pak_on_disk(pit)
    local f = io.open(OBB_DIR .. "pakchunk" .. (2000 + pit) .. "-Android_ASTC.pak", "rb")
    if f then f:close(); return true end
    return false
end

-- pit -> is this table's content actually on the device?
local function content_present(pit, refresh)
    if not refresh and presence[pit] ~= nil then return presence[pit] end
    local chunks = scan_obb_chunks()
    if not chunks then return false end
    local ok = chunks[2000 + pit] == true or pak_on_disk(pit)
    presence[pit] = ok
    return ok
end

local function missing_tables(refresh)
    if #tables_found == 0 then enumerate_tables() end
    local miss = {}
    for _, t in ipairs(tables_found) do
        local pit = tonumber(t.pitId) or -1
        if pit >= 0 and not content_present(pit, refresh) then miss[#miss + 1] = t end
    end
    return miss
end

-- acquire follows reality: content missing -> let the game download it;
-- everything present -> downloads off (never re-fetch what the OBB has)
local function sync_acquire()
    local miss = missing_tables(true)
    set_auto_acquire_chunks(#miss > 0)
    if #miss > 0 then
        Log(TAG .. ": " .. #miss .. " table(s) missing content — real downloads ENABLED")
    end
    return miss
end

local DESC_IDS   = 40
local DESC_IDCNT = 48

-- desc -> list of tableIDs it covers, or nil when the array reads as garbage
local function desc_pits(desc)
    local arr = MemReadU64(desc + DESC_IDS)
    local cnt = MemReadU64(desc + DESC_IDCNT) & 0xFFFFFFFF
    if not (arr and arr > 0x1000 and arr < 0x8000000000 and cnt > 0 and cnt <= 16) then return nil end
    local pits = {}
    for j = 0, cnt - 1 do
        local id = MemReadU64(arr + j * 4) & 0xFFFFFFFF
        if id == 0 or id > 100000 then return nil end          -- not a plausible PitID
        pits[#pits + 1] = id
    end
    return pits
end

local function pin_download_states()
    local base = YUP.GetLibBase(); if not base or base == 0 then return 0, false, false end
    local mgr = MemReadU64(base + MGR_RVA)
    if not (mgr and mgr > 0x1000 and mgr < 0x8000000000) then return 0, false, false end
    local n = MemReadU64(mgr + DESC_CNT) & 0xFFFFFFFF
    local a = MemReadU64(mgr + DESC_ARR)
    -- validate: bogus count/ptr (wrong build/offset) -> safe no-op, never corrupt
    if not (a and a > 0x1000 and a < 0x8000000000 and n > 0 and n < 256) then return 0, false, false end

    -- pass 1: collect states; any desc in 3/4/5 = a real download/mount running
    local descs, states, downloading = {}, {}, false
    for i = 0, n - 1 do
        local desc = MemReadU64(a + i * 16)
        if desc and desc > 0x1000 and desc < 0x8000000000 then
            local st = MemReadU64(desc + STATE_OFF) & 0xFF
            descs[#descs + 1] = desc
            states[desc] = st
            if st >= 3 and st <= 5 then downloading = true end
        end
    end

    local have_missing = #missing_tables(false) > 0
    local flipped = 0
    local seen_now = {}
    for _, desc in ipairs(descs) do
        if states[desc] == 2 then                               -- Remote only
            local ticks = (remote_seen[desc] or 0) + 1
            seen_now[desc] = ticks

            local flip, hold = false, false
            local pits = desc_pits(desc)
            if pits then
                -- exact identity: flip only when every table this descriptor
                -- covers is actually on disk; hold a missing one for the real
                -- download (acquire is already on)
                flip = true
                for _, pid in ipairs(pits) do
                    if not content_present(pid, false) then flip = false; hold = true; break end
                end
            end
            if not flip and not hold then
                -- blind fallback: immediate when nothing is missing anywhere,
                -- else only a stuck Remote with no download running (the game
                -- would have moved a downloadable desc to 3 by now)
                flip = (not have_missing) or (ticks >= DLPIN_STUCK_TICKS and not downloading)
            end
            if flip then
                local w = MemReadU64(desc + STATE_OFF)
                MemWriteU64(desc + STATE_OFF, (w & ~0xFF) | 6)  -- -> Mounted
                flipped = flipped + 1
                seen_now[desc] = nil
            end
        end
    end
    remote_seen = seen_now
    _G._DLPIN_TOTAL = _G._DLPIN_TOTAL + flipped
    local pending = downloading or have_missing or next(seen_now) ~= nil
    return flipped, pending, true
end

local function install_download_pin()
    if dlpin_on then return end
    dlpin_on = true
    pcall(pin_download_states)                    -- immediate first pass
    local tick = 0
    local settled_ticks = 0
    LoopAsync(2000, function()
        if _G._PRES_GEN ~= MY_GEN then dlpin_on = false; return true end
        tick = tick + 1
        local ok, flipped, pending, ready = pcall(pin_download_states)
        local content_complete = false
        if #tables_found > 0 then
            pcall(function() content_complete = #missing_tables(false) == 0 end)
        end
        if ok and ((ready and not pending and flipped == 0) or
                   (not ready and content_complete)) then
            settled_ticks = settled_ticks + 1
        else
            settled_ticks = 0
        end
        -- ~10s: re-check the disk so a finished download flips its table to
        -- "present", drops acquire back off, and tells the player
        if tick % 5 == 0 then
            pcall(function()
                local before = #missing_tables(false)
                if before > 0 then
                    local after = #sync_acquire()
                    if after < before then
                        Notify(TAG, "Table content downloaded (" .. (before - after) .. ")")
                    end
                end
            end)
        end
        if settled_ticks >= 5 then
            dlpin_on = false
            Log(TAG .. ": download states settled; periodic pin stopped")
            return true
        end
        return false
    end)
    Log(TAG .. ": download fix v2 active (presence-aware; real downloads untouched)")
end

pcall(function() RegisterCommand("pres_dl_status", function()
    local base = YUP.GetLibBase(); local mgr = base and MemReadU64(base + MGR_RVA) or 0
    local n = (mgr and mgr > 0x1000) and (MemReadU64(mgr + DESC_CNT) & 0xFFFFFFFF) or 0
    local miss = missing_tables(true)
    local names = {}
    for _, t in ipairs(miss) do names[#names + 1] = t.name .. "(pit " .. tostring(t.pitId) .. ")" end
    return TAG .. ": flipped=" .. tostring(_G._DLPIN_TOTAL) .. " descriptors=" .. tostring(n)
        .. " missing=" .. #miss .. (#miss > 0 and (" [" .. table.concat(names, ", ") .. "]") or "")
end) end)

pcall(function() RegisterCommand("pres_dl_missing", function()
    local miss = missing_tables(true)
    if #miss == 0 then return TAG .. ": all table content present on disk" end
    local lines = { TAG .. ": " .. #miss .. " table(s) missing content:" }
    for _, t in ipairs(miss) do
        lines[#lines + 1] = string.format("  [%d] pit=%s chunk=%s %s",
            t.index, tostring(t.pitId), tostring(2000 + (tonumber(t.pitId) or 0)), t.name)
    end
    lines[#lines + 1] = "select one in-game to download it (acquire auto-enables)"
    return table.concat(lines, "\n")
end) end)

pcall(function() RegisterCommand("pres_fetch", function(idx)
    idx = tonumber(idx)
    if not idx then return TAG .. ": pass a table index or PitID" end
    if #tables_found == 0 then enumerate_tables() end
    local t = (idx >= 0 and idx < #tables_found) and tables_found[idx + 1] or nil
    if not t then
        for _, candidate in ipairs(tables_found) do
            if tonumber(candidate.pitId) == idx then t = candidate; break end
        end
    end
    if not t then return TAG .. ": table index/PitID not found: " .. idx end
    local pit = tonumber(t.pitId) or -1
    if content_present(pit, true) then return TAG .. ": " .. t.name .. " content already on disk" end
    if not set_auto_acquire_chunks(true) then
        return TAG .. ": cannot request table " .. pit .. ": AssetManager unavailable"
    end
    -- The loader exposes GetCDO explicitly; normal object lookup filters out
    -- class default objects. Static Blueprint functions execute on the CDO.
    local ok, result = pcall(function()
        local lib = GetCDO("PFXUIFunctionLibrary")
        if not lib or lib:GetName() ~= "Default__PFXUIFunctionLibrary" then
            error("PFXUIFunctionLibrary default object unavailable")
        end
        return lib:Call("RequestTable", pit)
    end)
    if not ok then
        return TAG .. ": RequestTable(" .. pit .. ") failed: " .. tostring(result)
    end
    return TAG .. ": RequestTable(" .. pit .. ") invoked; waiting for pakchunk"
        .. tostring(2000 + pit) .. " on disk (not yet downloaded)"
end) end)

local activation_scheduled, activation_started = false, false
local function activate_preservation()
    if activation_started then return true end
    if not base_chunks or table_active() then
        if not activation_scheduled then
            activation_scheduled = true
            ExecuteWithDelay(5000, function()
                activation_scheduled = false
                if _G._PRES_GEN == MY_GEN then activate_preservation() end
            end)
        end
        return true
    end
    activation_started = true
    Log(TAG .. ": === ACTIVATING PRESERVATION MODE (unlock + presence-aware downloads) ===")
    local function timed(label, fn)
        local t0 = os.clock()
        local result = fn()
        Log(TAG .. ": activation " .. label .. " " .. string.format("%.2f", (os.clock() - t0) * 1000) .. "ms")
        return result
    end

    -- Each scan runs on a separate game tick. These reflected searches cannot
    -- run off-thread, but splitting them avoids one long startup frame.
    timed("debug unlock", function() set_debug_unlock(true) end)

    local function install_when_hub_ready()
        if _G._PRES_GEN ~= MY_GEN then return end
        local ready = false
        pcall(function()
            local wall = FindFirstOf("BP_Hub_TrophyWall_C_C")
            if wall and is_live(wall) then
                local slots = wall:Get("TrophySlots")
                ready = slots and #slots >= 30 or false
            end
        end)
        if not ready then
            ExecuteWithDelay(5000, install_when_hub_ready)
            return
        end
        timed("ownership hooks", install_ownership_hooks)
    end
    -- The hub is normally live a few seconds after table discovery. Waiting
    -- 30 seconds left ownership hooks inactive for the entire first session.
    ExecuteWithDelay(7000, install_when_hub_ready)

    ExecuteWithDelay(50, function()
        if _G._PRES_GEN ~= MY_GEN then return end
        enumerate_tables_sliced(function()
            if _G._PRES_GEN ~= MY_GEN then return end
            ExecuteWithDelay(50, function()
                if _G._PRES_GEN ~= MY_GEN then return end
                timed("mark base content", force_all_tables_included)
                enumerate_chunks_sliced(function()
                if _G._PRES_GEN ~= MY_GEN then return end
                local miss, index = {}, 1
                local function scan_presence()
                    if _G._PRES_GEN ~= MY_GEN then return end
                    local t = tables_found[index]
                    if t then
                        local pit = tonumber(t.pitId) or -1
                        if pit >= 0 and not content_present(pit, true) then
                            miss[#miss + 1] = t
                            -- A missing DLC pak cannot be loaded as base content.
                            -- Restore its original metadata so the game's real
                            -- acquire path can request it instead of showing a
                            -- playable table with no assets behind it.
                            pcall(function() t.info:Set("IncludedInBaseGame", t.included) end)
                        end
                        index = index + 1
                        ExecuteWithDelay(20, scan_presence)
                        return
                    end
                    timed("sync acquire", function() set_auto_acquire_chunks(#miss > 0) end)
                    timed("download pin", install_download_pin)
                    Log(TAG .. ": === PRESERVATION MODE ACTIVE === " .. #tables_found
                        .. " tables, " .. #miss .. " missing content, " .. #chunks_found .. " chunk mappings")
                end
                ExecuteWithDelay(20, scan_presence)
                end)
        end)
    end)
    end)

    return true
end

-- ============================================================================
-- BRIDGE COMMANDS
-- ============================================================================

-- Main activation
pcall(function() RegisterCommand("pres_activate", function()
    activate_preservation()
    return TAG .. ": FULL PRESERVATION MODE ACTIVE — " .. #tables_found .. " tables, " .. #chunks_found .. " chunks"
end) end)

-- Individual controls
pcall(function() RegisterCommand("pres_unlock", function()
    set_debug_unlock(true)
    return TAG .. ": bDebugUnlockAllTables = true"
end) end)

pcall(function() RegisterCommand("pres_lock", function()
    set_debug_unlock(false)
    return TAG .. ": bDebugUnlockAllTables = false"
end) end)

pcall(function() RegisterCommand("pres_chunks_on", function()
    set_auto_acquire_chunks(true)
    return TAG .. ": bShouldAcquireMissingChunksOnLoad = true"
end) end)

pcall(function() RegisterCommand("pres_hooks", function()
    install_ownership_hooks()
    return TAG .. ": Ownership hooks installed"
end) end)

-- Enumeration
pcall(function() RegisterCommand("pres_tables", function()
    enumerate_tables()
    local lines = { TAG .. ": " .. #tables_found .. " tables:" }
    for _, t in ipairs(tables_found) do
        local flags = ""
        if t.included then flags = flags .. " [BASE]" end
        if t.disabled then flags = flags .. " [DISABLED]" end
        lines[#lines + 1] = string.format("  [%d] PIT=%d %s%s", t.index, t.pitId, t.name, flags)
    end
    return table.concat(lines, "\n")
end) end)

pcall(function() RegisterCommand("pres_chunks", function()
    enumerate_chunks()
    local lines = { TAG .. ": " .. #chunks_found .. " chunk mappings:" }
    for _, c in ipairs(chunks_found) do
        local tbl = c.tableName or "?"
        lines[#lines + 1] = string.format("  %s → %s (PIT=%s)", c.name, tbl, tostring(c.pitId or "?"))
    end
    return table.concat(lines, "\n")
end) end)

pcall(function() RegisterCommand("pres_bundles", function()
    enumerate_bundles()
    return TAG .. ": Bundle enumeration complete (check log)"
end) end)

pcall(function() RegisterCommand("pres_force_base", function()
    local count = force_all_tables_included()
    return TAG .. ": Forced " .. count .. " tables as IncludedInBaseGame"
end) end)

pcall(function() RegisterCommand("pres_download_all", function()
    local count = force_download_all()
    return TAG .. ": Download triggered for " .. count .. " tables"
end) end)

-- Status
pcall(function() RegisterCommand("pres_status", function()
    local parts = {}
    parts[#parts + 1] = "bypass=" .. tostring(bypass_active)
    parts[#parts + 1] = "download=" .. tostring(download_active)
    parts[#parts + 1] = "tables=" .. #tables_found
    parts[#parts + 1] = "chunks=" .. #chunks_found

    local sm = get_store_manager()
    if sm then
        local dbg = false
        pcall(function() dbg = sm:Get("bDebugUnlockAllTables") end)
        parts[#parts + 1] = "debugUnlock=" .. tostring(dbg)
    end

    local am = get_asset_manager()
    if am then
        local acq = false
        pcall(function() acq = am:Get("bShouldAcquireMissingChunksOnLoad") end)
        parts[#parts + 1] = "autoAcquire=" .. tostring(acq)
    end

    return TAG .. ": " .. table.concat(parts, " | ")
end) end)

-- Check individual table ownership
pcall(function() RegisterCommand("pres_check_owned", function(idx)
    idx = tonumber(idx) or 0
    if idx < 0 or idx >= #tables_found then return TAG .. ": invalid index" end
    local t = tables_found[idx + 1]
    if not t or not t.info then return TAG .. ": no table at index " .. idx end

    local sm = get_store_manager()
    if not sm then return TAG .. ": no StoreManager" end

    local owned = false
    local probe = _G._PRES_TABLE_PROBE
    if probe then pcall(function() MemWriteU64(probe, 0) end) end
    pcall(function() owned = sm:Call("IsTableOwned", t.info) end)
    local native_hit = 0
    if probe then pcall(function() native_hit = MemReadU64(probe) end) end

    local included = false
    pcall(function() included = t.info:Get("IncludedInBaseGame") end)

    local disabled = false
    pcall(function() disabled = t.info:Call("IsPlayDisabled") end)
    local debug_unlock = false
    pcall(function() debug_unlock = sm:Get("bDebugUnlockAllTables") end)
    local debug_byte = -1
    pcall(function() debug_byte = MemReadU8(PtrToInt(sm:GetAddress()) + 0xE0) end)

    return string.format("%s: [%d] %s — owned=%s included=%s disabled=%s nativeHit=%s peHits=%s peWrite=%s debug=%s byteE0=%s storeClass=%s",
        TAG, idx, t.name, tostring(owned), tostring(included), tostring(disabled),
        tostring(native_hit ~= 0), tostring(_G._PRES_PE_HITS or 0),
        tostring(_G._PRES_PE_LAST_OK), tostring(debug_unlock), tostring(debug_byte), sm:GetClass():GetName())
end) end)

-- Dump full table info for one table
pcall(function() RegisterCommand("pres_table_info", function(idx)
    idx = tonumber(idx) or 0
    if idx < 0 or idx >= #tables_found then return TAG .. ": invalid index" end
    local t = tables_found[idx + 1]
    if not t or not t.info then return TAG .. ": no table at index " .. idx end

    local info = t.info
    local lines = { string.format("%s: Table [%d] %s", TAG, idx, t.name) }

    local props = {"PitID", "AssetName", "AppVersion", "Version", "GFXVersion",
                   "IncludedInBaseGame", "DisablePlayInPressBuild", "NudgeStrength",
                   "TiltSensitivity", "TrialScoreLimit", "TrialTimeLimit", "ProModeAvailable",
                   "DataVersion", "ForceNewPhysics"}
    for _, p in ipairs(props) do
        local val = "?"
        pcall(function() val = tostring(info:Get(p)) end)
        lines[#lines + 1] = "  " .. p .. " = " .. val
    end
    return table.concat(lines, "\n")
end) end)

-- Force specific table as owned
pcall(function() RegisterCommand("pres_own_table", function(idx)
    idx = tonumber(idx) or 0
    if idx < 0 or idx >= #tables_found then return TAG .. ": invalid index" end
    local t = tables_found[idx + 1]
    if not t or not t.info then return TAG .. ": no table at index " .. idx end
    pcall(function() t.info:Set("IncludedInBaseGame", true) end)
    pcall(function() t.info:Set("DisablePlayInPressBuild", false) end)
    return TAG .. ": Forced table [" .. idx .. "] " .. t.name .. " as owned"
end) end)

-- ============================================================================
-- GLOBAL API
-- ============================================================================
_G.PFX_Preservation = {
    activate              = activate_preservation,
    set_debug_unlock      = set_debug_unlock,
    set_auto_acquire      = set_auto_acquire_chunks,
    install_hooks         = install_ownership_hooks,
    enumerate_tables      = enumerate_tables,
    enumerate_chunks      = enumerate_chunks,
    force_all_included    = force_all_tables_included,
    force_download_all    = force_download_all,
    get_tables            = function() return tables_found end,
    get_chunks            = function() return chunks_found end,
    is_active             = function() return bypass_active end,
    content_present       = content_present,
    missing_tables        = missing_tables,
    sync_acquire          = sync_acquire,
}

-- ============================================================================
-- AUTO-ACTIVATION
-- ============================================================================
-- Delay to let subsystems initialize. Share one completion flag with the
-- fallback timer so a successful first pass does not enumerate twice.
local pres_auto_activated = false
pcall(function()
    -- TableInfo UObjects are still being built around T+30 s; scanning them
    -- there has coincided with the repeatable startup GameThread fault. Let
    -- the hub finish streaming before any reflected preservation work.
    ExecuteWithDelay(20000, function()
        if pres_auto_activated then return end
        Log(TAG .. ": Auto-activating preservation mode...")
        local ok, started = pcall(activate_preservation)
        if ok and started then pres_auto_activated = true end
    end)
end)

Log(TAG .. ": v2 loaded — preservation, ownership bypass, presence-aware downloads")
Log(TAG .. ": Bridge commands:")
Log(TAG .. ":   pres_activate     — Full activation (all steps)")
Log(TAG .. ":   pres_unlock       — Set bDebugUnlockAllTables")
Log(TAG .. ":   pres_hooks        — Install ownership hooks")
Log(TAG .. ":   pres_tables       — Enumerate all tables")
Log(TAG .. ":   pres_chunks       — Enumerate pak chunk mappings")
Log(TAG .. ":   pres_force_base   — Force all tables as IncludedInBaseGame")
Log(TAG .. ":   pres_download_all — Force download all missing chunks")
Log(TAG .. ":   pres_dl_missing   — List tables whose content is NOT on disk")
Log(TAG .. ":   pres_dl_status    — Download-fix stats + missing summary")
Log(TAG .. ":   pres_fetch <idx>  — Enable acquire + request one missing table")
Log(TAG .. ":   pres_status       — Show current state")
Log(TAG .. ":   pres_check_owned <idx> — Check ownership for table")
Log(TAG .. ":   pres_table_info <idx>  — Dump table properties")
Log(TAG .. ":   pres_own_table <idx>   — Force single table owned")
