-- guard_async_spec: the non-blocking pre-start guard path.
-- No vim, no event loop: the scanner and callbacks are injected, so these
-- specs assert the scheduling / coalescing / injection decisions themselves.
local t = require("t")
local guard = require("aosp-nav.java.eclipse_guard")
local attach = require("aosp-nav.java.guard_attach")

local ROOT = "/aosp"

local function fake_store(global)
  return {
    g = global or {},
    global_load = function(self)
      return self.g
    end,
    global_save = function(self, g)
      self.g = g
    end,
  }
end

local function warm_store(patterns)
  return fake_store({
    guard_exclusions = { [ROOT] = patterns or { ROOT .. "/legacy" } },
    guard_cache = { [ROOT] = { at = os.time() * 1000, blockers = {} } },
  })
end

local function contains(list, v)
  for _, x in ipairs(list or {}) do
    if x == v then
      return true
    end
  end
  return false
end

local function deps_for(store, opts)
  opts = opts or {}
  return {
    is_aosp = function(folder)
      return folder == ROOT
    end,
    warm = function(folder)
      return guard.warm_exclusions(store, folder)
    end,
    ensure_async = function(folder, cb)
      opts.scans = (opts.scans or 0) + 1
      opts.pending = cb
    end,
  }
end

t.describe("warm_exclusions", function()
  t.it("a fresh cache is warm and returns the stored union without scanning", function()
    local store = warm_store({ ROOT .. "/legacy" })
    local cold, pats = guard.warm_exclusions(store, ROOT)
    t.raw_eq(cold, false)
    t.truthy(contains(pats, ROOT .. "/legacy"))
  end)

  t.it("a missing or expired cache is cold", function()
    t.raw_eq(guard.warm_exclusions(fake_store(), ROOT), true)
    t.raw_eq(
      guard.warm_exclusions(fake_store({ guard_cache = { [ROOT] = { at = 0 } } }), ROOT),
      true
    )
  end)

  t.it("nil store / empty folder is not cold", function()
    t.raw_eq(guard.warm_exclusions(nil, ROOT), false)
    t.raw_eq(guard.warm_exclusions(fake_store(), ""), false)
  end)
end)

t.describe("ensure_exclusions_async", function()
  t.it("warm scope calls back immediately with no scanner", function()
    guard._reset_session_flags()
    local store = warm_store()
    local calls = 0
    guard.ensure_exclusions_async(store, ROOT, function(ok, pats, scanned)
      calls = calls + 1
      t.raw_eq(ok, true)
      t.raw_eq(scanned, false)
      t.truthy(contains(pats, ROOT .. "/legacy"))
    end, {
      scanner = function()
        error("must not scan a warm scope")
      end,
    })
    t.eq(calls, 1)
  end)

  t.it("cold scope scans once, persists the report and calls back", function()
    guard._reset_session_flags()
    local store = fake_store()
    local scans = 0
    local callbacks = {}
    guard.ensure_exclusions_async(store, ROOT, function(ok, pats, scanned)
      callbacks[#callbacks + 1] = { ok = ok, pats = pats, scanned = scanned }
    end, {
      now = function()
        return 123456
      end,
      scanner = function(folder, cb)
        scans = scans + 1
        t.raw_eq(folder, ROOT)
        cb({ folder = folder, blockers = { ROOT .. "/a", ROOT .. "/a" }, root_blocked = false })
      end,
    })
    t.eq(scans, 1)
    t.eq(#callbacks, 1)
    t.raw_eq(callbacks[1].ok, true)
    t.raw_eq(callbacks[1].scanned, true)
    t.eq(#callbacks[1].pats, 1, "blockers are deduped into patterns")
    t.eq(store.g.guard_cache[ROOT].at, 123456, "cache timestamp comes from the injected clock")
    t.eq(#store.g.guard_exclusions[ROOT], 1)
    t.raw_eq(guard.is_scanning(ROOT), false, "in-flight mark is cleared")
  end)

  t.it("concurrent callers coalesce on one folder", function()
    guard._reset_session_flags()
    local store = fake_store()
    local scans, callbacks = 0, {}
    local scanner_cb
    local opts = {
      scanner = function(_, cb)
        scans = scans + 1
        scanner_cb = cb
      end,
    }
    guard.ensure_exclusions_async(store, ROOT, function()
      callbacks[#callbacks + 1] = 1
    end, opts)
    guard.ensure_exclusions_async(store, ROOT, function()
      callbacks[#callbacks + 1] = 2
    end, opts)
    t.eq(scans, 1)
    t.raw_eq(guard.is_scanning(ROOT), true)
    scanner_cb({ folder = ROOT, blockers = {}, root_blocked = false })
    t.eq(#callbacks, 2, "both callers are served by one scan")
    t.raw_eq(guard.is_scanning(ROOT), false)
  end)

  t.it("scanner failure falls back to the async tree walk", function()
    guard._reset_session_flags()
    local store = fake_store()
    local falls, calls = 0, {}
    guard.ensure_exclusions_async(store, ROOT, function(ok, pats, scanned)
      calls[#calls + 1] = { ok = ok, pats = pats, scanned = scanned }
    end, {
      scanner = function(_, cb)
        cb(nil, "no rg")
      end,
      fallback_scan = function(folder, done)
        falls = falls + 1
        done({ folder = folder, blockers = { ROOT .. "/walked" }, root_blocked = false })
      end,
    })
    t.eq(falls, 1)
    t.eq(calls[1].ok, true)
    t.truthy(contains(calls[1].pats, ROOT .. "/walked"))
  end)

  t.it("a failed fallback reports failure without writing a cache", function()
    guard._reset_session_flags()
    local store = fake_store()
    local calls = {}
    guard.ensure_exclusions_async(store, ROOT, function(ok, pats, scanned)
      calls[#calls + 1] = { ok = ok, pats = pats, scanned = scanned }
    end, {
      scanner = function(_, cb)
        cb(nil, "no rg")
      end,
      fallback_scan = function(_, done)
        done(nil, "walk failed")
      end,
    })
    t.raw_eq(calls[1].ok, false)
    t.raw_eq(calls[1].scanned, false)
    t.falsy(store.g.guard_cache, "failure must not poison the cache")
    t.raw_eq(guard.is_scanning(ROOT), false)
  end)
end)

t.describe("_rg_scanner", function()
  local saved_vim
  local function fake_uv(spawn_ok)
    local pipes = {}
    local exit_cb
    local uv = {
      new_pipe = function()
        local p = {
          closed = false,
          read_cb = nil,
          close = function(self)
            self.closed = true
          end,
          read_start = function(self, cb)
            self.read_cb = cb
          end,
        }
        pipes[#pipes + 1] = p
        return p
      end,
      spawn = function(_, _, cb)
        exit_cb = cb
        if spawn_ok == false then
          return nil, "ENOENT"
        end
        return {}, nil
      end,
    }
    return uv, pipes, function(code)
      exit_cb(code)
    end
  end

  t.it("parses absolute .project paths, dedupes and flags the root", function()
    saved_vim = rawget(_G, "vim")
    local uv, pipes, fire_exit = fake_uv(true)
    _G.vim = { uv = uv }
    local got
    guard._rg_scanner(ROOT, function(report, err)
      got = { report = report, err = err }
    end)
    local stdout = pipes[1]
    stdout.read_cb(nil, ROOT .. "/a/.project\n" .. ROOT .. "/a/.project\n" .. ROOT .. "/.project\n")
    stdout.read_cb(nil, nil) -- EOF
    fire_exit(0) -- rg: 0 = matches, 1 = none
    _G.vim = saved_vim
    t.falsy(got.err)
    t.eq(#got.report.blockers, 1, "duplicate .project dirs are collapsed")
    t.raw_eq(got.report.blockers[1], ROOT .. "/a")
    t.raw_eq(got.report.root_blocked, true, "a .project at the scope root is reported separately")
    t.raw_eq(pipes[2].closed, true, "both pipes are closed on completion")
  end)

  t.it("an empty result (exit 1) is a valid empty report", function()
    saved_vim = rawget(_G, "vim")
    local uv, pipes, fire_exit = fake_uv(true)
    _G.vim = { uv = uv }
    local got
    guard._rg_scanner(ROOT, function(report, err)
      got = { report = report, err = err }
    end)
    pipes[1].read_cb(nil, nil)
    fire_exit(1)
    _G.vim = saved_vim
    t.falsy(got.err)
    t.eq(#got.report.blockers, 0)
  end)

  t.it("spawn failure and rg errors report (nil, err) so the caller can fall back", function()
    saved_vim = rawget(_G, "vim")
    local uv, pipes, fire_exit = fake_uv(false)
    _G.vim = { uv = uv }
    local got
    guard._rg_scanner(ROOT, function(report, err)
      got = { report = report, err = err }
    end)
    t.falsy(got.report)
    t.raw_eq(got.err, "ENOENT")
    t.raw_eq(pipes[1].closed, true, "pipes are closed on spawn failure")

    uv, pipes, fire_exit = fake_uv(true)
    _G.vim = { uv = uv }
    got = nil
    guard._rg_scanner(ROOT, function(report, err)
      got = { report = report, err = err }
    end)
    pipes[1].read_cb(nil, nil)
    fire_exit(2)
    _G.vim = saved_vim
    t.falsy(got.report)
    t.raw_eq(got.err, "rg exit 2: ")
  end)
end)

t.describe("guard_attach.inject", function()
  t.it("fills settings and both initializationOptions shapes", function()
    local config = {
      settings = { java = {} },
      init_options = { settings = { java = {} } },
      jdtls = { init_options = { settings = {} } },
    }
    attach.inject(config, { ROOT .. "/a", ROOT .. "/a", ROOT .. "/b" })
    t.eq(#config.settings.java.import.exclusions, 2)
    t.eq(#config.init_options.settings.java.import.exclusions, 2)
    t.eq(#config.jdtls.init_options.settings.java.import.exclusions, 2)
    attach.inject(config, { ROOT .. "/b" })
    t.eq(#config.settings.java.import.exclusions, 2, "injection is idempotent")
  end)

  t.it("does nothing for empty patterns or a non-table config", function()
    attach.inject(nil, { "x" })
    local config = {}
    attach.inject(config, {})
    t.falsy(config.settings, "no empty settings tables are created")
  end)
end)

t.describe("guard_attach.wrap", function()
  t.it("standalone project is passed straight through with zero plugin work", function()
    local opts = {}
    local wrapped = attach.wrap(function(config)
      return "started"
    end, deps_for(fake_store(), opts))
    t.raw_eq(wrapped({ root_dir = "/tmp/plain" }), "started")
    t.falsy(opts.scans, "no scan for a non-AOSP project")
  end)

  t.it("warm AOSP scope injects and starts synchronously", function()
    local store = warm_store()
    local opts = {}
    local seen
    local wrapped = attach.wrap(function(config)
      seen = config
    end, deps_for(store, opts))
    local config = { root_dir = ROOT, settings = { java = {} } }
    wrapped(config)
    t.raw_eq(seen, config)
    t.falsy(opts.scans)
    t.truthy(contains(config.settings.java.import.exclusions, ROOT .. "/legacy"))
  end)

  t.it("cold AOSP scope delays start and coalesces repeated FileType events", function()
    guard._reset_session_flags()
    local store = fake_store()
    local opts = {}
    local started = {}
    local wrapped = attach.wrap(function(config)
      started[#started + 1] = config
    end, deps_for(store, opts))
    local first = { root_dir = ROOT, settings = { java = {} } }
    wrapped(first)
    wrapped({ root_dir = ROOT, settings = { java = {} } })
    t.eq(#started, 0, "no client before the scan finishes")
    t.eq(opts.scans, 1, "one scan for all pending events")

    store.g.guard_cache = { [ROOT] = { at = os.time() * 1000, blockers = {} } }
    store.g.guard_exclusions = { [ROOT] = { ROOT .. "/new" } }
    opts.pending(true, { ROOT .. "/new" }, true)
    t.eq(#started, 1, "exactly one start after the scan")
    t.truthy(contains(started[1].settings.java.import.exclusions, ROOT .. "/new"))
  end)

  t.it("a cold settings scope waits for the scan, then starts with full settings", function()
    attach._reset()
    local store = warm_store() -- guard exclusions warm, derived settings cold
    local opts = {}
    local started, applied = {}, {}
    local ready_cb
    local settings = {
      project = {
        sourcePaths = { "frameworks/base/core/java" },
        referencedLibraries = { "/a.jar" },
      },
    }
    local d = deps_for(store, opts)
    d.settings_pending = function()
      return true
    end
    d.when_settings_ready = function(folder, cb)
      ready_cb = cb
    end
    d.apply_settings = function(config)
      applied[#applied + 1] = config
      config.settings.java.project = settings.project
      config.init_options = { settings = { java = { project = settings.project } } }
    end
    local wrapped = attach.wrap(function(config)
      started[#started + 1] = config
    end, d)
    local config = { root_dir = ROOT, settings = { java = {} } }
    wrapped(config)
    t.eq(#started, 0, "no initialize before the fragment is derived")
    t.truthy(contains(config.settings.java.import.exclusions, ROOT .. "/legacy"))
    t.truthy(ready_cb, "the settings wait is registered")
    local second = { root_dir = ROOT, settings = { java = {} } }
    wrapped(second)
    t.eq(#started, 0, "repeated FileType events coalesce into one start")
    ready_cb()
    t.eq(#started, 1)
    t.eq(applied[1], second, "the latest config is the one started")
    t.same_list(started[1].settings.java.project.sourcePaths, settings.project.sourcePaths)
    t.eq(#started[1].init_options.settings.java.project.referencedLibraries, 1)
  end)

  t.it("a settings wait that never resolves starts on the timeout fallback", function()
    attach._reset()
    local store = warm_store()
    local opts = {}
    local started, timed = 0, nil
    local d = deps_for(store, opts)
    d.settings_pending = function()
      return true
    end
    d.when_settings_ready = function() end -- never calls back
    d.defer = function(fn, ms)
      timed = { fn = fn, ms = ms }
    end
    d.settings_timeout_ms = 4000
    local wrapped = attach.wrap(function()
      started = started + 1
    end, d)
    wrapped({ root_dir = ROOT, settings = { java = {} } })
    t.eq(started, 0)
    t.eq(timed.ms, 4000)
    timed.fn()
    timed.fn() -- idempotent: never start twice
    t.eq(started, 1)
  end)

  -- Regression: a jdt.ls client that starts AFTER the async scan already
  -- wrote the fragment (warm restart, late attach, cached opts.settings.java
  -- reused by LazyVim). settings_pending() is false because ready_settings()
  -- now finds the fragment on disk, but the config still carries the START-ONLY
  -- fragment baked in at plugin-load time. Without re-applying at start time
  -- the client gets no referencedLibraries / sourcePaths and the live push
  -- (ServiceReady-gated) may never deliver — gd then finds nothing.
  t.it("a late client with a stale start-only config is upgraded before initialize", function()
    attach._reset()
    local store = warm_store()
    local opts = {}
    local full = {
      project = {
        sourcePaths = { "frameworks/base/core/java" },
        referencedLibraries = { "/a.jar", "/b.jar" },
      },
    }
    local applied, started = 0, nil
    local d = deps_for(store, opts)
    d.settings_pending = function()
      return false -- fragment already on disk when this client attaches
    end
    d.apply_settings = function(config)
      applied = applied + 1
      config.settings.java.project = full.project
      config.init_options = { settings = { java = { project = full.project } } }
    end
    local wrapped = attach.wrap(function(config)
      started = config
    end, d)
    -- config.settings.java carries only the start-only fragment (no project)
    local config = {
      root_dir = ROOT,
      settings = { java = { import = { exclusions = { "**/out/**" } } } },
    }
    wrapped(config)
    t.raw_eq(started, config, "the config is started synchronously on the warm path")
    t.eq(applied, 1, "the ready fragment is layered on even though settings were not pending")
    t.same_list(started.settings.java.project.sourcePaths, full.project.sourcePaths)
    t.eq(#started.init_options.settings.java.project.referencedLibraries, 2)
    t.truthy(
      contains(started.settings.java.import.exclusions, "**/out/**"),
      "start-only exclusions survive the merge"
    )
  end)

  t.it("a deferred start applies the ready fragment even without a settings wait", function()
    attach._reset()
    local store = fake_store() -- guard exclusions COLD -> deferred path
    local opts = {}
    local full = { project = { referencedLibraries = { "/c.jar" } } }
    local applied, started = 0, nil
    local d = deps_for(store, opts)
    d.settings_pending = function()
      return false -- derived fragment ready, but guard scan must still run
    end
    d.apply_settings = function(config)
      applied = applied + 1
      config.settings.java.project = full.project
    end
    local wrapped = attach.wrap(function(config)
      started = config
    end, d)
    local config = { root_dir = ROOT, settings = { java = {} } }
    wrapped(config)
    t.eq(started, nil, "start waits for the cold guard scan")
    opts.pending(true, { ROOT .. "/new" }, true)
    t.eq(applied, 1, "start_now layers the ready fragment before initialize")
    t.same_list(started.settings.java.project.referencedLibraries, full.project.referencedLibraries)
  end)

  t.it("cold scan failure still starts jdt.ls (no exclusions)", function()
    guard._reset_session_flags()
    local store = fake_store()
    local opts = {}
    local started = 0
    local wrapped = attach.wrap(function()
      started = started + 1
    end, deps_for(store, opts))
    wrapped({ root_dir = ROOT, settings = { java = {} } })
    opts.pending(false, {}, false)
    t.eq(started, 1, "a broken scanner must never leave the user without jdt.ls")
  end)

  -- Regression: a deferred start used to call nvim-jdtls.start_or_attach with
  -- no start_opts, so the client attached to whatever buffer was current AFTER
  -- the async scan. A buffer switch during the scan (a picker, a second file
  -- in the same aggregate) left the file the user was editing with NO client:
  -- vim.lsp.buf.definition then warned "not supported by any server activated
  -- for this buffer" and gd was a silent no-op despite a full classpath.
  t.it("a deferred start pins the buffer that triggered FileType", function()
    attach._reset()
    guard._reset_session_flags()
    local saved_vim = rawget(_G, "vim")
    local current = 42
    local get_buf = function()
      return current
    end
    _G.vim = { api = { nvim_get_current_buf = get_buf } }

    local store = fake_store()
    local opts = {}
    local started_with = nil
    local wrapped = attach.wrap(function(config, o, start_opts)
      started_with = { opts = o, start_opts = start_opts }
    end, deps_for(store, opts))
    wrapped({ root_dir = ROOT, settings = { java = {} } })
    current = 99 -- the user switched buffers while the scan ran
    opts.pending(true, {}, true)
    _G.vim = saved_vim

    t.truthy(started_with, "the client still started")
    t.eq(type(started_with.start_opts), "table")
    t.raw_eq(started_with.start_opts.bufnr, 42, "the originating buffer is pinned")
  end)

  t.it("an explicit caller start_opts.bufnr wins over the captured buffer", function()
    attach._reset()
    guard._reset_session_flags()
    local saved_vim = rawget(_G, "vim")
    local get_buf = function()
      return 42
    end
    _G.vim = { api = { nvim_get_current_buf = get_buf } }

    local store = fake_store()
    local opts = {}
    local started_with = nil
    local wrapped = attach.wrap(function(config, o, start_opts)
      started_with = start_opts
    end, deps_for(store, opts))
    wrapped({ root_dir = ROOT, settings = { java = {} } }, nil, { bufnr = 7, reuse = true })
    opts.pending(true, {}, true)
    _G.vim = saved_vim

    t.raw_eq(started_with.bufnr, 7, "the caller's explicit buffer is preserved")
    t.raw_eq(started_with.reuse, true, "other caller start_opts fields survive the copy")
  end)

  t.it("coalesced FileType events pin the most recent buffer", function()
    attach._reset()
    guard._reset_session_flags()
    local saved_vim = rawget(_G, "vim")
    local current = 42
    local get_buf = function()
      return current
    end
    _G.vim = { api = { nvim_get_current_buf = get_buf } }

    local store = fake_store()
    local opts = {}
    local started_with = nil
    local wrapped = attach.wrap(function(config, o, start_opts)
      started_with = start_opts
    end, deps_for(store, opts))
    wrapped({ root_dir = ROOT, settings = { java = {} } })
    current = 77
    wrapped({ root_dir = ROOT, settings = { java = {} } })
    opts.pending(true, {}, true)
    _G.vim = saved_vim

    t.raw_eq(started_with.bufnr, 77, "the latest buffer wins alongside the latest config")
  end)
end)

t.describe("guard_attach.prewarm_index", function()
  t.it("non-AOSP does no work at all", function()
    local called = 0
    local deps = {
      is_aosp = function()
        return false
      end,
      schedule = function(fn)
        called = called + 1
        fn()
      end,
      warm_index = function()
        error("must not warm a standalone project")
      end,
    }
    t.raw_eq(attach.prewarm_index("/tmp/plain", deps), false)
    t.eq(called, 0)
  end)

  t.it("AOSP root warms once in a scheduled callback with the real logger", function()
    local scheduled = 0
    local warmed = {}
    local logger = function() end
    local deps = {
      is_aosp = function(root)
        return root == ROOT
      end,
      schedule = function(fn)
        scheduled = scheduled + 1
        fn()
      end,
      warm_index = function(root, log)
        warmed[#warmed + 1] = { root = root, log = log }
      end,
      log = logger,
    }
    t.raw_eq(attach.prewarm_index(ROOT, deps), true)
    t.eq(scheduled, 1)
    t.eq(#warmed, 1)
    t.raw_eq(warmed[1].root, ROOT)
    t.raw_eq(warmed[1].log, logger, "non-silent logger reaches the cold parse")
  end)

  t.it("a failing warm_index cannot break setup", function()
    local deps = {
      is_aosp = function()
        return true
      end,
      schedule = function(fn)
        fn()
      end,
      warm_index = function()
        error("no index on disk")
      end,
    }
    t.raw_eq(attach.prewarm_index(ROOT, deps), true, "the schedule itself still succeeds")
  end)
end)

t.describe("guard_attach.prewarm", function()
  t.it("non-AOSP and warm scopes do no work; cold AOSP starts one scan", function()
    local store = fake_store()
    local opts = { scans = 0 }
    local deps = deps_for(store, opts)
    local external = {
      is_aosp = function()
        return false
      end,
      warm = function()
        error("must not read the store for a standalone project")
      end,
      ensure_async = function()
        error("must not scan a standalone project")
      end,
    }
    t.raw_eq(attach.prewarm("/tmp/plain", external), false)
    t.raw_eq(attach.prewarm(ROOT, deps_for(warm_store(), opts)), false)
    t.eq(opts.scans, 0)
    t.raw_eq(attach.prewarm(ROOT, deps), true)
    t.eq(opts.scans, 1)
  end)
end)

t.describe("guard writes", function()
  t.it("a warm, unchanged scope does not rewrite global.json", function()
    local store = warm_store({ ROOT .. "/legacy" })
    local saves = 0
    local real_save = store.global_save
    store.global_save = function(self, g)
      saves = saves + 1
      return real_save(self, g)
    end
    local detect = function()
      return true
    end
    guard.guard(store, detect, nil, { folders = { ROOT } })
    guard.guard(store, detect, nil, { folders = { ROOT } })
    t.raw_eq(saves, 0, "no decode/encode/write on a warm steady-state pass")

    -- A genuinely new pending clean is still persisted.
    store.g.guard_cache[ROOT].blockers = { ROOT .. "/new/.project" }
    store.g.guard_exclusions[ROOT] = { ROOT .. "/legacy", ROOT .. "/new/\\.project" }
    guard.guard(store, detect, nil, { folders = { ROOT } })
    t.truthy(saves >= 1, "a real state change still reaches disk")
  end)
end)
