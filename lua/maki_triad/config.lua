-- Configuration schema, defaults, validation, and per-run override merging for maki-triad.

local M = {}

local VALID_INTERACTIONS = {
  auto = true,
  question = true,
  chat = true,
}

M.OPTION_SPECS = {
  architect_model = {
    type = "string",
    desc = "Model 1 (bigger): provider/model-id for deep research, planning, and final senior review.",
  },
  implementer_model = {
    type = "string",
    desc = "Model 2 (smaller): provider/model-id for implementation and review-driven refinement.",
  },
  reviewer_model = {
    type = "string",
    desc = "Model 3 (smaller): provider/model-id for initial peer review of Model 2's implementation.",
  },
  architect_thinking = {
    type = "string",
    desc = "Optional thinking setting for Model 1 (off|adaptive|minimal|low|medium|high|xhigh|max|token budget).",
  },
  implementer_thinking = {
    type = "string",
    desc = "Optional thinking setting for Model 2.",
  },
  reviewer_thinking = {
    type = "string",
    desc = "Optional thinking setting for Model 3.",
  },
  interaction = {
    default = "auto",
    desc = 'How user checkpoints prompt in ACP/TUI: "auto" (use question form when available, else chat), "question", or "chat".',
  },
  pause_after_plan = {
    default = false,
    desc = "Pause for user approval right after Model 1's research/plan before Model 2 starts editing.",
  },
  auto_initial_review = {
    default = true,
    desc = "Automatically send Model 2's initial implementation to Model 3 for peer review.",
  },
  include_mcp_architect = {
    default = false,
    desc = "Allow MCP tools inside Model 1 research and senior review subagents.",
  },
  include_mcp_implementer = {
    default = false,
    desc = "Allow MCP tools inside Model 2 implementation subagents.",
  },
  include_mcp_reviewer = {
    default = false,
    desc = "Allow MCP tools inside Model 3 peer review subagents.",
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
}

M.DEFAULTS = {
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

  if non_empty_string(input.architect_model) then
    merged.architect_model = non_empty_string(input.architect_model)
  end
  if non_empty_string(input.implementer_model) then
    merged.implementer_model = non_empty_string(input.implementer_model)
  end
  if non_empty_string(input.reviewer_model) then
    merged.reviewer_model = non_empty_string(input.reviewer_model)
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
  if non_empty_string(input.interaction) then
    merged.interaction = non_empty_string(input.interaction)
  end

  local cfg, err = M.normalize(merged)
  if err then
    return nil, err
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
        .. ". Set them in ~/.config/maki/init.lua under plugins[\"maki-triad\"] "
        .. 'or pass them as parameters (e.g. architect_model = "mistral/mistral-large-latest", '
        .. 'implementer_model = "deepseek/deepseek-chat", reviewer_model = "google/gemini-2.5-flash").'
  end

  return cfg, nil
end

return M
