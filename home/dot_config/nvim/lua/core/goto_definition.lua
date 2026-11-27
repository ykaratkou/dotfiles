--
-- `gd` without LSP, Sublime-style: find definitions by name with ripgrep, using
-- Rails / Ruby / JS naming conventions to resolve or rank the matches.
--
-- Order of attempts:
--   1. String under cursor: Rails partials/templates, require_relative, JS import paths
--   2. JS/TS: follow the `import ... from` of the word (and re-exports in barrels)
--   3. ripgrep for definition patterns of the word, ranked by naming conventions
--   4. Built-in `gd` (local declaration in the current file)
--
local M = {}

local RUBY_FT = { ruby = true, eruby = true, haml = true, slim = true, rake = true }
local JS_FT = {
  javascript = true, javascriptreact = true, typescript = true,
  typescriptreact = true, vue = true, svelte = true,
}

local GLOBS = {
  ruby = { '*.rb', '*.rake', 'Rakefile' },
  js = { '*.{js,jsx,ts,tsx,mjs,cjs,vue,svelte}', '!*.min.js' },
  lua = { '*.lua' },
}

local IGNORE_GLOBS = {
  '!**/node_modules/**', '!**/.git/**', '!tmp/**', '!log/**', '!coverage/**',
  '!vendor/bundle/**', '!public/assets/**', '!public/packs/**', '!public/packs-test/**',
  '!dist/**', '!build/**',
}

local JS_EXTS = { '.ts', '.tsx', '.js', '.jsx', '.mjs', '.cjs', '.vue', '.svelte' }
-- Where non-relative imports (`@/foo`, `components/foo`) may live
local JS_ROOTS = { 'app/javascript', 'app/frontend', 'src', '' }

--
-- Helpers
--
local function is_file(path)
  local stat = vim.uv.fs_stat(path)
  return stat ~= nil and stat.type == 'file'
end

local function same_file(a, b)
  return vim.fs.normalize(a) == vim.fs.normalize(b)
end

local function regex_escape(s)
  return (s:gsub('[%.%?%*%+%^%$%(%)%[%]%{%}%|\\]', '\\%0'))
end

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

-- The nearest app (Gemfile / package.json) wins over the git root, so a Rails app
-- nested inside a bigger repo is searched on its own
local function project_root(buf)
  return vim.fs.root(buf, { { 'Gemfile', 'package.json' }, '.git' }) or vim.fn.getcwd()
end

local function read_text(file)
  local lines
  if same_file(file, vim.api.nvim_buf_get_name(0)) then
    lines = vim.api.nvim_buf_get_lines(0, 0, 500, false)
  else
    lines = vim.fn.readfile(file, '', 500)
  end
  return '\n' .. table.concat(lines, '\n')
end

-- Run ripgrep, return quickfix-style items with absolute file names.
-- Without `paths` it searches the project (respecting .gitignore + IGNORE_GLOBS);
-- with `paths` it searches only those files/dirs, ignoring .gitignore rules.
local function rg(root, patterns, globs, paths)
  local cmd = { 'rg', '--no-config', '--vimgrep', '--hidden', '--color=never', '--max-filesize=1M' }
  for _, p in ipairs(patterns) do vim.list_extend(cmd, { '-e', p }) end
  for _, g in ipairs(globs or {}) do vim.list_extend(cmd, { '-g', g }) end
  if paths then
    vim.list_extend(cmd, { '--no-ignore', '--' })
    vim.list_extend(cmd, paths)
  else
    for _, g in ipairs(IGNORE_GLOBS) do vim.list_extend(cmd, { '-g', g }) end
  end

  local result = vim.system(cmd, { cwd = root, text = true }):wait(10000)
  local items = {}
  for line in (result.stdout or ''):gmatch('[^\n]+') do
    local file, lnum, col, text = line:match('^(.-):(%d+):(%d+):(.*)$')
    if file then
      if not file:match('^/') then file = vim.fs.joinpath(root, file) end
      table.insert(items, { filename = file, lnum = tonumber(lnum), col = tonumber(col), text = vim.trim(text) })
    end
  end
  return items
end

--
-- Gems: `bundle list --paths`, started in the background when a Ruby file is
-- opened, cached per project until Gemfile.lock changes
--
local gem_jobs = {}

local function gem_paths_job(root)
  if not is_file(vim.fs.joinpath(root, 'Gemfile')) or vim.fn.executable('bundle') == 0 then
    return nil
  end
  local lock = vim.uv.fs_stat(vim.fs.joinpath(root, 'Gemfile.lock'))
  local key = root .. ':' .. (lock and lock.mtime.sec or 0)
  if not gem_jobs[key] then
    gem_jobs[key] = vim.system({ 'bundle', 'list', '--paths' }, { cwd = root, text = true })
  end
  return gem_jobs[key]
end

local function gem_paths(root)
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

--
-- Definition patterns (Rust regex syntax for ripgrep)
--
local RUBY_END = [[([^\w?!]|$)]]
local RUBY_DSL = table.concat({
  [[attr_\w+]], [[cattr_\w+]], [[mattr_\w+]], 'class_attribute', 'delegate', 'scope',
  'has_many', 'has_one', 'belongs_to', 'has_and_belongs_to_many', 'alias_method',
  'alias_attribute', 'define_method', 'helper_method', 'attribute', 'store_accessor',
  'enum', 'let!?', 'subject!?',
}, '|')

local function ruby_patterns(name, is_const)
  local n = regex_escape(name)
  if is_const then
    return {
      [[^\s*(class|module)\s+(\w+::)*]] .. n .. RUBY_END,
      [[^\s*]] .. n .. [[\s*=([^=~]|$)]],
    }
  end
  return {
    [[^\s*def\s+(self\.)?]] .. n .. [[([\s(;=]|$)]],
    [[^\s*(]] .. RUBY_DSL .. [[)[\s(].*:]] .. n .. RUBY_END,
    [[^\s*alias\s+:?]] .. n .. RUBY_END,
  }
end

local function js_patterns(name)
  local n = regex_escape(name)
  local js_end = [[([^\w$]|$)]]
  return {
    -- function / class / const / type declarations, exported or not
    [[^\s*(export\s+)?(default\s+)?(declare\s+)?(abstract\s+)?(async\s+)?]]
      .. [[(function\*?|class|const|let|var|interface|type|enum|namespace)\s+]] .. n .. js_end,
    -- class methods: `name(args) {`
    [[^\s*(static\s+)?(async\s+)?(get\s+|set\s+)?]] .. n .. [[\s*\([^)]*\)\s*(:[^{]*)?\{]],
    -- class fields: `name = () =>`
    [[^\s*(static\s+)?(readonly\s+)?]] .. n .. [[\s*(:[^=]+)?=\s*(async\s*)?(\([^)]*\)|\w+)\s*=>]],
    -- object methods: `name: function` / `name: () =>`
    [[^\s*]] .. n .. [[\s*:\s*(async\s+)?(function|\([^)]*\)\s*=>|\w+\s*=>)]],
  }
end

local function lua_patterns(name)
  local n = regex_escape(name)
  return {
    [[^\s*(local\s+)?function\s+([\w.]+[.:])?]] .. n .. [[\s*\(]],
    [[^\s*(local\s+)?([\w.]+\.)?]] .. n .. [[\s*=\s*function\b]],
  }
end

--
-- Cursor context
--
local function token_under_cursor(lang)
  local line = vim.api.nvim_get_current_line()
  local col = vim.api.nvim_win_get_cursor(0)[2] + 1
  local word = lang == 'js' and '[%w_$]' or '[%w_]'

  if not line:sub(col, col):match(word) then
    col = line:find(word, col)
    if not col then return nil end
  end

  local s, e = col, col
  while s > 1 and line:sub(s - 1, s - 1):match(word) do s = s - 1 end
  while e < #line and line:sub(e + 1, e + 1):match(word) do e = e + 1 end

  local name = line:sub(s, e)
  if lang ~= 'js' and line:sub(e + 1, e + 1):match('[?!]') and not line:sub(e + 2, e + 2):match('[=~]') then
    name = name .. line:sub(e + 1, e + 1)
  end

  local before = line:sub(1, s - 1)
  return {
    name = name,
    line = line,
    -- `Admin::` in `Admin::UserPolicy`
    namespace = before:match('(%u[%w_:]*::)$'),
    -- `User` in `User.find_by_email`
    receiver = before:match('(%u[%w_:]*)%.$'),
    -- `:name` symbol
    symbol = before:sub(-1) == ':' and before:sub(-2, -2) ~= ':',
  }
end

local function string_under_cursor()
  local line = vim.api.nvim_get_current_line()
  local col = vim.api.nvim_win_get_cursor(0)[2] + 1
  for s, _, content, e in line:gmatch([[()(['"`])(.-)%2()]]) do
    if col >= s and col < e then return content, line end
  end
end

--
-- Path resolution
--
local function resolve_js_path(root, spec, from_file)
  local bases = {}
  if spec:match('^%.') then
    bases = { vim.fn.simplify(vim.fs.joinpath(vim.fs.dirname(from_file), spec)) }
  else
    local rest = spec:gsub('^[@~]/', '')
    for _, dir in ipairs(JS_ROOTS) do
      table.insert(bases, vim.fs.joinpath(root, dir, rest))
    end
  end

  for _, base in ipairs(bases) do
    if is_file(base) then return base end
    for _, ext in ipairs(JS_EXTS) do
      if is_file(base .. ext) then return base .. ext end
    end
    for _, ext in ipairs(JS_EXTS) do
      if is_file(base .. '/index' .. ext) then return base .. '/index' .. ext end
    end
  end
end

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

  local prefixes = controller and { '', '_' } or { '_', '' }
  for _, prefix in ipairs(prefixes) do
    local matches = vim.fn.glob(dir .. '/' .. prefix .. base .. '.*', false, true)
    -- Prefer the same template handler as the current file: .jbuilder -> .jbuilder, .erb -> .erb
    local ext = current:match('%.([%w_]+)$') or ''
    local function same_ext(path) return path:sub(-#ext - 1) == '.' .. ext end
    for _, match in ipairs(matches) do
      if same_ext(match) then return match end
    end
    if #matches > 0 then return matches[1] end
  end
end

local function resolve_string(root, str, line, current)
  if str == '' then return nil end
  local file

  -- render 'x', render partial: 'x', json.partial! 'x', json.array! @y, partial: 'x'
  if line:match('render') or line:match('partial') or line:match('template:') then
    file = find_view(root, str, current)
  end
  if not file and line:match('require_relative') then
    file = vim.fn.simplify(vim.fs.joinpath(vim.fs.dirname(current), str))
    if not file:match('%.rb$') then file = file .. '.rb' end
    if not is_file(file) then file = nil end
  end
  if not file and (line:match('import') or line:match('from') or line:match('require%s*%(')) then
    file = resolve_js_path(root, str, current)
  end
  if not file and is_file(vim.fs.joinpath(root, str)) then
    file = vim.fs.joinpath(root, str)
  end

  return file and { filename = file, lnum = 1, col = 1 }
end

--
-- JS imports: `import Foo from`, `import { Foo as Bar } from`, `export { Foo } from`, `export * from`
--
-- Returns the name exported by the source module, 'default', '*' (namespace),
-- or 'reexport_all' for `export * from`
local function match_specifier(spec, name)
  spec = spec:gsub('^type%s+', '')

  local braces = spec:match('{(.-)}')
  if braces then
    for part in braces:gmatch('[^,]+') do
      part = vim.trim(part):gsub('^type%s+', '')
      local orig, alias = part:match('^([%w_$]+)%s+as%s+([%w_$]+)$')
      if not orig then
        orig = part:match('^([%w_$]+)$')
        alias = orig
      end
      if alias == name then return orig end
    end
  end

  local outside = spec:gsub('{.-}', '')
  local namespace = outside:match('%*%s+as%s+([%w_$]+)')
  if namespace then
    if namespace == name then return '*' end
  elseif outside:match('^%s*%*%s*$') then
    return 'reexport_all'
  end

  if outside:match('^%s*([%w_$]+)') == name then return 'default' end
end

local function follow_imports(root, file, name, depth)
  if depth > 5 then return nil end
  local text = read_text(file)

  for pos, spec_path in text:gmatch([=[()from%s*['"]([^'"]+)['"]]=]) do
    local before = text:sub(1, pos - 1)
    local kw_end = before:match('.*\n%s*[ie][mx]port%s+()')
    local exported = kw_end and match_specifier(before:sub(kw_end), name)

    if exported then
      local target = resolve_js_path(root, spec_path, file)
      if target then
        if exported == '*' then
          return { filename = target, lnum = 1, col = 1 }
        end

        local lookup = (exported == 'default' or exported == 'reexport_all') and name or exported
        local hits = rg(root, js_patterns(lookup), nil, { target })
        if #hits > 0 then
          hits[1].name = lookup
          return hits[1]
        end
        if exported == 'default' then
          hits = rg(root, { [[^\s*export\s+default\b]] }, nil, { target })
          if #hits > 0 then return hits[1] end
        end

        local deeper = follow_imports(root, target, lookup, depth + 1)
        if deeper then return deeper end

        if exported ~= 'reexport_all' then
          return { filename = target, lnum = 1, col = 1 }
        end
      end
    end
  end
end

--
-- Ranking
--
local function rank(items, root, current, hints)
  local current_dir = vim.fs.dirname(current)

  for _, item in ipairs(items) do
    local in_project = item.filename:sub(1, #root + 1) == root .. '/'
    local rel = in_project and '/' .. item.filename:sub(#root + 2) or item.filename
    local stem = vim.fn.fnamemodify(item.filename, ':t:r')
    local parent = vim.fn.fnamemodify(item.filename, ':h:t')
    local score = 0

    if hints.path and rel:sub(-#hints.path - 1) == '/' .. hints.path then
      score = score + 100
      -- top-level autoload root: app/models/user.rb for `User`
      if rel:match('/app/[^/]+/' .. vim.pesc(hints.path) .. '$') or rel:match('/lib/' .. vim.pesc(hints.path) .. '$') then
        score = score + 30
      end
    elseif hints.file and rel:sub(-#hints.file - 1) == '/' .. hints.file then
      score = score + 50
    end
    if hints.stem and (stem == hints.stem or (stem == 'index' and parent == hints.stem)) then
      score = score + 50
    end
    if same_file(item.filename, current) then score = score + 20 end
    if vim.fs.dirname(item.filename) == current_dir then score = score + 5 end
    if rel:match('/spec/') or rel:match('/test/') or rel:match('[_.]spec%.') or rel:match('[_.]test%.') then
      score = score - 10
    end

    item.score = score
  end

  table.sort(items, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    if a.filename ~= b.filename then return a.filename < b.filename end
    return a.lnum < b.lnum
  end)
end

--
-- Search
--
local function search(root, lang, tok, current)
  local name = tok.name
  local is_const = name:match('^%u') ~= nil
  local hints = {}
  local patterns, globs

  if lang == 'ruby' then
    -- has_many :line_items -> LineItem
    local macro = tok.symbol and tok.line:match('^%s*([%w_]+)%s')
    if macro == 'has_many' or macro == 'has_one' or macro == 'belongs_to' or macro == 'has_and_belongs_to_many' then
      local class_name = tok.line:match([=[class_name:%s*['"]([%w_:]+)['"]]=])
      local const = class_name or camelize(macro:match('many') and singularize(name) or name)
      local items = search(root, lang, { name = const:match('([%w_]+)$'), namespace = const:match('^(.*::)'), line = '' }, current)
      if #items > 0 then return items end
    end

    if is_const then
      local full = (tok.namespace or '') .. name
      hints.path = underscore(full:gsub('^::', '')) .. '.rb'
      hints.file = underscore(name) .. '.rb'
    elseif tok.receiver then
      hints.file = underscore(tok.receiver) .. '.rb'
    end
    patterns, globs = ruby_patterns(name, is_const), GLOBS.ruby
  elseif lang == 'js' then
    hints.stem = is_const and name or nil
    patterns, globs = js_patterns(name), GLOBS.js
  elseif lang == 'lua' then
    patterns, globs = lua_patterns(name), GLOBS.lua
  else
    patterns = vim.list_extend(ruby_patterns(name, is_const), js_patterns(name))
    if is_const then hints.path = underscore(name) .. '.rb' end
  end

  local items = rg(root, patterns, globs)

  -- Nothing in the project: look in the bundled gems
  if #items == 0 and lang == 'ruby' then
    local gems = gem_paths(root)
    if #gems > 0 then items = rg(root, patterns, globs, gems) end
  end

  for _, item in ipairs(items) do item.name = name end
  rank(items, root, current, hints)
  return items
end

--
-- Navigation
--
local function jump(loc)
  vim.cmd("normal! m'")
  if not same_file(loc.filename, vim.api.nvim_buf_get_name(0)) then
    vim.cmd.edit(vim.fn.fnameescape(loc.filename))
  end

  local line = vim.api.nvim_buf_get_lines(0, loc.lnum - 1, loc.lnum, false)[1] or ''
  local col = loc.name and line:find('%f[%w_$]' .. vim.pesc(loc.name))
  vim.api.nvim_win_set_cursor(0, { loc.lnum, col and col - 1 or 0 })
  if not col then vim.cmd('normal! ^') end
  vim.cmd('normal! zv')
end

local function show_list(items, name)
  local qf = vim.tbl_map(function(item)
    return { filename = item.filename, lnum = item.lnum, col = item.col, text = item.text }
  end, items)
  vim.fn.setqflist({}, ' ', { title = 'Definitions: ' .. name, items = qf })

  local ok, builtin = pcall(require, 'telescope.builtin')
  if ok then
    builtin.quickfix({ prompt_title = 'Definitions: ' .. name })
  else
    vim.cmd('copen')
  end
end

function M.goto_definition()
  local current = vim.api.nvim_buf_get_name(0)
  local root = project_root(0)
  local ft = vim.bo.filetype
  local lang = RUBY_FT[ft] and 'ruby' or JS_FT[ft] and 'js' or ft == 'lua' and 'lua' or 'any'

  -- 1. Paths in strings
  local str, line = string_under_cursor()
  if str then
    local loc = resolve_string(root, str, line, current)
    if loc then return jump(loc) end
  end

  local tok = token_under_cursor(lang)
  if not tok then return end

  -- 2. JS imports
  if lang == 'js' then
    local loc = follow_imports(root, current, tok.name, 0)
    if loc then return jump(loc) end
  end

  -- 3. ripgrep
  local items = search(root, lang, tok, current)
  local cursor_line = vim.api.nvim_win_get_cursor(0)[1]
  local found = #items
  items = vim.tbl_filter(function(item)
    return not (item.lnum == cursor_line and same_file(item.filename, current))
  end, items)

  if #items == 0 then
    if found > 0 then
      vim.notify('Already at the definition of ' .. tok.name)
      return
    end
    -- 4. Local declaration in the current file
    local before = vim.api.nvim_win_get_cursor(0)
    pcall(vim.cmd, 'normal! gd')
    if vim.deep_equal(before, vim.api.nvim_win_get_cursor(0)) then
      vim.notify('No definition found for ' .. tok.name, vim.log.levels.WARN)
    end
    return
  end

  if #items == 1 or items[1].score > items[2].score then
    jump(items[1])
  else
    show_list(items, tok.name)
  end
end

function M.setup()
  vim.keymap.set('n', 'gd', M.goto_definition, { desc = 'Go to definition (ripgrep + naming conventions)' })

  -- Warm up the gem paths so the first `gd` into a gem doesn't wait for bundler
  vim.api.nvim_create_autocmd('FileType', {
    group = vim.api.nvim_create_augroup('goto-definition-gems', { clear = true }),
    pattern = { 'ruby', 'eruby' },
    callback = function(event)
      gem_paths_job(project_root(event.buf))
    end,
  })
end

return M
