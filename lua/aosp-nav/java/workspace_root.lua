-- java/workspace_root.lua: jdt.ls workspace root for files whose Neovim
-- buffer name has been resolved to a path OUTSIDE the AOSP checkout.
--
-- Background: a checkout may expose a vendor tree as a symlink that lives
-- below the AOSP root but points outside it (google/aosp/vendor/link ->
-- tree/vendor/link). Neovim canonicalizes buffer names, so the LSP
-- document URI is the real path. jdt.ls only honours referencedLibraries and
-- sourcePaths for the *invisible project* it creates for files inside its
-- workspace folder; a URI outside that folder lands in jdt.ls-java-project,
-- which has a JRE container and no injected jars -> gd for Log/Parcel is
-- empty. Keeping the symlink URI (VS Code's behaviour) is not possible in
-- Neovim; it resolves the name before any plugin sees it.
--
-- Fix: for an out-of-tree file that matches one of the checkout's own
-- symlinked directories, lift ONLY the jdt.ls workspace folder to the
-- shortest common ancestor of the AOSP root and the real target. The AOSP
-- root itself stays the session/cache/jar anchor: jars are still scanned
-- from that checkout, and sourcePaths are rebased to the lifted folder.
-- Because only that checkout's jar set and source roots are injected, a
-- sibling independent checkout (qcom/qssi) that happens to live under the
-- same ancestor is NOT given the other checkout's classpath.
--
-- This module is pure: all filesystem access goes through the injected
-- `io_` table (fs.io() in production, fakes in tests).

local pathutil = require("aosp-nav.util.path")

local M = {}

local SKIP_DIRS = { out = true, [".repo"] = true, [".git"] = true, node_modules = true }

local function contains(list, value)
  for _, v in ipairs(list or {}) do
    if v == value then
      return true
    end
  end
  return false
end

---Shortest path containing both absolute paths.
function M.common_ancestor(a, b)
  a = pathutil.normalize(a)
  b = pathutil.normalize(b)
  local pa, pb = {}, {}
  for seg in a:gmatch("[^/]+") do
    pa[#pa + 1] = seg
  end
  for seg in b:gmatch("[^/]+") do
    pb[#pb + 1] = seg
  end
  local n = 0
  while n < #pa and n < #pb and pa[n + 1] == pb[n + 1] do
    n = n + 1
  end
  if n == 0 then
    return "/"
  end
  return "/" .. table.concat(pa, "/", 1, n)
end

---Incremental shallow walk for symlinked directories below `root` whose real
---target is outside `root`. Split out of symlinked_dirs so a caller can spread
---the directory walk across event-loop ticks instead of blocking the main
---thread for the whole ~1 s on a big checkout. Links are never followed (a
---whole AOSP tree would explode); only their realpath is resolved. The walk
---is a depth-first traversal in the same sorted order as the original
---recursive version, so feeding the returned step() to completion yields a
---byte-for-byte identical link list.
---
---  local step, result = M.symlink_walker(root, io_, opts)
---  while not step(64) do end       -- 64 entries per slice
---  local links = result()
---
---@return function step(budget) -> done:boolean, function result() -> links
function M.symlink_walker(root, io_, opts)
  opts = opts or {}
  local max_depth = opts.max_depth or 3
  local out, seen = {}, {}
  local stack = {} -- depth-first frames: {dir, depth, names, idx}
  if io_ and io_.list_dir then
    root = pathutil.normalize(root)
    stack[1] = { dir = root, depth = 0, names = nil, idx = 0 }
  end
  local function step(budget)
    budget = budget or 64
    local processed = 0
    while #stack > 0 and processed < budget do
      local frame = stack[#stack]
      if frame.names == nil then
        local names = io_.list_dir(frame.dir)
        if names == nil then
          table.remove(stack)
          processed = processed + 1
        else
          table.sort(names)
          frame.names, frame.idx = names, 0
        end
      elseif frame.idx >= #frame.names then
        table.remove(stack)
        processed = processed + 1
      else
        frame.idx = frame.idx + 1
        processed = processed + 1
        local name = frame.names[frame.idx]
        if not SKIP_DIRS[name] then
          local p = pathutil.join(frame.dir, name)
          if io_.is_symlink and io_.is_symlink(p) then
            local target = io_.realpath and io_.realpath(p) or nil
            if
              target
              and target ~= p
              and pathutil.is_absolute(target)
              and not pathutil.is_within(root, target)
            then
              local key = p .. "\0" .. target
              if not seen[key] then
                seen[key] = true
                out[#out + 1] = { link = p, target = target }
              end
            end
          elseif io_.is_dir and io_.is_dir(p) and frame.depth < max_depth then
            stack[#stack + 1] = { dir = p, depth = frame.depth + 1, names = nil, idx = 0 }
          end
        end
      end
    end
    return #stack == 0
  end
  local function result()
    return out
  end
  return step, result
end

---Synchronous convenience wrapper: run the incremental walk to completion.
---Kept as the public API for callers that need the full set immediately
---(for_path/for_root/linked_source_paths and tests); the async prewarm path
---drives symlink_walker() itself in bounded slices.
---@return table<number, {link=string,target=string}>
function M.symlinked_dirs(root, io_, opts)
  local step, result = M.symlink_walker(root, io_, opts)
  while not step(math.huge) do
  end
  return result()
end

---Workspace folder for a document path.
---Returns `root` itself when the file's canonical path is already inside the
---checkout, or when no symlink under `root` explains the real path. Otherwise
---returns the shortest common ancestor of `root` and the real path, plus the
---matching link record. The caller must use this ONLY for the jdt.ls client
---root; jar scanning, session/cache keys and project_name stay on `root`.
---@return string workspace, table|nil link
function M.for_path(root, path, io_, opts)
  root = pathutil.normalize(root)
  if path == nil or path == "" then
    return root, nil
  end
  local real = io_ and io_.realpath and io_.realpath(path) or pathutil.normalize(path)
  real = pathutil.normalize(real)
  if pathutil.is_within(root, real) then
    return root, nil
  end
  for _, link in ipairs(opts and opts.links or M.symlinked_dirs(root, io_, opts)) do
    if pathutil.is_within(link.target, real) then
      return M.common_ancestor(root, real), link
    end
  end
  return root, nil
end

---Fallback when no document path is available (e.g. the opts hook runs from
---a scratch buffer). Only lifts when every external link shares one useful
---ancestor; a checkout linking to unrelated places stays at `root`.
---@return string workspace
function M.for_root(root, io_, opts)
  root = pathutil.normalize(root)
  local links = opts and opts.links or M.symlinked_dirs(root, io_, opts)
  if #links == 0 then
    return root
  end
  local ancestor = M.common_ancestor(root, links[1].target)
  for i = 2, #links do
    local a = M.common_ancestor(ancestor, links[i].target)
    if a ~= ancestor then
      return root
    end
  end
  -- Common root of unrelated link targets is often "/" — never lift that
  -- high without an actual document to justify it.
  if ancestor == "/" then
    return root
  end
  return ancestor
end

---Resolve an absolute source root to a path relative to `base`, canonicalized
---the same way Neovim canonicalizes buffer names. The LSP document URI uses
---the real path while a source root scanned from the checkout may still carry
---an alias prefix (e.g. checkout/vendor/device/... vs vendor/device/...).
---jdt.ls matches a document to a source root by path string, so the two must
---share one form or package inference falls back to the wrong directory.
---
---The canonical form wins when it still maps inside `base`; if the target
---escaped, the original (alias) form is kept when that one was injectable.
---Returns nil only when neither form is inside `base`. Real directories are
---unchanged by realpath.
---@param abs string absolute source root
---@param base string absolute base (client root / workspace folder)
---@param io_ table|nil optional injected io; uses io_.realpath when present
---@return string|nil
function M.canonical_rel(abs, base, io_)
  abs = pathutil.normalize(abs)
  base = pathutil.normalize(base)
  local rel = pathutil.relative(base, abs)
  local canon = io_ and io_.realpath or nil
  if canon then
    local real_rel = pathutil.relative(base, canon(abs))
    if real_rel ~= nil then
      rel = real_rel
    end
  end
  return rel
end

---Rebase `sourcePaths` entries from the scope folder (their original base)
---to the lifted workspace folder. Returns a new list; entries outside the
---workspace are dropped (jdt.ls rejects paths outside its root).
---
---When `io_` supplies realpath, each entry is canonicalized before rebasing.
---Neovim canonicalizes buffer names, so the LSP document URI is the real path
---while a source root scanned from the checkout may still carry the alias
---prefix (e.g. checkout/vendor/device/... vs vendor/device/...). jdt.ls matches
---by path string, so the alias form would not cover the document and package
---inference would fall back to the wrong directory. Resolving the root to the
---same form as the document keeps them aligned. Real directories are unchanged.
---@param rel_paths table|nil paths relative to `folder`
---@param folder string absolute scope folder
---@param workspace string absolute jdt.ls workspace folder
---@param io_ table|nil optional injected io; uses io_.realpath when present
---@return table|nil
function M.rebase_source_paths(rel_paths, folder, workspace, io_)
  if rel_paths == nil or #rel_paths == 0 then
    return rel_paths
  end
  folder = pathutil.normalize(folder)
  workspace = pathutil.normalize(workspace)
  if folder == workspace then
    return rel_paths
  end
  local out = {}
  for _, rel in ipairs(rel_paths) do
    local abs = pathutil.join(folder, rel)
    local next_rel = M.canonical_rel(abs, workspace, io_)
    if next_rel ~= nil then
      if next_rel == "" then
        next_rel = "."
      end
      if not contains(out, next_rel) then
        out[#out + 1] = next_rel
      end
    end
  end
  return out
end

---A lifted workspace often links an AGGREGATE directory that holds several
---independent git repos (lenovo/lgsi/build/core, frameworks/base, ...), each
---with its own Java root one or more levels deeper. Injecting the aggregate
---itself as one sourcePath makes jdt.ls infer packages from the repo root:
---`The declared package "android.app" does not match the expected package
---"frameworks.base.java.android.app"`. Discover the real Java roots instead.
local java_root_cache = {} -- link target -> { stamp=..., roots={ abs paths } }

---Invalidate the process-level java-root cache (tests / cache reset).
function M._reset_java_root_cache()
  java_root_cache = {}
end

---mtime of a link target directory, in milliseconds. io_.stat is fs.stat in
---production and an injected fake in tests; a target without a usable stat
---simply cannot use the disk cache (its roots are still walked in memory).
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
---nvim process (or by the async prewarm). Returns nil on any miss.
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

---Bounded BFS below an aggregate link target. `java`/`kotlin` directories are
---the real source roots; everything else is traversed at most 5 levels deep.
---Split into step(budget) so the async prewarm can spread a huge target
---(frameworks/, out-adjacent trees) across several event-loop turns.
local function java_roots_stepper(target, io_)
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

---Sliced variant used by the idle prewarm: a disk/process cache hit is an
---instant (already done) walker, a miss walks in bounded directory entries.
---@return function step(budget) -> done:boolean, function result() -> roots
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
  local step, result = java_roots_stepper(target, io_)
  local function sliced(budget)
    local done = step(budget)
    if done then
      persist_roots(root, target, stamp, store, result())
    end
    return done
  end
  return sliced, result
end

---Synchronous variant for the derivation paths. `opts.skip_bfs` means "use
---a cached answer if one exists, otherwise return nothing": the cold start
---fragment deliberately omits unknown source roots instead of blocking
---FileType on a multi-second walk (the live source cycle heals them later).
local function java_roots_under_cached(root, target, io_, store, opts)
  opts = opts or {}
  local stamp = target_stamp(target, io_)
  local hit = read_cached_roots(root, target, stamp, store)
  if hit then
    return hit
  end
  if opts.skip_bfs then
    return {}
  end
  local step, result = java_roots_stepper(target, io_)
  while not step(math.huge) do
  end
  local roots = result()
  persist_roots(root, target, stamp, store, roots)
  return roots
end

---Never treat build output (or any other globally skipped directory) as a
---source-root target: linking out/ directly used to walk the whole build
---tree for no injectable Java roots.
local function skipped_target(target)
  local name = pathutil.normalize(target):match("([^/]+)$")
  return name ~= nil and SKIP_DIRS[name] == true
end

---Source roots for the external symlinked directories that are visible from
---the lifted workspace. Without these the file's own class resolves (its
---URI is in the workspace) but sibling classes in the same vendor tree do
---not, because no source root covers them.
---@return table<number, {abs=string, rel=string}>
function M.linked_source_paths(root, workspace, io_, opts)
  local out = {}
  if pathutil.normalize(root) == pathutil.normalize(workspace) then
    return out
  end
  for _, link in ipairs(opts and opts.links or M.symlinked_dirs(root, io_, opts)) do
    if not skipped_target(link.target) then
      local roots =
        java_roots_under_cached(root, link.target, io_, opts and opts.store or nil, opts)
      if #roots == 0 and not (opts and opts.skip_bfs) then
        roots = { link.target } -- no Java root found: keep the old, broader root
      end
      for _, abs in ipairs(roots) do
        local rel = pathutil.relative(workspace, abs)
        if rel ~= nil then
          if rel == "" then
            rel = "."
          end
          local dup = false
          for _, e in ipairs(out) do
            if e.abs == abs then
              dup = true
              break
            end
          end
          if not dup then
            out[#out + 1] = { abs = abs, rel = rel }
          end
        end
      end
    end
  end
  return out
end

return M
