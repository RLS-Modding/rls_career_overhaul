-- Damage on parts a purchase does not replace: what to show, what to keep, and what to put back on the car.
-- Part previews respawn a car without damage, so shops take a snapshot first and restore it from here.
local vehicleCommands = require("overhaul/lib/vehicles/vehicleCommands")

local M = {}

local SNAPSHOT_DIR = "/temp/rls_career/keptDamage/"

-- Integrity below this, but above 0 (broken), is shown as damage. Ordinary wear stays unmarked.
local DAMAGED_BELOW = 0.9

-- Seconds after a respawn before old damage is loaded, and after that before the car is read again.
M.RESTORE_DELAY = 0.5
M.CAPTURE_DELAY = 1.5

-- Part conditions ------------------------------------------------------------------------------

-- "/a/b/partName" -> "/a/b/": conditions are keyed by part path, slots and snapshots by slot path.
function M.slotOf(partPath)
  return type(partPath) == "string" and partPath:match("^(.*/)[^/]*$") or nil
end

function M.integrity(condition)
  return type(condition) == "table" and tonumber(condition.integrityValue) or 1
end

function M.isDamaged(condition)
  return M.integrity(condition) < DAMAGED_BELOW
end

function M.damagedOnly(conditions)
  local damaged = {}
  for partPath, condition in pairs(conditions or {}) do
    if M.isDamaged(condition) then damaged[partPath] = deepcopy(condition) end
  end
  return damaged
end

-- Lowers known parts to the integrity in `damaged`, never raising one. Returns how many changed.
function M.lowerIntegrity(conditions, damaged)
  local changed = 0
  for partPath, condition in pairs(damaged or {}) do
    local known = conditions and conditions[partPath]
    if type(known) == "table" and M.integrity(condition) < M.integrity(known) then
      known.integrityValue = condition.integrityValue
      known.integrityState = deepcopy(condition.integrityState)
      changed = changed + 1
    end
  end
  return changed
end

-- Adds a car's live conditions to the ones known so far. A reply from an already respawned,
-- undamaged car cannot hide damage, because integrity is only ever lowered.
function M.mergeLive(conditions, live)
  for partPath, condition in pairs(live or {}) do
    if type(condition) == "table" and condition.integrityValue and not conditions[partPath] then
      conditions[partPath] = deepcopy(condition)
    end
  end
  M.lowerIntegrity(conditions, live)
end

-- Slots ----------------------------------------------------------------------------------------

-- Whether the slot, or a slot it sits inside, got a new part.
function M.underReplaced(slot, replaced)
  for replacedSlot in pairs(replaced or {}) do
    if slot:sub(1, #replacedSlot) == replacedSlot then return true end
  end
  return false
end

-- Slots whose dents go back on: damaged and not replaced. Nothing under a replaced part is included,
-- because the old bent shape of a child pulls its new, straight parent apart.
function M.slotsToRestore(conditions, replaced)
  local slots = {}
  for partPath, condition in pairs(conditions or {}) do
    local slot = M.slotOf(partPath)
    if slot and M.isDamaged(condition) and not M.underReplaced(slot, replaced) then slots[slot] = true end
  end
  return slots
end

-- Snapshots ------------------------------------------------------------------------------------

function M.snapshotFile(name)
  return SNAPSHOT_DIR .. name .. "_snapshot.json"
end

function M.removeSnapshot(file)
  if file and FS:fileExists(file) then FS:removeFile(file) end
end

local function readSnapshot(file)
  return file and FS:fileExists(file) and jsonReadFile(file) or nil
end

-- Queues a damage snapshot of the car into `file`, then passes on its live part conditions.
function M.capture(object, file, onConditions)
  FS:directoryCreate(SNAPSHOT_DIR, true)
  M.removeSnapshot(file)
  object:queueLuaCommand("extensions.load('overhaulDamageState'); if overhaulDamageState then "
    .. vehicleCommands.call("overhaulDamageState", "saveDamageData", file) .. " end")
  core_vehicleBridge.requestValue(object, function(reply)
    if reply and type(reply.result) == "table" then onConditions(reply.result) end
  end, 'getPartConditions')
end

local function beamCounts(state)
  local total, damaged = 0, 0
  for _, beam in pairs(state.beams or {}) do
    if type(beam) == "table" then
      total = total + 1
      if beam.broken or beam.deformed then damaged = damaged + 1 end
    end
  end
  return total, damaged
end

-- {[slot] = share of its beams that are broken or bent}. Body parts score only 0 or 1 for integrity,
-- so this is what tells a scraped fender from a crushed one.
function M.beamDamage(file)
  local snapshot = readSnapshot(file)
  if not snapshot then return nil end
  local shares = {}
  for slot, state in pairs(snapshot.partStates or {}) do
    local total, damaged = beamCounts(state)
    if total > 0 then shares[slot] = damaged / total end
  end
  return shares
end

-- Loads the dents of the given slots back onto the car; every other slot stays as it spawned.
-- Returns how many slots were bent back.
function M.reload(object, file, slots)
  local snapshot = object and readSnapshot(file)
  if not snapshot then return 0 end
  local skip, count = {}, 0
  for slot, state in pairs(snapshot.partStates or {}) do
    local _, damaged = beamCounts(state)
    if slots[slot] and damaged > 0 then count = count + 1 else skip[slot] = true end
  end
  if count > 0 then
    object:queueLuaCommand("extensions.load('overhaulDamageState'); "
      .. vehicleCommands.call("overhaulDamageState", "loadDamageData", file, skip))
  end
  return count
end

-- Part list labels -----------------------------------------------------------------------------

local function partLabel(condition, beamShare)
  if not M.isDamaged(condition) then return nil end
  local integrity = M.integrity(condition)
  local broken = integrity <= 0
  local share = broken and (beamShare or 0) or 1 - integrity
  local text = share > 0 and string.format("%d%% damaged", clamp(math.floor(share * 100 + 0.5), 1, 100)) or "broken"
  return {level = "part", text = text, search = text .. (broken and " broken" or " damaged")}
end

local function flatLabel(wheelNames)
  table.sort(wheelNames)
  local text = string.format("flat (%s)", table.concat(wheelNames, ", "))
  return {level = "part", text = text, search = text .. " broken"}
end

-- {[tyre slot] = {"FL", ...}} for the flat wheels of a tyre layout.
function M.flatTyres(layout)
  local flats = {}
  for _, wheel in ipairs(type(layout) == "table" and layout.wheels or {}) do
    local slot = wheel.flat == true and (wheel.containingSlot or M.slotOf(wheel.partPath))
    if slot then
      flats[slot] = flats[slot] or {}
      table.insert(flats[slot], tostring(wheel.name or "?"))
    end
  end
  return flats
end

-- Sets `damage` on every slot of a parts tree that holds a damaged part, or a healthy part with damaged
-- ones inside. `view` has conditions, and optionally beamDamage, flats and isReplaced(slot).
-- Returns the labels by slot path.
function M.labelTree(tree, view)
  local labels = {}
  local function walk(node)
    local below = 0
    for _, child in pairs(node.children or {}) do below = below + walk(child) end
    node.damage = nil
    local slot, partName = node.path, node.chosenPartName
    if type(slot) ~= "string" then return below end

    if partName and partName ~= "" and not (view.isReplaced and view.isReplaced(slot)) then
      local flat = view.flats and view.flats[slot]
      node.damage = flat and flatLabel(flat)
        or partLabel(view.conditions[slot .. partName], view.beamDamage and view.beamDamage[slot])
    end
    local own = node.damage and 1 or 0
    if own == 0 and below > 0 then
      node.damage = {level = "inside", search = string.format("%d damaged inside", below)}
    end
    labels[slot] = node.damage
    return own + below
  end
  walk(tree)
  return labels
end

return M
