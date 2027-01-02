-- maki-triad: Multi-provider 3-model coding workflow plugin for Maki (ACP & TUI).
--
-- Orchestrates:
--   Model 1 (Architect, bigger)   -> deep codebase research & implementation outline
--   Model 2 (Implementer, smaller)-> guided implementation & review refinements
--   Model 3 (Reviewer, smaller)   -> initial peer review on ground-truth git diff
--   User Decision Gate 1          -> send Model 3 review as-is / + notes / own review / skip / re-loop
--   Model 1 (Senior Reviewer)     -> resumed from Stage 1 research checkpoint for final review
--   User Decision Gate 2          -> send Model 1 review / own message / re-loop / accept as done

local Config = require("maki_triad.config")
local Engine = require("maki_triad.engine")

local M = {}

local host_states = setmetatable({}, { __mode = "k" })

local function try_tool_view()
  local ok, mod = pcall(require, "@maki/tool_view")
  if ok and mod then
    return mod
  end
  ok, mod = pcall(require, "maki.tool_view")
  if ok and mod then
    return mod
  end
  return nil
end

local function make_restore(default_lines)
  return function(_input, output, is_error, ctx)
    local ToolView = try_tool_view()
    if not ToolView or not ToolView.restore_markdown then
      return nil
    end
    local tol = ctx and ctx.tool_output_lines and ctx:tool_output_lines() or nil
    local max_lines = (tol and tol.other) or default_lines or 4
    return ToolView.restore_markdown(output, is_error == true, {
      max_lines = max_lines,
      keep = "head",
    })
  end
end

local STEP_HEADERS = {
  implement = "triad [implement]",
  approve_plan = "triad [implement]",
  revise_plan = "triad [revise plan]",
  peer_review = "triad [review]",
  senior_review = "triad [senior review]",
  refine_and_senior_review = "triad [refine -> senior review]",
  refine_and_peer_review = "triad [refine -> review]",
  refine_and_re_senior_review = "triad [refine -> senior review]",
  refine_final = "triad [refine final]",
  retry = "triad [retry]",
  complete = "triad [complete]",
  cancel = "triad [cancel]",
}

local function register_tools(host, get_cfg)
  host.api.register_tool({
    name = "triad_start",
    description = [[Start a multi-provider 3-model (triad) or 2-model (duo) coding workflow for a feature or bug fix.

Runs Stage 1 (Research & Implementation Plan) on Model 1 (read-only tools, checkpoint saved) and returns its full command/tool activity trace plus the plan:
- When `pause_after_plan` is false (default), returns an Auto-Advance handoff instructing you to post a brief live status update in chat and immediately call `triad_step({ action = "implement" })` (which in turn hands off to `peer_review`), giving separate live progress cards per model in ACP/Zed.
- When `pause_after_plan` is true, pauses for user approval before editing files.

Images pasted by the user in this chat are automatically extracted and handed to any vision-capable Triad/Duo subagent via Maki's built-in `view_image` tool (and you can also pass workspace file paths in `images`). Still include a concise text summary of visual symptoms in `task` so any non-vision subagent model can follow along.

Every model can be on a different provider (`provider/model-id`). Configured defaults from `init.lua` are used automatically unless overridden here.
Always follow the "Action Required From Orchestrator" directive in the output (auto-advance with a short progress update, or display the plan/review verbatim and prompt the user at a decision gate).]],
    kind = "execute",
    audiences = { "main" },
    timeout = false,
    schema = {
      type = "object",
      required = { "task" },
      additionalProperties = false,
      properties = {
        task = {
          type = "string",
          description = "Detailed description of the feature or bug fix to research, implement, and review.",
        },
        extra_context = {
          type = "string",
          description = "Optional extra constraints, file hints, or acceptance criteria for Stage 1 research.",
        },
        images = {
          type = "array",
          items = { type = "string" },
          description = "Optional explicit paths to image files (png/jpg/gif/webp) for vision-capable subagents to inspect via view_image (pasted chat screenshots are already forwarded automatically).",
        },
        include_session_images = {
          type = "boolean",
          description = "Whether to automatically extract images pasted in this chat session for vision-capable subagents (default: true).",
        },
        mode = {
          type = "string",
          enum = { "auto", "triad", "duo" },
          description = 'Optional workflow mode: "auto" (default: 3-model triad if all 3 models are set, else 2-model duo if reviewer + one builder is set), "triad" (3 models), or "duo" (2 models: researcher+implementer and reviewer).',
        },
        architect_model = {
          type = "string",
          description = 'Optional override for Model 1 (architect/senior reviewer in 3-model mode, or researcher+implementer alias in 2-model mode), as "provider/model-id".',
        },
        implementer_model = {
          type = "string",
          description = 'Optional override for the implementer (Model 2 in 3-model mode, or Model 1 researcher+implementer in 2-model mode), as "provider/model-id".',
        },
        reviewer_model = {
          type = "string",
          description = 'Optional override for the reviewer (Model 3 peer reviewer in 3-model mode, or Model 2 reviewer in 2-model mode), as "provider/model-id".',
        },
        architect_thinking = {
          type = "string",
          description = "Optional thinking override for Model 1 (off|adaptive|minimal|low|medium|high|xhigh|max|budget).",
        },
        implementer_thinking = {
          type = "string",
          description = "Optional thinking override for the implementer (or researcher+implementer in 2-model mode).",
        },
        reviewer_thinking = {
          type = "string",
          description = "Optional thinking override for the reviewer.",
        },
        pause_after_plan = {
          type = "boolean",
          description = "If true, pause right after Stage 1 research & plan for user approval before editing files.",
        },
        auto_initial_review = {
          type = "boolean",
          description = "If false, stop after initial implementation without automatically running the reviewer.",
        },
        interaction = {
          type = "string",
          enum = { "auto", "question", "chat" },
          description = 'Override checkpoint UX: "auto" (ACP question form if available, else chat), "question", or "chat".',
        },
      },
    },
    examples = {
      {
        task = "Add OAuth2 PKCE refresh token rotation to the auth service",
      },
      {
        task = "Add CSV export for usage reports",
        mode = "duo",
      },
    },
    header = function(input)
      local t = (input and input.task) or ""
      t = t:gsub("\r\n", "\n"):gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
      local prefix = (input and input.mode == "duo") and "duo [research]: " or "triad [research]: "
      return prefix .. t
    end,
    restore = make_restore(10),
    handler = function(input, ctx)
      return Engine.start(host, get_cfg(), input, ctx)
    end,
  })

  host.api.register_tool({
    name = "triad_step",
    description = [[Advance an active Triad (3-model) or Duo (2-model) workflow by one model stage, run a repeatable review/refinement loop, or retry a failed stage.

Each call runs at most ONE subagent stage so ACP/Zed shows a distinct progress card and full command/tool activity trace per model. Follow any "Auto-Advance" handoff directive immediately (post a brief live status update in chat and call the next `triad_step`), and pause at User Decision Gates.

Verbatim reviews are persisted inside plugin state—never re-paste them into `user_feedback`. Only put the user's own notes or custom review in `user_feedback`. Any new screenshots pasted by the user in chat since the last step are automatically forwarded to vision-capable subagents (or pass explicit file paths in `images`).

Actions:
- `implement`: Run Stage 2 initial implementation after Stage 1 research (auto-hands off to `peer_review` if `auto_initial_review` is enabled).
- `approve_plan`: Same as `implement`, used after a `pause_after_plan` gate (accepts optional `user_feedback` notes).
- `revise_plan`: Resume the researcher to revise the plan using `user_feedback`.
- `peer_review`: Run or re-run the reviewer model (Model 3 in triad, Model 2 in duo) on the current workspace diff.
- `senior_review`: (3-model only) Resume Model 1 from its research checkpoint for Senior Review of the current diff.
- `refine_and_senior_review`: (3-model only) Resume Model 2 with peer review / user feedback, then auto-hand off to `senior_review`.
- `refine_and_peer_review`: Resume the implementer with feedback, then auto-hand off to `peer_review`.
- `refine_and_re_senior_review`: (3-model only) Resume Model 2 with senior review / user feedback, then auto-hand off to `senior_review`.
- `refine_final`: Resume the implementer with the latest review / user message / both for fixes, then confirm completion.
- `retry`: Resume from the last failed/cancelled stage without repeating completed stages.
- `complete`: Accept the current implementation and finish the workflow.
- `cancel`: Stop the workflow without further model calls.]],
    kind = "execute",
    audiences = { "main" },
    timeout = false,
    schema = {
      type = "object",
      required = { "action" },
      additionalProperties = false,
      properties = {
        action = {
          type = "string",
          enum = {
            "implement",
            "approve_plan",
            "revise_plan",
            "refine_and_senior_review",
            "refine_and_peer_review",
            "senior_review",
            "peer_review",
            "refine_final",
            "refine_and_re_senior_review",
            "retry",
            "complete",
            "cancel",
          },
          description = "Workflow transition to execute.",
        },
        feedback_mode = {
          type = "string",
          enum = { "review_only", "review_plus_user", "user_only" },
          description = 'For refine actions: "review_only" (send saved review verbatim), "review_plus_user" (saved review + user_feedback), or "user_only" (only user_feedback).',
        },
        user_feedback = {
          type = "string",
          description = "Only the user's own custom review, notes, overrides, or plan revision instructions.",
        },
        images = {
          type = "array",
          items = { type = "string" },
          description = "Optional explicit paths to new image files for vision-capable subagents to inspect via view_image (newly pasted chat screenshots are also forwarded automatically).",
        },
        model = {
          type = "string",
          description = 'Optional one-step "provider/model-id" override for the primary model invoked by this action.',
        },
        thinking = {
          type = "string",
          description = "Optional one-step thinking level override.",
        },
      },
    },
    examples = {
      {
        action = "implement",
      },
      {
        action = "refine_and_senior_review",
        feedback_mode = "review_only",
      },
      {
        action = "refine_final",
        feedback_mode = "user_only",
        user_feedback = "Fix issue #1 from the review, but leave the public function signature unchanged.",
      },
    },
    header = function(input)
      local act = (input and input.action) or "step"
      local base = STEP_HEADERS[act] or ("triad [" .. act .. "]")
      local suffix = {}
      if input and input.feedback_mode then
        table.insert(suffix, input.feedback_mode)
      end
      if input and input.model then
        table.insert(suffix, input.model)
      end
      if #suffix > 0 then
        return base .. " (" .. table.concat(suffix, ", ") .. ")"
      end
      return base
    end,
    restore = make_restore(10),
    handler = function(input, ctx)
      return Engine.step(host, get_cfg(), input, ctx)
    end,
  })

  host.api.register_tool({
    name = "triad_status",
    description = "Inspect the active Triad/Duo workflow mode, stage, models, checkpoint status, stage history, usage stats, and saved artifact paths, or retrieve a saved verbatim artifact (plan, implementation, peer_review, senior_review, activity).",
    kind = "read",
    permission = "fs_read",
    audiences = { "main" },
    schema = {
      type = "object",
      additionalProperties = false,
      properties = {
        artifact = {
          type = "string",
          enum = { "plan", "implementation", "peer_review", "senior_review", "activity" },
          description = "Optional artifact name to read verbatim instead of the summary status (`activity` returns the full per-command trace across all stages).",
        },
      },
    },
    header = function(input)
      if input and input.artifact then
        return "triad status: " .. input.artifact
      end
      return "triad status"
    end,
    restore = make_restore(8),
    handler = function(input, ctx)
      return Engine.status(host, input, ctx)
    end,
  })

  if host.api.register_prompt_hint then
    host.api.register_prompt_hint({
      slot = "tool_usage",
      prompt = "system",
      content = "- **maki-triad** (`triad_start`, `triad_step`, `triad_status`): When the user asks to run the 3-model Triad or 2-model Duo workflow (or uses `/user:triad` / `/project:triad`), delegate the entire research -> implement -> review cycle through `triad_start` and `triad_step` instead of editing files directly. Each call runs one model stage and returns its full command/tool activity trace. On Auto-Advance handoffs, post a brief progress update in chat (stage, model, time, key commands/files) and immediately call the next `triad_step` without pausing. At User Decision Gates, show returned plans/reviews verbatim and follow the checkpoint interaction directive (`question` tool when instructed, or pausing in chat).",
    })
  end
end

--- Initialize maki-triad (idempotent per host).
-- When called without `opts` (e.g. from `plugin/maki-triad.lua`), reads validated options
-- from `maki.setup({ plugins = { ["maki-triad"] = { ... } } })` via `maki.api.register_options`.
-- When called with `opts` (e.g. from `maki.pack.add(..., { load = ... })` or `init.lua`),
-- merges those options on top of the current configuration.
function M.setup(opts, host)
  host = host or maki
  local entry = host_states[host]

  if not entry then
    local base_raw = {}
    if opts == nil and host.api and host.api.register_options then
      base_raw = host.api.register_options(Config.OPTION_SPECS) or {}
    elseif type(opts) == "table" then
      base_raw = opts
    end

    local cfg, err = Config.normalize(base_raw)
    if err then
      error(err, 0)
    end

    entry = { cfg = cfg }
    host_states[host] = entry
    register_tools(host, function()
      return entry.cfg
    end)
    return entry.cfg
  end

  -- Already registered on this host: merge explicit override options cleanly.
  if type(opts) == "table" then
    local combined = {}
    for k, v in pairs(entry.cfg) do
      combined[k] = v
    end
    for k, v in pairs(opts) do
      combined[k] = v
    end
    local cfg, err = Config.normalize(combined)
    if err then
      error(err, 0)
    end
    entry.cfg = cfg
  end

  return entry.cfg
end

--- Return the active normalized configuration for `host` (mostly for diagnostics/tests).
function M.get_config(host)
  host = host or maki
  local entry = host_states[host]
  return entry and entry.cfg or nil
end

return M
