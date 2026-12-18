-- java/checkout.lua: resolve the AOSP CHECKOUT anchor for a canonical
-- document path, without any workspace lifting.
--
-- `android_root` (canonicalized at setup time) is authoritative. When it is
-- absent, android_root.resolve_root() returns a COARSE ancestor in the common
-- ".repo lives above several independent checkouts" layout: the document may
-- sit under a vendor directory that is a sibling of the built checkout, so
-- the ancestor chain alone cannot name the tree that owns the build outputs.
-- android_root.built_subtrees() enumerates built checkouts below that coarse
-- root (bounded 3 levels, never follows symlinks); exactly one candidate is
-- the anchor, several are disambiguated by cwd and reported once.
--
-- Pure: every stat comes from the injected `io` table. Positive answers are
-- memoized per coarse root (the expensive part is the subtree walk); negative
-- answers are never memoized because a checkout can be synced/built later.

local pathutil = require("aosp-nav.util.path")
local ar = require("aosp-nav.android_root")

local M = {}

-- coarse root -> resolved checkout (positive only)
local anchor_memo = {}
-- coarse roots already warned about (one warning per ambiguous root)
local warned = {}

---Forget all memoized anchors and warnings (test hook).
function M._reset_memo()
  for k in pairs(anchor_memo) do
    anchor_memo[k] = nil
  end
  for k in pairs(warned) do
    warned[k] = nil
  end
end

---Test/diagnostic hook: the memo keyed by coarse root.
function M._memo()
  return anchor_memo
end

---Warn through an injected callback, or through the plugin logger. Warnings
---are best-effort: a missing log module (plain-Lua tests) is not an error.
---@param msg string
---@param ... table|nil injectable context holders
local function warn(msg, ...)
  local fn = nil
  for i = 1, select("#", ...) do
    local holder = select(i, ...)
    if type(holder) == "table" and type(holder.warn) == "function" then
      fn = holder.warn
      break
    end
    if type(holder) == "function" then
      fn = holder
      break
    end
  end
  if fn ~= nil then
    pcall(fn, msg)
    return
  end
  pcall(function()
    local ok, log = pcall(require, "aosp-nav.log")
    if ok and type(log.warn) == "function" then
      log.warn(msg)
    end
  end)
end

---Pick one built subtree. `cwd` is only a tie-breaker (never a source of a
---new root); sorted order from built_subtrees keeps the choice deterministic.
---@param candidates table built checkout directories
---@param cwd string|nil workspace folder
---@param coarse string coarse root (memo/warning key)
---@param io_ table injected io (may carry warn)
---@param ctx table|nil optional { warn = fn }
---@return string|nil
local function choose(candidates, cwd, coarse, io_, ctx, hint)
  if #candidates == 0 then
    return nil
  end
  -- A configured fragment (e.g. "google/aosp") NAMES the checkout to use:
  -- match the candidates' tails on path-segment boundaries. This is the
  -- portable alternative to an absolute android_root — no machine-specific
  -- prefix, no ambiguity warning, no arbitrary sorted-first choice.
  local hinted = {}
  if hint ~= nil and hint ~= "" then
    local suffix = "/" .. pathutil.normalize(hint)
    for _, cand in ipairs(candidates) do
      local p = pathutil.normalize(cand)
      if p:sub(-#suffix) == suffix then
        hinted[#hinted + 1] = p
      end
    end
  end
  local pool = #hinted > 0 and hinted or candidates
  if #pool == 1 then
    return pool[1]
  end
  local chosen = nil
  if type(cwd) == "string" and cwd ~= "" then
    for _, cand in ipairs(pool) do
      if pathutil.is_within(cand, pathutil.normalize(cwd)) then
        chosen = cand
        break
      end
    end
  end
  chosen = chosen or pool[1]
  -- Only an UNNAMED ambiguity needs a warning; a fragment that matched
  -- several checkouts is disambiguated above, silently and deterministically.
  if #hinted == 0 and not warned[coarse] then
    warned[coarse] = true
    warn(
      "[aosp-nav] multiple parallel checkouts under "
        .. coarse
        .. "; using "
        .. tostring(chosen)
        .. ' — set android_root to a fragment such as "google/aosp"',
      io_,
      ctx
    )
  end
  return pathutil.normalize(chosen)
end

---Resolve a configured `android_root`. An ABSOLUTE path stays authoritative;
---a relative FRAGMENT such as "google/aosp" is matched against the document,
---cwd and the built-subtree candidates so the config needs no machine-specific
---prefix (format 1 of the user's request: pin the anchor by its name, not by
---an absolute path).
---@return string|nil absolute checkout
local function configured_root(hint, doc_real, cwd, coarse, io_, candidates)
  local abs = pathutil.normalize(hint)
  if pathutil.is_absolute(abs) then
    return abs
  end
  local seeds = { doc_real, cwd, coarse }
  for _, cand in ipairs(candidates or {}) do
    seeds[#seeds + 1] = cand
  end
  return pathutil.match_fragment(abs, seeds, io_)
end

---Resolve the checkout anchor for `doc_real` (canonical document path).
---
---@param doc_real string|nil canonical absolute document path
---@param cwd string|nil workspace folder (tie-breaker only)
---@param cfg table|nil merged config (cfg.android_root wins)
---@param io_ table { is_dir, is_file, list_dir, is_symlink, warn? }
---@param ctx table|nil optional { warn = fn }
---@return string|nil canonical checkout, nil when no checkout can be named
function M.resolve_anchor(doc_real, cwd, cfg, io_, ctx)
  cfg = cfg or {}
  io_ = io_ or {}
  local hint = type(cfg.android_root) == "string" and cfg.android_root or ""
  local hint_is_fragment = hint ~= "" and not pathutil.is_absolute(pathutil.normalize(hint))
  -- 1. An absolute explicit configuration is authoritative (setup canonicalized it).
  if hint ~= "" and not hint_is_fragment then
    return pathutil.normalize(hint)
  end
  if type(doc_real) ~= "string" or doc_real == "" then
    return nil
  end

  -- 2. The ordinary root walk: a BUILT root is already the checkout.
  local is_dir = io_.is_dir or function()
    return false
  end
  local is_file = io_.is_file or function()
    return false
  end
  local ok, r = pcall(ar.resolve_root, doc_real, cwd, is_dir, is_file)
  if not ok or type(r) ~= "string" or r == "" then
    return nil
  end
  local coarse = pathutil.normalize(r)
  if ar.is_built(coarse, is_dir, is_file) then
    anchor_memo[coarse] = coarse
    return coarse
  end

  -- 3. A coarse ancestor: the configured fragment can name the checkout
  --    directly (including when it is the coarse root's own built subtree),
  --    so try it BEFORE the memo and the bounded subtree walk.
  if hint_is_fragment then
    local named = configured_root(hint, doc_real, cwd, coarse, io_, nil)
    if named ~= nil then
      -- A fragment that resolves from the document/cwd chain is unambiguous.
      return named
    end
  end
  local hit = anchor_memo[coarse]
  if hit ~= nil and not hint_is_fragment then
    return hit
  end
  local candidates = ar.built_subtrees(coarse, io_, 3)
  local checkout = choose(candidates, cwd, coarse, io_, ctx, hint_is_fragment and hint or nil)
  if checkout ~= nil then
    anchor_memo[coarse] = checkout -- positives only; negatives must retry
  end
  return checkout
end

return M
