-- [[ user.majiang_bug ]]
-- Interactive Neovim workspace for `majiang bug pull` & `majiang bug report`.
-- Features:
--   - Incremental pull via POST /api/bugs/list (known cursors: id/revision/lastMessageId, distinguishing deleted vs unchanged)
--   - Per-bug markdown files under `<dir>/bugs/bug_<id>.md` as single source of truth; list `<dir>/index.md` is built directly from them
--   - Exact header format: `#BUG_ID[rev] title [N*新回复] [未提交]` + `- [状态] [浏览器打开]` + escaped description (`#` -> `>#`)
--   - Top & bottom sort bar `# [按更新时间排序]` / `# [按等级排序]` (`<Tab>` toggle, `<C-]>` apply)
--   - Status cycling with `<Tab>`, commit with `<C-CR>` (Normal & Insert), `[c`/`]c` jump uncommitted, `<C-r>` immediate refresh
--   - Sub-page reply area under `### 在下面填写你的回复` with protected `[状态] [在页面中查看]`, `@` prefix sends to player (`audience=user`),
--     `-` returns to list, `delete` deletes local file/buffer & returns to list, failures display bold red `[原因]` tag
--   - Auto-polling: 1s lightweight poll for non-open updates + 10s incremental list sync while open

local M = {}

local uv = vim.uv or vim.loop
local NS = vim.api.nvim_create_namespace('majiang_bug_hl')

local REPLY_MARKER = '### 在下面填写你的回复'
local OPEN_BROWSER_TAG = '[浏览器打开]'
local VIEW_IN_PAGE_TAG = '[在页面中查看]'
local JUMP_GAME_SCENE_TAG = '[查看游戏中表现]'
local AI_ANALYZE_TAG = '[AI修bug]'
local VERIFY_CONTINUE_TAG = '[验证通过·继续下一项]'
local VERIFY_REFINE_TAG = '[有问题·继续改进]'
local VERIFY_INGAME_LIST_TAG = '[打开游戏内Bug列表]'
local DEFAULT_PAGE_LIMIT = 50
local FIX_OP_HELP_LINE = '> 操作说明：在任意 Bug 范围内按 - 或 = 切换左侧大复选框（╭───╮未选 / ┏━✔━┓已选）；Alt+n/p 跳转临近 Bug 标题；Tab 切换状态或排序；回车或 Ctrl+] 触发所有按钮及进入详情；Ctrl+Enter（或 <leader>+回车）提交状态；[c/]c 跳转未提交；Ctrl+r 分页刷新。'
local FIX_STATUS_HELP_LINE = '> 状态说明：[待确认]玩家新提交待主人确认 | [待处理]已确认待排查 | [等待修复]已定位待修复 | [处理中]正在修复中 | [等待验收]已修复待验收 | [已验收]验收通过 | [已关闭]无需修复/已归档 | [delete]永久删除工单'

local STATUS_CYCLE = {
  { key = 'open', label = '待处理' },
  { key = 'pending_confirm', label = '待确认' },
  { key = 'waiting_fix', label = '等待修复' },
  { key = 'in_progress', label = '处理中' },
  { key = 'pending_verify', label = '等待验收' },
  { key = 'verified', label = '已验收' },
  { key = 'closed', label = '已关闭' },
  { key = 'delete', label = 'delete' },
}

local STATUS_KEY_TO_LABEL = {}
local STATUS_LABEL_TO_KEY = {}
for _, item in ipairs(STATUS_CYCLE) do
  STATUS_KEY_TO_LABEL[item.key] = item.label
  STATUS_LABEL_TO_KEY[item.label] = item.key
  STATUS_LABEL_TO_KEY[item.key] = item.key
end

local SEVERITY_WEIGHT = {
  crash = 5,
  block_progress = 4,
  item_loss = 3,
  unfriendly_ux = 2,
  misoperation = 1,
}

local SORT_MODES = {
  { key = 'updated', label = '更新时间' },
  { key = 'severity', label = '等级' },
}

local SORT_KEY_TO_LABEL = {
  updated = '更新时间',
  severity = '等级',
}

local DEFAULT_API_CANDIDATES = {
  'http://127.0.0.1:18090',
  'http://127.0.0.1:7567',
  'http://127.0.0.1:18081',
  'https://api.suremoon.com',
}

local runtime = {
  dir = nil,
  api_base = nil,
  web_base = 'http://localhost:7567',
  state = nil,
  sync_in_flight = false,
  sync_seq = 0,
  sync_started_at = 0,
  last_page_count = 1,
  last_total_count = 0,
  poll_in_flight = false,
  timer_1s = nil,
  timer_10s = nil,
  http_fn = nil, -- injectable transport for automated specs
  open_url_fn = nil, -- injectable browser opener for automated specs
  pending_sort_key = nil,
  guard_in_progress = false,
  fix_mode = false,
  fix_selected_ids = {},
  verify_ctx = nil,
  repo_root = nil,
  saved_index_view = nil,
  last_opened_bug_id = nil,
}

local function real_norm(p)
  local norm = vim.fs.normalize(p)
  local real = uv.fs_realpath(norm)
  return real and vim.fs.normalize(real) or norm
end

local function normalize_dir(dir)
  local d = dir or vim.env.MAJIANG_BUG_DIR or vim.fs.joinpath(vim.fn.expand('~'), '.local', 'share', 'majiang-bugs')
  local norm = vim.fs.normalize(d)
  vim.fn.mkdir(norm, 'p')
  return real_norm(norm)
end

local function ensure_dirs(dir)
  vim.fn.mkdir(dir, 'p')
  vim.fn.mkdir(vim.fs.joinpath(dir, 'bugs'), 'p')
end

local function state_path(dir)
  return vim.fs.joinpath(dir, 'state.json')
end

local function index_path(dir)
  return vim.fs.joinpath(dir, 'index.md')
end

local function bug_file_path(dir, id)
  return vim.fs.joinpath(dir, 'bugs', string.format('bug_%d.md', tonumber(id)))
end

local function read_file(path)
  local f = io.open(path, 'r')
  if not f then
    return nil
  end
  local content = f:read('*a')
  f:close()
  return content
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

local function load_state(dir)
  ensure_dirs(dir)
  local raw = read_file(state_path(dir))
  local st = nil
  if raw and raw ~= '' then
    local ok, decoded = pcall(vim.json.decode, raw)
    if ok and type(decoded) == 'table' then
      st = decoded
    end
  end
  st = st or {}
  st.rev = tonumber(st.rev) or 0
  st.sort_by = (st.sort_by == 'severity' or st.sort_by == 'updated') and st.sort_by or 'updated'
  st.bugs = type(st.bugs) == 'table' and st.bugs or {}
  return st
end

local function save_state(dir, st)
  ensure_dirs(dir)
  local ok, encoded = pcall(vim.json.encode, st)
  if ok and encoded then
    write_file(state_path(dir), encoded)
  end
end

function M.escape_user_text(text)
  local s = tostring(text or ''):gsub('\r\n', '\n'):gsub('\r', '\n')
  local lines = vim.split(s, '\n', { plain = true })
  for i, line in ipairs(lines) do
    if line:sub(1, 1) == '#' then
      lines[i] = '>' .. line
    end
  end
  return table.concat(lines, '\n')
end

function M.trim_blank_edges(lines)
  local out = {}
  for _, l in ipairs(lines or {}) do
    table.insert(out, l)
  end
  while #out > 0 and vim.trim(out[1]) == '' do
    table.remove(out, 1)
  end
  while #out > 0 and vim.trim(out[#out]) == '' do
    table.remove(out, #out)
  end
  return out
end

function M.format_timestamp(ts)
  if type(ts) == 'number' and ts > 0 then
    local sec = ts > 1e12 and math.floor(ts / 1000) or math.floor(ts)
    return os.date('%Y-%m-%d %H:%M:%S', sec)
  end
  local s = tostring(ts or '')
  if s == '' then
    return ''
  end
  local y, mo, d, h, mi, se = s:match('^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)')
  if y then
    return string.format('%s-%s-%s %s:%s:%s', y, mo, d, h, mi, se)
  end
  return s
end

function M.status_to_label(key)
  return STATUS_KEY_TO_LABEL[tostring(key or 'open')] or tostring(key or '待处理')
end

function M.label_to_status(label)
  return STATUS_LABEL_TO_KEY[vim.trim(tostring(label or ''))] or 'open'
end

function M.next_status_key(cur_key)
  local idx = 1
  for i, item in ipairs(STATUS_CYCLE) do
    if item.key == cur_key or item.label == cur_key then
      idx = i
      break
    end
  end
  local next_idx = (idx % #STATUS_CYCLE) + 1
  return STATUS_CYCLE[next_idx].key
end

function M.next_sort_key(cur_key)
  return cur_key == 'severity' and 'updated' or 'severity'
end

function M.count_selected_fix_bugs()
  local n = 0
  for _, v in pairs(runtime.fix_selected_ids or {}) do
    if v then
      n = n + 1
    end
  end
  return n
end

function M.get_selected_fix_bug_ids()
  local out = {}
  for id, v in pairs(runtime.fix_selected_ids or {}) do
    if v then
      table.insert(out, tonumber(id))
    end
  end
  table.sort(out)
  return out
end

function M.format_sort_line(sort_key)
  local lbl = SORT_KEY_TO_LABEL[sort_key] or '更新时间'
  if runtime.verify_ctx then
    return string.format('# [按%s排序]  %s  %s  %s', lbl, VERIFY_CONTINUE_TAG, VERIFY_REFINE_TAG, VERIFY_INGAME_LIST_TAG)
  end
  if runtime.fix_mode then
    return string.format('# [按%s排序]  %s (已选 %d 个)', lbl, AI_ANALYZE_TAG, M.count_selected_fix_bugs())
  end
  return string.format('# [按%s排序]', lbl)
end

function M.parse_sort_line(line)
  local lbl = tostring(line or ''):match('^#%s*%[按(.-)排序%]')
  if not lbl then
    return nil
  end
  for _, item in ipairs(SORT_MODES) do
    if item.label == lbl then
      return item.key
    end
  end
  return nil
end

function M.format_bug_header(meta)
  local id = tonumber(meta.id) or 0
  local rev = tonumber(meta.revision) or 0
  local title = tostring(meta.title or ''):gsub('[\r\n]+', ' ')
  title = vim.trim(title)
  if title == '' then
    title = '(无标题)'
  end
  local parts = { string.format('#%d[%d] %s', id, rev, title) }
  local new_cnt = tonumber(meta.new_reply_count) or 0
  if new_cnt > 0 then
    table.insert(parts, string.format('[%d*新回复]', new_cnt))
  end
  if (meta.dirty_status and meta.dirty_status ~= meta.server_status) or meta.has_uncommitted_draft then
    table.insert(parts, '[未提交]')
  end
  return table.concat(parts, ' ')
end

function M.effective_status_key(meta)
  if meta.dirty_status and meta.dirty_status ~= '' then
    return meta.dirty_status
  end
  return meta.server_status or meta.status or 'open'
end

function M.format_status_list_line(meta)
  local lbl = M.status_to_label(M.effective_status_key(meta))
  return string.format('- [%s] %s %s', lbl, OPEN_BROWSER_TAG, JUMP_GAME_SCENE_TAG)
end

function M.format_reply_status_line(meta)
  local lbl = M.status_to_label(M.effective_status_key(meta))
  return string.format('[%s] %s %s', lbl, VIEW_IN_PAGE_TAG, JUMP_GAME_SCENE_TAG)
end

function M.format_reply_marker_line(fail_reason)
  if fail_reason and vim.trim(fail_reason) ~= '' then
    return string.format('%s [%s]', REPLY_MARKER, vim.trim(fail_reason))
  end
  return REPLY_MARKER
end

function M.extract_reply_draft_from_lines(lines)
  local marker_idx = nil
  for i, line in ipairs(lines or {}) do
    if line:sub(1, #REPLY_MARKER) == REPLY_MARKER then
      marker_idx = i
      break
    end
  end
  if not marker_idx then
    return nil, nil, ''
  end
  local status_line_idx = marker_idx + 1
  local status_line = lines[status_line_idx] or ''
  local raw_lbl = status_line:match('^%[(.-)%]')
  local status_key = raw_lbl and M.label_to_status(raw_lbl) or nil
  local body = {}
  for i = status_line_idx + 1, #lines do
    table.insert(body, lines[i])
  end
  return marker_idx, status_key, table.concat(body, '\n')
end

function M.render_bug_file_lines(meta, messages, draft_text, fail_reason)
  local out = {}
  table.insert(out, M.format_bug_header(meta))
  table.insert(out, M.format_status_list_line(meta))

  local desc = M.escape_user_text(meta.description or '')
  local desc_lines = M.trim_blank_edges(vim.split(desc, '\n', { plain = true }))
  if #desc_lines == 0 then
    table.insert(out, '(无描述)')
  else
    for _, l in ipairs(desc_lines) do
      table.insert(out, l)
    end
  end

  local msg_list = messages or meta.messages or {}
  for _, m in ipairs(msg_list) do
    table.insert(out, '')
    local sender = tostring(m.senderName or m.senderRole or '未知')
    local ts = M.format_timestamp(m.createdAt)
    table.insert(out, string.format('## %s，%s', sender, ts))
    local content = M.escape_user_text(m.content or '')
    local c_lines = vim.split(content, '\n', { plain = true })
    if #c_lines == 0 then
      table.insert(out, '')
    else
      for _, l in ipairs(c_lines) do
        table.insert(out, l)
      end
    end
  end

  table.insert(out, '')
  table.insert(out, M.format_reply_marker_line(fail_reason or meta.submit_error))
  table.insert(out, M.format_reply_status_line(meta))

  local draft = tostring(draft_text or '')
  if draft ~= '' then
    for _, l in ipairs(vim.split(draft, '\n', { plain = true })) do
      table.insert(out, l)
    end
  else
    table.insert(out, '')
  end
  return out
end

--- Parses a bug sub-page markdown file to extract the list snippet directly from file contents.
function M.parse_bug_file_for_list(filepath)
  local raw = read_file(filepath)
  if not raw or raw == '' then
    return nil
  end
  local lines = vim.split(raw:gsub('\r\n', '\n'), '\n', { plain = true })
  if #lines < 2 then
    return nil
  end
  local header = lines[1]
  local id_str, rev_str = header:match('^#(%d+)%[(%d+)%]')
  local id = tonumber(id_str)
  if not id then
    return nil
  end
  local status_line = (lines[2] or ''):gsub('%[跳进游戏画面%]', JUMP_GAME_SCENE_TAG)
  if status_line:find(OPEN_BROWSER_TAG, 1, true) and not status_line:find(JUMP_GAME_SCENE_TAG, 1, true) then
    status_line = status_line .. ' ' .. JUMP_GAME_SCENE_TAG
  end
  local desc_lines = {}
  for i = 3, #lines do
    local l = lines[i]
    if l:match('^## ') or l:sub(1, #REPLY_MARKER) == REPLY_MARKER then
      break
    end
    table.insert(desc_lines, l)
  end
  desc_lines = M.trim_blank_edges(desc_lines)
  return {
    id = id,
    revision = tonumber(rev_str) or 0,
    header = header,
    status_line = status_line,
    desc_lines = desc_lines,
  }
end

local function sorted_bug_ids_from_files(dir, st, sort_by)
  local bugs_dir = vim.fs.joinpath(dir, 'bugs')
  local entries = {}
  local files = vim.fn.globpath(bugs_dir, 'bug_*.md', false, true)
  for _, fp in ipairs(files) do
    local parsed = M.parse_bug_file_for_list(fp)
    if parsed then
      local meta = st.bugs[tostring(parsed.id)]
      if not meta or meta.player_deleted or meta.server_status == 'deleted' then
        -- Purge deleted / orphan local markdown file so deleted bugs never appear in list!
        pcall(os.remove, fp)
        if st.bugs then
          st.bugs[tostring(parsed.id)] = nil
        end
        if runtime.fix_selected_ids then
          runtime.fix_selected_ids[tonumber(parsed.id)] = nil
        end
      else
        parsed.updated_at = tonumber(meta.updated_at) or 0
        parsed.severity_weight = SEVERITY_WEIGHT[tostring(meta.severity or 'unfriendly_ux')] or 2
        table.insert(entries, parsed)
      end
    end
  end
  table.sort(entries, function(a, b)
    if sort_by == 'severity' then
      if a.severity_weight ~= b.severity_weight then
        return a.severity_weight > b.severity_weight
      end
    end
    if a.updated_at ~= b.updated_at then
      return a.updated_at > b.updated_at
    end
    return a.id > b.id
  end)
  return entries
end

function M.render_index_lines(dir, st, display_sort_key)
  local sort_key = display_sort_key or st.sort_by or 'updated'
  local sort_line = M.format_sort_line(sort_key)
  local entries = sorted_bug_ids_from_files(dir, st, st.sort_by or 'updated')
  local out = { sort_line }
  if runtime.verify_ctx then
    table.insert(out, runtime.verify_ctx.progress_line or '> 🔎 验证进度：当前 PLAN 已修复完成，请在下方列表中跳转游戏界面验证')
    table.insert(out, runtime.verify_ctx.help_line or '> 验证操作：在任意 Bug 行点 [查看游戏中表现]（回车）跳转对应游戏界面；按 y（或点 [验证通过·继续下一项]）继续；按 n（或点 [有问题·继续改进]）补充重修。')
  elseif runtime.fix_mode then
    table.insert(out, FIX_OP_HELP_LINE)
    table.insert(out, FIX_STATUS_HELP_LINE)
  end
  if #entries == 0 then
    table.insert(out, '')
    table.insert(out, '（暂无未删除的 Bug 记录，按 Ctrl+r 刷新）')
  else
    for _, e in ipairs(entries) do
      table.insert(out, '')
      table.insert(out, e.header)
      table.insert(out, e.status_line)
      for _, dl in ipairs(e.desc_lines) do
        table.insert(out, dl)
      end
    end
  end
  table.insert(out, '')
  if runtime.verify_ctx then
    table.insert(out, runtime.verify_ctx.progress_line or '> 🔎 验证进度：当前 PLAN 已修复完成，请在下方列表中跳转游戏界面验证')
    table.insert(out, runtime.verify_ctx.help_line or '> 验证操作：在任意 Bug 行点 [查看游戏中表现]（回车）跳转对应游戏界面；按 y（或点 [验证通过·继续下一项]）继续；按 n（或点 [有问题·继续改进]）补充重修。')
  elseif runtime.fix_mode then
    table.insert(out, FIX_OP_HELP_LINE)
    table.insert(out, FIX_STATUS_HELP_LINE)
  end
  table.insert(out, sort_line)
  return out
end

-- ==========================
-- Highlights (Yellow bg for [未提交], Red bg for [N*新回复] & [失败原因])
-- ==========================
function M.setup_highlights()
  vim.api.nvim_set_hl(0, 'MajiangBugUncommitted', {
    fg = '#111827',
    bg = '#facc15',
    ctermfg = 'Black',
    ctermbg = 'Yellow',
    bold = true,
  })
  vim.api.nvim_set_hl(0, 'MajiangBugNewReply', {
    fg = '#ffffff',
    bg = '#dc2626',
    ctermfg = 'White',
    ctermbg = 'Red',
    bold = true,
  })
  vim.api.nvim_set_hl(0, 'MajiangBugSubmitFail', {
    fg = '#ffffff',
    bg = '#dc2626',
    ctermfg = 'White',
    ctermbg = 'Red',
    bold = true,
  })
  vim.api.nvim_set_hl(0, 'MajiangBugId', {
    fg = '#38bdf8',
    bold = true,
  })
  vim.api.nvim_set_hl(0, 'MajiangBugStatus', {
    fg = '#111827',
    bg = '#7dd3fc',
    bold = true,
  })
  vim.api.nvim_set_hl(0, 'MajiangBugStatusDelete', {
    fg = '#ffffff',
    bg = '#b91c1c',
    bold = true,
  })
  vim.api.nvim_set_hl(0, 'MajiangBugAction', {
    fg = '#86efac',
    underline = true,
    bold = true,
  })
  vim.api.nvim_set_hl(0, 'MajiangBugJumpScene', {
    fg = '#38bdf8',
    underline = true,
    bold = true,
  })
  vim.api.nvim_set_hl(0, 'MajiangBugSortBar', {
    fg = '#fde047',
    bold = true,
  })
  vim.api.nvim_set_hl(0, 'MajiangBugReplyHeader', {
    fg = '#c4b5fd',
    bold = true,
  })
  vim.api.nvim_set_hl(0, 'MajiangBugAiAction', {
    fg = '#111827',
    bg = '#4ade80',
    ctermfg = 'Black',
    ctermbg = 'Green',
    bold = true,
  })
  vim.api.nvim_set_hl(0, 'MajiangBugHelpDesc', {
    fg = '#94a3b8',
    italic = true,
  })
  vim.api.nvim_set_hl(0, 'MajiangBugCheckOn', {
    fg = '#ffffff',
    bg = '#15803d',
    ctermfg = 'White',
    ctermbg = 'Green',
    bold = true,
  })
  vim.api.nvim_set_hl(0, 'MajiangBugCheckOff', {
    fg = '#94a3b8',
    bg = '#1e293b',
    ctermfg = 'Gray',
    ctermbg = 'DarkGray',
    bold = true,
  })
  vim.api.nvim_set_hl(0, 'MajiangBugBoxOn', {
    fg = '#ffffff',
    bg = '#15803d',
    ctermfg = 'White',
    ctermbg = 'Green',
    bold = true,
  })
  vim.api.nvim_set_hl(0, 'MajiangBugBoxOnBottom', {
    fg = '#bbf7d0',
    bg = '#15803d',
    ctermfg = 'White',
    ctermbg = 'Green',
    bold = true,
  })
  vim.api.nvim_set_hl(0, 'MajiangBugBoxOff', {
    fg = '#94a3b8',
    bg = '#1e293b',
    ctermfg = 'Gray',
    ctermbg = 'DarkGray',
    bold = true,
  })
  vim.api.nvim_set_hl(0, 'MajiangBugBoxAccent', {
    fg = '#4ade80',
    ctermfg = 'Green',
    bold = true,
  })
end

function M.get_bug_checkbox_visual(bufnr, bug_id)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local pat = '^#' .. tostring(bug_id) .. '%[%d+%]'
  for i, line in ipairs(lines) do
    if line:match(pat) then
      local marks = vim.api.nvim_buf_get_extmarks(bufnr, NS, { i - 1, 0 }, { i - 1, 0 }, { details = true })
      for _, m in ipairs(marks) do
        local det = m[4]
        if det and type(det.virt_text) == 'table' and det.virt_text_pos == 'inline' then
          local txt = ''
          for _, chunk in ipairs(det.virt_text) do
            txt = txt .. tostring(chunk[1] or '')
          end
          if txt:find('✔', 1, true) then
            return 'checked', i, txt
          elseif txt:find('╭', 1, true) then
            return 'unchecked', i, txt
          end
        end
      end
      return nil, i, ''
    end
  end
  return nil, nil, ''
end

function M.apply_buffer_highlights(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  M.setup_highlights()
  vim.api.nvim_buf_clear_namespace(bufnr, NS, 0, -1)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local is_fix_index = (vim.b[bufnr].majiang_bug_kind == 'index') and runtime.fix_mode and (runtime.verify_ctx == nil)
  local is_verify_index = (vim.b[bufnr].majiang_bug_kind == 'index') and (runtime.verify_ctx ~= nil)
  local function hl_pattern(row0, line, pat, group)
    local start_idx = 1
    while true do
      local s, e = line:find(pat, start_idx)
      if not s then
        break
      end
      vim.api.nvim_buf_set_extmark(bufnr, NS, row0, s - 1, {
        end_col = e,
        hl_group = group,
        priority = 200,
      })
      start_idx = e + 1
    end
  end

  local cur_bug_id = nil
  local cur_bug_checked = false

  for i, line in ipairs(lines) do
    local row0 = i - 1
    if line:match('^#%s*%[按.-排序%]') then
      cur_bug_id = nil
      cur_bug_checked = false
      vim.api.nvim_buf_set_extmark(bufnr, NS, row0, 0, { end_col = #line, hl_group = 'MajiangBugSortBar', priority = 180 })
      hl_pattern(row0, line, '%[AI修bug%]', 'MajiangBugAiAction')
      hl_pattern(row0, line, '%[AI分析%]', 'MajiangBugAiAction')
      hl_pattern(row0, line, '%[验证通过·继续下一项%]', 'MajiangBugAiAction')
      hl_pattern(row0, line, '%[有问题·继续改进%]', 'MajiangBugUncommitted')
      hl_pattern(row0, line, '%[打开游戏内Bug列表%]', 'MajiangBugJumpScene')
    elseif line:match('^>%s*操作说明：') or line:match('^>%s*状态说明：') or line:match('^>%s*🔎%s*验证进度：') or line:match('^>%s*验证操作：') then
      cur_bug_id = nil
      cur_bug_checked = false
      vim.api.nvim_buf_set_extmark(bufnr, NS, row0, 0, { end_col = #line, hl_group = 'MajiangBugHelpDesc', priority = 170 })
    elseif line == '' then
      cur_bug_id = nil
      cur_bug_checked = false
    elseif line:match('^#%d+%[%d+%]') then
      hl_pattern(row0, line, '^#%d+%[%d+%]', 'MajiangBugId')
      hl_pattern(row0, line, '%[%d+%*新回复%]', 'MajiangBugNewReply')
      hl_pattern(row0, line, '%[未提交%]', 'MajiangBugUncommitted')
      if is_verify_index then
        local vid = tonumber(line:match('^#(%d+)%[%d+%]'))
        local pset = runtime.verify_ctx and runtime.verify_ctx.plan_bug_set or {}
        if vid and pset[vid] then
          vim.api.nvim_buf_set_extmark(bufnr, NS, row0, 0, {
            virt_text = { { '★[本PLAN已修]', 'MajiangBugAiAction' }, { ' ', 'Normal' } },
            virt_text_pos = 'inline',
            priority = 250,
          })
        end
      elseif is_fix_index then
        cur_bug_id = tonumber(line:match('^#(%d+)%[%d+%]'))
        cur_bug_checked = cur_bug_id ~= nil and runtime.fix_selected_ids[cur_bug_id] == true
        vim.api.nvim_buf_set_extmark(bufnr, NS, row0, 0, {
          virt_text = cur_bug_checked
              and { { '┏━✔━┓', 'MajiangBugBoxOn' }, { ' ', 'Normal' } }
            or { { '╭───╮', 'MajiangBugBoxOff' }, { ' ', 'Normal' } },
          virt_text_pos = 'inline',
          priority = 250,
        })
      end
    elseif line:match('^%- %[.-%]') then
      local s, e, lbl = line:find('%[(.-)%]', 3)
      if s then
        local grp = (lbl == 'delete') and 'MajiangBugStatusDelete' or 'MajiangBugStatus'
        vim.api.nvim_buf_set_extmark(bufnr, NS, row0, s - 1, { end_col = e, hl_group = grp, priority = 190 })
      end
      hl_pattern(row0, line, '%[浏览器打开%]', 'MajiangBugAction')
      hl_pattern(row0, line, '%[查看游戏中表现%]', 'MajiangBugJumpScene')
      if is_fix_index and cur_bug_id then
        vim.api.nvim_buf_set_extmark(bufnr, NS, row0, 0, {
          virt_text = cur_bug_checked
              and { { '┗━━━┛', 'MajiangBugBoxOnBottom' }, { ' ', 'Normal' } }
            or { { '╰───╯', 'MajiangBugBoxOff' }, { ' ', 'Normal' } },
          virt_text_pos = 'inline',
          priority = 250,
        })
      end
    elseif line:sub(1, #REPLY_MARKER) == REPLY_MARKER then
      vim.api.nvim_buf_set_extmark(bufnr, NS, row0, 0, {
        end_col = #REPLY_MARKER,
        hl_group = 'MajiangBugReplyHeader',
        priority = 180,
      })
      local fs, fe = line:find('%[.-%]', #REPLY_MARKER + 1)
      if fs then
        vim.api.nvim_buf_set_extmark(bufnr, NS, row0, fs - 1, {
          end_col = fe,
          hl_group = 'MajiangBugSubmitFail',
          priority = 220,
        })
      end
    elseif line:match('^%[.-%]%s*%[在页面中查看%]') then
      local s, e, lbl = line:find('^%[(.-)%]')
      if s then
        local grp = (lbl == 'delete') and 'MajiangBugStatusDelete' or 'MajiangBugStatus'
        vim.api.nvim_buf_set_extmark(bufnr, NS, row0, s - 1, { end_col = e, hl_group = grp, priority = 190 })
      end
      hl_pattern(row0, line, '%[在页面中查看%]', 'MajiangBugAction')
      hl_pattern(row0, line, '%[查看游戏中表现%]', 'MajiangBugJumpScene')
    elseif is_fix_index and cur_bug_id then
      vim.api.nvim_buf_set_extmark(bufnr, NS, row0, 0, {
        virt_text = cur_bug_checked
            and { { '┃', 'MajiangBugBoxAccent' }, { '     ', 'Normal' } }
          or { { '      ', 'Normal' } },
        virt_text_pos = 'inline',
        priority = 240,
      })
    end
  end
end

-- ==========================
-- HTTP Transport (async via vim.system curl, with automatic fallback across local tunnel / 7567 / remote)
-- ==========================
local function get_api_candidates()
  if vim.env.MAJIANG_BUG_API_BASE and vim.env.MAJIANG_BUG_API_BASE ~= '' then
    return { vim.env.MAJIANG_BUG_API_BASE }
  end
  local out = {}
  local seen = {}
  local function push(u)
    if u and u ~= '' and not seen[u] then
      seen[u] = true
      table.insert(out, u)
    end
  end
  if runtime.api_base and runtime.api_base ~= '' then
    push(runtime.api_base)
  end
  for _, c in ipairs(DEFAULT_API_CANDIDATES) do
    push(c)
  end
  return out
end

local function format_http_error(res)
  local status = tonumber(res.status) or 0
  local data = type(res.data) == 'table' and res.data or nil
  local server_msg = data and type(data.message) == 'string' and vim.trim(data.message) or ''
  if status == 0 then
    local err = tostring(res.err or '')
    if err:lower():match('timed out') or err:lower():match('timeout') then
      return '请求超时'
    end
    return '网络失败'
  end
  if status == 403 then
    return server_msg ~= '' and server_msg or '权限不足'
  end
  if status == 401 then
    return '鉴权失败'
  end
  if status == 404 then
    return '工单不存在'
  end
  if status == 409 then
    return server_msg ~= '' and server_msg or '状态冲突'
  end
  if status == 413 then
    return '内容过大'
  end
  if server_msg ~= '' then
    return server_msg
  end
  return string.format('HTTP %d', status)
end

local function http_request_async(method, url_path, body, cb)
  if runtime.http_fn then
    runtime.http_fn(method, url_path, body, cb)
    return
  end
  local candidates = get_api_candidates()
  local payload = body and vim.json.encode(body) or nil

  local function try_idx(idx)
    if idx > #candidates then
      cb({ ok = false, status = 0, data = nil, err = 'network_unreachable' })
      return
    end
    local base = candidates[idx]:gsub('/+$', '')
    local full_url = base .. url_path
    local cmd = {
      'curl',
      '-sS',
      '--connect-timeout',
      '3',
      '-m',
      '10',
      '-w',
      '\n%{http_code}',
      '-X',
      method,
      '-H',
      'Content-Type: application/json',
      '-H',
      'X-Bug-Client-Id: oj4mLxpdZBJOYBIZ8J7syXzXbJFQ',
    }
    if base:match('^http://127%.0%.0%.1') or base:match('^http://localhost') then
      table.insert(cmd, '-H')
      table.insert(cmd, 'Host: 127.0.0.1:18080')
    end
    if payload then
      table.insert(cmd, '--data-binary')
      table.insert(cmd, payload)
    end
    table.insert(cmd, full_url)

    vim.system(cmd, { text = true }, function(obj)
      vim.schedule(function()
        if obj.code ~= 0 then
          if idx < #candidates then
            try_idx(idx + 1)
          else
            cb({ ok = false, status = 0, data = nil, err = obj.stderr or 'curl_failed' })
          end
          return
        end
        local out = tostring(obj.stdout or ''):gsub('%s+$', '')
        local lines = vim.split(out, '\n', { plain = true })
        local status = tonumber(table.remove(lines)) or 0
        local raw_body = table.concat(lines, '\n')
        local parsed = nil
        if raw_body ~= '' then
          local ok, dec = pcall(vim.json.decode, raw_body)
          if ok then
            parsed = dec
          end
        end
        if status >= 200 and status < 300 then
          runtime.api_base = base
          cb({ ok = true, status = status, data = parsed, base = base })
        elseif status == 0 or status >= 500 then
          if idx < #candidates then
            try_idx(idx + 1)
          else
            cb({ ok = false, status = status, data = parsed, err = raw_body })
          end
        else
          cb({ ok = false, status = status, data = parsed, err = raw_body })
        end
      end)
    end)
  end

  try_idx(1)
end

local function ensure_local_web_7567_up()
  if runtime.open_url_fn then
    return
  end
  local web_base = (runtime.web_base or 'http://localhost:7567'):gsub('/+$', '')
  if not web_base:match('^http://localhost:7567$') and not web_base:match('^http://127%.0%.0%.1:7567$') then
    return
  end
  local chk = vim.system({ 'lsof', '-ti', 'tcp:7567', '-sTCP:LISTEN' }, { text = true }):wait(1500)
  if chk and chk.code == 0 and vim.trim(chk.stdout or '') ~= '' then
    return
  end
  local root = runtime.repo_root or vim.env.MAJIANG_REPO_ROOT or '/Users/suremoon/workspace/majiang'
  local majiang_cli = vim.fs.joinpath(root, 'scripts', 'majiang')
  if vim.fn.filereadable(majiang_cli) == 1 then
    pcall(function()
      vim.system({ 'node', majiang_cli, 'server', 'web', 'start' }, { cwd = root }):wait(4000)
    end)
  end
end

local function open_browser_for_bug(id)
  local web_base = (runtime.web_base or 'http://localhost:7567'):gsub('/+$', '')
  local url = string.format('%s/?bugId=%d', web_base, tonumber(id))
  if runtime.open_url_fn then
    runtime.open_url_fn(url)
    return url
  end
  ensure_local_web_7567_up()
  local opener = vim.fn.has('macunix') == 1 and 'open' or 'xdg-open'
  vim.system({ opener, url }, { detach = true })
  vim.notify('已在浏览器打开：' .. url, vim.log.levels.INFO)
  return url
end

local function open_game_scene_for_bug(id)
  local web_base = (runtime.web_base or 'http://localhost:7567'):gsub('/+$', '')
  local url = string.format('%s/?bugId=%d&jumpScene=1', web_base, tonumber(id))
  if runtime.open_url_fn then
    runtime.open_url_fn(url)
    return url
  end
  ensure_local_web_7567_up()
  local opener = vim.fn.has('macunix') == 1 and 'open' or 'xdg-open'
  vim.system({ opener, url }, { detach = true })
  vim.notify('已在浏览器打开查看游戏中表现（跳转对应页面）：' .. url, vim.log.levels.INFO)
  return url
end

local function open_in_game_bug_center()
  local web_base = (runtime.web_base or 'http://localhost:7567'):gsub('/+$', '')
  local url = string.format('%s/?bugCenter=1', web_base)
  if runtime.open_url_fn then
    runtime.open_url_fn(url)
    return url
  end
  ensure_local_web_7567_up()
  local opener = vim.fn.has('macunix') == 1 and 'open' or 'xdg-open'
  vim.system({ opener, url }, { detach = true })
  vim.notify('已在浏览器打开游戏内全部 Bug 列表页：' .. url, vim.log.levels.INFO)
  return url
end

local function echo_status_msg(msg, hl)
  pcall(vim.api.nvim_echo, { { tostring(msg or ''), hl or 'ModeMsg' } }, false, {})
  pcall(vim.cmd, 'redraw')
end

-- ==========================
-- Buffer Helpers (Preserve Cursor & Drafts Seamlessly)
-- ==========================
local function find_buf_by_path(filepath)
  local norm = real_norm(filepath)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) then
      local name = vim.api.nvim_buf_get_name(b)
      if name ~= '' and real_norm(name) == norm then
        return b
      end
    end
  end
  return nil
end

local function is_buf_currently_visible(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(w) == bufnr then
      return true
    end
  end
  return false
end

local function set_buf_lines_preserving_cursor(bufnr, new_lines, make_modifiable)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  local win_views = {}
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(w) == bufnr then
      local ok, view = pcall(vim.api.nvim_win_call, w, vim.fn.winsaveview)
      if ok and type(view) == 'table' then
        win_views[w] = view
      end
    end
  end
  local prev_mod = vim.bo[bufnr].modifiable
  local prev_ro = vim.bo[bufnr].readonly
  runtime.guard_in_progress = true
  vim.bo[bufnr].readonly = false
  vim.bo[bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, new_lines)
  vim.bo[bufnr].modified = false
  if make_modifiable ~= nil then
    vim.bo[bufnr].modifiable = make_modifiable
    vim.bo[bufnr].readonly = not make_modifiable
  else
    vim.bo[bufnr].modifiable = prev_mod
    vim.bo[bufnr].readonly = prev_ro
  end
  runtime.guard_in_progress = false
  for w, view in pairs(win_views) do
    if vim.api.nvim_win_is_valid(w) then
      local v = vim.deepcopy(view)
      local max_row = math.max(1, #new_lines)
      v.lnum = math.max(1, math.min(tonumber(v.lnum) or 1, max_row))
      local max_col = math.max(0, #(new_lines[v.lnum] or '') - 1)
      v.col = math.max(0, math.min(tonumber(v.col) or 0, max_col))
      v.topline = math.max(1, math.min(tonumber(v.topline) or 1, max_row))
      pcall(vim.api.nvim_win_call, w, function()
        vim.fn.winrestview(v)
      end)
    end
  end
  M.apply_buffer_highlights(bufnr)
end

local function snapshot_detail_readonly_prefix(bufnr, lines)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  local src = lines or vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local marker_idx = nil
  for i, l in ipairs(src) do
    if l:sub(1, #REPLY_MARKER) == REPLY_MARKER then
      marker_idx = i
      break
    end
  end
  if not marker_idx then
    return
  end
  local prefix = {}
  local end_idx = math.min(#src, marker_idx + 1)
  for i = 1, end_idx do
    table.insert(prefix, src[i])
  end
  vim.b[bufnr].majiang_bug_ro_prefix = prefix
end

local function write_bug_file_and_refresh_buf(id, opts)
  opts = opts or {}
  local dir = runtime.dir
  local st = runtime.state
  local meta = st.bugs[tostring(id)]
  if not meta then
    return
  end
  local fp = bug_file_path(dir, id)
  local existing_buf = find_buf_by_path(fp)
  local draft = opts.draft
  if draft == nil then
    if existing_buf and vim.api.nvim_buf_is_valid(existing_buf) then
      local cur_lines = vim.api.nvim_buf_get_lines(existing_buf, 0, -1, false)
      local _, _, extracted = M.extract_reply_draft_from_lines(cur_lines)
      draft = extracted
    else
      local raw = read_file(fp)
      if raw then
        local _, _, extracted = M.extract_reply_draft_from_lines(vim.split(raw:gsub('\r\n', '\n'), '\n', { plain = true }))
        draft = extracted
      end
    end
  end
  local lines = M.render_bug_file_lines(meta, meta.messages, draft, opts.fail_reason)
  write_file(fp, table.concat(lines, '\n') .. '\n')
  if existing_buf and vim.api.nvim_buf_is_valid(existing_buf) then
    set_buf_lines_preserving_cursor(existing_buf, lines, true)
    snapshot_detail_readonly_prefix(existing_buf, lines)
  end
end

function M.rebuild_index_from_files(display_sort_key)
  local dir = runtime.dir
  local st = runtime.state
  if not dir or not st then
    return
  end
  local lines = M.render_index_lines(dir, st, display_sort_key or runtime.pending_sort_key or st.sort_by)
  local idx_fp = index_path(dir)
  write_file(idx_fp, table.concat(lines, '\n') .. '\n')
  local idx_buf = find_buf_by_path(idx_fp)
  if idx_buf and vim.api.nvim_buf_is_valid(idx_buf) then
    set_buf_lines_preserving_cursor(idx_buf, lines, false)
  end
end

-- ==========================
-- Incremental Sync Logic
-- ==========================
local function build_known_cursors(st)
  local known = {}
  for _, meta in pairs(st.bugs or {}) do
    local id = tonumber(meta.id)
    if id and id > 0 then
      table.insert(known, {
        id = id,
        revision = tonumber(meta.revision) or 0,
        lastMessageId = tonumber(meta.last_message_id) or 0,
      })
    end
  end
  return known
end

local function find_bug_bufs(id, fp)
  local num_id = tonumber(id)
  local out = {}
  local seen = {}
  local by_path = fp and find_buf_by_path(fp) or nil
  if by_path and vim.api.nvim_buf_is_valid(by_path) then
    seen[by_path] = true
    table.insert(out, by_path)
  end
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and not seen[b] then
      if num_id and tonumber(vim.b[b].majiang_bug_id) == num_id then
        seen[b] = true
        table.insert(out, b)
      end
    end
  end
  return out
end

local function delete_local_bug(id, opts)
  opts = opts or {}
  local num_id = tonumber(id)
  if not num_id then
    return false
  end
  local dir = runtime.dir
  local st = runtime.state
  local fp = dir and bug_file_path(dir, num_id) or nil
  -- Find all loaded buffers for this bug BEFORE removing the file from disk (avoids realpath nil on macOS)
  local bufs = find_bug_bufs(num_id, fp)

  local existed_in_state = (st and st.bugs and st.bugs[tostring(num_id)] ~= nil) or false
  if st and st.bugs then
    st.bugs[tostring(num_id)] = nil
  end
  if runtime.fix_selected_ids then
    runtime.fix_selected_ids[num_id] = nil
  end

  local existed_on_disk = fp ~= nil and (vim.fn.filereadable(fp) == 1)
  if fp then
    pcall(os.remove, fp)
  end

  -- Persist state & rebuild index.md BEFORE switching windows back to index so the deleted bug is already gone!
  if not opts.defer_rebuild and dir and st then
    save_state(dir, st)
    M.rebuild_index_from_files()
  end

  local idx_fp = dir and index_path(dir) or nil
  local idx_buf = idx_fp and find_buf_by_path(idx_fp) or nil
  local cur_win = vim.api.nvim_get_current_win()
  for _, b in ipairs(bufs) do
    if vim.api.nvim_buf_is_valid(b) then
      -- Clear modified flag so returning to index never fails with E37
      pcall(function()
        vim.bo[b].modified = false
      end)
      local wins_showing = {}
      for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_buf(w) == b then
          table.insert(wins_showing, w)
        end
      end
      for _, w in ipairs(wins_showing) do
        if w == cur_win then
          idx_buf = M.open_index_buffer()
        else
          if not (idx_buf and vim.api.nvim_buf_is_valid(idx_buf)) and idx_fp then
            vim.api.nvim_win_call(w, function()
              idx_buf = M.open_index_buffer()
            end)
          elseif idx_buf and vim.api.nvim_buf_is_valid(idx_buf) then
            pcall(vim.api.nvim_win_set_buf, w, idx_buf)
          end
        end
      end
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
  return existed_in_state or existed_on_disk or (#bufs > 0)
end

function M.sync_incremental(opts, cb)
  opts = opts or {}
  local now_ms = uv.now()
  local stale_flight = runtime.sync_in_flight and ((now_ms - (runtime.sync_started_at or 0)) > 20000)
  if runtime.sync_in_flight and not opts.force and not stale_flight then
    if cb then
      cb({ ok = true, skipped = true })
    end
    return
  end
  local dir = runtime.dir
  local st = runtime.state
  if not dir or not st then
    if cb then
      cb({ ok = false, err = 'not_initialized' })
    end
    return
  end

  runtime.sync_seq = (runtime.sync_seq or 0) + 1
  local my_seq = runtime.sync_seq
  runtime.sync_in_flight = true
  runtime.sync_started_at = now_ms

  local page_limit = math.max(1, tonumber(opts.page_limit) or DEFAULT_PAGE_LIMIT)
  local known = opts.full and {} or build_known_cursors(st)
  local changed = false
  local deleted_seen = {}
  local deleted_count = 0
  local active_changed_ids = {}
  local summary_by_id = {}
  local server_page_ids = {}
  local all_pages_have_page_ids = true
  local total_count = 0
  local total_pages = 1
  local fetched_pages = 0

  local function finish_sync(res_obj)
    if my_seq ~= runtime.sync_seq then
      return
    end
    runtime.sync_in_flight = false
    if cb then
      cb(res_obj)
    end
  end

  if not opts.silent then
    echo_status_msg('[majiang bug] 正在拉取 Bug 列表：第 1/? 页...')
  end

  local function finalize_pages()
    if my_seq ~= runtime.sync_seq then
      return
    end

    -- Also if non-incremental full pull (known was empty), OR if every page reported authoritative pageIds,
    -- purge any local bug not present on the server so deleted tickets never linger locally!
    if #known == 0 then
      local present = {}
      for _, id in ipairs(active_changed_ids) do
        present[tostring(id)] = true
      end
      for k, _ in pairs(vim.deepcopy(st.bugs)) do
        if not present[k] then
          if delete_local_bug(tonumber(k), { defer_rebuild = true }) then
            deleted_count = deleted_count + 1
            changed = true
          end
        end
      end
    elseif all_pages_have_page_ids and fetched_pages >= total_pages then
      local live = {}
      for pid, _ in pairs(server_page_ids) do
        live[tostring(pid)] = true
      end
      for _, id in ipairs(active_changed_ids) do
        live[tostring(id)] = true
      end
      for k, _ in pairs(vim.deepcopy(st.bugs)) do
        if not live[k] then
          if delete_local_bug(tonumber(k), { defer_rebuild = true }) then
            if not deleted_seen[tonumber(k)] then
              deleted_seen[tonumber(k)] = true
              deleted_count = deleted_count + 1
            end
            changed = true
          end
        end
      end
    end

    local local_total = 0
    for _ in pairs(st.bugs) do
      local_total = local_total + 1
    end
    local display_total = total_count > 0 and total_count or local_total
    runtime.last_page_count = math.max(1, total_pages)
    runtime.last_total_count = display_total

    if #active_changed_ids == 0 then
      if changed or opts.force_render then
        save_state(dir, st)
        M.rebuild_index_from_files()
      end
      if not opts.silent then
        if deleted_count > 0 then
          echo_status_msg(
            string.format('[majiang bug] ✅ 刷新完成：共 %d 页（%d 条），更新 0 条，删除 %d 条', total_pages, display_total, deleted_count),
            'MoreMsg'
          )
        else
          echo_status_msg(
            string.format('[majiang bug] ✅ 刷新完成：共 %d 页（%d 条），已是最新', total_pages, display_total),
            'MoreMsg'
          )
        end
      end
      finish_sync({
        ok = true,
        updated = 0,
        deleted = deleted_count,
        pages = total_pages,
        fetched_pages = fetched_pages,
        total = display_total,
        empty = true,
      })
      return
    end

    -- Fetch full messages in batch (chunks of 40)
    local detail_by_id = {}
    local total_chunks = math.max(1, math.ceil(#active_changed_ids / 40))
    local function fetch_chunk(start_i, chunk_idx)
      if my_seq ~= runtime.sync_seq then
        return
      end
      if start_i > #active_changed_ids then
        -- Apply updates to state & write each changed bug_<id>.md
        for _, id in ipairs(active_changed_ids) do
          local sum = summary_by_id[id]
          local det = detail_by_id[id]
          local bug_obj = (det and det.bug) or sum
          local msgs = (det and type(det.messages) == 'table') and det.messages or {}
          local prev = st.bugs[tostring(id)]
          local prev_msg_cnt = prev and (tonumber(prev.message_count) or #(prev.messages or {})) or nil
          local new_msg_cnt = math.max(#msgs, tonumber(bug_obj.messageCount) or 0)

          local new_reply_count = prev and (tonumber(prev.new_reply_count) or 0) or 0
          local sub_buf = find_buf_by_path(bug_file_path(dir, id))
          local is_open_active = sub_buf and (vim.api.nvim_get_current_buf() == sub_buf)

          if prev_msg_cnt == nil then
            new_reply_count = math.max(0, tonumber(bug_obj.unreadForAdmin) or 0)
          elseif new_msg_cnt > prev_msg_cnt then
            if is_open_active then
              new_reply_count = 0
            else
              new_reply_count = new_reply_count + (new_msg_cnt - prev_msg_cnt)
            end
          end

          local dirty_status = prev and prev.dirty_status or nil
          if dirty_status == bug_obj.status then
            dirty_status = nil
          end

          st.bugs[tostring(id)] = {
            id = id,
            revision = tonumber(bug_obj.revision) or 0,
            last_message_id = tonumber(bug_obj.lastMessageId) or (msgs[#msgs] and tonumber(msgs[#msgs].id) or 0),
            message_count = new_msg_cnt,
            new_reply_count = new_reply_count,
            title = tostring(bug_obj.title or ''),
            description = tostring(bug_obj.description or ''),
            severity = tostring(bug_obj.severity or 'unfriendly_ux'),
            server_status = tostring(bug_obj.status or 'open'),
            game_mode = tostring(bug_obj.gameMode or ''),
            stage = tonumber(bug_obj.stage) or 0,
            submit_page = tostring(bug_obj.submitPage or ''),
            submit_page_label = tostring(bug_obj.submitPageLabel or ''),
            device_info = type(bug_obj.deviceInfo) == 'table' and bug_obj.deviceInfo or nil,
            has_replay = bug_obj.hasReplay == true,
            replay_kind = tostring(bug_obj.replayKind or ''),
            player_id = tonumber(bug_obj.playerId) or 0,
            player_openid = tostring(bug_obj.playerOpenId or ''),
            player_nickname = tostring(bug_obj.playerNickname or ''),
            player_share_code = tostring(bug_obj.playerShareCode or ''),
            dirty_status = dirty_status,
            has_uncommitted_draft = prev and prev.has_uncommitted_draft or false,
            player_deleted = false,
            updated_at = tonumber(bug_obj.updatedAt) or 0,
            created_at = tonumber(bug_obj.createdAt) or 0,
            messages = msgs,
            submit_error = prev and prev.submit_error or nil,
          }
          write_bug_file_and_refresh_buf(id)
        end

        save_state(dir, st)
        M.rebuild_index_from_files()
        local final_local = 0
        for _ in pairs(st.bugs) do
          final_local = final_local + 1
        end
        local final_total = total_count > 0 and total_count or final_local
        runtime.last_total_count = final_total
        if not opts.silent then
          echo_status_msg(
            string.format(
              '[majiang bug] ✅ 刷新完成：共 %d 页（%d 条），更新 %d 条，删除 %d 条',
              total_pages,
              final_total,
              #active_changed_ids,
              deleted_count
            ),
            'MoreMsg'
          )
        end
        finish_sync({
          ok = true,
          updated = #active_changed_ids,
          deleted = deleted_count,
          pages = total_pages,
          fetched_pages = fetched_pages,
          total = final_total,
        })
        return
      end

      if not opts.silent and total_chunks > 1 then
        echo_status_msg(
          string.format('[majiang bug] 正在拉取工单详情：第 %d/%d 批（共 %d 条变更）...', chunk_idx, total_chunks, #active_changed_ids)
        )
      end

      local chunk = {}
      for j = start_i, math.min(start_i + 39, #active_changed_ids) do
        table.insert(chunk, active_changed_ids[j])
      end
      http_request_async('POST', '/api/bugs/batch-detail', {
        scope = 'admin',
        ids = chunk,
      }, function(dres)
        if my_seq ~= runtime.sync_seq then
          return
        end
        if dres.ok and type(dres.data) == 'table' and type(dres.data.items) == 'table' then
          for _, item in ipairs(dres.data.items) do
            local bid = item and item.bug and tonumber(item.bug.id)
            if bid then
              detail_by_id[bid] = item
            end
          end
        end
        fetch_chunk(start_i + 40, chunk_idx + 1)
      end)
    end

    fetch_chunk(1, 1)
  end

  local function fetch_page(page_idx, offset)
    if my_seq ~= runtime.sync_seq then
      return
    end
    local url = string.format('/api/bugs/list?scope=admin&status=all&offset=%d&limit=%d', offset, page_limit)
    http_request_async('POST', url, {
      scope = 'admin',
      status = 'all',
      offset = offset,
      limit = page_limit,
      known = known,
    }, function(res)
      if my_seq ~= runtime.sync_seq then
        return
      end
      if not res.ok or type(res.data) ~= 'table' or not res.data.ok then
        local reason = format_http_error(res)
        if not opts.silent then
          echo_status_msg(string.format('[majiang bug] ❌ 拉取第 %d 页失败：%s', page_idx, reason), 'ErrorMsg')
        end
        finish_sync({ ok = false, err = reason, pages = fetched_pages })
        return
      end

      local data = res.data
      fetched_pages = fetched_pages + 1
      local rev = tonumber(data.rev) or st.rev
      if rev > st.rev then
        st.rev = rev
      end

      local eff_limit = math.max(1, tonumber(data.limit) or page_limit)
      if data.totalCount ~= nil then
        total_count = math.max(total_count, tonumber(data.totalCount) or 0)
        total_pages = math.max(1, math.ceil(total_count / eff_limit))
      end

      if type(data.pageIds) == 'table' then
        for _, pid in ipairs(data.pageIds) do
          local pnum = tonumber(pid)
          if pnum and pnum > 0 then
            server_page_ids[pnum] = true
          end
        end
      else
        all_pages_have_page_ids = false
      end

      local deleted_ids = type(data.deletedIds) == 'table' and data.deletedIds or {}
      for _, did in ipairs(deleted_ids) do
        local dnum = tonumber(did)
        if dnum and not deleted_seen[dnum] then
          deleted_seen[dnum] = true
          if delete_local_bug(dnum, { defer_rebuild = true }) then
            deleted_count = deleted_count + 1
            changed = true
          end
        end
      end

      local returned_bugs = type(data.bugs) == 'table' and data.bugs or {}
      for _, b in ipairs(returned_bugs) do
        local id = tonumber(b.id)
        if id and id > 0 then
          if b.playerDeleted or tostring(b.status or '') == 'deleted' then
            server_page_ids[id] = nil
            if delete_local_bug(id, { defer_rebuild = true }) then
              if not deleted_seen[id] then
                deleted_seen[id] = true
                deleted_count = deleted_count + 1
              end
              changed = true
            end
          elseif not summary_by_id[id] then
            summary_by_id[id] = b
            table.insert(active_changed_ids, id)
          end
        end
      end

      if not opts.silent then
        echo_status_msg(
          string.format('[majiang bug] 正在拉取 Bug 列表：第 %d/%d 页（共 %d 条）...', page_idx, total_pages, total_count > 0 and total_count or #active_changed_ids)
        )
      end

      local next_offset = offset + eff_limit
      local has_more_pages = (data.totalCount ~= nil) and (page_idx < total_pages) and (next_offset < total_count)
      if has_more_pages and page_idx < 50 then
        fetch_page(page_idx + 1, next_offset)
      else
        finalize_pages()
      end
    end)
  end

  fetch_page(1, 0)
end

function M.refresh_single_bug(id, cb)
  local dir = runtime.dir
  local st = runtime.state
  if not dir or not st then
    return
  end
  http_request_async('GET', string.format('/api/bugs/detail?id=%d&scope=admin', tonumber(id)), nil, function(res)
    if not res.ok or type(res.data) ~= 'table' or not res.data.ok or not res.data.bug then
      local reason = format_http_error(res)
      if res.status == 404 then
        delete_local_bug(id)
        echo_status_msg(string.format('[majiang bug] 工单 #%d 已被删除，已从本地移除并返回列表', id), 'WarningMsg')
      else
        vim.notify('[majiang bug] 刷新工单 #' .. tostring(id) .. ' 失败：' .. reason, vim.log.levels.ERROR)
      end
      if cb then
        cb({ ok = res.status == 404, deleted = res.status == 404, err = reason })
      end
      return
    end
    local b = res.data.bug
    if b.playerDeleted or tostring(b.status or '') == 'deleted' then
      delete_local_bug(id)
      echo_status_msg(string.format('[majiang bug] 工单 #%d 已被删除，已从本地移除并返回列表', id), 'WarningMsg')
      if cb then
        cb({ ok = true, deleted = true })
      end
      return
    end
    local msgs = type(res.data.messages) == 'table' and res.data.messages or {}
    local prev = st.bugs[tostring(id)]
    local dirty_status = prev and prev.dirty_status or nil
    if dirty_status == b.status then
      dirty_status = nil
    end
    st.bugs[tostring(id)] = {
      id = id,
      revision = tonumber(b.revision) or 0,
      last_message_id = msgs[#msgs] and tonumber(msgs[#msgs].id) or (tonumber(b.lastMessageId) or 0),
      message_count = #msgs,
      new_reply_count = 0, -- viewing/refreshing current bug clears its unread badge
      title = tostring(b.title or ''),
      description = tostring(b.description or ''),
      severity = tostring(b.severity or 'unfriendly_ux'),
      server_status = tostring(b.status or 'open'),
      game_mode = tostring(b.gameMode or ''),
      stage = tonumber(b.stage) or 0,
      submit_page = tostring(b.submitPage or ''),
      submit_page_label = tostring(b.submitPageLabel or ''),
      device_info = type(b.deviceInfo) == 'table' and b.deviceInfo or nil,
      has_replay = b.hasReplay == true,
      replay_kind = tostring(b.replayKind or ''),
      player_id = tonumber(b.playerId) or 0,
      player_openid = tostring(b.playerOpenId or ''),
      player_nickname = tostring(b.playerNickname or ''),
      player_share_code = tostring(b.playerShareCode or ''),
      dirty_status = dirty_status,
      has_uncommitted_draft = prev and prev.has_uncommitted_draft or false,
      player_deleted = false,
      updated_at = tonumber(b.updatedAt) or 0,
      created_at = tonumber(b.createdAt) or 0,
      messages = msgs,
      submit_error = prev and prev.submit_error or nil,
    }
    if (tonumber(b.revision) or 0) > st.rev then
      st.rev = tonumber(b.revision) or st.rev
    end
    write_bug_file_and_refresh_buf(id)
    save_state(dir, st)
    M.rebuild_index_from_files()
    if cb then
      cb({ ok = true })
    end
  end)
end

-- ==========================
-- Polling Timers (1s for non-open pages, 10s for open list)
-- ==========================
local function any_bug_buf_open()
  if not runtime.dir then
    return false
  end
  local prefix = vim.fs.normalize(runtime.dir)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_is_loaded(b) then
      local name = vim.api.nvim_buf_get_name(b)
      if name ~= '' and vim.fs.normalize(name):sub(1, #prefix) == prefix then
        return true
      end
    end
  end
  return false
end

function M.stop_timers()
  if runtime.timer_1s then
    pcall(function()
      runtime.timer_1s:stop()
      runtime.timer_1s:close()
    end)
    runtime.timer_1s = nil
  end
  if runtime.timer_10s then
    pcall(function()
      runtime.timer_10s:stop()
      runtime.timer_10s:close()
    end)
    runtime.timer_10s = nil
  end
end

function M.start_timers()
  if runtime.timer_1s or runtime.timer_10s then
    return
  end
  -- 1s lightweight poll for non-open bug updates (only fetches delta when server rev changes!)
  runtime.timer_1s = uv.new_timer()
  runtime.timer_1s:start(1000, 1000, vim.schedule_wrap(function()
    if not any_bug_buf_open() then
      M.stop_timers()
      return
    end
    if runtime.poll_in_flight or runtime.sync_in_flight or not runtime.state then
      return
    end
    runtime.poll_in_flight = true
    local since_rev = tonumber(runtime.state.rev) or 0
    http_request_async('GET', string.format('/api/bugs/poll?sinceRev=%d&scope=admin', since_rev), nil, function(res)
      runtime.poll_in_flight = false
      if res.ok and type(res.data) == 'table' and res.data.ok and res.data.chg then
        M.sync_incremental({ silent = true })
      end
    end)
  end))

  -- 10s list pull for open pages
  runtime.timer_10s = uv.new_timer()
  runtime.timer_10s:start(10000, 10000, vim.schedule_wrap(function()
    if not any_bug_buf_open() then
      M.stop_timers()
      return
    end
    M.sync_incremental({ silent = true })
  end))
end

-- ==========================
-- Cursor Context & Actions (Index List & Sub-Bug Page)
-- ==========================
local function is_help_legend_line(line)
  local s = tostring(line or '')
  return s:match('^>%s*操作说明：') ~= nil
    or s:match('^>%s*状态说明：') ~= nil
    or s:match('^>%s*🔎%s*验证进度：') ~= nil
    or s:match('^>%s*验证操作：') ~= nil
end

local function bug_id_at_index_cursor(bufnr)
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local cur_line = lines[row] or ''
  if M.parse_sort_line(cur_line) then
    return nil, 'sort_bar', row
  end
  if is_help_legend_line(cur_line) then
    return nil, 'help', row
  end
  for r = row, 1, -1 do
    local id_str = (lines[r] or ''):match('^#(%d+)%[%d+%]')
    if id_str then
      return tonumber(id_str), 'bug', r
    end
    if M.parse_sort_line(lines[r] or '') or is_help_legend_line(lines[r] or '') then
      return nil, 'none', row
    end
  end
  return nil, 'none', row
end

local function cursor_is_on_tag(tag)
  local line = vim.api.nvim_get_current_line()
  local col = vim.api.nvim_win_get_cursor(0)[2] + 1 -- 1-based byte offset
  local s, e = line:find(tag, 1, true)
  return s ~= nil and col >= s and col <= e
end

local function toggle_bug_status_local(id)
  local st = runtime.state
  local meta = st and st.bugs[tostring(id)]
  if not meta then
    return nil
  end
  local cur_key = M.effective_status_key(meta)
  local next_key = M.next_status_key(cur_key)
  if next_key == meta.server_status then
    meta.dirty_status = nil
  else
    meta.dirty_status = next_key
  end
  save_state(runtime.dir, st)
  write_bug_file_and_refresh_buf(id)
  M.rebuild_index_from_files()
  return next_key
end

local function commit_status_for_bug(id, cb)
  local st = runtime.state
  local meta = st and st.bugs[tostring(id)]
  if not meta then
    return
  end
  if not meta.dirty_status or meta.dirty_status == meta.server_status then
    vim.notify(string.format('[majiang bug] #%d 状态未修改', id), vim.log.levels.INFO)
    if cb then
      cb({ ok = true, unchanged = true })
    end
    return
  end
  local target_action = meta.dirty_status
  http_request_async('POST', '/api/bugs/status', {
    bugId = id,
    scope = 'admin',
    action = target_action,
  }, function(res)
    if not res.ok or type(res.data) ~= 'table' or not res.data.ok then
      -- 404 means already deleted on server: purge locally and remove from list!
      if res.status == 404 then
        delete_local_bug(id)
        echo_status_msg(string.format('[majiang bug] 工单 #%d 已被删除，已从本地移除', id), 'MoreMsg')
        if cb then
          cb({ ok = true, deleted = true })
        end
        return
      end
      local reason = format_http_error(res)
      meta.submit_error = reason
      write_bug_file_and_refresh_buf(id, { fail_reason = reason })
      vim.notify(string.format('[majiang bug] #%d 状态提交失败：%s', id, reason), vim.log.levels.ERROR)
      if cb then
        cb({ ok = false, err = reason })
      end
      return
    end
    if target_action == 'delete' then
      delete_local_bug(id)
      echo_status_msg(string.format('[majiang bug] 已删除工单 #%d 并从本地移除', id), 'MoreMsg')
      if cb then
        cb({ ok = true, deleted = true })
      end
      return
    end
    local new_status = (res.data.bug and res.data.bug.status) or target_action
    meta.server_status = new_status
    meta.dirty_status = nil
    meta.submit_error = nil
    if tonumber(res.data.rev) and tonumber(res.data.rev) > 0 then
      meta.revision = tonumber(res.data.rev)
      if meta.revision > st.rev then
        st.rev = meta.revision
      end
    end
    save_state(runtime.dir, st)
    write_bug_file_and_refresh_buf(id, { fail_reason = '' })
    M.rebuild_index_from_files()
    vim.notify(string.format('[majiang bug] #%d 状态已更新为 [%s]', id, M.status_to_label(new_status)), vim.log.levels.INFO)
    if cb then
      cb({ ok = true, status = new_status })
    end
  end)
end

function M.batch_update_bug_status(ids, action, cb)
  local st = runtime.state
  local dir = runtime.dir
  local clean_ids = {}
  local seen = {}
  for _, raw_id in ipairs(ids or {}) do
    local n = tonumber(raw_id)
    if n and n > 0 and not seen[n] then
      seen[n] = true
      table.insert(clean_ids, n)
    end
  end
  if #clean_ids == 0 or not action or action == '' then
    if cb then
      cb({ ok = true, updatedIds = {}, failedIds = {}, noop = true })
    end
    return
  end
  http_request_async('POST', '/api/bugs/batch-status', {
    ids = clean_ids,
    scope = 'admin',
    action = action,
  }, function(res)
    if not res.ok or type(res.data) ~= 'table' or not res.data.ok then
      local reason = format_http_error(res)
      if cb then
        cb({ ok = false, err = reason, updatedIds = {}, failedIds = clean_ids })
      end
      return
    end
    local updated_ids = type(res.data.updatedIds) == 'table' and res.data.updatedIds or clean_ids
    local failed_ids = type(res.data.failedIds) == 'table' and res.data.failedIds or {}
    local rev = tonumber(res.data.rev) or 0
    if st and dir then
      if rev > (tonumber(st.rev) or 0) then
        st.rev = rev
      end
      for _, uid in ipairs(updated_ids) do
        local n = tonumber(uid)
        if n then
          if action == 'delete' then
            delete_local_bug(n, { defer_rebuild = true })
          else
            local meta = st.bugs and st.bugs[tostring(n)]
            if meta then
              meta.server_status = action
              if meta.dirty_status == action then
                meta.dirty_status = nil
              end
              meta.submit_error = nil
              if rev > 0 then
                meta.revision = rev
              end
              write_bug_file_and_refresh_buf(n, { fail_reason = '' })
            end
          end
        end
      end
      save_state(dir, st)
      M.rebuild_index_from_files()
    end
    if cb then
      cb({ ok = true, action = action, updatedIds = updated_ids, failedIds = failed_ids, rev = rev })
    end
  end)
end

local function jump_uncommitted(bufnr, direction)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local targets = {}
  for i, line in ipairs(lines) do
    if line:match('^#%d+%[%d+%]') and line:find('[未提交]', 1, true) then
      table.insert(targets, i)
    end
  end
  if #targets == 0 then
    vim.notify('[majiang bug] 当前没有 [未提交] 的修改', vim.log.levels.INFO)
    return
  end
  local cur_row = vim.api.nvim_win_get_cursor(0)[1]
  local dest = nil
  if direction > 0 then
    for _, r in ipairs(targets) do
      if r > cur_row then
        dest = r
        break
      end
    end
    dest = dest or targets[1]
  else
    for i = #targets, 1, -1 do
      if targets[i] < cur_row then
        dest = targets[i]
        break
      end
    end
    dest = dest or targets[#targets]
  end
  vim.api.nvim_win_set_cursor(0, { dest, 0 })
end

local function jump_adjacent_bug_header(bufnr, direction)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local headers = {}
  for i, line in ipairs(lines) do
    if line:match('^#%d+%[%d+%]') then
      table.insert(headers, i)
    end
  end
  if #headers == 0 then
    echo_status_msg('[majiang bug] 当前列表暂无 Bug')
    return
  end
  local cur_row = vim.api.nvim_win_get_cursor(0)[1]
  local dest = nil
  if direction > 0 then
    for _, r in ipairs(headers) do
      if r > cur_row then
        dest = r
        break
      end
    end
    if not dest then
      echo_status_msg('[majiang bug] 已到达最后一个 Bug')
      return
    end
  else
    for i = #headers, 1, -1 do
      if headers[i] < cur_row then
        dest = headers[i]
        break
      end
    end
    if not dest then
      echo_status_msg('[majiang bug] 已到达第一个 Bug')
      return
    end
  end
  vim.api.nvim_win_set_cursor(0, { dest, 0 })
end

function M.submit_sub_bug_reply_and_status(bufnr, id, cb)
  if vim.fn.mode():sub(1, 1) == 'i' then
    vim.cmd('stopinsert')
  end
  local st = runtime.state
  local meta = st and st.bugs[tostring(id)]
  if not meta then
    return
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local _, _, raw_draft = M.extract_reply_draft_from_lines(lines)
  local trimmed_reply = vim.trim(raw_draft or '')
  local has_reply = trimmed_reply ~= ''
  local has_status_change = (meta.dirty_status ~= nil and meta.dirty_status ~= meta.server_status)

  if not has_reply and not has_status_change then
    vim.notify('[majiang bug] 无待提交的回复或状态变更', vim.log.levels.INFO)
    if cb then
      cb({ ok = true, noop = true })
    end
    return
  end

  local function finish_fail(reason)
    meta.submit_error = reason
    save_state(runtime.dir, st)
    write_bug_file_and_refresh_buf(id, { draft = raw_draft, fail_reason = reason })
    vim.notify(string.format('[majiang bug] #%d 提交失败：%s', id, reason), vim.log.levels.ERROR)
    if cb then
      cb({ ok = false, err = reason })
    end
  end

  local function step_status()
    if not has_status_change then
      meta.submit_error = nil
      meta.new_reply_count = 0
      meta.has_uncommitted_draft = false
      save_state(runtime.dir, st)
      write_bug_file_and_refresh_buf(id, { draft = '', fail_reason = '' })
      M.refresh_single_bug(id, function()
        if cb then
          cb({ ok = true })
        end
      end)
      return
    end
    local target_action = meta.dirty_status
    http_request_async('POST', '/api/bugs/status', {
      bugId = id,
      scope = 'admin',
      action = target_action,
    }, function(sres)
      if not sres.ok or type(sres.data) ~= 'table' or not sres.data.ok then
        -- 404 means ticket already deleted on server -> purge locally and return straight to list!
        if sres.status == 404 then
          delete_local_bug(id)
          echo_status_msg(string.format('[majiang bug] 工单 #%d 已被删除，已清理本地文件并返回列表', id), 'MoreMsg')
          if cb then
            cb({ ok = true, deleted = true })
          end
          return
        end
        finish_fail(format_http_error(sres))
        return
      end
      if target_action == 'delete' then
        delete_local_bug(id)
        echo_status_msg(string.format('[majiang bug] 已删除工单 #%d 并返回列表', id), 'MoreMsg')
        if cb then
          cb({ ok = true, deleted = true })
        end
        return
      end
      meta.server_status = (sres.data.bug and sres.data.bug.status) or target_action
      meta.dirty_status = nil
      meta.has_uncommitted_draft = false
      meta.submit_error = nil
      meta.new_reply_count = 0
      save_state(runtime.dir, st)
      write_bug_file_and_refresh_buf(id, { draft = '', fail_reason = '' })
      M.refresh_single_bug(id, function()
        vim.notify(string.format('[majiang bug] #%d 提交成功', id), vim.log.levels.INFO)
        if cb then
          cb({ ok = true })
        end
      end)
    end)
  end

  -- When deleting a bug, skip posting any draft reply and delete immediately
  if has_reply and meta.dirty_status ~= 'delete' then
    local send_to_player = trimmed_reply:sub(1, 1) == '@'
    local audience = send_to_player and 'user' or 'ai'
    local content = trimmed_reply
    if send_to_player then
      local stripped = vim.trim(trimmed_reply:sub(2))
      if stripped ~= '' then
        content = stripped
      end
    end
    http_request_async('POST', '/api/bugs/message', {
      bugId = id,
      scope = 'admin',
      audience = audience,
      content = content,
      senderName = '像僵尸一样工作组',
    }, function(mres)
      if not mres.ok or type(mres.data) ~= 'table' or not mres.data.ok then
        if mres.status == 404 then
          delete_local_bug(id)
          echo_status_msg(string.format('[majiang bug] 工单 #%d 已被删除，已清理本地文件并返回列表', id), 'MoreMsg')
          if cb then
            cb({ ok = true, deleted = true })
          end
          return
        end
        finish_fail(format_http_error(mres))
        return
      end
      vim.notify(
        string.format('[majiang bug] #%d 已发送回复（%s）', id, send_to_player and '同步玩家' or '仅内部/AI'),
        vim.log.levels.INFO
      )
      raw_draft = ''
      step_status()
    end)
  else
    step_status()
  end
end

-- ==========================
-- Buffer Attachment & Keymaps
-- ==========================
local function attach_index_buffer(bufnr)
  vim.bo[bufnr].filetype = 'markdown'
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].readonly = true
  vim.bo[bufnr].swapfile = false
  vim.b[bufnr].majiang_bug_kind = 'index'

  if runtime.fix_mode then
    pcall(function()
      vim.wo.signcolumn = 'no'
    end)
  end

  local map = function(mode, lhs, rhs, desc)
    vim.keymap.set(mode, lhs, rhs, { buffer = bufnr, noremap = true, silent = true, desc = desc })
  end

  -- Strictly forbid manual editing & entering Insert mode on the list buffer (both pull & fix)!
  local blocked_normal = { 'i', 'I', 'a', 'A', 'o', 'O', 'c', 'C', 'cc', 's', 'S', 'r', 'R', 'x', 'X', 'd', 'D', 'dd', 'p', 'P', 'u', 'gI', 'gi', '<Insert>' }
  for _, k in ipairs(blocked_normal) do
    map('n', k, '<Nop>', 'Majiang Bug: 列表页禁止手工编辑与进入插入模式')
  end
  for _, k in ipairs({ 'i', 'I', 'a', 'A', 'c', 's', 'd', 'x', 'r', 'p', 'P' }) do
    map('x', k, '<Nop>', 'Majiang Bug: 列表页禁止手工编辑')
  end
  local idx_aug = vim.api.nvim_create_augroup('MajiangBugIndexNoInsert_' .. tostring(bufnr), { clear = true })
  vim.api.nvim_create_autocmd('InsertEnter', {
    group = idx_aug,
    buffer = bufnr,
    callback = function()
      vim.schedule(function()
        if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_get_current_buf() == bufnr then
          vim.cmd('stopinsert')
        end
      end)
    end,
  })

  if runtime.fix_mode then
    local function toggle_fix_checkbox()
      local id, kind = bug_id_at_index_cursor(bufnr)
      if kind ~= 'bug' or not id then
        return
      end
      if runtime.fix_selected_ids[id] then
        runtime.fix_selected_ids[id] = nil
      else
        runtime.fix_selected_ids[id] = true
      end
      M.rebuild_index_from_files()
    end
    map('n', '-', toggle_fix_checkbox, 'Majiang Bug Fix: 切换当前 Bug 左侧复选框选中状态')
    map('n', '=', toggle_fix_checkbox, 'Majiang Bug Fix: 切换当前 Bug 左侧复选框选中状态')
  end

  map('n', '<Tab>', function()
    local id, kind = bug_id_at_index_cursor(bufnr)
    if kind == 'sort_bar' then
      local cur_sort = runtime.pending_sort_key or runtime.state.sort_by or 'updated'
      runtime.pending_sort_key = M.next_sort_key(cur_sort)
      local new_sort_line = M.format_sort_line(runtime.pending_sort_key)
      local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      if #lines >= 1 then
        lines[1] = new_sort_line
        lines[#lines] = new_sort_line
        set_buf_lines_preserving_cursor(bufnr, lines, false)
      end
      return
    end
    if id then
      toggle_bug_status_local(id)
    end
  end, 'Majiang Bug: 切换排序方式或切换工单状态')

  local function trigger_index_action()
    local id, kind = bug_id_at_index_cursor(bufnr)
    if kind == 'sort_bar' then
      if runtime.verify_ctx then
        if cursor_is_on_tag(VERIFY_CONTINUE_TAG) then
          local ctx = runtime.verify_ctx
          runtime.verify_ctx = nil
          if ctx and ctx.on_continue then
            ctx.on_continue()
          end
          return
        end
        if cursor_is_on_tag(VERIFY_REFINE_TAG) then
          local ctx = runtime.verify_ctx
          runtime.verify_ctx = nil
          if ctx and ctx.on_refine then
            ctx.on_refine()
          end
          return
        end
        if cursor_is_on_tag(VERIFY_INGAME_LIST_TAG) then
          open_in_game_bug_center()
          return
        end
      elseif runtime.fix_mode and cursor_is_on_tag(AI_ANALYZE_TAG) then
        local fixer = require('user.majiang_bug_fix')
        fixer.start_ai_analysis_flow(M, M.get_selected_fix_bug_ids(), { repo_root = runtime.repo_root })
        return
      end
      local target_sort = runtime.pending_sort_key or M.parse_sort_line(vim.api.nvim_get_current_line()) or 'updated'
      runtime.state.sort_by = target_sort
      runtime.pending_sort_key = nil
      save_state(runtime.dir, runtime.state)
      M.rebuild_index_from_files(target_sort)
      vim.notify('[majiang bug] 已应用：' .. M.format_sort_line(target_sort), vim.log.levels.INFO)
      return
    end
    if kind ~= 'bug' or not id then
      return
    end
    if cursor_is_on_tag(JUMP_GAME_SCENE_TAG) then
      open_game_scene_for_bug(id)
      return
    end
    if cursor_is_on_tag(OPEN_BROWSER_TAG) then
      open_browser_for_bug(id)
      return
    end
    M.open_bug_buffer(id)
  end

  map('n', '<CR>', trigger_index_action, 'Majiang Bug: 触发按钮 / 打开详情（回车）')
  map('n', '<C-]>', trigger_index_action, 'Majiang Bug: 启动AI修bug / 应用排序 / 浏览器打开 / 查看游戏中表现 / 打开子页面')

  if runtime.verify_ctx then
    map('n', 'y', function()
      if not runtime.verify_ctx then
        return
      end
      local ctx = runtime.verify_ctx
      runtime.verify_ctx = nil
      if ctx.on_continue then
        ctx.on_continue()
      end
    end, 'Majiang Bug Fix Verify: 验证通过并继续下一 PLAN（全部完成后自动退出）')
    map('n', 'n', function()
      if not runtime.verify_ctx then
        return
      end
      local ctx = runtime.verify_ctx
      runtime.verify_ctx = nil
      if ctx.on_refine then
        ctx.on_refine()
      end
    end, 'Majiang Bug Fix Verify: 补充修改意见继续改进当前 PLAN')
  end

  local function commit_current()
    local id = bug_id_at_index_cursor(bufnr)
    if id then
      commit_status_for_bug(id)
    end
  end
  map({ 'n', 'i' }, '<C-CR>', commit_current, 'Majiang Bug: 提交当前工单状态变更')
  map({ 'n', 'i' }, '<leader><CR>', commit_current, 'Majiang Bug: 提交当前工单状态变更（备用键）')

  map('n', ']c', function()
    jump_uncommitted(bufnr, 1)
  end, 'Majiang Bug: 跳转到下一个未提交变更')
  map('n', '[c', function()
    jump_uncommitted(bufnr, -1)
  end, 'Majiang Bug: 跳转到上一个未提交变更')

  map({ 'n', 'v' }, '<M-n>', function()
    jump_adjacent_bug_header(bufnr, 1)
  end, 'Majiang Bug: 向下跳转到下一个 Bug 标题')
  map({ 'n', 'v' }, '<M-p>', function()
    jump_adjacent_bug_header(bufnr, -1)
  end, 'Majiang Bug: 向上跳转到上一个 Bug 标题')
  -- macOS Option+p fallback when terminal sends π instead of <M-p>
  map('n', 'π', function()
    jump_adjacent_bug_header(bufnr, -1)
  end, 'Majiang Bug: 向上跳转到上一个 Bug 标题（macOS 兼容）')

  map('n', '<C-r>', function()
    M.sync_incremental({ force = true, force_render = true })
  end, 'Majiang Bug: 立即分页刷新列表（展示页数进度）')

  M.apply_buffer_highlights(bufnr)
end

local function attach_sub_bug_buffer(bufnr, id)
  vim.bo[bufnr].filetype = 'markdown'
  vim.bo[bufnr].modifiable = true
  vim.bo[bufnr].swapfile = false
  vim.b[bufnr].majiang_bug_kind = 'detail'
  vim.b[bufnr].majiang_bug_id = id

  -- Capture immutable upper prefix (`#BUG_ID...` through `[状态] [在页面中查看] [查看游戏中表现]`)
  local init_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  snapshot_detail_readonly_prefix(bufnr, init_lines)

  local map = function(mode, lhs, rhs, desc)
    vim.keymap.set(mode, lhs, rhs, { buffer = bufnr, noremap = true, silent = true, desc = desc })
  end

  local function get_reply_body_start_row()
    local ro = vim.b[bufnr].majiang_bug_ro_prefix
    if type(ro) == 'table' and #ro > 0 then
      return #ro + 1
    end
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    for i, line in ipairs(lines) do
      if line:sub(1, #REPLY_MARKER) == REPLY_MARKER then
        return i + 2 -- line after `[状态] [在页面中查看] [查看游戏中表现]`
      end
    end
    return #lines
  end

  local function warn_readonly_upper()
    echo_status_msg('[majiang bug] 上方区域只读，仅底部「### 在下面填写你的回复」下方可编辑', 'WarningMsg')
  end

  -- Layer 2: Block Normal/Visual destructive edits above the reply input area, and prevent Insert Backspace crossing into protected status line
  local ro_normal_keys = {
    'x', 'X', 'd', 'D', 'dd', 'c', 'C', 'cc', 's', 'S',
    'r', 'R', 'p', 'P', 'J', 'gJ', '~', 'g~', 'gu', 'gU', '<Del>', '<BS>',
  }
  for _, k in ipairs(ro_normal_keys) do
    vim.keymap.set('n', k, function()
      local row = vim.api.nvim_win_get_cursor(0)[1]
      if row < get_reply_body_start_row() then
        warn_readonly_upper()
        return ''
      end
      return k
    end, { buffer = bufnr, expr = true, noremap = true, silent = true, desc = 'Majiang Bug: 保护详情页上方只读区域' })
  end
  vim.keymap.set('n', 'O', function()
    local row = vim.api.nvim_win_get_cursor(0)[1]
    if row <= get_reply_body_start_row() then
      warn_readonly_upper()
      return ''
    end
    return 'O'
  end, { buffer = bufnr, expr = true, noremap = true, silent = true, desc = 'Majiang Bug: 禁止在回复区首行上方插入行' })
  vim.keymap.set('n', 'o', function()
    local row = vim.api.nvim_win_get_cursor(0)[1]
    if row < get_reply_body_start_row() then
      warn_readonly_upper()
      return ''
    end
    return 'o'
  end, { buffer = bufnr, expr = true, noremap = true, silent = true, desc = 'Majiang Bug: 禁止在上方只读区打开新行' })

  local ro_visual_keys = { 'd', 'D', 'x', 'X', 'c', 'C', 's', 'S', 'p', 'P', 'r', 'R', 'J', 'gJ', '~', 'u', 'U', '<Del>', '<BS>' }
  for _, k in ipairs(ro_visual_keys) do
    vim.keymap.set('x', k, function()
      local min_row = math.min(vim.fn.line('v'), vim.fn.line('.'))
      if min_row < get_reply_body_start_row() then
        warn_readonly_upper()
        return '<Esc>'
      end
      return k
    end, { buffer = bufnr, expr = true, noremap = true, silent = true, desc = 'Majiang Bug: 保护详情页上方只读区域（可视模式）' })
  end

  for _, k in ipairs({ '<BS>', '<C-h>', '<C-w>', '<C-u>' }) do
    vim.keymap.set('i', k, function()
      local cur = vim.api.nvim_win_get_cursor(0)
      local min_row = get_reply_body_start_row()
      if cur[1] < min_row or (cur[1] == min_row and cur[2] == 0) then
        return ''
      end
      return k
    end, { buffer = bufnr, expr = true, noremap = true, silent = true, desc = 'Majiang Bug: 防止退格越界进入只读状态行' })
  end

  -- Layer 1: Protect immutable upper region (header, status, desc, history messages, marker, reply status line) against ANY mutation (including :d, u, paste)
  local aug = vim.api.nvim_create_augroup('MajiangBugGuard_' .. tostring(bufnr), { clear = true })
  vim.api.nvim_create_autocmd('InsertEnter', {
    group = aug,
    buffer = bufnr,
    callback = function()
      if runtime.guard_in_progress then
        return
      end
      local min_row = get_reply_body_start_row()
      local cur = vim.api.nvim_win_get_cursor(0)
      if cur[1] < min_row then
        local total = vim.api.nvim_buf_line_count(bufnr)
        if total < min_row then
          runtime.guard_in_progress = true
          vim.api.nvim_buf_set_lines(bufnr, total, total, false, { '' })
          runtime.guard_in_progress = false
        end
        pcall(vim.api.nvim_win_set_cursor, 0, { min_row, 0 })
      end
    end,
  })
  vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI' }, {
    group = aug,
    buffer = bufnr,
    callback = function()
      if runtime.guard_in_progress then
        return
      end
      local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      local ro = vim.b[bufnr].majiang_bug_ro_prefix
      local meta = runtime.state and runtime.state.bugs[tostring(id)]
      if type(ro) == 'table' and #ro > 0 then
        -- Keep status line synced with latest meta
        if meta then
          ro[#ro] = M.format_reply_status_line(meta)
        end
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
          -- Preserve user's reply draft below marker if marker still exists
          local cur_marker_idx = nil
          for i, l in ipairs(lines) do
            if l:sub(1, #REPLY_MARKER) == REPLY_MARKER then
              cur_marker_idx = i
              break
            end
          end
          local draft_tail = {}
          if cur_marker_idx then
            for i = cur_marker_idx + 2, #lines do
              table.insert(draft_tail, lines[i])
            end
          elseif #lines > #ro then
            for i = #ro + 1, #lines do
              table.insert(draft_tail, lines[i])
            end
          end
          if #draft_tail == 0 then
            draft_tail = { '' }
          end
          local restored = {}
          for _, l in ipairs(ro) do
            table.insert(restored, l)
          end
          for _, l in ipairs(draft_tail) do
            table.insert(restored, l)
          end
          runtime.guard_in_progress = true
          vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, restored)
          runtime.guard_in_progress = false
          local cur = vim.api.nvim_win_get_cursor(0)
          if cur[1] < #ro + 1 then
            pcall(vim.api.nvim_win_set_cursor, 0, { #ro + 1, 0 })
          end
          warn_readonly_upper()
        end
      end
      M.apply_buffer_highlights(bufnr)
    end,
  })
  -- When saving a sub-bug buffer without submitting, automatically mark header with [未提交] and sync index list!
  vim.api.nvim_create_autocmd('BufWritePre', {
    group = aug,
    buffer = bufnr,
    callback = function()
      if runtime.guard_in_progress then
        return
      end
      local st = runtime.state
      local meta = st and st.bugs[tostring(id)]
      if not meta then
        return
      end
      local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      local _, _, raw_draft = M.extract_reply_draft_from_lines(lines)
      meta.has_uncommitted_draft = (vim.trim(raw_draft or '') ~= '')
      local expected_header = M.format_bug_header(meta)
      if lines[1] ~= expected_header then
        runtime.guard_in_progress = true
        vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { expected_header })
        runtime.guard_in_progress = false
      end
      local ro = vim.b[bufnr].majiang_bug_ro_prefix
      if type(ro) == 'table' and #ro > 0 then
        ro[1] = expected_header
        vim.b[bufnr].majiang_bug_ro_prefix = ro
      end
      save_state(runtime.dir, st)
      M.apply_buffer_highlights(bufnr)
    end,
  })
  vim.api.nvim_create_autocmd('BufWritePost', {
    group = aug,
    buffer = bufnr,
    callback = function()
      if runtime.guard_in_progress then
        return
      end
      M.rebuild_index_from_files()
    end,
  })

  map('n', '<Tab>', function()
    toggle_bug_status_local(id)
  end, 'Majiang Bug: 切换当前工单状态')

  local function trigger_detail_button(fallback_move)
    if cursor_is_on_tag(JUMP_GAME_SCENE_TAG) then
      open_game_scene_for_bug(id)
      return
    end
    if cursor_is_on_tag(VIEW_IN_PAGE_TAG) or cursor_is_on_tag(OPEN_BROWSER_TAG) then
      open_browser_for_bug(id)
      return
    end
    if fallback_move then
      pcall(vim.cmd, 'normal! +')
    end
  end

  map('n', '<CR>', function()
    trigger_detail_button(true)
  end, 'Majiang Bug: 触发详情页按钮（回车）')

  map('n', '<C-]>', function()
    trigger_detail_button(false)
  end, 'Majiang Bug: 在网页版游戏中打开该 Bug / 查看游戏中表现')

  local function do_submit()
    M.submit_sub_bug_reply_and_status(bufnr, id)
  end
  map({ 'n', 'i' }, '<C-CR>', do_submit, 'Majiang Bug: 立即发送回复并提交状态')
  map({ 'n', 'i' }, '<leader><CR>', do_submit, 'Majiang Bug: 立即发送回复并提交状态（备用键）')

  map('n', '-', function()
    M.open_index_buffer()
  end, 'Majiang Bug: 返回 Bug 列表页')

  map('n', '<C-r>', function()
    echo_status_msg(string.format('[majiang bug] 正在刷新工单 #%d...', id))
    M.refresh_single_bug(id, function(res)
      if res and res.ok then
        echo_status_msg(string.format('[majiang bug] ✅ 工单 #%d 刷新完成', id), 'MoreMsg')
      end
    end)
  end, 'Majiang Bug: 立即刷新当前工单')

  M.apply_buffer_highlights(bufnr)
end

-- ==========================
-- Public Entry Points
-- ==========================
function M.init_workspace(opts)
  opts = opts or {}
  runtime.dir = normalize_dir(opts.dir)
  runtime.api_base = opts.api_base or runtime.api_base
  runtime.web_base = opts.web_base or runtime.web_base or 'http://localhost:7567'
  if opts.http_fn ~= nil then
    runtime.http_fn = opts.http_fn
  end
  if opts.open_url_fn ~= nil then
    runtime.open_url_fn = opts.open_url_fn
  end
  runtime.state = load_state(runtime.dir)
  M.setup_highlights()
  return runtime
end

local function save_current_index_view()
  local cur_buf = vim.api.nvim_get_current_buf()
  if cur_buf and vim.api.nvim_buf_is_valid(cur_buf) and vim.b[cur_buf].majiang_bug_kind == 'index' then
    local ok, view = pcall(vim.fn.winsaveview)
    if ok and type(view) == 'table' then
      runtime.saved_index_view = view
      -- Also record relative offset from current bug header so if sync shifts rows we land on the exact relative line
      local lnum = tonumber(view.lnum) or 1
      local lines = vim.api.nvim_buf_get_lines(cur_buf, 0, -1, false)
      local offset = 0
      for r = lnum, 1, -1 do
        if (lines[r] or ''):match('^#%d+%[%d+%]') then
          offset = lnum - r
          break
        end
        if M.parse_sort_line(lines[r] or '') or is_help_legend_line(lines[r] or '') then
          break
        end
      end
      runtime.saved_index_bug_offset = offset
    end
  end
end

function M.save_index_view()
  save_current_index_view()
end

function M.open_index_buffer()
  local idx_fp = index_path(runtime.dir)
  if vim.fn.filereadable(idx_fp) == 0 then
    M.rebuild_index_from_files()
  end
  vim.cmd('edit ' .. vim.fn.fnameescape(idx_fp))
  local bufnr = vim.api.nvim_get_current_buf()
  attach_index_buffer(bufnr)

  -- Restore exact cursor row/col & viewport scroll from before entering the bug detail page!
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  if type(runtime.saved_index_view) == 'table' and line_count > 0 then
    local v = vim.deepcopy(runtime.saved_index_view)
    local target_lnum = math.max(1, math.min(line_count, tonumber(v.lnum) or 1))
    if runtime.last_opened_bug_id then
      local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      local id_at_saved = nil
      for r = target_lnum, 1, -1 do
        local m = (lines[r] or ''):match('^#(%d+)%[%d+%]')
        if m then
          id_at_saved = tonumber(m)
          break
        end
        if M.parse_sort_line(lines[r] or '') or is_help_legend_line(lines[r] or '') then
          break
        end
      end
      if id_at_saved ~= runtime.last_opened_bug_id then
        -- If the bug moved rows due to a sort/sync while viewing it, follow it preserving relative offset; if deleted, stay at clamped saved row!
        for r, l in ipairs(lines) do
          if tonumber(l:match('^#(%d+)%[%d+%]') or '') == runtime.last_opened_bug_id then
            local offset_from_top = math.max(0, (tonumber(v.lnum) or r) - (tonumber(v.topline) or 1))
            local bug_end = r
            for k = r + 1, #lines do
              if (lines[k] or ''):match('^#%d+%[%d+%]') or M.parse_sort_line(lines[k] or '') or is_help_legend_line(lines[k] or '') then
                break
              end
              bug_end = k
            end
            local rel = math.max(0, tonumber(runtime.saved_index_bug_offset) or 0)
            target_lnum = math.min(bug_end, r + rel)
            v.topline = math.max(1, target_lnum - offset_from_top)
            break
          end
        end
      end
    end
    v.lnum = target_lnum
    local cur_line_str = vim.api.nvim_buf_get_lines(bufnr, target_lnum - 1, target_lnum, false)[1] or ''
    v.col = math.max(0, math.min(math.max(0, #cur_line_str - 1), tonumber(v.col) or 0))
    v.topline = math.max(1, math.min(line_count, tonumber(v.topline) or 1))
    pcall(vim.fn.winrestview, v)
  end
  return bufnr
end

function M.open_bug_buffer(id)
  save_current_index_view()
  runtime.last_opened_bug_id = tonumber(id)
  local meta = runtime.state and runtime.state.bugs[tostring(id)]
  local fp = bug_file_path(runtime.dir, id)
  if meta then
    -- Opening sub-bug clears unread count and immediately reflects in file & list
    if (tonumber(meta.new_reply_count) or 0) > 0 then
      meta.new_reply_count = 0
      save_state(runtime.dir, runtime.state)
      write_bug_file_and_refresh_buf(id)
      M.rebuild_index_from_files()
    elseif vim.fn.filereadable(fp) == 0 then
      write_bug_file_and_refresh_buf(id)
    else
      local raw_existing = read_file(fp) or ''
      if not raw_existing:find(JUMP_GAME_SCENE_TAG, 1, true) then
        write_bug_file_and_refresh_buf(id)
      end
    end
  end
  vim.cmd('edit ' .. vim.fn.fnameescape(fp))
  local bufnr = vim.api.nvim_get_current_buf()
  attach_sub_bug_buffer(bufnr, id)
  -- Move cursor cleanly to reply section
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  for i, l in ipairs(lines) do
    if l:sub(1, #REPLY_MARKER) == REPLY_MARKER then
      local target_row = math.min(#lines, i + 2)
      pcall(vim.api.nvim_win_set_cursor, 0, { target_row, 0 })
      break
    end
  end
  return bufnr
end

function M.open(opts)
  opts = opts or {}
  local enable_fix = (opts.fix_mode ~= false)
  if enable_fix then
    local fixer = require('user.majiang_bug_fix')
    local ok, lock_err = fixer.acquire_lock(opts)
    if not ok then
      vim.notify('[majiang bug pull] ❌ ' .. tostring(lock_err), vim.log.levels.ERROR)
      if opts.throw_on_lock_error then
        error(tostring(lock_err))
      end
      return nil, lock_err
    end
    fixer.configure_session(opts)
  end
  runtime.fix_mode = enable_fix
  runtime.fix_selected_ids = {}
  runtime.verify_ctx = nil
  runtime.saved_index_view = nil
  runtime.saved_index_bug_offset = 0
  runtime.last_opened_bug_id = nil
  runtime.repo_root = opts.repo_root or vim.env.MAJIANG_REPO_ROOT or runtime.repo_root
  M.init_workspace(opts)
  M.rebuild_index_from_files()
  local bufnr = M.open_index_buffer()
  M.start_timers()
  M.sync_incremental({ force_render = true })
  return bufnr
end

function M.open_fix(opts)
  return M.open(vim.tbl_extend('force', opts or {}, { fix_mode = true }))
end

function M.upsert_bug_details(items)
  local dir = runtime.dir
  local st = runtime.state
  if not dir or not st or type(items) ~= 'table' then
    return
  end
  local changed = false
  for _, item in ipairs(items) do
    local b = item and item.bug
    local id = b and tonumber(b.id)
    if id and id > 0 and not b.playerDeleted and tostring(b.status or '') ~= 'deleted' then
      local msgs = type(item.messages) == 'table' and item.messages or {}
      local prev = st.bugs[tostring(id)]
      local dirty_status = prev and prev.dirty_status or nil
      if dirty_status == b.status then
        dirty_status = nil
      end
      st.bugs[tostring(id)] = {
        id = id,
        revision = tonumber(b.revision) or 0,
        last_message_id = msgs[#msgs] and tonumber(msgs[#msgs].id) or (tonumber(b.lastMessageId) or 0),
        message_count = math.max(#msgs, tonumber(b.messageCount) or 0),
        new_reply_count = prev and (tonumber(prev.new_reply_count) or 0) or math.max(0, tonumber(b.unreadForAdmin) or 0),
        title = tostring(b.title or ''),
        description = tostring(b.description or ''),
        severity = tostring(b.severity or 'unfriendly_ux'),
        server_status = tostring(b.status or 'open'),
        game_mode = tostring(b.gameMode or ''),
        stage = tonumber(b.stage) or 0,
        submit_page = tostring(b.submitPage or ''),
        submit_page_label = tostring(b.submitPageLabel or ''),
        device_info = type(b.deviceInfo) == 'table' and b.deviceInfo or nil,
        has_replay = b.hasReplay == true,
        replay_kind = tostring(b.replayKind or ''),
        player_id = tonumber(b.playerId) or 0,
        player_openid = tostring(b.playerOpenId or ''),
        player_nickname = tostring(b.playerNickname or ''),
        player_share_code = tostring(b.playerShareCode or ''),
        dirty_status = dirty_status,
        has_uncommitted_draft = prev and prev.has_uncommitted_draft or false,
        player_deleted = false,
        updated_at = tonumber(b.updatedAt) or 0,
        created_at = tonumber(b.createdAt) or 0,
        messages = msgs,
        submit_error = prev and prev.submit_error or nil,
      }
      if (tonumber(b.revision) or 0) > (tonumber(st.rev) or 0) then
        st.rev = tonumber(b.revision) or st.rev
      end
      write_bug_file_and_refresh_buf(id)
      changed = true
    end
  end
  if changed then
    save_state(dir, st)
    M.rebuild_index_from_files()
  end
end

function M.open_verify_bug_list(ctx)
  ctx = ctx or {}
  local pset = {}
  local id_tags = {}
  for _, raw_id in ipairs(ctx.plan_bug_ids or {}) do
    local n = tonumber(raw_id)
    if n and n > 0 and not pset[n] then
      pset[n] = true
      table.insert(id_tags, '#' .. tostring(n))
    end
  end
  local bug_str = #id_tags > 0 and table.concat(id_tags, ', ') or '无显式关联ID'
  runtime.verify_ctx = {
    plan_bug_ids = ctx.plan_bug_ids or {},
    plan_bug_set = pset,
    on_continue = ctx.on_continue,
    on_refine = ctx.on_refine,
    progress_line = string.format(
      '> 🔎 验证进度：提交页 %d/%d「%s」· PLAN %d/%d「%s」已修复完成（本PLAN修复：%s）',
      tonumber(ctx.page_idx) or 1,
      tonumber(ctx.total_pages) or 1,
      tostring(ctx.page_label or ctx.submit_page or '全部'),
      tonumber(ctx.plan_idx) or 1,
      tonumber(ctx.total_plans) or 1,
      tostring(ctx.plan_title or ''),
      bug_str
    ),
    help_line = '> 验证操作：在任意 Bug 行点 [查看游戏中表现]（回车）跳转对应游戏界面；按 y（或点 [验证通过·继续下一项]）继续（全部修完自动退出）；按 n（或点 [有问题·继续改进]）补充重修本 PLAN。',
  }
  runtime.saved_index_view = nil
  M.rebuild_index_from_files()
  local bufnr = M.open_index_buffer()
  -- Position cursor cleanly on the first bug belonging to the current PLAN (or row 1 if none)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local target_row = 1
  for i, l in ipairs(lines) do
    local bid = tonumber(l:match('^#(%d+)%[%d+%]') or '')
    if bid and pset[bid] then
      target_row = i
      break
    end
  end
  pcall(vim.api.nvim_win_set_cursor, 0, { target_row, 0 })
  return bufnr
end

function M.clear_verify_bug_list()
  runtime.verify_ctx = nil
end

function M.open_auto_fix(opts)
  opts = opts or {}
  local fixer = require('user.majiang_bug_fix')
  local ok, lock_err = fixer.acquire_lock(opts)
  if not ok then
    vim.notify('[majiang bug fix] ❌ ' .. tostring(lock_err), vim.log.levels.ERROR)
    if opts.throw_on_lock_error then
      error(tostring(lock_err))
    end
    return nil, lock_err
  end
  fixer.configure_session(opts)
  M.stop_timers()
  runtime.fix_mode = false
  runtime.fix_selected_ids = {}
  runtime.verify_ctx = nil
  runtime.saved_index_view = nil
  runtime.saved_index_bug_offset = 0
  runtime.last_opened_bug_id = nil
  runtime.repo_root = opts.repo_root or vim.env.MAJIANG_REPO_ROOT or runtime.repo_root
  M.init_workspace(opts)
  return fixer.start_auto_fix_by_page_flow(M, opts)
end

M._http_request_async = http_request_async

function M.sync_headless(opts)
  M.init_workspace(opts)
  local done = false
  local result = nil
  M.sync_incremental({ force_render = true, silent = true }, function(res)
    result = res
    done = true
  end)
  vim.wait(15000, function()
    return done
  end, 20)
  return result
end

function M._get_runtime()
  return runtime
end

function M.setup()
  M.setup_highlights()

  vim.api.nvim_create_user_command('MajiangBugPull', function()
    M.open({})
  end, { desc = '增量拉取并打开 Majiang Bug 批量勾选与 AI 全流程修复工作区（单实例锁）' })

  vim.api.nvim_create_user_command('MajiangBugFix', function()
    M.open({})
  end, { desc = '兼容别名：打开统一的 Majiang Bug Pull 修复工作区' })

  vim.api.nvim_create_user_command('MajiangBugRefresh', function()
    if not runtime.dir then
      M.init_workspace({})
    end
    local bufnr = vim.api.nvim_get_current_buf()
    if vim.b[bufnr].majiang_bug_kind == 'detail' and vim.b[bufnr].majiang_bug_id then
      M.refresh_single_bug(vim.b[bufnr].majiang_bug_id)
    else
      M.sync_incremental({ force_render = true })
    end
  end, { desc = '立即刷新当前 Majiang Bug 列表或子页面' })

  local aug = vim.api.nvim_create_augroup('MajiangBugAutoAttach', { clear = true })
  vim.api.nvim_create_autocmd('BufReadPost', {
    group = aug,
    pattern = { '*/majiang-bugs/index.md', '*/majiang-bugs/bugs/bug_*.md' },
    callback = function(args)
      local fp = vim.fs.normalize(args.file)
      local dir = fp:match('^(.-)/bugs/bug_%d+%.md$') or fp:match('^(.-)/index%.md$')
      if not dir then
        return
      end
      if not runtime.dir or runtime.dir ~= dir then
        M.init_workspace({ dir = dir })
      end
      local id_str = fp:match('/bugs/bug_(%d+)%.md$')
      if id_str then
        attach_sub_bug_buffer(args.buf, tonumber(id_str))
      else
        attach_index_buffer(args.buf)
      end
      M.start_timers()
    end,
  })
  vim.api.nvim_create_autocmd('VimLeavePre', {
    group = aug,
    callback = function()
      M.stop_timers()
      local ok, fixer = pcall(require, 'user.majiang_bug_fix')
      if ok and fixer and fixer.release_lock then
        fixer.release_lock()
      end
    end,
  })
end

return M
