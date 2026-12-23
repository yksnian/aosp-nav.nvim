-- fallback_jars_spec: signature, manifest and Soong scan reuse
local t = require("t")
local fallback = require("aosp-nav.java.fallback_jars")
local defaults = require("aosp-nav.defaults").defaults
local filters = require("aosp-nav.core.filters")

local DIR = "/backup/android_jars"
local MANIFEST = DIR .. "/manifest.json"

local function io_with_manifest(body, mtime)
  local files = {}
  if body ~= nil then
    files[MANIFEST] = body
  end
  return {
    stat = function(p)
      if p == MANIFEST and body ~= nil then
        return { is_file = true, mtime_ms = mtime or 1000 }
      end
      return nil
    end,
    read_file = function(p)
      return files[p]
    end,
  }
end

t.describe("fallback_jars.signature", function()
  t.it("returns nil without a manifest (legacy jar dirs are ignored)", function()
    fallback._reset()
    t.raw_eq(fallback.signature(DIR, io_with_manifest(nil)), nil)
    t.raw_eq(fallback.source_info(DIR, io_with_manifest(nil)), nil)
    t.raw_eq(fallback.signature(nil, io_with_manifest(nil)), nil)
  end)

  t.it("returns nil on a corrupt or digest-less manifest", function()
    fallback._reset()
    t.raw_eq(fallback.signature(DIR, io_with_manifest("not json")), nil)
    t.raw_eq(fallback.signature(DIR, io_with_manifest('{"count": 3}')), nil)
  end)

  t.it("tracks the manifest digest and mtime", function()
    fallback._reset()
    local a = '{"version":1,"count":2,"digest":"abc","generated_at":"2026-01-01T00:00:00Z"}'
    local b = '{"version":1,"count":3,"digest":"def","generated_at":"2026-01-02T00:00:00Z"}'
    local sig1 = fallback.signature(DIR, io_with_manifest(a, 1000))
    t.truthy(sig1 ~= nil)
    t.raw_eq(fallback.signature(DIR, io_with_manifest(a, 1000)), sig1, "process cache is stable")
    local info = fallback.source_info(DIR, io_with_manifest(a, 1000))
    t.raw_eq(info.digest, "abc")
    t.raw_eq(info.count, 2)
    local sig2 = fallback.signature(DIR, io_with_manifest(b, 2000))
    t.truthy(sig2 ~= nil and sig2 ~= sig1, "a new collection changes the signature")
    local sig3 = fallback.signature(DIR, io_with_manifest(a, 3000))
    t.truthy(sig3 ~= sig1, "even an identical digest at a new mtime invalidates")
    fallback.invalidate(DIR)
  end)
end)

t.describe("fallback_jars.scan", function()
  local engine = filters.FilterEngine.new({
    jars = defaults.excludeJars,
    paths = defaults.excludePaths,
    globs = defaults.excludeGlobs,
  })

  local base = DIR .. "/soong/.intermediates"
  local own = base .. "/frameworks/base/framework/android_common/javac/framework.jar"
  local own_kotlin = base .. "/frameworks/base/framework/android_common/kotlinc/framework.jar"
  local fb = base .. "/frameworks/base/framework/android_common/combined/framework.jar"
  local host = base .. "/frameworks/base/framework/linux_glibc_common/javac/framework.jar"
  local apex = base .. "/libcore/core-oj/android_common_apex10000/javac/core-oj.jar"
  local stub = base .. "/frameworks/base/framework/android_common/javac/framework-stub.jar"
  local excluded_by_module = base .. "/frameworks/base/services/services/android_common/javac/R.jar"

  local function list_jars(_base)
    return { own, own_kotlin, fb, host, apex, stub, excluded_by_module }
  end

  t.it("reuses scan_base own/fallback buckets and variant/exclusion filters", function()
    local scanned = fallback.scan(DIR, defaults, engine, { list_jars = list_jars })
    t.truthy(scanned ~= nil)
    t.same_list(scanned.jars, { own, own_kotlin, apex })
    t.raw_eq(scanned.stats.scanned, 7)
    t.truthy(scanned.stats.excluded >= 3)
  end)

  t.it("returns nil when no target jar survives", function()
    local scanned = fallback.scan(DIR, defaults, engine, {
      list_jars = function()
        return { host, stub }
      end,
    })
    t.raw_eq(scanned, nil)
  end)

  t.it("returns nil when the base directory has no jars", function()
    local scanned = fallback.scan(DIR, defaults, engine, {
      list_jars = function()
        return {}
      end,
    })
    t.raw_eq(scanned, nil)
  end)

  t.it("caches the scan result by manifest signature and honours invalidate", function()
    fallback._reset()
    local calls = 0
    local other_module = base .. "/libcore/core-oj/android_common/combined/core-oj.jar"
    local list = function()
      calls = calls + 1
      return { own, other_module }
    end
    local first = fallback.scan(DIR, defaults, engine, { list_jars = list, sig = "sig-1" })
    t.raw_eq(calls, 1)
    t.raw_eq(#first.jars, 2)
    local second = fallback.scan(DIR, defaults, engine, { list_jars = list, sig = "sig-1" })
    t.raw_eq(calls, 1, "same signature reuses the cached scan")
    t.raw_eq(second, first, "the cached result object is reused")
    fallback.scan(DIR, defaults, engine, { list_jars = list, sig = "sig-2" })
    t.raw_eq(calls, 2, "a changed signature rescans")
    fallback.invalidate(DIR)
    fallback.scan(DIR, defaults, engine, { list_jars = list, sig = "sig-2" })
    t.raw_eq(calls, 3, "invalidate clears the scan cache")
  end)
end)

t.describe("fallback_jars.collect", function()
  t.it("reports failure without vim.system and does not throw", function()
    fallback._reset()
    local got_ok, got_msg = nil, nil
    if _G.vim == nil then
      local started = fallback.collect("/aosp", DIR, function(ok, msg)
        got_ok, got_msg = ok, msg
      end)
      t.raw_eq(started, false)
      t.raw_eq(got_ok, false)
      t.truthy(type(got_msg) == "string" and got_msg ~= "")
    end
  end)
end)
