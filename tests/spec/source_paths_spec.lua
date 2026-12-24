-- spec/source_paths_spec.lua: workspace-relative source root planning.
-- The jdt.ls client root itself is a valid source root; dropping it used to
-- leave a `core/java` workspace with zero source paths and broken gd.

local t = require("t")
local sp = require("aosp-nav.java.source_paths")
local mi = require("aosp-nav.jar.module_index")
local ic = require("aosp-nav.jar.index_cache")
local json = require("aosp-nav.infra.json")

ic._set_codec(json)

local ROOT = "/aosp"
local FOLDER = "/aosp/frameworks/base/core/java"

local function contains(list, value)
  for _, v in ipairs(list or {}) do
    if v == value then
      return true
    end
  end
  return false
end

local function plan(entries, folder)
  local cfg = { source_roots = entries }
  local io_ = {
    is_dir = function(p)
      return p == FOLDER or p == FOLDER .. "/android/util" or p == "/aosp/elsewhere"
    end,
  }
  return sp.collect_desired(cfg, ROOT, folder or FOLDER, {}, io_, function()
    return nil
  end)
end

t.describe("java.source_paths: relative entries", function()
  t.it("maps a source root equal to the workspace folder to '.'", function()
    local r = plan({ FOLDER })
    t.same_list(r.rel_paths, { "." })
    t.raw_eq(r.skipped_outside, 0, "the client root is not outside itself")
    t.same_list(r.abs_paths, { FOLDER })
  end)

  t.it("keeps '.', a child root and a truly outside root distinct", function()
    local r = plan({ FOLDER, FOLDER .. "/android/util", "/aosp/elsewhere" })
    t.same_list(r.rel_paths, { ".", "android/util" })
    t.raw_eq(r.skipped_outside, 1)
  end)

  t.it("a normal child root is unchanged", function()
    local r = plan({ FOLDER .. "/android/util" })
    t.same_list(r.rel_paths, { "android/util" })
    t.raw_eq(r.skipped_outside, 0)
  end)
end)

-- source-only (no build index): derive a module source root from the active
-- file so an unbuilt tree can still jump inside the edited module.
t.describe("java.source_paths: no-index derivation", function()
  local function no_index_plan(opts)
    opts = opts or {}
    local dirs = opts.dirs or {}
    local files = opts.files or {}
    local io_ = {
      is_dir = function(p)
        return dirs[p] == true
      end,
      is_file = function(p)
        return files[p] == true
      end,
    }
    return sp.collect_desired(
      { source_roots = {} },
      ROOT,
      opts.folder or ROOT,
      opts.modules, -- nil -> auto branch -> load_index() == nil
      io_,
      function()
        return nil
      end,
      nil,
      opts.file
    )
  end

  t.it("BP dir named java is itself the source root", function()
    local bp = "/aosp/frameworks/base/core/java"
    local r = no_index_plan({
      file = bp .. "/android/util/ArrayUtils.java",
      files = { [bp .. "/Android.bp"] = true },
      dirs = { [bp] = true },
    })
    t.truthy(r.no_index)
    t.same_list(r.abs_paths, { bp })
    t.same_list(r.rel_paths, { "frameworks/base/core/java" })
  end)

  t.it("src/java wins over src and is not combined with it", function()
    local module = "/aosp/frameworks/opt/telephony"
    local src_java = module .. "/src/java"
    local r = no_index_plan({
      file = src_java .. "/android/telephony/Phone.java",
      files = { [module .. "/Android.bp"] = true },
      dirs = { [src_java] = true, [module .. "/src"] = true },
    })
    t.same_list(r.abs_paths, { src_java })
  end)

  t.it("Connectivity-style src is used when src/java is absent", function()
    local module = "/aosp/packages/modules/Connectivity/framework"
    local src = module .. "/src"
    local r = no_index_plan({
      file = src .. "/android/net/ConnectivityManager.java",
      files = { [module .. "/Android.bp"] = true },
      dirs = { [src] = true, [module .. "/java"] = true },
    })
    t.same_list(r.abs_paths, { src })
  end)

  t.it("no file and root folder yields no roots (honest empty state)", function()
    local r = no_index_plan({ files = { ["/aosp/Android.bp"] = true } })
    t.same_list(r.abs_paths, {})
  end)

  t.it("derives the active java root from a canonical file outside the checkout", function()
    -- nvim 0.12 canonicalizes an externally linked buffer name: the file is
    -- outside ROOT but inside the ownership anchor (the client root).
    local vendor = "/vendor/bundle"
    local module = vendor .. "/packages/modules/Wifi/service"
    local src = module .. "/java"
    local file = src .. "/com/android/server/wifi/Foo.java"
    local opts = {
      folder = vendor,
      file = file,
      files = { [module .. "/Android.bp"] = true },
      dirs = { [vendor] = true, [module] = true, [src] = true },
    }
    local r = no_index_plan(opts)
    t.truthy(r.no_index)
    t.same_list(r.abs_paths, { src })
    t.same_list(r.rel_paths, { "packages/modules/Wifi/service/java" })
    -- Without the active file there is no other module signal in the anchor.
    opts.file = nil
    t.same_list(no_index_plan(opts).abs_paths, {})
  end)

  t.it("selected modules add their source dirs so a root window can cross modules", function()
    -- A Wifi file with no build index: the active module gives one root, and
    -- the root window's default modules supply the framework sources. Without
    -- this, gd from Wifi into Context.java finds nothing on an unbuilt tree.
    local wifi = "/aosp/packages/modules/Wifi/framework/java/com/android/wifi/WifiManager.java"
    local wifi_bp = "/aosp/packages/modules/Wifi/framework/java/Android.bp"
    local fw_core = "/aosp/frameworks/base/core/java"
    local fw_svc = "/aosp/frameworks/base/services/core"
    local r = no_index_plan({
      file = wifi,
      modules = { "frameworks/base/core/java", "frameworks/base/services/core" },
      files = {
        [wifi_bp] = true,
        [fw_core .. "/Android.bp"] = true,
        [fw_svc .. "/Android.bp"] = true,
      },
      dirs = {
        ["/aosp/packages/modules/Wifi/framework/java"] = true,
        [fw_core] = true,
        [fw_svc] = true,
        [fw_svc .. "/java"] = true,
      },
    })
    t.truthy(r.no_index)
    -- active module first, then default modules; services/core (no java
    -- basename) resolves to its java/ child, deduped against the active root
    t.same_list(r.abs_paths, {
      "/aosp/packages/modules/Wifi/framework/java",
      fw_core,
      fw_svc .. "/java",
    })
    t.same_list(r.rel_paths, {
      "packages/modules/Wifi/framework/java",
      "frameworks/base/core/java",
      "frameworks/base/services/core/java",
    })
  end)

  t.it("a selected module that does not exist contributes nothing", function()
    local r = no_index_plan({
      modules = { "frameworks/base/gone" },
      files = { ["/aosp/Android.bp"] = true },
    })
    t.same_list(r.abs_paths, {})
  end)
end)

-- Regression: the build index can record a module under its real path while
-- the jdt.ls client root keeps the symlink alias (or the other way round).
-- The edited module's OWN source root must still be injected; dependency
-- roots stay on the jar side.
t.describe("java.source_paths: active module root with alias coordinates", function()
  local WINDOW = "/aosp/packages/modules/X"
  local REAL_WINDOW = "/aosp/vendor/bundle/packages/modules/X"
  local OWN_ROOT = REAL_WINDOW .. "/service/java"
  local FILE = OWN_ROOT .. "/com/example/server/Foo.java"
  local FRAMEWORK_ROOT = "/aosp/frameworks/base/core/java"

  local function fixture()
    local parsed = {
      ["x-framework"] = {
        path = { "packages/modules/X/framework" },
        srcs = { "packages/modules/X/framework/java/com/example/X.java" },
        static_libs = { "framework-util" },
      },
      ["x-service"] = {
        path = { "vendor/bundle/packages/modules/X/service" },
        srcs = { "vendor/bundle/packages/modules/X/service/java/com/example/server/Foo.java" },
      },
      ["x-service-wrapper"] = {
        path = { "packages/modules/X/service" },
        srcs = {},
        static_libs = { "x-service" },
      },
      ["framework-util"] = {
        path = { "frameworks/base" },
        srcs = { "frameworks/base/core/java/android/content/Context.java" },
      },
    }
    local dirs = {}
    for _, p in ipairs({
      "/aosp/packages/modules/X/framework/java",
      OWN_ROOT,
      FRAMEWORK_ROOT,
    }) do
      dirs[p] = true
    end
    local io_ = {
      is_dir = function(p)
        return dirs[p] == true
      end,
      realpath = function(p)
        if p == WINDOW then
          return REAL_WINDOW
        end
        if p:find(WINDOW .. "/", 1, true) == 1 then
          return REAL_WINDOW .. p:sub(#WINDOW + 1)
        end
        return p
      end,
    }
    local index = mi.build_index(parsed)
    return io_, function()
      return index
    end
  end

  t.it("injects the edited module's java root even when index paths are aliased", function()
    local io_, load_index = fixture()
    local r =
      sp.collect_desired({ source_roots = {} }, ROOT, WINDOW, nil, io_, load_index, nil, FILE)
    t.truthy(r.rel_paths[1] ~= nil)
    t.truthy(contains(r.rel_paths, "service/java"))
    t.truthy(contains(r.rel_paths, "framework/java"))
    t.falsy(contains(r.rel_paths, "frameworks/base/core/java"))
    t.raw_eq(r.skipped_outside, 1, "the framework dependency root stays outside the client root")
  end)

  t.it("injects the same root when the buffer name keeps the alias path", function()
    local io_, load_index = fixture()
    local r = sp.collect_desired(
      { source_roots = {} },
      ROOT,
      WINDOW,
      nil,
      io_,
      load_index,
      nil,
      WINDOW .. "/service/java/com/example/server/Foo.java"
    )
    t.truthy(contains(r.rel_paths, "service/java"))
    t.raw_eq(r.skipped_outside, 1)
  end)

  t.it(
    "keeps the own root when every selected module is a dependency outside the window",
    function()
      local io_, load_index = fixture()
      -- Simulates an auto selection that produced no usable root in the window:
      -- only a dependency module is selected, but the edited file's own root
      -- must still reach the fragment.
      local r = sp.collect_desired(
        { source_roots = {} },
        ROOT,
        WINDOW,
        { "frameworks/base" },
        io_,
        load_index,
        nil,
        FILE
      )
      t.same_list(r.rel_paths, { "service/java" })
      t.raw_eq(r.skipped_outside, 1)
    end
  )

  t.it("derives the module root from Android.bp when the index has no own java srcs", function()
    local io_ = {
      is_dir = function(p)
        return p == OWN_ROOT
      end,
      is_file = function(p)
        return p == REAL_WINDOW .. "/service/Android.bp"
      end,
      realpath = function(p)
        if p == WINDOW then
          return REAL_WINDOW
        end
        if p:find(WINDOW .. "/", 1, true) == 1 then
          return REAL_WINDOW .. p:sub(#WINDOW + 1)
        end
        return p
      end,
    }
    local index = mi.build_index({
      ["x-generated"] = {
        path = { "vendor/bundle/packages/modules/X/service" },
        srcs = { "out/soong/generated/Foo.java" },
      },
    })
    local r = sp.collect_desired({ source_roots = {} }, ROOT, WINDOW, {}, io_, function()
      return index
    end, nil, FILE)
    t.same_list(r.rel_paths, { "service/java" })
  end)

  t.it("does not inject a dependency root just because it canonicalizes inside", function()
    local io_, load_index = fixture()
    local outside = "/outside/tree/core/java"
    io_.realpath = function(p)
      if p == outside then
        return OWN_ROOT
      end
      if p == WINDOW then
        return REAL_WINDOW
      end
      if p:find(WINDOW .. "/", 1, true) == 1 then
        return REAL_WINDOW .. p:sub(#WINDOW + 1)
      end
      return p
    end
    local r = sp.collect_desired(
      { source_roots = { outside } },
      ROOT,
      WINDOW,
      nil,
      io_,
      load_index,
      nil,
      FILE
    )
    -- It IS a canonical alias of the window, so it is injectable (that is the
    -- point of canonical_rel); it resolves to the same relative root and is
    -- deduped against the active module root.
    t.truthy(contains(r.rel_paths, "service/java"))
    t.raw_eq(#r.rel_paths, 2)
  end)
end)

-- No aggregate_modules: the default nearest-.git module root can be a symlink
-- that escapes the checkout. The soong index still names that module's roots
-- relative to the checkout, so they exist but resolve in the OTHER tree and
-- are skipped as outside the client root. The edited file must still get a
-- source root inside its own window, or jdt.ls reports an empty package.
t.describe("java.source_paths: escaping module without aggregation", function()
  local WINDOW = "/external/window/frameworks/base"
  local OWN_ROOT = WINDOW .. "/core/java"
  local FILE = OWN_ROOT .. "/android/app/FakeActivity.java"
  local INDEX_ROOT = "/aosp/frameworks/base/core/java"

  local function fixture()
    local dirs = {
      [INDEX_ROOT] = true,
      [WINDOW] = true,
      [WINDOW .. "/core"] = true,
      [OWN_ROOT] = true,
    }
    local io_ = {
      is_dir = function(p)
        return dirs[p] == true
      end,
      is_file = function(p)
        return p == FILE
      end,
      realpath = function(p)
        return p
      end,
    }
    local index = mi.build_index({
      ["fw-core"] = {
        path = { "frameworks/base" },
        srcs = { "frameworks/base/core/java/android/app/FakeActivity.java" },
      },
    })
    return io_, function()
      return index
    end
  end

  t.it("injects the edited file's own java root from the escaped module", function()
    local io_, load_index = fixture()
    local r =
      sp.collect_desired({ source_roots = {} }, ROOT, WINDOW, nil, io_, load_index, nil, FILE)
    t.truthy(contains(r.rel_paths, "core/java"))
    t.truthy(contains(r.abs_paths, INDEX_ROOT), "checkout-side index roots are still reported")
    t.truthy(contains(r.abs_paths, OWN_ROOT))
    t.raw_eq(r.skipped_outside, 1, "the checkout-side copy stays outside this client root")
  end)

  t.it("injects the same root when the buffer keeps the checkout alias", function()
    local io_, load_index = fixture()
    local alias_window = "/aosp/linked/frameworks/base"
    local alias_file = alias_window .. "/core/java/android/app/FakeActivity.java"
    io_.realpath = function(p)
      if p == alias_window then
        return WINDOW
      end
      if p:find(alias_window .. "/", 1, true) == 1 then
        return WINDOW .. p:sub(#alias_window + 1)
      end
      return p
    end
    local r =
      sp.collect_desired({ source_roots = {} }, ROOT, WINDOW, nil, io_, load_index, nil, alias_file)
    t.same_list(r.rel_paths, { "core/java" })
    t.truthy(contains(r.abs_paths, OWN_ROOT))
  end)

  t.it("never contributes a root above the module window", function()
    local io_, load_index = fixture()
    local escaped = "/external/window/Elsewhere.java"
    local r =
      sp.collect_desired({ source_roots = {} }, ROOT, WINDOW, nil, io_, load_index, nil, escaped)
    t.raw_eq(#r.rel_paths, 0)
  end)
end)

-- Aggregate windows get EVERY java/kotlin root below the configured directory
-- from java_roots_under (session.client_source_paths). The unconditional own
-- root injection must not also fire there: it duplicates one of those roots,
-- moves it to the front of the settings list and changes the injected count.
t.describe("java.source_paths: aggregate window leaves own roots to java_roots_under", function()
  local CHECKOUT = "/aosp"
  local AGG_ALIAS = CHECKOUT .. "/vendor/bundle" -- checkout-relative symlink
  local AGG = "/external/aggregate" -- canonical client root (escapes checkout)
  local OWN = AGG .. "/frameworks/base/java"
  local FILE_ALIAS = AGG_ALIAS .. "/frameworks/base/java/android/app/FakeActivity.java"
  local FILE = OWN .. "/android/app/FakeActivity.java"
  local INDEX_ROOT = CHECKOUT .. "/frameworks/base/core/java"

  local function fixture()
    local dirs = {
      [CHECKOUT] = true,
      [AGG_ALIAS] = true,
      [AGG] = true,
      [AGG .. "/frameworks"] = true,
      [AGG .. "/frameworks/base"] = true,
      [OWN] = true,
      [INDEX_ROOT] = true,
    }
    local io_ = {
      is_dir = function(p)
        return dirs[p] == true
      end,
      is_file = function(p)
        return p == FILE or p == FILE_ALIAS
      end,
      realpath = function(p)
        if p == AGG_ALIAS then
          return AGG
        end
        if p:find(AGG_ALIAS .. "/", 1, true) == 1 then
          return AGG .. p:sub(#AGG_ALIAS + 1)
        end
        return p
      end,
    }
    local index = mi.build_index({
      ["fw-core"] = {
        path = { "frameworks/base" },
        srcs = { "frameworks/base/core/java/android/app/FakeActivity.java" },
      },
    })
    return io_, function()
      return index
    end
  end

  local function aggregate_cfg()
    return {
      source_roots = {},
      android_root = "google/aosp",
      aggregate_modules = { "vendor/bundle" },
    }
  end

  t.it("does not inject the edited file's own java root into an aggregate window", function()
    local io_, load_index = fixture()
    local r =
      sp.collect_desired(aggregate_cfg(), CHECKOUT, AGG, nil, io_, load_index, nil, FILE_ALIAS)
    t.raw_eq(#r.rel_paths, 0, "the aggregate's java roots are injected by java_roots_under")
    t.truthy(contains(r.abs_paths, INDEX_ROOT), "checkout-side index roots are still reported")
    t.falsy(contains(r.abs_paths, OWN), "no duplicate own root in the live-sync set")
    t.raw_eq(r.skipped_outside, 1, "the checkout-side copy stays outside the aggregate window")
  end)

  t.it("still injects the own root when the same window has no aggregate config", function()
    local io_, load_index = fixture()
    local cfg = { source_roots = {} }
    local r = sp.collect_desired(cfg, CHECKOUT, AGG, nil, io_, load_index, nil, FILE_ALIAS)
    t.same_list(r.rel_paths, { "frameworks/base/java" })
    t.truthy(contains(r.abs_paths, OWN))
  end)
end)

-- own out -> backup fallback: sourcePaths must remain identical even though
-- the raw index has disappeared. The strict jar loader must still reject it.
t.describe("java.source_paths: compact index stability across fallback", function()
  t.it("keeps the same roots while strict jar loading returns nil", function()
    mi._reset_cache()
    local window = "/aosp/frameworks/base"
    local entries = {
      ["fw"] = {
        path = { "frameworks/base" },
        srcs = {
          "frameworks/base/core/java/android/app/FakeActivity.java",
          "frameworks/base/services/core/java/android/app/FakeService.java",
        },
        jars = { "out/fw.jar" },
      },
    }
    local payload = ic.encode(mi.build_index(entries), { deps_m = 10, ninja_m = 20 })
    local own = true
    local io_ = {
      is_dir = function()
        return true
      end,
      read_file = function()
        return own and json.encode(entries) or nil
      end,
      decode = json.decode,
      stat = function()
        if own then
          return { mtime_ms = 10 }
        end
        return nil
      end,
    }
    local opts = {
      compact_read = function()
        return payload
      end,
      compact_write = function()
        error("source-path fallback must not write the compact cache")
      end,
    }
    local modules = mi.auto_modules_for_folder(
      mi.load_index(ROOT, nil, io_.read_file, io_.decode, io_.stat, opts),
      ROOT,
      window,
      {}
    )
    local before = sp.collect_desired({ source_roots = {} }, ROOT, window, modules, io_, function()
      return mi.load_index(ROOT, nil, io_.read_file, io_.decode, io_.stat, opts)
    end)
    own = false
    local after = sp.collect_desired({ source_roots = {} }, ROOT, window, modules, io_, function()
      return mi.load_index(ROOT, nil, io_.read_file, io_.decode, io_.stat, {
        compact_read = opts.compact_read,
        compact_write = opts.compact_write,
        allow_stale_compact = true,
      })
    end)
    t.same_list(after.rel_paths, before.rel_paths)
    t.raw_eq(#after.rel_paths, 2)
    t.falsy(after.no_index)
    t.falsy(mi.load_index(ROOT, nil, io_.read_file, io_.decode, io_.stat, opts))
  end)
end)
