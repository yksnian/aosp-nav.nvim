-- checkout_spec: anchor resolution for documents that live OUTSIDE the built
-- checkout (canonicalized symlink aliases) under a shared coarse .repo root.
local t = require("t")
local pathutil = require("aosp-nav.util.path")
local json = require("aosp-nav.infra.json")
local ar = require("aosp-nav.android_root")
local checkout = require("aosp-nav.java.checkout")

-- Isolate every negative assertion from a real ~/.usr/android_jars on the
-- developer machine (the default backup dir may be populated there).
local ISOLATED_CFG = { jar_fallback_dir = "/nonexistent-backup-dir" }

local ROOT = "/home/user/project/android17"
local AOSP = ROOT .. "/google/aosp"
local AGG = ROOT .. "/vendor/bundle"
local SIBLING = ROOT .. "/other/sibling"
local DOC = AGG .. "/frameworks/base/core/java/android/app/FakeActivity.java"

---Fake tree for android_root's injected io (is_dir/is_file/list_dir/is_symlink).
---`built` lists the checkouts carrying a real build (intermediates + index).
local function fake_io(built)
  built = built or { AOSP }
  local dirs, files, entries, symlinks, built_set = {}, {}, {}, {}, {}
  for _, b in ipairs(built) do
    built_set[pathutil.normalize(b)] = true
  end

  local function dir(p)
    p = pathutil.normalize(p)
    dirs[p] = true
  end
  local function with_children(p, names)
    p = pathutil.normalize(p)
    dir(p)
    entries[p] = names
  end

  dirs[pathutil.join(ROOT, ".repo")] = true
  with_children(ROOT, { "google", "vendor", "other", ".repo", "out" })
  with_children(pathutil.join(ROOT, "google"), { "aosp" })
  with_children(pathutil.join(ROOT, "vendor"), { "agg" })
  with_children(pathutil.join(ROOT, "other"), { "sibling" })
  with_children(AOSP, { "out", "frameworks" })
  with_children(SIBLING, { "out" })
  with_children(AGG, { "frameworks" })
  dir(pathutil.join(AGG, "frameworks/base/core/java/android/app"))
  files[DOC] = true
  for _, b in ipairs(built) do
    dir(pathutil.join(b, "out"))
    dir(pathutil.join(b, "out/soong/.intermediates"))
    files[pathutil.join(b, ar.INDEX_PROBE)] = true
  end

  local io_ = {
    is_dir = function(p)
      return dirs[pathutil.normalize(p)] == true
    end,
    is_file = function(p)
      return files[pathutil.normalize(p)] == true
    end,
    read_file = function(p)
      return files[pathutil.normalize(p)]
    end,
    list_dir = function(p)
      return entries[pathutil.normalize(p)]
    end,
    is_symlink = function(p)
      return symlinks[pathutil.normalize(p)] == true
    end,
    built_set = built_set,
    add_built = function(p)
      dir(pathutil.join(p, "out"))
      dir(pathutil.join(p, "out/soong/.intermediates"))
      files[pathutil.join(p, ar.INDEX_PROBE)] = true
    end,
  }
  return io_
end

local function reset()
  ar._reset_memo()
  checkout._reset_memo()
end

t.describe("checkout.resolve_anchor", function()
  t.it("resolves an agg document to the google/aosp checkout", function()
    reset()
    local io_ = fake_io({ AOSP })
    -- ar.detect_aosp_root() only sees the coarse .repo ancestor: the answer
    -- has to come from the bounded built-subtree enumeration.
    t.raw_eq(ar.detect_aosp_root(DOC, io_.is_dir, io_.is_file), ROOT)
    t.raw_eq(ar.is_built(ROOT, io_.is_dir, io_.is_file), false)
    local got = checkout.resolve_anchor(DOC, nil, ISOLATED_CFG, io_)
    t.raw_eq(got, AOSP)
    t.raw_eq(checkout._memo()[ROOT], AOSP, "a positive answer is memoized by coarse root")
  end)

  t.it("an explicit android_root wins over detection", function()
    reset()
    local io_ = fake_io({ AOSP })
    t.raw_eq(checkout.resolve_anchor(DOC, AOSP, { android_root = SIBLING .. "/" }, io_), SIBLING)
    t.raw_eq(checkout._memo()[ROOT], nil, "the explicit path takes no detection memo")
  end)

  t.it("a relative android_root fragment names the checkout without an absolute path", function()
    reset()
    local io_ = fake_io({ AOSP, SIBLING })
    local warns = {}
    local ctx = {
      warn = function(msg)
        warns[#warns + 1] = msg
      end,
    }
    t.raw_eq(checkout.resolve_anchor(DOC, nil, { android_root = "google/aosp" }, io_, ctx), AOSP)
    t.raw_eq(
      checkout.resolve_anchor(DOC, nil, { android_root = "other/sibling" }, io_, ctx),
      SIBLING
    )
    t.raw_eq(#warns, 0, "a named checkout is never reported as ambiguous")
  end)

  t.it("a fragment also picks among built_subtrees when the ancestor chain cannot", function()
    reset()
    local io_ = fake_io({ AOSP, SIBLING })
    local warns = {}
    local real_resolve, real_subtrees = ar.resolve_root, ar.built_subtrees
    ar.resolve_root = function()
      return "/"
    end
    ar.built_subtrees = function()
      return { AOSP, SIBLING }
    end
    local got = checkout.resolve_anchor(DOC, nil, { android_root = "google/aosp" }, io_, {
      warn = function(msg)
        warns[#warns + 1] = msg
      end,
    })
    ar.resolve_root = real_resolve
    ar.built_subtrees = real_subtrees
    t.raw_eq(got, AOSP, "the fragment tail selects the checkout by name")
    t.raw_eq(#warns, 0, "no ambiguity warning once the fragment matched")
  end)

  t.it("a built resolve_root result short-circuits the subtree walk", function()
    reset()
    local io_ = fake_io({ AOSP })
    local called = 0
    local real = ar.built_subtrees
    ar.built_subtrees = function()
      called = called + 1
      error("built_subtrees must not run for a built root")
    end
    local ok, got = pcall(checkout.resolve_anchor, DOC, AOSP, ISOLATED_CFG, io_)
    ar.built_subtrees = real
    t.truthy(ok, "resolve_anchor completes: " .. tostring(got))
    t.raw_eq(got, AOSP)
    t.raw_eq(called, 0)
  end)

  t.it("several parallel checkouts are disambiguated deterministically", function()
    reset()
    local io_ = fake_io({ AOSP, SIBLING })
    local real_resolve, real_subtrees = ar.resolve_root, ar.built_subtrees
    local warns = {}
    ar.resolve_root = function()
      return ROOT
    end
    ar.built_subtrees = function()
      return { AOSP, SIBLING }
    end
    local ctx = {
      warn = function(msg)
        warns[#warns + 1] = msg
      end,
    }
    -- cwd inside a candidate is the tie-breaker; without one the first
    -- (sorted) candidate wins. Both calls warn at most ONCE for the root.
    local in_sibling =
      checkout.resolve_anchor(DOC, pathutil.join(SIBLING, "src"), ISOLATED_CFG, io_, ctx)
    local no_cwd = checkout.resolve_anchor(DOC, nil, ISOLATED_CFG, io_, ctx)
    ar.resolve_root = real_resolve
    ar.built_subtrees = real_subtrees
    t.raw_eq(in_sibling, SIBLING, "cwd inside a parallel checkout selects it")
    t.raw_eq(no_cwd, SIBLING, "the memoized positive answer is stable")
    t.raw_eq(#warns, 1, "the ambiguity is reported once")
    t.truthy(warns[1]:find("android_root", 1, true), "the warning points at android_root")
  end)

  t.it("without a cwd hint the first sorted candidate wins", function()
    reset()
    local io_ = fake_io({ AOSP })
    local warns = {}
    local real_resolve, real_subtrees = ar.resolve_root, ar.built_subtrees
    ar.resolve_root = function()
      return ROOT
    end
    ar.built_subtrees = function()
      return { AOSP, SIBLING }
    end
    local got = checkout.resolve_anchor(DOC, nil, ISOLATED_CFG, io_, {
      warn = function(msg)
        warns[#warns + 1] = msg
      end,
    })
    ar.resolve_root = real_resolve
    ar.built_subtrees = real_subtrees
    t.raw_eq(got, AOSP)
    t.raw_eq(#warns, 1)
  end)

  t.it("negative answers are not memoized", function()
    reset()
    local io_ = fake_io({})
    t.raw_eq(checkout.resolve_anchor(DOC, nil, ISOLATED_CFG, io_), nil)
    t.raw_eq(checkout._memo()[ROOT], nil, "no memo for a miss")
    -- The tree gains a built checkout later in the same process.
    io_.add_built(AOSP)
    reset()
    local got = checkout.resolve_anchor(DOC, nil, ISOLATED_CFG, io_)
    t.raw_eq(got, AOSP, "a later build is picked up on retry")
    t.raw_eq(checkout._memo()[ROOT], AOSP)
  end)

  t.it("a warm coarse memo avoids the subtree walk", function()
    reset()
    local io_ = fake_io({ AOSP })
    t.raw_eq(checkout.resolve_anchor(DOC, nil, ISOLATED_CFG, io_), AOSP)
    local real = ar.built_subtrees
    local called = 0
    ar.built_subtrees = function()
      called = called + 1
      return {}
    end
    local got = checkout.resolve_anchor(DOC, nil, ISOLATED_CFG, io_)
    ar.built_subtrees = real
    t.raw_eq(got, AOSP)
    t.raw_eq(called, 0)
  end)
end)

t.describe("checkout.resolve_anchor backup claim", function()
  local BACKUP = "/tmp/aosp-nav-checkout-backup"

  local function backup_io(opts)
    opts = opts or {}
    local dirs, files, entries, symlinks = {}, {}, {}, {}
    if opts.primary_repo ~= false then
      dirs[pathutil.join(ROOT, ".repo")] = true
    end
    if opts.primary_envsetup then
      files[pathutil.join(ROOT, "build/envsetup.sh")] = "true"
      dirs[pathutil.join(ROOT, "build/soong")] = true
    end
    if opts.backup_exists ~= false then
      dirs[pathutil.join(BACKUP, "soong/.intermediates")] = true
      if opts.no_manifest ~= true then
        files[pathutil.join(BACKUP, "manifest.json")] =
          json.encode({ version = 1, count = opts.count or 2, digest = "d1" })
      end
    end
    if opts.default_backup_exists then
      local def = require("aosp-nav.config").defaults.jar_fallback_dir
      if def then
        dirs[pathutil.join(def, "soong/.intermediates")] = true
        files[pathutil.join(def, "manifest.json")] =
          json.encode({ version = 1, count = 2, digest = "default" })
      end
    end
    return {
      is_dir = function(p)
        return dirs[pathutil.normalize(p)] == true
      end,
      is_file = function(p)
        return type(files[pathutil.normalize(p)]) == "string"
      end,
      read_file = function(p)
        return files[pathutil.normalize(p)]
      end,
      list_dir = function(p)
        return entries[p]
      end,
      is_symlink = function(p)
        return symlinks[p] == true
      end,
    }
  end

  t.it(
    "claims the coarse primary-signature root when a valid backup exists without memoizing",
    function()
      reset()
      local io_ = backup_io({})
      local cfg = { jar_fallback_dir = BACKUP }
      t.raw_eq(checkout.resolve_anchor(DOC, nil, cfg, io_), ROOT)
      t.raw_eq(checkout._memo()[ROOT], nil, "the backup claim is never memoized")
    end
  )

  t.it("does not claim when the backup dir has no manifest", function()
    reset()
    local io_ = backup_io({ no_manifest = true })
    t.raw_eq(checkout.resolve_anchor(DOC, nil, { jar_fallback_dir = BACKUP }, io_), nil)
  end)

  t.it("does not claim when the manifest count is zero", function()
    reset()
    local io_ = backup_io({ count = 0 })
    t.raw_eq(checkout.resolve_anchor(DOC, nil, { jar_fallback_dir = BACKUP }, io_), nil)
  end)

  t.it("respects an explicit false / empty jar_fallback_dir (disabled)", function()
    reset()
    -- Even when the default backup dir would be valid, an explicit disable wins.
    local io_ = backup_io({ default_backup_exists = true })
    t.raw_eq(checkout.resolve_anchor(DOC, nil, { jar_fallback_dir = false }, io_), nil)
    t.raw_eq(checkout.resolve_anchor(DOC, nil, { jar_fallback_dir = "" }, io_), nil)
  end)

  t.it("uses config.defaults.jar_fallback_dir when cfg omits the key", function()
    reset()
    local io_ = backup_io({ default_backup_exists = true })
    t.raw_eq(checkout.resolve_anchor(DOC, nil, {}, io_), ROOT)
    t.raw_eq(checkout._memo()[ROOT], nil)
  end)

  t.it("does not claim a coarse root without the AOSP primary signature", function()
    reset()
    local io_ = backup_io({ primary_repo = false })
    t.raw_eq(checkout.resolve_anchor(DOC, nil, { jar_fallback_dir = BACKUP }, io_), nil)
  end)

  t.it("allows envsetup.sh + build/soong as the primary signature", function()
    reset()
    local io_ = backup_io({ primary_repo = false, primary_envsetup = true })
    t.raw_eq(checkout.resolve_anchor(DOC, nil, { jar_fallback_dir = BACKUP }, io_), ROOT)
  end)

  t.it("returns nil on retry after the backup directory is removed", function()
    reset()
    local io_ = backup_io({})
    local cfg = { jar_fallback_dir = BACKUP }
    t.raw_eq(checkout.resolve_anchor(DOC, nil, cfg, io_), ROOT)
    t.raw_eq(checkout._memo()[ROOT], nil)
    reset()
    local removed = backup_io({ backup_exists = false })
    t.raw_eq(checkout.resolve_anchor(DOC, nil, cfg, removed), nil)
  end)
end)

t.describe("checkout._reset_memo", function()
  t.it("clears android_root built_subtrees_memo so a later build is discovered", function()
    reset()
    local io_ = fake_io({})
    local cfg = ISOLATED_CFG
    t.raw_eq(checkout.resolve_anchor(DOC, nil, cfg, io_), nil, "no built subtree yet")
    io_.add_built(AOSP)
    t.raw_eq(
      checkout.resolve_anchor(DOC, nil, cfg, io_),
      nil,
      "the cached empty built_subtrees result is still active"
    )
    checkout._reset_memo()
    t.raw_eq(
      checkout.resolve_anchor(DOC, nil, cfg, io_),
      AOSP,
      "_reset_memo clears built_subtrees_memo and re-enumerates"
    )
  end)
end)
