-- RLS Career Overhaul · https://github.com/RLS-Modding/rls_career_overhaul ; additional permission: licenses/RLS-BeamNG-Permission.txt
-- Copyright (C) RLS Modding
-- SPDX-License-Identifier: AGPL-3.0-only

-- Full vehicle names that include the configuration, such as "Bruckell Ravix Skyfarer SR-X".
local M = {}

local function translated(name)
  local text = core_locales.translateWithOrWithoutContext(name)
  if type(text) == "string" and text ~= "" then return text end
end

local function withBrand(brand, name)
  if not brand or name:sub(1, #brand + 1) == brand .. " " then return name end
  return brand .. " " .. name
end

-- Brand, model and configuration, or nil when the game does not know the config.
function M.fromConfig(model, partConfigFilename)
  local configKey = type(partConfigFilename) == "string" and partConfigFilename:match("([^/\\]+)%.pc$")
  if type(model) ~= "string" or model == "" or not configKey then return nil end
  local config = core_vehicles.getConfig(model, configKey)
  local name = config and translated(config.Name)
  return name and withBrand(translated(config.Brand), name) or nil
end

-- A name that says no more than the model does; anything else is the player's own.
local function isModelName(current, model, fullName)
  if current == model or current == fullName or fullName:sub(1, #current + 1) == current .. " " then return true end
  local info = core_vehicles.getModel(model).model
  local name = info and translated(info.Name)
  return name ~= nil and (current == name or current == withBrand(translated(info.Brand), name))
end

-- Cars saved before names included the configuration get one; renamed cars keep theirs.
-- Returns true when the record changed.
function M.upgrade(record)
  local fullName = M.fromConfig(record.model, record.config and record.config.partConfigFilename)
  if not fullName or record.niceName == fullName then return false end
  local current = translated(record.niceName)
  if current and not isModelName(current, record.model, fullName) then return false end
  record.niceName = fullName
  return true
end

return M
