-- aggregate_roots_spec: bounded Java/Kotlin root discovery below an
-- aggregate directory of independent .git repos (vendor/bundle), with cache
-- and relative-path helpers that do not depend on workspace lifting.
local t = require("t")
local agg = require("aosp-nav.java.aggregate_roots")
local pathutil = require("aosp-nav.util.path")

local ROOT = "/home/user/project/android17"
local TARGET = ROOT .. "/vendor/bundle"

local ROOTS = {
  TARGET .. "/build/core/java",
  TARGET .. "/build/make/kotlin",
  TARGET .. "/components/kotlin",
  TARGET .. "/drony/java",
  TARGET .. "/frameworks/av/java",
  TARGET .. "/frameworks/base/java",
}

---Fake 6-repo aggregate: list_dir/is_dir/stat, plus a mutable stamp and a
---list_dir call counter for cache-hit assertions.
local function java_io(extra)
  local dirs, entries = {}, {}
  local function with_children(p, names)
    dirs[p] = true
    entries[p] = names
  end
  with_children(TARGET, { "frameworks", "build", "drony", "components", "out", ".git" })
  with_children(TARGET .. "/frameworks", { "base", "av" })
  with_children(TARGET .. "/frameworks/base", { "java", "tests" })
  with_children(TARGET .. "/frameworks/base/java", {})
  with_children(TARGET .. "/frameworks/av", { "java" })
  with_children(TARGET .. "/frameworks/av/java", {})
  with_children(TARGET .. "/build", { "core", "make" })
  with_children(TARGET .. "/build/core", { "java" })
  with_children(TARGET .. "/build/core/java", {})
  with_children(TARGET .. "/build/make", { "kotlin" })
  with_children(TARGET .. "/build/make/kotlin", {})
  with_children(TARGET .. "/drony", { "java" })
  with_children(TARGET .. "/drony/java", {})
  with_children(TARGET .. "/components", { "kotlin" })
  with_children(TARGET .. "/components/kotlin", {})
  with_children(TARGET .. "/out", { "java" })
  with_children(TARGET .. "/out/java", {})
  -- Skipped / hidden / too-deep branches must never contribute a root.
  with_children(TARGET .. "/.hidden", { "java" })
  with_children(TARGET .. "/.hidden/java", {})
  with_children(TARGET .. "/node_modules", { "java" })
  with_children(TARGET .. "/node_modules/java", {})
  local depth_chain = { "deep", "d1", "d2", "d3", "d4", "d5", "d6" }
  local cur = TARGET
  for i, name in ipairs(depth_chain) do
    local next_dir = cur .. "/" .. name
    local names = { depth_chain[i + 1] or "java" }
    with_children(next_dir, names)
    if name == "d6" then
      with_children(next_dir .. "/java", {})
    end
    cur = next_dir
  end
  entries[TARGET][#entries[TARGET] + 1] = "deep"
  entries[TARGET][#entries[TARGET] + 1] = ".hidden"
  entries[TARGET][#entries[TARGET] + 1] = "node_modules"
  if extra ~= nil then
    extra(dirs, entries)
  end

  local calls, stamp = 0, 1000
  return {
    list_dir = function(p)
      calls = calls + 1
      return entries[p]
    end,
    is_dir = function(p)
      return dirs[p] == true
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
    add_root = function(dir, name)
      local parent = dir
      with_children(parent .. "/" .. name, {})
      entries[parent][#entries[parent] + 1] = name
    end,
  }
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

local function sorted(list)
  local out = {}
  for _, v in ipairs(list) do
    out[#out + 1] = v
  end
  table.sort(out)
  return out
end

t.describe("aggregate_roots: discovery", function()
  t.it("finds the 6 java/kotlin roots of the aggregate", function()
    agg._reset_java_root_cache()
    local io_ = java_io()
    local got = sorted(agg.java_roots_under(ROOT, TARGET, io_))
    t.same_list(got, ROOTS)
    t.truthy(io_.calls() > 0, "a cold derivation walks the tree")
  end)

  t.it("skips out/.git/node_modules/dot dirs and stops at depth 5", function()
    agg._reset_java_root_cache()
    local io_ = java_io()
    local got = sorted(agg.java_roots_under(ROOT, TARGET, io_))
    t.same_list(got, ROOTS, "no skipped or too-deep root leaks in")
    for _, r in ipairs(got) do
      t.falsy(r:find("/out/", 1, true))
      t.falsy(r:find("/.hidden/", 1, true))
      t.falsy(r:find("/node_modules/", 1, true))
      t.falsy(r:find("/deep/", 1, true))
    end
  end)

  t.it("deduplicates repeated directory entries", function()
    agg._reset_java_root_cache()
    local io_ = java_io(function(_, entries)
      entries[TARGET][#entries[TARGET] + 1] = "frameworks"
      entries[TARGET .. "/frameworks"][#entries[TARGET .. "/frameworks"] + 1] = "base"
    end)
    t.same_list(sorted(agg.java_roots_under(ROOT, TARGET, io_)), ROOTS)
  end)

  t.it("the stepper yields the same roots for any slice size", function()
    for _, budget in ipairs({ 1, 2, 7, 64 }) do
      local io_ = java_io()
      local step, result = agg.java_roots_stepper(TARGET, io_)
      local turns = 0
      while not step(budget) do
        turns = turns + 1
        t.truthy(turns < 1000, "the walker terminates")
      end
      t.same_list(sorted(result()), ROOTS, "slice " .. budget .. " keeps the same roots")
    end
  end)
end)

t.describe("aggregate_roots: caches", function()
  t.it("a process-cache hit does not walk again", function()
    agg._reset_java_root_cache()
    local io_ = java_io()
    local store = cached_store(ROOT, TARGET, io_.stamp(), nil)
    t.same_list(sorted(agg.java_roots_under(ROOT, TARGET, io_, store)), ROOTS)
    local before = io_.calls()
    t.same_list(sorted(agg.java_roots_under(ROOT, TARGET, io_, store)), ROOTS)
    t.raw_eq(io_.calls(), before, "the second call is a pure cache hit")
  end)

  t.it("a disk-cache hit does not walk at all", function()
    agg._reset_java_root_cache()
    local io_ = java_io()
    local store = cached_store(ROOT, TARGET, io_.stamp(), { TARGET .. "/stale/java" })
    t.same_list(agg.java_roots_under(ROOT, TARGET, io_, store), { TARGET .. "/stale/java" })
    t.raw_eq(io_.calls(), 0, "no list_dir on a stamped disk hit")
  end)

  t.it("a changed target stamp invalidates both caches", function()
    agg._reset_java_root_cache()
    local io_ = java_io()
    local store = cached_store(ROOT, TARGET, io_.stamp(), { TARGET .. "/stale/java" })
    io_.bump()
    -- Give the process cache a stale entry at the OLD stamp, then re-derive.
    io_.stat = function()
      return { mtime_ms = 999 }
    end
    agg.java_roots_under(ROOT, TARGET, io_, store)
    io_.stat = function()
      return { mtime_ms = 1001 }
    end
    io_.add_root(TARGET .. "/drony", "kotlin")
    local got = sorted(agg.java_roots_under(ROOT, TARGET, io_, store))
    t.truthy(#got == 7, "the freshly added root is discovered")
    local found = false
    for _, r in ipairs(got) do
      if r == TARGET .. "/drony/kotlin" then
        found = true
      end
    end
    t.truthy(found, "the stale root list is replaced")
  end)

  t.it("skip_bfs returns nothing on a cold cache", function()
    agg._reset_java_root_cache()
    local io_ = java_io()
    local store = cached_store(ROOT, TARGET, io_.stamp(), nil)
    t.same_list(agg.java_roots_under(ROOT, TARGET, io_, store, { skip_bfs = true }), {})
    t.raw_eq(io_.calls(), 0, "no synchronous BFS on the cold-start path")
  end)

  t.it("the sliced walker persists roots when done", function()
    agg._reset_java_root_cache()
    local io_ = java_io()
    local writes = 0
    local store = cached_store(ROOT, TARGET, io_.stamp(), nil)
    local real_write = store.write_java_roots
    store.write_java_roots = function(...)
      writes = writes + 1
      return real_write(...)
    end
    local step, result = agg.java_roots_walker(ROOT, TARGET, io_, store)
    t.raw_eq(step(2), false, "a small slice does not finish the walk")
    while not step(64) do
    end
    t.same_list(sorted(result()), ROOTS)
    t.raw_eq(writes, 1, "roots are written once, on completion")
    local warm_step, warm_result = agg.java_roots_walker(ROOT, TARGET, io_, store)
    t.raw_eq(warm_step(1), true, "a warm walker is already done")
    t.same_list(sorted(warm_result()), ROOTS)
  end)
end)

t.describe("aggregate_roots: canonical_rel", function()
  t.it("relativizes a discovered root against the module root", function()
    t.raw_eq(agg.canonical_rel(TARGET .. "/frameworks/base/java", TARGET), "frameworks/base/java")
    t.raw_eq(agg.canonical_rel(TARGET, TARGET), "")
  end)

  t.it("prefers the canonical form when it stays inside the base", function()
    local io_ = {
      realpath = function(p)
        return (p:gsub("^" .. ROOT .. "/google/aosp/vendor/bundle", TARGET))
      end,
    }
    local rel =
      agg.canonical_rel(ROOT .. "/google/aosp/vendor/bundle/frameworks/base/java", TARGET, io_)
    t.raw_eq(rel, "frameworks/base/java")
  end)

  t.it("keeps the alias form when the canonical target escapes", function()
    local io_ = {
      realpath = function()
        return "/outside/java"
      end,
    }
    t.raw_eq(agg.canonical_rel(TARGET .. "/aliased/java", TARGET, io_), "aliased/java")
  end)

  t.it("returns nil for a root outside the base in either form", function()
    local io_ = {
      realpath = function()
        return "/outside/java"
      end,
    }
    t.raw_eq(agg.canonical_rel("/outside/other/java", TARGET, io_), nil)
  end)

  t.it("canonicalizes BOTH sides when the base is the alias and the root is real", function()
    local alias = "/aosp/packages/modules/X"
    local real = "/aosp/vendor/bundle/packages/modules/X"
    local io_ = {
      realpath = function(p)
        if p == alias then
          return real
        end
        if p:find(alias .. "/", 1, true) == 1 then
          return real .. p:sub(#alias + 1)
        end
        return p
      end,
    }
    t.raw_eq(
      agg.canonical_rel(real .. "/service/java", alias, io_),
      "service/java",
      "the index root under the real path is injectable into the aliased client root"
    )
  end)

  t.it("injects an alias root whose module symlink escapes a canonical base", function()
    -- The client root is the canonical aggregate; the index root is recorded
    -- under the checkout alias and one module link points OUT of the bundle.
    -- realpath(abs) leaves the window, but an alias ancestor still maps to the
    -- client root. That root must reach sourcePaths (gd lands on .java).
    local alias_base = ROOT .. "/google/aosp/vendor/bundle"
    local real_base = TARGET
    local link = alias_base .. "/packages/modules/Wifi"
    local target = ROOT .. "/packages/modules/Wifi"
    local abs = link .. "/service/java"
    local io_ = {
      realpath = function(p)
        p = pathutil.normalize(p)
        if p == alias_base then
          return real_base
        end
        if p == link or p:find(link .. "/", 1, true) == 1 then
          return target .. p:sub(#link + 1)
        end
        if p:find(alias_base .. "/", 1, true) == 1 then
          return real_base .. p:sub(#alias_base + 1)
        end
        return p
      end,
    }
    t.raw_eq(
      agg.canonical_rel(abs, real_base, io_),
      "packages/modules/Wifi/service/java",
      "the alias ancestor proves containment even though the module escapes"
    )
  end)

  t.it("keeps a checkout-side module outside a canonical client root", function()
    -- A framework module OUTSIDE the aggregate shares the alias prefix but
    -- has no ancestor that canonicalizes to the aggregate: still skipped, so
    -- its types keep navigating through jars.
    local alias_base = ROOT .. "/google/aosp/vendor/bundle"
    local real_base = TARGET
    local io_ = {
      realpath = function(p)
        p = pathutil.normalize(p)
        if p == alias_base then
          return real_base
        end
        if p:find(alias_base .. "/", 1, true) == 1 then
          return real_base .. p:sub(#alias_base + 1)
        end
        return p
      end,
    }
    t.raw_eq(
      agg.canonical_rel(ROOT .. "/google/aosp/frameworks/base/core/java", real_base, io_),
      nil,
      "a real checkout module has no alias ancestor mapping to the aggregate"
    )
  end)
end)
