-- runtime_wiring_spec: the two-level root contract that replaced the lifted
-- workspace chain. checkout anchors jars/cache; module_root anchors jdt.ls.

local t = require("t")
local pathutil = require("aosp-nav.util.path")
local module_root_mod = require("aosp-nav.java.module_root")
local channel = require("aosp-nav.java.jdtls_channel")
local session = require("aosp-nav.session")
local fs = require("aosp-nav.infra.fs")

local CHECKOUT = "/tmp/runtime-wiring/aosp"
local OUTSIDE = "/tmp/runtime-wiring/other/sibling"
local AGG = CHECKOUT .. "/vendor/bundle"

local function io_stub(markers)
  markers = markers or {}
  return {
    realpath = function(p)
      return pathutil.normalize(p)
    end,
    is_dir = function(p)
      return markers[p] == "dir"
    end,
    is_file = function(p)
      return markers[p] == "file"
    end,
  }
end

t.describe("runtime wiring: module_root resolution", function()
  t.it("cwd == checkout yields the checkout (root window)", function()
    local file = CHECKOUT .. "/packages/modules/Conn/framework/java/Conn.java"
    local root = module_root_mod.module_root_for(file, {
      cfg = { scope = "auto" },
      checkout = CHECKOUT,
      aggregates = {},
      io = io_stub({ [file] = "file" }),
      cwd = CHECKOUT,
    })
    t.raw_eq(root, CHECKOUT)
  end)

  t.it("a cwd elsewhere yields the nearest .git project, never a lift", function()
    local git = CHECKOUT .. "/packages/modules/Conn"
    local file = git .. "/framework/java/Conn.java"
    local root = module_root_mod.module_root_for(file, {
      cfg = { scope = "auto" },
      checkout = CHECKOUT,
      aggregates = {},
      io = io_stub({ [file] = "file", [git .. "/.git"] = "dir" }),
      cwd = OUTSIDE,
    })
    t.raw_eq(root, git)
  end)

  t.it("scope=tree forces the checkout for in-tree documents", function()
    local file = CHECKOUT .. "/packages/modules/Wifi/framework/java/Wifi.java"
    local root = module_root_mod.module_root_for(file, {
      cfg = { scope = "tree" },
      checkout = CHECKOUT,
      aggregates = {},
      io = io_stub({ [file] = "file" }),
      cwd = OUTSIDE,
    })
    t.raw_eq(root, CHECKOUT)
  end)

  t.it("an out-of-tree document without an aggregate has no module_root", function()
    local file = OUTSIDE .. "/com/example/Lib.java"
    local root = module_root_mod.module_root_for(file, {
      cfg = { scope = "auto" },
      checkout = CHECKOUT,
      aggregates = {},
      io = io_stub({ [file] = "file" }),
      cwd = CHECKOUT,
    })
    t.falsy(root, "cwd == checkout never claims a canonical out-of-tree URI")
  end)

  t.it("the longest aggregate entry wins and becomes the module_root", function()
    local file = AGG .. "/first/java/com/example/Lib.java"
    local root = module_root_mod.module_root_for(file, {
      cfg = {},
      checkout = CHECKOUT,
      aggregates = {
        { abs = CHECKOUT .. "/vendor" },
        { abs = AGG },
      },
      io = io_stub({ [file] = "file" }),
      cwd = CHECKOUT,
    })
    t.raw_eq(root, AGG)
  end)

  t.it("the .git walk never escapes the checkout boundary", function()
    local file = CHECKOUT .. "/frameworks/base/x.java"
    local root = module_root_mod.module_root_for(file, {
      cfg = {},
      checkout = CHECKOUT,
      aggregates = {},
      io = io_stub({ [file] = "file", ["/tmp/runtime-wiring/.git"] = "dir" }),
      cwd = OUTSIDE,
    })
    t.raw_eq(root, CHECKOUT, "a stray marker above the checkout is ignored")
  end)

  t.it("reuse_root returns an existing client's root verbatim", function()
    local clients = {
      { id = 2, config = { root_dir = "/alias/root/" }, attached_buffers = {} },
      { id = 1, config = { root_dir = "/prev/root" }, attached_buffers = { [7] = true } },
    }
    t.raw_eq(module_root_mod.reuse_root(clients, { prev_buf = 7 }), "/prev/root")
    t.raw_eq(module_root_mod.reuse_root(clients, {}), "/prev/root", "last client without prev_buf")
    t.raw_eq(module_root_mod.reuse_root(clients), "/prev/root")
  end)
end)

t.describe("runtime wiring: strict client binding", function()
  t.it("clients with different module_roots never match", function()
    t.truthy(channel.root_matches_client(AGG, AGG))
    t.falsy(channel.root_matches_client(AGG, CHECKOUT))
    t.falsy(channel.root_matches_client(CHECKOUT, AGG))
    t.falsy(channel.root_matches_client(CHECKOUT, "/tmp"))
  end)
end)

t.describe("runtime wiring: aggregate source paths and settings", function()
  local function with_plain_fs(fn)
    local real_io, real_stat = fs.io, fs.stat
    fs.io = function()
      return {
        realpath = function(p)
          return pathutil.normalize(p)
        end,
        is_dir = function(p)
          return p:find("/vendor/bundle", 1, true) ~= nil
        end,
        is_file = function(p)
          return false
        end,
        stat = function()
          return nil
        end,
      }
    end
    fs.stat = function()
      return nil
    end
    local results = { pcall(fn) }
    fs.io, fs.stat = real_io, real_stat
    if not results[1] then
      error(results[2], 0)
    end
    return results[2], results[3]
  end

  local function start_settings(opts)
    opts = opts or {}
    local module_root = opts.module_root or AGG
    local calls = { java_roots = 0, skip_bfs = nil }
    return with_plain_fs(function()
      session.init({
        cfg = function()
          return { enabled = true, kotlin = { enabled = false } }
        end,
        store = {
          read_cache = function()
            return nil
          end,
          load = function()
            return {}
          end,
          read_settings = function()
            return nil
          end,
          write_settings = function() end,
        },
        module_root_for = function()
          return module_root
        end,
        aggregates_for = function()
          return { { abs = AGG, checkout = CHECKOUT } }
        end,
        java_roots_for = function(checkout, target, io_, java_opts)
          calls.java_roots = calls.java_roots + 1
          calls.checkout = checkout
          calls.target = target
          calls.skip_bfs = java_opts and java_opts.skip_bfs
          return { AGG .. "/first/java", AGG .. "/second/kotlin" }
        end,
        workspace_folders = function()
          return { CHECKOUT }
        end,
      })
      local settings = session.start_only_settings(CHECKOUT, module_root)
      return settings, calls
    end)
  end

  t.it("aggregate mode injects java roots from every repo below module_root", function()
    local settings, calls = start_settings()
    t.raw_eq(calls.checkout, CHECKOUT, "java roots are cached under the checkout")
    t.raw_eq(calls.target, AGG)
    t.raw_eq(calls.java_roots, 1)
    t.same_list(settings.project.sourcePaths, { "first/java", "second/kotlin" })
  end)

  t.it("the start fragment never injects the **/* exclusion", function()
    local settings = start_settings()
    local exclusions = settings.import.exclusions
    for _, p in ipairs(exclusions) do
      t.falsy(p == "**/*", "no blanket exclusion after retiring the lift")
    end
  end)

  t.it("a cold start uses cached aggregate roots only", function()
    local _, calls = start_settings()
    t.raw_eq(calls.skip_bfs, true, "no BFS on the FileType path")
  end)

  t.it("a non-aggregate module_root never queries java_roots_for", function()
    local settings, calls = start_settings({ module_root = CHECKOUT })
    t.raw_eq(calls.java_roots, 0)
    t.falsy(settings.project and settings.project.sourcePaths)
  end)

  t.it("the settings scope key separates two module_roots of one checkout", function()
    with_plain_fs(function()
      session.init({
        cfg = function()
          return { enabled = true, kotlin = { enabled = false } }
        end,
        store = {
          read_cache = function()
            return nil
          end,
          load = function()
            return {}
          end,
          read_settings = function()
            return nil
          end,
          write_settings = function() end,
        },
        workspace_folders = function()
          return { CHECKOUT }
        end,
      })
      local a = session._settings_inputs(CHECKOUT, CHECKOUT)
      local b = session._settings_inputs(CHECKOUT, CHECKOUT .. "/packages/modules/Conn")
      t.raw_eq(a.checkout, b.checkout)
      t.falsy(a.scope == b.scope, "module_root is part of the fragment scope key")
    end)
  end)
end)
