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

  t.it("documents the c collect-backup-jars action in the footer", function()
    local rendered = diagnostics.render({})
    t.truthy(rendered:find("c collect backup jars", 1, true))
    t.truthy(rendered:find("Tab full details", 1, true))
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
