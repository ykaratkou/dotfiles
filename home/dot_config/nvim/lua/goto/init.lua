--
-- `gd` without LSP, Sublime-style: find definitions by name with ripgrep, using
-- each language's naming conventions to resolve or rank the matches.
--
-- Order of attempts:
--   1. A path in the string under the cursor (partials, imports, requires)
--   2. Language-specific resolution of the word (JS imports, Lua modules, Rails associations)
--   3. ripgrep for the language's definition patterns, ranked; then its extra paths (gems)
--   4. Built-in `gd` (local declaration in the current file)
--
-- Adding a language: create lua/goto/<name>.lua returning a goto.Language and
-- add <name> to LANGUAGES below. Only `filetypes`, `globs` and `patterns` are required.
--
---@class goto.Location
---@field filename string  absolute path
---@field lnum integer
---@field col integer
---@field text? string
---@field name? string     put the cursor on this word when jumping

---@class goto.Token
---@field name string      the identifier under the cursor (a language may extend it, e.g. Ruby `admin?`)
---@field line string      the whole line
---@field before string    text before the identifier
---@field after string     text after the identifier
--- Languages add their own fields in `token()`.

---@class goto.Context
---@field buf integer
---@field current string   absolute path of the current file
---@field root string      project root
---@field lang? goto.Language  nil for filetypes no language claims
---@field search fun(tok: goto.Token): goto.Location[]  ranked project search for another token

---@class goto.Language
---@field filetypes string[]
---@field globs string[]   ripgrep globs of the files to search
---@field patterns fun(name: string, tok: goto.Token): string[]  ripgrep regexes matching a definition of `name`
---@field word? string     Lua pattern for one identifier character (default '[%w_]')
---@field root_markers? string[]  files marking a project root, e.g. Gemfile, go.mod
---@field token? fun(tok: goto.Token)  add language fields to the token (namespace, receiver, ...)
---@field resolve_string? fun(ctx: goto.Context, str: string, line: string): goto.Location?
---@field resolve? fun(ctx: goto.Context, tok: goto.Token): goto.Location|goto.Location[]|nil  a list is ranked unless already scored
---@field score? fun(item: goto.Location, rel: string, tok: goto.Token): number  ranking points
---@field extra_paths? fun(ctx: goto.Context): string[]  searched when the project has no match
---@field setup? fun()

local util = require('goto.util')

local LANGUAGES = { 'ruby', 'javascript', 'lua', 'go', 'python' }

local M = {}

local languages = {}   ---@type goto.Language[]
local by_filetype = {} ---@type table<string, goto.Language>
local root_markers = {}

for _, name in ipairs(LANGUAGES) do
  local lang = require('goto.' .. name)
  table.insert(languages, lang)
  for _, ft in ipairs(lang.filetypes) do by_filetype[ft] = lang end
  vim.list_extend(root_markers, lang.root_markers or {})
end

-- The nearest app (Gemfile, package.json, ...) wins over the git root, so an app
-- nested inside a bigger repo is searched on its own
local function project_root(buf)
  return vim.fs.root(buf, { root_markers, '.git' }) or vim.fn.getcwd()
end

-- Languages to consult: the buffer's own, or all of them for unknown filetypes
local function langs_for(ctx)
  return ctx.lang and { ctx.lang } or languages
end

local function rank(ctx, tok, items)
  local langs = langs_for(ctx)
  util.rank(items, ctx, function(item, rel)
    local points = 0
    for _, lang in ipairs(langs) do
      if lang.score then points = points + lang.score(item, rel, tok) end
    end
    return points
  end)
end

local function search(ctx, tok)
  local langs = langs_for(ctx)
  local patterns = {}
  for _, lang in ipairs(langs) do vim.list_extend(patterns, lang.patterns(tok.name, tok)) end
  local globs = ctx.lang and ctx.lang.globs or nil

  local items = util.rg(ctx.root, patterns, globs)
  if #items == 0 and ctx.lang and ctx.lang.extra_paths then
    local paths = ctx.lang.extra_paths(ctx)
    if #paths > 0 then items = util.rg(ctx.root, patterns, globs, paths) end
  end

  for _, item in ipairs(items) do item.name = tok.name end
  rank(ctx, tok, items)
  return items
end

local function context()
  local buf = vim.api.nvim_get_current_buf()
  local ctx = {
    buf = buf,
    current = vim.api.nvim_buf_get_name(buf),
    root = project_root(buf),
    lang = by_filetype[vim.bo[buf].filetype],
  }
  ctx.search = function(tok) return search(ctx, tok) end
  return ctx
end

local function resolve_string(ctx)
  local str, line = util.string_under_cursor()
  if not str or str == '' then return nil end

  for _, lang in ipairs(langs_for(ctx)) do
    local loc = lang.resolve_string and lang.resolve_string(ctx, str, line)
    if loc then return loc end
  end

  local file = vim.fs.joinpath(ctx.root, str)
  if util.is_file(file) then return { filename = file, lnum = 1, col = 1 } end
end

function M.goto_definition()
  local ctx = context()
  local lang = ctx.lang

  -- 1. Paths in strings
  local loc = resolve_string(ctx)
  if loc then return util.jump(loc) end

  local tok = util.token_under_cursor(lang and lang.word or '[%w_]')
  if not tok then return end
  if lang and lang.token then lang.token(tok) end

  -- 2. Language-specific resolution
  local items
  local resolved = lang and lang.resolve and lang.resolve(ctx, tok)
  if resolved and resolved.filename then return util.jump(resolved) end
  if resolved and #resolved > 0 then
    items = resolved
    if items[1].score == nil then rank(ctx, tok, items) end
  end

  -- 3. ripgrep
  items = items or search(ctx, tok)
  local cursor_line = vim.api.nvim_win_get_cursor(0)[1]
  local found = #items
  items = vim.tbl_filter(function(item)
    return not (item.lnum == cursor_line and util.same_file(item.filename, ctx.current))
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
    util.jump(items[1])
  else
    util.show_list(items, tok.name)
  end
end

function M.setup()
  vim.keymap.set('n', 'gd', M.goto_definition, { desc = 'Go to definition (ripgrep + naming conventions)' })
  for _, lang in ipairs(languages) do
    if lang.setup then lang.setup() end
  end
end

return M
