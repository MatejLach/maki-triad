-- Configuration schema, defaults, validation, and per-run override merging for maki-triad.

local M = {}

local VALID_INTERACTIONS = {
  auto = true,
  question = true,
  chat = true,
}

local VALID_MODES = {
  auto = true,
  triad = true,
  duo = true,
}

M.OPTION_SPECS = {
  mode = {
    default = "auto",
    desc = 'Workflow mode: "auto" (3-model triad if all 3 models are set; 2-model duo if reviewer + one of implementer/architect is set), "triad" (3 models), or "duo" (2 models: researcher+implementer and reviewer).',
  },
  architect_model = {
    type = "string",
    desc = "Model 1 in 3-model mode (research, planning, senior review). In 2-model mode, optional alias for the researcher+implementer model if implementer_model is omitted.",
  },
  implementer_model = {
    type = "string",
    desc = "Model 2 in 3-model mode (implementation & refinement), or Model 1 (researcher+implementer) in 2-model mode.",
  },
  reviewer_model = {
    type = "string",
    desc = "Reviewer model: Model 3 (peer reviewer) in 3-model mode, or Model 2 (reviewer) in 2-model mode.",
  },
  architect_thinking = {
    type = "string",
    desc = "Optional thinking setting for Model 1 (off|adaptive|minimal|low|medium|high|xhigh|max|token budget).",
  },
  implementer_thinking = {
    type = "string",
    desc = "Optional thinking setting for the implementer (or researcher+implementer in 2-model mode).",
  },
  reviewer_thinking = {
    type = "string",
    desc = "Optional thinking setting for the reviewer model.",
  },
  interaction = {
    default = "auto",
    desc = 'How user checkpoints prompt in ACP/TUI: "auto" (use question form when available, else chat), "question", or "chat".',
  },
  pause_after_plan = {
    default = false,
    desc = "Pause for user approval right after the research/plan stage before editing files.",
  },
  auto_initial_review = {
    default = true,
    desc = "Automatically send the initial implementation to the reviewer model.",
  },
  include_mcp_architect = {
    default = false,
    desc = "Allow MCP tools inside the architect (or researcher in 2-model mode) subagent.",
  },
  include_mcp_implementer = {
    default = false,
    desc = "Allow MCP tools inside the implementer subagent.",
  },
  include_mcp_reviewer = {
    default = false,
    desc = "Allow MCP tools inside the reviewer subagent.",
  },
  max_diff_bytes = {
    default = 65536,
    min = 4096,
    desc = "Maximum bytes of inline git diff included in review prompts (reviewers still have read/grep/index tools).",
  },
  save_artifacts_dir = {
    type = "string",
    desc = "Optional workspace-relative directory (e.g. .maki/triad) to mirror Markdown plan and review artifacts.",
  },
  forward_session_images = {
    default = true,
    desc = "Automatically extract images pasted in the outer chat session so vision-capable subagents can inspect them via view_image.",
  },
}

M.DEFAULTS = {
  mode = "auto",
  architect_model = nil,
  implementer_model = nil,
  reviewer_model = nil,
  architect_thinking = nil,
  implementer_thinking = nil,
  reviewer_thinking = nil,
  interaction = "auto",
  pause_after_plan = false,
  auto_initial_review = true,
  include_mcp_architect = false,
  include_mcp_implementer = false,
  include_mcp_reviewer = false,
  max_diff_bytes = 65536,
  save_artifacts_dir = nil,
  forward_session_images = true,
}

local function non_empty_string(v)
  if type(v) ~= "string" then
    return nil
  end
  local trimmed = v:match("^%s*(.-)%s*$")
  if trimmed == "" then
    return nil
  end
  return trimmed
end

local function normalize_thinking(v)
  if v == nil then
    return nil
  end
  if type(v) == "number" then
    return v
  end
  if type(v) == "string" then
    local trimmed = v:match("^%s*(.-)%s*$")
    if trimmed == "" then
      return nil
    end
    local as_num = tonumber(trimmed)
    if as_num and trimmed:match("^%d+$") then
      return math.floor(as_num)
    end
    return trimmed
  end
  return nil
end

--- Validate and normalize a raw configuration table (merged over defaults).
function M.normalize(raw)
  local cfg = {}
  for k, v in pairs(M.DEFAULTS) do
    cfg[k] = v
  end

  if type(raw) == "table" then
    for k, v in pairs(raw) do
      if M.OPTION_SPECS[k] then
        cfg[k] = v
      elseif k == "models" and type(v) == "table" then
        -- Convenience nested form for setup({ models = { architect = ..., implementer = ..., reviewer = ... } })
        if v.architect ~= nil then
          cfg.architect_model = v.architect
        end
        if v.implementer ~= nil then
          cfg.implementer_model = v.implementer
        end
        if v.reviewer ~= nil then
          cfg.reviewer_model = v.reviewer
        end
      elseif k == "thinking" and type(v) == "table" then
        if v.architect ~= nil then
          cfg.architect_thinking = v.architect
        end
        if v.implementer ~= nil then
          cfg.implementer_thinking = v.implementer
        end
        if v.reviewer ~= nil then
          cfg.reviewer_thinking = v.reviewer
        end
      elseif k == "mcp" and type(v) == "table" then
        if v.architect ~= nil then
          cfg.include_mcp_architect = v.architect
        end
        if v.implementer ~= nil then
          cfg.include_mcp_implementer = v.implementer
        end
        if v.reviewer ~= nil then
          cfg.include_mcp_reviewer = v.reviewer
        end
      end
    end
  end

  local mode = non_empty_string(cfg.mode) or "auto"
  if not VALID_MODES[mode] then
    return nil,
      string.format('maki-triad: invalid mode "%s" (expected "auto", "triad", or "duo")', tostring(cfg.mode))
  end
  cfg.mode = mode

  cfg.architect_model = non_empty_string(cfg.architect_model)
  cfg.implementer_model = non_empty_string(cfg.implementer_model)
  cfg.reviewer_model = non_empty_string(cfg.reviewer_model)

  cfg.architect_thinking = normalize_thinking(cfg.architect_thinking)
  cfg.implementer_thinking = normalize_thinking(cfg.implementer_thinking)
  cfg.reviewer_thinking = normalize_thinking(cfg.reviewer_thinking)

  cfg.save_artifacts_dir = non_empty_string(cfg.save_artifacts_dir)

  local interaction = non_empty_string(cfg.interaction) or "auto"
  if not VALID_INTERACTIONS[interaction] then
    return nil,
      string.format(
        'maki-triad: invalid interaction "%s" (expected "auto", "question", or "chat")',
        tostring(cfg.interaction)
      )
  end
  cfg.interaction = interaction

  cfg.pause_after_plan = cfg.pause_after_plan == true
  cfg.auto_initial_review = cfg.auto_initial_review ~= false
  cfg.include_mcp_architect = cfg.include_mcp_architect == true
  cfg.include_mcp_implementer = cfg.include_mcp_implementer == true
  cfg.include_mcp_reviewer = cfg.include_mcp_reviewer == true
  cfg.forward_session_images = cfg.forward_session_images ~= false

  local max_diff = tonumber(cfg.max_diff_bytes) or M.DEFAULTS.max_diff_bytes
  if max_diff < 4096 then
    return nil, "maki-triad: max_diff_bytes must be at least 4096"
  end
  cfg.max_diff_bytes = math.floor(max_diff)

  return cfg, nil
end

--- Merge per-run tool input overrides on top of the plugin's base config.
function M.resolve_run_config(base_cfg, input)
  input = input or {}
  local merged = {}
  for k, v in pairs(base_cfg) do
    merged[k] = v
  end

  local input_arch = non_empty_string(input.architect_model)
  local input_impl = non_empty_string(input.implementer_model)
  local input_rev = non_empty_string(input.reviewer_model)

  if non_empty_string(input.mode) then
    merged.mode = non_empty_string(input.mode)
  end
  if input_arch then
    merged.architect_model = input_arch
  end
  if input_impl then
    merged.implementer_model = input_impl
  end
  if input_rev then
    merged.reviewer_model = input_rev
  end
  if input.architect_thinking ~= nil then
    merged.architect_thinking = normalize_thinking(input.architect_thinking)
  end
  if input.implementer_thinking ~= nil then
    merged.implementer_thinking = normalize_thinking(input.implementer_thinking)
  end
  if input.reviewer_thinking ~= nil then
    merged.reviewer_thinking = normalize_thinking(input.reviewer_thinking)
  end
  if input.pause_after_plan ~= nil then
    merged.pause_after_plan = input.pause_after_plan == true
  end
  if input.auto_initial_review ~= nil then
    merged.auto_initial_review = input.auto_initial_review == true
  end
  if input.include_session_images ~= nil then
    merged.forward_session_images = input.include_session_images == true
  end
  if non_empty_string(input.interaction) then
    merged.interaction = non_empty_string(input.interaction)
  end

  local cfg, err = M.normalize(merged)
  if err then
    return nil, err
  end

  -- Determine effective mode ("triad" = 3 models, "duo" = 2 models: researcher+implementer & reviewer).
  local effective_mode = cfg.mode
  if effective_mode == "auto" then
    if cfg.architect_model and cfg.implementer_model and cfg.reviewer_model then
      effective_mode = "triad"
    elseif cfg.reviewer_model and (cfg.implementer_model or cfg.architect_model) then
      effective_mode = "duo"
    else
      effective_mode = "triad"
    end
  end

  if effective_mode == "duo" then
    -- Pick the unified Researcher+Implementer model.
    -- If the user explicitly passed architect_model (without implementer_model) for this duo run,
    -- honor that override over a default implementer_model from init.lua.
    local builder_model, builder_thinking
    if input_impl then
      builder_model = input_impl
      builder_thinking = cfg.implementer_thinking
    elseif input_arch then
      builder_model = input_arch
      builder_thinking = cfg.architect_thinking ~= nil and cfg.architect_thinking or cfg.implementer_thinking
    elseif cfg.implementer_model then
      builder_model = cfg.implementer_model
      builder_thinking = cfg.implementer_thinking ~= nil and cfg.implementer_thinking or cfg.architect_thinking
    else
      builder_model = cfg.architect_model
      builder_thinking = cfg.architect_thinking ~= nil and cfg.architect_thinking or cfg.implementer_thinking
    end

    local missing = {}
    if not builder_model then
      table.insert(missing, "implementer_model (or architect_model)")
    end
    if not cfg.reviewer_model then
      table.insert(missing, "reviewer_model")
    end
    if #missing > 0 then
      return nil,
        "Missing required 2-model (duo) configuration: "
          .. table.concat(missing, ", ")
          .. '. Set them in ~/.config/maki/init.lua under plugins["maki-triad"] '
          .. 'or pass them as parameters (e.g. implementer_model = "deepseek/deepseek-chat", '
          .. 'reviewer_model = "mistral/mistral-large-latest").'
    end

    cfg.mode = "duo"
    cfg.architect_model = nil
    cfg.implementer_model = builder_model
    cfg.implementer_thinking = builder_thinking
    cfg.architect_thinking = nil
    cfg.include_mcp_implementer = cfg.include_mcp_implementer or cfg.include_mcp_architect
    return cfg, nil
  end

  local missing = {}
  if not cfg.architect_model then
    table.insert(missing, "architect_model")
  end
  if not cfg.implementer_model then
    table.insert(missing, "implementer_model")
  end
  if not cfg.reviewer_model then
    table.insert(missing, "reviewer_model")
  end

  if #missing > 0 then
    return nil,
      "Missing required model configuration: "
        .. table.concat(missing, ", ")
        .. '. Set all 3 models for Triad mode (architect_model, implementer_model, reviewer_model) '
        .. "or set 2 models (implementer_model [or architect_model] + reviewer_model) for 2-model Duo mode "
        .. 'in ~/.config/maki/init.lua under plugins["maki-triad"] or via triad_start parameters '
        .. '(e.g. architect_model = "mistral/mistral-large-latest", '
        .. 'implementer_model = "deepseek/deepseek-chat", reviewer_model = "google/gemini-2.5-flash").'
  end

  cfg.mode = "triad"
  return cfg, nil
end

return M
