-- Broker rentals are separate from the equipment issued by an employer.
-- A policy can reference default or optional catalog IDs, never untrusted vehicle paths.
local M = {}

local function apply(set, policy)
  if type(policy) ~= "table" then return end
  if policy.mode == "replace" then
    for id in pairs(set) do set[id] = nil end
  elseif policy.mode ~= "extend" then
    return
  end
  for _, id in ipairs(policy.vehicles or {}) do set[id] = true end
end

function M.resolve(config, facility, organization)
  local allowed = {}
  for _, item in ipairs(config.vehicles or {}) do allowed[item.id] = true end
  local shared = organization and organization.rentalEquipment
  local localFleet = facility and facility.rentalEquipment
  apply(allowed, shared)
  apply(allowed, localFleet)
  return allowed, shared ~= nil or localFleet ~= nil
end

function M.catalog(config)
  local items = {}
  for _, list in ipairs({config.vehicles or {}, config.optionalVehicles or {}}) do
    for _, item in ipairs(list) do items[#items + 1] = item end
  end
  return items
end

return M
