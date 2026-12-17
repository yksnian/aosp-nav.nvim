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
local workspace_root = require("aosp-nav.java.workspace_root")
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

---The best AOSP file path for scope decisions: the current buffer when it
---lies under `root`, else the last one a trigger saw.
local function current_aosp_file(root)
  local ok, name = pcall(vim.api.nvim_buf_get_name, 0)
  if ok and name ~= nil and name ~= "" then
    if root == nil or pathutil.is_within(root, name) then
      return name
    end
  end
  if last_aosp_file and (root == nil or pathutil.is_within(root, last_aosp_file)) then
    return last_aosp_file
  end
  return nil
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

---Root for a seed path. Explicit android_root stays authoritative; otherwise
---the workspace cwd is handed to resolve_root() so a coarse shared .repo
---ancestor without out/ falls back to the built tree the editor was opened
---in. Every session-facing path (FileType/BufEnter/VimEnter, jdt.ls settings
---and root_dir, the panel) must go through this one helper to keep them on
---the same root.
local pinned_folders = {} -- AOSP root -> jdt.ls scope folder (declared here so
-- the symlink path resolver below can consult already-seen checkouts)

-- Symlink scans are root-level facts; memoize them per nvim session so the
-- root_dir hook and settings builder never walk a checkout more than once.
local symlink_links = {} -- AOSP root -> { {link, target}, ... }
local prewarmed_roots = {} -- AOSP root -> true (prewarm already scheduled)
local symlink_walkers = {} -- AOSP root -> in-flight {step, result} slice walker
local built_subtrees_cache = {} -- coarse root -> built checkouts below it
local PREWARM_SLICE = 64 -- directory entries per event-loop turn (~a few ms)
local function built_subtrees_for(root)
  if root == nil or root == "" then
    return {}
  end
  root = pathutil.normalize(root)
  if built_subtrees_cache[root] == nil then
    built_subtrees_cache[root] = ar.built_subtrees(root, fs.io(), 3)
  end
  return built_subtrees_cache[root]
end
---Cheap AOSP check that keeps symlink walks off non-checkout paths.
---workspace_folders() is just cwd, so opening nvim with no file (or outside
---any checkout) would otherwise hand $HOME to a depth-3 directory walk:
---~150 ms here and 500 ms+ on a big tree, all synchronous on the startup or
---first-file path. Such a path cannot own a checkout's out-of-tree links,
---so its link set is empty by definition. detection is memoized and costs
---only a handful of stats (~0.01 ms measured).
local function is_checkout_path(root)
  local ok, detected = pcall(ar.detect_aosp_root, root, fs.is_dir, fs.is_file)
  return ok and detected ~= nil
end

-- Java roots below each external link are the other expensive fact: a
-- single aggregate target (lgsi -> project/aosp/frameworks) can take >1 s
-- to BFS. Resolve it in bounded slices AFTER the link map is ready, so it
-- never sits in the FileType synchronous chain. Results are persisted by
-- workspace_root.java_roots_walker into the per-target disk cache, which is
-- what makes the next nvim process cheap.
local java_root_jobs = {} -- root -> queued {step, result} walkers
local java_prewarmed_roots = {} -- root -> true
local JAVA_ROOTS_SLICE = 96 -- directory entries per event-loop turn

---@return boolean true when background work was scheduled
local function schedule_java_roots_prewarm(root, links)
  if root == nil or root == "" or links == nil or #links == 0 then
    return false
  end
  if C.store == nil or vim == nil or type(vim.defer_fn) ~= "function" then
    return false
  end
  root = pathutil.normalize(root)
  if java_prewarmed_roots[root] then
    return false
  end
  java_prewarmed_roots[root] = true
  local jobs = {}
  local io_ = fs.io()
  for _, link in ipairs(links) do
    local step, result = workspace_root.java_roots_walker(root, link.target, io_, C.store)
    jobs[#jobs + 1] = { step = step, result = result }
  end
  local idx = 1
  java_root_jobs[root] = jobs
  local function slice()
    local job = jobs[idx]
    if job == nil then
      java_root_jobs[root] = nil
      return
    end
    local done = job.step(JAVA_ROOTS_SLICE)
    if done then
      idx = idx + 1
    end
    if idx > #jobs then
      java_root_jobs[root] = nil
      return
    end
    vim.defer_fn(slice, 0)
  end
  vim.defer_fn(slice, 0)
  return true
end
M._schedule_java_roots_prewarm = schedule_java_roots_prewarm

---Return a checkout's out-of-tree symlink map, completing a slice-driven
---prewarm synchronously if one is in flight. A caller that reaches here is
---about to make a correctness decision (claim an out-of-tree document) and
---needs the full set NOW, so finishing the remaining slices in place is the
---right trade: the walk is bounded to a few levels and only paid once.
local function links_for_root(root)
  if root == nil or root == "" then
    return {}
  end
  root = pathutil.normalize(root)
  if symlink_links[root] == nil then
    local walker = symlink_walkers[root]
    if walker ~= nil then
      local step, result = walker[1], walker[2]
      while not step(math.huge) do
      end
      symlink_links[root] = result()
      symlink_walkers[root] = nil
      schedule_java_roots_prewarm(root, symlink_links[root])
    elseif not is_checkout_path(root) then
      -- remember the empty set: retrying the guard on every lookup is cheap,
      -- but retrying the WALK is what used to stall startup.
      symlink_links[root] = {}
    else
      symlink_links[root] = workspace_root.symlinked_dirs(root, fs.io())
      schedule_java_roots_prewarm(root, symlink_links[root])
    end
  end
  return symlink_links[root]
end

---Warm a checkout's out-of-tree symlink map across MANY idle ticks. The
---shallow checkout walk is the single largest cold-open cost (~1.1 s measured
---on a big tree). Doing it in one vim.schedule callback still monopolized the
---main thread for a full second on startup — j/k and telescope stuttered.
---Instead the incremental walker processes PREWARM_SLICE directory entries per
---vim.defer_fn turn, yielding to the editor between slices. Total work is
---unchanged but no single turn blocks long enough to drop frames. The result
---is memoized per process by links_for_root, so once warm every lookup is
---free, and a caller that needs it before the last slice finishes (an actual
---out-of-tree document) completes it synchronously via links_for_root above.
---Never scans a non-AOSP path; index/JSON decoding is NOT done here.
local function schedule_symlink_prewarm(root)
  if root == nil or root == "" then
    return false
  end
  root = pathutil.normalize(root)
  if symlink_links[root] ~= nil or prewarmed_roots[root] then
    return false
  end
  if not is_checkout_path(root) then
    -- do not mark prewarmed: a tree can gain its AOSP markers later, and the
    -- guard is cheap enough to run again when that happens.
    return false
  end
  prewarmed_roots[root] = true
  local step, result = workspace_root.symlink_walker(root, fs.io())
  symlink_walkers[root] = { step, result }
  local function slice()
    local walker = symlink_walkers[root]
    if walker == nil then
      return -- links_for_root finished it synchronously in the meantime
    end
    local done = walker[1](PREWARM_SLICE)
    if done then
      symlink_links[root] = walker[2]()
      symlink_walkers[root] = nil
      schedule_java_roots_prewarm(root, symlink_links[root])
    else
      vim.defer_fn(slice, 0)
    end
  end
  vim.defer_fn(slice, 0)
  return true
end
M._schedule_symlink_prewarm = schedule_symlink_prewarm

local function clear_symlink_cache()
  symlink_links = {}
  prewarmed_roots = {}
  symlink_walkers = {}
  java_root_jobs = {}
  java_prewarmed_roots = {}
  built_subtrees_cache = {}
end
M._clear_symlink_cache = clear_symlink_cache

---A document whose buffer name has been canonicalized to a path OUTSIDE the
---checkout can still belong to it through a symlinked vendor directory.
---Check known checkouts (explicit config, cwd, already pinned roots) before
---falling back to plain detection; a sibling independent checkout with no
---matching link is never claimed this way (qssi stays qssi).
local function linked_root_for(seed)
  if seed == nil or seed == "" then
    return nil
  end
  local real = fs.realpath(seed)
  -- A symlink target can be a DIFFERENT, fully built AOSP checkout (e.g. a
  -- shared frameworks tree). That checkout owns the document: claiming it for
  -- the linking checkout would key the session to the wrong root.
  local own = ar.resolve_root(real, nil, fs.is_dir, fs.is_file)
  if own ~= nil and ar.is_built(own, fs.is_dir, fs.is_file) then
    -- The real path already roots in a built checkout, so it wins outright.
    -- Returning nil here would defer to plain detection from the seed, and a
    -- seed that still names the alias (Neovim does not always canonicalize the
    -- buffer name) resolves to a source-only alias directory — whose own
    -- `build` symlink satisfies the AOSP signature but has no out/. That
    -- strands the session on a source-only root while the panel/commands —
    -- which go through this helper — report no build outputs.
    return own
  end
  local candidates = {}
  local function add(r)
    if r ~= nil and r ~= "" then
      r = pathutil.normalize(r)
      if not vim.tbl_contains(candidates, r) then
        candidates[#candidates + 1] = r
      end
    end
  end
  local cfg = C.opts
  if cfg ~= nil and cfg.android_root ~= nil then
    add(cfg.android_root)
  end
  add(workspace_folders()[1])
  for root in pairs(pinned_folders or {}) do
    add(root)
  end
  -- `own` can be a coarse shared .repo ancestor with no out/ of its own:
  -- the built checkout is a SIBLING below it, reached only through a link.
  -- Its symlink map is how the document is claimed, so it must be a
  -- candidate too. built_subtrees walks only a few levels, never follows
  -- links, and is memoized; a sibling with no matching link is not claimed.
  if own ~= nil then
    for _, sub in ipairs(built_subtrees_for(own)) do
      add(sub)
    end
  end
  for _, root in ipairs(candidates) do
    for _, link in ipairs(links_for_root(root)) do
      if pathutil.is_within(link.target, real) then
        -- The link owner can itself be a source-only alias directory: a REAL
        -- dir whose `build`/`frameworks` are symlinks into a built checkout,
        -- so it satisfies the AOSP signature but owns no out/. Its build
        -- outputs live in a built CHECKOUT above it (google/aosp). Lift to
        -- that ancestor so jar scan / jdt.ls use the real tree's out/ instead
        -- of degrading to source-only. Only ancestors on this owner's own
        -- path chain are considered, so a sibling checkout is never claimed.
        if not ar.is_built(root, fs.is_dir, fs.is_file) then
          local ancestor = ar.built_ancestor(root, fs.is_dir, fs.is_file)
          if ancestor ~= nil then
            return ancestor
          end
        end
        return root
      end
    end
  end
  return nil
end

local function root_for(seed)
  local cfg = get_cfg()
  if cfg.android_root ~= nil then
    return cfg.android_root
  end
  local linked = linked_root_for(seed)
  if linked ~= nil then
    return linked
  end
  local folders = workspace_folders()
  return ar.resolve_root(seed, folders[1], fs.is_dir, fs.is_file)
end

---jdt.ls workspace folder for one AOSP root AND document. Normally the root
---itself; for a canonicalized document outside the tree it is the shortest
---common ancestor of the checkout and the linked vendor source.
---
---The lifted workspace is a property of the DOCUMENT, not of the checkout:
---two files in the same checkout can need different workspaces (an
---out-of-tree vendor file needs the ancestor, an in-tree framework file does
---not). Caching the lift by root alone made the first file's answer win for
---every later file: after opening a linked source, an in-tree file inherited
---the lifted workspace, so jdt.ls filed its URI under a project whose
---sourcePaths/jars were rebased for the vendor tree -> gd returned empty.
---The link set itself is cached (links_for_root); re-running for_path per
---document is cheap and keeps root_dir consistent with the live push.
local workspace_cache = {} -- AOSP root -> lifted folder (diagnostics only)
local function workspace_root_for(root, seed)
  if root == nil or root == "" then
    return nil
  end
  root = pathutil.normalize(root)
  local path = seed
  if path == nil or path == "" then
    local ok, name = pcall(vim.api.nvim_buf_get_name, 0)
    if ok then
      path = name
    end
  end
  local ws = root
  if path ~= nil and path ~= "" then
    -- A document whose canonical path is already inside the checkout cannot
    -- need a lift: for_path() short-circuits on is_within(root, realpath)
    -- before ever consulting the symlink set. Detect that here so the common
    -- in-tree case never pays the ~1.4 s shallow checkout walk just to
    -- discover there is nothing to lift. Out-of-tree documents still go
    -- through for_path() with the (cached) link set.
    local real = fs.realpath(path)
    if real ~= nil and pathutil.is_within(root, pathutil.normalize(real)) then
      ws = root
    else
      local opts = { links = links_for_root(root) }
      ws = workspace_root.for_path(root, path, fs.io(), opts)
    end
  end
  -- No document signal means no lift: guessing from all links can pick a
  -- much higher ancestor (e.g. a checkout also has an out-of-tree
  -- frameworks link) and would unnecessarily move an in-tree file.
  -- Record the lift for diagnostics, but NEVER reuse it as the return value:
  -- the return must be derived from `seed` on every call.
  workspace_cache[root] = ws ~= root and ws or nil
  jdtls_channel.register_workspace(root, ws)
  return ws
end

-- One jdt.ls per nvim session: resolve the effective scope ONCE, on first
-- use, and pin it for the whole session. Cross-subtree signals (a buffer in
-- another git project, `:cd` into a sibling module) are intentionally ignored
-- -- no prompt, no debounce, no second JVM. This is the nvim counterpart of
-- VS Code's single workspace folder, chosen at session start and then
-- immutable; changing it requires an explicit restart.
local pinned_sources = {} -- root -> where the pinned scope came from (diagnostics)

local function pinned_or_compute(root, compute)
  local key = pathutil.normalize(root)
  local pinned = pinned_folders[key]
  if pinned ~= nil then
    return pinned, pinned_sources[key]
  end
  local folder, source = compute()
  if folder ~= nil and folder ~= "" then
    folder = pathutil.normalize(folder)
    pinned_folders[key] = folder
    pinned_sources[key] = source
  end
  return folder, source
end

---Effective window scope for one AOSP root (the VS Code workspace-folder
---counterpart - see scope.lua). Wired into the session deps; the picker,
---the auto module selection and the sourcePaths base all read it.
---Resolved on first use and then pinned for the session.
local function effective_folder(root)
  return pinned_or_compute(root, function()
    -- scope="tree" forces the whole-tree window (the VS Code "open the
    -- checkout as the workspace folder" setup) even when nvim's cwd is a
    -- subtree. resolves through the same pin, so cwd/file moves later are
    -- still no-ops and there is still exactly one jdt.ls per checkout.
    local cfg = C.opts
    if cfg ~= nil and cfg.scope == "tree" then
      C._last_scope_source = "tree"
      return pathutil.normalize(root), "tree"
    end
    local scope = require("aosp-nav.scope")
    local ok, folder, source = pcall(scope.effective_folder, root, {
      cwd = workspace_folders()[1],
      file = current_aosp_file(root),
      io = {
        is_dir = fs.is_dir,
        is_file = fs.is_file,
      },
    })
    if not ok then
      return pathutil.normalize(root), nil
    end
    C._last_scope_source = source
    return folder, source
  end)
end

-- test/diagnostic hook: clear the pinned scopes (e.g. between test cases).
function M._clear_pinned_folders()
  pinned_folders = {}
  pinned_sources = {}
  last_aosp_file = nil
  workspace_cache = {}
  clear_symlink_cache()
  jdtls_channel._reset_workspaces()
end

-- The async pre-start guard is shared by startup prewarm and the jdt.ls
-- attach wrapper. Everything is lazy: `is_aosp` is the only work done for
-- standalone projects, and a warm scope is just a store read.
local guard_attach = require("aosp-nav.java.guard_attach")
local lazy_attach_hook_registered = false
---AOSP checkout behind a jdt.ls client root (a window scope, or a lifted
---common ancestor registered by workspace_adjust). The attach wrapper gets
---the client root, while sessions/caches are keyed by the checkout.
local function aosp_root_for_client(folder)
  if type(folder) ~= "string" or folder == "" then
    return nil
  end
  local root = jdtls_channel.active_root_for_workspace(folder)
  if root == nil then
    local ok, detected = pcall(ar.detect_aosp_root, folder, fs.is_dir, fs.is_file)
    root = ok and detected or nil
  end
  return root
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
      return require("aosp-nav.java.eclipse_guard").warm_exclusions(C.store, folder)
    end,
    ensure_async = function(folder, cb)
      require("aosp-nav.java.eclipse_guard").ensure_exclusions_async(C.store, folder, cb, {
        log = safe_log,
      })
    end,
    warm_index = function(folder, logger)
      local io_ = fs.io()
      require("aosp-nav.jar.module_index").load_index(
        folder,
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
      local root = aosp_root_for_client(folder)
      return root ~= nil and session.ready_settings(root) == nil
    end,
    when_settings_ready = function(folder, cb)
      local root = aosp_root_for_client(folder)
      if root == nil then
        cb()
        return
      end
      -- Idempotent with the FileType autocmd; guarantees there IS a scan to
      -- wait for, so wait_for never fires before the fragment is written.
      pcall(session.run_for_scoped, root, effective_folder(root))
      session.wait_for(root, cb)
    end,
    apply_settings = function(config)
      local root = aosp_root_for_client(config and config.root_dir)
      if root == nil then
        return
      end
      local settings = session.ready_settings(root)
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
    root_for = root_for,
    workspace_root_for = workspace_root_for,
    -- Reuse the memoized link map in the session's workspace_adjust instead
    -- of walking the checkout a second time for every settings build.
    links_for = function(root)
      return links_for_root(root)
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
          local sess = session._state().sessions[pathutil.normalize(r)]
          if not sess or not sess.plan or sess.folder == nil then
            return nil
          end
          if pathutil.normalize(sess.folder) ~= pathutil.normalize(folder) then
            return nil -- scope changed and the session has not re-planned yet
          end
          return sess.plan.modules
        end,
        apply_selection = function(r)
          session.apply_selection(r)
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
    local aosp = #jdtls_channel.aosp_roots_for_workspace(identity.root_dir) > 0
      or ar.detect_aosp_root(identity.root_dir, fs.is_dir, fs.is_file) ~= nil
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
      local root = root_for(file)
      if root == nil then
        return
      end
      last_aosp_file = file
      -- nvim may have started outside the tree (no startup prewarm). Warm the
      -- symlink map now that an AOSP root is known, so a later linked source
      -- does not pay the cold checkout walk. Idle-ticked and idempotent.
      schedule_symlink_prewarm(root)
      -- scope-aware run: re-plans when the effective folder changed
      session.run_for_scoped(root, effective_folder(root))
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
              folders = { effective_folder(root) },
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
      local root = root_for(file)
      if root == nil then
        return
      end
      last_aosp_file = file
      schedule_symlink_prewarm(root)
      session.run_for_scoped(root, effective_folder(root))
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
      local root = root_for(file)
      if root == nil then
        return
      end
      if ft == "java" or ft == "kotlin" then
        last_aosp_file = file
        schedule_symlink_prewarm(root)
        session.run_for_scoped(root, effective_folder(root))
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
      local root = cwd ~= "" and ar.resolve_root(cwd, nil, fs.is_dir, fs.is_file) or nil
      if root ~= nil then
        local deps = guard_attach_deps()
        -- The eclipse-guard scan is an async `rg` subprocess (uv.spawn); it
        -- never occupies the editor main thread, so keeping it at startup is
        -- free. The two heavy SYNCHRONOUS prewarms were removed: decoding the
        -- ~60 MB soong index (~500 ms) and the shallow symlink walk (~1.1 s)
        -- used to run in idle ticks that still blocked j/k and telescope for
        -- a second each. Both are now paid lazily, only by the code paths
        -- that actually need them (jdt.ls settings / an out-of-tree document)
        -- and the symlink walk is sliced across event-loop turns.
        guard_attach.prewarm(effective_folder(root), deps)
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

---Test/diagnostics hooks for the two distinct roots: the AOSP checkout
---(session/cache/jar anchor) and the jdt.ls workspace (possibly lifted).
M._root_for = root_for
M._workspace_root_for = workspace_root_for

---Re-apply options (LazyVim opts handler may call setup again; changing
---options triggers a re-run through the AospNavOptionsChanged event).
function M.set_opts(opts)
  C.opts = config_mod.merge(opts)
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
local function current_root()
  local buf = vim and vim.api and vim.api.nvim_buf_get_name(0) or nil
  if type(buf) == "string" and buf ~= "" then
    local r = root_for(buf)
    if r ~= nil then
      return r
    end
  end
  local cwd = vim and vim.fn.getcwd() or nil
  if cwd ~= nil and cwd ~= "" then
    return root_for(cwd)
  end
  return nil
end

---Effective window folder for one path (scope.lua, cwd = workspace proxy).
---Same derivation as `effective_folder(root)` above, but seeded with the
---path the caller is asking about instead of the active buffer — needed by
---the jdtls root_dir hook, which nvim-jdtls calls with the file that
---triggers the start.
local function scope_folder_for_path(path)
  -- An explicit android_root wins here exactly as it does on the session
  -- side (init.lua:457/536/558), otherwise an unusual checkout that detection
  -- cannot see would pin the session root but let the jdt.ls client root fall
  -- back to LazyVim's — two roots, a second JVM or a mis-based sourcePaths.
  -- Guard with is_within: a file outside the explicit checkout is a plain
  -- Java project and must keep the host's own root_dir.
  local cfg = C.opts
  local explicit = cfg ~= nil and cfg.android_root or nil
  local root = nil
  if explicit ~= nil and pathutil.is_within(explicit, path) then
    root = pathutil.normalize(explicit)
  end
  if root == nil then
    -- A symlinked vendor directory of a known checkout wins before plain
    -- detection (Neovim has already canonicalized `path`). Do NOT use
    -- root_for() here: an explicit android_root must not claim a file
    -- outside its tree — that file stays a plain Java project.
    root = linked_root_for(path)
      or ar.resolve_root(path, workspace_folders()[1], fs.is_dir, fs.is_file)
  end
  if root == nil then
    return nil
  end
  -- Read the SAME pinned scope as the session/picker. Computing from `path`
  -- here would let a second subtree resolve a different root_dir and start a
  -- second -Xmx8G jdt.ls; the pin is what keeps exactly one client alive.
  return pinned_or_compute(root, function()
    -- Keep the jdt.ls root_dir in lockstep with effective_folder(): when
    -- scope="tree" is set, both must pin the checkout top.
    local cfg = C.opts
    if cfg ~= nil and cfg.scope == "tree" then
      return pathutil.normalize(root)
    end
    local scope = require("aosp-nav.scope")
    local cwd = workspace_folders()[1]
    local ok, folder = pcall(scope.effective_folder, root, {
      cwd = cwd,
      file = path,
      io = {
        is_dir = fs.is_dir,
        is_file = fs.is_file,
      },
    })
    if ok and folder ~= nil and folder ~= "" then
      return folder
    end
    return nil
  end)
end

function M.jdtls_settings(root)
  local resolved = root ~= nil
      and ar.resolve_root(root, workspace_folders()[1], fs.is_dir, fs.is_file)
    or current_root()
  if resolved == nil then
    return nil
  end
  return session.cached_java_settings(resolved)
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
  -- A cold scope must NOT derive the full fragment here: this hook runs on
  -- the first Java buffer's FileType load chain, and the ~2 s index decode
  -- used to block the file from appearing. Use the cheap start-only fragment
  -- and let guard_attach.wrap wait for the async scan before initialize.
  local root = current_root()
  local settings = nil
  if root ~= nil then
    settings = session.ready_settings(root) or session.start_only_settings(root)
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
    -- A lifted workspace folder is shared by the common ancestor, but the
    -- data dir must stay per CHECKOUT: qssi and aosp must never share an
    -- Eclipse workspace even when both are visible from that ancestor. The
    -- jdt.ls channel records which AOSP roots may use a lifted folder.
    local root = jdtls_channel.active_root_for_workspace(folder)
    if root == nil then
      local ok, detected = pcall(ar.detect_aosp_root, folder, fs.is_dir, fs.is_file)
      if not ok then
        return name
      end
      root = detected
    end
    if root == nil then
      return name
    end
    return name .. "-" .. hash.djb2(pathutil.normalize(root))
  end
  project_name_bases[wrapped_project_name] = base_project_name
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
    local folder = nil
    if type(path) == "string" and path ~= "" then
      local ok, f = pcall(scope_folder_for_path, path)
      if ok then
        folder = f
      end
    end
    -- The scope is pinned on first resolution and never changes, so a second
    -- AOSP root_dir can never appear in this session. No gate, no JVM restart:
    -- if a non-AOSP project was resolved first, it keeps its own root (the
    -- plugin never touches standalone Java projects).
    if folder ~= nil then
      -- jdt.ls must see a workspace folder that CONTAINS the canonicalized
      -- document URI. For an out-of-tree symlinked source this is the common
      -- ancestor; the AOSP root still owns jars/cache/project_name.
      local aosp_root = root_for(path) or folder
      local lifted = workspace_root_for(aosp_root, path) or aosp_root
      -- Keep the pinned SCOPE (subtree window) when no lift is needed; the
      -- lifted ancestor is only used for canonicalized out-of-tree files.
      local ws = lifted == aosp_root and folder or lifted
      local lifted_needed = lifted ~= aosp_root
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
        if lifted_needed then
          -- The lifted ancestor would otherwise be imported as a whole new
          -- tree (and its importer would suppress the invisible project).
          if pats == nil then
            pats = {}
          end
          if not vim.tbl_contains(pats, "**/*") then
            pats[#pats + 1] = "**/*"
          end
        end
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
    return base_root(path)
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
