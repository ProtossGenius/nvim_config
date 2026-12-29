-- [[ user.util ]]
-- Utility functions

local M = {}
local project = require('user.project')

local function supports_document_format(bufnr)
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = bufnr })) do
    if client:supports_method('textDocument/formatting') then
      return true
    end
  end

  return false
end

local function supports_range_format(bufnr)
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = bufnr })) do
    if client:supports_method('textDocument/rangeFormatting') then
      return true
    end
  end

  return false
end

local function changed_ranges(bufnr)
  local ok, gitsigns = pcall(require, 'gitsigns')
  if not ok or type(gitsigns.get_hunks) ~= 'function' then
    return nil
  end

  local hunks = gitsigns.get_hunks(bufnr)
  if not hunks then
    return nil
  end

  local ranges = {}
  for _, hunk in ipairs(hunks) do
    local added = hunk.added or {}
    if (added.count or 0) > 0 then
      table.insert(ranges, {
        start_line = added.start,
        end_line = added.start + added.count - 1,
      })
    end
  end

  return ranges
end

local function format_changed_lines(bufnr)
  local ranges = changed_ranges(bufnr)
  if ranges == nil then
    if supports_document_format(bufnr) then
      vim.lsp.buf.format({ bufnr = bufnr, async = false })
    end
    return
  end

  if #ranges == 0 or not supports_range_format(bufnr) then
    return
  end

  for index = #ranges, 1, -1 do
    local range = ranges[index]
    vim.lsp.buf.format({
      bufnr = bufnr,
      async = false,
      range = {
        start = { range.start_line - 1, 0 },
        ['end'] = { range.end_line - 1, 0 },
      },
    })
  end
end

--- Toggles between C/C++ header and source files.
function M.toggle_header_source()
  local current_file = vim.fn.expand('%:p')
  local base_name = vim.fn.expand('%:r')
  local ext = vim.fn.expand('%:e')

  local target_file = ''

  local header_exts = { 'h', 'hpp', 'hxx' }
  local source_exts = { 'c', 'cpp', 'cxx', 'cc' }

  local function file_exists(name)
    return vim.fn.filereadable(name) == 1
  end

  if vim.tbl_contains(header_exts, ext) then
    -- Current is a header, find a source
    for _, s_ext in ipairs(source_exts) do
      local potential_target = base_name .. '.' .. s_ext
      if file_exists(potential_target) then
        target_file = potential_target
        break
      end
    end
  elseif vim.tbl_contains(source_exts, ext) then
    -- Current is a source, find a header
    for _, h_ext in ipairs(header_exts) do
      local potential_target = base_name .. '.' .. h_ext
      if file_exists(potential_target) then
        target_file = potential_target
        break
      end
    end
  else
    vim.notify('Not a C/C++ header or source file.', vim.log.levels.WARN)
    return
  end

  if target_file ~= '' then
    vim.cmd.edit(target_file)
  else
    vim.notify('Could not find corresponding file for: ' .. vim.fn.expand('%'), vim.log.levels.WARN)
  end
end

function M.is_cpp_project(path_or_bufnr)
  local root = project.root(path_or_bufnr)
  return vim.uv.fs_stat(vim.fs.joinpath(root, 'CMakeLists.txt')) ~= nil
    or vim.uv.fs_stat(vim.fs.joinpath(root, 'compile_commands.json')) ~= nil
end

-- Autoformat on save, unless filename contains "wasm"
vim.api.nvim_create_autocmd("BufWritePre", {
  group = vim.api.nvim_create_augroup("AutoFormat", { clear = true }),
  callback = function(args)
    local bufnr = args.buf or 0
    local filename = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":t")
    if string.find(filename, "wasm", 1, true) then
      return
    end

    -- Handle Go imports via LSP
    if vim.bo[bufnr].filetype == "go" then
      local clients = vim.lsp.get_clients({ bufnr = bufnr })
      if #clients > 0 then
        local default_enc = (clients[1] and clients[1].offset_encoding) or "utf-16"
        local params = vim.lsp.util.make_range_params(0, default_enc)
        params.context = { only = { "source.organizeImports" } }
        local result = vim.lsp.buf_request_sync(bufnr, "textDocument/codeAction", params, 1000)
        for cid, res in pairs(result or {}) do
          local client = vim.lsp.get_client_by_id(cid)
          local enc = (client and client.offset_encoding) or default_enc
          for _, r in pairs(res.result or {}) do
            if r.edit then
              vim.lsp.util.apply_workspace_edit(r.edit, enc)
            elseif r.command and client then
              client:exec_cmd(r.command, { bufnr = bufnr })
            end
          end
        end
      end
    end

    format_changed_lines(bufnr)
  end,
})

--- Expands the macro under the cursor using LSP code actions.
function M.expand_macro()
  vim.lsp.buf.code_action({
    filter = function(action)
      return action.title:lower():find("expand macro") ~= nil
    end,
    apply = true,
  })
end

return M
