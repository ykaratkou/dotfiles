--
-- JavaScript / TypeScript / React: follows imports (aliases, index files,
-- barrel re-exports), then searches declarations
--
local util = require('goto.util')

---@type goto.Language
local M = {
  filetypes = { 'javascript', 'javascriptreact', 'typescript', 'typescriptreact', 'vue', 'svelte' },
  globs = { '*.{js,jsx,ts,tsx,mjs,cjs,vue,svelte}', '!*.min.js' },
  root_markers = { 'package.json' },
  word = '[%w_$]',
}

local EXTS = { '.ts', '.tsx', '.js', '.jsx', '.mjs', '.cjs', '.vue', '.svelte' }
-- Where non-relative imports (`@/foo`, `components/foo`) may live
local SOURCE_ROOTS = { 'app/javascript', 'app/frontend', 'src', '' }

function M.patterns(name)
  local n = util.regex_escape(name)
  local name_end = [[([^\w$]|$)]]
  return {
    -- function / class / const / type declarations, exported or not
    [[^\s*(export\s+)?(default\s+)?(declare\s+)?(abstract\s+)?(async\s+)?]]
      .. [[(function\*?|class|const|let|var|interface|type|enum|namespace)\s+]] .. n .. name_end,
    -- class methods: `name(args) {`
    [[^\s*(static\s+)?(async\s+)?(get\s+|set\s+)?]] .. n .. [[\s*\([^)]*\)\s*(:[^{]*)?\{]],
    -- class fields: `name = () =>`
    [[^\s*(static\s+)?(readonly\s+)?]] .. n .. [[\s*(:[^=]+)?=\s*(async\s*)?(\([^)]*\)|\w+)\s*=>]],
    -- object methods: `name: function` / `name: () =>`
    [[^\s*]] .. n .. [[\s*:\s*(async\s+)?(function|\([^)]*\)\s*=>|\w+\s*=>)]],
  }
end

-- Components: Button -> Button.tsx or Button/index.tsx
function M.score(item, _, tok)
  if not tok.name:match('^%u') then return 0 end
  local stem = vim.fn.fnamemodify(item.filename, ':t:r')
  local parent = vim.fn.fnamemodify(item.filename, ':h:t')
  if stem == tok.name or (stem == 'index' and parent == tok.name) then return 50 end
  return 0
end

--
-- Import paths
--
local function resolve_path(root, spec, from_file)
  local bases = {}
  if spec:match('^%.') then
    bases = { vim.fn.simplify(vim.fs.joinpath(vim.fs.dirname(from_file), spec)) }
  else
    local rest = spec:gsub('^[@~]/', '')
    for _, dir in ipairs(SOURCE_ROOTS) do
      table.insert(bases, vim.fs.joinpath(root, dir, rest))
    end
  end

  for _, base in ipairs(bases) do
    if util.is_file(base) then return base end
    for _, ext in ipairs(EXTS) do
      if util.is_file(base .. ext) then return base .. ext end
    end
    for _, ext in ipairs(EXTS) do
      if util.is_file(base .. '/index' .. ext) then return base .. '/index' .. ext end
    end
  end
end

function M.resolve_string(ctx, str, line)
  if line:match('import') or line:match('from') or line:match('require%s*%(') then
    local file = resolve_path(ctx.root, str, ctx.current)
    return file and { filename = file, lnum = 1, col = 1 }
  end
end

--
-- Imports: `import Foo from`, `import { Foo as Bar } from`, `export { Foo } from`, `export * from`
--

-- The name exported by the source module, 'default', '*' (namespace import),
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
  local text = util.read_text(file)

  for pos, spec_path in text:gmatch([=[()from%s*['"]([^'"]+)['"]]=]) do
    local before = text:sub(1, pos - 1)
    local kw_end = before:match('.*\n%s*[ie][mx]port%s+()')
    local exported = kw_end and match_specifier(before:sub(kw_end), name)

    if exported then
      local target = resolve_path(root, spec_path, file)
      if target then
        if exported == '*' then
          return { filename = target, lnum = 1, col = 1 }
        end

        local lookup = (exported == 'default' or exported == 'reexport_all') and name or exported
        local hits = util.rg(root, M.patterns(lookup), nil, { target })
        if #hits > 0 then
          hits[1].name = lookup
          return hits[1]
        end
        if exported == 'default' then
          hits = util.rg(root, { [[^\s*export\s+default\b]] }, nil, { target })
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

function M.resolve(ctx, tok)
  return follow_imports(ctx.root, ctx.current, tok.name, 0)
end

return M
