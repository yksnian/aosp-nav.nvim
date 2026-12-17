-- workspace_root_spec: workspace lifting for canonicalized (out-of-tree)
-- document URIs, and the isolation of sibling AOSP checkouts.
local t = require("t")
local wr = require("aosp-nav.java.workspace_root")
local channel = require("aosp-nav.java.jdtls_channel")

local AOSP = "/tree/android17/google/aosp"
local QSSI = "/tree/android17/qcom/qssi"
local OUTSIDE = "/tree/android17/vendor/link"
local ANCESTOR = "/tree/android17"

local function fake_io(links)
  local dirs = {}
  local symlinks = {}
  for _, l in ipairs(links or {}) do
    symlinks[l.link] = l.target
  end
  -- Root and its ordinary subdirectories: enough for the shallow walk.
  dirs[AOSP] = { ".repo", "out", "vendor", "frameworks", "packages", "qcom" }
  dirs[AOSP .. "/vendor"] = { "link", "native" }
  dirs[AOSP .. "/qcom"] = {}
  dirs[AOSP .. "/packages"] = {}
  dirs[QSSI] = {}
  return {
    list_dir = function(p)
      return dirs[p]
    end,
    is_dir = function(p)
      return dirs[p] ~= nil
    end,
    is_symlink = function(p)
      return symlinks[p] ~= nil
    end,
    realpath = function(p)
      return symlinks[p] or p
    end,
  }
end

local function aosp_links()
  return { { link = AOSP .. "/vendor/link", target = OUTSIDE } }
end

t.describe("workspace_root: common ancestor", function()
  t.it("finds the shortest shared prefix", function()
    t.raw_eq(wr.common_ancestor(AOSP, OUTSIDE), ANCESTOR)
    t.raw_eq(wr.common_ancestor(AOSP, AOSP .. "/frameworks/base"), AOSP)
    t.raw_eq(wr.common_ancestor("/a/b", "/c/d"), "/")
  end)
end)

t.describe("workspace_root: symlink discovery", function()
  t.it("finds external links and skips build/VC directories", function()
    local io_ = fake_io({
      { link = AOSP .. "/vendor/link", target = OUTSIDE },
      { link = AOSP .. "/out", target = "/other/out" }, -- skipped by name
      { link = AOSP .. "/frameworks", target = AOSP .. "/frameworks2" }, -- in-tree
    })
    local links = wr.symlinked_dirs(AOSP, io_)
    t.raw_eq(#links, 1)
    t.raw_eq(links[1].link, AOSP .. "/vendor/link")
    t.raw_eq(links[1].target, OUTSIDE)
  end)

  t.it("the sliced walker yields the same links regardless of slice size", function()
    local io_ = fake_io({
      { link = AOSP .. "/vendor/link", target = OUTSIDE },
      { link = AOSP .. "/frameworks/base", target = "/elsewhere/base" },
      { link = AOSP .. "/out", target = "/other/out" }, -- skipped by name
    })
    local expected = wr.symlinked_dirs(AOSP, io_)
    for _, budget in ipairs({ 1, 2, 3, 7, 64 }) do
      local step, result = wr.symlink_walker(AOSP, io_)
      local turns = 0
      while not step(budget) do
        turns = turns + 1
        t.truthy(turns < 1000, "the walker terminates")
      end
      local got = result()
      t.raw_eq(#got, #expected, "slice " .. budget .. " finds the same link count")
      for i = 1, #expected do
        t.raw_eq(got[i].link, expected[i].link, "slice " .. budget .. " keeps discovery order")
        t.raw_eq(got[i].target, expected[i].target, "slice " .. budget .. " keeps the target")
      end
    end
  end)

  t.it("the walker does no work until step() is called", function()
    local io_ = fake_io({ { link = AOSP .. "/vendor/link", target = OUTSIDE } })
    local step, result = wr.symlink_walker(AOSP, io_)
    t.raw_eq(#result(), 0, "creating the walker has not walked anything")
    local done = step(1)
    t.raw_eq(done, false, "one entry per turn does not finish a multi-entry root")
  end)
end)

t.describe("workspace_root: document routing", function()
  t.it("keeps in-tree documents on the AOSP root", function()
    local ws = wr.for_path(AOSP, AOSP .. "/frameworks/base/Foo.java", fake_io(aosp_links()))
    t.raw_eq(ws, AOSP)
  end)

  t.it("lifts a canonicalized out-of-tree document to the common ancestor", function()
    local ws, link = wr.for_path(AOSP, OUTSIDE .. "/com/example/Foo.java", fake_io(aosp_links()))
    t.raw_eq(ws, ANCESTOR)
    t.raw_eq(link.target, OUTSIDE)
  end)

  t.it("does not lift a real sibling checkout with no matching link", function()
    local ws = wr.for_path(AOSP, QSSI .. "/packages/Foo.java", fake_io(aosp_links()))
    t.raw_eq(ws, AOSP, "an unrelated tree is not claimed by aosp's links")
  end)

  t.it("falls back conservatively when several links point in different directions", function()
    local io_ = fake_io({
      { link = AOSP .. "/vendor/link", target = OUTSIDE },
      { link = AOSP .. "/frameworks", target = "/elsewhere/frameworks" },
    })
    t.raw_eq(wr.for_root(AOSP, io_), AOSP)
  end)
end)

t.describe("workspace_root: canonical source rel", function()
  t.it("maps an alias source root to the document's real path", function()
    -- Neovim gives the LSP a canonical URI; the scanned root keeps the alias.
    local base = ANCESTOR
    local io_ = {
      realpath = function(p)
        return (p:gsub("^" .. AOSP .. "/vendor/device/", ANCESTOR .. "/real/device/"))
      end,
    }
    local rel = wr.canonical_rel(AOSP .. "/vendor/device/packages/Wifi/service/java", base, io_)
    t.raw_eq(rel, "real/device/packages/Wifi/service/java")
  end)

  t.it("leaves a real directory unchanged", function()
    local io_ = {
      realpath = function(p)
        return p
      end,
    }
    local rel =
      wr.canonical_rel(ANCESTOR .. "/google/aosp/frameworks/base/core/java", ANCESTOR, io_)
    t.raw_eq(rel, "google/aosp/frameworks/base/core/java")
  end)

  t.it("keeps the alias form when the real target escapes the base", function()
    local io_ = {
      realpath = function()
        return "/outside/tree/java"
      end,
    }
    local rel = wr.canonical_rel(ANCESTOR .. "/google/aosp/vendor/x/java", ANCESTOR, io_)
    t.raw_eq(rel, "google/aosp/vendor/x/java", "the injectable alias is not dropped")
  end)

  t.it("skips a root outside the base in neither form", function()
    local io_ = {
      realpath = function()
        return "/outside/tree/java"
      end,
    }
    local rel = wr.canonical_rel("/outside/tree/other/java", ANCESTOR, io_)
    t.raw_eq(rel, nil)
  end)

  t.it("works without an io table (no canonicalization)", function()
    local rel = wr.canonical_rel(ANCESTOR .. "/google/aosp/frameworks/base", ANCESTOR)
    t.raw_eq(rel, "google/aosp/frameworks/base")
  end)
end)

t.describe("workspace_root: settings rebasing", function()
  t.it("rebases folder-relative sourcePaths against the lifted folder", function()
    local folder = AOSP .. "/frameworks/base"
    local rel =
      wr.rebase_source_paths({ "core/java", "services/core", "../wifi" }, folder, ANCESTOR)
    t.same_list(rel, {
      "google/aosp/frameworks/base/core/java",
      "google/aosp/frameworks/base/services/core",
      "google/aosp/frameworks/wifi",
    })
  end)

  t.it("canonicalizes alias source roots to the document's real path", function()
    -- The scope folder is an alias inside the checkout; a module's source
    -- dir is reached through it. Neovim canonicalizes the buffer name, so
    -- the LSP document URI uses the real dir. Without canonicalizing here
    -- the injected source root keeps the alias prefix and jdt.ls infers
    -- packages from the wrong directory.
    local folder = AOSP .. "/vendor/device"
    local alias_prefix = folder .. "/"
    local real_prefix = ANCESTOR .. "/real/device/"
    local io_ = {
      realpath = function(p)
        return (p:gsub("^" .. alias_prefix, real_prefix))
      end,
    }
    local rel =
      wr.rebase_source_paths({ "packages/modules/Wifi/service/java" }, folder, ANCESTOR, io_)
    t.same_list(rel, { "real/device/packages/modules/Wifi/service/java" })
  end)

  t.it("keeps the alias root when the real target escapes the workspace", function()
    local folder = AOSP .. "/vendor/escape"
    local io_ = {
      realpath = function()
        return "/outside/tree/module/java"
      end,
    }
    local rel = wr.rebase_source_paths({ "module/java" }, folder, ANCESTOR, io_)
    t.same_list(rel, { "google/aosp/vendor/escape/module/java" })
  end)

  t.it("adds the linked source tree relative to the lifted folder", function()
    local sp = wr.linked_source_paths(AOSP, ANCESTOR, fake_io(aosp_links()))
    t.raw_eq(#sp, 1)
    t.raw_eq(sp[1].abs, OUTSIDE)
    t.raw_eq(sp[1].rel, "vendor/link")
  end)

  t.it("never adds a sibling checkout's sources", function()
    local io_ = fake_io({
      { link = AOSP .. "/vendor/link", target = OUTSIDE },
      { link = QSSI .. "/vendor/x", target = "/tree/android17/other/x" },
    })
    local sp = wr.linked_source_paths(AOSP, ANCESTOR, io_)
    for _, e in ipairs(sp) do
      t.truthy(e.abs ~= QSSI and e.abs ~= "/tree/android17/other/x")
    end
    t.raw_eq(#sp, 1)
  end)
end)

t.describe("workspace_root: cached java roots", function()
  local TARGET = "/tree/android17/vendor/lgsi"
  local function links()
    return { { link = AOSP .. "/vendor/link", target = TARGET } }
  end

  local function cached_store(root, target, stamp, roots)
    local data = {}
    if roots ~= nil then
      data[root .. "\0" .. target] = { stamp = stamp, roots = roots }
    end
    return {
      read_java_roots = function(_, r, tg, st)
        local e = data[r .. "\0" .. tg]
        if e ~= nil and e.stamp == st then
          return e.roots
        end
        return nil
      end,
      write_java_roots = function(_, r, tg, st, rs)
        data[r .. "\0" .. tg] = { stamp = st, roots = rs }
        return true
      end,
    }
  end

  local function java_io()
    local dirs = {
      [TARGET] = { "frameworks", "out", ".git", "build" },
      [TARGET .. "/frameworks"] = { "base" },
      [TARGET .. "/frameworks/base"] = { "java", "tests" },
      [TARGET .. "/frameworks/base/java"] = {},
      [TARGET .. "/build"] = { "core" },
      [TARGET .. "/build/core"] = { "kotlin" },
      [TARGET .. "/build/core/kotlin"] = {},
    }
    local calls = 0
    local stamp = 1000
    return {
      list_dir = function(p)
        calls = calls + 1
        return dirs[p]
      end,
      is_dir = function(p)
        return dirs[p] ~= nil
      end,
      stat = function()
        return { mtime_ms = stamp }
      end,
      calls = function()
        return calls
      end,
      stamp = function()
        return stamp
      end,
      bump = function()
        stamp = stamp + 1
      end,
    }
  end

  t.it("opts.links is used without a second symlink walk", function()
    wr._reset_java_root_cache()
    local io_ = java_io()
    local real = wr.symlinked_dirs
    local walker_calls = 0
    wr.symlinked_dirs = function()
      walker_calls = walker_calls + 1
      error("symlinked_dirs must not be called when links are supplied")
    end
    local ok, sp = pcall(wr.linked_source_paths, AOSP, ANCESTOR, io_, {
      links = links(),
      store = cached_store(AOSP, TARGET, io_.stamp(), nil),
    })
    wr.symlinked_dirs = real
    t.truthy(ok, "linked_source_paths completes with the supplied links: " .. tostring(sp))
    t.raw_eq(walker_calls, 0)
    t.raw_eq(#sp, 2, "both java/kotlin roots are derived")
  end)

  t.it("a disk-cache hit does not walk the target", function()
    wr._reset_java_root_cache()
    local io_ = java_io()
    local cached = { TARGET .. "/frameworks/base/java" }
    local store = cached_store(AOSP, TARGET, io_.stamp(), cached)
    local sp = wr.linked_source_paths(AOSP, ANCESTOR, io_, { links = links(), store = store })
    t.raw_eq(io_.calls(), 0, "no list_dir on a disk hit")
    t.raw_eq(#sp, 1)
    t.raw_eq(sp[1].abs, cached[1])
    t.raw_eq(sp[1].rel, "vendor/lgsi/frameworks/base/java")
  end)

  t.it("a changed target stamp triggers a fresh walk", function()
    wr._reset_java_root_cache()
    local io_ = java_io()
    local store = cached_store(AOSP, TARGET, 1000, { TARGET .. "/stale/java" })
    io_.bump()
    local sp = wr.linked_source_paths(AOSP, ANCESTOR, io_, { links = links(), store = store })
    t.truthy(io_.calls() > 0, "a stamped-out cache is re-walked")
    t.raw_eq(sp[1].abs, TARGET .. "/frameworks/base/java", "the stale root is replaced")
  end)

  t.it("an out target is skipped without walking", function()
    wr._reset_java_root_cache()
    local io_ = java_io()
    local before = io_.calls()
    local sp = wr.linked_source_paths(AOSP, ANCESTOR, io_, {
      links = { { link = AOSP .. "/out", target = TARGET .. "/out" } },
      store = cached_store(AOSP, TARGET .. "/out", io_.stamp(), nil),
    })
    t.raw_eq(#sp, 0, "build output is not a source root")
    t.raw_eq(io_.calls(), before, "no walk is paid for an out target")
  end)

  t.it("skip_bfs leaves the cold start fragment without unknown roots", function()
    wr._reset_java_root_cache()
    local io_ = java_io()
    local sp = wr.linked_source_paths(AOSP, ANCESTOR, io_, {
      links = links(),
      store = cached_store(AOSP, TARGET, io_.stamp(), nil),
      skip_bfs = true,
    })
    t.raw_eq(#sp, 0, "no synchronous BFS on the FileType path")
    t.raw_eq(io_.calls(), 0)
  end)
end)

t.describe("workspace_root: client isolation", function()
  t.it("only the registered checkout may use a lifted client", function()
    channel._reset_workspaces()
    channel.register_workspace(AOSP, ANCESTOR)
    t.truthy(channel.root_matches_client(AOSP, ANCESTOR))
    t.falsy(channel.root_matches_client(QSSI, ANCESTOR), "qssi must not borrow aosp's client")
    t.same_list(channel.aosp_roots_for_workspace(ANCESTOR), { AOSP })
    t.raw_eq(channel.workspace_for_root(AOSP), ANCESTOR)
    channel._reset_workspaces()
  end)

  t.it("two checkouts sharing an ancestor still own distinct clients", function()
    channel._reset_workspaces()
    channel.register_workspace(AOSP, ANCESTOR)
    channel.register_workspace(QSSI, ANCESTOR)
    t.raw_eq(channel.active_root_for_workspace(ANCESTOR), QSSI)
    t.falsy(channel.root_matches_client(AOSP, ANCESTOR), "only the active checkout may claim it")
    t.truthy(channel.root_matches_client(QSSI, ANCESTOR))
    channel._reset_workspaces()
  end)

  t.it("the ordinary inside-client layout keeps working", function()
    t.truthy(channel.root_matches_client(AOSP, AOSP .. "/.metadata"))
    t.falsy(channel.root_matches_client(AOSP, QSSI))
  end)
end)
