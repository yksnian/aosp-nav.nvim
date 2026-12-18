-- config_spec: option merge + effective exclusion semantics
local t = require("t")
local config = require("aosp-nav.config")
local defaults = require("aosp-nav.defaults").defaults

t.describe("config.merge", function()
  t.it("fills the small default surface", function()
    local c = config.merge({})
    t.raw_eq(c.enabled, true)
    t.raw_eq(c.cpp.enabled, true)
    t.raw_eq(c.kotlin.enabled, true)
    t.raw_eq(c.log_level, "info")
    t.same_list(c.exclude.jars, {})
    t.same_list(c.exclude.paths, {})
    t.same_list(c.exclude.globs, {})
    t.same_list(c.source_roots, {})
  end)

  t.it("has no derived knobs (autobuild / prebuilt / ktlsp / debounce)", function()
    local c = config.merge({})
    t.raw_eq(c.scope, "auto", "window scope defaults to derivation from cwd + active file")
    t.raw_eq(
      config.merge({ scope = "tree" }).scope,
      "tree",
      "tree scope is an explicit escape hatch"
    )
    t.raw_eq(c.java, nil, "picker selection is state, not configuration")
    t.raw_eq(c.cpp.use_prebuilt, nil)
    t.raw_eq(c.cpp.restart_debounce_ms, nil)
    t.raw_eq(c.kotlin.bootstrap_ktlsp, nil)
    t.raw_eq(c.notify, nil, "notices are always shown")
  end)

  t.it("merges nested maps and replaces lists", function()
    local c = config.merge({
      cpp = { enabled = false },
      exclude = { jars = { "mine", "stubs" } },
      source_roots = { "external/foo/src" },
    })
    t.raw_eq(c.cpp.enabled, false)
    t.same_list(c.exclude.jars, { "mine", "stubs" })
    t.same_list(c.exclude.paths, {}, "sibling default kept")
    t.same_list(c.source_roots, { "external/foo/src" })
  end)
end)

t.describe("config.aggregate_modules", function()
  t.it("defaults to an empty list (strict nearest-.git roots)", function()
    local c = config.merge({})
    t.same_list(c.aggregate_modules, {})
    t.raw_eq(config.defaults.aggregate_modules ~= nil, true)
    c.aggregate_modules[1] = "mutated"
    t.same_list(config.merge({}).aggregate_modules, {}, "merge deep-copies the default list")
  end)

  t.it("is a list option: user lists replace, never append", function()
    local c = config.merge({ aggregate_modules = { "vendor/bundle", "other/sibling" } })
    t.same_list(c.aggregate_modules, { "vendor/bundle", "other/sibling" })
    local d = config.merge({ aggregate_modules = { { path = "vendor/x" } } })
    t.raw_eq(#d.aggregate_modules, 1)
    t.raw_eq(d.aggregate_modules[1].path, "vendor/x")
  end)

  t.it("normalizes, dedupes, sorts longest-first and warns once", function()
    local cfg = config.merge({
      android_root = "/t/android17",
      aggregate_modules = {
        "vendor/bundle",
        {
          path = "/t/android17/vendor/bundle/frameworks/base",
          checkout = "/t/android17/google/aosp",
        },
        "/t/android17/vendor/bundle", -- canonical duplicate of the first
        "/t/android17/missing", -- nonexistent
        42, -- wrong type
        { path = "/t/android17/vendor/bundle/frameworks", checkout = "/t/nope" },
      },
    })
    local warns = {}
    local norm = config.normalize_aggregate_modules(cfg, {
      canon = function(p)
        if p == "/t/android17/missing" or p == "/t/nope" then
          return nil
        end
        return p
      end,
      is_dir = function(p)
        return p ~= "/t/android17/missing" and p ~= "/t/nope"
      end,
      warn = function(msg)
        warns[#warns + 1] = msg
      end,
    })
    t.raw_eq(#norm, 2, "only the two valid canonical directories survive")
    t.raw_eq(norm[1].abs, "/t/android17/vendor/bundle/frameworks/base", "most specific first")
    t.raw_eq(norm[1].checkout, "/t/android17/google/aosp")
    t.raw_eq(norm[2].abs, "/t/android17/vendor/bundle")
    t.raw_eq(norm[2].checkout, nil)
    t.raw_eq(#warns, 1, "all invalid entries produce ONE warning")
    t.truthy(warns[1]:find("invalid or missing", 1, true))
    t.raw_eq(#cfg.aggregate_modules, 6, "normalization does not mutate the config")
  end)

  t.it("keeps configuration order for equal-length entries", function()
    local cfg = config.merge({
      aggregate_modules = { "/t/aaa", "/t/bbb", "/t/ccc" },
    })
    local norm = config.normalize_aggregate_modules(cfg, function(p)
      return p
    end)
    t.same_list({ norm[1].abs, norm[2].abs, norm[3].abs }, { "/t/aaa", "/t/bbb", "/t/ccc" })
  end)

  t.it("resolves a relative checkout against the auto-detected root", function()
    local cfg = config.merge({
      _auto_root = "/auto/android17",
      aggregate_modules = { { path = "vendor/bundle", checkout = "google/aosp" } },
    })
    local norm = config.normalize_aggregate_modules(cfg, function(p)
      return p
    end)
    t.raw_eq(norm[1].abs, "/auto/android17/vendor/bundle")
    t.raw_eq(norm[1].checkout, "/auto/android17/google/aosp")
  end)

  t.it("resolves fragment entries through seeds when android_root is a fragment", function()
    local cfg = config.merge({
      android_root = "google/aosp",
      aggregate_modules = {
        "vendor/bundle",
        { path = "vendor/bundle/frameworks/base", checkout = "google/aosp" },
      },
    })
    local known = {
      ["/t/android17/google/aosp"] = true,
      ["/t/android17/vendor/bundle"] = true,
      ["/t/android17/vendor/bundle/frameworks/base"] = true,
    }
    local norm = config.normalize_aggregate_modules(cfg, {
      canon = function(p)
        return p
      end,
      is_dir = function(p)
        return known[p] == true
      end,
      seeds = { "/t/android17/vendor/bundle/frameworks/base/java/A.java", "/t/android17" },
    })
    t.raw_eq(#norm, 2, "both relative entries resolve without an absolute android_root")
    t.raw_eq(norm[1].abs, "/t/android17/vendor/bundle/frameworks/base", "most specific first")
    t.raw_eq(norm[1].checkout, "/t/android17/google/aosp", "the checkout fragment resolves too")
    t.raw_eq(norm[2].abs, "/t/android17/vendor/bundle")
    t.raw_eq(norm[2].checkout, nil)
  end)

  t.it("resolves an aggregate-only relative fragment with no android_root", function()
    local cfg = config.merge({ aggregate_modules = { "vendor/bundle" } })
    local known = { ["/t/android17/vendor/bundle"] = true }
    local norm = config.normalize_aggregate_modules(cfg, {
      -- The seed is the checkout alias; realpath names the external bundle.
      canon = function(p)
        if p == "/t/android17/google/aosp/vendor/bundle" then
          return "/t/android17/vendor/bundle"
        end
        return p
      end,
      is_dir = function(p)
        return known[p] == true
      end,
      -- The document was opened through a checkout link; cwd/checkout/seeds
      -- still name the external bundle without an absolute android_root.
      seeds = { "/t/android17/google/aosp/vendor/bundle/java/A.java", "/t/android17/google/aosp" },
    })
    t.raw_eq(#norm, 1, "the aggregate fragment survives without any android_root")
    t.raw_eq(norm[1].abs, "/t/android17/vendor/bundle")
  end)

  t.it(
    "a fragment anchor without seeds drops entries instead of inventing relative paths",
    function()
      local cfg = config.merge({
        android_root = "google/aosp",
        aggregate_modules = { "vendor/bundle" },
      })
      local warns = {}
      local norm = config.normalize_aggregate_modules(cfg, {
        is_dir = function()
          return false
        end,
        warn = function(msg)
          warns[#warns + 1] = msg
        end,
      })
      t.same_list(norm, {})
      t.raw_eq(#warns, 1)
    end
  )

  t.it("tolerates a nil/empty option surface", function()
    t.same_list(config.normalize_aggregate_modules(nil, nil), {})
    t.same_list(config.normalize_aggregate_modules({ aggregate_modules = "bad" }, nil), {})
  end)
end)

t.describe("effective_exclusions", function()
  t.it("defaults + user, deduped", function()
    local c = config.merge({ exclude = { jars = { "mine", "stubs" } } })
    local ex = config.effective_exclusions(c, defaults)
    local saw_mine, saw_stubs_once = false, 0
    local first_default_kept = false
    for _, v in ipairs(ex.jars) do
      if v == "mine" then
        saw_mine = true
      end
      if v == "stubs" then
        saw_stubs_once = saw_stubs_once + 1
      end
      if v == "^R\\.jar$" then
        first_default_kept = true
      end
    end
    t.truthy(saw_mine)
    t.raw_eq(saw_stubs_once, 1, "user entry shadowing a default keeps the default out once")
    t.truthy(first_default_kept, "the built-in stub rules always apply")
  end)

  t.it("there is no replace mode: the stub defaults cannot be dropped", function()
    local c = config.merge({ exclude = { jars = { "mine" } } })
    local ex = config.effective_exclusions(c, defaults)
    t.truthy(#ex.jars > 1, "defaults still present")
  end)
end)

t.describe("user_exclusions", function()
  t.it("returns only user entries, never the built-in defaults", function()
    local c = config.merge({ exclude = { jars = { "mine" }, paths = { "vendor/" } } })
    local user = config.user_exclusions(c)
    t.same_list(user.jars, { "mine" })
    t.same_list(user.paths, { "vendor/" })
    t.same_list(user.globs, {})
    t.raw_eq(config.has_user_exclusions(user), true)
    t.raw_eq(config.has_user_exclusions(config.user_exclusions(config.merge({}))), false)
  end)
end)
