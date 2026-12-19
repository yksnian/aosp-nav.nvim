-- commands_root_spec: :Aosp* commands must load the index from the same
-- checkout anchor the session resolved, not from a raw portable fragment.
local t = require("t")

local CHECKOUT = "/tmp/commands-root/google/aosp"
local BUNDLE = CHECKOUT .. "/vendor/bundle"
local FILE = BUNDLE .. "/frameworks/base/java/android/app/FakeActivity.java"

local function stub_vim(file, cwd)
  return {
    api = {
      nvim_buf_get_name = function()
        return file
      end,
    },
    fn = {
      getcwd = function()
        return cwd
      end,
    },
  }
end

local function init_commands(checkout_for)
  local commands = require("aosp-nav.commands")
  commands.init({
    cfg = function()
      return { android_root = "google/aosp" }
    end,
    checkout_for = checkout_for,
  })
  return commands
end

t.describe("commands: current_root with a fragment android_root", function()
  t.it("resolves the fragment through the session checkout anchor", function()
    local saved = _G.vim
    _G.vim = stub_vim(FILE, BUNDLE)
    local seeds = {}
    local commands = init_commands(function(seed)
      seeds[#seeds + 1] = seed
      return CHECKOUT
    end)
    t.raw_eq(commands.root_of(), CHECKOUT)
    t.raw_eq(seeds[1], FILE, "the active AOSP file seeds the resolver")
    _G.vim = saved
  end)

  t.it("falls back to the workspace cwd when no file is active", function()
    local saved = _G.vim
    _G.vim = stub_vim("", BUNDLE)
    local seeds = {}
    local commands = init_commands(function(seed)
      seeds[#seeds + 1] = seed
      return CHECKOUT
    end)
    t.raw_eq(commands.root_of(), CHECKOUT)
    t.raw_eq(seeds[1], BUNDLE, "the cwd seeds the resolver for an unnamed buffer")
    _G.vim = saved
  end)

  t.it("keeps the configured fragment when no checkout can be resolved", function()
    local saved = _G.vim
    _G.vim = stub_vim(FILE, BUNDLE)
    local commands = init_commands(function()
      return nil
    end)
    t.raw_eq(commands.root_of(), "google/aosp")
    _G.vim = saved
  end)
end)
