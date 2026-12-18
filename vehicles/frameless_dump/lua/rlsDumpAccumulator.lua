local M = {}

function M.onVehicleLoaded()
  local device = powertrain.getDevice("remoteAccumulator")
  if not device or device.type ~= "hydraulicAccumulator" or device.velocityUpdate ~= nil then
    return
  end

  -- BeamNG 0.41 calls both updates, but the accumulator only does work in
  -- torqueUpdate. Reset and break clear velocityUpdate again. A fallback on
  -- this instance survives both and always yields to a native implementation.
  if getmetatable(device) == nil then
    setmetatable(device, {__index = {velocityUpdate = function() end}})
  end
end

return M
