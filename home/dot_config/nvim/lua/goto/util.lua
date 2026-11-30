--
-- Shared helpers for goto language modules
--
local M = {}

local IGNORE_GLOBS = {
  '!**/node_modules/**', '!**/.git/**', '!tmp/**', '!log/**', '!coverage/**',
  '!vendor/bundle/**', '!public/assets/**', '!public/packs/**', '!public/packs-test/**',
  '!dist/**', '!build/**',
}

function M.is_file(path)
  local stat = vim.uv.fs_stat(path)
  return stat ~= nil and stat.type == 'file'
end

function M.same_file(a, b)
  return vim.fs.normalize(a) == vim.fs.normalize(b)
end

function M.ends_with(s, suffix)
  return suffix ~= '' and s:sub(-#suffix) == suffix
end

-- Escape a literal for a ripgrep (Rust) regex
function M.regex_escape(s)
  return (s:gsub('[%.%?%*%+%^%$%(%)%[%]%{%}%|\\]', '\\%0'))
end

-- First 500 lines of a file (the live buffer if it's the current one), prefixed
-- with "\n" so line-start patterns also match the first line
function M.read_text(file)
  local lines
  if M.same_file(file, vim.api.nvim_buf_get_name(0)) then
    lines = vim.api.nvim_buf_get_lines(0, 0, 500, false)
  else
    lines = vim.fn.readfile(file, '', 500)
  end
  return '\n' .. table.concat(lines, '\n')
end

-- Run ripgrep with `patterns` (OR-ed), return locations with absolute file names.
-- Without `paths` it searches the project (respecting .gitignore + IGNORE_GLOBS);
-- with `paths` it searches only those files/dirs, ignoring .gitignore rules.
function M.rg(root, patterns, globs, paths)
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

-- The identifier under (or right after) the cursor. `word` is a Lua pattern
-- matching one identifier character.
function M.token_under_cursor(word)
  local line = vim.api.nvim_get_current_line()
  local col = vim.api.nvim_win_get_cursor(0)[2] + 1

  if not line:sub(col, col):match(word) then
    col = line:find(word, col)
    if not col then return nil end
  end

  local s, e = col, col
  while s > 1 and line:sub(s - 1, s - 1):match(word) do s = s - 1 end
  while e < #line and line:sub(e + 1, e + 1):match(word) do e = e + 1 end

  return {
    name = line:sub(s, e),
    line = line,
    before = line:sub(1, s - 1),
    after = line:sub(e + 1),
  }
end

-- Contents of the quoted string under the cursor, and the whole line
function M.string_under_cursor()
  local line = vim.api.nvim_get_current_line()
  local col = vim.api.nvim_win_get_cursor(0)[2] + 1
  for s, _, content, e in line:gmatch([[()(['"`])(.-)%2()]]) do
    if col >= s and col < e then return content, line end
  end
end

-- Sort `items` best first. `score(item, rel)` adds language-specific points; `rel`
-- is the path relative to the project root with a leading "/" (or the absolute
-- path for files outside the project).
function M.rank(items, ctx, score)
  local current_dir = vim.fs.dirname(ctx.current)

  for _, item in ipairs(items) do
    local in_project = item.filename:sub(1, #ctx.root + 1) == ctx.root .. '/'
    local rel = in_project and '/' .. item.filename:sub(#ctx.root + 2) or item.filename
    local points = score(item, rel)

    if M.same_file(item.filename, ctx.current) then points = points + 20 end
    if vim.fs.dirname(item.filename) == current_dir then points = points + 5 end
    if rel:match('/spec/') or rel:match('/tests?/') or rel:match('[_.]spec%.') or rel:match('[_.]test%.')
      or rel:match('/test_[^/]*$') then
      points = points - 10
    end

    item.score = points
  end

  table.sort(items, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    if a.filename ~= b.filename then return a.filename < b.filename end
    return a.lnum < b.lnum
  end)
end

-- Open a location; the cursor lands on `loc.name` when it's on that line
function M.jump(loc)
  vim.cmd("normal! m'")
  if not M.same_file(loc.filename, vim.api.nvim_buf_get_name(0)) then
    vim.cmd.edit(vim.fn.fnameescape(loc.filename))
  end

  local line = vim.api.nvim_buf_get_lines(0, loc.lnum - 1, loc.lnum, false)[1] or ''
  local col = loc.name and line:find('%f[%w_$]' .. vim.pesc(loc.name))
  vim.api.nvim_win_set_cursor(0, { loc.lnum, col and col - 1 or 0 })
  if not col then vim.cmd('normal! ^') end
  vim.cmd('normal! zv')
end

-- Several equally good matches: pick one in Telescope (or the quickfix window)
function M.show_list(items, name)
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

return M
