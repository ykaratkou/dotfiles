--
-- Python: follows `import` / `from ... import` (relative imports, package
-- re-exports in __init__.py, installed packages), then searches definitions
--
local util = require('goto.util')

---@type goto.Language
local M = {
  filetypes = { 'python' },
  globs = { '*.py', '*.pyi' },
  root_markers = { 'pyproject.toml', 'setup.py', 'setup.cfg' },
}

-- `top_level` only matches module-level definitions: what `module.name` and
-- `from module import *` can refer to
local function patterns(name, top_level)
  local n = util.regex_escape(name)
  local indent = top_level and '' or [[\s*]]
  return {
    '^' .. indent .. [[(async\s+)?def\s+]] .. n .. [=[\s*[\[(]]=],
    '^' .. indent .. [[class\s+]] .. n .. [=[\s*[:(\[]]=],
    -- module-level constants, type aliases: `NAME = ...`, `NAME: Type = ...`
    [[^]] .. n .. [=[\s*(:[^=]+)?=[^=]]=],
    [[^type\s+]] .. n .. [[\b]],
  }
end

function M.patterns(name)
  return patterns(name, false)
end

function M.token(tok)
  -- `os.path` in `os.path.join`
  tok.receiver = tok.before:match('([%w_.]+)%.$')
end

-- Classes: UserProfile -> user_profile.py
function M.score(item, _, tok)
  if not tok.name:match('^%u') then return 0 end
  local snake = tok.name:gsub('(%u+)(%u%l)', '%1_%2'):gsub('([%l%d])(%u)', '%1_%2'):lower()
  local stem = vim.fn.fnamemodify(item.filename, ':t:r')
  return stem == snake and 50 or 0
end

--
-- Imports
--

-- local name -> { module = 'a.b', name = 'X' | nil } from `text`
local function imports(text)
  local map = {}
  local function add_names(module, names)
    names = names:gsub('#[^\n]*', ''):gsub('[()\\\n]', ' ')
    for part in names:gmatch('[^,]+') do
      local orig, alias = vim.trim(part):match('^([%w_]+)%s+as%s+([%w_]+)$')
      orig = orig or vim.trim(part):match('^([%w_]+)$')
      if orig then map[alias or orig] = { module = module, name = orig } end
    end
  end

  for module, names in text:gmatch('\n%s*from%s+([%.%w_]+)%s+import%s+(%b())') do
    add_names(module, names)
  end
  for module, names in text:gmatch('\n%s*from%s+([%.%w_]+)%s+import%s+([^(\n][^\n]*)') do
    add_names(module, names)
  end
  for names in text:gmatch('\n%s*import%s+([^\n]+)') do
    for part in names:gsub('#.*', ''):gmatch('[^,]+') do
      local module, alias = vim.trim(part):match('^([%w_.]+)%s+as%s+([%w_]+)$')
      if module then
        map[alias] = { module = module }
      else
        module = vim.trim(part):match('^([%w_.]+)$')
        -- `import os.path` binds `os`
        if module then map[module:match('^[%w_]+')] = { module = module:match('^[%w_]+') } end
      end
    end
  end
  return map
end

local function python_executable(root)
  for _, venv in ipairs({ '.venv', 'venv', 'env' }) do
    local python = vim.fs.joinpath(root, venv, 'bin', 'python')
    if vim.fn.executable(python) == 1 then return python end
  end
  if vim.env.VIRTUAL_ENV then return vim.fs.joinpath(vim.env.VIRTUAL_ENV, 'bin', 'python') end
  return 'python3'
end

-- Finds a module's file with the project's interpreter. Only the top-level
-- package is looked up (that doesn't run its code); submodules are found by
-- walking its directories. Importing is the last resort, for aliases like os.path.
-- Frozen stdlib modules (os, posixpath, ... since 3.11) keep their source in loader_state.
local FIND_SPEC = [=[
import importlib.util, os, sys
def origin(spec):
    o = spec.origin if spec else None
    if o == "frozen":
        o = getattr(spec.loader_state, "filename", None)
    return o
name = sys.argv[1]
parts = name.split(".")
found = None
try:
    spec = importlib.util.find_spec(parts[0])
    if len(parts) == 1:
        found = origin(spec)
    else:
        for d in (spec.submodule_search_locations or []) if spec else []:
            p = os.path.join(d, *parts[1:])
            for c in (p + ".py", p + ".pyi", os.path.join(p, "__init__.py")):
                if os.path.isfile(c):
                    found = c
                    break
            if found:
                break
        if not found:
            found = origin(importlib.util.find_spec(name))
except Exception:
    pass
print(found or "")
]=]

local spec_cache = {}

local function find_spec(root, module)
  local key = root .. '|' .. module
  if spec_cache[key] == nil then
    local result = vim.system({ python_executable(root), '-c', FIND_SPEC, module }, { cwd = root, text = true }):wait(5000)
    local origin = vim.trim(result.stdout or '')
    spec_cache[key] = (result.code == 0 and util.is_file(origin)) and origin or false
  end
  return spec_cache[key] or nil
end

-- Directories absolute imports are resolved from: the project root, src/, and
-- the parent of the current file's top-level package
local function source_roots(root, from_file)
  local roots = { root, vim.fs.joinpath(root, 'src') }
  local dir = vim.fs.dirname(from_file)
  while util.is_file(vim.fs.joinpath(dir, '__init__.py')) and dir ~= root do
    dir = vim.fs.dirname(dir)
  end
  table.insert(roots, dir)
  return roots
end

-- 'a.b' (or '..b' relative to `from_file`) -> a/b.py or a/b/__init__.py
local function module_file(ctx, module, from_file)
  local dots, rest = module:match('^(%.*)(.*)$')
  local rel = rest:gsub('%.', '/')
  local bases = {}

  if #dots > 0 then
    local dir = vim.fs.dirname(from_file)
    for _ = 2, #dots do dir = vim.fs.dirname(dir) end
    bases = { rel ~= '' and vim.fs.joinpath(dir, rel) or dir }
  else
    for _, root in ipairs(source_roots(ctx.root, from_file)) do
      table.insert(bases, vim.fs.joinpath(root, rel))
    end
  end

  for _, base in ipairs(bases) do
    for _, suffix in ipairs({ '.py', '.pyi', '/__init__.py', '/__init__.pyi' }) do
      if util.is_file(base .. suffix) then return base .. suffix end
    end
  end

  if #dots == 0 then return find_spec(ctx.root, module) end
end

local function first_hit(ctx, file, name, top_level)
  local hit = util.rg(ctx.root, patterns(name, top_level), nil, { file })[1]
  if hit then hit.name = name end
  return hit
end

-- Module-level definition of `name` in `module`, following re-exports
-- (`from .x import name`, `from .tasks import *`). Unless `strict`, falls back to
-- an indented definition (inside `if`/`try`), then to the top of the module.
local function locate(ctx, module, name, from_file, depth, strict)
  if depth > 5 then return nil end

  -- `from pkg import submodule` (modules are lowercase; classes skip the lookup)
  if name and not name:match('^%u') then
    local submodule = module_file(ctx, (module:match('%.$') and module or module .. '.') .. name, from_file)
    if submodule then return { filename = submodule, lnum = 1, col = 1 } end
  end

  local file = module_file(ctx, module, from_file)
  if not file then return nil end
  if not name then return { filename = file, lnum = 1, col = 1 } end

  local hit = first_hit(ctx, file, name, true)
  if hit then return hit end

  local text = util.read_text(file)
  local entry = imports(text)[name]
  if entry then
    local deeper = locate(ctx, entry.module, entry.name, file, depth + 1)
    if deeper then return deeper end
  end
  for star in text:gmatch('\n%s*from%s+([%.%w_]+)%s+import%s+%*') do
    local deeper = locate(ctx, star, name, file, depth + 1, true)
    if deeper then return deeper end
  end

  if not strict then
    return first_hit(ctx, file, name, false) or { filename = file, lnum = 1, col = 1 }
  end
end

-- The import statement that brings `name` into the current buffer
local function import_line(ctx, name)
  local in_parens = false
  for lnum, line in ipairs(vim.api.nvim_buf_get_lines(ctx.buf, 0, -1, false)) do
    local is_import = line:match('^%s*from%s') or line:match('^%s*import%s')
    if (is_import or in_parens) and line:find('%f[%w_]' .. vim.pesc(name) .. '%f[^%w_]') then
      return { filename = ctx.current, lnum = lnum, col = 1, name = name }
    end
    if is_import and line:match('%(') and not line:match('%)') then in_parens = true end
    if in_parens and line:match('%)') then in_parens = false end
  end
end

-- Imported, but the module isn't installed where we look: stop at the import
-- instead of offering unrelated same-named definitions from the project
local function unresolved(ctx, local_name, module)
  vim.notify(('%s comes from %s, which this Python environment can\'t find'):format(local_name, module),
    vim.log.levels.WARN)
  return import_line(ctx, local_name)
end

function M.resolve(ctx, tok)
  -- cursor inside the module path of `from a.b.c import X` / `import a.b.c`
  local prefix = tok.before:match('^%s*from%s+([%.%w_]*)$') or tok.before:match('^%s*import%s+([%.%w_]*)$')
  if prefix then
    return locate(ctx, prefix .. tok.name, nil, ctx.current, 0)
  end

  local map = imports(util.read_text(ctx.current))

  -- an imported name: `User` from `from app.models import User`
  local entry = not tok.receiver and map[tok.name]
  if entry then
    return locate(ctx, entry.module, entry.name, ctx.current, 0)
      or unresolved(ctx, tok.name, entry.module)
  end

  -- a member of an imported module: `models.User`, `os.path.join`
  if tok.receiver then
    local first, rest = tok.receiver:match('^([%w_]+)(.*)$')
    entry = map[first]
    if not entry then return nil end

    local module = entry.module .. (entry.name and '.' .. entry.name or '') .. rest
    local loc = locate(ctx, module, tok.name, ctx.current, 0, true)
    if loc then return loc end

    -- a member of an imported class: `User.objects`, `Config.load`
    if entry.name and rest == '' then
      local class = locate(ctx, entry.module, entry.name, ctx.current, 0, true)
      if class then
        local hits = util.rg(ctx.root, patterns(tok.name, false), nil, { class.filename })
        for _, hit in ipairs(hits) do
          if hit.lnum > class.lnum then
            hit.name = tok.name
            return hit
          end
        end
        return class
      end
    end

    return locate(ctx, module, tok.name, ctx.current, 0) or unresolved(ctx, first, entry.module)
  end
end

return M
