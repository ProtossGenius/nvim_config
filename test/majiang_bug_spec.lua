-- Automated headless Neovim regression spec for `user.majiang_bug`
local mb = require('user.majiang_bug')

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(string.format('%s: expected %s, got %s', msg or 'assert_eq', vim.inspect(expected), vim.inspect(actual)))
  end
end

local function assert_true(cond, msg)
  if not cond then
    error(msg or 'assert_true failed')
  end
end

local tmpdir = vim.fn.tempname() .. '_majiang_bug_spec'
vim.fn.mkdir(tmpdir, 'p')

-- In-memory mock server supporting incremental pull (known -> empty / delta / deletedIds),
-- batch-detail, detail, message (audience user vs ai), and status (including delete & 403 error simulation)
local server_bugs = {
  [101] = {
    id = 101,
    revision = 5,
    title = '崩溃测试工单',
    description = '#标题不能破坏解析\n第二行描述',
    severity = 'crash',
    status = 'in_progress',
    playerDeleted = false,
    unreadForAdmin = 2,
    updatedAt = 2000,
    createdAt = 1000,
    messages = {
      { id = 1, senderName = '玩家A', senderRole = 'player', content = '#开头消息\n详细内容', createdAt = 1500 },
      { id = 2, senderName = '玩家A', senderRole = 'player', content = '补充一条', createdAt = 1600 },
    },
  },
  [102] = {
    id = 102,
    revision = 3,
    title = '体验建议工单',
    description = '按钮偏小',
    severity = 'unfriendly_ux',
    status = 'open',
    playerDeleted = false,
    unreadForAdmin = 0,
    updatedAt = 3000,
    createdAt = 1200,
    messages = {
      { id = 3, senderName = '玩家B', senderRole = 'player', content = '希望放大', createdAt = 2500 },
    },
  },
  [103] = {
    id = 103,
    revision = 1,
    title = '已删除工单不应拉取',
    description = 'hidden',
    severity = 'item_loss',
    status = 'closed',
    playerDeleted = true,
    unreadForAdmin = 0,
    updatedAt = 4000,
    createdAt = 1100,
    messages = {},
  },
}

local recorded_calls = {}
local opened_urls = {}
local force_next_error = nil

local function make_summary(b)
  local last_msg_id = 0
  for _, m in ipairs(b.messages or {}) do
    if m.id > last_msg_id then
      last_msg_id = m.id
    end
  end
  return {
    id = b.id,
    revision = b.revision,
    lastMessageId = last_msg_id,
    messageCount = #(b.messages or {}),
    title = b.title,
    description = b.description,
    severity = b.severity,
    status = b.status,
    playerDeleted = b.playerDeleted,
    unreadForAdmin = b.unreadForAdmin,
    updatedAt = b.updatedAt,
    createdAt = b.createdAt,
  }
end

local function mock_http(method, url_path, body, cb)
  table.insert(recorded_calls, { method = method, path = url_path, body = vim.deepcopy(body) })
  if force_next_error then
    local err = force_next_error
    force_next_error = nil
    cb(err)
    return
  end

  if url_path:match('^/api/bugs/list') then
    local known = (body and body.known) or {}
    local known_map = {}
    for _, k in ipairs(known) do
      known_map[k.id] = k
    end
    local deleted_ids = {}
    for id, _ in pairs(known_map) do
      local sb = server_bugs[id]
      if not sb or sb.playerDeleted then
        table.insert(deleted_ids, id)
      end
    end
    local out_bugs = {}
    local max_rev = 0
    for _, sb in pairs(server_bugs) do
      if sb.revision > max_rev then
        max_rev = sb.revision
      end
      local sum = make_summary(sb)
      local k = known_map[sb.id]
      if #known == 0 then
        table.insert(out_bugs, sum)
      elseif not k then
        if not sb.playerDeleted then
          table.insert(out_bugs, sum)
        end
      else
        if sb.playerDeleted then
          -- reported via deletedIds
        elseif sum.revision ~= k.revision or sum.lastMessageId ~= k.lastMessageId then
          table.insert(out_bugs, sum)
        end
      end
    end
    cb({
      ok = true,
      status = 200,
      data = {
        ok = true,
        bugs = out_bugs,
        deletedIds = deleted_ids,
        rev = max_rev,
        incremental = #known > 0,
      },
    })
    return
  end

  if url_path:match('^/api/bugs/batch%-detail') then
    local items = {}
    for _, id in ipairs((body and body.ids) or {}) do
      local sb = server_bugs[id]
      if sb then
        table.insert(items, { bug = make_summary(sb), messages = vim.deepcopy(sb.messages) })
      end
    end
    cb({ ok = true, status = 200, data = { ok = true, items = items } })
    return
  end

  if url_path:match('^/api/bugs/detail') then
    local id = tonumber(url_path:match('id=(%d+)'))
    local sb = id and server_bugs[id]
    if not sb then
      cb({ ok = false, status = 404, data = { ok = false, message = 'not found' } })
      return
    end
    cb({ ok = true, status = 200, data = { ok = true, bug = make_summary(sb), messages = vim.deepcopy(sb.messages) } })
    return
  end

  if url_path:match('^/api/bugs/message') then
    local sb = server_bugs[body.bugId]
    local next_id = 100 + #recorded_calls
    sb.revision = sb.revision + 1
    sb.updatedAt = sb.updatedAt + 100
    table.insert(sb.messages, {
      id = next_id,
      senderName = body.senderName or 'admin',
      senderRole = 'admin',
      audience = body.audience,
      content = body.content,
      createdAt = 5000,
    })
    cb({ ok = true, status = 200, data = { ok = true, rev = sb.revision } })
    return
  end

  if url_path:match('^/api/bugs/status') then
    local sb = server_bugs[body.bugId]
    if body.action == 'delete' then
      server_bugs[body.bugId] = nil
      cb({ ok = true, status = 200, data = { ok = true, deleted = true, rev = 999 } })
      return
    end
    sb.status = body.action
    sb.revision = sb.revision + 1
    cb({ ok = true, status = 200, data = { ok = true, bug = make_summary(sb), rev = sb.revision } })
    return
  end

  cb({ ok = false, status = 404, data = nil })
end

-- 1. Open workspace (plain mode with fix_mode=false to verify pure list/reply/sort invariants)
local idx_buf = mb.open({
  dir = tmpdir,
  fix_mode = false,
  skip_lock = true,
  web_base = 'http://localhost:7567',
  http_fn = mock_http,
  open_url_fn = function(url)
    table.insert(opened_urls, url)
  end,
})
mb.stop_timers()

local idx_lines = vim.api.nvim_buf_get_lines(idx_buf, 0, -1, false)
assert_eq(idx_lines[1], '# [按更新时间排序]', 'Top sort bar')
assert_eq(idx_lines[#idx_lines], '# [按更新时间排序]', 'Bottom sort bar')
local idx_text = table.concat(idx_lines, '\n')
assert_true(idx_text:find('#101%[5%] 崩溃测试工单 %[2%*新回复%]') ~= nil, 'Header format with [rev] and [2*新回复]')
assert_true(idx_text:find('%- %[处理中%] %[浏览器打开%] %[查看游戏中表现%]') ~= nil, 'Status, browser & inspect-in-game action line')
assert_true(idx_text:find('>#标题不能破坏解析', 1, true) ~= nil, 'User leading # escaped to >#')
assert_true(idx_text:find('#103%[', 1, true) == nil, 'Deleted ticket #103 excluded by default')
-- UpdatedAt sort: #102 (3000) comes before #101 (2000)
assert_true(idx_text:find('#102%[') < idx_text:find('#101%['), 'Default sort by updatedAt DESC puts #102 before #101')

-- 2. Incremental pull with NO changes returns empty list (zero extra batch-detail call!)
local calls_before = #recorded_calls
local inc_empty_res = nil
mb.sync_incremental({ silent = true }, function(r)
  inc_empty_res = r
end)
assert_true(inc_empty_res and inc_empty_res.ok and inc_empty_res.empty and inc_empty_res.updated == 0, 'Incremental pull with no changes returns empty')
assert_eq(#recorded_calls, calls_before + 1, 'No batch-detail call when nothing changed')

-- 3. Incremental pull with 1 new message on #102 updates sub-bug title `[1*新回复]` and list reads from sub-bug file
server_bugs[102].revision = 4
table.insert(server_bugs[102].messages, {
  id = 10,
  senderName = '玩家B',
  senderRole = 'player',
  content = '新追问消息',
  createdAt = 3500,
})
mb.sync_incremental({ silent = true })
local idx_after_msg = table.concat(vim.api.nvim_buf_get_lines(idx_buf, 0, -1, false), '\n')
assert_true(idx_after_msg:find('#102%[4%] 体验建议工单 %[1%*新回复%]') ~= nil, 'Incremental reply updates title with [1*新回复]')

-- 4. Top sort bar: <Tab> switches to `# [按等级排序]`, `<CR>` (and `<C-]>`) applies sort putting crash #101 before unfriendly_ux #102!
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Tab>', true, false, true), 'x', false)
assert_eq(vim.api.nvim_buf_get_lines(idx_buf, 0, 1, false)[1], '# [按等级排序]', 'Tab toggles top sort bar')
assert_eq(vim.api.nvim_buf_get_lines(idx_buf, -2, -1, false)[1], '# [按等级排序]', 'Tab syncs bottom sort bar')
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)
local sorted_text = table.concat(vim.api.nvim_buf_get_lines(idx_buf, 0, -1, false), '\n')
assert_true(sorted_text:find('#101%[') < sorted_text:find('#102%['), 'Enter on sort bar applies severity sort putting crash #101 first')

-- 5. Status toggle with <Tab> adds [未提交] (yellow highlight), `[c` / `]c` jumps to uncommitted, `<C-]>` on [浏览器打开] opens ?bugId=101
local row_101 = nil
for i, l in ipairs(vim.api.nvim_buf_get_lines(idx_buf, 0, -1, false)) do
  if l:match('^#101%[') then
    row_101 = i
    break
  end
end
assert_true(row_101 ~= nil, 'Found #101 row')
vim.api.nvim_win_set_cursor(0, { row_101 + 1, 2 })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Tab>', true, false, true), 'x', false)
local line_101 = vim.api.nvim_buf_get_lines(idx_buf, row_101 - 1, row_101, false)[1]
assert_true(line_101:find('%[未提交%]') ~= nil, 'Status change appends [未提交]')
local status_101 = vim.api.nvim_buf_get_lines(idx_buf, row_101, row_101 + 1, false)[1]
assert_true(status_101:find('%[等待验收%]') ~= nil, 'in_progress cycled to pending_verify (等待验收)')

-- Jump from line 1 using ]c to #101 uncommitted header
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(']c', true, false, true), 'x', false)
assert_eq(vim.api.nvim_win_get_cursor(0)[1], row_101, ']c jumped to uncommitted #101')

-- Alt+n / Alt+p jump to adjacent bug headers (#101 -> #102 -> #101)
local row_102 = nil
for i, l in ipairs(vim.api.nvim_buf_get_lines(idx_buf, 0, -1, false)) do
  if l:match('^#102%[') then
    row_102 = i
    break
  end
end
assert_true(row_102 ~= nil and row_102 > row_101, 'Found #102 row below #101')
vim.api.nvim_win_set_cursor(0, { row_101, 0 })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<M-n>', true, false, true), 'x', false)
assert_eq(vim.api.nvim_win_get_cursor(0)[1], row_102, 'Alt+n jumped down from #101 header to #102 header')
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<M-p>', true, false, true), 'x', false)
assert_eq(vim.api.nvim_win_get_cursor(0)[1], row_101, 'Alt+p jumped up from #102 header back to #101 header')

-- Browser open on [浏览器打开] via <CR> AND inspect in game on [查看游戏中表现] via <CR>
local col_open = status_101:find('[浏览器打开]', 1, true)
vim.api.nvim_win_set_cursor(0, { row_101 + 1, col_open })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)
assert_eq(opened_urls[#opened_urls], 'http://localhost:7567/?bugId=101', 'Enter on [浏览器打开] opens web game ?bugId=101')

local col_jump = status_101:find('[查看游戏中表现]', 1, true)
assert_true(col_jump ~= nil, 'List status line contains [查看游戏中表现]')
vim.api.nvim_win_set_cursor(0, { row_101 + 1, col_jump })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)
assert_eq(opened_urls[#opened_urls], 'http://localhost:7567/?bugId=101&jumpScene=1', 'Enter on [查看游戏中表现] opens ?bugId=101&jumpScene=1')

-- Pressing <CR> inside bug #101 range (description line, col 5 = UTF-8 start of '题') opens bug #101 detail directly, and pressing `-` returns to EXACT saved row, col, AND scrolled topline!
vim.api.nvim_win_set_cursor(0, { row_101 + 2, 5 })
local saved_view_before = vim.fn.winsaveview()
assert_eq(saved_view_before.lnum, row_101 + 2, 'Cursor is at row_101 + 2 before entering detail')
assert_eq(saved_view_before.col, 5, 'Cursor is at byte col 5 before entering detail')
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)
local sub_buf_cr = vim.api.nvim_get_current_buf()
assert_eq(vim.b[sub_buf_cr].majiang_bug_kind, 'detail', 'Enter inside bug description opens sub-bug detail buffer')
assert_eq(vim.b[sub_buf_cr].majiang_bug_id, 101, 'Enter opened bug #101 detail')
vim.api.nvim_feedkeys('-', 'x', false)
assert_eq(vim.api.nvim_get_current_buf(), idx_buf, 'Pressing - returns to index list after Enter open')
local ret_view = vim.fn.winsaveview()
assert_eq(ret_view.lnum, saved_view_before.lnum, 'Pressing - restores exact cursor row from before entering bug detail')
assert_eq(ret_view.col, saved_view_before.col, 'Pressing - restores exact cursor col from before entering bug detail')
assert_eq(ret_view.topline, saved_view_before.topline, 'Pressing - restores exact viewport topline from before entering bug detail')

-- Also test scrolled viewport (small split with topline > 1) when opening #102 below #101 and returning with `-`
vim.cmd('new')
local small_win = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_buf(small_win, idx_buf)
vim.api.nvim_win_set_height(small_win, 4)
vim.api.nvim_win_set_cursor(small_win, { row_102 + 2, 0 })
vim.cmd('normal! zt')
local scrolled_before = vim.fn.winsaveview()
assert_true(scrolled_before.topline > 1, 'Small window scrolled past line 1 before entering #102')
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)
assert_eq(vim.b[vim.api.nvim_get_current_buf()].majiang_bug_id, 102, 'Opened #102 from scrolled viewport')
vim.api.nvim_feedkeys('-', 'x', false)
local scrolled_after = vim.fn.winsaveview()
assert_eq(scrolled_after.lnum, scrolled_before.lnum, 'Pressing - restores exact scrolled cursor row for #102')
assert_eq(scrolled_after.topline, scrolled_before.topline, 'Pressing - restores exact scrolled topline (>1) for #102')
vim.api.nvim_win_close(small_win, true)

-- 6. Open sub-page #101 via <C-]>, test `@` reply (audience=user) vs non-`@` reply (audience=ai), error tag, & delete returning to list
vim.api.nvim_win_set_cursor(0, { row_101, 0 })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-]>', true, false, true), 'x', false)
local sub_buf = vim.api.nvim_get_current_buf()
assert_eq(vim.b[sub_buf].majiang_bug_kind, 'detail', 'Opened sub-bug detail buffer')
assert_eq(vim.b[sub_buf].majiang_bug_id, 101, 'Sub-bug buffer id is 101')

-- Sub-page [在页面中查看] & [查看游戏中表现] both work via <CR> and <C-]>
local sub_lines = vim.api.nvim_buf_get_lines(sub_buf, 0, -1, false)
local view_row, view_col, jump_col = nil, nil, nil
for i, l in ipairs(sub_lines) do
  local c = l:find('[在页面中查看]', 1, true)
  if c then
    view_row, view_col = i, c
    jump_col = l:find('[查看游戏中表现]', 1, true)
    break
  end
end
assert_true(view_row ~= nil and jump_col ~= nil, 'Sub-page reply status line contains [在页面中查看] and [查看游戏中表现]')

-- Strict upper read-only enforcement on Bug detail page: ONLY bottom reply area is editable!
local upper_snapshot = vim.api.nvim_buf_get_lines(sub_buf, 0, view_row, false)
-- Try deleting header line (dd), deleting char in description (x), deleting reply marker (dd), and opening line above first reply line (O)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.api.nvim_feedkeys('dd', 'x', false)
vim.api.nvim_win_set_cursor(0, { 3, 0 })
vim.api.nvim_feedkeys('x', 'x', false)
vim.api.nvim_win_set_cursor(0, { view_row - 1, 0 })
vim.api.nvim_feedkeys('dd', 'x', false)
vim.api.nvim_win_set_cursor(0, { view_row + 1, 0 })
vim.api.nvim_feedkeys('O', 'x', false)
local upper_after_keys = vim.api.nvim_buf_get_lines(sub_buf, 0, view_row, false)
assert_eq(table.concat(upper_after_keys, '\n'), table.concat(upper_snapshot, '\n'), 'Normal-mode dd/x/O cannot edit upper read-only area')

-- Even ex `:1,2d` mutation triggers Layer 1 auto-restore preserving upper read-only lines verbatim!
vim.cmd('1,2delete _')
vim.api.nvim_exec_autocmds('TextChanged', { buffer = sub_buf })
local upper_after_ex = vim.api.nvim_buf_get_lines(sub_buf, 0, view_row, false)
assert_eq(table.concat(upper_after_ex, '\n'), table.concat(upper_snapshot, '\n'), 'Layer 1 TextChanged restores upper read-only lines after :1,2d')

-- Insert-mode <BS> at start of first reply line cannot delete/merge into protected status line!
vim.api.nvim_win_set_cursor(0, { view_row + 1, 0 })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('i<BS><Esc>', true, false, true), 'x', false)
local upper_after_bs = vim.api.nvim_buf_get_lines(sub_buf, 0, view_row, false)
assert_eq(table.concat(upper_after_bs, '\n'), table.concat(upper_snapshot, '\n'), 'Insert-mode <BS> at reply start cannot modify status line')

vim.api.nvim_win_set_cursor(0, { view_row, view_col })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)
assert_eq(opened_urls[#opened_urls], 'http://localhost:7567/?bugId=101', 'Enter on sub-page [在页面中查看] opens ?bugId=101')
vim.api.nvim_win_set_cursor(0, { view_row, jump_col })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)
assert_eq(opened_urls[#opened_urls], 'http://localhost:7567/?bugId=101&jumpScene=1', 'Enter on sub-page [查看游戏中表现] opens ?bugId=101&jumpScene=1')

-- Simulate network error on reply submit -> appends red `[网络失败]` right after `### 在下面填写你的回复`
vim.api.nvim_buf_set_lines(sub_buf, view_row, -1, false, { '@已修复请验收' })
force_next_error = { ok = false, status = 0, data = nil, err = 'network_unreachable' }
mb.submit_sub_bug_reply_and_status(sub_buf, 101)
local after_fail_lines = vim.api.nvim_buf_get_lines(sub_buf, 0, -1, false)
assert_true(
  table.concat(after_fail_lines, '\n'):find('### 在下面填写你的回复 %[网络失败%]') ~= nil,
  'Failed submit appends [网络失败] after reply marker'
)

-- Simulate 403 error -> shows specific reason `[权限不足]`
force_next_error = { ok = false, status = 403, data = { ok = false, message = '权限不足' } }
mb.submit_sub_bug_reply_and_status(sub_buf, 101)
local after_403_lines = vim.api.nvim_buf_get_lines(sub_buf, 0, -1, false)
assert_true(
  table.concat(after_403_lines, '\n'):find('### 在下面填写你的回复 %[权限不足%]') ~= nil,
  '403 error appends specific reason [权限不足]'
)

-- Retry same `@` reply successfully -> audience === 'user', clears failure tag & [未提交]!
mb.submit_sub_bug_reply_and_status(sub_buf, 101)
local msg_call = nil
for i = #recorded_calls, 1, -1 do
  if recorded_calls[i].path:match('/api/bugs/message') then
    msg_call = recorded_calls[i]
    break
  end
end
assert_true(msg_call ~= nil, 'Sent /api/bugs/message')
assert_eq(msg_call.body.audience, 'user', 'Leading @ sends reply to player (audience=user)')
assert_eq(msg_call.body.content, '已修复请验收', 'Leading @ stripped cleanly for player reply')

-- Non-@ reply -> audience === 'ai'
sub_lines = vim.api.nvim_buf_get_lines(sub_buf, 0, -1, false)
local reply_status_row = nil
for i, l in ipairs(sub_lines) do
  if l:find('[在页面中查看]', 1, true) then
    reply_status_row = i
    break
  end
end
vim.api.nvim_buf_set_lines(sub_buf, reply_status_row, -1, false, { '内部排查备注' })
mb.submit_sub_bug_reply_and_status(sub_buf, 101)
for i = #recorded_calls, 1, -1 do
  if recorded_calls[i].path:match('/api/bugs/message') then
    msg_call = recorded_calls[i]
    break
  end
end
assert_eq(msg_call.body.audience, 'ai', 'Non-@ reply sends internal AI/admin note (audience=ai)')

-- Press `-` to return to bug list
vim.api.nvim_feedkeys('-', 'x', false)
assert_eq(vim.api.nvim_get_current_buf(), idx_buf, 'Pressing - returns to index bug list')

-- Open #102, mark buffer modified with stray draft, cycle status to `delete`, submit -> deletes local file/buf, removes from list, and returns cleanly to index!
mb.open_bug_buffer(102)
local sub_102 = vim.api.nvim_get_current_buf()
local sub_102_lines = vim.api.nvim_buf_get_lines(sub_102, 0, -1, false)
vim.api.nvim_buf_set_lines(sub_102, #sub_102_lines - 1, #sub_102_lines, false, { 'unsaved draft before delete' })
assert_eq(vim.bo[sub_102].modified, true, 'Sub-bug #102 is modified before delete')
local rt = mb._get_runtime()
rt.state.bugs['102'].dirty_status = 'delete'
mb.submit_sub_bug_reply_and_status(sub_102, 102)
assert_eq(vim.api.nvim_get_current_buf(), idx_buf, 'Delete inside modified detail page returns cleanly to index bug list')
assert_eq(vim.fn.filereadable(vim.fs.joinpath(tmpdir, 'bugs', 'bug_102.md')), 0, 'Deleted bug file removed from disk')
assert_true(not vim.api.nvim_buf_is_valid(sub_102), 'Deleted bug buffer removed from nvim')
local idx_after_del_102 = table.concat(vim.api.nvim_buf_get_lines(idx_buf, 0, -1, false), '\n')
assert_true(idx_after_del_102:find('#102%[', 1, false) == nil, 'Deleted #102 is no longer shown in index list')

-- Orphan file `bug_999.md` on disk (not in state) is automatically purged and never shown in index list!
local orphan_fp = vim.fs.joinpath(tmpdir, 'bugs', 'bug_999.md')
local of = io.open(orphan_fp, 'w')
of:write('#999[1] 残留孤儿文件\n- [待处理] [浏览器打开] [查看游戏中表现]\n不应展示\n')
of:close()
mb.rebuild_index_from_files()
assert_eq(vim.fn.filereadable(orphan_fp), 0, 'Orphan bug_999.md deleted from disk on index rebuild')
assert_true(
  table.concat(vim.api.nvim_buf_get_lines(idx_buf, 0, -1, false), '\n'):find('#999%[', 1, false) == nil,
  'Orphan #999 never displayed in index list'
)

-- Open #101 detail page, then simulate #101 being deleted remotely on server -> sync purges local file & returns open detail window back to index list!
mb.open_bug_buffer(101)
local sub_101_live = vim.api.nvim_get_current_buf()
server_bugs[101] = nil
mb.sync_incremental({ force = true, silent = true })
assert_eq(vim.api.nvim_get_current_buf(), idx_buf, 'Remotely deleted open bug automatically returns window to index list')
assert_eq(vim.fn.filereadable(vim.fs.joinpath(tmpdir, 'bugs', 'bug_101.md')), 0, 'Remotely deleted bug #101 removed from local disk')
assert_true(not vim.api.nvim_buf_is_valid(sub_101_live), 'Remotely deleted bug buffer unloaded')
assert_true(
  table.concat(vim.api.nvim_buf_get_lines(idx_buf, 0, -1, false), '\n'):find('#101%[', 1, false) == nil,
  'Remotely deleted #101 removed from index list'
)

-- Verify highlights exist (Yellow bg for uncommitted, Red bg for new reply & submit fail)
local hl_uncom = vim.api.nvim_get_hl(0, { name = 'MajiangBugUncommitted' })
local hl_new = vim.api.nvim_get_hl(0, { name = 'MajiangBugNewReply' })
local hl_fail = vim.api.nvim_get_hl(0, { name = 'MajiangBugSubmitFail' })
assert_true(hl_uncom.bg ~= nil and hl_uncom.fg ~= nil and hl_uncom.bold == true, 'MajiangBugUncommitted highlight configured')
assert_true(hl_new.bg ~= nil and hl_new.fg ~= nil and hl_new.bold == true, 'MajiangBugNewReply highlight configured')
assert_true(hl_fail.bg ~= nil and hl_fail.fg ~= nil and hl_fail.bold == true, 'MajiangBugSubmitFail highlight configured')

-- Verify multi-page pagination & Ctrl+r unsticking a wedged sync_in_flight!
local paged_offsets = {}
local rt_pg = mb._get_runtime()
rt_pg.sync_in_flight = true -- simulate a previously wedged sync
rt_pg.http_fn = function(_, url_path, body, cb)
  if url_path:match('^/api/bugs/list') then
    local off = (body and body.offset) or 0
    local lim = (body and body.limit) or 2
    table.insert(paged_offsets, off)
    local page_bugs = {}
    if off == 0 then
      table.insert(page_bugs, { id = 301, revision = 1, title = '分页1工单', description = 'p1', severity = 'open', status = 'open', updatedAt = 5000, createdAt = 4000 })
      table.insert(page_bugs, { id = 302, revision = 1, title = '分页1工单B', description = 'p1b', severity = 'open', status = 'open', updatedAt = 4900, createdAt = 4000 })
    elseif off == 2 then
      table.insert(page_bugs, { id = 303, revision = 1, title = '分页2工单', description = 'p2', severity = 'open', status = 'open', updatedAt = 4800, createdAt = 4000 })
      table.insert(page_bugs, { id = 304, revision = 1, title = '分页2工单B', description = 'p2b', severity = 'open', status = 'open', updatedAt = 4700, createdAt = 4000 })
    else
      table.insert(page_bugs, { id = 305, revision = 1, title = '分页3工单', description = 'p3', severity = 'open', status = 'open', updatedAt = 4600, createdAt = 4000 })
    end
    cb({ ok = true, status = 200, data = { ok = true, bugs = page_bugs, deletedIds = {}, rev = 999, totalCount = 5, limit = lim, offset = off } })
    return
  end
  if url_path:match('^/api/bugs/batch%-detail') then
    cb({ ok = true, status = 200, data = { ok = true, items = {} } })
    return
  end
  cb({ ok = false, status = 404, data = nil })
end
local paged_res = nil
mb.sync_incremental({ force = true, full = true, page_limit = 2, silent = false }, function(r)
  paged_res = r
end)
assert_true(paged_res and paged_res.ok, 'Force refresh overrides wedged sync_in_flight and succeeds')
assert_eq(paged_res.pages, 3, 'Paginated pull reports 3 total pages (5 items / limit 2)')
assert_eq(paged_res.fetched_pages, 3, 'Paginated pull fetched all 3 pages')
assert_eq(#paged_offsets, 3, 'Requested offsets 0, 2, 4')
assert_eq(paged_offsets[1], 0, 'Page 1 offset=0')
assert_eq(paged_offsets[2], 2, 'Page 2 offset=2')
assert_eq(paged_offsets[3], 4, 'Page 3 offset=4')
assert_eq(rt_pg.sync_in_flight, false, 'sync_in_flight cleanly cleared after pagination')

-- Verify default unified `mb.open()` enables fix_mode (left 2-row inline checkbox + [AI修bug]) out of the box
local unified_dir = vim.fn.tempname() .. '_majiang_bug_unified'
vim.fn.mkdir(unified_dir, 'p')
local u_buf = mb.open({
  dir = unified_dir,
  skip_lock = true,
  web_base = 'http://localhost:7567',
  http_fn = rt_pg.http_fn,
})
mb.stop_timers()
local u_lines = vim.api.nvim_buf_get_lines(u_buf, 0, -1, false)
assert_true(u_lines[1]:find('%[AI修bug%]') ~= nil, 'Default unified mb.open() includes [AI修bug] in top bar')
assert_eq(mb.get_bug_checkbox_visual(u_buf, 301), 'unchecked', 'Default unified mb.open() renders enlarged unchecked box for #301')
vim.fn.delete(unified_dir, 'rf')

-- Cleanup
mb.stop_timers()
vim.fn.delete(tmpdir, 'rf')
print('majiang_bug_spec: ALL CHECKS PASSED!')
