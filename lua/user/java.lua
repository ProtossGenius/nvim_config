local uv = vim.uv or vim.loop
local project = require('user.project')

local M = {}

local java_markers = {
  'pom.xml',
  'mvnw',
  'build.gradle',
  'build.gradle.kts',
  'settings.gradle',
  'settings.gradle.kts',
  'gradlew',
}

local function runtime_scan_patterns()
  local home = vim.fn.expand('~')
  local data_dir = vim.fn.stdpath('data')
  return {
    '/Library/Java/JavaVirtualMachines/*/Contents/Home',
    '/opt/homebrew/Cellar/openjdk*/*/libexec/openjdk.jdk/Contents/Home',
    '/opt/homebrew/opt/openjdk*/libexec/openjdk.jdk/Contents/Home',
    '/usr/lib/jvm/*',
    home .. '/.sdkman/candidates/java/*',
    home .. '/.jdks/*/Contents/Home',
    home .. '/.jdks/*',
    vim.fs.joinpath(data_dir, 'nvim-java', 'packages', 'openjdk', '*', 'jdk-*', 'Contents', 'Home'),
    vim.fs.joinpath(data_dir, 'nvim-java', 'packages', 'openjdk', '*', 'jdk-*'),
  }
end

local state

local function fs_stat(path)
  return path and path ~= '' and uv.fs_stat(path) or nil
end

local function is_dir(path)
  local stat = fs_stat(path)
  return stat and stat.type == 'directory' or false
end

local function is_file(path)
  local stat = fs_stat(path)
  return stat and stat.type == 'file' or false
end

local function read_file_lines(path, max_lines)
  local ok, lines
  if max_lines then
    ok, lines = pcall(vim.fn.readfile, path, '', max_lines)
  else
    ok, lines = pcall(vim.fn.readfile, path)
  end
  if not ok or type(lines) ~= 'table' then
    return {}
  end
  return lines
end

local function runtime_name(major)
  if major == 8 then
    return 'JavaSE-1.8'
  end
  return 'JavaSE-' .. major
end

local function major_from_version(version)
  if not version or version == '' then
    return nil
  end
  local major = version:match('^(%d+)')
  if major == '1' then
    major = version:match('^1%.(%d+)')
  end
  return tonumber(major)
end

local function version_from_release(java_home)
  local release_file = vim.fs.joinpath(java_home, 'release')
  if not is_file(release_file) then
    return nil
  end
  for _, line in ipairs(read_file_lines(release_file, 40)) do
    local version = line:match('^JAVA_VERSION="([^"]+)"')
    if version then
      return version
    end
  end
end

local function major_from_path(java_home)
  local match = java_home:match('openjdk@(%d+)')
    or java_home:match('corretto%-(%d+)')
    or java_home:match('temurin%-(%d+)')
    or java_home:match('java%-(%d+)')
    or java_home:match('jdk%-(%d+)')
    or java_home:match('zulu%-(%d+)')
  return match and tonumber(match) or nil
end

local function add_runtime(runtimes, seen, java_home, opts)
  opts = opts or {}
  if not java_home or java_home == '' then
    return
  end

  java_home = vim.fs.normalize(java_home)
  if not is_dir(java_home) or seen[java_home] then
    return
  end

  local java_bin = vim.fs.joinpath(java_home, 'bin', 'java')
  if vim.fn.executable(java_bin) == 0 and not is_file(vim.fs.joinpath(java_home, 'release')) then
    return
  end

  local version = opts.version or version_from_release(java_home)
  local major = major_from_version(version) or major_from_path(java_home)
  if not major then
    return
  end

  seen[java_home] = true
  table.insert(runtimes, {
    name = runtime_name(major),
    path = java_home,
    default = false,
    _major = major,
    _preferred = opts.preferred or false,
  })
end

local function detect_java_runtimes()
  local runtimes = {}
  local seen = {}

  if vim.env.JAVA_HOME and vim.env.JAVA_HOME ~= '' then
    add_runtime(runtimes, seen, vim.env.JAVA_HOME, { preferred = true })
  end

  if vim.fn.has('mac') == 1 and vim.fn.executable('/usr/libexec/java_home') == 1 then
    local proc = vim.system({ '/usr/libexec/java_home', '-V' }, { text = true }):wait()
    local output = table.concat({ proc.stderr or '', proc.stdout or '' }, '\n')
    for line in output:gmatch('[^\r\n]+') do
      local version, path = line:match('%s+([%d%.%+_%-]+)[^/]- (/.+)$')
      if path then
        add_runtime(runtimes, seen, path, { version = version })
      end
    end
  end

  for _, pattern in ipairs(runtime_scan_patterns()) do
    for _, path in ipairs(vim.fn.glob(pattern, true, true)) do
      if path ~= '' then
        add_runtime(runtimes, seen, path)
      end
    end
  end

  table.sort(runtimes, function(left, right)
    if left._preferred ~= right._preferred then
      return left._preferred
    end
    if left._major ~= right._major then
      return left._major < right._major
    end
    return left.path < right.path
  end)

  -- Deduplicate by execution environment name (prefer preferred / higher patch path)
  local by_name = {}
  local deduped = {}
  for _, rt in ipairs(runtimes) do
    local existing_idx = by_name[rt.name]
    if not existing_idx then
      by_name[rt.name] = #deduped + 1
      table.insert(deduped, rt)
    elseif rt._preferred and not deduped[existing_idx]._preferred then
      deduped[existing_idx] = rt
    end
  end
  runtimes = deduped

  -- Map missing standard execution environments (JavaSE-17 / 11 / 1.8) to the highest available JDK
  -- ONLY when that execution environment is not natively installed.
  local highest_major = 0
  local highest_path = nil
  for _, rt in ipairs(runtimes) do
    if rt._major and rt._major > highest_major then
      highest_major = rt._major
      highest_path = rt.path
    end
  end

  if highest_path then
    for _, std_env in ipairs({ 'JavaSE-17', 'JavaSE-11', 'JavaSE-1.8' }) do
      if not by_name[std_env] then
        table.insert(runtimes, {
          name = std_env,
          path = highest_path,
          default = false,
          _major = highest_major,
          _synthetic = true,
        })
      end
    end
  end

  return runtimes
end

local function pick_default_runtime(runtimes)
  for _, rt in ipairs(runtimes) do
    if rt._preferred and not rt._synthetic then
      return rt
    end
  end
  local best = nil
  for _, rt in ipairs(runtimes) do
    if not rt._synthetic then
      best = rt
    end
  end
  return best or runtimes[#runtimes]
end

local function get_state()
  if state then
    return state
  end

  local runtimes = detect_java_runtimes()
  local default_runtime = pick_default_runtime(runtimes)
  if default_runtime then
    default_runtime.default = true
  end

  state = {
    runtimes = runtimes,
    default_runtime = default_runtime,
    projects = {},
  }
  return state
end

function M.get_runtimes()
  local current = get_state()
  local list = {}
  for _, rt in ipairs(current.runtimes) do
    if not rt._synthetic then
      table.insert(list, rt)
    end
  end
  return #list > 0 and list or current.runtimes
end

function M.set_default_runtime(choice)
  if not choice then
    return false
  end
  local current = get_state()
  local matched = nil
  for _, rt in ipairs(current.runtimes) do
    local is_match = (type(choice) == 'table' and rt.path == choice.path and rt.name == choice.name)
      or (type(choice) == 'string' and (rt.name == choice or rt.path == choice))
    if is_match then
      rt.default = true
      matched = rt
    else
      rt.default = false
    end
  end
  if not matched then
    return false
  end
  current.default_runtime = matched

  local updated_cfg = M.jdtls_config(require('user.lsp').jdtls_settings())
  for _, client in ipairs(vim.lsp.get_clients({ name = 'jdtls' })) do
    client.config.settings = vim.tbl_deep_extend('force', client.config.settings or {}, updated_cfg.settings)
    pcall(function()
      client:notify('workspace/didChangeConfiguration', { settings = client.config.settings })
    end)
  end
  return true
end

local function is_java_project_dir(dir)
  if not dir or dir == '' then
    return false
  end
  for _, marker in ipairs(java_markers) do
    if is_file(vim.fs.joinpath(dir, marker)) then
      return true
    end
  end
  return false
end

local function is_java_aggregator_dir(dir, child_dir)
  if not dir or dir == '' or not is_dir(dir) then
    return false
  end
  if is_file(vim.fs.joinpath(dir, 'settings.gradle')) or is_file(vim.fs.joinpath(dir, 'settings.gradle.kts')) then
    return true
  end
  local pom = vim.fs.joinpath(dir, 'pom.xml')
  if is_file(pom) then
    local content = table.concat(read_file_lines(pom, 200), '\n')
    if content:find('<modules>', 1, true) or content:find('<packaging>%s*pom%s*</packaging>') then
      return true
    end
    if child_dir then
      local child_pom = vim.fs.joinpath(child_dir, 'pom.xml')
      if is_file(child_pom) then
        local child_content = table.concat(read_file_lines(child_pom, 120), '\n')
        if child_content:find('<parent>', 1, true) then
          return true
        end
      end
    end
  end
  return false
end

local function find_topmost_java_root(start_dir, boundary)
  local current = vim.fs.normalize(start_dir)
  boundary = boundary and vim.fs.normalize(boundary) or nil

  if boundary and current:sub(1, #boundary) ~= boundary then
    boundary = nil
  end

  local topmost = nil
  while current and current ~= '' do
    if is_java_project_dir(current) then
      topmost = current
    end

    if boundary and current == boundary then
      break
    end
    if current == '/' or current == '.' then
      break
    end

    local parent = vim.fs.dirname(current)
    if not parent or parent == current then
      break
    end

    -- Without an explicit repo boundary (.root / .proj / .git), only climb above a Java root
    -- when the parent directory is an actual multi-module Maven/Gradle aggregator.
    if not boundary and topmost then
      if not is_java_aggregator_dir(parent, current) then
        break
      end
    end

    current = parent
  end

  -- Even if we stopped at boundary, check if an immediate parent outside boundary is a Maven/Gradle aggregator
  -- (for example when a submodule has its own marker or no .git exists yet).
  while topmost do
    local parent = vim.fs.dirname(topmost)
    if not parent or parent == topmost or parent == '/' then
      break
    end
    if is_java_aggregator_dir(parent, topmost) then
      topmost = parent
    else
      break
    end
  end

  return topmost
end

local function resolve_java_root_for_path(raw_path)
  if not raw_path or raw_path == '' then
    return nil
  end
  local norm = vim.fs.normalize(raw_path)
  local start_dir = is_file(norm) and vim.fs.dirname(norm) or norm
  if not is_dir(start_dir) then
    local parent = vim.fs.dirname(norm)
    if is_dir(parent) then
      start_dir = parent
    else
      return nil
    end
  end

  local repo_boundary = vim.fs.root(start_dir, { '.root', '.proj', '.git' })
  local initial_cwd = _G.initial_cwd and vim.fs.normalize(_G.initial_cwd) or nil
  if initial_cwd and start_dir:sub(1, #initial_cwd) == initial_cwd and is_java_project_dir(initial_cwd) then
    if not repo_boundary or initial_cwd:sub(1, #repo_boundary) ~= repo_boundary or #initial_cwd < #repo_boundary then
      repo_boundary = initial_cwd
    end
  end

  return find_topmost_java_root(start_dir, repo_boundary)
end

local function project_root(path_or_bufnr)
  local path
  if type(path_or_bufnr) == 'string' then
    path = path_or_bufnr
  elseif type(path_or_bufnr) == 'number' then
    path = vim.api.nvim_buf_get_name(path_or_bufnr)
  else
    path = vim.api.nvim_buf_get_name(0)
  end

  if path and path ~= '' and not path:match('^%a+://') then
    local resolved = resolve_java_root_for_path(path)
    if resolved then
      return resolved
    end
  end

  -- Fallback for unbacked buffers or system temp anchors (e.g. /tmp/something_autostart.java)
  local fallback_cwd = _G.initial_cwd or vim.fn.getcwd()
  local cwd_java_root = resolve_java_root_for_path(fallback_cwd)
  if cwd_java_root then
    return cwd_java_root
  end

  return project.root(path_or_bufnr)
end

M.project_root = project_root

local function compare_version_str(a, b)
  local pa = vim.split(a or '', '[^%d]+', { trimempty = true })
  local pb = vim.split(b or '', '[^%d]+', { trimempty = true })
  local len = math.max(#pa, #pb)
  for i = 1, len do
    local na = tonumber(pa[i]) or 0
    local nb = tonumber(pb[i]) or 0
    if na ~= nb then
      return na < nb
    end
  end
  return false
end

function M.resolve_lombok_jar()
  local home = vim.fn.expand('~')
  local data_dir = vim.fn.stdpath('data')
  local lombok_jar = ''

  local lombok_m2_files = vim.fn.glob(home .. '/.m2/repository/org/projectlombok/lombok/*/lombok-*.jar', true, true)
  local best_ver = nil
  for _, candidate in ipairs(lombok_m2_files) do
    local filename = vim.fn.fnamemodify(candidate, ':t')
    if not filename:match('%-sources%.jar$')
      and not filename:match('%-javadoc%.jar$')
      and not filename:match('%-tests%.jar$')
    then
      local ver = filename:match('^lombok%-([%d%.]+)%.') or ''
      if lombok_jar == '' or compare_version_str(best_ver, ver) then
        lombok_jar = candidate
        best_ver = ver
      end
    end
  end

  if lombok_jar ~= '' then
    return lombok_jar
  end

  for _, mason_lombok in ipairs({
    vim.fs.joinpath(data_dir, 'mason', 'share', 'jdtls', 'lombok.jar'),
    vim.fs.joinpath(data_dir, 'mason', 'packages', 'jdtls', 'lombok.jar'),
  }) do
    if is_file(mason_lombok) then
      return mason_lombok
    end
  end

  local fallback_path = vim.fs.joinpath(data_dir, 'lombok.jar')
  if not is_file(fallback_path) then
    vim.notify('Downloading Lombok jar for JDTLS...', vim.log.levels.INFO)
    vim.fn.mkdir(data_dir, 'p')
    vim.fn.system({
      'curl', '-sL',
      '--connect-timeout', '3',
      '--max-time', '10',
      'https://repo1.maven.org/maven2/org/projectlombok/lombok/1.18.34/lombok-1.18.34.jar',
      '-o', fallback_path,
    })
  end
  return is_file(fallback_path) and fallback_path or ''
end

function M.resolve_jdtls_bundles()
  local bundles = {}
  local mason_path = vim.fs.joinpath(vim.fn.stdpath('data'), 'mason', 'packages')

  local debug_bundles = vim.fn.glob(mason_path .. '/java-debug-adapter/extension/server/com.microsoft.java.debug.plugin-*.jar', true, true)
  for _, bundle in ipairs(debug_bundles) do
    if bundle ~= '' then
      table.insert(bundles, bundle)
    end
  end

  local test_bundles = vim.fn.glob(mason_path .. '/java-test/extension/server/*.jar', true, true)
  for _, bundle in ipairs(test_bundles) do
    if bundle ~= '' then
      table.insert(bundles, bundle)
    end
  end

  return bundles, #debug_bundles > 0
end

function M.workspace_dir_for_root(root_dir)
  local norm_root = vim.fs.normalize(root_dir)
  local project_name = vim.fn.fnamemodify(norm_root, ':t')
  local hash = vim.fn.sha256(norm_root):sub(1, 8)
  return vim.fs.joinpath(vim.fn.stdpath('data'), 'jdtls-workspace', project_name .. '-' .. hash)
end

local function runtime_settings_entry(runtime)
  return {
    name = runtime.name,
    path = runtime.path,
    default = runtime.default or nil,
  }
end

function M.jdtls_config(base_settings)
  local current = get_state()
  local settings = vim.deepcopy(base_settings or {})
  local maven_settings = vim.fs.joinpath(vim.fn.expand('~'), '.m2', 'settings.xml')

  settings = vim.tbl_deep_extend('force', {
    java = {
      autobuild = { enabled = true },
      signatureHelp = { enabled = true },
      contentProvider = { preferred = 'fernflower' },
      eclipse = { downloadSources = true },
      maven = { downloadSources = true, updateSnapshots = true },
      configuration = {
        updateBuildConfiguration = 'automatic',
      },
      completion = {
        favoriteStaticMembers = {
          'org.hamcrest.MatcherAssert.assertThat',
          'org.hamcrest.Matchers.*',
          'org.hamcrest.CoreMatchers.*',
          'org.junit.jupiter.api.Assertions.*',
          'java.util.Objects.requireNonNull',
          'java.util.Objects.requireNonNullElse',
          'org.mockito.Mockito.*',
        },
        filteredTypes = {
          'com.sun.*',
          'sun.*',
          'jdk.*',
          'org.graalvm.*',
          'oracle.*',
        },
      },
      sources = {
        organizeImports = {
          starThreshold = 9999,
          staticStarThreshold = 9999,
        },
      },
      codeGeneration = {
        toString = {
          template = '${object.className}[#${member.name()}=${member.value}, ${otherMembers}]',
        },
        useBlocks = true,
      },
    },
  }, settings)

  if #current.runtimes > 0 then
    settings.java.configuration = settings.java.configuration or {}
    settings.java.configuration.runtimes = vim.tbl_map(runtime_settings_entry, current.runtimes)
  end

  if is_file(maven_settings) then
    settings.java.import = settings.java.import or {}
    settings.java.import.maven = settings.java.import.maven or {}
    settings.java.import.maven.userSettings = maven_settings
  end

  return {
    settings = settings,
  }
end

local function scan_for_java_file(dir, current_depth, max_depth)
  current_depth = current_depth or 1
  max_depth = max_depth or 12
  if current_depth > max_depth then
    return nil
  end

  local handle = uv.fs_scandir(dir)
  if not handle then
    return nil
  end

  local ignore_dirs = {
    ['.git'] = true,
    ['node_modules'] = true,
    ['build'] = true,
    ['target'] = true,
    ['.gradle'] = true,
    ['.idea'] = true,
    ['.settings'] = true,
    ['bin'] = true,
    ['.local'] = true,
    ['.cache'] = true,
    ['.mybatis-xml-nvim'] = true,
  }

  local subdirs = {}
  while true do
    local name, ftype = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if ftype == 'directory' then
      if not ignore_dirs[name] then
        table.insert(subdirs, vim.fs.joinpath(dir, name))
      end
    elseif (ftype == 'file' or ftype == 'link') and name:match('%.java$') then
      return vim.fs.joinpath(dir, name)
    end
  end

  table.sort(subdirs)
  for _, subdir in ipairs(subdirs) do
    local found = scan_for_java_file(subdir, current_depth + 1, max_depth)
    if found then
      return found
    end
  end

  return nil
end

local function first_java_file(root)
  for _, candidate_root in ipairs({
    vim.fs.joinpath(root, 'src', 'main', 'java'),
    vim.fs.joinpath(root, 'src', 'test', 'java'),
  }) do
    if is_dir(candidate_root) then
      local matches = vim.fs.find(function(name)
        return name:match('%.java$') ~= nil
      end, {
        path = candidate_root,
        type = 'file',
        limit = 1,
      })
      if #matches > 0 then
        return vim.fs.normalize(matches[1])
      end
    end
  end

  return scan_for_java_file(root, 1, 12)
end

local function client_root(client)
  if client.config and client.config.root_dir and client.config.root_dir ~= '' then
    return vim.fs.normalize(client.config.root_dir)
  end
  if client.workspace_folders and client.workspace_folders[1] and client.workspace_folders[1].uri then
    return vim.fs.normalize(vim.uri_to_fname(client.workspace_folders[1].uri))
  end
end

local function jdtls_client_for_root(root)
  local normalized_root = vim.fs.normalize(root)
  for _, client in ipairs(vim.lsp.get_clients({ name = 'jdtls' })) do
    if client_root(client) == normalized_root then
      return client
    end
  end
end

local function java_buffer_for_root(root)
  local normalized_root = vim.fs.normalize(root)
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].buftype == '' then
      local path = vim.api.nvim_buf_get_name(bufnr)
      if path ~= '' and path:sub(-5) == '.java' and project_root(path) == normalized_root then
        return bufnr
      end
    end
  end
end

function M.ensure_project_jdtls(root, opts)
  opts = opts or {}
  root = project_root(root or vim.fn.getcwd())
  if not root or not is_java_project_dir(root) then
    return false
  end
  if jdtls_client_for_root(root) then
    return true
  end

  local current = get_state()
  local project_state = current.projects[root] or {}
  current.projects[root] = project_state

  local existing_java_bufnr = java_buffer_for_root(root)
  if existing_java_bufnr and not opts.force then
    project_state.bufnr = existing_java_bufnr
    project_state.anchor = vim.api.nvim_buf_get_name(existing_java_bufnr)
    if not project_state.pending_retry then
      project_state.pending_retry = true
      vim.defer_fn(function()
        project_state.pending_retry = false
        if not jdtls_client_for_root(root) then
          M.ensure_project_jdtls(root, { force = true })
        end
      end, 1500)
    end
    return true
  end

  if project_state.starting then
    return false
  end

  project_state.anchor = project_state.anchor or first_java_file(root)
  if not project_state.anchor then
    -- Empty Java project skeleton with pom.xml/build.gradle but no .java files yet
    project_state.anchor = vim.fs.normalize(vim.fn.tempname() .. '_autostart.java')
  end

  project_state.starting = true
  vim.schedule(function()
    local bufnr = existing_java_bufnr or project_state.bufnr
    if not bufnr or bufnr <= 0 or not vim.api.nvim_buf_is_valid(bufnr) then
      bufnr = vim.fn.bufadd(project_state.anchor)
      project_state.bufnr = bufnr
    end

    vim.fn.bufload(bufnr)
    vim.bo[bufnr].bufhidden = 'hide'
    vim.bo[bufnr].buflisted = false
    if vim.bo[bufnr].filetype ~= 'java' then
      vim.bo[bufnr].filetype = 'java'
    end

    vim.defer_fn(function()
      project_state.starting = false
    end, 200)
  end)

  return true
end

-- ============================================================================
-- MyBatis Mapper Pair Helpers
-- ============================================================================

function M.jump_mapper_pair(open_cmd)
  require('mybatis-xml.jump.mapper_pair').jump_mapper_pair(open_cmd)
end

function M.is_mapper_buffer(bufnr)
  local ok, mapper_pair = pcall(require, 'mybatis-xml.jump.mapper_pair')
  return ok and mapper_pair.is_mapper_buffer(bufnr) or false
end

local function is_potential_mapper_buffer(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) or vim.bo[bufnr].buftype ~= '' then
    return false
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == '' then
    return false
  end
  local basename = vim.fn.fnamemodify(name, ':t')
  local filetype = vim.bo[bufnr].filetype
  if filetype == 'java' then
    return basename:match('Mapper%.java$') ~= nil
  end
  if filetype == 'xml' then
    return basename:match('%.xml$') ~= nil
  end
  return false
end

function M.attach_mapper_keymaps(bufnr)
  if not is_potential_mapper_buffer(bufnr) then
    return
  end
  require('mybatis-xml.jump.mapper_pair').attach_mapper_keymaps(bufnr)
end

function M.resolve_mapper_xml(bufnr)
  return require('mybatis-xml.jump.mapper_pair').resolve_mapper_xml(bufnr)
end

function M.resolve_mapper_java(bufnr)
  return require('mybatis-xml.jump.mapper_pair').resolve_mapper_java(bufnr)
end

-- ============================================================================
-- Java Interface <-> Implementation Toggle (<M-y> / <leader>oh)
-- & Smart <C-]> (Prefer AAAServiceImpl over AAAService interface)
-- ============================================================================

local function is_virtual_mybatis_uri(uri)
  return type(uri) == 'string' and (uri:find('/%.mybatis%-xml%-nvim/') ~= nil or uri:find('\\.%mybatis%-xml%-nvim\\') ~= nil)
end

local function normalize_lsp_locations(result)
  if not result then
    return {}
  end
  local raw = (result.uri or result.targetUri) and { result } or result
  if type(raw) ~= 'table' then
    return {}
  end

  local locs = {}
  local seen = {}
  for _, item in ipairs(raw) do
    local uri = item.uri or item.targetUri
    local range = item.targetSelectionRange or item.range or item.targetRange
    if uri and range and not is_virtual_mybatis_uri(uri) then
      local key = string.format('%s:%d:%d', uri, range.start.line, range.start.character)
      if not seen[key] then
        seen[key] = true
        table.insert(locs, { uri = uri, range = range })
      end
    end
  end
  return locs
end

local function show_lsp_location(loc, encoding)
  if not loc or not loc.uri then
    return false
  end
  pcall(vim.cmd, "normal! m'")
  vim.lsp.util.show_document({
    uri = loc.uri,
    range = loc.range or {
      start = { line = 0, character = 0 },
      ['end'] = { line = 0, character = 0 },
    },
  }, encoding or 'utf-16', { reuse_win = true, focus = true })
  pcall(vim.cmd, 'normal! zz')
  return true
end

local function open_file_at_line(filepath, line1, col0)
  if not filepath or not is_file(filepath) then
    return false
  end
  pcall(vim.cmd, "normal! m'")
  vim.cmd('edit ' .. vim.fn.fnameescape(vim.fs.normalize(filepath)))
  vim.api.nvim_win_set_cursor(0, { math.max(line1 or 1, 1), math.max(col0 or 0, 0) })
  pcall(vim.cmd, 'normal! zz')
  return true
end

local function format_location_label(loc)
  local uri = loc.uri or ''
  if uri:sub(1, 7) == 'file://' then
    local path = vim.uri_to_fname(uri)
    local cls = vim.fn.fnamemodify(path, ':t:r')
    local rel = project.relative(path)
    return string.format('%s — %s:%d', cls, rel, (loc.range and loc.range.start.line or 0) + 1)
  elseif uri:sub(1, 6) == 'jdt://' then
    local class_part = uri:match('/([^/%?]+)%.class') or uri
    return class_part
  end
  return uri
end

local function location_class_name(loc)
  local uri = loc and loc.uri or ''
  if uri:sub(1, 7) == 'file://' then
    return vim.fn.fnamemodify(vim.uri_to_fname(uri), ':t:r')
  elseif uri:sub(1, 6) == 'jdt://' then
    return (uri:match('/([^/%?]+)%.class') or ''):match('([%w_$]+)$') or ''
  end
  return ''
end

local function sort_impl_locations(locs, iface_name)
  local preferred_impl = iface_name and (iface_name .. 'Impl') or nil
  table.sort(locs, function(a, b)
    local ca = location_class_name(a)
    local cb = location_class_name(b)
    if preferred_impl then
      local a_pref = (ca == preferred_impl)
      local b_pref = (cb == preferred_impl)
      if a_pref ~= b_pref then
        return a_pref
      end
    end
    local a_file = (a.uri or ''):sub(1, 7) == 'file://'
    local b_file = (b.uri or ''):sub(1, 7) == 'file://'
    if a_file ~= b_file then
      return a_file
    end
    return ca < cb
  end)
end

local function extract_base_type_node(type_node)
  if not type_node then
    return nil
  end
  local ntype = type_node:type()
  if ntype == 'generic_type' then
    for child in type_node:iter_children() do
      if child:named() and child:type() ~= 'type_arguments' then
        return extract_base_type_node(child)
      end
    end
  elseif ntype == 'scoped_type_identifier' then
    local last_id = nil
    for child in type_node:iter_children() do
      if child:type() == 'type_identifier' then
        last_id = child
      end
    end
    return last_id or type_node
  elseif ntype == 'annotated_type' then
    for child in type_node:iter_children() do
      if child:type() == 'type_identifier' or child:type() == 'scoped_type_identifier' or child:type() == 'generic_type' then
        return extract_base_type_node(child)
      end
    end
  end
  return type_node
end

local function inspect_java_buffer_context(bufnr, cursor_row0)
  bufnr = (not bufnr or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  cursor_row0 = cursor_row0 or (vim.api.nvim_win_get_cursor(0)[1] - 1)

  local ok_parser, parser = pcall(vim.treesitter.get_parser, bufnr, 'java')
  if ok_parser and parser then
    local tree = parser:parse()[1]
    if tree then
      local root = tree:root()
      local type_kinds = {
        interface_declaration = 'interface',
        class_declaration = 'class',
        enum_declaration = 'class',
        record_declaration = 'class',
      }

      local chosen_decl = nil
      local function find_type_decl(node)
        local kind = type_kinds[node:type()]
        if kind then
          local sr, _, er, _ = node:range()
          if not chosen_decl or (cursor_row0 >= sr and cursor_row0 <= er) then
            chosen_decl = node
          end
        end
        for child in node:iter_children() do
          if child:named() then
            find_type_decl(child)
          end
        end
      end
      find_type_decl(root)

      if chosen_decl then
        local kind = type_kinds[chosen_decl:type()]
        local name_node = chosen_decl:field('name')[1]
        local type_name = name_node and vim.treesitter.get_node_text(name_node, bufnr) or nil
        local name_pos = nil
        if name_node then
          local sr, sc = name_node:range()
          name_pos = { row = sr, col = sc }
        end

        local interfaces = {}
        local ifaces_node = chosen_decl:field('interfaces')[1]
        if not ifaces_node then
          for child in chosen_decl:iter_children() do
            if child:type() == 'super_interfaces' then
              ifaces_node = child
              break
            end
          end
        end
        if ifaces_node then
          for child in ifaces_node:iter_children() do
            if child:type() == 'type_list' then
              for entry in child:iter_children() do
                if entry:named() then
                  local display = vim.trim(vim.treesitter.get_node_text(entry, bufnr) or '')
                  local base_node = extract_base_type_node(entry)
                  local simple_name = base_node and vim.trim(vim.treesitter.get_node_text(base_node, bufnr) or '') or display
                  local sr, sc = (base_node or entry):range()
                  table.insert(interfaces, {
                    name = simple_name,
                    display = display,
                    row = sr,
                    col = sc,
                  })
                end
              end
            end
          end
        end

        local method_name = nil
        local method_pos = nil
        local body_node = chosen_decl:field('body')[1]
        if body_node then
          for member in body_node:iter_children() do
            if member:type() == 'method_declaration' then
              local msr, _, mer, _ = member:range()
              if cursor_row0 >= msr and cursor_row0 <= mer then
                local mname_node = member:field('name')[1]
                if mname_node then
                  method_name = vim.treesitter.get_node_text(mname_node, bufnr)
                  local id_sr, id_sc = mname_node:range()
                  method_pos = { row = id_sr, col = id_sc }
                end
                break
              end
            end
          end
        end

        return {
          kind = kind,
          name = type_name,
          name_pos = name_pos,
          interfaces = interfaces,
          method_name = method_name,
          method_pos = method_pos,
        }
      end
    end
  end

  -- Regex fallback when Java Tree-sitter parser is unavailable
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, math.min(vim.api.nvim_buf_line_count(bufnr), 300), false)
  for idx, line in ipairs(lines) do
    if not line:match('@%s*interface%s+') then
      local iface_col, iface = line:match('()%f[%w_]interface%s+([%w_]+)')
      if iface then
        local name_col = line:find(iface, iface_col, true) or 1
        return {
          kind = 'interface',
          name = iface,
          name_pos = { row = idx - 1, col = name_col - 1 },
          interfaces = {},
        }
      end
    end
    local cls_col, cls = line:match('()%f[%w_]class%s+([%w_]+)')
    if cls then
      local name_col = line:find(cls, cls_col, true) or 1
      local header_lines = { line }
      local k = idx
      while k < #lines and not header_lines[#header_lines]:find('{', 1, true) do
        k = k + 1
        table.insert(header_lines, lines[k])
      end
      local header = table.concat(header_lines, ' ')
      local impl_part = header:match('%f[%w_]implements%s+([^{]+)')
      local interfaces = {}
      if impl_part then
        local depth = 0
        local current_tok = {}
        local raw_items = {}
        for pos = 1, #impl_part do
          local ch = impl_part:sub(pos, pos)
          if ch == '<' then
            depth = depth + 1
            table.insert(current_tok, ch)
          elseif ch == '>' then
            depth = math.max(0, depth - 1)
            table.insert(current_tok, ch)
          elseif ch == ',' and depth == 0 then
            table.insert(raw_items, vim.trim(table.concat(current_tok)))
            current_tok = {}
          else
            table.insert(current_tok, ch)
          end
        end
        if #current_tok > 0 then
          table.insert(raw_items, vim.trim(table.concat(current_tok)))
        end
        for _, disp in ipairs(raw_items) do
          if disp ~= '' then
            local base = disp:gsub('<.*$', '')
            local simple = base:match('([%w_$]+)$') or disp
            local found_row, found_col = idx - 1, 0
            for search_l = idx, k do
              local cpos = lines[search_l]:find(simple, 1, true)
              if cpos then
                found_row = search_l - 1
                found_col = cpos - 1
                break
              end
            end
            table.insert(interfaces, {
              name = simple,
              display = disp,
              row = found_row,
              col = found_col,
            })
          end
        end
      end
      return {
        kind = 'class',
        name = cls,
        name_pos = { row = idx - 1, col = name_col - 1 },
        interfaces = interfaces,
      }
    end
  end

  return nil
end

local function position_on_java_method_if_present(bufnr, method_name)
  if not method_name or method_name == '' then
    return
  end
  bufnr = (not bufnr or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local pat = '%f[%w_]' .. vim.pesc(method_name) .. '%s*%('
  for idx, line in ipairs(lines) do
    local col = line:find(pat)
    if col and not line:match('^%s*//') then
      vim.api.nvim_win_set_cursor(0, { idx, col - 1 })
      pcall(vim.cmd, 'normal! zz')
      return
    end
  end
end

local function find_local_java_implementations(root, iface_name)
  if not root or not iface_name or iface_name == '' then
    return {}
  end
  local files = vim.fs.find(function(name, path)
    return name:match('%.java$') ~= nil and not path:find('/%.mybatis%-xml%-nvim/')
  end, { path = root, type = 'file', limit = 3000 })

  local matches = {}
  local pat = '%f[%w_]implements%s+[^{]-%f[%w_]' .. vim.pesc(iface_name) .. '%f[^%w_]'
  for _, file in ipairs(files) do
    local cls_name = vim.fn.fnamemodify(file, ':t:r')
    if cls_name ~= iface_name then
      local head = table.concat(read_file_lines(file, 120), ' ')
      if head:match(pat) then
        local line_nr = 1
        for idx, l in ipairs(read_file_lines(file, 120)) do
          if l:match('%f[%w_]class%s+' .. vim.pesc(cls_name) .. '%f[^%w_]') then
            line_nr = idx
            break
          end
        end
        table.insert(matches, {
          uri = vim.uri_from_fname(file),
          range = {
            start = { line = line_nr - 1, character = 0 },
            ['end'] = { line = line_nr - 1, character = 0 },
          },
        })
      end
    end
  end
  return matches
end

local function find_local_java_type_file(root, simple_name)
  if not root or not simple_name or simple_name == '' then
    return nil
  end
  local target_filename = simple_name .. '.java'
  local files = vim.fs.find(function(name, path)
    return name == target_filename and not path:find('/%.mybatis%-xml%-nvim/')
  end, { path = root, type = 'file', limit = 20 })
  return files[1] and vim.fs.normalize(files[1]) or nil
end

function M.toggle_interface_implementation(bufnr)
  bufnr = (not bufnr or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  local ctx = inspect_java_buffer_context(bufnr)
  if not ctx then
    vim.notify('Could not detect Java class or interface in current buffer.', vim.log.levels.WARN)
    return
  end

  local client = vim.lsp.get_clients({ bufnr = bufnr, name = 'jdtls' })[1]
  local encoding = client and client.offset_encoding or 'utf-16'
  local current_uri = vim.uri_from_bufnr(bufnr)
  local root = project_root(bufnr)

  -- 1. Interface -> Implementation(s)
  if ctx.kind == 'interface' then
    local function handle_impl_locations(locs)
      local filtered = {}
      for _, loc in ipairs(locs) do
        if loc.uri ~= current_uri then
          table.insert(filtered, loc)
        end
      end
      if #filtered == 0 then
        filtered = find_local_java_implementations(root, ctx.name)
      end

      sort_impl_locations(filtered, ctx.name)

      if #filtered == 0 then
        if M.is_mapper_buffer(bufnr) then
          M.jump_mapper_pair('edit')
          return
        end
        vim.notify('No implementation found for interface ' .. tostring(ctx.name), vim.log.levels.INFO)
        return
      end

      local function jump_impl(loc)
        show_lsp_location(loc, encoding)
        if ctx.method_name then
          position_on_java_method_if_present(0, ctx.method_name)
        end
      end

      if #filtered == 1 then
        jump_impl(filtered[1])
        return
      end

      vim.ui.select(filtered, {
        prompt = 'Select implementation of ' .. tostring(ctx.name),
        format_item = format_location_label,
      }, function(choice)
        if choice then
          jump_impl(choice)
        end
      end)
    end

    if client and (ctx.method_pos or ctx.name_pos) then
      local primary_pos = ctx.method_pos or ctx.name_pos
      local req_params = {
        textDocument = vim.lsp.util.make_text_document_params(bufnr),
        position = { line = primary_pos.row, character = primary_pos.col },
      }
      client:request('textDocument/implementation', req_params, function(err, res)
        local locs = (not err) and normalize_lsp_locations(res) or {}
        if #locs == 0 and ctx.method_pos and ctx.name_pos then
          client:request('textDocument/implementation', {
            textDocument = vim.lsp.util.make_text_document_params(bufnr),
            position = { line = ctx.name_pos.row, character = ctx.name_pos.col },
          }, function(err2, res2)
            handle_impl_locations((not err2) and normalize_lsp_locations(res2) or {})
          end, bufnr)
          return
        end
        handle_impl_locations(locs)
      end, bufnr)
      return
    end

    handle_impl_locations({})
    return
  end

  -- 2. Class -> Implemented Interface(s)
  local interfaces = ctx.interfaces or {}
  if #interfaces == 0 then
    vim.notify('Class ' .. tostring(ctx.name or '') .. ' does not implement any interface.', vim.log.levels.INFO)
    return
  end

  local function jump_to_interface(iface_entry)
    local function fallback_local_jump()
      local local_file = find_local_java_type_file(root, iface_entry.name)
      if local_file and open_file_at_line(local_file, 1, 0) then
        if ctx.method_name then
          position_on_java_method_if_present(0, ctx.method_name)
        end
        return
      end
      vim.notify('Could not resolve definition of interface ' .. tostring(iface_entry.display), vim.log.levels.WARN)
    end

    if client then
      client:request('textDocument/definition', {
        textDocument = vim.lsp.util.make_text_document_params(bufnr),
        position = { line = iface_entry.row, character = iface_entry.col },
      }, function(err, res)
        local locs = (not err) and normalize_lsp_locations(res) or {}
        if #locs > 0 then
          show_lsp_location(locs[1], encoding)
          if ctx.method_name then
            position_on_java_method_if_present(0, ctx.method_name)
          end
        else
          fallback_local_jump()
        end
      end, bufnr)
      return
    end

    fallback_local_jump()
  end

  if #interfaces == 1 then
    jump_to_interface(interfaces[1])
    return
  end

  vim.ui.select(interfaces, {
    prompt = 'Select interface of ' .. tostring(ctx.name),
    format_item = function(item)
      return item.display
    end,
  }, function(choice)
    if choice then
      jump_to_interface(choice)
    end
  end)
end

local function is_project_interface_location(loc)
  if not loc or type(loc.uri) ~= 'string' or loc.uri:sub(1, 7) ~= 'file://' or is_virtual_mybatis_uri(loc.uri) then
    return false, nil
  end

  local target_line0 = loc.range and loc.range.start and loc.range.start.line or 0
  local bufnr = vim.uri_to_bufnr(loc.uri)
  local lines
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) then
    lines = vim.api.nvim_buf_get_lines(bufnr, 0, math.min(vim.api.nvim_buf_line_count(bufnr), math.max(300, target_line0 + 5)), false)
  else
    local filepath = vim.uri_to_fname(loc.uri)
    lines = read_file_lines(filepath, math.max(300, target_line0 + 5))
  end

  local enclosing_kind = nil
  local enclosing_name = nil
  for i = 1, math.min(#lines, target_line0 + 1) do
    local line = lines[i]
    if not line:match('^%s*//') and not line:match('@%s*interface%s+') then
      local iface = line:match('%f[%w_]interface%s+([%w_]+)')
      if iface then
        enclosing_kind = 'interface'
        enclosing_name = iface
      else
        local cls = line:match('%f[%w_]class%s+([%w_]+)')
          or line:match('%f[%w_]enum%s+([%w_]+)')
          or line:match('%f[%w_]record%s+([%w_]+)')
        if cls then
          enclosing_kind = 'class'
          enclosing_name = cls
        end
      end
    end
  end

  if enclosing_kind == 'interface' then
    return true, enclosing_name
  end
  return false, nil
end

function M.smart_goto_definition_or_impl(bufnr)
  bufnr = (not bufnr or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr

  if M.is_mapper_buffer(bufnr) then
    M.jump_mapper_pair('edit')
    return
  end

  local client = vim.lsp.get_clients({ bufnr = bufnr, name = 'jdtls' })[1]
  if not client then
    vim.lsp.buf.definition()
    return
  end

  local win = vim.api.nvim_get_current_win()
  local encoding = client.offset_encoding or 'utf-16'
  local params = vim.lsp.util.make_position_params(win, encoding)

  client:request('textDocument/definition', params, function(err, def_res)
    local def_locs = (not err) and normalize_lsp_locations(def_res) or {}
    if #def_locs == 0 then
      vim.lsp.buf.definition()
      return
    end

    local primary_def = def_locs[1]
    local is_iface, iface_name = is_project_interface_location(primary_def)
    if not is_iface then
      if #def_locs == 1 then
        show_lsp_location(primary_def, encoding)
      else
        vim.ui.select(def_locs, {
          prompt = 'Select definition',
          format_item = format_location_label,
        }, function(choice)
          if choice then
            show_lsp_location(choice, encoding)
          end
        end)
      end
      return
    end

    -- Target is inside a project interface (e.g. AAAService#foo): prioritize AAAServiceImpl!
    client:request('textDocument/implementation', params, function(impl_err, impl_res)
      local raw_impls = (not impl_err) and normalize_lsp_locations(impl_res) or {}
      local impl_locs = {}
      for _, loc in ipairs(raw_impls) do
        local same_as_def = (loc.uri == primary_def.uri)
          and (loc.range.start.line == primary_def.range.start.line)
        if not same_as_def then
          table.insert(impl_locs, loc)
        end
      end

      if #impl_locs == 0 then
        show_lsp_location(primary_def, encoding)
        return
      end

      sort_impl_locations(impl_locs, iface_name)

      if #impl_locs == 1 then
        show_lsp_location(impl_locs[1], encoding)
        return
      end

      vim.ui.select(impl_locs, {
        prompt = 'Select implementation of ' .. tostring(iface_name or 'interface'),
        format_item = format_location_label,
      }, function(choice)
        if choice then
          show_lsp_location(choice, encoding)
        end
      end)
    end, bufnr)
  end, bufnr)
end

-- ============================================================================
-- Setup
-- ============================================================================

function M.setup()
  local ok_jdtls, jdtls_ui = pcall(require, 'jdtls.ui')
  if ok_jdtls and not jdtls_ui._user_pick_many_patched then
    local original_pick_many = jdtls_ui.pick_many
    local select_mod = require('user.select')
    jdtls_ui.pick_many = function(items, prompt, label_f, opts)
      if prompt == 'Method to override' then
        local sorted_items = {}
        for i, item in ipairs(items) do
          table.insert(sorted_items, { index = i, value = item })
        end
        table.sort(sorted_items, function(a, b)
          local a_unimp = a.value.unimplemented and 1 or 0
          local b_unimp = b.value.unimplemented and 1 or 0
          if a_unimp ~= b_unimp then
            return a_unimp > b_unimp
          end
          return a.index < b.index
        end)
        local final_items = {}
        for _, item in ipairs(sorted_items) do
          table.insert(final_items, item.value)
        end
        items = final_items
      end

      local co = coroutine.running()
      if co then
        select_mod.select_many(items, prompt, label_f, opts, function(selected)
          coroutine.resume(co, selected)
        end)
        return coroutine.yield()
      else
        return original_pick_many(items, prompt, label_f, opts)
      end
    end
    jdtls_ui._user_pick_many_patched = true
  end

  local group = vim.api.nvim_create_augroup('UserJavaMapper', { clear = true })
  local startup_group = vim.api.nvim_create_augroup('UserJavaAutostart', { clear = true })

  vim.api.nvim_create_user_command('MapperSwitch', function(opts)
    M.jump_mapper_pair(opts.bang and 'vsplit' or 'edit')
  end, {
    bang = true,
    desc = 'Jump between Mapper.java and Mapper.xml',
  })

  vim.api.nvim_create_autocmd('FileType', {
    group = group,
    pattern = 'java',
    callback = function(args)
      local bufnr = args.buf
      vim.keymap.set('n', '<M-y>', function()
        M.toggle_interface_implementation(bufnr)
      end, { buffer = bufnr, silent = true, desc = 'Java: Toggle interface/implementation' })
      vim.keymap.set('n', '<leader>oh', function()
        M.toggle_interface_implementation(bufnr)
      end, { buffer = bufnr, silent = true, desc = 'Java: Toggle interface/implementation' })
    end,
  })

  vim.api.nvim_create_autocmd({ 'BufEnter', 'FileType' }, {
    group = group,
    pattern = '*',
    callback = function(args)
      M.attach_mapper_keymaps(args.buf)
    end,
  })

  vim.api.nvim_create_autocmd({ 'VimEnter', 'DirChanged' }, {
    group = startup_group,
    callback = function()
      vim.defer_fn(function()
        M.ensure_project_jdtls(vim.fn.getcwd())
      end, 50)
    end,
  })

  vim.api.nvim_create_autocmd('BufEnter', {
    group = startup_group,
    callback = function(args)
      local name = vim.api.nvim_buf_get_name(args.buf)
      if name == '' or vim.bo[args.buf].filetype ~= 'java' then
        return
      end
      local root = project_root(args.buf)
      local current = get_state()
      local project_state = current.projects[root]
      if project_state then
        project_state.bufnr = args.buf
        project_state.anchor = name
      end
      M.ensure_project_jdtls(root)
    end,
  })

  vim.api.nvim_create_autocmd('LspDetach', {
    group = startup_group,
    callback = function(args)
      local client_id = args.data and args.data.client_id or nil
      local client = client_id and vim.lsp.get_client_by_id(client_id) or nil
      if client and client.name ~= 'jdtls' then
        return
      end
      local root = client and client_root(client) or project_root(args.buf)
      if not root or not is_java_project_dir(root) then
        return
      end
      vim.defer_fn(function()
        if not jdtls_client_for_root(root) then
          M.ensure_project_jdtls(root, { force = true })
        end
      end, 300)
    end,
  })
end

M._test = {
  project_root = project_root,
  inspect_java_buffer_context = inspect_java_buffer_context,
  is_project_interface_location = is_project_interface_location,
  get_tag_type = function(...) return require('mybatis-xml.jump.mapper_pair')._test.get_tag_type(...) end,
  get_method_return_type = function(...) return require('mybatis-xml.jump.mapper_pair')._test.get_method_return_type(...) end,
  resolve_mapper_xml = M.resolve_mapper_xml,
  resolve_mapper_java = M.resolve_mapper_java,
  java_fqn = function(...) return require('mybatis-xml.jump.mapper_pair')._test.java_fqn(...) end,
  java_fqn_from_file = function(...) return require('mybatis-xml.jump.mapper_pair')._test.java_fqn_from_file(...) end,
  xml_statement_id = function(...) return require('mybatis-xml.jump.mapper_pair')._test.xml_statement_id(...) end,
  is_mapper_java_buffer = function(...) return require('mybatis-xml.jump.mapper_pair')._test.is_mapper_java_buffer(...) end,
  is_mapper_xml_buffer = function(...) return require('mybatis-xml.jump.mapper_pair')._test.is_mapper_xml_buffer(...) end,
  find_java_line = function(...) return require('mybatis-xml.jump.mapper_pair')._test.find_java_line(...) end,
  find_xml_line = function(...) return require('mybatis-xml.jump.mapper_pair')._test.find_xml_line(...) end,
  java_method_name = function(...) return require('mybatis-xml.jump.mapper_pair')._test.java_method_name(...) end,
}

return M
