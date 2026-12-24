-- state.lua: persistent per-root and global state (replaces the VSCode
-- extension's workspaceState/globalState, which has no nvim equivalent).
--
-- Layout under the plugin's CACHE directory (stdpath("cache")/aosp-nav in
-- Neovim; a temp dir in tests):
--   global.json              cross-root state (guard cache/exclusions, kotlin
--                            root map, crash counts, own clangd args) — keyed
--                            by absolute root/data_dir, shared by all trees
--   kotlin-workspace/        ktlsp storagePath (global; KLS sub-indexes it)
--   <slug>-<djb2>/state.json  per-checkout state (picker, guard, own entries)
--   <slug>-<djb2>/jars.json   per-checkout jar cache (session layer)
--   <slug>-<djb2>/cpp/        managed clangd compilation database
--
-- <slug> is the checkout's last path segment sanitized to [A-Za-z0-9._-]
-- (<= 40 chars), and <djb2> is hash.djb2(checkout); e.g. "tree-d57a1727".
-- Removing one checkout is one `rm -rf <slug>-<djb2>`: every per-tree
-- artifact lives under that folder. Only global.json / kotlin-workspace are shared.
-- The downloaded ktlsp binary lives in DATA (stdpath("data")/aosp-nav/ktlsp)
-- and is deliberately NOT here — see kotlin/channel.lua.
--
-- Files are small; plain io + atomic rename is enough (the TS version uses
-- the same tmp+rename approach for cache writes).

local json = require("aosp-nav.infra.json")
local hash = require("aosp-nav.infra.hash")
local fs = require("aosp-nav.infra.fs")
local pathutil = require("aosp-nav.util.path")

local M = {}

local Store = {}
Store.__index = Store
M.Store = Store

---Version stamped onto every derived start-settings fragment written below.
---session.settings_base_key() carries the same number, so bumping it makes
---every older record miss its key; the explicit field lets the reader reject
---pre-v3 records even if a caller reuses an old key by hand.
---v4 invalidates v3 fragments: their scope key was the old effective folder,
---which collides with the new module_root in subtree/aggregate layouts.
---v5 invalidates v4 fallback fragments: their sourcePaths lacked the stable
---compact-index roots and could replay stale paths after out was removed.
---v6 invalidates v5 fallback fragments: fallback now injects the whole backup
---jar list (closure disabled), so old v5 fragments with truncated jar lists
---must not be replayed.
local SETTINGS_FRAGMENT_VERSION = 6
M.SETTINGS_FRAGMENT_VERSION = SETTINGS_FRAGMENT_VERSION

function Store.new(base_dir)
  return setmetatable({ base = base_dir }, Store)
end

-- mkdir -p without a shell when running inside nvim (the plain-Lua suite
-- keeps the os.execute fallback: this module must stay vim-free).
local function mkdir_p(dir)
  if type(vim) == "table" and vim.fn and vim.fn.mkdir then
    pcall(vim.fn.mkdir, dir, "p")
    local ok, isdir = pcall(vim.fn.isdirectory, dir)
    if ok and isdir == 1 then
      return
    end
  end
  os.execute("mkdir -p '" .. dir:gsub("'", "'\\''") .. "' 2>/dev/null")
end

function Store:ensure_dir()
  mkdir_p(self.base)
end

---Readable, filesystem-safe label for a checkout: its last path segment
---sanitized to [A-Za-z0-9._-] (<= 40 chars), or "checkout" when empty.
---Pure Lua (no vim) so the plain-Lua suite can call it directly.
local function checkout_slug(root)
  if type(root) ~= "string" then
    return "checkout"
  end
  local trimmed = root:gsub("[\\/]+$", "")
  local segment = trimmed:match("[^\\/]+$") or ""
  local cleaned = segment:gsub("[^A-Za-z0-9._-]", "_")
  cleaned = cleaned:gsub("^[%.%-]+", ""):gsub("[%.%-]+$", "")
  cleaned = cleaned:sub(1, 40):gsub("[%.%-]+$", "")
  if cleaned == "" then
    return "checkout"
  end
  return cleaned
end
M.checkout_slug = checkout_slug

---The per-checkout folder. Every per-tree artifact lives under it so
---removing a checkout is a single `rm -rf <slug>-<djb2>`.
function Store:root_dir(root)
  return pathutil.join(self.base, checkout_slug(root) .. "-" .. hash.djb2(root))
end

---The per-root state file path.
function Store:state_file(root)
  return pathutil.join(self:root_dir(root), "state.json")
end

---The per-root jar cache file path.
function Store:cache_file(root)
  return pathutil.join(self:root_dir(root), "jars.json")
end

---The per-root start-settings cache: one file PER SCOPE, so a warm scope
---reads ~100 KB instead of the single 8-scope MRU file (~1 MB). Passing no
---scope keeps the legacy single-file path (compat / tests).
function Store:settings_file(root, scope)
  local dir = self:root_dir(root)
  if scope ~= nil and scope ~= "" then
    return pathutil.join(dir, "start-settings-" .. hash.djb2(scope) .. ".json")
  end
  return pathutil.join(dir, "start-settings.json")
end

---Disk cache for the Java roots found below an external symlink target.
---Keyed by BOTH the checkout and the target: the same vendor tree linked
---from two checkouts may carry a different set of roots after a local
---vendor repo is added, and one checkout's cache must never feed another.
function Store:java_roots_file(root, target)
  return pathutil.join(
    self:root_dir(root),
    "java-roots-" .. hash.djb2(root) .. "|" .. hash.djb2(target) .. ".json"
  )
end

---Compact derived soong index cache (see jar/index_cache.lua).
function Store:index_file(root)
  return pathutil.join(self:root_dir(root), "module-index.txt")
end

---The managed clangd CDB dir for a root.
function Store:cdb_dir(root)
  return pathutil.join(self:root_dir(root), "cpp")
end

---The global ktlsp storagePath (one shared dir, KLS sub-indexes by project).
function Store:kotlin_workspace()
  return pathutil.join(self.base, "kotlin-workspace")
end

local function default_list(dir)
  local uv = type(vim) == "table" and (vim.uv or vim.loop) or nil
  if uv == nil or uv.fs_scandir == nil then
    -- plain-Lua callers (unit tests / migration harness): the same shell
    -- fallback default_remove_dir uses. Neovim always has luv.
    local out = {}
    local p = io.popen("ls -1 '" .. dir:gsub("'", "'\\''") .. "' 2>/dev/null")
    if p then
      for name in p:lines() do
        out[#out + 1] = name
      end
      p:close()
    end
    return out
  end
  local h = uv.fs_scandir(dir)
  if not h then
    return {}
  end
  local out = {}
  while true do
    local name = uv.fs_scandir_next(h)
    if not name then
      break
    end
    out[#out + 1] = name
  end
  return out
end

---Recursive remove. vim.fn.delete in nvim (no shell), os.execute fallback.
---Verify the dir is actually gone: a stubbed/stale fn.delete must not
---silently leave the folder behind (matters in the shim and on failures).
local function dir_exists(path)
  if type(vim) == "table" and vim.fn and vim.fn.isdirectory then
    local ok, isdir = pcall(vim.fn.isdirectory, path)
    if ok and type(isdir) == "number" then
      return isdir == 1
    end
  end
  local f = io.open(path, "r")
  if f then
    f:close()
  end
  return f ~= nil
end

local function default_remove_dir(path)
  if type(vim) == "table" and vim.fn and vim.fn.delete then
    pcall(vim.fn.delete, path, "rf")
    if not dir_exists(path) then
      return
    end
  end
  os.execute("rm -rf '" .. path:gsub("'", "'\\''") .. "' 2>/dev/null")
end

-- Schema checks protect the SHAPES downstream code indexes into. Unknown
-- keys are allowed (older versions and tests store extra fields); only a
-- field whose type would make ipairs/pairs/tonumber crash is corruption.
-- A json.null value is treated as "field absent" — past versions wrote one
-- for an unknown build stamp.
local function check_string_list(v)
  if type(v) ~= "table" then
    return false, "expected a list of strings"
  end
  for k, item in pairs(v) do
    if type(k) ~= "number" or k < 1 or k % 1 ~= 0 or k > #v or type(item) ~= "string" then
      return false, "expected a list of strings"
    end
  end
  return true
end

local function check_type(want)
  return function(v)
    if type(v) == want then
      return true
    end
    return false, "expected " .. want
  end
end

local function check_fields(spec)
  return function(v)
    if type(v) ~= "table" then
      return false, "expected an object"
    end
    for name, check in pairs(spec) do
      local field = v[name]
      if field ~= nil and field ~= json.null then
        local ok, why = check(field)
        if not ok then
          return false, name .. " " .. (why or "has an unexpected type")
        end
      end
    end
    return true
  end
end

local function check_map(check)
  return function(v)
    if type(v) ~= "table" then
      return false, "expected an object keyed by path"
    end
    for k, item in pairs(v) do
      if type(k) ~= "string" then
        return false, "expected string keys"
      end
      local ok, why = check(item)
      if not ok then
        return false, why
      end
    end
    return true
  end
end

local SCHEMAS = {
  state = check_fields({
    source_root_modules = check_string_list,
    source_root_modules_by_scope = check_map(check_string_list),
    sp_pushed = check_map(check_string_list),
    crash_prompted_at = check_type("number"),
    picker_offered = check_type("boolean"),
  }),
  global = check_fields({
    guard_exclusions = check_map(check_string_list),
    guard_handled = check_string_list,
    guard_clean_pending = check_type("boolean"),
    crash_clean_pending = check_map(check_type("number")),
    crash_oom_counts = check_map(check_fields({
      count = check_type("number"),
      newest_ms = check_type("number"),
    })),
    guard_cache = check_map(check_fields({
      at = check_type("number"),
      blockers = check_string_list,
      root_blocked = check_type("boolean"),
    })),
    kotlin_roots = check_map(check_fields({
      hash = check_type("string"),
      match_paths = check_string_list,
    })),
    own_clangd_args = check_string_list,
  }),
  cache = check_fields({
    version = check_type("number"),
    filters_hash = check_type("string"),
    generated_at = check_type("string"),
    build_mtime_ms = check_type("number"),
    jars = check_string_list,
  }),
}

---Decode a persisted document. Neovim's vim.json is a C decoder (~10x faster
---than the pure-Lua fallback); the latter stays for plain-Lua callers/tests.
---`luanil` turns JSON null into nil, which is what the schema checks already
---treat as "field absent". A nil result (e.g. a top-level `null`) falls back
---to the pure decoder so both paths agree on the json.null sentinel and on
---what counts as corrupt.
local function decode_json(content)
  if type(vim) == "table" and vim.json and vim.json.decode then
    local ok, v = pcall(vim.json.decode, content, { luanil = { object = true, array = true } })
    if ok and v ~= nil then
      return v
    end
  end
  return json.decode(content)
end

---Read a JSON file. Returns `value, err`: `err == nil` means the file was
---absent or valid; a non-nil err means the file EXISTS but is unreadable or
---corrupt. Callers must not turn that into an empty table and save over it.
---`kind` selects the shape check (state / global / cache); nil skips it.
local function read_json_file(file, kind)
  local f = io.open(file, "r")
  if not f then
    return nil, nil -- absent (or unopenable): not a corruption signal
  end
  local content, read_err = f:read("*a")
  local closed = f:close()
  if content == nil or not closed then
    return nil, "cannot read " .. file .. ": " .. tostring(read_err)
  end
  local v, err = decode_json(content)
  if v == nil then
    return nil, err or ("invalid JSON in " .. file)
  end
  if kind then
    local schema = SCHEMAS[kind]
    if type(v) ~= "table" then
      return nil, "invalid " .. kind .. " state in " .. file .. ": expected an object"
    end
    local ok, why = schema(v)
    if not ok then
      return nil, "invalid " .. kind .. " state in " .. file .. ": " .. tostring(why)
    end
  end
  return v, nil
end

---Preserve a corrupt file before any caller can write a fresh state over it.
---Rename first (keeps the exact bytes); copy is the fallback on a failed
---rename (e.g. read-only dir). Returns the backup path.
local function backup_corrupt_file(file)
  local backup = file .. ".corrupt." .. tostring(os.time())
  if os.rename(file, backup) then
    return backup
  end
  local r = io.open(file, "rb")
  if r then
    local content = r:read("*a")
    r:close()
    local w = io.open(backup, "wb")
    if w then
      w:write(content)
      w:close()
    end
  end
  return backup
end

-- Process-level decode cache: file -> { stamp, value }. A stamp comes from
-- the host's stat (mtime + size); a real luv stat always carries size, while
-- the pure-Lua test shim does not, so those callers keep the old verbatim
-- disk reads. Every write/remove invalidates the entry, and a stamp change
-- (another nvim process wrote the file) misses automatically.
local read_cache = {}

local function file_stamp(file)
  local uv = type(vim) == "table" and (vim.uv or vim.loop) or nil
  if uv == nil or type(uv.fs_stat) ~= "function" then
    return nil
  end
  local ok, st = pcall(uv.fs_stat, file)
  if not ok or type(st) ~= "table" or type(st.size) ~= "number" or type(st.mtime) ~= "table" then
    return nil
  end
  return tostring(st.mtime.sec) .. ":" .. tostring(st.mtime.nsec) .. ":" .. tostring(st.size)
end

local function invalidate(file)
  read_cache[file] = nil
end

---Drop every process-level decoded cache entry. Disk files are untouched;
---the next read reloads them (used after collecting backup jars).
function Store:invalidate_cache()
  for file in pairs(read_cache) do
    read_cache[file] = nil
  end
end

---Read + shape-check with the process cache. `err` keeps the same contract
---as read_json_file: a non-nil err means an existing corrupt file.
local function cached_read(file, kind)
  local stamp = file_stamp(file)
  local hit = stamp and read_cache[file]
  if hit and hit.stamp == stamp then
    return hit.value, nil
  end
  local v, err = read_json_file(file, kind)
  if err then
    invalidate(file)
    return nil, err
  end
  if stamp then
    read_cache[file] = { stamp = stamp, value = v }
  end
  return v, nil
end

---Read a cached java-root list for one target. `stamp` must equal the stamp
---written with the list (target directory mtime); a changed tree is a miss.
---Every failure is silent — a cache miss only costs a background walk.
---@return table|nil roots absolute java-root paths
function Store:read_java_roots(root, target, stamp)
  local ok, v = pcall(cached_read, self:java_roots_file(root, target))
  if
    not ok
    or type(v) ~= "table"
    or v.target ~= target
    or v.stamp ~= stamp
    or type(v.roots) ~= "table"
  then
    return nil
  end
  if not check_string_list(v.roots) then
    return nil
  end
  return v.roots
end

local function report_corrupt_file(file, err)
  local backup = backup_corrupt_file(file)
  local msg = string.format(
    "[aosp-nav] corrupt state file %s (%s); preserved at %s; starting from empty state",
    file,
    tostring(err),
    backup
  )
  if M._on_corrupt then
    pcall(M._on_corrupt, msg)
  else
    pcall(function()
      local ok, log = pcall(require, "aosp-nav.log")
      if ok then
        log.warn(msg)
      end
    end)
  end
  return msg
end

---Atomic write: encode (pcall), flush (checked) and only then rename. A
---failed encode/write/close removes the tmp file and leaves the previous
---state intact — a partial file must never be promoted over good state.
local function write_raw_file(file, encoded)
  local dir = pathutil.parent(file)
  -- hrtime + pid + table address: two nvim processes writing the same root
  -- in the same second must never share a tmp path (interleaved bytes would
  -- be promoted by the rename).
  local tmp = file .. "." .. fs.unique_suffix() .. ".tmp"
  local f = io.open(tmp, "w")
  if not f then
    mkdir_p(dir)
    f = io.open(tmp, "w")
    if not f then
      return nil, "cannot write " .. tmp
    end
  end
  local wrote, write_err = f:write(encoded)
  local closed, close_err = f:close()
  if not wrote or not closed then
    os.remove(tmp)
    return nil, "cannot flush " .. tmp .. ": " .. tostring(write_err or close_err)
  end
  local ok, err = os.rename(tmp, file)
  if not ok then
    os.remove(tmp)
    return nil, tostring(err)
  end
  invalidate(file)
  return true
end

local function write_json_file(file, value)
  local ok_enc, encoded = pcall(json.encode, value)
  if not ok_enc or encoded == nil then
    return nil, "cannot encode state for " .. file .. ": " .. tostring(encoded)
  end
  return write_raw_file(file, encoded)
end

---Cross-process cache for android_root.built_subtrees(root, io_, depth),
---stored per checkout so :AospReset 's clear_all_checkouts() removes it too.
function Store:built_subtrees_file(root, depth)
  return pathutil.join(self:root_dir(root), "built-subtrees-" .. tostring(depth) .. ".json")
end

function Store:read_built_subtrees(root, depth)
  local v = cached_read(self:built_subtrees_file(root, depth))
  if
    type(v) ~= "table"
    or type(v.stamp) ~= "string"
    or type(v.generated_at) ~= "number"
    or type(v.found) ~= "table"
  then
    return nil
  end
  return v
end

function Store:write_built_subtrees(root, depth, entry)
  self:ensure_dir()
  return write_json_file(self:built_subtrees_file(root, depth), entry)
end

function Store:clear_built_subtrees()
  local removed = 0
  for _, name in ipairs(self:checkout_dirs()) do
    local dir = pathutil.join(self.base, name)
    for _, file in ipairs(default_list(dir) or {}) do
      if file:match("^built%-subtrees%-%d+%.json$") then
        local path = pathutil.join(dir, file)
        if os.remove(path) then
          invalidate(path)
          removed = removed + 1
        end
      end
    end
  end
  return removed
end

---Atomically persist the java-root list for one target/stamp pair. Invalid
---or unwritable payloads are ignored: the caller just re-walks next time.
function Store:write_java_roots(root, target, stamp, roots)
  if stamp == nil or type(roots) ~= "table" or not check_string_list(roots) then
    return nil
  end
  self:ensure_dir()
  local ok, err = pcall(write_json_file, self:java_roots_file(root, target), {
    target = target,
    stamp = stamp,
    roots = roots,
  })
  if not ok then
    return nil, err
  end
  return ok, err
end

---Load the per-root state (an empty table when missing). NOT cached: the
---caller mutates and saves; values are small and reads are rare.
---Returns `state, err`; err is non-nil ONLY for an existing file that is
---corrupt/unreadable (it was backed up and reported first). A missing file
---is not an error.
function Store:load(root)
  local file = self:state_file(root)
  local v, err = cached_read(file, "state")
  if err then
    report_corrupt_file(file, err)
    return {}, err
  end
  return type(v) == "table" and v or {}
end

function Store:save(root, state)
  self:ensure_dir()
  return write_json_file(self:state_file(root), state)
end

---Update via fn(state) -> state. Refuses to save over a corrupt file: the
---original bytes stay at <file>.corrupt.<ts> for diagnosis.
function Store:update(root, fn)
  local st, load_err = self:load(root)
  if load_err then
    return nil, load_err
  end
  local next_st = fn(st) or st
  local ok, err = self:save(root, next_st)
  if not ok then
    return nil, err
  end
  return next_st
end

---Remove the per-root state file entirely.
function Store:clear(root)
  os.remove(self:state_file(root))
  os.remove(self:settings_file(root))
  os.remove(self:index_file(root))
  self:remove_scope_settings(root)
  invalidate(self:state_file(root))
  invalidate(self:settings_file(root))
end

---List every per-checkout folder name (<slug>-<djb2>) under the store base.
---`deps.list` is injectable for plain-Lua tests.
function Store:checkout_dirs(deps)
  local list = (deps and deps.list) or default_list
  local out = {}
  for _, name in ipairs(list(self.base) or {}) do
    if type(name) == "string" and name:match("^[A-Za-z0-9._-]+%-[0-9a-f]+$") then
      out[#out + 1] = name
    end
  end
  return out
end

---Remove ALL per-checkout folders in one sweep. Used by :AospReset so a
---checkout removed from disk (absent from sessions) cannot leave its
---state.json / jars.json / cpp behind. global.json and kotlin-workspace
---are untouched — reset clears those through their owners.
---`deps.remove_dir` is injectable for plain-Lua tests.
function Store:clear_all_checkouts(deps)
  local remove_dir = (deps and deps.remove_dir) or default_remove_dir
  local removed = {}
  for _, name in ipairs(self:checkout_dirs(deps)) do
    local dir = pathutil.join(self.base, name)
    pcall(remove_dir, dir)
    removed[#removed + 1] = dir
  end
  return removed
end

---Cross-root global state (kotlin dispatch table, offered roots, ...).
---Same corruption contract as load(): `state, err`.
function Store:global_load()
  local file = pathutil.join(self.base, "global.json")
  local v, err = cached_read(file, "global")
  if err then
    report_corrupt_file(file, err)
    return {}, err
  end
  return type(v) == "table" and v or {}
end

function Store:global_save(state)
  self:ensure_dir()
  return write_json_file(pathutil.join(self.base, "global.json"), state)
end

function Store:global_update(fn)
  local st, load_err = self:global_load()
  if load_err then
    return nil, load_err
  end
  local next_st = fn(st) or st
  local ok, err = self:global_save(next_st)
  if not ok then
    return nil, err
  end
  return next_st
end

---Read a jar cache file (raw table, or nil). A corrupt cache is backed up
---and reported; callers see nil and fall back to a rescan.
function Store:read_cache(root)
  local file = self:cache_file(root)
  local v, err = cached_read(file, "cache")
  if err then
    report_corrupt_file(file, err)
    return nil, err
  end
  return v
end

---Atomically write a jar cache file.
function Store:write_cache(root, value)
  self:ensure_dir()
  return write_json_file(self:cache_file(root), value)
end

---Small JSON cache of the cc_deps module sections extracted for one lookup
---key (deps stamp + Android.bp module names). See clangd/cc_deps.lua: the
---source document is ~155 MB, the extracted sections are a few tens of KB.
function Store:segments_file(root, key)
  return pathutil.join(self:cdb_dir(root), "segments-" .. hash.djb2(key) .. ".json")
end

function Store:read_segments(root, key)
  local v, err = cached_read(self:segments_file(root, key))
  if err then
    return nil, err
  end
  if type(v) == "table" and v.key == key and type(v.segments) == "table" then
    return v
  end
  return nil
end

function Store:write_segments(root, key, payload)
  self:ensure_dir()
  return write_json_file(self:segments_file(root, key), payload)
end

---Scope files hold one fragment each; keep the newest few so moving between
---subtrees cannot grow the cache directory indefinitely.
local SCOPE_SETTINGS_LIMIT = 8

local function scope_settings_files(root_dir)
  local out = {}
  for _, name in ipairs(default_list(root_dir)) do
    if name:match("^start%-settings%-[0-9a-f]+%.json$") then
      out[#out + 1] = pathutil.join(root_dir, name)
    end
  end
  return out
end

local function file_mtime(path)
  local uv = type(vim) == "table" and (vim.uv or vim.loop) or nil
  if uv == nil or type(uv.fs_stat) ~= "function" then
    return 0
  end
  local ok, st = pcall(uv.fs_stat, path)
  if ok and type(st) == "table" and type(st.mtime) == "table" then
    return st.mtime.sec or 0
  end
  return 0
end

local function prune_scope_settings(root_dir)
  local files = scope_settings_files(root_dir)
  if #files <= SCOPE_SETTINGS_LIMIT then
    return
  end
  table.sort(files, function(a, b)
    return file_mtime(a) > file_mtime(b)
  end)
  for i = SCOPE_SETTINGS_LIMIT + 1, #files do
    os.remove(files[i])
    invalidate(files[i])
  end
end

function Store:remove_scope_settings(root)
  for _, file in ipairs(scope_settings_files(self:root_dir(root))) do
    os.remove(file)
    invalidate(file)
  end
end

---Read the cached start-settings fragment for one scope (raw table, or nil).
---Kept separate from the jar cache so a forced jar rescan never loses the
---fragment, and a corrupt file cannot invalidate the jar list.
function Store:read_settings(root, scope)
  local file = self:settings_file(root, scope)
  local v, err = cached_read(file)
  if err then
    report_corrupt_file(file, err)
    return nil, err
  end
  return v
end

---Split the legacy 8-scope MRU document into one file per scope. Dropping
---it outright made every historic scope cold after an upgrade: opening a
---recent file from another subtree then paid a fresh synchronous derivation.
---The key is carried over so a stamp change still invalidates the fragment.
function Store:migrate_legacy_settings(root)
  local legacy = self:settings_file(root)
  local f = io.open(legacy, "r")
  if not f then
    return 0
  end
  f:close()
  local v = read_json_file(legacy)
  local moved = 0
  if type(v) == "table" and type(v.entries) == "table" then
    for _, e in ipairs(v.entries) do
      if type(e) == "table" and type(e.scope) == "string" and type(e.settings) == "table" then
        local target = self:settings_file(root, e.scope)
        local exists = io.open(target, "r")
        if not exists then
          if write_json_file(target, { key = v.key, scope = e.scope, settings = e.settings }) then
            moved = moved + 1
          end
        else
          exists:close()
        end
      end
    end
  end
  os.remove(legacy)
  invalidate(legacy)
  return moved
end

---Atomically write the cached start-settings fragment for one scope.
---The version is stamped centrally so no caller can accidentally leave an
---older-shaped record (jars + sp) looking like a v1 fragment. Callers that
---do not supply jars/sp still get a versioned record, but session treats it
---as a miss until the expensive derivation has run again.
function Store:write_settings(root, value, scope)
  self:ensure_dir()
  local file = self:settings_file(root, scope)
  local payload = {}
  if type(value) == "table" then
    for k, v in pairs(value) do
      payload[k] = v
    end
  end
  payload.version = SETTINGS_FRAGMENT_VERSION
  local ok, err = write_json_file(file, payload)
  if ok and scope ~= nil and scope ~= "" then
    self:migrate_legacy_settings(root)
    prune_scope_settings(self:root_dir(root))
  end
  return ok, err
end

---Raw compact index cache (large text, never JSON). A rebuild changes the
---stamps in its header, so a forced jar rescan does not need to drop it.
function Store:read_index(root)
  local f = io.open(self:index_file(root), "r")
  if not f then
    return nil
  end
  local content = f:read("*a")
  local closed = f:close()
  if not content or not closed then
    return nil
  end
  return content
end

function Store:write_index(root, text)
  self:ensure_dir()
  return write_raw_file(self:index_file(root), text)
end

function Store:remove_cache(root)
  os.remove(self:cache_file(root))
  os.remove(self:settings_file(root))
  self:remove_scope_settings(root)
  invalidate(self:cache_file(root))
  invalidate(self:settings_file(root))
end

---One-time migration from the legacy single-directory layout
---(stdpath("data")/aosp-nav holding global.json + state-<h>/jars-<h>/cpp-<h>)
---to the split layout (cache/aosp-nav with per-checkout aosp-<h>/ folders).
---
---  global.json            -> cache root (shared, unchanged content)
---  state-<h>.json         -> cache root/aosp-<h>/state.json
---  jars-<h>.json          -> cache root/aosp-<h>/jars.json
---  cpp-<h>/               -> cache root/aosp-<h>/cpp/
---  kotlin-workspace/      -> cache root (shared)
---  ktlsp/                 -> LEFT ALONE in data (downloaded binary)
---
---The <h> suffix is the same djb2(root) the new folder uses, so no root
---lookup is needed. A marker file makes this run at most once; failures on
---individual entries are tolerated (a cache miss just triggers a rescan).
---`deps` may inject { list, rename, mkdir, marker } for plain-Lua tests.
---Returns the list of migrated item names.
function M.migrate_legacy(old_base, new_base, deps)
  deps = deps or {}
  local list = deps.list or default_list
  local rename = deps.rename or os.rename
  local mkdir = deps.mkdir or mkdir_p
  local marker = deps.marker or pathutil.join(new_base, ".migrated-cache-layout")

  local done = read_json_file(marker)
  if type(done) == "table" and done.version == 1 then
    return {}
  end

  local moved = {}
  local eligible = 0 -- number of items we recognised as migratable
  local function try_move(name, src, dst)
    eligible = eligible + 1
    local ok, renamed = pcall(function()
      mkdir(pathutil.parent(dst))
      return rename(src, dst)
    end)
    -- os.rename signals failure with nil (it does not throw). Counting that
    -- as success was writing the "done" marker over leftovers and skipping
    -- them forever (see the marker guard below).
    if ok and renamed then
      moved[#moved + 1] = name
    end
  end

  for _, name in ipairs(list(old_base) or {}) do
    if name == "global.json" then
      try_move(name, pathutil.join(old_base, name), pathutil.join(new_base, "global.json"))
    elseif name == "kotlin-workspace" then
      try_move(name, pathutil.join(old_base, name), pathutil.join(new_base, "kotlin-workspace"))
    else
      local h = name:match("^state%-([0-9a-f]+)%.json$")
      if h then
        try_move(
          name,
          pathutil.join(old_base, name),
          pathutil.join(new_base, "aosp-" .. h, "state.json")
        )
      else
        h = name:match("^jars%-([0-9a-f]+)%.json$")
        if h then
          try_move(
            name,
            pathutil.join(old_base, name),
            pathutil.join(new_base, "aosp-" .. h, "jars.json")
          )
        else
          h = name:match("^cpp%-([0-9a-f]+)$")
          if h then
            try_move(
              name,
              pathutil.join(old_base, name),
              pathutil.join(new_base, "aosp-" .. h, "cpp")
            )
          end
        end
      end
    end
  end

  -- Write the "done" marker only when every recognised item was migrated.
  -- A px cross-device rename can fail for some entries; writing the marker
  -- unconditionally would make the migration permanently skip the leftovers.
  if eligible == #moved then
    pcall(function()
      mkdir(new_base)
      write_json_file(marker, { version = 1 })
    end)
  end
  return moved
end

-- exposed for tests: M._on_corrupt = function(msg) end captures reports
M._on_corrupt = nil
M._read_json_file = read_json_file
M._write_json_file = write_json_file

return M
