-- java/source_paths.lua: java.project.sourcePaths planning + live sync
-- (port of the collectDesired half of src/jdtls/sourceRoots.ts, adapted:
-- Neovim has no settings layers, so the plan feeds the settings fragment
-- and the running-session sync instead of a workspace write).
--
-- Why source paths: with the invisible project, go-to-definition for types
-- that live in another module lands in the decompiled jdt:// view of the
-- injected jar. Declaring source roots puts the real .java files ahead of
-- the library entries, so the same jump lands in editable sources.
--
-- Coverage is deliberately partial: injecting sourcePaths switches off
-- jdt.ls' per-file source inference, so modules NOT listed lose *source*
-- navigation (jar navigation still works). Never the whole tree.

local pathutil = require("aosp-nav.util.path")
local mi = require("aosp-nav.jar.module_index")
local srp = require("aosp-nav.java.source_roots_plan")
local agg_roots = require("aosp-nav.java.aggregate_roots")
local config_mod = require("aosp-nav.config")

local M = {}

-- source-only (no build index) source-root derivation. See SOURCE_ONLY_PLAN.md:
-- these are measured against a real AOSP tree (4235 java dirs / 1721 BP):
--   * a BP dir named java/src/kotlin IS the source root (fw/base/core/java)
--   * otherwise src/java > src/main/java > src > java > kotlin, first match
--     only — src/java and src/main/java must NOT be combined with src, or
--     jdt.ls treats "java"/"main" as the first package segment.
-- Cap stays well below the 100-sourcePaths autobuild cutoff.
local NO_INDEX_ROOT_LIMIT = 16
local NO_INDEX_SOURCE_DIRS = { "src/java", "src/main/java", "src", "java", "kotlin" }

local function nearest_bp_dir(start, root, io_)
  if not start or not io_.is_file then
    return nil
  end
  local dir = pathutil.normalize(start)
  if io_.is_file(dir) then
    dir = pathutil.parent(dir)
  end
  root = pathutil.normalize(root)
  while dir and dir ~= "" do
    -- The tree root is checked too: a tree carrying its own Android.bp is
    -- itself a valid module boundary.
    if
      io_.is_file(pathutil.join(dir, "Android.bp"))
      or io_.is_file(pathutil.join(dir, "Android.mk"))
    then
      return dir
    end
    if dir == root then
      return nil -- no build file at root: stop, never ascend past the tree
    end
    local up = pathutil.parent(dir)
    if up == nil or up == dir then
      return nil
    end
    dir = up
  end
  return nil
end

---Derive the single source root for one unbuilt module, given a seed (the
---active file or a selected module dir). The build-file walk stops at
---`boundary` (the effective module root), never above it. Returns a path
---relative to `root`, or an absolute path when the module is an externally
---linked tree outside the checkout; nil only when no build file / source dir
---can be found. Never scans the tree.
local function derive_root_from(seed, root, boundary, io_)
  local module = nearest_bp_dir(seed, boundary or root, io_)
  if module == nil then
    return nil
  end
  -- Both forms are accepted by resolve_source_roots; canonical_rel below
  -- re-bases either one against the jdt.ls client root.
  local function entry(p)
    return pathutil.relative(root, p) or p
  end
  local base = pathutil.basename(module)
  if base == "java" or base == "src" or base == "kotlin" then
    return entry(module)
  end
  for _, rel in ipairs(NO_INDEX_SOURCE_DIRS) do
    local p = pathutil.join(module, rel)
    if io_.is_dir(p) then
      return entry(p) -- first match only, see the comment above
    end
  end
  return nil
end

---Derive source roots for an unbuilt tree: the active file's module first,
---then every explicitly selected (or default) module dir. The latter is what
---keeps a root window's promise — on a tree with no build index the default
---`frameworks/base/core/java` + `services/core` still land on sourcePaths, so
---opening a Wifi file can still jump into framework sources. Deduped, capped,
---and all relative to `root` (the caller re-bases them to the client root).
local function derive_no_index_roots(root, file, folder, modules, io_)
  local out, seen = {}, {}
  local function add(p)
    if p and not seen[p] then
      seen[p] = true
      out[#out + 1] = p
    end
  end
  -- A canonical external buffer is outside `root` but inside `folder`, so
  -- the module root is the correct walk boundary for it. Configured modules
  -- stay root-relative as before.
  add(derive_root_from(file or folder, root, folder, io_))
  for _, m in ipairs(modules or {}) do
    add(derive_root_from(pathutil.join(root, m), root, root, io_))
  end
  return out
end

---The edited file's own package root, walked from the file up to the jdt.ls
---client root. The soong index names roots relative to the AOSP checkout; a
---module reached through a symlink that escapes the checkout has a different
---client root, so those index roots resolve in the OTHER tree and are skipped
---as outside. The file's nearest java/src/kotlin directory is still a real
---source root INSIDE the client root. Walking stops at `folder`, so an
---external file can never contribute a root outside its own window.
---@param file string|nil absolute path of the edited file
---@param folder string|nil jdt.ls client root / module root
---@param io_ table injected io (is_dir / is_file)
---@return string|nil absolute source root inside `folder`
local function edited_file_source_root(file, folder, io_)
  if type(file) ~= "string" or file == "" or type(folder) ~= "string" or folder == "" then
    return nil
  end
  local function canonical(p)
    if type(io_.realpath) ~= "function" then
      return nil
    end
    local ok, real = pcall(io_.realpath, p)
    if ok and type(real) == "string" and real ~= "" then
      return pathutil.normalize(real)
    end
    return nil
  end
  local file_forms = { pathutil.normalize(file) }
  local folder_forms = { pathutil.normalize(folder) }
  local real_file, real_folder = canonical(file), canonical(folder)
  if real_file ~= nil and real_file ~= file_forms[1] then
    file_forms[#file_forms + 1] = real_file
  end
  if real_folder ~= nil and real_folder ~= folder_forms[1] then
    folder_forms[#folder_forms + 1] = real_folder
  end
  -- The buffer may keep the symlink alias while jdt.ls uses the escaped
  -- real path (or the other way round); try both coordinate systems. The
  -- canonical client root is the SAME directory, not a widened window.
  for _, base in ipairs(folder_forms) do
    for _, seed in ipairs(file_forms) do
      local dir = seed
      if type(io_.is_file) == "function" and io_.is_file(dir) then
        dir = pathutil.parent(dir)
      end
      while dir ~= "/" and dir ~= "." and pathutil.is_within(base, dir) do
        local name = pathutil.basename(dir)
        if
          (name == "java" or name == "src" or name == "kotlin")
          and (type(io_.is_dir) ~= "function" or io_.is_dir(dir))
        then
          return dir
        end
        if dir == base then
          break
        end
        local up = pathutil.parent(dir)
        if up == nil or up == dir then
          break
        end
        dir = up
      end
    end
  end
  return nil
end

local function contains(list, value)
  for _, v in ipairs(list or {}) do
    if v == value then
      return true
    end
  end
  return false
end

---Whether this client root is an aggregate module directory. Aggregate
---windows already receive every java/kotlin root below the aggregate from
---session.client_source_paths (java_roots_under). Injecting the edited file's
---own root here as well merely duplicates one of those roots and pushes it to
---the FRONT of the settings list, changing jdt.ls source precedence and the
---panel's injected count. Use the same normalization as the runtime path so
---relative fragments, symlink aliases and foreign checkouts behave alike.
---@param cfg table resolved plugin config
---@param root string AOSP checkout
---@param folder string jdt.ls client root
---@param current_file string|nil active file (config fragment seed)
---@param io_ table injected io
---@return boolean
local function folder_is_aggregate(cfg, root, folder, current_file, io_)
  local entries = type(cfg) == "table" and cfg.aggregate_modules or nil
  if type(entries) ~= "table" or #entries == 0 then
    return false
  end
  local ok, normalized = pcall(config_mod.normalize_aggregate_modules, cfg, {
    canon = io_.realpath,
    is_dir = io_.is_dir,
    warn = function() end, -- setup already warned about invalid entries
    seeds = { current_file, folder, root },
  })
  if not ok or type(normalized) ~= "table" then
    return false
  end
  local target = pathutil.normalize(folder)
  for _, entry in ipairs(normalized) do
    if
      pathutil.normalize(entry.abs or "") == target
      and (
        entry.checkout == nil
        or root == nil
        or pathutil.normalize(entry.checkout) == pathutil.normalize(root)
      )
    then
      return true
    end
  end
  return false
end

---Collect the desired source roots for one workspace folder.
---cfg: the resolved plugin config
---root: AOSP root; folder: workspace folder (absolute)
---io_: injected io (fs.io() — is_dir may be sync; the caller drives the
---coroutine for the index load when async)
---Returns {
---   rel_paths = { workspace-relative paths for the settings fragment },
---   abs_paths = { absolute roots for the live sync },
---   missing = { configured entries that do not exist },
---   modules = { effective module dirs } , module_source = label,
---   skipped_outside = n, no_index = bool,
---@param current_file string|nil active AOSP file; only used when there is no
---  build index (source-only mode) to derive a module source root.
--- }
function M.collect_desired(cfg, root, folder, explicit_modules, io_, load_index, log, current_file)
  local paths = {} -- workspace-relative
  local abs_paths = {}
  local missing = {}
  local skipped_outside = 0
  local modules = {}
  local module_source = "none"
  local no_index = false

  local configured = cfg.source_roots or {}

  -- explicit picks win once written (even an empty list = "none");
  -- otherwise auto selection derives the per-folder default set
  if explicit_modules == nil then
    if pathutil.relative(pathutil.normalize(folder), pathutil.normalize(root)) == "" then
      modules = {}
      -- A root window with no build index still needs source-only derivation
      -- from the active file; otherwise an unbuilt tree has zero sourcePaths.
      if load_index() == nil then
        no_index = true
      end
    else
      local index = load_index()
      if index then
        local scoped = mi.scoped_import_exclusions(cfg._guard_exclusions or {}, { folder })
        modules = mi.auto_modules_for_folder(index, root, folder, scoped)
        module_source = "auto"
        if log then
          log(
            string.format(
              "[aosp-nav] sourcePaths: auto-selected %d module(s) for %s",
              #modules,
              folder
            )
          )
        end
      else
        modules = {}
        no_index = true
      end
    end
  else
    modules = explicit_modules
    module_source = #modules > 0 and "explicit" or "none"
  end

  local entries = {}
  local third_party = 0
  for _, e in ipairs(configured) do
    entries[#entries + 1] = e
  end
  if #modules > 0 then
    local index = load_index()
    if index then
      for _, p in ipairs(mi.selected_first_party_roots(index, modules, log)) do
        entries[#entries + 1] = p
      end
      -- 三方根 (external/, vendor/) 不注入 sourcePaths: 它们只提供 jar 导航,
      -- 但用户勾选的模块里如果只有三方根, 必须能知道"什么都没注入"。
      for _, d in ipairs(modules) do
        local r = mi.roots_for_path(index, d)
        if r then
          third_party = third_party + #r.third_party
        end
      end
    else
      no_index = true
      if log then
        log(
          string.format(
            "[aosp-nav] sourcePaths: %d module(s) selected but the build index is unavailable; deriving their source dirs directly (build the tree for jars)",
            #modules
          )
        )
      end
    end
  end

  -- The edited file's OWN module always contributes a source root. Auto
  -- selection is scoped to the window folder and its dependency closure, so
  -- it can legitimately pick only modules whose roots live elsewhere (jars).
  -- The one module that must never be jar-only is the one being edited:
  -- without a source root jdt.ls treats the file as an invisible-project
  -- resource, derives an empty package and gd finds nothing. The soong
  -- index records paths in its own coordinate system (a symlinked module may
  -- appear under its real path); canonical_rel below rebases it to the client
  -- root, so the alias difference does not drop the root.
  if not no_index and current_file then
    local active = {}
    local index = load_index()
    if index then
      active = mi.own_roots_for_file(index, root, current_file, io_)
    end
    if #active == 0 then
      -- Generated-only modules have no .java srcs in the index; the build
      -- file is still a reliable boundary for the file being edited.
      local derived = derive_root_from(current_file, root, folder, io_)
      if derived ~= nil then
        active[1] = derived
      end
    end
    -- An escaping module link makes the checkout-relative index roots land
    -- in a different tree: they exist, but canonical_rel() rightfully skips
    -- them as outside the client root. Offer the edited file's own java root
    -- inside the client window so a same-module gd still reaches source.
    -- Aggregate windows are the exception: their roots are supplied below
    -- the aggregate by java_roots_under, and an extra own root would reorder
    -- that set and inflate the injected count without adding a real root.
    if not folder_is_aggregate(cfg, root, folder, current_file, io_) then
      local own = edited_file_source_root(current_file, folder, io_)
      if own ~= nil and not contains(active, own) then
        active[#active + 1] = own
      end
    end
    for _, p in ipairs(active) do
      entries[#entries + 1] = p
    end
  end

  -- No build index (source-only): without derivation the fragment is empty
  -- and gd cannot even jump inside the module the user is editing. Derive a
  -- handful of source roots from the active file / window scope. Existing
  -- configured roots are kept first; the cap is applied to the merged set.
  if no_index then
    for _, p in ipairs(derive_no_index_roots(root, current_file, folder, modules, io_)) do
      entries[#entries + 1] = p
      if #entries >= NO_INDEX_ROOT_LIMIT then
        break
      end
    end
  end

  local r = srp.resolve_source_roots(root, entries, io_.is_dir)
  for _, p in ipairs(r.paths) do
    local dup = false
    for _, seen in ipairs(abs_paths) do
      if seen == p then
        dup = true
        break
      end
    end
    if not dup then
      abs_paths[#abs_paths + 1] = p
    end
    -- jdt.ls (InvisibleProjectImporter.getSourcePaths) rejects absolute
    -- entries, so the settings fragment carries workspace-relative paths.
    -- Both sides may be aliases of the same directory: canonical_rel tries
    -- the lexical form first and then the canonical one, so an index root
    -- under a symlink still lands in the fragment instead of being counted
    -- as outside.
    local rel = agg_roots.canonical_rel(p, folder, io_)
    if rel == nil then
      skipped_outside = skipped_outside + 1
      if log then
        log(string.format("[aosp-nav] sourcePaths: %s is outside %s, skipped", p, folder))
      end
    else
      -- rel == "" means the source root IS the jdt.ls client root, not an
      -- outside path. jdt.ls resolves "." against its own root; dropping it
      -- used to leave a core/java workspace with zero source paths.
      if rel == "" then
        rel = "."
      end
      if not contains(paths, rel) then
        paths[#paths + 1] = rel
      end
    end
  end
  for _, p in ipairs(r.missing) do
    if not contains(missing, p) then
      missing[#missing + 1] = p
    end
  end
  if #missing > 0 and log then
    log(
      string.format(
        "[aosp-nav] sourcePaths: %d configured root(s) do not exist, skipped: %s",
        #missing,
        table.concat(missing, ", ")
      )
    )
  end

  return {
    rel_paths = paths,
    abs_paths = abs_paths,
    missing = missing,
    modules = modules,
    module_source = module_source,
    skipped_outside = skipped_outside,
    third_party = third_party,
    no_index = no_index,
  }
end

return M
