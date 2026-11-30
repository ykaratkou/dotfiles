--
-- Ruby / Rails: constants by Zeitwerk naming, methods and DSL-defined methods,
-- associations, partials, require_relative, and the bundled gems
--
local util = require('goto.util')

---@type goto.Language
local M = {
  filetypes = { 'ruby', 'eruby', 'haml', 'slim' },
  globs = { '*.rb', '*.rake', 'Rakefile' },
  root_markers = { 'Gemfile' },
}

-- Admin::UserPolicy -> admin/user_policy, HTMLParser -> html_parser
local function underscore(s)
  return (s:gsub('::', '/'):gsub('(%u+)(%u%l)', '%1_%2'):gsub('([%l%d])(%u)', '%1_%2'):lower())
end

-- line_item -> LineItem
local function camelize(s)
  return (s:gsub('^%l', string.upper):gsub('_(%w)', string.upper))
end

local function singularize(s)
  if s:match('ies$') then return (s:gsub('ies$', 'y')) end
  if s:match('[sxz]es$') or s:match('[cs]hes$') then return (s:gsub('es$', '')) end
  return (s:gsub('s$', ''))
end

--
-- Definitions
--
local NAME_END = [[([^\w?!]|$)]]
local DSL = table.concat({
  [[attr_\w+]], [[cattr_\w+]], [[mattr_\w+]], 'class_attribute', 'delegate', 'scope',
  'has_many', 'has_one', 'belongs_to', 'has_and_belongs_to_many', 'alias_method',
  'alias_attribute', 'define_method', 'helper_method', 'attribute', 'store_accessor',
  'enum', 'let!?', 'subject!?',
}, '|')

function M.patterns(name)
  local n = util.regex_escape(name)
  if name:match('^%u') then
    return {
      [[^\s*(class|module)\s+(\w+::)*]] .. n .. NAME_END,
      [[^\s*]] .. n .. [[\s*=([^=~]|$)]],
    }
  end
  return {
    [[^\s*def\s+(self\.)?]] .. n .. [[([\s(;=]|$)]],
    [[^\s*(]] .. DSL .. [[)[\s(].*:]] .. n .. NAME_END,
    [[^\s*alias\s+:?]] .. n .. NAME_END,
  }
end

function M.token(tok)
  -- predicate / bang methods: `admin?`, `save!` (but not `a != b`)
  local next_char = tok.after:sub(1, 1)
  if next_char:match('[?!]') and not tok.after:sub(2, 2):match('[=~]') then
    tok.name = tok.name .. next_char
  end
  -- `Admin::` in `Admin::UserPolicy`
  tok.namespace = tok.before:match('(%u[%w_:]*::)$')
  -- `User` in `User.find_by_email`
  tok.receiver = tok.before:match('(%u[%w_:]*)%.$')
  -- `:name` symbol
  tok.symbol = tok.before:sub(-1) == ':' and tok.before:sub(-2, -2) ~= ':'
end

-- Constants: the file Zeitwerk would load them from; methods: the receiver's file
function M.score(_, rel, tok)
  if tok.name:match('^%u') then
    local path = underscore(((tok.namespace or '') .. tok.name):gsub('^::', '')) .. '.rb'
    if util.ends_with(rel, '/' .. path) then
      -- top-level autoload root: app/models/user.rb for `User`
      local top = rel:match('/app/[^/]+/' .. vim.pesc(path) .. '$') or rel:match('/lib/' .. vim.pesc(path) .. '$')
      return top and 130 or 100
    end
    if util.ends_with(rel, '/' .. underscore(tok.name) .. '.rb') then return 50 end
  elseif tok.receiver and util.ends_with(rel, '/' .. underscore(tok.receiver) .. '.rb') then
    return 50
  end
  return 0
end

-- has_many :line_items -> LineItem (or the association's class_name:)
local ASSOCIATIONS = { has_many = true, has_one = true, belongs_to = true, has_and_belongs_to_many = true }

function M.resolve(ctx, tok)
  local macro = tok.symbol and tok.line:match('^%s*([%w_]+)%s')
  if not ASSOCIATIONS[macro] then return nil end

  local class_name = tok.line:match([=[class_name:%s*['"]([%w_:]+)['"]]=])
  local const = class_name or camelize(macro:match('many') and singularize(tok.name) or tok.name)
  return ctx.search({
    name = const:match('([%w_]+)$'),
    namespace = const:match('^(.*::)'),
    line = '', before = '', after = '',
  })
end

--
-- Strings: partials, templates, require_relative
--

-- render 'shared/header' -> app/views/shared/_header.html.erb
local function find_view(root, path, current)
  local dir, base = path:match('^(.*)/([^/]+)$')
  local controller = current:match('/app/controllers/(.+)_controller%.rb$')
  if dir then
    dir = vim.fs.joinpath(root, 'app/views', dir)
  else
    base = path
    dir = controller and vim.fs.joinpath(root, 'app/views', controller) or vim.fs.dirname(current)
  end

  -- Prefer the same template handler as the current file: .jbuilder -> .jbuilder, .erb -> .erb
  local ext = current:match('%.([%w_]+)$') or ''
  local prefixes = controller and { '', '_' } or { '_', '' }
  for _, prefix in ipairs(prefixes) do
    local matches = vim.fn.glob(dir .. '/' .. prefix .. base .. '.*', false, true)
    for _, match in ipairs(matches) do
      if util.ends_with(match, '.' .. ext) then return match end
    end
    if #matches > 0 then return matches[1] end
  end
end

function M.resolve_string(ctx, str, line)
  local file

  -- render 'x', render partial: 'x', json.partial! 'x', json.array! @y, partial: 'x'
  if line:match('render') or line:match('partial') or line:match('template:') then
    file = find_view(ctx.root, str, ctx.current)
  end
  if not file and line:match('require_relative') then
    file = vim.fn.simplify(vim.fs.joinpath(vim.fs.dirname(ctx.current), str))
    if not file:match('%.rb$') then file = file .. '.rb' end
    if not util.is_file(file) then file = nil end
  end

  return file and { filename = file, lnum = 1, col = 1 }
end

--
-- Gems: `bundle list --paths`, started in the background when a Ruby file is
-- opened, cached per project until Gemfile.lock changes
--
local gem_jobs = {}

local function gem_paths_job(root)
  if not root or vim.fn.executable('bundle') == 0 then return nil end
  local lock = vim.uv.fs_stat(vim.fs.joinpath(root, 'Gemfile.lock'))
  local key = root .. ':' .. (lock and lock.mtime.sec or 0)
  if not gem_jobs[key] then
    gem_jobs[key] = vim.system({ 'bundle', 'list', '--paths' }, { cwd = root, text = true })
  end
  return gem_jobs[key]
end

-- Only searched when the project itself has no match
function M.extra_paths(ctx)
  local root = vim.fs.root(ctx.buf, 'Gemfile')
  local job = gem_paths_job(root)
  if not job then return {} end

  local result = job:wait(20000)
  local paths = {}
  if result.code == 0 then
    for line in (result.stdout or ''):gmatch('[^\n]+') do
      if line ~= root and vim.fn.isdirectory(line) == 1 then table.insert(paths, line) end
    end
  end
  return paths
end

function M.setup()
  -- Warm up the gem paths so the first `gd` into a gem doesn't wait for bundler
  vim.api.nvim_create_autocmd('FileType', {
    group = vim.api.nvim_create_augroup('goto-ruby-gems', { clear = true }),
    pattern = { 'ruby', 'eruby' },
    callback = function(event)
      gem_paths_job(vim.fs.root(event.buf, 'Gemfile'))
    end,
  })
end

return M
