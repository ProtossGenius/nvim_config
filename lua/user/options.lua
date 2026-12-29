-- [[ user.options ]]
-- Neovim options

local opt = vim.opt

-- Tabs and Indentation
opt.tabstop = 2
opt.shiftwidth = 2
opt.softtabstop = 2
opt.expandtab = true
opt.autoindent = true
opt.smartindent = true

-- Search
opt.hlsearch = true
opt.incsearch = true
opt.ignorecase = true
opt.smartcase = true

-- Appearance
opt.number = true
opt.relativenumber = true
opt.cursorline = true
opt.cursorcolumn = true
opt.splitbelow = true
opt.splitright = true
opt.termguicolors = true
opt.title = true
opt.laststatus = 3 -- Global statusline
opt.signcolumn = 'yes'

-- Behavior
opt.backspace = 'indent,eol,start'
opt.clipboard = 'unnamedplus' -- Use system clipboard
opt.completeopt = 'menu,menuone,noinsert,noselect'
opt.hidden = true
opt.mouse = 'a'
opt.timeout = true
opt.timeoutlen = 400
opt.scrolloff = 8 -- Lines of context around the cursor
opt.sidescrolloff = 8
opt.wrap = true -- Enable line wrapping
opt.linebreak = true -- Avoid wrapping in the middle of words
opt.breakindent = true -- Preserve indentation on wrapped lines
opt.whichwrap:append('<,>,[,],h,l')

-- Performance
opt.updatetime = 250 -- Faster updates (e.g., for git signs)
opt.undofile = true -- Persistent undo

-- Spring Boot LSP tools toggle (disabled by default to avoid slow startup & unnecessary network requests)
vim.g.enable_spring_boot_tools = false

-- Toggle keys for JDTLS multi-select floating UI (Override/Implements selection)
vim.g.select_many_toggle_keys = { "-", "<Space>" }
