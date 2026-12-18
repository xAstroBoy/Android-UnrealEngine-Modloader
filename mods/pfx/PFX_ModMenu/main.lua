-- ============================================================================
-- PFX_ModMenu v15 — Native Settings Sidebar Integration (Zero-Freeze)
-- ============================================================================
-- Adds a dedicated "MODS" section directly into WBP_WristMenuSettings_C's
-- left Options sidebar (scrollable ButtonContainer) with 5 direct subpages
-- added cleanly to SubmenuSwitcher — leaving stock Legal & Personal Data
-- untouched and eliminating all sub-tab hacks:
--   * Gameplay  — transparent checkboxes (ClickMethod=2, real X/blank),
--                 inline Flipper Length slider + quick actions, Walk/Turn sliders
--   * Score     — bidirectional < Step > switcher + Add / Subtract / Reset
--   * Operator  — Williams ROM Operator Menu checkboxes + service buttons
--   * Unlock    — Max All, Fix Trophies, Preservation, Hub/Table Randomizer
--   * Debug     — lazily built 22-category native WidgetSwitcher cheat browser
-- Zero freeze: every page builds ONCE per Settings instance; tab clicks are
-- instant 0ms SubmenuSwitcher:SetActiveWidgetIndex() calls.
-- ============================================================================
local TAG = "PFX_ModMenu"
Log(TAG .. ": Loading v15...")

local syncing_guard = {}  -- [widget_addr_or_name] = true while programmatically syncing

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

local function ctx_name(obj)
    if not obj then return "" end
    local nm = ""
    pcall(function() local n = obj:GetName(); if n and n ~= "" then nm = n end end)
    if nm ~= "" then return nm end
    pcall(function()
        local inner = obj:get()
        if inner then
            local n = inner:GetName()
            if n and n ~= "" then nm = n end
        end
    end)
    return nm
end

local function ctx_obj(obj)
    if not obj then return nil end
    local ok1, v = pcall(function() return obj:IsValid() end)
    if ok1 and v then return obj end
    local ok2, inner = pcall(function() return obj:get() end)
    if ok2 and is_live(inner) then return inner end
    return nil
end

local function widget_address(obj)
    local inner = ctx_obj(obj)
    if not inner then return 0 end
    local ok, addr = pcall(function() return PtrToInt(inner:GetAddress()) end)
    return ok and addr or 0
end

local function set_button_text(btn, text)
    if not is_live(btn) then return false end
    ExecuteInGameThreadWithDelay(60, function()
        if is_live(btn) then pcall(function() btn:Call("SetTitleText", text) end) end
    end)
    return true
end

local function clear_button_icon(btn)
    if not is_live(btn) then return end
    pcall(function() btn:Set("Icon Texture", nil) end)
end

local function wrap_in_sizebox(pc, child, width)
    if not (is_live(pc) and is_live(child)) then return child end
    local sb = nil
    pcall(function() sb = NewObject("SizeBox", pc) end)
    if not is_live(sb) then return child end
    pcall(function() sb:Call("AddChild", child) end)
    if width and width > 0 then
        pcall(function() sb:Call("SetWidthOverride", width) end)
    end
    return sb
end

local function add_to_hbox_pair(hb, child)
    if not (is_live(hb) and is_live(child)) then return nil end
    local slot = nil
    pcall(function() slot = hb:Call("AddChildToHorizontalBox", child) end)
    if is_live(slot) then
        pcall(function() slot:Call("SetHorizontalAlignment", 0) end) -- HAlign_Fill
        pcall(function() slot:Call("SetVerticalAlignment", 2) end)   -- VAlign_Center
        pcall(function() slot:Set("Padding", { Left = 4.0, Top = 0.0, Right = 4.0, Bottom = 0.0 }) end)
    end
    return slot
end

local function add_to_vbox(vb, child, pad_top, pad_bot)
    if not (is_live(vb) and is_live(child)) then return nil end
    local slot = nil
    pcall(function() slot = vb:Call("AddChildToVerticalBox", child) end)
    if not is_live(slot) then
        pcall(function() slot = vb:Call("AddChild", child) end)
    end
    if is_live(slot) then
        pcall(function()
            slot:Set("Padding", { Left = 6.0, Top = pad_top or 3.0, Right = 6.0, Bottom = pad_bot or 3.0 })
        end)
    end
    return slot
end

-- Transparent checkbox body (RenderOpacity=0.0 keeps full hitbox) +
-- ClickMethod=2 (PreciseClick, matching WBP_Button_Base.Button inside ScrollBox).
local function style_transparent_checkbox(cb)
    if not is_live(cb) then return end
    pcall(function()
        local btn = cb:Get("Btn_Action")
        if is_live(btn) then
            pcall(function() btn:Call("SetClickMethod", 2) end)
            pcall(function() btn:Set("ClickMethod", 2) end)
        end
    end)
    pcall(function()
        local wt = cb:Get("WidgetTree")
        local root = is_live(wt) and wt:Get("RootWidget") or nil
        if not is_live(root) then return end
        local function walk(w, depth)
            if not is_live(w) or depth > 5 then return end
            local nm = ""
            pcall(function() nm = w:GetName() end)
            if nm == "Img_Button_BG" then
                pcall(function() w:Call("SetRenderOpacity", 0.0) end)
                return
            end
            local n = 0
            pcall(function() n = w:Call("GetChildrenCount") or 0 end)
            for i = 0, n - 1 do
                local ch = nil
                pcall(function() ch = w:Call("GetChildAt", i) end)
                if is_live(ch) then walk(ch, depth + 1) end
            end
        end
        walk(root, 0)
    end)
end

local function checkbox_visual_is_checked(cb)
    local is_chk = false
    pcall(function()
        local img = cb:Get("Img_CheckboxImage")
        local res = is_live(img) and img:Get("Brush").ResourceObject or nil
        if is_live(res) and res:GetName() == "T_Checkbox_Checked" then
            is_chk = true
        end
    end)
    return is_chk
end

local function apply_checkbox_state(cb, checked)
    if not is_live(cb) then return end
    local nm = ""
    pcall(function() nm = cb:GetName() end)
    local key = widget_address(cb)
    if key == 0 then key = nm end
    if key ~= 0 and key ~= "" then syncing_guard[key] = true end
    pcall(function()
        style_transparent_checkbox(cb)
        if checkbox_visual_is_checked(cb) ~= (not not checked) then
            cb:Call("SwitchCheck")
        end
        local img = cb:Get("Img_CheckboxImage")
        if is_live(img) then
            pcall(function() img:Call("SetRenderOpacity", checked and 1.0 or 0.65) end)
        end
    end)
    if key ~= 0 and key ~= "" then syncing_guard[key] = nil end
end

local function set_checkbox_visual(cb, text, checked)
    if not is_live(cb) then return false end
    ExecuteInGameThreadWithDelay(90, function()
        if not is_live(cb) then return end
        if text ~= nil then pcall(function() cb:Call("SetText", text) end) end
        if checked ~= nil then
            apply_checkbox_state(cb, checked)
        else
            style_transparent_checkbox(cb)
        end
    end)
    return true
end

local function brighten_switcher_arrows(sw)
    if not is_live(sw) then return end
    pcall(function() sw:Call("ShowArrows", true) end)
    pcall(function() sw:Call("SetWidgetEnabled", true) end)
    for _, nm in ipairs({ "ArrowLeft", "ArrowRight" }) do
        pcall(function()
            local arr = sw:Get(nm)
            if is_live(arr) then
                pcall(function() arr:Call("SetIsEnabled", true) end)
                pcall(function() arr:Call("SetVisibility", 0) end)
                pcall(function() arr:Call("SetRenderOpacity", 1.0) end)
            end
        end)
    end
end

local function set_switcher_text(sw, text, make_visible)
    if not is_live(sw) then return false end
    ExecuteInGameThreadWithDelay(70, function()
        if is_live(sw) then
            pcall(function() sw:Call("SetSwitcherText", text) end)
            brighten_switcher_arrows(sw)
            if make_visible ~= nil then
                pcall(function() sw:Call("SetVisibility", make_visible and 0 or 1) end)
            end
        end
    end)
    return true
end

-- ============================================================================
-- STATE
-- ============================================================================
local SIDEBAR_PAGES = {
    { id = "gameplay", label = "Gameplay"    },
    { id = "score",    label = "Score"       },
    { id = "operator", label = "Operator"    },
    { id = "unlock",   label = "Unlock"      },
    { id = "zendev",   label = "Zen Dev"     },
    { id = "tabledbg", label = "Table Debug" },
}

local ball_save_on  = true
local log_states_on = true

local action_buttons  = {} -- [idx] = { [key] = widget }
local score_footers   = {} -- [wname] = TextBlock footer showing live Current Score
local name_to_idx     = {} -- [widget:GetName()] = idx
local addr_to_idx     = {} -- [addr] = idx

-- Per-Settings-instance sidebar & page registry (survives across tabs, zero rebuilds!)
local inst_state      = {} -- [wname] = { settings=w, pages={[id]=sub_idx}, page_vbs={[id]=vb}, nav_btns={[id]=btn}, dbg_built={[cat]=bool} }
local nav_addr_to_ref = {} -- [addr] = { wname=..., page_id=..., dbg_cat=... }
local nav_name_to_ref = {} -- [name] = { wname=..., page_id=..., dbg_cat=... }

-- Debug action buttons (lazily built per category on first click!)
local debug_buttons   = {} -- [addr] = { id=..., label=..., widget=... }
local debug_btn_names = {} -- [name] = { id=..., label=..., widget=... }

local click_stats = { hits = 0, actions = 0, misses = 0, last_id = "", last_src = "" }

local function for_each_action_widget(idx, fn)
    local bucket = action_buttons[idx]
    if not bucket then return end
    for k, w in pairs(bucket) do
        if is_live(w) then fn(w) else bucket[k] = nil end
    end
end

-- ============================================================================
-- ACTIONS
-- ============================================================================
local SCORE_AMOUNTS = {
    { "10K",  10000 },
    { "100K", 100000 },
    { "1M",   1000000 },
    { "10M",  10000000 },
    { "100M", 100000000 },
    { "1B",   1000000000 },
    { "10B",  10000000000 },
    { "100B", 100000000000 },
}
local score_sel = 2 -- default: 100K

local function fmt_score(n)
    local s = tostring(math.floor(tonumber(n) or 0))
    local sign = ""
    if s:sub(1, 1) == "-" then sign = "-"; s = s:sub(2) end
    local res = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
    if res:sub(1, 1) == "," then res = res:sub(2) end
    return sign .. res
end

local function score_api() return rawget(_G, "PFX_ScoreControl") end
local function score_amt() return SCORE_AMOUNTS[score_sel][2] end
local function score_add_exact(amt, label_tag)
    local api = score_api()
    if not (api and api.add) then return "Not loaded" end
    if api.ready and not api.ready() then return "Play a table" end
    local ok, msg = api.add(amt)
    if ok then return label_tag .. " OK" end
    return label_tag .. ": " .. tostring(msg)
end
local function score_set_exact(val, label_tag)
    local api = score_api()
    if not (api and api.set) then return "Not loaded" end
    if api.ready and not api.ready() then return "Play a table" end
    local ok, msg = api.set(val)
    if ok then return label_tag .. " OK" end
    return label_tag .. ": " .. tostring(msg)
end
local function score_apply(sign)
    local tag = (sign > 0 and "+" or "-") .. SCORE_AMOUNTS[score_sel][1]
    return score_add_exact(sign * score_amt(), tag)
end

local ACTIONS = {

    -- == GAMEPLAY =============================================================
    {
        cat = "gameplay", pair = "p_ball_save", id = "ball_save", toggle = true, label = "Ball Save",
        fn = function(desired)
            local api = rawget(_G, "PFX_Cheats")
            if api and api.set_ball_save then
                ball_save_on = not not api.set_ball_save(desired)
                return "Ball Save: " .. (ball_save_on and "ON" or "OFF")
            end
            ball_save_on = desired
            return "Ball Save: " .. (ball_save_on and "ON" or "OFF")
        end,
    },
    {
        cat = "gameplay", pair = "p_ball_save", id = "cheat_saveball", label = "Save Now",
        fn = function()
            local api = rawget(_G, "PFX_Cheats")
            if api and api.save_ball then pcall(api.save_ball); return "Saved!" end
            return "Not loaded"
        end,
    },
    {
        cat = "gameplay", pair = "p_big_ball", id = "big_ball", toggle = true, label = "Big Ball",
        fn = function(desired)
            local api = rawget(_G, "PFX_Cheats")
            if api and api.set_big_ball then
                local on, msg = api.set_big_ball(desired)
                return "BigBall: " .. tostring(msg or on)
            end
            return "Not loaded"
        end,
    },
    {
        cat = "gameplay", pair = "p_big_ball", id = "reset_flippers", label = "Reset",
        fn = function()
            local api = rawget(_G, "PFX_Cheats")
            if api and api.reset_scale then pcall(api.reset_scale); return "Reset OK" end
            return "Not loaded"
        end,
    },
    {
        cat = "gameplay", pair = "p_flippers", id = "large_flippers", toggle = true, label = "Large Flippers",
        fn = function(desired)
            local api = rawget(_G, "PFX_Cheats")
            if api and api.set_large_flippers then
                local on, msg = api.set_large_flippers(desired)
                return "Flippers: " .. tostring(msg or on)
            end
            return "Not loaded"
        end,
    },
    {
        cat = "gameplay", pair = "p_flippers", id = "flipper_length", slider = true, inline_slider = true, label = "Flipper Length",
        min = 1.0, max = 2.5, step = 0.2,
        get_value = function()
            local api = rawget(_G, "PFX_Cheats")
            return (api and api.get_flipper_scale_x and api.get_flipper_scale_x()) or 1.0
        end,
        fn = function(val)
            local api = rawget(_G, "PFX_Cheats")
            if api and api.set_flipper_length_x then
                api.set_flipper_length_x(val)
                Log(TAG .. ": [slider] flipper_length=" .. string.format("%.2f", val))
            end
        end,
    },
    {
        cat = "gameplay", pair = "p_finger", id = "finger_mode", toggle = true, label = "Finger Mode",
        fn = function(desired)
            local api = rawget(_G, "PFX_FingerMode")
            if api and api.enable and api.disable then
                if desired then api.enable() else api.disable() end
                local on = desired
                if api.is_enabled then on = not not api.is_enabled() end
                return "Finger: " .. (on and "ON" or "OFF")
            end
            return "Not loaded"
        end,
    },
    {
        cat = "gameplay", pair = "p_finger", id = "finger_unstuck", label = "Unstuck",
        fn = function()
            local api = rawget(_G, "PFX_FingerMode")
            if api and api.unstuck then return "Unstuck: " .. tostring(api.unstuck()) end
            return "Not loaded"
        end,
    },
    {
        cat = "gameplay", id = "no_tilt", toggle = true, label = "No Tilt",
        fn = function(on)
            local api = rawget(_G, "PFX_NoTilt")
            if api then api.set_enabled(on); return "No Tilt: " .. tostring(on) end
            return "Unavailable"
        end,
    },
    {
        cat = "gameplay", id = "no_tunnel", toggle = true, label = "No Comfort Tunnel",
        fn = function(on)
            local api = rawget(_G, "PFX_Movement")
            if api then api.set_tunnel_off(on); return "No Tunnel: " .. tostring(on) end
            return "Unavailable"
        end,
    },
    {
        cat = "gameplay", id = "move_speed", slider = true, label = "Walk Speed",
        min = 200.0, max = 800.0, step = 50.0,
        get_value = function()
            local c = rawget(_G, "_MOVE_CFG")
            return (c and tonumber(c.SPEED)) or 400.0
        end,
        fn = function(val)
            local api = rawget(_G, "PFX_Movement")
            if api and api.set_speed then api.set_speed(val) end
            Log(TAG .. ": [slider] move_speed=" .. string.format("%.0f", val))
        end,
    },
    {
        cat = "gameplay", id = "turn_speed", slider = true, label = "Turn Speed",
        min = 50.0, max = 200.0, step = 25.0,
        get_value = function()
            local c = rawget(_G, "_MOVE_CFG")
            return (c and tonumber(c.ROT)) or 150.0
        end,
        fn = function(val)
            local api = rawget(_G, "PFX_Movement")
            if api and api.set_rot then api.set_rot(val) end
            Log(TAG .. ": [slider] turn_speed=" .. string.format("%.0f", val))
        end,
    },
    {
        cat = "gameplay", id = "cheat_logstates", toggle = true, label = "Log Game States",
        fn = function(desired)
            local api = rawget(_G, "PFX_Cheats")
            if api and api.set_log_states then
                log_states_on = not not api.set_log_states(desired)
                return "LogStates: " .. (log_states_on and "ON" or "OFF")
            end
            log_states_on = desired
            return "LogStates: " .. (log_states_on and "ON" or "OFF")
        end,
    },
    {
        cat = "gameplay", id = "cheat_pause", label = "Pause / Resume",
        fn = function()
            local api = rawget(_G, "PFX_Cheats")
            if api and api.pause_resume then return "Pause: " .. tostring(select(2, api.pause_resume())) end
            return "Not loaded"
        end,
    },
    {
        cat = "gameplay", id = "cheat_restartball", label = "Restart Ball",
        fn = function()
            local api = rawget(_G, "PFX_Cheats")
            if api and api.restart_ball then return "Restart: " .. tostring(select(2, api.restart_ball())) end
            return "Not loaded"
        end,
    },

    -- == SCORE (clean 2-column grid + live Current Score footer, no < >) ======
    {
        cat = "score", pair = "sc_add1", id = "score_p10k", label = "+ 10K",
        fn = function() return score_add_exact(10000, "+10K") end,
    },
    {
        cat = "score", pair = "sc_add1", id = "score_p100k", primary = true, label = "+ 100K",
        fn = function() return score_add_exact(100000, "+100K") end,
    },
    {
        cat = "score", pair = "sc_add2", id = "score_p1m", primary = true, label = "+ 1M",
        fn = function() return score_add_exact(1000000, "+1M") end,
    },
    {
        cat = "score", pair = "sc_add2", id = "score_p10m", label = "+ 10M",
        fn = function() return score_add_exact(10000000, "+10M") end,
    },
    {
        cat = "score", pair = "sc_add3", id = "score_p100m", label = "+ 100M",
        fn = function() return score_add_exact(100000000, "+100M") end,
    },
    {
        cat = "score", pair = "sc_add3", id = "score_p1b", label = "+ 1B",
        fn = function() return score_add_exact(1000000000, "+1B") end,
    },
    {
        cat = "score", pair = "sc_sub", id = "score_m100k", label = "- 100K",
        fn = function() return score_add_exact(-100000, "-100K") end,
    },
    {
        cat = "score", pair = "sc_sub", id = "score_m1m", label = "- 1M",
        fn = function() return score_add_exact(-1000000, "-1M") end,
    },
    {
        cat = "score", pair = "sc_util", id = "score_double", label = "Double (x2)",
        fn = function()
            local api = score_api()
            if not (api and api.total and api.add) then return "Not loaded" end
            if api.ready and not api.ready() then return "Play a table" end
            local ok, v = pcall(api.total)
            if not ok or not v or v <= 0 then return "Score is 0" end
            return score_add_exact(v, "x2")
        end,
    },
    {
        cat = "score", pair = "sc_util", id = "score_zero", label = "Reset = 0",
        fn = function() return score_set_exact(0, "Reset") end,
    },
    {
        cat = "score", pair = "sc_cap", id = "score_s11max", label = "99.9M (S11)",
        fn = function() return score_set_exact(99999999, "99.9M") end,
    },
    {
        cat = "score", pair = "sc_cap", id = "score_999m", label = "999,999,999",
        fn = function() return score_set_exact(999999999, "999M") end,
    },

    -- == OPERATOR (Zen DMD Operator Menu + Williams ROM Operator Menu) ========
    {
        cat = "operator", pair = "zop_open", id = "zop_enter_menu", primary = true, label = "Zen OpMenu Open",
        fn = function()
            local api = rawget(_G, "PFX_ZenTableDebug")
            if api and api.opmenu_open then return select(2, api.opmenu_open()) end
            return "Not loaded"
        end,
    },
    {
        cat = "operator", pair = "zop_open", id = "zop_exit_menu", label = "Zen OpMenu Exit",
        fn = function()
            local api = rawget(_G, "PFX_ZenTableDebug")
            if api and api.opmenu_exit then return select(2, api.opmenu_exit()) end
            return "Not loaded"
        end,
    },
    {
        cat = "operator", pair = "zop_nav1", id = "zop_nav_enter", label = "Zen DMD Enter",
        fn = function()
            local api = rawget(_G, "PFX_ZenTableDebug")
            if api and api.opmenu_nav then return select(2, api.opmenu_nav("enter")) end
            return "Not loaded"
        end,
    },
    {
        cat = "operator", pair = "zop_nav1", id = "zop_nav_back", label = "Zen DMD Back",
        fn = function()
            local api = rawget(_G, "PFX_ZenTableDebug")
            if api and api.opmenu_nav then return select(2, api.opmenu_nav("back")) end
            return "Not loaded"
        end,
    },
    {
        cat = "operator", pair = "zop_nav2", id = "zop_nav_left", label = "Zen DMD Left (-)",
        fn = function()
            local api = rawget(_G, "PFX_ZenTableDebug")
            if api and api.opmenu_nav then return select(2, api.opmenu_nav("left")) end
            return "Not loaded"
        end,
    },
    {
        cat = "operator", pair = "zop_nav2", id = "zop_nav_right", label = "Zen DMD Right (+)",
        fn = function()
            local api = rawget(_G, "PFX_ZenTableDebug")
            if api and api.opmenu_nav then return select(2, api.opmenu_nav("right")) end
            return "Not loaded"
        end,
    },
    {
        cat = "operator", pair = "zop_t1", id = "zop_lamp", label = "Lamp Test",
        fn = function()
            local api = rawget(_G, "PFX_ZenTableDebug")
            if api and api.open_tester then return select(2, api.open_tester("GUILightTester")) end
            return "Not loaded"
        end,
    },
    {
        cat = "operator", pair = "zop_t1", id = "zop_flasher", label = "Flasher Test",
        fn = function()
            local api = rawget(_G, "PFX_ZenTableDebug")
            if api and api.open_tester then return select(2, api.open_tester("GUIFlasherTester")) end
            return "Not loaded"
        end,
    },
    {
        cat = "operator", pair = "zop_t2", id = "zop_sound", label = "Sound Test",
        fn = function()
            local api = rawget(_G, "PFX_ZenTableDebug")
            if api and api.open_tester then return select(2, api.open_tester("GUISoundTester")) end
            return "Not loaded"
        end,
    },
    {
        cat = "operator", pair = "zop_t2", id = "zop_dmd", label = "DMD Anim Test",
        fn = function()
            local api = rawget(_G, "PFX_ZenTableDebug")
            if api and api.open_tester then return select(2, api.open_tester("GUIDotmatrixAnimTester")) end
            return "Not loaded"
        end,
    },
    -- == WILLIAMS ROM OPERATOR ================================================
    {
        cat = "operator", id = "op_mode", toggle = true,
        label = "ROM Operator (R-Stick)",
        fn = function(desired)
            local api = rawget(_G, "PFX_Operator")
            if not api then return "Not loaded" end
            local on = api.operator_mode and api.operator_mode(desired)
            return on and "Operator ON" or "Operator OFF"
        end,
    },
    {
        cat = "operator", id = "op_door", toggle = true,
        label = "Coin Door (Hold OPEN)",
        fn = function(desired)
            local api = rawget(_G, "PFX_Operator")
            if not api then return "Not loaded" end
            local on = api.door(desired)
            return "Coin Door: " .. (on and "OPEN" or "closed")
        end,
    },
    {
        cat = "operator", id = "op_enter", primary = true, label = "Service ENTER",
        fn = function()
            local api = rawget(_G, "PFX_Operator")
            if not api then return "Not loaded" end
            return "ENTER: " .. tostring(select(2, api.enter()))
        end,
    },
    {
        cat = "operator", id = "op_up", label = "Service + (Next)",
        fn = function()
            local api = rawget(_G, "PFX_Operator")
            if not api then return "Not loaded" end
            return "+: " .. tostring(select(2, api.up()))
        end,
    },
    {
        cat = "operator", id = "op_down", label = "Service - (Prev)",
        fn = function()
            local api = rawget(_G, "PFX_Operator")
            if not api then return "Not loaded" end
            return "-: " .. tostring(select(2, api.down()))
        end,
    },
    {
        cat = "operator", id = "op_esc", label = "Service ESCAPE",
        fn = function()
            local api = rawget(_G, "PFX_Operator")
            if not api then return "Not loaded" end
            return "ESC: " .. tostring(select(2, api.escape()))
        end,
    },
    {
        cat = "operator", id = "op_close", label = "Close Operator",
        fn = function()
            local api = rawget(_G, "PFX_Operator")
            if not api then return "Not loaded" end
            return "Closed: " .. tostring(select(2, api.release_all()))
        end,
    },

    -- == UNLOCK & RANDOMIZE ===================================================
    {
        cat = "unlock", id = "max_all", primary = true, label = "Max All + Unlock",
        fn = function()
            local api = rawget(_G, "PFX_Max")
            if api and api.run then pcall(api.run); return "MaxAll: done" end
            pcall(function()
                local cm = FindFirstOf("PFXCheatManager")
                if is_live(cm) then
                    cm:Call("PFXDebug_TablePerkMaxAll")
                    cm:Call("PFXDebug_TableMasteryMaxAll")
                    cm:Call("PFXDebug_Collectibles_UnlockAll", false)
                end
            end)
            return "MaxAll: done"
        end,
    },
    {
        cat = "unlock", id = "fix_trophies", label = "Fix Trophies",
        fn = function()
            local api = rawget(_G, "PFX_Max")
            if api and api.fix_trophies then
                local n = 0; pcall(function() n = api.fix_trophies() or 0 end)
                return "Trophies: " .. n
            end
            return "Not loaded"
        end,
    },
    {
        cat = "unlock", id = "pres_activate", label = "Table Preservation",
        fn = function()
            local api = rawget(_G, "PFX_Preservation")
            if not api then return "Unavailable" end
            if api.is_active and api.is_active() then return "Already active" end
            return "Active: " .. tostring(api.activate())
        end,
    },
    {
        cat = "unlock", id = "rand_all", label = "Randomize Hub",
        fn = function()
            local api = rawget(_G, "PFX_Rand")
            if api then local n = 0; pcall(function() n = api.scramble_all() or 0 end); return "Rand: " .. n end
            return "Not loaded"
        end,
    },
    {
        cat = "unlock", id = "rand_tables", label = "Randomize Tables",
        fn = function()
            local api = rawget(_G, "PFX_Rand")
            if api then pcall(api.scramble_tables); return "Done" end
            return "Not loaded"
        end,
    },
    {
        cat = "unlock", id = "rand_wall", label = "Randomize Walls",
        fn = function()
            local api = rawget(_G, "PFX_Rand")
            if api then local n = 0; pcall(function() n = api.scramble_cat(api.CAT_WALL) or 0 end); return "Walls: " .. n end
            return "Not loaded"
        end,
    },
    {
        cat = "unlock", id = "rand_floor", label = "Randomize Floors",
        fn = function()
            local api = rawget(_G, "PFX_Rand")
            if api then local n = 0; pcall(function() n = api.scramble_cat(api.CAT_FLOOR) or 0 end); return "Floors: " .. n end
            return "Not loaded"
        end,
    },
    {
        cat = "unlock", id = "rand_poster", label = "Randomize Posters",
        fn = function()
            local api = rawget(_G, "PFX_Rand")
            if api then local n = 0; pcall(function() n = api.scramble_cat(api.CAT_POSTER) or 0 end); return "Posters: " .. n end
            return "Not loaded"
        end,
    },
    {
        cat = "unlock", id = "rand_statue", label = "Randomize Statues",
        fn = function()
            local api = rawget(_G, "PFX_Rand")
            if api then local n = 0; pcall(function() n = api.scramble_cat(api.CAT_STATUE) or 0 end); return "Statues: " .. n end
            return "Not loaded"
        end,
    },
    {
        cat = "unlock", id = "rand_gadget", label = "Randomize Gadgets",
        fn = function()
            local api = rawget(_G, "PFX_Rand")
            if api then local n = 0; pcall(function() n = api.scramble_cat(api.CAT_GADGET) or 0 end); return "Gadgets: " .. n end
            return "Not loaded"
        end,
    },
    {
        cat = "unlock", id = "rand_hub", label = "Randomize Interior",
        fn = function()
            local api = rawget(_G, "PFX_Rand")
            if api then local n = 0; pcall(function() n = api.scramble_cat(api.CAT_HUB) or 0 end); return "Hub: " .. n end
            return "Not loaded"
        end,
    },

    -- == ZEN DEV (Hidden Engine & Dev Unlocks) ================================
    {
        cat = "zendev", id = "zen_godmode", toggle = true, label = "Zen God Mode (100% Save)",
        fn = function(desired)
            local api = rawget(_G, "PFX_ZenDev")
            if api and api.set_god_mode then
                local on = api.set_god_mode(desired)
                return "GodMode: " .. (on and "ON" or "OFF")
            end
            return "PFX_DevCheats not loaded"
        end,
    },
    {
        cat = "zendev", id = "zen_speed", slider = true, label = "Table Speed",
        min = 0.25, max = 2.0, step = 0.25,
        get_value = function()
            local api = rawget(_G, "PFX_ZenDev")
            return (api and api.get_table_speed and api.get_table_speed()) or 1.0
        end,
        fn = function(val)
            local api = rawget(_G, "PFX_ZenDev")
            if api and api.set_table_speed then api.set_table_speed(val) end
        end,
    },
    {
        cat = "zendev", id = "zen_hud", toggle = true, label = "HMD Debug HUD",
        fn = function(desired)
            local api = rawget(_G, "PFX_ZenDev")
            if api and api.set_debug_hud then
                local on = api.set_debug_hud(desired)
                return "DebugHUD: " .. (on and "ON" or "OFF")
            end
            return "PFX_DevCheats not loaded"
        end,
    },
    {
        cat = "zendev", pair = "zd_r1", id = "zen_pin_wrist", label = "Pin Wrist Menu",
        fn = function()
            local api = rawget(_G, "PFX_ZenDev")
            if api and api.pin_wrist_menu then return select(2, api.pin_wrist_menu()) end
            return "Not loaded"
        end,
    },
    {
        cat = "zendev", pair = "zd_r1", id = "zen_capsule", label = "VR Capsule",
        fn = function()
            local api = rawget(_G, "PFX_ZenDev")
            if api and api.toggle_capsule then return select(2, api.toggle_capsule()) end
            return "Not loaded"
        end,
    },
    {
        cat = "zendev", pair = "zd_r2", id = "zen_mrcam", label = "MR Test Cam",
        fn = function()
            local api = rawget(_G, "PFX_ZenDev")
            if api and api.toggle_mr_cam then return select(2, api.toggle_mr_cam()) end
            return "Not loaded"
        end,
    },
    {
        cat = "zendev", pair = "zd_r2", id = "zen_iso", label = "Table Isolate",
        fn = function()
            local api = rawget(_G, "PFX_ZenDev")
            if api and api.toggle_isolation then return select(2, api.toggle_isolation()) end
            return "Not loaded"
        end,
    },
    {
        cat = "zendev", id = "zen_romdbg", label = "Toggle ROM Debug",
        fn = function()
            local api = rawget(_G, "PFX_ZenDev")
            if api and api.toggle_rom_debug then return select(2, api.toggle_rom_debug()) end
            return "Not loaded"
        end,
    },
}

-- ============================================================================
-- ACTION HELPERS
-- ============================================================================
local function get_action_label(idx)
    local a = ACTIONS[idx]
    if not a then return "?" end
    if type(a.label) == "function" then return a.label() end
    return tostring(a.label)
end

local function action_toggle_state(idx)
    local a = ACTIONS[idx]
    if not a or not a.toggle then return false end
    local id = a.id
    local api = rawget(_G, "PFX_Cheats")
    if id == "ball_save" then
        if api and api.cheats then return not not api.cheats.infinite_ball_save end
        return ball_save_on
    elseif id == "big_ball" then
        return (api and api.cheats and not not api.cheats.big_ball) or false
    elseif id == "large_flippers" then
        return (api and api.cheats and not not api.cheats.large_flippers) or false
    elseif id == "finger_mode" then
        local fapi = rawget(_G, "PFX_FingerMode")
        if fapi then
            if fapi.is_enabled then local ok, v = pcall(fapi.is_enabled); if ok then return not not v end end
            if fapi.enabled ~= nil then return not not fapi.enabled end
        end
        return false
    elseif id == "cheat_logstates" then
        if api and api.cheats then return not not api.cheats.log_game_states end
        return log_states_on
    elseif id == "op_mode" then
        local oapi = rawget(_G, "PFX_Operator")
        if oapi and oapi.operator_on then local ok, v = pcall(oapi.operator_on); if ok then return not not v end end
        return false
    elseif id == "op_door" then
        local oapi = rawget(_G, "PFX_Operator")
        if oapi and oapi.door_on then local ok, v = pcall(oapi.door_on); if ok then return not not v end end
        return false
    elseif id == "no_tunnel" then
        local c = rawget(_G, "_MOVE_CFG"); return c and c.TUNNEL or false
    elseif id == "no_tilt" then
        local n = rawget(_G, "PFX_NoTilt")
        return n and n.is_enabled and n.is_enabled() or false
    elseif id == "zen_godmode" then
        local z = rawget(_G, "PFX_ZenDev")
        return z and z.is_god_mode and z.is_god_mode() or false
    elseif id == "zen_hud" then
        local z = rawget(_G, "PFX_ZenDev")
        return z and z.is_debug_hud and z.is_debug_hud() or false
    end
    return false
end

local function sync_checkbox_widgets(idx, widget)
    local checked = action_toggle_state(idx)
    if widget then apply_checkbox_state(widget, checked); return end
    for_each_action_widget(idx, function(w) apply_checkbox_state(w, checked) end)
end

local function sync_one_slider(entry, val)
    if not is_live(entry) then return end
    local nm = ""
    pcall(function() nm = entry:GetName() end)
    local key = widget_address(entry)
    if key == 0 then key = nm end
    if key ~= 0 and key ~= "" then syncing_guard[key] = true end
    pcall(function()
        local ok_direct = pcall(function() entry:Call("SetSliderValue", val) end)
        if not ok_direct then
            entry:Set("SelectedSliderValue", val)
            local wsl = entry:Get("Slider")
            if is_live(wsl) then pcall(function() wsl:Call("SetSliderValue", val) end) end
        end
    end)
    if key ~= 0 and key ~= "" then syncing_guard[key] = nil end
end

local function sync_slider_widgets(idx, val, skip_addr)
    for_each_action_widget(idx, function(w)
        if not skip_addr or widget_address(w) ~= skip_addr then sync_one_slider(w, val) end
    end)
end

local function refresh_score_footers()
    local txt = "CURRENT SCORE:  --"
    local api = score_api()
    if api and api.total then
        local ok, v = pcall(api.total)
        if ok and v ~= nil then txt = "CURRENT SCORE:  " .. fmt_score(v) end
    end
    for wname, tb in pairs(score_footers) do
        if is_live(tb) then
            pcall(function() tb:Call("SetText", txt) end)
        else
            score_footers[wname] = nil
        end
    end
end

local function refresh_dynamic_labels(except)
    refresh_score_footers()
    for i, act in ipairs(ACTIONS) do
        if i ~= except and not act.toggle and not act.slider and type(act.label) == "function" then
            local lbl = get_action_label(i)
            for_each_action_widget(i, function(w)
                if act.stepper then set_switcher_text(w, lbl, true)
                else set_button_text(w, lbl) end
            end)
        end
    end
end

local function sync_page_states(cat_id)
    refresh_dynamic_labels(nil)
    for i, a in ipairs(ACTIONS) do
        if a.cat == cat_id then
            if a.toggle then
                sync_checkbox_widgets(i)
            elseif a.slider and a.get_value then
                local ok, cv = pcall(a.get_value)
                if ok and type(cv) == "number" then sync_slider_widgets(i, cv) end
            end
        end
    end
end

local function dispatch_action(idx, source, clicked_widget)
    local a = ACTIONS[idx]
    if not a or a.slider then return end

    click_stats.actions = click_stats.actions + 1
    click_stats.last_id  = a.id
    click_stats.last_src = source

    if a.stepper then
        local result = "?"
        pcall(function() result = tostring(a.step(1) or get_action_label(idx)) end)
        Log(TAG .. ": [" .. source .. "] [" .. a.id .. "] -> " .. result)
        refresh_dynamic_labels(nil)
        return
    end

    local result = "?"
    local ok = pcall(function()
        local desired = a.toggle and not action_toggle_state(idx) or nil
        result = tostring(a.fn(desired) or get_action_label(idx))
    end)
    if not ok then result = "ERROR" end

    Log(TAG .. ": [" .. source .. "] [" .. a.id .. "] -> " .. result)

    if a.toggle then
        sync_checkbox_widgets(idx)
    else
        local max_len = a.pair and 16 or 28
        local short_res = (#result > max_len) and (result:sub(1, max_len - 2) .. "..") or result
        local updated_clicked = false
        local caddr = clicked_widget and widget_address(clicked_widget) or 0
        for_each_action_widget(idx, function(b)
            set_button_text(b, short_res)
            if caddr ~= 0 and widget_address(b) == caddr then updated_clicked = true end
        end)
        if not updated_clicked and is_live(clicked_widget) then
            set_button_text(clicked_widget, short_res)
        end
        pcall(function()
            ExecuteWithDelay(1800, function()
                local lbl = get_action_label(idx)
                local reset_clicked = false
                for_each_action_widget(idx, function(b)
                    set_button_text(b, lbl)
                    if caddr ~= 0 and widget_address(b) == caddr then reset_clicked = true end
                end)
                if not reset_clicked and is_live(clicked_widget) then
                    set_button_text(clicked_widget, lbl)
                end
            end)
        end)
    end
    refresh_dynamic_labels(idx)
end

local function dispatch_stepper(idx, dir, source)
    local a = ACTIONS[idx]
    if not (a and a.stepper and a.step) then return end
    click_stats.actions = click_stats.actions + 1
    click_stats.last_id  = a.id
    click_stats.last_src = source
    local result = "?"
    pcall(function() result = tostring(a.step(dir) or get_action_label(idx)) end)
    Log(TAG .. ": [" .. source .. "] [" .. a.id .. "] (" .. (dir > 0 and "+" or "-") .. ") -> " .. result)
    refresh_dynamic_labels(nil)
end

-- ============================================================================
-- DEBUG CATEGORY PAGES (Each category exposed directly in scrollable sidebar,
-- lazily populated on first click of THAT category — 0ms lag!)
-- ============================================================================
local function ensure_debug_cat_built(wname, cat)
    local st = inst_state[wname]
    if not st or not is_live(st.settings) then return end
    if st.dbg_built and st.dbg_built[cat] then return end
    local page_id = "dbg:" .. cat
    local tvb = st.page_vbs and st.page_vbs[page_id]
    if not is_live(tvb) then return end
    local api = rawget(_G, "PFX_NativeCheats")
    local list = api and api.categories and api.categories[cat]
    if not (list and #list > 0) then return end
    local pc = nil
    pcall(function() pc = FindFirstOf("BP_PlayerController_C") end)
    if not is_live(pc) then return end

    st.dbg_built[cat] = true
    pcall(function() tvb:Call("ClearChildren") end)

    local build_gen = _G._PFX_MODMENU_GEN
    for index, action in ipairs(list) do
        ExecuteInGameThreadWithDelay(math.floor((index - 1) / 5) * 16, function()
            if _G._PFX_MODMENU_GEN ~= build_gen or not is_live(tvb) then return end
            local btn = nil
            pcall(function() btn = CreateWidget("WBP_Button_Default_C", pc) end)
            if not is_live(btn) then return end
            add_to_vbox(tvb, btn, 3.0, 3.0)
            clear_button_icon(btn)
            local short_lbl = (#action.label > 28) and (action.label:sub(1, 26) .. "..") or action.label
            set_button_text(btn, short_lbl)
            local addr = widget_address(btn)
            local nm = ""
            pcall(function() nm = btn:GetName() end)
            local info = { id = action.id, label = short_lbl, widget = btn }
            if addr ~= 0 then debug_buttons[addr] = info end
            if nm ~= "" then debug_btn_names[nm] = info end
        end)
    end
    Log(TAG .. ": Debug category [" .. cat .. "] built lazily on " .. wname .. " (" .. #list .. " actions)")
end

local function debug_click(info)
    local api = rawget(_G, "PFX_NativeCheats")
    if not (api and api.run and info and info.id) then return end
    click_stats.actions = click_stats.actions + 1
    click_stats.last_id  = info.id
    click_stats.last_src = "debug"
    local ran, ok, message = pcall(api.run, info.id)
    Log(TAG .. ": DEBUG [" .. info.id .. "] -> " .. tostring(ran and ok) .. " " .. tostring(message))
    if is_live(info.widget) then
        local feedback = ran and ok and ("OK: " .. tostring(message or info.label))
            or ("ERR: " .. tostring(message or "failed"))
        set_button_text(info.widget, feedback:sub(1, 28))
        ExecuteInGameThreadWithDelay(2000, function()
            if is_live(info.widget) then set_button_text(info.widget, info.label) end
        end)
    end
end

-- ============================================================================
-- SIDEBAR + SUBPAGE INSTALLATION (ONCE PER WBP_WristMenuSettings_C INSTANCE!)
-- ============================================================================
local function enable_button_drag_scroll(btn)
    if not is_live(btn) then return end
    pcall(function()
        local bbase = btn:Get("WBP_Button_Base")
        local ub = is_live(bbase) and bbase:Get("Button") or nil
        if is_live(ub) then
            pcall(function() ub:Call("SetClickMethod", 2) end) -- PreciseClick
            pcall(function() ub:Call("SetTouchMethod", 2) end) -- PreciseTap (allows drag-scroll over button!)
            pcall(function() ub:Set("ClickMethod", 2) end)
            pcall(function() ub:Set("TouchMethod", 2) end)
        end
    end)
end

local function ensure_sidebar_layout(settings, pc)
    local lb = nil
    pcall(function() lb = settings:Get("WBP_Button_Legal") end)
    if not is_live(lb) then return nil end
    local bc = nil
    pcall(function() bc = lb:Call("GetParent") end)
    if not is_live(bc) then return nil end

    -- Clean any previous MODS children we appended to ButtonContainer
    local bc_cnt = bc:Call("GetChildrenCount") or 0
    for i = bc_cnt - 1, 15, -1 do
        local ch = bc:Call("GetChildAt", i)
        if is_live(ch) then pcall(function() ch:Call("RemoveFromParent") end) end
    end

    -- Enable PreciseTap on all stock sidebar buttons so hold-drag scrolls smoothly
    for i = 0, (bc:Call("GetChildrenCount") or 0) - 1 do
        local ch = bc:Call("GetChildAt", i)
        if is_live(ch) and ch:GetClass():GetName() == "WBP_Button_Default_C" then
            enable_button_drag_scroll(ch)
        end
    end

    local par = nil
    pcall(function() par = bc:Call("GetParent") end)
    if not is_live(par) then return nil end

    local rescued_title = nil
    -- Unwrap any previous wrapper (ScrollBox, root_vb, inner_vb) back to Overlay_2
    -- so ScrollBoxExtended sits DIRECTLY inside Overlay_2 with true Fill height.
    if par:GetClass():GetName() ~= "Overlay" then
        local cur = par
        local ov = nil
        local top_wrapper = nil
        for _ = 1, 5 do
            if not is_live(cur) then break end
            local p = cur:Call("GetParent")
            if is_live(p) and p:GetClass():GetName() == "Overlay" then
                ov = p
                top_wrapper = cur
                break
            end
            cur = p
        end
        if is_live(ov) and is_live(top_wrapper) then
            if top_wrapper:GetClass():GetName() == "VerticalBox" then
                local c0 = top_wrapper:Call("GetChildAt", 0)
                if is_live(c0) and c0:GetClass():GetName() == "HorizontalBox" then
                    rescued_title = c0
                end
            end
            pcall(function() bc:Call("RemoveFromParent") end)
            if is_live(rescued_title) then
                pcall(function() rescued_title:Call("RemoveFromParent") end)
            end
            pcall(function() top_wrapper:Call("RemoveFromParent") end)
            par = ov
        end
    end

    if par:GetClass():GetName() == "Overlay" then
        local sb = nil
        pcall(function() sb = NewObject("ScrollBoxExtended", pc) end)
        if not is_live(sb) then pcall(function() sb = NewObject("ScrollBox", pc) end) end
        local inner_vb = nil
        pcall(function() inner_vb = NewObject("VerticalBox", pc) end)
        local mods_vb = nil
        pcall(function() mods_vb = NewObject("VerticalBox", pc) end)

        if is_live(sb) and is_live(inner_vb) and is_live(mods_vb) then
            pcall(function() bc:Call("RemoveFromParent") end)

            -- Configure ScrollBoxExtended to match SubmenuScrollBoxExtended's instant feel
            pcall(function() sb:Set("bAllowRightClickDragScrolling", true) end)
            pcall(function() sb:Set("bAllowOverscroll", true) end)
            pcall(function() sb:Set("bAnimateWheelScrolling", false) end)
            pcall(function() sb:Call("SetAnimInterpTimeBP", 0.0) end)
            pcall(function() sb:Set("ConsumeMouseWheel", 1) end) -- Always (isolate from right subpage)
            pcall(function() sb:Set("WheelScrollMultiplier", 4.0) end)
            pcall(function() sb:Call("SetScrollBarVisibility", 0) end)
            pcall(function() sb:Call("SetAlwaysShowScrollbar", true) end)
            -- Also isolate the right-hand SubmenuScrollBoxExtended so it never leaks scroll to the left
            local rsb = nil
            pcall(function()
                local hdr = settings:Get("CreditsStudiosHeader")
                local ov3 = is_live(hdr) and hdr:Call("GetParent"):Call("GetChildAt", 2) or nil
                rsb = is_live(ov3) and ov3:Call("GetChildAt", 0) or nil
                if is_live(rsb) then rsb:Set("ConsumeMouseWheel", 1) end
            end)

            if is_live(rescued_title) then
                pcall(function() inner_vb:Call("AddChild", rescued_title) end)
            end
            pcall(function() inner_vb:Call("AddChild", mods_vb) end)
            pcall(function() inner_vb:Call("AddChild", bc) end)
            pcall(function() sb:Call("AddChild", inner_vb) end)

            local ov_slot = nil
            pcall(function() ov_slot = par:Call("AddChildToOverlay", sb) end)
            if not is_live(ov_slot) then pcall(function() ov_slot = par:Call("AddChild", sb) end) end
            if is_live(ov_slot) then
                pcall(function() ov_slot:Call("SetHorizontalAlignment", 0) end) -- Fill
                pcall(function() ov_slot:Call("SetVerticalAlignment", 0) end)   -- Fill
            end
            return mods_vb, sb, rsb
        end
    end

    return bc, nil, nil
end

-- Dynamic Table Debug buttons (lazily built per Zen table on click!)
local tabledbg_buttons   = {} -- [addr] = { kind="dk"|"refresh"|"save"|"load"|"opopen"|"opexit", dk_addr=..., label=..., widget=..., wname=... }
local tabledbg_btn_names = {}

local function ensure_table_debug_built(wname, force)
    local st = inst_state[wname]
    if not st or not is_live(st.settings) then return end
    local tvb = st.page_vbs and st.page_vbs["tabledbg"]
    if not is_live(tvb) then return end
    local api = rawget(_G, "PFX_ZenTableDebug")
    local cur_S = (api and api.get_S and api.get_S()) or 0
    if not force and st.tabledbg_S == cur_S and st.tabledbg_built then return end

    local pc = nil
    pcall(function() pc = FindFirstOf("BP_PlayerController_C") end)
    if not is_live(pc) then return end

    st.tabledbg_S = cur_S
    st.tabledbg_built = true
    pcall(function() tvb:Call("ClearChildren") end)

    local function reg_td_btn(btn, info)
        local addr = widget_address(btn)
        local nm = ""
        pcall(function() nm = btn:GetName() end)
        if addr ~= 0 then tabledbg_buttons[addr] = info end
        if nm ~= "" then tabledbg_btn_names[nm] = info end
    end

    local function make_td_btn(lbl, info)
        local btn = nil
        pcall(function() btn = CreateWidget("WBP_Button_Default_C", pc) end)
        if not is_live(btn) then return nil end
        clear_button_icon(btn)
        local short_lbl = (#lbl > 26) and (lbl:sub(1, 24) .. "..") or lbl
        set_button_text(btn, short_lbl)
        info.label = short_lbl
        info.widget = btn
        info.wname = wname
        reg_td_btn(btn, info)
        return btn
    end

    local function add_td_pair(l1, i1, l2, i2)
        local hb = nil
        pcall(function() hb = NewObject("HorizontalBox", pc) end)
        if not is_live(hb) then return end
        add_to_vbox(tvb, hb, 2.0, 2.0)
        local b1 = make_td_btn(l1, i1)
        if is_live(b1) then add_to_hbox_pair(hb, wrap_in_sizebox(pc, b1, 330.0)) end
        if l2 and i2 then
            local b2 = make_td_btn(l2, i2)
            if is_live(b2) then add_to_hbox_pair(hb, wrap_in_sizebox(pc, b2, 330.0)) end
        end
    end

    -- Top status header
    local list = (api and api.list_debug_keys and api.list_debug_keys()) or {}
    local has_opm = api and api.has_opmenu and api.has_opmenu() or false
    local hdr = nil
    pcall(function() hdr = NewObject("TextBlock", pc) end)
    if is_live(hdr) then
        local txt = (cur_S == 0) and "Enter a Zen table, then click Refresh"
            or string.format("LIVE TABLE: %d DebugKeys | Zen OpMenu: %s", #list, has_opm and "READY" or "NONE")
        pcall(function() hdr:Call("SetText", txt) end)
        pcall(function() hdr:Call("SetColorAndOpacity", { SpecifiedColor = { R = 0.0, G = 0.90, B = 1.0, A = 1.0 }, ColorUseRule = 0 }) end)
        add_to_vbox(tvb, hdr, 6.0, 6.0)
    end

    -- Top utility row: Refresh + Save/Load State
    local ref_btn = make_td_btn("Refresh Table Debug", { kind = "refresh" })
    if is_live(ref_btn) then add_to_vbox(tvb, ref_btn, 3.0, 4.0) end
    if cur_S ~= 0 then
        add_td_pair("Save Table State", { kind = "save" }, "Load Table State", { kind = "load" })
        if has_opm then
            add_td_pair("Open Zen OpMenu", { kind = "opopen" }, "Exit Zen OpMenu", { kind = "opexit" })
        end
    end

    -- Dynamically add ALL discovered DebugKeys in 2-column rows (staggered to avoid any hitch!)
    local build_gen = _G._PFX_MODMENU_GEN
    local total_rows = math.ceil(#list / 2)
    for row_i = 1, total_rows do
        local i1 = (row_i - 1) * 2 + 1
        local i2 = i1 + 1
        local d1 = list[i1]
        local d2 = list[i2]
        ExecuteInGameThreadWithDelay(math.floor((row_i - 1) / 4) * 16, function()
            if _G._PFX_MODMENU_GEN ~= build_gen or not is_live(tvb) then return end
            if d1 and d2 then
                add_td_pair(d1.short, { kind = "dk", dk_addr = d1.addr }, d2.short, { kind = "dk", dk_addr = d2.addr })
            elseif d1 then
                add_td_pair(d1.short, { kind = "dk", dk_addr = d1.addr }, nil, nil)
            end
        end)
    end
    Log(TAG .. ": Table Debug built on " .. wname .. " (" .. #list .. " DebugKeys, OpMenu=" .. tostring(has_opm) .. ")")
end

local function tabledbg_click(info)
    local api = rawget(_G, "PFX_ZenTableDebug")
    if not info then return end
    click_stats.actions = click_stats.actions + 1
    click_stats.last_id  = "tabledbg:" .. tostring(info.kind)
    click_stats.last_src = "tabledbg"
    if info.kind == "refresh" then
        ensure_table_debug_built(info.wname, true)
        return
    end
    local ok, msg = false, "Not loaded"
    if api then
        if info.kind == "dk" then ok, msg = api.fire_debug_key(info.dk_addr)
        elseif info.kind == "save" then ok, msg = api.debug_save()
        elseif info.kind == "load" then ok, msg = api.debug_load()
        elseif info.kind == "opopen" then ok, msg = api.opmenu_open()
        elseif info.kind == "opexit" then ok, msg = api.opmenu_exit()
        end
    end
    if is_live(info.widget) then
        local fb = tostring(msg or (ok and "OK" or "ERR"))
        if #fb > 18 then fb = fb:sub(1, 16) .. ".." end
        set_button_text(info.widget, fb)
        pcall(function()
            ExecuteWithDelay(1500, function()
                if is_live(info.widget) then set_button_text(info.widget, info.label) end
            end)
        end)
    end
end

local function switch_to_mod_page(wname, page_id, dbg_cat)
    local st = inst_state[wname]
    if not st or not is_live(st.settings) then return end
    local ss = nil
    pcall(function() ss = st.settings:Get("SubmenuSwitcher") end)
    local tab_idx = st.pages and st.pages[page_id]
    if is_live(ss) and tab_idx ~= nil then
        pcall(function() ss:Call("SetActiveWidgetIndex", tab_idx) end)
        pcall(function() st.settings:Call("ResetScroll") end)
    end
    for pid, btn in pairs(st.nav_btns or {}) do
        if is_live(btn) then
            pcall(function() btn:Call("SetHasNotificationMark", pid == page_id) end)
        end
    end
    if dbg_cat then
        ensure_debug_cat_built(wname, dbg_cat)
    elseif page_id == "tabledbg" then
        ensure_table_debug_built(wname, false)
    else
        sync_page_states(page_id)
    end
end

local function install_on_settings(w)
    if not is_live(w) then return false end
    local wname = ""
    pcall(function() wname = w:GetName() end)
    if inst_state[wname] and is_live(inst_state[wname].settings) then return true end

    local pc = nil
    pcall(function() pc = FindFirstOf("BP_PlayerController_C") end)
    if not is_live(pc) then return false end

    local ss = nil
    pcall(function() ss = w:Get("SubmenuSwitcher") end)
    if not is_live(ss) then return false end

    -- Clean any leftover pinned WBP_Switcher_C in Description from older versions
    pcall(function()
        local hdr = w:Get("CreditsStudiosHeader")
        local vb1 = is_live(hdr) and hdr:Call("GetParent") or nil
        local desc = is_live(vb1) and vb1:Call("GetChildAt", 0) or nil
        if is_live(desc) then
            local dc = desc:Call("GetChildrenCount") or 0
            for i = dc - 1, 0, -1 do
                local ch = desc:Call("GetChildAt", i)
                if is_live(ch) and ch:GetClass():GetName() == "WBP_Switcher_C" then
                    pcall(function() ch:Call("RemoveFromParent") end)
                end
            end
        end
    end)

    local mods_vb, left_sb, right_sb = ensure_sidebar_layout(w, pc)
    if not is_live(mods_vb) then return false end

    -- Clean any extra SubmenuSwitcher pages past stock 11 (indices 0..10)
    local ss_cnt = ss:Call("GetNumWidgets") or 0
    for i = ss_cnt - 1, 11, -1 do
        local ch = ss:Call("GetWidgetAtIndex", i)
        if is_live(ch) then pcall(function() ch:Call("RemoveFromParent") end) end
    end

    local st = {
        settings = w, pages = {}, page_vbs = {}, nav_btns = {}, dbg_built = {},
        left_sb = left_sb, right_sb = right_sb, right_last_off = 0.0,
    }
    inst_state[wname] = st

    local function add_sidebar_section_header(title)
        local hdr_txt = nil
        pcall(function() hdr_txt = NewObject("TextBlock", pc) end)
        if is_live(hdr_txt) then
            pcall(function() hdr_txt:Call("SetText", title) end)
            pcall(function() hdr_txt:Call("SetColorAndOpacity", { SpecifiedColor = { R = 0.0, G = 0.85, B = 0.85, A = 1.0 }, ColorUseRule = 0 }) end)
            add_to_vbox(mods_vb, hdr_txt, 8.0, 4.0)
        end
    end

    local function add_sidebar_page(page_id, label, dbg_cat)
        local vb = nil
        pcall(function() vb = NewObject("VerticalBox", pc) end)
        if is_live(vb) then
            local new_idx = ss:Call("GetNumWidgets") or 11
            pcall(function() ss:Call("AddChild", vb) end)
            st.pages[page_id] = new_idx
            st.page_vbs[page_id] = vb
        end

        local nav = nil
        pcall(function() nav = CreateWidget("WBP_Button_Default_C", pc) end)
        if is_live(nav) then
            pcall(function() mods_vb:Call("AddChild", nav) end)
            clear_button_icon(nav)
            local short_lbl = (#label > 16) and (label:sub(1, 14) .. "..") or label
            set_button_text(nav, short_lbl)
            pcall(function() nav:Call("SetHasNotificationMark", page_id == "gameplay") end)
            ExecuteInGameThreadWithDelay(80, function() enable_button_drag_scroll(nav) end)
            st.nav_btns[page_id] = nav
            local addr = widget_address(nav)
            local nm = ""
            pcall(function() nm = nav:GetName() end)
            local ref = { wname = wname, page_id = page_id, dbg_cat = dbg_cat }
            if addr ~= 0 then nav_addr_to_ref[addr] = ref end
            if nm ~= "" then nav_name_to_ref[nm] = ref end
        end
    end

    -- 1. MODS section at the top of the scrollable sidebar
    add_sidebar_section_header("MODS")
    for _, sp in ipairs(SIDEBAR_PAGES) do
        add_sidebar_page(sp.id, sp.label, nil)
    end

    -- 2. DEBUG section: expose every PFX_NativeCheats category directly in the scrollable sidebar!
    local napi = rawget(_G, "PFX_NativeCheats")
    if napi and napi.cat_order and #napi.cat_order > 0 then
        add_sidebar_section_header("DEBUG")
        for _, cat in ipairs(napi.cat_order) do
            local nice = cat:gsub("^PFX_", "")
            add_sidebar_page("dbg:" .. cat, nice, cat)
        end
    end

    -- Helper to create a single control widget
    local function reg_widget(widget, idx)
        if not is_live(widget) then return end
        local nm = ""
        pcall(function() nm = widget:GetName() end)
        local addr = widget_address(widget)
        if addr == 0 and nm == "" then return end
        local key = addr ~= 0 and addr or nm
        if addr ~= 0 then addr_to_idx[addr] = idx end
        if nm ~= "" then name_to_idx[nm] = idx end
        if not action_buttons[idx] then action_buttons[idx] = {} end
        action_buttons[idx][key] = widget
    end

    local function build_item_widget(idx)
        local a = ACTIONS[idx]
        if not a then return nil end

        if a.toggle then
            local cb = nil
            pcall(function() cb = CreateWidget("WBP_CheckboxFilterButton_C", pc) end)
            if is_live(cb) then
                reg_widget(cb, idx)
                set_checkbox_visual(cb, get_action_label(idx), action_toggle_state(idx))
                return cb
            end
            return nil

        elseif a.stepper then
            local sw = nil
            pcall(function() sw = CreateWidget("WBP_Switcher_C", pc) end)
            if is_live(sw) then
                reg_widget(sw, idx)
                set_switcher_text(sw, get_action_label(idx), true)
                return sw
            end
            return nil

        elseif a.inline_slider then
            local wsl = nil
            pcall(function() wsl = CreateWidget("WBP_Slider_C", pc) end)
            if is_live(wsl) then
                pcall(function() wsl:Set("MinValue", a.min) end)
                pcall(function() wsl:Set("MaxValue", a.max) end)
                pcall(function() wsl:Set("StepSize", a.step) end)
                local cv = a.min
                pcall(function() cv = a.get_value() end)
                reg_widget(wsl, idx)
                ExecuteInGameThreadWithDelay(80, function()
                    if is_live(wsl) then
                        pcall(function() wsl:Call("InitSliderProgressBar") end)
                        sync_one_slider(wsl, cv)
                    end
                end)
                return wsl
            end
            return nil

        elseif a.slider then
            local entry = nil
            pcall(function() entry = CreateWidget("WBP_OptionsEntry_C", pc) end)
            if is_live(entry) then
                pcall(function() entry:Set("Type", 2) end)
                pcall(function() entry:Set("Title", get_action_label(idx)) end)
                pcall(function() entry:Set("SliderMinValue", a.min) end)
                pcall(function() entry:Set("SliderMaxValue", a.max) end)
                pcall(function() entry:Set("SliderStepSize", a.step) end)
                local cv = a.min
                pcall(function() cv = a.get_value() end)
                pcall(function() entry:Set("SelectedSliderValue", cv) end)
                return entry, cv
            end
            return nil

        else
            local btn = nil
            pcall(function() btn = CreateWidget("WBP_Button_Default_C", pc) end)
            if is_live(btn) then
                set_button_text(btn, get_action_label(idx))
                clear_button_icon(btn)
                if a.primary then pcall(function() btn:Call("SetHasNotificationMark", true) end) end
                reg_widget(btn, idx)
                return btn
            end
            return nil
        end
    end

    -- Group paired rows and populate Gameplay / Score / Operator / Unlock pages
    local visual_rows = {}
    local pair_lookup = {}
    for idx, a in ipairs(ACTIONS) do
        if a.pair then
            local pk = a.cat .. ":" .. a.pair
            local existing = pair_lookup[pk]
            if not existing then
                existing = { cat = a.cat, is_pair = true, items = {} }
                pair_lookup[pk] = existing
                visual_rows[#visual_rows + 1] = existing
            end
            existing.items[#existing.items + 1] = idx
        else
            visual_rows[#visual_rows + 1] = { cat = a.cat, is_pair = false, idx = idx }
        end
    end

    local build_gen = _G._PFX_MODMENU_GEN
    for r_i, vrow in ipairs(visual_rows) do
      ExecuteInGameThreadWithDelay(math.floor((r_i - 1) / 3) * 16, function()
        if _G._PFX_MODMENU_GEN ~= build_gen or not is_live(w) then return end
        local target_vb = st.page_vbs[vrow.cat]
        if not is_live(target_vb) then return end

        if vrow.is_pair then
            local hb = nil
            pcall(function() hb = NewObject("HorizontalBox", pc) end)
            if is_live(hb) then
                add_to_vbox(target_vb, hb, 2.0, 2.0)
                for pos, idx in ipairs(vrow.items) do
                    local child = build_item_widget(idx)
                    if is_live(child) then
                        local a_item = ACTIONS[idx]
                        local w_override
                        if a_item and a_item.inline_slider then
                            w_override = 390.0
                        elseif a_item and a_item.toggle then
                            w_override = 320.0
                        else
                            w_override = 330.0
                        end
                        local wrapped = wrap_in_sizebox(pc, child, w_override)
                        add_to_hbox_pair(hb, wrapped)
                    end
                end
            end
            return
        end

        local idx = vrow.idx
        local a = ACTIONS[idx]
        if not a then return end
        local widget, slider_cv = build_item_widget(idx)
        if is_live(widget) then
            add_to_vbox(target_vb, widget, a.toggle and 2.0 or 4.0, a.toggle and 2.0 or 4.0)
            if a.slider and not a.inline_slider then
                pcall(function() widget:Call("SetupEntry") end)
                reg_widget(widget, idx)
                sync_one_slider(widget, slider_cv or a.min)
            end
        end
      end)
    end

    -- Add live CURRENT SCORE footer at the bottom of the Score page (after all rows)
    ExecuteInGameThreadWithDelay(math.ceil(#visual_rows / 3) * 16 + 32, function()
        if _G._PFX_MODMENU_GEN ~= build_gen or not is_live(w) then return end
        local score_vb = st.page_vbs["score"]
        if is_live(score_vb) then
            local ftr = nil
            pcall(function() ftr = NewObject("TextBlock", pc) end)
            if is_live(ftr) then
                pcall(function() ftr:Call("SetColorAndOpacity", { SpecifiedColor = { R = 0.0, G = 0.90, B = 1.0, A = 1.0 }, ColorUseRule = 0 }) end)
                pcall(function() ftr:Call("SetJustification", 1) end) -- Center
                add_to_vbox(score_vb, ftr, 14.0, 8.0)
                score_footers[wname] = ftr
                refresh_score_footers()
            end
        end
    end)

    Log(TAG .. ": Installed MODS + DEBUG sidebar pages on " .. wname .. " (zero-freeze mode)")
    return true
end

local function install_all_settings(force_rebuild)
    if force_rebuild then inst_state = {} end
    local all = FindAllOf("WBP_WristMenuSettings_C") or {}
    local n = 0
    for _, s in ipairs(all) do
        if is_live(s) then
            local target = s
            local sname = ""
            pcall(function() sname = target:GetName() end)
            if force_rebuild or not inst_state[sname] then
                ExecuteInGameThreadWithDelay(n * 100, function()
                    if is_live(target) then pcall(install_on_settings, target) end
                end)
                n = n + 1
            end
        end
    end
    return n
end

-- ============================================================================
-- HOOKS
-- ============================================================================
pcall(function()
    RegisterHook("WBP_WristMenuSettings_C:OnSubmenuButtonClicked", function(ctx)
        local settings = ctx_obj(ctx)
        if not is_live(settings) then return end
        pcall(function() settings:Call("ResetScroll") end)
        local wname = ""
        pcall(function() wname = settings:GetName() end)
        local st = inst_state[wname]
        if st then
            st.right_last_off = 0.0
            for _, btn in pairs(st.nav_btns or {}) do
                if is_live(btn) then pcall(function() btn:Call("SetHasNotificationMark", false) end) end
            end
        end
    end)
end)

-- Block ScrollContentToTarget on the right subpage while hovering the left sidebar
pcall(function()
    RegisterPreHook("WBP_WristMenuSettings_C:ScrollContentToTarget", function(ctx)
        local settings = ctx_obj(ctx)
        if not is_live(settings) then return end
        local st = inst_state[settings:GetName()]
        if st and is_live(st.left_sb) then
            local hov = false
            pcall(function() hov = st.left_sb:Call("IsHovered") end)
            if hov then return "BLOCK" end
        end
    end)
end)

-- == WBP_Button_Default_C CLICKS =============================================
local ok4, err4 = pcall(function()
    RegisterHook(
        "WBP_Button_Default_C:BndEvt__WBP_Button_Default_WBP_Button_Base_K2Node_ComponentBoundEvent_0_OnButtonClicked__DelegateSignature",
        function(ctx)
            click_stats.hits = click_stats.hits + 1
            local nm = ctx_name(ctx)
            local addr = widget_address(ctx)

            -- 1. Our custom MODS / DEBUG sidebar buttons (instant 0ms page switch!)
            local nav_ref = (addr ~= 0 and nav_addr_to_ref[addr]) or nav_name_to_ref[nm]
            if nav_ref then
                Log(TAG .. ": [sidebar] -> " .. nav_ref.page_id .. " on " .. nav_ref.wname)
                switch_to_mod_page(nav_ref.wname, nav_ref.page_id, nav_ref.dbg_cat)
                return
            end

            -- 2. Debug cheat action buttons
            local debug_kind = (addr ~= 0 and debug_buttons[addr]) or debug_btn_names[nm]
            if debug_kind then
                debug_click(debug_kind)
                return
            end

            -- 2b. Dynamic Zen Table Debug buttons
            local td_info = (addr ~= 0 and tabledbg_buttons[addr]) or tabledbg_btn_names[nm]
            if td_info then
                tabledbg_click(td_info)
                return
            end

            -- 3. Settings gear icon: ensure our sidebar is installed (no rebuild if already built!)
            if nm == "Button_Settings" then
                ExecuteInGameThreadWithDelay(150, function()
                    install_all_settings(false)
                end)
                return
            end

            -- 4. Mod action buttons
            local idx = (addr ~= 0 and addr_to_idx[addr]) or name_to_idx[nm]
            if not idx then
                click_stats.misses = click_stats.misses + 1
                return
            end

            dispatch_action(idx, "btn_click", ctx_obj(ctx))
        end
    )
end)
Log(TAG .. ": WBP_Button_Default_C click hook: " .. (ok4 and "OK" or ("FAILED: " .. tostring(err4))))

-- == WBP_CheckboxFilterButton_C CLICKS =======================================
local last_cb_click = {}
local function handle_checkbox_click(ctx, src)
    local addr = widget_address(ctx)
    local nm = ctx_name(ctx)
    local key = addr ~= 0 and addr or nm
    if syncing_guard[key] then return end
    local idx = (addr ~= 0 and addr_to_idx[addr]) or name_to_idx[nm]
    local a = idx and ACTIONS[idx]
    if not (a and a.toggle) then return end
    local now = os.clock()
    if last_cb_click[idx] and (now - last_cb_click[idx]) < 0.15 then return end
    last_cb_click[idx] = now
    click_stats.hits = click_stats.hits + 1
    dispatch_action(idx, src, ctx_obj(ctx))
end

local ok_cb, err_cb = pcall(function()
    RegisterHook(
        "WBP_CheckboxFilterButton_C:BndEvt__WBP_CheckboxFilterButton_Button_112_K2Node_ComponentBoundEvent_0_OnButtonClickedEvent__DelegateSignature",
        function(ctx) handle_checkbox_click(ctx, "checkbox_bnd") end
    )
end)
local ok_cb2, err_cb2 = pcall(function()
    RegisterHook(
        "WBP_CheckboxFilterButton_C:SwitchCheck",
        function(ctx) handle_checkbox_click(ctx, "checkbox_sw") end
    )
end)
Log(TAG .. ": WBP_CheckboxFilterButton_C hooks: bnd=" .. (ok_cb and "OK" or tostring(err_cb))
    .. " sw=" .. (ok_cb2 and "OK" or tostring(err_cb2)))

-- == WBP_Switcher_C STEPPERS (if any future stepper actions are added) =======
local function is_mod_switcher(ctx)
    local addr = widget_address(ctx)
    local idx = (addr ~= 0 and addr_to_idx[addr]) or name_to_idx[ctx_name(ctx)]
    return idx and ACTIONS[idx] and ACTIONS[idx].stepper or false
end

for _, fn_name in ipairs({ "UpdateText", "UpdateArrows", "Previous", "Next" }) do
    pcall(function()
        RegisterPreHook("WBP_Switcher_C:" .. fn_name, function(self)
            if is_mod_switcher(self) then return "BLOCK" end
        end)
    end)
end

local function handle_switcher_arrow(ctx, dir)
    local addr = widget_address(ctx)
    local idx = (addr ~= 0 and addr_to_idx[addr]) or name_to_idx[ctx_name(ctx)]
    if idx and ACTIONS[idx] and ACTIONS[idx].stepper then
        click_stats.hits = click_stats.hits + 1
        dispatch_stepper(idx, dir, dir < 0 and "stepper_prev" or "stepper_next")
        return true
    end
    return false
end

local ok_sw_l, err_sw_l = pcall(function()
    RegisterPreHook(
        "WBP_Switcher_C:BndEvt__WBP_Switcher_WBP_Button_Base_1_K2Node_ComponentBoundEvent_0_OnButtonClicked__DelegateSignature",
        function(ctx) if handle_switcher_arrow(ctx, -1) then return "BLOCK" end end
    )
end)
local ok_sw_r, err_sw_r = pcall(function()
    RegisterPreHook(
        "WBP_Switcher_C:BndEvt__WBP_Switcher_WBP_Button_Base_1_K2Node_ComponentBoundEvent_1_OnButtonClicked__DelegateSignature",
        function(ctx) if handle_switcher_arrow(ctx, 1) then return "BLOCK" end end
    )
end)
Log(TAG .. ": WBP_Switcher_C hooks: L=" .. (ok_sw_l and "OK" or tostring(err_sw_l))
    .. " R=" .. (ok_sw_r and "OK" or tostring(err_sw_r)))

-- == SLIDERS (WBP_OptionsEntry_C Type=2 + standalone inline WBP_Slider_C) ====
for _, fn_name in ipairs({ "ApplySettingValueInt", "ApplySettingValueFloat", "ApplyCachedValue" }) do
    pcall(function()
        RegisterPreHook("WBP_OptionsEntry_C:" .. fn_name, function(self)
            local addr = widget_address(self)
            local idx = (addr ~= 0 and addr_to_idx[addr]) or name_to_idx[ctx_name(self)]
            if idx and ACTIONS[idx] and ACTIONS[idx].slider then return "BLOCK" end
        end)
    end)
end

local ok6, err6 = pcall(function()
    RegisterHook(
        "WBP_OptionsEntry_C:BndEvt__WBP_OptionsEntry_Slider_K2Node_ComponentBoundEvent_2_OnValueChanged__DelegateSignature",
        function(ctx, val_param)
            local nm = ctx_name(ctx)
            local addr = widget_address(ctx)
            if syncing_guard[addr ~= 0 and addr or nm] then return end
            local idx = (addr ~= 0 and addr_to_idx[addr]) or name_to_idx[nm]
            local a = idx and ACTIONS[idx]
            if not (a and a.slider) then return end
            local val = (type(val_param) == "number") and val_param or nil
            if val == nil and val_param ~= nil then pcall(function() val = tonumber(val_param:get()) end) end
            local entry = ctx_obj(ctx)
            if val == nil and is_live(entry) then
                pcall(function()
                    local wsl = entry:Get("Slider")
                    local inner = is_live(wsl) and wsl:Get("Slider") or nil
                    if is_live(inner) then val = tonumber(inner:Get("Value")) end
                end)
            end
            val = val or a.min or 1.0
            if a.min and val < a.min then val = a.min end
            if a.max and val > a.max then val = a.max end
            Log(TAG .. ": [slider] [" .. a.id .. "] val=" .. string.format("%.2f", val))
            pcall(a.fn, val)
            sync_slider_widgets(idx, val, addr)
        end
    )
end)
Log(TAG .. ": slider hook: " .. (ok6 and "OK" or ("FAILED: " .. tostring(err6))))

local ok6i, err6i = pcall(function()
    RegisterHook("WBP_Slider_C:HandleValueChange", function(ctx, val_param)
        local nm = ctx_name(ctx)
        local addr = widget_address(ctx)
        if syncing_guard[addr ~= 0 and addr or nm] then return end
        local idx = (addr ~= 0 and addr_to_idx[addr]) or name_to_idx[nm]
        local a = idx and ACTIONS[idx]
        if not (a and a.inline_slider) then return end
        local val = (type(val_param) == "number") and val_param or nil
        if val == nil and val_param ~= nil then pcall(function() val = tonumber(val_param:get()) end) end
        local wsl = ctx_obj(ctx)
        if val == nil and is_live(wsl) then
            pcall(function()
                local inner = wsl:Get("Slider")
                if is_live(inner) then val = tonumber(inner:Get("Value")) end
            end)
        end
        val = val or a.min or 1.0
        if a.min and val < a.min then val = a.min end
        if a.max and val > a.max then val = a.max end
        Log(TAG .. ": [inline_slider] [" .. a.id .. "] val=" .. string.format("%.2f", val))
        pcall(a.fn, val)
        sync_slider_widgets(idx, val, addr)
    end)
end)
Log(TAG .. ": inline slider hook: " .. (ok6i and "OK" or ("FAILED: " .. tostring(err6i))))

-- Watch for newly created WBP_WristMenuSettings_C instances & install once
_G._PFX_MODMENU_GEN = (_G._PFX_MODMENU_GEN or 0) + 1
local menu_generation = _G._PFX_MODMENU_GEN
if NotifyOnNewObject then
    pcall(function()
        NotifyOnNewObject("WBP_WristMenuSettings_C", function(obj)
            if _G._PFX_MODMENU_GEN == menu_generation then
                ExecuteInGameThreadWithDelay(300, function()
                    if _G._PFX_MODMENU_GEN == menu_generation and is_live(obj) then
                        pcall(install_on_settings, obj)
                    end
                end)
            end
        end)
    end)
end

-- Initial staggered install on existing Settings instances
ExecuteInGameThreadWithDelay(200, function()
    if _G._PFX_MODMENU_GEN == menu_generation then install_all_settings(false) end
end)

-- ============================================================================
-- BRIDGE COMMANDS
-- ============================================================================
pcall(function()
    RegisterCommand("modmenu_status", function()
        local n_idx, n_inst, n_dbg = 0, 0, 0
        for _ in pairs(name_to_idx) do n_idx = n_idx + 1 end
        for _ in pairs(inst_state) do n_inst = n_inst + 1 end
        for _ in pairs(debug_buttons) do n_dbg = n_dbg + 1 end
        return string.format("%s v15 | instances=%d | actions=%d | registered=%d | debug_btns=%d\nclicks: hits=%d actions=%d misses=%d last=[%s]@%s",
            TAG, n_inst, #ACTIONS, n_idx, n_dbg,
            click_stats.hits, click_stats.actions, click_stats.misses,
            click_stats.last_id, click_stats.last_src)
    end)
end)

pcall(function()
    RegisterCommand("modmenu_exec", function(args)
        local idx = tonumber(args)
        if idx and ACTIONS[idx] then
            dispatch_action(idx, "bridge_exec")
            return TAG .. ": exec done — " .. click_stats.last_id
        end
        local lines = { "Usage: modmenu_exec <1-" .. #ACTIONS .. ">" }
        for i = 1, #ACTIONS do
            lines[#lines + 1] = string.format("  %d. [%s] %s", i, ACTIONS[i].cat, get_action_label(i))
        end
        return table.concat(lines, "\n")
    end)
end)

pcall(function()
    RegisterCommand("modmenu_rebuild", function()
        ExecuteInGameThreadWithDelay(0, function()
            local n = install_all_settings(true)
            Log(TAG .. ": bridge rebuild queued on " .. n .. " instance(s)")
        end)
        return TAG .. ": rebuild queued on game thread"
    end)
end)

Log(TAG .. ": v15 ready — 5 dedicated Options sidebar pages (zero-freeze)")
