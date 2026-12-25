-- state_spec: per-root / global JSON state store on a temp dir.
local t = require("t")
local os = os
local json = require("aosp-nav.infra.json")
local Store = require("aosp-nav.state").Store

local tmp

local function setup_store()
  tmp = os.tmpname()
  os.remove(tmp)
  os.execute("mkdir -p '" .. tmp .. "'")
  return Store.new(tmp)
end

t.describe("state Store", function()
  t.it("loads an empty table for a fresh root", function()
    local s = setup_store()
    local st = s:load("/aosp")
    t.eq(st, {})
    os.execute("rm -rf '" .. tmp .. "'")
  end)

  t.it("saves and reloads state", function()
    local s = setup_store()
    s:save(
      "/aosp",
      { source_root_modules = { "frameworks/base/core/java" }, picker_offered = true }
    )
    local st = s:load("/aosp")
    t.same_list(st.source_root_modules, { "frameworks/base/core/java" })
    t.raw_eq(st.picker_offered, true)
    os.execute("rm -rf '" .. tmp .. "'")
  end)

  t.it("update() mutates atomically", function()
    local s = setup_store()
    s:update("/aosp", function(st)
      st.foo = { "bar" }
      return st
    end)
    s:update("/aosp", function(st)
      st.count = (st.count or 0) + 1
      return st
    end)
    local st = s:load("/aosp")
    t.same_list(st.foo, { "bar" })
    t.raw_eq(st.count, 1)
    os.execute("rm -rf '" .. tmp .. "'")
  end)

  t.it("state files are per-root and distinct from the cache file", function()
    local s = setup_store()
    t.truthy(s:state_file("/aosp") ~= s:state_file("/bosp"))
    t.truthy(s:state_file("/aosp") ~= s:cache_file("/aosp"))
    t.truthy(
      s:cdb_dir("/aosp"):find("aosp%-" .. require("aosp-nav.infra.hash").djb2("/aosp"), 1, false)
    )
    t.truthy(s:cdb_dir("/aosp"):match("/cpp$") ~= nil, "CDB sits under the per-checkout folder")
    os.execute("rm -rf '" .. tmp .. "'")
  end)

  t.it("global state round-trips", function()
    local s = setup_store()
    s:global_save({ kotlin_roots = { ["/aosp"] = { hash = "abc", match_paths = { "/aosp" } } } })
    local g = s:global_load()
    t.raw_eq(g.kotlin_roots["/aosp"].hash, "abc")
    os.execute("rm -rf '" .. tmp .. "'")
  end)

  t.it("cache read/write/remove round-trip", function()
    local s = setup_store()
    t.raw_eq(s:read_cache("/aosp"), nil)
    s:write_cache("/aosp", { version = 8, jars = { "/x/a.jar" } })
    local c = s:read_cache("/aosp")
    t.same_list(c.jars, { "/x/a.jar" })
    s:remove_cache("/aosp")
    t.raw_eq(s:read_cache("/aosp"), nil)
    os.execute("rm -rf '" .. tmp .. "'")
  end)

  t.it("start-settings cache round-trips and is cleared with the jar cache", function()
    local s = setup_store()
    t.raw_eq(s:read_settings("/aosp"), nil)
    t.truthy(s:settings_file("/aosp") ~= s:cache_file("/aosp"))
    local fragment = {
      key = "abc",
      entries = { { scope = "s1", settings = { project = { sourcePaths = { "x" } } } } },
    }
    s:write_settings("/aosp", fragment)
    local c = s:read_settings("/aosp")
    t.raw_eq(c.key, "abc")
    t.raw_eq(c.entries[1].scope, "s1")
    t.same_list(c.entries[1].settings.project.sourcePaths, { "x" })
    s:write_cache("/aosp", { version = 8, jars = { "/x/a.jar" } })
    s:remove_cache("/aosp")
    t.raw_eq(s:read_settings("/aosp"), nil, "a forced jar rescan drops the derived fragment")
    s:write_settings("/aosp", fragment)
    s:clear("/aosp")
    t.raw_eq(s:read_settings("/aosp"), nil, "clearing per-root state drops it too")
    os.execute("rm -rf '" .. tmp .. "'")
  end)

  t.it("compact index cache round-trips and is cleared with per-root state", function()
    local s = setup_store()
    t.raw_eq(s:read_index("/aosp"), nil)
    t.truthy(s:index_file("/aosp") ~= s:cache_file("/aosp"))
    s:write_index("/aosp", "AOSPNAVIDX\t1\t1\t1\t0\nORDER\t\n")
    t.raw_eq(s:read_index("/aosp"), "AOSPNAVIDX\t1\t1\t1\t0\nORDER\t\n")
    s:clear("/aosp")
    t.raw_eq(s:read_index("/aosp"), nil)
    os.execute("rm -rf '" .. tmp .. "'")
  end)

  t.it("per-checkout files share one folder, global stays at the root", function()
    local s = setup_store()
    local h = require("aosp-nav.infra.hash").djb2("/aosp")
    local root_dir = s:root_dir("/aosp")
    t.raw_eq(root_dir:match("[^/]+$"), "aosp-" .. h, "folder is <slug>-<hash>")
    t.truthy(root_dir:find("aosp%-" .. h, 1, false), "folder includes both slug and hash")
    t.raw_eq(s:state_file("/aosp"), root_dir .. "/state.json")
    t.raw_eq(s:cache_file("/aosp"), root_dir .. "/jars.json")
    t.raw_eq(s:cdb_dir("/aosp"), root_dir .. "/cpp")
    t.raw_eq(s:kotlin_workspace():match("/kotlin%-workspace$") ~= nil, true)
    t.eq(s:global_load(), {})
    os.execute("rm -rf '" .. tmp .. "'")
  end)

  t.it(
    "checkout dirs list only <slug>-<hash>; clear_all removes them but keeps shared files",
    function()
      local s = setup_store()
      local h1 = require("aosp-nav.infra.hash").djb2("/aosp")
      local h2 = require("aosp-nav.infra.hash").djb2("/gone/tree")
      local d1 = "aosp-" .. h1
      local d2 = "tree-" .. h2
      local entries = {
        [d1] = "dir",
        [d2] = "dir", -- a checkout deleted from disk
        ["kotlin-workspace"] = "dir",
        ["global.json"] = "file",
        ["aosp-not-a-hash"] = "dir",
        [".migrated-cache-layout"] = "file",
      }
      local removed = {}
      local deps = {
        list = function()
          local out = {}
          for k in pairs(entries) do
            out[#out + 1] = k
          end
          return out
        end,
        remove_dir = function(dir)
          removed[#removed + 1] = dir
        end,
      }
      local dirs = s:checkout_dirs(deps)
      t.eq(#dirs, 2, "only <slug>-<hash> folders")
      local got = {}
      for _, d in ipairs(dirs) do
        got[d] = true
      end
      t.raw_eq(got[d1], true)
      t.raw_eq(got[d2], true)
      t.raw_eq(got["aosp-not-a-hash"], nil)
      t.raw_eq(got["kotlin-workspace"], nil)
      t.raw_eq(got["global.json"], nil)
      t.raw_eq(got[".migrated-cache-layout"], nil)

      local cleared = s:clear_all_checkouts(deps)
      t.eq(#cleared, 2)
      t.eq(#removed, 2)
      -- shared files are never handed to remove_dir
      for _, d in ipairs(removed) do
        t.truthy(d == tmp .. "/" .. d1 or d == tmp .. "/" .. d2)
        t.falsy(d:find("kotlin%-workspace", 1, false))
        t.falsy(d:find("global%.json", 1, false))
      end
      os.execute("rm -rf '" .. tmp .. "'")
    end
  )
end)

t.describe("checkout_slug", function()
  local slug = require("aosp-nav.state").checkout_slug

  t.it("uses the last path segment and drops trailing separators", function()
    t.raw_eq(slug("/aosp"), "aosp")
    t.raw_eq(slug("/aosp/"), "aosp")
    t.raw_eq(slug("/work/aosp///"), "aosp")
    t.raw_eq(slug("C:\\work\\android17\\"), "android17")
  end)

  t.it("replaces unsafe characters and strips leading/trailing dots and dashes", function()
    t.raw_eq(slug("/work/my checkout"), "my_checkout")
    t.raw_eq(slug("/work/.."), "checkout")
    t.raw_eq(slug("/work/---"), "checkout")
    t.raw_eq(slug("/work/-.hidden.-"), "hidden")
    local s = slug("/work/中文 checkout")
    t.truthy(s:match("^[A-Za-z0-9._-]+$") ~= nil, "only safe ASCII characters")
    t.raw_eq(s:sub(-8), "checkout")
    t.falsy(s:find("中", 1, true), "no non-ASCII bytes")
  end)

  t.it("caps the slug at 40 characters", function()
    t.raw_eq(slug("/work/" .. string.rep("a", 60)), string.rep("a", 40))
    t.raw_eq(slug("/work/" .. string.rep("a", 39) .. "-bbbb"), string.rep("a", 39))
  end)

  t.it("falls back to checkout for empty path segments", function()
    t.raw_eq(slug(""), "checkout")
    t.raw_eq(slug("/"), "checkout")
    t.raw_eq(slug("///"), "checkout")
    t.raw_eq(slug(nil), "checkout")
  end)

  t.it("same slug from different absolute paths yields different folders", function()
    local s = setup_store()
    local hash = require("aosp-nav.infra.hash")
    local one = "/one/aosp"
    local two = "/two/aosp"
    t.raw_eq(s:root_dir(one), tmp .. "/aosp-" .. hash.djb2(one))
    t.raw_eq(s:root_dir(two), tmp .. "/aosp-" .. hash.djb2(two))
    t.truthy(s:root_dir(one) ~= s:root_dir(two))
    os.execute("rm -rf '" .. tmp .. "'")
  end)
end)

t.describe("state Store migration", function()
  local function tmpdir(name)
    local d = os.tmpname() .. name
    os.remove(d)
    os.execute("mkdir -p '" .. d .. "'")
    return d
  end

  t.it(
    "moves only shared legacy files; leaves per-checkout artifacts and ktlsp; runs once",
    function()
      local state_mod = require("aosp-nav.state")
      local old = tmpdir("-old")
      local new = tmpdir("-new")
      local h = require("aosp-nav.infra.hash").djb2("/aosp")
      -- Plant legacy artifacts in the data dir.
      local function put(name, content)
        local f = io.open(old .. "/" .. name, "w")
        f:write(content or "x")
        f:close()
      end
      put("global.json", '{"guard_clean_pending":true}')
      put("state-" .. h .. ".json", '{"picker":1}')
      put("jars-" .. h .. ".json", '{"jars":[]}')
      put("ktlsp", "binary") -- must be left alone
      os.execute("mkdir -p '" .. old .. "/cpp-" .. h .. "'")

      local renamed = {}
      local moved = state_mod.migrate_legacy(old, new, {
        list = function(dir)
          if dir ~= old then
            return {}
          end
          return {
            "global.json",
            "state-" .. h .. ".json",
            "jars-" .. h .. ".json",
            "cpp-" .. h,
            "ktlsp",
          }
        end,
        rename = function(src, dst)
          renamed[#renamed + 1] = { src = src, dst = dst }
          return os.rename(src, dst)
        end,
        mkdir = function(dir)
          os.execute("mkdir -p '" .. dir .. "'")
        end,
        marker = new .. "/.migrated-cache-layout",
      })
      t.eq(#moved, 1, "only global.json is migrated")
      t.raw_eq(renamed[1].dst, new .. "/global.json", "shared file lands at cache root")
      t.raw_eq(io.open(new .. "/global.json", "r") ~= nil, true)
      t.raw_eq(io.open(old .. "/ktlsp", "r") ~= nil, true, "ktlsp stays in data")
      t.raw_eq(
        io.open(old .. "/state-" .. h .. ".json", "r") ~= nil,
        true,
        "legacy state stays in data"
      )
      t.raw_eq(
        io.open(old .. "/jars-" .. h .. ".json", "r") ~= nil,
        true,
        "legacy jars stay in data"
      )
      t.raw_eq(
        io.open(new .. "/aosp-" .. h, "r") == nil,
        true,
        "no stale aosp-<hash> folder is recreated"
      )
      -- Second call is a no-op: marker present.
      local again = state_mod.migrate_legacy(old, new, {
        list = function()
          error("must not scan")
        end,
        marker = new .. "/.migrated-cache-layout",
      })
      t.eq(#again, 0)
      os.execute("rm -rf '" .. old .. "' '" .. new .. "'")
    end
  )

  t.it("does not write the done marker when a rename fails (retries next time)", function()
    local state_mod = require("aosp-nav.state")
    local old = "/tmp/aosp-nav-mig-fail-old"
    local new = "/tmp/aosp-nav-mig-fail-new"
    os.execute("rm -rf '" .. old .. "' '" .. new .. "'")
    os.execute("mkdir -p '" .. old .. "'")
    local f = io.open(old .. "/global.json", "w")
    f:write("{}")
    f:close()
    local marker = new .. "/.migrated-cache-layout"
    local calls = 0
    local function run(rename_fn)
      return state_mod.migrate_legacy(old, new, {
        list = function(dir)
          if dir == old then
            return { "global.json" }
          else
            return {}
          end
        end,
        rename = rename_fn,
        mkdir = function(dir)
          os.execute("mkdir -p '" .. dir .. "'")
        end,
        marker = marker,
      })
    end
    -- first attempt: rename fails -> nothing moved -> no marker
    local moved1 = run(function()
      error("cross-device link not permitted")
    end)
    t.eq(#moved1, 0)
    t.raw_eq(io.open(marker, "r") == nil, true, "no marker after a failed move")
    -- second attempt: rename succeeds -> marker written
    local moved2 = run(function(src, dst)
      return os.rename(src, dst)
    end)
    t.eq(#moved2, 1)
    t.raw_eq(io.open(marker, "r") ~= nil, true, "marker written after success")
    os.execute("rm -rf '" .. old .. "' '" .. new .. "'")
  end)

  t.it("does not write the marker when rename returns nil without throwing", function()
    local state_mod = require("aosp-nav.state")
    local old = "/tmp/aosp-nav-mig-nil-old"
    local new = "/tmp/aosp-nav-mig-nil-new"
    os.execute("rm -rf '" .. old .. "' '" .. new .. "'")
    os.execute("mkdir -p '" .. old .. "'")
    local f = io.open(old .. "/global.json", "w")
    f:write("{}")
    f:close()
    local marker = new .. "/.migrated-cache-layout"
    -- os.rename reports failure with nil, NOT by throwing — this is the exact
    -- case the old pcall-only guard mistook for success.
    local moved = state_mod.migrate_legacy(old, new, {
      list = function(dir)
        if dir == old then
          return { "global.json" }
        else
          return {}
        end
      end,
      rename = function()
        return nil, "cross-device link not permitted"
      end,
      mkdir = function(dir)
        os.execute("mkdir -p '" .. dir .. "'")
      end,
      marker = marker,
    })
    t.eq(#moved, 0, "a nil rename result is a failure, not a move")
    t.raw_eq(io.open(marker, "r") == nil, true, "no marker; leftovers retry next time")
    os.execute("rm -rf '" .. old .. "' '" .. new .. "'")
  end)
end)

t.describe("state write safety", function()
  t.it("does not promote a partially written tmp file", function()
    local mod = require("aosp-nav.state")
    local target = os.tmpname()
    os.remove(target)
    local real_open = io.open
    io.open = function(path, mode)
      if mode == "w" and path:find("%.tmp$") then
        return {
          write = function()
            return nil, "no space left on device"
          end,
          close = function()
            return true
          end,
        }
      end
      return real_open(path, mode)
    end
    local ok, err = mod._write_json_file(target, { a = 1 })
    io.open = real_open
    t.raw_eq(ok, nil)
    t.truthy(err and err:find("cannot flush", 1, true), "write failure is surfaced")
    t.raw_eq(real_open(target, "r") == nil, true, "target was never created")
    os.remove(target)
  end)
end)

t.describe("state corruption handling", function()
  local mod = require("aosp-nav.state")
  local function tmpdir(name)
    local d = os.tmpname() .. name
    os.remove(d)
    os.execute("mkdir -p '" .. d .. "'")
    return d
  end

  local function with_hook(fn)
    local saved = mod._on_corrupt
    local reports = {}
    mod._on_corrupt = function(msg)
      reports[#reports + 1] = msg
    end
    local ok, err = pcall(fn, reports)
    mod._on_corrupt = saved
    if not ok then
      error(err)
    end
  end

  t.it("backs up a corrupt state file and reports it instead of silently using {}", function()
    with_hook(function(reports)
      local dir = tmpdir("-corrupt")
      local s = mod.Store.new(dir)
      local file = s:state_file("/aosp")
      os.execute("mkdir -p '" .. s:root_dir("/aosp") .. "'")
      local f = io.open(file, "w")
      f:write("{not json")
      f:close()

      local st, err = s:load("/aosp")
      t.eq(st, {})
      t.truthy(err ~= nil, "corruption is reported to the caller")
      t.eq(#reports, 1)
      local backup = reports[1]:match("preserved at ([^;]+)")
      t.truthy(backup ~= nil, "report names the backup path")
      local bf = io.open(backup, "r")
      t.truthy(bf ~= nil, "backup exists with the original bytes")
      if bf then
        t.raw_eq(bf:read("*a"), "{not json")
        bf:close()
      end
      os.execute("rm -rf '" .. dir .. "'")
    end)
  end)

  t.it("update() refuses to write over a corrupt state file", function()
    with_hook(function()
      local dir = tmpdir("-corrupt-update")
      local s = mod.Store.new(dir)
      local file = s:state_file("/aosp")
      os.execute("mkdir -p '" .. s:root_dir("/aosp") .. "'")
      local f = io.open(file, "w")
      f:write("{bad")
      f:close()

      local ok, err = s:update("/aosp", function(st)
        st.foo = 1
        return st
      end)
      t.raw_eq(ok, nil, "update refused")
      t.truthy(err ~= nil)
      t.raw_eq(io.open(file, "r") == nil, true, "no fresh state written over the corrupt original")
      os.execute("rm -rf '" .. dir .. "'")
    end)
  end)

  t.it("global_update() refuses to write over a corrupt global.json", function()
    with_hook(function()
      local dir = tmpdir("-corrupt-global")
      local s = mod.Store.new(dir)
      local file = dir .. "/global.json"
      local f = io.open(file, "w")
      f:write("{not json")
      f:close()

      -- load() backs up the corrupt file the moment it is read; so the
      -- refusal must be checked on that FIRST load, not on a later update
      -- that would (correctly) see a fresh file and start over.
      local g, err = s:global_load()
      t.eq(g, {})
      t.truthy(err ~= nil)
      t.raw_eq(io.open(file, "r") == nil, true, "original moved to .corrupt, not overwritten")
      os.execute("rm -rf '" .. dir .. "'")
    end)
  end)

  t.it("backs up state files whose known fields have the wrong shape", function()
    with_hook(function(reports)
      local dir = tmpdir("-schema")
      local s = mod.Store.new(dir)
      os.execute("mkdir -p '" .. s:root_dir("/aosp") .. "'")
      local function put(file, body)
        local f = io.open(file, "w")
        f:write(body)
        f:close()
      end

      put(s:state_file("/aosp"), '{"source_root_modules":"not-a-list"}')
      local st, st_err = s:load("/aosp")
      t.eq(st, {})
      t.truthy(st_err and st_err:find("source_root_modules", 1, true))

      put(dir .. "/global.json", '{"kotlin_roots":{"/aosp":"not-an-entry"}}')
      local g, g_err = s:global_load()
      t.eq(g, {})
      t.truthy(g_err and g_err:find("kotlin_roots", 1, true))

      put(s:cache_file("/aosp"), '{"jars":"not-a-list"}')
      local c, c_err = s:read_cache("/aosp")
      t.raw_eq(c, nil)
      t.truthy(c_err and c_err:find("jars", 1, true))

      t.eq(#reports, 3, "each bad shape is backed up and reported")
      for _, report in ipairs(reports) do
        local backup = report:match("preserved at ([^;]+)")
        t.truthy(backup ~= nil and io.open(backup, "r") ~= nil, "backup kept")
      end
      os.execute("rm -rf '" .. dir .. "'")
    end)
  end)

  t.it("uses the C decoder when vim.json is available", function()
    local dir = tmpdir("-cdecoder")
    local saved_vim = _G.vim
    local calls = 0
    _G.vim = {
      json = {
        decode = function(s, opts)
          calls = calls + 1
          t.raw_eq(opts.luanil.object, true)
          local v = json.decode(s)
          -- emulate luanil: object nulls become absent fields
          if type(v) == "table" then
            for k, val in pairs(v) do
              if json.is_null(val) then
                v[k] = nil
              end
            end
          end
          return v
        end,
      },
    }
    local ok, err = pcall(function()
      local f = io.open(dir .. "/global.json", "w")
      f:write('{"own_clangd_args":["--x=1"],"crash_prompted_at":null}')
      f:close()
      local s = mod.Store.new(dir)
      local g, g_err = s:global_load()
      t.raw_eq(g_err, nil)
      t.same_list(g.own_clangd_args, { "--x=1" })
      t.raw_eq(g.crash_prompted_at, nil, "null is treated as an absent field")
    end)
    _G.vim = saved_vim
    os.execute("rm -rf '" .. dir .. "'")
    if not ok then
      error(err)
    end
    t.raw_eq(calls, 1, "the C decoder was used")
  end)

  t.it("accepts valid shapes and ignores unknown fields", function()
    local dir = tmpdir("-schema-ok")
    local s = mod.Store.new(dir)
    os.execute("mkdir -p '" .. s:root_dir("/aosp") .. "'")
    local f = io.open(dir .. "/global.json", "w")
    f:write(
      '{"own_clangd_args":["--x=1"],"future_field":{"a":1},'
        .. '"build_mtime_ms":null,"crash_oom_counts":{"/d":{"count":2,"newest_ms":1}}}'
    )
    f:close()
    local g, err = s:global_load()
    t.raw_eq(err, nil)
    t.same_list(g.own_clangd_args, { "--x=1" })
    t.raw_eq(g.future_field.a, 1)
    t.truthy(json.is_null(g.build_mtime_ms))
    os.execute("rm -rf '" .. dir .. "'")
  end)
end)

t.describe("state Store decode cache", function()
  t.it("serves reads from memory until the file stamp changes", function()
    local s = setup_store()
    local root = "/aosp"
    local saved_vim = _G.vim
    local stamp = { sec = 100, size = 1 }
    -- Real luv reports a size; that is what enables the process-level cache.
    _G.vim = {
      uv = {
        fs_stat = function()
          return { type = "file", mtime = { sec = stamp.sec, nsec = 0 }, size = stamp.size }
        end,
      },
    }
    local ok, err = pcall(function()
      s:save(root, { source_root_modules = { "a" } })
      t.same_list(s:load(root).source_root_modules, { "a" })
      local f = io.open(s:state_file(root), "w")
      f:write('{"source_root_modules":["b"]}')
      f:close()
      t.same_list(s:load(root).source_root_modules, { "a" }, "same stamp keeps the cached value")
      stamp.sec, stamp.size = 101, 2 -- another process wrote the file
      t.same_list(s:load(root).source_root_modules, { "b" })
      s:save(root, { source_root_modules = { "c" } })
      t.same_list(s:load(root).source_root_modules, { "c" }, "a store write invalidates it")
    end)
    _G.vim = saved_vim
    os.execute("rm -rf '" .. tmp .. "'")
    if not ok then
      error(err)
    end
  end)
end)

t.describe("state Store scope settings", function()
  local function count_files(s, root, scopes)
    local n = 0
    for _, sc in ipairs(scopes) do
      local f = io.open(s:settings_file(root, sc), "r")
      if f then
        f:close()
        n = n + 1
      end
    end
    return n
  end

  t.it("keeps one fragment per scope, caps the set and clears with the cache", function()
    local s = setup_store()
    local root = "/aosp"
    local scopes = {}
    for i = 1, 12 do
      scopes[i] = "scope-" .. i
    end
    -- the legacy single-file cache is dropped on the first scope write
    s:write_settings(root, { key = "old", entries = {} })
    local legacy = io.open(s:settings_file(root), "r")
    t.truthy(legacy ~= nil)
    if legacy then
      legacy:close()
    end
    for i, sc in ipairs(scopes) do
      s:write_settings(root, { key = "base", scope = sc, settings = { n = i } }, sc)
    end
    t.raw_eq(io.open(s:settings_file(root), "r"), nil, "legacy MRU file removed")
    t.truthy(s:settings_file(root, "scope-1") ~= s:settings_file(root, "scope-2"))
    t.raw_eq(count_files(s, root, scopes), 8, "scope files are capped")

    local kept = nil
    for _, sc in ipairs(scopes) do
      local f = io.open(s:settings_file(root, sc), "r")
      if f then
        f:close()
        kept = sc
        break
      end
    end
    local c = s:read_settings(root, kept)
    t.raw_eq(c.key, "base")
    t.raw_eq(c.scope, kept)
    t.truthy(type(c.settings) == "table", "one scope carries one fragment")

    s:remove_cache(root)
    t.raw_eq(count_files(s, root, scopes), 0, "forced rescan drops every scope fragment")
    os.execute("rm -rf '" .. tmp .. "'")
  end)

  t.it("migrates the legacy MRU into warm scope files", function()
    local s = setup_store()
    local root = "/aosp"
    s:write_settings(root, {
      key = "base",
      entries = {
        { scope = "s1", settings = { n = 1 } },
        { scope = "s2", settings = { n = 2 } },
        { scope = "s3", settings = { n = 3 } },
      },
    })
    s:write_settings(root, { key = "base", scope = "s4", settings = { n = 4 } }, "s4")
    t.raw_eq(io.open(s:settings_file(root), "r"), nil, "legacy file removed")
    for _, sc in ipairs({ "s1", "s2", "s3", "s4" }) do
      local c = s:read_settings(root, sc)
      t.raw_eq(c.key, "base")
      t.raw_eq(c.scope, sc)
      t.truthy(type(c.settings) == "table", sc .. " stayed warm after the upgrade")
    end
    os.execute("rm -rf '" .. tmp .. "'")
  end)

  t.it("composite pushed-set keys round-trip beside legacy v1 keys", function()
    local s = setup_store()
    local root = "/aosp"
    local wide = "v2\0/aosp/vendor/bundle\0/home/user/android17"
    local narrow = "v2\0/aosp\0/home/user/android17"
    s:update(root, function(st)
      st.sp_pushed = st.sp_pushed or {}
      -- a v1 record (plain client root) must stay untouched and unreadable
      st.sp_pushed["/home/user/android17"] = { "legacy/only/root" }
      st.sp_pushed[wide] = { "agg/java", "vendor/link/src" }
      st.sp_pushed[narrow] = { "frameworks/base/core/java" }
      return st
    end)
    local st = s:load(root)
    t.same_list(st.sp_pushed[wide], { "agg/java", "vendor/link/src" })
    t.same_list(st.sp_pushed[narrow], { "frameworks/base/core/java" })
    t.same_list(st.sp_pushed["/home/user/android17"], { "legacy/only/root" })

    -- writing one scope keeps the other composite key AND the legacy key
    s:update(root, function(next_st)
      next_st.sp_pushed[narrow] = { "packages/modules/Conn/framework/java" }
      return next_st
    end)
    st = s:load(root)
    t.same_list(st.sp_pushed[wide], { "agg/java", "vendor/link/src" })
    t.same_list(st.sp_pushed[narrow], { "packages/modules/Conn/framework/java" })
    t.same_list(st.sp_pushed["/home/user/android17"], { "legacy/only/root" })
    t.raw_eq(st.sp_pushed["v2\0/aosp/vendor/bundle\0/home/user/other"], nil)
    os.execute("rm -rf '" .. tmp .. "'")
  end)

  t.it("v6 fragment records round-trip jars and absolute source roots", function()
    local s = setup_store()
    local root, scope = "/aosp", "v2"
    s:write_settings(root, {
      key = "base",
      scope = scope,
      settings = { java = { project = { sourcePaths = { "core/java" } } } },
      jars = { "/aosp/out/framework.jar", "/aosp/out/core-oj.jar" },
      sp = { "/aosp/frameworks/base/core/java", "/aosp/libcore/ojluni/src/main/java" },
    }, scope)
    local c = s:read_settings(root, scope)
    t.raw_eq(c.version, 6, "the store stamps the fragment version centrally")
    t.raw_eq(c.key, "base")
    t.raw_eq(c.scope, scope)
    t.same_list(c.jars, { "/aosp/out/framework.jar", "/aosp/out/core-oj.jar" })
    t.same_list(c.sp, {
      "/aosp/frameworks/base/core/java",
      "/aosp/libcore/ojluni/src/main/java",
    })
    os.execute("rm -rf '" .. tmp .. "'")
  end)

  t.it("cached_start_settings rejects v1, v4 and v5 fragments and accepts v6", function()
    local s = setup_store()
    local session = require("aosp-nav.session")
    session.init({ store = s })
    local root, scope, base = "/aosp", "v1-vs-v2", "base-key"
    -- A pre-v3 record written verbatim (no version, no jars/sp).
    require("aosp-nav.state")._write_json_file(s:settings_file(root, scope), {
      key = base,
      scope = scope,
      settings = { java = {} },
      jars = { "/aosp/out/framework.jar" },
      sp = { "/aosp/core/java" },
    })
    t.raw_eq(session._cached_start_settings(root, base, scope), nil, "v1 is a cache miss")
    require("aosp-nav.state")._write_json_file(s:settings_file(root, scope), {
      version = 4,
      key = base,
      scope = scope,
      settings = { java = { project = { sourcePaths = { "core/java" } } } },
      jars = { "/aosp/out/framework.jar" },
      sp = { "/aosp/core/java" },
    })
    t.raw_eq(
      session._cached_start_settings(root, base, scope),
      nil,
      "v4 fallback fragments are stale"
    )
    require("aosp-nav.state")._write_json_file(s:settings_file(root, scope), {
      version = 5,
      key = base,
      scope = scope,
      settings = { java = { project = { sourcePaths = { "core/java" } } } },
      jars = { "/aosp/out/framework.jar" },
      sp = { "/aosp/core/java" },
    })
    t.raw_eq(
      session._cached_start_settings(root, base, scope),
      nil,
      "v5 fallback fragments with truncated jar lists are stale"
    )
    s:write_settings(root, {
      key = base,
      scope = scope,
      settings = { java = { project = { sourcePaths = { "core/java" } } } },
      jars = { "/aosp/out/framework.jar" },
      sp = { "/aosp/core/java" },
    }, scope)
    local c = session._cached_start_settings(root, base, scope)
    t.truthy(c ~= nil, "v6 is a hit")
    t.same_list(c.jars, { "/aosp/out/framework.jar" })
    t.same_list(c.sp, { "/aosp/core/java" })
    os.execute("rm -rf '" .. tmp .. "'")
  end)

  t.it("save_start_settings persists pmode and panel counters verbatim", function()
    local s = setup_store()
    local session = require("aosp-nav.session")
    session.init({ store = s })
    local root, scope = "/aosp", "counters"
    session._save_start_settings(root, "base", scope, { java = {} }, {
      "/aosp/out/framework.jar",
    }, { "/aosp/frameworks/base/core/java" }, {
      mod = { "frameworks/base" },
      seed = true,
      pmode = "closure",
      skipped_outside = 4,
      dropped = 7,
      rescued = 3,
      unmapped = { "frameworks/base/unbuilt" },
      starved = 2,
    })
    local c = s:read_settings(root, scope)
    t.raw_eq(c.version, 6)
    t.raw_eq(c.pmode, "closure", "the jar-plan mode survives the save/read round-trip")
    t.raw_eq(c.skipped_outside, 4)
    t.raw_eq(c.dropped, 7)
    t.raw_eq(c.rescued, 3)
    t.raw_eq(c.unmapped[1], "frameworks/base/unbuilt")
    t.raw_eq(c.starved, 2)
    t.same_list(c.sp, { "/aosp/frameworks/base/core/java" })
    os.execute("rm -rf '" .. tmp .. "'")
  end)

  t.it("java-roots disk cache round-trips and invalidates on stamp change", function()
    local s = setup_store()
    local root, target = "/aosp", "/tree/vendor/bundle"
    t.raw_eq(s:read_java_roots(root, target, 1000), nil)
    local roots = { target .. "/frameworks/base/java", target .. "/build/core/java" }
    t.raw_eq(s:write_java_roots(root, target, 1000, roots), true)
    t.same_list(s:read_java_roots(root, target, 1000), roots)
    t.raw_eq(s:read_java_roots(root, target, 2000), nil, "a changed target stamp is a miss")
    t.raw_eq(s:read_java_roots(root, target .. "/other", 1000), nil, "a different target is a miss")
    -- Per-checkout isolation: the same target under another root has no cache.
    t.raw_eq(s:read_java_roots("/other-aosp", target, 1000), nil)
    os.execute("rm -rf '" .. tmp .. "'")
  end)

  t.it("built-subtrees disk cache round-trips, isolates checkouts and clears", function()
    local s = setup_store()
    local root = "/aosp"
    local entry =
      { stamp = "0|1000|?|?|?", generated_at = os.time(), found = { "/aosp/google/aosp" } }
    t.raw_eq(s:read_built_subtrees(root, 3), nil)
    t.raw_eq(s:write_built_subtrees(root, 3, entry), true)
    t.eq(s:read_built_subtrees(root, 3), entry)
    t.raw_eq(s:read_built_subtrees(root, 2), nil, "depth is part of the key")
    t.raw_eq(s:read_built_subtrees("/other-aosp", 3), nil, "checkout isolation")
    t.raw_eq(s:clear_built_subtrees(), 1)
    t.raw_eq(s:read_built_subtrees(root, 3), nil)
    os.execute("rm -rf '" .. tmp .. "'")
  end)
end)
