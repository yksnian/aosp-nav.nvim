-- jdt_uri_spec: jdt:// decompiled buffers. Placeholder height, empty-result
-- handling, filled flag, project-aware client lookup, retry and the
-- idempotent open_classfile wrapper. No real jdt.ls: fake clients only.

local t = require("t")
local jdt_uri = require("aosp-nav.java.jdt_uri")

local URI = "jdt://contents/a.jar%3CFoo(Foo.class?=proj-b"
local PLAIN_URI = "jdt://contents/a.jar%3Cfoo/Bar(Bar.class"

local function new_vim()
  local buffers, bo, bu, timers, autocmds = {}, {}, {}, {}, {}
  local next_buf = 1
  local api = {
    nvim_buf_is_valid = function(b)
      return buffers[b] ~= nil
    end,
    nvim_buf_line_count = function(b)
      return #buffers[b].lines
    end,
    nvim_buf_get_lines = function(b, first, last)
      local out = {}
      for i = first + 1, math.min(last == -1 and #buffers[b].lines or last, #buffers[b].lines) do
        out[#out + 1] = buffers[b].lines[i]
      end
      return out
    end,
    nvim_buf_set_lines = function(b, first, last, _, lines)
      local target = buffers[b].lines
      if first == 0 and last == -1 then
        target = {}
        buffers[b].lines = target
      end
      for _, line in ipairs(lines) do
        target[#target + 1] = line
      end
    end,
    nvim_create_buf = function()
      local b = next_buf
      next_buf = next_buf + 1
      buffers[b] = { lines = { "" } }
      bo[b], bu[b] = {}, {}
      return b
    end,
    nvim_create_autocmd = function(event, opts)
      autocmds[#autocmds + 1] = opts
      autocmds[#autocmds].event = event
    end,
    nvim_create_augroup = function(name)
      return name
    end,
  }
  local vim = {
    api = api,
    bo = setmetatable({}, {
      __index = function(_, b)
        return bo[b]
      end,
    }),
    b = setmetatable({}, {
      __index = function(_, b)
        return bu[b]
      end,
    }),
    uri_decode = function(s)
      return (s:gsub("%%(%x%x)", function(h)
        return string.char(tonumber(h, 16))
      end))
    end,
    split = function(s, sep)
      local out = {}
      for part in (s .. sep):gmatch("(.-)" .. sep) do
        out[#out + 1] = part
      end
      return out
    end,
    defer_fn = function(fn)
      timers[#timers + 1] = fn
    end,
    lsp = {
      get_clients = function()
        return vim._clients or {}
      end,
      buf_attach_client = function() end,
    },
    _clients = {},
    _timers = timers,
    _autocmds = autocmds,
  }
  return vim
end

local function fake_client(id, root, results)
  local c = { id = id, config = { root_dir = root }, requests = {}, results = results or {} }
  function c:request(method, params, handler, bufnr)
    self.requests[#self.requests + 1] = { method = method, params = params, buf = bufnr }
    local result = #self.results > 0 and table.remove(self.results, 1) or ""
    handler(nil, result)
  end
  return c
end

local function drain_timers(vim, n)
  for _ = 1, n do
    local fn = table.remove(vim._timers, 1)
    if fn == nil then
      break
    end
    fn()
  end
end

local function with_fake_vim(fn)
  local saved_vim, saved_jdtls = _G.vim, package.loaded["jdtls"]
  local vim = new_vim()
  _G.vim = vim
  jdt_uri._reset_for_test()
  local ok, err = pcall(fn, vim)
  jdt_uri._reset_for_test()
  _G.vim, package.loaded["jdtls"] = saved_vim, saved_jdtls
  if not ok then
    error(err, 0)
  end
end

t.describe("jdt_uri: placeholder and fill", function()
  t.it("begin pads 10000 lines once and sets nofile/java options", function()
    with_fake_vim(function(vim)
      vim._clients = { fake_client(1, "/tree/project") }
      local b = vim.api.nvim_create_buf()
      local load = jdt_uri.begin(b, URI)
      t.truthy(type(load) == "function")
      t.eq(jdt_uri._placeholder_lines, 10000)
      t.eq(vim.api.nvim_buf_line_count(b), 10000, "the placeholder covers deep method ranges")
      t.raw_eq(vim.bo[b].buftype, "nofile")
      t.raw_eq(vim.bo[b].swapfile, false)
      t.raw_eq(vim.bo[b].filetype, "java")
      jdt_uri.begin(b, URI)
      t.eq(vim.api.nvim_buf_line_count(b), 10000, "a padded buffer is not padded twice")
    end)
  end)

  t.it("an empty result keeps the placeholder and the unfilled flag", function()
    with_fake_vim(function(vim)
      local client = fake_client(2, "/tree/project", { "" })
      vim._clients = { client }
      local b = vim.api.nvim_create_buf()
      jdt_uri.begin(b, URI)()
      t.raw_eq(vim.b[b].aosp_nav_jdt_filled, nil)
      t.eq(vim.api.nvim_buf_line_count(b), 10000, "empty content must not collapse the buffer")
      t.eq(#client.requests, 1)
    end)
  end)

  t.it("real content replaces the placeholder and marks the buffer filled", function()
    with_fake_vim(function(vim)
      local client = fake_client(3, "/tree/project", { "class Foo {\n  int x;\n}" })
      vim._clients = { client }
      local b = vim.api.nvim_create_buf()
      jdt_uri.begin(b, URI)()
      local lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
      t.same_list(lines, { "class Foo {", "  int x;", "}" })
      t.raw_eq(vim.b[b].aosp_nav_jdt_filled, true)
      t.raw_eq(client.requests[1].method, "java/classFileContents")
      t.raw_eq(client.requests[1].params.uri, URI)
    end)
  end)
end)

t.describe("jdt_uri: client lookup and retry", function()
  t.it("the ?=<project> segment selects the owning client, no segment uses the first", function()
    with_fake_vim(function(vim)
      jdt_uri._project_name_resolver = function(root)
        return root == "/tree/bbb" and "proj-b" or "proj-a"
      end
      local a = fake_client(4, "/tree/aaa")
      local b = fake_client(5, "/tree/bbb")
      vim._clients = { a, b }
      jdt_uri.load(vim.api.nvim_create_buf(), URI)()
      t.truthy(b.requests[1] ~= nil, "request went to the owning client")
      t.truthy(a.requests[1] == nil, "the other client was not disturbed")
      jdt_uri.load(vim.api.nvim_create_buf(), PLAIN_URI)()
      t.truthy(a.requests[1] ~= nil, "a URI without ?= falls back to the first client")
    end)
  end)

  t.it("retry stops at ten empty attempts and warns once", function()
    with_fake_vim(function(vim)
      jdt_uri._retry_interval_ms = 5
      jdt_uri._project_name_resolver = function()
        return "proj-b"
      end
      local client = fake_client(6, "/tree/project")
      vim._clients = { client }
      local b = vim.api.nvim_create_buf()
      local load = jdt_uri.load(b, URI)
      local notes = {}
      local real_debug, real_warn = require("aosp-nav.log").debug, require("aosp-nav.log").warn
      local log = require("aosp-nav.log")
      log.set_sink(function(line)
        notes[#notes + 1] = line
      end)
      log.debug, log.warn = function() end, real_warn
      jdt_uri.retry(b, load)
      drain_timers(vim, 12)
      log.set_sink(nil)
      log.debug, log.warn = real_debug, real_warn
      t.eq(#client.requests, 10, "ten retries, then stop")
      local warns = 0
      for _, line in ipairs(notes) do
        if line:find("still empty after 10 retries", 1, true) then
          warns = warns + 1
        end
      end
      t.eq(warns, 1, "one warning per exhausted buffer")
    end)
  end)
end)

t.describe("jdt_uri: open_classfile wrapper", function()
  t.it("installs once, routes ?= URIs and returns others upstream", function()
    with_fake_vim(function(vim)
      jdt_uri._project_name_resolver = function()
        return "proj-b"
      end
      vim._clients = { fake_client(7, "/tree/project", { "class Foo {\n}" }) }
      local calls = {}
      package.loaded["jdtls"] = {
        open_classfile = function(_, fname)
          calls[#calls + 1] = fname
          return "upstream"
        end,
      }
      local orig = package.loaded["jdtls"].open_classfile
      jdt_uri.install_handlers()
      local wrapped = package.loaded["jdtls"].open_classfile
      t.truthy(wrapped ~= orig, "upstream function was wrapped")
      t.truthy(jdt_uri._wrapped[orig] and jdt_uri._wrapped[wrapped], "identity gate recorded")
      t.raw_eq(wrapped(vim.api.nvim_create_buf(), URI), nil, "?= URI is intercepted")
      t.eq(#calls, 0, "upstream not called for a project URI")
      t.raw_eq(wrapped(vim.api.nvim_create_buf(), PLAIN_URI), "upstream", "plain URI forwarded")
      t.eq(#calls, 1)
      jdt_uri.install_handlers()
      t.raw_eq(package.loaded["jdtls"].open_classfile, wrapped, "second install is a no-op")
    end)
  end)

  t.it("falls back to a BufReadCmd handler when nvim-jdtls is absent", function()
    with_fake_vim(function(vim)
      package.loaded["jdtls"] = nil
      jdt_uri.install_handlers()
      t.eq(#vim._autocmds, 1, "one standalone jdt:// handler installed")
      t.raw_eq(vim._autocmds[1].pattern, "jdt://*")
      t.raw_eq(vim._autocmds[1].event, "BufReadCmd")
    end)
  end)
end)
