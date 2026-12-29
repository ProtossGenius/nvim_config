local support = dofile(vim.fn.stdpath('config') .. '/test/spec_support.lua')
package.loaded['telescope.builtin'] = {
  lsp_document_symbols = function() end,
  lsp_dynamic_workspace_symbols = function() end,
}
local user_lsp = require('user.lsp')

local original_format = vim.lsp.buf.format
local format_calls = {}

vim.lsp.buf.format = function(opts)
  table.insert(format_calls, opts)
end

support.reset({
  'first line',
  'second line',
  'third line',
}, 'lua', 'lua')

local fake_client = {
  name = 'fake-lsp',
  server_capabilities = {
    documentFormattingProvider = true,
  },
  supports_method = function(_, method)
    return method == 'textDocument/rangeFormatting'
  end,
}

user_lsp.on_attach(fake_client, 0)

support.expect_equal('lsp normal format mapping desc', vim.fn.maparg('<leader>lf', 'n', false, true).desc, 'LSP: Format buffer')
support.expect_equal('lsp visual format mapping desc', vim.fn.maparg('<leader>lf', 'x', false, true).desc, 'LSP: Format selection')
support.expect_equal('lsp class jump mapping desc', vim.fn.maparg('<leader>lc', 'n', false, true).desc, 'LSP: Jump to class')
support.expect_equal('leader j prefix has no direct mapping', vim.fn.maparg('<leader>j', 'n', false, true), {})
support.expect_equal('leader l prefix has no direct mapping', vim.fn.maparg('<leader>l', 'n', false, true), {})

local fake_jdtls_client = {
  name = 'jdtls',
  server_capabilities = {},
  supports_method = function()
    return false
  end,
}

user_lsp.on_attach(fake_jdtls_client, 0)
support.expect_equal('java override mapping desc', vim.fn.maparg('<leader>ji', 'n', false, true).desc, 'Java: Override/Implement methods')
support.expect_equal('java find class mapping desc', vim.fn.maparg('<leader>jg', 'n', false, true).desc, 'Java: Find class (project + JAR)')
support.expect_equal('java visual extract variable mapping desc', vim.fn.maparg('<leader>jv', 'x', false, true).desc, 'Java: Extract variable')
support.expect_equal('java toggle interface/impl M-y mapping desc', vim.fn.maparg('<M-y>', 'n', false, true).desc, 'Java: Toggle interface/implementation')
support.expect_equal('java toggle interface/impl leader oh mapping desc', vim.fn.maparg('<leader>oh', 'n', false, true).desc, 'Java: Toggle interface/implementation')

vim.fn.setpos("'<", { 0, 1, 1, 0 })
vim.fn.setpos("'>", { 0, 2, 7, 0 })
vim.fn.maparg('<leader>lf', 'x', false, true).callback()

support.expect_equal('lsp visual format passes range', format_calls[1], {
  async = true,
  range = {
    start = { 0, 0 },
    ['end'] = { 1, 7 },
  },
})

vim.lsp.buf.format = original_format

-- Test textDocument/signatureHelp error suppression
local original_handler = vim.lsp.handlers["textDocument/signatureHelp"]
local called_with = nil
vim.lsp.handlers["textDocument/signatureHelp"] = function(err, result, ctx, config)
  called_with = { err = err, result = result }
end

package.loaded['user.lsp'] = nil
user_lsp = require('user.lsp')

local wrapper_handler = vim.lsp.handlers["textDocument/signatureHelp"]

-- Call with error, should return silently and NOT forward the call
called_with = nil
local ok, ret = pcall(wrapper_handler, { code = -32603, message = "Internal error" }, nil, nil, nil)
support.expect_true('signatureHelp error handler call succeeds', ok)
support.expect_equal('signatureHelp error is suppressed and not forwarded', called_with, nil)

-- Call without error, should forward the call
called_with = nil
wrapper_handler(nil, { signatures = {} }, nil, nil)
support.expect_true('signatureHelp normal call is forwarded', called_with ~= nil)
support.expect_equal('signatureHelp normal call payload', called_with.result, { signatures = {} })

-- Restore
vim.lsp.handlers["textDocument/signatureHelp"] = original_handler

-- Test JDTLS + Lombok Flexible Constructor Bodies (4195411) false-positive filter
local original_publish = vim.lsp.handlers["textDocument/publishDiagnostics"]
local published_diags = nil
vim.lsp.handlers["textDocument/publishDiagnostics"] = function(_, result)
  published_diags = result and result.diagnostics or nil
end

package.loaded['user.lsp'] = nil
user_lsp = require('user.lsp')
local publish_wrapper = vim.lsp.handlers["textDocument/publishDiagnostics"]

local java_test_file = vim.fn.tempname() .. '_LombokDiagTest.java'
vim.fn.writefile({
  'package com.example;',
  'import lombok.RequiredArgsConstructor;',
  '@RequiredArgsConstructor',
  'public class LombokDiagTest {',
  '  private final String name;',
  '  public LombokDiagTest() {',
  '    int x = 1;',
  '    super();',
  '  }',
  '}',
}, java_test_file)
local java_uri = vim.uri_from_fname(java_test_file)

published_diags = nil
publish_wrapper(nil, {
  uri = java_uri,
  diagnostics = {
    {
      code = '4195411',
      message = "The Java feature 'Flexible Constructor Bodies' is only available with source level 25 and above",
      range = { start = { line = 2, character = 0 }, ['end'] = { line = 2, character = 24 } },
      severity = 1,
    },
    {
      code = '4195411',
      message = "The Java feature 'Flexible Constructor Bodies' is only available with source level 25 and above",
      range = { start = { line = 7, character = 4 }, ['end'] = { line = 7, character = 12 } },
      severity = 1,
    },
  },
}, nil, nil)

support.expect_equal('lombok annotation 4195411 false positive is filtered while real constructor error remains', #(published_diags or {}), 1)
support.expect_equal('remaining 4195411 diagnostic is on real constructor line', published_diags and published_diags[1].range.start.line, 7)

vim.fn.delete(java_test_file)
vim.lsp.handlers["textDocument/publishDiagnostics"] = original_publish

support.flush()
