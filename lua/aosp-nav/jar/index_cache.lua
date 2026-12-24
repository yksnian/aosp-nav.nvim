-- jar/index_cache.lua: compact disk cache for the DERIVED soong java index.
--
-- Decoding the 59 MB module_bp_java_deps.json costs ~500-650 ms of blocking
-- Lua CPU in every fresh nvim process. Worse, ~64% of that JSON is the raw
-- `srcs` file lists, which the plugin only ever uses to derive a handful of
-- source roots and boolean flags. This cache stores the DERIVED form instead:
--   * a string pool (all remaining strings interned once),
--   * one row of pool ids per module (deps / jars / libs / derived roots),
--   * the per-module-dir root sets (roots_for_path), already computed.
-- Msgpack (vim.mpack, C) holds it: ~7 MB, decode + rebuild ~150 ms instead of
-- ~600 ms, and roots_for_path becomes a table lookup on the cold path.
-- Header stamps come from module_index.index_stamps, so a rebuilt tree can
-- never replay a stale index. Encoding runs in bounded slices (see encoder)
-- so creating the cache never monopolizes the editor's main thread.
local mi = require("aosp-nav.jar.module_index")

local M = {}
M.VERSION = 3

-- bits replacing the raw srcs list
local F_FIRST_PARTY = 1 -- any non-third-party derived root
local F_GENERATED_EXT = 2 -- any .aidl / .proto src (generated_module_dirs)
local F_HANDWRITTEN = 4 -- any handwritten .java src
local F_GENERATED_JAVA = 8 -- any out/.../gen/*.java src (statslog)
M.FLAGS = {
  FIRST_PARTY = F_FIRST_PARTY,
  GENERATED_EXT = F_GENERATED_EXT,
  HANDWRITTEN = F_HANDWRITTEN,
  GENERATED_JAVA = F_GENERATED_JAVA,
}

local KEYS = { "proto_srcs", "static_libs", "src_jars", "dependencies", "libs", "jars" }
local GENERATED_EXT = { [".aidl"] = true, [".proto"] = true }

-- Codec is vim.mpack inside nvim; plain-Lua specs inject their own via
-- _set_codec so the format logic stays testable without a vim global.
local codec = (type(vim) == "table" and vim.mpack) or nil

function M._set_codec(c)
  codec = c
end

local function stamp_str(n)
  return n == nil and "~" or tostring(n)
end

---Incremental encoder: step(budget) processes at most `budget` modules/dirs
---per event-loop turn; result() returns the encoded payload once done.
---@param index table derived by module_index.build_index
---@param stamps table { deps_m, ninja_m }
function M.encoder(index, stamps)
  local pool, ids = {}, {}
  local function id(s)
    local v = ids[s]
    if v == nil then
      v = #pool + 1
      pool[v] = s
      ids[s] = v
    end
    return v
  end
  local function id_list(list)
    local out = {}
    for _, v in ipairs(list or {}) do
      out[#out + 1] = id(v)
    end
    return out
  end
  local names = {}
  for name in pairs(index.by_name or {}) do
    names[#names + 1] = name
  end
  table.sort(names)
  local order_src = index.by_path_order or {}
  local mods, order, roots = {}, {}, {}
  local i, j = 0, 0
  local done = false
  local function step(budget)
    budget = budget or 256
    local n = 0
    while i < #names and n < budget do
      i, n = i + 1, n + 1
      local name, e = names[i], index.by_name[names[i]]
      local roots_set = e.roots or mi.derive_roots_from_srcs(e.srcs)
      local root_ids, flags = {}, 0
      local first_party = false
      for r in pairs(roots_set) do
        root_ids[#root_ids + 1] = id(r)
        if not mi.is_third_party_root(r) then
          first_party = true
        end
      end
      if first_party then
        flags = flags + F_FIRST_PARTY
      end
      if e.src_flags ~= nil then
        flags = e.src_flags
      else
        -- Every bit is added AT MOST ONCE: these are boolean flags, not
        -- counters, and double-adding would corrupt the neighbouring bits.
        local gen_ext, handwritten, gen_java = false, false, false
        for _, src in ipairs(e.srcs or {}) do
          if type(src) == "string" then
            if not gen_ext and GENERATED_EXT[src:match("%.[^./]+$") or ""] then
              flags, gen_ext = flags + F_GENERATED_EXT, true
            end
            if not handwritten and src:sub(-5) == ".java" and src:sub(1, 4) ~= "out/" then
              flags, handwritten = flags + F_HANDWRITTEN, true
            end
            if
              not gen_java
              and src:sub(1, 4) == "out/"
              and src:sub(-5) == ".java"
              and src:find("/gen/", 1, true)
            then
              flags, gen_java = flags + F_GENERATED_JAVA, true
            end
          end
        end
      end
      local row = { id(name), id(e.path), root_ids, flags }
      for _, k in ipairs(KEYS) do
        row[#row + 1] = id_list(e[k])
      end
      mods[#mods + 1] = row
    end
    if i < #names then
      return false
    end
    while j < #order_src and n < budget do
      j, n = j + 1, n + 1
      local p = order_src[j]
      order[#order + 1] = id(p)
      local r = mi.roots_for_path(index, p)
      roots[#roots + 1] = { id_list(r.first_party), id_list(r.third_party) }
    end
    if j < #order_src then
      return false
    end
    done = true
    return true
  end
  local function result()
    if not done or codec == nil then
      return nil
    end
    local ok, payload = pcall(codec.encode, {
      M.VERSION,
      stamp_str(stamps and stamps.deps_m),
      stamp_str(stamps and stamps.ninja_m),
      pool,
      mods,
      order,
      roots,
    })
    return ok and payload or nil
  end
  return step, result
end

---Synchronous convenience (codec-injected specs / one-shot callers).
function M.encode(index, stamps)
  local step, result = M.encoder(index, stamps)
  while not step(math.huge) do
  end
  return result()
end

---Rebuild the derived index from the compact form. nil on any stamp / version
---or shape mismatch, so the caller falls back to the real JSON decode.
---`opts.allow_stale_compact` is exclusively for sourcePaths stability when
---both current build stamps are absent (backup-jar fallback). It must never be
---used for jar dependency closure: those callers require the current index.
function M.decode(text, stamps, opts)
  if codec == nil or type(text) ~= "string" or text == "" then
    return nil
  end
  local ok, p = pcall(codec.decode, text)
  if not ok or type(p) ~= "table" or p[1] ~= M.VERSION then
    return nil
  end
  stamps = stamps or {}
  if p[2] ~= stamp_str(stamps.deps_m) or p[3] ~= stamp_str(stamps.ninja_m) then
    local allow_stale = opts ~= nil
      and opts.allow_stale_compact == true
      and stamps.deps_m == nil
      and stamps.ninja_m == nil
    if not allow_stale then
      return nil
    end
  end
  local pool, mods, order, roots_payload = p[4], p[5], p[6], p[7]
  if type(pool) ~= "table" or type(mods) ~= "table" or type(order) ~= "table" then
    return nil
  end
  local function ids_to_list(idl)
    local out = {}
    for k = 1, #(idl or {}) do
      local s = pool[idl[k]]
      if type(s) ~= "string" then
        return nil
      end
      out[#out + 1] = s
    end
    return out
  end
  local by_name, by_path, by_path_order, roots_by_path = {}, {}, {}, {}
  for k = 1, #order do
    local path = pool[order[k]]
    if type(path) ~= "string" then
      return nil
    end
    by_path_order[#by_path_order + 1] = path
    local r = (roots_payload or {})[k]
    if r ~= nil then
      local first, third = ids_to_list(r[1]), ids_to_list(r[2])
      if first and third then
        roots_by_path[path] = { first_party = first, third_party = third }
      end
    end
  end
  for _, row in ipairs(mods) do
    local name, path = pool[row[1]], pool[row[2]]
    if type(name) ~= "string" or type(path) ~= "string" then
      return nil
    end
    local root_set = {}
    for _, rid in ipairs(row[3] or {}) do
      local s = pool[rid]
      if type(s) ~= "string" then
        return nil
      end
      root_set[s] = true
    end
    local e = { path = path, roots = root_set, src_flags = row[4] or 0 }
    for n, key in ipairs(KEYS) do
      local list = ids_to_list(row[4 + n])
      if list == nil then
        return nil
      end
      e[key] = list
    end
    by_name[name] = e
    local l = by_path[path]
    if l then
      l[#l + 1] = name
    else
      by_path[path] = { name }
    end
  end
  return {
    by_name = by_name,
    by_path = by_path,
    by_path_order = by_path_order,
    roots_by_path = roots_by_path,
    module_count = #mods,
  }
end

return M
