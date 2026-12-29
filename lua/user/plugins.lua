-- [[ user.plugins ]]
-- List of plugins for lazy.nvim

local is_nvim_012_or_newer = vim.fn.has('nvim-0.12') == 1

return {
  -- Colorscheme
  {
    'ellisonleao/gruvbox.nvim',
    priority = 1000,
    config = function()
      vim.cmd.colorscheme 'gruvbox'
      vim.o.background = 'dark'
    end,
  },

  -- Statusline
  {
    'nvim-lualine/lualine.nvim',
    dependencies = { 'nvim-tree/nvim-web-devicons' },
    config = function()
      require('lualine').setup {
        options = {
          theme = 'gruvbox',
          icons_enabled = true,
          component_separators = { left = '', right = '' },
          section_separators = { left = '', right = '' },
        },
      }
    end,
  },

  {
    'folke/which-key.nvim',
    event = 'VeryLazy',
    config = function()
      local wk = require('which-key')

      wk.setup({
        preset = 'classic',
        delay = 200,
        win = {
          border = 'rounded',
          no_overlap = false,
          row = math.huge,
          col = 0,
          padding = { 1, 2 },
        },
        layout = {
          width = { min = 24 },
          spacing = 3,
        },
        spec = {
          {
            mode = { 'n', 'v' },
            { '<leader>b', group = 'Buffer' },
            { '<leader>c', group = 'Code/Java' },
            { '<leader>f', group = 'Find/File' },
            { '<leader>g', group = 'Git' },
            { '<leader>j', group = 'Java' },
            { '<leader>L', group = 'LLM' },
            { '<leader>l', group = 'LSP' },
            { '<leader>m', group = 'Make/Build' },
            { '<leader>o', group = 'Open/Outline' },
            { '<leader>p', group = 'Project' },
            { '<leader>t', group = 'Toggle' },
            { '<leader>w', group = 'Window' },
            { '<leader>x', group = 'Diagnostics' },
          },
          {
            mode = 'n',
            { '<leader>d', group = 'Debug/Doc' },
            { '<leader>D', group = 'Debug Config' },
            { '<leader>r', group = 'Rename' },
            { '<leader>s', group = 'Split' },
            {
              '<leader>?',
              function()
                wk.show({ global = false })
              end,
              desc = 'Buffer local keymaps',
            },
          },
        },
      })
    end,
  },

  -- Fuzzy Finder
  {
    'nvim-telescope/telescope.nvim',
    branch = 'master',
    dependencies = {
      'nvim-lua/plenary.nvim',
      'ahmedkhalf/project.nvim',
    },
    config = function()
      local telescope = require('telescope')
      local builtin = require('telescope.builtin')
      local project = require('user.project')
      local telescope_ignore = require('user.telescope_ignore')

      telescope.setup({
        defaults = {
          -- Shorten long paths to prevent filename truncation in search results
          path_display = function(opts, path)
            return require('user.telescope_path').get_shortened_path(path, opts)
          end
        }
      })

      local function get_search_cwd()
        return _G.initial_cwd or vim.fn.getcwd()
      end

      local find_all_files = function()
        local cwd = get_search_cwd()
        builtin.find_files({
          find_command = telescope_ignore.build_find_files_command({ cwd = cwd }),
          cwd = cwd,
        })
      end

      local live_grep = function()
        builtin.live_grep({
          cwd = get_search_cwd(),
        })
      end

      local git_files = function()
        builtin.git_files({
          cwd = get_search_cwd(),
        })
      end

      require('project_nvim').setup({
        detection_methods = { 'pattern' },
        patterns = project.root_markers,
        silent_chdir = false,
        -- Disable automatic directory switching to support multi-module projects.
        -- Without this, opening a file in a submodule (e.g. core/) that has its own
        -- pom.xml causes cwd to change, making files in sibling modules (e.g. api/)
        -- unsearchable.
        manual_mode = true,
      })
      telescope.load_extension('projects')

      vim.keymap.set('n', '<c-p>', find_all_files, { desc = 'Find files (.gitignore + .nvimignore)' })
      vim.keymap.set('n', '<A-f>', live_grep, { desc = 'Live Grep' })
      vim.keymap.set('n', '<A-r>', builtin.buffers, { desc = 'Find buffers' })
      vim.keymap.set('n', '<leader>fh', builtin.help_tags, { desc = 'Help tags' })
      vim.keymap.set('n', '<leader>ff', git_files, { desc = 'Find git files' })
      vim.keymap.set('n', '<leader>fa', find_all_files, { desc = 'Find files (.gitignore + .nvimignore)' })
    end,
  },

  -- Syntax Highlighting
  {
    'nvim-treesitter/nvim-treesitter',
    branch = 'master',
    lazy = false,
    build = ':TSUpdate',
    config = function()
      local ok, configs = pcall(require, 'nvim-treesitter.configs')
      if not ok then
        vim.schedule(function()
          vim.notify(
            'nvim-treesitter is not installed yet. Run :Lazy sync to install/update plugins.',
            vim.log.levels.WARN
          )
        end)
        return
      end

      configs.setup {
        ensure_installed = {
          'bash',
          'c',
          'cpp',
          'go',
          'html',
          'java',
          'javascript',
          'json',
          'json5',
          'lua',
          'python',
          'rust',
          'sql',
          'toml',
          'tsx',
          'typescript',
          'xml',
          'yaml',
        },
        sync_install = false,
        auto_install = true,
        highlight = { enable = not is_nvim_012_or_newer },
        indent = { enable = not is_nvim_012_or_newer },
      }
    end,
  },
  {
    'windwp/nvim-ts-autotag',
    lazy = false,
    dependencies = {
      'nvim-treesitter/nvim-treesitter',
    },
    opts = {
      opts = {
        enable_close = true,
        enable_rename = true,
        enable_close_on_slash = false,
      },
    },
  },

  -- Commenting
  {
    'JoosepAlviste/nvim-ts-context-commentstring',
    lazy = false,
    opts = {
      enable_autocmd = false,
    },
  },
  {
    'numToStr/Comment.nvim',
    lazy = false,
    dependencies = {
      'JoosepAlviste/nvim-ts-context-commentstring',
    },
    config = function()
      require('Comment').setup({
        pre_hook = require('user.comment').commentstring_pre_hook,
      })
    end,
  },
  {
    'kana/vim-textobj-user',
    lazy = false,
  },
  {
    'glts/vim-textobj-comment',
    lazy = false,
    dependencies = {
      'kana/vim-textobj-user',
    },
    config = function()
      local comment = require('user.comment')

      vim.keymap.set({ 'o', 'x' }, 'ac', comment.select_around, { desc = 'Select comment' })
      vim.keymap.set({ 'o', 'x' }, 'ic', comment.select_inner, { desc = 'Select inner comment' })
    end,
  },

  -- LSP, Autocompletion
  {
    'VonHeikemen/lsp-zero.nvim',
    branch = 'v3.x',
    dependencies = {
      -- LSP Support
      { 'neovim/nvim-lspconfig' },
      { 'williamboman/mason.nvim' },
      { 'williamboman/mason-lspconfig.nvim' },
      { 'mfussenegger/nvim-jdtls' },
      { 'mfussenegger/nvim-dap' },
      { 'rcarriga/nvim-dap-ui' },
      { 'nvim-neotest/nvim-nio' },

      -- Autocompletion
      { 'hrsh7th/nvim-cmp' },
      { 'hrsh7th/cmp-nvim-lsp' },
      { 'hrsh7th/cmp-buffer' },
      { 'hrsh7th/cmp-path' },
      { 'hrsh7th/cmp-omni' },
      { 'saadparwaiz1/cmp_luasnip' },
      { 'hrsh7th/cmp-nvim-lua' },

      -- Snippets
      { 'L3MON4D3/LuaSnip' },
      { 'rafamadriz/friendly-snippets' },
    },
    config = function()
      local luasnip = require('luasnip')
      local lsp = require('lsp-zero')
      local user_lsp = require('user.lsp')
      local capabilities = require('cmp_nvim_lsp').default_capabilities()

      -- 加载本地代码片段的辅助函数
      local function load_local_snippets()
        local cwd = vim.fn.getcwd()
        local local_snippets = cwd .. "/.snippets"
        if vim.fn.isdirectory(local_snippets) == 1 then
          require("luasnip.loaders.from_lua").lazy_load({ paths = { local_snippets } })
        end
      end

      -- 初始化时加载一次
      load_local_snippets()

      -- 当切换目录或进入新 buffer 时尝试再次加载
      vim.api.nvim_create_autocmd({ "DirChanged", "BufEnter" }, {
        callback = function()
          load_local_snippets()
        end,
      })

      lsp.on_attach(function(client, bufnr)
        lsp.default_keymaps({ buffer = bufnr })
        user_lsp.on_attach(client, bufnr)
      end)

      -- Let lsp-zero manage mason and server setup
      -- The custom "lua:" registry is listed first so its `jdtls` spec
      -- (a build with the nested-lambda completion fix) shadows the
      -- upstream mason-registry `jdtls` package definition.
      require('mason').setup({
        registries = {
          'lua:user.mason_registry_jdtls_fix',
          'github:mason-org/mason-registry',
        },
      })

      -- Automatically install DAP/non-LSP packages via Mason registry if missing
      vim.schedule(function()
        local registry = require('mason-registry')
        local tools = { 'java-debug-adapter', 'java-test' }
        for _, tool in ipairs(tools) do
          if registry.has_package(tool) then
            local p = registry.get_package(tool)
            if not p:is_installed() then
              p:install()
            end
          end
        end

        -- The custom jdtls spec pins its version in `source.id`. mason only
        -- installs missing packages, so reinstall when the installed version
        -- differs from the spec (e.g. after we publish a new build).
        if registry.has_package('jdtls') then
          local p = registry.get_package('jdtls')
          if p:is_installed() and not p:is_installing() then
            local ok, installed = pcall(p.get_installed_version, p)
            local latest_ok, latest = pcall(p.get_latest_version, p)
            if latest_ok and (not ok or installed ~= latest) then
              vim.notify('Updating jdtls to ' .. latest, vim.log.levels.INFO)
              p:install({ force = true })
            end
          end
        end
      end)

      if vim.lsp.config then
        vim.lsp.config('*', {
          capabilities = capabilities,
        })

        vim.lsp.config('clangd', {
          capabilities = capabilities,
          cmd = {
            'clangd',
            '--background-index',
            '--clang-tidy',
            '--header-insertion=never',
          },
          init_options = {
            fallbackFlags = { '-Wall', '-Wextra' },
          },
        })

        local lua_ls_cfg = user_lsp.lua_ls_config(capabilities)
        vim.lsp.config('lua_ls', {
          capabilities = lua_ls_cfg.capabilities,
          settings = lua_ls_cfg.settings,
          before_init = function(_, config)
            if config.root_dir then
              require('user.luabind').setup_lua_ls_workspace(config, config.root_dir)
            end
          end,
        })

        require('mason-lspconfig').setup({
          ensure_installed = {
            'clangd',
            'ts_ls',
            'gopls',
            'jdtls',
            'rust_analyzer',
            'lua_ls',
          },
          automatic_enable = {
            exclude = { 'jdtls' },
          },
        })
      else
        require('mason-lspconfig').setup({
          ensure_installed = {
            'clangd',
            'ts_ls',
            'gopls',
            'jdtls',
            'rust_analyzer',
            'lua_ls',
          },
          handlers = {
            lsp.default_setup,
            jdtls = function()
              -- Do nothing. JDTLS is managed by nvim-jdtls in ftplugin/java.lua
            end,
            clangd = function()
              require('lspconfig').clangd.setup({
                capabilities = capabilities,
                cmd = {
                  'clangd',
                  '--background-index',
                  '--clang-tidy',
                  '--header-insertion=never',
                },
                init_options = {
                  fallbackFlags = { '-Wall', '-Wextra' },
                },
              })
            end,
            lua_ls = function()
              local user_lsp = require('user.lsp')
              require('lspconfig').lua_ls.setup(user_lsp.lua_ls_config(capabilities))
            end,
          },
        })
      end

      -- Explicitly prevent native Neovim 0.11+ LSP autostart for jdtls
      if vim.lsp.enable then
        vim.lsp.enable('jdtls', false)
      end

      -- Register luabind cmp source
      require('user.luabind').register_cmp_source()

      -- Setup completion
      local cmp = require('cmp')
      local cmp_select = { behavior = cmp.SelectBehavior.Select }
      cmp.setup({
        enabled = function()
          local buftype = vim.api.nvim_get_option_value('buftype', { buf = 0 })
          if buftype == 'prompt' then
            local ft = vim.bo.filetype
            return ft == 'dap-repl'
              or ft == 'dapui_watches'
              or ft == 'dapui_eval'
              or ft == 'dapui_hover'
          end
          return not (vim.fn.reg_recording() ~= '' or vim.fn.reg_executing() ~= '')
        end,
        window = {
          completion = cmp.config.window.bordered(),
          documentation = cmp.config.window.bordered(),
        },
        sources = cmp.config.sources({
          { name = 'nvim_lsp' },
          { name = 'luabind' },
          { name = 'luasnip' },
        }, {
          {
            name = 'buffer',
            option = {
              get_bufnrs = function()
                return vim.api.nvim_list_bufs()
              end
            }
          },
          { name = 'path' },
        }),
        snippet = {
          expand = function(args)
            require('luasnip').lsp_expand(args.body)
          end,
        },
        mapping = cmp.mapping.preset.insert({
          ['<C-p>'] = cmp.mapping.select_prev_item(cmp_select),
          ['<C-n>'] = cmp.mapping.select_next_item(cmp_select),
          ['<C-y>'] = cmp.mapping.confirm({ select = true }),
          ['<CR>'] = cmp.mapping.confirm({ select = false }),
          ['<C-Space>'] = cmp.mapping.complete(),
          ['<Tab>'] = cmp.mapping(function(fallback)
            if cmp.visible() then
              cmp.confirm({ select = true })
            elseif luasnip.expand_or_locally_jumpable() then
              luasnip.expand_or_jump()
            else
              fallback()
            end
          end, { 'i', 's' }),
          ['<S-Tab>'] = cmp.mapping(function(fallback)
            if cmp.visible() then
              cmp.select_prev_item(cmp_select)
            elseif luasnip.locally_jumpable(-1) then
              luasnip.jump(-1)
            else
              fallback()
            end
          end, { 'i', 's' }),
        }),
      })
    end,
  },

  -- Git integration
  {
    'lewis6991/gitsigns.nvim',
    config = function()
      require('gitsigns').setup()
    end,
  },

  -- Auto-closing pairs
  {
    'windwp/nvim-autopairs',
    event = "InsertEnter",
    config = true,
  },

  -- Code outline
  {
    'stevearc/aerial.nvim',
    opts = {},
    -- Optional dependencies
    dependencies = is_nvim_012_or_newer and {
      "nvim-tree/nvim-web-devicons",
    } or {
      "nvim-treesitter/nvim-treesitter",
      "nvim-tree/nvim-web-devicons",
    },
    config = function()
      require('aerial').setup({})
    end
  },

  -- File Explorer (Dirvish)
  {
    'justinmk/vim-dirvish',
    config = function()
      vim.cmd('let g:dirvish_hide_gitignore = 1')
      vim.cmd('let g:dirvish_hide_netrw = 1')
    end,
  },

  -- Kept from your original config
  'voldikss/vim-translator',
  'junegunn/vim-easy-align',
  --  {
  --    'fatih/vim-go',
  --    config = function()
  --      vim.g.go_fmt_autosave = 0
  --      vim.g.go_imports_autosave = 0
  --    end
  --  },
  'tpope/vim-unimpaired',
  'tpope/vim-surround',
  {
    'mattn/emmet-vim',
    ft = {
      'css',
      'html',
      'javascriptreact',
      'typescriptreact',
      'xml',
      'xhtml',
      'svg',
    },
    init = function()
      vim.g.user_emmet_install_global = 0
      vim.api.nvim_create_autocmd('FileType', {
        group = vim.api.nvim_create_augroup('UserEmmetInstall', { clear = true }),
        pattern = {
          'css',
          'html',
          'javascriptreact',
          'typescriptreact',
          'xml',
          'xhtml',
          'svg',
        },
        callback = function()
          vim.cmd('EmmetInstall')
          
          -- Map emmet prefix keys buffer-locally only for web filetypes
          local map_opts = { buffer = true, silent = true }
          vim.keymap.set('i', ',,', '<plug>(emmet-expand-abbr)', map_opts)
          vim.keymap.set('n', ',d', '<plug>(emmet-balance-tag-inward)', map_opts)
          vim.keymap.set('n', ',D', '<plug>(emmet-balance-tag-outward)', map_opts)
          vim.keymap.set('n', ',n', '<plug>(emmet-move-next)', map_opts)
          vim.keymap.set('n', ',N', '<plug>(emmet-move-prev)', map_opts)
          vim.keymap.set('n', ',i', '<plug>(emmet-image-size)', map_opts)
          vim.keymap.set('n', ',k', '<plug>(emmet-remove-tag)', map_opts)
          vim.keymap.set('n', ',j', '<plug>(emmet-split-join-tag)', map_opts)
          vim.keymap.set('n', ',/', '<plug>(emmet-toggle-comment)', map_opts)
        end,
      })
    end,
  },
  'ProtossGenius/leetcode.vim',

  -- Markdown Preview
  {
    "iamcco/markdown-preview.nvim",
    cmd = { "MarkdownPreviewToggle", "MarkdownPreview", "MarkdownPreviewStop" },
    build = "cd app && npx --yes yarn install",
    init = function()
      vim.g.mkdp_filetypes = { "markdown" }
    end,
    ft = { "markdown" },
  },
  {
    'ray-x/lsp_signature.nvim',
    event = 'InsertEnter', -- 在进入插入模式时加载
    config = function()
      require('lsp_signature').setup({
        bind = true, -- 在输入时自动显示签名帮助
        handler_opts = {
          border = 'rounded', -- 浮动窗口边框
        },
        ignore_error = function(err, ctx, config)
          if ctx and ctx.client_id then
            local client = vim.lsp.get_client_by_id(ctx.client_id)
            if client and vim.tbl_contains({ 'jdtls', 'rust-analyzer', 'clangd' }, client.name) then
              return true
            end
          end
          return false
        end,
      })
    end
  },

  -- Modern Lua-based asynchronous linter for static analysis (cppcheck)
  {
    'mfussenegger/nvim-lint',
    event = { 'BufReadPost', 'BufWritePost' },
    config = function()
      local lint = require('lint')
      lint.linters_by_ft = {
        c = vim.fn.executable('cppcheck') == 1 and { 'cppcheck' } or {},
        cpp = vim.fn.executable('cppcheck') == 1 and { 'cppcheck' } or {},
      }

      -- Trigger linting on save and on entering readable file-backed buffers
      vim.api.nvim_create_autocmd({ 'BufWritePost', 'BufEnter' }, {
        group = vim.api.nvim_create_augroup('UserNvimLint', { clear = true }),
        callback = function(args)
          local bufnr = args.buf or 0
          local bufname = vim.api.nvim_buf_get_name(bufnr)
          if vim.bo[bufnr].buftype == '' and bufname ~= '' and vim.fn.filereadable(bufname) == 1 then
            lint.try_lint()
          end
        end,
      })
    end,
  },

  -- MyBatis XML IDE enhancements
  {
    'ProtossGenius/mybatis-xml.nvim',
    dir = (function()
      local local_path = vim.fn.expand('~/.local/share/nvim/lazy/mybatis-xml.nvim')
      if vim.fn.isdirectory(local_path) == 1 then
        return local_path
      end
      return nil
    end)(),
    ft = { 'xml', 'java' },
    dependencies = { 'mfussenegger/nvim-jdtls' },
    config = function()
      require('user.mybatis').setup({
        auto_complete = true,
        snippets = true,
        tag_sync = true,
        datasource = {
          enabled = true,
        },
        virtual_java = {
          enabled = true,
          dir = '.mybatis-xml-nvim',
        },
        log_level = 'INFO',
      })
    end,
  },

  -- llmoo .oom strongly-typed DSL & oom-lsp IDE plugin
  {
    'ProtossGenius/llmoo-nvim',
    dir = (function()
      local ws_path = vim.fn.expand('~/workspace/llmoo-nvim')
      if vim.fn.isdirectory(ws_path) == 1 then
        return ws_path
      end
      return nil
    end)(),
    lazy = false,
    config = function()
      require('llmoo_nvim').setup()
    end,
  },
}
