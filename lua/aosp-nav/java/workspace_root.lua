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

---Shallow scan for symlinked directories below `root` whose real target is
---outside `root`. Links are never followed during the walk (a whole AOSP
---tree would explode); only their realpath is resolved. `max_depth` bounds
---the walk so a huge checkout stays cheap. Skips build/VC directories.
---@return table<number, {link=string,target=string}>
function M.symlinked_dirs(root, io_, opts)
  opts = opts or {}
  local max_depth = opts.max_depth or 3
  local out, seen = {}, {}
  if not io_ or not io_.list_dir then
    return out
  end
  root = pathutil.normalize(root)
  local function walk(dir, depth)
    if depth > max_depth then
      return
    end
    local names = io_.list_dir(dir)
    if names == nil then
      return
    end
    table.sort(names)
    for _, name in ipairs(names) do
      if not SKIP_DIRS[name] then
        local p = pathutil.join(dir, name)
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
        elseif io_.is_dir and io_.is_dir(p) then
          walk(p, depth + 1)
        end
      end
    end
  end
  walk(root, 0)
  return out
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

---Rebase `sourcePaths` entries from the scope folder (their original base)
---to the lifted workspace folder. Returns a new list; entries outside the
---workspace are dropped (jdt.ls rejects paths outside its root).
---@param rel_paths table|nil paths relative to `folder`
---@param folder string absolute scope folder
---@param workspace string absolute jdt.ls workspace folder
---@return table|nil
function M.rebase_source_paths(rel_paths, folder, workspace)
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
    local next_rel = pathutil.relative(workspace, abs)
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
    local rel = pathutil.relative(workspace, link.target)
    if rel ~= nil then
      if rel == "" then
        rel = "."
      end
      local dup = false
      for _, e in ipairs(out) do
        if e.abs == link.target then
          dup = true
          break
        end
      end
      if not dup then
        out[#out + 1] = { abs = link.target, rel = rel }
      end
    end
  end
  return out
end

return M
