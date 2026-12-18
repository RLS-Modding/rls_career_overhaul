-- Keeps the vehicle and Street Knights JSON that the game rereads in memory, across vehicle-list rebuilds.
-- Reading order: cacheable paths, entries, global wrappers, console commands, hooks.
local M = {}

local buffer = require("string.buffer")
local jsonWriter = require("overhaul/lib/save/jsonWriter")
local wrapperLifetime = require("overhaul/lib/shell/wrapperLifetime")

local logTag = "overhaul_shell_jsonCache"

-- Cacheable paths ---------------------------------------------------------------------------------

-- The VFS ignores case and slash direction, so every spelling of a path shares one entry.
local function normalize(path)
  if type(path) ~= "string" then return nil end
  path = path:gsub("\\", "/"):lower()
  if path:sub(1, 1) ~= "/" then path = "/" .. path end
  return path
end

local function isCacheable(path)
  if path:find("^/vehicles/") then
    return path:find("%.pc$") ~= nil or path:find("/info[^/]*%.json$") ~= nil
  end
  return path:find("^/levels/[^/]+/streetknights/[^/]+%.json$") ~= nil
end

-- Entries -----------------------------------------------------------------------------------------

-- Each entry is one serialized string: a hit decodes a table the caller owns, and the garbage collector
-- sees one object per file. MISSING remembers a file that could not be read.
local MISSING = false
local entries = {}
local enabled = true
local entryCount, bytes = 0, 0
local hits, missingHits, misses = 0, 0, 0

local function drop(key)
  local entry = entries[key]
  if entry == nil then return end
  if entry ~= MISSING then bytes = bytes - #entry end
  entryCount = entryCount - 1
  entries[key] = nil
end

local function store(key, entry)
  drop(key)
  if entry ~= MISSING then bytes = bytes + #entry end
  entryCount = entryCount + 1
  entries[key] = entry
end

local function clear()
  entries, entryCount, bytes = {}, 0, 0
end

-- Writers that replace or remove a file without jsonWriteFile or writeFile must call this: the game's
-- own change notification only arrives on a later frame.
function M.invalidate(filename)
  local key = normalize(filename)
  if key then drop(key) end
end

-- Global wrappers ---------------------------------------------------------------------------------

local function cachedRead(original)
  return function(filename, ...)
    local key = enabled and normalize(filename)
    if not key or not isCacheable(key) then return original(filename, ...) end

    local entry = entries[key]
    if entry == MISSING then
      missingHits = missingHits + 1
      return nil
    elseif entry then
      hits = hits + 1
      return buffer.decode(entry)
    end

    misses = misses + 1
    local data = original(filename, ...)
    if data == nil then
      store(key, MISSING)
    elseif type(data) == "table" then
      local encoded = jsonWriter.encode(data)
      if encoded then store(key, encoded) end
    end
    return data
  end
end

local function invalidatingWrite(original)
  return function(filename, ...)
    M.invalidate(filename)
    return original(filename, ...)
  end
end

local install, uninstall = wrapperLifetime.create(function() return _G end, {
  jsonReadFile = cachedRead,
  jsonWriteFile = invalidatingWrite,
  writeFile = invalidatingWrite,
})

-- Console commands --------------------------------------------------------------------------------

function M.stats()
  local lookups = hits + missingHits + misses
  log("I", logTag, string.format("%s: %d entries, %.1f MB; %d hits, %d missing-file hits, %d misses (%.1f%% hit rate)",
    enabled and "on" or "off", entryCount, bytes / 1e6, hits, missingHits, misses,
    lookups > 0 and (hits + missingHits) * 100 / lookups or 0))
end

M.clear = clear

-- Off reads every file from disk again; for comparing timings.
function M.setEnabled(value)
  enabled = value == true
  clear()
end

-- Hooks -------------------------------------------------------------------------------------------

function M.onFileChanged(filename)
  local key = normalize(filename)
  if not key then return end
  -- A changed mod can add, replace or remove any file.
  if key:find("^/mods/") then clear() else drop(key) end
end

M.onModActivated = clear
M.onModDeactivated = clear
M.onExit = M.stats
M.onExtensionLoaded = install

function M.onExtensionUnloaded()
  uninstall()
  clear()
end

return M
