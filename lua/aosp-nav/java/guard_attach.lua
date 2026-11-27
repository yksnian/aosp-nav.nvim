-- java/guard_attach.lua: keep .project exclusions ahead of jdt.ls initialize
-- without blocking the UI.
--
-- `java.import.exclusions` is start-only: jdt.ls reads it during initialize
-- and never again. The old code wrote it inside the jdt.ls `root_dir` hook —
-- the last synchronous point before the client starts — which meant a cold
-- AOSP window synchronously walked the whole tree there (observed: 82 s of
-- frozen UI). This module moves that work off the main thread: a warm scope
-- needs no work at all, and a cold scope delays `start_or_attach` until an
-- async scan has written the exclusions. Startup prewarm makes the delay the
-- exception rather than the rule. Non-AOSP projects are passed straight
-- through: one cheap root check, no fork, no scan, no state.

local pathutil = require("aosp-nav.util.path")

local unpack = unpack or table.unpack

local M = {}

local pending = {} -- folder -> { config, extra, base, deps }
local installed = false

local function contains(list, value)
  for _, v in ipairs(list or {}) do
    if v == value then
      return true
    end
  end
  return false
end

---Put the stored patterns into every table jdt.ls may read at initialize.
---Both `config.init_options.settings` and `config.jdtls.init_options.settings`
---are filled because LazyVim's extend_or_override can leave either shape.
function M.inject(config, patterns)
  if type(config) ~= "table" or type(patterns) ~= "table" or #patterns == 0 then
    return
  end
  local function add(java)
    if type(java) ~= "table" then
      return
    end
    java.import = java.import or {}
    java.import.exclusions = java.import.exclusions or {}
    for _, p in ipairs(patterns) do
      if not contains(java.import.exclusions, p) then
        java.import.exclusions[#java.import.exclusions + 1] = p
      end
    end
  end
  config.settings = config.settings or {}
  config.settings.java = config.settings.java or {}
  add(config.settings.java)

  config.init_options = config.init_options or {}
  config.init_options.settings = config.init_options.settings or {}
  config.init_options.settings.java = config.init_options.settings.java or {}
  add(config.init_options.settings.java)

  if type(config.jdtls) == "table" and type(config.jdtls.init_options) == "table" then
    config.jdtls.init_options.settings = config.jdtls.init_options.settings
      or config.init_options.settings
    config.jdtls.init_options.settings.java = config.jdtls.init_options.settings.java or {}
    add(config.jdtls.init_options.settings.java)
  end
end

---Wrap nvim-jdtls's start_or_attach. `deps` supplies:
---  is_aosp(folder) -> bool, warm(folder) -> cold, patterns,
---  ensure_async(folder, cb), log(msg)
function M.wrap(base, deps)
  if type(base) ~= "function" then
    return base
  end
  return function(config, ...)
    if deps == nil or type(config) ~= "table" then
      return base(config, ...)
    end
    local folder = config.root_dir
    if type(folder) ~= "string" or folder == "" then
      return base(config, ...)
    end
    local ok, aosp = pcall(deps.is_aosp, folder)
    if not ok or not aosp then
      -- Standalone Java project: zero plugin work, zero forked processes.
      return base(config, ...)
    end
    folder = pathutil.normalize(folder)
    local cold, patterns = deps.warm(folder)
    if not cold then
      M.inject(config, patterns)
      return base(config, ...)
    end

    -- Cold scope: coalesce every FileType event for this folder into one
    -- scan and one start. The most recent config wins (it is the buffer the
    -- user is actually looking at when the scan completes).
    local extra = { n = select("#", ...), ... }
    local entry = pending[folder]
    if entry then
      entry.config = config
      entry.extra = extra
      return nil
    end
    entry = { config = config, extra = extra, base = base, deps = deps }
    pending[folder] = entry
    deps.ensure_async(folder, function(found, pats)
      local e = pending[folder]
      pending[folder] = nil
      if e == nil then
        return
      end
      if found then
        M.inject(e.config, pats)
      end
      local args = e.extra or { n = 0 }
      e.base(e.config, unpack(args, 1, args.n))
    end)
    return nil
  end
end

---Patch require("jdtls").start_or_attach in place, once. Callers use the
---module function (`require("jdtls").start_or_attach(config)`), so patching
---the module is enough; no user config change is needed.
function M.install(deps)
  if installed then
    return true
  end
  local ok, jdtls = pcall(require, "jdtls")
  if not ok or type(jdtls) ~= "table" or type(jdtls.start_or_attach) ~= "function" then
    return false
  end
  if jdtls._aosp_nav_guard_attach then
    installed = true
    return true
  end
  jdtls.start_or_attach = M.wrap(jdtls.start_or_attach, deps)
  jdtls._aosp_nav_guard_attach = true
  installed = true
  return true
end

---Warm the process-level soong build index in an idle tick. Decoding the
---~60 MB module_bp_java_deps.json costs ~600 ms on a fresh process; without
---this, the FIRST java buffer pays it synchronously inside jdtls_settings.
---`deps` supplies is_aosp(root), schedule(fn) and warm_index(root, log).
---Non-AOSP cwds do no work; a missing index is a no-op inside warm_index.
function M.prewarm_index(root, deps)
  if deps == nil or type(root) ~= "string" or root == "" then
    return false
  end
  local ok, aosp = pcall(deps.is_aosp, root)
  if not ok or not aosp then
    return false
  end
  deps.schedule(function()
    pcall(deps.warm_index, root, deps.log)
  end)
  return true
end

---Scan the current AOSP scope at startup, before any Java file is opened.
---Warm scopes and non-AOSP cwds return immediately; a cold AOSP scope forks
---one `rg` process in the background and writes the cache when it finishes.
function M.prewarm(folder, deps)
  if deps == nil or type(folder) ~= "string" or folder == "" then
    return false
  end
  local ok, aosp = pcall(deps.is_aosp, folder)
  if not ok or not aosp then
    return false
  end
  local cold = deps.warm(folder)
  if not cold then
    return false
  end
  deps.ensure_async(folder, function(found, patterns, scanned)
    if found and scanned and type(deps.log) == "function" then
      deps.log(
        string.format(
          "[aosp-nav] eclipse guard: prewarmed %d exclusion pattern(s) for %s",
          #patterns,
          folder
        )
      )
    end
  end)
  return true
end

-- test hooks ---------------------------------------------------------------
function M._reset()
  pending = {}
  installed = false
end

function M._pending_count()
  local n = 0
  for _ in pairs(pending) do
    n = n + 1
  end
  return n
end

return M
