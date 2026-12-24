-- index_cache_spec: compact derived-index disk cache (fast cold process start)
local t = require("t")
local json = require("aosp-nav.infra.json")
local ic = require("aosp-nav.jar.index_cache")
local mi = require("aosp-nav.jar.module_index")
local jar_plan = require("aosp-nav.jar.jar_plan")

-- Plain Lua has no vim.mpack; the payload is just nested arrays of strings
-- and integers, so the pure-Lua JSON codec is a faithful stand-in here.
ic._set_codec(json)

local ROOT = "/aosp"
local STAMPS = { deps_m = 1000, ninja_m = 900 }
local ENTRIES = {
  ["framework"] = {
    path = "frameworks/base",
    srcs = { "frameworks/base/core/java/A.java", "frameworks/base/core/java/B.java" },
    static_libs = { "core-oj" },
    dependencies = { "core-oj", "ext" },
    jars = { "out/framework.jar" },
  },
  ["service"] = {
    path = "frameworks/base/services",
    srcs = {},
    proto = { srcs = { "p.proto" } },
    srcjars = { "gen.srcjar" },
    libs = { "framework" },
  },
  ["generated"] = {
    path = "frameworks/base/gen",
    srcs = { "out/soong/.intermediates/frameworks/base/gen/gen/Foo.java", "x/y/src/C.aidl" },
  },
}

local function built()
  return mi.build_index(ENTRIES)
end

local function stat(path)
  if path:match("module_bp_java_deps%.json$") then
    return { mtime_ms = STAMPS.deps_m }
  end
  if path:match("build%.ninja$") then
    return { mtime_ms = STAMPS.ninja_m }
  end
  return nil
end

local function cache_opts(text)
  local holder = { text = text }
  return {
    compact_read = function()
      return holder.text
    end,
    compact_write = function(payload)
      holder.text = payload
      return true
    end,
  },
    holder
end

t.describe("jar/index_cache encode/decode", function()
  t.it("round-trips a derived index without its raw srcs list", function()
    local idx = built()
    local text = ic.encode(idx, STAMPS)
    t.truthy(text)
    t.falsy(text:find("frameworks/base/core/java/A.java", 1, true), "raw srcs are not stored")
    local got = ic.decode(text, STAMPS)
    t.truthy(got)
    t.eq(got.module_count, idx.module_count)
    t.same_list(got.by_path_order, idx.by_path_order)
    t.same_list(got.by_name["framework"].jars, idx.by_name["framework"].jars)
    t.same_list(got.by_name["framework"].dependencies, idx.by_name["framework"].dependencies)
    t.same_list(got.by_name["service"].proto_srcs, idx.by_name["service"].proto_srcs)
  end)

  t.it("the slim index still drives root/source-path decisions", function()
    local idx, got = built(), ic.decode(ic.encode(built(), STAMPS), STAMPS)
    t.same_list(
      mi.roots_for_path(got, "frameworks/base").first_party,
      mi.roots_for_path(idx, "frameworks/base").first_party
    )
    t.same_list(
      mi.selected_first_party_roots(got, { "frameworks/base" }),
      mi.selected_first_party_roots(idx, { "frameworks/base" })
    )
    t.same_list(
      mi.auto_modules_for_folder(got, ROOT, ROOT .. "/frameworks/base"),
      mi.auto_modules_for_folder(idx, ROOT, ROOT .. "/frameworks/base")
    )
  end)

  t.it("srcs-derived jar plan flags match the full index", function()
    local idx, got = built(), ic.decode(ic.encode(built(), STAMPS), STAMPS)
    for _, dirs in ipairs({ {}, { "frameworks/base" }, { "frameworks/base/gen" } }) do
      t.same_list(
        jar_plan.generated_module_dirs(got, dirs),
        jar_plan.generated_module_dirs(idx, dirs)
      )
      t.same_list(
        jar_plan.generated_proto_prefixes(got, dirs),
        jar_plan.generated_proto_prefixes(idx, dirs)
      )
      t.same_list(
        jar_plan.generated_statslog_prefixes(got, dirs),
        jar_plan.generated_statslog_prefixes(idx, dirs)
      )
    end
  end)

  t.it("rejects a stamp or version change", function()
    local text = ic.encode(built(), STAMPS)
    t.falsy(ic.decode(text, { deps_m = 1001, ninja_m = 900 }), "rebuilt index invalidates")
    t.falsy(ic.decode(text, { deps_m = 1000, ninja_m = 901 }))
    local p = json.decode(text)
    p[1] = ic.VERSION + 1
    t.falsy(ic.decode(json.encode(p), STAMPS))
  end)

  t.it("rejects truncated / corrupt payloads", function()
    t.falsy(ic.decode("", STAMPS))
    t.falsy(ic.decode("garbage", STAMPS))
    t.falsy(ic.decode(json.encode({ ic.VERSION, "1000", "900", {}, {}, {}, {} }), {}))
    t.falsy(
      ic.decode(json.encode({ ic.VERSION, "1000", "900", {}, { { 1, 1, {}, 0 } }, {}, {} }), STAMPS)
    )
  end)

  t.it("round-trips a tree with no build stamps", function()
    local got = ic.decode(ic.encode(built(), {}), {})
    t.truthy(got)
    t.eq(got.module_count, 3)
  end)

  t.it("allows stale compact only for sourcePaths when both current stamps are absent", function()
    local text = ic.encode(built(), STAMPS)
    t.falsy(ic.decode(text, {}, { allow_stale_compact = false }))
    t.truthy(ic.decode(text, {}, { allow_stale_compact = true }))
    t.falsy(ic.decode(text, { deps_m = 1001 }, { allow_stale_compact = true }))
    t.falsy(ic.decode(text, { ninja_m = 901 }, { allow_stale_compact = true }))
    t.falsy(ic.decode(text, { deps_m = 1001, ninja_m = 901 }, { allow_stale_compact = true }))
  end)

  t.it("the encoder is genuinely sliced", function()
    local step, result = ic.encoder(built(), STAMPS)
    local calls = 0
    while not step(1) do
      calls = calls + 1
      t.truthy(calls < 100, "one module/dir per slice")
    end
    t.truthy(calls > 3)
    t.truthy(result())
  end)
end)

t.describe("module_index.load_index compact cache", function()
  t.it("a compact hit never decodes the JSON", function()
    mi._reset_cache()
    local opts = cache_opts(ic.encode(built(), STAMPS))
    local decodes = 0
    local got = mi.load_index(ROOT, nil, function()
      error("must not even read the 59 MB index")
    end, function()
      decodes = decodes + 1
      return nil, "must not decode"
    end, stat, opts)
    t.eq(decodes, 0)
    t.eq(got.module_count, built().module_count)
    t.same_list(got.by_path_order, built().by_path_order)
  end)

  t.it("a miss decodes once and writes the compact form", function()
    mi._reset_cache()
    local opts, holder = cache_opts(nil)
    local decodes = 0
    mi.load_index(ROOT, nil, function(path)
      t.truthy(path:match("module_bp_java_deps%.json$"))
      return json.encode(ENTRIES)
    end, function(raw)
      decodes = decodes + 1
      return json.decode(raw)
    end, stat, opts)
    t.eq(decodes, 1)
    t.truthy(holder.text, "the derived index is persisted for the next process")
    t.truthy(ic.decode(holder.text, STAMPS))
  end)

  t.it("a corrupt compact cache falls back to the real decode", function()
    mi._reset_cache()
    local opts = cache_opts("AOSPNAVIDX\t1\t~\t~\t999\nORDER\t\n")
    local decodes = 0
    local got = mi.load_index(ROOT, nil, function()
      return json.encode(ENTRIES)
    end, function(raw)
      decodes = decodes + 1
      return json.decode(raw)
    end, stat, opts)
    t.eq(decodes, 1)
    t.eq(got.module_count, 3)
  end)

  t.it("a stale source-path hit never pollutes the strict process cache", function()
    mi._reset_cache()
    local opts, holder = cache_opts(ic.encode(built(), STAMPS))
    opts.allow_stale_compact = true
    local logs = {}
    local got = mi.load_index(ROOT, function(msg)
      logs[#logs + 1] = msg
    end, function()
      error("raw index must not be read")
    end, function()
      return nil
    end, function()
      return nil
    end, opts)
    t.truthy(got)
    t.truthy(table.concat(logs, "\n"):find("source-path stability", 1, true))
    local writes = 0
    opts.compact_write = function()
      writes = writes + 1
    end
    local strict_opts = cache_opts(holder.text)
    local strict = mi.load_index(ROOT, nil, function()
      return nil
    end, function()
      return nil
    end, function()
      return nil
    end, strict_opts)
    t.falsy(strict, "strict jar loader cannot observe the stale source-path index")
    t.eq(writes, 0, "a stale hit never rewrites the compact cache")
    t.eq(holder.text, ic.encode(built(), STAMPS), "the existing compact payload is preserved")
  end)

  t.it("no compact IO keeps the legacy behaviour", function()
    mi._reset_cache()
    local decodes = 0
    local got = mi.load_index(ROOT, nil, function()
      return json.encode(ENTRIES)
    end, function(raw)
      decodes = decodes + 1
      return json.decode(raw)
    end, stat)
    t.eq(decodes, 1)
    t.eq(got.module_count, 3)
    t.truthy(got.by_path["frameworks/base"])
  end)
end)
