-- java/fallback_jars.lua: cross-project Soong jar fallback.
--
-- The fallback directory is produced by scripts/collect_aosp_jars.py and
-- mirrors the Soong intermediates layout WITHOUT the leading "out/":
--   <fallback_dir>/soong/.intermediates/<module>/<variant>/<tag>/<jar>
--   <fallback_dir>/manifest.json
--
-- That layout is accepted verbatim by core/scanner.lua scan_base(), so no
-- second filtering/bucketing engine is needed. A manifest.json digest is the
-- process- and cross-process invalidation key: a legacy directory with jars
-- but no manifest is deliberately ignored.

local pathutil = require("aosp-nav.util.path")
local json = require("aosp-nav.infra.json")
local fs = require("aosp-nav.infra.fs")
local scanner = require("aosp-nav.core.scanner")
local walk = require("aosp-nav.infra.walk")

local M = {}

local sig_cache = {} -- dir -> { mtime, sig, info }
local scan_cache = {} -- dir -> { sig, result } (result may be nil)
local running = false
-- Captured at require time: when `source` is relative (plain-Lua specs with
-- `package.path = "./lua/?.lua"`), it is relative to the cwd at load time,
-- NOT to the editor's cwd later on.
local load_cwd = vim and vim.fn and vim.fn.getcwd and vim.fn.getcwd() or nil

local function io_of(io_)
  if io_ ~= nil then
    return io_
  end
  local ok, got = pcall(fs.io)
  return ok and got or nil
end

local function manifest_path(dir)
  return pathutil.join(dir, "manifest.json")
end

local function read_manifest(dir, io_)
  local text = io_.read_file(manifest_path(dir))
  if type(text) ~= "string" or text == "" then
    return nil
  end
  local ok, v = pcall(json.decode, text)
  if not ok or type(v) ~= "table" then
    return nil
  end
  if type(v.digest) ~= "string" or v.digest == "" then
    return nil
  end
  return v
end

local function mtime_ms(path, io_)
  local st = io_.stat(path)
  if type(st) ~= "table" then
    return nil
  end
  if type(st.mtime_ms) == "number" then
    return st.mtime_ms
  end
  if type(st.mtime) == "table" and type(st.mtime.sec) == "number" then
    return math.floor(st.mtime.sec * 1000 + (st.mtime.nsec or 0) / 1e6)
  end
  return nil
end

---O(1) invalidation signature for one fallback directory. Returns nil when
---there is no manifest (including legacy directories collected by older code).
---@param dir string|nil
---@param io_ table|nil injectable IO for plain-Lua specs
---@return string|nil
function M.signature(dir, io_)
  if type(dir) ~= "string" or dir == "" then
    return nil
  end
  local io__ = io_of(io_)
  if io__ == nil or type(io__.stat) ~= "function" or type(io__.read_file) ~= "function" then
    return nil
  end
  local mtime = mtime_ms(manifest_path(dir), io__)
  if mtime == nil then
    sig_cache[dir] = nil
    return nil
  end
  -- The manifest is ~200 bytes: read it every time rather than trusting mtime
  -- alone (coarse filesystem / test-shim timestamps can collide within a
  -- second, hiding a fresh digest).
  local info = read_manifest(dir, io__)
  if info == nil then
    sig_cache[dir] = nil
    return nil
  end
  local sig = tostring(info.digest) .. "|" .. tostring(info.count or 0) .. "|" .. tostring(mtime)
  sig_cache[dir] = { mtime = mtime, sig = sig, info = info }
  return sig
end

---Manifest fields for diagnostics/health (generated_at, count, digest,
---source_root, source_stamp). Returns nil when fallback is unavailable.
---@param dir string|nil
---@param io_ table|nil
---@return table|nil
function M.source_info(dir, io_)
  if M.signature(dir, io_) == nil then
    return nil
  end
  local cached = sig_cache[dir]
  return cached and cached.info or nil
end

---Scan one fallback directory with master's Soong scanner.
---@param dir string fallback root containing soong/.intermediates and manifest.json
---@param defaults table defaults.lua table
---@param filters table core/filters.FilterEngine instance
---@param opts table|nil { list_jars, should_cancel, on_dirs, sig, io_ }
---@return table|nil { jars, stats } (nil when no target jar survives)
function M.scan(dir, defaults, filters, opts)
  opts = opts or {}
  if type(dir) ~= "string" or dir == "" then
    return nil
  end
  -- Production walks are cached by manifest signature; injected list_jars
  -- (specs) run independently unless an explicit sig is supplied.
  local sig = opts.sig or (opts.list_jars == nil and M.signature(dir, opts.io_) or nil)
  if sig ~= nil then
    local cached = scan_cache[dir]
    if cached ~= nil and cached.sig == sig then
      return cached.result
    end
  end
  local base = pathutil.join(dir, "soong/.intermediates")
  local list_jars = opts.list_jars
    or function(b)
      return walk.scan_jars(b, {
        should_cancel = opts.should_cancel,
        on_dirs = opts.on_dirs,
      })
    end
  local ok, paths = pcall(list_jars, base)
  if not ok or type(paths) ~= "table" or #paths == 0 then
    return nil
  end
  local scanned = scanner.scan_base(base, paths, defaults, filters)
  local result = nil
  if scanned ~= nil and type(scanned.jars) == "table" and #scanned.jars > 0 then
    result = scanned
  end
  if sig ~= nil then
    scan_cache[dir] = { sig = sig, result = result }
  end
  return result
end

---Forget cached signatures and scan results (all dirs when dir is nil).
function M.invalidate(dir)
  if dir == nil then
    sig_cache = {}
    scan_cache = {}
  else
    sig_cache[dir] = nil
    scan_cache[dir] = nil
  end
end

local function script_path()
  local info = debug.getinfo(1, "S")
  local source = (info.source or ""):gsub("^@", "")
  local dir = source:match("^(.*)/[^/]+$")
  if dir == nil then
    return nil
  end
  local candidate = pathutil.join(dir, "..", "..", "..", "scripts", "collect_aosp_jars.py")
  if candidate:sub(1, 1) ~= "/" and load_cwd then
    candidate = pathutil.join(load_cwd, candidate)
  end
  if fs.realpath then
    local ok, real = pcall(fs.realpath, candidate)
    if ok and type(real) == "string" and real ~= "" then
      return real
    end
  end
  return candidate
end

---Run scripts/collect_aosp_jars.py asynchronously. On success the script has
---atomically swapped the destination and written a fresh manifest, so on_done
---is called to invalidate signatures and cached sessions.
---@param aosp_root string
---@param dest string
---@param on_done function|nil called as on_done(ok, message)
---@return boolean started
function M.collect(aosp_root, dest, on_done)
  if running then
    if on_done then
      on_done(false, "jar collection already running")
    end
    return false
  end
  if type(aosp_root) ~= "string" or aosp_root == "" then
    if on_done then
      on_done(false, "no AOSP root to collect from")
    end
    return false
  end
  if type(dest) ~= "string" or dest == "" then
    if on_done then
      on_done(false, "no fallback directory configured")
    end
    return false
  end
  if vim == nil or type(vim.system) ~= "function" then
    if on_done then
      on_done(false, "vim.system is required to collect jars")
    end
    return false
  end
  local script = script_path()
  if script == nil or not fs.is_file(script) then
    if on_done then
      on_done(false, "collect script not found: " .. tostring(script))
    end
    return false
  end

  running = true
  local ok, err = pcall(
    vim.system,
    { "python3", script, aosp_root, dest },
    { text = true },
    function(result)
      running = false
      M.invalidate(dest)
      local code = result and result.code or -1
      if code ~= 0 then
        local stderr = (result and result.stderr) or ""
        local lines = vim.split and vim.split(stderr, "\n", { plain = true }) or { stderr }
        local tail = {}
        for i = math.max(1, #lines - 4), #lines do
          if lines[i] and lines[i] ~= "" then
            tail[#tail + 1] = lines[i]
          end
        end
        if on_done then
          on_done(
            false,
            "collect failed (exit " .. tostring(code) .. "): " .. table.concat(tail, " ")
          )
        end
        return
      end
      local out_lines = vim.split
          and vim.split((result and result.stdout) or "", "\n", { plain = true })
        or {}
      local summary = {}
      for i = math.max(1, #out_lines - 5), #out_lines do
        if out_lines[i] and out_lines[i] ~= "" then
          summary[#summary + 1] = out_lines[i]
        end
      end
      if on_done then
        on_done(true, table.concat(summary, " "))
      end
    end
  )
  if not ok then
    running = false
    if on_done then
      on_done(false, "collect failed to start: " .. tostring(err))
    end
    return false
  end
  return true
end

M._is_running = function()
  return running
end

M._reset = function()
  running = false
  sig_cache = {}
  scan_cache = {}
end

return M
