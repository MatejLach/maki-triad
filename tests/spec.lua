-- Comprehensive unit & integration tests for maki-triad.
-- Run with: lua5.4 tests/spec.lua

package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local Config = require("maki_triad.config")
local Git = require("maki_triad.git")
local Images = require("maki_triad.images")
local Trace = require("maki_triad.trace")
local Triad = require("maki_triad")

-- Minimal pure-Lua JSON encoder/decoder for the fake Maki host in tests.
local Json = {}

local function escape_str(s)
  local map = {
    ['"'] = '\\"',
    ["\\"] = "\\\\",
    ["\b"] = "\\b",
    ["\f"] = "\\f",
    ["\n"] = "\\n",
    ["\r"] = "\\r",
    ["\t"] = "\\t",
  }
  return '"'
    .. s:gsub('[%z\1-\31\\"]', function(c)
      return map[c] or string.format("\\u%04x", c:byte())
    end)
    .. '"'
end

local function is_array(t)
  local max_i = 0
  local count = 0
  for k in pairs(t) do
    if type(k) ~= "number" or k <= 0 or math.floor(k) ~= k then
      return false
    end
    if k > max_i then
      max_i = k
    end
    count = count + 1
  end
  return count > 0 and max_i == count
end

function Json.encode(v)
  local ty = type(v)
  if ty == "nil" then
    return "null"
  elseif ty == "boolean" then
    return v and "true" or "false"
  elseif ty == "number" then
    return tostring(v)
  elseif ty == "string" then
    return escape_str(v)
  elseif ty == "table" then
    if is_array(v) then
      local out = {}
      for i = 1, #v do
        out[i] = Json.encode(v[i])
      end
      return "[" .. table.concat(out, ",") .. "]"
    else
      local out = {}
      for k, val in pairs(v) do
        if type(k) == "string" then
          table.insert(out, escape_str(k) .. ":" .. Json.encode(val))
        end
      end
      return "{" .. table.concat(out, ",") .. "}"
    end
  end
  return nil, "unsupported json type: " .. ty
end

function Json.decode(str)
  local i = 1
  local len = #str

  local function skip_ws()
    while i <= len do
      local c = str:sub(i, i)
      if c == " " or c == "\t" or c == "\n" or c == "\r" then
        i = i + 1
      else
        break
      end
    end
  end

  local parse_value

  local function parse_string()
    i = i + 1 -- skip opening quote
    local out = {}
    while i <= len do
      local c = str:sub(i, i)
      if c == '"' then
        i = i + 1
        return table.concat(out)
      elseif c == "\\" then
        i = i + 1
        local esc = str:sub(i, i)
        local map = {
          ['"'] = '"',
          ["\\"] = "\\",
          ["/"] = "/",
          b = "\b",
          f = "\f",
          n = "\n",
          r = "\r",
          t = "\t",
        }
        if map[esc] then
          table.insert(out, map[esc])
          i = i + 1
        elseif esc == "u" then
          local hex = str:sub(i + 1, i + 4)
          local code = tonumber(hex, 16) or 63
          table.insert(out, code < 128 and string.char(code) or "?")
          i = i + 5
        else
          error("invalid escape: " .. tostring(esc))
        end
      else
        table.insert(out, c)
        i = i + 1
      end
    end
    error("unterminated string")
  end

  local function parse_number()
    local start = i
    while i <= len and str:sub(i, i):match("[%d%.eE%+%-]") do
      i = i + 1
    end
    return tonumber(str:sub(start, i - 1))
  end

  local function parse_array()
    i = i + 1 -- skip [
    local arr = {}
    skip_ws()
    if str:sub(i, i) == "]" then
      i = i + 1
      return arr
    end
    while true do
      skip_ws()
      table.insert(arr, parse_value())
      skip_ws()
      local c = str:sub(i, i)
      if c == "]" then
        i = i + 1
        return arr
      elseif c == "," then
        i = i + 1
      else
        error("expected , or ] at " .. i)
      end
    end
  end

  local function parse_object()
    i = i + 1 -- skip {
    local obj = {}
    skip_ws()
    if str:sub(i, i) == "}" then
      i = i + 1
      return obj
    end
    while true do
      skip_ws()
      local k = parse_string()
      skip_ws()
      assert(str:sub(i, i) == ":", "expected : at " .. i)
      i = i + 1
      skip_ws()
      obj[k] = parse_value()
      skip_ws()
      local c = str:sub(i, i)
      if c == "}" then
        i = i + 1
        return obj
      elseif c == "," then
        i = i + 1
      else
        error("expected , or } at " .. i)
      end
    end
  end

  parse_value = function()
    skip_ws()
    local c = str:sub(i, i)
    if c == '"' then
      return parse_string()
    elseif c == "{" then
      return parse_object()
    elseif c == "[" then
      return parse_array()
    elseif str:sub(i, i + 3) == "true" then
      i = i + 4
      return true
    elseif str:sub(i, i + 4) == "false" then
      i = i + 5
      return false
    elseif str:sub(i, i + 3) == "null" then
      i = i + 4
      return nil
    else
      return parse_number()
    end
  end

  local ok, val = pcall(parse_value)
  if not ok then
    return nil, tostring(val)
  end
  return val, nil
end

-- Simple test harness.
local passed, failed = 0, 0

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(
      string.format(
        "%s\n  expected: %s\n  actual:   %s",
        msg or "assertion failed",
        tostring(expected),
        tostring(actual)
      ),
      2
    )
  end
end

local function assert_contains(haystack, needle, msg)
  if type(haystack) ~= "string" or not haystack:find(needle, 1, true) then
    error(
      string.format(
        "%s\n  expected substring: %s\n  in: %s",
        msg or "substring assertion failed",
        tostring(needle),
        tostring(haystack)
      ),
      2
    )
  end
end

local function assert_not_contains(haystack, needle, msg)
  if type(haystack) == "string" and haystack:find(needle, 1, true) then
    error(
      string.format(
        "%s\n  unexpected substring: %s",
        msg or "negative substring assertion failed",
        tostring(needle)
      ),
      2
    )
  end
end

local function case(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("  PASS  " .. name)
  else
    failed = failed + 1
    print("  FAIL  " .. name)
    print("        " .. tostring(err))
  end
end

--- Build a realistic fake Maki host matching maki-lua's API surface.
local function make_fake_host(opts)
  opts = opts or {}
  local files = {}
  local tools = {}
  local hints = {}
  local logs = {}
  local session_calls = {}
  local registered_options_count = 0
  local jobs = {}
  local next_job = 1
  local allowed_specs = opts.allowed_specs or {
    ["mistral/mistral-large-latest"] = { provider = "mistral", id = "mistral-large-latest", tier = "strong" },
    ["deepseek/deepseek-chat"] = { provider = "deepseek", id = "deepseek-chat", tier = "medium" },
    ["google/gemini-2.5-flash"] = { provider = "google", id = "gemini-2.5-flash", tier = "weak" },
    ["openai/gpt-5.4"] = { provider = "openai", id = "gpt-5.4", tier = "strong" },
    ["mistral/devstral-small"] = { provider = "mistral", id = "devstral-small", tier = "medium" },
  }

  -- Seed optional workspace files (e.g., new untracked files).
  if opts.files then
    for k, v in pairs(opts.files) do
      files[k] = v
    end
  end

  local git_state = opts.git_state or {
    is_git = true,
    head = "abc123def",
    status = " M src/auth.rs\n?? src/pkce.rs\n",
    diff_stat = " src/auth.rs | 25 +++++++++++++++++++++++++",
    diff = "diff --git a/src/auth.rs b/src/auth.rs\n--- a/src/auth.rs\n+++ b/src/auth.rs\n@@ -1,2 +1,4 @@\n+fn rotate_token() {}\n",
  }

  local callable_has_question = opts.has_question ~= false
  local response_fn = opts.on_prompt
    or function(call)
      if call.name:find("architect-revise", 1, true) or call.name:find("researcher-revise", 1, true) then
        return {
          text = "REVISED PLAN: Updated outline for " .. call.model_spec,
          stats = { turns = 2, tool_calls = 2 },
          tool_calls = {
            { name = "read", input = { path = "src/auth.rs", offset = 1, limit = 80 } },
            { name = "bash", input = { command = "git status --short" } },
          },
        }
      elseif call.name:find("architect", 1, true) or call.name:find("duo:researcher", 1, true) then
        return {
          text = "PLAN_V1: Touch src/auth.rs and src/pkce.rs; run cargo test.",
          stats = { turns = 3, tool_calls = 3 },
          tool_calls = {
            { name = "grep", input = { pattern = "refresh_token", path = "src" } },
            { name = "read", input = { path = "src/auth.rs", offset = 1, limit = 120 } },
            { name = "bash", input = { command = "git log -n 5 --oneline" } },
          },
        }
      elseif call.name:find("implementer-refine", 1, true) then
        return {
          text = "REFINED_IMPL: Fixed all requested items and tests pass.",
          stats = { turns = 2, tool_calls = 2 },
          tool_calls = {
            { name = "edit", input = { path = "src/auth.rs" } },
            { name = "bash", input = { command = "cargo test auth::" } },
          },
        }
      elseif call.name:find("implementer", 1, true) then
        return {
          text = "INITIAL_IMPL: Implemented PKCE rotation in src/auth.rs and src/pkce.rs.",
          stats = { turns = 4, tool_calls = 3 },
          tool_calls = {
            { name = "read", input = { path = "src/auth.rs" } },
            { name = "write", input = { path = "src/pkce.rs" } },
            { name = "bash", input = { command = "cargo test --lib" } },
          },
        }
      elseif call.name:find("peer-reviewer", 1, true) or call.name:find("duo:reviewer", 1, true) then
        return {
          text = "PEER_REVIEW_VERBATIM: NEEDS_CHANGES - check expiry edge case at src/auth.rs:42.",
          stats = { turns = 2, tool_calls = 2 },
          tool_calls = {
            { name = "read", input = { path = "src/auth.rs", offset = 30, limit = 40 } },
            { name = "bash", input = { command = "git diff --stat" } },
          },
        }
      elseif call.name:find("senior-reviewer", 1, true) then
        return {
          text = "SENIOR_REVIEW_VERBATIM: NEEDS_CHANGES - ensure constant-time compare at src/pkce.rs:18.",
          stats = { turns = 2, tool_calls = 2 },
          tool_calls = {
            { name = "read", input = { path = "src/pkce.rs" } },
            { name = "bash", input = { command = "cargo clippy --all-targets" } },
          },
        }
      end
      return { text = "OK", stats = { turns = 1, tool_calls = 0 }, tool_calls = {} }
    end

  local host = {
    _files = files,
    _tools = tools,
    _hints = hints,
    _logs = logs,
    _calls = session_calls,
    _git_state = git_state,
    _set_has_question = function(v)
      callable_has_question = v
    end,
    _set_on_prompt = function(fn)
      response_fn = fn
    end,
  }

  if opts.with_ui then
    host.ui = {
      buf = function(_o)
        return { _scratch = true }
      end,
    }
  end

  host.log = {
    debug = function(m)
      table.insert(logs, { level = "debug", msg = m })
    end,
    info = function(m)
      table.insert(logs, { level = "info", msg = m })
    end,
    warn = function(m)
      table.insert(logs, { level = "warn", msg = m })
    end,
    error = function(m)
      table.insert(logs, { level = "error", msg = m })
    end,
  }

  host.json = {
    encode = Json.encode,
    decode = Json.decode,
  }

  host.uv = {
    cwd = function()
      return "/repo"
    end,
  }

  host.env = {
    state_dir = function()
      return "/state"
    end,
  }

  local outer_messages = opts.session_messages or {}
  local vision_specs = opts.vision_specs or {}

  host.base64 = {
    decode = function(s)
      local b = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
      s = s:gsub("[^" .. b .. "=]", "")
      return (
        s:gsub(".", function(x)
          if x == "=" then
            return ""
          end
          local r, f = "", (b:find(x, 1, true) - 1)
          for i = 6, 1, -1 do
            r = r .. (f % 2 ^ i - f % 2 ^ (i - 1) > 0 and "1" or "0")
          end
          return r
        end):gsub("%d%d%d?%d?%d?%d?%d?%d?", function(x)
          if #x ~= 8 then
            return ""
          end
          local c = 0
          for i = 1, 8 do
            c = c + (x:sub(i, i) == "1" and 2 ^ (8 - i) or 0)
          end
          return string.char(c)
        end)
      ),
        nil
    end,
  }

  host.session = {
    data_dir = function(o)
      return "/state/sessions/data/" .. tostring(o and o.session or "s1") .. "/maki-triad", nil
    end,
    messages = function(_o)
      return outer_messages, nil
    end,
  }
  host._outer_messages = outer_messages

  host.fs = {
    joinpath = function(...)
      local parts = { ... }
      local cleaned = {}
      for idx, p in ipairs(parts) do
        if idx > 1 then
          p = p:gsub("^/+", "")
        end
        p = p:gsub("/+$", "")
        table.insert(cleaned, p)
      end
      return table.concat(cleaned, "/")
    end,
    abspath = function(p)
      if p:match("^/") then
        return p
      end
      return "/repo/" .. p:gsub("^%./", "")
    end,
    mkdir = function(_path, _o)
      return true, nil
    end,
    atomic_write = function(path, content)
      files[path] = content
      return true, nil
    end,
    write = function(path, content)
      files[path] = content
      return true, nil
    end,
    read = function(path)
      if files[path] == nil then
        return nil, "ENOENT: " .. path
      end
      return files[path], nil
    end,
    read_bytes = function(path)
      if files[path] == nil then
        return nil, "ENOENT: " .. path
      end
      return files[path], nil
    end,
    metadata = function(path)
      if files[path] == nil then
        return nil
      end
      return { size = #files[path], mtime = os.time() }
    end,
    rm = function(path, rm_opts)
      files[path] = nil
      if rm_opts and rm_opts.recursive then
        local prefix = path:gsub("/+$", "") .. "/"
        for k in pairs(files) do
          if k:sub(1, #prefix) == prefix then
            files[k] = nil
          end
        end
      end
      return true, nil
    end,
  }

  host.fn = {
    jobstart = function(argv)
      local id = next_job
      next_job = next_job + 1
      local cmd = table.concat(argv, " ")
      local out = { stdout = "", stderr = "", exit_code = 0 }
      if cmd == "git rev-parse --is-inside-work-tree" then
        if git_state.is_git then
          out.stdout = "true\n"
        else
          out.exit_code = 128
        end
      elseif cmd == "git rev-parse --verify HEAD" then
        if git_state.head then
          out.stdout = git_state.head .. "\n"
        else
          out.exit_code = 128
        end
      elseif cmd == "git status --porcelain=v1 -uall" then
        out.stdout = git_state.status or ""
      elseif cmd:match("^git diff %-%-stat") then
        out.stdout = git_state.diff_stat or ""
      elseif cmd:match("^git diff %-%-no%-color") then
        out.stdout = git_state.diff or ""
      elseif cmd:match("^git diff %-%-cached") then
        out.stdout = git_state.cached_diff or ""
      end
      jobs[id] = out
      return id, nil
    end,
    jobwait = function(id)
      local res = jobs[id]
      jobs[id] = nil
      return res, nil
    end,
    jobstop = function(id)
      jobs[id] = nil
    end,
  }

  host.api = {
    register_options = function(specs)
      registered_options_count = registered_options_count + 1
      if registered_options_count > 1 then
        error("register_options: called more than once", 0)
      end
      local merged = {}
      for k, s in pairs(specs) do
        if opts.plugin_opts and opts.plugin_opts[k] ~= nil then
          merged[k] = opts.plugin_opts[k]
        elseif s.default ~= nil then
          merged[k] = s.default
        end
      end
      return merged
    end,
    register_tool = function(spec)
      assert(type(spec.name) == "string" and spec.name ~= "", "register_tool: missing name")
      assert(type(spec.description) == "string" and spec.description ~= "", "register_tool: missing description")
      assert(type(spec.handler) == "function", "register_tool: missing handler")
      assert(type(spec.schema) == "table", "register_tool: missing schema")
      assert(spec.schema.type == "object", "register_tool: root schema type must be object")
      local props = spec.schema.properties
      assert(type(props) == "table" and not is_array(props), "object schema missing properties")
      for pname, pdef in pairs(props) do
        assert(type(pname) == "string", "object schema missing properties")
        assert(type(pdef) == "table" and type(pdef.type) == "string", "invalid property schema: " .. tostring(pname))
        if pdef.type == "array" then
          assert(type(pdef.items) == "table" and type(pdef.items.type) == "string", "array schema missing items: " .. pname)
        end
        if pdef.enum ~= nil then
          assert(type(pdef.enum) == "table" and is_array(pdef.enum), "enum must be an array: " .. pname)
        end
      end
      if spec.schema.required ~= nil then
        assert(type(spec.schema.required) == "table" and is_array(spec.schema.required), "required must be an array")
        for _, req in ipairs(spec.schema.required) do
          assert(props[req] ~= nil, "required field missing from properties: " .. tostring(req))
        end
      end
      tools[spec.name] = spec
    end,
    register_prompt_hint = function(spec)
      assert(type(spec.slot) == "string" and spec.slot ~= "", "register_prompt_hint: slot is required")
      assert(type(spec.content) == "string" and spec.content ~= "", "register_prompt_hint: content is required")
      table.insert(hints, spec)
    end,
  }

  host.agent = {
    resolve_model = function(_ctx, o)
      local spec = o and o.spec
      local entry = allowed_specs[spec]
      if not entry then
        return nil, "unknown or disallowed model: " .. tostring(spec)
      end
      return {
        spec = spec,
        id = entry.id,
        provider = entry.provider,
        tier = entry.tier,
      }, nil
    end,
    tools = function(_ctx, o)
      local list
      if o.audience == "research_sub" then
        list = { { name = "read" }, { name = "grep" }, { name = "index" }, { name = "glob" } }
      else
        list = { { name = "read" }, { name = "edit" }, { name = "write" }, { name = "bash" } }
      end
      if o.spec and vision_specs[o.spec] then
        table.insert(list, { name = "view_image" })
      end
      return list, nil
    end,
    system_prompt = function(_ctx, o)
      return "BASE_SYSTEM(" .. tostring(o.prompt_id) .. ")", nil
    end,
    callable_tools = function(_ctx)
      local list = {
        { name = "read", source = "native" },
        { name = "triad_start", source = "native" },
        { name = "triad_step", source = "native" },
      }
      if callable_has_question then
        table.insert(list, { name = "question", source = "local" })
      end
      return list, nil
    end,
    load_checkpoint = function(path)
      local raw = files[path]
      if not raw then
        return nil, "missing checkpoint"
      end
      local decoded = Json.decode(raw)
      if not decoded or not decoded.messages then
        return nil, "corrupt checkpoint"
      end
      return decoded, nil
    end,
    session = function(_ctx, s_opts)
      local save_path = nil
      local closed = false
      local history_msgs = {}
      if s_opts.checkpoint and s_opts.checkpoint.messages then
        for _, m in ipairs(s_opts.checkpoint.messages) do
          table.insert(history_msgs, m)
        end
      end

      local sess_id = "sub-" .. tostring(#session_calls + 1)
      local sess = {}
      function sess:id()
        return sess_id
      end
      function sess:save_to(path)
        save_path = path
        if #history_msgs > 0 then
          files[save_path] = Json.encode({ messages = history_msgs })
        end
        return true, nil
      end
      function sess:prompt(message, prompt_opts)
        local call_idx = #session_calls + 1
        local call = {
          id = sess_id,
          name = s_opts.name,
          model_spec = s_opts.model_spec,
          audience = s_opts.audience,
          thinking = s_opts.thinking,
          mcp = s_opts.mcp,
          resumed = s_opts.checkpoint ~= nil,
          prior_turns = #history_msgs,
          message = message,
          system = s_opts.system,
          prompt_lines = prompt_opts and prompt_opts.lines or nil,
          has_on_event = type(prompt_opts and prompt_opts.on_event) == "function",
          closed = false,
        }
        table.insert(session_calls, call)
        local res, err = response_fn(call)

        local on_event = prompt_opts and prompt_opts.on_event
        local tc_list = type(res) == "table" and res.tool_calls or nil
        local write_tool_blocks = type(res) == "table" and not res.skip_checkpoint_tool_blocks

        table.insert(history_msgs, {
          role = "user",
          content = { { type = "text", text = message } },
        })

        if type(res) == "table" and (res.retries or 0) > 0 and on_event then
          for r = 1, res.retries do
            on_event({ kind = "retry", attempt = r, delay_ms = 500, message = "rate limit" })
          end
        end

        if type(tc_list) == "table" then
          for idx, tc in ipairs(tc_list) do
            local tid = tc.id or ("tc-" .. tostring(call_idx) .. "-" .. tostring(idx))
            if on_event then
              on_event({ kind = "tool_start", tool_id = tid, tool = tc.name })
              on_event({ kind = "tool_done", tool_id = tid, tool = tc.name, is_error = tc.is_error == true })
            end
            if write_tool_blocks then
              table.insert(history_msgs, {
                role = "assistant",
                content = {
                  { type = "tool_use", id = tid, name = tc.name, input = tc.input or {} },
                },
              })
              table.insert(history_msgs, {
                role = "user",
                content = {
                  {
                    type = "tool_result",
                    tool_use_id = tid,
                    content = tc.output or "ok",
                    is_error = tc.is_error == true,
                  },
                },
              })
            end
          end
        end

        if on_event then
          on_event({ kind = "turn_complete" })
        end

        if err then
          if save_path and type(tc_list) == "table" and #tc_list > 0 and write_tool_blocks then
            files[save_path] = Json.encode({ messages = history_msgs })
          end
          return res, err
        end

        table.insert(history_msgs, {
          role = "assistant",
          content = { { type = "text", text = res.text } },
        })
        if save_path and not res.skip_checkpoint_write then
          files[save_path] = Json.encode({ messages = history_msgs })
        end
        return {
          text = res.text,
          input_tokens = res.input_tokens or 1200,
          output_tokens = res.output_tokens or 400,
          duration_ms = res.duration_ms or 1500,
          stats = res.stats or { turns = 1, tool_calls = type(tc_list) == "table" and #tc_list or 0, failed_tool_calls = 0 },
        }, nil
      end
      function sess:close()
        closed = true
        if #session_calls > 0 then
          session_calls[#session_calls].closed = true
        end
      end
      return sess, nil
    end,
  }

  local ctx = {
    session_id = function()
      return "acp-sess-1"
    end,
    cancelled = function()
      return false
    end,
  }
  if opts.with_ui then
    ctx.live_buf = function(_self, _buf)
      return true
    end
  end

  return host, ctx
end

print("Running maki-triad test suite...")

case("config_normalizes_flat_and_nested_options", function()
  local cfg, err = Config.normalize({
    models = {
      architect = "mistral/mistral-large-latest",
      implementer = "deepseek/deepseek-chat",
      reviewer = "google/gemini-2.5-flash",
    },
    thinking = {
      architect = "high",
      implementer = "4096",
    },
    interaction = "auto",
    pause_after_plan = true,
  })
  assert_eq(err, nil)
  assert_eq(cfg.architect_model, "mistral/mistral-large-latest")
  assert_eq(cfg.implementer_model, "deepseek/deepseek-chat")
  assert_eq(cfg.reviewer_model, "google/gemini-2.5-flash")
  assert_eq(cfg.architect_thinking, "high")
  assert_eq(cfg.implementer_thinking, 4096)
  assert_eq(cfg.pause_after_plan, true)

  local _, bad_err = Config.normalize({ interaction = "popup" })
  assert_contains(bad_err, "invalid interaction")

  local _, small_err = Config.normalize({ max_diff_bytes = 512 })
  assert_contains(small_err, "max_diff_bytes")
end)

case("setup_registers_tools_via_register_options_and_is_idempotent", function()
  local host = make_fake_host({
    plugin_opts = {
      architect_model = "mistral/mistral-large-latest",
      implementer_model = "deepseek/deepseek-chat",
      reviewer_model = "google/gemini-2.5-flash",
    },
  })
  local cfg1 = Triad.setup(nil, host)
  assert_eq(cfg1.architect_model, "mistral/mistral-large-latest")
  assert(host._tools.triad_start ~= nil, "triad_start registered")
  assert(host._tools.triad_step ~= nil, "triad_step registered")
  assert(host._tools.triad_status ~= nil, "triad_status registered")
  assert_eq(host._tools.triad_start.timeout, false)
  assert_eq(host._tools.triad_step.timeout, false)
  assert_eq(host._tools.triad_start.audiences[1], "main")
  assert_eq(#host._hints, 1)

  -- Second setup call merges overrides without calling register_options again.
  local cfg2 = Triad.setup({ pause_after_plan = true }, host)
  assert_eq(cfg2.pause_after_plan, true)
  assert_eq(cfg2.architect_model, "mistral/mistral-large-latest")
end)

case("upfront_validation_rejects_bad_model_before_spending_tokens", function()
  local host, ctx = make_fake_host({
    plugin_opts = {
      architect_model = "mistral/mistral-large-latest",
      implementer_model = "deepseek/deepseek-chat",
      reviewer_model = "bogus/nonexistent-model",
    },
  })
  Triad.setup(nil, host)

  local out = host._tools.triad_start.handler({ task = "Build feature X" }, ctx)
  assert_eq(out.is_error, true)
  assert_contains(out.llm_output, "Model 3 (reviewer_model)")
  assert_contains(out.llm_output, "bogus/nonexistent-model")
  assert_eq(#host._calls, 0, "no subagent calls should have been made")
end)

case("full_6_step_multi_provider_happy_path_with_checkpoints_and_acp_elicitation", function()
  local host, ctx
  host, ctx = make_fake_host({
    plugin_opts = {
      architect_model = "mistral/mistral-large-latest",
      implementer_model = "deepseek/deepseek-chat",
      reviewer_model = "google/gemini-2.5-flash",
      architect_thinking = "high",
      implementer_thinking = "low",
      reviewer_thinking = "medium",
      save_artifacts_dir = ".maki/triad",
    },
    git_state = {
      is_git = true,
      head = "abc123def",
      status = "",
      diff_stat = "",
      diff = "",
    },
    on_prompt = function(call)
      if call.name:find("architect", 1, true) then
        return {
          text = "PLAN_V1: Touch src/auth.rs and src/pkce.rs; run cargo test.",
          stats = { turns = 3, tool_calls = 3 },
          tool_calls = {
            { name = "grep", input = { pattern = "refresh_token", path = "src" } },
            { name = "read", input = { path = "src/auth.rs", offset = 1, limit = 120 } },
            { name = "bash", input = { command = "git log -n 5 --oneline" } },
          },
        }
      elseif call.name:find("implementer-refine", 1, true) then
        return {
          text = "REFINED_IMPL: Fixed all requested items and tests pass.",
          stats = { turns = 2, tool_calls = 2 },
          tool_calls = {
            { name = "edit", input = { path = "src/auth.rs" } },
            { name = "bash", input = { command = "cargo test auth::expiry" } },
          },
        }
      elseif call.name:find("implementer", 1, true) then
        -- Simulate Model 2 modifying src/auth.rs and creating new untracked file src/pkce.rs.
        host._files["/repo/src/pkce.rs"] = "pub fn verify_pkce() -> bool { true }\n"
        host._git_state.status = " M src/auth.rs\n?? src/pkce.rs\n"
        host._git_state.diff_stat = " src/auth.rs | 25 +++++++++++++++++++++++++"
        host._git_state.diff =
          "diff --git a/src/auth.rs b/src/auth.rs\n--- a/src/auth.rs\n+++ b/src/auth.rs\n@@ -1,2 +1,4 @@\n+fn rotate_token() {}\n"
        return {
          text = "INITIAL_IMPL: Implemented PKCE rotation in src/auth.rs and src/pkce.rs.",
          stats = { turns = 4, tool_calls = 3 },
          tool_calls = {
            { name = "read", input = { path = "src/auth.rs" } },
            { name = "write", input = { path = "src/pkce.rs" } },
            { name = "bash", input = { command = "cargo test --lib" } },
          },
        }
      elseif call.name:find("peer-reviewer", 1, true) then
        return {
          text = "PEER_REVIEW_VERBATIM: NEEDS_CHANGES - check expiry edge case at src/auth.rs:42.",
          stats = { turns = 2, tool_calls = 2 },
          tool_calls = {
            { name = "read", input = { path = "src/auth.rs", offset = 30, limit = 40 } },
            { name = "bash", input = { command = "git diff --stat" } },
          },
        }
      elseif call.name:find("senior-reviewer", 1, true) then
        return {
          text = "SENIOR_REVIEW_VERBATIM: NEEDS_CHANGES - ensure constant-time compare at src/pkce.rs:18.",
          stats = { turns = 2, tool_calls = 2 },
          tool_calls = {
            { name = "read", input = { path = "src/pkce.rs" } },
            { name = "bash", input = { command = "cargo clippy --all-targets" } },
          },
        }
      end
      return { text = "OK", stats = { turns = 1, tool_calls = 0 }, tool_calls = {} }
    end,
    has_question = true,
  })
  Triad.setup(nil, host)

  -- Stage 1: triad_start runs ONLY Model 1 (Architect) and hands off to implement.
  local r1 = host._tools.triad_start.handler({
    task = "Add OAuth2 PKCE refresh token rotation",
  }, ctx)
  assert_eq(r1.is_error, nil)
  assert_eq(#host._calls, 1)
  assert_eq(host._calls[1].model_spec, "mistral/mistral-large-latest")
  assert_eq(host._calls[1].audience, "research_sub")
  assert_eq(host._calls[1].thinking, "high")
  assert_eq(host._calls[1].resumed, false)
  assert_eq(host._calls[1].closed, true)
  assert_contains(r1.llm_output, "Stage 1/3 Complete")
  assert_contains(r1.llm_output, "Auto-Advance")
  assert_contains(r1.llm_output, 'triad_step({ action = "implement" })')
  assert_contains(r1.llm_output, 'grep "refresh_token" in src')
  assert_contains(r1.llm_output, "read src/auth.rs (L1-120)")
  assert_contains(r1.llm_output, "bash: git log -n 5 --oneline")
  assert(host._files["/repo/.maki/triad/01-plan-r1.md"] ~= nil, "plan mirrored")

  -- Stage 2: triad_step("implement") runs ONLY Model 2 (Implementer) and hands off to peer_review.
  local r1b = host._tools.triad_step.handler({ action = "implement" }, ctx)
  assert_eq(r1b.is_error, nil)
  assert_eq(#host._calls, 2)
  assert_eq(host._calls[2].model_spec, "deepseek/deepseek-chat")
  assert_eq(host._calls[2].audience, "general_sub")
  assert_eq(host._calls[2].thinking, "low")
  assert_contains(host._calls[2].message, "PLAN_V1: Touch src/auth.rs", "Model 2 receives verbatim Model 1 plan")
  assert_contains(r1b.llm_output, "Stage 2/3 Complete")
  assert_contains(r1b.llm_output, 'triad_step({ action = "peer_review" })')
  assert_contains(r1b.llm_output, "write src/pkce.rs")
  assert_contains(r1b.llm_output, "bash: cargo test --lib")

  -- Stage 3: triad_step("peer_review") runs ONLY Model 3 and opens Gate 1.
  local r1c = host._tools.triad_step.handler({ action = "peer_review" }, ctx)
  assert_eq(r1c.is_error, nil)
  assert_eq(#host._calls, 3)
  assert_eq(host._calls[3].model_spec, "google/gemini-2.5-flash")
  assert_eq(host._calls[3].audience, "research_sub")
  assert_eq(host._calls[3].thinking, "medium")
  assert_contains(host._calls[3].message, "fn rotate_token()", "Model 3 receives ground-truth git diff")
  assert_contains(host._calls[3].message, "pub fn verify_pkce()", "Model 3 receives newly created untracked file")
  assert_contains(r1c.llm_output, "PEER_REVIEW_VERBATIM")
  assert_contains(r1c.llm_output, "bash: git diff --stat")
  assert_contains(r1c.llm_output, "call the native **`question`** tool")
  assert(host._files["/repo/.maki/triad/03-peer-review-r1.md"] ~= nil, "peer review mirrored")

  -- Step 4: User sends Model 3's review + notes -> Model 2 refines (resumed) -> Auto-Advance to senior_review.
  local r2 = host._tools.triad_step.handler({
    action = "refine_and_senior_review",
    feedback_mode = "review_plus_user",
    user_feedback = "Keep the existing AuthError enum variants unchanged.",
  }, ctx)
  assert_eq(r2.is_error, nil)
  assert_eq(#host._calls, 4)
  assert_eq(host._calls[4].model_spec, "deepseek/deepseek-chat")
  assert_eq(host._calls[4].resumed, true, "Model 2 must resume its implementation checkpoint")
  assert_contains(host._calls[4].message, "PEER_REVIEW_VERBATIM", "verbatim peer review forwarded by Lua")
  assert_contains(host._calls[4].message, "Keep the existing AuthError enum variants unchanged.")
  assert_contains(r2.llm_output, 'triad_step({ action = "senior_review" })')
  assert_contains(r2.llm_output, "bash: cargo test auth::expiry")
  assert_not_contains(r2.llm_output, "cargo test --lib", "resumed stage must not duplicate earlier stage commands")

  -- Step 5: Model 1 RESUMED from its Stage 1 research checkpoint for senior review -> Gate 2.
  local r2b = host._tools.triad_step.handler({ action = "senior_review" }, ctx)
  assert_eq(r2b.is_error, nil)
  assert_eq(#host._calls, 5)
  assert_eq(host._calls[5].model_spec, "mistral/mistral-large-latest")
  assert_eq(host._calls[5].audience, "research_sub")
  assert_eq(host._calls[5].resumed, true, "Model 1 must resume its original research checkpoint")
  assert_contains(host._calls[5].message, "REFINED_IMPL")
  assert_contains(r2b.llm_output, "SENIOR_REVIEW_VERBATIM")
  assert_contains(r2b.llm_output, "bash: cargo clippy --all-targets")
  assert_not_contains(r2b.llm_output, "git log -n 5 --oneline", "resumed senior review must not duplicate Stage 1 trace")

  -- Step 6: User writes their own message to Model 2 based on Model 1's review.
  local r3 = host._tools.triad_step.handler({
    action = "refine_final",
    feedback_mode = "user_only",
    user_feedback = "Use subtle::ConstantTimeEq in src/pkce.rs:18.",
  }, ctx)
  assert_eq(r3.is_error, nil)
  assert_eq(#host._calls, 6)
  assert_eq(host._calls[6].model_spec, "deepseek/deepseek-chat")
  assert_eq(host._calls[6].resumed, true, "Model 2 resumes checkpoint for final polish")
  assert_contains(host._calls[6].message, "Use subtle::ConstantTimeEq in src/pkce.rs:18.")
  assert_not_contains(host._calls[6].message, "SENIOR_REVIEW_VERBATIM", "user_only must NOT include senior review")

  -- Activity artifact exposes full chronological command traces across all 6 stages.
  local act = host._tools.triad_status.handler({ artifact = "activity" }, ctx)
  assert_eq(act.is_error, nil)
  assert_contains(act.llm_output, "Triad Command & Tool Activity Log")
  assert_contains(act.llm_output, "bash: git log -n 5 --oneline")
  assert_contains(act.llm_output, "bash: cargo test --lib")
  assert_contains(act.llm_output, "bash: git diff --stat")
  assert_contains(act.llm_output, "bash: cargo clippy --all-targets")

  -- Default status includes Completed Stages timeline.
  local st = host._tools.triad_status.handler({}, ctx)
  assert_eq(st.is_error, nil)
  assert_contains(st.llm_output, "## Completed Stages")
  assert_contains(st.llm_output, 'artifact = "activity"')

  -- Finalize.
  local r4 = host._tools.triad_step.handler({ action = "complete" }, ctx)
  assert_eq(r4.is_error, nil)
  assert_contains(r4.llm_output, "Triad Workflow Complete")
  assert_contains(r4.llm_output, "`mistral/mistral-large-latest` | 2")
  assert_contains(r4.llm_output, "`deepseek/deepseek-chat` | 3")
  assert_contains(r4.llm_output, "`google/gemini-2.5-flash` | 1")
end)

case("falls_back_to_chat_pause_when_acp_elicitation_unavailable_or_chat_mode", function()
  local host, ctx = make_fake_host({
    plugin_opts = {
      architect_model = "mistral/mistral-large-latest",
      implementer_model = "deepseek/deepseek-chat",
      reviewer_model = "google/gemini-2.5-flash",
      interaction = "auto",
    },
    has_question = false, -- e.g. ACP editor without elicitation.form
  })
  Triad.setup(nil, host)

  local s1 = host._tools.triad_start.handler({ task = "Fix race condition" }, ctx)
  assert_eq(s1.is_error, nil)
  local s2 = host._tools.triad_step.handler({ action = "implement" }, ctx)
  assert_eq(s2.is_error, nil)
  local r1 = host._tools.triad_step.handler({ action = "peer_review" }, ctx)
  assert_eq(r1.is_error, nil)
  assert_contains(r1.llm_output, "END YOUR TURN")
  assert_not_contains(r1.llm_output, "call the native **`question`** tool")

  -- Even if client HAS question tool, interaction = "chat" forces chat pause.
  host._set_has_question(true)
  local t1 = host._tools.triad_start.handler({ task = "Fix race condition", interaction = "chat" }, ctx)
  assert_eq(t1.is_error, nil)
  local t2 = host._tools.triad_step.handler({ action = "implement" }, ctx)
  assert_eq(t2.is_error, nil)
  local r2 = host._tools.triad_step.handler({ action = "peer_review" }, ctx)
  assert_eq(r2.is_error, nil)
  assert_contains(r2.llm_output, "END YOUR TURN")
end)

case("pause_after_plan_and_plan_revision_loop", function()
  local host, ctx = make_fake_host({
    plugin_opts = {
      architect_model = "mistral/mistral-large-latest",
      implementer_model = "deepseek/deepseek-chat",
      reviewer_model = "google/gemini-2.5-flash",
      pause_after_plan = true,
    },
  })
  Triad.setup(nil, host)

  local r1 = host._tools.triad_start.handler({ task = "Add webhook retries" }, ctx)
  assert_eq(r1.is_error, nil)
  assert_eq(#host._calls, 1)
  assert_contains(r1.llm_output, "PLAN_V1")

  -- Revise plan with Model 1 (resumes checkpoint!).
  local r2 = host._tools.triad_step.handler({
    action = "revise_plan",
    user_feedback = "Use exponential backoff capped at 60s.",
  }, ctx)
  assert_eq(r2.is_error, nil)
  assert_eq(#host._calls, 2)
  assert_eq(host._calls[2].resumed, true)
  assert_contains(r2.llm_output, "REVISED PLAN")

  -- Approve plan with extra note -> runs Model 2 and hands off to peer_review.
  local r3 = host._tools.triad_step.handler({
    action = "approve_plan",
    user_feedback = "Add unit test for jitter.",
  }, ctx)
  assert_eq(r3.is_error, nil)
  assert_eq(#host._calls, 3)
  assert_contains(host._calls[3].message, "REVISED PLAN")
  assert_contains(host._calls[3].message, "Add unit test for jitter.")
  assert_contains(r3.llm_output, 'triad_step({ action = "peer_review" })')

  -- Run peer review -> opens Gate 1.
  local r4 = host._tools.triad_step.handler({ action = "peer_review" }, ctx)
  assert_eq(r4.is_error, nil)
  assert_eq(#host._calls, 4)
  assert_contains(r4.llm_output, "PEER_REVIEW_VERBATIM")
end)

case("repeatable_peer_and_senior_loops_plus_skip_refinement", function()
  local host, ctx = make_fake_host({
    plugin_opts = {
      architect_model = "mistral/mistral-large-latest",
      implementer_model = "deepseek/deepseek-chat",
      reviewer_model = "google/gemini-2.5-flash",
    },
  })
  Triad.setup(nil, host)

  -- Start (Stage 1 -> Stage 2 -> Stage 3 #1)
  assert_eq(host._tools.triad_start.handler({ task = "Refactor cache" }, ctx).is_error, nil)
  assert_eq(host._tools.triad_step.handler({ action = "implement" }, ctx).is_error, nil)
  assert_eq(host._tools.triad_step.handler({ action = "peer_review" }, ctx).is_error, nil)
  assert_eq(#host._calls, 3)

  -- Extra cheap loop: Model 2 refines -> Auto-Advance -> Model 3 #2
  local r2a = host._tools.triad_step.handler({
    action = "refine_and_peer_review",
    feedback_mode = "review_only",
  }, ctx)
  assert_eq(r2a.is_error, nil)
  assert_eq(#host._calls, 4)
  assert_eq(host._calls[4].model_spec, "deepseek/deepseek-chat")
  assert_contains(r2a.llm_output, 'triad_step({ action = "peer_review" })')

  local r2b = host._tools.triad_step.handler({ action = "peer_review" }, ctx)
  assert_eq(r2b.is_error, nil)
  assert_eq(#host._calls, 5)
  assert_eq(host._calls[5].model_spec, "google/gemini-2.5-flash")
  assert_contains(r2b.llm_output, "Peer Review Complete (Round 2)")

  -- Skip second refinement -> straight to Model 1 senior review #1
  local r3 = host._tools.triad_step.handler({ action = "senior_review" }, ctx)
  assert_eq(r3.is_error, nil)
  assert_eq(#host._calls, 6)
  assert_eq(host._calls[6].model_spec, "mistral/mistral-large-latest")
  assert_eq(host._calls[6].resumed, true)

  -- Repeatable senior loop: Model 2 refines -> Auto-Advance -> Model 1 senior review #2
  local r4a = host._tools.triad_step.handler({
    action = "refine_and_re_senior_review",
    feedback_mode = "review_only",
  }, ctx)
  assert_eq(r4a.is_error, nil)
  assert_eq(#host._calls, 7)
  assert_eq(host._calls[7].model_spec, "deepseek/deepseek-chat")
  assert_contains(r4a.llm_output, 'triad_step({ action = "senior_review" })')

  local r4b = host._tools.triad_step.handler({ action = "senior_review" }, ctx)
  assert_eq(r4b.is_error, nil)
  assert_eq(#host._calls, 8)
  assert_eq(host._calls[8].model_spec, "mistral/mistral-large-latest")
  assert_contains(r4b.llm_output, "Senior Review Complete (Round 2)")

  -- Accept directly at Gate 2 without sending back to Model 2.
  local r5 = host._tools.triad_step.handler({ action = "complete" }, ctx)
  assert_eq(r5.is_error, nil)
  assert_eq(#host._calls, 8)
end)

case("retry_recovers_from_failed_stage_without_re_running_completed_stages", function()
  local fail_peer_once = true
  local host, ctx = make_fake_host({
    plugin_opts = {
      architect_model = "mistral/mistral-large-latest",
      implementer_model = "deepseek/deepseek-chat",
      reviewer_model = "google/gemini-2.5-flash",
    },
    on_prompt = function(call)
      if call.name:find("peer-reviewer", 1, true) and fail_peer_once then
        fail_peer_once = false
        return {
          tool_calls = {
            { name = "read", input = { path = "src/metrics.rs" } },
            { name = "bash", input = { command = "cargo check --tests" }, is_error = true },
          },
        }, "HTTP 503 provider overloaded"
      end
      return {
        text = "OUTPUT:" .. call.name,
        stats = { turns = 1, tool_calls = 1 },
        tool_calls = { { name = "read", input = { path = "src/metrics.rs" } } },
      }
    end,
  })
  Triad.setup(nil, host)

  assert_eq(host._tools.triad_start.handler({ task = "Add metrics" }, ctx).is_error, nil)
  assert_eq(host._tools.triad_step.handler({ action = "implement" }, ctx).is_error, nil)

  local r1 = host._tools.triad_step.handler({ action = "peer_review" }, ctx)
  assert_eq(r1.is_error, true)
  assert_contains(r1.llm_output, 'Stage "peer_review" failed')
  assert_contains(r1.llm_output, "Commands / tools run before failure:")
  assert_contains(r1.llm_output, "`[ERR]` `bash: cargo check --tests`")
  assert_eq(#host._calls, 3)

  -- Status reports failed stage and recovery instruction.
  local st = host._tools.triad_status.handler({}, ctx)
  assert_contains(st.llm_output, "peer_review")
  assert_contains(st.llm_output, "retry")

  -- Retry only re-runs Model 3 (call #4), NOT Model 1 or Model 2!
  local r2 = host._tools.triad_step.handler({ action = "retry" }, ctx)
  assert_eq(r2.is_error, nil)
  assert_eq(#host._calls, 4)
  assert_eq(host._calls[4].model_spec, "google/gemini-2.5-flash")
  assert_contains(r2.llm_output, "OUTPUT:triad:peer-reviewer")
end)

case("per_run_and_per_step_model_overrides_work", function()
  local host, ctx = make_fake_host({
    plugin_opts = {
      architect_model = "mistral/mistral-large-latest",
      implementer_model = "deepseek/deepseek-chat",
      reviewer_model = "google/gemini-2.5-flash",
    },
  })
  Triad.setup(nil, host)

  local r1 = host._tools.triad_start.handler({
    task = "Migrate parser",
    architect_model = "openai/gpt-5.4",
    implementer_model = "mistral/devstral-small",
  }, ctx)
  assert_eq(r1.is_error, nil)
  assert_eq(host._tools.triad_step.handler({ action = "implement" }, ctx).is_error, nil)
  assert_eq(host._tools.triad_step.handler({ action = "peer_review" }, ctx).is_error, nil)

  assert_eq(host._calls[1].model_spec, "openai/gpt-5.4")
  assert_eq(host._calls[2].model_spec, "mistral/devstral-small")
  assert_eq(host._calls[3].model_spec, "google/gemini-2.5-flash")

  -- Artifact retrieval via triad_status.
  local art = host._tools.triad_status.handler({ artifact = "peer_review" }, ctx)
  assert_eq(art.is_error, nil)
  assert_contains(art.llm_output, "PEER_REVIEW_VERBATIM")
end)

case("graceful_fallback_when_checkpoint_file_missing_on_resume", function()
  local host, ctx = make_fake_host({
    plugin_opts = {
      architect_model = "mistral/mistral-large-latest",
      implementer_model = "deepseek/deepseek-chat",
      reviewer_model = "google/gemini-2.5-flash",
    },
  })
  Triad.setup(nil, host)

  assert_eq(host._tools.triad_start.handler({ task = "Add retry jitter" }, ctx).is_error, nil)
  assert_eq(host._tools.triad_step.handler({ action = "implement" }, ctx).is_error, nil)
  assert_eq(host._tools.triad_step.handler({ action = "peer_review" }, ctx).is_error, nil)

  -- Delete both checkpoint files to simulate external cleanup/corruption.
  host._files["/state/sessions/data/acp-sess-1/maki-triad/implementer.checkpoint.json"] = nil
  host._files["/state/sessions/data/acp-sess-1/maki-triad/architect.checkpoint.json"] = nil

  local r2 = host._tools.triad_step.handler({
    action = "refine_and_senior_review",
    feedback_mode = "review_only",
  }, ctx)
  assert_eq(r2.is_error, nil)
  assert_eq(host._calls[4].resumed, false)
  assert_contains(host._calls[4].message, "PLAN_V1", "fresh fallback includes architect outline")

  local r3 = host._tools.triad_step.handler({ action = "senior_review" }, ctx)
  assert_eq(r3.is_error, nil)
  assert_eq(host._calls[5].resumed, false)
  assert_contains(host._calls[5].message, "PLAN_V1", "fresh senior fallback includes architect outline")
end)

case("git_porcelain_parsing_and_diff_truncation_and_non_git_workspace", function()
  local parsed = Git.parse_porcelain(" M src/a.rs\nR  old.rs -> new.rs\n?? \"quoted name.txt\"\n")
  assert_eq(#parsed, 3)
  assert_eq(parsed[1].path, "src/a.rs")
  assert_eq(parsed[1].untracked, false)
  assert_eq(parsed[2].path, "new.rs")
  assert_eq(parsed[3].path, "quoted name.txt")
  assert_eq(parsed[3].untracked, true)

  -- Large diff truncates cleanly.
  local host = make_fake_host({
    git_state = {
      is_git = true,
      head = "deadbeef",
      status = " M big.txt\n?? bin.dat\n",
      diff_stat = " big.txt | 500 +++",
      diff = string.rep("x", 10000),
    },
    files = {
      ["/repo/bin.dat"] = "PNG\0\1\2binary",
    },
  })
  local baseline = Git.capture_baseline(host)
  -- Clear baseline dirty so bin.dat counts as newly created untracked file.
  baseline.dirty_files = {}
  local changes = Git.collect_changes(host, baseline, 4096)
  assert_eq(changes.truncated, true)
  assert_contains(changes.diff_text, "diff truncated at 4096 bytes")

  -- Non-git workspace degrades gracefully.
  local nongit = make_fake_host({ git_state = { is_git = false } })
  local nb = Git.capture_baseline(nongit)
  assert_eq(nb.is_git, false)
  local nc = Git.collect_changes(nongit, nb, 4096)
  assert_eq(nc.is_git, false)
  assert_contains(nc.status_summary, "not a Git repository")
end)

case("preexisting_dirty_files_are_flagged_and_not_treated_as_new_files", function()
  local host = make_fake_host({
    git_state = {
      is_git = true,
      head = "deadbeef",
      status = "?? scratch_before.txt\n",
      diff_stat = "",
      diff = "",
    },
    files = {
      ["/repo/scratch_before.txt"] = "do not treat as model output",
    },
  })
  local baseline = Git.capture_baseline(host)
  -- Model 2 creates a brand-new file afterward.
  host._files["/repo/src/created_by_m2.rs"] = "pub fn added() {}\n"
  host._git_state.status = "?? scratch_before.txt\n?? src/created_by_m2.rs\n"

  local changes = Git.collect_changes(host, baseline, 65536)
  assert_eq(#changes.new_files, 1)
  assert_eq(changes.new_files[1], "src/created_by_m2.rs")
  assert_eq(#changes.preexisting_dirty, 1)
  assert_eq(changes.preexisting_dirty[1], "scratch_before.txt")
  assert_contains(changes.diff_text, "pub fn added()")
  assert_not_contains(changes.diff_text, "do not treat as model output")
end)

case("package_entrypoint_plugin_maki_triad_lua_loads_cleanly", function()
  local prev_maki = _G.maki
  local host = make_fake_host({
    plugin_opts = {
      architect_model = "mistral/mistral-large-latest",
      implementer_model = "deepseek/deepseek-chat",
      reviewer_model = "google/gemini-2.5-flash",
    },
  })
  _G.maki = host
  local ok, err = pcall(dofile, "plugin/maki-triad.lua")
  _G.maki = prev_maki
  assert(ok, "plugin/maki-triad.lua failed to load: " .. tostring(err))
  assert(host._tools.triad_start ~= nil)
  assert(host._tools.triad_step ~= nil)
  assert(host._tools.triad_status ~= nil)
end)

case("duo_mode_auto_detects_from_two_models_and_resumes_research_checkpoint", function()
  local host, ctx = make_fake_host({
    plugin_opts = {
      implementer_model = "deepseek/deepseek-chat",
      reviewer_model = "mistral/mistral-large-latest",
      implementer_thinking = "medium",
      reviewer_thinking = "high",
    },
  })
  Triad.setup(nil, host)

  -- Stage 1: Model 1 (Researcher + Implementer) does read-only research & hands off to implement.
  local r1a = host._tools.triad_start.handler({ task = "Add CSV export for metrics" }, ctx)
  assert_eq(r1a.is_error, nil)
  assert_eq(#host._calls, 1)
  assert_eq(host._calls[1].model_spec, "deepseek/deepseek-chat")
  assert_eq(host._calls[1].audience, "research_sub")
  assert_eq(host._calls[1].thinking, "medium")
  assert_eq(host._calls[1].resumed, false)
  assert_contains(r1a.llm_output, 'triad_step({ action = "implement" })')

  -- Stage 2: SAME Model 1 resumes its Stage 1 research checkpoint with general_sub write tools!
  local r1b = host._tools.triad_step.handler({ action = "implement" }, ctx)
  assert_eq(r1b.is_error, nil)
  assert_eq(#host._calls, 2)
  assert_eq(host._calls[2].model_spec, "deepseek/deepseek-chat")
  assert_eq(host._calls[2].audience, "general_sub")
  assert_eq(host._calls[2].resumed, true, "duo implementer must resume its own research checkpoint")
  assert_contains(r1b.llm_output, 'triad_step({ action = "peer_review" })')
  assert_contains(r1b.llm_output, "bash: cargo test --lib")
  assert_not_contains(r1b.llm_output, "git log -n 5 --oneline", "duo resumed implementer must not duplicate research trace")

  -- Stage 3: Model 2 (Reviewer) independently reviews the workspace diff -> Gate 1.
  local r1 = host._tools.triad_step.handler({ action = "peer_review" }, ctx)
  assert_eq(r1.is_error, nil)
  assert_eq(#host._calls, 3)
  assert_eq(host._calls[3].model_spec, "mistral/mistral-large-latest")
  assert_eq(host._calls[3].audience, "research_sub")
  assert_eq(host._calls[3].thinking, "high")
  assert_eq(host._calls[3].resumed, false)

  -- Gate output reflects 2-model duo mode and omits senior-review options.
  assert_contains(r1.llm_output, "Triad (2-Model Duo)")
  assert_contains(r1.llm_output, "Model 1 (Researcher + Implementer)")
  assert_contains(r1.llm_output, "Model 2 (Reviewer)")
  assert_contains(r1.llm_output, "PEER_REVIEW_VERBATIM")
  assert_not_contains(r1.llm_output, "refine_and_senior_review")

  -- Senior-only actions are cleanly rejected in duo mode.
  local bad1 = host._tools.triad_step.handler({ action = "senior_review" }, ctx)
  assert_eq(bad1.is_error, true)
  assert_contains(bad1.llm_output, "3-model (triad) mode")

  local bad2 = host._tools.triad_step.handler({ action = "refine_and_senior_review", feedback_mode = "review_only" }, ctx)
  assert_eq(bad2.is_error, true)
  assert_contains(bad2.llm_output, "refine_final")

  -- Loop: Model 1 refines with Model 2's verbatim review -> Auto-Advance -> Model 2 re-reviews.
  local r2a = host._tools.triad_step.handler({
    action = "refine_and_peer_review",
    feedback_mode = "review_plus_user",
    user_feedback = "Also handle empty tables.",
  }, ctx)
  assert_eq(r2a.is_error, nil)
  assert_eq(#host._calls, 4)
  assert_eq(host._calls[4].model_spec, "deepseek/deepseek-chat")
  assert_eq(host._calls[4].resumed, true)
  assert_contains(host._calls[4].message, "PEER_REVIEW_VERBATIM")
  assert_contains(host._calls[4].message, "Also handle empty tables.")
  assert_contains(r2a.llm_output, 'triad_step({ action = "peer_review" })')

  local r2b = host._tools.triad_step.handler({ action = "peer_review" }, ctx)
  assert_eq(r2b.is_error, nil)
  assert_eq(#host._calls, 5)
  assert_eq(host._calls[5].model_spec, "mistral/mistral-large-latest")

  -- Final refinement -> complete.
  local r3 = host._tools.triad_step.handler({
    action = "refine_final",
    feedback_mode = "review_only",
  }, ctx)
  assert_eq(r3.is_error, nil)
  assert_contains(r3.llm_output, "Re-review with Model 2 (Reviewer)")
  assert_not_contains(r3.llm_output, "senior_review")

  local st = host._tools.triad_status.handler({}, ctx)
  assert_eq(st.is_error, nil)
  assert_contains(st.llm_output, "**Mode:** `duo` (2-model)")
  assert_contains(st.llm_output, "Model 1 (Researcher + Implementer)")
  assert_contains(st.llm_output, "Model 2 (Reviewer)")

  local r4 = host._tools.triad_step.handler({ action = "complete" }, ctx)
  assert_eq(r4.is_error, nil)
  assert_contains(r4.llm_output, "`deepseek/deepseek-chat` | 4")
  assert_contains(r4.llm_output, "`mistral/mistral-large-latest` | 2")
end)

case("duo_mode_works_with_architect_and_reviewer_alias_and_plan_pause", function()
  local host, ctx = make_fake_host({
    plugin_opts = {
      architect_model = "mistral/mistral-large-latest",
      reviewer_model = "google/gemini-2.5-flash",
      architect_thinking = "high",
      pause_after_plan = true,
    },
  })
  Triad.setup(nil, host)

  local r1 = host._tools.triad_start.handler({ task = "Add rate limiter" }, ctx)
  assert_eq(r1.is_error, nil)
  assert_eq(#host._calls, 1)
  assert_eq(host._calls[1].model_spec, "mistral/mistral-large-latest")
  assert_eq(host._calls[1].thinking, "high")
  assert_contains(r1.llm_output, "Triad (2-Model Duo) Stage 1 Complete")

  local r2 = host._tools.triad_step.handler({ action = "revise_plan", user_feedback = "Use token bucket." }, ctx)
  assert_eq(r2.is_error, nil)
  assert_eq(#host._calls, 2)
  assert_eq(host._calls[2].model_spec, "mistral/mistral-large-latest")
  assert_eq(host._calls[2].resumed, true)

  local r3 = host._tools.triad_step.handler({ action = "approve_plan", user_feedback = "Keep config minimal." }, ctx)
  assert_eq(r3.is_error, nil)
  assert_eq(#host._calls, 3)
  assert_eq(host._calls[3].model_spec, "mistral/mistral-large-latest")
  assert_eq(host._calls[3].audience, "general_sub")
  assert_eq(host._calls[3].resumed, true)
  assert_contains(host._calls[3].message, "Keep config minimal.")
  assert_contains(r3.llm_output, 'triad_step({ action = "peer_review" })')

  local r4 = host._tools.triad_step.handler({ action = "peer_review" }, ctx)
  assert_eq(r4.is_error, nil)
  assert_eq(#host._calls, 4)
  assert_eq(host._calls[4].model_spec, "google/gemini-2.5-flash")
end)

case("explicit_duo_mode_override_with_three_configured_defaults", function()
  local host, ctx = make_fake_host({
    plugin_opts = {
      architect_model = "mistral/mistral-large-latest",
      implementer_model = "deepseek/deepseek-chat",
      reviewer_model = "google/gemini-2.5-flash",
    },
  })
  Triad.setup(nil, host)

  -- Default 3 models in init.lua, but request mode = "duo" for this run.
  assert_eq(host._tools.triad_start.handler({ task = "Small CLI flag tweak", mode = "duo" }, ctx).is_error, nil)
  assert_eq(host._tools.triad_step.handler({ action = "implement" }, ctx).is_error, nil)
  assert_eq(host._tools.triad_step.handler({ action = "peer_review" }, ctx).is_error, nil)
  assert_eq(#host._calls, 3)
  assert_eq(host._calls[1].model_spec, "deepseek/deepseek-chat")
  assert_eq(host._calls[2].model_spec, "deepseek/deepseek-chat")
  assert_eq(host._calls[3].model_spec, "google/gemini-2.5-flash")

  -- Explicitly passing architect_model on a duo run uses that override as the builder.
  assert_eq(
    host._tools.triad_start.handler({
      task = "Another tweak",
      mode = "duo",
      architect_model = "openai/gpt-5.4",
    }, ctx).is_error,
    nil
  )
  assert_eq(host._tools.triad_step.handler({ action = "implement" }, ctx).is_error, nil)
  assert_eq(host._tools.triad_step.handler({ action = "peer_review" }, ctx).is_error, nil)
  assert_eq(host._calls[4].model_spec, "openai/gpt-5.4")
  assert_eq(host._calls[5].model_spec, "openai/gpt-5.4")
  assert_eq(host._calls[6].model_spec, "google/gemini-2.5-flash")
end)

case("duo_mode_rejects_missing_reviewer_or_builder", function()
  local base_missing_rev = Config.normalize({
    architect_model = "mistral/mistral-large-latest",
    implementer_model = "deepseek/deepseek-chat",
  })
  local _, err1 = Config.resolve_run_config(base_missing_rev, {})
  assert(err1 ~= nil, "missing reviewer_model must fail")
  assert_contains(err1, "reviewer_model")

  local base_only_rev = Config.normalize({
    reviewer_model = "google/gemini-2.5-flash",
  })
  local _, err2 = Config.resolve_run_config(base_only_rev, { mode = "duo" })
  assert(err2 ~= nil, "missing builder must fail in duo mode")
  assert_contains(err2, "implementer_model")
end)

case("trace_formats_all_builtin_and_mcp_tools_and_renders_markdown", function()
  assert_eq(Trace.format_call("bash", { command = "cargo test\n--all" }), "bash: cargo test ; --all")
  assert_eq(
    Trace.format_call("bash", { command = "rg foo src/", workdir = "crates/core" }),
    "bash (in crates/core): rg foo src/"
  )
  local long_cmd = "sed -n '1700,1800p' crates/resonance-gui/src/theme.rs && rg -n 'render_surface_frame' crates/resonance-gui/src/ crates/resonance-core/src/ --glob '*.rs' --context 3"
  assert_eq(Trace.format_call("bash", { command = long_cmd }), "bash: " .. long_cmd)
  assert_eq(Trace.format_call("read", { path = "src/main.rs", offset = 10, limit = 50 }), "read src/main.rs (L10-59)")
  assert_eq(Trace.format_call("read", { path = "src/main.rs", offset = 10 }), "read src/main.rs (from L10)")
  assert_eq(
    Trace.format_call("grep", { pattern = "fn main", path = "src", glob = "*.rs" }),
    'grep "fn main" in src (*.rs)'
  )
  assert_eq(Trace.format_call("glob", { pattern = "**/*.lua", path = "lua" }), 'glob "**/*.lua" in lua')
  assert_eq(Trace.format_call("list", { path = "src" }), "list src")
  assert_eq(Trace.format_call("index", { path = "lua/maki_triad.lua" }), "index lua/maki_triad.lua")
  assert_eq(Trace.format_call("write", { path = "new.rs" }), "write new.rs")
  assert_eq(Trace.format_call("edit", { path = "old.rs" }), "edit old.rs")
  assert_eq(Trace.format_call("multiedit", { path = "a.rs", edits = { {}, {} } }), "multiedit a.rs (2 edits)")
  assert_eq(Trace.format_call("edit_lines", { path = "a.rs", start = 5, ["end"] = 12 }), "edit_lines a.rs (L5-12)")
  assert_eq(Trace.format_call("insert_lines", { path = "a.rs", line = 20 }), "insert_lines a.rs (after L20)")
  assert_eq(
    Trace.format_call("batch", {
      tool_calls = {
        { tool = "read", parameters = { path = "a.rs" } },
        { tool = "read", parameters = { path = "b.rs" } },
        { tool = "read", parameters = { path = "c.rs" } },
        { tool = "read", parameters = { path = "d.rs" } },
        { tool = "read", parameters = { path = "e.rs" } },
        { tool = "read", parameters = { path = "f.rs" } },
      },
    }),
    "batch (6): read a.rs; read b.rs; read c.rs; read d.rs; read e.rs; read f.rs"
  )
  assert_eq(Trace.format_call("webfetch", { url = "https://example.com/docs" }), "webfetch https://example.com/docs")
  assert_eq(Trace.format_call("websearch", { query = "lua 5.4 manual" }), 'websearch "lua 5.4 manual"')
  assert_eq(Trace.format_call("mcp_docs_search", { query = "bwrap", limit = 5 }), "mcp_docs_search(limit=5, query=bwrap)")

  -- Empty rendering distinguishes 0 tool calls from missing trace details.
  assert_eq(Trace.render_markdown({}, { expected_count = 0 }), "_No tool calls executed during this stage._")
  assert_eq(Trace.render_markdown({}, { expected_count = 4 }), "_Tool call details unavailable for this stage._")

  -- Markdown rendering sanitizes backticks, marks errors, supports capping and unlimited mode.
  local sample = {
    { tool = "bash", summary = "bash: echo `hi`", is_error = false },
    { tool = "bash", summary = "bash: cargo test", is_error = true },
    { tool = "read", summary = "read a.rs", is_error = false },
  }
  local md = Trace.render_markdown(sample, { max_entries = 2 })
  assert_contains(md, "1. `[ok]` `bash: echo 'hi'`")
  assert_contains(md, "2. `[ERR]` `bash: cargo test`")
  assert_contains(md, "and 1 more tool calls")

  local md_all = Trace.render_markdown(sample, { max_entries = false })
  assert_contains(md_all, "3. `[ok]` `read a.rs`")
  assert_not_contains(md_all, "more tool calls")
end)

case("trace_falls_back_to_on_event_records_retries_sets_tui_lines_and_card_headers", function()
  local host, ctx = make_fake_host({
    with_ui = true,
    plugin_opts = {
      architect_model = "mistral/mistral-large-latest",
      implementer_model = "deepseek/deepseek-chat",
      reviewer_model = "google/gemini-2.5-flash",
    },
    on_prompt = function(call)
      -- Simulate missing checkpoint tool_use blocks so on_event fallback is exercised!
      return {
        text = "PLAN_VIA_EVENTS",
        stats = { turns = 2, tool_calls = 0, failed_tool_calls = 0 },
        retries = 2,
        skip_checkpoint_tool_blocks = true,
        tool_calls = {
          { id = "ev-1", name = "grep", input = { pattern = "x" } },
          { id = "ev-2", name = "bash", input = { command = "false" }, is_error = true },
        },
      }
    end,
  })
  Triad.setup(nil, host)

  local r1 = host._tools.triad_start.handler({ task = "Inspect event fallback" }, ctx)
  assert_eq(r1.is_error, nil)
  assert_eq(host._calls[1].has_on_event, true)
  assert_eq(host._calls[1].prompt_lines, 8, "TUI live_buf view should show 8 lines")
  assert_contains(r1.llm_output, "2 tool calls | 1 failed | 2 retries")
  assert_contains(r1.llm_output, "1. `[ok]` `grep`")
  assert_contains(r1.llm_output, "2. `[ERR]` `bash`")

  -- Verify crisp Zed/TUI card header formatters without ellipsis truncation.
  assert_eq(host._tools.triad_start.header({ task = "Add auth" }), "triad [research]: Add auth")
  assert_eq(host._tools.triad_start.header({ task = "Add auth", mode = "duo" }), "duo [research]: Add auth")
  local long_task = "Fix a UI corruption bug in the Resonance desktop client when resizing the sidebar rapidly"
  assert_eq(host._tools.triad_start.header({ task = long_task }), "triad [research]: " .. long_task)
  assert_eq(host._tools.triad_step.header({ action = "implement" }), "triad [implement]")
  assert_eq(host._tools.triad_step.header({ action = "peer_review" }), "triad [review]")
  assert_eq(host._tools.triad_step.header({ action = "senior_review" }), "triad [senior review]")
  assert_eq(host._tools.triad_step.header({ action = "refine_and_senior_review" }), "triad [refine -> senior review]")
  assert_eq(host._tools.triad_status.header({ artifact = "activity" }), "triad status: activity")
end)

case("forwards_pasted_session_images_with_vision_gating_and_mid_workflow_sync", function()
  local TINY_PNG_B64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg=="
  local TINY_JPG_B64 = "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2Q=="

  local host, ctx = make_fake_host({
    plugin_opts = {
      architect_model = "mistral/mistral-large-latest",
      implementer_model = "deepseek/deepseek-chat",
      reviewer_model = "google/gemini-2.5-flash",
    },
    -- Architect and Reviewer have vision; Implementer is text-only initially.
    vision_specs = {
      ["mistral/mistral-large-latest"] = true,
      ["google/gemini-2.5-flash"] = true,
      ["openai/gpt-5.4"] = true,
    },
    session_messages = {
      -- Turn 1: user pastes a screenshot earlier in the chat
      {
        role = "user",
        content = {
          { type = "image", source = { media_type = "image/png", data = TINY_PNG_B64, width = 1280, height = 720 } },
          { type = "text", text = "Look at this UI overlap bug." },
        },
      },
      { role = "assistant", content = { { type = "text", text = "I see the overlapping panel." } } },
      -- Turn 2: user invokes maki-triad without re-pasting the image
      { role = "user", content = { { type = "text", text = "Use maki-triad to fix the bug visible in the image." } } },
      {
        role = "assistant",
        content = { { type = "tool_use", id = "tu-cur", name = "triad_start", input = { task = "Fix UI overlap" } } },
      },
    },
  })
  Triad.setup(nil, host)

  -- Stage 1 (Architect — vision enabled): receives saved image path and view_image instruction.
  local r1 = host._tools.triad_start.handler({ task = "Fix UI overlap bug from screenshot" }, ctx)
  assert_eq(r1.is_error, nil)
  local img1_path = "/state/sessions/data/" .. ctx:session_id() .. "/maki-triad/attachments/image-01.png"
  assert(host._files[img1_path] ~= nil and #host._files[img1_path] > 0, "extracted PNG should be persisted")
  assert_contains(host._calls[1].message, "## Attached Images (Inspect with `view_image`)")
  assert_contains(host._calls[1].message, img1_path)
  assert_contains(host._calls[1].message, "PNG, 1280x720")
  assert_contains(r1.llm_output, "Attached Images:** 1 (viewable by this model via `view_image`)")

  -- Stage 2 (Implementer — text-only): gets fallback note, NOT view_image instruction.
  local r2 = host._tools.triad_step.handler({ action = "implement" }, ctx)
  assert_eq(r2.is_error, nil)
  assert_contains(host._calls[2].message, "## Attached Images (Not Directly Viewable by This Model)")
  assert_not_contains(host._calls[2].message, "Call the `view_image` tool")
  assert_contains(r2.llm_output, "Attached Images:** 1 (this model has no vision in Maki")

  -- Stage 3 (Peer Reviewer — vision enabled): fresh session gets image-01.png with view_image instruction.
  local r3 = host._tools.triad_step.handler({ action = "peer_review" }, ctx)
  assert_eq(r3.is_error, nil)
  assert_contains(host._calls[3].message, "## Attached Images (Inspect with `view_image`)")
  assert_contains(host._calls[3].message, img1_path)

  -- Mid-workflow: user pastes a NEW screenshot before refinement + senior review!
  table.insert(host._outer_messages, {
    role = "user",
    content = {
      { type = "image", source = { media_type = "image/jpeg", data = TINY_JPG_B64, width = 800, height = 600 } },
      { type = "text", text = "Still slightly clipped on the right; send to a vision model to refine." },
    },
  })

  -- Override implementer with a vision model (`openai/gpt-5.4`): since the earlier implementer run
  -- was text-only (`role_seen_images.implementer == 0`), the new vision implementer gets BOTH images!
  local r4 = host._tools.triad_step.handler({
    action = "refine_and_senior_review",
    feedback_mode = "review_plus_user",
    user_feedback = "Fix right-side clipping shown in the new screenshot.",
    model = "openai/gpt-5.4",
  }, ctx)
  assert_eq(r4.is_error, nil)
  local img2_path = "/state/sessions/data/" .. ctx:session_id() .. "/maki-triad/attachments/image-02.jpg"
  assert(host._files[img2_path] ~= nil and #host._files[img2_path] > 0, "mid-workflow JPG should be persisted")
  assert_contains(host._calls[4].message, img1_path)
  assert_contains(host._calls[4].message, img2_path)

  -- Stage 5 (Senior Reviewer — resumed vision Architect): already saw image-01.png, so ONLY asked to view image-02.jpg!
  local r5 = host._tools.triad_step.handler({ action = "senior_review" }, ctx)
  assert_eq(r5.is_error, nil)
  assert_eq(host._calls[5].resumed, true)
  assert_contains(host._calls[5].message, "## Newly Attached Images (Inspect with `view_image`)")
  assert_contains(host._calls[5].message, img2_path)
  assert_not_contains(host._calls[5].message, img1_path)

  -- triad_status lists both attached images.
  local st = host._tools.triad_status.handler({}, ctx)
  assert_eq(st.is_error, nil)
  assert_contains(st.llm_output, "## Attached Images")
  assert_contains(st.llm_output, img1_path)
  assert_contains(st.llm_output, img2_path)
end)

case("duo_resumed_implementer_does_not_re_request_already_seen_images", function()
  local TINY_PNG_B64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg=="
  local host, ctx = make_fake_host({
    plugin_opts = {
      implementer_model = "mistral/mistral-large-latest",
      reviewer_model = "google/gemini-2.5-flash",
    },
    vision_specs = {
      ["mistral/mistral-large-latest"] = true,
      ["google/gemini-2.5-flash"] = true,
    },
    session_messages = {
      {
        role = "user",
        content = {
          { type = "image", source = { media_type = "image/png", data = TINY_PNG_B64, width = 640, height = 480 } },
          { type = "text", text = "/user:triad fix badge spacing" },
        },
      },
    },
  })
  Triad.setup(nil, host)

  -- Stage 1 (Duo researcher — vision): sees image-01.png.
  assert_eq(host._tools.triad_start.handler({ task = "Fix badge spacing" }, ctx).is_error, nil)
  assert_contains(host._calls[1].message, "image-01.png")

  -- Stage 2 (Duo implementer — resumed from Stage 1 checkpoint): already inspected image-01.png, no duplicate prompt section!
  assert_eq(host._tools.triad_step.handler({ action = "implement" }, ctx).is_error, nil)
  assert_eq(host._calls[2].resumed, true)
  assert_not_contains(host._calls[2].message, "image-01.png")

  -- Stage 3 (Duo reviewer — fresh session): receives image-01.png.
  assert_eq(host._tools.triad_step.handler({ action = "peer_review" }, ctx).is_error, nil)
  assert_contains(host._calls[3].message, "image-01.png")
end)

case("session_image_segment_ignores_prior_successful_runs_but_keeps_failed_ones", function()
  local TINY_PNG_B64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg=="
  local msgs = {
    -- Old workflow's screenshot + successful triad_start
    { role = "user", content = { { type = "image", source = { media_type = "image/png", data = TINY_PNG_B64 } } } },
    { role = "assistant", content = { { type = "tool_use", id = "old-ok", name = "triad_start", input = {} } } },
    { role = "user", content = { { type = "tool_result", tool_use_id = "old-ok", content = "ok", is_error = false } } },
    -- New workflow's screenshot + a failed triad_start attempt (e.g. bad model typo)
    { role = "user", content = { { type = "image", source = { media_type = "image/png", data = TINY_PNG_B64 } } } },
    { role = "assistant", content = { { type = "tool_use", id = "new-err", name = "triad_start", input = {} } } },
    { role = "user", content = { { type = "tool_result", tool_use_id = "new-err", content = "bad model", is_error = true } } },
    -- Current retry call
    { role = "assistant", content = { { type = "tool_use", id = "cur", name = "triad_start", input = {} } } },
  }
  assert_eq(Images.find_segment_start(msgs), 4, "should start after last successful triad_start result (msg 3)")

  local host, ctx = make_fake_host({
    plugin_opts = {
      architect_model = "mistral/mistral-large-latest",
      implementer_model = "deepseek/deepseek-chat",
      reviewer_model = "google/gemini-2.5-flash",
    },
    vision_specs = { ["mistral/mistral-large-latest"] = true },
    session_messages = msgs,
  })
  Triad.setup(nil, host)

  local r1 = host._tools.triad_start.handler({ task = "Retry after model typo" }, ctx)
  assert_eq(r1.is_error, nil)
  assert_contains(host._calls[1].message, "image-01.png")
  assert_not_contains(host._calls[1].message, "image-02.png")
end)

case("explicit_images_validation_dedup_and_disable_session_forwarding", function()
  local TINY_PNG_B64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg=="
  local host, ctx = make_fake_host({
    plugin_opts = {
      architect_model = "mistral/mistral-large-latest",
      implementer_model = "deepseek/deepseek-chat",
      reviewer_model = "google/gemini-2.5-flash",
    },
    vision_specs = { ["mistral/mistral-large-latest"] = true },
    files = {
      ["/repo/docs/mockup.png"] = "FAKE_PNG_BYTES",
    },
    session_messages = {
      { role = "user", content = { { type = "image", source = { media_type = "image/png", data = TINY_PNG_B64 } } } },
    },
  })
  Triad.setup(nil, host)

  -- Nonexistent explicit image fails cleanly before spending tokens.
  local bad = host._tools.triad_start.handler({
    task = "Check mockup",
    images = { "docs/missing.png" },
  }, ctx)
  assert_eq(bad.is_error, true)
  assert_contains(bad.llm_output, "attached image file not found")
  assert_eq(#host._calls, 0)

  -- Disabling session forwarding skips pasted image but keeps explicit file (and deduplicates duplicates).
  local ok = host._tools.triad_start.handler({
    task = "Check mockup only",
    include_session_images = false,
    images = { "docs/mockup.png", "/repo/docs/mockup.png" },
  }, ctx)
  assert_eq(ok.is_error, nil)
  assert_contains(host._calls[1].message, "/repo/docs/mockup.png")
  assert_not_contains(host._calls[1].message, "image-01.png")
  assert_contains(ok.llm_output, "Attached Images:** 1")
end)

print(string.format("\nResults: %d passed, %d failed", passed, failed))
if failed > 0 then
  os.exit(1)
end
