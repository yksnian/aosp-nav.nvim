-- android_root.lua: AOSP root detection.
--
-- Primary signature (deterministic, works before the first build):
--   a directory containing BOTH build/envsetup.sh (file) and build/soong (dir),
--   OR a .repo directory (repo-managed checkout).
-- The nearest such ancestor wins, so nested checkouts resolve to the inner one.
--
-- Built-checkout signature: out/soong/.intermediates alone is NOT enough —
-- AOSP source trees ship test fixtures (e.g. .../test_data/out/soong/.intermediates)
-- that would otherwise be mistaken for a built checkout. A directory counts
-- as built only when a strong signal file exists: out/soong/build.ninja,
-- out/soong/module_bp_java_deps.json, or out/build.ninja (make/kati era).
-- The older PROBES directories stay as a weak/diagnostic hint and as the
-- legacy fallback when no `is_file` probe is supplied.
--
-- Positive results are memoized per process: after one hit every visited dir
-- remembers the root, so later switches from the same tree stop at the first
-- memoized ancestor. Negatives are deliberately NOT memoized — markers can
-- appear later (first sync/build), so an unresolvable tree must be retried.
--
-- `is_dir` / `is_file` are injectable so tests can drive the walk with a fake
-- tree; the nvim layer passes luv-backed synchronous stats (the walk is only
-- a few stats deep and the memo makes repeats free).

local pathutil = require("aosp-nav.util.path")

local M = {}

-- buildable-tree signature (primary)
M.ENVSETUP = "build/envsetup.sh"
M.SOONG_DIR = "build/soong"
M.REPO_DIR = ".repo"

-- Weak build-output hint (kept for callers that only pass `is_dir`, and for
-- documentation of the legacy signature). It is NOT sufficient on its own:
-- test fixtures under AOSP ship a bare out/soong/.intermediates directory.
M.PROBES = {
  "out/soong/.intermediates",
  "out/.soong/.intermediates",
  "out/target/common/obj/JAVA_LIBRARIES", -- make era
}

-- Strong build-output markers. `module_bp_java_deps.json` is only written by
-- a configured tree and `build.ninja` by an actual build, so together they
-- distinguish a real built checkout from a bare source directory or a test
-- fixture under a shared .repo root.
M.INDEX_PROBE = "out/soong/module_bp_java_deps.json"
M.NINJA_PROBE = "out/soong/build.ninja"
M.MAKE_NINJA_PROBE = "out/build.ninja" -- make/kati era

local STRONG_PROBES = { M.INDEX_PROBE, M.NINJA_PROBE, M.MAKE_NINJA_PROBE }

-- Independent memos: the primary signature (.repo / envsetup+soong) is
-- STRONGER than both the build-output fallback and the built-subtree hint.
-- A nested checkout can gain a .repo after an outer tree was resolved via
-- fallback; one shared memo let the fallback's cached answer short-circuit
-- the primary walk before it saw the new .repo, pinning the seed to the
-- stale outer root. Keeping the caches separate makes each signature
-- authoritative for its own walk.
local root_memo = {} -- primary hits
local fallback_memo = {} -- fallback hits (weaker; never consulted by primary)
local _built_version = 0 -- bumped whenever built_memo learns a new built subtree
local built_memo = setmetatable({}, {
  __newindex = function(t, k, v)
    rawset(t, k, v)
    _built_version = _built_version + 1
  end,
})
-- root\0depth -> { stamp, found, stat_ref, list_ref } for built_subtrees()
local built_subtrees_memo = {}
-- Optional cross-process cache injected by init.lua, keeping this module pure:
-- { load(root, depth) -> entry|nil, save(root, depth, entry), clear(),
--   enabled_for(io_) -> bool }
local disk_cache = nil
local DISK_CACHE_TTL = 300 -- seconds
-- Optional fast candidate probe (e.g. a single `find` for out/ dirs):
-- probe(root, max_depth) -> string[]|nil (nil = unavailable, fall back to walk)
local built_probe = nil

---Inject a fast built-subtree candidate probe (nil disables it).
function M.set_built_probe(probe)
  built_probe = probe
end

---Inject a cross-process disk cache for built_subtrees() (nil disables it).
function M.set_disk_cache(cache)
  disk_cache = cache
end

---Cross-process stable stamp: coarse mtime + lightweight build markers +
---in-process built_memo version. Returns nil when stat is unavailable.
local function disk_stamp_of(root, io_, stat_ref)
  if stat_ref == nil then
    return nil
  end
  local probes = {
    root,
    pathutil.join(root, "out"),
    pathutil.join(root, "out", "soong", "build.ninja"),
    pathutil.join(root, M.INDEX_PROBE),
    pathutil.join(root, "out", "build.ninja"),
  }
  local parts = { tostring(_built_version) }
  local any = false
  for _, p in ipairs(probes) do
    local st = stat_ref(p)
    local mtime = st and (st.mtime_ms or (st.mtime and st.mtime.sec * 1000)) or nil
    parts[#parts + 1] = mtime ~= nil and tostring(mtime) or "?"
    if mtime ~= nil then
      any = true
    end
  end
  return any and table.concat(parts, "|") or nil
end

---Optional canonicalizer (set by the nvim layer to fs.realpath): the same
---tree reached through a symlink must yield the same root string, otherwise
---it becomes two sessions, two caches and two jdt.ls workspaces.
M._canon = nil

function M.set_canon(fn)
  M._canon = fn
end

local function canonical(p)
  if M._canon ~= nil and p ~= nil then
    local ok, out = pcall(M._canon, p)
    if ok and type(out) == "string" and out ~= "" then
      return out
    end
  end
  return p
end

---Test hook: forget all memoized roots.
function M._reset_memo()
  for k in pairs(root_memo) do
    root_memo[k] = nil
  end
  for k in pairs(fallback_memo) do
    fallback_memo[k] = nil
  end
  for k in pairs(built_memo) do
    built_memo[k] = nil
  end
  for k in pairs(built_subtrees_memo) do
    built_subtrees_memo[k] = nil
  end
  _built_version = 0
  if disk_cache ~= nil and type(disk_cache.clear) == "function" then
    pcall(disk_cache.clear)
  end
end

function M._memo()
  return root_memo
end

-- One upward walk. `hit_at(dir)` decides whether dir is the root; `memo` is
-- the signature-specific cache (primary and fallback must not share one).
-- The second return says whether the answer came from the memo; detect()
-- uses it to avoid repeating the built-subtree probe on a warm cache.
local function walk(seed, hit_at, memo)
  local p = pathutil.normalize(seed)
  local visited = {}
  while true do
    local hit = memo[p]
    if hit then
      for _, d in ipairs(visited) do
        memo[d] = hit
      end
      return hit, true
    end
    visited[#visited + 1] = p
    if hit_at(p) then
      for _, d in ipairs(visited) do
        memo[d] = p
      end
      return p, false
    end
    local parent = pathutil.parent(p)
    if parent == p then
      return nil, false
    end
    p = parent
  end
end

---Memo lookup without any filesystem calls (the warm-path counterpart of
---walk() for the built-subtree cache).
local function memo_hit(seed, memo)
  local p = pathutil.normalize(seed)
  while true do
    local hit = memo[p]
    if hit ~= nil then
      return hit
    end
    local parent = pathutil.parent(p)
    if parent == p then
      return nil
    end
    p = parent
  end
end

---Does this directory look like a built checkout? A strong signal file is
---required when `is_file` is available: `M.PROBES` alone (e.g. a fixture's
---out/soong/.intermediates) is not proof of a real build. Without `is_file`,
---keep the legacy directory-only probe for pure-directory callers.
local function is_built(p, is_dir, is_file)
  if is_file ~= nil then
    -- All strong signals live under out/; one directory stat prunes the
    -- expensive probe chain for every non-build directory.
    if not is_dir(pathutil.join(p, "out")) then
      return false
    end
    for _, probe in ipairs(STRONG_PROBES) do
      if is_file(pathutil.join(p, probe)) then
        return true
      end
    end
    return false
  end
  for _, probe in ipairs(M.PROBES) do
    if is_dir(pathutil.join(p, probe)) then
      return true
    end
  end
  return false
end

---Test/diagnostic hook: does `p` carry real build outputs? Shared by the
---symlink link resolver so a document that is itself inside a built checkout
---is never claimed by a different checkout merely through a symlink.
function M.is_built(p, is_dir, is_file)
  return is_built(p, is_dir, is_file)
end

-- Subtrees that never host a checkout and must not be descended into.
-- Renamed build outputs (out_bak, out_bak2, out-old) are skipped too, while
-- "outputs" / "output_data" are NOT (require '-' or '_' right after "out").
local SUBTREE_SKIP = { [".repo"] = true, [".git"] = true, out = true, node_modules = true }
local function skip_entry(name)
  if SUBTREE_SKIP[name] then
    return true
  end
  return name:sub(1, 4) == "out_" or name:sub(1, 4) == "out-"
end

---Built checkouts somewhere below a coarse ancestor. A shared repo root can
---host several independent built trees that are SIBLINGS of a vendor source
---directory. A document reached through a symlink into that vendor dir has
---none of those trees in its own ancestor chain, so the normal root walk only
---sees the coarse (unbuilt) ancestor. Enumerating them lets the caller find
---the one checkout whose symlink points back at the document.
---Walks only a few levels, never follows symlinks (is_dir does), and skips
---build/VC directories. All IO is injected so tests drive it with a fake tree.
---@param root string coarse ancestor to search below
---@param io_ table { is_dir, is_file, list_dir, is_symlink }
---@param max_depth number|nil levels to descend (default 3)
---@return string[] built directories
function M.built_subtrees(root, io_, max_depth)
  local found = {}
  if root == nil or root == "" or io_ == nil or io_.list_dir == nil then
    return found
  end
  max_depth = max_depth or 3
  local norm_root = pathutil.normalize(root)
  -- Hold both function identities strongly in the cache entry: two different
  -- injected IO tables must never share an entry even if one function happens
  -- to be reused, while fs.io() always exposes M.stat / M.list_dir.
  local stat_ref = io_.stat
  local list_ref = io_.list_dir
  local mtime = nil
  if io_.stat then
    local st = io_.stat(norm_root)
    if type(st) == "table" and type(st.mtime_ms) == "number" then
      mtime = st.mtime_ms
    end
  end
  local stamp = tostring(_built_version) .. "|" .. (mtime ~= nil and tostring(mtime) or "?")
  local key = norm_root .. "\0" .. tostring(max_depth)
  local cached = built_subtrees_memo[key]
  if
    cached ~= nil
    and cached.stamp == stamp
    and cached.stat_ref == stat_ref
    and cached.list_ref == list_ref
  then
    local copy = {}
    for i, v in ipairs(cached.found) do
      copy[i] = v
    end
    return copy
  end

  -- Cross-process disk cache (production fs.io() only, via enabled_for).
  local disk_ok = disk_cache ~= nil
    and type(disk_cache.load) == "function"
    and (disk_cache.enabled_for == nil or disk_cache.enabled_for(io_))
  local disk_stamp = disk_ok and disk_stamp_of(norm_root, io_, stat_ref) or nil
  if disk_stamp ~= nil then
    local entry = disk_cache.load(norm_root, max_depth)
    if
      type(entry) == "table"
      and entry.stamp == disk_stamp
      and type(entry.generated_at) == "number"
      and (os.time() - entry.generated_at) <= DISK_CACHE_TTL
      and type(entry.found) == "table"
    then
      built_subtrees_memo[key] = {
        stamp = stamp,
        found = entry.found,
        stat_ref = stat_ref,
        list_ref = list_ref,
      }
      local copy = {}
      for i, v in ipairs(entry.found) do
        copy[i] = v
      end
      return copy
    end
  end

  local is_dir = io_.is_dir or function()
    return false
  end
  local is_file = io_.is_file or function()
    return false
  end
  local is_symlink = io_.is_symlink or function()
    return false
  end
  local seen = {}
  local probed = false
  if built_probe ~= nil then
    local ok, candidates = pcall(built_probe, norm_root, max_depth)
    if ok and type(candidates) == "table" then
      probed = true
      table.sort(candidates)
      for _, raw in ipairs(candidates) do
        local p = pathutil.normalize(raw)
        local rel = pathutil.relative(norm_root, p)
        local allowed = rel ~= nil and rel ~= ""
        local level = 0
        if allowed then
          for seg in rel:gmatch("[^/]+") do
            level = level + 1
            if skip_entry(seg) then
              allowed = false
              break
            end
          end
          -- walk(root,0) with max_depth=N checks candidate children at
          -- relative levels 1..N+1; enforce the same bound on probe output.
          if level > max_depth + 1 then
            allowed = false
          end
        end
        if allowed and not seen[p] and not is_symlink(p) then
          seen[p] = true
          if is_dir(pathutil.join(p, "out")) and is_built(p, is_dir, is_file) then
            found[#found + 1] = p
          end
        end
      end
    end
  end
  if not probed then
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
        if not skip_entry(name) then
          local p = pathutil.join(dir, name)
          if not is_symlink(p) and is_dir(p) then
            if is_dir(pathutil.join(p, "out")) and is_built(p, is_dir, is_file) then
              if not seen[p] then
                seen[p] = true
                found[#found + 1] = p
              end
            else
              walk(p, depth + 1)
            end
          end
        end
      end
    end
    walk(norm_root, 0)
  end
  built_subtrees_memo[key] = {
    stamp = stamp,
    found = found,
    stat_ref = stat_ref,
    list_ref = list_ref,
  }
  if disk_stamp ~= nil then
    pcall(disk_cache.save, norm_root, max_depth, {
      stamp = disk_stamp,
      generated_at = os.time(),
      found = found,
    })
  end
  return found
end

---seed: absolute file or directory path inside the tree.
---is_dir(path) -> bool (sync; injected by the nvim layer)
---is_file(path) -> bool (optional; when nil the primary signature is skipped
---  and only the build-output probes are used — keeps legacy callers/tests
---  working, but the nvim layer always passes it)
---Returns the AOSP root path or nil.
function M.detect_aosp_root(seed, is_dir, is_file)
  local primary = function(p)
    if is_dir(pathutil.join(p, M.REPO_DIR)) then
      return true
    end
    if is_file == nil then
      return false
    end
    return is_file(pathutil.join(p, M.ENVSETUP)) and is_dir(pathutil.join(p, M.SOONG_DIR))
  end

  local r, from_memo = walk(seed, primary, root_memo)
  if r ~= nil then
    -- A shared .repo above several independently built checkouts is too
    -- coarse: prefer the nearest built subtree BELOW this primary root.
    -- built_memo is weaker than primary — it is consulted only after the
    -- primary walk, so a .repo added later inside the tree still wins.
    local built = nil
    if from_memo then
      built = memo_hit(seed, built_memo)
    end
    -- A warm primary cache says nothing about the built subtree: the first
    -- detection may have come from outside any built checkout, leaving
    -- built_memo empty. Probe on a miss so a later seed under a built child
    -- still resolves to that child instead of the coarse .repo root.
    if built == nil then
      built = walk(seed, function(p)
        return pathutil.is_within(r, p) and is_built(p, is_dir, is_file)
      end, built_memo)
    end
    if built ~= nil and pathutil.is_within(r, built) then
      return canonical(built)
    end
    return canonical(r)
  end
  r = walk(seed, function(p)
    return is_built(p, is_dir, is_file)
  end, fallback_memo)
  return canonical(r)
end

---Nearest built checkout on the ANCESTOR chain of `root` (root itself
---excluded). Walking only parents — never siblings — keeps a built sibling
---(sibling) from being chosen for a source-only alias under a different tree.
---This models a source-only directory nested inside a built checkout: e.g.
---a vendor alias is a REAL directory whose `build` is a symlink into the built
---checkout above it, so it satisfies the primary signature but has no out/ of
---its own. Its build outputs live in that built ancestor.
function M.built_ancestor(root, is_dir, is_file)
  local p = pathutil.parent(pathutil.normalize(root))
  while true do
    if is_built(p, is_dir, is_file) then
      return p
    end
    local parent = pathutil.parent(p)
    if parent == p then
      return nil
    end
    p = parent
  end
end
local built_ancestor = M.built_ancestor

---Root a session should actually use for `seed`, with `cwd` (the workspace
---folder) as a built-tree fallback.
---
---A shared .repo can name a coarse ancestor that has no out/ of its own while
---the build outputs live in a built child (e.g. android17/.repo with the
---configured tree at google/aosp). detect_aosp_root() then returns that
---ancestor, and every consumer joining `root .. /out/soong/...` silently
---degrades to source-only. When the seed's root has no build outputs, prefer
---a built root detected from the workspace cwd.
---
---A source-only directory can also sit UNDER a built checkout: a vendor alias
---whose `build` is a symlink satisfies the primary signature but owns no out/.
---Before the cwd fallback, lift such a root to the nearest BUILT ANCESTOR on
---its own path chain. This stays inside the seed's tree — a sibling checkout
---or an unrelated cwd tree is never claimed.
---
---A seed root that IS built always wins: opening a sibling checkout (sibling)
---from an aosp cwd must stay on the sibling, not the cwd's tree. A seed
---outside any AOSP tree stays outside — cwd is only a fallback, never a way
---to claim an unrelated Java project.
function M.resolve_root(seed, cwd, is_dir, is_file)
  local r_seed = M.detect_aosp_root(seed, is_dir, is_file)
  if r_seed == nil then
    return nil
  end
  if is_built(r_seed, is_dir, is_file) then
    return r_seed
  end
  local ancestor = built_ancestor(r_seed, is_dir, is_file)
  if ancestor ~= nil then
    return ancestor
  end
  if cwd ~= nil and cwd ~= "" then
    local r_cwd = M.detect_aosp_root(cwd, is_dir, is_file)
    if r_cwd ~= nil and is_built(r_cwd, is_dir, is_file) then
      return r_cwd
    end
  end
  return r_seed
end

return M
