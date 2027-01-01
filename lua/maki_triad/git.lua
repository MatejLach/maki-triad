-- Ground-truth workspace diff capture for peer (Model 3) and senior (Model 1) reviews.
-- Snapshots baseline git state before Model 2 runs so reviewers see actual workspace
-- modifications (including new untracked files) rather than relying solely on Model 2's summary.

local M = {}

local GIT_TIMEOUT_MS = 15000
local MAX_UNTRACKED_FILE_BYTES = 16384

local function run_cmd(host, argv)
  if not host.fn or not host.fn.jobstart or not host.fn.jobwait then
    return nil, "job execution API unavailable"
  end
  local id, start_err = host.fn.jobstart(argv, { tail = 1024 })
  if not id then
    return nil, tostring(start_err or "failed to start command")
  end
  local res, wait_err = host.fn.jobwait(id, GIT_TIMEOUT_MS)
  if not res then
    if host.fn.jobstop then
      host.fn.jobstop(id)
    end
    return nil, tostring(wait_err or "command timed out")
  end
  return res, nil
end

local function trim(s)
  return (s or ""):match("^%s*(.-)%s*$")
end

local function split_lines(s)
  local lines = {}
  if not s or s == "" then
    return lines
  end
  for line in (s .. "\n"):gmatch("(.-)\r?\n") do
    table.insert(lines, line)
  end
  -- Remove trailing empty element produced by final newline.
  if #lines > 0 and lines[#lines] == "" then
    lines[#lines] = nil
  end
  return lines
end

--- Parse `git status --porcelain=v1 -uall` output into `{ status, path }` records.
function M.parse_porcelain(output)
  local entries = {}
  for _, line in ipairs(split_lines(output)) do
    if #line >= 4 then
      local code = line:sub(1, 2)
      local rest = line:sub(4)
      -- Renames show as "old -> new"; record destination path.
      local renamed = rest:match(" %-> (.+)$")
      local path = renamed or rest
      -- Unquote C-escaped paths lightly if surrounded by quotes.
      if path:sub(1, 1) == '"' and path:sub(-1) == '"' then
        path = path:sub(2, -2)
      end
      table.insert(entries, {
        code = code,
        path = path,
        untracked = code == "??",
      })
    end
  end
  return entries
end

--- Capture baseline git repository metadata at workflow start.
function M.capture_baseline(host)
  local inside = run_cmd(host, { "git", "rev-parse", "--is-inside-work-tree" })
  if not inside or inside.exit_code ~= 0 or trim(inside.stdout) ~= "true" then
    return {
      is_git = false,
      head = nil,
      dirty_files = {},
    }
  end

  local head_res = run_cmd(host, { "git", "rev-parse", "--verify", "HEAD" })
  local head = nil
  if head_res and head_res.exit_code == 0 then
    head = trim(head_res.stdout)
  end

  local status_res = run_cmd(host, { "git", "status", "--porcelain=v1", "-uall" })
  local dirty = {}
  if status_res and status_res.exit_code == 0 then
    for _, entry in ipairs(M.parse_porcelain(status_res.stdout)) do
      dirty[entry.path] = entry.code
    end
  end

  return {
    is_git = true,
    head = head,
    dirty_files = dirty,
  }
end

local function is_probably_binary(text)
  return text:find("\0", 1, true) ~= nil
end

local function truncate_bytes(text, limit)
  if #text <= limit then
    return text, false
  end
  return text:sub(1, limit)
    .. "\n\n... [diff truncated at "
    .. tostring(limit)
    .. " bytes — use read/grep/index tools to inspect remaining files in full]",
    true
end

--- Collect ground-truth workspace changes relative to HEAD / baseline for reviewers.
function M.collect_changes(host, baseline, max_diff_bytes)
  max_diff_bytes = max_diff_bytes or 65536
  baseline = baseline or { is_git = false, dirty_files = {} }

  if not baseline.is_git then
    return {
      is_git = false,
      status_summary = "Workspace is not a Git repository; rely on read/grep/index tools to inspect changed files.",
      diff_stat = "",
      diff_text = "",
      changed_files = {},
      new_files = {},
      preexisting_dirty = {},
      truncated = false,
    }
  end

  local status_res = run_cmd(host, { "git", "status", "--porcelain=v1", "-uall" })
  local entries = (status_res and status_res.exit_code == 0) and M.parse_porcelain(status_res.stdout) or {}

  local changed_files = {}
  local new_files = {}
  local preexisting_dirty = {}
  local base_dirty = baseline.dirty_files or {}

  for _, entry in ipairs(entries) do
    if entry.untracked then
      if base_dirty[entry.path] then
        table.insert(preexisting_dirty, entry.path)
      else
        table.insert(new_files, entry.path)
      end
    else
      table.insert(changed_files, entry.path)
      if base_dirty[entry.path] then
        table.insert(preexisting_dirty, entry.path)
      end
    end
  end

  -- Check if HEAD moved (e.g. if implementer committed changes).
  local current_head_res = run_cmd(host, { "git", "rev-parse", "--verify", "HEAD" })
  local current_head = (current_head_res and current_head_res.exit_code == 0) and trim(current_head_res.stdout) or nil

  local diff_ref = nil
  if baseline.head and baseline.head ~= "" then
    diff_ref = baseline.head
  elseif current_head and current_head ~= "" then
    diff_ref = current_head
  end

  local stat_argv = diff_ref and { "git", "diff", "--stat", diff_ref } or { "git", "diff", "--stat" }
  local diff_argv = diff_ref and { "git", "diff", "--no-color", diff_ref } or { "git", "diff", "--no-color" }

  local stat_res = run_cmd(host, stat_argv)
  local diff_stat = (stat_res and stat_res.exit_code == 0) and trim(stat_res.stdout) or ""

  local diff_res = run_cmd(host, diff_argv)
  local diff_body = (diff_res and diff_res.exit_code == 0) and (diff_res.stdout or "") or ""

  -- In repos without any commits yet, also include staged changes.
  if not diff_ref then
    local cached_res = run_cmd(host, { "git", "diff", "--cached", "--no-color" })
    if cached_res and cached_res.exit_code == 0 and cached_res.stdout ~= "" then
      if diff_body ~= "" then
        diff_body = diff_body .. "\n"
      end
      diff_body = diff_body .. cached_res.stdout
    end
  end

  local sections = {}
  if diff_body ~= "" then
    table.insert(sections, diff_body)
  end

  -- Include newly created untracked files so reviewers see new modules/tests too.
  local cwd = host.uv and host.uv.cwd and host.uv.cwd() or nil
  for _, rel_path in ipairs(new_files) do
    local abs_path = cwd and host.fs.joinpath(cwd, rel_path) or rel_path
    local meta = host.fs.metadata(abs_path)
    if meta and meta.size and meta.size <= MAX_UNTRACKED_FILE_BYTES then
      local content, read_err = host.fs.read(abs_path)
      if content and not read_err and not is_probably_binary(content) then
        table.insert(
          sections,
          string.format("--- /dev/null\n+++ b/%s (new untracked file)\n%s", rel_path, content)
        )
      elseif content and is_probably_binary(content) then
        table.insert(sections, string.format("--- /dev/null\n+++ b/%s (binary file, %d bytes)", rel_path, meta.size))
      end
    elseif meta and meta.size then
      table.insert(
        sections,
        string.format(
          "--- /dev/null\n+++ b/%s (new untracked file, %d bytes — inspect with read tool)",
          rel_path,
          meta.size
        )
      )
    end
  end

  local combined = table.concat(sections, "\n\n")
  local diff_text, truncated = truncate_bytes(combined, max_diff_bytes)

  local status_lines = {}
  for _, entry in ipairs(entries) do
    table.insert(status_lines, entry.code .. " " .. entry.path)
  end

  return {
    is_git = true,
    head_moved = baseline.head ~= nil and current_head ~= nil and baseline.head ~= current_head,
    status_summary = #status_lines > 0 and table.concat(status_lines, "\n") or "(working tree clean)",
    diff_stat = diff_stat,
    diff_text = diff_text,
    changed_files = changed_files,
    new_files = new_files,
    preexisting_dirty = preexisting_dirty,
    truncated = truncated,
  }
end

return M
