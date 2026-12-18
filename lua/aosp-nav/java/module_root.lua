-- java/module_root.lua: the jdt.ls root for a document, as a PURE function
-- of (path, injected io, resolved config).
--
-- Direction of travel: the default root is the NEAREST `.git` project
-- directory of the document's canonical (realpath) path. It is never lifted
-- to a common ancestor. The upward `.git` walk carries an explicit boundary
-- so a stray marker above the checkout cannot claim the document; outside
-- that boundary only an explicitly configured aggregate module changes the
-- answer; if the document is owned through a checkout symlink but has no
-- marker of its own, the link target (the vendor tree root) is the fallback
-- instead of a silent nil.
--
-- Two defaults from the original requirement are honoured here:
--   1. opened FROM the AOSP checkout top (cwd == checkout) -> the checkout
--      itself is the root ("root window");
--   2. opened from anywhere else / from the history picker -> the module's
--      nearest `.git` directory.
-- `scope = "tree"` turns (1) into an unconditional rule for in-checkout
-- documents. A cwd at the checkout top never claims an OUT-OF-TREE
-- canonical URI: jdt.ls only indexes documents covered by its workspace
-- folder, so an aliased vendor file keeps its own `.git`/aggregate root.
--
-- This module is the successor to the "lifted workspace" chain in
-- java/workspace_root.lua. In this batch it is pure infrastructure: no
-- existing caller is wired to it yet, and the old chain stays untouched.
-- All filesystem access goes through `ctx.io` (`fs.io()` in production,
-- fakes in tests), so the whole suite runs under plain Lua.

local pathutil = require("aosp-nav.util.path")
local scope = require("aosp-nav.scope")

local M = {}

---Shortest absolute path containing both `a` and `b`. Private copy of the
---implementation in java/workspace_root.lua:42 (kept local so this module
---never depends on the lift chain it is meant to replace).
---@param a string
---@param b string
---@return string
local function common_ancestor(a, b)
  a = pathutil.normalize(a)
  b = pathutil.normalize(b)
  local pa, pb = {}, {}
  for seg in a:gmatch("[^/]+") do
    pa[#pa + 1] = seg
  end
  for seg in b:gmatch("[^/]+") do
    pb[#pb + 1] = seg
  end
  local n = 0
  while n < #pa and n < #pb and pa[n + 1] == pb[n + 1] do
    n = n + 1
  end
  if n == 0 then
    return "/"
  end
  return "/" .. table.concat(pa, "/", 1, n)
end

---Upper bound for the `.git` walk. A document inside the checkout is bounded
---by the checkout itself (inclusive); one reached through a symlink outside
---it is bounded by the shortest common ancestor, so the walk can never climb
---above the shared parent. `nil` means "no checkout anchor is known" — the
---scope.git_root walk then stops at "/" on its own.
---@param checkout string|nil canonical checkout root
---@param real string canonical document path
---@return string|nil
function M.boundary(checkout, real)
  if type(checkout) ~= "string" or checkout == "" then
    return nil
  end
  local root = pathutil.normalize(checkout)
  local p = pathutil.normalize(real)
  if pathutil.is_within(root, p) then
    return root
  end
  return common_ancestor(root, p)
end

---The longest (most specific) aggregate entry `abs` that contains the
---document. A module inside an aggregate can be a symlink whose realpath
---ESCAPES the aggregate; the opened (lexical) path is then the only proof of
---ownership. Either coordinate is accepted, but only for aggregate entries —
---the ordinary checkout/`.git` rules stay canonical-path based.
---Entries do not have to be pre-sorted; ties keep the caller's order.
---@param aggregates table|nil list of { abs = string, checkout = string|nil }
---@param real string canonical document path
---@param seed string|nil lexical buffer path (may be an aggregate alias)
---@return string|nil
local function aggregate_match(aggregates, real, seed, forms)
  local best, best_len = nil, -1
  local real_norm = pathutil.normalize(real)
  local seed_norm = type(seed) == "string" and seed ~= "" and pathutil.normalize(seed) or nil
  for _, agg in ipairs(aggregates or {}) do
    local abs = type(agg) == "string" and agg or (type(agg) == "table" and agg.abs or nil)
    local matched = type(abs) == "string"
      and abs ~= ""
      and pathutil.is_within(pathutil.normalize(abs), real_norm)
    if not matched and seed_norm ~= nil then
      matched = pathutil.is_within(pathutil.normalize(abs), seed_norm)
    end
    if not matched then
      for _, form in ipairs(forms or {}) do
        if pathutil.is_within(pathutil.normalize(abs), form) then
          matched = true
          break
        end
      end
    end
    if matched and #abs > best_len then
      best, best_len = pathutil.normalize(abs), #abs
    end
  end
  return best
end

---Alternative lexical forms of `seed` that lie inside an aggregate. An
---aggregate's own subdirectory can be a symlink whose realpath escapes it;
---an ANCESTOR of the opened path still canonically names the aggregate. Map
---that ancestor onto the aggregate and keep the path tail, so a file opened
---either through the aggregate itself or through a checkout alias remains
---expressible inside the aggregate. Pure: all stats go through `io_`.
---@param seed string|nil opened buffer path
---@param aggregates table|nil normalized aggregate entries
---@param io_ table|nil injected { realpath = fn }
---@return string[] normalized alternative paths (may be empty)
function M.aggregate_seed_forms(seed, aggregates, io_)
  if type(seed) ~= "string" or seed == "" or aggregates == nil then
    return {}
  end
  local canon = io_ and io_.realpath or nil
  if type(canon) ~= "function" then
    return {}
  end
  local seed_norm = pathutil.normalize(seed)
  local seen, out = {}, {}
  local dir = seed_norm
  while dir ~= "/" and dir ~= "." do
    local ok, canonical = pcall(canon, dir)
    if ok and type(canonical) == "string" and canonical ~= "" then
      canonical = pathutil.normalize(canonical)
      for _, agg in ipairs(aggregates) do
        local abs = type(agg) == "string" and agg or (type(agg) == "table" and agg.abs or nil)
        if
          type(abs) == "string"
          and abs ~= ""
          and pathutil.is_within(pathutil.normalize(abs), canonical)
        then
          local form = pathutil.normalize(canonical .. seed_norm:sub(#dir + 1))
          if not seen[form] then
            seen[form] = true
            out[#out + 1] = form
          end
        end
      end
    end
    local up = pathutil.parent(dir)
    if up == nil or up == dir then
      break
    end
    dir = up
  end
  return out
end

---The most specific checkout-owned link target containing `real`. Anchors are
---the canonical targets of shallow symlinks below the checkout: for an
---externally linked tree with no `.git` marker they give a stable module root
---without lifting the workspace to a shared ancestor. An anchor that also
---contains the checkout would be exactly such a lift, so it is rejected.
---@param anchors table|nil list of canonical directories owned by the checkout
---@param real string canonical document path
---@param checkout string|nil canonical checkout (when known)
---@return string|nil
local function anchor_match(anchors, real, checkout)
  local best, best_len = nil, -1
  for _, raw in ipairs(anchors or {}) do
    local abs = type(raw) == "string" and raw ~= "" and pathutil.normalize(raw) or nil
    if
      abs ~= nil
      and #abs > best_len
      and pathutil.is_within(abs, real)
      and not (checkout ~= nil and pathutil.is_within(abs, checkout))
    then
      best, best_len = abs, #abs
    end
  end
  return best
end

---Call an injected io function defensively: a failing fake/real stat must not
---turn a root_dir hook into an error.
---@param fn function|nil
---@param ... any
---@return any
local function safe_call(fn, ...)
  if type(fn) ~= "function" then
    return nil
  end
  local ok, out = pcall(fn, ...)
  if not ok then
    return nil
  end
  return out
end

---The jdt.ls root_dir for one document path, or nil when the document cannot
---be resolved (special URI, non-file buffer, missing file). The caller then
---falls back to `M.reuse_root(clients)`.
---
---ctx = {
---   cfg        = table,   -- merged config (cfg.scope, ...)
---   checkout   = string,  -- canonical AOSP checkout anchor (or nil)
---   aggregates = table,   -- normalized aggregate_modules entries
---   seed       = string,  -- lexical buffer path (escaping-link evidence)
---   anchors    = table,   -- canonical targets of checkout-owned symlinks
---   io         = { realpath, is_dir, is_file },
---   buftype    = string,  -- optional; a non-empty buftype is not a file
---   cwd        = string,  -- optional; root-window signal (see file header)
--- }
---@param path string|nil document path / buffer name
---@param ctx table|nil
---@return string|nil
function M.module_root_for(path, ctx)
  if type(path) ~= "string" or path == "" or path:match("^[a-z]+://") then
    return nil
  end
  ctx = ctx or {}
  if ctx.buftype ~= nil and ctx.buftype ~= "" then
    return nil
  end
  local io_ = ctx.io or {}
  local cfg = ctx.cfg or {}
  local real = safe_call(io_.realpath, path)
  if type(real) ~= "string" or real == "" then
    return nil
  end
  real = pathutil.normalize(real)
  if not pathutil.is_absolute(real) then
    return nil
  end
  -- A missing canonical path (kls scratch file, deleted buffer, ...) is not
  -- a project: hand the decision to reuse_root instead of inventing a root.
  if type(io_.is_dir) == "function" or type(io_.is_file) == "function" then
    local exists = safe_call(io_.is_dir, real) == true or safe_call(io_.is_file, real) == true
    if not exists then
      return nil
    end
  end

  -- 1. An explicit aggregate directory wins, most specific first. The
  --    lexical path is accepted too: a module linked out of the aggregate
  --    has a realpath outside it even though the user opened it inside.
  local seed = type(ctx.seed) == "string" and ctx.seed ~= "" and ctx.seed or path
  local agg = aggregate_match(ctx.aggregates, real, seed)
  if agg == nil then
    -- Only pay for ancestor canonicalization when the cheap coordinates did
    -- not claim the document. `aggregate_forms` maps a canonicalized file
    -- back through an escaping link (the buffer-name case).
    local forms = M.aggregate_seed_forms(seed, ctx.aggregates, io_)
    for _, form in ipairs(ctx.aggregate_forms or {}) do
      forms[#forms + 1] = form
    end
    agg = aggregate_match(ctx.aggregates, real, seed, forms)
  end
  if agg ~= nil then
    return agg
  end

  local checkout = type(ctx.checkout) == "string"
      and ctx.checkout ~= ""
      and pathutil.normalize(ctx.checkout)
    or nil
  local in_checkout = checkout ~= nil and pathutil.is_within(checkout, real)

  -- 2. Root window: opening FROM the checkout top makes the whole tree the
  --    window. This is a DEFAULT, not an opt-in escape hatch. Canonicalize cwd
  --    so a cwd reached through a symlink alias still matches the checkout.
  --    Only an in-checkout document can be claimed: an out-of-tree canonical
  --    URI has to stay under its own root or jdt.ls files it in the default
  --    invisible project and gd returns nothing.
  local cwd = nil
  if type(ctx.cwd) == "string" and ctx.cwd ~= "" then
    local canonical_cwd = safe_call(io_.realpath, ctx.cwd)
    if type(canonical_cwd) == "string" and canonical_cwd ~= "" then
      cwd = pathutil.normalize(canonical_cwd)
    end
  end
  if in_checkout and cwd ~= nil and cwd == checkout then
    return checkout
  end

  -- 3. `scope = "tree"` forces the same answer regardless of cwd.
  if cfg.scope == "tree" and in_checkout then
    return checkout
  end

  -- 4. Nearest `.git` project, bounded so it never escapes the checkout's
  --    shared parent.
  local stop = M.boundary(checkout, real)
  local gr = scope.git_root(real, stop, io_)
  if gr ~= nil and (stop == nil or pathutil.is_within(stop, gr)) then
    return pathutil.normalize(gr)
  end

  -- 5. No marker inside the checkout: the checkout itself is the root.
  if in_checkout then
    return checkout
  end

  -- 6. Out of tree, no marker and no aggregate: fall back to the most
  --    specific ownership anchor rather than degrading to nil (which made
  --    root_dir reuse an unrelated client root). A `.git` project or an
  --    aggregate always wins because those steps run first.
  local anchor = anchor_match(ctx.anchors, real, checkout)
  if anchor ~= nil then
    return anchor
  end
  return nil
end

---Legacy `root.lua::reuse_root` semantics, kept pure by taking the client
---list from the caller: prefer a client attached to the alternate buffer
---(`bufnr("#")` in production), otherwise the last client. The stored
---`config.root_dir` is returned VERBATIM — no normalize, no canonicalize —
---because jdt.ls must see exactly the string it was started with.
---
---`clients` may be a plain client list or `{ clients = {...}, prev_buf = n }`;
---`opts.prev_buf` is also accepted. A client looks like
---`{ attached_buffers = { [bufnr] = true }, config = { root_dir = "..." } }`.
---@param clients table|nil
---@param opts table|nil optional { prev_buf = number }
---@return string|nil
function M.reuse_root(clients, opts)
  local list, prev_buf = clients, nil
  if type(clients) == "table" and type(clients.clients) == "table" then
    list = clients.clients
    prev_buf = clients.prev_buf
  end
  if prev_buf == nil and type(opts) == "table" then
    prev_buf = opts.prev_buf
  end
  if type(list) ~= "table" then
    return nil
  end
  local function root_of(client)
    if type(client) ~= "table" or type(client.config) ~= "table" then
      return nil
    end
    local dir = client.config.root_dir
    return type(dir) == "string" and dir ~= "" and dir or nil
  end
  if prev_buf ~= nil then
    for i = 1, #list do
      local c = list[i]
      if
        type(c) == "table"
        and type(c.attached_buffers) == "table"
        and c.attached_buffers[prev_buf]
      then
        local root = root_of(c)
        if root ~= nil then
          return root
        end
      end
    end
  end
  for i = #list, 1, -1 do
    local root = root_of(list[i])
    if root ~= nil then
      return root
    end
  end
  return nil
end

return M
