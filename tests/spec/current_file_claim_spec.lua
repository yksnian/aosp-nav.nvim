-- current_file_claim_spec: the ownership answer for (root, buffer) is
-- memoized. Session startup asks several times; a thorough root_context
-- resolution must happen once, and an UNRELATED file's negative answer must
-- be cached too. Invalidation follows the option/reset paths.

local t = require("t")

local ROOT = "/tmp/current-file-claim/aosp"
local FILE = ROOT .. "/packages/modules/Wifi/service/java/Foo.java"
local OUTSIDE = "/tmp/current-file-claim/other/sibling/App.java"

-- Minimal vim surface for the init glue. Specs are loaded in one process;
-- the stub is restored at the end of each case so later specs see no state.
local function stub_vim(name)
  return {
    api = {
      nvim_buf_get_name = function()
        return name
      end,
      nvim_exec_autocmds = function() end,
      nvim_buf_get_option = function()
        return ""
      end,
    },
    fn = {
      getcwd = function()
        return ROOT
      end,
    },
  }
end

local saved_vim = _G.vim
_G.vim = stub_vim(FILE)
local nav = require("aosp-nav")
local real_hook = nav._root_context

local function with_hook(hook, buffer, fn)
  local previous = _G.vim
  _G.vim = stub_vim(buffer)
  nav._root_context = hook
  local ok, err = pcall(fn)
  nav._root_context = real_hook
  _G.vim = previous
  if not ok then
    error(err, 0)
  end
end

t.describe("current_aosp_file: memoized ownership", function()
  t.it("resolves a claimed buffer once, then reuses the answer", function()
    local calls = {}
    with_hook(
      function(name)
        calls[#calls + 1] = name
        return { checkout = ROOT, module_root = ROOT, real = name, aggregates = {} }
      end,
      FILE,
      function()
        nav._clear_pinned_folders()
        t.raw_eq(nav._current_file(ROOT), FILE, "the owned buffer is claimed")
        t.raw_eq(nav._current_file(ROOT), FILE, "the second call returns the same file")
        t.eq(#calls, 1, "root_context is only resolved once per (root, name)")
      end
    )
  end)

  t.it("caches a negative answer for an unrelated external file", function()
    local calls = {}
    with_hook(
      function(name)
        calls[#calls + 1] = name
        return { checkout = nil, module_root = nil, real = name, aggregates = {} }
      end,
      OUTSIDE,
      function()
        nav._clear_pinned_folders()
        t.raw_eq(nav._current_file(ROOT), nil, "an unowned file is not claimed")
        t.raw_eq(nav._current_file(ROOT), nil, "the negative answer is cached too")
        t.eq(#calls, 1, "no repeated resolution for the unclaimed file")
      end
    )
  end)

  t.it("option changes drop the memo and force a fresh resolution", function()
    local calls = {}
    with_hook(
      function(name)
        calls[#calls + 1] = name
        return { checkout = ROOT, module_root = ROOT, real = name, aggregates = {} }
      end,
      FILE,
      function()
        nav._clear_pinned_folders()
        t.raw_eq(nav._current_file(ROOT), FILE)
        t.eq(#calls, 1)
        nav.set_opts({})
        t.raw_eq(nav._current_file(ROOT), FILE)
        t.eq(#calls, 2, "set_opts invalidated claim_key cache")
        nav._clear_pinned_folders()
        t.raw_eq(nav._current_file(ROOT), FILE)
        t.eq(#calls, 3, "_clear_pinned_folders invalidated the claim cache")
      end
    )
  end)
end)

_G.vim = saved_vim
