-- config.lua: option resolution + defaults merge (port of src/config.ts).
--
-- The option surface is deliberately small: everything that can be derived
-- from the tree is derived (root detection, module selection, autobuild,
-- prebuilt clangd, ktlsp bootstrap, process cleanup, restart debounce).
-- What remains is the set of facts the plugin cannot know:
--
--   enabled           master switch
--   android_root      checkout anchor: absolute path OR path fragment
--                     (e.g. "google/aosp", matched on path tails) for
--                     parallel-checkout layouts; nil = auto-detect
--   scope             compat window scope ("auto" defaults / "tree" forces
--                     the checkout top for in-checkout files)
--   aggregate_modules dirs that hold several .git repos but are ONE module
--   exclude           { jars, paths, globs } — user-private stubs/patterns
--   source_roots      hand-written roots outside the build index
--   kotlin.enabled    Kotlin support (fwcd/ktlsp classpath channel)
--   cpp.enabled       clangd/CDB integration
--   log_level         "debug"|"info"|"warn"|"error"
--
-- The picker selection is STATE (state-<hash>.json), not configuration.

local defaults_mod = require("aosp-nav.defaults")
local pathutil = require("aosp-nav.util.path")

local M = {}

M.DEFAULT_CURATED_INCLUDES = {
  "bionic/libc/include",
  "bionic/libm/include",
  "system/core/include",
  "system/libbase/include",
  "system/logging/liblog/include",
  "system/unwinding/libunwindstack/include",
  "frameworks/native/include",
  "frameworks/av/include",
  "frameworks/base/include",
  "system/media/audio/include",
  "hardware/libhardware/include",
  "external/libcxx/include",
}

-- 内部常量 (曾经是配置项): 用户无从判断 800 与 1200 的差别。
M.CPP_RESTART_DEBOUNCE_MS = 800
M.CPP_HEADER_LIB_DEPTH = 3

-- 根窗口没有显式选择时派生出来的模块 (不持久化: 存下来就变成显式选择,
-- 子树窗口会失去自己的自动选择)。
M.DEFAULT_ROOT_MODULES = { "frameworks/base/core/java", "frameworks/base/services/core" }

-- Cross-project backup jars. Only consulted when the current checkout has
-- zero target jar artifacts in its own out/ (strict fallback, never mixed).
-- The directory is populated by the `:Aosp` panel's `c` action and stays under
-- the user's control (:AospReset does not delete it).
local function default_jar_fallback_dir()
  if vim ~= nil and vim.fn and vim.fn.expand then
    local ok, p = pcall(vim.fn.expand, "~/.usr/android_jars")
    if ok and type(p) == "string" and p ~= "" then
      -- Some minimal vim.expand shims do not expand a leading "~/".
      if p:sub(1, 2) == "~/" then
        local home = os.getenv("HOME")
        if home then
          return home .. p:sub(2)
        end
      end
      return p
    end
  end
  local home = os.getenv("HOME")
  return home and (home .. "/.usr/android_jars") or nil
end

M.defaults = {
  enabled = true,
  ---Checkout ANCHOR for jars/index/cache — NOT the jdt.ls root_dir. Either an
  ---absolute path or a relative path fragment such as "google/aosp": the
  ---fragment is matched against the document, cwd and built-subtree tails, so
  ---the same config works on another PC with a different checkout prefix.
  ---Auto-detected from the opened file when nil.
  android_root = nil,
  ---Backup Soong jars collected from another checkout. Used ONLY when this
  ---checkout has no target jar artifacts in out/; override to relocate or
  ---set to nil/false to disable fallback entirely.
  jar_fallback_dir = default_jar_fallback_dir(),
  ---Compatibility key for the jdt.ls root. "auto" keeps the two defaults:
  ---opened from the checkout top -> that checkout is the root; otherwise the
  ---nearest `.git` project of the canonical document path. "tree" forces the
  ---checkout top for in-checkout documents regardless of cwd.
  scope = "auto",
  ---Directories that must be treated as ONE module even though they contain
  ---several independent .git repositories (e.g. vendor/bundle). Default {} =
  ---strict nearest-.git-project roots; nothing is ever lifted to a shared
  ---ancestor. Entries are either a directory string or
  ---{ path = "...", checkout = "..." }. Relative paths (including checkout)
  ---are path fragments resolved against the detected tree, canonicalized at
  ---setup time by normalize_aggregate_modules().
  aggregate_modules = {},
  ---User exclusion lists. Always appended to the built-in defaults (the
  ---defaults cover the AOSP stubs that must stay out of the classpath).
  exclude = {
    jars = {},
    paths = {},
    globs = {},
  },
  ---Hand-written source root additions (relative to the AOSP root, or
  ---absolute), merged on top of the module-based roots.
  source_roots = {},
  kotlin = {
    enabled = true, -- on by default; the channel falls through to stock
    -- fwcd resolution outside an AOSP tree
  },
  cpp = {
    enabled = true,
  },
  log_level = "info",
}

local function deep_copy(v)
  if type(v) ~= "table" then
    return v
  end
  local out = {}
  for k, val in pairs(v) do
    out[k] = deep_copy(val)
  end
  return out
end

local function is_list(t)
  local n = #t
  if n == 0 then
    return false
  end
  for k in pairs(t) do
    if type(k) ~= "number" then
      return false
    end
  end
  return true
end

---Merge user opts over the defaults (lists replace, maps merge — matches
---how LazyVim users expect plugin opts to behave).
function M.merge(opts)
  local function merge_into(base, over)
    for k, v in pairs(over or {}) do
      if type(v) == "table" and type(base[k]) == "table" and not is_list(v) then
        merge_into(base[k], v)
      else
        base[k] = deep_copy(v)
      end
    end
    return base
  end
  return merge_into(deep_copy(M.defaults), opts or {})
end

---User-only exclusion lists. The built-in defaults are for the soong scan
---(where a full list is available and dropping redundant stubs is safe);
---they MUST NOT be replayed at the jar-plan exit, where a "stub"-named jar
---can be the closure's only provider of a generated class. Only entries the
---user wrote are eligible for that second pass.
function M.user_exclusions(cfg)
  local user = cfg and cfg.exclude or {}
  return {
    jars = user.jars or {},
    paths = user.paths or {},
    globs = user.globs or {},
  }
end

function M.has_user_exclusions(ex)
  return #(ex.jars or {}) > 0 or #(ex.paths or {}) > 0 or #(ex.globs or {}) > 0
end

---Normalize `cfg.aggregate_modules` into a deterministic list of
---`{ abs = <canonical dir>, checkout = <canonical checkout|nil> }`.
---
---`canon` is injectable so this stays plain-Lua testable: either a
---`function(path) -> canonical absolute path|nil` (nil = does not exist) or a
---table `{ canon = fn, is_dir = fn, warn = fn, seeds = {...} }`. Relative
---entries are resolved against `cfg.android_root` (or the auto-detected root
---carried in `cfg._auto_root`). Whenever no ABSOLUTE `android_root` pins that
---base — including aggregate-only configs — `seeds` (document, cwd, checkout,
---coarse root) let `pathutil.match_fragment` name the directory instead, so
---neither the anchor nor the aggregate entries need a machine-specific
---absolute path. An entry whose `checkout` cannot be resolved is dropped.
---
---Duplicates are collapsed by their canonical directory. The result is sorted
---by path length DESCENDING (longest / most specific first), ties keeping
---configuration order. Invalid or nonexistent entries are dropped after ONE
---aggregate warning instead of one warning per entry.
---@param cfg table|nil merged config
---@param canon function|table|nil canonicalizer / io hooks
---@return table normalized entries
function M.normalize_aggregate_modules(cfg, canon)
  local canon_fn, is_dir, warn, seeds = nil, nil, nil, nil
  if type(canon) == "function" then
    canon_fn = canon
  elseif type(canon) == "table" then
    canon_fn = canon.canon or canon.realpath
    is_dir = canon.is_dir
    warn = canon.warn
    seeds = canon.seeds
  end
  cfg = cfg or {}
  local entries = cfg.aggregate_modules
  local out = {}
  if type(entries) ~= "table" then
    return out
  end
  local explicit = type(cfg.android_root) == "string"
      and cfg.android_root ~= ""
      and pathutil.normalize(cfg.android_root)
    or nil
  -- An absolute anchor is the ordinary base; a FRAGMENT anchor is not a path
  -- to join against, so the entries must be found through `seeds` instead.
  local fragment_base = explicit ~= nil and not pathutil.is_absolute(explicit)
  local base = "/"
  if explicit ~= nil and not fragment_base then
    base = explicit
  elseif fragment_base then
    base = "/"
  elseif type(cfg._auto_root) == "string" and cfg._auto_root ~= "" then
    base = pathutil.normalize(cfg._auto_root)
  end

  ---Resolve one configured path to a canonical absolute directory. A
  ---relative entry is a path FRAGMENT: seeds (document / cwd / checkout /
  ---coarse root) are consulted first whenever no absolute anchor pins the
  ---base. Previously only a fragment-style `android_root` did that, so an
  ---aggregate-only config resolved "/vendor/bundle" and got dropped. An
  ---absolute `android_root` keeps its original base-joining precedence.
  local function canonical(p)
    local abs = nil
    if not pathutil.is_absolute(p) and (explicit == nil or fragment_base) then
      abs = pathutil.match_fragment(p, seeds, { is_dir = is_dir })
    end
    if abs == nil then
      abs = pathutil.resolve(base, p)
    end
    if abs == nil then
      return nil
    end
    if canon_fn ~= nil then
      local ok, resolved = pcall(canon_fn, abs)
      if not ok or type(resolved) ~= "string" or resolved == "" then
        return nil
      end
      abs = pathutil.normalize(resolved)
    end
    if not pathutil.is_absolute(abs) then
      return nil
    end
    if type(is_dir) == "function" then
      local ok, yes = pcall(is_dir, abs)
      if not ok or yes ~= true then
        return nil
      end
    end
    return abs
  end

  local seen, bad, first_bad = {}, 0, nil
  for order, entry in ipairs(entries) do
    local raw, raw_checkout = nil, nil
    if type(entry) == "string" then
      raw = entry
    elseif type(entry) == "table" then
      raw, raw_checkout = entry.path, entry.checkout
    end
    local abs = type(raw) == "string" and raw ~= "" and canonical(raw) or nil
    local checkout = nil
    if abs ~= nil and raw_checkout ~= nil then
      checkout = type(raw_checkout) == "string" and raw_checkout ~= "" and canonical(raw_checkout)
        or nil
      if checkout == nil then
        abs = nil
      end
    end
    if abs == nil then
      bad = bad + 1
      first_bad = first_bad or tostring(raw)
    elseif not seen[abs] then
      seen[abs] = true
      out[#out + 1] = { abs = abs, checkout = checkout, _order = order }
    end
  end

  if bad > 0 then
    local msg = string.format(
      "[aosp-nav] aggregate_modules: %d invalid or missing entr%s dropped (first: %s)",
      bad,
      bad == 1 and "y" or "ies",
      tostring(first_bad)
    )
    if type(warn) == "function" then
      pcall(warn, msg)
    else
      pcall(function()
        local ok, log = pcall(require, "aosp-nav.log")
        if ok and type(log.warn) == "function" then
          log.warn(msg)
        end
      end)
    end
  end

  table.sort(out, function(a, b)
    if #a.abs ~= #b.abs then
      return #a.abs > #b.abs
    end
    return a._order < b._order
  end)
  for _, e in ipairs(out) do
    e._order = nil
  end
  return out
end

---Effective exclusion lists: built-in defaults + user entries (dedup).
---There is no "replace" mode: the defaults cover stubs that must stay out
---of the classpath, and a user disabling them silently breaks navigation.
function M.effective_exclusions(cfg, defaults)
  defaults = defaults or defaults_mod.defaults
  local d = {
    jars = defaults.excludeJars,
    paths = defaults.excludePaths,
    globs = defaults.excludeGlobs,
  }
  local user_cfg = cfg.exclude or {}
  local user = {
    jars = user_cfg.jars or {},
    paths = user_cfg.paths or {},
    globs = user_cfg.globs or {},
  }
  local function merged(defs, over)
    local user_set = {}
    local out = {}
    local seen = {}
    local function add(v)
      if not seen[v] then
        seen[v] = true
        out[#out + 1] = v
      end
    end
    for _, v in ipairs(over) do
      user_set[v] = true
    end
    for _, v in ipairs(defs) do
      if not user_set[v] then
        add(v)
      end
    end
    for _, v in ipairs(over) do
      add(v) -- dedupe repeated user entries
    end
    return out
  end
  return {
    jars = merged(d.jars, user.jars),
    paths = merged(d.paths, user.paths),
    globs = merged(d.globs, user.globs),
  }
end

return M
