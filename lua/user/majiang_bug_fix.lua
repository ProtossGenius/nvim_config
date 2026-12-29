-- [[ user.majiang_bug_fix ]]
-- Complete interactive AI bug-fixing state machine for `majiang bug fix`:
--   1. Single-instance lock (`/tmp/majiang-bug-fix.lock.json`)
--   2. Ctrl-P style 2-pane floating `agy` conversation picker (no input box, bottom-up order, `x` delete w/ confirm)
--   3. Fresh bug list pull -> aggregate selected bugs + chats + `analysis-bug` prompt -> editable -> `<C-CR>` `:term` agy analysis
--   4. Editable `# PLAN N ...` improvement plan -> `<C-CR>` pick fix conversation -> `@STEP FIX_PER_PLAN`
--   5. Per-plan `:term` agy fix + web/wx compile -> editable output w/ bottom `### 继续改进` (searched bottom-up) -> `<C-CR>`
--   6. `@STEP snapshot`: `:term` live `[k/N]` screenshot progress -> open browser `version-diff` -> popup `y` / `n` / `e`
--      - `e`: fetch all `version-diff` UI path comments -> `:term` agy fix+compile -> jump back to `@STEP snapshot`
--      - `n`: return to editable `### 继续改进`
--      - `y`: jump to `@STEP FIX_PER_PLAN` for next PLAN until all plans complete

local M = {}

local uv = vim.uv or vim.loop
local LOCK_PATH = '/tmp/majiang-bug-pull.lock.json'
local LEGACY_LOCK_PATH = '/tmp/majiang-bug-fix.lock.json'
local CONTINUE_HEADING = '### 继续改进'
local PLAN_HL_NS = vim.api.nvim_create_namespace('majiang_bug_active_plan_hl')

local fix_state = {
  lock_owned_by_nvim = false,
  lock_path = nil,
  repo_root = nil,
  exit_info_file = nil,
  all_done = false,
  session_dir = nil,
  analysis_prompt_file = nil,
  plan_file = nil,
  selected_ids = {},
  analysis_conv_id = nil,
  analysis_model = '<default>',
  analysis_model_label = nil,
  fix_conv_id = nil,
  fix_model = '<default>',
  fix_model_label = nil,
  cached_models = nil,
  plans = {},
  plan_idx = 1,
  comment_round = 0,
  followup_round = 0,
  interrupt_round = 0,
  current_plan_output_file = nil,
  active_term_ctx = nil,
  vim_leave_registered = false,
  auto_mode = false,
  verify_after_plan = false,
  filter_page = '',
  auto_pages = {},
  auto_page_idx = 0,
  auto_page_sessions = {},
  auto_completed_plans = 0,
  auto_fixed_ids = {},
  hooks = {}, -- injectable hooks for deterministic headless Neovim specs
}

-- ==========================
-- Helpers: File IO, Lock, Prompt & Conversation Store
-- ==========================
local function read_file(path)
  local f = io.open(path, 'r')
  if not f then
    return nil
  end
  local s = f:read('*a')
  f:close()
  return s
end

local function write_file(path, content)
  local parent = vim.fs.dirname(path)
  if parent and parent ~= '' then
    vim.fn.mkdir(parent, 'p')
  end
  local f, err = io.open(path, 'w')
  if not f then
    return false, err
  end
  f:write(content)
  f:close()
  return true
end

local function is_pid_alive(pid)
  pid = tonumber(pid)
  if not pid or pid <= 0 then
    return false
  end
  local ok = pcall(uv.kill, pid, 0)
  return ok
end

function M.acquire_lock(opts)
  opts = opts or {}
  if opts.lock_held_by_cli or opts.skip_lock or (not opts.lock_path and vim.env.MAJIANG_BUG_FIX_LOCK_HELD == '1') then
    fix_state.lock_owned_by_nvim = false
    return true
  end
  local lock_path = opts.lock_path or vim.env.MAJIANG_BUG_LOCK_PATH or LOCK_PATH
  if not opts.lock_path and not vim.env.MAJIANG_BUG_LOCK_PATH then
    local legacy_raw = read_file(LEGACY_LOCK_PATH)
    if legacy_raw and legacy_raw ~= '' then
      local lok, linfo = pcall(vim.json.decode, legacy_raw)
      if lok and type(linfo) == 'table' and is_pid_alive(linfo.pid) then
        return false, string.format('当前已有一个 bug pull 正在运行（PID: %s，启动时间: %s），同时只能运行一个 bug pull！', tostring(linfo.pid), tostring(linfo.startedAt or ''))
      end
    end
  end
  local payload = vim.json.encode({
    pid = vim.fn.getpid(),
    startedAt = os.date('!%Y-%m-%dT%H:%M:%SZ'),
    cwd = vim.fn.getcwd(),
  }) .. '\n'

  for _ = 1, 3 do
    local fd, err_name = uv.fs_open(lock_path, 'wx', 420)
    if fd then
      uv.fs_write(fd, payload, -1)
      uv.fs_close(fd)
      fix_state.lock_owned_by_nvim = true
      fix_state.lock_path = lock_path
      return true
    end
    local existing_raw = read_file(lock_path)
    local active = nil
    if existing_raw and existing_raw ~= '' then
      local ok, info = pcall(vim.json.decode, existing_raw)
      if ok and type(info) == 'table' and is_pid_alive(info.pid) then
        active = info
      end
    end
    if active then
      return false, string.format('当前已有一个 bug pull 正在运行（PID: %s，启动时间: %s），同时只能运行一个 bug pull！', tostring(active.pid), tostring(active.startedAt or ''))
    end
    pcall(os.remove, lock_path)
    if err_name and err_name ~= 'EEXIST' then
      -- retry after removing stale/unreadable file
    end
  end
  return false, '无法获取 bug pull 互斥锁：' .. lock_path
end

function M.release_lock()
  if not fix_state.lock_owned_by_nvim then
    return
  end
  local lp = fix_state.lock_path or LOCK_PATH
  local raw = read_file(lp)
  if raw then
    local ok, info = pcall(vim.json.decode, raw)
    if ok and type(info) == 'table' and tonumber(info.pid) == vim.fn.getpid() then
      pcall(os.remove, lp)
    end
  end
  fix_state.lock_owned_by_nvim = false
end

local function detect_repo_root(opts)
  if opts and opts.repo_root and opts.repo_root ~= '' then
    return opts.repo_root
  end
  if vim.env.MAJIANG_REPO_ROOT and vim.env.MAJIANG_REPO_ROOT ~= '' then
    return vim.env.MAJIANG_REPO_ROOT
  end
  local cwd = vim.fn.getcwd()
  if vim.fn.filereadable(vim.fs.joinpath(cwd, 'scripts', 'prompt-manager.mjs')) == 1 then
    return cwd
  end
  return '/Users/suremoon/workspace/majiang'
end

function M.write_exit_info(extra)
  local target = fix_state.exit_info_file
  if not target or target == '' then
    return
  end
  extra = extra or {}
  local ana_id = (fix_state.analysis_conv_id and fix_state.analysis_conv_id ~= '<new>') and fix_state.analysis_conv_id or ''
  local fix_id = (fix_state.fix_conv_id and fix_state.fix_conv_id ~= '<new>') and fix_state.fix_conv_id or ''
  local completed = extra.completed ~= nil and extra.completed or fix_state.all_done
  if fix_state.auto_mode then
    local total_pages = extra.totalPages ~= nil and extra.totalPages or #(fix_state.auto_pages or {})
    local completed_pages = extra.completedPages ~= nil and extra.completedPages or math.max(0, (fix_state.auto_page_idx or 1) - 1)
    if completed then
      completed_pages = total_pages
    end
    local payload = {
      mode = 'auto_fix',
      completed = (completed == true),
      verifyAfterPlan = (fix_state.verify_after_plan == true),
      repoRoot = fix_state.repo_root or detect_repo_root({}),
      totalPages = total_pages,
      completedPages = completed_pages,
      selectedIds = fix_state.auto_fixed_ids or {},
      completedPlans = extra.completedPlans ~= nil and extra.completedPlans or (fix_state.auto_completed_plans or 0),
      totalPlans = extra.totalPlans ~= nil and extra.totalPlans or (fix_state.auto_completed_plans or 0),
      analysisConvId = ana_id,
      fixConvId = fix_id,
      pageSessions = fix_state.auto_page_sessions or {},
      updatedAt = os.date('!%Y-%m-%dT%H:%M:%SZ'),
    }
    local ok, encoded = pcall(vim.json.encode, payload)
    if ok and encoded then
      write_file(target, encoded .. '\n')
    end
    return
  end
  if not completed and ana_id == '' and fix_id == '' then
    return
  end
  local payload = {
    completed = (completed == true),
    repoRoot = fix_state.repo_root or detect_repo_root({}),
    selectedIds = fix_state.selected_ids or {},
    completedPlans = extra.completedPlans or (completed and #fix_state.plans or math.max(0, (fix_state.plan_idx or 1) - 1)),
    totalPlans = #(fix_state.plans or {}),
    analysisConvId = ana_id,
    fixConvId = fix_id,
    updatedAt = os.date('!%Y-%m-%dT%H:%M:%SZ'),
  }
  local ok, encoded = pcall(vim.json.encode, payload)
  if ok and encoded then
    write_file(target, encoded .. '\n')
  end
end

function M.configure_session(opts)
  opts = opts or {}
  if opts.repo_root and opts.repo_root ~= '' then
    fix_state.repo_root = opts.repo_root
  end
  if opts.exit_info_file and opts.exit_info_file ~= '' then
    fix_state.exit_info_file = opts.exit_info_file
  end
  fix_state.all_done = false
  if not fix_state.vim_leave_registered then
    fix_state.vim_leave_registered = true
    local aug = vim.api.nvim_create_augroup('MajiangBugPullExitHook', { clear = true })
    vim.api.nvim_create_autocmd('VimLeavePre', {
      group = aug,
      callback = function()
        pcall(M.write_exit_info)
        pcall(M.release_lock)
      end,
    })
  end
end

local function conv_store_path(dir)
  return vim.fs.joinpath(dir, 'agy_conversations.json')
end

function M.load_conv_store(dir)
  local raw = read_file(conv_store_path(dir))
  local st = nil
  if raw and raw ~= '' then
    local ok, dec = pcall(vim.json.decode, raw)
    if ok and type(dec) == 'table' then
      st = dec
    end
  end
  st = st or {}
  st.items = type(st.items) == 'table' and st.items or {}
  return st
end

function M.save_conv_store(dir, st)
  local ok, encoded = pcall(vim.json.encode, st)
  if ok and encoded then
    write_file(conv_store_path(dir), encoded)
  end
end

function M.upsert_conversation(dir, entry)
  if not entry or not entry.id or entry.id == '' or entry.id == '<new>' then
    return
  end
  local st = M.load_conv_store(dir)
  local now = os.time()
  local found = nil
  for _, it in ipairs(st.items) do
    if it.id == entry.id then
      found = it
      break
    end
  end
  if found then
    if entry.brief and entry.brief ~= '' then
      found.brief = entry.brief
    end
    if entry.detail and entry.detail ~= '' then
      found.detail = entry.detail
    end
    if entry.last_output ~= nil then
      found.last_output = entry.last_output
    end
    if entry.kind then
      found.kind = entry.kind
    end
    found.updated_at = entry.updated_at or now
    found.run_count = (tonumber(found.run_count) or 1) + 1
  else
    table.insert(st.items, {
      id = entry.id,
      kind = entry.kind or 'analysis',
      brief = entry.brief or ('会话 ' .. entry.id:sub(1, 8)),
      detail = entry.detail or '',
      last_output = entry.last_output or '',
      created_at = entry.created_at or now,
      updated_at = entry.updated_at or now,
      run_count = 1,
    })
  end
  if entry.set_last_analysis then
    st.last_analysis_id = entry.id
  end
  if entry.set_last_fix then
    st.last_fix_id = entry.id
  end
  M.save_conv_store(dir, st)
  return st
end

function M.delete_conversation_record(dir, id)
  local st = M.load_conv_store(dir)
  local next_items = {}
  for _, it in ipairs(st.items) do
    if it.id ~= id then
      table.insert(next_items, it)
    end
  end
  st.items = next_items
  if st.last_analysis_id == id then
    st.last_analysis_id = nil
  end
  if st.last_fix_id == id then
    st.last_fix_id = nil
  end
  M.save_conv_store(dir, st)
  if fix_state.hooks.delete_conv_fn then
    fix_state.hooks.delete_conv_fn(id)
  else
    vim.system({ 'agy', 'conversations', 'clean', '-y', tostring(id) }, { detach = true })
  end
  return st
end

--- Builds the bottom-up Ctrl-P style list of conversation choices:
---   mode == 'analysis':
---     top..above-<new>: remaining saved items ordered OLDEST at top -> NEWEST right above <new>
---                       (i.e. going UP from <new> goes newest -> oldest!)
---     second-from-bottom: <new>
---     bottom (default selected): last_analysis_id (if exists; otherwise <new> is bottom!)
---   mode == 'fix':
---     top..above-<new>: remaining saved items going UP from <new> newest -> oldest
---     above last_fix: <new>
---     above current: last_fix_id (if exists and ~= current_conv_id)
---     bottom (default selected): current_conv_id (if exists)
function M.build_picker_entries(store, mode, current_conv_id)
  store = store or { items = {} }
  local by_id = {}
  for _, it in ipairs(store.items or {}) do
    if it and it.id and it.id ~= '' then
      by_id[it.id] = it
    end
  end

  local pinned_bottom_to_up = {}
  local pinned_set = {}

  local function add_pinned(entry)
    if entry.id ~= '<new>' and pinned_set[entry.id] then
      return
    end
    if entry.id ~= '<new>' then
      pinned_set[entry.id] = true
    end
    table.insert(pinned_bottom_to_up, entry)
  end

  local new_entry = {
    id = '<new>',
    is_new = true,
    tag = '<new>',
    brief = '<new> 新建 agy 会话',
    detail = '创建一个全新的 agy 独立会话，不继承旧上下文。',
    last_output = '（新建会话，尚无历史输出）',
    updated_at = 0,
  }

  if mode == 'fix' then
    if current_conv_id and current_conv_id ~= '' and current_conv_id ~= '<new>' then
      local cur = by_id[current_conv_id] or {
        id = current_conv_id,
        brief = '当前分析会话 ' .. current_conv_id:sub(1, 8),
        detail = '刚刚用于生成本次改进方案的 agy 会话（推荐延续上下文）',
        last_output = '',
        updated_at = os.time(),
      }
      add_pinned(vim.tbl_extend('force', vim.deepcopy(cur), { tag = '[当前会话]' }))
    end
    if store.last_fix_id and by_id[store.last_fix_id] and store.last_fix_id ~= current_conv_id then
      add_pinned(vim.tbl_extend('force', vim.deepcopy(by_id[store.last_fix_id]), { tag = '[上次修复]' }))
    end
    add_pinned(new_entry)
  else
    if store.last_analysis_id and by_id[store.last_analysis_id] then
      add_pinned(vim.tbl_extend('force', vim.deepcopy(by_id[store.last_analysis_id]), { tag = '[上次使用]' }))
    end
    add_pinned(new_entry)
  end

  -- Remaining items sorted DESC by updated_at (newest first), then placed going UP above <new>
  local rest = {}
  for _, it in ipairs(store.items or {}) do
    if it and it.id and not pinned_set[it.id] then
      table.insert(rest, vim.tbl_extend('force', vim.deepcopy(it), { tag = '[历史]' }))
    end
  end
  table.sort(rest, function(a, b)
    local ta = tonumber(a.updated_at) or 0
    local tb = tonumber(b.updated_at) or 0
    if ta ~= tb then
      return ta > tb -- newest first in `rest`
    end
    return tostring(a.id) > tostring(b.id)
  end)

  -- Assemble visual top-to-bottom list:
  -- Top = oldest of `rest`, ..., right above `<new>` = newest of `rest`, then pinned going down to bottom-most default!
  local visual = {}
  for i = #rest, 1, -1 do
    table.insert(visual, rest[i])
  end
  for i = #pinned_bottom_to_up, 1, -1 do
    table.insert(visual, pinned_bottom_to_up[i])
  end
  return visual, #visual -- default cursor row = bottom-most line (#visual)
end

-- ==========================
-- Parsers (Plans & Bottom-Up `### 继续改进`)
-- ==========================
function M.parse_improvement_plans(text)
  local lines = vim.split(tostring(text or ''):gsub('\r\n', '\n'), '\n', { plain = true })
  local plans = {}
  local cur = nil

  local function finish_cur()
    if not cur then
      return
    end
    cur.full_markdown = vim.trim(table.concat(cur.lines, '\n'))
    -- Parse `## 验收...` acceptance plan AND `### BUGID <num>` reply blocks inside `## 回复`
    cur.acceptance = ''
    cur.replies = {}
    cur.bug_ids = {}
    local bug_id_seen = {}
    local in_acceptance = false
    local in_reply = false
    local acc_lines = {}
    local cur_bug_id = nil
    local cur_reply_lines = {}
    local function add_bug_id(num)
      if num and num > 0 and not bug_id_seen[num] then
        bug_id_seen[num] = true
        table.insert(cur.bug_ids, num)
      end
    end
    local function flush_reply()
      if cur_bug_id then
        cur.replies[cur_bug_id] = vim.trim(table.concat(cur_reply_lines, '\n'))
        add_bug_id(cur_bug_id)
      end
      cur_bug_id = nil
      cur_reply_lines = {}
    end
    for _, l in ipairs(cur.lines) do
      if l:match('^##%s+验收') then
        if in_reply then
          flush_reply()
          in_reply = false
        end
        in_acceptance = true
      elseif l:match('^##%s+回复') then
        in_acceptance = false
        in_reply = true
      elseif l:match('^##%s+') then
        if in_reply then
          flush_reply()
          in_reply = false
        end
        in_acceptance = false
      elseif in_acceptance then
        table.insert(acc_lines, l)
      elseif in_reply then
        local bid = l:match('^###%s*[Bb][Uu][Gg][Ii][Dd]%s*[:：]?%s*#?(%d+)')
          or l:match('^###%s*[Bb][Uu][Gg]%s*[:：]?%s*#?(%d+)')
          or l:match('^###%s*#(%d+)')
        if bid then
          flush_reply()
          cur_bug_id = tonumber(bid)
          add_bug_id(cur_bug_id)
        elseif cur_bug_id then
          table.insert(cur_reply_lines, l)
        end
      end
    end
    flush_reply()
    cur.acceptance = vim.trim(table.concat(acc_lines, '\n'))
    table.sort(cur.bug_ids)
    table.insert(plans, cur)
    cur = nil
  end

  for _, l in ipairs(lines) do
    local pnum, ptitle = l:match('^#%s+PLAN%s+(%d+)%s*(.*)$')
    if pnum then
      finish_cur()
      cur = {
        index = tonumber(pnum) or (#plans + 1),
        title = vim.trim(ptitle or '') ~= '' and vim.trim(ptitle) or ('方案 ' .. pnum),
        lines = { l },
      }
    elseif cur then
      table.insert(cur.lines, l)
    end
  end
  finish_cur()

  if #plans == 0 and vim.trim(text or '') ~= '' then
    cur = {
      index = 1,
      title = '综合改进方案',
      lines = lines,
    }
    finish_cur()
  end
  return plans
end

--- Searches from BOTTOM to TOP for `### 继续改进` so earlier occurrences inside AI output never confuse extraction!
function M.extract_continue_improve_from_bottom(lines)
  if type(lines) == 'string' then
    lines = vim.split(lines:gsub('\r\n', '\n'), '\n', { plain = true })
  end
  local heading_idx = nil
  for i = #lines, 1, -1 do
    if lines[i]:match('^###%s*继续改进%s*$') then
      heading_idx = i
      break
    end
  end
  if not heading_idx then
    return ''
  end
  local tail = {}
  for i = heading_idx + 1, #lines do
    table.insert(tail, lines[i])
  end
  return vim.trim(table.concat(tail, '\n'))
end

local function fetch_prompt_text(scope_parts, name)
  if fix_state.hooks.get_prompt_fn then
    return fix_state.hooks.get_prompt_fn(scope_parts, name)
  end
  local script = vim.fs.joinpath(fix_state.repo_root, 'scripts', 'prompt-manager.mjs')
  local candidates = { scope_parts }
  if #scope_parts == 2 and scope_parts[1] == 'bug' and scope_parts[2] == 'pull' then
    table.insert(candidates, { 'bug', 'fix' })
  elseif #scope_parts == 2 and scope_parts[1] == 'bug' and scope_parts[2] == 'fix' then
    candidates = { { 'bug', 'pull' }, { 'bug', 'fix' } }
  end
  for _, parts in ipairs(candidates) do
    local cmd = { 'node', script }
    for _, p in ipairs(parts) do
      table.insert(cmd, p)
    end
    table.insert(cmd, 'get')
    table.insert(cmd, name)
    local obj = vim.system(cmd, { text = true }):wait()
    if obj.code == 0 and obj.stdout and obj.stdout ~= '' then
      return obj.stdout
    end
  end
  return ''
end

local function fetch_diff_comments_text(mb)
  if fix_state.hooks.get_diff_comments_fn then
    return fix_state.hooks.get_diff_comments_fn()
  end
  local rt = mb._get_runtime()
  local web_base = (rt.web_base or 'http://localhost:7567'):gsub('/+$', '')
  local res = vim.system({ 'curl', '-sf', '-m', '6', web_base .. '/api/diff-comments?format=text' }, { text = true }):wait()
  if res.code == 0 and res.stdout then
    return vim.trim(res.stdout)
  end
  -- Fallback directly from local comments.json via helper script
  local script = vim.fs.joinpath(fix_state.repo_root, 'scripts', 'version-diff-comments.mjs')
  local r2 = vim.system({ 'node', script, 'get' }, { text = true }):wait()
  if r2.code == 0 and r2.stdout then
    return vim.trim(r2.stdout)
  end
  return ''
end

local function lock_buffer_strict_readonly(bufnr)
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].readonly = true
  local nop_keys = { 'i', 'I', 'a', 'A', 'o', 'O', 'c', 'C', 'cc', 's', 'S', 'r', 'R', 'x', 'X', 'd', 'D', 'dd', 'p', 'P', 'u', 'gI', 'gi', '<Insert>' }
  for _, k in ipairs(nop_keys) do
    vim.keymap.set('n', k, '<Nop>', { buffer = bufnr, noremap = true, silent = true })
  end
  for _, k in ipairs({ 'i', 'I', 'a', 'A', 'c', 's', 'd', 'x', 'r', 'p', 'P' }) do
    vim.keymap.set('x', k, '<Nop>', { buffer = bufnr, noremap = true, silent = true })
  end
  local aug = vim.api.nvim_create_augroup('MajiangBugNoInsert_' .. tostring(bufnr), { clear = true })
  vim.api.nvim_create_autocmd('InsertEnter', {
    group = aug,
    buffer = bufnr,
    callback = function()
      vim.schedule(function()
        if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_get_current_buf() == bufnr then
          vim.cmd('stopinsert')
        end
      end)
    end,
  })
end

-- ==========================
-- Ctrl-P Style Floating Conversation Picker (No Input Box, 2 Panes, `x` Delete Confirm)
-- ==========================
function M.open_conversation_picker(opts)
  local dir = opts.dir
  local mode = opts.mode or 'analysis'
  local current_conv_id = opts.current_conv_id
  local on_select = opts.on_select
  local on_cancel = opts.on_cancel

  local total_w = math.max(80, math.floor(vim.o.columns * 0.88))
  local total_h = math.max(18, math.floor(vim.o.lines * 0.72))
  local left_w = math.max(34, math.floor(total_w * 0.42))
  local right_w = math.max(40, total_w - left_w - 3)
  local start_col = math.max(1, math.floor((vim.o.columns - total_w) / 2))
  local start_row = math.max(1, math.floor((vim.o.lines - total_h) / 2) - 1)

  local left_buf = vim.api.nvim_create_buf(false, true)
  local right_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[left_buf].bufhidden = 'wipe'
  vim.bo[right_buf].bufhidden = 'wipe'
  vim.bo[right_buf].filetype = 'markdown'

  local title_prefix = mode == 'fix' and ' 选择修复用 agy 会话 ' or ' 选择分析用 agy 会话 '
  local left_win = vim.api.nvim_open_win(left_buf, true, {
    relative = 'editor',
    row = start_row,
    col = start_col,
    width = left_w,
    height = total_h,
    style = 'minimal',
    border = 'rounded',
    title = title_prefix .. '(Enter确认 x删除 q取消) ',
    title_pos = 'center',
  })
  local right_win = vim.api.nvim_open_win(right_buf, false, {
    relative = 'editor',
    row = start_row,
    col = start_col + left_w + 2,
    width = right_w,
    height = total_h,
    style = 'minimal',
    border = 'rounded',
    title = ' 详细描述与最后一次任务输出 (<C-d>/<C-u>滚动) ',
    title_pos = 'center',
  })

  vim.wo[left_win].cursorline = true
  vim.wo[left_win].wrap = false
  vim.wo[right_win].wrap = true

  local entries = {}

  local function close_picker()
    if vim.api.nvim_win_is_valid(left_win) then
      pcall(vim.api.nvim_win_close, left_win, true)
    end
    if vim.api.nvim_win_is_valid(right_win) then
      pcall(vim.api.nvim_win_close, right_win, true)
    end
  end

  local function render_preview(idx)
    local item = entries[idx]
    local plines = {}
    if not item then
      plines = { '（无可选会话）' }
    else
      table.insert(plines, '# ' .. tostring(item.brief or item.id))
      table.insert(plines, '')
      table.insert(plines, '- **会话 ID**：`' .. tostring(item.id) .. '`')
      if not item.is_new then
        table.insert(plines, '- **类型**：' .. (item.kind == 'fix' and '修复会话' or '分析会话'))
        if tonumber(item.created_at) and tonumber(item.created_at) > 0 then
          table.insert(plines, '- **创建时间**：' .. os.date('%Y-%m-%d %H:%M:%S', tonumber(item.created_at)))
        end
        if tonumber(item.updated_at) and tonumber(item.updated_at) > 0 then
          table.insert(plines, '- **最后使用**：' .. os.date('%Y-%m-%d %H:%M:%S', tonumber(item.updated_at)))
        end
      end
      table.insert(plines, '')
      table.insert(plines, '## 详细描述')
      local det = tostring(item.detail or '（无详细描述）'):gsub('\r\n', '\n')
      for _, l in ipairs(vim.split(det, '\n', { plain = true })) do
        table.insert(plines, l)
      end
      table.insert(plines, '')
      table.insert(plines, '## 最后一次任务输出')
      local lo = tostring(item.last_output or '（暂无输出）'):gsub('\r\n', '\n')
      if lo == '' then
        lo = '（暂无输出）'
      end
      for _, l in ipairs(vim.split(lo, '\n', { plain = true })) do
        table.insert(plines, l)
      end
    end
    vim.bo[right_buf].modifiable = true
    vim.bo[right_buf].readonly = false
    vim.api.nvim_buf_set_lines(right_buf, 0, -1, false, plines)
    vim.bo[right_buf].modifiable = false
    vim.bo[right_buf].readonly = true
    if vim.api.nvim_win_is_valid(right_win) then
      pcall(vim.api.nvim_win_set_cursor, right_win, { 1, 0 })
    end
  end

  local function refresh_list(preferred_row)
    local store = M.load_conv_store(dir)
    local default_row
    entries, default_row = M.build_picker_entries(store, mode, current_conv_id)
    local lines = {}
    for _, item in ipairs(entries) do
      if item.is_new then
        table.insert(lines, '  + <new>  新建 agy 会话')
      else
        local ts = (tonumber(item.updated_at) and tonumber(item.updated_at) > 0)
            and os.date('%m-%d %H:%M', tonumber(item.updated_at))
          or '--:--'
        local short_id = tostring(item.id):sub(1, 8)
        table.insert(lines, string.format('  %s %s [%s] %s', item.tag or '', ts, short_id, tostring(item.brief or '')))
      end
    end
    if #lines == 0 then
      lines = { '  + <new>  新建 agy 会话' }
    end
    vim.bo[left_buf].modifiable = true
    vim.bo[left_buf].readonly = false
    vim.api.nvim_buf_set_lines(left_buf, 0, -1, false, lines)
    lock_buffer_strict_readonly(left_buf)
    local row = math.max(1, math.min(preferred_row or default_row, #entries))
    if vim.api.nvim_win_is_valid(left_win) then
      pcall(vim.api.nvim_win_set_cursor, left_win, { row, 0 })
    end
    render_preview(row)
  end

  local function open_delete_confirm(item, row_idx)
    local cbuf = vim.api.nvim_create_buf(false, true)
    vim.bo[cbuf].bufhidden = 'wipe'
    local cw = 58
    local ch = 6
    local clines = {
      '  ⚠ 确认删除该 agy 会话吗？',
      '',
      '  ID  : ' .. tostring(item.id),
      '  描述: ' .. tostring(item.brief or ''),
      '',
      '  按 [x] 确认删除    按 [c] 取消',
    }
    vim.api.nvim_buf_set_lines(cbuf, 0, -1, false, clines)
    lock_buffer_strict_readonly(cbuf)
    local cwin = vim.api.nvim_open_win(cbuf, true, {
      relative = 'editor',
      row = math.max(1, math.floor((vim.o.lines - ch) / 2)),
      col = math.max(1, math.floor((vim.o.columns - cw) / 2)),
      width = cw,
      height = ch,
      style = 'minimal',
      border = 'double',
      title = ' 二次确认删除会话 ',
      title_pos = 'center',
    })
    local function close_confirm()
      if vim.api.nvim_win_is_valid(cwin) then
        pcall(vim.api.nvim_win_close, cwin, true)
      end
      if vim.api.nvim_win_is_valid(left_win) then
        pcall(vim.api.nvim_set_current_win, left_win)
      end
    end
    vim.keymap.set('n', 'x', function()
      close_confirm()
      M.delete_conversation_record(dir, item.id)
      vim.notify('[majiang bug fix] 已删除会话：' .. tostring(item.id):sub(1, 8), vim.log.levels.INFO)
      refresh_list(math.min(row_idx, math.max(1, #entries - 1)))
    end, { buffer = cbuf, noremap = true, silent = true })
    for _, ck in ipairs({ 'c', 'q', '<Esc>' }) do
      vim.keymap.set('n', ck, close_confirm, { buffer = cbuf, noremap = true, silent = true })
    end
  end

  refresh_list()

  local aug = vim.api.nvim_create_augroup('MajiangBugPicker_' .. tostring(left_buf), { clear = true })
  vim.api.nvim_create_autocmd('CursorMoved', {
    group = aug,
    buffer = left_buf,
    callback = function()
      if not vim.api.nvim_win_is_valid(left_win) then
        return
      end
      local r = vim.api.nvim_win_get_cursor(left_win)[1]
      render_preview(r)
    end,
  })

  local function map_left(lhs, rhs)
    vim.keymap.set('n', lhs, rhs, { buffer = left_buf, noremap = true, silent = true })
  end
  map_left('<C-n>', 'j')
  map_left('<C-p>', 'k')
  map_left('<CR>', function()
    local r = vim.api.nvim_win_get_cursor(left_win)[1]
    local item = entries[r]
    close_picker()
    if item and on_select then
      on_select(item)
    end
  end)
  map_left('x', function()
    local r = vim.api.nvim_win_get_cursor(left_win)[1]
    local item = entries[r]
    if not item or item.is_new then
      vim.notify('[majiang bug fix] <new> 选项不可删除', vim.log.levels.WARN)
      return
    end
    open_delete_confirm(item, r)
  end)
  for _, qk in ipairs({ 'q', '<Esc>' }) do
    map_left(qk, function()
      close_picker()
      if on_cancel then
        on_cancel()
      end
    end)
  end
  map_left('<C-d>', function()
    if vim.api.nvim_win_is_valid(right_win) then
      vim.api.nvim_win_call(right_win, function()
        local cur = vim.api.nvim_win_get_cursor(0)[1]
        local total = vim.api.nvim_buf_line_count(right_buf)
        pcall(vim.api.nvim_win_set_cursor, 0, { math.min(total, cur + 10), 0 })
      end)
    end
  end)
  map_left('<C-u>', function()
    if vim.api.nvim_win_is_valid(right_win) then
      vim.api.nvim_win_call(right_win, function()
        local cur = vim.api.nvim_win_get_cursor(0)[1]
        pcall(vim.api.nvim_win_set_cursor, 0, { math.max(1, cur - 10), 0 })
      end)
    end
  end)

  return { left_buf = left_buf, right_buf = right_buf, left_win = left_win, right_win = right_win, entries = entries }
end

-- ==========================
-- Dynamic `agy models` Loader & Floating Model Picker (Default Pre-Selected)
-- ==========================
function M.read_default_agy_model(settings_path)
  local sp = settings_path or vim.env.MAJIANG_AGY_SETTINGS_PATH or vim.fs.joinpath(vim.fn.expand('~'), '.gemini', 'antigravity-cli', 'settings.json')
  local raw = read_file(sp)
  if not raw or raw == '' then
    return '', ''
  end
  local ok, dec = pcall(vim.json.decode, raw)
  if ok and type(dec) == 'table' and type(dec.model) == 'string' then
    local name = vim.trim(dec.model)
    if name == '' then
      return '', ''
    end
    local full = name
    if type(dec.orchestrator) == 'table' then
      local parts = {}
      if type(dec.orchestrator.planner) == 'string' and vim.trim(dec.orchestrator.planner) ~= '' then
        table.insert(parts, '规划: ' .. vim.trim(dec.orchestrator.planner))
      end
      if type(dec.orchestrator.executor) == 'string' and vim.trim(dec.orchestrator.executor) ~= '' then
        table.insert(parts, '执行: ' .. vim.trim(dec.orchestrator.executor))
      end
      if #parts > 0 then
        full = name .. '（' .. table.concat(parts, ' / ') .. '）'
      end
    end
    return name, full
  end
  return '', ''
end

function M.format_model_display(model_id, settings_path)
  if model_id and model_id ~= '' and model_id ~= '<default>' then
    return tostring(model_id)
  end
  local short_name, full_desc = M.read_default_agy_model(settings_path)
  if full_desc ~= '' then
    return '默认模型 · ' .. full_desc
  end
  if short_name ~= '' then
    return '默认模型 · ' .. short_name
  end
  return '默认模型（跟随 agy 配置）'
end

function M.format_runner_header_preview(info)
  info = info or {}
  local conv_id = info.conversation_id
  local conv_text = (conv_id and conv_id ~= '' and conv_id ~= '<new>') and ('复用会话 ' .. tostring(conv_id)) or '新建会话 (<new>)'
  local model_text = M.format_model_display(info.model, info.settings_path)
  return {
    '═══════════════════════════════════════════════════════════',
    ' 🤖 [majiang bug pull] 启动 agy 无头执行：' .. tostring(info.title or 'AI 任务'),
    ' 工作目录 : ' .. tostring(info.cwd or fix_state.repo_root or ''),
    ' 会话模式 : ' .. conv_text,
    ' 指定模型 : ' .. model_text,
    ' 交互提示 : Ctrl+C 打断并弹出悬浮提示词窗（输入 /model 回车切模型）',
    '═══════════════════════════════════════════════════════════',
  }
end

function M.parse_agy_models_output(raw_text)
  local out = {}
  local seen = {}
  local cleaned = tostring(raw_text or ''):gsub('\27%[[0-9;]*[A-Za-z]', ''):gsub('\r', '\n')
  for _, line in ipairs(vim.split(cleaned, '\n', { plain = true })) do
    local s = vim.trim(line)
    if s ~= '' and not s:find('Fetching available models', 1, true) then
      local id, label = s:match('^([%w%-%._]+)\t+(.+)$')
      if not id then
        id, label = s:match('^([%w%-%._]+)%s%s+(.+)$')
      end
      if id and label then
        label = vim.trim(label)
        if not seen[id] then
          seen[id] = true
          table.insert(out, { id = id, label = label })
        end
      end
    end
  end
  return out
end

function M.fetch_available_models(opts)
  opts = opts or {}
  local default_name = opts.default_model_name
  local default_full = ''
  if default_name == nil then
    default_name, default_full = M.read_default_agy_model(opts.settings_path)
  else
    default_full = default_name
  end

  local raw_models = nil
  if fix_state.hooks.list_models_fn then
    raw_models = fix_state.hooks.list_models_fn(opts)
  elseif not opts.force_refresh and type(fix_state.cached_models) == 'table' and #fix_state.cached_models > 0 then
    raw_models = fix_state.cached_models
  else
    local agy_bin = vim.env.MAJIANG_AGY_BIN or 'agy'
    local ok_sys, obj = pcall(function()
      return vim.system({ agy_bin, 'models' }, { text = true }):wait(8000)
    end)
    if ok_sys and obj and obj.code == 0 and obj.stdout and obj.stdout ~= '' then
      raw_models = M.parse_agy_models_output(obj.stdout)
      if #raw_models > 0 then
        fix_state.cached_models = raw_models
      end
    end
  end
  raw_models = type(raw_models) == 'table' and raw_models or {}

  local entries = {
    {
      id = '<default>',
      is_default = true,
      label = default_full ~= '' and ('默认模型 · ' .. default_full) or '默认模型（跟随 agy 配置）',
      short_label = default_name ~= '' and ('默认(' .. default_name .. ')') or '默认模型',
    },
  }
  for _, m in ipairs(raw_models) do
    if type(m) == 'table' and m.id and m.id ~= '' then
      local is_cfg_def = (default_name ~= '' and (m.id == default_name or m.label == default_name))
      table.insert(entries, {
        id = tostring(m.id),
        is_default = false,
        is_configured_default = is_cfg_def,
        label = tostring(m.label or m.id),
        short_label = tostring(m.label or m.id),
      })
    end
  end
  return entries, default_name
end

function M.open_model_picker(opts)
  opts = opts or {}
  local on_select = opts.on_select
  local on_cancel = opts.on_cancel
  local stage_title = opts.title or '选择 agy 模型'
  local selected_model = opts.selected_model or '<default>'

  local entries = M.fetch_available_models(opts)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].filetype = 'majiang_bug_model_picker'

  local max_w = 72
  local h = math.max(6, math.min(math.floor(vim.o.lines * 0.65), #entries + 2))
  local w = math.min(max_w, math.max(54, math.floor(vim.o.columns * 0.65)))
  local row = math.max(1, math.floor((vim.o.lines - h) / 2))
  local col = math.max(2, math.floor((vim.o.columns - w) / 2))

  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    row = row,
    col = col,
    width = w,
    height = h,
    style = 'minimal',
    border = 'rounded',
    title = ' 🤖 ' .. stage_title .. ' (j/k · 回车确认 · r 刷新 · q/Esc 取消) ',
    title_pos = 'center',
  })
  vim.wo[win].cursorline = true
  vim.wo[win].wrap = false

  local function render_models(target_id)
    local lines = {}
    local target_row = 1
    for idx, it in ipairs(entries) do
      if it.is_default then
        table.insert(lines, string.format(' ★ [默认] %s', it.label))
      else
        local def_tag = it.is_configured_default and ' [当前默认]' or ''
        table.insert(lines, string.format('   %-30s  %s%s', it.id, it.label, def_tag))
      end
      if target_id and target_id ~= '' and it.id == target_id then
        target_row = idx
      end
    end
    vim.bo[buf].modifiable = true
    vim.bo[buf].readonly = false
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    lock_buffer_strict_readonly(buf)
    pcall(vim.api.nvim_win_set_cursor, win, { target_row, 0 })
  end

  render_models(selected_model)

  local function close_picker()
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end

  local function map_m(lhs, rhs)
    vim.keymap.set('n', lhs, rhs, { buffer = buf, noremap = true, silent = true })
  end
  map_m('<C-n>', 'j')
  map_m('<C-p>', 'k')
  map_m('<CR>', function()
    local r = vim.api.nvim_win_get_cursor(win)[1]
    local item = entries[r] or entries[1]
    close_picker()
    if item and on_select then
      on_select(item)
    end
  end)
  map_m('r', function()
    vim.notify('[majiang bug fix] 正在从 agy models 刷新可用模型列表...', vim.log.levels.INFO)
    local cur_row = vim.api.nvim_win_get_cursor(win)[1]
    local cur_id = entries[cur_row] and entries[cur_row].id or selected_model
    entries = M.fetch_available_models(vim.tbl_extend('force', opts, { force_refresh = true }))
    render_models(cur_id)
  end)
  for _, qk in ipairs({ 'q', '<Esc>' }) do
    map_m(qk, function()
      close_picker()
      if on_cancel then
        on_cancel()
      end
    end)
  end

  return { buf = buf, win = win, entries = entries }
end

-- ==========================
-- Failure Persistence & Floating Interrupt Prompt (`Ctrl+C` + `/model` Model Switch)
-- ==========================
function M.append_failure_reason_to_prompt(filepath, reason_text)
  if not filepath or filepath == '' then
    return nil
  end
  local existing = read_file(filepath) or ''
  local clean_reason = vim.trim(tostring(reason_text or '未知错误')):gsub('\r\n', '\n')
  if clean_reason == '' then
    clean_reason = '执行失败（无具体错误详情）'
  end
  local entry = string.format('> ❌ 执行失败（%s）：%s', os.date('%Y-%m-%d %H:%M:%S'), clean_reason)
  local trimmed = vim.trim(existing)
  local next_text = (trimmed ~= '' and (trimmed .. '\n\n') or '') .. entry .. '\n'
  write_file(filepath, next_text)
  return next_text
end

local function extract_term_tail(bufnr, max_lines)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return ''
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local non_empty = {}
  for i = #lines, 1, -1 do
    local s = vim.trim(lines[i] or ''):gsub('\27%[[0-9;]*[A-Za-z]', '')
    if s ~= '' and not s:match('^%[Process exited') then
      table.insert(non_empty, 1, s)
      if #non_empty >= (max_lines or 4) then
        break
      end
    end
  end
  return table.concat(non_empty, ' | ')
end

local function read_out_json_safe(out_json)
  if not out_json or out_json == '' then
    return nil
  end
  local raw = read_file(out_json)
  if not raw or raw == '' then
    return nil
  end
  local pok, dec = pcall(vim.json.decode, raw)
  if pok and type(dec) == 'table' then
    return dec
  end
  return nil
end

function M.open_interrupt_prompt_float(ctx)
  ctx = ctx or {}
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].filetype = 'majiang_bug_interrupt_prompt'
  vim.bo[buf].modifiable = true
  vim.bo[buf].readonly = false
  vim.bo[buf].swapfile = false

  local w = math.max(58, math.floor(vim.o.columns * 0.72))
  local h = math.max(8, math.min(14, math.floor(vim.o.lines * 0.34)))
  local row = math.max(2, vim.o.lines - h - 4)
  local col = math.max(2, math.floor((vim.o.columns - w) / 2))

  local function current_title()
    local m_disp = M.format_model_display(ctx.get_model and ctx.get_model() or ctx.model)
    return string.format(' ⏸ 已打断 agy（%s）| 输入提示词或 /model 切模型 · [Ctrl+Enter]发送 · Normal按[c]取消 ', m_disp)
  end

  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    row = row,
    col = col,
    width = w,
    height = h,
    style = 'minimal',
    border = 'rounded',
    title = current_title(),
    title_pos = 'center',
  })
  vim.wo[win].wrap = true

  local function close_float()
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end

  local function open_model_switch()
    local cur_m = (ctx.get_model and ctx.get_model()) or ctx.model or '<default>'
    M.open_model_picker({
      title = '切换当前 agy 执行模型',
      selected_model = cur_m,
      on_select = function(picked_model)
        if ctx.on_model_selected then
          ctx.on_model_selected(picked_model)
        else
          ctx.model = picked_model.id
        end
        local header_lines = M.format_runner_header_preview({
          title = ctx.title,
          cwd = fix_state.repo_root,
          conversation_id = (ctx.get_conv_id and ctx.get_conv_id()) or ctx.conversation_id,
          model = picked_model.id,
        })
        ctx.last_header_lines = header_lines
        if ctx.on_header_reprinted then
          ctx.on_header_reprinted(header_lines, picked_model)
        end
        -- Also display refreshed header immediately inside/below the output area & notify
        if ctx.term_buf and vim.api.nvim_buf_is_valid(ctx.term_buf) then
          local chan = vim.b[ctx.term_buf].terminal_job_id
          if type(chan) == 'number' and chan > 0 then
            pcall(vim.api.nvim_chan_send, chan, '\r\n' .. table.concat(header_lines, '\r\n') .. '\r\n')
          end
        end
        vim.notify('[majiang bug pull] 已切换模型并刷新信息头：' .. M.format_model_display(picked_model.id), vim.log.levels.INFO)
        if vim.api.nvim_buf_is_valid(buf) then
          vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '' })
        end
        if vim.api.nvim_win_is_valid(win) then
          pcall(vim.api.nvim_win_set_config, win, { title = current_title(), title_pos = 'center' })
          pcall(vim.api.nvim_set_current_win, win)
          pcall(vim.api.nvim_win_set_cursor, win, { 1, 0 })
        end
      end,
      on_cancel = function()
        if vim.api.nvim_win_is_valid(win) then
          pcall(vim.api.nvim_set_current_win, win)
        end
      end,
    })
  end

  local function send_prompt()
    if vim.fn.mode():sub(1, 1) == 'i' then
      vim.cmd('stopinsert')
    end
    local raw_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local text = vim.trim(table.concat(raw_lines, '\n'))
    if text:lower() == '/model' then
      open_model_switch()
      return
    end
    close_float()
    if ctx.on_send then
      ctx.on_send(text)
    end
  end

  local function cancel_float()
    if vim.fn.mode():sub(1, 1) == 'i' then
      vim.cmd('stopinsert')
    end
    close_float()
    if ctx.on_cancel then
      ctx.on_cancel()
    end
  end

  -- `c` in Normal mode cancels the floating sub-window
  vim.keymap.set('n', 'c', cancel_float, { buffer = buf, noremap = true, silent = true, desc = 'Majiang Bug Pull: 取消发送提示词' })
  vim.keymap.set('n', '<Esc>', cancel_float, { buffer = buf, noremap = true, silent = true, desc = 'Majiang Bug Pull: 取消发送提示词' })

  -- `<C-CR>` (and `<leader><CR>` backup) sends the prompt in Normal or Insert mode
  vim.keymap.set({ 'n', 'i' }, '<C-CR>', send_prompt, { buffer = buf, noremap = true, silent = true, desc = 'Majiang Bug Pull: 发送提示词继续执行' })
  vim.keymap.set({ 'n', 'i' }, '<leader><CR>', send_prompt, { buffer = buf, noremap = true, silent = true, desc = 'Majiang Bug Pull: 发送提示词继续执行（备用键）' })

  -- Typing `/model` and pressing `<CR>` immediately enters Model Selection page!
  vim.keymap.set('n', '<CR>', function()
    local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n'))
    if text:lower() == '/model' then
      open_model_switch()
    end
  end, { buffer = buf, noremap = true, silent = true, desc = 'Majiang Bug Pull: 输入 /model 回车切换模型' })

  vim.keymap.set('i', '<CR>', function()
    local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n'))
    if text:lower() == '/model' then
      vim.schedule(function()
        if vim.fn.mode():sub(1, 1) == 'i' then
          vim.cmd('stopinsert')
        end
        open_model_switch()
      end)
      return ''
    end
    return '<CR>'
  end, { buffer = buf, expr = true, noremap = true, silent = true, desc = 'Majiang Bug Pull: 输入 /model 回车切换模型' })

  return { buf = buf, win = win, open_model_switch = open_model_switch }
end

-- ==========================
-- Terminal Execution Wrapper (`:term` with `bufhidden=hide` Background Survival & `Ctrl+C` Interrupt)
-- ==========================
local function run_in_term(cmd_list, title, on_done, term_opts)
  term_opts = term_opts or {}
  if fix_state.hooks.run_term_fn then
    fix_state.hooks.run_term_fn(cmd_list, title, on_done, term_opts)
    return
  end
  vim.cmd('enew')
  local term_buf = vim.api.nvim_get_current_buf()
  -- Bug #77: Keep terminal alive in background (`bufhidden = 'hide'`) when user switches directories or buffers!
  vim.bo[term_buf].bufhidden = 'hide'
  vim.bo[term_buf].buflisted = true
  vim.bo[term_buf].swapfile = false
  vim.wo.statusline = ' [majiang bug pull · ' .. tostring(title or '执行中') .. '] 实时日志中（可自由切目录 · Ctrl+C 打断发指令或切模型） '

  local ctx = {
    term_buf = term_buf,
    job_id = nil,
    title = title,
    cmd_list = cmd_list,
    term_opts = term_opts,
    interrupted_by_user = false,
    restarting = false,
    completed_notified = false,
    last_header_lines = nil,
  }
  fix_state.active_term_ctx = ctx

  local function finish_fail_return(exit_code, tail_txt)
    if ctx.completed_notified then
      return
    end
    ctx.completed_notified = true
    if vim.api.nvim_buf_is_valid(term_buf) then
      pcall(vim.api.nvim_buf_delete, term_buf, { force = true })
    end
    if fix_state.active_term_ctx == ctx then
      fix_state.active_term_ctx = nil
    end
    if on_done then
      on_done(false, exit_code, tail_txt)
    end
  end

  local function trigger_ctrl_c_interrupt()
    if vim.fn.mode():sub(1, 1) == 't' or vim.fn.mode():sub(1, 1) == 'i' then
      pcall(vim.cmd, 'stopinsert')
    end
    ctx.interrupted_by_user = true
    if type(ctx.job_id) == 'number' and ctx.job_id > 0 then
      pcall(vim.fn.jobstop, ctx.job_id)
    end
    if term_opts.on_interrupt_open then
      term_opts.on_interrupt_open(ctx, function(new_text)
        ctx.restarting = true
        if vim.api.nvim_buf_is_valid(term_buf) then
          pcall(vim.api.nvim_buf_delete, term_buf, { force = true })
        end
        if fix_state.active_term_ctx == ctx then
          fix_state.active_term_ctx = nil
        end
        if term_opts.on_interrupt_send then
          term_opts.on_interrupt_send(new_text, ctx)
        end
      end, function()
        if vim.api.nvim_buf_is_valid(term_buf) then
          local wins = vim.fn.win_findbuf(term_buf)
          if wins and wins[1] and vim.api.nvim_win_is_valid(wins[1]) then
            pcall(vim.api.nvim_set_current_win, wins[1])
            vim.wo[wins[1]].statusline = ' [majiang bug pull · 已打断暂停] 按 Ctrl+C 再次打开悬浮输入框，按 q 返回提示词页 '
          end
          vim.keymap.set('n', 'q', function()
            finish_fail_return(130, '用户按 Ctrl+C 手动打断执行')
          end, { buffer = term_buf, noremap = true, silent = true })
        end
      end)
    end
  end

  if term_opts.enable_ctrl_c_interrupt then
    vim.keymap.set('n', '<C-c>', trigger_ctrl_c_interrupt, { buffer = term_buf, noremap = true, silent = true, desc = 'Majiang Bug Pull: 打断 agy 并弹出悬浮输入框' })
    vim.keymap.set('t', '<C-c>', function()
      vim.schedule(trigger_ctrl_c_interrupt)
    end, { buffer = term_buf, noremap = true, silent = true, desc = 'Majiang Bug Pull: 打断 agy 并弹出悬浮输入框' })
  end

  ctx.job_id = vim.fn.termopen(cmd_list, {
    cwd = fix_state.repo_root,
    on_exit = function(_, exit_code)
      vim.schedule(function()
        if ctx.interrupted_by_user or ctx.restarting then
          return
        end
        if exit_code == 0 then
          ctx.completed_notified = true
          if vim.api.nvim_buf_is_valid(term_buf) then
            pcall(vim.api.nvim_buf_delete, term_buf, { force = true })
          end
          if fix_state.active_term_ctx == ctx then
            fix_state.active_term_ctx = nil
          end
          if on_done then
            on_done(true, exit_code, '')
          end
        else
          local tail_txt = extract_term_tail(term_buf, 4)
          if term_opts.on_failure_persist then
            pcall(term_opts.on_failure_persist, exit_code, tail_txt)
          end
          local visible_wins = vim.api.nvim_buf_is_valid(term_buf) and vim.fn.win_findbuf(term_buf) or {}
          if #visible_wins == 0 then
            vim.notify(string.format('[majiang bug pull] %s 执行失败（退出码 %d），已将失败原因追加至提示词页最末尾', tostring(title), exit_code), vim.log.levels.ERROR)
            finish_fail_return(exit_code, tail_txt)
            return
          end
          vim.notify(string.format('[majiang bug pull] %s 执行失败（退出码 %d），已将失败原因追加至提示词页末尾（按 q 返回提示词页）', tostring(title), exit_code), vim.log.levels.ERROR)
          vim.keymap.set('n', 'q', function()
            finish_fail_return(exit_code, tail_txt)
          end, { buffer = term_buf, noremap = true, silent = true })
        end
      end)
    end,
  })
  -- Scroll to bottom smoothly
  pcall(vim.cmd, 'normal! G')
  return ctx
end

local function build_failure_reason_text(res, exit_code, term_tail)
  local parts = {}
  if res and type(res.error) == 'string' and vim.trim(res.error) ~= '' then
    table.insert(parts, vim.trim(res.error))
  end
  if res and type(res.status) == 'string' and res.status ~= '' and res.status ~= 'UNKNOWN' and res.status ~= 'SUCCESS' then
    table.insert(parts, 'status=' .. res.status)
  end
  if exit_code ~= nil and tonumber(exit_code) ~= 0 then
    table.insert(parts, 'exitCode=' .. tostring(exit_code))
  end
  if #parts == 0 and type(term_tail) == 'string' and vim.trim(term_tail) ~= '' then
    table.insert(parts, vim.trim(term_tail))
  end
  if #parts == 0 then
    table.insert(parts, 'agy 执行未返回成功结果')
  end
  return table.concat(parts, ' · ')
end

local function run_agy_task(mb, params, cb)
  local rt = mb._get_runtime()
  local runner = vim.fs.joinpath(fix_state.repo_root, 'scripts', 'agy-headless-runner.mjs')
  local active_conv = params.conversation_id
  local active_model = params.model or '<default>'
  local active_prompt_file = params.prompt_file
  local active_out_json = params.out_json
  local failure_persisted = false

  local function persist_failure_once(exit_code, term_tail)
    if failure_persisted or not params.failure_prompt_file then
      return nil
    end
    failure_persisted = true
    local parsed = read_out_json_safe(active_out_json)
    local reason = build_failure_reason_text(parsed, exit_code, term_tail)
    M.append_failure_reason_to_prompt(params.failure_prompt_file, reason)
    return reason
  end

  local function launch_with(prompt_path, out_path, conv_id, model_id)
    active_prompt_file = prompt_path
    active_out_json = out_path
    active_conv = conv_id
    active_model = model_id or '<default>'
    failure_persisted = false

    local cmd = {
      'node',
      runner,
      '--prompt-file',
      active_prompt_file,
      '--out-json',
      active_out_json,
      '--cwd',
      fix_state.repo_root,
      '--title',
      params.title or 'AI 任务',
    }
    if active_conv and active_conv ~= '' and active_conv ~= '<new>' then
      table.insert(cmd, '--conversation')
      table.insert(cmd, active_conv)
    end
    if active_model and active_model ~= '' and active_model ~= '<default>' then
      table.insert(cmd, '--model')
      table.insert(cmd, active_model)
    end

    local term_opts = {
      enable_ctrl_c_interrupt = true,
      on_failure_persist = function(exit_code, term_tail)
        persist_failure_once(exit_code, term_tail)
      end,
      on_interrupt_open = function(ctx, on_send_cb, on_cancel_cb)
        -- Pick up any conversationId already emitted during `init`
        local snap = read_out_json_safe(active_out_json)
        if snap and snap.conversationId and snap.conversationId ~= '' then
          active_conv = snap.conversationId
          if params.set_last_analysis then
            fix_state.analysis_conv_id = active_conv
          end
          if params.set_last_fix then
            fix_state.fix_conv_id = active_conv
          end
          M.write_exit_info()
        end
        M.open_interrupt_prompt_float({
          term_buf = ctx.term_buf,
          title = params.title,
          model = active_model,
          conversation_id = active_conv,
          get_model = function()
            return active_model
          end,
          get_conv_id = function()
            return active_conv
          end,
          on_model_selected = function(picked_model)
            active_model = picked_model.id
            local lbl = picked_model.short_label or picked_model.label
            if params.kind == 'analysis' then
              fix_state.analysis_model = picked_model.id
              fix_state.analysis_model_label = lbl
            else
              fix_state.fix_model = picked_model.id
              fix_state.fix_model_label = lbl
            end
          end,
          on_send = function(user_text)
            on_send_cb(user_text)
          end,
          on_cancel = on_cancel_cb,
        })
      end,
      on_interrupt_send = function(user_text)
        fix_state.interrupt_round = (fix_state.interrupt_round or 0) + 1
        local r = fix_state.interrupt_round
        local next_pfile = vim.fs.joinpath(fix_state.session_dir, string.format('interrupt_%d_prompt.md', r))
        local next_ofile = vim.fs.joinpath(fix_state.session_dir, string.format('interrupt_%d_result.json', r))
        local has_conv = active_conv and active_conv ~= '' and active_conv ~= '<new>'
        local next_prompt = ''
        if has_conv then
          next_prompt = (user_text ~= '' and user_text)
            or '请继续完成刚才中断的当前任务，严格按原要求与格式输出完整结果。'
        else
          local orig_prompt = read_file(active_prompt_file) or ''
          if user_text ~= '' then
            next_prompt = orig_prompt .. '\n\n---\n用户补充要求：\n' .. user_text
          else
            next_prompt = orig_prompt
          end
        end
        write_file(next_pfile, next_prompt .. '\n')
        launch_with(next_pfile, next_ofile, active_conv, active_model)
      end,
    }

    run_in_term(cmd, params.title or 'agy 执行中', function(ok, exit_code, term_tail)
      local res = read_out_json_safe(active_out_json)
      if not ok then
        local reason = persist_failure_once(exit_code, term_tail) or build_failure_reason_text(res, exit_code, term_tail)
        local fail_res = res or {}
        fail_res.ok = false
        fail_res.exit_code = exit_code
        fail_res.error = reason
        fail_res.term_tail = term_tail
        if fail_res.conversationId and fail_res.conversationId ~= '' then
          if params.set_last_analysis then
            fix_state.analysis_conv_id = fail_res.conversationId
          end
          if params.set_last_fix then
            fix_state.fix_conv_id = fail_res.conversationId
          end
          M.write_exit_info()
        end
        if cb then
          cb(fail_res)
        end
        return
      end
      res = res or { ok = false, error = '无法读取 agy 输出结果' }
      if not res.ok then
        local reason = persist_failure_once(exit_code, term_tail) or build_failure_reason_text(res, exit_code, term_tail)
        res.error = reason
      end
      if res.conversationId and res.conversationId ~= '' then
        M.upsert_conversation(rt.dir, {
          id = res.conversationId,
          kind = params.kind or 'analysis',
          brief = params.brief,
          detail = params.detail,
          last_output = res.response or '',
          set_last_analysis = params.set_last_analysis,
          set_last_fix = params.set_last_fix,
        })
        if params.set_last_analysis then
          fix_state.analysis_conv_id = res.conversationId
        end
        if params.set_last_fix then
          fix_state.fix_conv_id = res.conversationId
        end
        M.write_exit_info()
      end
      if cb then
        cb(res)
      end
    end, term_opts)
  end

  launch_with(active_prompt_file, active_out_json, active_conv, active_model)
end

-- ==========================
-- State Machine Implementation
-- ==========================
local function protect_readonly_top_prefix(bufnr, prefix_end_row, warn_msg)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) or not prefix_end_row or prefix_end_row < 1 then
    return
  end
  local all_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local end_idx = math.min(#all_lines, prefix_end_row)
  if end_idx < 1 then
    return
  end
  local prefix = {}
  for i = 1, end_idx do
    table.insert(prefix, all_lines[i])
  end
  if #all_lines <= end_idx then
    vim.api.nvim_buf_set_lines(bufnr, end_idx, end_idx, false, { '' })
  end
  vim.b[bufnr].majiang_fix_ro_prefix = prefix
  local guard_active = false
  local notice = warn_msg or '[majiang bug fix] 顶部已提交内容只读，请在下方可编辑区域修改'

  local function min_edit_row()
    local ro = vim.b[bufnr].majiang_fix_ro_prefix
    return (type(ro) == 'table' and #ro > 0) and (#ro + 1) or 1
  end

  local function warn_ro()
    pcall(vim.api.nvim_echo, { { notice, 'WarningMsg' } }, false, {})
  end

  local ro_normal_keys = {
    'x', 'X', 'd', 'D', 'dd', 'c', 'C', 'cc', 's', 'S',
    'r', 'R', 'p', 'P', 'J', 'gJ', '~', 'g~', 'gu', 'gU', '<Del>', '<BS>',
  }
  for _, k in ipairs(ro_normal_keys) do
    vim.keymap.set('n', k, function()
      if vim.api.nvim_win_get_cursor(0)[1] < min_edit_row() then
        warn_ro()
        return ''
      end
      return k
    end, { buffer = bufnr, expr = true, noremap = true, silent = true, desc = 'Majiang Bug Fix: 保护顶部已提交只读内容' })
  end
  vim.keymap.set('n', 'O', function()
    if vim.api.nvim_win_get_cursor(0)[1] <= min_edit_row() then
      warn_ro()
      return ''
    end
    return 'O'
  end, { buffer = bufnr, expr = true, noremap = true, silent = true, desc = 'Majiang Bug Fix: 禁止在只读边界上方插入行' })
  vim.keymap.set('n', 'o', function()
    if vim.api.nvim_win_get_cursor(0)[1] < min_edit_row() then
      warn_ro()
      return ''
    end
    return 'o'
  end, { buffer = bufnr, expr = true, noremap = true, silent = true, desc = 'Majiang Bug Fix: 禁止在顶部只读区打开新行' })

  local ro_visual_keys = { 'd', 'D', 'x', 'X', 'c', 'C', 's', 'S', 'p', 'P', 'r', 'R', 'J', 'gJ', '~', 'u', 'U', '<Del>', '<BS>' }
  for _, k in ipairs(ro_visual_keys) do
    vim.keymap.set('x', k, function()
      local min_sel = math.min(vim.fn.line('v'), vim.fn.line('.'))
      if min_sel < min_edit_row() then
        warn_ro()
        return '<Esc>'
      end
      return k
    end, { buffer = bufnr, expr = true, noremap = true, silent = true, desc = 'Majiang Bug Fix: 保护顶部已提交只读内容（可视模式）' })
  end

  for _, k in ipairs({ '<BS>', '<C-h>', '<C-w>', '<C-u>' }) do
    vim.keymap.set('i', k, function()
      local cur = vim.api.nvim_win_get_cursor(0)
      local mrow = min_edit_row()
      if cur[1] < mrow or (cur[1] == mrow and cur[2] == 0) then
        return ''
      end
      return k
    end, { buffer = bufnr, expr = true, noremap = true, silent = true, desc = 'Majiang Bug Fix: 防止退格越界进入顶部只读区' })
  end

  local aug = vim.api.nvim_create_augroup('MajiangBugFixRoTop_' .. tostring(bufnr), { clear = true })
  vim.api.nvim_create_autocmd('InsertEnter', {
    group = aug,
    buffer = bufnr,
    callback = function()
      if guard_active then
        return
      end
      local mrow = min_edit_row()
      local cur = vim.api.nvim_win_get_cursor(0)
      if cur[1] < mrow then
        local total = vim.api.nvim_buf_line_count(bufnr)
        if total < mrow then
          guard_active = true
          vim.api.nvim_buf_set_lines(bufnr, total, total, false, { '' })
          guard_active = false
        end
        pcall(vim.api.nvim_win_set_cursor, 0, { mrow, 0 })
      end
    end,
  })
  vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI' }, {
    group = aug,
    buffer = bufnr,
    callback = function()
      if guard_active then
        return
      end
      local ro = vim.b[bufnr].majiang_fix_ro_prefix
      if type(ro) ~= 'table' or #ro == 0 then
        return
      end
      local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      local corrupted = (#lines < #ro + 1)
      if not corrupted then
        for i = 1, #ro do
          if lines[i] ~= ro[i] then
            corrupted = true
            break
          end
        end
      end
      if corrupted then
        -- Preserve editable tail below the last anchor line (if still present), else after #ro
        local anchor = ro[#ro]
        local found_anchor = nil
        for i = #lines, 1, -1 do
          if lines[i] == anchor then
            found_anchor = i
            break
          end
        end
        local tail = {}
        local tail_start = found_anchor and (found_anchor + 1) or (#ro + 1)
        for i = tail_start, #lines do
          table.insert(tail, lines[i])
        end
        if #tail == 0 then
          tail = { '' }
        end
        local restored = {}
        for _, l in ipairs(ro) do
          table.insert(restored, l)
        end
        for _, l in ipairs(tail) do
          table.insert(restored, l)
        end
        guard_active = true
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, restored)
        guard_active = false
        local cur = vim.api.nvim_win_get_cursor(0)
        if cur[1] < #ro + 1 then
          pcall(vim.api.nvim_win_set_cursor, 0, { #ro + 1, 0 })
        end
        warn_ro()
      end
    end,
  })
end

local function open_editable_step_buffer(filepath, status_hint, on_ctrl_enter, after_open_cb)
  local existing_buf = vim.fn.bufnr(filepath)
  if existing_buf and existing_buf > 0 and vim.api.nvim_buf_is_valid(existing_buf) then
    vim.b[existing_buf].majiang_fix_ro_prefix = nil
    vim.b[existing_buf].majiang_plan_lock_enabled = false
    vim.b[existing_buf].majiang_plan_active_idx = nil
    vim.b[existing_buf].majiang_plan_ro_prefix = nil
    vim.b[existing_buf].majiang_plan_ro_suffix = nil
    pcall(vim.api.nvim_del_augroup_by_name, 'MajiangBugFixRoTop_' .. tostring(existing_buf))
    pcall(vim.api.nvim_del_augroup_by_name, 'MajiangBugPlanLock_' .. tostring(existing_buf))
    pcall(vim.api.nvim_buf_clear_namespace, existing_buf, PLAN_HL_NS, 0, -1)
  end
  vim.cmd('edit! ' .. vim.fn.fnameescape(filepath))
  local bufnr = vim.api.nvim_get_current_buf()
  vim.bo[bufnr].filetype = 'markdown'
  vim.bo[bufnr].modifiable = true
  vim.bo[bufnr].readonly = false
  vim.bo[bufnr].swapfile = false
  vim.wo.statusline = ' ' .. status_hint .. ' '

  local function trigger()
    if vim.fn.mode():sub(1, 1) == 'i' then
      vim.cmd('stopinsert')
    end
    vim.cmd('silent! write')
    local text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), '\n')
    on_ctrl_enter(bufnr, text)
  end

  vim.keymap.set({ 'n', 'i' }, '<C-CR>', trigger, { buffer = bufnr, noremap = true, silent = true, desc = 'Majiang Bug Fix: 提交当前步骤' })
  vim.keymap.set({ 'n', 'i' }, '<leader><CR>', trigger, { buffer = bufnr, noremap = true, silent = true, desc = 'Majiang Bug Fix: 提交当前步骤（备用键）' })
  if after_open_cb then
    after_open_cb(bufnr)
  end
  return bufnr
end

local ANALYSIS_EDIT_SEPARATOR = '=== 以下为可编辑分析提示词（上方已提交 Bug 内容只读） ==='

local function build_selected_bugs_summary(mb, selected_ids)
  local rt = mb._get_runtime()
  local lines = {}
  local id_tags = {}
  for _, id in ipairs(selected_ids) do
    table.insert(id_tags, '#' .. tostring(id))
  end
  table.insert(lines, string.format('# 选中待分析 Bug 汇总（共 %d 个：%s）', #selected_ids, table.concat(id_tags, ', ')))
  table.insert(lines, '')

  for _, id in ipairs(selected_ids) do
    local meta = rt.state and rt.state.bugs[tostring(id)]
    if meta then
      table.insert(lines, string.format('## BUG #%d [rev:%d] %s', id, tonumber(meta.revision) or 0, tostring(meta.title or '(无标题)')))
      table.insert(lines, string.format('- 当前状态：%s (%s)', mb.status_to_label(mb.effective_status_key(meta)), tostring(meta.server_status or 'open')))
      table.insert(lines, string.format('- 严重程度：%s', tostring(meta.severity or 'unfriendly_ux')))
      if meta.updated_at then
        table.insert(lines, string.format('- 最后更新：%s', mb.format_timestamp(meta.updated_at)))
      end
      table.insert(lines, '')
      table.insert(lines, '### 问题描述')
      table.insert(lines, tostring(meta.description or '(无描述)'))
      table.insert(lines, '')
      table.insert(lines, '### 完整聊天记录')
      local msgs = meta.messages or {}
      if #msgs == 0 then
        table.insert(lines, '（暂无聊天回复）')
      else
        for _, m in ipairs(msgs) do
          local sender = tostring(m.senderName or m.senderRole or '未知')
          local ts = mb.format_timestamp(m.createdAt)
          local aud = m.audience and (' [' .. tostring(m.audience) .. ']') or ''
          table.insert(lines, string.format('#### %s，%s%s', sender, ts, aud))
          table.insert(lines, tostring(m.content or ''))
          table.insert(lines, '')
        end
      end
      table.insert(lines, '---')
      table.insert(lines, '')
    end
  end

  table.insert(lines, ANALYSIS_EDIT_SEPARATOR)
  local ro_end_row = #lines
  table.insert(lines, '')

  local default_prompt = fetch_prompt_text({ 'bug', 'pull' }, 'analysis-bug')
  if default_prompt ~= '' then
    table.insert(lines, default_prompt)
  else
    table.insert(lines, '请分析以上全部 Bug 的根因并按 `# PLAN 1 ...` 格式生成改进方案。')
  end
  return table.concat(lines, '\n') .. '\n', ro_end_row
end

-- ==========================
-- Per-PLAN Active-Only Editing Guard & Soft Non-Glaring Highlight
-- ==========================
local function setup_plan_highlights()
  local is_light = (vim.o.background == 'light')
  vim.api.nvim_set_hl(0, 'MajiangBugActivePlanBg', {
    bg = is_light and '#eaedf2' or '#252b37',
    ctermbg = is_light and 'LightGray' or 'DarkGray',
  })
  vim.api.nvim_set_hl(0, 'MajiangBugInactivePlanFg', {
    fg = is_light and '#9ca3af' or '#64748b',
    ctermfg = 'Gray',
  })
end

function M.compute_plan_line_ranges(lines)
  if type(lines) == 'string' then
    lines = vim.split(lines:gsub('\r\n', '\n'), '\n', { plain = true })
  end
  local starts = {}
  for i, l in ipairs(lines) do
    local pnum = l:match('^#%s+PLAN%s+(%d+)')
    if pnum then
      table.insert(starts, { index = tonumber(pnum) or (#starts + 1), start_row = i })
    end
  end
  local ranges = {}
  if #starts == 0 then
    table.insert(ranges, { index = 1, start_row = 1, end_row = math.max(1, #lines) })
    return ranges
  end
  for i, s in ipairs(starts) do
    local next_s = starts[i + 1]
    local end_row = next_s and (next_s.start_row - 1) or #lines
    -- Trim trailing blank separator lines right before next `# PLAN` out of active highlight/edit end if followed by another plan
    if next_s then
      while end_row > s.start_row and vim.trim(lines[end_row] or '') == '' do
        end_row = end_row - 1
      end
    end
    table.insert(ranges, {
      index = s.index,
      start_row = s.start_row,
      end_row = math.max(s.start_row, end_row),
    })
  end
  return ranges
end

local function apply_active_plan_highlights(bufnr, start_row, end_row)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  setup_plan_highlights()
  vim.api.nvim_buf_clear_namespace(bufnr, PLAN_HL_NS, 0, -1)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  for r = 1, #lines do
    local row0 = r - 1
    if r >= start_row and r <= end_row then
      vim.api.nvim_buf_set_extmark(bufnr, PLAN_HL_NS, row0, 0, {
        line_hl_group = 'MajiangBugActivePlanBg',
        priority = 90,
      })
    else
      vim.api.nvim_buf_set_extmark(bufnr, PLAN_HL_NS, row0, 0, {
        end_col = #(lines[r] or ''),
        hl_group = 'MajiangBugInactivePlanFg',
        priority = 110,
      })
    end
  end
end

local function protect_active_plan_only(bufnr, active_plan_idx, total_plans)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return 1, 1
  end
  local all_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local ranges = M.compute_plan_line_ranges(all_lines)
  local rng = ranges[active_plan_idx] or ranges[1]
  local start_row = rng.start_row
  local end_row = rng.end_row

  local ro_prefix = {}
  for i = 1, start_row - 1 do
    table.insert(ro_prefix, all_lines[i])
  end
  local ro_suffix = {}
  for i = end_row + 1, #all_lines do
    table.insert(ro_suffix, all_lines[i])
  end
  vim.b[bufnr].majiang_plan_lock_enabled = true
  vim.b[bufnr].majiang_plan_ro_prefix = ro_prefix
  vim.b[bufnr].majiang_plan_ro_suffix = ro_suffix
  vim.b[bufnr].majiang_plan_active_idx = active_plan_idx

  local guard_active = false
  local notice = string.format(
    '[majiang bug pull] 当前轮到 PLAN %d/%d，仅浅色高亮区域可编辑，其余 PLAN 已锁定只读',
    active_plan_idx,
    math.max(active_plan_idx, total_plans or #ranges)
  )

  local function get_bounds()
    local pref = vim.b[bufnr].majiang_plan_ro_prefix or {}
    local suff = vim.b[bufnr].majiang_plan_ro_suffix or {}
    local total = vim.api.nvim_buf_line_count(bufnr)
    local min_r = #pref + 1
    local max_r = math.max(min_r, total - #suff)
    return min_r, max_r
  end

  local function warn_ro()
    pcall(vim.api.nvim_echo, { { notice, 'WarningMsg' } }, false, {})
  end

  local ro_normal_keys = {
    'x', 'X', 'd', 'D', 'dd', 'c', 'C', 'cc', 's', 'S',
    'r', 'R', 'p', 'P', 'J', 'gJ', '~', 'g~', 'gu', 'gU', '<Del>', '<BS>',
  }
  for _, k in ipairs(ro_normal_keys) do
    vim.keymap.set('n', k, function()
      if not vim.b[bufnr].majiang_plan_lock_enabled then
        return k
      end
      local row = vim.api.nvim_win_get_cursor(0)[1]
      local min_r, max_r = get_bounds()
      if row < min_r or row > max_r then
        warn_ro()
        return ''
      end
      return k
    end, { buffer = bufnr, expr = true, noremap = true, silent = true, desc = 'Majiang Bug Pull: 仅允许修改当前轮次 PLAN' })
  end

  vim.keymap.set('n', 'O', function()
    if not vim.b[bufnr].majiang_plan_lock_enabled then
      return 'O'
    end
    local row = vim.api.nvim_win_get_cursor(0)[1]
    local min_r, max_r = get_bounds()
    if row <= min_r or row > max_r then
      warn_ro()
      return ''
    end
    return 'O'
  end, { buffer = bufnr, expr = true, noremap = true, silent = true })

  vim.keymap.set('n', 'o', function()
    if not vim.b[bufnr].majiang_plan_lock_enabled then
      return 'o'
    end
    local row = vim.api.nvim_win_get_cursor(0)[1]
    local min_r, max_r = get_bounds()
    if row < min_r or row > max_r then
      warn_ro()
      return ''
    end
    return 'o'
  end, { buffer = bufnr, expr = true, noremap = true, silent = true })

  local ro_visual_keys = { 'd', 'D', 'x', 'X', 'c', 'C', 's', 'S', 'p', 'P', 'r', 'R', 'J', 'gJ', '~', 'u', 'U', '<Del>', '<BS>' }
  for _, k in ipairs(ro_visual_keys) do
    vim.keymap.set('x', k, function()
      if not vim.b[bufnr].majiang_plan_lock_enabled then
        return k
      end
      local a, b = vim.fn.line('v'), vim.fn.line('.')
      local lo, hi = math.min(a, b), math.max(a, b)
      local min_r, max_r = get_bounds()
      if lo < min_r or hi > max_r then
        warn_ro()
        return '<Esc>'
      end
      return k
    end, { buffer = bufnr, expr = true, noremap = true, silent = true })
  end

  for _, k in ipairs({ '<BS>', '<C-h>', '<C-w>', '<C-u>' }) do
    vim.keymap.set('i', k, function()
      if not vim.b[bufnr].majiang_plan_lock_enabled then
        return k
      end
      local cur = vim.api.nvim_win_get_cursor(0)
      local min_r, max_r = get_bounds()
      if cur[1] < min_r or cur[1] > max_r or (cur[1] == min_r and cur[2] == 0) then
        return ''
      end
      return k
    end, { buffer = bufnr, expr = true, noremap = true, silent = true })
  end

  vim.keymap.set('i', '<Del>', function()
    if not vim.b[bufnr].majiang_plan_lock_enabled then
      return '<Del>'
    end
    local cur = vim.api.nvim_win_get_cursor(0)
    local min_r, max_r = get_bounds()
    local line_len = #(vim.api.nvim_buf_get_lines(bufnr, cur[1] - 1, cur[1], false)[1] or '')
    if cur[1] < min_r or cur[1] > max_r or (cur[1] == max_r and cur[2] >= line_len) then
      return ''
    end
    return '<Del>'
  end, { buffer = bufnr, expr = true, noremap = true, silent = true })

  local aug = vim.api.nvim_create_augroup('MajiangBugPlanLock_' .. tostring(bufnr), { clear = true })
  vim.api.nvim_create_autocmd('InsertEnter', {
    group = aug,
    buffer = bufnr,
    callback = function()
      if guard_active or not vim.b[bufnr].majiang_plan_lock_enabled then
        return
      end
      local min_r, max_r = get_bounds()
      local cur = vim.api.nvim_win_get_cursor(0)
      if cur[1] < min_r then
        pcall(vim.api.nvim_win_set_cursor, 0, { min_r, 0 })
      elseif cur[1] > max_r then
        pcall(vim.api.nvim_win_set_cursor, 0, { max_r, 0 })
      end
    end,
  })

  vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI' }, {
    group = aug,
    buffer = bufnr,
    callback = function()
      if guard_active or not vim.b[bufnr].majiang_plan_lock_enabled then
        return
      end
      local pref = vim.b[bufnr].majiang_plan_ro_prefix or {}
      local suff = vim.b[bufnr].majiang_plan_ro_suffix or {}
      local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      local corrupted = (#lines < #pref + #suff + 1)
      if not corrupted then
        for i = 1, #pref do
          if lines[i] ~= pref[i] then
            corrupted = true
            break
          end
        end
      end
      if not corrupted then
        for j = 1, #suff do
          if lines[#lines - #suff + j] ~= suff[j] then
            corrupted = true
            break
          end
        end
      end
      if corrupted then
        local mid_start = #pref + 1
        local mid_end = #lines - #suff
        local middle = {}
        if mid_end >= mid_start then
          for i = mid_start, mid_end do
            table.insert(middle, lines[i])
          end
        else
          table.insert(middle, string.format('# PLAN %d', active_plan_idx))
        end
        local restored = {}
        for _, l in ipairs(pref) do
          table.insert(restored, l)
        end
        for _, l in ipairs(middle) do
          table.insert(restored, l)
        end
        for _, l in ipairs(suff) do
          table.insert(restored, l)
        end
        guard_active = true
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, restored)
        guard_active = false
        local min_r, max_r = get_bounds()
        local cur = vim.api.nvim_win_get_cursor(0)
        if cur[1] < min_r then
          pcall(vim.api.nvim_win_set_cursor, 0, { min_r, 0 })
        elseif cur[1] > max_r then
          pcall(vim.api.nvim_win_set_cursor, 0, { max_r, 0 })
        end
        warn_ro()
      end
      local min_r, max_r = get_bounds()
      apply_active_plan_highlights(bufnr, min_r, max_r)
    end,
  })

  apply_active_plan_highlights(bufnr, start_row, end_row)
  return start_row, end_row
end

local run_current_plan
local run_snapshot_step
local open_plan_output_editor
local open_improvement_plan_editor
local open_analysis_prompt_editor

local function collect_plan_bug_ids(plan)
  local ids = {}
  local seen = {}
  if plan and type(plan.bug_ids) == 'table' then
    for _, id in ipairs(plan.bug_ids) do
      local n = tonumber(id)
      if n and n > 0 and not seen[n] then
        seen[n] = true
        table.insert(ids, n)
      end
    end
  end
  if plan and type(plan.replies) == 'table' then
    for k, _ in pairs(plan.replies) do
      local n = tonumber(k)
      if n and n > 0 and not seen[n] then
        seen[n] = true
        table.insert(ids, n)
      end
    end
  end
  table.sort(ids)
  return ids
end

local function open_all_done_summary(mb)
  fix_state.all_done = true
  M.write_exit_info({ completed = true, completedPlans = #fix_state.plans })
  local done_file = vim.fs.joinpath(fix_state.session_dir, '99_summary.md')
  local repo_dir = fix_state.repo_root or detect_repo_root({})
  local ana_id = (fix_state.analysis_conv_id and fix_state.analysis_conv_id ~= '<new>') and fix_state.analysis_conv_id or ''
  local fix_id = (fix_state.fix_conv_id and fix_state.fix_conv_id ~= '<new>') and fix_state.fix_conv_id or ''
  local lines = {
    '# 🎉 majiang bug pull 全部 PLAN 已完成！',
    '',
    string.format('- 本次共完成 **%d** 个 PLAN（关联 Bug：%s）', #fix_state.plans, table.concat(vim.tbl_map(function(id) return '#' .. tostring(id) end, fix_state.selected_ids), ', ')),
    string.format('- 分析会话 ID：`%s`', ana_id ~= '' and ana_id or '(无)'),
    string.format('- 修复使用会话 ID：`%s`', fix_id ~= '' and fix_id or '(无)'),
    '- 按 `-` 返回 Bug 列表页；退出 Neovim 后终端也会自动打印下方重进命令。',
    '',
    '## 🔁 重新进入会话命令',
    '',
  }
  if ana_id ~= '' then
    table.insert(lines, '- **重新进入分析会话**：')
    table.insert(lines, '  ```bash')
    table.insert(lines, string.format('  cd %q && agy -r %s', repo_dir, ana_id))
    table.insert(lines, '  ```')
  end
  if fix_id ~= '' then
    local same_tag = (ana_id ~= '' and ana_id == fix_id) and '（与分析复用同一会话）' or ''
    table.insert(lines, '- **重新进入 Bug 修复会话**' .. same_tag .. '：')
    table.insert(lines, '  ```bash')
    table.insert(lines, string.format('  cd %q && agy -r %s', repo_dir, fix_id))
    table.insert(lines, '  ```')
  end
  table.insert(lines, '')
  for i, p in ipairs(fix_state.plans) do
    table.insert(lines, string.format('## PLAN %d: %s ✅', i, p.title))
    local pids = collect_plan_bug_ids(p)
    if #pids > 0 then
      local tags = vim.tbl_map(function(id)
        return '#' .. tostring(id)
      end, pids)
      table.insert(lines, string.format('- 涉及 Bug（已设为 `[等待验收]`）：%s', table.concat(tags, ', ')))
      table.insert(lines, '')
    end
    if p.acceptance and p.acceptance ~= '' then
      table.insert(lines, '### 验收计划')
      table.insert(lines, p.acceptance)
      table.insert(lines, '')
    end
    if p.replies and next(p.replies) ~= nil then
      local r_ids = {}
      for bid, _ in pairs(p.replies) do
        table.insert(r_ids, tonumber(bid))
      end
      table.sort(r_ids)
      for _, bid in ipairs(r_ids) do
        local rtxt = p.replies[bid]
        if rtxt then
          table.insert(lines, string.format('### BUGID %d 建议回复', bid))
          table.insert(lines, rtxt)
          table.insert(lines, '')
        end
      end
    end
  end
  write_file(done_file, table.concat(lines, '\n') .. '\n')
  vim.cmd('edit! ' .. vim.fn.fnameescape(done_file))
  local bufnr = vim.api.nvim_get_current_buf()
  vim.bo[bufnr].filetype = 'markdown'
  lock_buffer_strict_readonly(bufnr)
  vim.keymap.set('n', '-', function()
    mb.open_index_buffer()
  end, { buffer = bufnr, noremap = true, silent = true })
  vim.notify('[majiang bug fix] 🎉 全部 PLAN 修复与截图验收已完成！', vim.log.levels.INFO)
end

local function open_snapshot_decision_modal(mb, diff_url)
  local plan = fix_state.plans[fix_state.plan_idx]
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  local lines = {
    '  📸 全部页面截图完成，已自动打开浏览器查看改动：',
    '  ' .. diff_url,
    '',
    string.format('  当前进度：PLAN %d / %d — %s', fix_state.plan_idx, #fix_state.plans, plan and plan.title or ''),
  }
  if plan and plan.acceptance and plan.acceptance ~= '' then
    table.insert(lines, '')
    table.insert(lines, '  本 PLAN 验收计划：')
    local acc_split = vim.split(plan.acceptance:gsub('\r\n', '\n'), '\n', { plain = true })
    local shown = 0
    for _, al in ipairs(acc_split) do
      local trimmed = vim.trim(al)
      if trimmed ~= '' then
        shown = shown + 1
        if shown <= 6 then
          table.insert(lines, '    ' .. trimmed)
        end
      end
    end
    if shown > 6 then
      table.insert(lines, string.format('    ...（共 %d 条，完整内容见 plan_%d_output.md）', shown, fix_state.plan_idx))
    end
  end
  table.insert(lines, '')
  table.insert(lines, '  改动页面是否正常？请选择下一步：')
  table.insert(lines, '    [y] 是 — 正常，将本 PLAN 涉及 Bug 设为 [等待验收] 并继续下一 PLAN（或结束）')
  table.insert(lines, '    [n] 否 — 返回编辑「### 继续改进」继续让 AI 修复')
  table.insert(lines, '    [e] 根据网页评论 — 拉取 version-diff 评论交 AI 修复后重新截图')
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  lock_buffer_strict_readonly(buf)

  local w = math.min(math.max(76, math.floor(vim.o.columns * 0.72)), math.max(76, vim.o.columns - 4))
  local h = math.min(math.max(#lines + 1, 10), math.max(10, vim.o.lines - 4))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    row = math.max(1, math.floor((vim.o.lines - h) / 2)),
    col = math.max(1, math.floor((vim.o.columns - w) / 2)),
    width = w,
    height = h,
    style = 'minimal',
    border = 'rounded',
    title = ' @STEP snapshot · 视觉验收决策 (y / n / e) ',
    title_pos = 'center',
  })

  local function close_modal()
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end

  -- [y] Approve -> mark current PLAN's bugs as `pending_verify` (等待验收), then advance to next PLAN or summary!
  vim.keymap.set('n', 'y', function()
    close_modal()
    local cur_plan_idx = fix_state.plan_idx
    local cur_plan_bug_ids = collect_plan_bug_ids(plan)

    local function advance_after_plan()
      if fix_state.plan_idx < #fix_state.plans then
        fix_state.plan_idx = fix_state.plan_idx + 1
        M.write_exit_info({ completed = false, completedPlans = cur_plan_idx })
        open_improvement_plan_editor(mb, nil)
      else
        open_all_done_summary(mb)
      end
    end

    if #cur_plan_bug_ids > 0 and type(mb.batch_update_bug_status) == 'function' then
      local tags = vim.tbl_map(function(id)
        return '#' .. tostring(id)
      end, cur_plan_bug_ids)
      mb.batch_update_bug_status(cur_plan_bug_ids, 'pending_verify', function(bres)
        if bres and bres.ok then
          vim.notify(
            string.format('[majiang bug fix] 已将 PLAN %d 涉及的 %d 个 Bug（%s）设为 [等待验收]', cur_plan_idx, #cur_plan_bug_ids, table.concat(tags, ', ')),
            vim.log.levels.INFO
          )
        else
          vim.notify(
            string.format('[majiang bug fix] 批量设置 PLAN %d Bug（%s）为 [等待验收] 失败：%s（将继续后续流程）', cur_plan_idx, table.concat(tags, ', '), tostring(bres and bres.err or 'unknown')),
            vim.log.levels.WARN
          )
        end
        advance_after_plan()
      end)
    else
      advance_after_plan()
    end
  end, { buffer = buf, noremap = true, silent = true })

  -- [n] Not OK -> return to current plan's editable output under `### 继续改进`
  vim.keymap.set('n', 'n', function()
    close_modal()
    if fix_state.current_plan_output_file and vim.fn.filereadable(fix_state.current_plan_output_file) == 1 then
      local content = read_file(fix_state.current_plan_output_file) or ''
      open_plan_output_editor(mb, content)
    else
      run_current_plan(mb)
    end
  end, { buffer = buf, noremap = true, silent = true })

  -- [e] Fetch ALL version-diff comments -> AI fixes & compiles ONLY -> jump straight back to @STEP snapshot!
  vim.keymap.set('n', 'e', function()
    local comments_text = fetch_diff_comments_text(mb)
    if vim.trim(comments_text or '') == '' then
      vim.notify('[majiang bug fix] version-diff 网页中暂无评论！请先在浏览器对应界面添加评论后再按 e。', vim.log.levels.WARN)
      return
    end
    close_modal()
    fix_state.comment_round = fix_state.comment_round + 1
    local tpl = fetch_prompt_text({ 'bug', 'pull' }, 'fix-diff-comments')
    if tpl == '' then
      tpl = '请根据以下 version-diff 界面评论修复问题、重新编译 web 和 wx 并提交本地 git（不要执行截图命令）：\n'
    end
    local pfile = vim.fs.joinpath(
      fix_state.session_dir,
      string.format('plan_%d_comments_r%d_prompt.md', fix_state.plan_idx, fix_state.comment_round)
    )
    local ofile = vim.fs.joinpath(
      fix_state.session_dir,
      string.format('plan_%d_comments_r%d_result.json', fix_state.plan_idx, fix_state.comment_round)
    )
    write_file(pfile, tpl .. '\n\n' .. comments_text .. '\n')
    run_agy_task(mb, {
      prompt_file = pfile,
      failure_prompt_file = pfile,
      out_json = ofile,
      conversation_id = fix_state.fix_conv_id,
      model = fix_state.fix_model,
      kind = 'fix',
      title = string.format('根据网页评论修复 (PLAN %d 第%d轮)', fix_state.plan_idx, fix_state.comment_round),
      brief = string.format('评论修复 PLAN %d: %s', fix_state.plan_idx, plan and plan.title or ''),
      detail = string.format('根据 version-diff 网页评论修复 PLAN %d（第 %d 轮）', fix_state.plan_idx, fix_state.comment_round),
      set_last_fix = true,
    }, function(res)
      if not res.ok then
        vim.notify('[majiang bug pull] 根据网页评论修复失败（原因已写入评论提示词末尾），重新弹出决策窗口', vim.log.levels.ERROR)
        open_snapshot_decision_modal(mb, diff_url)
        return
      end
      if res.conversationId and res.conversationId ~= '' then
        fix_state.fix_conv_id = res.conversationId
      end
      -- After AI finishes fixing & compiling, automatically jump back to @STEP snapshot!
      run_snapshot_step(mb)
    end)
  end, { buffer = buf, noremap = true, silent = true })

  return { buf = buf, win = win }
end

-- @STEP snapshot
run_snapshot_step = function(mb)
  local rt = mb._get_runtime()
  local plan = fix_state.plans[fix_state.plan_idx]
  local snap_script = vim.fs.joinpath(fix_state.repo_root, 'scripts', 'bug-fix-snapshot.mjs')
  local goal = string.format('PLAN %d: %s', fix_state.plan_idx, plan and plan.title or 'bug fix')
  local cmd = { 'node', snap_script, '--target', 'web', '--goal', goal }

  run_in_term(cmd, string.format('@STEP snapshot · 全界面截图 (PLAN %d/%d)', fix_state.plan_idx, #fix_state.plans), function(ok)
    local web_base = (rt.web_base or 'http://localhost:7567'):gsub('/+$', '')
    local diff_url = web_base .. '/version-diff/?target=web&range=latest'
    if not ok then
      vim.notify('[majiang bug fix] 截图命令未成功完成，仍弹出决策窗口供处理', vim.log.levels.WARN)
    end
    if rt.open_url_fn then
      rt.open_url_fn(diff_url)
    else
      local opener = vim.fn.has('macunix') == 1 and 'open' or 'xdg-open'
      vim.system({ opener, diff_url }, { detach = true })
    end
    open_snapshot_decision_modal(mb, diff_url)
  end)
end

open_plan_output_editor = function(mb, raw_output)
  local plan = fix_state.plans[fix_state.plan_idx]
  local out_md = vim.fs.joinpath(fix_state.session_dir, string.format('plan_%d_output.md', fix_state.plan_idx))
  fix_state.current_plan_output_file = out_md

  local body = tostring(raw_output or '')
  if not body:match('###%s*继续改进%s*\n*$') then
    body = vim.trim(body)
    if plan and plan.acceptance and plan.acceptance ~= '' and not body:find('## 本 PLAN 验收计划', 1, true) then
      body = body .. string.format('\n\n---\n\n## 本 PLAN 验收计划（PLAN %d: %s）\n\n%s', fix_state.plan_idx, plan.title or '', plan.acceptance)
    end
    body = body .. '\n\n' .. CONTINUE_HEADING .. '\n\n'
  end
  write_file(out_md, body)

  local function make_out_hint()
    return string.format(
      '[Bug Pull · PLAN %d/%d 输出 · 模型: %s] 顶部已提交内容只读；在「### 继续改进」下写补充按 Ctrl+Enter 继续，留空进截图，<leader>m 切模型',
      fix_state.plan_idx,
      #fix_state.plans,
      tostring(fix_state.fix_model_label or M.format_model_display(fix_state.fix_model))
    )
  end
  open_editable_step_buffer(out_md, make_out_hint(), function(_, edited_text)
    local followup = M.extract_continue_improve_from_bottom(edited_text)
    if followup ~= '' then
      -- Send follow-up prompt after bottom-most `### 继续改进` back to SAME fix conversation ID!
      local r_idx = (fix_state.followup_round or 0) + 1
      fix_state.followup_round = r_idx
      local pfile = vim.fs.joinpath(fix_state.session_dir, string.format('plan_%d_followup_%d_prompt.md', fix_state.plan_idx, r_idx))
      local ofile = vim.fs.joinpath(fix_state.session_dir, string.format('plan_%d_followup_%d_result.json', fix_state.plan_idx, r_idx))
      write_file(pfile, followup .. '\n')
      run_agy_task(mb, {
        prompt_file = pfile,
        failure_prompt_file = out_md,
        out_json = ofile,
        conversation_id = fix_state.fix_conv_id,
        model = fix_state.fix_model,
        kind = 'fix',
        title = string.format('PLAN %d/%d 继续改进 (#%d)', fix_state.plan_idx, #fix_state.plans, r_idx),
        brief = string.format('修复 PLAN %d: %s', fix_state.plan_idx, plan and plan.title or ''),
        detail = string.format('PLAN %d 继续改进第 %d 轮：%s', fix_state.plan_idx, r_idx, followup:sub(1, 120)),
        set_last_fix = true,
      }, function(res)
        if not res.ok then
          local failed_body = read_file(out_md) or edited_text
          open_plan_output_editor(mb, failed_body)
          return
        end
        if res.conversationId and res.conversationId ~= '' then
          fix_state.fix_conv_id = res.conversationId
        end
        local combined = string.format(
          '%s\n\n---\n\n## 第 %d 轮继续改进回复\n\n%s',
          vim.trim(edited_text),
          r_idx,
          vim.trim(res.response or '')
        )
        open_plan_output_editor(mb, combined)
      end)
    else
      -- No further improvement requested -> enter @STEP snapshot!
      run_snapshot_step(mb)
    end
  end, function(bufnr)
    -- Lock everything above & including the bottom-most `### 继续改进` as read-only!
    local buf_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local ro_end = nil
    for i = #buf_lines, 1, -1 do
      if buf_lines[i]:match('^###%s*继续改进%s*$') then
        ro_end = i
        break
      end
    end
    if ro_end then
      protect_readonly_top_prefix(bufnr, ro_end, '[majiang bug fix] 上方已提交/已完成内容只读，仅「### 继续改进」下方可编辑')
    end
    vim.keymap.set('n', '<leader>m', function()
      M.open_model_picker({
        title = '切换修复阶段 agy 模型',
        selected_model = fix_state.fix_model,
        on_select = function(picked_model)
          fix_state.fix_model = picked_model.id
          fix_state.fix_model_label = picked_model.short_label or picked_model.label
          vim.wo.statusline = ' ' .. make_out_hint() .. ' '
          vim.notify('[majiang bug fix] 已切换修复模型：' .. tostring(fix_state.fix_model_label), vim.log.levels.INFO)
        end,
      })
    end, { buffer = bufnr, noremap = true, silent = true, desc = 'Majiang Bug Fix: 切换 agy 修复模型' })
    -- Place cursor cleanly at the very bottom (right under `### 继续改进`)
    local total = vim.api.nvim_buf_line_count(bufnr)
    pcall(vim.api.nvim_win_set_cursor, 0, { total, 0 })
  end)
end

-- @STEP FIX_PER_PLAN
run_current_plan = function(mb)
  local plan = fix_state.plans[fix_state.plan_idx]
  if not plan then
    open_all_done_summary(mb)
    return
  end
  fix_state.followup_round = 0
  fix_state.comment_round = 0

  local plan_bug_ids = collect_plan_bug_ids(plan)
  local detail_bug_ids = #plan_bug_ids > 0 and plan_bug_ids or fix_state.selected_ids

  local function launch_plan_agy()
    local tpl = fetch_prompt_text({ 'bug', 'pull' }, 'fix-plan')
    if tpl == '' then
      tpl = '请按照下方 PLAN 实施代码修复、运行测试、同时编译 web 与 wx，并在完成后提交本地 git：\n'
    end
    local pfile = vim.fs.joinpath(fix_state.session_dir, string.format('plan_%d_prompt.md', fix_state.plan_idx))
    local ofile = vim.fs.joinpath(fix_state.session_dir, string.format('plan_%d_result.json', fix_state.plan_idx))
    write_file(pfile, tpl .. '\n\n' .. plan.full_markdown .. '\n')

    run_agy_task(mb, {
      prompt_file = pfile,
      failure_prompt_file = pfile,
      out_json = ofile,
      conversation_id = fix_state.fix_conv_id,
      model = fix_state.fix_model,
      kind = 'fix',
      title = string.format('@STEP FIX_PER_PLAN · PLAN %d/%d: %s', fix_state.plan_idx, #fix_state.plans, plan.title),
      brief = string.format('修复 PLAN %d: %s', fix_state.plan_idx, plan.title),
      detail = string.format('执行 PLAN %d/%d（%s），关联 Bug：%s', fix_state.plan_idx, #fix_state.plans, plan.title, table.concat(detail_bug_ids, ',')),
      set_last_fix = true,
    }, function(res)
      if not res.ok then
        -- Also append failure reason right at the end of the active PLAN in 02_improvement_plan.md & re-open it!
        if fix_state.plan_file and vim.fn.filereadable(fix_state.plan_file) == 1 then
          local cur_raw = read_file(fix_state.plan_file) or ''
          local plines = vim.split(cur_raw:gsub('\r\n', '\n'), '\n', { plain = true })
          local ranges = M.compute_plan_line_ranges(plines)
          local rng = ranges[fix_state.plan_idx] or ranges[#ranges]
          local err_line = string.format('> ❌ 执行失败（%s）：%s', os.date('%Y-%m-%d %H:%M:%S'), tostring(res.error or '执行失败'))
          if rng then
            table.insert(plines, rng.end_row + 1, err_line)
          else
            table.insert(plines, err_line)
          end
          write_file(fix_state.plan_file, table.concat(plines, '\n') .. '\n')
          open_improvement_plan_editor(mb, nil)
        end
        return
      end
      if res.conversationId and res.conversationId ~= '' then
        fix_state.fix_conv_id = res.conversationId
      end
      open_plan_output_editor(mb, res.response or '')
    end)
  end

  -- Mark all bugs referenced in this PLAN's `## 回复` (`### BUGID ...`) as `in_progress` (处理中) before starting fix!
  if #plan_bug_ids > 0 and type(mb.batch_update_bug_status) == 'function' then
    local tags = vim.tbl_map(function(id)
      return '#' .. tostring(id)
    end, plan_bug_ids)
    mb.batch_update_bug_status(plan_bug_ids, 'in_progress', function(bres)
      if bres and bres.ok then
        vim.notify(
          string.format('[majiang bug fix] 已将 PLAN %d 涉及的 %d 个 Bug（%s）设为 [处理中]', fix_state.plan_idx, #plan_bug_ids, table.concat(tags, ', ')),
          vim.log.levels.INFO
        )
      else
        vim.notify(
          string.format('[majiang bug fix] 批量设置 PLAN %d Bug（%s）为 [处理中] 失败：%s（将继续执行修复）', fix_state.plan_idx, table.concat(tags, ', '), tostring(bres and bres.err or 'unknown')),
          vim.log.levels.WARN
        )
      end
      launch_plan_agy()
    end)
  else
    launch_plan_agy()
  end
end

open_improvement_plan_editor = function(mb, plan_text)
  local rt = mb._get_runtime()
  local plan_file = vim.fs.joinpath(fix_state.session_dir, '02_improvement_plan.md')
  fix_state.plan_file = plan_file
  if plan_text ~= nil then
    write_file(plan_file, tostring(plan_text or '') .. '\n')
    local parsed = M.parse_improvement_plans(plan_text)
    fix_state.plans = parsed
    fix_state.plan_idx = 1
    fix_state.fix_conv_id = nil
  end
  local active_idx = math.max(1, fix_state.plan_idx or 1)
  local total_plans = math.max(active_idx, #(fix_state.plans or {}))
  local is_locked_single_plan = (active_idx > 1)

  local function make_plan_hint()
    local model_disp = fix_state.fix_model_label or M.format_model_display(fix_state.fix_model)
    if not is_locked_single_plan then
      if fix_state.fix_conv_id == nil then
        return string.format(
          '[Bug Pull · 改进方案总览（共 %d 个 PLAN，全部可自由修改）] 确认后按 Ctrl+Enter 选择修复会话并执行 PLAN 1',
          total_plans
        )
      end
      return string.format(
        '[Bug Pull · 改进方案总览（共 %d 个 PLAN，全部可自由修改）· 模型: %s] 按 Ctrl+Enter 执行 PLAN 1，<leader>m 切模型',
        total_plans,
        tostring(model_disp)
      )
    end
    return string.format(
      '[Bug Pull · 改进方案 PLAN %d/%d（展示全部，仅高亮 PLAN %d 可修改并修复）· 模型: %s] 按 Ctrl+Enter 执行 PLAN %d，<leader>m 切模型',
      active_idx,
      total_plans,
      active_idx,
      tostring(model_disp),
      active_idx
    )
  end

  open_editable_step_buffer(plan_file, make_plan_hint(), function(_, edited_plan)
    local plans = M.parse_improvement_plans(edited_plan)
    if #plans == 0 then
      vim.notify('[majiang bug pull] 改进方案内容为空，无法继续', vim.log.levels.ERROR)
      return
    end
    if is_locked_single_plan and #plans < active_idx then
      vim.notify(
        string.format('[majiang bug pull] 请保留 "# PLAN %d ..." 标题行，当前阶段只能修改并修复 PLAN %d', active_idx, active_idx),
        vim.log.levels.ERROR
      )
      return
    end
    fix_state.plans = plans
    fix_state.plan_idx = active_idx

    if fix_state.fix_conv_id ~= nil and fix_state.fix_conv_id ~= '' then
      run_current_plan(mb)
      return
    end

    -- First PLAN: Pick Fix Conversation ID -> then Pick Fix Model (default pre-selected!)
    M.open_conversation_picker({
      dir = rt.dir,
      mode = 'fix',
      current_conv_id = fix_state.analysis_conv_id,
      on_select = function(picked)
        fix_state.fix_conv_id = picked.is_new and '<new>' or picked.id
        M.open_model_picker({
          title = '选择修复阶段 agy 模型',
          selected_model = '<default>',
          on_select = function(picked_model)
            fix_state.fix_model = picked_model.id
            fix_state.fix_model_label = picked_model.short_label or picked_model.label
            run_current_plan(mb)
          end,
        })
      end,
    })
  end, function(bufnr)
    local start_row = 1
    if is_locked_single_plan then
      start_row = protect_active_plan_only(bufnr, active_idx, total_plans)
    else
      vim.b[bufnr].majiang_plan_lock_enabled = false
      vim.b[bufnr].majiang_plan_active_idx = nil
      vim.api.nvim_buf_clear_namespace(bufnr, PLAN_HL_NS, 0, -1)
    end
    vim.keymap.set('n', '<leader>m', function()
      M.open_model_picker({
        title = '切换修复阶段 agy 模型',
        selected_model = fix_state.fix_model,
        on_select = function(pm)
          fix_state.fix_model = pm.id
          fix_state.fix_model_label = pm.short_label or pm.label
          vim.wo.statusline = ' ' .. make_plan_hint() .. ' '
          vim.notify('[majiang bug pull] 已切换修复模型：' .. tostring(fix_state.fix_model_label), vim.log.levels.INFO)
        end,
      })
    end, { buffer = bufnr, noremap = true, silent = true, desc = 'Majiang Bug Pull: 切换 agy 修复模型' })
    pcall(vim.api.nvim_win_set_cursor, 0, { start_row, 0 })
  end)
end

open_analysis_prompt_editor = function(mb, prompt_file, chosen_conv, ro_end_row, jump_to_bottom)
  local function make_analysis_hint()
    local cur_conv = (fix_state.analysis_conv_id and fix_state.analysis_conv_id ~= '') and fix_state.analysis_conv_id or chosen_conv
    return string.format(
      '[Bug Pull · 分析输入] 已汇总 %d 个 Bug（会话: %s · 模型: %s）；顶部只读，下方可编辑，Ctrl+Enter 分析，<leader>m 切模型',
      #fix_state.selected_ids,
      (not cur_conv or cur_conv == '<new>') and '<new>' or tostring(cur_conv):sub(1, 8),
      tostring(fix_state.analysis_model_label or M.format_model_display(fix_state.analysis_model))
    )
  end
  open_editable_step_buffer(prompt_file, make_analysis_hint(), function()
    local out_json = vim.fs.joinpath(fix_state.session_dir, '01_analysis_result.json')
    local id_str = table.concat(vim.tbl_map(function(i) return '#' .. tostring(i) end, fix_state.selected_ids), ',')
    local active_conv = (fix_state.analysis_conv_id and fix_state.analysis_conv_id ~= '') and fix_state.analysis_conv_id or chosen_conv
    run_agy_task(mb, {
      prompt_file = prompt_file,
      failure_prompt_file = prompt_file,
      out_json = out_json,
      conversation_id = active_conv,
      model = fix_state.analysis_model,
      kind = 'analysis',
      title = 'AI 调研分析 Bug ' .. id_str,
      brief = '分析 ' .. id_str,
      detail = string.format('批量分析选中工单（%s），生成分 PLAN 改进方案', id_str),
      set_last_analysis = true,
    }, function(res)
      if not res.ok then
        open_analysis_prompt_editor(mb, prompt_file, active_conv, ro_end_row, true)
        return
      end
      if res.conversationId and res.conversationId ~= '' then
        fix_state.analysis_conv_id = res.conversationId
      end
      open_improvement_plan_editor(mb, res.response or '')
    end)
  end, function(bufnr)
    -- Scan actual loaded buffer lines for ANALYSIS_EDIT_SEPARATOR so multi-line bug descriptions/messages never skew ro_end!
    local buf_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local actual_ro_end = ro_end_row
    for i = #buf_lines, 1, -1 do
      if buf_lines[i] == ANALYSIS_EDIT_SEPARATOR then
        actual_ro_end = i
        break
      end
    end
    protect_readonly_top_prefix(bufnr, actual_ro_end, '[majiang bug pull] 顶部已提交 Bug 汇总只读，请在分隔线下方编辑分析提示词')
    vim.keymap.set('n', '<leader>m', function()
      M.open_model_picker({
        title = '切换分析阶段 agy 模型',
        selected_model = fix_state.analysis_model,
        on_select = function(pm)
          fix_state.analysis_model = pm.id
          fix_state.analysis_model_label = pm.short_label or pm.label
          vim.wo.statusline = ' ' .. make_analysis_hint() .. ' '
          vim.notify('[majiang bug pull] 已切换分析模型：' .. tostring(fix_state.analysis_model_label), vim.log.levels.INFO)
        end,
      })
    end, { buffer = bufnr, noremap = true, silent = true, desc = 'Majiang Bug Pull: 切换 agy 分析模型' })
    local target_row = jump_to_bottom
        and vim.api.nvim_buf_line_count(bufnr)
      or math.min(vim.api.nvim_buf_line_count(bufnr), (actual_ro_end or 1) + 1)
    pcall(vim.api.nvim_win_set_cursor, 0, { target_row, 0 })
  end)
end

--- Entry point called when user presses `<CR>` / `<C-]>` on `[AI修bug]` in `bug pull` list buffer!
function M.start_ai_analysis_flow(mb, selected_ids, opts)
  opts = opts or {}
  local rt = mb._get_runtime()
  if not selected_ids or #selected_ids == 0 then
    vim.notify('[majiang bug pull] 请先在 Bug 范围内按 - 或 = 至少勾选 1 个 Bug，再启动 [AI修bug]！', vim.log.levels.WARN)
    return false
  end
  if type(mb.save_index_view) == 'function' then
    mb.save_index_view()
  end
  fix_state.auto_mode = false
  fix_state.repo_root = detect_repo_root(opts)
  fix_state.all_done = false
  fix_state.fix_conv_id = nil
  fix_state.selected_ids = vim.deepcopy(selected_ids)
  table.sort(fix_state.selected_ids)
  fix_state.session_dir = vim.fs.joinpath(rt.dir, 'fix_sessions', 'session_' .. os.date('%Y%m%d_%H%M%S'))
  vim.fn.mkdir(fix_state.session_dir, 'p')

  M.open_conversation_picker({
    dir = rt.dir,
    mode = 'analysis',
    on_select = function(picked)
      local chosen_conv = picked.is_new and '<new>' or picked.id
      fix_state.analysis_conv_id = chosen_conv
      M.open_model_picker({
        title = '选择分析阶段 agy 模型',
        selected_model = '<default>',
        on_select = function(picked_model)
          fix_state.analysis_model = picked_model.id
          fix_state.analysis_model_label = picked_model.short_label or picked_model.label
          vim.notify('[majiang bug pull] 正在拉取最新 Bug 列表与聊天记录...', vim.log.levels.INFO)

          -- Pull latest bug list from server before building aggregated file!
          mb.sync_incremental({ full = true, silent = true }, function()
            local prompt_file = vim.fs.joinpath(fix_state.session_dir, '01_analysis_prompt.md')
            fix_state.analysis_prompt_file = prompt_file
            local content, ro_end_row = build_selected_bugs_summary(mb, fix_state.selected_ids)
            write_file(prompt_file, content)
            open_analysis_prompt_editor(mb, prompt_file, chosen_conv, ro_end_row, false)
          end)
        end,
      })
    end,
  })
  return true
end

function M.set_hooks(hooks)
  fix_state.hooks = hooks or {}
end

-- ==========================
-- Automatic Batch Fix By Player Submission Page (`majiang bug fix [--verify]`)
-- ==========================
local SUBMIT_PAGE_LABELS = {
  menu = '主界面',
  settings = '设置页',
  bgm = '背景音乐库',
  hu_guide = '将大全/图鉴',
  leaderboard = '排行榜',
  my_items = '我的道具/助力',
  replays = '战绩录像',
  replays__import_modal = '导入录像弹窗',
  battle_play = '塔防战斗页',
  dungeon_hub_home = '将门遗迹·大本营',
  dungeon_hub_stages = '将门遗迹·选关',
  dungeon_hub_stash = '将门遗迹·仓库备战',
  dungeon_hub_cultivate = '将门遗迹·熔炼修炼',
  dungeon_hub_stone = '将门遗迹·灵石合成',
  dungeon_hub_shop = '将门遗迹·钻石商店',
  dungeon_coop_lobby = '将门遗迹·多人联机',
  stage0_tutorial = '遗迹新手第0关',
  stage0_pc_guide = '遗迹电脑键鼠说明',
  dungeon_play = '将门遗迹·局内探索',
  dungeon_backpack = '将门遗迹·局内背包',
  dungeon_pause = '将门遗迹·暂停页',
  dungeon_death_modal = '将门遗迹·阵亡弹窗',
}

local CANONICAL_PAGE_ORDER = {
  'menu',
  'settings',
  'bgm',
  'hu_guide',
  'leaderboard',
  'my_items',
  'replays',
  'replays__import_modal',
  'battle_play',
  'dungeon_hub_home',
  'dungeon_hub_stages',
  'dungeon_hub_stash',
  'dungeon_hub_cultivate',
  'dungeon_hub_stone',
  'dungeon_hub_shop',
  'dungeon_coop_lobby',
  'stage0_tutorial',
  'stage0_pc_guide',
  'dungeon_play',
  'dungeon_backpack',
  'dungeon_pause',
  'dungeon_death_modal',
}

local CANONICAL_PAGE_RANK = {}
for idx, pid in ipairs(CANONICAL_PAGE_ORDER) do
  CANONICAL_PAGE_RANK[pid] = idx
end

local function normalize_submit_screen_id(raw)
  local s = vim.trim(tostring(raw or '')):lower()
  if s == '' then
    return nil
  end
  if s == 'encyclopedia' or s == 'hu_guide' then
    return 'hu_guide'
  end
  if s == 'dungeon_play__pause_modal' or s == 'dungeon_pause' then
    return 'dungeon_pause'
  end
  if s == 'dungeon_play__minimap_expanded' or s == 'dungeon_play' then
    return 'dungeon_play'
  end
  if s == 'dungeon_backpack__equip_compare' or s == 'dungeon_backpack' then
    return 'dungeon_backpack'
  end
  if s == 'dungeon_death_modal' or s == 'stage0_pc_guide' or s == 'replays__import_modal' then
    return s
  end
  if
    s == 'stage0_tutorial'
    or s == 'stage0_deploy_general'
    or s == 'stage0_wave1_pattern1'
    or s == 'stage0_cast_talisman'
    or s == 'stage0_guide_charge'
    or s == 'stage0_final_pattern'
  then
    return 'stage0_tutorial'
  end
  if s == 'stash' or s == 'warehouse' or s == 'equip' or s:find('^dungeon_hub_stash') then
    return 'dungeon_hub_stash'
  end
  if s == 'cultivate' or s:find('^dungeon_hub_cultivate') then
    return 'dungeon_hub_cultivate'
  end
  if s == 'stone' or s:find('^dungeon_hub_stone') then
    return 'dungeon_hub_stone'
  end
  if s == 'shop' or s:find('^dungeon_hub_shop') then
    return 'dungeon_hub_shop'
  end
  if s == 'stages' or s:find('^dungeon_hub_stages') then
    return 'dungeon_hub_stages'
  end
  if s == 'home' or s:find('^dungeon_hub_home') then
    return 'dungeon_hub_home'
  end
  if s == 'dungeon_coop_lobby' or s == 'coop' or s == 'coop_lobby' then
    return 'dungeon_coop_lobby'
  end
  if SUBMIT_PAGE_LABELS[s] then
    return s
  end
  return nil
end

function M.resolve_bug_submit_page(meta)
  if not meta then
    return 'menu', SUBMIT_PAGE_LABELS.menu
  end
  local existing = normalize_submit_screen_id(meta.submit_page or meta.submitPage)
  if existing then
    return existing, SUBMIT_PAGE_LABELS[existing] or existing
  end
  local raw_stage = math.max(0, math.floor(tonumber(meta.stage) or 0))
  local mode = vim.trim(tostring(meta.game_mode or meta.gameMode or '')):lower()
  local txt = tostring(meta.title or '') .. '\n' .. tostring(meta.description or '')
  local di = meta.device_info or meta.deviceInfo
  if type(di) == 'table' and type(di.bugScene) == 'table' then
    local bs = di.bugScene
    local norm = normalize_submit_screen_id(bs.screenId)
    if norm then
      return norm, SUBMIT_PAGE_LABELS[norm] or norm
    end
    local bs_mode = vim.trim(tostring(bs.mode or mode)):lower()
    local bs_sub = vim.trim(tostring(bs.subPage or '')):lower()
    local bs_phase = vim.trim(tostring(bs.dungeonPhase or '')):lower()
    local bs_stage = tonumber(bs.stage) ~= nil and math.max(0, math.floor(tonumber(bs.stage))) or raw_stage
    if bs_mode == 'hub' then
      local p = normalize_submit_screen_id(bs_sub) or 'dungeon_hub_home'
      return p, SUBMIT_PAGE_LABELS[p] or p
    elseif bs_mode == 'dungeon' then
      if bs_phase == 'backpack' or bs_sub == 'backpack' then
        return 'dungeon_backpack', SUBMIT_PAGE_LABELS.dungeon_backpack
      elseif bs_phase == 'defeat' or bs_sub == 'defeat' then
        return 'dungeon_death_modal', SUBMIT_PAGE_LABELS.dungeon_death_modal
      elseif bs_sub == 'pause' then
        return 'dungeon_pause', SUBMIT_PAGE_LABELS.dungeon_pause
      elseif bs_stage == 0 then
        local p = bs_sub == 'stage0_pc_guide' and 'stage0_pc_guide' or 'stage0_tutorial'
        return p, SUBMIT_PAGE_LABELS[p]
      end
      return 'dungeon_play', SUBMIT_PAGE_LABELS.dungeon_play
    elseif bs_mode == 'battle' or bs_mode == 'jiangmen' or bs_mode == 'speed' or bs_mode == 'campaign' then
      return 'battle_play', SUBMIT_PAGE_LABELS.battle_play
    else
      local p = normalize_submit_screen_id(bs_sub) or 'menu'
      return p, SUBMIT_PAGE_LABELS[p] or p
    end
  end
  for cand in txt:gmatch('%(([a-zA-Z0-9_]+)%)') do
    local norm = normalize_submit_screen_id(cand)
    if norm then
      return norm, SUBMIT_PAGE_LABELS[norm] or norm
    end
  end
  local function infer_hub(t)
    if t:find('多人联机', 1, true) or t:find('联机房间', 1, true) then return 'dungeon_coop_lobby' end
    if t:find('熔炼', 1, true) or t:find('修炼', 1, true) or t:find('淬炼', 1, true) or t:find('神符', 1, true) then return 'dungeon_hub_cultivate' end
    if t:find('仓库', 1, true) or t:find('备战', 1, true) or t:find('穿戴', 1, true) or t:find('一键分解', 1, true) then return 'dungeon_hub_stash' end
    if t:find('灵石合成', 1, true) or t:find('合石', 1, true) then return 'dungeon_hub_stone' end
    if t:find('钻石商店', 1, true) or t:find('商城', 1, true) then return 'dungeon_hub_shop' end
    if t:find('选关', 1, true) or t:find('关卡选择', 1, true) then return 'dungeon_hub_stages' end
    if t:find('大本营', 1, true) then return 'dungeon_hub_home' end
    return nil
  end
  local function infer_menu(t)
    if t:find('导入录像', 1, true) or t:find('粘贴录像码', 1, true) then return 'replays__import_modal' end
    if t:find('我的道具', 1, true) or t:find('助力', 1, true) or t:find('邀请好友', 1, true) or t:find('双倍卡', 1, true) then return 'my_items' end
    if t:find('排行榜', 1, true) or t:find('榜单', 1, true) then return 'leaderboard' end
    if t:find('背景音乐', 1, true) or t:lower():find('bgm', 1, true) or t:find('音乐库', 1, true) then return 'bgm' end
    if t:find('设置', 1, true) or t:find('画质', 1, true) or t:find('音量', 1, true) or t:find('语言', 1, true) then return 'settings' end
    if t:find('将大全', 1, true) or t:find('图鉴', 1, true) then return 'hu_guide' end
    if t:find('战绩录像', 1, true) or t:find('录像回放', 1, true) then return 'replays' end
    return nil
  end
  if mode == 'dungeon' then
    if raw_stage == 0 and not (meta.has_replay or meta.hasReplay) then
      local hg = infer_hub(txt)
      if hg then return hg, SUBMIT_PAGE_LABELS[hg] end
    end
    if txt:find('遗迹背包', 1, true) or txt:find('局内背包', 1, true) then return 'dungeon_backpack', SUBMIT_PAGE_LABELS.dungeon_backpack end
    if txt:find('阵亡弹窗', 1, true) or txt:find('看视频复活', 1, true) then return 'dungeon_death_modal', SUBMIT_PAGE_LABELS.dungeon_death_modal end
    if raw_stage == 0 then
      local p = (txt:find('键鼠说明', 1, true) or txt:find('电脑端操作', 1, true)) and 'stage0_pc_guide' or 'stage0_tutorial'
      return p, SUBMIT_PAGE_LABELS[p]
    end
    return 'dungeon_play', SUBMIT_PAGE_LABELS.dungeon_play
  elseif mode == 'hub' then
    local hg = infer_hub(txt) or 'dungeon_hub_home'
    return hg, SUBMIT_PAGE_LABELS[hg]
  elseif mode == 'battle' or mode == 'jiangmen' or mode == 'speed' or mode == 'campaign' then
    return 'battle_play', SUBMIT_PAGE_LABELS.battle_play
  end
  local mg = infer_menu(txt) or infer_hub(txt) or 'menu'
  return mg, SUBMIT_PAGE_LABELS[mg] or mg
end

function M.is_local_bug_actionable(meta)
  if not meta or meta.player_deleted then
    return false
  end
  local sev = tostring(meta.severity or 'unfriendly_ux')
  if sev == 'misoperation' then
    return false
  end
  local status = tostring(meta.server_status or meta.status or 'open')
  if status == 'pending_confirm' or status == 'closed' or status == 'deleted' then
    return false
  end
  local msgs = type(meta.messages) == 'table' and meta.messages or {}
  local is_ai_bot = vim.trim(tostring(meta.player_nickname or '')) == 'AI平衡测试'
  if is_ai_bot then
    local has_human = false
    for _, m in ipairs(msgs) do
      local sname = vim.trim(tostring(m.senderName or ''))
      if tostring(m.senderRole or '') ~= 'system' and sname ~= '像僵尸一样工作组' and sname ~= 'AI平衡测试' then
        has_human = true
        break
      end
    end
    if not has_human then
      return false
    end
  end
  if status == 'open' or status == 'waiting_fix' or status == 'in_progress' then
    return true
  end
  local min_id, max_team_id, max_human_id = 0, 0, 0
  for _, m in ipairs(msgs) do
    local mid = tonumber(m.id) or 0
    if mid > 0 then
      if min_id == 0 or mid < min_id then
        min_id = mid
      end
      local sname = vim.trim(tostring(m.senderName or ''))
      if sname == '像僵尸一样工作组' then
        if mid > max_team_id then max_team_id = mid end
      elseif tostring(m.senderRole or '') ~= 'system' and sname ~= 'AI平衡测试' then
        if mid > max_human_id then max_human_id = mid end
      end
    end
  end
  local baseline = math.max(max_team_id, min_id)
  return max_human_id > baseline
end

local function compute_fallback_pages_from_state(st, filter_page)
  local filter_set = nil
  local ftrim = vim.trim(tostring(filter_page or ''))
  if ftrim ~= '' and ftrim:lower() ~= 'all' then
    filter_set = {}
    for tok in ftrim:gmatch('[^,]+') do
      local norm = normalize_submit_screen_id(tok) or vim.trim(tok):lower()
      if norm ~= '' then
        filter_set[norm] = true
      end
    end
  end
  local groups = {}
  for _, meta in pairs((st and st.bugs) or {}) do
    if M.is_local_bug_actionable(meta) then
      local pg, lbl = M.resolve_bug_submit_page(meta)
      if not filter_set or filter_set[pg] then
        local g = groups[pg]
        if not g then
          g = {
            submitPage = pg,
            submitPageLabel = lbl,
            count = 0,
            bugIds = {},
            latestUpdatedAt = 0,
          }
          groups[pg] = g
        end
        g.count = g.count + 1
        table.insert(g.bugIds, tonumber(meta.id))
        local u = tonumber(meta.updated_at) or 0
        if u > g.latestUpdatedAt then
          g.latestUpdatedAt = u
        end
      end
    end
  end
  local out = {}
  for _, g in pairs(groups) do
    table.sort(g.bugIds)
    table.insert(out, g)
  end
  table.sort(out, function(a, b)
    local ra = CANONICAL_PAGE_RANK[a.submitPage] or 999
    local rb = CANONICAL_PAGE_RANK[b.submitPage] or 999
    if ra ~= rb then
      return ra < rb
    end
    if a.latestUpdatedAt ~= b.latestUpdatedAt then
      return a.latestUpdatedAt > b.latestUpdatedAt
    end
    return a.submitPage < b.submitPage
  end)
  return out
end

local function build_auto_page_analysis_prompt(mb, page_info, selected_ids)
  local base_content, ro_end = build_selected_bugs_summary(mb, selected_ids)
  local header = string.format(
    '> 📄 自动按提交页面修复模式 · 当前玩家提交页面：**%s** (`%s`)\n\n',
    tostring(page_info.submitPageLabel or page_info.submitPage or '未知页面'),
    tostring(page_info.submitPage or '')
  )
  return header .. base_content, (ro_end or 1) + 2
end

local function quit_auto_fix_nvim()
  M.release_lock()
  if fix_state.hooks and type(fix_state.hooks.quit_fn) == 'function' then
    fix_state.hooks.quit_fn()
    return
  end
  vim.schedule(function()
    pcall(vim.cmd, 'qa!')
  end)
end

function M.start_auto_fix_by_page_flow(mb, opts)
  opts = opts or {}
  local rt = mb._get_runtime()
  fix_state.repo_root = detect_repo_root(opts)
  fix_state.auto_mode = true
  fix_state.all_done = false
  fix_state.verify_after_plan = (opts.verify_after_plan == true or opts.verify == true)
  fix_state.filter_page = tostring(opts.filter_page or opts.page or '')
  fix_state.auto_pages = {}
  fix_state.auto_page_idx = 0
  fix_state.auto_page_sessions = {}
  fix_state.auto_completed_plans = 0
  fix_state.auto_fixed_ids = {}
  local fixed_id_seen = {}
  local auto_model = (opts.model and opts.model ~= '') and opts.model or '<default>'
  fix_state.analysis_model = auto_model
  fix_state.fix_model = auto_model
  local root_session_ts = os.date('%Y%m%d_%H%M%S')

  local function record_fixed_ids(ids)
    for _, raw_id in ipairs(ids or {}) do
      local n = tonumber(raw_id)
      if n and n > 0 and not fixed_id_seen[n] then
        fixed_id_seen[n] = true
        table.insert(fix_state.auto_fixed_ids, n)
      end
    end
    table.sort(fix_state.auto_fixed_ids)
  end

  local function finish_all_auto_fix()
    fix_state.all_done = true
    if type(mb.clear_verify_bug_list) == 'function' then
      mb.clear_verify_bug_list()
    end
    M.write_exit_info({
      completed = true,
      totalPages = #fix_state.auto_pages,
      completedPages = #fix_state.auto_pages,
      completedPlans = fix_state.auto_completed_plans,
      totalPlans = fix_state.auto_completed_plans,
    })
    vim.notify(
      string.format(
        '[majiang bug fix] 🎉 全部 %d 个提交页面、共 %d 个 PLAN 已修复完成，正在自动退出...',
        #fix_state.auto_pages,
        fix_state.auto_completed_plans
      ),
      vim.log.levels.INFO
    )
    quit_auto_fix_nvim()
  end

  local run_auto_page

  local function run_auto_plan_for_page(page_idx, page_info, page_bug_ids, page_session_rec)
    local plan = fix_state.plans[fix_state.plan_idx]
    if not plan then
      run_auto_page(page_idx + 1)
      return
    end
    fix_state.followup_round = 0
    local raw_plan_ids = collect_plan_bug_ids(plan)
    local plan_bug_ids = (#raw_plan_ids > 0) and raw_plan_ids or vim.deepcopy(page_bug_ids)
    table.sort(plan_bug_ids)

    local function after_plan_verified_continue()
      if fix_state.plan_idx < #fix_state.plans then
        fix_state.plan_idx = fix_state.plan_idx + 1
        run_auto_plan_for_page(page_idx, page_info, page_bug_ids, page_session_rec)
      else
        run_auto_page(page_idx + 1)
      end
    end

    local open_verify_list_or_advance

    local function open_verify_refine_editor(raw_output)
      local out_md = vim.fs.joinpath(fix_state.session_dir, string.format('plan_%d_output.md', fix_state.plan_idx))
      fix_state.current_plan_output_file = out_md
      local body = tostring(raw_output or read_file(out_md) or '')
      if not body:match('###%s*继续改进%s*\n*$') then
        body = vim.trim(body) .. '\n\n' .. CONTINUE_HEADING .. '\n\n'
      end
      write_file(out_md, body)
      local hint = string.format(
        '[Bug Fix 验证重修 · %s · PLAN %d/%d] 在底部「### 继续改进」下输入修改说明按 Ctrl+Enter 重修，留空返回验证 Bug 列表页',
        tostring(page_info.submitPageLabel or page_info.submitPage),
        fix_state.plan_idx,
        #fix_state.plans
      )
      open_editable_step_buffer(out_md, hint, function(_, edited_text)
        local followup = M.extract_continue_improve_from_bottom(edited_text)
        if followup == '' then
          open_verify_list_or_advance(edited_text)
          return
        end
        fix_state.followup_round = (fix_state.followup_round or 0) + 1
        local r_idx = fix_state.followup_round
        local pfile = vim.fs.joinpath(fix_state.session_dir, string.format('plan_%d_followup_%d_prompt.md', fix_state.plan_idx, r_idx))
        local ofile = vim.fs.joinpath(fix_state.session_dir, string.format('plan_%d_followup_%d_result.json', fix_state.plan_idx, r_idx))
        write_file(pfile, followup .. '\n')
        run_agy_task(mb, {
          prompt_file = pfile,
          failure_prompt_file = out_md,
          out_json = ofile,
          conversation_id = fix_state.fix_conv_id,
          model = fix_state.fix_model,
          kind = 'fix',
          title = string.format('[%s] PLAN %d/%d 验证重修 (#%d)', tostring(page_info.submitPageLabel or page_info.submitPage), fix_state.plan_idx, #fix_state.plans, r_idx),
          brief = string.format('重修 [%s] PLAN %d: %s', tostring(page_info.submitPageLabel or page_info.submitPage), fix_state.plan_idx, plan.title or ''),
          detail = followup:sub(1, 120),
          set_last_fix = true,
        }, function(res)
          if not res.ok then
            open_verify_refine_editor(read_file(out_md) or edited_text)
            return
          end
          if res.conversationId and res.conversationId ~= '' then
            fix_state.fix_conv_id = res.conversationId
            page_session_rec.fixConvId = res.conversationId
          end
          local combined = string.format('%s\n\n---\n\n## 第 %d 轮继续改进回复\n\n%s', vim.trim(edited_text), r_idx, vim.trim(res.response or ''))
          write_file(out_md, combined .. '\n')
          open_verify_list_or_advance(combined)
        end)
      end, function(bufnr)
        local buf_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
        local ro_end = nil
        for i = #buf_lines, 1, -1 do
          if buf_lines[i]:match('^###%s*继续改进%s*$') then
            ro_end = i
            break
          end
        end
        if ro_end then
          protect_readonly_top_prefix(bufnr, ro_end, '[majiang bug fix] 上方输出只读，仅底部「### 继续改进」下方可编辑')
        end
        local total = vim.api.nvim_buf_line_count(bufnr)
        pcall(vim.api.nvim_win_set_cursor, 0, { total, 0 })
      end)
    end

    open_verify_list_or_advance = function(latest_output)
      if not fix_state.verify_after_plan then
        after_plan_verified_continue()
        return
      end
      mb.open_verify_bug_list({
        page_idx = page_idx,
        total_pages = #fix_state.auto_pages,
        submit_page = page_info.submitPage,
        page_label = page_info.submitPageLabel,
        plan_idx = fix_state.plan_idx,
        total_plans = #fix_state.plans,
        plan_title = plan.title,
        plan_bug_ids = plan_bug_ids,
        on_continue = function()
          after_plan_verified_continue()
        end,
        on_refine = function()
          open_verify_refine_editor(latest_output)
        end,
      })
    end

    local function launch_plan_fix()
      local tpl = fetch_prompt_text({ 'bug', 'pull' }, 'fix-plan')
      if tpl == '' then
        tpl = '请按照下方 PLAN 实施代码修复、运行测试、同时编译 web 与 wx，并在完成后提交本地 git：\n'
      end
      local pfile = vim.fs.joinpath(fix_state.session_dir, string.format('plan_%d_prompt.md', fix_state.plan_idx))
      local ofile = vim.fs.joinpath(fix_state.session_dir, string.format('plan_%d_result.json', fix_state.plan_idx))
      local out_md = vim.fs.joinpath(fix_state.session_dir, string.format('plan_%d_output.md', fix_state.plan_idx))
      fix_state.current_plan_output_file = out_md
      write_file(pfile, tpl .. '\n\n' .. plan.full_markdown .. '\n')

      run_agy_task(mb, {
        prompt_file = pfile,
        failure_prompt_file = pfile,
        out_json = ofile,
        conversation_id = fix_state.fix_conv_id,
        model = fix_state.fix_model,
        kind = 'fix',
        title = string.format(
          '[提交页 %d/%d: %s] PLAN %d/%d: %s',
          page_idx,
          #fix_state.auto_pages,
          tostring(page_info.submitPageLabel or page_info.submitPage),
          fix_state.plan_idx,
          #fix_state.plans,
          plan.title
        ),
        brief = string.format('自动修复 [%s] PLAN %d: %s', tostring(page_info.submitPageLabel or page_info.submitPage), fix_state.plan_idx, plan.title),
        detail = string.format('按提交页面 [%s] 自动执行 PLAN %d/%d，关联 Bug：%s', tostring(page_info.submitPage), fix_state.plan_idx, #fix_state.plans, table.concat(plan_bug_ids, ',')),
        set_last_fix = true,
      }, function(res)
        if not res.ok then
          vim.notify(
            string.format('[majiang bug fix] ❌ 提交页 [%s] PLAN %d 修复失败：%s', tostring(page_info.submitPageLabel or page_info.submitPage), fix_state.plan_idx, tostring(res.error or 'unknown')),
            vim.log.levels.ERROR
          )
          M.write_exit_info({ completed = false })
          return
        end
        if res.conversationId and res.conversationId ~= '' then
          fix_state.fix_conv_id = res.conversationId
          page_session_rec.fixConvId = res.conversationId
        end
        local out_body = vim.trim(tostring(res.response or '')) .. '\n\n' .. CONTINUE_HEADING .. '\n\n'
        write_file(out_md, out_body)
        fix_state.auto_completed_plans = (fix_state.auto_completed_plans or 0) + 1
        page_session_rec.completedPlans = (page_session_rec.completedPlans or 0) + 1
        record_fixed_ids(plan_bug_ids)
        M.write_exit_info({ completed = false })

        if #plan_bug_ids > 0 and type(mb.batch_update_bug_status) == 'function' then
          mb.batch_update_bug_status(plan_bug_ids, 'pending_verify', function()
            open_verify_list_or_advance(out_body)
          end)
        else
          open_verify_list_or_advance(out_body)
        end
      end)
    end

    if #plan_bug_ids > 0 and type(mb.batch_update_bug_status) == 'function' then
      mb.batch_update_bug_status(plan_bug_ids, 'in_progress', function()
        launch_plan_fix()
      end)
    else
      launch_plan_fix()
    end
  end

  run_auto_page = function(page_idx)
    if page_idx > #fix_state.auto_pages then
      finish_all_auto_fix()
      return
    end
    fix_state.auto_page_idx = page_idx
    local page_info = fix_state.auto_pages[page_idx]
    local safe_page_slug = tostring(page_info.submitPage or 'page'):gsub('[^%w_%-]', '_')

    local function execute_page_with_ids(page_bug_ids)
      table.sort(page_bug_ids)
      if #page_bug_ids == 0 then
        run_auto_page(page_idx + 1)
        return
      end
      fix_state.selected_ids = vim.deepcopy(page_bug_ids)
      fix_state.analysis_conv_id = '<new>'
      fix_state.fix_conv_id = nil
      fix_state.plans = {}
      fix_state.plan_idx = 1
      fix_state.session_dir = vim.fs.joinpath(
        rt.dir,
        'fix_sessions',
        string.format('auto_%s_p%d_%s', root_session_ts, page_idx, safe_page_slug)
      )
      vim.fn.mkdir(fix_state.session_dir, 'p')

      local page_session_rec = {
        submitPage = page_info.submitPage,
        submitPageLabel = page_info.submitPageLabel,
        bugIds = vim.deepcopy(page_bug_ids),
        analysisConvId = '',
        fixConvId = '',
        completedPlans = 0,
      }
      table.insert(fix_state.auto_page_sessions, page_session_rec)

      local prompt_file = vim.fs.joinpath(fix_state.session_dir, '01_analysis_prompt.md')
      local out_json = vim.fs.joinpath(fix_state.session_dir, '01_analysis_result.json')
      fix_state.analysis_prompt_file = prompt_file
      local content = build_auto_page_analysis_prompt(mb, page_info, page_bug_ids)
      write_file(prompt_file, content)

      local id_str = table.concat(vim.tbl_map(function(i) return '#' .. tostring(i) end, page_bug_ids), ',')
      run_agy_task(mb, {
        prompt_file = prompt_file,
        failure_prompt_file = prompt_file,
        out_json = out_json,
        conversation_id = '<new>',
        model = fix_state.analysis_model,
        kind = 'analysis',
        title = string.format('[提交页 %d/%d: %s] AI 调研分析 Bug %s', page_idx, #fix_state.auto_pages, tostring(page_info.submitPageLabel or page_info.submitPage), id_str),
        brief = string.format('自动分析 [%s] %s', tostring(page_info.submitPageLabel or page_info.submitPage), id_str),
        detail = string.format('按提交页面 [%s] 自动拉取并分析工单（%s）', tostring(page_info.submitPage), id_str),
        set_last_analysis = true,
      }, function(res)
        if not res.ok then
          vim.notify(
            string.format('[majiang bug fix] ❌ 提交页 [%s] 分析失败：%s', tostring(page_info.submitPageLabel or page_info.submitPage), tostring(res.error or 'unknown')),
            vim.log.levels.ERROR
          )
          M.write_exit_info({ completed = false })
          return
        end
        local conv_id = (res.conversationId and res.conversationId ~= '') and res.conversationId or '<new>'
        fix_state.analysis_conv_id = conv_id
        fix_state.fix_conv_id = conv_id
        page_session_rec.analysisConvId = conv_id ~= '<new>' and conv_id or ''
        page_session_rec.fixConvId = conv_id ~= '<new>' and conv_id or ''

        local plan_text = tostring(res.response or '')
        local plan_file = vim.fs.joinpath(fix_state.session_dir, '02_improvement_plan.md')
        fix_state.plan_file = plan_file
        write_file(plan_file, plan_text .. '\n')
        fix_state.plans = M.parse_improvement_plans(plan_text)
        fix_state.plan_idx = 1
        M.write_exit_info({ completed = false })

        if #fix_state.plans == 0 then
          run_auto_page(page_idx + 1)
          return
        end
        run_auto_plan_for_page(page_idx, page_info, page_bug_ids, page_session_rec)
      end)
    end

    -- Pull fresh tickets + messages specifically for this submission page via POST /api/bugs/by-page
    if type(mb._http_request_async) == 'function' then
      mb._http_request_async('POST', '/api/bugs/by-page', {
        submitPage = page_info.submitPage,
        actionableOnly = true,
        excludeSystemAi = true,
        includeDetails = true,
      }, function(pres)
        if pres and pres.ok and type(pres.data) == 'table' and pres.data.ok and type(pres.data.items) == 'table' then
          if type(mb.upsert_bug_details) == 'function' then
            mb.upsert_bug_details(pres.data.items)
          end
          local fresh_ids = {}
          for _, it in ipairs(pres.data.items) do
            local bid = it and it.bug and tonumber(it.bug.id)
            if bid and bid > 0 then
              table.insert(fresh_ids, bid)
            end
          end
          execute_page_with_ids(fresh_ids)
        else
          execute_page_with_ids(vim.deepcopy(page_info.bugIds or {}))
        end
      end)
    else
      execute_page_with_ids(vim.deepcopy(page_info.bugIds or {}))
    end
  end

  vim.notify('[majiang bug fix] 正在同步全部 Bug 并按玩家提交页面拉取待修复列表...', vim.log.levels.INFO)
  mb.sync_incremental({ full = true, silent = true, force_render = true }, function()
    if type(mb._http_request_async) == 'function' then
      mb._http_request_async('POST', '/api/bugs/pages', {
        status = 'all',
        actionableOnly = true,
        excludeSystemAi = true,
        submitPage = fix_state.filter_page,
      }, function(pres)
        local pages = nil
        if pres and pres.ok and type(pres.data) == 'table' and pres.data.ok and type(pres.data.pages) == 'table' then
          pages = pres.data.pages
        else
          pages = compute_fallback_pages_from_state(rt.state, fix_state.filter_page)
        end
        fix_state.auto_pages = pages or {}
        if #fix_state.auto_pages == 0 then
          vim.notify('[majiang bug fix] 当前没有待修复的 Bug，自动退出。', vim.log.levels.INFO)
          finish_all_auto_fix()
          return
        end
        run_auto_page(1)
      end)
    else
      fix_state.auto_pages = compute_fallback_pages_from_state(rt.state, fix_state.filter_page)
      if #fix_state.auto_pages == 0 then
        finish_all_auto_fix()
        return
      end
      run_auto_page(1)
    end
  end)
  return true
end

function M._get_state()
  return fix_state
end

M._run_in_term = run_in_term

return M
