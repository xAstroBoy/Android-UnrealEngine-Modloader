-- Complete Puzzling Places through its normal graph, one connected piece at a
-- time.  The stock BP_Cheattool calls PuzzleXPercent synchronously, creating a
-- long game-thread hitch and intentionally stopping short of the last pieces.
local TAG = "PP_AnimatedCompletion"
_G._PP_ANIMATED_COMPLETION_GEN = (_G._PP_ANIMATED_COMPLETION_GEN or 0) + 1
local GEN = _G._PP_ANIMATED_COMPLETION_GEN
local state = { enabled = true, running = false, epoch = 0, graph = nil,
                base = nil, active_items = {}, active_count = 0, selected = {},
                fill_scheduled = false, validation_counter = 0, candidate_cache = {},
                target_concurrency = 1, frame_delay_ms = 11,
                completed = 0, last_motion = "none", click_armed = true }

local perf = {}
local function mark_perf(name, started)
  local elapsed = (os.clock() - started) * 1000
  local row = perf[name] or { count = 0, total = 0, max = 0 }
  row.count = row.count + 1
  row.total = row.total + elapsed
  row.max = math.max(row.max, elapsed)
  perf[name] = row
end

local function valid(obj)
  if not obj then return false end
  local ok, result = pcall(function() return obj:IsValid() end)
  return ok and result == true
end

local function vec(v)
  if not v then return nil end
  local x, y, z = tonumber(v.X), tonumber(v.Y), tonumber(v.Z)
  if not x or not y or not z then return nil end
  if x ~= x or y ~= y or z ~= z then return nil end
  if math.abs(x) > 100000 or math.abs(y) > 100000 or math.abs(z) > 100000 then return nil end
  return { X = x, Y = y, Z = z }
end

local function rot(v)
  if not v then return nil end
  local p, y, r = tonumber(v.Pitch), tonumber(v.Yaw), tonumber(v.Roll)
  if not p or not y or not r then return nil end
  return { Pitch = p, Yaw = y, Roll = r }
end

local function first_piece(cp)
  if not valid(cp) then return nil end
  local ok, pieces = pcall(function() return cp:Get("Pieces") end)
  if ok and pieces and valid(pieces[1]) then return pieces[1], #pieces end
end

local function in_live_graph(cp)
  if not valid(cp) then return false end
  local wanted = cp:GetAddress()
  for _, live in ipairs(FindAllOf("BP_ConnectedPiece_C") or {}) do
    if valid(live) and live:GetAddress() == wanted then
      return first_piece(live) ~= nil
    end
  end
  return false
end

local function get_center(piece)
  local ok, result = pcall(function() return piece:Call("GetCenter") end)
  if ok then return vec(result) end
end

local function nonzero(v)
  return v and (math.abs(v.X) + math.abs(v.Y) + math.abs(v.Z)) > 0.001
end

local function choose_base(graph)
  if in_live_graph(state.base) then return state.base end
  -- The central piece in the player's hand is the visual anchor. Respect it
  -- before looking for a placed group elsewhere in the room.
  for _, hand in ipairs(FindAllOf("SC_Grabber_C") or {}) do
    local held = hand:Get("grabbedGrabable")
    if valid(held) then
      local ok, owner = pcall(function() return held:Call("GetOwner") end)
      if ok and valid(owner) and first_piece(owner) then
        local shelfable = owner:Get("AC_Sheflable")
        if not valid(shelfable) or not shelfable:Call("IsShelfableOnShelf") then
          return owner
        end
      end
    end
  end
  if in_live_graph(state.last_held) then
    local shelfable = state.last_held:Get("AC_Sheflable")
    if not valid(shelfable) or not shelfable:Call("IsShelfableOnShelf") then
      return state.last_held
    end
  end
  local best, best_size, best_outside = nil, -1, false
  for _, cp in ipairs(FindAllOf("BP_ConnectedPiece_C") or {}) do
    local piece, count = first_piece(cp)
    if piece and nonzero(get_center(piece)) then
      local shelfable = cp:Get("AC_Sheflable")
      local outside = not valid(shelfable)
          or not shelfable:Call("IsShelfableOnShelf")
      if (outside and not best_outside)
          or (outside == best_outside and count > best_size) then
        best, best_size, best_outside = cp, count, outside
      end
    end
  end
  return best
end

local function bfs_order(graph, base)
  if state.bfs_order ~= nil and state.bfs_graph_addr == graph:GetAddress()
      and state.bfs_base_addr == base:GetAddress() then
    return state.bfs_order or nil
  end
  state.bfs_graph_addr = graph:GetAddress()
  state.bfs_base_addr = base:GetAddress()
  state.bfs_order = false
  local root = first_piece(base)
  local ok, pieces = pcall(function()
    return graph:Call("GetBFSPieces", root)
  end)
  if not ok or type(pieces) ~= "table" then
    Log(TAG .. ": graph wave unavailable; using spatial order")
    return nil
  end
  local order = {}
  local found = 0
  for index, piece in ipairs(pieces) do
    if valid(piece) then
      order[piece:GetAddress()] = index
      found = found + 1
    end
  end
  local total = #(graph:Get("PuzzlePieces") or {})
  if found == 0 or (total > 0 and found < total * 0.9) then
    Log(TAG .. ": graph wave incomplete (" .. found .. "/" .. total
        .. "); using spatial order")
    return nil
  end
  state.bfs_order = order
  Log(TAG .. ": graph wave order ready, " .. #pieces .. " pieces")
  return order
end

local function choose_neighbor(graph, base, excluded)
  local started = os.clock()
  local wave_order = bfs_order(graph, base)
  local ok, neighbors = pcall(function()
    return graph:Call("GetAllNeighboringConnectedPieces", base)
  end)
  if not ok or type(neighbors) ~= "table" then return nil, "neighbor query failed" end
  local entries = {}
  for _, candidate in ipairs(neighbors) do
    if valid(candidate) and candidate:GetAddress() ~= base:GetAddress()
        and not (excluded and excluded[candidate:GetAddress()]) then
      local key = candidate:GetAddress()
      local entry = state.candidate_cache[key]
      if not entry then
        local piece, count = first_piece(candidate)
        if piece then
          local shelfable = candidate:Get("AC_Sheflable")
          entry = {actor=candidate, piece=piece, count=count,
                   shelfable=shelfable,
                   tab_index=valid(shelfable) and shelfable:Get("tabIndex") or -1,
                   slot_index=valid(shelfable) and shelfable:Get("shelfableIndexInTab") or 0}
          state.candidate_cache[key] = entry
        end
      end
      if entry then
        entries[#entries+1] = entry
      end
    end
  end
  local selected = nil
  local root_origin = not wave_order and vec(base:Call("K2_GetActorLocation"))
  for _, entry in ipairs(entries) do
    if not wave_order and not entry.root_distance and root_origin then
      local ok, point = pcall(function()
        return graph:Call("GetPieceCenterIfItWereInConnectedPiece", entry.piece, base)
      end)
      point = ok and vec(point) or nil
      if point then
        entry.root_distance = math.sqrt((point.X-root_origin.X)^2
            +(point.Y-root_origin.Y)^2+(point.Z-root_origin.Z)^2)
      end
    end
    entry.score = (wave_order and wave_order[entry.piece:GetAddress()])
        or (entry.root_distance or 1000000)
    entry.score = entry.score + math.max(entry.slot_index,0)*0.001
  end
  table.sort(entries, function(a,b) return a.score < b.score end)
  for _, entry in ipairs(entries) do
    local target_ok, target = pcall(function()
      return graph:Call("GetPieceCenterIfItWereInConnectedPiece", entry.piece, base)
    end)
    target = target_ok and vec(target) or nil
    local from = vec(entry.actor:Call("K2_GetActorLocation"))
    local angle = rot(entry.actor:Call("K2_GetActorRotation"))
    if target and nonzero(target) and from and angle then
      selected = {actor=entry.actor,piece=entry.piece,count=entry.count,
                  target=target,from=from,original_rot=angle,
                  shelfable=entry.shelfable,tab_index=entry.tab_index}
      break
    end
  end
  mark_perf("choose", started)
  return selected, selected and nil or "no valid neighboring piece", entries
end

local function preview()
  local graph = FindFirstOf("BP_GraphManager_C")
  if not valid(graph) then return false, "puzzle graph is not loaded" end
  local base = choose_base(graph)
  if not base then return false, "no placed puzzle piece" end
  local choice, err = choose_neighbor(graph, base)
  if not choice then return false, err end
  return true, base:GetName() .. " <- " .. choice.actor:GetName()
    .. " (" .. choice.count .. " piece(s)) target=" .. tostring(choice.target.X)
    .. "," .. tostring(choice.target.Y) .. "," .. tostring(choice.target.Z)
end

local function stop(reason)
  state.epoch = state.epoch + 1
  for _, item in pairs(state.active_items) do
    if item and first_piece(item.actor) then
      pcall(function()
        item.actor:Call("K2_SetActorLocationAndRotation", item.from,
                        item.original_rot, false, {}, true)
      end)
    end
  end
  state.active_items = {}
  state.active_count = 0
  state.selected = {}
  state.candidate_cache = {}
  state.fill_scheduled = false
  state.page_transition = false
  state.work_page = nil
  state.organizing = false
  state.organize_pending = false
  state.organize_epoch = (state.organize_epoch or 0) + 1
  state.running = false
  state.graph = nil
  state.base = nil
  if reason then Log(TAG .. ": stopped: " .. tostring(reason)) end
end

local function angle_lerp(a, b, t)
  local delta = (b - a + 180) % 360 - 180
  return a + delta * t
end

local function actor_pose(actor)
  local location = vec(actor:Call("K2_GetActorLocation"))
  local rotation = rot(actor:Call("K2_GetActorRotation"))
  local scale = vec(actor:Call("GetActorScale3D"))
  if not location or not rotation or not scale then return nil end
  if math.abs(scale.X) < 0.0001 or math.abs(scale.Y) < 0.0001
      or math.abs(scale.Z) < 0.0001 then return nil end
  local p, y, r = math.rad(rotation.Pitch), math.rad(rotation.Yaw),
                  math.rad(rotation.Roll)
  local cp, sp = math.cos(p), math.sin(p)
  local cy, sy = math.cos(y), math.sin(y)
  local cr, sr = math.cos(r), math.sin(r)
  return {position=location, rotation=rotation, scale=scale,
    xx=cy*cp, xy=cy*sp*sr-sy*cr, xz=cy*sp*cr+sy*sr,
    yx=sy*cp, yy=sy*sp*sr+cy*cr, yz=sy*sp*cr-cy*sr,
    zx=-sp, zy=cp*sr, zz=cp*cr}
end

local function world_to_local(pose, point)
  local x, y, z = point.X-pose.position.X,
                  point.Y-pose.position.Y, point.Z-pose.position.Z
  return {X=(pose.xx*x+pose.yx*y+pose.zx*z)/pose.scale.X,
          Y=(pose.xy*x+pose.yy*y+pose.zy*z)/pose.scale.Y,
          Z=(pose.xz*x+pose.yz*y+pose.zz*z)/pose.scale.Z}
end

local function local_to_world(pose, point)
  local x, y, z = point.X*pose.scale.X,
                  point.Y*pose.scale.Y, point.Z*pose.scale.Z
  return {X=pose.position.X+pose.xx*x+pose.xy*y+pose.xz*z,
          Y=pose.position.Y+pose.yx*x+pose.yy*y+pose.yz*z,
          Z=pose.position.Z+pose.zx*x+pose.zy*y+pose.zz*z}
end

local schedule_fill
local function begin_piece(after, pending_item, page_attempt)
  local graph, base = state.graph, state.base
  state.validation_counter = state.validation_counter + 1
  local base_live
  if state.validation_counter % 16 == 1 then
    base_live = in_live_graph(base)
  else
    base_live = valid(base) and first_piece(base)
  end
  if not valid(graph) or not base_live then
    return stop("puzzle graph or anchor changed")
  end
  local item, err = pending_item, nil
  if not item then item, err = choose_neighbor(graph, base) end
  if not item then
    local finished = graph:Call("IsPuzzleFinished")
    return stop(finished and "puzzle completed" or err)
  end
  local shelfable = item.shelfable
  if valid(shelfable) and shelfable:Call("IsShelfableOnShelf") then
    local visible = shelfable:Call("IsShelfableOnActiveTab")
      and nonzero(get_center(item.piece))
    local shelf = shelfable:Get("Shelf")
    if not visible or (valid(shelf) and shelf:Call("ShelfIsInTabSwitchAnimation")) then
      page_attempt = page_attempt or 0
      if page_attempt >= 25 then return stop("shelf page did not reveal piece") end
      if page_attempt == 0 then
        if not valid(shelf) or item.tab_index < 0 then
          return stop("piece has no usable shelf page")
        end
        shelf:Call("PutTabOnShelf", item.tab_index, true)
        Log(TAG .. ": opened shelf page " .. tostring(item.tab_index))
      end
      local epoch = state.epoch
      ExecuteWithDelay(80, function()
        if epoch == state.epoch then begin_piece(after, item, page_attempt + 1) end
      end)
      return
    end
  end
  if valid(shelfable) and not item.unshelved and
      shelfable:Call("IsShelfableOnShelf") then
    local ok, err = pcall(function() shelfable:Call("CheatUnShelf") end)
    if not ok or shelfable:Call("IsShelfableOnShelf") then
      return stop("could not remove visible piece from shelf: " .. tostring(err))
    end
    item.unshelved = true
    local epoch = state.epoch
    ExecuteWithDelay(100, function()
      if epoch == state.epoch then begin_piece(after, item, page_attempt) end
    end)
    return
  end
  -- The shelf animation can move the piece after selection. Capture its
  -- actual visible origin only when the page switch has settled.
  item.from = vec(item.actor:Call("K2_GetActorLocation")) or item.from
  item.original_rot = rot(item.actor:Call("K2_GetActorRotation")) or item.original_rot
  if state.page_transition then
    state.page_transition = false
    if after then schedule_fill() end
  end
  local actor = item.actor
  local actor_name = actor:GetName()
  local piece_ids = actor:Get("PieceIds")
  local piece_id = piece_ids and piece_ids[1] or 0
  local piece_name = tostring(item.piece:Get("AssetName") or "")
  local ok, target_rot = pcall(function()
    actor:Call("RotateRightToTheOtherConnectedPiece", base)
    return rot(actor:Call("K2_GetActorRotation"))
  end)
  if not ok or not target_rot then return stop("could not align piece") end
  actor:Call("K2_SetActorRotation", item.original_rot, true)
  local base_start_pose = actor_pose(base)
  if not base_start_pose then return stop("root transform unavailable") end
  local target_ok, latest_target = pcall(function()
    return graph:Call("GetPieceCenterIfItWereInConnectedPiece", item.piece, base)
  end)
  latest_target = target_ok and vec(latest_target) or item.target
  local target_local = world_to_local(base_start_pose, latest_target)
  local base_start_rot = base_start_pose.rotation
  local item_key = actor:GetAddress()
  state.active_items[item_key] = item

  local puzzle_pieces = graph:Get("PuzzlePieces") or {}
  local duration_ms = math.max(240, math.min(850, 850 - #puzzle_pieces * 1.5))
  local epoch = state.epoch
  local root_count = #(base:Get("Pieces") or {})
  local tick_delay = root_count > 650 and 16
      or (state.target_concurrency > 1 and 22 or state.frame_delay_ms)
  local frame_count = math.max(1, math.floor(duration_ms / tick_delay + 0.5))
  local function tick(frame)
    if GEN ~= _G._PP_ANIMATED_COMPLETION_GEN or epoch ~= state.epoch then return end
    if not valid(graph) or not first_piece(base) or not first_piece(actor) then
      return stop("puzzle changed during animation")
    end
    local t = math.min(frame / frame_count, 1)
    local ease = t * t * (3 - 2 * t)
    -- Follow the central piece even while the player moves the hand.
    local live_pose = actor_pose(base)
    if not live_pose then return stop("root transform changed unexpectedly") end
    local destination = local_to_world(live_pose, target_local)
    local dx, dy, dz = destination.X-item.from.X,
                       destination.Y-item.from.Y, destination.Z-item.from.Z
    local horizontal = math.sqrt(dx*dx + dy*dy)
    local lateral = math.min(horizontal * 0.22, 35)
    local side_x, side_y = 0, 0
    if horizontal > 0.001 then
      side_x, side_y = -dy / horizontal * lateral, dx / horizontal * lateral
    end
    local control = {
      X = (item.from.X + destination.X) * 0.5 + side_x,
      Y = (item.from.Y + destination.Y) * 0.5 + side_y,
      Z = (item.from.Z + destination.Z) * 0.5 + math.min(25 + math.abs(dz)*0.1, 55),
    }
    local inv = 1 - ease
    local location = {
      X = inv*inv*item.from.X + 2*inv*ease*control.X + ease*ease*destination.X,
      Y = inv*inv*item.from.Y + 2*inv*ease*control.Y + ease*ease*destination.Y,
      Z = inv*inv*item.from.Z + 2*inv*ease*control.Z + ease*ease*destination.Z,
    }
    local base_now_rot = live_pose.rotation
    local target_now_rot = target_rot
    if base_now_rot then
      target_now_rot = {
        Pitch = target_rot.Pitch + angle_lerp(base_start_rot.Pitch, base_now_rot.Pitch, 1) - base_start_rot.Pitch,
        Yaw = target_rot.Yaw + angle_lerp(base_start_rot.Yaw, base_now_rot.Yaw, 1) - base_start_rot.Yaw,
        Roll = target_rot.Roll + angle_lerp(base_start_rot.Roll, base_now_rot.Roll, 1) - base_start_rot.Roll,
      }
    end
    local rotation = {
      Pitch = angle_lerp(item.original_rot.Pitch, target_now_rot.Pitch, ease),
      Yaw = angle_lerp(item.original_rot.Yaw, target_now_rot.Yaw, ease),
      Roll = angle_lerp(item.original_rot.Roll, target_now_rot.Roll, ease),
    }
    local move_ok, moved = pcall(function()
      local result = actor:Call("K2_SetActorLocationAndRotation", location, rotation, false, {}, true)
      actor:Call("SyncPiecesTransform", 0)
      return result
    end)
    if not move_ok or not moved then return stop("piece movement rejected") end
    if frame == math.floor(frame_count / 2) then
      local actual = vec(actor:Call("K2_GetActorLocation"))
      local mesh = get_center(item.piece)
      local ad = actual and math.sqrt((actual.X-item.from.X)^2
        +(actual.Y-item.from.Y)^2+(actual.Z-item.from.Z)^2) or -1
      local md = mesh and math.sqrt((mesh.X-item.from.X)^2
        +(mesh.Y-item.from.Y)^2+(mesh.Z-item.from.Z)^2) or -1
      state.last_motion = actor_name .. " actorDelta=" .. string.format("%.1f", ad)
        .. " meshDelta=" .. string.format("%.1f", md)
      if state.completed % 25 == 0 then
        Log(TAG .. ": midway " .. state.last_motion)
      end
    end
    if frame < frame_count then
      ExecuteWithDelay(tick_delay, function() tick(frame + 1) end)
      return
    end
    -- The anchor may have moved or rotated in the player's hand during the
    -- flight. Finish at the latest matching location and exact game rotation
    -- before asking the graph to join the pieces.
    local final_pose = actor_pose(base)
    local final_target = final_pose and local_to_world(final_pose, target_local)
        or destination
    actor:Call("RotateRightToTheOtherConnectedPiece", base)
    local final_rotation = rot(actor:Call("K2_GetActorRotation")) or rotation
    local aligned = actor:Call("K2_SetActorLocationAndRotation", final_target,
                               final_rotation, false, {}, true)
    if not aligned then return stop("final magnetic alignment rejected") end
    actor:Call("SyncPiecesTransform", 0)
    -- The reflected ConnectConnectedPieces entry point is a network RPC and
    -- blocks when called directly from a delayed Lua callback. Merge locally,
    -- then send the same progress events through the event manager.
    local before_count = #(base:Get("Pieces") or {})
    local merge_started = os.clock()
    local connected, reason = pcall(function()
      graph:Call("ConnectConnectedPiecesSilent", base, actor)
    end)
    mark_perf("merge", merge_started)
    local now_count = valid(base) and #(base:Get("Pieces") or {}) or 0
    if not connected or now_count < before_count + item.count then
      if valid(actor) then
        actor:Call("K2_SetActorLocationAndRotation", item.from, item.original_rot, false, {}, true)
      end
      return stop(connected and "native merge did not add the piece" or reason)
    end
    state.active_items[item_key] = nil
    state.selected[item_key] = nil
    state.candidate_cache[item_key] = nil
    state.completed = state.completed + item.count
    local events = FindFirstOf("BP_EventManager_C")
    if valid(events) then
      local info = {
        PieceAName = piece_name,
        PieceAId = piece_id,
        NumberOfPiecesAdded = item.count,
        NumberOfPiecesAddedTo = before_count,
        NumberOfPiecesInvolvedInConnectedEdges = item.count + before_count,
        ReleasingHand = 2,
        MergedConnectedPiece = base,
      }
      local event_ok, event_err = pcall(function()
        events:Call("BroadcastPuzzlePiecesConnected", info)
      end)
      if not event_ok then return stop("connection event failed: " .. tostring(event_err)) end
      if graph:Call("IsPuzzleFinished") then
        local finish_ok, finish_err = pcall(function()
          events:Call("BroadcastPuzzleFinished")
        end)
        if not finish_ok then return stop("finish event failed: " .. tostring(finish_err)) end
      end
    end
    -- The native silent merge leaves an empty ConnectedPiece actor behind.
    -- Release it, then request the engine's own collection after this merge.
    if valid(actor) and #(actor:Get("Pieces") or {}) == 0 then
      pcall(function() DestroyActor(actor) end)
    end
    local gc_started = os.clock()
    local gc_ok, gc_err = pcall(function()
      local system = GetCDO("KismetSystemLibrary")
      if system then system:Call("CollectGarbage") end
    end)
    mark_perf("gc_request", gc_started)
    if not gc_ok then LogWarn(TAG .. ": post-merge GC: " .. tostring(gc_err)) end
    if state.completed % 25 == 0 or graph:Call("IsPuzzleFinished") then
      Log(TAG .. ": joined " .. actor_name .. "; added=" .. item.count
          .. " assembled=" .. now_count)
    end
    if after then
      state.active_count = math.max(0, state.active_count - 1)
      schedule_fill()
    else
      state.running = false
    end
  end
  ExecuteWithDelay(tick_delay, function() tick(1) end)
end

local function stage_work_page(first_item, entries)
  local shelf = first_item.shelfable and first_item.shelfable:Get("Shelf")
  if not valid(shelf) then return false end
  local current_tab = shelf:Call("GetCurrentOnShelfTab")
  if state.work_page == nil then
    local tabs = shelf:Get("Tabs") or {}
    local best_tab, most_free = current_tab, -1
    for tab = 0, #tabs - 1 do
      local count = 0
      for slot = 0, 132 do
        if shelf:Call("SlotCanBeUsedForSpawn", slot)
            and not valid(shelf:Call("GetOnShelfShelfableAtIndexInTab",
                                      slot, tab)) then
          count = count + 1
        end
      end
      if count > most_free then best_tab, most_free = tab, count end
    end
    state.work_page = best_tab
  end
  if state.work_page ~= current_tab then
    state.page_transition = true
    shelf:Call("PutTabOnShelf", state.work_page, true)
    Log(TAG .. ": selected work page " .. tostring(state.work_page))
    local epoch = state.epoch
    local function wait_for_page(attempt)
      if GEN ~= _G._PP_ANIMATED_COMPLETION_GEN or epoch ~= state.epoch then return end
      if shelf:Call("ShelfIsInTabSwitchAnimation") and attempt < 25 then
        ExecuteWithDelay(80, function() wait_for_page(attempt + 1) end)
      else
        state.page_transition = false
        schedule_fill()
      end
    end
    ExecuteWithDelay(80, function() wait_for_page(1) end)
    return true
  end
  local free_slots = {}
  for slot = 0, 132 do
    if shelf:Call("SlotCanBeUsedForSpawn", slot)
        and not valid(shelf:Call("GetOnShelfShelfableAtIndexInTab",
                                  slot, current_tab)) then
      free_slots[#free_slots+1] = slot
      if #free_slots >= state.target_concurrency then break end
    end
  end
  if #free_slots < math.min(state.target_concurrency, 4) then
    local tabs = shelf:Get("Tabs") or {}
    local next_tab, most_free = nil, 0
    for tab = 0, #tabs - 1 do
      if tab ~= current_tab then
        local count = 0
        for slot = 0, 132 do
          if shelf:Call("SlotCanBeUsedForSpawn", slot)
              and not valid(shelf:Call("GetOnShelfShelfableAtIndexInTab",
                                        slot, tab)) then
            count = count + 1
          end
        end
        if count > most_free then next_tab, most_free = tab, count end
      end
    end
    if next_tab and most_free > #free_slots then
      state.page_transition = true
      shelf:Call("PutTabOnShelf", next_tab, true)
      Log(TAG .. ": selected work page " .. next_tab .. " ("
          .. most_free .. " free slots)")
      local epoch = state.epoch
      local function wait_for_page(attempt)
        if GEN ~= _G._PP_ANIMATED_COMPLETION_GEN or epoch ~= state.epoch then return end
        if shelf:Call("ShelfIsInTabSwitchAnimation") and attempt < 25 then
          ExecuteWithDelay(80, function() wait_for_page(attempt + 1) end)
        else
          state.page_transition = false
          schedule_fill()
        end
      end
      ExecuteWithDelay(80, function() wait_for_page(1) end)
      return true
    end
  end
  if #free_slots == 0 then return false end
  local wave_order = bfs_order(state.graph, state.base)
  table.sort(entries, function(a,b)
    local ar = wave_order and wave_order[a.piece:GetAddress()]
        or a.root_distance or math.huge
    local br = wave_order and wave_order[b.piece:GetAddress()]
        or b.root_distance or math.huge
    return ar < br
  end)
  local staged = 0
  local first_staged_piece = nil
  for _, entry in ipairs(entries) do
    if staged >= #free_slots then break end
    local sh = entry.shelfable
    local on_shelf = valid(sh) and sh:Call("IsShelfableOnShelf")
    local active_tab = on_shelf and sh:Call("IsShelfableOnActiveTab")
    if on_shelf and not active_tab
        and not state.selected[entry.actor:GetAddress()] then
      local old_tab, old_slot = entry.tab_index, entry.slot_index
      local slot = free_slots[staged + 1]
      local removed = shelf:Call("RemoveShelfable", sh)
      local added = removed and shelf:Call("AddShelfableToCurrentTabAtIndex",
                                            slot, sh)
      if added then
        staged = staged + 1
        first_staged_piece = first_staged_piece or entry.piece
        entry.tab_index, entry.slot_index = current_tab, slot
      elseif removed then
        shelf:Call("AddShelfableToTabAtIntex", old_tab, old_slot, sh)
      end
    end
  end
  if staged == 0 then return false end
  state.page_transition = true
  shelf:Call("PutTabOnShelf", current_tab, true)
  Log(TAG .. ": staged " .. staged .. " needed pieces on visible page "
      .. tostring(current_tab))
  local epoch = state.epoch
  local function wait_for_page(attempt)
    if GEN ~= _G._PP_ANIMATED_COMPLETION_GEN or epoch ~= state.epoch then return end
    if (shelf:Call("ShelfIsInTabSwitchAnimation")
        or not nonzero(get_center(first_staged_piece))) and attempt < 25 then
      ExecuteWithDelay(80, function() wait_for_page(attempt + 1) end)
      return
    end
    state.page_transition = false
    schedule_fill()
  end
  ExecuteWithDelay(80, function() wait_for_page(1) end)
  return true
end

schedule_fill = function()
  if state.running and valid(state.base) then
    local now = os.time()
    if state.last_rss_time ~= now then
      state.last_rss_time = now
      local ok, rss = pcall(function()
        local file = io.open("/proc/self/status", "r")
        if not file then return nil end
        local status = file:read("*a")
        file:close()
        return tonumber(status:match("VmRSS:%s*(%d+)"))
      end)
      if ok then state.rss_kib = rss end
    end
    local rss = state.rss_kib
    local safe_parallel
    if rss then
      safe_parallel = rss > 2800000 and 1
          or (rss > 2400000 and 3
          or (rss > 1800000 and 6 or 10))
    else
      local root_count = #(state.base:Get("Pieces") or {})
      safe_parallel = root_count > 650 and 1
          or (root_count > 450 and 2 or 10)
    end
    local wave_parallel = state.completed < 2 and 1
        or (state.completed < 5 and 2
        or (state.completed < 12 and 4
        or (state.completed < 20 and 6 or 10)))
    local next_parallel = math.min(state.max_concurrency or 1,
                                   safe_parallel, wave_parallel)
    if next_parallel ~= state.target_concurrency then
      Log(TAG .. ": parallel limit " .. next_parallel .. " rss_kib="
          .. tostring(rss or "unavailable"))
    end
    state.target_concurrency = next_parallel
  end
  if not state.running or state.fill_scheduled or state.page_transition
      or state.active_count >= state.target_concurrency then return end
  state.fill_scheduled = true
  local epoch = state.epoch
  ExecuteWithDelay(25, function()
    state.fill_scheduled = false
    if GEN ~= _G._PP_ANIMATED_COMPLETION_GEN or epoch ~= state.epoch
        or not state.running or state.page_transition then return end
    local item, err, entries = choose_neighbor(state.graph, state.base,
                                               state.selected)
    if not item then
      if state.active_count == 0 then
        local finished = state.graph:Call("IsPuzzleFinished")
        stop(finished and "puzzle completed" or err)
      end
      return
    end
    local shelfable = item.shelfable
    local off_page = valid(shelfable) and shelfable:Call("IsShelfableOnShelf")
        and not shelfable:Call("IsShelfableOnActiveTab")
    if off_page and state.active_count > 0 then return end
    if off_page and stage_work_page(item, entries or {}) then return end
    if off_page then state.page_transition = true end
    state.selected[item.actor:GetAddress()] = true
    state.active_count = state.active_count + 1
    begin_piece(true, item)
    if not state.page_transition then schedule_fill() end
  end)
end

local organize_shelf
organize_shelf = function(on_done, pass)
  pass = pass or 1
  if state.organizing or state.organize_pending then
    return true, "already organizing"
  end
  local graph = FindFirstOf("BP_GraphManager_C")
  local shelf = FindFirstOf("ShelfComponentNative")
  local base = valid(graph) and choose_base(graph)
  if not valid(graph) or not valid(shelf) or not valid(base) then
    return false, "puzzle or shelf not ready"
  end
  local wave_order = bfs_order(graph, base)
  local tabs = shelf:Get("Tabs") or {}
  local job = { slots = {}, extra_slots = {}, items = {},
                cursor = 0, total = #tabs * 133,
                distance_cursor = 1, swap_cursor = 1, swaps = 0 }
  state.organizing = true
  state.organize_progress = "collecting"
  state.organize_epoch = (state.organize_epoch or 0) + 1
  local epoch = state.organize_epoch
  local function current()
    return GEN == _G._PP_ANIMATED_COMPLETION_GEN
      and state.organizing and epoch == state.organize_epoch
      and valid(graph) and valid(shelf) and valid(base)
  end
  local function fail(message)
    state.organizing = false
    state.organize_progress = "failed: " .. tostring(message)
    Log(TAG .. ": shelf order " .. state.organize_progress)
  end
  local collect, measure, swap
  collect = function()
    if not current() then return end
    for _ = 1, 20 do
      if job.cursor >= job.total then
        for _, slot in ipairs(job.extra_slots) do
          job.slots[#job.slots+1] = slot
        end
        state.organize_progress = "measuring"
        ExecuteWithDelay(1, measure)
        return
      end
      local tab = math.floor(job.cursor / 133)
      local slot = job.cursor % 133
      job.cursor = job.cursor + 1
      local sh = shelf:Call("GetOnShelfShelfableAtIndexInTab", slot, tab)
      local entry = {tab=tab,slot=slot,shelfable=valid(sh) and sh or nil}
      if shelf:Call("SlotCanBeUsedForSpawn", slot) then
        job.slots[#job.slots+1] = entry
      elseif entry.shelfable then
        job.extra_slots[#job.extra_slots+1] = entry
      end
      if entry.shelfable then
        job.items[#job.items+1] = entry
      end
    end
    ExecuteWithDelay(1, collect)
  end
  measure = function()
    if not current() then return end
    local origin = vec(base:Call("K2_GetActorLocation"))
    if not origin then return fail("root has no position") end
    for _ = 1, 20 do
      local entry = job.items[job.distance_cursor]
      if not entry then
        job.desired = {}
        job.occupant = {}
        job.positions = {}
        for i, slot in ipairs(job.slots) do
          job.occupant[i] = slot.shelfable
          if slot.shelfable then
            job.positions[slot.shelfable:GetAddress()] = i
          end
        end
        for i, item in ipairs(job.items) do job.desired[i] = item end
        table.sort(job.desired, function(a,b)
          if a.distance == b.distance then
            if a.tab == b.tab then return a.slot < b.slot end
            return a.tab < b.tab
          end
          return a.distance < b.distance
        end)
        state.organize_progress = "reordering 0/" .. #job.items
        ExecuteWithDelay(1, swap)
        return
      end
      local owner = entry.shelfable:Call("GetOwner")
      local piece = first_piece(owner)
      local ok, point = pcall(function()
        return graph:Call("GetPieceCenterIfItWereInConnectedPiece", piece, base)
      end)
      point = ok and vec(point) or nil
      entry.distance = point and math.sqrt((point.X-origin.X)^2
          +(point.Y-origin.Y)^2+(point.Z-origin.Z)^2) or math.huge
      if wave_order and piece then
        entry.distance = wave_order[piece:GetAddress()] or entry.distance
      end
      job.distance_cursor = job.distance_cursor + 1
    end
    ExecuteWithDelay(1, measure)
  end
  swap = function()
    if not current() then return end
    for _ = 1, 4 do
      local i = job.swap_cursor
      if i > #job.items then
        local current_tab = shelf:Call("GetCurrentOnShelfTab")
        shelf:Call("PutTabOnShelf", current_tab, true)
        state.organizing = false
        if pass == 1 then
          state.organize_progress = "checking order"
          state.organize_pending = true
          ExecuteWithDelay(600, function()
            state.organize_pending = false
            if GEN == _G._PP_ANIMATED_COMPLETION_GEN and valid(graph) then
              organize_shelf(on_done, 2)
            end
          end)
        else
          state.organized_graph_addr = graph:GetAddress()
          state.organize_progress = "done: " .. #job.items
              .. " shelved pieces, " .. job.swaps .. " final swaps"
          Log(TAG .. ": shelf order " .. state.organize_progress)
          if on_done then ExecuteWithDelay(600, on_done) end
        end
        return
      end
      local wanted = job.desired[i].shelfable
      local current_occupant = job.occupant[i]
      if not current_occupant
          or current_occupant:GetAddress() ~= wanted:GetAddress() then
        local j = job.positions[wanted:GetAddress()]
        if not j then return fail("missing source slot") end
        local displaced = current_occupant
        local slot_a, slot_b = job.slots[i], job.slots[j]
        local removed_b = shelf:Call("RemoveShelfable", wanted)
        local removed_a = removed_b and
            (not displaced or shelf:Call("RemoveShelfable", displaced))
        if not removed_a or not removed_b then
          if removed_a and displaced then shelf:Call("AddShelfableToTabAtIntex",
              slot_a.tab, slot_a.slot, displaced) end
          if removed_b then shelf:Call("AddShelfableToTabAtIntex",
              slot_b.tab, slot_b.slot, wanted) end
          return fail("remove failed at " .. i)
        end
        local added_a = not displaced or shelf:Call("AddShelfableToTabAtIntex",
            slot_b.tab, slot_b.slot, displaced)
        local added_b = added_a and shelf:Call("AddShelfableToTabAtIntex",
            slot_a.tab, slot_a.slot, wanted)
        if not added_a or not added_b then
          if added_a and displaced then shelf:Call("RemoveShelfable", displaced) end
          if displaced then shelf:Call("AddShelfableToTabAtIntex",
              slot_a.tab,slot_a.slot,displaced) end
          shelf:Call("AddShelfableToTabAtIntex", slot_b.tab,slot_b.slot,wanted)
          return fail("add failed at " .. i)
        end
        job.occupant[i], job.occupant[j] = wanted, displaced
        job.positions[wanted:GetAddress()] = i
        if displaced then job.positions[displaced:GetAddress()] = j end
        job.swaps = job.swaps + 1
      end
      job.swap_cursor = i + 1
    end
    state.organize_progress = "reordering " .. job.swap_cursor .. "/" .. #job.items
    ExecuteWithDelay(1, swap)
  end
  ExecuteWithDelay(1, collect)
  return true, "shelf ordering started"
end

local function start(all)
  if state.running then return false, "already animating" end
  local graph = FindFirstOf("BP_GraphManager_C")
  if not valid(graph) then return false, "puzzle graph is not loaded" end
  if all and state.organized_graph_addr ~= graph:GetAddress() then
    return organize_shelf(function()
      if state.organized_graph_addr == graph:GetAddress() then start(true) end
    end)
  end
  state.graph = graph
  state.base = choose_base(graph)
  if not state.base then return false, "no placed puzzle piece" end
  local choice, err = choose_neighbor(graph, state.base)
  if not choice then return false, err end
  state.epoch = state.epoch + 1
  state.running = true
  state.completed = 0
  state.validation_counter = 0
  state.active_items = {}
  state.active_count = 0
  state.selected = {}
  state.candidate_cache = {}
  state.page_transition = false
  state.work_page = nil
  local puzzle_pieces = graph:Get("PuzzlePieces") or {}
  state.max_concurrency = all and math.max(1, math.min(10,
    math.floor(#puzzle_pieces / 100))) or 1
  state.target_concurrency = state.max_concurrency
  if all then
    schedule_fill()
  else
    begin_piece(false, choice)
  end
  return true, all and "animated completion started" or "one-piece animation started"
end

local function reset_old_button_latch()
  local tool = FindFirstOf("BP_Cheattool_C")
  if valid(tool) and tool:Get("alreadyCheated") then
    tool:Set("alreadyCheated", false)
  end
end

_G.PP_AnimatedCompletion = {
  preview = preview,
  organize_shelf = function() return organize_shelf() end,
  step_once = function() return start(false) end,
  start = function() return start(true) end,
  stop = stop,
  perf = function()
    local rows = {}
    for name, row in pairs(perf) do
      rows[#rows+1] = name .. " n=" .. row.count
          .. " avg=" .. string.format("%.2f", row.total / row.count)
          .. " max=" .. string.format("%.2f", row.max) .. "ms"
    end
    table.sort(rows)
    return table.concat(rows, "; ")
  end,
  status = function()
    return "enabled=" .. tostring(state.enabled) .. " running=" .. tostring(state.running)
      .. " joined=" .. tostring(state.completed) .. " flying=" .. tostring(state.active_count)
      .. "/" .. tostring(state.target_concurrency)
      .. " shelf=" .. tostring(state.organize_progress or "idle")
      .. " motion=" .. state.last_motion
  end,
  enable = function(value) state.enabled = value == true; return state.enabled end,
}

local function intercept_cheat(source)
  if not state.enabled then return false end
  if state.running then return "BLOCK" end
  if not state.click_armed then return "BLOCK" end
  state.click_armed = false
  ExecuteWithDelay(400, function() state.click_armed = true end)
  Log(TAG .. ": button click " .. source)
  if not state.running then
    ExecuteWithDelay(10, function()
      if GEN ~= _G._PP_ANIMATED_COMPLETION_GEN or state.running then return end
      local ok, message = start(true)
      Log(TAG .. ": cheat button: " .. tostring(message))
    end)
  end
  return "BLOCK"
end
RegisterPreHook("BP_Cheattool_C:OnStatechanged", function()
  return intercept_cheat("button state")
end)
RegisterPreHook("BP_Cheattool_C:CompeletionCheat", function()
  return "BLOCK"
end)
RegisterPreHook("ToolBoxNative:OnPuzzleLoadingFinished", function()
  if state.running or state.organizing or state.organize_pending then
    stop("new puzzle loaded")
  end
  state.organized_graph_addr = nil
  state.candidate_cache = {}
  state.bfs_order = nil
  state.bfs_graph_addr = nil
  state.bfs_base_addr = nil
  state.last_held = nil
  ExecuteWithDelay(500, reset_old_button_latch)
end)
RegisterPostHook("Grabber2DNative:BroadcastOnGrabberGrabbed", function(_, grabbed)
  local ok, owner = pcall(function()
    local object = grabbed and grabbed:get()
    return object and object:Call("GetOwner")
  end)
  if ok and valid(owner) and first_piece(owner) then
    state.last_held = owner
  end
end)
ExecuteWithDelay(500, reset_old_button_latch)
Log(TAG .. ": loaded (animated cheat button enabled)")
