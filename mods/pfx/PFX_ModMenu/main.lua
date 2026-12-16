-- ============================================================================
-- PFX_ModMenu v10 — In-Game Mod Menu via Legal Section Takeover
-- ============================================================================
-- v10 CLICK FIX:
--   BndEvt hooks were using the wrong function name. Decompiled blueprints show
--   "ComponentBoundEvent_0" but the actual runtime UFunction is named
--   "K2Node_ComponentBoundEvent_0". PE trace (638k calls, 74s) confirmed this:
--   BndEvt__..._K2Node_ComponentBoundEvent_0_OnButtonClicked appeared 16 times.
--   BndEvt__..._ComponentBoundEvent_0 (without K2Node_) was never called.
--   Same fix applied to the slider BndEvt (K2Node_ComponentBoundEvent_2).
--   ExecuteUbergraph_WBP_Button_Default never appeared in PE trace — it is
--   called via EX_LocalFinalFunction which skips ProcessEvent entirely.
--
-- v9 ROOT CAUSE FIX #2:
--   btn_to_idx stored UObject identity as Lua table key.
--   UE4SS creates a NEW Lua wrapper object every time you touch a UObject
--   (ctx, ctx:get(), etc.), so identity comparison ALWAYS fails => lookup
--   always returns nil => no action dispatches even when the hook fires.
--
--   FIX: name_to_idx[widget:GetName()] — string keys work correctly.
--   FIX: always rebuild on MODS tab click (handles widget lifecycle).
--   FIX: extensive per-step logging so failures are visible in logcat.
-- ============================================================================
local TAG = "PFX_ModMenu"
Log(TAG .. ": Loading v11...")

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

-- Get the name of a hook ctx argument (works for both raw UObject and RemoteUnrealParam).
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

-- Get the UObject from a hook ctx (handles both raw UObject and RemoteUnrealParam).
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
    -- FText conversion invokes ProcessEvent. Run it after startup on the game
    -- thread; an off-thread synchronous conversion can stall init for 8s and
    -- queue an uninitialized FText into SetTitleText.
    ExecuteInGameThreadWithDelay(100, function()
        if is_live(btn) then pcall(function() btn:Call("SetTitleText", text) end) end
    end)
    return true
end

local function clear_button_icon(btn)
    if not is_live(btn) then return end
    pcall(function() btn:Set("Icon Texture", nil) end)
end

-- ============================================================================
-- STATE
-- ============================================================================
local ball_save_on  = true
local log_states_on = true

local action_buttons = {}  -- [idx] = widget object (for syncing display)
local name_to_idx    = {}  -- [widget:GetName() string] = idx  (O(1), string-keyed)
local addr_to_idx    = {}  -- [native UObject address] = idx (works with unnamed entries)
local syncing_guard  = {}  -- [widget_name string] = true while programmatically syncing

local click_stats = { hits=0, actions=0, misses=0, last_id="", last_src="" }

-- ============================================================================
-- ACTIONS
-- ============================================================================
-- == Score stepper state (compact: one Amount selector + / - buttons) ========─
-- 10K/100K: Williams System 11 displays drop digits above ~1M, so bigger
-- steps are invisible there (and S11 BCD caps at 99,999,999).
local SCORE_AMOUNTS = { {"10K", 10000}, {"100K", 100000}, {"1M", 1000000}, {"10M", 10000000}, {"100M", 100000000}, {"1B", 1000000000}, {"10B", 10000000000}, {"100B", 100000000000} }
local score_sel = 2   -- default: 100K
local native_cat_sel, native_action_sel = 1, 1
local function native_category()
    local api = rawget(_G, "PFX_NativeCheats")
    return api and api.cat_order and api.cat_order[native_cat_sel], api
end
local function native_action()
    local cat, api = native_category()
    local actions = api and cat and api.categories and api.categories[cat]
    return actions and actions[native_action_sel], actions
end
local function score_api() return rawget(_G, "PFX_ScoreControl") end
local function score_amt() return SCORE_AMOUNTS[score_sel][2] end
local function score_apply(sign)
    local api = score_api()
    if not (api and api.add) then return "Score: mod not loaded" end
    if api.ready and not api.ready() then return "Score: play a table first" end
    local amt = sign * score_amt()
    local ok, msg = api.add(amt)
    local tag = (sign > 0 and "+" or "-") .. SCORE_AMOUNTS[score_sel][1]
    -- keep the feedback SHORT so it fits the menu widget (the engine msg is verbose).
    -- On success just confirm; on failure show the (already short) reason.
    if ok then return tag .. " OK" end
    return tag .. ": " .. tostring(msg)
end

local ACTIONS = {

    -- == SCORE ================================================================
    { id="hdr_score", header=true, label="== SCORE ==" },
    {
        id="score_amt",
        label = function()
            local t = ""
            local api = score_api()
            if api and api.total then
                local ok, v = pcall(api.total)
                if ok and v then t = "   [now: " .. tostring(v) .. "]" end
            end
            return "Amount:  " .. SCORE_AMOUNTS[score_sel][1] .. "  (tap)" .. t
        end,
        fn = function()
            score_sel = (score_sel % #SCORE_AMOUNTS) + 1
            return "Amount:  " .. SCORE_AMOUNTS[score_sel][1]
        end,
    },
    { id="score_plus",  label=function() return "Score  +  " .. SCORE_AMOUNTS[score_sel][1] end, fn=function() return score_apply(1)  end },
    { id="score_minus", label=function() return "Score  -  " .. SCORE_AMOUNTS[score_sel][1] end, fn=function() return score_apply(-1) end },
    { id="score_zero",  label="Score  =  0  (reset)", fn=function()
        local api = score_api()
        if not (api and api.set) then return "Score: mod not loaded" end
        if api.ready and not api.ready() then return "Score: play a table first" end
        local _, msg = api.set(0)
        return "Score = 0: " .. tostring(msg)
    end },

    -- == GAMEPLAY ============================================================─
    { id="hdr_gameplay", header=true, label="== GAMEPLAY ==" },

    {
        id="ball_save", toggle=true, label="Ball Save (Infinite)",
        fn=function(desired)
            local api = rawget(_G, "PFX_Cheats")
            if api and api.set_ball_save then
                ball_save_on = not not api.set_ball_save(desired)
                return "Ball Save: " .. (ball_save_on and "ON" or "OFF")
            end
            ball_save_on = desired
            return "Ball Save: " .. (ball_save_on and "ON" or "OFF") .. " (local)"
        end,
    },
    {
        id="big_ball", toggle=true, label="Big Ball",
        fn=function(desired)
            local api = rawget(_G, "PFX_Cheats")
            if api and api.set_big_ball then
                local on, msg = api.set_big_ball(desired)
                return "BigBall: " .. tostring(msg or on)
            end
            return "BigBall: PFX_Cheats not loaded"
        end,
    },
    {
        id="large_flippers", toggle=true, label="Large Flippers",
        fn=function(desired)
            local api = rawget(_G, "PFX_Cheats")
            if api and api.set_large_flippers then
                local on, msg = api.set_large_flippers(desired)
                return "Flippers: " .. tostring(msg or on)
            end
            return "Flippers: PFX_Cheats not loaded"
        end,
    },
    {
        id="flipper_length", slider=true, label="Flipper Length",
        min=1.0, max=2.5, step=0.2,   -- capped: >2.5 wrecks the flipper collider/pivot
        get_value=function()
            local api = rawget(_G, "PFX_Cheats")
            return (api and api.get_flipper_scale_x and api.get_flipper_scale_x()) or 1.0
        end,
        fn=function(val)
            local api = rawget(_G, "PFX_Cheats")
            if api and api.set_flipper_length_x then
                api.set_flipper_length_x(val)
                Log(TAG .. ": [slider] flipper_length=" .. string.format("%.2f", val))
            end
        end,
    },
    {
        id="reset_flippers", label="Reset Flippers/Ball (Fix)",
        fn=function()
            local api = rawget(_G, "PFX_Cheats")
            if api and api.reset_scale then
                local ok, msg = api.reset_scale()
                return "Reset: " .. tostring(msg)
            end
            return "Reset: PFX_Cheats not loaded"
        end,
    },
    {
        id="finger_mode", toggle=true, label="Finger Mode (hold grip)",
        fn=function(desired)
            local api = rawget(_G, "PFX_FingerMode")
            if api and api.enable and api.disable then
                if desired then api.enable() else api.disable() end
                local on = desired
                if api.is_enabled then on = not not api.is_enabled() end
                return "Finger: " .. (on and "ON" or "OFF")
            end
            return "Finger: PFX_FingerMode not loaded"
        end,
    },
    {
        id="finger_unstuck", label="Unstuck Ball",
        fn=function()
            local api = rawget(_G, "PFX_FingerMode")
            if api and api.unstuck then
                return "Unstuck " .. tostring(api.unstuck()) .. " ball(s)"
            end
            return "Unstuck: PFX_FingerMode not loaded"
        end,
    },
    {
        id="cheat_logstates", toggle=true, label="Log Game States",
        fn=function(desired)
            local api = rawget(_G, "PFX_Cheats")
            if api and api.set_log_states then
                log_states_on = not not api.set_log_states(desired)
                return "LogStates: " .. (log_states_on and "ON" or "OFF")
            end
            log_states_on = desired
            return "LogStates: " .. (log_states_on and "ON" or "OFF") .. " (local)"
        end,
    },

    -- == ACTIONS ==============================================================─
    { id="hdr_actions", header=true, label="== ACTIONS ==" },

    {
        id="cheat_saveball", label="Save Ball NOW",
        fn=function()
            local api = rawget(_G, "PFX_Cheats")
            if api and api.save_ball then return "SaveBall: " .. tostring(select(2, api.save_ball())) end
            return "SaveBall: PFX_Cheats not loaded"
        end,
    },
    {
        id="cheat_pause", label="Pause / Resume",
        fn=function()
            local api = rawget(_G, "PFX_Cheats")
            if api and api.pause_resume then return "Pause: " .. tostring(select(2, api.pause_resume())) end
            return "Pause: PFX_Cheats not loaded"
        end,
    },
    {
        id="cheat_restartball", label="Restart Ball",
        fn=function()
            local api = rawget(_G, "PFX_Cheats")
            if api and api.restart_ball then return "Restart: " .. tostring(select(2, api.restart_ball())) end
            return "Restart: PFX_Cheats not loaded"
        end,
    },

    -- == WILLIAMS OPERATOR ====================================================
    -- The emulated Williams ROM's OWN operator/service menu (tests, adjustments,
    -- audits). "Operator Menu" auto-opens the coin door (switch auto-detected from
    -- the ROM per table) AND binds the Touch controllers so you drive it in-headset:
    --   right stick ↑/↓ = +/−   |   stick CLICK = ENTER   |   A = ESCAPE
    -- Hold stick-click ~1s to enter. Opening it halts play (authentic WPC) — do it
    -- from attract/game-over. The bridge buttons below still work as a fallback.
    { id="hdr_op", header=true, label="== WILLIAMS OPERATOR ==" },

    { id="op_mode", toggle=true, label="Operator Menu  (R-stick nav/ENTER, A=ESC, X=HELP)",
      fn=function(desired)
        local api = rawget(_G, "PFX_Operator"); if not api then return "Operator: mod not loaded" end
        local on = api.operator_mode and api.operator_mode(desired)
        return on and "Operator Menu ON — hold stick-click to enter; stick +/-, A=back"
                  or  "Operator Menu OFF"
    end },

    { id="op_door", toggle=true, label="Coin Door  (hold OPEN for service)",
      fn=function(desired)
        local api = rawget(_G, "PFX_Operator"); if not api then return "Operator: mod not loaded" end
        local on = api.door(desired)
        return "Coin door " .. (on and "OPEN (held) — now press ENTER" or "closed")
    end },
    { id="op_enter", label="Service ENTER / Begin Test", fn=function()
        local api = rawget(_G, "PFX_Operator"); if not api then return "Operator: mod not loaded" end
        return "ENTER: " .. tostring(select(2, api.enter())) end },
    { id="op_up",   label="Service  +  (Up / next)",  fn=function()
        local api = rawget(_G, "PFX_Operator"); if not api then return "Operator: mod not loaded" end
        return "+: " .. tostring(select(2, api.up())) end },
    { id="op_down", label="Service  -  (Down / prev)", fn=function()
        local api = rawget(_G, "PFX_Operator"); if not api then return "Operator: mod not loaded" end
        return "-: " .. tostring(select(2, api.down())) end },
    { id="op_esc",  label="Service ESCAPE (back)", fn=function()
        local api = rawget(_G, "PFX_Operator"); if not api then return "Operator: mod not loaded" end
        return "ESC: " .. tostring(select(2, api.escape())) end },
    { id="op_close", label="Close Operator Menu (release)", fn=function()
        local api = rawget(_G, "PFX_Operator"); if not api then return "Operator: mod not loaded" end
        return "Closed: " .. tostring(select(2, api.release_all())) end },

    -- == MAX & UNLOCK ==========================================================
    { id="hdr_max", header=true, label="== MAX & UNLOCK ==" },

    {
        id="max_all", label="Max All + Unlock All",
        fn=function()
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
            return "MaxAll: done (fallback)"
        end,
    },
    {
        id="fix_trophies", label="Fix Trophies -> Physical",
        fn=function()
            local api = rawget(_G, "PFX_Max")
            if api and api.fix_trophies then
                local n=0; pcall(function() n = api.fix_trophies() or 0 end)
                return "Trophies: " .. n .. " swapped"
            end
            return "Trophies: PFX_Max not loaded"
        end,
    },

    -- == RANDOMIZE ============================================================─
    { id="hdr_rand", header=true, label="== RANDOMIZE ==" },

    {
        id="rand_all", label="Randomize All Hub Slots",
        fn=function()
            local api = rawget(_G, "PFX_Rand")
            if api then local n=0; pcall(function() n=api.scramble_all() or 0 end); return "Rand all: "..n end
            return "Rand all: PFX_Rand not loaded"
        end,
    },
    {
        id="rand_tables", label="Randomize Table Cosmetics",
        fn=function()
            local api = rawget(_G, "PFX_Rand")
            if api then pcall(api.scramble_tables); return "Rand tables: done" end
            return "Rand tables: PFX_Rand not loaded"
        end,
    },
    {
        id="rand_wall", label="Randomize Walls",
        fn=function()
            local api = rawget(_G, "PFX_Rand")
            if api then local n=0; pcall(function() n=api.scramble_cat(api.CAT_WALL) or 0 end); return "Rand Wall: "..n end
            return "Rand Wall: PFX_Rand not loaded"
        end,
    },
    {
        id="rand_floor", label="Randomize Floors",
        fn=function()
            local api = rawget(_G, "PFX_Rand")
            if api then local n=0; pcall(function() n=api.scramble_cat(api.CAT_FLOOR) or 0 end); return "Rand Floor: "..n end
            return "Rand Floor: PFX_Rand not loaded"
        end,
    },
    {
        id="rand_poster", label="Randomize Posters",
        fn=function()
            local api = rawget(_G, "PFX_Rand")
            if api then local n=0; pcall(function() n=api.scramble_cat(api.CAT_POSTER) or 0 end); return "Rand Poster: "..n end
            return "Rand Poster: PFX_Rand not loaded"
        end,
    },
    {
        id="rand_statue", label="Randomize Statues",
        fn=function()
            local api = rawget(_G, "PFX_Rand")
            if api then local n=0; pcall(function() n=api.scramble_cat(api.CAT_STATUE) or 0 end); return "Rand Statue: "..n end
            return "Rand Statue: PFX_Rand not loaded"
        end,
    },
    {
        id="rand_gadget", label="Randomize Gadgets",
        fn=function()
            local api = rawget(_G, "PFX_Rand")
            if api then local n=0; pcall(function() n=api.scramble_cat(api.CAT_GADGET) or 0 end); return "Rand Gadget: "..n end
            return "Rand Gadget: PFX_Rand not loaded"
        end,
    },
    {
        id="rand_hub", label="Randomize Hub Interior",
        fn=function()
            local api = rawget(_G, "PFX_Rand")
            if api then local n=0; pcall(function() n=api.scramble_cat(api.CAT_HUB) or 0 end); return "Rand Hub: "..n end
            return "Rand Hub: PFX_Rand not loaded"
        end,
    },
    { id="hdr_more", header=true, label="== MORE MODS ==" },
    { id="move_speed", label=function()
          local c=rawget(_G,"_MOVE_CFG"); return "Walk Speed: "..tostring(c and c.SPEED or "?").." (tap)" end,
      fn=function()
          local c=rawget(_G,"_MOVE_CFG"); local api=rawget(_G,"PFX_Movement")
          if not (c and api) then return "Movement unavailable" end
          local steps={200,300,400,600,800}; local next_speed=steps[1]
          for i,v in ipairs(steps) do if c.SPEED<=v then next_speed=steps[i%#steps+1]; break end end
          api.set_speed(next_speed); return "Walk Speed: "..next_speed
      end },
    { id="turn_speed", label=function()
          local c=rawget(_G,"_MOVE_CFG"); return "Turn Speed: "..tostring(c and c.ROT or "?").." (tap)" end,
      fn=function()
          local c=rawget(_G,"_MOVE_CFG"); local api=rawget(_G,"PFX_Movement")
          if not (c and api) then return "Movement unavailable" end
          local steps={50,100,150,200}; local next_speed=steps[1]
          for i,v in ipairs(steps) do if c.ROT<=v then next_speed=steps[i%#steps+1]; break end end
          api.set_rot(next_speed); return "Turn Speed: "..next_speed
      end },
    { id="no_tunnel", toggle=true, label="No Comfort Tunnel",
      fn=function(on)
          local api=rawget(_G,"PFX_Movement")
          if api then api.set_tunnel_off(on); return "No Tunnel: "..tostring(on) end
          return "Movement unavailable"
      end },
    { id="no_tilt", toggle=true, label="No Tilt",
      fn=function(on)
          local api=rawget(_G,"PFX_NoTilt")
          if api then api.set_enabled(on); return "No Tilt: "..tostring(on) end
          return "NoTilt unavailable"
      end },
    { id="pres_activate", label="Activate Table Preservation",
      fn=function()
          local api=rawget(_G,"PFX_Preservation")
          if not api then return "Preservation unavailable" end
          if api.is_active and api.is_active() then return "Preservation already active" end
          return "Preservation: "..tostring(api.activate())
      end },
    { id="hdr_native", header=true, label="== NATIVE CHEATS ==" },
    { id="native_cat", label=function()
          local cat=select(1,native_category()); return "Category: "..tostring(cat or "loading").." (tap)" end,
      fn=function()
          local api=rawget(_G,"PFX_NativeCheats")
          if not (api and api.cat_order and #api.cat_order>0) then return "Native Cheats unavailable" end
          native_cat_sel=native_cat_sel%#api.cat_order+1; native_action_sel=1
          return "Category: "..api.cat_order[native_cat_sel]
      end },
    { id="native_action", label=function()
          local a=native_action(); return "Action: "..tostring(a and a.label or "none").." (tap)" end,
      fn=function()
          local _,actions=native_action()
          if not (actions and #actions>0) then return "No actions" end
          native_action_sel=native_action_sel%#actions+1
          return "Action: "..actions[native_action_sel].label
      end },
    { id="native_run", label="Run Selected Native Cheat",
      fn=function()
          local a=native_action(); local api=rawget(_G,"PFX_NativeCheats")
          if not (a and api) then return "No action selected" end
          local ok,msg=api.run(a.id)
          return tostring(a.label)..": "..tostring(ok and (msg or "OK") or (msg or "failed"))
      end },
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
            if fapi.is_enabled then local ok,v = pcall(fapi.is_enabled); if ok then return not not v end end
            if fapi.enabled ~= nil then return not not fapi.enabled end
        end
        return false
    elseif id == "cheat_logstates" then
        if api and api.cheats then return not not api.cheats.log_game_states end
        return log_states_on
    elseif id == "op_mode" then
        local oapi = rawget(_G, "PFX_Operator")
        if oapi and oapi.operator_on then local ok,v = pcall(oapi.operator_on); if ok then return not not v end end
        return false
    elseif id == "op_door" then
        local oapi = rawget(_G, "PFX_Operator")
        if oapi and oapi.door_on then local ok,v = pcall(oapi.door_on); if ok then return not not v end end
        return false
    elseif id == "no_tunnel" then
        local c=rawget(_G,"_MOVE_CFG"); return c and c.TUNNEL or false
    elseif id == "no_tilt" then
        local n=rawget(_G,"PFX_NoTilt")
        return n and n.is_enabled and n.is_enabled() or false
    end
    return false
end

-- Sync the OptionsEntry Type=1 carousel to the actual toggle state.
-- Uses syncing_guard (string-keyed) to prevent the hook from re-firing.
local function sync_switcher_widget(idx, widget)
    local btn = widget or action_buttons[idx]
    if not is_live(btn) then return end
    local on = action_toggle_state(idx)
    local target = on and 1 or 0
    local nm = ""
    pcall(function() nm = btn:GetName() end)
    local key = widget_address(btn)
    if key == 0 then key = nm end
    if key ~= 0 and key ~= "" then syncing_guard[key] = true end
    pcall(function()
        local os = btn:Get("OptionSwitcher")
        if is_live(os) then
            pcall(function() os:Call("SetSelectedIndex", target) end)
            pcall(function() os:Set("SelectedIndex", target) end)
        end
        pcall(function() btn:Set("SelectedOptionIndex", target) end)
        pcall(function() btn:Set("SelectedButtonIndex", target) end)
        pcall(function() btn:Call("UpdateSelection") end)
    end)
    if key ~= 0 and key ~= "" then syncing_guard[key] = nil end
end

-- Refresh every OTHER dynamic (function-label) button so shared state — e.g. the
-- score Amount + the live "[now: N]" total — stays in sync after any tap. The
-- tapped button keeps its result message (reset by its own 2s timer), so skip it.
local function refresh_dynamic_labels(except)
    for i, act in ipairs(ACTIONS) do
        if i ~= except and not act.header and not act.toggle and not act.slider
           and type(act.label) == "function" then
            local b = action_buttons[i]
            if is_live(b) then pcall(function() set_button_text(b, get_action_label(i)) end) end
        end
    end
end

-- Core dispatcher: logs result, updates button display.
local function dispatch_action(idx, source)
    local a = ACTIONS[idx]
    if not a or a.header or a.slider then return end

    click_stats.actions = click_stats.actions + 1
    click_stats.last_id  = a.id
    click_stats.last_src = source

    local result = "?"
    local ok = pcall(function()
        local desired = a.toggle and not action_toggle_state(idx) or nil
        result = tostring(a.fn(desired) or get_action_label(idx))
    end)
    if not ok then result = "ERROR" end

    Log(TAG .. ": [" .. source .. "] [" .. a.id .. "] -> " .. result)

    local btn = action_buttons[idx]
    if a.toggle then
        if is_live(btn) then sync_switcher_widget(idx) end
    else
        if is_live(btn) then set_button_text(btn, result) end
        pcall(function()
            ExecuteWithDelay(2000, function()
                local b = action_buttons[idx]
                if is_live(b) then set_button_text(b, get_action_label(idx)) end
            end)
        end)
    end
    -- keep sibling dynamic labels (score +/-, Amount total) current after this tap
    refresh_dynamic_labels(idx)
end

-- ============================================================================
-- SETTINGS WIDGET ACCESS
-- ============================================================================
local function get_legal_button(w)
    local lb = nil
    pcall(function() lb = w:Get("WBP_Button_Legal") end)
    return is_live(lb) and lb or nil
end

local function get_llc(w)
    local llc = nil
    pcall(function() llc = w:Get("LegalLineContainer") end)
    return is_live(llc) and llc or nil
end

local function rename_legal_button_on(w)
    if not is_live(w) then return end
    local lb = get_legal_button(w)
    if not lb then return end
    local current = nil
    pcall(function() current = tostring(lb:Get("Button Title Text")) end)
    if current ~= "MODS" then set_button_text(lb, "MODS") end
    clear_button_icon(lb)
    pcall(function() lb:Call("SetHasNotificationMark", true) end)
end

local function rename_debug_button_on(w)
    if not is_live(w) then return end
    local btn = nil
    pcall(function() btn = w:Get("WBP_Button_PP") end)
    if not is_live(btn) then return end
    local current = nil
    pcall(function() current = tostring(btn:Get("Button Title Text")) end)
    if current ~= "DEBUG" then set_button_text(btn, "DEBUG") end
end

local function rename_legal_button_all()
    local all = nil
    pcall(function() all = FindAllOf("WBP_WristMenuSettings_C") end)
    if not all then return end
    for _, w in ipairs(all) do
        if is_live(w) then
            pcall(rename_legal_button_on, w)
        end
    end
end

-- ============================================================================
-- BUILD MOD PANEL (v9)
-- Always clears and rebuilds — handles widget lifecycle correctly.
-- Uses name_to_idx (string-keyed) for reliable dispatch.
-- ============================================================================
local build_generation = {}
local function build_mod_panel_on(w)
    if not is_live(w) then
        Log(TAG .. ": build: settings widget not live")
        return false
    end

    local wname = ""
    pcall(function() wname = w:GetName() end)
    Log(TAG .. ": build: starting on " .. wname)

    -- Rename nav button
    pcall(function()
        local lb = get_legal_button(w)
        if is_live(lb) then
            set_button_text(lb, "MODS")
            clear_button_icon(lb)
            pcall(function() lb:Call("SetHasNotificationMark", true) end)
        end
    end)

    -- Get LegalLineContainer
    local llc = get_llc(w)
    if not is_live(llc) then
        -- Nudge the switcher to make it accessible
        pcall(function()
            local ss = w:Get("SubmenuSwitcher")
            if is_live(ss) then
                local nw = ss:Call("GetNumWidgets") or 0
                if nw > 0 then ss:Call("SetActiveWidgetIndex", nw - 1) end
            end
        end)
        llc = get_llc(w)
    end
    if not is_live(llc) then
        Log(TAG .. ": build: LegalLineContainer not found on " .. wname)
        return false
    end

    local pc = nil
    pcall(function() pc = FindFirstOf("BP_PlayerController_C") end)
    if not pc then
        Log(TAG .. ": build: no player controller found")
        return false
    end

    -- Every Settings instance has its own delayed build. A global generation
    -- canceled the first five instances and left the visible MODS tab empty.
    build_generation[wname] = (build_generation[wname] or 0) + 1
    local this_build = build_generation[wname]
    pcall(function() llc:Call("ClearChildren") end)

    local registered = 0

    local function reg_widget(widget, idx)
        if not is_live(widget) then return end
        local nm = ""
        pcall(function() nm = widget:GetName() end)
        local addr = widget_address(widget)
        if addr == 0 and nm == "" then
            Log(TAG .. ": build: widget for idx=" .. idx .. " has no identity — will not dispatch")
            return
        end
        if addr ~= 0 then addr_to_idx[addr] = idx end
        if nm ~= "" then name_to_idx[nm] = idx end
        action_buttons[idx] = widget
        registered = registered + 1
        Log(TAG .. ": build: idx=" .. idx .. " id=" .. ACTIONS[idx].id .. " name=" .. nm .. " addr=" .. addr)
    end

    -- Title banner
    local title = nil
    pcall(function() title = CreateWidget("WBP_Button_Default_C", pc) end)
    if is_live(title) then
        pcall(function() llc:Call("AddChild", title) end)
        set_button_text(title, "PFX MOD MENU  v11")
        clear_button_icon(title)
        pcall(function() title:Set("IsEnabled", false) end)
    end

    -- Build a few widgets per frame. Creating the whole panel in one tick
    -- stalls VR rendering and can exhaust transient widget memory.
    for idx = 1, #ACTIONS do
      ExecuteInGameThreadWithDelay(math.floor((idx - 1) / 4) * 16, function()
        if this_build ~= build_generation[wname] or not is_live(llc) then return end
        local a = ACTIONS[idx]
        if not a then goto continue end

        if a.header then
            local sep = nil
            pcall(function() sep = CreateWidget("WBP_Button_Default_C", pc) end)
            if is_live(sep) then
                pcall(function() llc:Call("AddChild", sep) end)
                set_button_text(sep, a.label)
                clear_button_icon(sep)
                pcall(function() sep:Set("IsEnabled", false) end)
            end

        elseif a.selector then
            -- WBP_OptionsEntry_C Type=1 carousel with CUSTOM options (e.g. amount)
            local entry = nil
            pcall(function() entry = CreateWidget("WBP_OptionsEntry_C", pc) end)
            if is_live(entry) then
                pcall(function() llc:Call("AddChild", entry) end)
                pcall(function() entry:Set("Type", 1) end)
                pcall(function() entry:Set("Title", get_action_label(idx)) end)
                local opts = (type(a.options) == "function") and a.options() or a.options
                local init = ((a.get_index and a.get_index()) or 1) - 1
                pcall(function()
                    local os = entry:Get("OptionSwitcher")
                    if is_live(os) then
                        pcall(function() os:Call("SetOptions", opts) end)
                        pcall(function() os:Call("SetSelectedIndex", init) end)
                        pcall(function() os:Set("SelectedIndex", init) end)
                    end
                end)
                pcall(function() entry:Set("SelectedOptionIndex", init) end)
                pcall(function() entry:Call("SetupEntry") end)
                pcall(function() entry:Call("PreInitButtons") end)
                pcall(function() entry:Call("UpdateSelection") end)
                reg_widget(entry, idx)
            else
                Log(TAG .. ": build: CreateWidget selector failed for " .. a.id)
            end

        elseif a.toggle then
            -- WBP_OptionsEntry_C Type=1 — the original < Off / On > switcher row.
            -- WBP_Switcher.UpdateText sets the switcher Hidden while its Options
            -- are empty (at construct) and never makes it Visible again, so the
            -- row rendered label-only. SetupEntry fills Options natively from the
            -- entry's class default [Off, On] (a Lua table -> TArray<FText>
            -- SetOptions does not marshal), then we force the switcher Visible.
            local entry = nil
            pcall(function() entry = CreateWidget("WBP_OptionsEntry_C", pc) end)
            if is_live(entry) then
                local init_idx = action_toggle_state(idx) and 1 or 0
                pcall(function() entry:Set("Type", 1) end)
                pcall(function() entry:Set("Title", get_action_label(idx)) end)
                pcall(function() llc:Call("AddChild", entry) end)
                pcall(function() entry:Call("SetupEntry") end)
                pcall(function() entry:Set("SelectedOptionIndex", init_idx) end)
                reg_widget(entry, idx)
                sync_switcher_widget(idx, entry)
                pcall(function()
                    local os = entry:Get("OptionSwitcher")
                    if is_live(os) then os:Call("SetVisibility", 0) end
                end)
            else
                Log(TAG .. ": build: CreateWidget WBP_OptionsEntry_C failed for " .. a.id)
            end

        elseif a.slider then
            -- WBP_OptionsEntry_C Type=2 — numeric slider
            local entry = nil
            pcall(function() entry = CreateWidget("WBP_OptionsEntry_C", pc) end)
            if is_live(entry) then
                pcall(function() llc:Call("AddChild", entry) end)
                pcall(function() entry:Set("Type", 2) end)
                pcall(function() entry:Set("Title", get_action_label(idx)) end)
                pcall(function() entry:Set("SliderMinValue", a.min) end)
                pcall(function() entry:Set("SliderMaxValue", a.max) end)
                pcall(function() entry:Set("SliderStepSize", a.step) end)
                local cv = 1.0
                pcall(function() cv = a.get_value() end)
                pcall(function() entry:Set("SelectedSliderValue", cv) end)
                pcall(function() entry:Call("SetupEntry") end)
                pcall(function() entry:Call("RefreshValue") end)
                reg_widget(entry, idx)
            else
                Log(TAG .. ": build: CreateWidget WBP_OptionsEntry_C (slider) failed for " .. a.id)
            end

        else
            -- WBP_Button_Default_C — plain action button
            local btn = nil
            pcall(function() btn = CreateWidget("WBP_Button_Default_C", pc) end)
            if is_live(btn) then
                pcall(function() llc:Call("AddChild", btn) end)
                set_button_text(btn, get_action_label(idx))
                clear_button_icon(btn)
                reg_widget(btn, idx)
            else
                Log(TAG .. ": build: CreateWidget WBP_Button_Default_C failed for " .. a.id)
            end
        end

        ::continue::
      end)
    end

    ExecuteInGameThreadWithDelay(math.ceil(#ACTIONS / 4) * 16 + 16, function()
        if this_build ~= build_generation[wname] or not is_live(llc) then return end
        local final = 0
        pcall(function() final = llc:Call("GetChildrenCount") end)
        Log(TAG .. ": build: done on " .. wname .. " — " .. final .. " children, " .. registered .. " registered")
        pcall(function() w:Call("ResetScroll") end)
    end)
    return true
end

local function build_all_panels()
    local all = nil
    pcall(function() all = FindAllOf("WBP_WristMenuSettings_C") end)
    local n = 0
    for _, settings in ipairs(all or {}) do
        if is_live(settings) then
            local target = settings
            -- Spacing prevents six complete widget trees being constructed in
            -- the same frame and keeps the VR game thread responsive.
            ExecuteInGameThreadWithDelay(n * 120, function()
                if is_live(target) then
                    local ok, err = pcall(build_mod_panel_on, target)
                    if not ok then Log(TAG .. ": build failed: " .. tostring(err)) end
                end
            end)
            n = n + 1
        end
    end
    return n
end

-- The gear on the wrist menu is a different widget from the Legal tab.
-- Present the existing MODS panel as soon as Settings opens. Reuse a built
-- panel instead of clearing and recreating six widget trees on every click.
local function show_mod_panels()
    rename_legal_button_all()
    local all = FindAllOf("WBP_WristMenuSettings_C") or {}
    local shown = 0
    for _, settings in ipairs(all) do
        if is_live(settings) then
            local llc = get_llc(settings)
            local count = 0
            if is_live(llc) then pcall(function() count = llc:Call("GetChildrenCount") or 0 end) end
            if count < #ACTIONS then pcall(build_mod_panel_on, settings) end
            local switcher = settings:Get("SubmenuSwitcher")
            if is_live(switcher) and is_live(llc) then
                local n = switcher:Call("GetNumWidgets") or 0
                for i = 0, n - 1 do
                    local child = switcher:Call("GetWidgetAtIndex", i)
                    if is_live(child) and child:GetName() == llc:GetName() then
                        switcher:Call("SetActiveWidgetIndex", i)
                        shown = shown + 1
                        break
                    end
                end
            end
        end
    end
    Log(TAG .. ": Settings gear opened MODS on " .. shown .. " instance(s)")
end

-- The shipped Personal Data page is a VerticalBox inside the settings scroll
-- view. Populate it with the full native debug catalog, one row per action.
local debug_buttons = {}
local debug_panel_ids = {}
local function active_settings()
    local wrist = nil
    pcall(function() wrist = FindFirstOf("BP_WristMenu_C") end)
    if not is_live(wrist) then return nil end
    local actor = nil
    pcall(function() actor = wrist:Get("SubmenuSettings") end)
    if not is_live(actor) then return nil end
    local component = nil
    pcall(function() component = actor:Get("Widget") end)
    if not is_live(component) then return nil end
    local widget = nil
    pcall(function() widget = component:Call("GetUserWidgetObject") end)
    return is_live(widget) and widget or nil
end
local function debug_panel_of(settings)
    local switcher = nil
    pcall(function() switcher = settings:Get("SubmenuSwitcher") end)
    if not is_live(switcher) then return nil end
    local count = 0
    pcall(function() count = switcher:Call("GetNumWidgets") or 0 end)
    for i = 0, count - 1 do
        local child = nil
        pcall(function() child = switcher:Call("GetWidgetAtIndex", i) end)
        if is_live(child) and child:GetName() == "PPContainer" then return child end
    end
    return nil
end

local function build_debug_panel_on(settings)
    if not is_live(settings) then return false end
    local api = rawget(_G, "PFX_NativeCheats")
    if not (api and api.cat_order and api.categories) then return false end
    local panel = debug_panel_of(settings)
    if not is_live(panel) then return false end
    local panel_id = widget_address(panel)
    if panel_id ~= 0 and debug_panel_ids[panel_id] then return true end
    local pc = nil
    pcall(function() pc = FindFirstOf("BP_PlayerController_C") end)
    if not is_live(pc) then return false end
    pcall(function() panel:Call("ClearChildren") end)
    local rows = { {label="DEBUG  |  " .. #api.actions .. " actions", header=true} }
    for _, category in ipairs(api.cat_order) do
        rows[#rows + 1] = {label="== " .. category .. " ==", header=true}
        for _, action in ipairs(api.categories[category] or {}) do
            rows[#rows + 1] = {label=action.label, id=action.id}
        end
    end
    if panel_id ~= 0 then debug_panel_ids[panel_id] = true end
    local build_gen = _G._PFX_MODMENU_GEN
    for index, row in ipairs(rows) do
        ExecuteInGameThreadWithDelay(math.floor((index - 1) / 4) * 16, function()
            if _G._PFX_MODMENU_GEN ~= build_gen or not is_live(panel) then return end
            local btn = nil
            pcall(function() btn = CreateWidget("WBP_Button_Default_C", pc) end)
            if not is_live(btn) then return end
            pcall(function() panel:Call("AddChild", btn) end)
            clear_button_icon(btn)
            set_button_text(btn, row.label)
            if row.header then
                pcall(function() btn:Set("IsEnabled", false) end)
            else
                local addr = widget_address(btn)
                if addr ~= 0 then debug_buttons[addr] = {id=row.id, label=row.label, widget=btn} end
            end
        end)
    end
    Log(TAG .. ": DEBUG scroll list scheduled on " .. settings:GetName() .. " rows=" .. #rows)
    return true
end

local function debug_click(info)
    local api = rawget(_G, "PFX_NativeCheats")
    if not (api and api.run and info and info.id) then return end
    local ran, ok, message = pcall(api.run, info.id)
    Log(TAG .. ": DEBUG " .. info.id .. " -> " .. tostring(ran and ok) .. " " .. tostring(message))
    if is_live(info.widget) then
        local feedback = ran and ok and ("OK: " .. info.label)
            or ("FAILED: " .. tostring(message or "unknown error"))
        set_button_text(info.widget, feedback:sub(1, 72))
        ExecuteInGameThreadWithDelay(2000, function()
            if is_live(info.widget) then set_button_text(info.widget, info.label) end
        end)
    end
end

-- ============================================================================
-- HOOKS
-- All wrapped in pcall; errors are logged, not swallowed silently.
-- ============================================================================

-- Construct: rename Legal→MODS
local ok, err = pcall(function()
    RegisterHook("WBP_WristMenuSettings_C:Construct", function(ctx)
        -- The game is still constructing its widget tree here. Defer all UI
        -- mutations until the user opens the wrist menu.
    end)
end)
Log(TAG .. ": Construct hook: " .. (ok and "OK" or ("FAILED: " .. tostring(err))))

-- OnSubmenuButtonClicked: fires when any nav tab is tapped.
-- Check which widget was clicked; rebuild our panel regardless
-- (always-rebuild ensures name_to_idx stays fresh after widget lifecycle events).
local ok2, err2 = pcall(function()
    RegisterHook("WBP_WristMenuSettings_C:OnSubmenuButtonClicked", function(ctx, widget_param)
        local settings = ctx_obj(ctx)
        if not is_live(settings) then return end

        -- Log which tab was clicked
        local clicked = ctx_name(widget_param)
        Log(TAG .. ": NAV_CLICK clicked=" .. clicked)

        -- The click parameter is empty in this build. The button callback
        -- below carries the actual WBP_Button_Legal identity.

        pcall(function() settings:Call("ResetScroll") end)
    end)
end)
Log(TAG .. ": OnSubmenuButtonClicked hook: " .. (ok2 and "OK" or ("FAILED: " .. tostring(err2))))

-- SelectStartingCategory
local ok3, err3 = pcall(function()
    RegisterHook("WBP_WristMenuSettings_C:SelectStartingCategory", function(ctx)
        -- A category can be selected during boot, before the widget is ready.
    end)
end)
Log(TAG .. ": SelectStartingCategory hook: " .. (ok3 and "OK" or ("FAILED: " .. tostring(err3))))

pcall(function()
    RegisterHook("BP_WristMenu_C:Open", function()
        ExecuteInGameThreadWithDelay(200, function()
            pcall(rename_legal_button_all)
        end)
    end)
end)

-- == WBP_Button_Default_C CLICK ==============================================
-- PE trace confirmed: BndEvt functions DO go through ProcessEvent when the
-- runtime name includes "K2Node_" — decompiled blueprints omit it.
-- Correct runtime name: K2Node_ComponentBoundEvent_0 (not ComponentBoundEvent_0)
local ok4, err4 = pcall(function()
    RegisterHook(
        "WBP_Button_Default_C:BndEvt__WBP_Button_Default_WBP_Button_Base_K2Node_ComponentBoundEvent_0_OnButtonClicked__DelegateSignature",
        function(ctx)
            click_stats.hits = click_stats.hits + 1
            local nm = ctx_name(ctx)
            Log(TAG .. ": BTN_CLICK nm=[" .. nm .. "] hits=" .. click_stats.hits)

            local debug_kind = debug_buttons[widget_address(ctx)]
            if debug_kind then
                debug_click(debug_kind)
                return
            end

            if nm == "WBP_Button_PP" then
                local settings = active_settings()
                if settings then pcall(build_debug_panel_on, settings) end
                return
            end

            if nm == "Button_Settings" then
                ExecuteInGameThreadWithDelay(150, function()
                    pcall(show_mod_panels)
                end)
                return
            end

            if nm == "WBP_Button_Legal" then
                ExecuteInGameThreadWithDelay(80, function()
                    pcall(rename_legal_button_all)
                     build_all_panels()
                end)
                return
            end

            local idx = addr_to_idx[widget_address(ctx)] or name_to_idx[nm]
            if not idx then
                click_stats.misses = click_stats.misses + 1
                Log(TAG .. ": BTN_CLICK miss: nm=[" .. nm .. "] (not a mod menu button)")
                return
            end

            dispatch_action(idx, "btn_click")
        end
    )
end)
Log(TAG .. ": WBP_Button_Default_C click hook: " .. (ok4 and "OK" or ("FAILED: " .. tostring(err4))))

-- Settings widgets are often constructed before this mod loads, and the
-- game's RefreshAllSettings can restore the localized "Legal" title later.
-- Check only six small settings widgets every two seconds; build each debug
-- page once per widget lifetime and update the title only when it changed.
_G._PFX_MODMENU_GEN = (_G._PFX_MODMENU_GEN or 0) + 1
local menu_generation = _G._PFX_MODMENU_GEN
local watched_settings = FindAllOf("WBP_WristMenuSettings_C") or {}
if NotifyOnNewObject then
    pcall(function()
        NotifyOnNewObject("WBP_WristMenuSettings_C", function(obj)
            if _G._PFX_MODMENU_GEN == menu_generation then
                watched_settings[#watched_settings + 1] = obj
            end
        end)
    end)
end
LoopAsync(5000, function()
    if _G._PFX_MODMENU_GEN ~= menu_generation then return true end
    for _, settings in ipairs(watched_settings) do
        if is_live(settings) then
            pcall(rename_legal_button_on, settings)
            pcall(rename_debug_button_on, settings)
            local switcher = nil
            pcall(function() switcher = settings:Get("SubmenuSwitcher") end)
            if is_live(switcher) then
                local active = nil
                pcall(function() active = switcher:Call("GetActiveWidgetIndex") end)
                if active == 9 then
                    local llc = get_llc(settings)
                    local count = 0
                    if is_live(llc) then pcall(function() count = llc:Call("GetChildrenCount") or 0 end) end
                    if count < #ACTIONS then pcall(build_mod_panel_on, settings) end
                end
            end
        end
    end
    local current = active_settings()
    if current then pcall(build_debug_panel_on, current) end
    return false
end)

-- == WBP_OptionsEntry_C TOGGLE (checkbox Type=0) ============================─
-- The game's HandleButtonClicked flips SelectedOptionIndex, then persists it
-- through ApplySettingValue*/ApplyCachedValue against the entry's setting id.
-- Our rows have no real setting behind them: block those for mod rows only so
-- a mod toggle can never overwrite a real game setting.
local function is_mod_entry(ctx)
    local addr = widget_address(ctx)
    return (addr ~= 0 and addr_to_idx[addr]) or name_to_idx[ctx_name(ctx)]
end
for _, fn_name in ipairs({ "ApplySettingValueInt", "ApplySettingValueFloat", "ApplyCachedValue" }) do
    pcall(function()
        RegisterPreHook("WBP_OptionsEntry_C:" .. fn_name, function(self)
            local idx = is_mod_entry(self)
            if idx and ACTIONS[idx] and (ACTIONS[idx].toggle or ACTIONS[idx].selector) then
                return "BLOCK"
            end
        end)
    end)
end

-- Type=0 rows are a pair of WBP_Button_Default_C (Buttons[1]="Off",
-- Buttons[2]="On"); HandleButtonClicked(Widget) receives the clicked button
-- and the row's state is SelectedButtonIndex (SelectedOptionIndex is the
-- Type=1 carousel field and never changes here).
local function clicked_button_index(entry, widget_param)
    local waddr = widget_address(widget_param)
    if waddr == 0 then return nil end
    local found = nil
    pcall(function()
        local buttons = entry:Get("Buttons")
        for i = 1, #buttons do
            if widget_address(buttons[i]) == waddr then found = i - 1; break end
        end
    end)
    return found
end

pcall(function()
    RegisterHook("WBP_OptionsEntry_C:HandleButtonClicked", function(ctx, widget_param)
        local addr = widget_address(ctx)
        local nm = ctx_name(ctx)
        if syncing_guard[addr ~= 0 and addr or nm] then return end
        local idx = addr_to_idx[addr] or name_to_idx[nm]
        local a = idx and ACTIONS[idx]
        if not (a and a.toggle) then return end
        local entry = ctx_obj(ctx)
        local btn_idx = clicked_button_index(entry, widget_param)
        local new_state
        if btn_idx ~= nil then
            new_state = (btn_idx == 1)
        else
            new_state = not action_toggle_state(idx)
        end
        if new_state ~= action_toggle_state(idx) then
            click_stats.actions = click_stats.actions + 1
            click_stats.last_id, click_stats.last_src = a.id, "checkbox"
            local result = "?"
            pcall(function() result = tostring(a.fn(new_state) or a.id) end)
            Log(TAG .. ": [checkbox] [" .. a.id .. "] " .. (new_state and "ON" or "OFF") .. " -> " .. result)
        end
        sync_switcher_widget(idx, entry)
    end)
end)

-- == WBP_OptionsEntry_C carousel (Type=1 selectors) =========================─
local ok5, err5 = pcall(function()
    RegisterHook("WBP_OptionsEntry_C:HandleSwitcherValueChanged", function(ctx)
        local nm = ctx_name(ctx)

        local addr = widget_address(ctx)
        if syncing_guard[addr ~= 0 and addr or nm] then
            return
        end

        local idx = addr_to_idx[addr] or name_to_idx[nm]
        if not idx then return end
        local a = ACTIONS[idx]
        if a and a.selector then
            local entry = ctx_obj(ctx)
            local opt_idx = 0
            pcall(function()
                local os = entry:Get("OptionSwitcher")
                if is_live(os) then opt_idx = tonumber(os:Get("SelectedIndex")) or 0
                else opt_idx = tonumber(entry:Get("SelectedOptionIndex")) or 0 end
            end)
            if a.on_change then a.on_change(opt_idx + 1) end
            Log(TAG .. ": [selector] " .. a.id .. " -> " .. (opt_idx + 1))
            return
        end
        if not a or not a.toggle then return end

        local entry = ctx_obj(ctx)
        local opt_idx = 0
        pcall(function()
            local os = entry:Get("OptionSwitcher")
            if is_live(os) then
                opt_idx = tonumber(os:Get("SelectedIndex")) or 0
            else
                opt_idx = tonumber(entry:Get("SelectedOptionIndex")) or 0
            end
        end)

        local new_state = (opt_idx == 1)
        local cur_state = action_toggle_state(idx)

        if new_state ~= cur_state then
            click_stats.actions = click_stats.actions + 1
            click_stats.last_id  = a.id
            click_stats.last_src = "switcher"
            local result = "?"
            pcall(function() result = tostring(a.fn(new_state) or a.id) end)
            Log(TAG .. ": [switcher] [" .. a.id .. "] " .. (new_state and "ON" or "OFF") .. " -> " .. result)
        end

        sync_switcher_widget(idx, entry)
    end)
end)
Log(TAG .. ": HandleSwitcherValueChanged hook: " .. (ok5 and "OK" or ("FAILED: " .. tostring(err5))))

-- == WBP_OptionsEntry_C SLIDER (Type=2) ======================================
local ok6, err6 = pcall(function()
    RegisterHook(
        "WBP_OptionsEntry_C:BndEvt__WBP_OptionsEntry_Slider_K2Node_ComponentBoundEvent_2_OnValueChanged__DelegateSignature",
        function(ctx)
            local nm = ctx_name(ctx)
            local idx = addr_to_idx[widget_address(ctx)] or name_to_idx[nm]
            if not idx then return end
            local a = ACTIONS[idx]
            if not a or not a.slider then return end

            local entry = ctx_obj(ctx)
            local val = 1.0
            if is_live(entry) then
                pcall(function() val = tonumber(entry:Get("SelectedSliderValue")) or 1.0 end)
            end
            Log(TAG .. ": [slider] [" .. a.id .. "] val=" .. string.format("%.2f", val))
            pcall(a.fn, val)
        end
    )
end)
Log(TAG .. ": slider hook: " .. (ok6 and "OK" or ("FAILED: " .. tostring(err6))))

-- ============================================================================
-- BRIDGE COMMANDS
-- ============================================================================
pcall(function()
    RegisterCommand("modmenu_status", function()
        local lines = {
            string.format("%s v10 | actions=%d", TAG, #ACTIONS),
            string.format("clicks: hits=%d actions=%d misses=%d last=[%s]@%s",
                click_stats.hits, click_stats.actions, click_stats.misses,
                click_stats.last_id, click_stats.last_src),
            string.format("name_to_idx entries: %d", (function() local n=0; for _ in pairs(name_to_idx) do n=n+1 end; return n end)()),
        }
        for nm, idx in pairs(name_to_idx) do
            local a = ACTIONS[idx]
            if a then
                lines[#lines+1] = "  [" .. nm .. "] => " .. idx .. " (" .. a.id .. ")"
            end
        end
        return table.concat(lines, "\n")
    end)
end)

pcall(function()
    RegisterCommand("modmenu_exec", function(args)
        local idx = tonumber(args)
        if idx and ACTIONS[idx] and not ACTIONS[idx].header then
            dispatch_action(idx, "bridge_exec")
            return TAG .. ": exec done — " .. click_stats.last_id
        end
        local lines = { "Usage: modmenu_exec <1-" .. #ACTIONS .. ">" }
        for i = 1, #ACTIONS do
            local a = ACTIONS[i]
            if not a.header then
                lines[#lines+1] = "  " .. i .. ". " .. get_action_label(i)
            end
        end
        return table.concat(lines, "\n")
    end)
end)

pcall(function()
    RegisterCommand("modmenu_rebuild", function()
        -- Bridge commands run outside the game-thread callback. Never create
        -- or clear UMG widgets here; doing so raced the delayed Lua builders.
        ExecuteInGameThreadWithDelay(0, function()
            local n = build_all_panels()
            Log(TAG .. ": bridge rebuild queued on " .. n .. " instance(s)")
        end)
        return TAG .. ": rebuild queued on game thread"
    end)
end)

pcall(function()
    RegisterCommand("modmenu_rename", function()
        pcall(rename_legal_button_all)
        return TAG .. ": rename attempted"
    end)
end)

-- ============================================================================
Log(TAG .. ": v11 ready — " .. #ACTIONS .. " items")
Log(TAG .. ": OPEN wrist menu -> Settings (gear) -> tap MODS tab")
Log(TAG .. ": BRIDGE: modmenu_status | modmenu_exec <N> | modmenu_rebuild")
Log(TAG .. ": Legal button click builds MODS panel via WBP_Button_Default_C hook")
