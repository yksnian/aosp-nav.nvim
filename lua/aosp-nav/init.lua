-- init.lua: plugin entry point + LazyVim integration.
--
-- Setup wires everything and stays lazy: nothing happens until a Java /
-- Kotlin / C/C++ file under an AOSP checkout is opened. The module also
-- exports the hooks the bundled LazyVim spec uses:
--
--   require("aosp-nav").jdtls_opts(opts)     -- nvim-jdtls opts hook
--   require("aosp-nav").clangd_on_new_config -- lspconfig hook
--
-- The recommended LazyVim spec (README) adds this plugin together with
-- thin specs for nvim-jdtls / nvim-lspconfig / none-ls so the hooks apply
-- without any manual wiring; specs() is only a helper for setups where this
-- module is already loadable at spec-assembly time.

local pathutil = require("aosp-nav.util.path")
local config_mod = require("aosp-nav.config")
local log = require("aosp-nav.log")
local state = require("aosp-nav.state")
local session = require("aosp-nav.session")
local status = require("aosp-nav.status")
local commands = require("aosp-nav.commands")
local ar = require("aosp-nav.android_root")
local fs = require("aosp-nav.infra.fs")
local async = require("aosp-nav.infra.async")
local client_gate = require("aosp-nav.java.client_gate")
local jdtls_channel = require("aosp-nav.java.jdtls_channel")
local checkout_mod = require("aosp-nav.java.checkout")
local module_root_mod = require("aosp-nav.java.module_root")
local agg_roots = require("aosp-nav.java.aggregate_roots")
local guard_attach = require("aosp-nav.java.guard_attach")
local jdt_uri = require("aosp-nav.java.jdt_uri")
local jvm_lifecycle = require("aosp-nav.java.jvm_lifecycle")
local hash = require("aosp-nav.infra.hash")

local M = {}

-- wrapped project_name fn -> original fn (weak keys: no leak across setups)
local project_name_bases = setmetatable({}, { __mode = "k" })

M.VERSION = session.VERSION

local C = {
  opts = nil,
  store = nil,
  augroup = nil,
  setup_done = false,
}

local function data_dir()
  local base = vim.fn.stdpath("data")
  return pathutil.join(base, "aosp-nav")
end

-- Rebuildable state (jar cache, guard cache, per-checkout state, clangd CDB,
-- ktlsp storage) belongs in cache, not data. The downloaded ktlsp binary
-- stays in data/ and is addressed by kotlin/channel.lua via `deps.data_dir`.
local function cache_dir()
  local base = vim.fn.stdpath("cache")
  return pathutil.join(base, "aosp-nav")
end

local function log_file()
  local ok, base = pcall(vim.fn.stdpath, "log")
  if not ok then
    base = vim.fn.stdpath("cache")
  end
  return pathutil.join(base, "aosp-nav.log")
end

local function notify(msg, buttons, on_choice)
  if buttons ~= nil and on_choice ~= nil then
    -- choice prompt
    if vim and vim.ui and vim.ui.select then
      vim.ui.select(buttons, { prompt = msg }, function(choice)
        if choice then
          on_choice(choice)
        end
      end)
    end
    return
  end
  if vim and vim.notify then
    vim.notify(msg, buttons or vim.log.levels.INFO, { title = "aosp-nav" })
  end
end

local function workspace_folders()
  local out = {}
  if not vim then
    return out
  end
  -- vim.uv.cwd() is callable from any event context (vim.fn.getcwd raises
  -- E5560 inside luv callbacks); fall back for very old cores / shims.
  local cwd = nil
  local uv = vim.uv or vim.loop
  if uv and uv.cwd then
    local ok, c = pcall(uv.cwd)
    if ok then
      cwd = c
    end
  end
  if (cwd == nil or cwd == "") and vim.fn and vim.fn.getcwd then
    cwd = vim.fn.getcwd()
  end
  if cwd and cwd ~= "" then
    out[#out + 1] = cwd
  end
  return out
end

-- The most recent AOSP java/kotlin file seen by a trigger event. Command
-- contexts (:AospRescan from a floating window, diagnostics on a scratch
-- buffer) have no useful current buffer, so the effective scope falls back
-- to this instead of silently degrading to a root window.
local last_aosp_file = nil

-- Defined below with the ownership evidence (link scan, aggregates). The
-- forward declaration lets current_aosp_file reuse that single source of
-- truth without re-implementing a weaker path-prefix check.
local root_context

-- Claim memo. Session startup asks for the active file several times with
-- the same (root, buffer); resolving ownership is deliberately thorough
-- (realpath + anchor + .git walk), so repeat questions reuse the answer.
-- A distinct sentinel stores NEGATIVE answers too: an unrelated external
-- file must not be re-resolved on every call.
local current_file_claims = {}
local NIL_CLAIM = {}

local function claim_key(root, name)
  local r = type(root) == "string" and pathutil.normalize(root) or "<nil>"
  local n = type(name) == "string" and name or "<nil>"
  return r .. "\0" .. n
end

---The best AOSP file for scope decisions: the current buffer when it is
---owned by `root`, else the last one a trigger saw. Ownership is the same
---predicate root_context uses, so a vendor file reached through a checkout
---symlink is claimed even after nvim canonicalizes its buffer name, while an
---unrelated external Java project stays unclaimed under an explicit root.
local function current_aosp_file(root)
  local function claim(name)
    if type(name) ~= "string" or name == "" then
      return nil
    end
    if root == nil then
      return name
    end
    local key = claim_key(root, name)
    local cached = current_file_claims[key]
    if cached ~= nil then
      if cached == NIL_CLAIM then
        return nil
      end
      return cached
    end
    -- Go through the exported hook so tests can count resolutions without
    -- changing production semantics.
    local ok, ctx = pcall(M._root_context, name)
    local result = nil
    if
      ok
      and type(ctx) == "table"
      and ctx.checkout ~= nil
      and pathutil.normalize(ctx.checkout) == pathutil.normalize(root)
    then
      result = name
    end
    current_file_claims[key] = result == nil and NIL_CLAIM or result
    return result
  end
  local ok, name = pcall(vim.api.nvim_buf_get_name, 0)
  if ok then
    local claimed = claim(name)
    if claimed ~= nil then
      return claimed
    end
  end
  return claim(last_aosp_file)
end

---Canonicalize an explicit android_root. detect_aosp_root() already returns
---realpath() output (set_canon in setup), so a symlinked android_root that
---stayed lexical produced two keys for one checkout: session/cache under the
---link, jdt.ls root under the real path, and no gd/sourcePath match.
function M._canonical_root(p)
  if p == nil or p == "" then
    return p
  end
  local ok, real = pcall(fs.realpath, p)
  if ok and type(real) == "string" and real ~= "" then
    return real
  end
  return pathutil.normalize(p)
end

local canonical_root_cache = {} -- raw string -> canonical string (per process)
local function cfg_root(p)
  local cached = canonical_root_cache[p]
  if cached == nil then
    cached = M._canonical_root(p)
    canonical_root_cache[p] = cached
  end
  return cached
end

local function get_cfg()
  -- refresh the transient fields callers mutate through the config table
  local cfg = C.opts
  if cfg == nil then
    cfg = config_mod.merge({})
  end
  if cfg.android_root then
    cfg.android_root = cfg_root(cfg.android_root)
  end
  -- These are transient, NOT a one-time cache: the first call can happen
  -- before an AOSP file is active (workspace_folders() is then empty), while
  -- the guard writes its patterns later. Caching that empty snapshot meant
  -- jdt.ls started with no .project exclusions, imported EasterEgg/app as
  -- real Eclipse projects and suppressed the invisible project — jars and
  -- sourcePaths were then ignored and gd returned nothing.
  if C.store then
    local g = C.store:global_load()
    local guard = require("aosp-nav.java.eclipse_guard")
    cfg._guard_exclusions = guard.own_exclusions(C.store, workspace_folders(), g)
    -- The guard stores its patterns by EFFECTIVE scope (e.g. frameworks/base),
    -- while workspace_folders() is the raw cwd (core/java when nvim starts
    -- deep in a git project). Matching those keys missed every pattern.
    -- Patterns are absolute and harmless outside their tree, so merge all
    -- stored scopes instead of guessing which one this session is in.
    local gg = g.guard_exclusions or {}
    -- Set membership, not a linear vim.tbl_contains per pattern: a root
    -- window can carry hundreds of exclusions and get_cfg() runs on every
    -- FileType / BufEnter / jdtls opts hook.
    local seen = {}
    for _, pat in ipairs(cfg._guard_exclusions) do
      seen[pat] = true
    end
    for _, pats in pairs(gg) do
      for _, pat in ipairs(pats) do
        if not seen[pat] then
          seen[pat] = true
          cfg._guard_exclusions[#cfg._guard_exclusions + 1] = pat
        end
      end
    end
  end
  return cfg
end

---Runtime root context. `checkout` is the build/index/cache anchor;
---`module_root` is the jdt.ls workspace-folder anchor. They are derived
---together so no caller can accidentally mix the two keys.
local aggregates_by_checkout = {}

---Normalized aggregate_modules entries for one checkout, cached per process.
---Seeds include the document, cwd, checkout and the coarse `.repo` ancestor so
---relative (fragment) configuration works without a machine-specific prefix.
---@param checkout string canonical checkout
---@param real string|nil canonical document path
---@param cwd string|nil workspace cwd
---@return table list of { abs = string, checkout = string|nil }
local function ensure_aggregates(checkout, real, cwd)
  if checkout == nil or checkout == "" then
    return {}
  end
  checkout = pathutil.normalize(checkout)
  local cached = aggregates_by_checkout[checkout]
  if cached ~= nil then
    return cached
  end
  local ok, coarse = pcall(ar.resolve_root, real or cwd, cwd, fs.is_dir, fs.is_file)
  if not ok then
    coarse = nil
  end
  local seeds = { real, cwd, checkout, coarse }
  local cfg = get_cfg() or {}
  local ok_entries, entries = pcall(config_mod.normalize_aggregate_modules, cfg, {
    canon = fs.realpath,
    is_dir = fs.is_dir,
    warn = log.warn,
    seeds = seeds,
  })
  local out = {}
  if ok_entries then
    for _, entry in ipairs(entries) do
      if entry.checkout == nil or entry.checkout == checkout then
        out[#out + 1] = entry
      end
    end
  end
  aggregates_by_checkout[checkout] = out
  return out
end

-- Checkout -> canonical targets of its SHALLOW symlinks. A vendor tree can be
-- linked into a checkout one or two levels down; nvim 0.12 canonicalizes the
-- buffer name on :edit, so the opened path alone cannot always prove that
-- relationship. This is only consulted after the cheap ownership checks fail,
-- never walks deeper than two levels, skips build/VC directories, and is
-- memoized per checkout: in-tree documents and ordinary external Java
-- projects never pay for it.
local linked_targets_by_checkout = {}

-- Aggregate entry -> its symlinks and their canonical targets. A module
-- directory inside an aggregate can point OUT of it; nvim 0.12 canonicalizes
-- the buffer name, so the only remaining proof of ownership is the link we
-- followed when the user opened the file. Bounded and memoized like the
-- checkout link scan.
local aggregate_links_by_entry = {}

local function aggregate_escape_forms(aggs, real, io_)
  if real == nil or type(aggs) ~= "table" or #aggs == 0 then
    return {}
  end
  local list_dir, is_symlink, is_dir = io_.list_dir, io_.is_symlink, io_.is_dir
  local realpath = io_.realpath
  if
    type(list_dir) ~= "function"
    or type(is_symlink) ~= "function"
    or type(realpath) ~= "function"
  then
    return {}
  end
  local out = {}
  for _, entry in ipairs(aggs) do
    local abs = pathutil.normalize(entry.abs or "")
    if abs ~= "" then
      local links = aggregate_links_by_entry[abs]
      if links == nil then
        links = {}
        local queue = { { dir = abs, depth = 0 } }
        local qi = 1
        while qi <= #queue do
          local job = queue[qi]
          qi = qi + 1
          for _, name in ipairs(list_dir(job.dir) or {}) do
            if name ~= ".git" and name ~= ".repo" and name ~= "out" and name ~= "node_modules" then
              local p = pathutil.join(job.dir, name)
              if is_symlink(p) then
                local ok, target = pcall(realpath, p)
                if ok and type(target) == "string" and target ~= "" then
                  links[#links + 1] =
                    { link = pathutil.normalize(p), target = pathutil.normalize(target) }
                end
              elseif job.depth < 5 and type(is_dir) == "function" and is_dir(p) then
                queue[#queue + 1] = { dir = p, depth = job.depth + 1 }
              end
            end
          end
        end
        aggregate_links_by_entry[abs] = links
      end
      for _, pair in ipairs(links) do
        if pathutil.is_within(pair.target, real) then
          out[#out + 1] = pathutil.normalize(pair.link .. real:sub(#pair.target + 1))
        end
      end
    end
  end
  return out
end

---@param checkout string canonical checkout
---@param io_ table injected filesystem facade
---@return string[] canonical symlink targets directly below the checkout
local function linked_targets(checkout, io_)
  local cached = linked_targets_by_checkout[checkout]
  if cached ~= nil then
    return cached
  end
  local out = {}
  local list_dir, is_dir = io_.list_dir, io_.is_dir
  local is_symlink, realpath = io_.is_symlink, io_.realpath
  if type(list_dir) == "function" and type(is_symlink) == "function" then
    local function scan(dir, depth)
      for _, name in ipairs(list_dir(dir) or {}) do
        if name ~= ".git" and name ~= ".repo" and name ~= "out" and name ~= "node_modules" then
          local p = pathutil.join(dir, name)
          if is_symlink(p) then
            if type(realpath) == "function" then
              local ok, target = pcall(realpath, p)
              if ok and type(target) == "string" and target ~= "" then
                out[#out + 1] = pathutil.normalize(target)
              end
            end
          elseif depth < 2 and type(is_dir) == "function" and is_dir(p) then
            scan(p, depth + 1)
          end
        end
      end
    end
    scan(checkout, 0)
  end
  linked_targets_by_checkout[checkout] = out
  return out
end

---Canonical link targets that contain `real`; these are the ownership
---anchors a document can use as its module root when it has no `.git` of its
---own. Reuses the memoized shallow scan, so no extra walking is done.
---@param checkout string|nil canonical checkout
---@param real string|nil canonical document path
---@param io_ table injected filesystem facade
---@return string[] most specific anchors first
local function owned_link_anchors(checkout, real, io_)
  if checkout == nil or real == nil then
    return {}
  end
  local out = {}
  for _, target in ipairs(linked_targets(checkout, io_)) do
    if pathutil.is_within(target, real) then
      out[#out + 1] = target
    end
  end
  table.sort(out, function(a, b)
    return #a > #b
  end)
  return out
end

local function buffer_buftype()
  if vim == nil or vim.api == nil or vim.api.nvim_buf_get_option == nil then
    return ""
  end
  local ok, bt = pcall(vim.api.nvim_buf_get_option, 0, "buftype")
  if ok and type(bt) == "string" then
    return bt
  end
  return ""
end

---Resolve both roots for one seed path. An out-of-tree document is owned by
---a checkout when either its canonical path or the path the user opened lies
---inside the checkout, or its canonical path lies inside an aggregate bound
---to it. The lexical (buffer) path matters for a vendor directory linked
---into the checkout: realpath points at the external tree, yet the file was
---opened inside the checkout and is therefore part of its source set. When
---nvim canonicalizes the buffer name on :edit, the same relationship is
---proved by a shallow symlink of the checkout whose target contains the
---document. An unrelated external Java project satisfies neither, so the
---explicit-android_root guard still rejects it.
---@param seed string|nil buffer name / path
---@return table { checkout, module_root, aggregates, real, cwd }
root_context = function(seed)
  local io_ = fs.io()
  local real = nil
  if type(seed) == "string" and seed ~= "" then
    local ok, canonical = pcall(io_.realpath, seed)
    if ok and type(canonical) == "string" and canonical ~= "" then
      real = pathutil.normalize(canonical)
    end
  end
  local cwd = workspace_folders()[1]
  local cfg = get_cfg() or {}
  local checkout = nil
  if real ~= nil then
    local ok, anchor = pcall(checkout_mod.resolve_anchor, real, cwd, cfg, io_, { warn = log.warn })
    if ok then
      checkout = anchor
    end
  end
  -- An aggregate document can live outside the checkout's canonical tree.
  -- The checkout is then named by the editor's cwd; ownership is still proven
  -- below by the aggregate entry or the opened path, never by cwd alone.
  if checkout == nil and cwd ~= nil and cwd ~= "" and cwd ~= real then
    local ok_cwd, canonical_cwd = pcall(io_.realpath, cwd)
    if ok_cwd and type(canonical_cwd) == "string" and canonical_cwd ~= "" then
      local ok_anchor, anchor = pcall(
        checkout_mod.resolve_anchor,
        pathutil.normalize(canonical_cwd),
        cwd,
        cfg,
        io_,
        { warn = log.warn }
      )
      if ok_anchor then
        checkout = anchor
      end
    end
  end
  local aggs = checkout ~= nil and ensure_aggregates(checkout, real, cwd) or {}
  local aggregate_forms = {}
  local seed_norm = type(seed) == "string" and seed ~= "" and pathutil.normalize(seed) or nil
  local owns, cheap_owns = false, false
  if checkout ~= nil then
    if
      (real ~= nil and pathutil.is_within(checkout, real))
      or (type(seed) == "string" and seed ~= "" and pathutil.is_within(checkout, seed))
    then
      owns, cheap_owns = true, true
    else
      for _, entry in ipairs(aggs) do
        -- A module directory inside an aggregate may be a symlink whose
        -- realpath escapes it. The path the user opened still lies inside the
        -- aggregate, so accept either coordinate here. Only aggregate entries
        -- get this relaxation; the ordinary checkout guard above stays strict.
        if
          (real ~= nil and pathutil.is_within(entry.abs, real))
          or (seed_norm ~= nil and pathutil.is_within(entry.abs, seed_norm))
        then
          owns, cheap_owns = true, true
          break
        end
      end
      if not owns then
        -- The opened path may itself be a checkout alias of the aggregate
        -- (e.g. checkout/vendor/bundle -> ../vendor/bundle). An ancestor's
        -- realpath still names the aggregate even when the module escapes it.
        for _, form in ipairs(module_root_mod.aggregate_seed_forms(seed, aggs, io_)) do
          for _, entry in ipairs(aggs) do
            if pathutil.is_within(entry.abs, form) then
              owns, cheap_owns = true, true
              break
            end
          end
          if owns then
            break
          end
        end
      end
      if not owns then
        -- nvim 0.12 may hand us the CANONICAL buffer name after a module link
        -- escaped the aggregate. Map the real path back through that link.
        aggregate_forms = aggregate_escape_forms(aggs, real, io_)
        for _, form in ipairs(aggregate_forms) do
          for _, entry in ipairs(aggs) do
            if pathutil.is_within(entry.abs, form) then
              owns, cheap_owns = true, true
              break
            end
          end
          if owns then
            break
          end
        end
      end
    end
  end
  -- Only an out-of-tree candidate pays for the shallow link scan. Its targets
  -- prove ownership AND become the module-root fallback when the external
  -- tree has no `.git` of its own. In-tree/aggregate documents keep the old
  -- zero-walk path.
  local anchors = {}
  if checkout ~= nil and not cheap_owns then
    anchors = owned_link_anchors(checkout, real, io_)
    if #anchors > 0 then
      owns = true
    end
  end
  if not owns then
    checkout = nil
    aggs = {}
    anchors = {}
  end
  local module_root = nil
  if checkout ~= nil then
    local ok, folder = pcall(module_root_mod.module_root_for, seed, {
      cfg = cfg,
      checkout = checkout,
      aggregates = aggs,
      seed = seed,
      aggregate_forms = aggregate_forms,
      anchors = anchors,
      io = io_,
      buftype = buffer_buftype(),
      cwd = cwd,
    })
    if ok then
      module_root = folder
    end
  end
  return {
    checkout = checkout,
    module_root = module_root,
    aggregates = aggs,
    real = real,
    cwd = cwd,
  }
end
M._root_context = root_context
-- Test/diagnostic hook: the same ownership predicate session uses when it
-- asks for the active AOSP source file.
M._current_file = current_aosp_file

---Checkout anchor for commands, caches and diagnostics. Falls back to the
---legacy detector only when the two-level resolver names no checkout.
local function checkout_for(seed)
  local ctx = root_context(seed)
  if ctx.checkout ~= nil then
    return ctx.checkout
  end
  local cwd = workspace_folders()[1]
  local ok, detected = pcall(ar.resolve_root, seed or cwd, cwd, fs.is_dir, fs.is_file)
  if ok then
    return detected
  end
  return nil
end

---Diagnostic/e2e hook: the jdt.ls root for a seed. There is deliberately no
---lift step: this is the module_root produced by module_root_for().
local function workspace_root_for(seed)
  return root_context(seed).module_root
end

---Effective session scope = module_root. Kept as a function because session
---deps call it with the checkout as the key; the answer never re-bases a jar
---or source root onto a shared ancestor.
local function effective_folder(root)
  local cwd = workspace_folders()[1]
  local seed = current_aosp_file(root) or cwd
  if seed == nil or seed == "" then
    return pathutil.normalize(root)
  end
  local ok_real, real = pcall(fs.realpath, seed)
  if not ok_real then
    real = nil
  end
  local io_ = fs.io()
  local aggs = ensure_aggregates(root, real, cwd)
  local ok, folder = pcall(module_root_mod.module_root_for, seed, {
    cfg = get_cfg() or {},
    checkout = root,
    aggregates = aggs,
    seed = seed,
    aggregate_forms = aggregate_escape_forms(aggs, real, io_),
    anchors = owned_link_anchors(root, real, io_),
    io = io_,
    cwd = cwd,
  })
  if ok and type(folder) == "string" and folder ~= "" then
    return pathutil.normalize(folder)
  end
  return pathutil.normalize(root)
end

-- test/diagnostic hook: clear the per-process root facts between cases.
function M._clear_pinned_folders()
  aggregates_by_checkout = {}
  linked_targets_by_checkout = {}
  aggregate_links_by_entry = {}
  current_file_claims = {}
  checkout_mod._reset_memo()
  agg_roots._reset_java_root_cache()
  last_aosp_file = nil
end

---AOSP checkout behind a jdt.ls client root. The client root is the
---module_root; its checkout is resolved through the same context as every
---other session-facing path.
local function aosp_root_for_client(folder)
  return checkout_for(folder)
end

---Default project name for a jdt.ls client root. Mirrors the suffix the
---wrapper below adds; jdt_uri uses it for ?=<project> reverse lookup until
---jdtls_opts installs the actual (possibly user-overridden) wrapper.
function M._project_name_of(folder)
  return jdt_uri._default_project_name(aosp_root_for_client(folder), folder)
end

---Layer the derived java settings onto every shape jdt.ls may read at
---initialize, WITHOUT dropping the start-only exclusions guard_attach.inject
---already put there (exclusions are a union, not an overwrite).
local function merge_java_settings(config, settings)
  if type(config) ~= "table" or type(settings) ~= "table" then
    return
  end
  local function merge(java)
    for k, v in pairs(settings) do
      if k ~= "import" then
        java[k] = v
      end
    end
    if type(settings.import) ~= "table" then
      return
    end
    java.import = java.import or {}
    for k, v in pairs(settings.import) do
      if k ~= "exclusions" then
        java.import[k] = v
      end
    end
    local exclusions = java.import.exclusions or {}
    for _, p in ipairs(settings.import.exclusions or {}) do
      if not vim.tbl_contains(exclusions, p) then
        exclusions[#exclusions + 1] = p
      end
    end
    java.import.exclusions = exclusions
  end
  config.settings = config.settings or {}
  config.settings.java = config.settings.java or {}
  merge(config.settings.java)
  config.init_options = config.init_options or {}
  config.init_options.settings = config.init_options.settings or {}
  config.init_options.settings.java = config.init_options.settings.java or {}
  merge(config.init_options.settings.java)
  if type(config.jdtls) == "table" then
    config.jdtls.init_options = config.jdtls.init_options or {}
    config.jdtls.init_options.settings = config.jdtls.init_options.settings
      or config.init_options.settings
    config.jdtls.init_options.settings.java = config.jdtls.init_options.settings.java or {}
    merge(config.jdtls.init_options.settings.java)
  end
end

local function guard_attach_deps()
  local function safe_log(msg)
    pcall(log.info, tostring(msg))
  end
  return {
    is_aosp = function(folder)
      local ok, root = pcall(ar.detect_aosp_root, folder, fs.is_dir, fs.is_file)
      return ok and root ~= nil
    end,
    warm = function(folder)
      local ctx = root_context(folder)
      local ws = ctx.module_root or folder
      return require("aosp-nav.java.eclipse_guard").warm_exclusions(C.store, ws)
    end,
    ensure_async = function(folder, cb)
      local ctx = root_context(folder)
      local ws = ctx.module_root or folder
      require("aosp-nav.java.eclipse_guard").ensure_exclusions_async(C.store, ws, cb, {
        log = safe_log,
      })
    end,
    warm_index = function(folder, logger)
      local io_ = fs.io()
      local checkout = root_context(folder).checkout or folder
      require("aosp-nav.jar.module_index").load_index(
        checkout,
        logger,
        io_.read_file,
        io_.decode,
        io_.stat
      )
    end,
    schedule = vim.schedule,
    log = safe_log,
    -- Start-settings gate: a scope whose full fragment is not derived yet
    -- must not initialize jdt.ls with the start-only fragment. Wait for the
    -- async scan (which writes the fragment), then layer it onto the config.
    -- This keeps sourcePaths at project creation without doing the ~2 s
    -- derivation on the first Java buffer's open path.
    settings_pending = function(folder)
      local ctx = root_context(folder)
      return ctx.checkout ~= nil
        and ctx.module_root ~= nil
        and session.ready_settings(ctx.checkout, ctx.module_root) == nil
    end,
    when_settings_ready = function(folder, cb)
      local ctx = root_context(folder)
      if ctx.checkout == nil or ctx.module_root == nil then
        cb()
        return
      end
      -- Idempotent with the FileType autocmd; guarantees there IS a scan to
      -- wait for, so wait_for never fires before the fragment is written.
      pcall(session.run_for, ctx.checkout, ctx.module_root)
      session.wait_for(ctx.module_root, cb)
    end,
    apply_settings = function(config)
      local ctx = root_context(config and config.root_dir)
      if ctx.checkout == nil or ctx.module_root == nil then
        return
      end
      local settings = session.ready_settings(ctx.checkout, ctx.module_root)
      if type(settings) == "table" then
        merge_java_settings(config, settings)
      end
    end,
    defer = vim.defer_fn,
    settings_timeout_ms = 4000,
  }
end

-- ------------------------------------------------------------ setup ----

function M.setup(opts)
  if C.setup_done then
    return
  end
  C.setup_done = true
  C.opts = config_mod.merge(opts)
  ar.set_canon(fs.realpath) -- one tree reached via a symlink = one root

  vim.fn.mkdir(data_dir(), "p")
  vim.fn.mkdir(cache_dir(), "p")
  -- One-time move of the legacy single-dir cache into the split layout.
  -- Runs before Store is created so all subsequent reads see the new paths.
  local migrated = 0
  pcall(function()
    local moved = state.migrate_legacy(data_dir(), cache_dir())
    migrated = moved and #moved or 0
  end)
  C.store = state.Store.new(cache_dir())
  -- Share built_subtrees enumeration across Neovim processes; enabled only for
  -- real fs.io() so injected fake IO in specs stays pure and isolated.
  ar.set_disk_cache({
    enabled_for = function(io_)
      return io_ ~= nil and io_.stat == fs.stat
    end,
    load = function(root, depth)
      return C.store:read_built_subtrees(root, depth)
    end,
    save = function(root, depth, entry)
      return C.store:write_built_subtrees(root, depth, entry)
    end,
    clear = function()
      return C.store:clear_built_subtrees()
    end,
  })
  -- First-run fast path: one `find` locates candidate out/ dirs instead of
  -- thousands of Lua list_dir calls. Candidates are still verified by
  -- android_root.is_built() using the injected IO; failure falls back to walk.
  if type(vim.system) == "function" then
    ar.set_built_probe(function(root, max_depth)
      local ok, result = pcall(function()
        -- walk(root,0) with max_depth=N checks candidate children at relative
        -- levels 1..N+1, so their out/ dirs are at levels 2..N+2: -maxdepth
        -- N+2 covers every candidate. Prune huge source/output trees that
        -- never host an independent built checkout; every candidate is still
        -- validated by is_built() on the Lua side.
        local depth = (max_depth or 3) + 2
        return vim
          .system({
            "find",
            pathutil.normalize(root),
            "-maxdepth",
            tostring(depth),
            "(",
            "-type",
            "d",
            "(",
            "-name",
            "external",
            "-o",
            "-name",
            "prebuilts",
            "-o",
            "-name",
            ".git",
            "-o",
            "-name",
            ".repo",
            "-o",
            "-name",
            "node_modules",
            "-o",
            "-name",
            "out_*",
            "-o",
            "-name",
            "out-*",
            ")",
            "-prune",
            ")",
            "-o",
            "(",
            "-type",
            "d",
            "-name",
            "out",
            "-prune",
            "-print",
            ")",
          }, { text = true })
          :wait(10000)
      end)
      if
        not ok
        or type(result) ~= "table"
        or result.code ~= 0
        or type(result.stdout) ~= "string"
      then
        return nil
      end
      local candidates = {}
      for line in result.stdout:gmatch("[^\r\n]+") do
        local parent = pathutil.parent(line)
        if parent ~= nil and parent ~= "" then
          candidates[#candidates + 1] = parent
        end
      end
      return candidates
    end)
  end
  log.init(log_file(), C.opts.log_level)
  if migrated > 0 then
    log.info("[aosp-nav] migrated " .. migrated .. " cache entries to stdpath('cache')")
  end

  local deps = {
    cfg = get_cfg,
    store = C.store,
    data_dir = data_dir,
    cache_dir = cache_dir,
    log = function(...)
      return log.info(...)
    end,
    notify = notify,
    status = status,
    workspace_folders = workspace_folders,
    checkout_for = checkout_for,
    root_for = checkout_for,
    module_root_for = function(seed)
      return root_context(seed).module_root
    end,
    aggregates_for = function(checkout)
      local seed = current_aosp_file(checkout) or workspace_folders()[1]
      local ok, real = pcall(fs.realpath, seed)
      return ensure_aggregates(checkout, ok and real or nil, workspace_folders()[1])
    end,
    java_roots_for = function(_checkout, target, _io_, opts)
      return agg_roots.java_roots_under(_checkout, target, fs.io(), C.store, opts)
    end,
    effective_folder = effective_folder,
    -- source-only mode derives module source roots from the active file when
    -- there is no build index; the root window has no other module signal.
    current_file = function(root)
      return current_aosp_file(root)
    end,
    schedule = function(fn)
      if vim and vim.schedule then
        vim.schedule(fn)
      else
        fn()
      end
    end,
    cwd = function()
      return vim.fn.getcwd()
    end,
    open_picker = function(root)
      local picker = require("aosp-nav.java.module_picker")
      picker.open(root, {
        cfg = get_cfg,
        store = C.store,
        log = log.info,
        notify = notify,
        workspace_folders = workspace_folders,
        effective_folder = effective_folder,
        -- 勾选态从实际生效的 plan 反推 (auto/seed/显式), 不信持久化记录
        effective_modules = function(r, folder)
          local checkout = checkout_for(r or folder)
          local sess = session._state().sessions[pathutil.normalize(folder)]
          if
            not sess
            or not sess.plan
            or sess.folder == nil
            or sess.checkout == nil
            or pathutil.normalize(sess.checkout) ~= pathutil.normalize(checkout or "")
            or pathutil.normalize(sess.module_root or "") ~= pathutil.normalize(folder)
          then
            return nil -- foreign client or scope changed: never borrow another plan
          end
          return sess.plan.modules
        end,
        apply_selection = function(r)
          session.apply_selection(checkout_for(r), root_context(r).module_root)
        end,
      })
    end,
    kotlin = {
      apply = function(root, jars, l, source_only)
        local kotlin = require("aosp-nav.kotlin.channel")
        -- KLS is rooted at the nearest module dir, and the global classpath
        -- script dispatches on an exact $PWD match. Pass that module dir so
        -- the written jar list is actually reachable by the server.
        local extra = {}
        local file = current_aosp_file(root)
        if file then
          local dir = kotlin.module_dir(file, root)
          if dir then
            extra[1] = dir
          end
        end
        kotlin.apply_full(root, jars, l, extra, { no_bootstrap = source_only })
      end,
    },
  }
  -- Keep the single-client gate in sync with the jdt.ls client that actually
  -- attached. Registered BEFORE session.init so the gate is updated first:
  -- session's still_current() reads gate.is_active() and would self-disable
  -- on the very first apply if the gate lagged behind.
  -- on_jdtls_attach fires for EVERY attach (warm restarts, manual :LspRestart),
  -- so the gate always reflects reality. kind is derived from whether the
  -- client root is inside an AOSP checkout.
  jdtls_channel.on_jdtls_attach(function(client)
    local identity = jdtls_channel.client_identity(client)
    if identity == nil or identity.root_dir == nil then
      return
    end
    local aosp = checkout_for(identity.root_dir) ~= nil
    client_gate.note({
      root_dir = identity.root_dir,
      kind = aosp and "aosp" or "external",
      id = identity.id,
      data_dir = identity.data_dir,
    })
    -- Claim the attached JVM so a clean nvim exit SIGTERMs exactly this PID.
    -- Only AOSP clients are ours to manage; standalone projects keep their
    -- default lifecycle (never touch a JVM we do not own).
    if aosp then
      pcall(jvm_lifecycle.claim_for, identity.data_dir)
    end
  end)

  session.init(deps)

  -- Retire jdt.ls JVMs orphaned by a PREVIOUS nvim session (plain `:qa!`,
  -- crash, killed terminal). An orphan keeps indexing its whole checkout at
  -- ~45% CPU; because `vi file` never starts jdt.ls, the start-time reap()
  -- in the root_dir hook never runs for it — so every editor action in this
  -- system stalls until something else reaps it. Do this in an idle tick
  -- (never on the setup path) and unconditionally: the orphan may belong to
  -- any checkout, even when this nvim opens a non-AOSP file. reap_orphans()
  -- only signals JVMs with NO live nvim in their parent chain, so a second
  -- editor legitimately using a workspace is never touched.
  if vim.schedule then
    vim.schedule(function()
      pcall(jvm_lifecycle.reap_orphans)
    end)
  else
    pcall(jvm_lifecycle.reap_orphans)
  end

  -- a jdt.ls workspace that crashed (OOM / JVM crash) re-imports its
  -- half-written state on the next initialize and never converges; delete
  -- it now, while no client is running yet (marks with a live client are
  -- retried on the next setup)
  pcall(function()
    require("aosp-nav.java.eclipse_guard").consume_crash_clean_pending(C.store, log.info)
  end)

  local kotlin_deps = {
    cfg = get_cfg,
    store = C.store,
    data_dir = data_dir,
    log = function(...)
      return log.info(...)
    end,
    notify = notify,
    workspace_folders = workspace_folders,
  }
  require("aosp-nav.kotlin.channel").init(kotlin_deps)
  require("aosp-nav.clangd.controller").init(deps)
  commands.register(deps)

  -- statusline state global. The plugin does not install into any statusline;
  -- users wire `require("aosp-nav.status").component()` into theirs if wanted.
  status.set(nil, "idle", 0)

  -- autocmds: the triggers
  C.augroup = vim.api.nvim_create_augroup("aosp-nav", { clear = true })

  -- jdt.ls (Eclipse JDT) has a known robustness bug in folding-range
  -- computation: FoldingRangeHandler.computeFoldingRanges ->
  -- PublicScanner.getCurrentTokenSource -> Scanner.getCurrentTokenSource
  -- does `new byte[end - start]`; when a settings push / fast buffer churn
  -- makes token offsets stale, end-start goes negative and it throws
  -- NegativeArraySizeException -> LSP -32603 "Internal error". The burst of
  -- folding_range / semantic_tokens errors is purely cosmetic and never
  -- affects definition, completion or diagnostics. Drop the capability so
  -- nvim never sends textDocument/foldingRange in the first place. Scoped to
  -- jdtls + java buffers; other clients/filetypes keep their folding.
  vim.api.nvim_create_autocmd("LspAttach", {
    group = C.augroup,
    pattern = "*",
    callback = function(args)
      local client = vim.lsp.get_client_by_id(args.data.client_id)
      if client == nil or client.name ~= "jdtls" then
        return
      end
      local ok, ft = pcall(function()
        return vim.bo[args.buf].filetype
      end)
      if not ok or ft ~= "java" then
        return
      end
      if client.server_capabilities then
        client.server_capabilities.foldingRangeProvider = false
        -- jdt.ls 1.62 snapshots can omit definitionProvider from their
        -- initialize response (observed even on a plain Java file outside
        -- AOSP). Without the flag Neovim refuses to send gd at all; the
        -- server does have the handler. Advertise it for java buffers only.
        if client.server_capabilities.definitionProvider == nil then
          client.server_capabilities.definitionProvider = true
        end
      end
    end,
  })

  -- java/kotlin: run the injection flow on file open
  vim.api.nvim_create_autocmd({ "FileType" }, {
    group = C.augroup,
    pattern = { "java", "kotlin" },
    callback = function(args)
      local cfg = get_cfg()
      if not cfg.enabled then
        return
      end
      -- nvim-jdtls may be loaded after the opts hook (lazy.nvim FileType
      -- loading). Idempotent, and a no-op once the wrapper is installed.
      guard_attach.install(guard_attach_deps())
      local file = vim.api.nvim_buf_get_name(args.buf)
      if file == "" then
        return
      end
      local ctx = root_context(file)
      if ctx.checkout == nil or ctx.module_root == nil then
        return
      end
      last_aosp_file = file
      session.run_for(ctx.checkout, ctx.module_root)
      -- A source-only scan deliberately skips the ktlsp download so a Java
      -- file on an unbuilt tree stays offline. The first real Kotlin buffer
      -- is when the JVM is actually needed.
      if cfg.kotlin.enabled and args.match == "kotlin" then
        pcall(function()
          require("aosp-nav.kotlin.channel").ensure_bootstrap()
        end)
      end
      -- eclipse guard: deferred past activation so the (expensive) tree
      -- walk does not compete with the language server import; scoped to
      -- the effective folder (the VS Code guard scans workspace folders)
      vim.schedule(function()
        async.async(function()
          local guard = require("aosp-nav.java.eclipse_guard")
          guard.guard(
            C.store,
            function(folder)
              return ar.detect_aosp_root(folder, fs.is_dir, fs.is_file)
            end,
            log.info,
            {
              folders = { ctx.module_root },
              notify = notify,
              clean_now = function()
                require("aosp-nav.commands").fix_eclipse()
              end,
            }
          )
          status.set_blocked(guard.get_blocked_count())
        end, function(e)
          log.error("guard failed: " .. tostring(e))
        end)()
      end)
    end,
  })

  -- c/cpp: clangd CDB entry + args (before-start mutation happens through
  -- the on_new_config hook; this handler covers entries + restarts)
  vim.api.nvim_create_autocmd({ "FileType" }, {
    group = C.augroup,
    pattern = require("aosp-nav.clangd.controller").CPP_FILETYPES,
    callback = function(args)
      local file = vim.api.nvim_buf_get_name(args.buf)
      if file == "" then
        return
      end
      require("aosp-nav.clangd.controller").on_file(file)
    end,
  })

  -- scope follows the ACTIVE buffer, like VS Code's active-editor listener:
  -- switching between already-open java buffers does not re-fire FileType,
  -- so BufEnter re-runs the (cheap) scope check — a ready session with an
  -- unchanged scope returns immediately
  vim.api.nvim_create_autocmd({ "BufEnter" }, {
    group = C.augroup,
    pattern = { "*.java", "*.kt", "*.kts" },
    callback = function(args)
      local cfg = get_cfg()
      if not cfg.enabled then
        return
      end
      local okc, ft = pcall(function()
        return vim.bo[args.buf].filetype
      end)
      if not okc or (ft ~= "java" and ft ~= "kotlin") then
        return
      end
      local file = vim.api.nvim_buf_get_name(args.buf)
      if file == "" then
        return
      end
      local ctx = root_context(file)
      if ctx.checkout == nil or ctx.module_root == nil then
        return
      end
      last_aosp_file = file
      session.run_for(ctx.checkout, ctx.module_root)
    end,
  })

  -- session restore: an editor may already be open at activation
  vim.api.nvim_create_autocmd("VimEnter", {
    group = C.augroup,
    callback = function()
      local cfg = get_cfg()
      if not cfg.enabled then
        return
      end
      local file = vim.api.nvim_buf_get_name(0)
      if file == "" then
        return
      end
      local ft = vim.bo.filetype
      local ctx = root_context(file)
      if ctx.checkout == nil or ctx.module_root == nil then
        return
      end
      if ft == "java" or ft == "kotlin" then
        last_aosp_file = file
        session.run_for(ctx.checkout, ctx.module_root)
        -- A Kotlin buffer restored at startup needs the same deferred ktlsp
        -- bootstrap as the FileType hook (which may not have fired yet).
        if ft == "kotlin" and cfg.kotlin.enabled then
          pcall(function()
            require("aosp-nav.kotlin.channel").ensure_bootstrap()
          end)
        end
      elseif vim.tbl_contains(require("aosp-nav.clangd.controller").CPP_FILETYPES, ft) then
        require("aosp-nav.clangd.controller").on_file(file)
      end
    end,
  })

  -- On exit we only retire stale ktlsp processes (always safe). We deliberately
  -- do NOT SIGTERM jdt.ls here: Neovim's LSP shutdown already asks Eclipse to
  -- save its workspace on a normal `:q`, and a SIGTERM racing that save leaves
  -- `.metadata` dirty — the next open then spends ~95 s in "refreshing
  -- workspace to recover changes". Abnormal exits (`:qa!`, crash) are covered
  -- by the startup reap() in jdtls_opts.root_dir, before a new JVM ever touches
  -- the same -data dir.
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = C.augroup,
    callback = function()
      pcall(function()
        require("aosp-nav.kotlin.channel").cleanup_stale_procs()
      end)
    end,
  })

  -- config reload: re-run so new filters take effect without reopening
  vim.api.nvim_create_autocmd("User", {
    group = C.augroup,
    pattern = "AospNavOptionsChanged",
    callback = function()
      local cfg = get_cfg()
      cfg._guard_exclusions = nil
      aggregates_by_checkout = {}
      linked_targets_by_checkout = {}
      aggregate_links_by_entry = {}
      current_file_claims = {}
      checkout_mod._reset_memo()
      session.rerun_all()
    end,
  })

  -- Startup prewarm: on an AOSP cwd, fill the exclusion cache in the
  -- background before any Java file is opened. A cold scope then reaches a
  -- warm root_dir/start_or_attach path with no attach delay; a non-AOSP cwd
  -- does not even fork a process. Cache-warm scopes return immediately.
  if C.opts.enabled then
    pcall(function()
      local cwd = vim.fn.getcwd()
      -- Cheap AOSP-only detection, NOT root_for(): that would consult linked
      -- roots and could finish a full symlink walk synchronously on the
      -- startup path. resolve_root() only stats ancestors (memoized).
      local ok_buf, buf = pcall(vim.api.nvim_buf_get_name, 0)
      local seed = ok_buf and buf ~= "" and buf or cwd
      local ctx = root_context(seed)
      if ctx.checkout ~= nil and ctx.module_root ~= nil then
        local deps = guard_attach_deps()
        -- The eclipse-guard scan is an async `rg` subprocess (uv.spawn); it
        -- never occupies the editor main thread, so keeping it at startup is
        -- free. The two heavy SYNCHRONOUS prewarms were removed: decoding the
        -- ~60 MB soong index (~500 ms) and the shallow symlink walk (~1.1 s)
        -- used to run in idle ticks that still blocked j/k and telescope for
        -- a second each. Both are now paid lazily, only by the code paths
        -- that actually need them (jdt.ls settings / an out-of-tree document)
        -- and the symlink walk is sliced across event-loop turns.
        guard_attach.prewarm(ctx.module_root, deps)
      end
    end)
  end

  log.info("aosp-nav.nvim " .. M.VERSION .. " ready")
  return M
end

-- ------------------------------------------------------- public API ----

---Options access.
function M.get_opts()
  return C.opts
end

---Test/diagnostics hook: the active state store.
function M._store()
  return C.store
end

---Test hook: the effective config (with transient fields refreshed).
M._get_cfg = get_cfg

---Test/diagnostics hooks for the two distinct roots: the checkout
---(session/cache/jar anchor) and the jdt.ls module_root (never lifted).
M._root_for = checkout_for
M._workspace_root_for = workspace_root_for

---Re-apply options (LazyVim opts handler may call setup again; changing
---options triggers a re-run through the AospNavOptionsChanged event).
function M.set_opts(opts)
  C.opts = config_mod.merge(opts)
  aggregates_by_checkout = {}
  linked_targets_by_checkout = {}
  aggregate_links_by_entry = {}
  current_file_claims = {}
  checkout_mod._reset_memo()
  if vim and vim.api then
    pcall(vim.api.nvim_exec_autocmds, "User", { pattern = "AospNavOptionsChanged" })
  end
end

---The nvim-jdtls opts hook (start-time settings injection).
---Wire it in your nvim-jdtls opts function:
---   opts.settings = vim.tbl_deep_extend("force", opts.settings or {},
---     { java = require("aosp-nav").jdtls_settings(root) })
---`root` may be omitted: the active buffer's tree is tried first, then cwd.
---(nvim-jdtls evaluates this hook while the java buffer is current, so the
---buffer is the reliable signal; cwd is often unrelated to the project.)
---Root context for the buffer that triggered the jdtls hook. A buffer with
---no module_root falls back to cwd, then to an already attached client's
---root_dir verbatim (never start a second JVM for such a buffer).
local function current_context(seed)
  if seed == nil and vim and vim.api and vim.api.nvim_buf_get_name then
    local ok, buf = pcall(vim.api.nvim_buf_get_name, 0)
    if ok and type(buf) == "string" and buf ~= "" then
      seed = buf
    end
  end
  local ctx = root_context(seed)
  if ctx.module_root ~= nil then
    return ctx
  end
  local cwd = vim and vim.fn.getcwd and vim.fn.getcwd() or nil
  if cwd ~= nil and cwd ~= "" and cwd ~= seed then
    local from_cwd = root_context(cwd)
    if from_cwd.module_root ~= nil then
      return from_cwd
    end
  end
  local clients = nil
  if vim and vim.lsp and vim.lsp.get_clients then
    clients = vim.lsp.get_clients({ name = "jdtls" })
  end
  local prev_buf = nil
  if vim and vim.fn and vim.fn.bufnr then
    local ok, n = pcall(vim.fn.bufnr, "#")
    if ok then
      prev_buf = n
    end
  end
  local reused = module_root_mod.reuse_root(clients, { prev_buf = prev_buf })
  if reused ~= nil then
    return { checkout = nil, module_root = reused, aggregates = {}, real = nil, cwd = cwd }
  end
  return ctx
end

local function current_root()
  return current_context().module_root
end

function M.jdtls_settings(root)
  local ctx = root ~= nil and root_context(root) or current_context()
  if ctx.checkout == nil or ctx.module_root == nil then
    return nil
  end
  return session.cached_java_settings(ctx.checkout, ctx.module_root)
end

---Convenience wrapper for the LazyVim java extra: mutate the opts table
---of a jdtls setup in place.
---   { "mfussenegger/nvim-jdtls", opts = function(_, opts) require("aosp-nav").jdtls_opts(opts) end }
---
---Also pins opts.root_dir to the effective WINDOW scope for AOSP buffers.
---LazyVim's default walks up to the nearest .git (i.e. the module itself),
---while jdt.ls resolves java.project.sourcePaths against ITS root: in a root
---window (cwd = checkout top) the folder-relative roots would point at
---`<module>/frameworks/base/...` and not exist. Pinning the client root to
---the window is the VS Code "workspace folder = AOSP" setup — the same base
---for sourcePaths, the invisible project and the stale-project heal.
function M.jdtls_opts(opts)
  -- Decorated-view buffers need a tall placeholder before the async fill so
  -- the jump UI's synchronous set_cursor cannot land past the buffer end.
  -- The install is idempotent; no jdt.ls work happens on a plain opts call.
  jdt_uri.install_handlers(M._project_name_of)
  -- A cold scope must NOT derive the full fragment here: this hook runs on
  -- the first Java buffer's FileType load chain, and the ~2 s index decode
  -- used to block the file from appearing. Use the cheap start-only fragment
  -- and let guard_attach.wrap wait for the async scan before initialize.
  local ctx = current_context()
  local settings = nil
  if ctx.checkout ~= nil and ctx.module_root ~= nil then
    settings = session.ready_settings(ctx.checkout, ctx.module_root)
      or session.start_only_settings(ctx.checkout, ctx.module_root)
  end
  -- Hoisted to function scope: the root_dir hook (defined below) captures
  -- this table and injects start-only guard exclusions into it right before
  -- initialize, so it must be visible there even when settings was nil at
  -- opts time (a cold start with no jar cache yet).
  local init_settings = nil
  if settings ~= nil then
    opts.settings = opts.settings or {}
    opts.settings.java = opts.settings.java or {}
    opts.settings.java = vim.tbl_deep_extend("force", opts.settings.java, settings)
    -- `settings` alone travels as workspace/didChangeConfiguration, i.e.
    -- AFTER initialize — too late: jdt.ls starts the import job during
    -- initialize and buildship then synchronizes every gradle project under
    -- the tree. `initializationOptions.settings` is the channel jdt.ls
    -- honours before importing (the VS Code client fills it too). LazyVim's
    -- java extra builds its own init_options (bundles) and deep-merges
    -- opts.jdtls into the final config, so fill both shapes.
    -- Both shapes are user-owned. Taking only opts.jdtls.* dropped anything
    -- the user wrote in opts.init_options.settings (and vice versa), so
    -- deep-merge both before layering our derived settings on top. Keep ONE
    -- shared table: the root_dir hook adds guard exclusions to it later and
    -- both shapes must see that same mutation.
    local direct = opts.init_options and opts.init_options.settings
    local nested = opts.jdtls and opts.jdtls.init_options and opts.jdtls.init_options.settings
    init_settings = vim.tbl_deep_extend(
      "force",
      {},
      type(direct) == "table" and direct or {},
      type(nested) == "table" and nested or {}
    )
    init_settings.java = vim.tbl_deep_extend("force", init_settings.java or {}, settings)
    opts.init_options = opts.init_options or {}
    opts.init_options.settings = init_settings
    opts.jdtls = opts.jdtls or {}
    opts.jdtls.init_options = opts.jdtls.init_options or {}
    opts.jdtls.init_options.settings = init_settings
  end
  local base_root_dir = opts.root_dir
  local function base_root(path)
    if type(base_root_dir) == "function" then
      local ok, r = pcall(base_root_dir, path)
      if ok then
        return r
      end
    elseif type(base_root_dir) == "string" and base_root_dir ~= "" then
      return base_root_dir
    end
    if vim.fs and vim.fs.root and vim.lsp and vim.lsp.config and vim.lsp.config.jdtls then
      return vim.fs.root(path, vim.lsp.config.jdtls.root_markers)
    end
    return nil
  end
  -- Two checkouts can share the same scope leaf name (both have
  -- packages/modules/Connectivity). LazyVim derives the jdt.ls -data dir from
  -- just `basename(root_dir)`, so both land on the same Eclipse workspace and
  -- two importers would fight over its .metadata. Give AOSP scopes a stable
  -- per-checkout suffix so each checkout gets its own -data/config dir.
  -- Standalone Java projects are left completely untouched.
  local base_project_name = project_name_bases[opts.project_name] or opts.project_name
  local function base_project_name_of(folder)
    local valid = type(folder) == "string" and folder ~= ""
    if type(base_project_name) == "function" then
      -- Preserve the wrapped callback's contract: LazyVim's own project_name
      -- returns nil when root_dir is nil (e.g. a buffer with no detectable
      -- project). Call it first so a custom hook may still name that case.
      local ok, n = pcall(base_project_name, folder)
      if ok and type(n) == "string" and n ~= "" then
        return n
      end
    elseif type(base_project_name) == "string" and base_project_name ~= "" then
      return base_project_name
    end
    -- Only the fallback derives a name from the path; never index a nil
    -- root_dir. Returning nil makes LazyVim omit -configuration/-data, exactly
    -- as it does without our wrapper.
    if not valid then
      return nil
    end
    return folder:match("([^/]+)/?$") or folder
  end
  local wrapped_project_name = function(folder)
    local name = base_project_name_of(folder)
    if type(folder) ~= "string" or folder == "" then
      return name
    end
    -- -data must be injective on (checkout, module_root): two workspaces in
    -- the same checkout and two checkouts with the same module leaf name get
    -- distinct Eclipse workspaces.
    local root = checkout_for(folder)
    if root == nil then
      return name
    end
    return name .. "-" .. hash.djb2(pathutil.normalize(root) .. "\0" .. pathutil.normalize(folder))
  end
  project_name_bases[wrapped_project_name] = base_project_name
  -- Keep the reverse lookup in sync with the name LazyVim will actually use
  -- for this client root (including a user-supplied project_name hook).
  jdt_uri.install_handlers(wrapped_project_name)
  opts.project_name = wrapped_project_name
  -- Resolve the -data dir LazyVim will hand to jdt.ls, so the orphan reaper
  -- targets exactly the workspace about to be started. This reads the very
  -- same (wrapped) opts.project_name LazyVim uses to build -data, so the
  -- reaper always targets the checkout-specific dir. Prefers the user's
  -- jdtls_workspace_dir hook; falls back to LazyVim's default
  -- stdpath("cache")/jdtls/<project-name>/workspace layout.
  local function workspace_dir_for(folder)
    local ok, dir = pcall(function()
      local pn = folder
      if type(opts.project_name) == "function" then
        pn = opts.project_name(folder) or folder
      end
      if type(opts.jdtls_workspace_dir) == "function" then
        return opts.jdtls_workspace_dir(pn)
      end
    end)
    if ok and type(dir) == "string" and dir ~= "" then
      return dir
    end
    if vim and vim.fn and vim.fn.stdpath then
      local base = folder:match("([^/]+)/?$") or folder
      if type(opts.project_name) == "function" then
        base = opts.project_name(folder) or base
      end
      return pathutil.join(vim.fn.stdpath("cache"), "jdtls", base, "workspace")
    end
    return nil
  end
  opts.root_dir = function(path)
    local ctx = nil
    if type(path) == "string" and path ~= "" then
      local ok, got = pcall(root_context, path)
      if ok then
        ctx = got
      end
    end
    if ctx == nil or ctx.module_root == nil then
      -- A special/non-project buffer must reuse an existing client's root
      -- VERBATIM: starting a new JVM here was the old single-scope trap.
      local clients = nil
      if vim and vim.lsp and vim.lsp.get_clients then
        clients = vim.lsp.get_clients({ name = "jdtls" })
      end
      local prev_buf = nil
      if vim and vim.fn and vim.fn.bufnr then
        local ok, n = pcall(vim.fn.bufnr, "#")
        if ok then
          prev_buf = n
        end
      end
      return module_root_mod.reuse_root(clients, { prev_buf = prev_buf }) or base_root(path)
    end
    local folder = ctx.module_root
    local ws = folder
    do
      -- import.exclusions is START-ONLY: jdt.ls reads it during `initialize`.
      -- A warm scope is a store read, so inject it here. A COLD scope must
      -- never be walked in this hook: it runs synchronously inside FileType
      -- and a full-tree scan froze the UI for 82 s on an uncached AOSP root.
      -- guard_attach delays start_or_attach for that case and injects the
      -- exclusions after an async scan, still before initialize. Standalone
      -- projects (folder=nil) are untouched.
      pcall(function()
        local guard = require("aosp-nav.java.eclipse_guard")
        local _, pats = guard.warm_exclusions(C.store, folder)
        if #pats == 0 then
          return
        end
        -- On a cold scope these are only the patterns already stored for
        -- other scopes (absolute paths, harmless here). They are a fallback
        -- if the attach wrapper is not installed yet; the fresh scan adds
        -- this scope's patterns to the same tables before initialize.
        -- Two distinct tables reach jdt.ls: opts.settings.java (workspace
        -- didChangeConfiguration) and init_settings.java (initialize payload,
        -- shared by opts.init_options and opts.jdtls.init_options). Both need
        -- the exclusions; the latter is the one that actually gates import.
        local function inject(java)
          if type(java) ~= "table" then
            return
          end
          java.import = java.import or {}
          java.import.exclusions = java.import.exclusions or {}
          for _, p in ipairs(pats) do
            if not vim.tbl_contains(java.import.exclusions, p) then
              java.import.exclusions[#java.import.exclusions + 1] = p
            end
          end
        end
        -- On a cold start `settings` was nil at opts time, so neither table
        -- exists yet. Create the init_options chain here so LazyVim's
        -- extend_or_override(config, opts.jdtls) carries the exclusions into
        -- initializeOptions — this is exactly the cold path that used to
        -- start with no exclusions at all.
        if init_settings == nil then
          init_settings = {}
          opts.init_options = opts.init_options or {}
          opts.init_options.settings = init_settings
          opts.jdtls = opts.jdtls or {}
          opts.jdtls.init_options = opts.jdtls.init_options or {}
          opts.jdtls.init_options.settings = init_settings
        end
        opts.settings = opts.settings or {}
        opts.settings.java = opts.settings.java or {}
        if init_settings.java == nil then
          init_settings.java = {}
        end
        inject(opts.settings.java)
        inject(init_settings.java)
      end)
      -- LAST line of defence: if a previous nvim died abnormally, an orphan
      -- jdt.ls may still be indexing this exact -data dir. Retire it before
      -- the new JVM is spawned so two importers never share .metadata.
      -- Idempotent: a clean previous exit leaves nothing to reap. If an
      -- orphan did NOT exit, refuse to start here: a second importer on the
      -- same -data dir corrupts Eclipse .metadata. The user can retry by
      -- reopening the file once the old process is gone.
      local reap_ok = true
      pcall(function()
        local result = jvm_lifecycle.reap(workspace_dir_for(ws))
        if result and result.confirmed == false then
          reap_ok = false
        end
      end)
      if not reap_ok then
        notify(
          "jdt.ls 旧进程未能退出，本次未启动新实例以避免损坏工作区；请稍后重试",
          vim.log.levels.WARN
        )
        return nil
      end
      return ws
    end
    return ws
  end
  -- Patch the module function LazyVim calls for every java buffer. Hot scopes
  -- and non-AOSP projects pass straight through; cold AOSP scopes wait for
  -- the async scan here (before initialize) instead of in the root_dir hook.
  local guard_deps = guard_attach_deps()
  if not guard_attach.install(guard_deps) and not lazy_attach_hook_registered then
    -- lazy.nvim can load nvim-jdtls after this opts hook; retry on LazyLoad.
    lazy_attach_hook_registered = true
    pcall(function()
      vim.api.nvim_create_autocmd("User", {
        pattern = "LazyLoad",
        callback = function(ev)
          if ev.data == "nvim-jdtls" then
            guard_attach.install(guard_deps)
          end
        end,
      })
    end)
  end
  return opts
end

---The lspconfig clangd hook (before-start cmd mutation; legacy 1.x path).
---Modern setups (nvim >= 0.11 native vim.lsp.config) use clangd_native_cmd
---instead — on_new_config is NEVER called on the native path. See the
---wiring example on clangd_native_cmd below, or paste the spec from the
---README, which installs both hooks.
M.clangd_on_new_config = function(new_config, root_dir)
  return require("aosp-nav.clangd.controller").on_new_config(new_config, root_dir)
end

---Native nvim (>= 0.11) clangd wiring for vim.lsp.config/vim.lsp.enable:
---on_new_config is never called on the native path, so the AOSP-aware
---argv is built by the returned cmd function at spawn time.
---  { "neovim/nvim-lspconfig", opts = function(_, opts)
---      local srv = opts.servers.clangd or {}
---      local base = (type(srv.cmd) == "table" and srv.cmd)
---        or (vim.lsp.config.clangd and vim.lsp.config.clangd.cmd)
---        or nil
---      srv.cmd = require("aosp-nav").clangd_native_cmd(base)
---    end }
M.clangd_native_cmd = function(base_cmd, delegate)
  return require("aosp-nav.clangd.controller").native_cmd(base_cmd, delegate)
end

---Convenience wrapper for a `kotlin_language_server` opts table:
---fills init_options.storagePath with a real string so the payload encodes
---as an object (KLS 1.3.13 throws "Expected BEGIN_OBJECT but was
---BEGIN_ARRAY" on an empty table).
---   opts.servers.kotlin_language_server =
---     require("aosp-nav").kotlin_lsp_opts(opts.servers.kotlin_language_server)
M.kotlin_lsp_opts = function(opts)
  return require("aosp-nav.kotlin.channel").lsp_opts(opts)
end

---nvim-lspconfig opts hook: every AOSP compatibility wiring in one place.
---Call from a lazy.nvim `opts = function(_, opts) ... end` contribution and
---MUTATE `opts`; never return a table (lazy replaces the accumulated opts
---with a returned table, which wipes LazyVim's lspconfig defaults).
---Covers the native vim.lsp.config path (cmd function rewrites argv at
---spawn), legacy lspconfig 1.x (on_new_config), and KLS's empty-table
---init_options crash.
function M.lspconfig_opts(opts)
  -- Only patch servers the user actually configured: injecting a server
  -- entry here makes LazyVim auto-enable AND Mason-install it, which is not
  -- what "configuration only" means. Respect `false` / `enabled = false`.
  if type(opts) ~= "table" or type(opts.servers) ~= "table" then
    return
  end
  local clangd = opts.servers.clangd
  if clangd == true or type(clangd) == "table" then
    if clangd == true or clangd.enabled ~= false then
      local srv = clangd == true and {} or clangd
      local user_cmd = srv.cmd
      -- native (nvim >= 0.11) path: vim.lsp.config / vim.lsp.enable never call
      -- on_new_config — the cmd function rewrites argv (AOSP prebuilt clangd +
      -- --compile-commands-dir) at spawn time, with the resolved root_dir.
      local resolved = (vim.lsp and vim.lsp.config) and vim.lsp.config.clangd or nil
      local base = (type(user_cmd) == "table" and user_cmd)
        or (resolved and type(resolved.cmd) == "table" and resolved.cmd)
        or nil
      -- A user-supplied cmd function is theirs, not ours to discard: wrap it
      -- and hand it the AOSP-adjusted config. Mark our own wrapper so a
      -- second hook application cannot nest wrappers.
      local already_wired = type(user_cmd) == "function"
        and require("aosp-nav.clangd.controller").is_native_cmd(user_cmd)
      if not already_wired then
        srv.cmd = M.clangd_native_cmd(base, type(user_cmd) == "function" and user_cmd or nil)
      end
      -- legacy lspconfig-1.x setups still use on_new_config; keep both paths.
      if srv.on_new_config == nil then
        srv.on_new_config = M.clangd_on_new_config
      end
      opts.servers.clangd = srv
    end
  end
  local kls = opts.servers.kotlin_language_server
  if kls == true or (type(kls) == "table" and kls.enabled ~= false) then
    opts.servers.kotlin_language_server = M.kotlin_lsp_opts(kls == true and {} or kls)
  end
end

---none-ls.nvim (null-ls namespace) opts hook: harden ktlint on AOSP.
---The builtin globs the whole module (**/*.kt **/*.kts); on a module like
---packages/modules/Connectivity that is a 4.7 MB JSON reply, which none-ls's
---5 s timeout truncates -> "T_END at character N" from the JSON generator.
---Match the VS Code ktlint extension: lint only the saved file ($FILENAME),
---keep multiple_files and allow 30 s. `with()` is required so the builtin's
---other fields survive; when none-ls is absent this is a silent no-op.
function M.none_ls_opts(opts)
  if type(opts) ~= "table" or type(opts.sources) ~= "table" or #opts.sources == 0 then
    return
  end
  -- The method id is a stable wire constant; don't silently skip the patch
  -- just because none-ls has not been loaded into package.loaded yet.
  local on_save = "NULL_LS_DIAGNOSTICS_ON_SAVE"
  local ok, methods = pcall(require, "null-ls.methods")
  if
    ok
    and type(methods) == "table"
    and type(methods.internal) == "table"
    and type(methods.internal.DIAGNOSTICS_ON_SAVE) == "string"
  then
    on_save = methods.internal.DIAGNOSTICS_ON_SAVE
  end
  for i, s in ipairs(opts.sources) do
    if
      type(s) == "table"
      and s.name == "ktlint"
      and s.method == on_save
      and type(s.with) == "function"
    then
      opts.sources[i] = s.with({
        args = { "--reporter=json", "--log-level=none", "$FILENAME" },
        timeout = 30000,
      })
    end
  end
end

---Lazy.nvim spec contributions — all logic lives in the plugin. Each entry
---is only a one-line wrapper and opts functions MUTATE (never return a
---table), preserving LazyVim's defaults.
---
---IMPORTANT: lazy.nvim parses spec files BEFORE plugin directories enter
---runtimepath, so `specs = require("aosp-nav").specs` at the top level of a
---spec file would fail. Copy the four wrappers from the README instead;
---this function is only for programmatic use once the module is loadable
---(e.g. in tests).
function M.specs()
  return {
    {
      "mfussenegger/nvim-jdtls",
      optional = true,
      opts = function(_, opts)
        M.jdtls_opts(opts)
      end,
    },
    {
      "neovim/nvim-lspconfig",
      optional = true,
      opts = function(_, opts)
        M.lspconfig_opts(opts)
      end,
    },
    {
      "nvimtools/none-ls.nvim",
      optional = true,
      opts = function(_, opts)
        M.none_ls_opts(opts)
      end,
    },
  }
end

-- module load timing: under lazy.nvim, `opts = {}` calls setup() via
-- lazy's config mechanism; a plain require() without setup stays inert.

return M
