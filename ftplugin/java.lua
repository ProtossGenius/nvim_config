-- Java LSP and DAP configuration using nvim-jdtls (unified via user.java + user.lsp)

local jdtls = require("jdtls")
local user_java = require("user.java")
local user_lsp = require("user.lsp")

local abuf = tonumber(vim.fn.expand("<abuf>"))
local bufnr = (abuf and abuf > 0 and vim.api.nvim_buf_is_valid(abuf)) and abuf or vim.api.nvim_get_current_buf()
local bufname = vim.api.nvim_buf_get_name(bufnr)
if bufname == "" then
  return
end

local root_dir = user_java.project_root(bufnr)
if not root_dir or root_dir == "" then
  return
end

local data_dir = vim.fn.stdpath("data")
local jdtls_bin = vim.fs.joinpath(data_dir, "mason", "bin", "jdtls")
if vim.fn.executable(jdtls_bin) == 0 then
  vim.notify("JDTLS executable not found. Please run :MasonInstall jdtls java-debug-adapter java-test", vim.log.levels.WARN)
  return
end

local bundles, has_debug_bundle = user_java.resolve_jdtls_bundles()
if not has_debug_bundle then
  vim.notify("Java Debug Adapter bundle not found. Run :MasonInstall java-debug-adapter to enable debugging.", vim.log.levels.INFO)
end

local workspace_dir = user_java.workspace_dir_for_root(root_dir)
local lombok_jar = user_java.resolve_lombok_jar()

local cmd = {
  jdtls_bin,
  "-data", workspace_dir,
}
if lombok_jar ~= "" then
  table.insert(cmd, "--jvm-arg=-javaagent:" .. lombok_jar)
end

local jdtls_cfg = user_java.jdtls_config(user_lsp.jdtls_settings())

jdtls.start_or_attach({
  cmd = cmd,
  root_dir = root_dir,
  settings = jdtls_cfg.settings,
  init_options = {
    bundles = bundles,
  },
  on_attach = function(_, attached_bufnr)
    -- Standard LSP, DAP (`jdtls.setup_dap`), Telescope `gr`, `<leader>l*`, and `<leader>j*`
    -- keymaps are attached via `LspAttach` -> `user.lsp.on_attach`.
    vim.keymap.set("n", "gi", vim.lsp.buf.implementation, { desc = "Go to Implementation", silent = true, buffer = attached_bufnr })
    vim.keymap.set("n", "<C-k>", vim.lsp.buf.signature_help, { desc = "Signature Help", silent = true, buffer = attached_bufnr })
  end,
})
