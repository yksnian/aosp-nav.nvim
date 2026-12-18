-- module_root_spec: the default jdt.ls root is the NEAREST .git project of
-- the document's canonical path — never lifted to a common ancestor.
-- Fixture shape mirrors the measured android17 tree:
--   google/aosp                       (checkout)
--   google/aosp/vendor/bundle -> vendor/bundle (symlink alias)
--   vendor/bundle/frameworks/base/.git (independent repo with a java/ root)
--   other/sibling                        (sibling independent checkout)
local t = require("t")
local pathutil = require("aosp-nav.util.path")
local scope = require("aosp-nav.scope")
local mr = require("aosp-nav.java.module_root")

local ROOT = "/home/user/project/android17"
local AOSP = ROOT .. "/google/aosp"
local AGG_LINK = AOSP .. "/vendor/bundle"
local AGG_REAL = ROOT .. "/vendor/bundle"
local BASE = AGG_REAL .. "/frameworks/base"
local FILE = BASE .. "/core/java/android/app/FakeActivity.java"
local SIBLING = ROOT .. "/other/sibling"

---Small fake filesystem: directory/file sets + longest-prefix symlink aliases.
---All injected io is explicit so the pure logic runs under plain Lua.
local function fake_tree()
  local dirs, files, aliases = { ["/"] = true }, {}, {}

  local function mark_dirs(p)
    local cur = pathutil.normalize(p)
    while cur ~= "/" do
      dirs[cur] = true
      cur = pathutil.parent(cur)
    end
  end

  local io_ = {
    is_dir = function(p)
      return dirs[pathutil.normalize(p)] == true
    end,
    is_file = function(p)
      return files[pathutil.normalize(p)] == true
    end,
    realpath = function(p)
      p = pathutil.normalize(p)
      for _, a in ipairs(aliases) do
        if p == a.link then
          return a.target
        end
        if p:sub(1, #a.link + 1) == a.link .. "/" then
          return a.target .. p:sub(#a.link + 1)
        end
      end
      return p
    end,
  }

  local api = {
    dir = function(p)
      mark_dirs(p)
    end,
    file = function(p)
      mark_dirs(pathutil.parent(p))
      files[pathutil.normalize(p)] = true
    end,
    git_dir = function(p)
      mark_dirs(p)
      dirs[pathutil.join(p, ".git")] = true
    end,
    git_file = function(p)
      mark_dirs(p)
      files[pathutil.join(p, ".git")] = true
    end,
    alias = function(link, target)
      aliases[#aliases + 1] =
        { link = pathutil.normalize(link), target = pathutil.normalize(target) }
      table.sort(aliases, function(a, b)
        return #a.link > #b.link
      end)
      mark_dirs(link)
    end,
  }
  return io_, api
end

---Fixture: the checkout, the agg alias, the .git project and the document.
local function fixture()
  scope._reset_memo()
  local io_, api = fake_tree()
  api.dir(AOSP)
  api.dir(AGG_REAL)
  api.dir(SIBLING)
  api.alias(AGG_LINK, AGG_REAL)
  api.git_dir(BASE)
  api.file(FILE)
  return io_, api
end

local function ctx(io_, extra)
  local out = { cfg = { scope = "auto" }, checkout = AOSP, aggregates = {}, io = io_ }
  for k, v in pairs(extra or {}) do
    out[k] = v
  end
  return out
end

t.describe("module_root: boundary", function()
  t.it("bounds an in-checkout document at the checkout", function()
    t.raw_eq(mr.boundary(AOSP, AOSP .. "/frameworks/base/A.java"), AOSP)
  end)

  t.it("bounds an aliased document at the common ancestor, never higher", function()
    t.raw_eq(mr.boundary(AOSP, FILE), ROOT)
    t.raw_eq(mr.boundary(AOSP, SIBLING .. "/A.java"), ROOT)
    t.raw_eq(mr.boundary(nil, FILE), nil)
  end)
end)

t.describe("module_root: nearest .git project", function()
  t.it("the three historical paths all resolve to the same git root", function()
    local io_ = fixture()
    local direct = mr.module_root_for(FILE, ctx(io_))
    local through_link = mr.module_root_for(
      AGG_LINK .. "/frameworks/base/core/java/android/app/FakeActivity.java",
      ctx(io_)
    )
    -- "cd into the subrepo" is not a root-window signal.
    local with_cwd = mr.module_root_for(FILE, ctx(io_, { cwd = BASE .. "/core/java" }))
    t.raw_eq(direct, BASE)
    t.raw_eq(through_link, BASE, "the symlink alias canonicalizes to the same project")
    t.raw_eq(with_cwd, BASE, "a deep cwd does not change the nearest-.git root")
  end)

  t.it("opening FROM the checkout top uses the AOSP root by default", function()
    local io_, api = fixture()
    local inside = AOSP .. "/frameworks/base/core/java/Plain.java"
    api.file(inside)
    -- scope stays "auto": root window is a DEFAULT, not an opt-in escape hatch.
    t.raw_eq(mr.module_root_for(inside, ctx(io_, { cwd = AOSP })), AOSP)
    t.raw_eq(mr.module_root_for(inside, ctx(io_, { cwd = AOSP .. "/" })), AOSP)
    -- A checkout-top cwd reached through an alias still canonicalizes.
    api.alias(ROOT .. "/google/aosp-alias", AOSP)
    t.raw_eq(
      mr.module_root_for(inside, ctx(io_, { cwd = ROOT .. "/google/aosp-alias" })),
      AOSP,
      "the cwd is canonicalized before the root-window comparison"
    )
    -- But an out-of-tree canonical URI must keep its own root: jdt.ls only
    -- indexes documents covered by its workspace folder.
    t.raw_eq(
      mr.module_root_for(FILE, ctx(io_, { cwd = AOSP })),
      BASE,
      "a checkout-top cwd never claims an out-of-tree document"
    )
    t.raw_eq(
      mr.module_root_for(
        AGG_LINK .. "/frameworks/base/core/java/android/app/FakeActivity.java",
        ctx(io_, { cwd = AOSP })
      ),
      BASE,
      "the same holds when opened through the aosp symlink alias"
    )
  end)

  t.it("a sibling checkout never borrows the other checkout's root", function()
    local io_, api = fixture()
    local qbase = SIBLING .. "/frameworks/base"
    local qfile = qbase .. "/java/com/example/Foo.java"
    api.git_dir(qbase)
    api.file(qfile)
    local got = mr.module_root_for(qfile, ctx(io_))
    t.raw_eq(got, qbase, "sibling keeps its own .git project")
    t.truthy(got ~= AOSP and got ~= ROOT, "no lift to a common ancestor")
  end)

  t.it("accepts .git as a file (worktree) and as a directory", function()
    local io_, api = fixture()
    local worktree = AGG_REAL .. "/build/make"
    local wt_file = worktree .. "/java/Foo.java"
    api.git_file(worktree)
    api.file(wt_file)
    t.raw_eq(scope.git_root(wt_file, mr.boundary(AOSP, wt_file), io_), worktree)
    t.raw_eq(mr.module_root_for(wt_file, ctx(io_)), worktree, "a .git FILE is a project marker")
    t.raw_eq(mr.module_root_for(FILE, ctx(io_)), BASE, "a .git DIR is a project marker")
  end)

  t.it("a fake .git above the checkout cannot be reached", function()
    local io_, api = fixture()
    api.git_dir("/home/user/project") -- above the common ancestor
    local loose = AGG_REAL .. "/drony/com/example/Plain.java"
    api.file(loose)
    t.raw_eq(mr.boundary(AOSP, loose), ROOT)
    t.raw_eq(
      mr.module_root_for(loose, ctx(io_)),
      nil,
      "the upward walk stops at the boundary and returns nil"
    )
  end)

  t.it("an in-checkout file with no marker falls back to the checkout", function()
    local io_, api = fixture()
    local plain = AOSP .. "/frameworks/base/core/java/Plain.java"
    api.file(plain)
    t.raw_eq(mr.module_root_for(plain, ctx(io_)), AOSP)
  end)

  t.it("an external file without .git falls back to its ownership anchor", function()
    local io_, api = fixture()
    local wifi = AGG_REAL .. "/packages/modules/Wifi"
    local service = wifi .. "/service"
    local file = service .. "/java/com/android/server/wifi/Foo.java"
    api.file(file)
    t.raw_eq(
      mr.module_root_for(file, ctx(io_, { anchors = { AGG_REAL } })),
      AGG_REAL,
      "the linked vendor root is a stable module root"
    )
    t.raw_eq(
      mr.module_root_for(file, ctx(io_, { anchors = { AGG_REAL, service } })),
      service,
      "the most specific ownership anchor wins"
    )
    -- Default semantics are unchanged: an explicit .git project beats the
    -- anchor, and an aggregate beats both.
    api.git_dir(service)
    t.raw_eq(mr.module_root_for(file, ctx(io_, { anchors = { AGG_REAL } })), service)
    t.raw_eq(
      mr.module_root_for(
        file,
        ctx(io_, { anchors = { AGG_REAL }, aggregates = { { abs = wifi } } })
      ),
      wifi,
      "the aggregate branch keeps priority"
    )
  end)

  t.it("an escaping-link module keeps its aggregate module root", function()
    local io_, api = fixture()
    -- The aggregate contains a link whose realpath ESCAPES it: the module is
    -- canonicalized outside the aggregate, but the opened path is inside it.
    local escaped = ROOT .. "/packages/modules/Wifi"
    local link = AGG_REAL .. "/packages/modules/Wifi"
    local file = link .. "/service/java/com/android/server/wifi/Foo.java"
    api.alias(link, escaped)
    api.git_dir(escaped) -- the old path would pick this .git project
    api.file(escaped .. "/service/java/com/android/server/wifi/Foo.java")
    local c = ctx(io_, {
      aggregates = { { abs = AGG_REAL } },
      seed = file,
    })
    t.raw_eq(mr.module_root_for(file, c), AGG_REAL, "the lexical aggregate path wins")
    -- The canonical path alone is NOT enough: another aggregate entry outside
    -- the escaped tree must not claim it.
    c.aggregates = { { abs = escaped .. "/service" } }
    t.raw_eq(mr.module_root_for(file, c), escaped .. "/service", "the canonical match still works")
    -- A canonicalized buffer name outside the aggregate can be mapped back
    -- through the escaping link by the caller.
    local canonical = escaped .. "/service/java/com/android/server/wifi/Foo.java"
    t.raw_eq(
      mr.module_root_for(
        canonical,
        ctx(io_, {
          aggregates = { { abs = AGG_REAL } },
          seed = canonical,
          aggregate_forms = { file },
        })
      ),
      AGG_REAL,
      "the reverse link form keeps the aggregate root"
    )
  end)

  t.it("an anchor containing the checkout is never used (no common-ancestor lift)", function()
    local io_, api = fixture()
    local file = AGG_REAL .. "/packages/modules/Wifi/service/java/Foo.java"
    api.file(file)
    t.raw_eq(mr.module_root_for(file, ctx(io_, { anchors = { ROOT } })), nil)
    t.raw_eq(
      mr.module_root_for(file, ctx(io_, { anchors = { ROOT, AGG_REAL } })),
      AGG_REAL,
      "only the anchor below the checkout is accepted"
    )
  end)
end)

t.describe("module_root: aggregates and scope escape hatch", function()
  t.it("the longest (most specific) aggregate entry wins regardless of order", function()
    local io_, api = fixture()
    local nested = BASE .. "/services"
    local aggs = {
      { abs = AGG_REAL },
      { abs = nested },
      { abs = BASE },
    }
    t.raw_eq(mr.module_root_for(FILE, ctx(io_, { aggregates = aggs })), BASE)
    t.raw_eq(
      mr.module_root_for(FILE, ctx(io_, { aggregates = { aggs[3], aggs[2], aggs[1] } })),
      BASE,
      "longest match is computed, not assumed to be pre-sorted"
    )
    local outer_file = AGG_REAL .. "/drony/x/A.java"
    api.file(outer_file)
    local whole = mr.module_root_for(outer_file, ctx(io_, { aggregates = aggs }))
    t.raw_eq(whole, AGG_REAL, "a document outside the nested entries hits the outer one")
  end)

  t.it("scope=tree pins the checkout for in-tree documents only", function()
    local io_, api = fixture()
    local inside = AOSP .. "/frameworks/base/core/java/Plain.java"
    api.file(inside)
    local tree_ctx = ctx(io_, { cfg = { scope = "tree" } })
    t.raw_eq(mr.module_root_for(inside, tree_ctx), AOSP)
    local out = mr.module_root_for(FILE, tree_ctx)
    t.raw_eq(out, BASE, "an out-of-tree alias keeps its own .git project")
    t.truthy(out ~= AOSP, "tree scope never claims an out-of-checkout document")
    local loose = AGG_REAL .. "/drony/com/example/Plain.java"
    api.file(loose)
    t.raw_eq(mr.module_root_for(loose, tree_ctx), nil, "no marker outside the checkout = nil")
  end)
end)

t.describe("module_root: non-file documents", function()
  t.it("jdt:// URIs, scratch buftypes and kls temp files return nil", function()
    local io_ = fixture()
    t.raw_eq(mr.module_root_for("jdt://contents/java.base/java/lang/Object.class", ctx(io_)), nil)
    t.raw_eq(mr.module_root_for(FILE, ctx(io_, { buftype = "nofile" })), nil)
    t.raw_eq(mr.module_root_for("/tmp/kls-scratch/Foo.java", ctx(io_)), nil)
    t.raw_eq(mr.module_root_for("", ctx(io_)), nil)
    t.raw_eq(mr.module_root_for(nil, ctx(io_)), nil)
  end)
end)

t.describe("module_root: reuse_root", function()
  t.it("prefers the alternate buffer's client and returns root_dir verbatim", function()
    local clients = {
      {
        attached_buffers = { [7] = true },
        config = { root_dir = "/tree/../tree/google/aosp/" },
      },
      { attached_buffers = { [9] = true }, config = { root_dir = "/other/root" } },
    }
    t.raw_eq(mr.reuse_root({ clients = clients, prev_buf = 7 }), "/tree/../tree/google/aosp/")
    t.raw_eq(mr.reuse_root(clients, { prev_buf = 9 }), "/other/root")
  end)

  t.it("falls back to the last client, and nil when there is none", function()
    local clients = {
      { attached_buffers = {}, config = { root_dir = "/first" } },
      { attached_buffers = {}, config = { root_dir = "/last/" } },
    }
    t.raw_eq(mr.reuse_root(clients), "/last/")
    t.raw_eq(mr.reuse_root({ clients = clients, prev_buf = 42 }), "/last/")
    t.raw_eq(mr.reuse_root({}), nil)
    t.raw_eq(mr.reuse_root(nil), nil)
    t.raw_eq(mr.reuse_root({ { attached_buffers = {} } }), nil)
  end)
end)
