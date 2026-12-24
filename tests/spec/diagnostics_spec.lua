-- diagnostics_spec: panel text helpers (pure data, no nvim UI).
local t = require("t")
local diagnostics = require("aosp-nav.diagnostics")

t.describe("diagnostics panel text", function()
  t.it("truncates by UTF-8 characters, not bytes", function()
    local s = string.rep("中", 40)
    local out = diagnostics._clamp(s, 8)
    t.raw_eq(out, string.rep("中", 7) .. "…")
    t.raw_eq(diagnostics._utf8_len(out), 8, "ellipsis is one display column")
  end)

  t.it("keeps the previous ASCII behavior", function()
    t.raw_eq(diagnostics._clamp("abcdef", 4), "abc…")
    t.raw_eq(diagnostics._clamp("abc", 4), "abc")
    t.raw_eq(diagnostics._clamp("abc", 1), "…")
  end)

  t.it("counts mixed ASCII and multibyte text", function()
    t.raw_eq(diagnostics._clamp("a中b文c", 4), "a中b…")
    t.raw_eq(diagnostics._utf8_len("a中b文c"), 5)
  end)

  t.it("documents the C backup-jars action in the footer", function()
    local rendered = diagnostics.render({})
    t.truthy(rendered:find("C(backup jars)", 1, true))
    t.truthy(rendered:find("Tab(details)", 1, true))
  end)
end)

local function jdtls_row(clients)
  local saved_vim = _G.vim
  local state = require("aosp-nav.session")._state()
  local saved_last_root = state.last_root
  state.last_root = nil -- other specs may have left a session root behind
  _G.vim = {
    -- fs.uv() prefers vim.uv; plain Lua has no luv module.
    uv = {
      fs_stat = function()
        return nil
      end,
      fs_realpath = function(p)
        return p
      end,
      fs_lstat = function()
        return nil
      end,
    },
    version = function()
      return { major = 0, minor = 12 }
    end,
    api = {
      nvim_buf_get_name = function()
        return ""
      end,
    },
    lsp = {
      get_clients = function(opts)
        return opts and opts.name == "jdtls" and clients or {}
      end,
    },
  }
  local ok, lines = pcall(function()
    return diagnostics.collect({
      cfg = function()
        return { kotlin = { enabled = false } }
      end,
      workspace_folders = function()
        return {}
      end,
    })
  end)
  _G.vim = saved_vim
  state.last_root = saved_last_root
  if not ok then
    error(lines)
  end
  for _, row in ipairs(lines) do
    if row.label == "jdtls" then
      return row
    end
  end
  error("no jdtls row in diagnostics")
end

local function fallback_row(sess, fallback_dir)
  local saved_vim = _G.vim
  local state = require("aosp-nav.session")._state()
  local saved_sessions = state.sessions
  local saved_last_root = state.last_root
  state.last_root = nil
  if sess.meta ~= nil and sess.meta.ms == nil then
    sess.meta.ms = 0
  end
  state.sessions = { ["/aosp"] = sess }
  _G.vim = {
    uv = {
      fs_stat = function()
        return nil
      end,
      fs_realpath = function(p)
        return p
      end,
      fs_lstat = function()
        return nil
      end,
      fs_scandir = function()
        return nil
      end,
      fs_scandir_next = function()
        return nil
      end,
    },
    version = function()
      return { major = 0, minor = 12 }
    end,
    api = {
      nvim_buf_get_name = function()
        return ""
      end,
    },
    lsp = {
      get_clients = function()
        return {}
      end,
    },
  }
  local ok, lines = pcall(function()
    return diagnostics.collect({
      cfg = function()
        return { jar_fallback_dir = fallback_dir, kotlin = { enabled = false } }
      end,
      workspace_folders = function()
        return { "/aosp" }
      end,
      root_for = function()
        return "/aosp"
      end,
    })
  end)
  _G.vim = saved_vim
  state.sessions = saved_sessions
  state.last_root = saved_last_root
  if not ok then
    error(lines)
  end
  for _, row in ipairs(lines) do
    if row.label == "jar source" then
      return row
    end
  end
  error("no jar source row in diagnostics")
end

local function fallback_session(jars, plan_overrides, meta)
  local plan = {
    mode = "fallback",
    reason = "backup jars: whole backup list (closure disabled in fallback)",
    expected = true,
    unmapped = {},
    dropped = 0,
    rescued = 0,
    starved = 0,
    modules = {},
  }
  for k, v in pairs(plan_overrides or {}) do
    plan[k] = v
  end
  return {
    checkout = "/aosp",
    phase = "fallback",
    jar_origin = "fallback",
    jars = jars,
    plan = plan,
    meta = meta,
  }
end

t.describe("diagnostics panel fallback jar source", function()
  t.it("reports injected count, plan mode/reason and cached backup list source", function()
    local row = fallback_row(
      fallback_session(
        { "/backup/framework.jar", "/backup/core-oj.jar" },
        nil,
        { source = "cache", ms = 3 }
      )
    )
    t.raw_eq(row.ok, true)
    t.raw_eq(row.detail, "2 jar(s) [backup]")
    t.truthy(row.full:find("2 jar(s) injected [backup]", 1, true))
    t.truthy(
      row.full:find(
        "plan fallback (backup jars: whole backup list (closure disabled in fallback))",
        1,
        true
      )
    )
    t.truthy(row.full:find("from cached backup jar list", 1, true))
    t.falsy(row.full:find("no framework.jar/core-all.jar provider", 1, true))
  end)

  t.it("warns when no framework.jar/core-all.jar provider is injected", function()
    local row = fallback_row(fallback_session({ "/backup/other.jar" }))
    t.raw_eq(row.ok, false, "a truncated backup list is a warning")
    t.raw_eq(row.detail, "1 jar(s) [backup]")
    t.truthy(row.full:find("from scanned backup jar list", 1, true))
    t.truthy(
      row.full:find(
        "no framework.jar/core-all.jar provider — go-to-definition for android.* will fail",
        1,
        true
      )
    )
  end)

  t.it("warns and notes conflict stubs when stubs_kept is true", function()
    local row = fallback_row(
      fallback_session({ "/backup/framework.jar" }, { stubs_kept = true }, { source = "scan" })
    )
    t.raw_eq(row.ok, false)
    t.truthy(row.full:find("no framework.jar/core-all.jar provider", 1, true))
    t.truthy(row.full:find("conflict stubs kept", 1, true))
  end)
end)

t.describe("diagnostics panel jdtls clients", function()
  t.it("shows every client's root, not just the first one", function()
    local clients = {
      { id = 1, config = { root_dir = "/aosp/frameworks/base", cmd = { "jdtls" } } },
      { id = 2, config = { root_dir = "/aosp/packages/modules/Wifi", cmd = { "jdtls" } } },
    }
    local row = jdtls_row(clients)
    t.raw_eq(
      row.detail,
      table.concat({
        "2 client(s)",
        "root[1] /aosp/frameworks/base",
        "root[2] /aosp/packages/modules/Wifi",
        "vmargs: default",
      }, "\n")
    )
    t.raw_eq(
      row.full,
      table.concat({
        "2 client(s)",
        "root[1] /aosp/frameworks/base",
        "root[2] /aosp/packages/modules/Wifi",
        "vmargs: default",
      }, "\n")
    )
  end)

  t.it("keeps the one-client layout unchanged", function()
    local row = jdtls_row({
      { id = 7, config = { root_dir = "/aosp/frameworks/base", cmd = { "jdtls" } } },
    })
    t.raw_eq(row.detail, "1 client(s)\nvmargs: default")
    t.raw_eq(row.full, "1 client(s); root /aosp/frameworks/base\nvmargs: default")
  end)

  t.it("clamps a long client root to the 74-column reference width", function()
    local long = "/aosp/" .. string.rep("d", 80)
    local row = jdtls_row({
      { id = 1, config = { root_dir = long, cmd = { "jdtls" } } },
      { id = 2, config = { root_dir = "/aosp/other", cmd = { "jdtls" } } },
    })
    t.raw_eq(row.detail:find("root[1]", 1, true) ~= nil, true)
    t.raw_eq(diagnostics._utf8_len(row.detail:match("root%[1%][^\n]*")), 71)
    t.truthy(row.full:find(long, 1, true) ~= nil, "Tab still reveals the full root")
  end)
end)
