local support = dofile(vim.fn.stdpath('config') .. '/test/spec_support.lua')
local scratchpad = require('user.scratchpad')

-- 1. Mock a buffer and test scratchpad opening, quirky filename, and .gitignore auto-exclusion
local temp_dir = vim.fn.tempname()
vim.fn.mkdir(temp_dir, 'p')
temp_dir = vim.uv.fs_realpath(temp_dir) or vim.fs.normalize(temp_dir)
vim.fn.writefile({ '' }, temp_dir .. '/.root')
vim.fn.writefile({ 'target/' }, temp_dir .. '/.gitignore')

local mock_java_file = temp_dir .. '/Main.java'
vim.fn.writefile({
  'package com.example.test;',
  'public class Main {}'
}, mock_java_file)

-- Open the mock file in buffer
vim.cmd('edit ' .. vim.fn.fnameescape(mock_java_file))

-- Open scratchpad
scratchpad.open_scratchpad()

-- Check that a new buffer with distinctive stem was created and is active
local current_buf = vim.api.nvim_get_current_buf()
local current_name = vim.api.nvim_buf_get_name(current_buf)
local expected_suffix = scratchpad.SCRATCH_STEM .. '%.java$'
support.expect_true('Scratchpad buffer uses distinctive quirky filename', current_name:find(expected_suffix) ~= nil)

-- Verify .gitignore automatically received the exclusion pattern once
local gitignore_lines = vim.fn.readfile(temp_dir .. '/.gitignore')
local pattern_count = 0
for _, line in ipairs(gitignore_lines) do
  if vim.trim(line) == scratchpad.SCRATCH_GITIGNORE_PATTERN then
    pattern_count = pattern_count + 1
  end
end
support.expect_equal('Scratchpad pattern added to .gitignore', pattern_count, 1)

-- Verify that the temporary class file was written to disk with correct package & class name
local scratch_content = table.concat(vim.api.nvim_buf_get_lines(current_buf, 0, -1, false), '\n')
support.expect_true('Scratchpad package is correct', scratch_content:find('package com%.example%.test;') ~= nil)
support.expect_true('Scratchpad class matches distinctive stem', scratch_content:find('public class ' .. scratchpad.SCRATCH_STEM, 1, true) ~= nil)

-- 2. Test inline execution and result appending
vim.api.nvim_buf_set_lines(current_buf, 9, 10, false, { '        System.out.println("Hello from Scratchpad!");' })
vim.cmd('write')

local run_scratchpad = scratchpad._test_run
run_scratchpad(current_buf, current_name, 'java')

local updated_content = table.concat(vim.api.nvim_buf_get_lines(current_buf, 0, -1, false), '\n')
support.expect_true('Scratchpad contains output comment start', updated_content:find('/%*', 1, false) ~= nil)
support.expect_true('Scratchpad contains output start marker', updated_content:find('============ output start ===============', 1, true) ~= nil)
support.expect_true('Scratchpad contains actual output', updated_content:find('Hello from Scratchpad!') ~= nil)
support.expect_true('Scratchpad contains output end marker', updated_content:find('============ output end =================', 1, true) ~= nil)
support.expect_true('Scratchpad contains output comment end', updated_content:find('%*/') ~= nil)

-- 3. Test Java classpath resolution prefers the matching jdtls project client
local original_system = vim.fn.system
local original_get_clients = vim.lsp.get_clients
local recorded_cmd = nil
local requested_scopes = {}
local parent_dir = vim.fs.dirname(temp_dir)

vim.fn.system = function(cmd)
  if type(cmd) == 'string' then
    recorded_cmd = cmd
  end
  return 'mock output'
end

vim.lsp.get_clients = function(opts)
  if opts and opts.name == 'jdtls' then
    return {
      {
        name = 'jdtls',
        config = { root_dir = parent_dir },
        request = function(_, _, params, cb)
          if params.command == 'java.project.isTestFile' then
            cb(nil, false)
            return
          end
          if params.command == 'java.project.getClasspaths' then
            cb(nil, { classpaths = { '/cp/wrong-parent' } })
            return
          end
          cb('unexpected command', nil)
        end,
      },
      {
        name = 'jdtls',
        config = { root_dir = temp_dir },
        request = function(_, _, params, cb)
          if params.command == 'java.project.isTestFile' then
            cb(nil, false)
            return
          end
          if params.command == 'java.project.getClasspaths' then
            local opts_json = vim.json.decode(params.arguments[2])
            table.insert(requested_scopes, opts_json.scope)
            cb(nil, { classpaths = { '/cp/correct-project', '/cp/dependency' } })
            return
          end
          cb('unexpected command', nil)
        end,
      },
    }
  end

  return original_get_clients(opts)
end

run_scratchpad(current_buf, current_name, 'java')
vim.wait(1000, function()
  return recorded_cmd ~= nil
end)

vim.fn.system = original_system
vim.lsp.get_clients = original_get_clients

support.expect_true('Scratchpad uses classpath from matching jdtls client', recorded_cmd ~= nil and recorded_cmd:find('/cp/correct-project', 1, true) ~= nil)
support.expect_true('Scratchpad skips parent jdtls client classpath', recorded_cmd ~= nil and recorded_cmd:find('/cp/wrong-parent', 1, true) == nil)
support.expect_equal('Scratchpad requests runtime classpath for non-test file', requested_scopes[1], 'runtime')

-- 4. Test legacy output replacement & comment terminator escaping before closing
vim.api.nvim_buf_set_lines(current_buf, -1, -1, false, {
  '',
  '/***** result ****',
  'legacy output',
  '******** output end ******/',
})
run_scratchpad(current_buf, current_name, 'java')

local rerun_content = table.concat(vim.api.nvim_buf_get_lines(current_buf, 0, -1, false), '\n')
support.expect_true('Scratchpad rerun removes legacy output block', rerun_content:find('legacy output', 1, true) == nil)
support.expect_true('Scratchpad rerun keeps single new output marker', select(2, rerun_content:gsub('============ output start ===============', '')) == 1)

local original_system_output = vim.fn.system
vim.fn.system = function()
  return table.concat({
    'line one',
    '*/',
    '============ output end =================',
  }, '\n')
end

run_scratchpad(current_buf, current_name, 'java')
vim.fn.system = original_system_output

local safe_output_lines = vim.api.nvim_buf_get_lines(current_buf, 0, -1, false)
local safe_output_content = table.concat(safe_output_lines, '\n')
local structural_end_markers = 0
for _, line in ipairs(safe_output_lines) do
  if line == '============ output end =================' then
    structural_end_markers = structural_end_markers + 1
  end
end
support.expect_true('Scratchpad escapes raw comment terminator in output', safe_output_content:find('\n%* /\n') ~= nil)
support.expect_true('Scratchpad escapes raw output end marker in output', safe_output_content:find('\n ============ output end =================\n', 1, false) ~= nil)
support.expect_equal('Scratchpad keeps a single structural output end marker', structural_end_markers, 1)

-- 5. Wipe out the buffer -> verify temporary file is automatically deleted from disk!
vim.cmd('bwipeout!')
local file_exists_after_close = vim.uv.fs_stat(current_name) ~= nil
support.expect_equal('Scratchpad temporary file is deleted on close/wipeout', file_exists_after_close, false)

-- 6. Reopen scratchpad -> fresh file created, and .gitignore does NOT duplicate the ignore rule
vim.cmd('edit ' .. vim.fn.fnameescape(mock_java_file))
scratchpad.open_scratchpad()
local reopened_buf = vim.api.nvim_get_current_buf()
local reopened_name = vim.api.nvim_buf_get_name(reopened_buf)
support.expect_equal('Reopened scratchpad recreates temporary file while open', vim.uv.fs_stat(reopened_name) ~= nil, true)

local gitignore_lines_after = vim.fn.readfile(temp_dir .. '/.gitignore')
local pattern_count_after = 0
for _, line in ipairs(gitignore_lines_after) do
  if vim.trim(line) == scratchpad.SCRATCH_GITIGNORE_PATTERN then
    pattern_count_after = pattern_count_after + 1
  end
end
support.expect_equal('Scratchpad does not duplicate .gitignore rule when already excluded', pattern_count_after, 1)

-- Simulate pressing 'q' in Normal mode to close scratchpad and delete file
support.feed('q')
support.expect_equal('Pressing q deletes temporary scratchpad file immediately', vim.uv.fs_stat(reopened_name) ~= nil, false)

-- Cleanup temp directory
vim.fn.delete(temp_dir, 'rf')

support.flush()
