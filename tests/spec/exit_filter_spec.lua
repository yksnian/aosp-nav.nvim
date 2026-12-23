-- exit_filter_spec: user exclusions at the jar-plan exit + class safety net
local t = require("t")
local config = require("aosp-nav.config")
local exit_filter = require("aosp-nav.core.exit_filter")
local zip_classes = require("aosp-nav.jar.zip_classes")

local function u16(n)
  return string.char(n % 256, math.floor(n / 256) % 256)
end

local function u32(n)
  return string.char(
    n % 256,
    math.floor(n / 256) % 256,
    math.floor(n / 65536) % 256,
    math.floor(n / 16777216) % 256
  )
end

---Minimal valid ZIP: central directory entries + EOCD (no local file data
---needed — only entry names are read).
local function fake_jar(classes)
  local central = {}
  for _, c in ipairs(classes) do
    local name = c .. ".class"
    central[#central + 1] = "PK\001\002"
      .. string.rep("\0", 24)
      .. u16(#name)
      .. string.rep("\0", 16)
      .. name
  end
  local cd = table.concat(central)
  local eocd = "PK\005\006" .. string.rep("\0", 6) .. u16(#classes) .. u32(#cd) .. u32(0) .. u16(0)
  return cd .. eocd
end

local function io_for(files)
  return {
    stat = function(p)
      if files[p] then
        return { is_file = true, mtime_ms = 0 }
      end
      return nil
    end,
    read_tail = function(p, bytes)
      local s = files[p]
      if s == nil then
        return nil
      end
      return s:sub(math.max(1, #s - bytes + 1))
    end,
    read_range = function(p, offset, bytes)
      local s = files[p]
      if s == nil then
        return nil
      end
      return s:sub(offset + 1, offset + bytes)
    end,
  }
end

local ROOT = "/aosp"
local function candidate(name)
  return ROOT .. "/out/soong/.intermediates/foo/android_common/javac/" .. name
end
local function provider(name)
  return ROOT .. "/out/soong/.intermediates/bar/android_common/javac/" .. name
end

t.describe("zip_classes", function()
  t.it("reads class names from the central directory only", function()
    local p = "/aosp/one.jar"
    local io_ = io_for({ [p] = fake_jar({ "com/Foo", "com/Bar" }) })
    local cs = zip_classes._parse(p, io_)
    t.raw_eq(cs["com/Foo"], true)
    t.raw_eq(cs["com/Bar"], true)
    t.raw_eq(cs["com/Missing"], nil)
  end)

  t.it("returns nil on a malformed archive", function()
    local p = "/aosp/broken.jar"
    local io_ = io_for({ [p] = "not a zip at all" })
    t.raw_eq(zip_classes._parse(p, io_), nil)
  end)
end)

t.describe("exit_filter", function()
  local function fresh()
    zip_classes._reset_cache() -- tests reuse paths with different contents
  end

  t.it("leaves the list alone when the user configured no rules", function()
    fresh()
    local jars = { candidate("stubs.jar") }
    local kept, stats = exit_filter.apply(jars, ROOT, config.merge({}), nil, { io = io_for({}) })
    t.raw_eq(stats.dropped, 0)
    t.same_list(kept, jars)
  end)

  t.it("does not replay built-in default rules at the exit", function()
    fresh()
    -- "stubs" is a built-in scan rule; a user with an unrelated rule must
    -- still keep a stub-named jar here (the closure may be its only source).
    local jar = candidate("stubs.jar")
    local io_ = io_for({ [jar] = fake_jar({ "com/OnlyHere" }) })
    local cfg = config.merge({ exclude = { jars = { "^never-matches$" } } })
    local kept, stats = exit_filter.apply({ jar }, ROOT, cfg, nil, { io = io_ })
    t.raw_eq(stats.dropped, 0)
    t.same_list(kept, { jar })
  end)

  t.it("drops a matched jar when every class is covered elsewhere", function()
    fresh()
    local victim, other = candidate("stubs.jar"), provider("other.jar")
    local io_ = io_for({
      [victim] = fake_jar({ "com/Foo" }),
      [other] = fake_jar({ "com/Foo", "com/Bar" }),
    })
    local cfg = config.merge({ exclude = { jars = { "^stubs\\.jar$" } } })
    local kept, stats = exit_filter.apply({ victim, other }, ROOT, cfg, nil, { io = io_ })
    t.raw_eq(stats.dropped, 1)
    t.raw_eq(stats.skipped, 0)
    t.same_list(kept, { other })
  end)

  t.it("stops reading providers once every needed class has a second home", function()
    fresh()
    local victim = candidate("stubs.jar")
    local first, second, third = provider("a.jar"), provider("b.jar"), provider("c.jar")
    local io_ = io_for({
      [victim] = fake_jar({ "com/Foo", "com/Bar" }),
      [first] = fake_jar({ "com/Foo", "com/Bar" }),
      [second] = fake_jar({ "com/OnlySecond" }),
      [third] = fake_jar({ "com/OnlyThird" }),
    })
    local reads = {}
    local read_tail = io_.read_tail
    io_.read_tail = function(p, bytes)
      if p ~= victim then
        reads[p] = (reads[p] or 0) + 1
      end
      return read_tail(p, bytes)
    end
    local cfg = config.merge({ exclude = { jars = { "^stubs\\.jar$" } } })
    local kept, stats = exit_filter.apply({ victim, first, second, third }, ROOT, cfg, nil, {
      io = io_,
    })
    t.raw_eq(stats.dropped, 1)
    t.raw_eq(stats.skipped, 0)
    t.raw_eq(reads[first], 1)
    t.raw_eq(reads[second], nil)
    t.raw_eq(reads[third], nil)
    t.same_list(kept, { first, second, third })
  end)

  t.it("keeps a matched jar with classes nobody else provides and warns", function()
    fresh()
    local victim, other = candidate("stubs.jar"), provider("other.jar")
    local io_ = io_for({
      [victim] = fake_jar({ "com/Foo", "com/Unique" }),
      [other] = fake_jar({ "com/Foo" }),
    })
    local warnings = {}
    local cfg = config.merge({ exclude = { jars = { "^stubs\\.jar$" } } })
    local kept, stats = exit_filter.apply({ victim, other }, ROOT, cfg, function(msg)
      warnings[#warnings + 1] = msg
    end, { io = io_ })
    t.raw_eq(stats.dropped, 0)
    t.raw_eq(stats.skipped, 1)
    t.same_list(kept, { victim, other })
    t.truthy(warnings[1]:find("com/Unique", 1, true) ~= nil)
  end)

  t.it("keeps a matched jar whose class list cannot be read", function()
    fresh()
    local victim, other = candidate("stubs.jar"), provider("other.jar")
    local io_ = io_for({ [other] = fake_jar({ "com/Foo" }) })
    local cfg = config.merge({ exclude = { jars = { "^stubs\\.jar$" } } })
    local kept, stats = exit_filter.apply({ victim, other }, ROOT, cfg, nil, { io = io_ })
    t.raw_eq(stats.dropped, 0)
    t.raw_eq(stats.skipped, 1)
    t.same_list(kept, { victim, other })
  end)

  t.it("applies user exclude rules to backup jars outside root via opts.jar_root", function()
    fresh()
    local backup = "/backup/soong/.intermediates/foo/android_common/javac/stubs.jar"
    local other = provider("other.jar")
    local io_ = io_for({
      [backup] = fake_jar({ "com/Foo" }),
      [other] = fake_jar({ "com/Foo" }),
    })
    local cfg = config.merge({ exclude = { jars = { "^stubs\\.jar$" } } })
    local kept, stats = exit_filter.apply({ backup, other }, ROOT, cfg, nil, {
      io = io_,
      jar_root = "/backup/soong/.intermediates",
    })
    t.raw_eq(stats.dropped, 1)
    t.same_list(kept, { other })
  end)

  t.it("respects relative glob rules on backup jars rebased via jar_root", function()
    fresh()
    local backup = "/backup/soong/.intermediates/foo/android_common/javac/keep.jar"
    local other = provider("other.jar")
    local io_ = io_for({
      [backup] = fake_jar({ "com/Foo" }),
      [other] = fake_jar({ "com/Foo" }),
    })
    local cfg = config.merge({ exclude = { globs = { "^out/soong/.intermediates/foo/" } } })
    local kept, stats = exit_filter.apply({ backup, other }, ROOT, cfg, nil, {
      io = io_,
      jar_root = "/backup/soong/.intermediates",
    })
    t.raw_eq(stats.dropped, 1)
    t.same_list(kept, { other })
  end)
end)
