-- jar/zip_classes.lua: read the class list of a jar without unpacking it.
--
-- Used ONLY by the user-exclusion exit filter's safety net: before a user
-- rule is allowed to remove a jar from the final classpath, the plugin must
-- know whether that jar has classes no other remaining jar provides.
--
-- A ZIP central directory sits at the end of the file and contains every
-- entry name. We read just the tail (io.read_tail) and the directory range
-- (io.read_range) — never the whole jar, which can be hundreds of MB.
-- Anything we cannot parse (ZIP64, truncated file, missing IO seam) returns
-- nil, and the caller keeps the jar: "cannot prove coverage" is the safe
-- direction, the same policy as FilterEngine's failed-regex handling.

local M = {}

local EOCD_SIG = "PK\005\006"
local CD_SIG = "PK\001\002"
local MAX_TAIL = 22 + 65535 -- EOCD + maximum ZIP comment
local MAX_CENTRAL = 64 * 1024 * 1024

local function u16(s, i)
  return string.byte(s, i) + string.byte(s, i + 1) * 256
end

local function u32(s, i)
  local a, b, c, d = string.byte(s, i, i + 3)
  return a + b * 256 + c * 65536 + d * 16777216
end

local cache = {}
local cache_order = {}
local CACHE_LIMIT = 512

function M._reset_cache()
  for k in pairs(cache) do
    cache[k] = nil
  end
  for i = #cache_order, 1, -1 do
    cache_order[i] = nil
  end
end

local function tail_of(io_, p)
  if io_.read_tail then
    return io_.read_tail(p, MAX_TAIL)
  end
  local all = io_.read_file and io_.read_file(p)
  if all == nil then
    return nil
  end
  if #all > MAX_TAIL then
    return all:sub(#all - MAX_TAIL + 1)
  end
  return all
end

local function range_of(io_, p, offset, bytes)
  if io_.read_range then
    return io_.read_range(p, offset, bytes)
  end
  local all = io_.read_file and io_.read_file(p)
  if all == nil then
    return nil
  end
  return all:sub(offset + 1, offset + bytes)
end

---Find the end-of-central-directory record (the last signature whose
---comment length matches the remaining tail). Returns its 22-byte string.
local function find_eocd(tail)
  if tail == nil or #tail < 22 then
    return nil
  end
  local i = #tail - 21
  while i >= 1 do
    if tail:sub(i, i + 3) == EOCD_SIG then
      local eocd = tail:sub(i, i + 21)
      if u16(eocd, 21) == #tail - (i + 21) then
        return eocd
      end
    end
    i = i - 1
  end
  return nil
end

---@param io_ table injected IO: { stat, read_tail, read_range } (or read_file)
---@return table<string, true>|nil class names (binary name, no .class suffix)
function M._parse(abs_path, io_)
  if io_ == nil then
    return nil
  end
  local eocd = find_eocd(tail_of(io_, abs_path))
  if eocd == nil then
    return nil
  end
  local count = u16(eocd, 11)
  local cd_size = u32(eocd, 13)
  local cd_offset = u32(eocd, 17)
  -- ZIP64 / unreasonable size: the coverage proof is unavailable
  if
    count == 0xffff
    or cd_offset == 0xffffffff
    or cd_size == 0xffffffff
    or cd_size > MAX_CENTRAL
  then
    return nil
  end
  local central = range_of(io_, abs_path, cd_offset, cd_size)
  if central == nil or #central < cd_size then
    return nil
  end
  local out = {}
  local pos = 1
  for _ = 1, count do
    if pos + 45 > #central or central:sub(pos, pos + 3) ~= CD_SIG then
      return nil
    end
    local name_len = u16(central, pos + 28)
    local extra_len = u16(central, pos + 30)
    local comment_len = u16(central, pos + 32)
    local name_end = pos + 45 + name_len
    if name_end > #central then
      return nil
    end
    local name = central:sub(pos + 46, name_end)
    if name:sub(-6) == ".class" then
      out[name:sub(1, -7)] = true
    end
    pos = name_end + 1 + extra_len + comment_len
  end
  return out
end

---Cached by path + mtime: the same jar is scanned on every session re-plan.
---@return table<string, true>|nil
function M.classes(abs_path, io_)
  local st = io_ and io_.stat and io_.stat(abs_path) or nil
  local key = abs_path .. "\0" .. tostring(st and st.mtime_ms or "")
  local hit = cache[key]
  if hit ~= nil then
    return hit
  end
  local parsed = M._parse(abs_path, io_)
  if parsed == nil then
    return nil
  end
  cache[key] = parsed
  cache_order[#cache_order + 1] = key
  while #cache_order > CACHE_LIMIT do
    local oldest = table.remove(cache_order, 1)
    cache[oldest] = nil
  end
  return parsed
end

return M
