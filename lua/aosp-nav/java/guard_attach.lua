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

---The buffer that triggered the current start_or_attach call, captured
---SYNCHRONOUSLY. A deferred start must not fall back to nvim-jdtls' own
---`vim.api.nvim_get_current_buf()` at the later instant: the async scan can
---take tens of seconds, during which the user opens/switches buffers. When
---that happens nvim-jdtls attaches the client to the wrong (or a special)
---buffer, leaving the file the user is editing with NO client at all — gd
---then reports "not supported by any server activated for this buffer"
---even though the classpath was delivered correctly. Pure-Lua safe: the
---unit suite has no vim global.
---@return number|nil
local function current_buffer()
  if vim == nil or vim.api == nil or type(vim.api.nvim_get_current_buf) ~= "function" then
    return nil
  end
  local ok, buf = pcall(vim.api.nvim_get_current_buf)
  if ok and type(buf) == "number" then
    return buf
  end
  return nil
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
---Optional start-settings gate (cold window scope):
---  settings_pending(folder) -> bool, when_settings_ready(folder, cb),
---  apply_settings(config), defer(fn, ms), settings_timeout_ms
---The gate keeps the derived java settings (sourcePaths / classpath) in the
---initialize payload without deriving them synchronously on the first Java
---buffer: jdt.ls is started only after the async scan has written them.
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
    -- Capture the originating buffer BEFORE any defer. See current_buffer().
    local bufnr = current_buffer()
    local ok, aosp = pcall(deps.is_aosp, folder)
    if not ok or not aosp then
      -- Standalone Java project: zero plugin work, zero forked processes.
      return base(config, ...)
    end
    folder = pathutil.normalize(folder)
    local cold, patterns = deps.warm(folder)
    local settings_pending = false
    if type(deps.settings_pending) == "function" then
      local okp, p = pcall(deps.settings_pending, folder)
      settings_pending = okp and p == true
    end

    -- Layer the ready derived fragment onto EVERY settings shape immediately
    -- before initialize. `jdtls_opts` bakes a START-ONLY fragment into the
    -- config at plugin-load time (LazyVim caches opts.settings.java); that
    -- fragment has no referencedLibraries and, for an aggregate scope, no
    -- sourcePaths either (start_only_settings skips the java-roots BFS).
    -- Re-reading the fragment here — as late as possible — is the only point
    -- that also heals a jdt.ls client that starts AFTER the scan already
    -- wrote the fragment: on that path settings_pending is false so the old
    -- code called base()/start_now() without ever applying the full fragment,
    -- leaving the client with stale start-only settings and no live push.
    -- apply_settings is a no-op while the fragment is still nil, so calling
    -- it on every start cannot hurt a genuinely cold scope.
    local function apply_ready(config)
      if type(deps.apply_settings) == "function" then
        pcall(deps.apply_settings, config)
      end
    end

    -- The pending entry stays until the ACTUAL start, so FileType events
    -- arriving while we wait for the derived settings still coalesce.
    local function start_now(e)
      if pending[folder] ~= e then
        return
      end
      pending[folder] = nil
      apply_ready(e.config)
      local args = e.extra or { n = 0 }
      local n = args.n or 0
      if e.bufnr ~= nil then
        -- nvim-jdtls.start_or_attach(config, opts, start_opts) forwards
        -- start_opts.bufnr to vim.lsp.start. Pinning it here keeps the client
        -- attached to the file that triggered FileType, even when the start
        -- was deferred past a buffer switch. An explicit caller start_opts
        -- with a bufnr always wins; otherwise copy it so a caller-owned table
        -- is never mutated.
        local start_opts = n >= 2 and type(args[2]) == "table" and args[2] or {}
        if type(start_opts.bufnr) ~= "number" then
          local copy = {}
          for k, v in pairs(start_opts) do
            copy[k] = v
          end
          copy.bufnr = e.bufnr
          start_opts = copy
        end
        args[2] = start_opts
        n = n < 2 and 2 or n
      end
      e.base(e.config, unpack(args, 1, n))
    end

    local function launch(e)
      if not settings_pending or type(deps.when_settings_ready) ~= "function" then
        return start_now(e)
      end
      local done = false
      local function go()
        if done then
          return
        end
        done = true
        -- start_now layers the derived fragment onto every settings shape
        -- right before initialize; the live push is only a fallback from
        -- here on.
        start_now(e)
      end
      -- A failed / never-started scan must not hold jdt.ls forever: start
      -- with the start-only fragment and let the live push heal the project.
      if type(deps.defer) == "function" then
        pcall(deps.defer, go, deps.settings_timeout_ms or 4000)
      end
      pcall(deps.when_settings_ready, folder, go)
    end

    if not cold and not settings_pending then
      M.inject(config, patterns)
      apply_ready(config)
      return base(config, ...)
    end

    -- Cold scope (guard exclusions and/or derived settings): coalesce every
    -- FileType event for this folder into one scan and one start. The most
    -- recent config wins (it is the buffer the user is actually looking at
    -- when the scan completes).
    local extra = { n = select("#", ...), ... }
    local entry = pending[folder]
    if entry then
      -- Most recent config wins (it is the buffer the user is looking at
      -- when the scan completes); its buffer must win too, or start_now
      -- would attach the client to a stale buffer.
      entry.config = config
      entry.extra = extra
      entry.bufnr = bufnr
      return nil
    end
    entry = { config = config, extra = extra, base = base, deps = deps, bufnr = bufnr }
    pending[folder] = entry
    local function finish(found, pats)
      local e = pending[folder]
      if e == nil then
        return
      end
      -- Warm guard scopes already carry their stored patterns; inject them
      -- even when we are here only for the pending settings fragment.
      if found or not cold then
        M.inject(e.config, pats or patterns)
      end
      launch(e)
    end
    if cold then
      deps.ensure_async(folder, finish)
    else
      finish(false, nil)
    end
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
