-- Subagent tool & command activity trace extraction and formatting.
-- Combines real-time `sess:prompt(..., { on_event = ... })` observations with
-- the persisted Maki checkpoint JSON (`sess:save_to`) so every tool call and
-- command (including read-only and permissions.toml/guard-allowed commands)
-- is surfaced cleanly in stage outputs and `triad_status`.

local M = {}

local MAX_INLINE_CMD_LEN = 140
local MAX_ARG_LEN = 60
local DEFAULT_MAX_RENDER = 50

local function compact_ws(s)
  if type(s) ~= "string" then
    return ""
  end
  local out = s:gsub("\r\n", "\n"):gsub("\n+", " ; "):gsub("%s+", " "):match("^%s*(.-)%s*$")
  return out or ""
end

local function truncate(s, max_len)
  if type(s) ~= "string" then
    return ""
  end
  if #s <= max_len then
    return s
  end
  return s:sub(1, math.max(1, max_len - 3)) .. "..."
end

local function sanitize_code(s)
  return (s or ""):gsub("`", "'")
end

local function first_string(tbl, keys)
  if type(tbl) ~= "table" then
    return nil
  end
  for _, k in ipairs(keys) do
    if type(tbl[k]) == "string" and tbl[k] ~= "" then
      return tbl[k]
    end
  end
  return nil
end

--- Format a single tool call (name + input table) into a concise 1-line summary.
function M.format_call(name, input)
  name = tostring(name or "tool")
  if type(input) ~= "table" then
    return name
  end

  if name == "bash" then
    local cmd = compact_ws(input.command or "")
    local workdir = first_string(input, { "workdir", "cwd" })
    if cmd == "" then
      return workdir and ("bash (in " .. truncate(workdir, 50) .. ")") or "bash"
    end
    cmd = truncate(cmd, MAX_INLINE_CMD_LEN)
    if workdir then
      return "bash (in " .. truncate(workdir, 40) .. "): " .. cmd
    end
    return "bash: " .. cmd
  end

  if name == "read" then
    local path = first_string(input, { "path", "file_path" }) or "?"
    local offset = tonumber(input.offset)
    local limit = tonumber(input.limit)
    if offset and limit and limit > 0 then
      return string.format("read %s (L%d-%d)", path, offset, offset + limit - 1)
    elseif offset then
      return string.format("read %s (from L%d)", path, offset)
    end
    return "read " .. path
  end

  if name == "grep" then
    local pat = truncate(compact_ws(input.pattern or ""), MAX_ARG_LEN)
    local path = first_string(input, { "path" })
    local glob = first_string(input, { "glob" })
    local parts = { 'grep "' .. pat .. '"' }
    if path then
      table.insert(parts, "in " .. path)
    end
    if glob then
      table.insert(parts, "(" .. glob .. ")")
    end
    return table.concat(parts, " ")
  end

  if name == "glob" then
    local pat = truncate(compact_ws(input.pattern or ""), MAX_ARG_LEN)
    local path = first_string(input, { "path" })
    if path then
      return string.format('glob "%s" in %s', pat, path)
    end
    return string.format('glob "%s"', pat)
  end

  if name == "list" or name == "index" or name == "view_image" then
    local path = first_string(input, { "path", "file_path" }) or "."
    return name .. " " .. path
  end

  if name == "write" or name == "edit" or name == "multiedit" then
    local path = first_string(input, { "path", "file_path" }) or "?"
    if name == "multiedit" and type(input.edits) == "table" then
      return string.format("multiedit %s (%d edits)", path, #input.edits)
    end
    return name .. " " .. path
  end

  if name == "edit_lines" then
    local path = first_string(input, { "path", "file_path" }) or "?"
    local s_line = tonumber(input.start)
    local e_line = tonumber(input["end"])
    if s_line and e_line then
      return string.format("edit_lines %s (L%d-%d)", path, s_line, e_line)
    end
    return "edit_lines " .. path
  end

  if name == "insert_lines" then
    local path = first_string(input, { "path", "file_path" }) or "?"
    local line = tonumber(input.line)
    if line then
      return string.format("insert_lines %s (after L%d)", path, line)
    end
    return "insert_lines " .. path
  end

  if name == "batch" then
    local calls = input.tool_calls or input.calls
    if type(calls) == "table" and #calls > 0 then
      local inner = {}
      local limit = math.min(#calls, 5)
      for i = 1, limit do
        local c = calls[i]
        if type(c) == "table" then
          local cname = c.tool or c.name or "tool"
          local cargs = c.parameters or c.input or c.args
          table.insert(inner, truncate(M.format_call(cname, cargs), 60))
        end
      end
      local suffix = #calls > limit and string.format("; +%d more", #calls - limit) or ""
      return string.format("batch (%d): %s%s", #calls, table.concat(inner, "; "), suffix)
    end
    return "batch"
  end

  if name == "webfetch" then
    local url = first_string(input, { "url" })
    return url and ("webfetch " .. truncate(url, 100)) or "webfetch"
  end

  if name == "websearch" then
    local q = first_string(input, { "query", "q" })
    return q and ('websearch "' .. truncate(compact_ws(q), MAX_ARG_LEN) .. '"') or "websearch"
  end

  local keys = {}
  for k, v in pairs(input) do
    local ty = type(v)
    if type(k) == "string" and (ty == "string" or ty == "number" or ty == "boolean") then
      table.insert(keys, k)
    end
  end
  table.sort(keys)
  if #keys == 0 then
    return name
  end
  local parts = {}
  for i = 1, math.min(#keys, 3) do
    local k = keys[i]
    local val = truncate(compact_ws(tostring(input[k])), 40)
    table.insert(parts, k .. "=" .. val)
  end
  return name .. "(" .. table.concat(parts, ", ") .. ")"
end

local function read_checkpoint_messages(host, path)
  if not path or not host or not host.fs or not host.fs.metadata or not host.fs.read or not host.json then
    return nil
  end
  if not host.fs.metadata(path) then
    return nil
  end
  local raw = host.fs.read(path)
  if not raw or raw == "" then
    return nil
  end
  local decoded = host.json.decode(raw, { luanil = { object = true, array = true } })
  if type(decoded) ~= "table" or type(decoded.messages) ~= "table" then
    return nil
  end
  return decoded.messages
end

--- Count messages currently stored in a saved checkpoint file before a prompt runs.
function M.count_messages(host, path)
  local msgs = read_checkpoint_messages(host, path)
  return msgs and #msgs or 0
end

--- Create a non-yielding `on_event` collector for `sess:prompt`.
function M.new_collector()
  local state = {
    order = {},
    by_id = {},
    retries = 0,
    turns = 0,
  }

  local function on_event(ev)
    if type(ev) ~= "table" then
      return
    end
    local kind = ev.kind
    if kind == "tool_start" then
      local id = tostring(ev.tool_id or (#state.order + 1))
      local entry = state.by_id[id]
      if not entry then
        entry = {
          id = id,
          tool = tostring(ev.tool or "tool"),
          is_error = false,
        }
        state.by_id[id] = entry
        state.order[#state.order + 1] = entry
      end
    elseif kind == "tool_done" then
      local id = tostring(ev.tool_id or (#state.order + 1))
      local entry = state.by_id[id]
      if not entry then
        entry = {
          id = id,
          tool = tostring(ev.tool or "tool"),
          is_error = ev.is_error == true,
        }
        state.by_id[id] = entry
        state.order[#state.order + 1] = entry
      else
        entry.is_error = ev.is_error == true
      end
    elseif kind == "turn_complete" then
      state.turns = state.turns + 1
    elseif kind == "retry" then
      state.retries = state.retries + 1
    end
  end

  return {
    state = state,
    on_event = on_event,
  }
end

--- Collect the chronological list of tool calls executed during this stage run
--- by merging the newly appended checkpoint messages with `on_event` records.
function M.collect(host, transcript_path, start_msg_index, collector)
  local calls = {}
  local seen_ids = {}
  local ev_state = collector and collector.state or nil
  local ev_by_id = ev_state and ev_state.by_id or {}

  local messages = read_checkpoint_messages(host, transcript_path)
  if messages then
    local start_idx = math.max(1, (tonumber(start_msg_index) or 0) + 1)
    local results_by_id = {}
    local uses = {}

    for i = start_idx, #messages do
      local msg = messages[i]
      if type(msg) == "table" and type(msg.content) == "table" then
        for _, block in ipairs(msg.content) do
          if type(block) == "table" then
            if block.type == "tool_use" then
              uses[#uses + 1] = block
            elseif block.type == "tool_result" and block.tool_use_id then
              results_by_id[tostring(block.tool_use_id)] = {
                is_error = block.is_error == true,
              }
            end
          end
        end
      end
    end

    for _, u in ipairs(uses) do
      local id = u.id and tostring(u.id) or nil
      if id then
        seen_ids[id] = true
      end
      local res = id and results_by_id[id] or nil
      local ev_entry = id and ev_by_id[id] or nil
      local is_err = (res and res.is_error == true) or (ev_entry and ev_entry.is_error == true) or false
      calls[#calls + 1] = {
        tool = tostring(u.name or "tool"),
        summary = M.format_call(u.name, u.input),
        is_error = is_err,
      }
    end
  end

  if ev_state and ev_state.order then
    for _, ev_entry in ipairs(ev_state.order) do
      if not seen_ids[ev_entry.id] then
        calls[#calls + 1] = {
          tool = ev_entry.tool,
          summary = ev_entry.tool,
          is_error = ev_entry.is_error == true,
        }
      end
    end
  end

  return {
    calls = calls,
    retries = ev_state and ev_state.retries or 0,
  }
end

--- Format a stage's trace calls as a compact Markdown numbered list.
function M.render_markdown(calls, opts)
  opts = opts or {}
  if type(calls) ~= "table" or #calls == 0 then
    if (opts.expected_count or 0) > 0 then
      return "_Tool call details unavailable for this stage._"
    end
    return "_No tool calls executed during this stage._"
  end

  local max_entries = opts.max_entries or DEFAULT_MAX_RENDER
  local limit = math.min(#calls, max_entries)
  local lines = {}
  for i = 1, limit do
    local c = calls[i]
    local tag = c.is_error and "[ERR]" or "[ok]"
    local summary = sanitize_code(c.summary or c.tool or "tool")
    lines[#lines + 1] = string.format("%d. `%s` `%s`", i, tag, summary)
  end
  if #calls > limit then
    lines[#lines + 1] = string.format("_... and %d more tool calls (call `triad_status({ artifact = \"activity\" })` for the full log)._", #calls - limit)
  end
  return table.concat(lines, "\n")
end

return M
