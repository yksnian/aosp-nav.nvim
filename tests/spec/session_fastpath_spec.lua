-- session_fastpath_spec: _scan_root must restore a settled session from a
-- v2 start-settings fragment instead of paying the index/jar/link derivation
-- again on every warm file open (the 496-799 ms main-thread block).

local t = require("t")
local session = require("aosp-nav.session")
local fs = require("aosp-nav.infra.fs")
local async = require("aosp-nav.infra.async")
local walk = require("aosp-nav.infra.walk")
local mi = require("aosp-nav.jar.module_index")
local jp = require("aosp-nav.jar.jar_plan")
local sp_mod = require("aosp-nav.java.source_paths")
local agg_roots = require("aosp-nav.java.aggregate_roots")
local ic = require("aosp-nav.jar.index_cache")
local cfg_mod = require("aosp-nav.config")
local defaults = require("aosp-nav.defaults")
local cache_model = require("aosp-nav.core.cache_model")

local ROOT = "/tmp/fast-path-aosp"
local JAR = ROOT .. "/out/framework.jar"

---Drive one scan against a fully controlled store and count the expensive
---derivation entry points. All monkeypatches are restored before returning.
local function run_scan(fragment, fn, extras)
  local real_stat = fs.stat
  fs.stat = function()
    return nil
  end
  local cfg = { enabled = true, kotlin = { enabled = false } }
  local fhash = cache_model.filters_hash(cfg_mod.effective_exclusions(cfg, defaults.defaults))
  local cache = {
    version = cache_model.CACHE_VERSION,
    filters_hash = fhash,
    jars = { JAR },
    build_mtime_ms = nil,
  }
  local fragment_record = nil
  local store = {
    read_cache = function()
      return cache
    end,
    write_cache = function() end,
    load = function()
      return {}
    end,
    read_settings = function()
      return fragment_record
    end,
    write_settings = function() end,
  }
  session.init({
    cfg = function()
      return cfg
    end,
    store = store,
    effective_folder = function()
      return ROOT
    end,
    workspace_folders = function()
      return { ROOT }
    end,
    module_root_for = function()
      return ROOT
    end,
    schedule = function(cb)
      cb()
    end,
  })
  session._state().sessions[ROOT] = nil
  local inputs = session._settings_inputs(ROOT)
  if fragment ~= nil then
    fragment_record = {
      version = extras and extras.version or 6,
      key = inputs.base,
      scope = inputs.scope,
      settings = fragment,
      jars = { JAR },
      sp = { ROOT .. "/core/java" },
    }
    for _, key in ipairs({
      "pmode",
      "skipped_outside",
      "dropped",
      "rescued",
      "unmapped",
      "starved",
      "mod",
      "seed",
    }) do
      if extras and extras[key] ~= nil then
        fragment_record[key] = extras[key]
      end
    end
  end

  local calls = { index = 0, decode = 0, plan = 0, linked = 0, source = 0 }
  local real = {
    stat = real_stat,
    await = async.await,
    read_maybe = fs.read_file_maybe_async,
    verify = walk.verify_jars,
    load_index = mi.load_index,
    decode = ic.decode,
    compute = jp.compute_injected_jars,
    collect = sp_mod.collect_desired,
    linked = agg_roots.java_roots_under,
  }
  fs.stat = function()
    return nil
  end
  -- The scan body normally runs inside a coroutine; make its await seams
  -- synchronous so the standalone spec can drive the miss branch directly.
  async.await = function(start)
    local out
    start(function(value)
      out = value
    end)
    return out
  end
  fs.read_file_maybe_async = function()
    return function(cb)
      cb(nil)
    end
  end
  walk.verify_jars = function()
    return { missing = 0, checked = 1 }
  end
  mi.load_index = function(...)
    calls.index = calls.index + 1
    return real.load_index(...)
  end
  ic.decode = function(...)
    calls.decode = calls.decode + 1
    return real.decode(...)
  end
  jp.compute_injected_jars = function(...)
    calls.plan = calls.plan + 1
    return {
      mode = "fallback",
      expected = true,
      jars = { JAR },
      modules = {},
      unmapped = {},
      dropped = 0,
      rescued = 0,
      starved = 0,
    }
  end
  sp_mod.collect_desired = function()
    calls.source = calls.source + 1
    return {
      abs_paths = { ROOT .. "/core/java" },
      rel_paths = { "core/java" },
      modules = {},
      skipped_outside = 0,
    }
  end
  agg_roots.java_roots_under = function()
    calls.linked = calls.linked + 1
    return {}
  end

  local ok, err = pcall(session._scan_root, ROOT)
  fs.stat = real.stat
  async.await = real.await
  fs.read_file_maybe_async = real.read_maybe
  walk.verify_jars = real.verify
  mi.load_index, ic.decode = real.load_index, real.decode
  jp.compute_injected_jars = real.compute
  sp_mod.collect_desired = real.collect
  agg_roots.java_roots_under = real.linked
  t.truthy(ok, "scan completes: " .. tostring(err))
  fn(session._state().sessions[ROOT], calls)
end

t.describe("session: _scan_root fragment fast path", function()
  t.it("a current fragment hit skips index decode, jar plan and linked roots", function()
    run_scan({ java = { project = { sourcePaths = { "core/java" } } } }, function(sess, calls)
      t.raw_eq(sess.phase, "ready")
      t.raw_eq(sess.meta.source, "fragment-cache")
      t.raw_eq(calls.index, 0, "no index decode")
      t.raw_eq(calls.decode, 0, "no index_cache.decode")
      t.raw_eq(calls.plan, 0, "no jar plan")
      t.raw_eq(calls.linked, 0, "no linked-source BFS")
      t.same_list(sess.jars, { JAR })
      t.same_list(sess.source_paths.abs_paths, { ROOT .. "/core/java" })
      t.raw_eq(sess.settings_fragment.java.project.sourcePaths[1], "core/java")
    end)
  end)

  t.it("a v4 fallback fragment is not replayed as a current hit", function()
    run_scan({ java = { project = { sourcePaths = { "core/java" } } } }, function(sess, calls)
      t.raw_eq(sess.phase, "ready")
      t.raw_eq(sess.meta.source, "cache", "the old fragment misses the fast path")
      t.truthy(calls.plan > 0, "the jar plan is recomputed")
      t.truthy(calls.source > 0, "source roots are re-derived")
    end, { version = 4 })
  end)

  t.it("a v5 fallback fragment is not replayed as a current hit", function()
    run_scan({ java = { project = { sourcePaths = { "core/java" } } } }, function(sess, calls)
      t.raw_eq(sess.phase, "ready")
      t.raw_eq(sess.meta.source, "cache", "the old 159-jar fallback fragment misses the fast path")
      t.truthy(calls.plan > 0, "the jar plan is recomputed")
      t.truthy(calls.source > 0, "source roots are re-derived")
    end, { version = 5 })
  end)

  t.it("a fragment miss still runs the original derivation", function()
    run_scan(nil, function(sess, calls)
      t.raw_eq(sess.phase, "ready")
      t.truthy(calls.plan > 0, "the jar plan is computed on a miss")
      t.raw_eq(sess.meta.source, "cache", "the jar cache is still reported as the jar source")
    end)
  end)

  t.it("the fast path restores pmode and panel counters from the fragment", function()
    run_scan({ java = {} }, function(sess)
      t.raw_eq(sess.plan.mode, "closure", "the persisted jar-plan mode is replayed")
      t.raw_eq(sess.plan.dropped, 7)
      t.raw_eq(sess.plan.rescued, 3)
      t.same_list(sess.plan.unmapped, { "frameworks/base/unbuilt" })
      t.raw_eq(sess.plan.starved, 2)
      t.raw_eq(sess.source_paths.skipped_outside, 4)
      t.raw_eq(sess.meta.source, "fragment-cache")
    end, {
      pmode = "closure",
      dropped = 7,
      rescued = 3,
      unmapped = { "frameworks/base/unbuilt" },
      starved = 2,
      skipped_outside = 4,
    })
  end)
end)
