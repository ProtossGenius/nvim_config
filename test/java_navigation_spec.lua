local support = dofile(vim.fn.stdpath('config') .. '/test/spec_support.lua')

package.loaded['user.java'] = nil
local user_java = require('user.java')
local user_lsp = require('user.lsp')

-- ============================================================================
-- 1. Multi-module api/core root resolution when launched inside core/
-- ============================================================================
local mm_root = vim.fn.tempname()
mm_root = vim.fs.normalize(mm_root)
vim.fn.mkdir(mm_root .. '/api/src/main/java/com/demo/api', 'p')
vim.fn.mkdir(mm_root .. '/core/src/main/java/com/demo/core', 'p')
vim.fn.mkdir(mm_root .. '/core/src/main/java/com/demo/service', 'p')
vim.fn.mkdir(mm_root .. '/core/src/main/java/com/demo/service/impl', 'p')
mm_root = vim.uv.fs_realpath(mm_root) or mm_root

vim.fn.writefile({
  '<project>',
  '  <packaging>pom</packaging>',
  '  <modules>',
  '    <module>api</module>',
  '    <module>core</module>',
  '  </modules>',
  '</project>',
}, mm_root .. '/pom.xml')
vim.fn.writefile({ '<project><parent><relativePath>../pom.xml</relativePath></parent></project>' }, mm_root .. '/api/pom.xml')
vim.fn.writefile({ '<project><parent><relativePath>../pom.xml</relativePath></parent></project>' }, mm_root .. '/core/pom.xml')

local aaa_iface = mm_root .. '/core/src/main/java/com/demo/service/AAAService.java'
local bbb_iface = mm_root .. '/core/src/main/java/com/demo/service/BBBService.java'
local aaa_impl = mm_root .. '/core/src/main/java/com/demo/service/impl/AAAServiceImpl.java'
local multi_impl = mm_root .. '/core/src/main/java/com/demo/service/impl/MultiServiceImpl.java'
local caller_file = mm_root .. '/core/src/main/java/com/demo/core/CallerController.java'
local concrete_file = mm_root .. '/core/src/main/java/com/demo/core/ConcreteHelper.java'

vim.fn.writefile({
  'package com.demo.service;',
  'public interface AAAService {',
  '  String doWork(String input);',
  '}',
}, aaa_iface)

vim.fn.writefile({
  'package com.demo.service;',
  'public interface BBBService<K, V> {',
  '  V lookup(K key);',
  '}',
}, bbb_iface)

vim.fn.writefile({
  'package com.demo.service.impl;',
  'import com.demo.service.AAAService;',
  'public class AAAServiceImpl implements AAAService {',
  '  @Override',
  '  public String doWork(String input) {',
  '    return input;',
  '  }',
  '}',
}, aaa_impl)

vim.fn.writefile({
  'package com.demo.service.impl;',
  'import com.demo.service.AAAService;',
  'import com.demo.service.BBBService;',
  'public class MultiServiceImpl implements AAAService, BBBService<String, Integer> {',
  '  @Override',
  '  public String doWork(String input) { return input; }',
  '  @Override',
  '  public Integer lookup(String key) { return 1; }',
  '}',
}, multi_impl)

vim.fn.writefile({
  'package com.demo.core;',
  'public class ConcreteHelper {',
  '  public void helperRun() {}',
  '}',
}, concrete_file)

vim.fn.writefile({
  'package com.demo.core;',
  'import com.demo.service.AAAService;',
  'public class CallerController {',
  '  private AAAService aaaService;',
  '  private ConcreteHelper helper;',
  '  public void handle() {',
  '    aaaService.doWork("hi");',
  '    helper.helperRun();',
  '  }',
  '}',
}, caller_file)

local saved_initial_cwd = _G.initial_cwd
_G.initial_cwd = mm_root .. '/core'
support.expect_equal(
  'project_root climbs from core/ subdir to parent aggregator pom even without .git/.root',
  vim.fs.normalize(user_java.project_root(caller_file)),
  vim.fs.normalize(mm_root)
)
_G.initial_cwd = saved_initial_cwd

-- ============================================================================
-- 2. <M-y> / <leader>oh Interface <-> Implementation toggle & floating picker
-- ============================================================================
local original_get_clients = vim.lsp.get_clients
local original_ui_select = vim.ui.select

-- Test 2a: Unique implementation (remove MultiServiceImpl temporarily so AAAService has 1 unique impl)
os.remove(multi_impl)

vim.cmd('edit ' .. vim.fn.fnameescape(aaa_iface))
vim.bo.filetype = 'java'
vim.api.nvim_win_set_cursor(0, { 3, 9 }) -- on doWork
user_java.toggle_interface_implementation(0)
support.expect_equal(
  'toggle from AAAService with unique impl jumps directly to AAAServiceImpl',
  vim.fs.normalize(vim.api.nvim_buf_get_name(0)),
  vim.fs.normalize(aaa_impl)
)
support.expect_equal('toggle lands on implementing method doWork line', vim.api.nvim_win_get_cursor(0)[1], 5)

-- Test 2b: From single-interface implementation back to AAAService
user_java.toggle_interface_implementation(0)
support.expect_equal(
  'toggle from AAAServiceImpl with single interface jumps directly back to AAAService',
  vim.fs.normalize(vim.api.nvim_buf_get_name(0)),
  vim.fs.normalize(aaa_iface)
)

-- Test 2c: Class implementing multiple interfaces pops up floating selector window
vim.fn.writefile({
  'package com.demo.service.impl;',
  'import com.demo.service.AAAService;',
  'import com.demo.service.BBBService;',
  'public class MultiServiceImpl implements AAAService, BBBService<String, Integer> {',
  '  @Override',
  '  public String doWork(String input) { return input; }',
  '  @Override',
  '  public Integer lookup(String key) { return 1; }',
  '}',
}, multi_impl)

local select_prompts = {}
local select_items_seen = {}
vim.ui.select = function(items, opts, on_choice)
  table.insert(select_prompts, opts and opts.prompt or '')
  local labels = {}
  for _, it in ipairs(items) do
    table.insert(labels, opts.format_item and opts.format_item(it) or tostring(it))
  end
  select_items_seen = labels
  -- Choose the 2nd interface: BBBService<String, Integer>
  on_choice(items[2], 2)
end

vim.cmd('edit ' .. vim.fn.fnameescape(multi_impl))
vim.bo.filetype = 'java'
vim.api.nvim_win_set_cursor(0, { 8, 17 }) -- on lookup()
user_java.toggle_interface_implementation(0)

support.expect_equal('multi-interface class opens interface selector window', #select_prompts, 1)
support.expect_equal('multi-interface selector lists both interfaces', select_items_seen, {
  'AAAService',
  'BBBService<String, Integer>',
})
support.expect_equal(
  'picking 2nd interface jumps to BBBService.java',
  vim.fs.normalize(vim.api.nvim_buf_get_name(0)),
  vim.fs.normalize(bbb_iface)
)
support.expect_equal('lands on lookup method in BBBService', vim.api.nvim_win_get_cursor(0)[1], 3)

-- ============================================================================
-- 3. <C-]> prioritizes AAAServiceImpl over AAAService interface (ignoring virtual stubs)
-- ============================================================================
vim.ui.select = original_ui_select

local mock_jdtls_client = {
  id = 99,
  name = 'jdtls',
  offset_encoding = 'utf-16',
  server_capabilities = {},
  supports_method = function() return true end,
  request = function(_, method, params, cb)
    local line0 = params.position.line
    if method == 'textDocument/definition' then
      if line0 == 6 then
        -- aaaService.doWork("hi") -> definition points to AAAService.java line 3 (0-indexed 2)
        cb(nil, {
          uri = vim.uri_from_fname(aaa_iface),
          range = { start = { line = 2, character = 9 }, ['end'] = { line = 2, character = 15 } },
        })
      else
        -- helper.helperRun() -> definition points to ConcreteHelper.java line 3 (0-indexed 2)
        cb(nil, {
          uri = vim.uri_from_fname(concrete_file),
          range = { start = { line = 2, character = 14 }, ['end'] = { line = 2, character = 23 } },
        })
      end
    elseif method == 'textDocument/implementation' then
      -- Return a virtual .mybatis-xml-nvim stub AND real AAAServiceImpl (unique real impl)
      cb(nil, {
        {
          uri = 'file://' .. mm_root .. '/.mybatis-xml-nvim/VirtualStub.java',
          range = { start = { line = 0, character = 0 }, ['end'] = { line = 0, character = 0 } },
        },
        {
          uri = vim.uri_from_fname(aaa_impl),
          range = { start = { line = 4, character = 16 }, ['end'] = { line = 4, character = 22 } },
        },
      })
    end
  end,
}

vim.lsp.get_clients = function(opts)
  if opts and opts.name == 'jdtls' then
    return { mock_jdtls_client }
  end
  return original_get_clients(opts)
end

vim.cmd('edit ' .. vim.fn.fnameescape(caller_file))
vim.bo.filetype = 'java'
user_lsp.on_attach(mock_jdtls_client, 0)

-- Place cursor on line 7 (`aaaService.doWork("hi");`) and invoke <C-]>
vim.api.nvim_win_set_cursor(0, { 7, 16 })
local ctrl_bracket_map = vim.fn.maparg('<C-]>', 'n', false, true)
support.expect_true('Java buffer has smart <C-]> callback', type(ctrl_bracket_map.callback) == 'function')
ctrl_bracket_map.callback()

support.expect_equal(
  '<C-]> on AAAService method jumps directly to AAAServiceImpl instead of AAAService interface',
  vim.fs.normalize(vim.api.nvim_buf_get_name(0)),
  vim.fs.normalize(aaa_impl)
)
support.expect_equal('<C-]> lands on AAAServiceImpl#doWork line', vim.api.nvim_win_get_cursor(0)[1], 5)

-- Verify SPC l d (<leader>ld) keeps standard definition mapping
vim.cmd('edit ' .. vim.fn.fnameescape(caller_file))
user_lsp.on_attach(mock_jdtls_client, 0)
local spc_ld_map = vim.fn.maparg('<leader>ld', 'n', false, true)
support.expect_equal('SPC l d keeps standard Go to definition desc', spc_ld_map.desc, 'LSP: Go to definition')

-- Place cursor on line 8 (`helper.helperRun();`) -> concrete class jumps directly to definition
vim.api.nvim_win_set_cursor(0, { 8, 12 })
ctrl_bracket_map = vim.fn.maparg('<C-]>', 'n', false, true)
ctrl_bracket_map.callback()
support.expect_equal(
  '<C-]> on concrete class method jumps directly to ConcreteHelper definition',
  vim.fs.normalize(vim.api.nvim_buf_get_name(0)),
  vim.fs.normalize(concrete_file)
)

vim.lsp.get_clients = original_get_clients
vim.ui.select = original_ui_select
vim.fn.delete(mm_root, 'rf')

support.flush()
