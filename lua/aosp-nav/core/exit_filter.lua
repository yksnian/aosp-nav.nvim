-- core/exit_filter.lua: apply USER exclusions at the jar-plan exit.
--
-- The built-in defaults stay in the soong scan (see session.lua): with over
-- a thousand jars on disk, dropping every "*-stub" is safe. The closure is
-- much smaller and may carry a generated class in a jar whose name happens
-- to match a default rule, so defaults are deliberately NOT replayed here.
-- Only rules the user wrote are applied to the final closure/fallback list.
--
-- Safety net: a user rule may still ask for the closure's only provider of
-- some class. Before removing a jar we compare its class list (ZIP central
-- directory, see jar/zip_classes.lua) with the union of all remaining jars.
-- A jar with classes nobody else provides is KEPT and a warning is logged;
-- when the class list cannot be read at all we also keep it. This is the
-- same "cannot prove it is safe -> do nothing" policy as a failed regex.

local config = require("aosp-nav.config")
local filters = require("aosp-nav.core.filters")
local pathutil = require("aosp-nav.util.path")
local zip_classes = require("aosp-nav.jar.zip_classes")

local M = {}

local function basename(p)
  return p:match("[^/]+$") or p
end

---Mimic the scanner's module_name: the directory segment left of the
---android_common(_apexNN) variant, with a trailing .impl stripped.
---`jar_root` lets backup jars outside `root` use the same relative rules.
local function module_name(abs, root, jar_root)
  local rel = root and pathutil.relative(root, abs) or nil
  if rel == nil and jar_root then
    local backup_rel = pathutil.relative(jar_root, abs)
    if backup_rel ~= nil then
      rel = "out/soong/.intermediates/" .. backup_rel
    end
  end
  local comps = {}
  for seg in (rel or abs):gmatch("[^/]+") do
    comps[#comps + 1] = seg
  end
  for i = #comps - 1, 2, -1 do
    local c = comps[i]
    if c == "android_common" or c:sub(1, 19) == "android_common_apex" then
      return (comps[i - 1] or ""):gsub("%.impl$", "")
    end
  end
  return ""
end

local function add_classes(into, classes)
  if classes == nil then
    return false
  end
  for name in pairs(classes) do
    into[name] = true
  end
  return true
end

---@param jars string[] absolute jar paths in their final classpath order
---@param root string AOSP root
---@param cfg table resolved plugin config
---@param log function|nil warning sink
---@param opts table|nil { io = injected IO table, jar_root = base dir for jars outside root }
---@return string[] jars, table stats { dropped, skipped, proofs }
function M.apply(jars, root, cfg, log, opts)
  opts = opts or {}
  local jar_root = opts.jar_root and pathutil.normalize(opts.jar_root) or nil
  local warn = function(msg)
    if log then
      log(msg)
    end
  end
  local user = config.user_exclusions(cfg)
  if jars == nil or not config.has_user_exclusions(user) then
    return jars, { dropped = 0, skipped = 0, proofs = 0 }
  end
  local engine = filters.FilterEngine.new(user, warn)
  local candidates, others = {}, {}
  for _, j in ipairs(jars) do
    local rel = pathutil.relative(root, j)
    if rel == nil and jar_root then
      local backup_rel = pathutil.relative(jar_root, j)
      if backup_rel ~= nil then
        rel = "out/soong/.intermediates/" .. backup_rel
      end
    end
    rel = rel or j
    if
      engine:hit({ abs_path = j, rel_path = rel, module_name = module_name(j, root, jar_root) })
    then
      candidates[#candidates + 1] = j
    else
      others[#others + 1] = j
    end
  end
  if #candidates == 0 then
    return jars, { dropped = 0, skipped = 0, proofs = 0 }
  end

  local io_ = opts and opts.io

  -- Read the candidates first: they define exactly which classes need a
  -- second provider. Reading every other jar up front made a user exclude on
  -- a small stub scan the whole 377-jar closure, so keep an explicit "needed"
  -- set and stop as soon as it is empty.
  local candidate_classes = {}
  local needed = {}
  for _, j in ipairs(candidates) do
    local classes = zip_classes.classes(j, io_)
    candidate_classes[#candidate_classes + 1] = classes
    if classes ~= nil then
      for name in pairs(classes) do
        needed[name] = true
      end
    end
  end

  local covered = {}
  local proofs = 0
  if next(needed) ~= nil then
    for _, j in ipairs(others) do
      local classes = zip_classes.classes(j, io_)
      if classes ~= nil then
        proofs = proofs + 1
        for name in pairs(classes) do
          if needed[name] then
            covered[name] = true
            needed[name] = nil
          end
        end
        if next(needed) == nil then
          break
        end
      end
    end
  end

  local removable = {}
  local skipped = 0
  for idx, j in ipairs(candidates) do
    local classes = candidate_classes[idx]
    if classes == nil then
      skipped = skipped + 1
      warn(
        string.format(
          "[aosp-nav] user exclude kept %s: class list unreadable — cannot prove its classes are covered",
          basename(j)
        )
      )
    else
      local unique = {}
      for name in pairs(classes) do
        if not covered[name] then
          unique[#unique + 1] = name
        end
      end
      if #unique > 0 then
        table.sort(unique)
        local shown = {}
        for i = 1, math.min(#unique, 3) do
          shown[i] = unique[i]
        end
        skipped = skipped + 1
        warn(
          string.format(
            "[aosp-nav] user exclude kept %s: %d class(es) have no other provider (e.g. %s)",
            basename(j),
            #unique,
            table.concat(shown, ", ")
          )
        )
        -- A kept candidate can cover the classes of a later candidate.
        add_classes(covered, classes)
      else
        removable[j] = true
      end
    end
  end

  local kept = {}
  for _, j in ipairs(jars) do
    if not removable[j] then
      kept[#kept + 1] = j
    end
  end
  local dropped = #jars - #kept
  if dropped > 0 then
    warn(
      string.format(
        "[aosp-nav] user excludes removed %d jar(s) from the final classpath (class coverage verified)",
        dropped
      )
    )
  end
  return kept, { dropped = dropped, skipped = skipped, proofs = proofs }
end

return M
