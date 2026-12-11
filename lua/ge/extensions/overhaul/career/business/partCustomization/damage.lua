-- Damage on business cars in a parts session: lets a damaged car be shopped for, and keeps the damage on every
-- part that isn't replaced. Previews respawn the car without damage, so the first session takes a snapshot.
-- Read records, session hooks, parts list, then the returned API. Personal cars keep the repair requirement.
local keptDamage = require("overhaul/lib/repair/keptDamage")

local installer = {}

function installer.new(inputs)
  local runtime = inputs.runtime
  local sharedParts = inputs.parts

  local POLL_INTERVAL_SECONDS = 0.25

  -- One record per damaged car in a parts session, keyed by business and vehicle:
  -- {key, businessId, vehicleId, vehId, file, conditions, replaced, ready, beamDamage, treeShown, respawned}.
  local records = {}
  local recordCount = 0
  local pollTimer = 0

  local function keyFor(businessId, vehicleId)
    return tostring(businessId) .. "|" .. tostring(vehicleId)
  end

  local function spawnedIdOf(businessId, vehicleId)
    return overhaul_career_business_fleet.getSpawnedVehicleId(businessId, vehicleId)
  end

  local function sessionFor(record)
    return sharedParts.session.sessionMatches(record.businessId, record.vehicleId) and runtime.currentSession or nil
  end

  -- Records ------------------------------------------------------------------------------------------

  local function lowerPaidConditions(record, damaged, addMissing)
    local fleet = overhaul_career_business_fleet
    local vehicle = fleet.getVehicleById(record.businessId, record.vehicleId)
    if not vehicle or type(vehicle.partConditions) ~= "table" then return end
    local conditions = deepcopy(vehicle.partConditions)
    if addMissing then
      for partPath, condition in pairs(damaged) do conditions[partPath] = conditions[partPath] or deepcopy(condition) end
    end
    keptDamage.lowerIntegrity(conditions, damaged)
    fleet.updateVehicle(record.businessId, record.vehicleId, {partConditions = conditions})
  end

  -- The damage may be only on the live car; the paid record, session and quotes must see it too.
  local function markPaidVehicleDamaged(record)
    local damaged = keptDamage.damagedOnly(record.conditions)
    for partPath in pairs(damaged) do
      if record.replaced[keptDamage.slotOf(partPath)] then damaged[partPath] = nil end
    end
    if not next(damaged) then return end
    lowerPaidConditions(record, damaged, true)
    local session = sessionFor(record)
    if session then
      keptDamage.lowerIntegrity(session.initial.partConditions, damaged)
      keptDamage.lowerIntegrity(session.preview.partConditions, damaged)
    end
  end

  local function onLiveConditions(record, live)
    if records[record.key] ~= record then return end
    keptDamage.mergeLive(record.conditions, live)
    record.beamDamage = keptDamage.beamDamage(record.file)
    record.ready = true
    markPaidVehicleDamaged(record)
    -- A list requested before this reply had no damage on it.
    if record.treeShown then
      overhaul_career_business_computer.requestVehiclePartsTree(record.businessId, record.vehicleId)
    end
  end

  -- Starts keeping a damaged car's damage; returns the record only when it is new.
  local function begin(businessId, vehicleId)
    if sharedParts.baseline.isPersonalVehicleId(vehicleId) then return nil end
    local key = keyFor(businessId, vehicleId)
    -- A purchase closes and reopens the session at once: the damage from its first opening still counts.
    if records[key] then return nil end
    local vehId = spawnedIdOf(businessId, vehicleId)
    local object = vehId and getObjectByID(vehId)
    if not object then return nil end
    local vehicle = overhaul_career_business_fleet.getVehicleById(businessId, vehicleId)
    local conditions = vehicle and vehicle.partConditions or {}
    local live = map and map.objects and map.objects[vehId]
    local liveDamage = live and tonumber(live.damage) or 0
    if liveDamage < 1 and not next(keptDamage.damagedOnly(conditions)) then return nil end

    recordCount = recordCount + 1
    local record = {
      key = key, businessId = businessId, vehicleId = vehicleId, vehId = vehId,
      file = keptDamage.snapshotFile("business_" .. recordCount),
      conditions = deepcopy(conditions), replaced = {},
    }
    records[key] = record
    keptDamage.capture(object, record.file, function(liveConditions) onLiveConditions(record, liveConditions) end)
    return record
  end

  local function discard(record)
    if not record then return end
    records[record.key] = nil
    keptDamage.removeSnapshot(record.file)
  end

  -- Bends the unreplaced parts of the respawned car again, and keeps them broken on the paid record.
  local function restore(record)
    local slots = keptDamage.slotsToRestore(record.conditions, record.replaced)
    if not next(slots) then
      keptDamage.removeSnapshot(record.file)
      return
    end
    local kept = {}
    for partPath, condition in pairs(keptDamage.damagedOnly(record.conditions)) do
      if slots[keptDamage.slotOf(partPath)] then kept[partPath] = condition end
    end
    core_jobsystem.create(function(job)
      job.sleep(keptDamage.RESTORE_DELAY)
      local vehId = spawnedIdOf(record.businessId, record.vehicleId)
      if keptDamage.reload(vehId and getObjectByID(vehId), record.file, slots) > 0 then
        log("I", "businessPartCustomization", "Reloaded damage on business vehicle " .. tostring(record.vehicleId))
      end
      job.sleep(keptDamage.CAPTURE_DELAY)
      lowerPaidConditions(record, kept)
      keptDamage.removeSnapshot(record.file)
    end)
  end

  -- Session hooks ------------------------------------------------------------------------------------

  -- Ends the records whose session is over. A session that changed nothing leaves the dented car in place.
  local function onUpdate(dtReal)
    if not next(records) then return end
    pollTimer = pollTimer + (dtReal or 0)
    if pollTimer < POLL_INTERVAL_SECONDS then return end
    pollTimer = 0
    for key, record in pairs(records) do
      if not sessionFor(record) then
        records[key] = nil
        local respawned = record.respawned or spawnedIdOf(record.businessId, record.vehicleId) ~= record.vehId
        if record.ready and respawned then
          restore(record)
        else
          keptDamage.removeSnapshot(record.file)
        end
      end
    end
  end

  local function onVehicleSpawned(vehId)
    for _, record in pairs(records) do
      if record.vehId == vehId then record.respawned = true end
    end
  end

  -- The slots whose part differs from the paid build, and those given a new part of the same kind.
  local function changedSlots(session)
    local slots = {}
    local before = session.initial and session.initial.partList or {}
    local after = session.preview and session.preview.partList or {}
    for slot, name in pairs(before) do
      if after[slot] ~= name then slots[slot] = true end
    end
    for slot, name in pairs(after) do
      if before[slot] ~= name then slots[slot] = true end
    end
    for _, part in ipairs(session.replacementParts or {}) do
      if part.slotPath then slots[part.slotPath] = true end
    end
    return slots
  end

  -- Must run before the session's preview becomes its paid build.
  local function markReplaced(session)
    local record = records[keyFor(session.businessId, session.vehicleId)]
    if not record then return end
    for slot in pairs(changedSlots(session)) do record.replaced[slot] = true end
  end

  -- A build's conditions leave out parts fitted to a changed one, which would come out healthy.
  -- partList is the build's parts by slot.
  local function keepConditions(session, conditions, partList)
    local record = records[keyFor(session.businessId, session.vehicleId)]
    if not record then return end
    local changed = changedSlots(session)
    local damaged = keptDamage.damagedOnly(record.conditions)
    for partPath, condition in pairs(damaged) do
      local slot = keptDamage.slotOf(partPath)
      if not slot or record.replaced[slot] or changed[slot] or slot .. (partList[slot] or "") ~= partPath then
        damaged[partPath] = nil
      else
        conditions[partPath] = conditions[partPath] or deepcopy(condition)
      end
    end
    keptDamage.lowerIntegrity(conditions, damaged)
  end

  -- Parts list ---------------------------------------------------------------------------------------

  -- Whether this is the paid, damaged part in its slot, not replaced yet.
  local function isReplaceable(businessId, vehicleId, slotPath, partName)
    local record = records[keyFor(businessId, vehicleId)]
    if not record or not record.ready or not slotPath or not partName or partName == "" then return false end
    if not keptDamage.isDamaged(record.conditions[slotPath .. partName]) then return false end
    if record.replaced[slotPath] then return false end
    local session = sessionFor(record)
    local paid = session and session.initial and session.initial.partList
    return not paid or paid[slotPath] == partName
  end

  -- The fitted part is listed as installed, which can't be bought. A damaged one is offered new, first in its list.
  local function offerReplacement(record, slot)
    for index, offer in ipairs(slot.availableParts or {}) do
      if offer.installed and not offer.fromInventory
        and isReplaceable(record.businessId, record.vehicleId, slot.path, offer.name) then
        offer.installed = false
        offer.replacesDamaged = true
        table.insert(slot.availableParts, 1, table.remove(slot.availableParts, index))
        return
      end
    end
  end

  local function showInPartsTree(businessId, vehicleId, tree)
    local record = records[keyFor(businessId, vehicleId)]
    if not record then return end
    record.treeShown = true
    if not record.ready then return end
    local session = sessionFor(record)
    local changed = session and changedSlots(session) or {}
    local labels = keptDamage.labelTree(tree.partTreeHierarchy, {
      conditions = record.conditions,
      beamDamage = record.beamDamage,
      isReplaced = function(slot)
        return record.replaced[slot] or changed[slot]
      end,
    })
    for _, slot in ipairs(tree.partsTree) do
      slot.damage = labels[slot.path]
      offerReplacement(record, slot)
    end
  end

  return {
    begin = begin,
    discard = discard,
    isKept = function(businessId, vehicleId) return records[keyFor(businessId, vehicleId)] ~= nil end,
    isReplaceable = isReplaceable,
    keepConditions = keepConditions,
    markReplaced = markReplaced,
    onUpdate = onUpdate,
    onVehicleSpawned = onVehicleSpawned,
    reset = function() for _, record in pairs(records) do discard(record) end end,
    showInPartsTree = showInPartsTree,
  }
end

return installer
