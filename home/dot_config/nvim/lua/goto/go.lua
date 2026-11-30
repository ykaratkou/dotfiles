--
-- Go: `pkg.Name` through the file's imports (module packages, the standard
-- library and dependencies via `go list`), then declarations in the project
--
local util = require('goto.util')

---@type goto.Language
local M = {
  filetypes = { 'go' },
  globs = { '*.go' },
  root_markers = { 'go.mod' },
}

function M.patterns(name)
  local n = util.regex_escape(name)
  local name_end = [[([^\w]|$)]]
  return {
    -- functions and methods, generic or not: `func Name(`, `func (s *Server) Name[T any](`
    [[^func\s+(\([^)]*\)\s*)?]] .. n .. [=[\s*[\[(]]=],
    -- `type Name struct`, `var Name =`, `const Name =`
    [[^(type|var|const)\s+]] .. n .. name_end,
    -- entries of `type (...)`, `var (...)`, `const (...)` blocks and struct fields
    [[^\t]] .. n .. [=[(\s*,\s*\w+)*(\s+[\w.*\[\]]+)*\s*(=|$|//|`)]=],
  }
end

function M.token(tok)
  -- `fmt` in `fmt.Println`
  tok.receiver = tok.before:match('([%w_]+)%.$')
end

--
-- Imports
--

-- Package name Go would bind for an import path: gopkg.in/yaml.v3 -> yaml,
-- github.com/x/go-redis/v9 -> redis
local function default_name(path)
  local parts = vim.split(path, '/')
  local last = parts[#parts]
  if last:match('^v%d+$') and #parts > 1 then last = parts[#parts - 1] end
  return (last:gsub('%.v%d+$', ''):gsub('^go%-', ''):gsub('[%-.]', '_'))
end

-- local name -> import path, from the current buffer
local function imports(buf)
  local map = {}
  local in_block = false
  for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    local spec = line:match('^import%s+(.+)$')
    if spec == '(' then
      in_block = true
    elseif in_block and line:match('^%)') then
      break
    end
    spec = in_block and line or spec
    local alias, path = (spec or ''):match('^%s*([%w_.]*)%s*"([^"]+)"')
    if path then map[alias ~= '' and alias or default_name(path)] = path end
    if line:match('^func ') or line:match('^type ') then break end
  end
  return map
end

local dirs = {}

-- Directory of an import path: module-local from go.mod, else `go list`
local function package_dir(ctx, path)
  local root = vim.fs.root(ctx.buf, 'go.mod') or ctx.root
  local key = root .. '|' .. path
  if dirs[key] ~= nil then return dirs[key] or nil end

  local dir = false
  local gomod = vim.fn.readfile(vim.fs.joinpath(root, 'go.mod'), '', 20)
  local module
  for _, line in ipairs(gomod) do module = module or line:match('^module%s+(%S+)') end
  if module and (path == module or vim.startswith(path, module .. '/')) then
    local local_dir = root .. path:sub(#module + 1)
    if vim.fn.isdirectory(local_dir) == 1 then dir = local_dir end
  end

  if not dir and vim.fn.executable('go') == 1 then
    local result = vim.system({ 'go', 'list', '-f', '{{.Dir}}', path }, { cwd = root, text = true }):wait(10000)
    local out = vim.trim(result.stdout or '')
    if result.code == 0 and out ~= '' then dir = out end
  end

  dirs[key] = dir
  return dir or nil
end

-- import "github.com/x/y" -> open the package directory
function M.resolve_string(ctx, str, line)
  if line:match('^%s*import%s') or line:match('^%s*[%w_.]*%s*"[^"]+"%s*$') then
    local dir = package_dir(ctx, str)
    return dir and { filename = dir, lnum = 1, col = 1 }
  end
end

function M.resolve(ctx, tok)
  local map = imports(ctx.buf)

  -- the package itself: `fmt` in `fmt.Println`
  if map[tok.name] and tok.after:match('^%.') then
    local dir = package_dir(ctx, map[tok.name])
    return dir and { filename = dir, lnum = 1, col = 1 }
  end

  -- a member of an imported package: search only that package's files
  local path = tok.receiver and map[tok.receiver]
  local dir = path and package_dir(ctx, path)
  if not dir then return nil end

  local files = vim.fn.glob(dir .. '/*.go', false, true)
  if #files == 0 then return nil end
  local hits = util.rg(ctx.root, M.patterns(tok.name), nil, files)
  for _, hit in ipairs(hits) do hit.name = tok.name end
  return #hits > 0 and hits or { filename = dir, lnum = 1, col = 1 }
end

return M
