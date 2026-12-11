-- This Source Code Form is subject to the terms of the bCDDL, v. 1.1.
-- If a copy of the bCDDL was not distributed with this
-- file, You can obtain one at http://beamng.com/bCDDL-1.1.txt

-- RLS Career Overhaul · https://github.com/RLS-Modding/rls_career_overhaul
-- RLS modifications: Copyright (C) RLS Modding

-- Facility placement of loaner vehicles using owner-supplied helpers.
-- Company vehicles preserve reserved spot order and clear only ambient parked traffic.
-- When no spot takes a company vehicle, it goes on clear ground nearby instead of cancelling the shift's spawn.
local M = {}
local parkingReservation = require('overhaul/lib/parking/reservation')

local MAX_ACCESS_POINT_ANCHORS = 3
local ROAD_SEARCH_RADIUS = 250
local MAX_ROAD_ANCHORS = 10
-- Gap between a company truck and the trailer placed behind it.
local TRAILER_GAP = 1.2
-- A truck farther than this from the trailer's spots has left the yard.
local TRUCK_NEARBY_RADIUS = 60

-- Use the spot's placement math so box centering and facing remain identical.
local function plantLoanerAt(services, spot, vehId, worldPos)
  if not spot or not vehId then return false end
  local offset = vec3(0, 0, 0)
  if worldPos then
    local back = services.flattenXY(quat(spot.rot) * vec3(0, -1, 0), vec3(0, -1, 0))
    local right = services.flattenXY(vec3(-back.y, back.x, 0), vec3(1, 0, 0))
    local delta = worldPos - spot.pos
    offset = vec3(right:dot(delta), back:dot(delta), 0)
  end
  spot:moveResetVehicleTo(vehId, false, false, offset, nil, false, true, true)
  return true
end

-- Empty stall: plant at the marker. Occupied stalls report occupied; parked ambient traffic may be relocated once.
local function teleportLoanerToSpot(services, vehObj, vehId, spot, _isTrailer)
  if not vehObj or not spot or not spot.pos or not spot.rot then return false, "noSpace" end

  if not parkingReservation.clearParkedOccupants(spot, vehId) then
    return false, "occupied"
  end

  plantLoanerAt(services, spot, vehId, nil)
  return true
end

-- The facility's inspect spot, when it is free.
local function teleportLoanerNearInspect(services, fac, _vehObj, vehId)
  local inspectSpot = services.getInspectParkingSpot(fac)
  if not inspectSpot then return false, "noSpace" end
  if not parkingReservation.clearParkedOccupants(inspectSpot, vehId) then
    return false, "occupied"
  end
  plantLoanerAt(services, inspectSpot, vehId, nil)
  return true
end

-- The preferred spot first (the trailer's first spot, or the best parking spot for the vehicle), then the rest, once each.
local function orderedSpots(vehId, spots, isTrailer)
  local ordered, seen = {}, {}
  local function addSpot(spot)
    if spot and not seen[spot] then
      seen[spot] = true
      ordered[#ordered + 1] = spot
    end
  end
  local preferred = isTrailer and spots[1]
    or (gameplay_sites_sitesManager and gameplay_sites_sitesManager.getBestParkingSpotForVehicleFromList
      and gameplay_sites_sitesManager.getBestParkingSpotForVehicleFromList(vehId, spots))
    or spots[1]
  addSpot(preferred)
  for _, spot in ipairs(spots) do
    addSpot(spot)
  end
  return ordered
end

-- Tries each spot in order. Returns the placed spot, or nil and whether any stall was occupied.
local function placeInOrder(services, vehObj, vehId, ordered, isTrailer, companyPlacement)
  local sawOccupied = false
  for _, parkingSpot in ipairs(ordered) do
    local placed, reason = nil, nil
    if companyPlacement then
      if not parkingSpot.hasAnyVehicles or not parkingSpot.pos or not parkingSpot.rot then
        reason = "noSpace"
      elseif not parkingReservation.clearParkedOccupants(parkingSpot, vehId) then
        reason = "occupied"
      else
        placed = plantLoanerAt(services, parkingSpot, vehId, nil)
      end
    else
      placed, reason = teleportLoanerToSpot(services, vehObj, vehId, parkingSpot, isTrailer)
    end
    if placed then
      return parkingSpot
    end
    if reason == "occupied" then
      sawOccupied = true
    end
  end
  return nil, sawOccupied
end

-- Nearby fallback -----------------------------------------------------------------------------------

-- safeTeleport turns vehicles half a turn, so headings are stored turned back (see placement.lua).
local function spotAnchor(spot)
  return {pos = spot.pos, rot = quat(0, 0, 1, 0) * quat(spot.rot)}
end

local function headingAnchor(pos, forward)
  return {pos = pos, rot = quat(0, 0, 1, 0) * quatFromDir(forward, vec3(0, 0, 1))}
end

local function horizontalDistance(a, b)
  return vec3(a.x - b.x, a.y - b.y, 0):length()
end

-- The facility's authored spots, or without any, its access points nearest to where the vehicle spawned.
local function fallbackSpots(fac, vehObj, spots)
  if spots and spots[1] then return spots end
  local here = vehObj:getPosition()
  local found, seen = {}, {}
  for _, accessPoint in pairs(fac.accessPointsByName or {}) do
    local spot = accessPoint.ps
    if spot and spot.pos and spot.rot and not seen[spot] then
      seen[spot] = true
      found[#found + 1] = {spot = spot, distance = horizontalDistance(spot.pos, here)}
    end
  end
  table.sort(found, function(a, b) return a.distance < b.distance end)
  local nearest = {}
  for i = 1, math.min(MAX_ACCESS_POINT_ANCHORS, #found) do nearest[i] = found[i].spot end
  return nearest
end

-- Lined up behind the facility's company truck, ready to hitch, while that truck is still in the yard.
local function behindTruckAnchor(services, fac, vehObj, yardPos)
  local truckId = services.lastTruckByFacility[fac.id]
  local truck = truckId and getObjectByID(truckId)
  if not truck or horizontalDistance(truck:getPosition(), yardPos) > TRUCK_NEARBY_RADIUS then return nil end
  local forward = services.flattenXY(truck:getDirectionVector(), vec3(0, 1, 0))
  local truckBox, trailerBox = truck:getSpawnWorldOOBB(), vehObj:getSpawnWorldOOBB()
  local center, truckHalf = vec3(truckBox:getCenter()), truckBox:getHalfExtents()
  local pos = center - forward * (truckHalf.y + TRAILER_GAP + trailerBox:getHalfExtents().y)
  pos.z = center.z - truckHalf.z
  return headingAnchor(pos, forward)
end

-- The nearest drivable road nodes, on the side of the road traffic keeps to.
local function roadAnchors(yardPos)
  local mapData = map.getMap()
  local nodes = mapData and mapData.nodes or {}
  local legalSide = map.getRoadRules().rightHandDrive and -1 or 1
  local found = {}
  for _, node in pairs(nodes) do
    local distance = (node.pos - yardPos):length()
    if distance <= ROAD_SEARCH_RADIUS then
      for otherId, link in pairs(node.links or {}) do
        local other = nodes[otherId]
        local delta = other and vec3(other.pos.x - node.pos.x, other.pos.y - node.pos.y, 0)
        if delta and delta:length() > 0.1 and (link.drivability or 1) > 0.25 then
          local forward = delta / delta:length()
          local side = vec3(forward.y, -forward.x, 0) * legalSide
          found[#found + 1] = {distance = distance, pos = node.pos + side * (node.radius or 0) * 0.5, forward = forward}
          break
        end
      end
    end
  end
  table.sort(found, function(a, b) return a.distance < b.distance end)
  local anchors = {}
  for i = 1, math.min(MAX_ROAD_ANCHORS, #found) do anchors[i] = headingAnchor(found[i].pos, found[i].forward) end
  return anchors
end

-- Places the vehicle on clear ground: a trailer behind its truck, then around the spots, then along nearby roads.
local function placeNearby(services, fac, vehObj, spots, isTrailer)
  local placement = require('overhaul/lib/vehicles/placement')
  local function tryAnchors(anchors)
    for _, anchor in ipairs(anchors) do
      if placement.place(vehObj, anchor, {requireClear = true, resetVehicle = true}) then return true end
    end
    return false
  end

  spots = fallbackSpots(fac, vehObj, spots)
  if not spots[1] then return false end
  local anchors = {}
  if isTrailer then anchors[1] = behindTruckAnchor(services, fac, vehObj, spots[1].pos) end
  for _, spot in ipairs(spots) do
    if spot.pos and spot.rot then anchors[#anchors + 1] = spotAnchor(spot) end
  end
  return tryAnchors(anchors) or tryAnchors(roadAnchors(spots[1].pos))
end

-- Facility ------------------------------------------------------------------------------------------

-- Places a loaner at the facility's authored spawn spots, in order. A company vehicle that fits none of them is
-- placed nearby, which returns true, nil, "nearby".
local function teleportLoanerToFacility(services, fac, vehObj, vehId, offer, _waitForPhysics)
  if not fac or not vehObj or not vehId then return false, nil, "noSpace" end
  local configInfo = offer and services.getConfigInfo(offer.model, offer.config) or nil
  local modelKey = offer and offer.model or vehObj:getField('JBeam', '0')
  local isTrailer = services.isTrailerVehicle(configInfo, modelKey)
  local spots = isTrailer and fac.loanerTrailerSpots or fac.loanerNonTrailerSpots
  local companyPlacement = offer and (offer.loanType == "company" or offer._fromEmploymentPool)
  local placedSpot, sawOccupied = nil, false
  if spots and spots[1] then
    placedSpot, sawOccupied = placeInOrder(services, vehObj, vehId, orderedSpots(vehId, spots, isTrailer),
      isTrailer, companyPlacement)
  else
    log('W', 'loanerPlacement', 'No authored loaner spawn priorities at facility ' .. tostring(fac.id))
  end
  local reason = not placedSpot and (sawOccupied and "occupied" or "noSpace") or nil
  local nearby = not placedSpot and companyPlacement and placeNearby(services, fac, vehObj, spots, isTrailer)
  if not placedSpot and not nearby then return false, nil, reason end

  if companyPlacement and not isTrailer then services.lastTruckByFacility[fac.id] = vehId end
  if nearby then
    log('I', 'loanerPlacement', string.format('Placed company vehicle %s near facility %s (%s)',
      tostring(modelKey), tostring(fac.id), reason))
    return true, nil, "nearby"
  end
  return true, placedSpot
end

-- One placement per loaner extension load. The methods read their lookups from `services`, filled by bind().
function M.create()
  local services = {lastTruckByFacility = {}}
  return {
    plantLoanerAt = function(...) return plantLoanerAt(services, ...) end,
    teleportLoanerToSpot = function(...) return teleportLoanerToSpot(services, ...) end,
    teleportLoanerNearInspect = function(...) return teleportLoanerNearInspect(services, ...) end,
    teleportLoanerToFacility = function(...) return teleportLoanerToFacility(services, ...) end,
    bind = function(deps)
      services.flattenXY = deps.flattenXY
      services.getConfigInfo = deps.getConfigInfo
      services.getInspectParkingSpot = deps.getInspectParkingSpot
      services.isTrailerVehicle = deps.isTrailerVehicle
    end,
  }
end

return M
