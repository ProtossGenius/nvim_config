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
local LOCK_PATH = '/tmp/majiang-bug-fix.lock.json'
local CONTINUE_HEADING = '### 继续改进'

local fix_state = {
  lock_owned_by_nvim = false,
  repo_root = nil,
  session_dir = nil,
  selected_ids = {},
  analysis_conv_id = nil,
  analysis_model = '<default>',
  analysis_model_label = '默认模型',
  fix_conv_id = nil,
  fix_model = '<default>',
  fix_model_label = '默认模型',
  cached_models = nil,
  plans = {},
  plan_idx = 1,
  comment_round = 0,
  current_plan_output_file = nil,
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
  if opts.lock_held_by_cli or vim.env.MAJIANG_BUG_FIX_LOCK_HELD == '1' or opts.skip_lock then
    fix_state.lock_owned_by_nvim = false
    return true
  end
  local lock_path = opts.lock_path or LOCK_PATH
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
      return false, string.format('当前已有一个 bug fix 正在运行（PID: %s，启动时间: %s），同时只能运行一个 bug fix！', tostring(active.pid), tostring(active.startedAt or ''))
    end
    pcall(os.remove, lock_path)
    if err_name and err_name ~= 'EEXIST' then
      -- retry after removing stale/unreadable file
    end
  end
  return false, '无法获取 bug fix 互斥锁：' .. lock_path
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
  local cmd = { 'node', script }
  for _, p in ipairs(scope_parts) do
    table.insert(cmd, p)
  end
  table.insert(cmd, 'get')
  table.insert(cmd, name)
  local obj = vim.system(cmd, { text = true }):wait()
  if obj.code == 0 and obj.stdout and obj.stdout ~= '' then
    return obj.stdout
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
  local sp = settings_path or vim.fs.joinpath(vim.fn.expand('~'), '.gemini', 'antigravity-cli', 'settings.json')
  local raw = read_file(sp)
  if not raw or raw == '' then
    return ''
  end
  local ok, dec = pcall(vim.json.decode, raw)
  if ok and type(dec) == 'table' and type(dec.model) == 'string' then
    return vim.trim(dec.model)
  end
  return ''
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
  if default_name == nil then
    default_name = M.read_default_agy_model(opts.settings_path)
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
      label = default_name ~= '' and ('默认模型 · ' .. default_name) or '默认模型（跟随 agy 配置）',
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
-- Terminal Execution Wrapper (`:term` with Auto-Close & Transition)
-- ==========================
local function run_in_term(cmd_list, title, on_done)
  if fix_state.hooks.run_term_fn then
    fix_state.hooks.run_term_fn(cmd_list, title, on_done)
    return
  end
  vim.cmd('enew')
  local term_buf = vim.api.nvim_get_current_buf()
  vim.bo[term_buf].bufhidden = 'wipe'
  vim.bo[term_buf].swapfile = false
  vim.wo.statusline = ' [majiang bug fix · ' .. tostring(title or '执行中') .. '] 实时日志输出中... '

  vim.fn.termopen(cmd_list, {
    cwd = fix_state.repo_root,
    on_exit = function(_, exit_code)
      vim.schedule(function()
        if exit_code == 0 then
          if vim.api.nvim_buf_is_valid(term_buf) then
            pcall(vim.api.nvim_buf_delete, term_buf, { force = true })
          end
          if on_done then
            on_done(true, exit_code)
          end
        else
          vim.notify(string.format('[majiang bug fix] %s 执行失败（退出码 %d），请查看终端日志（按 q 退出日志页）', tostring(title), exit_code), vim.log.levels.ERROR)
          if vim.api.nvim_buf_is_valid(term_buf) then
            vim.keymap.set('n', 'q', function()
              pcall(vim.api.nvim_buf_delete, term_buf, { force = true })
              if on_done then
                on_done(false, exit_code)
              end
            end, { buffer = term_buf, noremap = true, silent = true })
          elseif on_done then
            on_done(false, exit_code)
          end
        end
      end)
    end,
  })
  -- Scroll to bottom smoothly
  vim.cmd('normal! G')
end

local function run_agy_task(mb, params, cb)
  local rt = mb._get_runtime()
  local runner = vim.fs.joinpath(fix_state.repo_root, 'scripts', 'agy-headless-runner.mjs')
  local cmd = {
    'node',
    runner,
    '--prompt-file',
    params.prompt_file,
    '--out-json',
    params.out_json,
    '--cwd',
    fix_state.repo_root,
    '--title',
    params.title or 'AI 任务',
  }
  if params.conversation_id and params.conversation_id ~= '' and params.conversation_id ~= '<new>' then
    table.insert(cmd, '--conversation')
    table.insert(cmd, params.conversation_id)
  end
  if params.model and params.model ~= '' and params.model ~= '<default>' then
    table.insert(cmd, '--model')
    table.insert(cmd, params.model)
  end

  run_in_term(cmd, params.title or 'agy 执行中', function(ok, exit_code)
    if not ok then
      if cb then
        cb({ ok = false, exit_code = exit_code })
      end
      return
    end
    local raw = read_file(params.out_json)
    local res = nil
    if raw and raw ~= '' then
      local pok, dec = pcall(vim.json.decode, raw)
      if pok and type(dec) == 'table' then
        res = dec
      end
    end
    res = res or { ok = false, error = '无法读取 agy 输出结果' }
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
    end
    if cb then
      cb(res)
    end
  end)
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

  local default_prompt = fetch_prompt_text({ 'bug', 'fix' }, 'analysis-bug')
  if default_prompt ~= '' then
    table.insert(lines, default_prompt)
  else
    table.insert(lines, '请分析以上全部 Bug 的根因并按 `# PLAN 1 ...` 格式生成改进方案。')
  end
  return table.concat(lines, '\n') .. '\n', ro_end_row
end

local run_current_plan
local run_snapshot_step
local open_plan_output_editor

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
  local done_file = vim.fs.joinpath(fix_state.session_dir, '99_summary.md')
  local lines = {
    '# 🎉 majiang bug fix 全部 PLAN 已完成！',
    '',
    string.format('- 本次共完成 **%d** 个 PLAN（关联 Bug：%s）', #fix_state.plans, table.concat(vim.tbl_map(function(id) return '#' .. tostring(id) end, fix_state.selected_ids), ', ')),
    string.format('- 修复使用会话 ID：`%s`', tostring(fix_state.fix_conv_id or '')),
    '- 按 `-` 返回 Bug 列表页。',
    '',
  }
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
        run_current_plan(mb)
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
    local tpl = fetch_prompt_text({ 'bug', 'fix' }, 'fix-diff-comments')
    if tpl == '' then
      tpl = '请根据以下 version-diff 界面评论修复问题并重新编译 web 和 wx（不要执行截图命令）：\n'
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
        vim.notify('[majiang bug fix] 根据网页评论修复失败，重新弹出决策窗口', vim.log.levels.ERROR)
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
      '[Bug Fix · PLAN %d/%d 输出 · 模型: %s] 顶部已提交内容只读；在「### 继续改进」下写补充按 Ctrl+Enter 继续，留空进截图，<leader>m 切模型',
      fix_state.plan_idx,
      #fix_state.plans,
      tostring(fix_state.fix_model_label or '默认模型')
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
    local tpl = fetch_prompt_text({ 'bug', 'fix' }, 'fix-plan')
    if tpl == '' then
      tpl = '请按照下方 PLAN 实施代码修复、运行测试，并同时编译 web 与 wx：\n'
    end
    local pfile = vim.fs.joinpath(fix_state.session_dir, string.format('plan_%d_prompt.md', fix_state.plan_idx))
    local ofile = vim.fs.joinpath(fix_state.session_dir, string.format('plan_%d_result.json', fix_state.plan_idx))
    write_file(pfile, tpl .. '\n\n' .. plan.full_markdown .. '\n')

    run_agy_task(mb, {
      prompt_file = pfile,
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

local function open_improvement_plan_editor(mb, plan_text)
  local rt = mb._get_runtime()
  local plan_file = vim.fs.joinpath(fix_state.session_dir, '02_improvement_plan.md')
  write_file(plan_file, tostring(plan_text or '') .. '\n')

  local hint = '[Bug Fix · 改进方案编辑] 可自由编辑各 # PLAN，确认后按 Ctrl+Enter 选择修复会话并开始逐项修复'
  open_editable_step_buffer(plan_file, hint, function(_, edited_plan)
    local plans = M.parse_improvement_plans(edited_plan)
    if #plans == 0 then
      vim.notify('[majiang bug fix] 改进方案内容为空，无法继续', vim.log.levels.ERROR)
      return
    end
    fix_state.plans = plans
    fix_state.plan_idx = 1

    -- Pick Fix Conversation ID -> then Pick Fix Model (default pre-selected!)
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
  end)
end

--- Entry point called when user presses `<C-]>` on `[AI分析]` in `bug fix` list buffer!
function M.start_ai_analysis_flow(mb, selected_ids, opts)
  opts = opts or {}
  local rt = mb._get_runtime()
  if not selected_ids or #selected_ids == 0 then
    vim.notify('[majiang bug fix] 请先在 Bug 范围内按 - 或 = 至少勾选 1 个 Bug，再启动 [AI分析]！', vim.log.levels.WARN)
    return false
  end
  if type(mb.save_index_view) == 'function' then
    mb.save_index_view()
  end
  fix_state.repo_root = detect_repo_root(opts)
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
          vim.notify('[majiang bug fix] 正在拉取最新 Bug 列表与聊天记录...', vim.log.levels.INFO)

          -- Pull latest bug list from server before building aggregated file!
          mb.sync_incremental({ full = true, silent = true }, function()
            local prompt_file = vim.fs.joinpath(fix_state.session_dir, '01_analysis_prompt.md')
            local content, ro_end_row = build_selected_bugs_summary(mb, fix_state.selected_ids)
            write_file(prompt_file, content)

            local function make_analysis_hint()
              return string.format(
                '[Bug Fix · 分析输入] 已汇总 %d 个 Bug（会话: %s · 模型: %s）；顶部只读，下方可编辑，Ctrl+Enter 分析，<leader>m 切模型',
                #fix_state.selected_ids,
                chosen_conv == '<new>' and '<new>' or chosen_conv:sub(1, 8),
                tostring(fix_state.analysis_model_label or '默认模型')
              )
            end
            open_editable_step_buffer(prompt_file, make_analysis_hint(), function()
              local out_json = vim.fs.joinpath(fix_state.session_dir, '01_analysis_result.json')
              local id_str = table.concat(vim.tbl_map(function(i) return '#' .. tostring(i) end, fix_state.selected_ids), ',')
              run_agy_task(mb, {
                prompt_file = prompt_file,
                out_json = out_json,
                conversation_id = chosen_conv,
                model = fix_state.analysis_model,
                kind = 'analysis',
                title = 'AI 调研分析 Bug ' .. id_str,
                brief = '分析 ' .. id_str,
                detail = string.format('批量分析选中工单（%s），生成分 PLAN 改进方案', id_str),
                set_last_analysis = true,
              }, function(res)
                if not res.ok then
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
              protect_readonly_top_prefix(bufnr, actual_ro_end, '[majiang bug fix] 顶部已提交 Bug 汇总只读，请在分隔线下方编辑分析提示词')
              vim.keymap.set('n', '<leader>m', function()
                M.open_model_picker({
                  title = '切换分析阶段 agy 模型',
                  selected_model = fix_state.analysis_model,
                  on_select = function(pm)
                    fix_state.analysis_model = pm.id
                    fix_state.analysis_model_label = pm.short_label or pm.label
                    vim.wo.statusline = ' ' .. make_analysis_hint() .. ' '
                    vim.notify('[majiang bug fix] 已切换分析模型：' .. tostring(fix_state.analysis_model_label), vim.log.levels.INFO)
                  end,
                })
              end, { buffer = bufnr, noremap = true, silent = true, desc = 'Majiang Bug Fix: 切换 agy 分析模型' })
              local edit_start = math.min(vim.api.nvim_buf_line_count(bufnr), (actual_ro_end or 1) + 1)
              pcall(vim.api.nvim_win_set_cursor, 0, { edit_start, 0 })
            end)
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

function M._get_state()
  return fix_state
end

return M
