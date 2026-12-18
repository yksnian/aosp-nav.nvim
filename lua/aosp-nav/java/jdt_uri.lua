-- java/jdt_uri.lua: jdt:// decompiled buffers (placeholder / fill / empty
-- retry / install). Ported from the mature implementation of the earlier
-- layout; adapted here to the per-project (checkout, module_root) naming.
--
-- Public entry points: M.install_handlers() (called by jdtls_opts) and
-- M.begin / M.load / M.retry (mutually cooperating, also exposed to tests).
-- _retry_interval_ms / _reset_for_test are test hooks.

local M = {}

local log = require("aosp-nav.log")
local pathutil = require("aosp-nav.util.path")
local hash = require("aosp-nav.infra.hash")

-- Lines present before the async classFileContents result arrives. The jump
-- UI (snacks' LSP picker) sets the cursor from the LSP range immediately
-- after bufload; method-level declarations reach well past the old 200-line
-- placeholder, so 10000 keeps that synchronous set_cursor in range. Filling
-- replaces the whole buffer, so the placeholder is invisible in practice.
local JDT_PLACEHOLDER_LINES = 10000

M._retry_interval_ms = 3000

-- Reverse lookup of the `?=<project>` URI segment. init.lua installs its
-- wrapped project_name here so the name matches LazyVim's -data naming;
-- before setup this pure fallback reproduces the default algorithm from
-- (checkout, client root).
---@type function|nil
M._project_name_resolver = nil

local function project_name_of(root)
  if type(M._project_name_resolver) == "function" then
    local ok, name = pcall(M._project_name_resolver, root)
    if ok and type(name) == "string" and name ~= "" then
      return name
    end
  end
  if type(root) ~= "string" or root == "" then
    return nil
  end
  local ok, nav = pcall(require, "aosp-nav")
  if ok and type(nav._project_name_of) == "function" then
    local resolved, name = pcall(nav._project_name_of, root)
    if resolved and type(name) == "string" and name ~= "" then
      return name
    end
  end
  -- Last resort for plain (non-AOSP) clients: the basename LazyVim itself
  -- would use, without a checkout hash.
  return pathutil.basename(pathutil.normalize(root))
end

local function uri_decode(s)
  if type(vim.uri_decode) == "function" then
    local ok, out = pcall(vim.uri_decode, s)
    if ok and type(out) == "string" then
      return out
    end
  end
  return (s:gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

local function client_root(c)
  if type(c.config) == "table" and type(c.config.root_dir) == "string" then
    return c.config.root_dir
  end
  return c.root_dir
end

---Fill one jdt:// buffer with decompiled contents through the owning client.
---@param buf integer
---@param fname string jdt:// URI
---@param client table|nil omit to resolve from the URI's ?=<project> segment
---@return function|nil load function for retries (nil when no client exists)
function M.load(buf, fname, client)
  if not vim.api.nvim_buf_is_valid(buf) then
    return nil
  end
  if not client then
    local q = fname:match("%?=(.+)$") or ""
    local proj = uri_decode(q:match("^(.-)/") or q)
    local clients = vim.lsp.get_clients({ name = "jdtls" }) or {}
    if proj ~= "" then
      for _, c in ipairs(clients) do
        if project_name_of(client_root(c)) == proj then
          client = c
          break
        end
      end
    end
    -- URIs without a project segment (jar-internal references) and URIs whose
    -- owning client is not up yet fall back to the first client: jdt.ls
    -- resolves those by jar path.
    client = client or clients[1]
  end
  if not client then
    return nil
  end
  vim.lsp.buf_attach_client(buf, client.id)

  local function load()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    local function handler(err, result)
      if err or not vim.api.nvim_buf_is_valid(buf) then
        return
      end
      -- Empty content is NOT a completed fill: jdt.ls returns "" while a new
      -- workspace is still importing. Writing it would replace the
      -- placeholder with one empty line and mark filled, so retries would
      -- never run and the cursor would go out of range again.
      if result == "" then
        return
      end
      vim.bo[buf].modifiable = true
      vim.api.nvim_buf_set_lines(
        buf,
        0,
        -1,
        false,
        vim.split(result:gsub("\r\n", "\n"), "\n", { plain = true })
      )
      vim.bo[buf].modifiable = false
      vim.b[buf].aosp_nav_jdt_filled = true
    end
    -- classFileContents is not a standard capability; a fake/partial client
    -- may throw synchronously instead of calling the handler.
    local ok, err =
      pcall(client.request, client, "java/classFileContents", { uri = fname }, handler, buf)
    if not ok then
      log.debug("jdt:// classFileContents request failed synchronously: " .. tostring(err))
    end
  end
  return load
end

---Prepare one buffer (placeholder + options) and return its load function.
---@return function|nil
function M.begin(buf, fname)
  if vim.api.nvim_buf_line_count(buf) <= 1 then
    local ph = {}
    for _ = 1, JDT_PLACEHOLDER_LINES do
      ph[#ph + 1] = ""
    end
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, ph)
  end
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].swapfile = false
  -- The URI has a query segment, so filetype detection by name cannot match
  -- *.java; set it explicitly for syntax and the java LSP chain.
  vim.bo[buf].filetype = "java"
  return M.load(buf, fname)
end

-- Retry bookkeeping: warn once per buffer when all attempts are exhausted.
M._warned = {}

---Retry an empty fill up to ten times. The completion signal is the filled
---flag, never the line count (the placeholder already owns 10000 lines).
---@param buf integer
---@param load function returned by M.load
function M.retry(buf, load)
  local tries = 0
  local function tick()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    if vim.b[buf].aosp_nav_jdt_filled then
      return
    end
    tries = tries + 1
    if tries > 10 then
      if not M._warned[buf] then
        M._warned[buf] = true
        log.warn(
          "jdt:// content still empty after 10 retries (jdtls import may be unusually slow); check :Aosp for indexing status"
        )
      end
      return
    end
    load()
    vim.defer_fn(tick, M._retry_interval_ms)
  end
  vim.defer_fn(tick, M._retry_interval_ms)
end

-- Wrapped upstream functions, keyed by identity (functions cannot carry
-- fields in Lua). See the idempotence gate in install_handlers.
M._wrapped = {}

---Test hook: clear the wrapper table, installation flag and warnings.
function M._reset_for_test()
  M._wrapped = {}
  M._installed = false
  M._warned = {}
  M._project_name_resolver = nil
end

---Install the jdt:// loader once per process. Wrapping nvim-jdtls'
---open_classfile leaves its autocmds intact; only URIs carrying a
---`?=<project>` segment are intercepted, everything else goes upstream.
---@param project_name_resolver function|nil optional wrapped project_name
function M.install_handlers(project_name_resolver)
  if type(project_name_resolver) == "function" then
    M._project_name_resolver = project_name_resolver
  end
  if M._installed then
    return
  end
  M._installed = true

  local ok, upstream = pcall(require, "jdtls")
  if not ok or type(upstream.open_classfile) ~= "function" then
    -- nvim-jdtls absent: install a standalone BufReadCmd so jdt:// still
    -- works (a fallback, not the normal path).
    vim.api.nvim_create_autocmd("BufReadCmd", {
      group = vim.api.nvim_create_augroup("aosp_nav_jdt_uri_load", { clear = true }),
      pattern = "jdt://*",
      callback = function(args)
        local load = M.begin(args.buf, args.match)
        if load then
          load()
          M.retry(args.buf, load)
        end
      end,
    })
    log.debug("nvim-jdtls open_classfile not found; installed a standalone jdt:// handler")
    return
  end

  local orig = upstream.open_classfile
  if M._wrapped[orig] then
    return
  end
  local function wrapped(buf, fname)
    if type(fname) == "string" and fname:match("^jdt://") and fname:find("?=", 1, true) then
      local load = M.begin(buf, fname)
      if load then
        load()
        M.retry(buf, load)
        return
      end
      -- No client yet: fall back to upstream instead of swallowing the URI.
    end
    return orig(buf, fname)
  end
  M._wrapped[orig] = true
  M._wrapped[wrapped] = true -- next install sees wrapped itself as orig
  upstream.open_classfile = wrapped
  log.debug("wrapped nvim-jdtls open_classfile for project-aware jdt:// loading")
end

-- Test/diagnostic hook: expose the placeholder size and the derived name.
M._placeholder_lines = JDT_PLACEHOLDER_LINES

function M._default_project_name(checkout, folder)
  if type(folder) ~= "string" or folder == "" then
    return nil
  end
  local name = pathutil.basename(pathutil.normalize(folder))
  if type(checkout) ~= "string" or checkout == "" then
    return name
  end
  return name
    .. "-"
    .. hash.djb2(pathutil.normalize(checkout) .. "\0" .. pathutil.normalize(folder))
end

return M
