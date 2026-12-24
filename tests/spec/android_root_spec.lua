-- android_root_spec: root detection with a fake is_dir (mirror of
-- test/androidRoot.test.ts, minus the real-fs parts).
local t = require("t")
local path = require("aosp-nav.util.path")
local ar = require("aosp-nav.android_root")

---A real filesystem always has parent dirs: any <root>/out/... entry implies
---<root>/out exists (is_built requires it as a cheap pre-check).
local function with_out(dirs)
  -- Insert only AFTER iterating: mutating a table during pairs() has
  -- undefined traversal order and can skip fixture entries.
  local extra = {}
  for p in pairs(dirs) do
    local base = p:match("^(.*)/out/")
    if base then
      extra[base .. "/out"] = true
    end
  end
  for p in pairs(extra) do
    dirs[p] = true
  end
  return dirs
end

local function detect_with_dirs(dirs, seed)
  ar._reset_memo()
  local set = {}
  for _, d in ipairs(dirs) do
    set[d] = true
  end
  with_out(set)
  return ar.detect_aosp_root(seed, function(p)
    return set[p] == true
  end)
end

t.describe("detect_aosp_root", function()
  t.it("finds the tree by the buildable signature (envsetup.sh + build/soong)", function()
    ar._reset_memo()
    local root = "/t/built"
    local dirs = {
      [path.join(root, "build/soong")] = true,
      [path.join(root, "frameworks/base")] = true,
    }
    local files = { [path.join(root, "build/envsetup.sh")] = true }
    with_out(dirs)
    local r = ar.detect_aosp_root(path.join(root, "frameworks/base/core/java/A.java"), function(p)
      return dirs[p] == true
    end, function(p)
      return files[p] == true
    end)
    t.raw_eq(r, root)
  end)

  t.it("accepts a .repo checkout as a parallel hit", function()
    ar._reset_memo()
    local root = "/t/repo"
    local r = ar.detect_aosp_root(path.join(root, "packages/modules/Wifi/Foo.java"), function(p)
      return p == path.join(root, ".repo")
    end, function()
      return false
    end)
    t.raw_eq(r, root)
  end)

  t.it("falls back to build outputs when the tree has no build/ dir", function()
    ar._reset_memo()
    local root = "/t/partial"
    local dirs = { [path.join(root, "out/soong/.intermediates")] = true }
    local files = { [path.join(root, ar.NINJA_PROBE)] = true }
    with_out(dirs)
    local r = ar.detect_aosp_root(path.join(root, "frameworks/base/x.java"), function(p)
      return dirs[p] == true
    end, function(p)
      return files[p] == true
    end)
    t.raw_eq(r, root)
  end)

  t.it("finds the tree root by probe markers from a deep seed", function()
    local root = "/tmp/aosp"
    local deep = path.join(root, "frameworks/base/core/java")
    -- No is_file probe: legacy directory-only callers keep the old behavior.
    local r = detect_with_dirs({
      path.join(root, "out/soong/.intermediates"),
    }, path.join(deep, "A.java"))
    t.raw_eq(r, root)
  end)

  t.it("recognizes the make-era probe", function()
    local root = "/tmp/old"
    local r = detect_with_dirs({
      path.join(root, "out/target/common/obj/JAVA_LIBRARIES"),
    }, path.join(root, "frameworks/base/x.java"))
    t.raw_eq(r, root)
  end)

  t.it("rejects a bare intermediates directory when is_file is supplied (fixture guard)", function()
    ar._reset_memo()
    local root = "/t/fixture"
    local dirs = { [path.join(root, "out/soong/.intermediates")] = true }
    with_out(dirs)
    local is_dir = function(p)
      return dirs[p] == true
    end
    local is_file = function()
      return false
    end
    t.falsy(ar.is_built(root, is_dir, is_file))
    t.raw_eq(ar.detect_aosp_root(path.join(root, "project/test.java"), is_dir, is_file), nil)
  end)

  t.it("does not mistake a nested test_data fixture for a built subtree", function()
    ar._reset_memo()
    local root = "/t/aosp"
    local fixture = path.join(root, "tools/asuite/aidegen/test_data")
    local dirs = {
      [path.join(root, ".repo")] = true,
      [path.join(fixture, "out/soong/.intermediates")] = true,
    }
    with_out(dirs)
    local is_dir = function(p)
      return dirs[p] == true
    end
    local is_file = function()
      return false
    end
    t.falsy(ar.is_built(fixture, is_dir, is_file))
    t.raw_eq(
      ar.detect_aosp_root(path.join(fixture, "project/test.java"), is_dir, is_file),
      root,
      "the .repo checkout wins over the fixture intermediates"
    )
  end)

  t.it("returns nil outside any tree", function()
    local r = detect_with_dirs({}, "/home/u/notes/readme.md")
    t.raw_eq(r, nil)
  end)

  t.it("prefers the innermost tree when nested", function()
    local outer = "/t/outer"
    local inner = "/t/outer/inner"
    local r = detect_with_dirs({
      path.join(outer, "out/soong/.intermediates"),
      path.join(inner, "out/soong/.intermediates"),
    }, path.join(inner, "x/y.java"))
    t.raw_eq(r, inner)
  end)

  t.it("prefers a built subtree under a shared .repo root", function()
    ar._reset_memo()
    local outer = "/t/multi"
    local aosp = path.join(outer, "google/aosp")
    local dirs = {
      [path.join(outer, ".repo")] = true,
      [path.join(aosp, "out/soong/.intermediates")] = true,
    }
    local files = { [path.join(aosp, ar.INDEX_PROBE)] = true }
    with_out(dirs)
    local r = ar.detect_aosp_root(path.join(aosp, "vendor/link/Foo.java"), function(p)
      return dirs[p] == true
    end, function(p)
      return files[p] == true
    end)
    t.raw_eq(r, aosp)
  end)

  t.it("keeps sibling built trees distinct under one .repo root", function()
    ar._reset_memo()
    local outer = "/t/siblings"
    local aosp = path.join(outer, "google/aosp")
    local sibling = path.join(outer, "soc/other/sibling")
    local dirs = {
      [path.join(outer, ".repo")] = true,
      [path.join(aosp, "out/soong/.intermediates")] = true,
      [path.join(sibling, "out/soong/.intermediates")] = true,
    }
    local files = {
      [path.join(aosp, ar.INDEX_PROBE)] = true,
      [path.join(sibling, ar.INDEX_PROBE)] = true,
    }
    with_out(dirs)
    local is_dir = function(p)
      return dirs[p] == true
    end
    local is_file = function(p)
      return files[p] == true
    end
    t.raw_eq(ar.detect_aosp_root(path.join(aosp, "frameworks/base/A.java"), is_dir, is_file), aosp)
    ar._reset_memo()
    t.raw_eq(ar.detect_aosp_root(path.join(sibling, "packages/B.java"), is_dir, is_file), sibling)
  end)

  t.it("uses module_bp_java_deps.json as a strong built marker", function()
    ar._reset_memo()
    local outer = "/t/indexprobe"
    local inner = path.join(outer, "google/aosp")
    local files = { [path.join(inner, ar.INDEX_PROBE)] = true }
    local r = ar.detect_aosp_root(path.join(inner, "x.java"), function(p)
      return p == path.join(outer, ".repo") or p == path.join(inner, "out")
    end, function(p)
      return files[p] == true
    end)
    t.raw_eq(r, inner)
  end)

  t.it("keeps a memoized built subtree on repeated detections", function()
    ar._reset_memo()
    local outer = "/t/warm"
    local inner = path.join(outer, "google/aosp")
    local dirs = {
      [path.join(outer, ".repo")] = true,
      [path.join(inner, "out/soong/.intermediates")] = true,
    }
    local files = { [path.join(inner, ar.INDEX_PROBE)] = true }
    with_out(dirs)
    local is_file = function(p)
      return files[p] == true
    end
    t.raw_eq(
      ar.detect_aosp_root(path.join(inner, "a/A.java"), function(p)
        return dirs[p] == true
      end, is_file),
      inner
    )
    local probes = 0
    local counting = function(p)
      probes = probes + 1
      return dirs[p] == true
    end
    t.raw_eq(ar.detect_aosp_root(path.join(inner, "b/B.java"), counting, is_file), inner)
    t.truthy(probes <= 2, "memoized built subtree avoids rescanning")
  end)

  t.it("memoizes positives so repeated probes stop at an ancestor", function()
    local root = "/t/memo"
    ar._reset_memo()
    local set = {
      [path.join(root, ".repo")] = true, -- primary signature
      [path.join(root, "out/soong/.intermediates")] = true, -- built subtree
    }
    local is_dir = function(p)
      return set[p] == true
    end
    local r1 = ar.detect_aosp_root(path.join(root, "a/b/c/d.java"), is_dir)
    t.raw_eq(r1, root)
    -- now a deeper file resolves without any further probe below the root
    local probes = 0
    local counting = function(p)
      probes = probes + 1
      return set[p] == true
    end
    local r2 = ar.detect_aosp_root(path.join(root, "a/b/c/e.java"), counting)
    t.raw_eq(r2, root)
    t.truthy(probes <= 3, "memoized ancestors stop the walk early")
  end)

  t.it("probes built children even when the primary root came from memo", function()
    local root = "/t/warm"
    ar._reset_memo()
    local aosp = path.join(root, "google/aosp")
    local dirs = {
      [path.join(root, ".repo")] = true,
      [path.join(aosp, "out/soong/.intermediates")] = true,
    }
    local files = { [path.join(aosp, ar.INDEX_PROBE)] = true }
    with_out(dirs)
    local is_dir = function(p)
      return dirs[p] == true
    end
    local is_file = function(p)
      return files[p] == true
    end
    -- First hit from outside the built subtree caches only the primary root.
    t.raw_eq(ar.detect_aosp_root(path.join(root, "outside.java"), is_dir, is_file), root)
    -- A later seed under the built child must still discover that child.
    t.raw_eq(ar.detect_aosp_root(path.join(aosp, "vendor/link/X.java"), is_dir, is_file), aosp)
  end)

  t.it("does not let a fallback hit mask a .repo added later in a nested checkout", function()
    local root = "/t/nested"
    ar._reset_memo()
    local dirs = { [path.join(root, "out/soong/.intermediates")] = true }
    local files = { [path.join(root, ar.NINJA_PROBE)] = true }
    with_out(dirs)
    local is_dir = function(p)
      return dirs[p] == true
    end
    local is_file = function(p)
      return files[p] == true
    end
    -- phase 1: only the outer tree has a (fallback) build output
    t.raw_eq(ar.detect_aosp_root(path.join(root, "a/b/c.java"), is_dir, is_file), root)
    -- phase 2: an inner checkout gains a .repo — the stronger primary
    -- signature must win for a seed under it, despite the cached fallback.
    dirs[path.join(root, "a/.repo")] = true
    t.raw_eq(
      ar.detect_aosp_root(path.join(root, "a/b/d.java"), is_dir, is_file),
      path.join(root, "a")
    )
  end)

  t.it("does not memoize negatives (a tree built later is found)", function()
    ar._reset_memo()
    local set = {}
    local is_dir = function(p)
      return set[p] == true
    end
    t.raw_eq(ar.detect_aosp_root("/t/later/a.java", is_dir), nil)
    set["/t/later/out/soong/.intermediates"] = true
    t.raw_eq(ar.detect_aosp_root("/t/later/a.java", is_dir), "/t/later")
  end)
end)

t.describe("is_built strong signals", function()
  local function probe(dirs, files)
    with_out(dirs)
    with_out(dirs)
    local is_dir = function(p)
      return dirs[p] == true
    end
    local is_file = function(p)
      return files[p] == true
    end
    return is_dir, is_file
  end

  t.it("rejects a bare out/soong/.intermediates directory", function()
    local root = "/t/weak"
    local is_dir, is_file = probe({ [path.join(root, "out/soong/.intermediates")] = true }, {})
    t.falsy(ar.is_built(root, is_dir, is_file))
  end)

  t.it("accepts .intermediates together with out/soong/build.ninja", function()
    local root = "/t/ninja"
    local is_dir, is_file = probe(
      { [path.join(root, "out/soong/.intermediates")] = true },
      { [path.join(root, ar.NINJA_PROBE)] = true }
    )
    t.truthy(ar.is_built(root, is_dir, is_file))
  end)

  t.it("accepts .intermediates together with out/soong/module_bp_java_deps.json", function()
    local root = "/t/index"
    local is_dir, is_file = probe(
      { [path.join(root, "out/soong/.intermediates")] = true },
      { [path.join(root, ar.INDEX_PROBE)] = true }
    )
    t.truthy(ar.is_built(root, is_dir, is_file))
  end)

  t.it("accepts make-era JAVA_LIBRARIES together with out/build.ninja", function()
    local root = "/t/make"
    local is_dir, is_file = probe(
      { [path.join(root, "out/target/common/obj/JAVA_LIBRARIES")] = true },
      { [path.join(root, ar.MAKE_NINJA_PROBE)] = true }
    )
    t.truthy(ar.is_built(root, is_dir, is_file))
  end)

  t.it("keeps the legacy dir-only behavior when is_file is absent", function()
    local root = "/t/legacy-probe"
    local is_dir = function(p)
      return p == path.join(root, "out/soong/.intermediates")
    end
    t.truthy(ar.is_built(root, is_dir))
  end)
end)

t.describe("resolve_root", function()
  t.it("uses the cwd's built tree when the seed root has no out", function()
    ar._reset_memo()
    local outer = "/t/fallback"
    local aosp = path.join(outer, "google/aosp")
    local dirs = {
      [path.join(outer, ".repo")] = true,
      [path.join(aosp, "out/soong/.intermediates")] = true,
    }
    local files = { [path.join(aosp, ar.INDEX_PROBE)] = true }
    with_out(dirs)
    local is_dir = function(p)
      return dirs[p] == true
    end
    local is_file = function(p)
      return files[p] == true
    end
    -- A link-aliased seed resolves only to the coarse shared .repo root.
    local seed = path.join(outer, "vendor/link/X.java")
    t.raw_eq(ar.detect_aosp_root(seed, is_dir, is_file), outer)
    t.raw_eq(ar.resolve_root(seed, aosp, is_dir, is_file), aosp)
  end)

  t.it("lifts a source-only signature directory to its built ancestor", function()
    ar._reset_memo()
    -- A REAL dir whose `build` symlink supplies envsetup.sh + build/soong:
    -- it satisfies the primary signature but has no out/ of its own. The
    -- build outputs live in the built checkout above it.
    local outer = "/t/alias"
    local built = path.join(outer, "google/aosp")
    local alias = path.join(built, "vendor/device")
    local dirs = {
      [path.join(alias, "build/soong")] = true,
      [path.join(built, "out/soong/.intermediates")] = true,
    }
    local files = {
      [path.join(alias, "build/envsetup.sh")] = true,
      [path.join(built, ar.INDEX_PROBE)] = true,
    }
    with_out(dirs)
    local is_dir = function(p)
      return dirs[p] == true
    end
    local is_file = function(p)
      return files[p] == true
    end
    local seed = path.join(alias, "frameworks/base/core/java/A.java")
    t.raw_eq(ar.detect_aosp_root(seed, is_dir, is_file), alias, "primary signatures the alias")
    t.raw_eq(ar.is_built(alias, is_dir, is_file), false, "the alias itself has no out")
    t.raw_eq(ar.resolve_root(seed, alias, is_dir, is_file), built, "lifted to the built ancestor")
    t.raw_eq(ar.built_ancestor(alias, is_dir, is_file), built, "built_ancestor finds google/aosp")
  end)

  t.it("a source-only alias never lifts to a built SIBLING", function()
    ar._reset_memo()
    local outer = "/t/alias-siblings"
    local aosp = path.join(outer, "google/aosp")
    local sibling = path.join(outer, "soc/sibling")
    local alias = path.join(sibling, "vendor/device") -- source-only, under sibling
    local dirs = {
      [path.join(alias, "build/soong")] = true,
      [path.join(aosp, "out/soong/.intermediates")] = true,
    }
    local files = {
      [path.join(alias, "build/envsetup.sh")] = true,
      [path.join(aosp, ar.INDEX_PROBE)] = true,
    }
    with_out(dirs)
    local is_dir = function(p)
      return dirs[p] == true
    end
    local is_file = function(p)
      return files[p] == true
    end
    -- built_ancestor walks only parents, so the built aosp SIBLING is not
    -- returned; alias has no built ancestor -> nil.
    t.raw_eq(ar.built_ancestor(alias, is_dir, is_file), nil)
    local seed = path.join(alias, "x/A.java")
    t.raw_eq(
      ar.resolve_root(seed, aosp, is_dir, is_file),
      aosp,
      "falls back to cwd, not a sibling lift"
    )
  end)

  t.it("keeps a built seed root over the cwd's built tree", function()
    ar._reset_memo()
    local outer = "/t/siblings"
    local aosp = path.join(outer, "google/aosp")
    local sibling = path.join(outer, "soc/sibling")
    local dirs = {
      [path.join(outer, ".repo")] = true,
      [path.join(aosp, "out/soong/.intermediates")] = true,
      [path.join(sibling, "out/soong/.intermediates")] = true,
    }
    local files = {
      [path.join(aosp, ar.INDEX_PROBE)] = true,
      [path.join(sibling, ar.INDEX_PROBE)] = true,
    }
    with_out(dirs)
    local is_dir = function(p)
      return dirs[p] == true
    end
    local is_file = function(p)
      return files[p] == true
    end
    t.raw_eq(ar.resolve_root(path.join(sibling, "packages/B.java"), aosp, is_dir, is_file), sibling)
  end)

  t.it("falls back to the seed root when neither tree is built", function()
    ar._reset_memo()
    local outer = "/t/unbuilt"
    local dirs = { [path.join(outer, ".repo")] = true }
    with_out(dirs)
    local is_dir = function(p)
      return dirs[p] == true
    end
    local is_file = function()
      return false
    end
    t.raw_eq(
      ar.resolve_root(
        path.join(outer, "a/X.java"),
        path.join(outer, "google/aosp"),
        is_dir,
        is_file
      ),
      outer
    )
  end)

  t.it("leaves a seed outside any tree outside", function()
    ar._reset_memo()
    local aosp = "/t/only"
    local dirs = { [path.join(aosp, "out/soong/.intermediates")] = true }
    with_out(dirs)
    local is_dir = function(p)
      return dirs[p] == true
    end
    t.raw_eq(ar.resolve_root("/home/u/notes/X.java", aosp, is_dir), nil)
  end)

  t.it("keeps a seed root built via the output probes", function()
    ar._reset_memo()
    local aosp = "/t/probes"
    local other = "/t/other"
    local dirs = {
      [path.join(aosp, "out/soong/.intermediates")] = true,
      [path.join(other, "out/soong/.intermediates")] = true,
    }
    with_out(dirs)
    local is_dir = function(p)
      return dirs[p] == true
    end
    t.raw_eq(ar.resolve_root(path.join(aosp, "x/A.java"), other, is_dir), aosp)
  end)

  t.it("exports the built check used for symlink ownership", function()
    local root = "/t/built-export"
    local is_dir = function(p)
      return p == path.join(root, "out") or p == path.join(root, "out/soong/.intermediates")
    end
    local is_file = function(p)
      return p == path.join(root, ar.INDEX_PROBE)
    end
    t.truthy(ar.is_built(root, is_dir, is_file))
    t.falsy(ar.is_built("/t/plain", is_dir, is_file))
  end)
end)

t.describe("built_subtrees", function()
  local function fake_io(entries, dirs, symlinks, files)
    files = files or {}
    with_out(dirs)
    return {
      list_dir = function(p)
        return entries[p]
      end,
      is_dir = function(p)
        return dirs[p] == true
      end,
      is_file = function(p)
        return files[p] == true
      end,
      is_symlink = function(p)
        return symlinks[p] == true
      end,
    }
  end

  t.it("finds built checkouts several levels below a coarse root", function()
    local root = "/t/coarse"
    local built_a = path.join(root, "one/tree")
    local built_b = path.join(root, "two/deep/tree")
    local entries = {
      [root] = { "one", "two", ".repo", "out" },
      [path.join(root, "one")] = { "tree" },
      [path.join(root, "two")] = { "deep" },
      [path.join(root, "two/deep")] = { "tree" },
    }
    local dirs = {
      [path.join(root, "one")] = true,
      [built_a] = true,
      [path.join(root, "two")] = true,
      [path.join(root, "two/deep")] = true,
      [built_b] = true,
      [path.join(built_a, "out/soong/.intermediates")] = true,
      [path.join(built_b, "out/soong/.intermediates")] = true,
    }
    local files = {
      [path.join(built_a, ar.INDEX_PROBE)] = true,
      [path.join(built_b, ar.INDEX_PROBE)] = true,
    }
    local got = ar.built_subtrees(root, fake_io(entries, dirs, {}, files), 3)
    t.raw_eq(#got, 2)
    t.raw_eq(got[1], built_a)
    t.raw_eq(got[2], built_b)
  end)

  t.it("never follows a symlink directory and skips build/VC dirs", function()
    local root = "/t/coarse2"
    local link = path.join(root, "vendor/link")
    local entries = {
      [root] = { "vendor", ".repo", "out" },
      [path.join(root, "vendor")] = { "link" },
    }
    local dirs = {
      [path.join(root, "vendor")] = true,
      [link] = true, -- is_dir follows the link; is_symlink must win
      [path.join(link, "out/soong/.intermediates")] = true, -- would look built
    }
    local got = ar.built_subtrees(root, fake_io(entries, dirs, { [link] = true }), 3)
    t.raw_eq(#got, 0, "a symlink target is not treated as a built subtree")
  end)

  t.it("respects max_depth", function()
    local root = "/t/coarse3"
    local deep = path.join(root, "a/b/c/d")
    local entries = {
      [root] = { "a" },
      [path.join(root, "a")] = { "b" },
      [path.join(root, "a/b")] = { "c" },
      [path.join(root, "a/b/c")] = { "d" },
    }
    local dirs = {
      [path.join(root, "a")] = true,
      [path.join(root, "a/b")] = true,
      [path.join(root, "a/b/c")] = true,
      [deep] = true,
      [path.join(deep, "out/soong/.intermediates")] = true,
    }
    local files = { [path.join(deep, ar.INDEX_PROBE)] = true }
    t.raw_eq(#ar.built_subtrees(root, fake_io(entries, dirs, {}, files), 2), 0)
    t.raw_eq(#ar.built_subtrees(root, fake_io(entries, dirs, {}, files), 4), 1)
  end)

  t.it("caches a scan by stamp and io_.stat identity", function()
    ar._reset_memo()
    local root = "/t/bt-memo"
    local built = path.join(root, "google/aosp")
    local entries = {
      [root] = { "google" },
      [path.join(root, "google")] = { "aosp" },
      [built] = { "out" },
    }
    local dirs = {
      [path.join(root, "google")] = true,
      [built] = true,
      [path.join(built, "out/soong/.intermediates")] = true,
    }
    local files = { [path.join(built, ar.INDEX_PROBE)] = true }
    local mtime = { 1000 }
    local io_a = fake_io(entries, dirs, {}, files)
    io_a.stat = function(p)
      if p == root then
        return { mtime_ms = mtime[1] }
      end
      return nil
    end
    local calls = 0
    local counting_list = function(p)
      calls = calls + 1
      return io_a.list_dir(p)
    end
    local counting_io = {}
    for k, v in pairs(io_a) do
      counting_io[k] = v
    end
    counting_io.list_dir = counting_list

    local first = ar.built_subtrees(root, counting_io, 3)
    t.raw_eq(#first, 1)
    t.truthy(calls > 0)
    local before = calls
    local second = ar.built_subtrees(root, counting_io, 3)
    t.raw_eq(#second, 1)
    t.raw_eq(calls, before, "same stamp and io_.stat hit the cache without list_dir")

    -- Changing the coarse mtime invalidates the cache.
    mtime[1] = 2000
    ar.built_subtrees(root, counting_io, 3)
    t.truthy(calls > before, "stamp change triggers a fresh walk")

    -- A different io_.stat (different injected IO) never shares the cache.
    local before_other = calls
    local io_b = fake_io(entries, dirs, {}, files)
    io_b.stat = function(p)
      return io_a.stat(p)
    end
    local orig_list_b = io_b.list_dir
    io_b.list_dir = function(p)
      calls = calls + 1
      return orig_list_b(p)
    end
    ar.built_subtrees(root, io_b, 3)
    t.truthy(calls > before_other, "different io_.stat does not hit the cache")

    -- _reset_memo clears the cache too.
    local saved_stat = counting_io.stat
    ar._reset_memo()
    local before_reset = calls
    ar.built_subtrees(root, counting_io, 3)
    t.truthy(calls > before_reset, "_reset_memo invalidates the cache")
    t.raw_eq(counting_io.stat, saved_stat)
  end)

  t.it(
    "checkout._reset_memo clears built_subtrees_memo and discovers new built subtrees",
    function()
      local checkout = require("aosp-nav.java.checkout")
      checkout._reset_memo()
      local root = "/t/bt-reset"
      local built = path.join(root, "google/aosp")
      local entries = {
        [root] = { "google" },
        [path.join(root, "google")] = { "aosp" },
        [built] = { "out" },
      }
      local dirs = {
        [path.join(root, "google")] = true,
        [built] = true,
        [path.join(built, "out")] = true,
      }
      local files = {}
      local io_ = fake_io(entries, dirs, {}, files)
      io_.stat = function(p)
        if p == root then
          return { mtime_ms = 1000 }
        end
        return nil
      end
      t.raw_eq(#ar.built_subtrees(root, io_, 3), 0, "nothing built yet")
      dirs[path.join(built, "out/soong/.intermediates")] = true
      files[path.join(built, ar.INDEX_PROBE)] = true
      t.raw_eq(#ar.built_subtrees(root, io_, 3), 0, "unchanged stamp keeps the cached empty result")
      checkout._reset_memo()
      t.raw_eq(
        #ar.built_subtrees(root, io_, 3),
        1,
        "reset clears the cache and finds the new build"
      )
    end
  )
end)

t.describe("built_subtrees disk_cache and SUBTREE_SKIP", function()
  local CHILDREN = { "google", "out_bak", "out_bak2", "outputs", "out-old" }

  local function disk_io(root, mtime)
    local entries = { [root] = CHILDREN }
    local dirs = { [root] = true }
    for _, name in ipairs(CHILDREN) do
      local p = path.join(root, name)
      entries[p] = {}
      dirs[p] = true
    end
    local list_calls = 0
    local io_ = {
      list_dir = function(p)
        list_calls = list_calls + 1
        return entries[p]
      end,
      is_dir = function(p)
        return dirs[p] == true
      end,
      is_file = function()
        return false
      end,
      is_symlink = function()
        return false
      end,
      stat = function(p)
        if p == root then
          return { mtime_ms = mtime }
        end
        return nil
      end,
    }
    return io_, function()
      return list_calls
    end
  end

  t.it("hits injected disk cache on matching stamp and TTL", function()
    ar._reset_memo()
    local root = "/t/disk-cache"
    local saved, loads, clears = nil, 0, 0
    ar.set_disk_cache({
      load = function()
        loads = loads + 1
        return saved
      end,
      save = function(_r, _d, entry)
        saved = entry
      end,
      clear = function()
        clears = clears + 1
      end,
    })
    local io_, list_calls = disk_io(root, 1000)
    local first = ar.built_subtrees(root, io_, 3)
    t.raw_eq(#first, 0)
    t.truthy(saved ~= nil and type(saved.stamp) == "string", "entry written")
    t.truthy(list_calls() > 0, "first call enumerated")
    ar._reset_memo()
    t.raw_eq(clears, 1, "_reset_memo clears the disk cache")
    saved.generated_at = os.time()
    local second = ar.built_subtrees(root, io_, 3)
    t.raw_eq(#second, 0)
    t.raw_eq(loads, 2, "disk cache consulted on both calls (first misses, second hits)")
    t.raw_eq(list_calls(), 3, "only root + google + outputs listed, no out_bak enumeration")
    ar.set_disk_cache(nil)
  end)

  t.it("misses disk cache on stamp change or TTL expiry", function()
    ar._reset_memo()
    local root = "/t/disk-cache-ttl"
    local saved, saves = nil, 0
    ar.set_disk_cache({
      load = function()
        return saved
      end,
      save = function(_r, _d, entry)
        saved = entry
        saves = saves + 1
      end,
    })
    local io_ = disk_io(root, 1000)
    ar.built_subtrees(root, io_, 3)
    t.raw_eq(saves, 1)
    saved.generated_at = os.time() - 301
    ar._reset_memo()
    local io2 = disk_io(root, 1000)
    ar.built_subtrees(root, io2, 3)
    t.raw_eq(saves, 2, "TTL expiry triggers enumeration and a fresh save")
    ar._reset_memo()
    local io3 = disk_io(root, 2000)
    ar.built_subtrees(root, io3, 3)
    t.raw_eq(saves, 3, "stamp change triggers enumeration and a fresh save")
    ar.set_disk_cache(nil)
  end)

  t.it("skips out_bak / out_bak2 / out-old but not outputs", function()
    ar._reset_memo()
    ar.set_disk_cache(nil)
    local root = "/t/skip-renamed"
    local io_, list_calls = disk_io(root, 1000)
    ar.built_subtrees(root, io_, 3)
    t.raw_eq(list_calls(), 3, "out_* renamed outputs skipped; outputs is still listed")
  end)
end)

t.describe("built_subtrees fast probe", function()
  local function probe_fake_io(entries, dirs, files)
    return {
      list_dir = function(p)
        return entries[p]
      end,
      is_dir = function(p)
        return dirs[p] == true
      end,
      is_file = function(p)
        return files[p] == true
      end,
      is_symlink = function()
        return false
      end,
    }
  end

  local function probe_io(root)
    local built = path.join(root, "google/aosp")
    local entries = {
      [root] = { "google", "out_bak" },
      [path.join(root, "google")] = { "aosp" },
      [built] = { "out" },
      [path.join(root, "out_bak")] = { "soong" },
    }
    local dirs = {
      [root] = true,
      [path.join(root, "google")] = true,
      [built] = true,
      [path.join(built, "out")] = true,
      [path.join(root, "out_bak")] = true,
      [path.join(root, "out_bak/soong")] = true,
    }
    local files = { [path.join(built, ar.INDEX_PROBE)] = true }
    local list_calls = 0
    local io_ = probe_fake_io(entries, dirs, files)
    local orig_list = io_.list_dir
    io_.list_dir = function(p)
      list_calls = list_calls + 1
      return orig_list(p)
    end
    return io_, function()
      return list_calls
    end
  end

  t.it("uses probe candidates, validates with is_built and skips list_dir walk", function()
    ar._reset_memo()
    ar.set_disk_cache(nil)
    local root = "/t/probe-hit"
    local built = root .. "/google/aosp"
    local io_, list_calls = probe_io(root)
    ar.set_built_probe(function(r, depth)
      t.raw_eq(r, root)
      t.raw_eq(depth, 3)
      -- includes a skipped out_bak candidate and a duplicate
      return { built, root .. "/out_bak/soong", built }
    end)
    local got = ar.built_subtrees(root, io_, 3)
    t.same_list(got, { built })
    t.raw_eq(list_calls(), 0, "no Lua directory enumeration")
    ar.set_built_probe(nil)
  end)

  t.it("falls back to Lua walk when probe returns nil or throws", function()
    ar._reset_memo()
    ar.set_disk_cache(nil)
    local root = "/t/probe-fallback"
    local built = root .. "/google/aosp"
    local io_, list_calls = probe_io(root)
    ar.set_built_probe(function()
      return nil
    end)
    t.same_list(ar.built_subtrees(root, io_, 3), { built })
    t.truthy(list_calls() > 0, "walk ran on nil probe")

    ar._reset_memo()
    local io2, calls2 = probe_io(root)
    ar.set_built_probe(function()
      error("probe crashed")
    end)
    t.same_list(ar.built_subtrees(root, io2, 3), { built })
    t.truthy(calls2() > 0, "walk ran on throwing probe")
    ar.set_built_probe(nil)
  end)

  t.it("depth semantics align with walk (level N+1 checked for max_depth N)", function()
    ar._reset_memo()
    ar.set_disk_cache(nil)
    local root = "/t/probe-depth"
    local deep = path.join(root, "a/b/c/d")
    local entries = {
      [root] = { "a" },
      [path.join(root, "a")] = { "b" },
      [path.join(root, "a/b")] = { "c" },
      [path.join(root, "a/b/c")] = { "d" },
      [deep] = { "out" },
      [path.join(deep, "out")] = {},
    }
    local dirs = {
      [path.join(root, "a")] = true,
      [path.join(root, "a/b")] = true,
      [path.join(root, "a/b/c")] = true,
      [deep] = true,
      [path.join(deep, "out")] = true,
    }
    local files = { [path.join(deep, ar.INDEX_PROBE)] = true }
    ar.set_built_probe(function()
      return { deep } -- level 4, valid for max_depth=3
    end)
    local io_ = probe_fake_io(entries, dirs, files)
    t.same_list(ar.built_subtrees(root, io_, 2), {}, "level 4 is outside max_depth=2")
    ar._reset_memo()
    t.same_list(ar.built_subtrees(root, io_, 3), { deep }, "level 4 is inside max_depth=3")
    ar.set_built_probe(nil)
  end)
end)
