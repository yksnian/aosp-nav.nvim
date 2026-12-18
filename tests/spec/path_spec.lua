local t = require("t")
local path = require("aosp-nav.util.path")

t.describe("util/path", function()
  t.describe("join", function()
    t.it("joins and normalizes", function()
      t.raw_eq(path.join("a", "b"), "a/b", "join a b")
      t.raw_eq(path.join("/a", "", "b"), "/a/b", "empty segment")
      t.raw_eq(path.join("/a/", "b/"), "/a/b", "trailing slashes")
      t.raw_eq(path.join("/a/b/../c"), "/a/c", ".. resolves")
      t.raw_eq(path.join(".", "x"), "x", "dot base")
    end)
  end)

  t.describe("parent", function()
    t.it("returns the directory above", function()
      t.raw_eq(path.parent("/a/b/c"), "/a/b")
      t.raw_eq(path.parent("/x"), "/")
      t.raw_eq(path.parent("/"), "/")
      t.raw_eq(path.parent("x"), ".")
    end)
  end)

  t.describe("relative", function()
    t.it("relative inside", function()
      t.raw_eq(path.relative("/a", "/a/b/c"), "b/c")
      t.raw_eq(path.relative("/a", "/a"), "")
      t.raw_eq(path.relative("/a/b", "/a"), nil, "outside -> nil")
      t.raw_eq(path.relative("/a", "/b"), nil, "sibling -> nil")
    end)
    t.it("is_within", function()
      t.truthy(path.is_within("/a", "/a/b/c"))
      t.truthy(path.is_within("/a", "/a"))
      t.truthy(path.is_within("/", "/anything"))
      t.falsy(path.is_within("/a", "/ab"))
    end)
  end)

  t.describe("basename/extname", function()
    t.it("splits like Node", function()
      t.raw_eq(path.basename("/a/b/c.txt"), "c.txt")
      t.raw_eq(path.extname("/a/b/c.cpp"), ".cpp")
      t.raw_eq(path.extname("/a/b/noext"), "")
      t.raw_eq(path.extname("/a/b/d."), ".") -- Node: extname("d.") === "."
    end)
  end)

  t.describe("resolve", function()
    t.it("resolves against base or keeps absolute", function()
      t.raw_eq(path.resolve("/aosp", "frameworks/base"), "/aosp/frameworks/base")
      t.raw_eq(path.resolve("/aosp", "/abs/path"), "/abs/path")
    end)
  end)

  t.describe("match_fragment", function()
    local doc = "/home/u/project/android17/vendor/bundle/frameworks/base/java/A.java"
    local io_ = {
      is_dir = function(p)
        return p == "/home/u/project/android17/google/aosp"
          or p == "/home/u/project/android17/vendor/bundle"
          or p == "/home/u/project/android17/google/aosp/vendor/bundle"
      end,
    }

    t.it("matches a fragment on a seed ancestor (form 1)", function()
      t.raw_eq(
        path.match_fragment("vendor/bundle", { doc }, nil),
        "/home/u/project/android17/vendor/bundle"
      )
      t.raw_eq(
        path.match_fragment("google/aosp", { "/home/u/project/android17/google/aosp/src" }),
        "/home/u/project/android17/google/aosp"
      )
    end)

    t.it("matches <ancestor>/<fragment> when it exists (form 2)", function()
      t.raw_eq(
        path.match_fragment("google/aosp", { doc }, io_),
        "/home/u/project/android17/google/aosp"
      )
      t.raw_eq(
        path.match_fragment("vendor/bundle", { "/home/u/project/android17/google/aosp" }, io_),
        "/home/u/project/android17/google/aosp/vendor/bundle"
      )
    end)

    t.it("never matches a partial segment or a parent escape", function()
      t.raw_eq(path.match_fragment("aosp", { doc }, io_), nil)
      t.raw_eq(path.match_fragment("../aosp", { doc }, io_), nil)
      t.raw_eq(path.match_fragment("/absolute", { doc }, io_), nil)
      t.raw_eq(path.match_fragment("", { doc }, io_), nil)
      t.raw_eq(path.match_fragment(".", { doc }, io_), nil)
    end)

    t.it("is deterministic across seed order and needs no seeds at all to be safe", function()
      t.raw_eq(path.match_fragment("google/aosp", {}, io_), nil)
      t.raw_eq(path.match_fragment("google/aosp", nil, nil), nil)
    end)
  end)
end)
