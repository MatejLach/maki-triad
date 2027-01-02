-- Multi-provider subagent execution with upfront model validation, checkpoint
-- persistence (`Session:save_to` + `maki.agent.load_checkpoint`), and safe cleanup.

local Trace = require("maki_triad.trace")

local M = {}

local MAX_EMPTY_NUDGES = 2
local EMPTY_NUDGE = "You finished without providing your written response. Reply now with the complete requested output."

--- Validate all active provider/model specs upfront before spending any tokens.
function M.validate_models(host, ctx, models, mode)
  local resolved = {}
  local roles
  if mode == "duo" then
    roles = {
      { key = "implementer", label = "Model 1 (Researcher + Implementer)" },
      { key = "reviewer", label = "Model 2 (Reviewer)" },
    }
  else
    roles = {
      { key = "architect", label = "Model 1 (architect_model)" },
      { key = "implementer", label = "Model 2 (implementer_model)" },
      { key = "reviewer", label = "Model 3 (reviewer_model)" },
    }
  end

  for _, role in ipairs(roles) do
    local spec = models[role.key]
    local info, err = host.agent.resolve_model(ctx, { spec = spec })
    if not info or err then
      return nil,
        string.format(
          'Invalid %s "%s": %s. Check your provider login/API key and allowed_models/excluded_models policy.',
          role.label,
          tostring(spec),
          tostring(err or "could not resolve model")
        )
    end
    resolved[role.key] = info
  end

  return resolved, nil
end

--- Validate a single model spec (for mid-run per-step overrides).
function M.validate_single_model(host, ctx, role_label, spec)
  local info, err = host.agent.resolve_model(ctx, { spec = spec })
  if not info or err then
    return nil, string.format('Invalid %s "%s": %s', role_label, tostring(spec), tostring(err or "unknown error"))
  end
  return info, nil
end

local function load_saved_checkpoint(host, path)
  if not path then
    return nil
  end
  local meta = host.fs.metadata(path)
  if not meta then
    return nil
  end
  local cp, err = host.agent.load_checkpoint(path)
  if not cp then
    if host.log and host.log.warn then
      host.log.warn("maki-triad: could not load checkpoint " .. path .. ": " .. tostring(err))
    end
    return nil
  end
  return cp
end

local function has_tool(tool_defs, target_name)
  if type(tool_defs) ~= "table" then
    return false
  end
  for _, def in ipairs(tool_defs) do
    if type(def) == "table" and def.name == target_name then
      return true
    end
  end
  return false
end

--- Execute a single subagent turn (optionally resuming and/or persisting a checkpoint).
-- opts:
--   role            string   "architect" | "implementer" | "reviewer"
--   display_name    string   Subagent label shown in UI / ACP permission prompts
--   model_spec      string   "provider/model-id"
--   thinking        string|number|nil
--   audience        string   "research_sub" | "general_sub"
--   prompt_id       string   "research" | "general"
--   mcp             boolean
--   extra_system    string?
--   message         string?  Prompt when starting fresh (or resuming if message_resumed omitted)
--   message_resumed string?  Optional alternate prompt used when checkpoint successfully loaded
--   build_message   fn?      Optional function({ resumed = bool, supports_vision = bool }) -> string
--   checkpoint_path string?  Path to load/save reusable conversation checkpoint
--   transcript_path string?  Optional fallback path for saving a fresh run's transcript (used for command tracing)
--   load_checkpoint boolean? Try to resume checkpoint_path
--   save_checkpoint boolean? Persist transcript to checkpoint_path via Session:save_to
function M.run_subagent(host, ctx, opts)
  local tool_defs, tools_err = host.agent.tools(ctx, {
    audience = opts.audience,
    spec = opts.model_spec,
    mcp = opts.mcp == true,
  })
  if tools_err then
    return nil, "failed to resolve tools for " .. opts.role .. " (" .. opts.model_spec .. "): " .. tostring(tools_err)
  end

  -- Maki automatically includes `view_image` in `tool_defs` iff `opts.model_spec` has vision enabled.
  local supports_vision = has_tool(tool_defs, "view_image")

  local base_system, sys_err = host.agent.system_prompt(ctx, {
    prompt_id = opts.prompt_id,
    instructions = true,
    tools = tool_defs,
  })
  if sys_err then
    return nil, "failed to build system prompt for " .. opts.role .. ": " .. tostring(sys_err)
  end

  local system = base_system or ""
  if opts.extra_system and opts.extra_system ~= "" then
    system = system .. "\n\n" .. opts.extra_system
  end

  local checkpoint = nil
  local resumed = false
  if opts.load_checkpoint and opts.checkpoint_path then
    checkpoint = load_saved_checkpoint(host, opts.checkpoint_path)
    resumed = checkpoint ~= nil
  end

  local active_transcript_path = (opts.save_checkpoint and opts.checkpoint_path) or opts.transcript_path
  local start_msg_index = 0
  if active_transcript_path then
    if resumed and active_transcript_path == opts.checkpoint_path then
      start_msg_index = Trace.count_messages(host, active_transcript_path)
    elseif host.fs and host.fs.rm then
      -- Clear any stale transcript from an earlier non-resumed run so trace starts cleanly at 0.
      pcall(host.fs.rm, active_transcript_path, { force = true })
    end
  end

  local session_opts = {
    model_spec = opts.model_spec,
    system = system,
    tools = tool_defs,
    audience = opts.audience,
    mcp = opts.mcp == true,
    name = opts.display_name,
    thinking = opts.thinking,
    checkpoint = checkpoint,
  }

  local sess, sess_err = host.agent.session(ctx, session_opts)
  if not sess or sess_err then
    return nil,
      string.format(
        "failed to open %s session on %s: %s",
        opts.role,
        opts.model_spec,
        tostring(sess_err or "unknown error")
      )
  end

  local checkpoint_saved = false
  if active_transcript_path and sess.save_to then
    local _, save_err = sess:save_to(active_transcript_path)
    if save_err then
      if host.log and host.log.warn then
        host.log.warn("maki-triad: could not attach transcript file " .. active_transcript_path .. ": " .. tostring(save_err))
      end
    elseif opts.save_checkpoint and opts.checkpoint_path then
      checkpoint_saved = true
    end
  end

  local collector = Trace.new_collector()
  local prompt_opts = {
    on_event = collector.on_event,
  }
  if host.ui and host.ui.buf and ctx and ctx.live_buf then
    local buf_ok, buf_val = pcall(host.ui.buf, { scratch = true })
    if buf_ok and buf_val then
      pcall(ctx.live_buf, ctx, buf_val)
      prompt_opts.view = buf_val
      prompt_opts.lines = 8
    end
  end

  local prompt_text
  if type(opts.build_message) == "function" then
    prompt_text = opts.build_message({
      resumed = resumed,
      supports_vision = supports_vision,
    })
  else
    prompt_text = (resumed and opts.message_resumed) or opts.message
  end

  -- Always close the session on every path (including errors/cancellations).
  local ok, result, prompt_err = pcall(function()
    local res, err = sess:prompt(prompt_text, prompt_opts)
    local nudges = 0
    while not err and res and (res.text == nil or res.text:match("^%s*$")) and nudges < MAX_EMPTY_NUDGES do
      nudges = nudges + 1
      res, err = sess:prompt(EMPTY_NUDGE, prompt_opts)
    end
    return res, err
  end)

  if not ok then
    local err_msg = tostring(result)
    sess:close({ llm_output = err_msg, is_error = true })
    local trace = Trace.collect(host, active_transcript_path, start_msg_index, collector)
    if #trace.calls > 0 then
      err_msg = err_msg .. "\n\nCommands / tools run before failure:\n" .. Trace.render_markdown(trace.calls, { max_entries = 20 })
    end
    return nil, string.format("%s (%s) raised error: %s", opts.role, opts.model_spec, err_msg)
  end

  if prompt_err then
    local partial = (type(result) == "table" and result.text and result.text ~= "")
        and ("\n\nPartial output:\n" .. result.text)
      or ""
    local err_msg = string.format("%s (%s) failed: %s%s", opts.role, opts.model_spec, tostring(prompt_err), partial)
    sess:close({ llm_output = err_msg, is_error = true, reason = tostring(prompt_err) })
    local trace = Trace.collect(host, active_transcript_path, start_msg_index, collector)
    if #trace.calls > 0 then
      err_msg = err_msg .. "\n\nCommands / tools run before failure:\n" .. Trace.render_markdown(trace.calls, { max_entries = 20 })
    end
    return nil, err_msg
  end

  local text = (result and result.text) or ""
  if text:match("^%s*$") then
    local err_msg = string.format("%s (%s) finished with an empty response", opts.role, opts.model_spec)
    sess:close({ llm_output = err_msg, is_error = true })
    local trace = Trace.collect(host, active_transcript_path, start_msg_index, collector)
    if #trace.calls > 0 then
      err_msg = err_msg .. "\n\nCommands / tools run before failure:\n" .. Trace.render_markdown(trace.calls, { max_entries = 20 })
    end
    return nil, err_msg
  end

  sess:close({ llm_output = text, is_error = false })

  local trace = Trace.collect(host, active_transcript_path, start_msg_index, collector)
  local stats = (result and result.stats) or {}
  local tool_calls = stats.tool_calls
  if (not tool_calls or tool_calls == 0) and #trace.calls > 0 then
    tool_calls = #trace.calls
  end
  local failed_calls = stats.failed_tool_calls or 0
  if failed_calls == 0 and #trace.calls > 0 then
    for _, c in ipairs(trace.calls) do
      if c.is_error then
        failed_calls = failed_calls + 1
      end
    end
  end

  return {
    text = text,
    resumed = resumed,
    supports_vision = supports_vision,
    checkpoint_saved = checkpoint_saved and (opts.checkpoint_path and host.fs.metadata(opts.checkpoint_path) ~= nil),
    trace = trace,
    metrics = {
      supports_vision = supports_vision,
      turns = stats.turns or 0,
      tool_calls = tool_calls or 0,
      failed_tool_calls = failed_calls,
      retries = trace.retries or 0,
      input_tokens = (result and result.input_tokens) or 0,
      output_tokens = (result and result.output_tokens) or 0,
      cache_read_input_tokens = (result and result.cache_read_input_tokens) or 0,
      cache_creation_input_tokens = (result and result.cache_creation_input_tokens) or 0,
      duration_ms = (result and result.duration_ms) or 0,
    },
  }, nil
end

return M
