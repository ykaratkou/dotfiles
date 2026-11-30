--
-- Lua / Neovim config: require() modules and functions of required modules
--
local util = require('goto.util')

---@type goto.Language
local M = {
  filetypes = { 'lua' },
  globs = { '*.lua' },
}

local REQUIRE = [=[require%s*%(?%s*['"]([^'"]+)['"]]=]

-- `any_field` also accepts plain fields (`M.config = {`), used inside a known module
local function patterns(name, any_field)
  local n = util.regex_escape(name)
  local list = {
    [[^\s*(local\s+)?function\s+([\w.]+[.:])?]] .. n .. [[\s*\(]],
    [[^\s*(local\s+)?([\w.]+\.)?]] .. n .. [[\s*=\s*function\b]],
  }
  if any_field then
    table.insert(list, [[^\s*(local\s+)?([\w.]+\.)?]] .. n .. [=[\s*=[^=]]=])
  end
  return list
end

function M.patterns(name)
  return patterns(name)
end

function M.token(tok)
  -- `builtin` in `builtin.find_files`
  tok.receiver = tok.before:match('([%w_]+)[.:]$')
  -- the module in `require('x').foo`
  tok.module = tok.before:match(REQUIRE .. [[%s*%)?[.:]$]])
end

-- require("core.options") -> lua/core/options.lua
--
-- Looks in the config the current file belongs to first (so the dotfiles source
-- wins over the deployed ~/.config/nvim copy), then the runtimepath, then lazy.nvim
-- plugins that aren't loaded yet.
local function resolve_module(module, current)
  local rel = module:gsub('%.', '/')
  local suffixes = { rel .. '.lua', rel .. '/init.lua' }

  local config_root = current ~= '' and vim.fs.root(current, 'lua')
  if config_root then
    for _, suffix in ipairs(suffixes) do
      local file = vim.fs.joinpath(config_root, 'lua', suffix)
      if util.is_file(file) then return file end
    end
  end

  for _, suffix in ipairs(suffixes) do
    local file = vim.api.nvim_get_runtime_file('lua/' .. suffix, false)[1]
      or vim.fn.glob(vim.fn.stdpath('data') .. '/lazy/*/lua/' .. suffix, false, true)[1]
    if file then return file end
  end
end

-- `local builtin = require('telescope.builtin')` -> 'telescope.builtin'
-- (not `require('a') .. x` or `require('a').b`: the variable isn't that module)
local function required_module(buf, var)
  local pattern = '^%s*local%s+' .. vim.pesc(var) .. '%s*=%s*' .. REQUIRE .. '(.*)$'
  for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    local module, rest = line:match(pattern)
    if module and not rest:match('^%s*%)?%s*[.:]') then return module end
  end
end

function M.resolve_string(ctx, str, line)
  if line:match('require') then
    local file = resolve_module(str, ctx.current)
    return file and { filename = file, lnum = 1, col = 1 }
  end
end

function M.resolve(ctx, tok)
  -- cursor on `require` itself: open the required module
  local module = tok.name == 'require' and tok.line:match(REQUIRE)
  local file = module and resolve_module(module, ctx.current)
  if file then return { filename = file, lnum = 1, col = 1 } end

  -- `x.foo` where `local x = require('mod')`, or `require('mod').foo`
  module = tok.module or (tok.receiver and required_module(ctx.buf, tok.receiver))
  file = module and resolve_module(module, ctx.current)
  if file then
    local loc = util.rg(ctx.root, patterns(tok.name, true), nil, { file })[1]
      or { filename = file, lnum = 1, col = 1 }
    loc.name = tok.name
    return loc
  end
end

return M
