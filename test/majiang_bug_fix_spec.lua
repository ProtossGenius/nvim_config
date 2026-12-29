-- Automated headless Neovim end-to-end regression spec for unified `majiang bug pull`
-- (merged pull+fix state machine, enlarged inline checkbox, active-PLAN edit lock, Ctrl+C interrupt & /model, failure write-back)
local mb = require('user.majiang_bug')
local fix = require('user.majiang_bug_fix')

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

local tmpdir = vim.fn.tempname() .. '_majiang_bug_fix_spec'
local tmplock = vim.fn.tempname() .. '_bug_pull.lock.json'
local tmpexit = vim.fn.tempname() .. '_bug_pull_exit.json'
vim.fn.mkdir(tmpdir, 'p')

local server_bugs = {
  [201] = {
    id = 201,
    revision = 4,
    title = '商店按钮点击无响应',
    description = '点击购买后没有提示\n第二行复现步骤',
    severity = 'block_progress',
    status = 'open',
    playerDeleted = false,
    unreadForAdmin = 1,
    updatedAt = 2000,
    createdAt = 1000,
    messages = {
      { id = 11, senderName = '玩家甲', senderRole = 'player', audience = 'user', content = '在微信端必现', createdAt = 1500 },
    },
  },
  [202] = {
    id = 202,
    revision = 2,
    title = '背包界面字体重叠',
    description = '小屏下文字重叠',
    severity = 'unfriendly_ux',
    status = 'waiting_fix',
    playerDeleted = false,
    unreadForAdmin = 0,
    updatedAt = 3000,
    createdAt = 1200,
    messages = {
      { id = 12, senderName = '玩家乙', senderRole = 'player', audience = 'user', content = 'iPhone mini 重叠', createdAt = 2500 },
    },
  },
}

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

local batch_status_calls = {}

local function mock_http(_, url_path, body, cb)
  if url_path:match('^/api/bugs/list') then
    local out = {}
    for _, sb in pairs(server_bugs) do
      table.insert(out, make_summary(sb))
    end
    cb({ ok = true, status = 200, data = { ok = true, bugs = out, deletedIds = {}, rev = 10 } })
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
  if url_path:match('^/api/bugs/batch%-status') then
    table.insert(batch_status_calls, vim.deepcopy(body))
    local updated = {}
    for _, id in ipairs((body and body.ids) or {}) do
      if server_bugs[id] then
        server_bugs[id].status = body.action
        server_bugs[id].revision = (server_bugs[id].revision or 1) + 1
        table.insert(updated, id)
      end
    end
    cb({ ok = true, status = 200, data = { ok = true, action = body.action, updatedIds = updated, failedIds = {}, rev = 99 } })
    return
  end
  cb({ ok = false, status = 404, data = nil })
end

-- ============================================================
-- 1. Verify plain `bug pull` (`fix_mode=false`): list forbids Insert mode + saving uncommitted draft adds [未提交]
-- ============================================================
local pull_buf = mb.open({
  dir = tmpdir,
  fix_mode = false,
  skip_lock = true,
  web_base = 'http://localhost:7567',
  http_fn = mock_http,
})
mb.stop_timers()
assert_eq(vim.bo[pull_buf].modifiable, false, 'Pull list buffer is non-modifiable')
assert_eq(vim.bo[pull_buf].readonly, true, 'Pull list buffer is readonly')
vim.api.nvim_feedkeys('i', 'x', false)
assert_eq(vim.fn.mode(), 'n', 'Pressing i on pull list cannot enter Insert mode')

-- Open sub-bug #201, write an uncommitted reply draft & save (:write) -> auto-adds [未提交] to bug file & index!
mb.open_bug_buffer(201)
local sub201 = vim.api.nvim_get_current_buf()
local sub_lines = vim.api.nvim_buf_get_lines(sub201, 0, -1, false)
vim.api.nvim_buf_set_lines(sub201, #sub_lines, #sub_lines, false, { '暂存未提交草稿回复' })
vim.cmd('silent write')
local saved_header_201 = vim.api.nvim_buf_get_lines(sub201, 0, 1, false)[1]
assert_true(saved_header_201:find('%[未提交%]') ~= nil, 'Saving sub-bug with draft auto-appends [未提交] to header')
local idx_text_after_save = table.concat(vim.api.nvim_buf_get_lines(pull_buf, 0, -1, false), '\n')
assert_true(idx_text_after_save:find('#201%[4%] 商店按钮点击无响应.-%[未提交%]') ~= nil, 'Index list reflects [未提交] after saving draft')

-- ============================================================
-- 2. Verify Single-Instance Lock on unified `bug pull` (`mb.open` default)
-- ============================================================
local opened_urls = {}
local fix_buf, lerr = mb.open({
  dir = tmpdir,
  lock_path = tmplock,
  exit_info_file = tmpexit,
  web_base = 'http://localhost:7567',
  repo_root = '/Users/suremoon/workspace/majiang',
  http_fn = mock_http,
  open_url_fn = function(u)
    table.insert(opened_urls, u)
  end,
})
mb.stop_timers()
assert_true(fix_buf ~= nil and lerr == nil, 'First unified mb.open acquires exclusive lock')

-- Attempt duplicate lock acquisition while alive -> must fail!
local ok2, err2 = fix.acquire_lock({ lock_path = tmplock })
assert_eq(ok2, false, 'Second simultaneous bug pull must be rejected by lock')
assert_true(tostring(err2):find('同时只能运行一个 bug pull', 1, true) ~= nil, 'Duplicate lock error message says bug pull in Chinese')

-- ============================================================
-- 3. Verify Unified `bug pull` List Layout: Read-Only, Top/Bottom Descriptions + Status Legend + [AI分析], Enlarged 2-Row Inline Checkboxes, - / = Toggle
-- ============================================================
vim.api.nvim_feedkeys('a', 'x', false)
assert_eq(vim.fn.mode(), 'n', 'Pressing a on unified bug pull list cannot enter Insert mode')

local flines = vim.api.nvim_buf_get_lines(fix_buf, 0, -1, false)
assert_true(flines[1]:find('%[AI修bug%]') ~= nil, 'Top bar contains [AI修bug]')
assert_true(flines[#flines]:find('%[AI修bug%]') ~= nil, 'Bottom bar contains [AI修bug]')
assert_true(flines[2]:find('操作说明：', 1, true) ~= nil, 'Top has operation instructions')
assert_true(flines[3]:find('状态说明：', 1, true) ~= nil, 'Top has status stage legend')
assert_true(flines[#flines - 2]:find('操作说明：', 1, true) ~= nil, 'Bottom has operation instructions')
assert_true(flines[#flines - 1]:find('状态说明：', 1, true) ~= nil, 'Bottom has status stage legend')

local function get_sign_on_bug(id)
  local state, row = mb.get_bug_checkbox_visual(fix_buf, id)
  if state == 'checked' then
    return '☑', row
  elseif state == 'unchecked' then
    return '☐', row
  end
  return nil, row
end

local sign201, row201 = get_sign_on_bug(201)
local sign202, row202 = get_sign_on_bug(202)
assert_eq(sign201, '☐', 'Bug #201 starts unchecked with enlarged inline checkbox')
assert_eq(sign202, '☐', 'Bug #202 starts unchecked with enlarged inline checkbox')
-- Verify 2-row inline virtual extmarks render `╭───╮` on header row and `╰───╯` on status row without polluting buffer text!
local hl_ns = vim.api.nvim_get_namespaces().majiang_bug_hl
local marks_h201 = vim.api.nvim_buf_get_extmarks(fix_buf, hl_ns, { row201 - 1, 0 }, { row201 - 1, 0 }, { details = true })
local marks_s201 = vim.api.nvim_buf_get_extmarks(fix_buf, hl_ns, { row201, 0 }, { row201, 0 }, { details = true })
local has_top_box, has_bot_box = false, false
for _, m in ipairs(marks_h201) do
  if m[4] and m[4].virt_text_pos == 'inline' and m[4].virt_text and m[4].virt_text[1] and m[4].virt_text[1][1]:find('╭───╮', 1, true) then
    has_top_box = true
  end
end
for _, m in ipairs(marks_s201) do
  if m[4] and m[4].virt_text_pos == 'inline' and m[4].virt_text and m[4].virt_text[1] and m[4].virt_text[1][1]:find('╰───╯', 1, true) then
    has_bot_box = true
  end
end
assert_true(has_top_box and has_bot_box, 'Unchecked bug renders 2-row tall x 5-cell wide inline box (╭───╮ / ╰───╯)')
assert_true(flines[row201]:find('☐', 1, true) == nil and flines[row201]:find('╭', 1, true) == nil, 'Checkbox is virtual inline extmark, NOT buffer text')

-- Toggle #201 using `-` on its description line (row201 + 2), and toggle #202 using `=` on its status line (row202 + 1)!
vim.api.nvim_win_set_cursor(0, { row201 + 2, 0 })
vim.api.nvim_feedkeys('-', 'x', false)
assert_eq(select(1, get_sign_on_bug(201)), '☑', 'Pressing - inside #201 description checks left sign box')

vim.api.nvim_win_set_cursor(0, { row202 + 1, 0 })
vim.api.nvim_feedkeys('=', 'x', false)
assert_eq(select(1, get_sign_on_bug(202)), '☑', 'Pressing = inside #202 status line checks left sign box')
assert_true(vim.api.nvim_buf_get_lines(fix_buf, 0, 1, false)[1]:find('已选 2 个', 1, true) ~= nil, 'Top bar shows 2 selected bugs')

-- Pressing <CR> on help/sort bar stays on fix list; Alt+n/p jumps between adjacent bug titles (#202 <-> #201); pressing <CR> inside bug #201 range opens #201 detail and `-` returns cleanly!
vim.api.nvim_win_set_cursor(0, { 2, 0 })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)
assert_eq(vim.api.nvim_get_current_buf(), fix_buf, 'Enter on help line stays in fix list')

vim.api.nvim_win_set_cursor(0, { row202, 0 })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<M-n>', true, false, true), 'x', false)
assert_eq(vim.api.nvim_win_get_cursor(0)[1], row201, 'Alt+n in fix mode jumps down from #202 header to #201 header')
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<M-p>', true, false, true), 'x', false)
assert_eq(vim.api.nvim_win_get_cursor(0)[1], row202, 'Alt+p in fix mode jumps up from #201 header to #202 header')

vim.api.nvim_win_set_cursor(0, { row201 + 2, 2 })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)
local fix_sub_201 = vim.api.nvim_get_current_buf()
assert_eq(vim.b[fix_sub_201].majiang_bug_kind, 'detail', 'Enter inside #201 range in fix mode opens detail buffer')
assert_eq(vim.b[fix_sub_201].majiang_bug_id, 201, 'Enter opened #201 detail in fix mode')
vim.api.nvim_feedkeys('-', 'x', false)
assert_eq(vim.api.nvim_get_current_buf(), fix_buf, 'Pressing - returns to fix list with selections preserved')
assert_eq(vim.api.nvim_win_get_cursor(0)[1], row201 + 2, 'Pressing - in fix mode restores exact previous cursor row')
assert_eq(select(1, get_sign_on_bug(201)), '☑', 'Selection on #201 preserved after viewing detail via Enter')
assert_eq(select(1, get_sign_on_bug(202)), '☑', 'Selection on #202 preserved after viewing detail via Enter')

-- In fix mode: if a selected bug (#203) is deleted from its detail page (or returns 404), it is removed locally, unselected, hidden from list, and returns to fix_buf!
server_bugs[203] = {
  id = 203,
  revision = 1,
  title = '待删除测试工单',
  description = '删除后应从本地与列表消失',
  severity = 'unfriendly_ux',
  status = 'open',
  playerDeleted = false,
  unreadForAdmin = 0,
  updatedAt = 1000,
  createdAt = 900,
  messages = {},
}
local prev_http = mb._get_runtime().http_fn
mb._get_runtime().http_fn = function(method, url_path, body, cb)
  if url_path:match('^/api/bugs/status') and body and body.bugId == 203 and body.action == 'delete' then
    server_bugs[203] = nil
    cb({ ok = true, status = 200, data = { ok = true, deleted = true, rev = 20 } })
    return
  end
  prev_http(method, url_path, body, cb)
end
mb.sync_incremental({ force = true, silent = true })
local _, row203 = get_sign_on_bug(203)
assert_true(row203 ~= nil, 'Bug #203 synced into fix list')
vim.api.nvim_win_set_cursor(0, { row203, 0 })
vim.api.nvim_feedkeys('-', 'x', false)
assert_eq(select(1, get_sign_on_bug(203)), '☑', 'Bug #203 selected before opening detail')
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)
local sub203 = vim.api.nvim_get_current_buf()
assert_eq(vim.b[sub203].majiang_bug_id, 203, 'Opened #203 detail in fix mode')
mb._get_runtime().state.bugs['203'].dirty_status = 'delete'
mb.submit_sub_bug_reply_and_status(sub203, 203)
assert_eq(vim.api.nvim_get_current_buf(), fix_buf, 'Deleting #203 inside detail page returns straight to fix_buf')
assert_eq(vim.fn.filereadable(vim.fs.joinpath(tmpdir, 'bugs', 'bug_203.md')), 0, 'bug_203.md deleted from disk')
assert_eq(mb.count_selected_fix_bugs(), 2, 'Deleted #203 removed from fix selection (only #201 & #202 remain)')
assert_true(
  table.concat(vim.api.nvim_buf_get_lines(fix_buf, 0, -1, false), '\n'):find('#203%[', 1, false) == nil,
  'Deleted #203 removed from fix list'
)
mb._get_runtime().http_fn = prev_http

-- ============================================================
-- 4. Verify Ctrl-P Style Picker Ordering (Analysis & Fix) + `x` Delete Secondary Confirm (`c` cancel, `x` delete)
-- ============================================================
fix.save_conv_store(tmpdir, {
  last_analysis_id = 'conv-last-ana',
  last_fix_id = 'conv-last-fix',
  items = {
    { id = 'conv-old-1', kind = 'analysis', brief = '最老会话', detail = 'old detail', last_output = 'old out', created_at = 100, updated_at = 100 },
    { id = 'conv-mid-2', kind = 'analysis', brief = '中间会话', detail = 'mid detail', last_output = 'mid out', created_at = 200, updated_at = 200 },
    { id = 'conv-new-3', kind = 'analysis', brief = '最新历史', detail = 'new detail', last_output = 'new out', created_at = 300, updated_at = 300 },
    { id = 'conv-last-ana', kind = 'analysis', brief = '上次分析', detail = 'last ana', last_output = 'last ana out', created_at = 250, updated_at = 250 },
    { id = 'conv-last-fix', kind = 'fix', brief = '上次修复', detail = 'last fix', last_output = 'last fix out', created_at = 280, updated_at = 280 },
  },
})

local ana_entries, ana_default = fix.build_picker_entries(fix.load_conv_store(tmpdir), 'analysis', nil)
assert_eq(ana_default, #ana_entries, 'Analysis picker defaults to bottom-most row')
assert_eq(ana_entries[#ana_entries].id, 'conv-last-ana', 'Analysis bottom-most is last_analysis_id')
assert_eq(ana_entries[#ana_entries - 1].id, '<new>', 'Analysis second-from-bottom is <new>')
-- Going UP above <new>: newest (300) -> 280 -> 200 -> oldest (100)!
assert_eq(ana_entries[#ana_entries - 2].id, 'conv-new-3', 'Right above <new> is newest remaining (300)')
assert_eq(ana_entries[1].id, 'conv-old-1', 'Top-most row is oldest remaining (100)')

local fix_entries, fix_default = fix.build_picker_entries(fix.load_conv_store(tmpdir), 'fix', 'conv-last-ana')
assert_eq(fix_default, #fix_entries, 'Fix picker defaults to bottom-most row')
assert_eq(fix_entries[#fix_entries].id, 'conv-last-ana', 'Fix bottom-most default is current analysis conv')
assert_eq(fix_entries[#fix_entries - 1].id, 'conv-last-fix', 'Fix row above current is last_fix_id')
assert_eq(fix_entries[#fix_entries - 2].id, '<new>', 'Fix row above last_fix_id is <new>')

-- ============================================================
-- 5. Verify Bottom-Up `### 继续改进` Extraction & Plan Parsing
-- ============================================================
local sample_plan_md = [[
# PLAN 1 修复商店点击无响应
## 原因
按钮绑定缺失
## 修改计划
1. 修复绑定
## 验收
点击正常弹出
## 回复
### BUGID 201
已修复商店点击无响应问题！

# PLAN 2 修复背包小屏字体重叠
## 原因
宽度未适配
## 修改计划
1. 调整布局
## 验收
小屏无重叠
## 回复
### BUGID 202
已优化小屏背包排版！
]]
local parsed_plans = fix.parse_improvement_plans(sample_plan_md)
assert_eq(#parsed_plans, 2, 'Parsed exactly 2 plans')
assert_eq(parsed_plans[1].title, '修复商店点击无响应')
assert_eq(parsed_plans[1].acceptance, '点击正常弹出', 'PLAN 1 acceptance plan parsed from ## 验收')
assert_eq(parsed_plans[1].replies[201], '已修复商店点击无响应问题！')
assert_eq(vim.inspect(parsed_plans[1].bug_ids), vim.inspect({ 201 }), 'PLAN 1 bug_ids parsed from ## 回复')
assert_eq(parsed_plans[2].title, '修复背包小屏字体重叠')
assert_eq(parsed_plans[2].acceptance, '小屏无重叠', 'PLAN 2 acceptance plan parsed from ## 验收')
assert_eq(parsed_plans[2].replies[202], '已优化小屏背包排版！')
assert_eq(vim.inspect(parsed_plans[2].bug_ids), vim.inspect({ 202 }), 'PLAN 2 bug_ids parsed from ## 回复')

local tricky_output = table.concat({
  'AI 输出中提到了 ### 继续改进',
  '### 继续改进',
  '这里是前面AI自己举的例子（不应被读取！）',
  '其余正文...',
  '### 继续改进',
  '请顺便把按钮间距加大 8px',
}, '\n')
assert_eq(
  fix.extract_continue_improve_from_bottom(tricky_output),
  '请顺便把按钮间距加大 8px',
  'Bottom-up search extracts ONLY text after the LAST ### 继续改进 heading!'
)

-- ============================================================
-- 6. End-to-End Full State Machine Drive (Mocked `:term` agy & snapshot)
-- ============================================================
local deleted_convs = {}
local term_runs = {}
local step_counter = 0

local function write_out_json(cmd_list, payload)
  for i, v in ipairs(cmd_list) do
    if v == '--out-json' and cmd_list[i + 1] then
      local f = io.open(cmd_list[i + 1], 'w')
      f:write(vim.json.encode(payload))
      f:close()
      return
    end
  end
end

local function extract_flag(cmd_list, flag)
  for i, v in ipairs(cmd_list) do
    if v == flag and cmd_list[i + 1] then
      return cmd_list[i + 1]
    end
  end
  return nil
end

-- Verify parsing of `agy models` stdout format (including spinner line + ANSI codes)
local parsed_models = fix.parse_agy_models_output(
  '\r⠋ Fetching available models...\r\ngemini-4-neon-high\tGemini Neon (High)\ngemini-4-carbon-low\tGemini Carbon (Low)\nclaude-opus-5-5-high\tClaude Opus 5.5 (High)\n'
)
assert_eq(#parsed_models, 3, 'Parsed 3 models from agy models output')
assert_eq(parsed_models[1].id, 'gemini-4-neon-high', 'First parsed model ID')
assert_eq(parsed_models[3].label, 'Claude Opus 5.5 (High)', 'Third parsed model display label')

fix.set_hooks({
  delete_conv_fn = function(cid)
    table.insert(deleted_convs, cid)
  end,
  list_models_fn = function()
    return parsed_models
  end,
  get_prompt_fn = function(_, name)
    return '【MOCK_PROMPT:' .. tostring(name) .. '】'
  end,
  get_diff_comments_fn = function()
    return '# version-diff 界面变更评审评论汇总\n\n## 界面路径：主界面 / 商店 (shop)\n- 按钮太偏左，请居中'
  end,
  run_term_fn = function(cmd_list, title, on_done)
    step_counter = step_counter + 1
    table.insert(term_runs, { step = step_counter, title = title, cmd = cmd_list })
    local joined = table.concat(cmd_list, ' ')
    if joined:find('agy%-headless%-runner%.mjs') then
      local cid = extract_flag(cmd_list, '--conversation') or ('conv-new-' .. tostring(step_counter))
      if title:find('调研分析', 1, true) then
        write_out_json(cmd_list, { ok = true, conversationId = 'conv-ana-live', status = 'SUCCESS', response = sample_plan_md })
      elseif title:find('继续改进', 1, true) then
        write_out_json(cmd_list, { ok = true, conversationId = cid, status = 'SUCCESS', response = '已完成追加改进并重新编译 web+wx！' })
      elseif title:find('根据网页评论修复', 1, true) then
        write_out_json(cmd_list, { ok = true, conversationId = cid, status = 'SUCCESS', response = '已根据网页评论居中按钮并重新编译 web+wx！' })
      else
        write_out_json(cmd_list, { ok = true, conversationId = cid, status = 'SUCCESS', response = '已完成本 PLAN 修复与 web/wx 编译！' })
      end
      on_done(true, 0)
    elseif joined:find('bug%-fix%-snapshot%.mjs') then
      on_done(true, 0)
    else
      on_done(true, 0)
    end
  end,
})

-- Move cursor to [AI修bug] on row 1 and press <CR> (Enter works on buttons too!) -> opens Analysis Conversation Picker!
local top_line = vim.api.nvim_buf_get_lines(fix_buf, 0, 1, false)[1]
local ai_col = top_line:find('[AI修bug]', 1, true)
vim.api.nvim_win_set_cursor(0, { 1, ai_col })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)

-- Picker is now active! Cursor starts on bottom (`conv-last-ana`). Test `x` -> `c` (cancel), then move up to `conv-old-1` (row 1) -> `x` -> `x` (delete)!
vim.api.nvim_feedkeys('x', 'x', false)
vim.api.nvim_feedkeys('c', 'x', false)
assert_eq(#deleted_convs, 0, 'Pressing c cancels conversation deletion')

vim.api.nvim_win_set_cursor(0, { 1, 0 }) -- `conv-old-1`
vim.api.nvim_feedkeys('x', 'x', false)
vim.api.nvim_feedkeys('x', 'x', false)
assert_eq(#deleted_convs, 1, 'Pressing x then x deletes selected conversation')
assert_eq(deleted_convs[1], 'conv-old-1', 'Deleted exact conversation conv-old-1')

-- Select bottom-most (`conv-last-ana`) via <CR> -> opens Floating Model Picker (default model pre-selected at row 1!) -> press <CR> to confirm default model -> opens editable `01_analysis_prompt.md`!
local picker_lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
vim.api.nvim_win_set_cursor(0, { #picker_lines, 0 })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)

local model_picker_buf = vim.api.nvim_get_current_buf()
assert_eq(vim.bo[model_picker_buf].filetype, 'majiang_bug_model_picker', 'Floating Model Picker opens after Analysis Conversation Picker')
assert_eq(vim.api.nvim_win_get_cursor(0)[1], 1, 'Model Picker defaults cursor to row 1 (default model)')
local mp_lines = vim.api.nvim_buf_get_lines(model_picker_buf, 0, -1, false)
assert_true(mp_lines[1]:find('%[默认%]') ~= nil, 'Row 1 is default model option')
assert_true(table.concat(mp_lines, '\n'):find('gemini-4-neon-high', 1, true) ~= nil, 'Model Picker lists models from agy models')
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)

local prompt_buf = vim.api.nvim_get_current_buf()
local prompt_text = table.concat(vim.api.nvim_buf_get_lines(prompt_buf, 0, -1, false), '\n')
assert_true(prompt_text:find('BUG #201', 1, true) ~= nil and prompt_text:find('BUG #202', 1, true) ~= nil, 'Aggregated prompt contains both selected bugs')
assert_true(prompt_text:find('在微信端必现', 1, true) ~= nil, 'Aggregated prompt includes chat messages')
assert_true(prompt_text:find('【MOCK_PROMPT:analysis-bug】', 1, true) ~= nil, 'Aggregated prompt appends default analysis-bug prompt')
assert_eq(vim.bo[prompt_buf].modifiable, true, 'Aggregated analysis prompt buffer is editable below submitted bugs')
-- Top submitted bug summary in 01_analysis_prompt.md is strictly read-only (including across multi-line descriptions all the way through the separator)!
local prompt_lines_before = vim.api.nvim_buf_get_lines(prompt_buf, 0, -1, false)
local sep_row = nil
for i, l in ipairs(prompt_lines_before) do
  if l:find('以下为可编辑分析提示词', 1, true) then
    sep_row = i
    break
  end
end
assert_true(sep_row ~= nil and sep_row > 10, 'Found analysis editable separator row after multi-line bug summaries')
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.api.nvim_feedkeys('dd', 'x', false)
vim.api.nvim_win_set_cursor(0, { sep_row, 0 })
vim.api.nvim_feedkeys('dd', 'x', false)
assert_eq(vim.api.nvim_buf_get_lines(prompt_buf, 0, 1, false)[1], prompt_lines_before[1], 'Top submitted bug summary in 01_analysis_prompt.md cannot be deleted with dd')
assert_eq(vim.api.nvim_buf_get_lines(prompt_buf, sep_row - 1, sep_row, false)[1], prompt_lines_before[sep_row], 'Separator line in 01_analysis_prompt.md cannot be deleted even with multi-line descriptions')
-- Verify bottom prompt area below separator IS editable
vim.api.nvim_buf_set_lines(prompt_buf, -1, -1, false, { '附加分析指令：重点排查点击事件' })
local prompt_tail = vim.api.nvim_buf_get_lines(prompt_buf, -2, -1, false)[1]
assert_eq(prompt_tail, '附加分析指令：重点排查点击事件', 'Bottom prompt area below separator remains editable')

-- Hit <C-CR> -> runs agy analysis (default model => no --model flag!) -> first display of `02_improvement_plan.md` shows ALL PLANs with ALL PLANs freely editable (no partial highlight or lock)!
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-CR>', true, false, true), 'x', false)
assert_eq(extract_flag(term_runs[#term_runs].cmd, '--model'), nil, 'Default model omits --model flag')
local plan_buf = vim.api.nvim_get_current_buf()
local plan_buf_lines = vim.api.nvim_buf_get_lines(plan_buf, 0, -1, false)
local plan_buf_text = table.concat(plan_buf_lines, '\n')
assert_true(plan_buf_text:find('# PLAN 1 修复商店点击无响应', 1, true) ~= nil, 'First display shows PLAN 1')
assert_true(plan_buf_text:find('# PLAN 2 修复背包小屏字体重叠', 1, true) ~= nil, 'First display shows PLAN 2')

-- Verify first display has NO active-only highlight/dimming lock and BOTH PLAN 1 and PLAN 2 are freely editable!
local plan_hl_ns = vim.api.nvim_get_namespaces().majiang_bug_active_plan_hl
local first_open_marks = vim.api.nvim_buf_get_extmarks(plan_buf, plan_hl_ns, 0, -1, {})
assert_eq(#first_open_marks, 0, 'First display of 02_improvement_plan.md applies no partial highlight/dimming')
assert_eq(vim.b[plan_buf].majiang_plan_lock_enabled, false, 'First display unlocks all PLANs for editing')
local plan2_row = nil
for i, l in ipairs(plan_buf_lines) do
  if l:match('^#%s+PLAN%s+2') then
    plan2_row = i
    break
  end
end
assert_true(plan2_row ~= nil and plan2_row > 1, 'Found # PLAN 2 row in 02_improvement_plan.md')
-- Edit PLAN 2 directly on first display and confirm the edit persists (NOT blocked/reverted)!
vim.api.nvim_buf_set_lines(plan_buf, plan2_row - 1, plan2_row, false, { '# PLAN 2 修复背包小屏字体重叠（首轮可改）' })
vim.api.nvim_exec_autocmds('TextChanged', { buffer = plan_buf })
assert_eq(
  vim.api.nvim_buf_get_lines(plan_buf, plan2_row - 1, plan2_row, false)[1],
  '# PLAN 2 修复背包小屏字体重叠（首轮可改）',
  'PLAN 2 can be freely edited on first display of 02_improvement_plan.md'
)
vim.api.nvim_win_set_cursor(0, { 1, 0 })

-- Hit <C-CR> on plan buffer -> opens Fix Conversation Picker (default bottom = `conv-ana-live`) -> <CR> -> opens Fix Floating Model Picker -> move down to `gemini-4-neon-high` (row 2) -> <CR> -> runs @STEP FIX_PER_PLAN PLAN 1 with --model gemini-4-neon-high!
assert_eq(#batch_status_calls, 0, 'No batch-status call before PLAN 1 starts')
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-CR>', true, false, true), 'x', false)
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)
assert_eq(vim.bo[vim.api.nvim_get_current_buf()].filetype, 'majiang_bug_model_picker', 'Fix Floating Model Picker opens after Fix Conversation Picker')
assert_eq(vim.api.nvim_win_get_cursor(0)[1], 1, 'Fix Model Picker defaults cursor to row 1 (default model)')
vim.api.nvim_feedkeys('j', 'x', false)
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)
assert_eq(extract_flag(term_runs[#term_runs].cmd, '--model'), 'gemini-4-neon-high', 'Explicitly picked model passes --model gemini-4-neon-high to agy runner')

-- Starting PLAN 1 must immediately set ONLY PLAN 1's involved bug (#201) to `in_progress` (处理中) on server & locally!
assert_eq(#batch_status_calls, 1, 'PLAN 1 start triggered POST /api/bugs/batch-status')
assert_eq(batch_status_calls[1].action, 'in_progress', 'PLAN 1 sets status action=in_progress')
assert_eq(vim.inspect(batch_status_calls[1].ids), vim.inspect({ 201 }), 'PLAN 1 updates ONLY its own ## 回复 bug IDs (#201)')
assert_eq(server_bugs[201].status, 'in_progress', 'Server bug #201 is now in_progress')
assert_eq(mb._get_runtime().state.bugs['201'].server_status, 'in_progress', 'Local state bug #201 updated to in_progress')
assert_eq(server_bugs[202].status, 'waiting_fix', 'PLAN 2 bug #202 stays untouched until PLAN 2 starts')

local out1_buf = vim.api.nvim_get_current_buf()
local out1_lines = vim.api.nvim_buf_get_lines(out1_buf, 0, -1, false)
local out1_text = table.concat(out1_lines, '\n')
assert_true(out1_text:find('### 继续改进', 1, true) ~= nil, 'PLAN 1 output appends ### 继续改进 at bottom')
assert_true(out1_text:find('## 本 PLAN 验收计划', 1, true) ~= nil and out1_text:find('点击正常弹出', 1, true) ~= nil, 'PLAN 1 output appends PLAN 1 acceptance plan before ### 继续改进')

-- Top AI output + `### 继续改进` header in plan_1_output.md are strictly read-only!
local out1_top_before = vim.api.nvim_buf_get_lines(out1_buf, 0, 1, false)[1]
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.api.nvim_feedkeys('dd', 'x', false)
assert_eq(vim.api.nvim_buf_get_lines(out1_buf, 0, 1, false)[1], out1_top_before, 'Top AI output in plan_1_output.md cannot be deleted with dd')
vim.cmd('1,1delete _')
vim.api.nvim_exec_autocmds('TextChanged', { buffer = out1_buf })
assert_eq(vim.api.nvim_buf_get_lines(out1_buf, 0, 1, false)[1], out1_top_before, 'TextChanged guard restores top AI output in plan_1_output.md')

-- Add follow-up improvement text under ### 继续改进 -> <C-CR> sends follow-up to SAME fix_conv_id, and locks submitted follow-up at top on next round!
out1_lines = vim.api.nvim_buf_get_lines(out1_buf, 0, -1, false)
vim.api.nvim_buf_set_lines(out1_buf, #out1_lines, #out1_lines, false, { '请再优化一下按钮阴影' })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-CR>', true, false, true), 'x', false)
assert_eq(term_runs[#term_runs].title:find('继续改进', 1, true) ~= nil, true, 'Follow-up prompt triggered re-run on same fix conversation')
assert_eq(extract_flag(term_runs[#term_runs].cmd, '--conversation'), 'conv-ana-live', 'Follow-up reuses exact same fix conversation ID')
local out1_r2_text = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false), '\n')
assert_true(out1_r2_text:find('请再优化一下按钮阴影', 1, true) ~= nil and out1_r2_text:find('第 1 轮继续改进回复', 1, true) ~= nil, 'Previous submitted follow-up & AI reply preserved read-only at top on round 2')

-- Leave ### 继续改进 empty -> <C-CR> enters @STEP snapshot -> opens browser version-diff + y/n/e popup!
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-CR>', true, false, true), 'x', false)
assert_true(term_runs[#term_runs].title:find('@STEP snapshot', 1, true) ~= nil, 'Empty ### 继续改进 advances to @STEP snapshot')
assert_true(opened_urls[#opened_urls]:find('/version-diff/?target=web&range=latest', 1, true) ~= nil, 'Opened browser version-diff URL after snapshot')

-- Press `e` in snapshot decision modal -> fetches diff comments -> agy fixes & compiles -> auto-jumps BACK to @STEP snapshot!
local runs_before_e = #term_runs
vim.api.nvim_feedkeys('e', 'x', false)
assert_eq(#term_runs, runs_before_e + 2, 'Pressing e runs agy comment-fix AND automatically jumps back to @STEP snapshot')
assert_true(term_runs[runs_before_e + 1].title:find('根据网页评论修复', 1, true) ~= nil, 'First ran comment-fix agy task')
assert_true(term_runs[runs_before_e + 2].title:find('@STEP snapshot', 1, true) ~= nil, 'Then jumped back to @STEP snapshot')

-- Press `y` -> marks PLAN 1's bug (#201) as `pending_verify` (等待验收), then re-opens `02_improvement_plan.md` focused & softly highlighted on PLAN 2 ONLY (locking PLAN 1 read-only)!
local snap_modal_text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
assert_true(snap_modal_text:find('点击正常弹出', 1, true) ~= nil, 'Snapshot decision modal shows current PLAN acceptance plan')
vim.api.nvim_feedkeys('y', 'x', false)
assert_eq(#batch_status_calls, 2, 'Finishing PLAN 1 triggered batch-status pending_verify')
assert_eq(batch_status_calls[2].action, 'pending_verify', 'Finishing PLAN 1 sets status action=pending_verify')
assert_eq(vim.inspect(batch_status_calls[2].ids), vim.inspect({ 201 }), 'Finishing PLAN 1 marks ONLY PLAN 1 bug (#201) as pending_verify')
assert_eq(server_bugs[201].status, 'pending_verify', 'Server bug #201 is now pending_verify (等待验收)')
assert_eq(mb._get_runtime().state.bugs['201'].server_status, 'pending_verify', 'Local state bug #201 updated to pending_verify')

-- Now back on `02_improvement_plan.md` showing ALL PLANs (PLAN 1 + PLAN 2), with ONLY PLAN 2 softly highlighted & editable, and PLAN 1 dimmed + locked read-only!
local plan_buf2 = vim.api.nvim_get_current_buf()
local plan_buf2_text = table.concat(vim.api.nvim_buf_get_lines(plan_buf2, 0, -1, false), '\n')
assert_true(plan_buf2_text:find('# PLAN 1 修复商店点击无响应', 1, true) ~= nil, 'After PLAN 1 finishes, PLAN 1 is still displayed')
assert_true(plan_buf2_text:find('# PLAN 2 修复背包小屏字体重叠（首轮可改）', 1, true) ~= nil, 'After PLAN 1 finishes, PLAN 2 (with first-display edit preserved) is displayed')
assert_eq(vim.b[plan_buf2].majiang_plan_active_idx, 2, 'After PLAN 1 approval, 02_improvement_plan.md focuses on PLAN 2')
assert_eq(vim.b[plan_buf2].majiang_plan_lock_enabled, true, 'After PLAN 1 approval, active-only PLAN lock is enabled')
local p1_before_lock = vim.api.nvim_buf_get_lines(plan_buf2, 0, 1, false)[1]
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.api.nvim_feedkeys('dd', 'x', false)
assert_eq(vim.api.nvim_buf_get_lines(plan_buf2, 0, 1, false)[1], p1_before_lock, 'PLAN 1 is now read-only locked when editing PLAN 2')
local p1_marks = vim.api.nvim_buf_get_extmarks(plan_buf2, plan_hl_ns, { 0, 0 }, { 0, -1 }, { details = true })
local has_p1_dim, has_p1_active = false, false
for _, m in ipairs(p1_marks) do
  if m[4] and m[4].hl_group == 'MajiangBugInactivePlanFg' then
    has_p1_dim = true
  end
  if m[4] and m[4].line_hl_group == 'MajiangBugActivePlanBg' then
    has_p1_active = true
  end
end
assert_true(has_p1_dim and not has_p1_active, 'PLAN 1 is dimmed and not highlighted when on PLAN 2')
local p2_marks = vim.api.nvim_buf_get_extmarks(plan_buf2, plan_hl_ns, { plan2_row - 1, 0 }, { plan2_row - 1, -1 }, { details = true })
local has_active_plan2_bg = false
for _, m in ipairs(p2_marks) do
  if m[4] and m[4].line_hl_group == 'MajiangBugActivePlanBg' then
    has_active_plan2_bg = true
  end
end
assert_true(has_active_plan2_bg, 'PLAN 2 rows are softly highlighted with MajiangBugActivePlanBg')
-- Verify PLAN 2 itself CAN be edited while PLAN 1 is locked!
vim.api.nvim_buf_set_lines(plan_buf2, plan2_row - 1, plan2_row, false, { '# PLAN 2 修复背包小屏字体重叠（第二轮微调）' })
vim.api.nvim_exec_autocmds('TextChanged', { buffer = plan_buf2 })
assert_eq(
  vim.api.nvim_buf_get_lines(plan_buf2, plan2_row - 1, plan2_row, false)[1],
  '# PLAN 2 修复背包小屏字体重叠（第二轮微调）',
  'PLAN 2 remains editable while PLAN 1 is locked'
)

-- Press <C-CR> on PLAN 2 -> launches @STEP FIX_PER_PLAN PLAN 2/2 reusing fix_conv_id & sets #202 to `in_progress`!
vim.api.nvim_win_set_cursor(0, { plan2_row, 0 })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-CR>', true, false, true), 'x', false)
assert_true(term_runs[#term_runs].title:find('PLAN 2/2', 1, true) ~= nil, 'Pressing <C-CR> on PLAN 2 launches @STEP FIX_PER_PLAN PLAN 2/2')
assert_eq(#batch_status_calls, 3, 'PLAN 2 start triggered batch-status in_progress')
assert_eq(batch_status_calls[3].action, 'in_progress', 'PLAN 2 start sets status action=in_progress')
assert_eq(vim.inspect(batch_status_calls[3].ids), vim.inspect({ 202 }), 'PLAN 2 updates its own ## 回复 bug IDs (#202)')
assert_eq(server_bugs[202].status, 'in_progress', 'Server bug #202 is now in_progress')
assert_eq(mb._get_runtime().state.bugs['202'].server_status, 'in_progress', 'Local state bug #202 updated to in_progress')

local out2_text = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false), '\n')
assert_true(out2_text:find('## 本 PLAN 验收计划', 1, true) ~= nil and out2_text:find('小屏无重叠', 1, true) ~= nil, 'PLAN 2 output appends PLAN 2 acceptance plan')

-- Leave PLAN 2 ### 继续改进 empty -> <C-CR> -> @STEP snapshot -> press `y` -> marks #202 pending_verify & opens all-done summary with both acceptance plans AND resume commands!
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-CR>', true, false, true), 'x', false)
vim.api.nvim_feedkeys('y', 'x', false)
assert_eq(#batch_status_calls, 4, 'Finishing PLAN 2 triggered batch-status pending_verify')
assert_eq(batch_status_calls[4].action, 'pending_verify', 'Finishing PLAN 2 sets status action=pending_verify')
assert_eq(vim.inspect(batch_status_calls[4].ids), vim.inspect({ 202 }), 'Finishing PLAN 2 marks #202 as pending_verify')
assert_eq(server_bugs[202].status, 'pending_verify', 'Server bug #202 is now pending_verify (等待验收)')
assert_eq(mb._get_runtime().state.bugs['202'].server_status, 'pending_verify', 'Local state bug #202 updated to pending_verify')
local final_text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
assert_true(final_text:find('全部 PLAN 已完成', 1, true) ~= nil, 'Reaches final summary after all plans approved')
assert_true(final_text:find('### 验收计划', 1, true) ~= nil and final_text:find('点击正常弹出', 1, true) ~= nil and final_text:find('小屏无重叠', 1, true) ~= nil, 'Final summary includes every completed PLAN acceptance plan')
assert_true(final_text:find('%[等待验收%]') ~= nil, 'Final summary notes bugs updated to [等待验收]')
assert_true(final_text:find('agy -r conv-ana-live', 1, true) ~= nil, 'Final summary includes agy -r resume command')

-- Verify exit_info_file was written with completed=true + analysisConvId + fixConvId!
assert_eq(vim.fn.filereadable(tmpexit), 1, 'exit_info_file written on completion')
local exit_f = io.open(tmpexit, 'r')
local exit_json = vim.json.decode(exit_f:read('*a'))
exit_f:close()
assert_eq(exit_json.completed, true, 'exit_info_file records completed=true')
assert_eq(exit_json.analysisConvId, 'conv-ana-live', 'exit_info_file records analysisConvId')
assert_eq(exit_json.fixConvId, 'conv-ana-live', 'exit_info_file records fixConvId')

-- ============================================================
-- 7. Verify Default Model Display, Ctrl+C Interrupt Float (`/model` + `c` + `<C-CR>`), `:term` `bufhidden=hide` Directory Switch Survival, & Failure Write-Back!
-- ============================================================
-- 7a. Default model resolution from custom settings.json (orchestrator + explicit model)
local tmp_settings = vim.fn.tempname() .. '_agy_settings.json'
local sf = io.open(tmp_settings, 'w')
sf:write(vim.json.encode({
  model = 'Orchestrator (Neon)',
  orchestrator = { planner = 'Gemini Carbon (High)', executor = 'Gemini Neon (XHigh)' },
}))
sf:close()
local def_name, def_full = fix.read_default_agy_model(tmp_settings)
assert_eq(def_name, 'Orchestrator (Neon)', 'Reads default model name from settings.json')
assert_true(def_full:find('Orchestrator %(Neon%)') ~= nil and def_full:find('Gemini Carbon', 1, true) ~= nil, 'Default model display shows real model + orchestrator details')
local def_fmt = fix.format_model_display('<default>', tmp_settings)
assert_true(def_fmt:find('默认模型 · Orchestrator %(Neon%)') ~= nil, 'format_model_display formats concrete default model name')
local hdr_preview = table.concat(fix.format_runner_header_preview({ title = '测试头', cwd = '/tmp', model = 'gemini-4-neon-high', conversation_id = 'conv-123' }), '\n')
assert_true(hdr_preview:find('gemini-4-neon-high', 1, true) ~= nil and hdr_preview:find('Ctrl%+C') ~= nil, 'Header preview includes explicit model & Ctrl+C hint')
pcall(os.remove, tmp_settings)

-- 7b. Ctrl+C Interrupt Floating Sub-Window: `/model` + `<CR>` switches model & reprints header; `c` cancels; `<C-CR>` sends custom prompt!
local hdr_reprinted = nil
local sent_interrupt_text = nil
local canceled_interrupt = false
local cur_int_model = '<default>'
local float_ctx = fix.open_interrupt_prompt_float({
  title = '测试中断',
  model = cur_int_model,
  conversation_id = 'conv-ana-live',
  get_model = function()
    return cur_int_model
  end,
  on_model_selected = function(pm)
    cur_int_model = pm.id
  end,
  on_header_reprinted = function(lines, pm)
    hdr_reprinted = { lines = lines, model = pm.id }
  end,
  on_send = function(txt)
    sent_interrupt_text = txt
  end,
  on_cancel = function()
    canceled_interrupt = true
  end,
})
-- Type `/model` in float buffer and press `<CR>` -> opens model picker -> press `j` (`gemini-4-neon-high`) -> `<CR>` -> reprints header!
vim.api.nvim_buf_set_lines(float_ctx.buf, 0, -1, false, { '/model' })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)
assert_eq(vim.bo[vim.api.nvim_get_current_buf()].filetype, 'majiang_bug_model_picker', 'Typing /model + <CR> in Ctrl+C float opens model picker')
vim.api.nvim_feedkeys('j', 'x', false)
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)
assert_eq(cur_int_model, 'gemini-4-neon-high', 'Selecting model in /model switcher updates active model')
assert_true(hdr_reprinted ~= nil and hdr_reprinted.model == 'gemini-4-neon-high', 'Switching model via /model triggers header reprint')
assert_true(table.concat(hdr_reprinted.lines, '\n'):find('gemini-4-neon-high', 1, true) ~= nil, 'Reprinted header contains newly selected model')
-- Now press `c` in Normal mode to cancel float!
vim.api.nvim_feedkeys('c', 'x', false)
assert_eq(canceled_interrupt, true, 'Pressing c in Normal mode cancels Ctrl+C floating prompt')

-- Open float again, type custom prompt, hit `<C-CR>` -> triggers on_send!
local float_ctx2 = fix.open_interrupt_prompt_float({
  title = '测试中断2',
  model = cur_int_model,
  on_send = function(txt)
    sent_interrupt_text = txt
  end,
})
vim.api.nvim_buf_set_lines(float_ctx2.buf, 0, -1, false, { '请改用更稳妥的方案继续' })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-CR>', true, false, true), 'x', false)
assert_eq(sent_interrupt_text, '请改用更稳妥的方案继续', 'Pressing <C-CR> in Ctrl+C float sends typed prompt')

-- 7c. Real `:term` created by `run_in_term` has `bufhidden == 'hide'` so switching directories/buffers does NOT wipe or kill it!
fix.set_hooks({})
local real_done_ok = nil
local term_ctx = fix._run_in_term({ 'sh', '-c', 'sleep 0.25; echo ALIVE_OK' }, '后台存活测试', function(ok)
  real_done_ok = ok
end, {})
assert_true(term_ctx and vim.api.nvim_buf_is_valid(term_ctx.term_buf), 'Real :term buffer created')
assert_eq(vim.bo[term_ctx.term_buf].bufhidden, 'hide', 'Real :term buffer sets bufhidden=hide so switching dirs does not wipe it')
assert_eq(vim.bo[term_ctx.term_buf].buflisted, true, 'Real :term buffer is listed')
-- Switch current window to another directory/buffer while job runs -> term_buf stays valid & job completes with exit 0!
vim.cmd('enew')
assert_true(vim.api.nvim_buf_is_valid(term_ctx.term_buf), 'Switching away from :term buffer keeps it alive in background')
vim.wait(2000, function()
  return real_done_ok ~= nil
end, 30)
assert_eq(real_done_ok, true, 'Background :term job finished cleanly with exit 0 after buffer switch')

-- 7d. Failure reason appended to bottom of prompt file & re-opens prompt page when analysis fails!
local fail_prompt_file = vim.fs.joinpath(tmpdir, 'fail_test_prompt.md')
local ff = io.open(fail_prompt_file, 'w')
ff:write('原始分析提示词内容\n')
ff:close()
fix.append_failure_reason_to_prompt(fail_prompt_file, 'simulated network timeout (exitCode=1)')
local fcheck = io.open(fail_prompt_file, 'r')
local ftxt = fcheck:read('*a')
fcheck:close()
assert_true(ftxt:find('原始分析提示词内容', 1, true) ~= nil, 'Original prompt content preserved on failure')
assert_true(ftxt:find('> ❌ 执行失败', 1, true) ~= nil and ftxt:find('simulated network timeout', 1, true) ~= nil, 'Failure reason appended to the very end of prompt file')

-- Cleanup lock & temp files
fix.release_lock()
assert_eq(vim.fn.filereadable(tmplock), 0, 'Lock file cleanly removed on release_lock')
pcall(os.remove, tmpexit)
mb.stop_timers()

-- ============================================================
-- 8. Verify `majiang bug fix` Automatic Mode By Submission Page:
--    8a. Default (`verify_after_plan = false`): Zero user confirmation, pulls by submission page, fixes page-by-page & auto-exits!
--    8b. `--verify` (`verify_after_plan = true`): Shows Bug List Page w/ ALL bugs after each PLAN, jumps to game screen (`?bugId=<id>&jumpScene=1`) & in-game list (`?bugCenter=1`), supports `n` follow-up refine & `y` continue -> auto-exit!
-- ============================================================
local auto_tmpdir = vim.fn.tempname() .. '_majiang_auto_fix_spec'
local auto_lock = vim.fn.tempname() .. '_auto_fix.lock.json'
local auto_exit = vim.fn.tempname() .. '_auto_fix_exit.json'
vim.fn.mkdir(auto_tmpdir, 'p')

local auto_bugs = {
  [301] = {
    id = 301,
    revision = 1,
    title = '仓库穿戴卡住',
    description = '仓库界面点击穿戴无反应',
    severity = 'block_progress',
    status = 'open',
    gameMode = 'hub',
    stage = 0,
    submitPage = 'dungeon_hub_stash',
    submitPageLabel = '将门遗迹·仓库备战',
    deviceInfo = { bugScene = { mode = 'hub', subPage = 'stash', screenId = 'dungeon_hub_stash' } },
    playerDeleted = false,
    unreadForAdmin = 1,
    updatedAt = 5000,
    createdAt = 1000,
    messages = {
      { id = 31, senderName = '玩家甲', senderRole = 'player', audience = 'user', content = '仓库必现', createdAt = 2000 },
    },
  },
  [302] = {
    id = 302,
    revision = 1,
    title = '第3层怪物卡墙',
    description = '局内第3层右上角卡墙',
    severity = 'unfriendly_ux',
    status = 'waiting_fix',
    gameMode = 'dungeon',
    stage = 3,
    submitPage = 'dungeon_play',
    submitPageLabel = '将门遗迹·局内探索',
    deviceInfo = { bugScene = { mode = 'dungeon', stage = 3, screenId = 'dungeon_play' } },
    playerDeleted = false,
    unreadForAdmin = 0,
    updatedAt = 6000,
    createdAt = 1100,
    messages = {},
  },
  [303] = {
    id = 303,
    revision = 2,
    title = '已验收历史工单（验证列表页应同时展示全部Bug）',
    description = '主界面历史记录',
    severity = 'unfriendly_ux',
    status = 'verified',
    gameMode = 'menu',
    stage = 0,
    submitPage = 'menu',
    submitPageLabel = '主界面',
    playerDeleted = false,
    unreadForAdmin = 0,
    updatedAt = 1500,
    createdAt = 800,
    messages = {},
  },
}

local function make_auto_summary(b)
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
    gameMode = b.gameMode,
    stage = b.stage,
    submitPage = b.submitPage,
    submitPageLabel = b.submitPageLabel,
    deviceInfo = b.deviceInfo,
    playerDeleted = b.playerDeleted,
    unreadForAdmin = b.unreadForAdmin,
    updatedAt = b.updatedAt,
    createdAt = b.createdAt,
  }
end

local auto_http_calls = {}
local function auto_mock_http(method, url_path, body, cb)
  table.insert(auto_http_calls, { method = method, path = url_path, body = vim.deepcopy(body) })
  if url_path:match('^/api/bugs/list') then
    local out = {}
    for _, sb in pairs(auto_bugs) do
      table.insert(out, make_auto_summary(sb))
    end
    cb({ ok = true, status = 200, data = { ok = true, bugs = out, deletedIds = {}, rev = 20 } })
    return
  end
  if url_path:match('^/api/bugs/batch%-detail') then
    local items = {}
    for _, id in ipairs((body and body.ids) or {}) do
      local sb = auto_bugs[id]
      if sb then
        table.insert(items, { bug = make_auto_summary(sb), messages = vim.deepcopy(sb.messages) })
      end
    end
    cb({ ok = true, status = 200, data = { ok = true, items = items } })
    return
  end
  if url_path:match('^/api/bugs/pages') then
    local pages = {}
    if auto_bugs[301].status == 'open' or auto_bugs[301].status == 'waiting_fix' or auto_bugs[301].status == 'in_progress' then
      table.insert(pages, {
        submitPage = 'dungeon_hub_stash',
        submitPageLabel = '将门遗迹·仓库备战',
        count = 1,
        bugIds = { 301 },
        latestUpdatedAt = 5000,
      })
    end
    if auto_bugs[302].status == 'open' or auto_bugs[302].status == 'waiting_fix' or auto_bugs[302].status == 'in_progress' then
      table.insert(pages, {
        submitPage = 'dungeon_play',
        submitPageLabel = '将门遗迹·局内探索',
        count = 1,
        bugIds = { 302 },
        latestUpdatedAt = 6000,
      })
    end
    cb({ ok = true, status = 200, data = { ok = true, rev = 20, totalBugs = #pages, pages = pages } })
    return
  end
  if url_path:match('^/api/bugs/by%-page') then
    local pg = body and body.submitPage
    local items = {}
    for _, sb in pairs(auto_bugs) do
      if sb.submitPage == pg and (sb.status == 'open' or sb.status == 'waiting_fix' or sb.status == 'in_progress') then
        table.insert(items, { bug = make_auto_summary(sb), messages = vim.deepcopy(sb.messages) })
      end
    end
    table.sort(items, function(a, b) return a.bug.id < b.bug.id end)
    cb({ ok = true, status = 200, data = { ok = true, rev = 20, totalBugs = #items, items = items } })
    return
  end
  if url_path:match('^/api/bugs/batch%-status') then
    local updated = {}
    for _, id in ipairs((body and body.ids) or {}) do
      if auto_bugs[id] then
        auto_bugs[id].status = body.action
        auto_bugs[id].revision = (auto_bugs[id].revision or 1) + 1
        table.insert(updated, id)
      end
    end
    cb({ ok = true, status = 200, data = { ok = true, action = body.action, updatedIds = updated, failedIds = {}, rev = 30 } })
    return
  end
  cb({ ok = false, status = 404, data = nil })
end

-- 8a. Default Automatic Mode (`verify_after_plan = false`): ZERO user confirmation, fixes page 1 -> page 2 -> auto-quits!
local auto_term_runs = {}
local auto_quit_count = 0
fix.set_hooks({
  get_prompt_fn = function(_, name)
    return '【AUTO_PROMPT:' .. tostring(name) .. '】'
  end,
  quit_fn = function()
    auto_quit_count = auto_quit_count + 1
  end,
  run_term_fn = function(cmd_list, title, on_done)
    table.insert(auto_term_runs, { title = title, cmd = cmd_list })
    if title:find('调研分析', 1, true) then
      if title:find('仓库备战', 1, true) then
        write_out_json(cmd_list, {
          ok = true,
          conversationId = 'conv-auto-stash',
          status = 'SUCCESS',
          response = '# PLAN 1 修复仓库穿戴卡住\n## 原因\n事件未解绑\n## 修改计划\n1. 修复穿戴\n## 验收\n穿戴正常\n## 回复\n### BUGID 301\n已修复仓库穿戴！',
        })
      else
        write_out_json(cmd_list, {
          ok = true,
          conversationId = 'conv-auto-play',
          status = 'SUCCESS',
          response = '# PLAN 1 修复第3层卡墙\n## 原因\n碰撞盒偏大\n## 修改计划\n1. 修正碰撞\n## 验收\n走位顺畅\n## 回复\n### BUGID 302\n已修复第3层卡墙！',
        })
      end
    else
      local cid = extract_flag(cmd_list, '--conversation') or 'conv-auto-fix'
      write_out_json(cmd_list, { ok = true, conversationId = cid, status = 'SUCCESS', response = '已完成自动修复与双端编译提交！' })
    end
    on_done(true, 0)
  end,
})

mb.open_auto_fix({
  dir = auto_tmpdir,
  lock_path = auto_lock,
  exit_info_file = auto_exit,
  verify_after_plan = false,
  web_base = 'http://localhost:7567',
  repo_root = '/Users/suremoon/workspace/majiang',
  http_fn = auto_mock_http,
})

assert_eq(auto_quit_count, 1, '8a: Default auto_fix automatically exits immediately after fixing all pages without user input')
assert_eq(#auto_term_runs, 4, '8a: Ran exactly 4 agy tasks (Page1 analysis + Page1 PLAN1 + Page2 analysis + Page2 PLAN1, zero snapshots)')
assert_eq(auto_bugs[301].status, 'pending_verify', '8a: Page 1 bug #301 transitioned to pending_verify')
assert_eq(auto_bugs[302].status, 'pending_verify', '8a: Page 2 bug #302 transitioned to pending_verify')
local auto_ef = io.open(auto_exit, 'r')
local auto_exit_json = vim.json.decode(auto_ef:read('*a'))
auto_ef:close()
assert_eq(auto_exit_json.mode, 'auto_fix', '8a: exit_info records mode=auto_fix')
assert_eq(auto_exit_json.completed, true, '8a: exit_info records completed=true')
assert_eq(auto_exit_json.totalPages, 2, '8a: exit_info records totalPages=2')
assert_eq(auto_exit_json.completedPages, 2, '8a: exit_info records completedPages=2')
assert_eq(auto_exit_json.completedPlans, 2, '8a: exit_info records completedPlans=2')
assert_eq(#auto_exit_json.pageSessions, 2, '8a: exit_info records 2 pageSessions')

-- 8b. `--verify` Mode (`verify_after_plan = true`): After each PLAN, opens Bug List Page with ALL bugs (#301, #302, #303),
--     supports jumping to corresponding game screen (`[查看游戏中表现]`), opening in-game bug list (`[打开游戏内Bug列表]`),
--     `n` follow-up refinement, and `y` continuing until final PLAN -> auto-exit!
auto_bugs[301].status = 'open'
auto_bugs[302].status = 'waiting_fix'
auto_term_runs = {}
auto_quit_count = 0
local verify_opened_urls = {}
pcall(os.remove, auto_exit)

mb.open_auto_fix({
  dir = auto_tmpdir,
  lock_path = auto_lock,
  exit_info_file = auto_exit,
  verify_after_plan = true,
  web_base = 'http://localhost:7567',
  repo_root = '/Users/suremoon/workspace/majiang',
  http_fn = auto_mock_http,
  open_url_fn = function(u)
    table.insert(verify_opened_urls, u)
  end,
})

-- Must NOT have quit yet! Must be paused on Verification Bug List Page after Page 1 PLAN 1!
assert_eq(auto_quit_count, 0, '8b: --verify pauses after Page 1 PLAN 1 instead of auto-exiting immediately')
local vbuf1 = vim.api.nvim_get_current_buf()
assert_eq(vim.b[vbuf1].majiang_bug_kind, 'index', '8b: --verify opens the Bug List Page buffer')
local vlines1 = vim.api.nvim_buf_get_lines(vbuf1, 0, -1, false)
local vtext1 = table.concat(vlines1, '\n')
assert_true(vlines1[1]:find('%[验证通过·继续下一项%]') ~= nil, '8b: Verification Bug List top bar shows [验证通过·继续下一项]')
assert_true(vlines1[1]:find('%[有问题·继续改进%]') ~= nil, '8b: Verification Bug List top bar shows [有问题·继续改进]')
assert_true(vlines1[1]:find('%[打开游戏内Bug列表%]') ~= nil, '8b: Verification Bug List top bar shows [打开游戏内Bug列表]')
-- ALL bugs (#301, #302, #303) MUST be present in the Verification Bug List Page!
assert_true(vtext1:find('#301%[', 1, false) ~= nil and vtext1:find('#302%[', 1, false) ~= nil and vtext1:find('#303%[', 1, false) ~= nil, '8b: Verification Bug List Page contains ALL bugs (#301, #302, #303)')

-- Test jumping directly to #301's corresponding game screen via <CR> on [查看游戏中表现]!
local r301_status = nil
for i, l in ipairs(vlines1) do
  if l:match('^#301%[') then
    r301_status = i + 1
    break
  end
end
assert_true(r301_status ~= nil, '8b: Found #301 status row in Verification Bug List Page')
local jump301_col = vlines1[r301_status]:find('[查看游戏中表现]', 1, true)
vim.api.nvim_win_set_cursor(0, { r301_status, jump301_col })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)
assert_eq(verify_opened_urls[#verify_opened_urls], 'http://localhost:7567/?bugId=301&jumpScene=1', '8b: Clicking [查看游戏中表现] on Verification Bug List jumps straight to corresponding game screen')

-- Test clicking [打开游戏内Bug列表] on row 1 -> opens http://localhost:7567/?bugCenter=1
local ingame_col = vlines1[1]:find('[打开游戏内Bug列表]', 1, true)
vim.api.nvim_win_set_cursor(0, { 1, ingame_col })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<CR>', true, false, true), 'x', false)
assert_eq(verify_opened_urls[#verify_opened_urls], 'http://localhost:7567/?bugCenter=1', '8b: Clicking [打开游戏内Bug列表] opens ?bugCenter=1')

-- Test pressing `n` to refine Page 1 PLAN 1 -> writes follow-up under ### 继续改进 -> <C-CR> runs follow-up & returns to Verification Bug List Page!
vim.api.nvim_feedkeys('n', 'x', false)
local refine_buf = vim.api.nvim_get_current_buf()
local ref_lines = vim.api.nvim_buf_get_lines(refine_buf, 0, -1, false)
assert_true(table.concat(ref_lines, '\n'):find('### 继续改进', 1, true) ~= nil, '8b: Pressing n opens plan output with ### 继续改进')
vim.api.nvim_buf_set_lines(refine_buf, #ref_lines, #ref_lines, false, { '穿戴后请同步刷新战力角标' })
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<C-CR>', true, false, true), 'x', false)
assert_true(auto_term_runs[#auto_term_runs].title:find('验证重修', 1, true) ~= nil, '8b: Submitting refine text runs follow-up agy fix')
assert_eq(extract_flag(auto_term_runs[#auto_term_runs].cmd, '--conversation'), 'conv-auto-stash', '8b: Follow-up reuses Page 1 conversation ID')
assert_eq(vim.b[vim.api.nvim_get_current_buf()].majiang_bug_kind, 'index', '8b: After follow-up fix completes, returns right back to Verification Bug List Page')

-- Press `y` on Page 1 PLAN 1 Verification Bug List -> advances automatically to Page 2 (`dungeon_play`), runs analysis + PLAN 1, and pauses on Page 2 Verification Bug List!
vim.api.nvim_feedkeys('y', 'x', false)
assert_eq(auto_quit_count, 0, '8b: After Page 1 verified, runs Page 2 and pauses for Page 2 PLAN 1 verification')
local vtext2 = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
assert_true(vtext2:find('提交页 2/2「将门遗迹·局内探索」', 1, true) ~= nil, '8b: Progress bar now shows Submission Page 2/2')

-- Press `y` on final PLAN -> all pages complete -> automatically quits Neovim!
vim.api.nvim_feedkeys('y', 'x', false)
assert_eq(auto_quit_count, 1, '8b: Pressing y on final PLAN verification automatically exits Neovim!')

pcall(os.remove, auto_exit)
pcall(os.remove, auto_lock)
vim.fn.delete(auto_tmpdir, 'rf')
vim.fn.delete(tmpdir, 'rf')
print('majiang_bug_fix_spec: ALL CHECKS PASSED!')
