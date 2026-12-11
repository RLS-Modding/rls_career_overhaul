-- Part shop damage: lets a damaged car be shopped for, and keeps the damage on every part that isn't replaced.
-- The preview respawns the car without damage, so each visit starts with a snapshot of the car as driven.
-- Read opening, labels, preview, checkout, then leaving without buying.
local keptDamage = require("overhaul/lib/repair/keptDamage")
local conditionCompatibility = require("overhaul/lib/parts/conditionCompatibility")

local M = {}

function M.create(ctx)
  -- The open visit: {inventoryId, file, conditions, tyres, beamDamage, replaced, previews, dented, closed}.
  local visit
  local visitCount = 0

  local function vehicleRecord(inventoryId)
    local vehicles = overhaul_career_garage_inventory.getVehicles()
    return vehicles and vehicles[inventoryId]
  end

  local function vehicleObject(inventoryId)
    local vehId = overhaul_career_garage_inventory.getVehicleIdFromInventoryId(inventoryId)
    return vehId and getObjectByID(vehId) or nil
  end

  -- Opening ------------------------------------------------------------------------------------

  -- Must run before anything respawns the car.
  local function begin(inventoryId)
    local record = vehicleRecord(inventoryId)
    visitCount = visitCount + 1
    visit = {
      inventoryId = inventoryId,
      -- One file per visit: a restore still running from the last checkout keeps its own.
      file = keptDamage.snapshotFile("shop_" .. tostring(inventoryId) .. "_" .. visitCount),
      conditions = deepcopy(record and record.partConditions or {}),
      previews = 0,
      tyres = overhaul_career_maintenance_tireSystem.captureTireStates(inventoryId),
    }
    local object = vehicleObject(inventoryId)
    if not object then return end
    local opened = visit
    keptDamage.capture(object, visit.file, function(live)
      if visit ~= opened or opened.closed then return end
      keptDamage.mergeLive(opened.conditions, live)
      ctx.onDamageKnown()
    end)
  end

  -- Labels -------------------------------------------------------------------------------------

  local function label(data)
    if not visit or not data.partTree then return end
    local cartSlots = data.shoppingCart and data.shoppingCart.partsIn or {}
    visit.beamDamage = visit.beamDamage or keptDamage.beamDamage(visit.file)
    -- The preview's own wheels overwrite the live layout, so show the flats the visit opened with.
    local flats = keptDamage.flatTyres(visit.tyres and visit.tyres.layout)
    local labels = keptDamage.labelTree(data.partTree, {
      conditions = visit.conditions,
      beamDamage = visit.beamDamage,
      flats = flats,
      isReplaced = function(slot) return cartSlots[slot] ~= nil end,
    })
    local initialParts = ctx.getInitialPartList()
    for _, slot in pairs(data.searchSlotList or {}) do
      slot.damage = labels[slot.path]
      -- The part a new copy would replace, named even while that copy is in the cart.
      local partName = initialParts[slot.path]
      local damaged = partName and (flats[slot.path] or keptDamage.isDamaged(visit.conditions[slot.path .. partName]))
      slot.damagedPartName = damaged and partName or nil
    end
  end

  -- Preview ------------------------------------------------------------------------------------

  local function slotsInCart()
    local slots = {}
    local cart = ctx.getShoppingCart()
    for _, parts in ipairs({cart and cart.partsIn or {}, cart and cart.partsOut or {}}) do
      for slot, part in pairs(parts) do
        slots[slot] = true
        if part.containingSlot then slots[part.containingSlot] = true end
      end
    end
    return slots
  end

  -- Runs before the preview car gets its conditions, so it reports the parts still on it as damaged.
  -- Otherwise the first save after checkout reads them back as healthy.
  local function keepInPreview(conditions)
    if not visit or visit.closed then return end
    visit.previews, visit.dented = visit.previews + 1, nil
    local cart = ctx.getShoppingCart()
    local kept = keptDamage.damagedOnly(visit.conditions)
    for partPath in pairs(kept) do
      if cart and cart.partsIn[keptDamage.slotOf(partPath)] then kept[partPath] = nil end
    end
    keptDamage.lowerIntegrity(conditions, kept)
    -- The car takes an empty state over the integrity number.
    conditionCompatibility.normalizeEmptyIntegrityStates(conditions)
  end

  -- Each preview respawns the car straight, so bend the parts that aren't in the cart again.
  local function showInPreview()
    if not visit or visit.closed then return end
    local opened, preview = visit, visit.previews
    core_jobsystem.create(function(job)
      job.sleep(keptDamage.RESTORE_DELAY)
      if visit ~= opened or opened.closed or opened.previews ~= preview then return end
      local slots = keptDamage.slotsToRestore(opened.conditions, slotsInCart())
      keptDamage.reload(vehicleObject(opened.inventoryId), opened.file, slots)
      opened.dented = true
    end)
  end

  -- A new tyre in the cart isn't fitted yet, so the preview's wheels would start from the old tyre's
  -- flat. They start fresh instead; a tyre taken back out of the cart gets its own state again.
  local function refreshPreviewTyres()
    if not visit or visit.closed or not visit.tyres then return end
    local tires = overhaul_career_maintenance_tireSystem
    local newSlots = {}
    local cart = ctx.getShoppingCart()
    for slot, part in pairs(cart and cart.partsIn or {}) do
      if part.partId == nil and not part.emptyPlaceholder then newSlots[part.containingSlot or slot] = true end
    end
    local wheels = tires.getWheelsInSlots(visit.tyres.layout, newSlots)
    if not next(wheels) and not visit.tyresChanged then return end
    visit.tyresChanged = true
    tires.restoreTireStates(visit.tyres, wheels)
    tires.refreshLiveTires(tonumber(visit.inventoryId))
  end

  local function restoreTyres()
    if not visit or not visit.tyresChanged then return end
    overhaul_career_maintenance_tireSystem.restoreTireStates(visit.tyres)
    visit.tyresChanged = nil
  end

  -- Checkout -----------------------------------------------------------------------------------

  local function keepConditions(inventoryId, conditions, replaced)
    local record = vehicleRecord(inventoryId)
    local kept = {}
    for partPath, condition in pairs(conditions) do
      if not replaced[keptDamage.slotOf(partPath)] then kept[partPath] = condition end
    end
    return keptDamage.lowerIntegrity(record and record.partConditions, kept)
  end

  -- A removed part goes into the parts inventory as damaged as it was on the car.
  local function keepRemovedPartDamage(part, condition)
    if not condition or keptDamage.integrity(condition) >= keptDamage.integrity(part.partCondition) then return end
    part.partCondition = part.partCondition and deepcopy(part.partCondition)
      or {odometer = condition.odometer or 0, visualValue = condition.visualValue or 1}
    part.partCondition.integrityValue = condition.integrityValue
    part.partCondition.integrityState = deepcopy(condition.integrityState)
  end

  -- Runs once the bought parts are on the vehicle record, which still has the preview's healthy conditions.
  local function keepAtCheckout(inventoryId)
    if not visit or visit.inventoryId ~= inventoryId then return end
    restoreTyres()
    local cart = ctx.getShoppingCart()
    local replaced = slotsInCart()
    visit.replaced = replaced
    keepConditions(inventoryId, visit.conditions, replaced)
    for _, part in pairs(cart.partsOut) do keepRemovedPartDamage(part, visit.conditions[part.partPath]) end
  end

  -- Runs after the purchase cleared the car's saved damage: bends the unreplaced parts again.
  local function finishCheckout()
    local bought = visit
    visit = nil
    if not bought or not bought.replaced then return end
    bought.closed = true
    local slots = keptDamage.slotsToRestore(bought.conditions, bought.replaced)
    if not next(slots) then
      keptDamage.removeSnapshot(bought.file)
      return
    end
    core_jobsystem.create(function(job)
      job.sleep(keptDamage.RESTORE_DELAY)
      -- The bought car is the last preview, which usually has its dents already.
      local dented = bought.dented
        or keptDamage.reload(vehicleObject(bought.inventoryId), bought.file, slots) > 0
      if dented then
        log("I", "partShopping", "Kept the damage of unreplaced parts on vehicle " .. tostring(bought.inventoryId))
        job.sleep(keptDamage.CAPTURE_DELAY)
        overhaul_career_repair_damageManager.saveDamageState(bought.inventoryId)
      end
      -- Without autosave the purchase rereads the car's conditions, which can land after checkout.
      job.sleep(keptDamage.CAPTURE_DELAY)
      keepConditions(bought.inventoryId, bought.conditions, bought.replaced)
      keptDamage.removeSnapshot(bought.file)
    end)
  end

  -- Leaving without buying ---------------------------------------------------------------------

  -- Returns the snapshot of the car as it was driven in, and whether a preview has replaced that car.
  local function cancel()
    if not visit then return nil end
    restoreTyres()
    visit.closed = true
    local file, previewed = visit.file, visit.previews > 0
    visit = nil
    return file, previewed
  end

  return {
    begin = begin,
    cancel = cancel,
    finishCheckout = finishCheckout,
    getVisit = function() return visit end,
    keepAtCheckout = keepAtCheckout,
    keepInPreview = keepInPreview,
    label = label,
    refreshPreviewTyres = refreshPreviewTyres,
    removeSnapshot = keptDamage.removeSnapshot,
    showInPreview = showInPreview,
    -- A shop that failed to open hands back the visit it would have replaced.
    setVisit = function(previous) visit = previous end,
  }
end

return M
