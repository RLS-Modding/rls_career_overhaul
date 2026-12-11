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

local function modelInfo(model)
  return core_vehicles.getModel(model).model or {}
end

-- Brand, model and configuration, or nil when the game does not know the config.
-- The second result is the name without the brand.
function M.fromConfig(model, partConfigFilename)
  local configKey = type(partConfigFilename) == "string" and partConfigFilename:match("([^/\\]+)%.pc$")
  if type(model) ~= "string" or model == "" or not configKey then return nil end
  local config = core_vehicles.getConfig(model, configKey)
  local name = config and translated(config.Name)
  if not name then return nil end
  -- Many configs leave the brand to their model.
  return withBrand(translated(config.Brand) or translated(modelInfo(model).Brand), name), name
end

-- A name the game gave, from the model or the config; anything else is the player's own.
local function isStockName(current, model, fullName, configName)
  if current == model or current == fullName or current == configName then return true end
  if fullName:sub(1, #current + 1) == current .. " " then return true end
  local info = modelInfo(model)
  local name = translated(info.Name)
  return name ~= nil and (current == name or current == withBrand(translated(info.Brand), name))
end

-- Cars saved before names included the configuration get one; renamed cars keep theirs.
-- Returns true when the record changed.
function M.upgrade(record)
  local fullName, configName = M.fromConfig(record.model, record.config and record.config.partConfigFilename)
  if not fullName or record.niceName == fullName then return false end
  local current = translated(record.niceName)
  if current and not isStockName(current, record.model, fullName, configName) then return false end
  record.niceName = fullName
  return true
end

return M
