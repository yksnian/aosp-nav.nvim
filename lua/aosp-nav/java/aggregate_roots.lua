-- java/aggregate_roots.lua: Java/Kotlin source-root discovery below one
-- AGGREGATE directory (e.g. vendor/bundle, which holds several independent
-- `.git` repos each with its own `java/` root).
--
-- This is the lift-independent half of java/workspace_root.lua, copied and
-- adapted so the aggregate-module feature does not depend on the workspace
-- lifting chain that a later batch removes. The original file is untouched.
-- No `common_ancestor` / symlink walk / source rebase lives here.
--
-- Pure: all IO is injected (`fs.io()` in production, fakes in tests). The
-- process cache is keyed by target and invalidated by the target directory's
-- mtime; the optional `store` adds a per-checkout disk cache via
-- Store:read_java_roots / write_java_roots.

local pathutil = require("aosp-nav.util.path")

local M = {}

local SKIP_DIRS = { out = true, [".repo"] = true, [".git"] = true, node_modules = true }

-- link/aggregate target -> { stamp=..., roots={ absolute java/kotlin dirs } }
local java_root_cache = {}

---Invalidate the process-level java-root cache (tests / cache reset).
function M._reset_java_root_cache()
  java_root_cache = {}
end

---mtime of an aggregate directory, in milliseconds. `io_.stat` is fs.stat
---in production and an injected fake in tests; a target without a usable
---stat simply cannot use the disk cache (its roots are still walked).
---@param target string
---@param io_ table
---@return number|nil
local function target_stamp(target, io_)
  if io_ == nil or type(io_.stat) ~= "function" then
    return nil
  end
  local ok, st = pcall(io_.stat, target)
  if not ok or type(st) ~= "table" then
    return nil
  end
  if type(st.mtime_ms) == "number" then
    return st.mtime_ms
  end
  if type(st.mtime) == "table" and type(st.mtime.sec) == "number" then
    return math.floor(st.mtime.sec * 1000 + (st.mtime.nsec or 0) / 1e6)
  end
  return nil
end

---Process cache first, then the per-target disk cache written by a previous
---nvim process (or by an idle prewarm). Returns nil on any miss.
---@return table|nil
local function read_cached_roots(root, target, stamp, store)
  if stamp ~= nil and root ~= nil and store and type(store.read_java_roots) == "function" then
    local ok, roots = pcall(store.read_java_roots, store, root, target, stamp)
    if ok and type(roots) == "table" then
      java_root_cache[target] = { stamp = stamp, roots = roots }
      return roots
    end
  end
  local cached = java_root_cache[target]
  if cached ~= nil and (stamp == nil or cached.stamp == stamp) then
    return cached.roots
  end
  return nil
end

local function persist_roots(root, target, stamp, store, roots)
  java_root_cache[target] = { stamp = stamp, roots = roots }
  if stamp ~= nil and root ~= nil and store and type(store.write_java_roots) == "function" then
    pcall(store.write_java_roots, store, root, target, stamp, roots)
  end
end

---Bounded shallow BFS below an aggregate target. `java`/`kotlin`
---directories are the real source roots; everything else is traversed at
---most 5 levels deep. Split into step(budget) so a huge target can be spread
---across several event-loop turns.
---
---  local step, result = M.java_roots_stepper(target, io_)
---  while not step(64) do end       -- 64 directory entries per slice
---  local roots = result()
---
---@param target string absolute aggregate directory
---@param io_ table { list_dir, is_dir }
---@return function step, function result
function M.java_roots_stepper(target, io_)
  local out = {}
  local list_dir = io_ and io_.list_dir
  local is_dir = io_ and io_.is_dir
  if type(list_dir) ~= "function" or type(is_dir) ~= "function" then
    return function()
      return true
    end, function()
      return out
    end
  end
  local seen = {}
  local queue = { { dir = pathutil.normalize(target), depth = 0 } }
  local qi = 1
  local function step(budget)
    budget = budget or 64
    local processed = 0
    while qi <= #queue and processed < budget do
      local job = queue[qi]
      qi = qi + 1
      for _, name in ipairs(list_dir(job.dir) or {}) do
        processed = processed + 1
        if not SKIP_DIRS[name] and name:sub(1, 1) ~= "." then
          local child = pathutil.join(job.dir, name)
          if is_dir(child) then
            if name == "java" or name == "kotlin" then
              if not seen[child] then
                seen[child] = true
                out[#out + 1] = child
              end
            elseif job.depth < 5 then
              queue[#queue + 1] = { dir = child, depth = job.depth + 1 }
            end
          end
        end
      end
    end
    return qi > #queue
  end
  local function result()
    return out
  end
  return step, result
end

---Sliced variant used by an idle prewarm: a disk/process cache hit is an
---instant (already done) walker, a miss walks in bounded directory entries.
---@param root string|nil checkout root (disk-cache namespace)
---@param target string aggregate directory
---@param io_ table { list_dir, is_dir, stat? }
---@param store table|nil Store with read_java_roots/write_java_roots
---@return function step, function result
function M.java_roots_walker(root, target, io_, store)
  local stamp = target_stamp(target, io_)
  local hit = read_cached_roots(root, target, stamp, store)
  if hit then
    return function()
      return true
    end, function()
      return hit
    end
  end
  local step, result = M.java_roots_stepper(target, io_)
  local function sliced(budget)
    local done = step(budget)
    if done then
      persist_roots(root, target, stamp, store, result())
    end
    return done
  end
  return sliced, result
end

---Synchronous derivation. `opts.skip_bfs` means "use a cached answer if one
---exists, otherwise return nothing": the cold-start path deliberately omits
---unknown source roots instead of blocking FileType on a long walk.
---@param root string|nil checkout root (disk-cache namespace)
---@param target string aggregate directory
---@param io_ table injected io
---@param store table|nil Store with read_java_roots/write_java_roots
---@param opts table|nil { skip_bfs = boolean }
---@return table absolute java/kotlin root paths
function M.java_roots_under(root, target, io_, store, opts)
  opts = opts or {}
  local stamp = target_stamp(target, io_)
  local hit = read_cached_roots(root, target, stamp, store)
  if hit then
    return hit
  end
  if opts.skip_bfs then
    return {}
  end
  local step, result = M.java_roots_stepper(target, io_)
  while not step(math.huge) do
  end
  local roots = result()
  persist_roots(root, target, stamp, store, roots)
  return roots
end

---Resolve an absolute source root to a path relative to `base`,
---canonicalized the same way Neovim canonicalizes buffer names. The
---lexical form is tried first, then the canonical ROOT against the lexical
---base, then both sides canonicalized: a build index may record a symlinked
---module under its real path while the jdt.ls client root keeps the alias
---(or the other way round). The original (alias) form is kept when the
---canonical form escapes. Returns nil only when neither form is inside
---`base`. Real directories are unchanged by realpath, and a failing stat
---never turns into an error.
---@param abs string absolute source root
---@param base string absolute base (client root / module root)
---@param io_ table|nil optional injected io; uses io_.realpath when present
---@return string|nil
function M.canonical_rel(abs, base, io_)
  abs = pathutil.normalize(abs)
  base = pathutil.normalize(base)
  local rel = pathutil.relative(base, abs)
  local canon = io_ and io_.realpath or nil
  if type(canon) ~= "function" then
    return rel
  end
  local ok_abs, real_abs = pcall(canon, abs)
  if ok_abs and type(real_abs) == "string" and real_abs ~= "" then
    real_abs = pathutil.normalize(real_abs)
    local real_rel = pathutil.relative(base, real_abs)
    if real_rel ~= nil then
      return real_rel
    end
    local ok_base, real_base = pcall(canon, base)
    if ok_base and type(real_base) == "string" and real_base ~= "" then
      real_base = pathutil.normalize(real_base)
      local both_rel = pathutil.relative(real_base, real_abs)
      -- A degenerate realpath (a fake, or a broken symlink chain) can map
      -- both sides to one directory; that is not evidence of containment.
      if both_rel ~= nil and both_rel ~= "" then
        return both_rel
      end
      -- Alias form of the root, canonical form of the base. A module symlink
      -- can escape the aggregate, so realpath(abs) lands outside the client
      -- root while the ALIAS path abs is still inside it. Neither lexical
      -- nor both-canonical relativizing sees that containment. Walk abs'
      -- ancestors and accept the first one that canonicalizes to the BASE
      -- itself (not merely to something below it): that ancestor is the alias
      -- of the client root and the tail is a real source root jdt.ls resolves
      -- against its own root. Requiring a proper ancestor with a DISTINCT
      -- canonical form keeps a degenerate realpath (and a genuinely outside
      -- module) from being accepted.
      if rel == nil then
        local ancestor = abs
        while ancestor ~= "/" and ancestor ~= "." and ancestor ~= "" do
          local ok_ancestor, real_ancestor = pcall(canon, ancestor)
          if
            ok_ancestor
            and type(real_ancestor) == "string"
            and real_ancestor ~= ""
            and pathutil.normalize(real_ancestor) == real_base
            and real_ancestor ~= real_abs
          then
            local tail = abs:sub(#ancestor + 1)
            if tail:sub(1, 1) == "/" then
              tail = tail:sub(2)
            end
            if tail ~= "" then
              return tail
            end
          end
          local parent = pathutil.parent(ancestor)
          if parent == nil or parent == ancestor then
            break
          end
          ancestor = parent
        end
      end
    end
  end
  return rel
end

return M
