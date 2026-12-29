local M = {}

-- Configure diagnostics globally
vim.diagnostic.config({
  severity_sort = true, -- Show highest severity diagnostic (Error over Warning) on the same line
})

local LOMBOK_CTOR_ANNOTATION_PATTERNS = {
  '@[%w_%.]*RequiredArgsConstructor%f[^%w_]',
  '@[%w_%.]*AllArgsConstructor%f[^%w_]',
  '@[%w_%.]*NoArgsConstructor%f[^%w_]',
  '@[%w_%.]*Data%f[^%w_]',
  '@[%w_%.]*Value%f[^%w_]',
  '@[%w_%.]*Builder%f[^%w_]',
  '@[%w_%.]*SuperBuilder%f[^%w_]',
}

local function has_lombok_ctor_annotation(text)
  if type(text) ~= 'string' or text == '' then
    return false
  end
  for _, pat in ipairs(LOMBOK_CTOR_ANNOTATION_PATTERNS) do
    if text:match(pat) then
      return true
    end
  end
  return false
end

local function is_jdtls_lombok_flexible_ctor_false_positive(uri, diag)
  if not diag then
    return false
  end
  local is_4195411 = tostring(diag.code or '') == '4195411'
    or (type(diag.message) == 'string' and diag.message:find('Flexible Constructor Bodies', 1, true) ~= nil)
  if not is_4195411 then
    return false
  end

  local start_line = diag.range and diag.range.start and diag.range.start.line
  if type(start_line) ~= 'number' or start_line < 0 then
    return false
  end

  local lines = nil
  if type(uri) == 'string' and uri ~= '' then
    local bufnr = vim.uri_to_bufnr(uri)
    if bufnr and vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) then
      local from = math.max(0, start_line - 10)
      lines = vim.api.nvim_buf_get_lines(bufnr, from, start_line + 2, false)
      local target_line = vim.api.nvim_buf_get_lines(bufnr, start_line, start_line + 1, false)[1] or ''
      if has_lombok_ctor_annotation(target_line) then
        return true
      end
      -- Also handle when ECJ anchors the diagnostic on the annotated class header line
      if target_line:match('%f[%w_]class%s+[%w_]') or target_line:match('%f[%w_]enum%s+[%w_]') then
        return has_lombok_ctor_annotation(table.concat(lines, '\n'))
      end
      return false
    elseif uri:sub(1, 7) == 'file://' then
      local filepath = vim.uri_to_fname(uri)
      local ok, disk_lines = pcall(vim.fn.readfile, filepath, '', start_line + 2)
      if ok and type(disk_lines) == 'table' then
        local target_line = disk_lines[start_line + 1] or ''
        if has_lombok_ctor_annotation(target_line) then
          return true
        end
        if target_line:match('%f[%w_]class%s+[%w_]') or target_line:match('%f[%w_]enum%s+[%w_]') then
          local slice = {}
          for idx = math.max(1, start_line - 9), math.min(#disk_lines, start_line + 1) do
            table.insert(slice, disk_lines[idx])
          end
          return has_lombok_ctor_annotation(table.concat(slice, '\n'))
        end
      end
    end
  end

  return false
end

-- Filter known Eclipse JDT 3.48+ / Lombok false-positive Java 25 constructor diagnostic (eclipse.jdt.ls#3930)
local original_publish_diagnostics = vim.lsp.handlers["textDocument/publishDiagnostics"]
vim.lsp.handlers["textDocument/publishDiagnostics"] = function(err, result, ctx, config)
  if result and type(result.diagnostics) == 'table' and #result.diagnostics > 0 then
    local client = ctx and ctx.client_id and vim.lsp.get_client_by_id(ctx.client_id)
    if not client or client.name == 'jdtls' then
      local filtered = nil
      for i, diag in ipairs(result.diagnostics) do
        if is_jdtls_lombok_flexible_ctor_false_positive(result.uri, diag) then
          if not filtered then
            filtered = {}
            for j = 1, i - 1 do
              table.insert(filtered, result.diagnostics[j])
            end
          end
        elseif filtered then
          table.insert(filtered, diag)
        end
      end
      if filtered then
        result = vim.tbl_extend('force', result, { diagnostics = filtered })
      end
    end
  end
  if original_publish_diagnostics then
    return original_publish_diagnostics(err, result, ctx, config)
  end
end

-- Silently handle and ignore LSP signature help RPC errors (such as Java's ClassCastException)
local original_sig_help_handler = vim.lsp.handlers["textDocument/signatureHelp"]
vim.lsp.handlers["textDocument/signatureHelp"] = function(err, result, ctx, config)
  if err then
    -- Suppress all signatureHelp errors to avoid annoying popups/messages
    return
  end
  if not result or not result.signatures or #result.signatures == 0 then
    local ok_luabind, luabind = pcall(require, 'user.luabind')
    if ok_luabind then
      local luabind_res = luabind.get_signature_help(ctx and ctx.bufnr or 0)
      if luabind_res then
        result = luabind_res
      end
    end
  end
  if original_sig_help_handler then
    original_sig_help_handler(err, result, ctx, config)
  else
    if not result or not result.signatures or #result.signatures == 0 then
      if config and config.silent == false then
        vim.notify('No signature help available')
      end
      return
    end
    local bufnr = ctx and ctx.bufnr or vim.api.nvim_get_current_buf()
    local client = ctx and ctx.client_id and vim.lsp.get_client_by_id(ctx.client_id)
    local triggers = client
      and vim.tbl_get(client.server_capabilities, 'signatureHelpProvider', 'triggerCharacters')
    local ft = vim.bo[bufnr].filetype
    local lines, hl = vim.lsp.util.convert_signature_help_to_markdown_lines(result, ft, triggers)
    if not lines or vim.tbl_isempty(lines) then
      if config and config.silent == false then
        vim.notify('No signature help available')
      end
      return
    end
    local preview_opts = vim.tbl_extend('keep', config or {}, {
      border = 'rounded',
      focus_id = ctx and ctx.method or 'textDocument/signatureHelp',
    })
    local fbuf = vim.lsp.util.open_floating_preview(lines, 'markdown', preview_opts)
    if hl and fbuf then
      local sig_ns = vim.api.nvim_create_namespace('user_lsp_signature_help')
      vim.api.nvim_buf_set_extmark(fbuf, sig_ns, hl[1], hl[2], {
        end_row = hl[3],
        end_col = hl[4],
        hl_group = 'LspSignatureActiveParameter',
        strict = false,
      })
    end
  end
end

local function buf_map(bufnr, mode, lhs, rhs, desc)
  vim.keymap.set(mode, lhs, rhs, {
    buffer = bufnr,
    silent = true,
    desc = desc,
  })
end

local function organize_imports()
  vim.lsp.buf.code_action({
    apply = true,
    context = {
      only = { 'source.organizeImports' },
      diagnostics = {},
    },
  })
end

local function supports_document_formatting(client)
  return client.server_capabilities
    and client.server_capabilities.documentFormattingProvider
end

local function supports_range_formatting(client)
  if client.supports_method and client:supports_method('textDocument/rangeFormatting') then
    return true
  end

  return client.server_capabilities
    and client.server_capabilities.documentRangeFormattingProvider
end

local function get_visual_range(bufnr)
  local start_pos = vim.fn.getpos("'<")
  local end_pos = vim.fn.getpos("'>")
  local start_row = start_pos[2] - 1
  local start_col = math.max(start_pos[3] - 1, 0)
  local end_row = end_pos[2] - 1
  local end_col = math.max(end_pos[3], 0)

  if start_row < 0 or end_row < 0 then
    return nil
  end

  if start_row > end_row or (start_row == end_row and start_col > end_col) then
    start_row, end_row = end_row, start_row
    start_col, end_col = end_col, start_col
  end

  local visual_mode = vim.fn.visualmode()
  if visual_mode == 'V' then
    start_col = 0
    end_col = #vim.api.nvim_buf_get_lines(bufnr, end_row, end_row + 1, false)[1]
  end

  return {
    start = { start_row, start_col },
    ['end'] = { end_row, end_col },
  }
end

local function jump_to_current_class_definition()
  local ok, ts_utils = pcall(require, 'nvim-treesitter.ts_utils')
  local parser = nil
  if ok then
    local success, p = pcall(vim.treesitter.get_parser, 0)
    if success then
      parser = p
    end
  end

  local target_types = {
    class_declaration = true,
    class_definition = true,
    interface_declaration = true,
    enum_declaration = true,
    record_declaration = true,
    struct_specifier = true,
    struct_declaration = true,
    trait_declaration = true,
    type_declaration = true,
  }

  local found_node = nil
  if parser then
    local tree = parser:parse()[1]
    if tree then
      local root = tree:root()
      local function traverse(node)
        if found_node then return end
        local type = node:type()
        if target_types[type] then
          for child in node:iter_children() do
            if child:type() == 'identifier' or child:type() == 'type_identifier' then
              found_node = child
              return
            end
          end
          found_node = node
          return
        end
        for child in node:iter_children() do
          traverse(child)
          if found_node then return end
        end
      end
      traverse(root)
    end
  end

  if found_node then
    local start_row, start_col, _, _ = found_node:range()
    vim.api.nvim_win_set_cursor(0, { start_row + 1, start_col })
  else
    -- Fallback to regex search
    local line_count = vim.api.nvim_buf_line_count(0)
    for i = 1, line_count do
      local line = vim.api.nvim_buf_get_lines(0, i - 1, i, false)[1]
      if line:match("%f[%w]class%s+[%w_]+") or
         line:match("%f[%w]interface%s+[%w_]+") or
         line:match("%f[%w]enum%s+[%w_]+") or
         line:match("%f[%w]record%s+[%w_]+") or
         line:match("%f[%w]struct%s+[%w_]+") or
         line:match("%f[%w]trait%s+[%w_]+") or
         line:match("%f[%w]type%s+[%w_]+") then
        vim.api.nvim_win_set_cursor(0, { i, 0 })
        return
      end
    end
    vim.notify("Could not find class definition", vim.log.levels.WARN)
  end
end

local function jump_to_class()
  vim.ui.input({ prompt = 'Class: ' }, function(input)
    local query = vim.trim(input or '')
    if query == '' then
      return
    end

    local responses = vim.lsp.buf_request_sync(0, 'workspace/symbol', {
      query = query,
    }, 2000)
    local matches = {}
    local wanted = query:lower()
    local class_kinds = {
      [vim.lsp.protocol.SymbolKind.Class] = true,
      [vim.lsp.protocol.SymbolKind.Interface] = true,
      [vim.lsp.protocol.SymbolKind.Enum] = true,
      [vim.lsp.protocol.SymbolKind.Struct] = true,
    }

    for _, response in pairs(responses or {}) do
      for _, item in ipairs(response.result or {}) do
        local name = item.name or ''
        local simple_name = name:match('([%w_$]+)$') or name
        local lowered_name = name:lower()
        local lowered_simple = simple_name:lower()
        if class_kinds[item.kind] and (
          lowered_simple == wanted
          or lowered_name == wanted
          or lowered_simple:find(wanted, 1, true) == 1
          or lowered_name:find(wanted, 1, true) ~= nil
        ) then
          table.insert(matches, item)
        end
      end
    end

    table.sort(matches, function(left, right)
      return (left.name or '') < (right.name or '')
    end)

    if #matches == 0 then
      vim.notify('No matching class found for: ' .. query, vim.log.levels.INFO)
      return
    end

    local encoding = 'utf-16'
    local clients = vim.lsp.get_clients({ bufnr = 0 })
    if clients[1] and clients[1].offset_encoding then
      encoding = clients[1].offset_encoding
    end

    local function jump(item)
      local location = item.location
      if location and location.uri and location.range then
        vim.lsp.util.show_document(location, encoding, { reuse_win = true, focus = true })
        return
      end
      if location and location.targetUri and location.targetRange then
        vim.lsp.util.show_document({
          uri = location.targetUri,
          range = location.targetRange,
        }, encoding, { reuse_win = true, focus = true })
      end
    end

    if #matches == 1 then
      jump(matches[1])
      return
    end

    vim.ui.select(matches, {
      prompt = 'Jump to class',
      format_item = function(item)
        local container = item.containerName and item.containerName ~= '' and (' — ' .. item.containerName) or ''
        return (item.name or '<unknown>') .. container
      end,
    }, function(choice)
      if choice then
        jump(choice)
      end
    end)
  end)
end

local function format_visual_selection()
  local range = get_visual_range(0)
  if not range then
    vim.notify('No visual selection available for formatting.', vim.log.levels.WARN)
    return
  end

  vim.lsp.buf.format({
    async = true,
    range = range,
  })
end

local function extract_field_refactoring(is_visual)
  if is_visual then
    vim.cmd('normal! \27')
  end
  vim.lsp.buf.code_action({
    apply = true,
    context = {
      only = { 'refactor.extract' },
      diagnostics = {},
    },
    filter = function(action)
      local title = (action.title or ''):lower()
      return title:find('field') ~= nil
    end,
  })
end

local function run_main_class()
  local jdtls_dap = require('jdtls.dap')
  jdtls_dap.setup_dap_main_class_configs({
    on_ready = function()
      require('dap').continue()
    end,
  })
end

local function stop_main_class()
  local dap = require('dap')
  if dap.session() then
    dap.terminate()
  else
    vim.notify('No active DAP session to stop.', vim.log.levels.INFO)
  end
end

local function toggle_dap_repl()
  local dap = require('dap')
  dap.repl.toggle()
end

local function view_test_report()
  local ok, junit = pcall(require, 'jdtls.junit')
  if ok then
    local bufnr = vim.api.nvim_get_current_buf()
    junit.mk_test_results(bufnr)
  else
    vim.notify('jdtls.junit module not available.', vim.log.levels.WARN)
  end
end

local function change_java_runtime()
  local ok, user_java = pcall(require, 'user.java')
  if not ok then
    vim.notify('user.java module not available.', vim.log.levels.WARN)
    return
  end

  local runtimes = user_java.get_runtimes()
  if not runtimes or #runtimes == 0 then
    vim.notify('No Java runtimes detected.', vim.log.levels.WARN)
    return
  end

  vim.ui.select(runtimes, {
    prompt = 'Select Java runtime',
    format_item = function(item)
      local marker = item.default and ' (current)' or ''
      return item.name .. ' — ' .. item.path .. marker
    end,
  }, function(choice)
    if choice and user_java.set_default_runtime(choice) then
      vim.notify('Switched active Java runtime to: ' .. choice.name .. ' (' .. choice.path .. ')', vim.log.levels.INFO)
    end
  end)
end

local function attach_java_keymaps(bufnr)
  local jdtls = require('jdtls')

  buf_map(bufnr, 'n', '<leader>jo', organize_imports, 'Java: Organize imports')
  buf_map(bufnr, 'n', '<leader>jv', jdtls.extract_variable, 'Java: Extract variable')
  buf_map(bufnr, 'v', '<leader>jv', '<ESC><cmd>lua require("jdtls").extract_variable(true)<CR>', 'Java: Extract variable')
  buf_map(bufnr, 'n', '<leader>jV', jdtls.extract_variable_all, 'Java: Extract variable (all)')
  buf_map(bufnr, 'v', '<leader>jV', '<ESC><cmd>lua require("jdtls").extract_variable_all(true)<CR>', 'Java: Extract variable (all)')
  buf_map(bufnr, 'n', '<leader>jc', jdtls.extract_constant, 'Java: Extract constant')
  buf_map(bufnr, 'v', '<leader>jc', '<ESC><cmd>lua require("jdtls").extract_constant(true)<CR>', 'Java: Extract constant')
  buf_map(bufnr, 'n', '<leader>jm', jdtls.extract_method, 'Java: Extract method')
  buf_map(bufnr, 'v', '<leader>jm', '<ESC><cmd>lua require("jdtls").extract_method(true)<CR>', 'Java: Extract method')
  buf_map(bufnr, 'n', '<leader>jf', function() extract_field_refactoring(false) end, 'Java: Extract field')
  buf_map(bufnr, 'v', '<leader>jf', function() extract_field_refactoring(true) end, 'Java: Extract field')
  buf_map(bufnr, 'n', '<leader>jr', run_main_class, 'Java: Run main')
  buf_map(bufnr, 'n', '<leader>js', stop_main_class, 'Java: Stop main')
  buf_map(bufnr, 'n', '<leader>jl', toggle_dap_repl, 'Java: Toggle runner logs')
  buf_map(bufnr, 'n', '<leader>jtc', jdtls.test_class, 'Java: Run test class')
  buf_map(bufnr, 'n', '<leader>jtm', jdtls.test_nearest_method, 'Java: Run test method')
  buf_map(bufnr, 'n', '<leader>jtr', view_test_report, 'Java: View last test report')
  buf_map(bufnr, 'n', '<leader>jj', change_java_runtime, 'Java: Change runtime')
  buf_map(bufnr, 'n', '<leader>ji', M.override_methods, 'Java: Override/Implement methods')
  buf_map(bufnr, 'n', '<leader>jg', function() require('user.java_class_search').search() end, 'Java: Find class (project + JAR)')
end

function M.jdtls_settings()
  return {
    java = {
      eclipse = {
        downloadSources = true,
      },
      maven = {
        downloadSources = true,
      },
      contentProvider = {
        preferred = 'fernflower',
      },
      configuration = {
        updateBuildConfiguration = 'automatic',
      },
      implementationsCodeLens = {
        enabled = true,
      },
      referencesCodeLens = {
        enabled = true,
      },
      signatureHelp = {
        enabled = true,
      },
      debug = {
        settings = {
          stepping = {
            skipClasses = {
              '$JDK',
              '$Libraries',
              'org.springframework.*',
              'sun.*',
              'jdk.*',
              'com.sun.*',
            },
            skipConstructors = false,
            skipStaticInitializers = true,
            skipSynthetics = true,
          },
          stepFilters = {
            skipClasses = {
              '$JDK',
              '$Libraries',
              'org.springframework.*',
              'sun.*',
              'jdk.*',
              'com.sun.*',
            },
            skipConstructors = false,
            skipStaticInitializers = true,
            skipSynthetics = true,
          },
        },
      },
    },
  }
end

function M.override_methods()
  local bufnr = vim.api.nvim_get_current_buf()
  local cursor = vim.api.nvim_win_get_cursor(0)
  local client = vim.lsp.get_clients({ bufnr = bufnr, name = 'jdtls' })[1]
  local position_encoding = client and client.offset_encoding or 'utf-16'
  local params = vim.lsp.util.make_range_params(0, position_encoding)
  params.context = {
    diagnostics = vim.diagnostic.get(bufnr, { lnum = cursor[1] - 1 }),
  }
  vim.lsp.buf_request(0, 'textDocument/codeAction', params, function(err, result, ctx, config)
    if err then
      vim.notify('Failed to fetch override actions: ' .. err.message, vim.log.levels.WARN)
      return
    end

    if not result then
      return
    end

    for _, action in ipairs(result) do
      local title = action.title or ""
      if title:match("Override/Implement Methods") or title:match("override/implement") then
        local action_client = vim.lsp.get_client_by_id(ctx.client_id)
        if action_client then
          local cmd = action.command or action
          if type(cmd) == "table" and cmd.command then
            local cmd_name = cmd.command
            local local_fn = action_client.commands and action_client.commands[cmd_name]
            if not local_fn and vim.lsp.commands then
              local_fn = vim.lsp.commands[cmd_name]
            end

            if local_fn then
              local command_params = params
              if type(cmd.arguments) == 'table' and type(cmd.arguments[1]) == 'table' then
                command_params = cmd.arguments[1]
              end
              local_fn(cmd.arguments, {
                client_id = ctx.client_id,
                bufnr = ctx.bufnr or bufnr,
                method = ctx.method,
                params = command_params,
                version = ctx.version,
              })
            elseif action_client.exec_cmd then
              action_client:exec_cmd(cmd, { bufnr = ctx.bufnr or bufnr })
            else
              action_client:request('workspace/executeCommand', cmd, function(exec_err, exec_res)
                if exec_err then
                  vim.notify("Error executing override: " .. exec_err.message, vim.log.levels.WARN)
                end
              end, 0)
            end
          else
            if action.edit then
              vim.lsp.util.apply_workspace_edit(action.edit, action_client.offset_encoding or position_encoding)
            end
          end
        end
        return
      end
    end
    vim.notify("Override/Implement Methods code action not found at cursor position", vim.log.levels.WARN)
  end)
end

function M.on_attach(client, bufnr)
  local builtin = require('telescope.builtin')
  local ok_user_java, user_java = pcall(require, 'user.java')

  if client.name == 'jdtls' and ok_user_java then
    buf_map(bufnr, 'n', '<C-]>', function()
      user_java.smart_goto_definition_or_impl(bufnr)
    end, 'Go to Implementation (for project interface) or Definition')
  else
    buf_map(bufnr, 'n', '<C-]>', vim.lsp.buf.definition, 'Go to Definition')
  end
  buf_map(bufnr, 'n', 'gd', vim.lsp.buf.definition, 'Go to Definition')
  buf_map(bufnr, 'n', 'gr', function()
    require('telescope.builtin').lsp_references({
      include_declaration = true,
      show_line = true,
    })
  end, 'Go to References (with preview)')
  buf_map(bufnr, 'n', 'gD', vim.lsp.buf.declaration, 'Go to Declaration')
  buf_map(bufnr, 'n', 'K', vim.lsp.buf.hover, 'Hover')
  buf_map(bufnr, 'n', 'ff', vim.lsp.buf.code_action, 'Code Action')
  buf_map(bufnr, 'n', '<leader>rn', vim.lsp.buf.rename, 'Rename')

  buf_map(bufnr, 'n', '<leader>ld', vim.lsp.buf.definition, 'LSP: Go to definition')
  buf_map(bufnr, 'n', '<leader>lD', vim.lsp.buf.declaration, 'LSP: Go to declaration')
  buf_map(bufnr, 'n', '<leader>lr', function()
    require('telescope.builtin').lsp_references({
      include_declaration = true,
      show_line = false,
      previewer = (function()
        local p = require('telescope.config').values.qflist_previewer({
          include_declaration = true,
          show_line = false,
        })
        local original_preview = p.preview
        p.preview = function(self, entry, status)
          original_preview(self, entry, status)
          if entry and entry.lnum and entry.col then
            local p_bufnr = self.state.bufnr
            if p_bufnr and vim.api.nvim_buf_is_valid(p_bufnr) then
              vim.schedule(function()
                if not vim.api.nvim_buf_is_valid(p_bufnr) then return end
                local lines = vim.api.nvim_buf_get_lines(p_bufnr, entry.lnum - 1, entry.lnum, false)
                local line = lines[1]
                if line then
                  local col = entry.col
                  local sub = line:sub(col)
                  local word = sub:match("^[%w_]+")
                  local word_len = word and #word or 1
                  local ns = vim.api.nvim_create_namespace("telescope_lsp_ref_highlight")
                  vim.api.nvim_buf_clear_namespace(p_bufnr, ns, 0, -1)
                  vim.api.nvim_buf_set_extmark(p_bufnr, ns, entry.lnum - 1, col - 1, {
                    end_col = col - 1 + word_len,
                    hl_group = "TelescopePreviewMatch",
                    strict = false,
                  })
                end
              end)
            end
          end
        end
        return p
      end)(),
    })
  end, 'LSP: Go to references (with preview)')
  buf_map(bufnr, 'n', '<leader>li', vim.lsp.buf.implementation, 'LSP: Go to implementation')
  buf_map(bufnr, 'n', '<leader>lc', jump_to_class, 'LSP: Jump to class')
  buf_map(bufnr, 'n', '<leader>lC', jump_to_current_class_definition, 'LSP: Jump to current class definition')
  buf_map(bufnr, 'n', '<leader>lt', vim.lsp.buf.type_definition, 'LSP: Go to type definition')
  buf_map(bufnr, 'n', '<leader>lh', vim.lsp.buf.hover, 'LSP: Hover')
  buf_map(bufnr, 'n', '<leader>la', vim.lsp.buf.code_action, 'LSP: Code action')
  buf_map(bufnr, 'n', '<leader>lR', vim.lsp.buf.rename, 'LSP: Rename')
  buf_map(bufnr, 'n', '<leader>ls', builtin.lsp_document_symbols, 'LSP: Document symbols')
  buf_map(bufnr, 'n', '<leader>lS', builtin.lsp_dynamic_workspace_symbols, 'LSP: Workspace symbols')
  local function jump_diagnostic(count)
    if vim.diagnostic.jump then
      vim.diagnostic.jump({
        count = count,
        on_jump = function(_, diag_bufnr)
          vim.diagnostic.open_float({
            bufnr = diag_bufnr,
            scope = 'cursor',
            focus = false,
          })
        end,
      })
    elseif count > 0 then
      vim.diagnostic.goto_next()
    else
      vim.diagnostic.goto_prev()
    end
  end

  buf_map(bufnr, 'n', '<leader>le', vim.diagnostic.open_float, 'LSP: Line diagnostics')
  buf_map(bufnr, 'n', '<leader>ln', function() jump_diagnostic(1) end, 'LSP: Next diagnostic')
  buf_map(bufnr, 'n', '<leader>lp', function() jump_diagnostic(-1) end, 'LSP: Previous diagnostic')

  if supports_document_formatting(client) then
    buf_map(bufnr, 'n', '<leader>lf', function()
      vim.lsp.buf.format({ async = true })
    end, 'LSP: Format buffer')
  end

  if supports_range_formatting(client) then
    buf_map(bufnr, 'x', '<leader>lf', format_visual_selection, 'LSP: Format selection')
  end

  if client.name == 'jdtls' then
    require('jdtls').setup_dap({ hotcodereplace = 'auto' })
    attach_java_keymaps(bufnr)
    if ok_user_java then
      buf_map(bufnr, 'n', '<M-y>', function()
        user_java.toggle_interface_implementation(bufnr)
      end, 'Java: Toggle interface/implementation')
      buf_map(bufnr, 'n', '<leader>oh', function()
        user_java.toggle_interface_implementation(bufnr)
      end, 'Java: Toggle interface/implementation')
    end
  end

  if client.name == 'lua_ls' then
    require('user.luabind').attach_to_buffer(bufnr)
  end

  if ok_user_java then
    user_java.attach_mapper_keymaps(bufnr)
  end
end

function M.lua_ls_config(capabilities)
  local luabind = require('user.luabind')
  return {
    capabilities = capabilities,
    settings = {
      Lua = {
        runtime = {
          version = 'LuaJIT',
        },
        diagnostics = {
          globals = { 'vim' },
        },
        workspace = {
          checkThirdParty = false,
          library = {
            vim.env.VIMRUNTIME,
          },
        },
        telemetry = {
          enable = false,
        },
      },
    },
    on_attach = function(client, bufnr)
      M.on_attach(client, bufnr)
      luabind.attach_to_buffer(bufnr)
    end,
    on_new_config = function(new_config, new_root_dir)
      luabind.setup_lua_ls_workspace(new_config, new_root_dir)
    end,
  }
end

return M
