-- session.lua: the per-root injection state machine
-- (port of src/extension.ts scanRoot + runFor queue).
--
-- One session per detected AOSP root: idle -> scanning -> ready | failed.
-- Scans are queued with a small concurrency window so a multi-root setup
-- keeps making progress without unbounded IO.
--
-- Flow (mirrors the VSCode plugin):
--   1. cache: version + filters fingerprint + build stamp + jar existence
--   2. miss -> async .intermediates walk -> dirPriority -> cache write
--   3. root-window default module seeding (+ one-time picker offer)
--   4. Plan-D jar list: dependency closure ∪ common set from the build
--      index (fallback to the full list, reason logged)
--   5. sourcePaths planning (module roots + hand-written entries)
--   6. kotlin channel (optional)
--   7. jdt.ls apply: live push carrying the jars AND the sourcePaths
--      (client-root-relative), with the ordering "source cycle" on the
--      first apply per client (see jdtls_channel for why ordering decides
--      whether jumps land in sources or in the decompiled jar view)
--   8. crash probe + status update
--
-- Effective scope: the VSCode plugin scopes the picker, the auto module
-- selection and the sourcePaths base to the WORKSPACE FOLDER (never to the
-- AOSP root, which stays the scan/cache anchor). The nvim counterpart is
-- deps.effective_folder(root) — cwd when it sits inside the tree, else the
-- active file's nearest git project root (see scope.lua). A scope change
-- between ready runs re-plans the session without losing the jar cache.

local pathutil = require("aosp-nav.util.path")
local async = require("aosp-nav.infra.async")
local fs = require("aosp-nav.infra.fs")
local json = require("aosp-nav.infra.json")
local hash = require("aosp-nav.infra.hash")
local walk = require("aosp-nav.infra.walk")
local cache_model = require("aosp-nav.core.cache_model")
local config_mod = require("aosp-nav.config")
local defaults_mod = require("aosp-nav.defaults")
local filters_mod = require("aosp-nav.core.filters")
local exit_filter = require("aosp-nav.core.exit_filter")
local scanner = require("aosp-nav.core.scanner")
local selector = require("aosp-nav.core.selector")
local jar_plan = require("aosp-nav.jar.jar_plan")
local mi = require("aosp-nav.jar.module_index")
local source_paths = require("aosp-nav.java.source_paths")
local fallback_jars = require("aosp-nav.java.fallback_jars")
local agg_roots = require("aosp-nav.java.aggregate_roots")
local module_selection = require("aosp-nav.java.module_selection")
local jdtls_channel = require("aosp-nav.java.jdtls_channel")
local client_gate = require("aosp-nav.java.client_gate")
local crash_signals = require("aosp-nav.jdtls.crash_signals")
local guard = require("aosp-nav.java.eclipse_guard")

local M = {}

M.MAX_CONCURRENT_SCANS = 2
M.VERSION = "3.0.0"
M.DEFAULT_ROOT_MODULES = config_mod.DEFAULT_ROOT_MODULES

local S = {
  sessions = {}, -- root -> { phase, jars, meta, plan, settings_fragment }
  inflight = {}, -- root -> { cbs = { fn } }
  queue = {},
  queued = {}, -- root -> true (在队列里, 尚未开始)
  running = {}, -- root -> true (协程在跑)
  active = 0,
  last_root = nil,
  notified = {}, -- root .. "\0" .. fact -> true (每个事实每 root 只提示一次)
  sp_pushed = {}, -- client.id .. "\0" .. v2 identity -> signature of the source set last pushed
  sp_pushed_lists = {}, -- client.id .. "\0" .. v2 identity -> { rel paths } last pushed (removal record; mirrored into the per-root store)
  epoch = 0, -- bumped by reset(); in-flight scans check it before writing back
  deps = nil,
}

-- forward declarations (defined below; M.init references them)
local apply_to_client
local register_attach_reapply
local settled -- defined after build_stamp; run_for (above it) calls this
local attach_reapply_registered = false

local function log(...)
  if S.deps and S.deps.log then
    return S.deps.log(...)
  end
end

---A module with AIDL/proto sources keeps its implementation jars even when
---its source roots are injected: the generated Java has no .java on disk.
---Both the scan and the start fragment MUST use this same rule, or the live
---push rebuilds the classpath again right after jdt.ls starts.
---
---AIDL/generated-.java modules are marked at dir level, while proto-only and
---statslog-final modules are marked at module level (see
---generated_proto_prefixes / generated_statslog_prefixes) so a same-dir
---jar with fully duplicated classes is still dropped.
local function generated_opts_for(load_index, injected)
  if #injected == 0 then
    return {}
  end
  local ok, index = pcall(load_index)
  if not ok or index == nil then
    return {}
  end
  return {
    generated = jar_plan.generated_module_dirs(index, injected),
    generated_proto = jar_plan.generated_proto_prefixes(index, injected),
    generated_statslog = jar_plan.generated_statslog_prefixes(index, injected),
  }
end

function M._state()
  return S
end

---Normalize the two-level API to (checkout, module_root). Legacy one-argument
---callers are treated as checkout-keyed with their effective folder as the
---module root; production always passes both explicitly.
---@param checkout string
---@param module_root string|nil
---@return string checkout, string module_root
local function pair(checkout, module_root)
  checkout = pathutil.normalize(checkout)
  if module_root ~= nil and module_root ~= "" then
    return checkout, pathutil.normalize(module_root)
  end
  local sess = S.sessions[checkout]
  if sess and sess.module_root then
    return sess.checkout or checkout, pathutil.normalize(sess.module_root)
  end
  local resolved = nil
  if S.deps and S.deps.module_root_for then
    local ok, got = pcall(S.deps.module_root_for, checkout)
    if ok and got and got ~= "" then
      resolved = got
    end
  end
  if resolved == nil and S.deps and S.deps.effective_folder then
    local ok, got = pcall(S.deps.effective_folder, checkout)
    if ok and got and got ~= "" then
      resolved = got
    end
  end
  return checkout, resolved and pathutil.normalize(resolved) or checkout
end

-- 提示噪音判据: 只有能改变用户下一步动作的事实才弹窗 (三方根仅 jar 导航、
-- 错误处置、一次性选择)。过程播报 (注入 N jar / 首次索引) 只进 :Aosp 面板。
-- 同一事实在同一 root 下只弹一次; 会话对象在换模块/重扫时会被替换, 所以
-- 标记放在模块级 S.notified 上。
local function notified_once(root, fact)
  local key = root .. "\0" .. fact
  if S.notified[key] then
    return false
  end
  S.notified[key] = true
  return true
end

---Re-arm a one-time notice after recovery, so a later regression is reported.
local function notify_reset(root, fact)
  S.notified[root .. "\0" .. fact] = nil
end

---deps: {
---  cfg = function() -> resolved config,
---  store = state Store,
---  notify = function(msg, buttons, on_choice) | nil,
---  status = status module | nil,
---  kotlin = { apply = fn(root, jars, log) } | nil,
---  schedule = function(fn),          -- vim.schedule or immediate
---  workspace_folders = function() -> { absolute folders },
---  effective_folder = function(root) -> absolute folder | nil,
---                                     -- scope.lua-backed; nil falls back
---                                     -- to the workspace-folder probing
---  open_picker = function(root) | nil,
---}
function M.init(deps)
  S.deps = deps
  register_attach_reapply()
end

-- ------------------------------------------------------------ queueing --

local function flush_for(root)
  local entry = S.inflight[root]
  if not entry then
    return
  end
  S.inflight[root] = nil
  for _, cb in ipairs(entry.cbs) do
    local ok, err = pcall(cb)
    if not ok then
      log("[aosp-nav] error in scan waiter: " .. tostring(err))
    end
  end
end

-- 队列/运行中的 root: run_for 用它区分"真的在扫"与"上次扫描出错留下的
-- 死 inflight"。scanning 只是一个进度标记, 不能单独当作 busy 的证据。
local function busy(root)
  return S.running[root] == true or S.queued[root] == true
end

local function drain_queue()
  while S.active < M.MAX_CONCURRENT_SCANS and #S.queue > 0 do
    local job = table.remove(S.queue, 1)
    local checkout, root = job.checkout, job.module_root
    S.queued[root] = nil
    S.running[root] = true
    S.active = S.active + 1
    S.deps.schedule(function()
      -- the whole scan runs as one coroutine; the finally (active--,
      -- flush, drain) fires when it actually completes — synchronously in
      -- the mock harness, on the event loop under nvim
      async.run(function()
        M._scan_root(checkout, root)
      end, function()
        S.running[root] = nil
        S.active = S.active - 1
        flush_for(root)
        drain_queue()
      end, function(err)
        -- 归一化失败态: _scan_root 在置 ready 之前抛错时 phase 会停在
        -- "scanning"。不归一, 后续 run_for 会误以为扫描仍在进行并永久
        -- 早返回 (旧实现即如此)。xpcall 不能包住协程 (LuaJIT 不许跨
        -- pcall yield), 所以在这里兜底。
        local sess = S.sessions[root]
        if not sess then
          sess = { phase = "failed", checkout = checkout, module_root = root, folder = root }
          S.sessions[root] = sess
        elseif sess.phase == nil or sess.phase == "scanning" then
          sess.phase = "failed"
        end
        log("[aosp-nav] error: " .. tostring(err))
        -- A failed session stays failed and re-plans on the next BufEnter;
        -- without the once guard this fires on every buffer switch. The log
        -- and the :Aosp panel keep the full error after the first notice.
        if S.deps.notify and notified_once(root, "scan-failed") then
          pcall(
            S.deps.notify,
            "[aosp-nav] scan failed for "
              .. root
              .. ": "
              .. tostring(err):match("^[^\n]*")
              .. " — run :AospRescan to retry, or :Aosp then L for the log."
          )
        end
      end)
    end)
  end
end

---Apply a new module selection: drop the ready state and re-plan. If a scan
---is already running for the root, wait for it first (run_for would just
---join the in-flight scan and the new selection would never be planned).
function M.apply_selection(checkout, module_root)
  checkout, module_root = pair(checkout, module_root)
  M.wait_for(module_root, function()
    S.sessions[module_root] = nil
    M.run_for(checkout, module_root)
  end)
end

---Queue one run for the module_root; repeated triggers join the running scan.
---The session is keyed by module_root because that is the jdt.ls workspace;
---`checkout` travels with the job as the cache/index anchor.
function M.run_for(checkout, module_root)
  checkout, module_root = pair(checkout, module_root)
  if S.inflight[module_root] then
    if busy(module_root) then
      return -- joins the running (or queued) scan; flush_for fires on completion
    end
    -- 死 waiter: 上一个扫描已结束却没有 flush (例如错误路径), 丢掉重来
    S.inflight[module_root] = nil
  end
  local sess = S.sessions[module_root]
  if settled(sess) then
    return -- already applied (ready, or source-only with an unchanged stamp)
  end
  if sess and sess.phase == "scanning" then
    -- 没有在跑的扫描却处于 scanning: 上一次失败了, 归一后重新排队
    sess.phase = "idle"
  end
  S.inflight[module_root] = { cbs = {} }
  S.queued[module_root] = true
  S.queue[#S.queue + 1] = { checkout = checkout, module_root = module_root }
  drain_queue()
end

---Run a callback when the current scan for module_root finished.
function M.wait_for(module_root, cb)
  module_root = pathutil.normalize(module_root)
  if not S.inflight[module_root] or not busy(module_root) then
    S.inflight[module_root] = nil
    cb()
    return
  end
  table.insert(S.inflight[module_root].cbs, cb)
end

---Run for one checkout scoped to its module_root. A settled session planned
---for another folder is re-planned; production callers resolve both from the
---same root_context, so a foreign client can never hijack this session.
function M.run_for_scoped(checkout, module_root)
  checkout, module_root = pair(checkout, module_root)
  local sess = S.sessions[module_root]
  if sess and settled(sess) and sess.folder and pathutil.normalize(sess.folder) ~= module_root then
    S.sessions[module_root] = nil
  end
  M.run_for(checkout, module_root)
end

-- -------------------------------------------------------------- helpers --

local function build_stamp(root)
  -- The jar set comes from the java deps index; build.ninja alone misses
  -- make-era / index-only rebuilds where the jar list changes but ninja does
  -- not. Use the newer of the two so a rebuilt index invalidates the cache.
  -- Both absent keeps the nil (unknown) tri-state is_cache_valid relies on.
  local ninja = fs.stat(pathutil.join(root, "out/soong/build.ninja"))
  local deps = fs.stat(pathutil.join(root, "out/soong/module_bp_java_deps.json"))
  local n = ninja and ninja.mtime_ms or nil
  local d = deps and deps.mtime_ms or nil
  if n == nil then
    return d
  end
  if d == nil then
    return n
  end
  return math.max(n, d)
end

---Signature of the configured backup jar directory (nil when disabled or
---no manifest exists). `build_stamp` below stays strictly about this checkout
---so building own target jars always upgrades a fallback session.
---Declared BEFORE settled() so the closure captures this local, not a global.
local function active_fallback_sig()
  local cfg = S.deps and S.deps.cfg and S.deps.cfg() or nil
  if cfg == nil or cfg.jar_fallback_dir == nil or cfg.jar_fallback_dir == false then
    return nil
  end
  return fallback_jars.signature(cfg.jar_fallback_dir)
end

---A session whose plan has been applied and needs no re-scan. `ready` is
---unconditionally settled; `source-only` is settled ONLY while the build
---stamp is unchanged — building out/ flips the stamp (nil -> number), so the
---next trigger re-plans and upgrades the session to the full jar list. Never
---write `source-only` as `ready`: the four settled() call sites would then
---short-circuit forever and a later build would never be picked up.
settled = function(sess)
  if not sess then
    return false
  end
  if sess.phase == "ready" then
    return true
  end
  if sess.phase == "source-only" then
    return build_stamp(sess.checkout) == sess.source_only_stamp
  end
  if sess.phase == "fallback" then
    return sess.fallback_sig ~= nil
      and build_stamp(sess.checkout) == sess.source_only_stamp
      and active_fallback_sig() == sess.fallback_sig
  end
  return false
end

---Base dir of backup Soong jars, used to rebase them for module-jar exclusion.
local function fallback_jar_root(cfg)
  if cfg == nil or type(cfg.jar_fallback_dir) ~= "string" or cfg.jar_fallback_dir == "" then
    return nil
  end
  return pathutil.join(cfg.jar_fallback_dir, "soong/.intermediates")
end

---Copy an options table and attach the backup jar base dir (without mutating
---the caller-owned table).
local function with_fallback_jar_root(opts, cfg)
  local out = {}
  for k, v in pairs(opts or {}) do
    out[k] = v
  end
  out.jar_root = fallback_jar_root(cfg)
  return out
end

---Invalidate every in-memory fallback artifact after a successful collection.
---Disk caches are invalidated on the next read by the new fallback_sig key.
function M.invalidate_fallback()
  S.epoch = (S.epoch or 0) + 1
  fallback_jars.invalidate()
  if S.deps and S.deps.store and S.deps.store.invalidate_cache then
    S.deps.store:invalidate_cache()
  end
  for _, sess in pairs(S.sessions) do
    if sess.phase == "fallback" or sess.jar_origin == "fallback" then
      sess.phase = "idle"
      sess.jars = {}
      sess.fallback_sig = nil
      sess.jar_origin = nil
    end
  end
end

---The first workspace folder that lies INSIDE `root` (or equals it).
---cached_java_settings, the picker and _scan_root must agree on this —
---plain [1] would hand root A the folder of root B in multi-root setups.
local function window_folder_for(root)
  if not S.deps or not S.deps.workspace_folders then
    return nil
  end
  for _, f in ipairs(S.deps.workspace_folders()) do
    local rel = pathutil.relative(pathutil.normalize(root), pathutil.normalize(f))
    if rel ~= nil then
      return f
    end
  end
  return nil
end
M._window_folder_for = window_folder_for

---The effective window scope. Production always passes the module_root
---derived by init.root_context; older callers fall back to deps.
local function effective_folder_for(checkout, module_root)
  if module_root ~= nil and module_root ~= "" then
    return pathutil.normalize(module_root)
  end
  if S.deps and S.deps.module_root_for then
    local ok, f = pcall(S.deps.module_root_for, checkout)
    if ok and f and f ~= "" then
      return pathutil.normalize(f)
    end
  end
  if S.deps and S.deps.effective_folder then
    local ok, f = pcall(S.deps.effective_folder, checkout)
    if ok and f and f ~= "" then
      return pathutil.normalize(f)
    end
  end
  return window_folder_for(checkout)
end
M._effective_folder_for = effective_folder_for

---A jdt.ls auto-build is an incremental build over changed resources. Its cost
---comes from parsing sources, not from jars on the classpath, so neither jar
---count nor a particular AOSP subtree warrants a special case. Turn autobuild
---off in the START fragment only for the root window or when more than 100
---sourcePaths are injected. Never toggle autobuild on a live server: sourcePath
---pushes must stay cheap.
local AUTOBUILD_SOURCE_PATHS_LIMIT = 100

---Returns `off, reason` so the diagnostics panel can show the same decision
---the start fragment uses instead of recomputing a second, different rule.
---@param source_paths_count number|nil injected sourcePaths (rel_paths)
local function autobuild_decision(root, folder, source_paths_count)
  if root ~= nil and folder ~= nil then
    local rel = pathutil.relative(pathutil.normalize(root), pathutil.normalize(folder))
    if rel == "" then
      return true, "root window"
    end
  end
  if source_paths_count ~= nil and source_paths_count > AUTOBUILD_SOURCE_PATHS_LIMIT then
    return true, string.format("%d sourcePaths", source_paths_count)
  end
  return false, nil
end

local function autobuild_off_for(root, folder, source_paths_count)
  return autobuild_decision(root, folder, source_paths_count)
end
M._autobuild_off_for = autobuild_off_for
M.autobuild_decision = autobuild_decision

local function list_contains(list, value)
  for _, v in ipairs(list or {}) do
    if v == value then
      return true
    end
  end
  return false
end

---Source paths for the jdt.ls project: paths are relative to module_root
---(no rebase, no lift). Aggregate modules additionally receive the Java/Kotlin
---roots discovered below their own directory, so multiple repos in one
---aggregate are all navigable from the same client.
---@param checkout string cache/index anchor
---@param module_root string jdt.ls client root
---@param sp table|nil planned { rel_paths, abs_paths }
---@param io_ table injected io
---@param opts table|nil { skip_java_roots_bfs = boolean }
---@return table|nil source paths relative to module_root
---@return table import exclusions
local function client_source_paths(checkout, module_root, sp, io_, opts)
  opts = opts or {}
  local cfg = S.deps.cfg()
  local exclusions = {}
  for _, p in ipairs(cfg._guard_exclusions or {}) do
    if not list_contains(exclusions, p) then
      exclusions[#exclusions + 1] = p
    end
  end
  local rel = nil
  if sp and sp.rel_paths then
    rel = {}
    for _, p in ipairs(sp.rel_paths) do
      rel[#rel + 1] = p
    end
  end
  if module_root == nil or module_root == "" then
    return rel, exclusions
  end
  local aggregates = {}
  if S.deps.aggregates_for then
    local ok, got = pcall(S.deps.aggregates_for, checkout)
    if ok and type(got) == "table" then
      aggregates = got
    end
  end
  local aggregate = false
  for _, entry in ipairs(aggregates) do
    if pathutil.normalize(entry.abs or "") == pathutil.normalize(module_root) then
      aggregate = true
      break
    end
  end
  if aggregate and S.deps.java_roots_for then
    local ok, roots = pcall(
      S.deps.java_roots_for,
      checkout,
      module_root,
      io_,
      { skip_bfs = opts.skip_java_roots_bfs == true }
    )
    if ok and type(roots) == "table" then
      for _, abs in ipairs(roots) do
        local r = agg_roots.canonical_rel(abs, module_root, io_)
        if r ~= nil and r ~= "" and not list_contains(rel or {}, r) then
          rel = rel or {}
          rel[#rel + 1] = r
        end
        if sp then
          sp.abs_paths = sp.abs_paths or {}
          if not list_contains(sp.abs_paths, abs) then
            sp.abs_paths[#sp.abs_paths + 1] = abs
          end
        end
      end
    end
  end
  return rel, exclusions
end

-- -------------------------------------------------- jdt.ls apply path --
-- Shared by the scan (client up / deferred attach) and the warm-restart
-- re-apply: live fragment push (referencedLibraries only — see the
-- jdtls_channel header for why sourcePaths never ride this channel) +
-- the retrying source-path command sync + the crash probe.

local function client_root_dir(client)
  if client.config and client.config.root_dir then
    return client.config.root_dir
  end
  if client.workspace_folders and client.workspace_folders[1] then
    return client.workspace_folders[1].name
  end
  return nil
end

---Normalize a pinned window scope. pathutil.normalize("") is ".", so the
---"no scope pinned" case keeps an explicit empty string (it must not
---collapse into a fake relative scope).
local function push_scope(sess)
  local folder = sess and sess.folder
  if folder == nil or folder == "" then
    return ""
  end
  return pathutil.normalize(folder)
end

---Composite identity for the pushed-source record. The persisted key carries
---(checkout, module_root, client_root); the "v3\0" prefix deliberately
---excludes v1/v2 records, which cannot identify a two-level workspace and
---must never be used to diff source roots.
---@return table { scope, client_root, persisted_key, sig_key }
local function push_identity(checkout, module_root, sess, client)
  local scope = push_scope(sess)
  local raw_root = client_root_dir(client)
  local client_root = (raw_root == nil or raw_root == "") and "" or pathutil.normalize(raw_root)
  local persisted_key = "v3\0"
    .. pathutil.normalize(checkout)
    .. "\0"
    .. pathutil.normalize(module_root)
    .. "\0"
    .. client_root
  return {
    scope = scope,
    client_root = client_root,
    persisted_key = persisted_key,
    sig_key = tostring(client.id) .. "\0" .. persisted_key,
  }
end

-- one source-cycle per jdt.ls client per nvim session: the empty-jar
-- window costs a few seconds of jar-only resolution, so it must not
-- repeat on every rescan / re-apply
local cycle_done = {}

---Drop cycle flags for clients that have exited. jdt.ls ids are only unique
---within a session and every heal/restart allocates a new one; without this
---the table grows once per restart for the whole nvim session.
local function prune_cycle_done(current_id)
  if not (vim and vim.lsp and vim.lsp.get_clients) then
    return
  end
  local ok, clients = pcall(vim.lsp.get_clients, { name = "jdtls" })
  if not ok or type(clients) ~= "table" then
    return
  end
  local live = { [current_id] = true }
  for _, c in ipairs(clients) do
    live[c.id] = true
  end
  for id in pairs(cycle_done) do
    if not live[id] then
      cycle_done[id] = nil
    end
  end
end

local function apply_to_client_impl(root_arg, sess, client)
  local deps = S.deps
  local checkout = sess.checkout or pathutil.normalize(root_arg)
  local module_root = sess.module_root or sess.folder or pathutil.normalize(root_arg)
  local root = checkout -- store/notifications stay keyed by checkout
  local dir = client_root_dir(client)
  if dir == nil or pathutil.normalize(dir) ~= pathutil.normalize(module_root) then
    log(
      string.format(
        "[aosp-nav] refusing apply: client root %s does not match module_root %s",
        tostring(dir),
        tostring(module_root)
      )
    )
    return
  end
  local identity = push_identity(checkout, module_root, sess, client)
  sess.applied_clients = sess.applied_clients or {}
  -- One claim per (client, module_root): two strictly bound clients in one
  -- checkout must never steal each other's apply.
  sess.applied_clients[client.id .. "\0" .. pathutil.normalize(module_root)] = true
  prune_cycle_done(client.id)
  -- One monotonically increasing token per apply. Every async continuation
  -- spawned below (push cycle, stale-root removal, heal) captures it and
  -- bails if a newer apply superseded this one. Without it a recreate or a
  -- re-selection left old callbacks alive, which wrote stale records and
  -- re-ran removals against the wrong client.
  sess.apply_gen = (sess.apply_gen or 0) + 1
  local gen = sess.apply_gen
  local function still_current()
    if S.sessions[module_root] ~= sess or sess.apply_gen ~= gen then
      return false
    end
    -- Single-client gate: a client explicitly replaced by a different AOSP
    -- scope must self-disable its in-flight callbacks. A plain active-id
    -- mismatch (multiple attaches in one harness) does NOT disable anything.
    if client_gate.is_superseded(client.id) then
      return false
    end
    return true
  end

  if not still_current() then
    return
  end

  -- Live sourcePaths must be RELATIVE TO THE CLIENT ROOT: jdt.ls rejects
  -- absolute entries and resolves relative ones against its own project
  -- root (InvisibleProjectImporter.getSourcePaths). Roots outside the
  -- client root cannot be injected that way — they keep jar navigation.
  local sp_rel = nil
  local skipped = 0
  if sess.source_paths and dir then
    local base = pathutil.normalize(module_root)
    sp_rel = {}
    -- Neovim canonicalizes buffer names, so the LSP document URI is the real
    -- path while a scanned source root may keep the checkout's alias prefix.
    -- jdt.ls matches by path string, so resolve each root to the document's
    -- form before rebasing it to the client root (see canonical_rel).
    local io_ = { realpath = fs.realpath }
    for _, abs in ipairs(sess.source_paths.abs_paths) do
      local rel = agg_roots.canonical_rel(abs, base, io_)
      if rel == nil then
        skipped = skipped + 1
      else
        -- the client root itself is a valid source root (jdt.ls resolves
        -- "." against it); only genuinely outside roots are skipped
        if rel == "" then
          rel = "."
        end
        if not vim.tbl_contains(sp_rel, rel) then
          sp_rel[#sp_rel + 1] = rel
        end
      end
    end
    if #sp_rel == 0 then
      sp_rel = nil
    end
  elseif sess.source_paths then
    skipped = #sess.source_paths.abs_paths
  end
  -- The cycle is an ordering heal for projects created WITHOUT source roots
  -- (cold cache). When the start fragment already carried them
  -- (initializationOptions), jdt.ls built the project sources-first, so
  -- re-sending an empty-jar classpath would just rebuild it twice for
  -- nothing. A genuinely different source set still lands on the heal below
  -- (classpath_misses_source_roots -> recreate).
  local init_java = client.config
    and client.config.init_options
    and client.config.init_options.settings
    and client.config.init_options.settings.java
  local init_sp = init_java and init_java.project and init_java.project.sourcePaths
  local start_had_sources = type(init_sp) == "table" and #init_sp > 0
  -- What the project's classpath currently reflects. A scan after the user
  -- picks more modules produces a DIFFERENT set, and the live push only
  -- appends source entries BEHIND the jars: without a new cycle the jar
  -- keeps winning type resolution and the jump never switches to source.
  -- So the start-up skip only covers "same set the project was built with";
  -- any change re-runs the ordering heal.
  local function sp_signature(list)
    if not list then
      return nil
    end
    local copy = {}
    for i, v in ipairs(list) do
      copy[i] = v
    end
    table.sort(copy)
    return table.concat(copy, "\n")
  end
  local sig = sp_signature(sp_rel)
  local sig_key = identity.sig_key
  local persisted_key = identity.persisted_key
  local pushed_sig = S.sp_pushed[sig_key]
  local sp_changed = pushed_sig ~= nil and sig ~= nil and pushed_sig ~= sig
  -- source-only has no jar set to order and must not consume the one-shot
  -- heal token: when out/ comes back, the real jar push still needs it. It
  -- also must NOT send an explicit empty jar list — that is the heal's
  -- "drop every CPE_LIBRARY" step and would wipe the user's classpath.
  local source_only = sess.phase == "source-only"
  local want_cycle = not source_only
    and sp_rel ~= nil
    and (sp_changed or (not cycle_done[client.id] and not start_had_sources))
  if want_cycle then
    cycle_done[client.id] = true
  end
  S.sp_pushed[sig_key] = sig

  -- Roots we pushed LAST time but the new plan dropped. jdt.ls never
  -- retracts CPE_SOURCE entries on its own (the preference listener is
  -- edge-triggered, the cycle only reorders), so a shrunken selection keeps
  -- resolving types into source views for the removed modules. Only roots
  -- from OUR pushed-set record may be removed: the project's .classpath can
  -- also carry entries the user configured outside this plugin, and a full
  -- classpath diff would wrongly delete those. The record survives client
  -- rebuilds and nvim restarts through the per-root store.
  local dir_key = identity.client_root ~= "" and identity.client_root or nil
  local prev_list = S.sp_pushed_lists[sig_key]
  -- The in-memory record is client-specific (fresh client id on restart);
  -- the store record is shared across client ids but keyed by the v2
  -- (scope, client root) pair. A missing record means "nothing to diff",
  -- never "the project had every root and the plan dropped them all".
  if prev_list == nil and dir_key ~= nil and S.deps and S.deps.store then
    local st = S.deps.store:load(root)
    prev_list = st.sp_pushed and st.sp_pushed[persisted_key] or nil
  end
  local extras = {}
  -- guard: a session WITHOUT a source-path plan (cache edge) must not look
  -- like "the plan dropped everything" — that would remove every pushed root
  if prev_list ~= nil and sess.source_paths ~= nil then
    local current = {}
    for _, v in ipairs(sp_rel or {}) do
      current[v] = true
    end
    for _, v in ipairs(prev_list) do
      if not current[v] then
        extras[#extras + 1] = v
      end
    end
  end

  sess.sp_push = {
    client_root = dir,
    rel = sp_rel and #sp_rel or 0,
    skipped = skipped,
    stale = #extras,
    mode = sp_rel == nil and "jars-only" or (want_cycle and "cycle" or "plain"),
  }
  log(
    string.format(
      "[aosp-nav] live push to %s: %d jar(s), %d source root(s) relative to the client root, %d outside (jar-only)%s%s",
      tostring(dir),
      #(sess.jars or {}),
      sess.sp_push.rel,
      skipped,
      want_cycle and ", source cycle (ordering heal)" or "",
      #extras > 0 and string.format(", %d stale root(s) to remove", #extras) or ""
    )
  )

  -- Removal record: written only AFTER the removals settle, and decided on
  -- the classpath FILE (not the command results) — a crash, a hang or a
  -- silently dropped command may still be applied (or not) by the server
  -- after the callback. Extras still present in the file stay in the
  -- record, so the next apply recomputes the same extras and retries.
  -- Recording earlier could forget stale roots forever.
  local function record_pushed(list)
    table.sort(list)
    S.sp_pushed_lists[sig_key] = list
    if dir_key ~= nil and S.deps and S.deps.store then
      S.deps.store:update(root, function(st)
        st.sp_pushed = st.sp_pushed or {}
        st.sp_pushed[persisted_key] = list
        return st
      end)
    end
  end

  -- Heal is serialized AFTER the removal chain settles. Scheduling it in
  -- parallel (the old code fired it 6 s in regardless) made it read the
  -- .classpath mid-removal / mid-cycle: the transient "roots behind jars"
  -- state triggered a recreate, which swapped the client and invalidated the
  -- in-flight removal record — the reason re-adding Wifi stayed stuck at 28.
  -- In-place verification after the removal chain settles. VSCode never
  -- recreates the JVM for a classpath mismatch: an ordering / missing-root
  -- problem is repaired with another source cycle, and a different jar set
  -- is left for the next explicit reload (which reads the start fragment).
  -- No path from here stops the client.
  local function schedule_heal(expected_gen)
    if sp_rel == nil or not (vim and vim.defer_fn) then
      return
    end
    if not still_current() or sess.apply_gen ~= expected_gen then
      return
    end
    vim.defer_fn(function()
      -- A newer apply (or a new client attached after a heal/recreate) owns
      -- the classpath now; this callback must not cycle it a second time.
      if
        not still_current()
        or sess.apply_gen ~= expected_gen
        or jdtls_channel.client_for(module_root) ~= client
      then
        return
      end
      local xml = jdtls_channel.invisible_classpath_xml(client, dir)
      local reason = jdtls_channel.classpath_stale_reason(xml, sp_rel, sess.jars)
      if reason == "roots" or reason == "order" then
        log(
          string.format(
            "[aosp-nav] jdt.ls classpath %s: re-running the source cycle (no restart)",
            tostring(reason)
          )
        )
        jdtls_channel.push_with_source_cycle(client, sess.jars, sp_rel, { cycle = true })
      elseif reason == "jars" and not sess.jar_heal_done then
        -- A plain re-push is a NO-OP on a reused Eclipse workspace: the start
        -- fragment already carried this exact jar list, so jdt.ls sees no
        -- preference change and never runs updateBinaries. Reproduced with a
        -- real jdt.ls: 301-jar .classpath stayed at 301 after an identical
        -- push, then updated to 304 (with the AIDL impl jar) after the
        -- empty -> full source cycle. Force that edge here; no client restart.
        sess.jar_heal_done = true
        log("[aosp-nav] jdt.ls jar set differs from the plan; emptying and re-pushing the jar list")
        jdtls_channel.push_with_source_cycle(client, sess.jars, sp_rel, { cycle = true })
      elseif reason == "jars" then
        log(
          "[aosp-nav] jdt.ls jar set still differs from the plan; keeping the running server "
            .. "(an explicit reload applies the start fragment)"
        )
      end
    end, 6000)
  end

  -- A shrink the server refuses to retract stays in the pushed-set record
  -- and is retried on the next apply. After two rounds, tell the user once
  -- how to force a fresh project; never stop the JVM behind their back.
  sess.removal_attempts = sess.removal_attempts or {}
  local MAX_REMOVAL_ROUNDS = 2
  -- A diff this large is not a module-selection shrink: it is a record from
  -- another window scope (or a corrupted/legacy plan). Serial removals cost
  -- ~150 ms each and churn a classpath we did not build. Keep the running
  -- client and let the user reload explicitly instead.
  local MAX_EXTRAS = 16
  local function report_stuck_removal()
    log(
      "[aosp-nav] stale source roots survive; keeping the running jdt.ls "
        .. "and retrying on the next apply (use :Aosp! to reload explicitly)"
    )
    if S.deps.notify and notified_once(root, "source-removal-stuck") then
      pcall(
        S.deps.notify,
        "[aosp-nav] jdt.ls kept some removed source roots. "
          .. "Navigation may still jump into their sources; run :Aosp! to reload the project explicitly."
      )
    end
  end

  local function schedule_removals()
    if #extras > MAX_EXTRAS then
      log(
        string.format(
          "[aosp-nav] %d stale source roots under scope %s exceed the %d-root limit; "
            .. "skipping bulk removal and keeping jdt.ls running (use :Aosp! to reload after a scope change)",
          #extras,
          identity.scope == "" and "(default)" or identity.scope,
          MAX_EXTRAS
        )
      )
      if S.deps.notify and notified_once(root, "source-removal-limit") then
        pcall(
          S.deps.notify,
          string.format(
            "[aosp-nav] A scope change left %d source roots unmanaged; keeping the running jdt.ls. "
              .. "Run :Aosp! to reload the project explicitly.",
            #extras
          )
        )
      end
      -- Record the roots actually pushed this time so the unremovable stale
      -- entries do not stay in the persisted record and trigger the same
      -- warning / heal on every subsequent live push.
      if sp_rel ~= nil then
        record_pushed(sp_rel)
      end
      schedule_heal(gen)
      return
    end
    if #extras == 0 or dir == nil or not (vim and vim.defer_fn) then
      if sp_rel ~= nil and dir_key ~= nil then
        record_pushed(sp_rel)
      end
      schedule_heal(gen)
      return
    end
    local abs_paths = {}
    for i, rel in ipairs(extras) do
      abs_paths[i] = pathutil.join(dir, rel)
    end
    local round = (sess.removal_attempts[persisted_key] or 0) + 1
    sess.removal_attempts[persisted_key] = round
    log(
      string.format(
        "[aosp-nav] removing %d stale source root(s) (round %d/%d): %s",
        #extras,
        round,
        MAX_REMOVAL_ROUNDS,
        table.concat(extras, ", ")
      )
    )
    -- let the push (and its cycle's second step) settle first: the removals
    -- must not race the UpdateClasspathJob rewrites
    vim.defer_fn(function()
      if not still_current() or jdtls_channel.client_for(module_root) ~= client then
        return
      end
      jdtls_channel.remove_source_paths(client, abs_paths, {
        timeout_ms = jdtls_channel.REMOVE_RESPONSE_TIMEOUT_MS,
        per_call = function(p, ok, err)
          if not ok then
            log(
              string.format(
                "[aosp-nav] removeFromSourcePath failed for %s (%s); it stays in the pushed-set record and the next apply retries",
                p,
                tostring(err)
              )
            )
          end
        end,
        on_done = function(failed)
          local failed_rel = {}
          for i, abs in ipairs(abs_paths) do
            for _, p in ipairs(failed) do
              if p == abs then
                failed_rel[#failed_rel + 1] = extras[i]
                break
              end
            end
          end
          -- the record must describe the classpath FILE, not the command
          -- results: a hung removal may still be applied (or not) by the
          -- server after the callback. Decide once the server settled.
          vim.defer_fn(function()
            if not still_current() or jdtls_channel.client_for(module_root) ~= client then
              return
            end
            local xml = jdtls_channel.invisible_classpath_xml(client, dir)
            if xml == nil then
              -- nothing to verify against: trust the command results
              local failed_set = {}
              for _, rel in ipairs(failed_rel) do
                failed_set[rel] = true
              end
              record_pushed(jdtls_channel.removal_record(sp_rel, extras, function(rel)
                return failed_set[rel] == true
              end))
              if round >= MAX_REMOVAL_ROUNDS and #failed_rel > 0 then
                report_stuck_removal()
              else
                schedule_heal(gen)
              end
              return
            end
            if jdtls_channel.classpath_misses_source_roots(xml, sp_rel, nil) then
              log(
                "[aosp-nav] source roots behind the jars after the removal: re-running the source cycle"
              )
              jdtls_channel.push_with_source_cycle(client, sess.jars, sp_rel, {
                cycle = true,
                on_done = function()
                  -- the cycle rewrite carries exactly the plan's roots
                  if still_current() and sp_rel ~= nil then
                    record_pushed(sp_rel)
                  end
                  schedule_heal(gen)
                end,
              })
              return
            end
            -- Removal outcome: a root is KEPT in the pushed-set record only
            -- when it is still on the classpath AND the command did not
            -- report success. A successful removeFromSourcePath is trusted
            -- even if the file read raced its rewrite; a failed/hung command
            -- is kept UNLESS the file proves the server applied it anyway
            -- (the live bug: the command never answers but jdt.ls applies it).
            local failed_set = {}
            for _, rel in ipairs(failed_rel) do
              failed_set[rel] = true
            end
            local still_present = {}
            for _, rel in ipairs(extras) do
              if failed_set[rel] then
                -- command failed/timed out: keep it only if the file still
                -- carries the root. misses_source_roots == false means the
                -- root IS present, so the server did not remove it.
                if jdtls_channel.classpath_misses_source_roots(xml, { rel }, nil) == false then
                  still_present[rel] = true
                end
                -- misses == true: the server applied it despite the hang -> drop
              end
              -- command succeeded: drop from the record (trust the result)
            end
            record_pushed(jdtls_channel.removal_record(sp_rel, extras, function(rel)
              return still_present[rel] == true
            end))
            if round >= MAX_REMOVAL_ROUNDS and next(still_present) ~= nil then
              report_stuck_removal()
            else
              schedule_heal(gen)
            end
          end, 2500)
        end,
      })
    end, want_cycle and 1000 or 2000)
  end

  -- source-only: jars=nil keeps referencedLibraries out of the live fragment,
  -- so jdt.ls keeps whatever classpath it already has. NOTE: the Lua idiom
  -- `source_only and nil or sess.jars` would fall back to the empty table
  -- (nil is falsey) and wipe it — use an explicit branch.
  local push_jars = sess.jars
  if source_only then
    push_jars = nil
  end
  jdtls_channel.push_with_source_cycle(client, push_jars, sp_rel, {
    cycle = want_cycle,
    on_done = schedule_removals,
  })

  -- crash probe (after the injection so messages do not mix). Skipped in
  -- source-only: a degraded apply can be re-run on every BufEnter; a
  -- "no new crash" probe would zero a real OOM counter (threshold 2) and a
  -- genuinely broken workspace would never be rebuilt.
  local cmd = source_only and {} or (client.config and client.config.cmd or {})
  local data_dir = nil
  for i, a in ipairs(cmd) do
    if a == "-data" and cmd[i + 1] then
      data_dir = cmd[i + 1]
      break
    end
  end
  if data_dir then
    local ok_probe, probe = pcall(crash_signals.probe_jdtls_crash, data_dir, fs.io())
    if not ok_probe then
      log(string.format("[aosp-nav] jdt.ls crash probe failed: %s", tostring(probe)))
    else
      -- `newest_ms` is the OOM entry's own timestamp (or a heap dump mtime),
      -- never .metadata/.log's mtime. Old OOM lines stay in the 1MiB tail
      -- forever, so a healthy start must NOT count as a new crash: without
      -- this check two healthy restarts used to schedule a workspace clean
      -- and delete a perfectly good index.
      local tracked = deps.store:global_load().crash_oom_counts or {}
      local rec = tracked[data_dir]
      local newest = (probe and probe.newest_ms) or 0
      local is_new_crash = probe ~= nil
        and probe.confirmed
        and crash_signals.is_new_crash(rec, newest)
      if is_new_crash then
        log(string.format("[aosp-nav] jdt.ls crash evidence in %s: %s", data_dir, probe.evidence))
        -- Count consecutive crashes per workspace. A single OOM is left to
        -- Eclipse's Background Indexer Crash Recovery (the index survives);
        -- only a workspace that crashes again right after recovery is
        -- re-imported from scratch (see crash_signals.record_crash_event).
        local counted, repeated, count = false, false, 0
        pcall(function()
          deps.store:global_update(function(g)
            g, counted, repeated = crash_signals.record_crash_event(g, data_dir, newest)
            local updated = (g.crash_oom_counts or {})[data_dir]
            count = updated and updated.count or 0
            return g
          end)
        end)
        if counted then
          log(
            string.format(
              "[aosp-nav] eclipse guard: consecutive OOM #%d on %s%s",
              count,
              data_dir,
              repeated and " -> clean scheduled for the next start"
                or " (crash recovery keeps the index)"
            )
          )
        end
        local gstate = deps.store:load(root)
        if (gstate.crash_prompted_at or 0) < newest then
          deps.store:update(root, function(st)
            st.crash_prompted_at = newest
            return st
          end)
          if deps.notify then
            deps.notify(
              string.format(
                "[aosp-nav] The Java language server left crash evidence (%s). Raise its heap "
                  .. "(-Xmx8g for a full AOSP tree with source roots) — aosp-nav does not change "
                  .. "that setting. %s",
                probe.evidence,
                repeated
                    and "It has now crashed twice in a row, so the workspace is re-imported on the next start."
                  or "The next start reuses the existing workspace; a second crash rebuilds it."
              )
            )
          end
        end
      elseif rec ~= nil then
        -- Only stale evidence (or a clean probe): this start recovered, so
        -- the consecutive counter must not leak into the next real crash.
        pcall(function()
          deps.store:global_update(function(g)
            return crash_signals.reset_crash_count(g, data_dir)
          end)
        end)
      end
    end
  end
end

---A failed jdt.ls apply means the classpath was never delivered. Report it
---here, inside the readiness callback: jdtls_channel.mark_ready wraps every
---waiter in its own pcall, so an error thrown from apply_to_client_impl can
---never reach the queue normalizer. `apply_failed` also keeps _scan_root's
---status tail from overwriting this with "ready".
local function report_apply_failure(root, sess, err)
  log("[aosp-nav] jdt.ls apply failed: " .. tostring(err))
  sess.apply_failed = tostring(err)
  if S.sessions[sess.module_root or sess.folder or root] == sess then
    sess.phase = "failed"
  end
  if S.deps.status then
    S.deps.status.set(root, "failed", 0)
    S.deps.status.set_blocked(guard.get_blocked_count())
  end
  if S.deps.notify and notified_once(root, "scan-failed") then
    pcall(
      S.deps.notify,
      "[aosp-nav] jdt.ls apply failed for "
        .. root
        .. ": "
        .. tostring(err):match("^[^\n]*")
        .. " — run :AospRescan to retry, or :Aosp then L for the log."
    )
  end
end

-- VSCode waits for redhat.java's serverReady() before it touches the
-- running session. LspAttach is too early on a big tree: the invisible
-- project is still being imported and commands sent then can be dropped.
-- Gate the whole apply here (not inside the impl) so the readiness callback
-- runs the delivery exactly once instead of re-entering the gate.
apply_to_client = function(root, sess, client)
  -- Mark the client as claimed now: several FileType/attach events can
  -- arrive before ServiceReady, and each would otherwise queue a delivery.
  sess.applied_clients = sess.applied_clients or {}
  sess.applied_clients[client.id .. "\0" .. pathutil.normalize(
    sess.module_root or sess.folder or root
  )] =
    true
  jdtls_channel.when_ready(client, function()
    local ok, err = pcall(apply_to_client_impl, root, sess, client)
    if not ok then
      report_apply_failure(root, sess, err)
    end
  end)
end

---A jdt.ls attach re-applies exactly ONE settled session: the one keyed by
---the client's module_root. There is no registry scan and no lifted ancestor;
---a foreign client root simply has no session here.
register_attach_reapply = function()
  if attach_reapply_registered then
    return
  end
  attach_reapply_registered = true
  jdtls_channel.on_jdtls_attach(function(client)
    local dir = client_root_dir(client)
    if dir == nil then
      return
    end
    dir = pathutil.normalize(dir)
    local sess = S.sessions[dir]
    if sess == nil or sess.checkout == nil or sess.module_root ~= dir then
      return
    end
    if
      settled(sess)
      and sess.jars ~= nil
      and not (sess.applied_clients and sess.applied_clients[client.id .. "\0" .. dir])
    then
      log("[aosp-nav] jdt.ls attached again; re-applying the live push for " .. dir)
      local ok, err = pcall(apply_to_client, sess.checkout, sess, client)
      if not ok then
        log("[aosp-nav] warm re-apply failed: " .. tostring(err))
      end
    end
  end)
end

-- Version of the derived start-settings fragment stored on disk. Bump when
-- build_settings() changes shape so old fragments are never replayed.
-- v5 invalidates v4 fallback fragments whose sourcePaths were not stabilized
-- across own-out and backup-index states.
-- v6 invalidates v5 fallback fragments: fallback now injects the whole backup
-- jar list instead of replaying a closure over the checkout's own index, so
-- old v5 fragments (including the truncated 159-jar fallback) must not replay.
local SETTINGS_CACHE_VERSION = 6

local function sorted_copy(list)
  local out = {}
  for _, v in ipairs(list or {}) do
    out[#out + 1] = v
  end
  table.sort(out)
  return out
end

---Fingerprint of every CHEAP input shared by all window scopes of a root.
---The expensive inputs (soong index, jar closure, auto-selected module roots)
---are deterministic functions of these plus the build stamp, so a key hit
---means a previously derived fragment is reusable without decoding the
---~60 MB index on the cold-open path. `cache_ok` captures jar-cache validity:
---an invalid jar cache must still produce the start-only fragment (no jars).
---The async eclipse-guard `rg` scan reports the same pattern SET in a
---different order on each process, so exclusions are hashed sorted.
local function settings_base_key(root, cfg, fhash, stamp, cache_ok, fallback_sig)
  local ok, encoded = pcall(json.encode, {
    version = SETTINGS_CACHE_VERSION,
    root = root,
    filters = fhash,
    stamp = stamp,
    cache_ok = cache_ok and true or false,
    fallback_sig = fallback_sig,
    guard = sorted_copy(cfg._guard_exclusions),
    source_roots = cfg.source_roots or {},
  })
  if not ok then
    return nil
  end
  return hash.djb2(encoded)
end

---One scope = (workspace folder, jdt.ls client root, explicit module picks).
---A single checkout can host many scopes (Wifi / Connectivity / frameworks),
---so the cache keeps one fragment per scope instead of invalidating the whole
---file when the user opens a historic file from another module.
local function settings_scope_key(checkout, module_root, modules)
  local ok, encoded = pcall(json.encode, {
    layout = "module-root-v1",
    checkout = pathutil.normalize(checkout),
    module_root = pathutil.normalize(module_root),
    folder = pathutil.normalize(module_root),
    client_root = pathutil.normalize(module_root),
    modules = sorted_copy(modules),
  })
  if not ok then
    return nil
  end
  return hash.djb2(encoded)
end

---Read the derived fragment for one scope, written by a previous session.
---One file per scope: a warm scope reads only its own ~100 KB fragment, not
---the whole 8-scope MRU document. The store's process cache keeps a repeated
---lookup inside one nvim from decoding even that file again.
---
---v2 records also carry the jar list and the absolute source roots so the
---async scan can restore a settled session without re-deriving them. A v1
---record has neither the version nor those fields and is a miss: the next
---derivation writes a v2 record and the upgrade costs one cold re-plan.
---@return table|nil record { key, scope, version, settings, jars, sp, mod, seed }
local function cached_start_settings(root, base, scope)
  if base == nil or scope == nil or not S.deps or not S.deps.store then
    return nil
  end
  local store = S.deps.store
  if type(store.read_settings) ~= "function" then
    return nil
  end
  local ok, c = pcall(store.read_settings, store, root, scope)
  if
    not ok
    or type(c) ~= "table"
    or c.version ~= SETTINGS_CACHE_VERSION
    or c.key ~= base
    or c.scope ~= scope
    or type(c.settings) ~= "table"
    or type(c.jars) ~= "table"
    or type(c.sp) ~= "table"
  then
    return nil
  end
  return c
end

---Persist one derived fragment. No read-modify-write: the store prunes old
---scope files itself, so writing never re-encodes every other scope.
---jars and sp are the already-derived live-push inputs; they let a later
---scan restore the session from this fragment without decoding the index
---or recomputing the jar plan again.
local function save_start_settings(root, base, scope, settings, jars, sp, extras)
  if base == nil or scope == nil or not S.deps or not S.deps.store then
    return
  end
  local store = S.deps.store
  if type(store.write_settings) ~= "function" then
    return
  end
  pcall(store.write_settings, store, root, {
    key = base,
    scope = scope,
    checkout = pathutil.normalize(root),
    module_root = pathutil.normalize(extras and extras.module_root or root),
    settings = settings,
    jars = jars or {},
    sp = sp or {},
    mod = extras and extras.mod or {},
    seed = extras and extras.seed == true,
    pmode = extras and extras.pmode or "cached",
    skipped_outside = extras and extras.skipped_outside or 0,
    dropped = extras and extras.dropped or 0,
    rescued = extras and extras.rescued or 0,
    unmapped = extras and extras.unmapped or {},
    starved = extras and extras.starved or 0,
  }, scope)
end
M._save_start_settings = save_start_settings
M._cached_start_settings = cached_start_settings

---Compact-index disk IO for one root (see jar/index_cache). Plain-Lua
---callers without a store simply skip the disk cache and decode the JSON.
---The one-time encode of a freshly decoded index is sliced across idle ticks
---(256 modules per turn) so it never monopolizes the editor main thread.
local function compact_index_opts(root)
  local store = S.deps and S.deps.store
  if not store or type(store.read_index) ~= "function" or type(store.write_index) ~= "function" then
    return nil
  end
  return {
    compact_read = function()
      return store:read_index(root)
    end,
    compact_schedule = function(index, stamps)
      if vim == nil or type(vim.defer_fn) ~= "function" then
        return
      end
      local ok, step, result = pcall(function()
        local ic = require("aosp-nav.jar.index_cache")
        return ic.encoder(index, stamps)
      end)
      if not ok then
        return
      end
      local function slice()
        local done = step(256)
        if done then
          local text = result()
          if text then
            pcall(store.write_index, store, root, text)
          end
        else
          vim.defer_fn(slice, 0)
        end
      end
      vim.defer_fn(slice, 0)
    end,
  }
end

---SourcePaths may reuse the checkout's last compact index after out is removed.
---Jar closure callers always use compact_index_opts directly (strict stamps).
local function source_index_opts(root, allow_stale)
  local opts = compact_index_opts(root)
  if opts == nil or allow_stale ~= true then
    return opts
  end
  local source_opts = {}
  for k, v in pairs(opts) do
    source_opts[k] = v
  end
  source_opts.allow_stale_compact = true
  return source_opts
end

---Cheap inputs shared by the start-settings decision and the derivation.
---Nothing here touches the soong index: stats, small JSON reads and the
---(memoized) symlink map only.
local function settings_inputs(checkout, module_root)
  checkout, module_root = pair(checkout, module_root)
  local cfg = S.deps.cfg()
  local ex = config_mod.effective_exclusions(cfg, defaults_mod.defaults)
  local fhash = cache_model.filters_hash(ex)
  local cache = S.deps.store:read_cache(checkout)
  local stamp = build_stamp(checkout)
  local fb_sig = active_fallback_sig()
  local cache_ok = cache ~= nil
    and cache_model.is_cache_valid(cache, cache_model.CACHE_VERSION, fhash, stamp, fb_sig)
  local jars = cache_ok and cache.jars or nil
  if jars ~= nil and #jars == 0 then
    jars = nil
  end
  local folder = effective_folder_for(checkout, module_root)
  local root_window = folder ~= nil
    and pathutil.relative(pathutil.normalize(folder), pathutil.normalize(checkout)) == ""
  local modules = nil
  local explicit = nil
  if folder ~= nil then
    explicit = module_selection.get(S.deps.store:load(checkout), checkout, folder)
    modules = explicit
    if modules == nil and root_window then
      -- root window: same derived defaults as the live scan (see _scan_root)
      modules = M.DEFAULT_ROOT_MODULES
    end
  end
  return {
    cfg = cfg,
    fhash = fhash,
    stamp = stamp,
    cache_ok = cache_ok,
    jars = jars,
    checkout = checkout,
    module_root = module_root,
    folder = folder,
    root_window = root_window,
    modules = modules,
    explicit = explicit,
    fallback_sig = fb_sig,
    jar_origin = cache_ok and cache.jar_origin or nil,
    base = settings_base_key(checkout, cfg, fhash, stamp, cache_ok, fb_sig),
    scope = settings_scope_key(checkout, module_root, modules),
  }
end

M._settings_inputs = settings_inputs

---The full fragment already available (settled session or disk cache), else
---nil. NEVER triggers a derivation: the jdt.ls start gate uses this to decide
---whether it may initialize now or must wait for the async scan.
function M.ready_settings(checkout, module_root)
  if not S.deps then
    return nil
  end
  checkout, module_root = pair(checkout, module_root)
  local sess = S.sessions[module_root]
  if sess and settled(sess) and sess.settings_fragment then
    return sess.settings_fragment
  end
  local I = settings_inputs(checkout, module_root)
  local cached = cached_start_settings(checkout, I.base, I.scope)
  return cached and cached.settings or nil
end

---Cheap START-ONLY fragment for a scope whose full fragment is not derived
---yet. Used while the async scan is running; the attach wrapper layers the
---full fragment onto the config before initialize (see guard_attach.wrap).
---Importer switches and exclusions must be present from the start: jdt.ls
---reads them once at initialize, and a stale jar cache must never withhold
---them (buildship would import the gradle/eclipse projects and suppress the
---invisible project). jars/sourcePaths arrive with the full fragment.
function M.start_only_settings(checkout, module_root)
  if not S.deps then
    return nil
  end
  checkout, module_root = pair(checkout, module_root)
  local I = settings_inputs(checkout, module_root)
  local io_ = fs.io()
  -- Aggregate java roots use the cached answer only: the cold start must not
  -- BFS a vendor tree on the FileType path.
  local rel, import_exclusions = client_source_paths(checkout, module_root, nil, io_, {
    skip_java_roots_bfs = true,
  })
  return jdtls_channel.build_settings(checkout, { source_paths = rel }, {
    import_exclusions = import_exclusions,
    autobuild_off = autobuild_off_for(checkout, module_root, rel and #rel or 0),
  })
end

---Sync settings fragment for the jdtls opts hook (cache-based, no scan).
---
---A cache hit (or a settled session) is O(small JSON read). A miss still
---derives the fragment synchronously for direct callers; the jdtls opts hook
---no longer takes this path on a cold scope (see M.start_only_settings).
---Returns the `java` settings table (never nil once the plugin is set up).
function M.cached_java_settings(checkout, module_root)
  if not S.deps then
    return nil
  end
  checkout, module_root = pair(checkout, module_root)
  local sess = S.sessions[module_root]
  if sess and settled(sess) and sess.settings_fragment then
    return sess.settings_fragment
  end
  local I = settings_inputs(checkout, module_root)
  local hit = cached_start_settings(checkout, I.base, I.scope)
  if hit then
    return hit.settings
  end
  local cfg, jars, folder, modules, root_window =
    I.cfg, I.jars, module_root, I.modules, I.root_window
  local base, scope = I.base, I.scope
  local io_ = fs.io()
  local load_index = function()
    return mi.load_index(
      checkout,
      log,
      io_.read_file,
      io_.decode,
      io_.stat,
      compact_index_opts(checkout)
    )
  end
  local source_load_index = function()
    return mi.load_index(
      checkout,
      log,
      io_.read_file,
      io_.decode,
      io_.stat,
      source_index_opts(checkout, I.jar_origin == "fallback")
    )
  end

  -- Source roots are relative to module_root; jars/index stay anchored at
  -- checkout. jdt.ls consumes these paths when it CREATES the project.
  local sp = nil
  if folder ~= nil then
    local ok, got = pcall(
      source_paths.collect_desired,
      cfg,
      checkout,
      folder,
      modules,
      io_,
      source_load_index,
      function() end,
      S.deps.current_file and S.deps.current_file(checkout) or nil
    )
    if ok then
      sp = got
    end
  end
  local eff_modules = (sp and sp.modules) or modules or {}
  local jar_selection = root_window and {} or eff_modules
  local plan = nil
  if jars ~= nil then
    local ok, p = pcall(
      jar_plan.compute_injected_jars,
      checkout,
      jar_selection,
      jars,
      function() end,
      {
        io = io_,
        folder = folder,
        import_exclusions = cfg._guard_exclusions or {},
        load_index = load_index,
        force_full_list = I.jar_origin == "fallback",
      }
    )
    if ok then
      plan = p
    end
  end
  local plan_jars = plan and plan.jars or nil
  local drop_candidates = plan and plan.modules or nil
  if plan ~= nil and plan.mode ~= "closure" then
    drop_candidates = eff_modules
  end
  if sp ~= nil and plan_jars ~= nil and drop_candidates and #drop_candidates > 0 then
    local injected = {}
    for _, m in ipairs(drop_candidates) do
      for _, r in ipairs(sp.rel_paths) do
        local rel_root = pathutil.relative(
          pathutil.normalize(checkout),
          pathutil.join(pathutil.normalize(folder), r)
        )
        if rel_root == m or (rel_root and rel_root:sub(1, #m + 1) == m .. "/") then
          injected[#injected + 1] = m
          break
        end
      end
    end
    plan_jars = jar_plan.drop_module_jars(
      plan_jars,
      checkout,
      injected,
      with_fallback_jar_root(generated_opts_for(load_index, injected), cfg)
    )
  end
  if plan_jars ~= nil then
    plan_jars = exit_filter.apply(plan_jars, checkout, cfg, log, {
      io = io_,
      jar_root = fallback_jar_root(cfg),
    })
    if plan ~= nil and plan.mode == "closure" then
      selector.apply_dir_priority(plan_jars, defaults_mod.defaults)
    end
  end

  local autobuild_off = autobuild_off_for(checkout, folder, sp and #sp.rel_paths or 0)
  local rel_paths, import_exclusions = client_source_paths(checkout, folder, sp, io_)
  local fragment = jdtls_channel.build_settings(checkout, {
    jars = plan_jars,
    source_paths = rel_paths,
  }, {
    import_exclusions = import_exclusions,
    autobuild_off = autobuild_off,
  })
  local explicit = folder and module_selection.get(S.deps.store:load(checkout), checkout, folder)
    or nil
  save_start_settings(checkout, base, scope, fragment, plan_jars or {}, sp and sp.abs_paths or {}, {
    module_root = folder,
    mod = plan and plan.modules or eff_modules or {},
    seed = root_window and explicit == nil,
    pmode = plan and plan.mode or "cached",
    skipped_outside = sp and sp.skipped_outside or 0,
    dropped = plan and plan.dropped or 0,
    rescued = plan and plan.rescued or 0,
    unmapped = plan and plan.unmapped or {},
    starved = plan and plan.starved or 0,
  })
  return fragment
end

-- ------------------------------------------------------------ the scan --

---The whole scan body runs as one coroutine (drain_queue spawns it).
---`checkout` anchors jars/cache/index; `module_root` is the session key and
---the jdt.ls sourcePath base.
function M._scan_root(checkout, module_root)
  if not S.deps then
    return
  end
  checkout, module_root = pair(checkout, module_root)
  local root = checkout -- all cache/index/status calls stay checkout-keyed
  local deps = S.deps
  local epoch = S.epoch or 0
  local sess = S.sessions[module_root]
    or {
      phase = "idle",
      jars = {},
      checkout = checkout,
      module_root = module_root,
      folder = module_root,
    }
  sess.checkout = checkout
  sess.module_root = module_root
  sess.folder = module_root
  S.sessions[module_root] = sess
  S.last_root = checkout
  local cfg = deps.cfg()
  if not cfg.enabled then
    -- The user turned the plugin off: never leave a stale "scanning" in the
    -- statusline. This runs before the ready/scanning short-circuit so an
    -- already-ready session is also reset when it gets disabled.
    sess.phase = "idle"
    if deps.status then
      deps.status.set(root, "idle", 0)
    end
    return
  end
  if sess.phase == "ready" or sess.phase == "scanning" then
    return
  end
  sess.phase = "scanning"
  -- A previous apply failure left this flag on the reused session object.
  -- Clear it at scan start so a successful retry can reach "ready" again.
  sess.apply_failed = nil
  if deps.status then
    deps.status.set(root, "scanning", 0)
  end
  local store = deps.store
  local defaults = defaults_mod.defaults
  local ex = config_mod.effective_exclusions(cfg, defaults)
  local fhash = cache_model.filters_hash(ex)
  local started_at = os.clock()

  -- ------------------------------------------------------ cache read --
  local jars = nil
  local from_cache = false
  local verify = nil
  local stats = nil
  local cache = store:read_cache(root)
  local stamp = build_stamp(root)
  local fallback_sig = active_fallback_sig()
  if
    cache
    and cache_model.is_cache_valid(cache, cache_model.CACHE_VERSION, fhash, stamp, fallback_sig)
  then
    verify = walk.verify_jars(cache.jars)
    if verify.missing == 0 then
      jars = cache.jars
      from_cache = true
      sess.jar_origin = cache.jar_origin or "own"
      sess.fallback_sig = cache.fallback_sig
      sess.source_only_stamp = stamp
    else
      log(
        string.format(
          "[aosp-nav] %s: %d/%d cached jar(s) no longer exist, rescanning",
          root,
          verify.missing,
          verify.checked
        )
      )
    end
  end

  -- ------------------------------------------- fragment fast path --
  -- A warm scope already owns an EXACT derived fragment: its base key covers
  -- filters + build stamp + jar-cache validity + guard exclusions + source
  -- roots, and its scope key covers folder + client root + module picks.
  -- Re-deriving it here used to block Neovim for 496-799 ms on every file
  -- open (index decode + jar plan + sourcePaths + linked roots). Restore the
  -- session from the record and skip straight to kotlin/apply/status.
  -- A miss (including a legacy v1 record) falls through to the full path.
  local fast = false
  local plan = nil
  if from_cache then
    local I = settings_inputs(checkout, module_root)
    local frag = cached_start_settings(checkout, I.base, I.scope)
    if frag and #frag.jars > 0 then
      jars = frag.jars
      sess.jars = jars
      sess.settings_fragment = frag.settings
      local base_folder = pathutil.normalize(I.folder or root)
      local rel_paths = {}
      for _, abs in ipairs(frag.sp) do
        local rel = pathutil.relative(base_folder, pathutil.normalize(abs))
        if rel ~= nil then
          rel_paths[#rel_paths + 1] = rel
        end
      end
      sess.source_paths = {
        abs_paths = frag.sp,
        rel_paths = rel_paths,
        skipped_outside = frag.skipped_outside or 0,
        modules = I.modules or {},
        module_source = "cached",
        third_party = 0,
      }
      sess.folder = module_root
      sess.checkout = checkout
      sess.module_root = module_root
      -- Recompute the "derived defaults" flag at scan time: an earlier
      -- cached_java_settings derivation may have been made under a different
      -- explicit selection, and the panel/tests rely on the live answer.
      sess.seeded_defaults = I.root_window and I.explicit == nil
      if deps.status then
        deps.status.set_scope(checkout, module_root)
      end
      -- A fragment written before the jar cache existed has no jar-plan
      -- mode; reconstruct it from the same cheap scope inputs the derivation
      -- used (root window keeps the full list, subtree builds a closure).
      local plan_mode = frag.pmode
      if plan_mode == nil or plan_mode == "" or plan_mode == "cached" then
        plan_mode = I.root_window and "fallback" or "closure"
      end
      plan = {
        -- Keep the derived mode (closure / fallback) so the panel and the
        -- rescan summary keep describing the jar list itself; the cache
        -- origin is recorded in meta.source and reason below.
        mode = plan_mode,
        jars = jars,
        modules = frag.mod or {},
        dropped = frag.dropped or 0,
        rescued = frag.rescued or 0,
        unmapped = frag.unmapped or {},
        starved = frag.starved or 0,
        expected = true,
        reason = "fragment-cache",
      }
      sess.plan = plan
      sess.meta = {
        at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
        source = "fragment-cache",
        ms = math.floor((os.clock() - started_at) * 1000),
        stats = stats,
        verify = verify,
      }
      fast = true
    end
  end

  -- Hoisted: the kotlin stage below needs the source-only flag even when
  -- the derivation block was skipped by the fragment fast path.
  local source_only = false

  if not fast then
    -- ------------------------------------------------------ scan miss --
    -- No out / no soong jars used to abort here with phase=failed, which
    -- starved sourcePaths, the Kotlin support files and the jdt.ls push. The
    -- tree is still a valid AOSP checkout (root detection never depended on
    -- out), so downgrade to source-only and continue the whole chain with an
    -- EMPTY jar list. Two rules keep this safe:
    --   * never write a jar cache (empty jars cannot pass is_cache_valid), and
    --     never delete an existing cache either — out may come back.
    --   * the live push carries jars=nil (no classpath change), never an empty
    --     jar list — see apply_to_client_impl.
    if jars == nil then
      local base_ok = fs.is_dir(pathutil.join(root, scanner.SOONG_BASES[1]))
        or fs.is_dir(pathutil.join(root, scanner.SOONG_BASES[2]))
      if not base_ok then
        -- make-era tree or no build outputs at all
        source_only = true
      else
        local engine = filters_mod.FilterEngine.new(ex, log)
        local scanned = async.await(function(cb)
          async.run(
            function()
              return scanner.scan_soong(root, defaults, engine, function(base)
                return walk.scan_jars(base, {
                  on_dirs = function(n)
                    if deps.status then
                      deps.status.set(root, "scanning", 0, string.format("%d dirs", n))
                    end
                  end,
                })
              end)
            end,
            cb,
            function(err)
              log("[aosp-nav] jar scan failed: " .. tostring(err))
            end
          )
        end)
        if scanned ~= nil then
          jars = scanned.jars
          stats = scanned.stats
        end
        if jars == nil or #jars == 0 then
          source_only = true
        end
      end
      -- Strict fallback: only when this checkout has ZERO target jars in its
      -- own out/. Never mix backup jars with a partial own build (different
      -- Android versions in one classpath would make type resolution order-
      -- dependent). A backup directory without a manifest has no signature
      -- and is ignored.
      local fb_hit = false
      if source_only and fallback_sig ~= nil then
        local fb = async.await(function(cb)
          async.run(
            function()
              return fallback_jars.scan(
                cfg.jar_fallback_dir,
                defaults,
                filters_mod.FilterEngine.new(ex, log),
                {
                  on_dirs = function(n)
                    if deps.status then
                      deps.status.set(root, "scanning", 0, string.format("%d backup dirs", n))
                    end
                  end,
                }
              )
            end,
            cb,
            function(err)
              log("[aosp-nav] backup jar scan failed: " .. tostring(err))
            end
          )
        end)
        if fb ~= nil and fb.jars and #fb.jars > 0 then
          jars = fb.jars
          stats = fb.stats
          fb_hit = true
          source_only = false
        end
      end
      -- :AospReset may have landed while the jar scan yielded above (or while
      -- the cache probe was pending). BEFORE any write-back: the old code only
      -- checked the epoch near the end, so a reset in this window let the dead
      -- coroutine write a fresh jar cache and resurrect status/notifications.
      if (S.epoch or 0) ~= epoch then
        return
      end
      if source_only then
        jars = {}
        sess.phase = "source-only"
        sess.source_only_stamp = stamp
        if deps.status then
          deps.status.set(root, "source-only", 0)
        end
        if deps.notify and notified_once(root, "source-only") then
          deps.notify(
            "[aosp-nav] no build outputs found; source-only mode — module sources are navigable, "
              .. "build the tree (lunch + m) for cross-module jar navigation."
          )
        end
      elseif fb_hit then
        sess.phase = "fallback"
        sess.source_only_stamp = stamp
        sess.fallback_sig = fallback_sig
        sess.jar_origin = "fallback"
        selector.apply_dir_priority(jars, defaults)
        store:write_cache(root, {
          version = cache_model.CACHE_VERSION,
          filters_hash = fhash,
          generated_at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
          jars = jars,
          build_mtime_ms = stamp,
          jar_origin = "fallback",
          fallback_sig = fallback_sig,
        })
      else
        sess.jar_origin = "own"
        selector.apply_dir_priority(jars, defaults)
        store:write_cache(root, {
          version = cache_model.CACHE_VERSION,
          filters_hash = fhash,
          generated_at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
          jars = jars,
          build_mtime_ms = stamp,
          jar_origin = "own",
          fallback_sig = nil,
        })
      end
    end

    -- ----------------------------------------------- module selection --
    -- the effective scope (the VS Code workspace folder), NOT the raw cwd:
    -- it decides the picker listing, the auto module selection and the
    -- sourcePaths base. Root window = the whole tree.
    local window_folder = module_root
    local root_window = window_folder ~= nil
      and pathutil.relative(pathutil.normalize(window_folder), pathutil.normalize(root)) == ""

    local g = store:load(root)
    -- 选择按 module_root 存: 在别的 scope 里选过的模块不会跑进来 (反之亦然)。
    local modules = window_folder and module_selection.get(g, root, window_folder) or nil

    -- root-window defaults are DERIVED, not persisted: storing them would turn
    -- them into an explicit selection and every later subtree window would stop
    -- auto-selecting its own modules.
    if modules == nil and root_window then
      modules = M.DEFAULT_ROOT_MODULES
      log(
        "[aosp-nav] sourceRootModules: root window -> default frameworks/base/core/java + frameworks/base/services/core"
      )
      sess.seeded_defaults = true
    end

    -- NOTE: the old one-time "pick modules?" offer was dead code — the root
    -- window seeds DEFAULT_ROOT_MODULES just above, so its `#modules == 0`
    -- guard could never fire. It was removed rather than revived: an unsolicited
    -- prompt is contrary to the quiet-by-default scope policy, and the module
    -- picker remains available on demand via :AospModules.

    -- ------------------------------------------------------- jar plan --
    -- Pin the SOURCE ROOTS, not the jars. A root window must see every
    -- implementation jar of the tree: Wifi lives in the mainline modules
    -- (framework-wifi.jar / service-wifi.jar), which a closure over the
    -- selected frameworks/base + Connectivity dirs never reaches — jumping
    -- into a Wifi class then finds no definition at all ("No results
    -- found"). An explicit selection is therefore NOT a jar filter: it only
    -- scopes sourcePaths, and the jar list stays the full scanned set minus
    -- the jars of the modules whose sources are injected. Subtree windows
    -- (a module opened as its own workspace folder) keep the closure.
    local jar_selection = root_window and {} or modules
    local io_ = fs.io()
    -- the soong java build index can be tens of MB: read it through the
    -- event loop so the UI keeps breathing; the pure modules then consume
    -- the text from memory (mi.load_index's process cache avoids re-decodes)
    local deps_file = pathutil.join(root, "out/soong/module_bp_java_deps.json")
    local index_raw = async.await(fs.read_file_maybe_async(deps_file))
    local read_index = io_.read_file
    if index_raw ~= nil then
      read_index = function(p)
        if p == deps_file then
          return index_raw
        end
        return io_.read_file(p)
      end
    end
    local load_index = function()
      return mi.load_index(root, log, read_index, io_.decode, io_.stat, compact_index_opts(root))
    end
    local source_load_index = function()
      return mi.load_index(
        root,
        log,
        read_index,
        io_.decode,
        io_.stat,
        source_index_opts(root, sess.phase == "fallback")
      )
    end
    plan = jar_plan.compute_injected_jars(root, jar_selection or {}, jars, log, {
      io = io_,
      folder = window_folder,
      import_exclusions = cfg._guard_exclusions or {},
      load_index = load_index,
      source_only = source_only,
      -- On a cache hit sess.phase is still "scanning" here and only becomes
      -- "fallback" at the end of _scan_root, so check jar_origin too.
      force_full_list = (sess.phase == "fallback" or sess.jar_origin == "fallback"),
      jar_root = fallback_jar_root(cfg),
    })
    jars = plan.jars
    sess.jars = jars
    sess.plan = plan
    -- 用户显式选的模块如果在 jar 索引里找不到 (没构建/拼错), 注入会静默变少:
    -- 每个 root 提示一次。auto/默认选择不提示 (那是树本身的状态, 面板里有计数)。
    if modules ~= nil and not sess.seeded_defaults and deps.notify and #plan.unmapped > 0 then
      local selected = {}
      for _, d in ipairs(modules) do
        selected[d] = true
      end
      local missing = 0
      for _, d in ipairs(plan.unmapped) do
        if selected[d] then
          missing = missing + 1
        end
      end
      if missing > 0 and notified_once(root, "unmapped") then
        deps.notify(
          string.format(
            "[aosp-nav] %d selected module(s) have no built jars — nothing was injected for them. "
              .. "Build the tree or re-pick (:AospModules).",
            missing
          )
        )
      end
    end
    sess.meta = {
      at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
      source = from_cache and "cache" or "scan",
      ms = math.floor((os.clock() - started_at) * 1000),
      stats = stats,
      verify = verify,
    }

    -- -------------------------------------------------- source paths --
    local sp
    if window_folder then
      sp = source_paths.collect_desired(
        cfg,
        root,
        window_folder,
        modules,
        io_,
        source_load_index,
        log,
        deps.current_file and deps.current_file(root) or nil
      )
      sess.source_paths = sp
      -- 三方根不走 sourcePaths 的事实只在 :Aosp 面板展示 (sp.third_party):
      -- 用户改不了它, 弹窗只会变成噪音。
    end

    -- 源码根生效的模块, 它自己构建出的 jar 不该再留在 referencedLibraries:
    -- 同一个类型 (WifiManager) 会同时出现在 framework/java 和 9 个
    -- framework-wifi*.jar 里, jdt.ls 于是有两条定义可选。house policy 是删
    -- 数据 (不是排序/先来后到), 所以把模块自身的 jar 从集合里剔除。
    -- fallback (根窗口) 没有 plan.modules, 候选退回用户/默认的选择本身。
    local drop_candidates = plan.modules
    if plan.mode ~= "closure" then
      drop_candidates = modules
    end
    if sp and #sp.rel_paths > 0 and drop_candidates and #drop_candidates > 0 then
      local injected = {}
      for _, m in ipairs(drop_candidates) do
        for _, r in ipairs(sp.rel_paths) do
          local rel_root = pathutil.relative(
            pathutil.normalize(root),
            pathutil.join(pathutil.normalize(window_folder), r)
          )
          if rel_root == m or (rel_root and rel_root:sub(1, #m + 1) == m .. "/") then
            injected[#injected + 1] = m
            break
          end
        end
      end
      local kept, own_dropped, own_kept = jar_plan.drop_module_jars(
        jars,
        root,
        injected,
        with_fallback_jar_root(generated_opts_for(load_index, injected), cfg)
      )
      if own_dropped > 0 then
        jars = kept
        sess.jars = kept
        sess.own_jars_dropped = own_dropped
        log(
          string.format(
            "[aosp-nav] jarPlan: dropped %d jar(s) built by modules whose source roots are injected"
              .. (
                own_kept > 0
                  and ("; kept " .. own_kept .. " implementation jar(s) for generated sources")
                or ""
              ),
            own_dropped
          )
        )
      end
    end

    -- Final exit gate: user excludes (never the built-in defaults) apply to
    -- the closure/fallback result too. sess.plan.jars is updated so the panel
    -- and the rescan summary describe the list that is actually injected.
    local filtered, exit_stats = exit_filter.apply(jars, root, cfg, log, {
      io = io_,
      jar_root = fallback_jar_root(cfg),
    })
    if exit_stats.dropped > 0 then
      jars = filtered
      sess.jars = jars
      if sess.plan then
        sess.plan.jars = jars
      end
      sess.user_jars_dropped = exit_stats.dropped
      sess.user_jars_kept = exit_stats.skipped
    end
    -- Keep the live push byte-for-byte aligned with the start fragment: sort
    -- closure plans by dirPriority after the exit filter, before jdt.ls sees
    -- the classpath. Full-tree plans were already sorted when cached.
    if plan ~= nil and plan.mode == "closure" then
      selector.apply_dir_priority(jars, defaults)
      sess.jars = jars
      if sess.plan then
        sess.plan.jars = jars
      end
    end

    -- ---------------------------------------------------- settings --
    -- 根窗口 / sourcePaths > 100 一律关闭；jar 数与具体子树都不是增量 build
    -- 的成本信号，其余范围保持 autobuild。live push 不切换，避免反复重建 classpath。
    local autobuild_off = autobuild_off_for(root, window_folder, sp and #sp.rel_paths or 0)
    sess.folder = window_folder
    sess.module_root = window_folder
    sess.checkout = checkout
    if deps.status then
      deps.status.set_scope(checkout, module_root)
    end
    -- start fragment: sourcePaths are relative to module_root.
    local rel_paths, import_exclusions = client_source_paths(root, window_folder, sp, io_)
    sess.settings_fragment = jdtls_channel.build_settings(root, {
      jars = jars,
      source_paths = rel_paths,
    }, {
      import_exclusions = import_exclusions,
      autobuild_off = autobuild_off,
    })
    if not source_only then
      -- The scan already derived the exact start fragment; persist it so the
      -- NEXT nvim process does not repeat the synchronous ~2 s derivation in
      -- its jdtls opts hook while the first Java buffer opens.
      save_start_settings(
        root,
        settings_base_key(root, cfg, fhash, stamp, true, fallback_sig),
        settings_scope_key(checkout, module_root, modules),
        sess.settings_fragment,
        jars,
        sp and sp.abs_paths or {},
        {
          module_root = module_root,
          mod = plan and plan.modules or {},
          seed = sess.seeded_defaults == true,
          pmode = plan and plan.mode or "cached",
          skipped_outside = sp and sp.skipped_outside or 0,
          dropped = plan and plan.dropped or 0,
          rescued = plan and plan.rescued or 0,
          unmapped = plan and plan.unmapped or {},
          starved = plan and plan.starved or 0,
        }
      )
    end
    -- No automatic project recreate here. The start fragment is used by the
    -- next NATURAL jdt.ls start; the current server converges through the
    -- ServiceReady-gated live push and its source cycle (see apply_to_client).
    -- This keeps sourcePath edits from killing a live JVM, like VSCode.
  end -- not fast: the fragment cache already supplied everything above

  -- :AospReset may have landed while the coroutine was scanning (there are
  -- yields above). Its write-backs must not resurrect a wiped session: the
  -- deferred push below already guards on S.sessions[root] ~= sess, but the
  -- immediate apply + kotlin + status below have no such check. Bail here.
  if (S.epoch or 0) ~= epoch then
    return
  end

  -- ---------------------------------------------------- kotlin --
  -- Kotlin support files (.kls exclusions / gitignore prune / classpath
  -- script) are written even in source-only mode so an unbuilt tree does not
  -- show "missing ..." warnings. Keep failures here from aborting the Java
  -- apply below: KLS bootstrap/cleanup has no outer pcall of its own, and a
  -- bubble-up would be normalized to phase=failed by the queue error path.
  if cfg.kotlin.enabled and deps.kotlin then
    local ok_kotlin, err_kotlin = pcall(deps.kotlin.apply, root, jars, log, source_only)
    if not ok_kotlin then
      log("[aosp-nav] kotlin apply failed (Java navigation continues): " .. tostring(err_kotlin))
    end
  end

  -- ---------------------------------------------------- jdt.ls apply --
  -- One apply path used both when the client is already up and when it
  -- attaches later (push_when_attached): the live push (jars + client-
  -- relative sourcePaths, ordering cycle first time) + crash probe
  -- (module-level, so warm restarts reuse it).
  --
  -- A push error is reported by report_apply_failure inside the readiness
  -- callback (which jdtls_channel wraps in its own pcall), not here.
  local client = jdtls_channel.client_for(module_root)
  if client then
    apply_to_client(checkout, sess, client)
  else
    -- The scan finished while jdt.ls is still spawning (or not started).
    -- The start-time opts hook already ran with an empty jar cache, so
    -- the ONLY way the settings ever arrive is the deferred live push.
    log("[aosp-nav] jdt.ls not attached yet; deferring the live push until it attaches")
    jdtls_channel.push_when_attached(module_root, function(c)
      -- a newer scan for this workspace superseded us: it pushed (or deferred)
      -- on its own; do not overwrite its settings with this older plan
      if S.sessions[module_root] ~= sess then
        return
      end
      log("[aosp-nav] jdt.ls attached after the scan; delivering the live push now")
      apply_to_client(checkout, sess, c)
    end)
  end

  -- ------------------------------------------------------ status --
  -- source-only stays its own phase (never fake "ready"): settled() compares
  -- the recorded stamp so building out/ upgrades it on the next trigger.
  local degraded = sess.phase == "source-only"
  if sess.apply_failed then
    -- report_apply_failure already set failed + notified during the apply;
    -- never overwrite that with a success status here.
  elseif degraded then
    notify_reset(root, "scan-failed") -- a still-unbuilt tree is not a failure
    if deps.status then
      deps.status.set(root, "source-only", 0)
      deps.status.set_blocked(guard.get_blocked_count())
    end
  elseif sess.jar_origin == "fallback" then
    -- Backup jars are a distinct phase: settled() still compares the own-tree
    -- build stamp so compiling target jars upgrades the session to ready.
    sess.phase = "fallback"
    notify_reset(root, "scan-failed")
    if deps.status then
      deps.status.set(root, "fallback", #jars, from_cache and "cached" or "scan")
      deps.status.set_blocked(guard.get_blocked_count())
    end
  else
    sess.phase = "ready"
    sess.jar_origin = sess.jar_origin or "own"
    notify_reset(root, "scan-failed") -- a recovered tree may fail again later
    if deps.status then
      deps.status.set(root, "ready", #jars, from_cache and "cached" or "scan")
      deps.status.set_blocked(guard.get_blocked_count())
    end
  end

  -- 首次索引耗时属于过程播报: 只进日志 / :Aosp 面板, 不弹窗。

  log(
    string.format(
      "[aosp-nav] %s: injecting %d jar(s) [%s] from the %s full list (%d dropped, %d rescued, %d dangling) in %d ms",
      root,
      #jars,
      plan and plan.mode or "cached",
      from_cache and "cached" or "scanned",
      plan and plan.dropped or 0,
      plan and plan.rescued or 0,
      plan and #plan.unmapped or 0,
      math.floor((os.clock() - started_at) * 1000)
    )
  )
end

---Invalidate every idle session (config change) and re-run.
function M.rerun_all()
  local jobs = {}
  for module_root, sess in pairs(S.sessions) do
    if sess.phase ~= "scanning" then
      sess.phase = "idle"
      jobs[#jobs + 1] = { checkout = sess.checkout or module_root, module_root = module_root }
    end
  end
  for _, job in ipairs(jobs) do
    S.sessions[job.module_root] = nil
    M.run_for(job.checkout, job.module_root)
  end
end

---Rescan (command): drop the cache, join a running scan, re-run.
---cb(summary_line) runs when everything settled. An unbuilt tree keeps its
---old jar cache — out may be temporary, and a source-only scan never writes
---a replacement; deleting it here was the one path that still broke that
---contract.
function M.rescan(module_root, cb)
  module_root = pathutil.normalize(module_root)
  local prev = S.sessions[module_root]
  local root = (prev and prev.checkout) or module_root
  local store = S.deps.store
  M.wait_for(module_root, function()
    local no_outputs = build_stamp(root) == nil
    if no_outputs then
      for _, base in ipairs(scanner.SOONG_BASES) do
        if fs.is_dir(pathutil.join(root, base)) then
          no_outputs = false
          break
        end
      end
    end
    local keep_cache = no_outputs or (prev ~= nil and prev.phase == "source-only")
    S.sessions[module_root] = nil
    if not keep_cache then
      store:remove_cache(root)
    end
    jar_plan._reset_closure_cache()
    M.run_for(root, module_root)
    M.wait_for(module_root, function()
      local sess = S.sessions[module_root]
      if cb and sess and sess.phase == "source-only" then
        local sp = sess.source_paths
        local n = sp and sp.rel_paths and #sp.rel_paths or 0
        cb(
          string.format(
            "[aosp-nav] source-only: no build outputs; %d source root(s) injected — build the tree for jar navigation",
            n
          )
        )
      elseif cb and sess and sess.phase == "fallback" then
        cb(
          string.format(
            "[aosp-nav] fallback: no target jars in this checkout; %d backup jar(s) injected",
            #sess.jars
          )
        )
      elseif cb and sess and sess.plan then
        local p = sess.plan
        if p.mode == "closure" then
          cb(
            string.format(
              "[aosp-nav] %d jars injected (closure: %d dropped, %d rescued by variant fallback, %d dangling, %d unbuilt)",
              #sess.jars,
              p.dropped,
              p.rescued,
              #p.unmapped,
              p.starved
            )
          )
        else
          cb(
            string.format(
              "[aosp-nav] %d jars injected (full-list fallback: %s)",
              #sess.jars,
              p.reason or "unspecified"
            )
          )
        end
      elseif cb then
        cb(string.format("[aosp-nav] rescan produced no session for %s", root))
      end
    end)
  end)
end

---Rollback (part of :AospReset).
---
---A scan already in flight holds a local `sess` and keeps running to its end;
---clearing S.sessions alone leaves it free to re-inject jars/status into the
---live LSP after the reset (the stale "session resurrected" bug). Bump an
---epoch and have _scan_root compare it at its write-back points. Queued work
---is dropped as well, and the queue drains so a later run is not blocked by
---an orphan `running`/`inflight` marker.
---Test hook: drive one live apply against an injected session/client without
---running the jar scan. Production callers go through apply_to_client's
---ServiceReady gate.
M._apply_to_client = function(root, sess, client)
  apply_to_client_impl(root, sess, client)
end

function M.reset()
  S.epoch = (S.epoch or 0) + 1
  for root in pairs(S.sessions) do
    S.sessions[root] = nil
  end
  for root in pairs(S.inflight) do
    S.inflight[root] = nil
  end
  for root in pairs(S.queued) do
    S.queued[root] = nil
  end
  S.queue = {}
  -- Do NOT touch S.running/S.active: a running coroutine's finally still
  -- clears its own marker and decrements active. Resetting them here would
  -- make active go negative and let an unbounded number of scans start.
  S.sp_pushed = {}
  S.sp_pushed_lists = {}
  S.last_root = nil
  S.notified = {}
end

return M
