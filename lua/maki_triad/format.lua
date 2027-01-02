-- Formats structured tool outputs, command traces, stage handoffs, and
-- ACP elicitation / chat-pause directives for the outer session agent.

local Trace = require("maki_triad.trace")

local M = {}

--- Detect whether Maki's native `question` tool (ACP form elicitation or TUI form)
--- is callable in the current session context.
function M.question_tool_available(host, ctx)
  if not host.agent or not host.agent.callable_tools then
    return false
  end
  local tools, err = host.agent.callable_tools(ctx)
  if not tools or err then
    return false
  end
  for _, entry in ipairs(tools) do
    if entry.name == "question" then
      return true
    end
  end
  return false
end

--- Resolve whether this checkpoint should instruct the outer agent to use the
--- native `question` elicitation tool or pause cleanly in normal chat.
function M.should_use_question(host, ctx, interaction_mode)
  if interaction_mode == "chat" then
    return false
  end
  if interaction_mode == "question" then
    return true
  end
  -- "auto"
  return M.question_tool_available(host, ctx)
end

local function format_duration(ms)
  ms = ms or 0
  if ms < 1000 then
    return tostring(ms) .. "ms"
  end
  return string.format("%.1fs", ms / 1000)
end

local function format_tokens(n)
  n = n or 0
  if n >= 1000000 then
    return string.format("%.2fM", n / 1000000)
  elseif n >= 1000 then
    return string.format("%.1fk", n / 1000)
  end
  return tostring(n)
end

local function is_duo(state)
  return state and state.mode == "duo"
end

local function format_step_stats_line(entry)
  if not entry then
    return nil
  end
  local parts = {
    string.format("%d turn%s", entry.turns or 0, (entry.turns == 1) and "" or "s"),
    string.format("%d tool call%s", entry.tool_calls or 0, (entry.tool_calls == 1) and "" or "s"),
  }
  if (entry.failed_tool_calls or 0) > 0 then
    table.insert(parts, string.format("%d failed", entry.failed_tool_calls))
  end
  if (entry.retries or 0) > 0 then
    table.insert(parts, string.format("%d retr%s", entry.retries, entry.retries == 1 and "y" or "ies"))
  end
  table.insert(
    parts,
    string.format("%s in / %s out", format_tokens(entry.input_tokens), format_tokens(entry.output_tokens))
  )
  table.insert(parts, format_duration(entry.duration_ms))
  return table.concat(parts, " | ")
end

local function latest_history_entry(state)
  if not state or type(state.history) ~= "table" or #state.history == 0 then
    return nil
  end
  return state.history[#state.history]
end

local function format_latest_activity(state)
  local entry = latest_history_entry(state)
  if not entry then
    return "_No stage activity recorded._"
  end
  local lines = {
    string.format("- **Stats:** %s", format_step_stats_line(entry)),
  }
  if type(state.images) == "table" and #state.images > 0 then
    local vision_note
    if entry.supports_vision == true then
      vision_note = "viewable by this model via `view_image`"
    elseif entry.supports_vision == false then
      vision_note = "this model has no vision in Maki — relied on text description"
    else
      vision_note = "forwarded to subagent"
    end
    table.insert(
      lines,
      string.format(
        "- **Attached Images:** %d (%s)",
        #state.images,
        vision_note
      )
    )
  end
  table.insert(lines, Trace.render_markdown(entry.calls, { max_entries = 100, expected_count = entry.tool_calls }))
  return table.concat(lines, "\n")
end

function M.format_usage_table(state)
  local rows = {
    "| Role | Model | Runs | Turns | Tools | Input | Output | Time |",
    "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |",
  }
  local order
  if is_duo(state) then
    order = {
      { key = "implementer", label = "Model 1 (Researcher + Implementer)" },
      { key = "reviewer", label = "Model 2 (Reviewer)" },
    }
  else
    order = {
      { key = "architect", label = "Model 1 (Architect)" },
      { key = "implementer", label = "Model 2 (Implementer)" },
      { key = "reviewer", label = "Model 3 (Peer Reviewer)" },
    }
  end
  for _, item in ipairs(order) do
    local t = (state.totals and state.totals[item.key]) or {}
    table.insert(
      rows,
      string.format(
        "| %s | `%s` | %d | %d | %d | %s | %s | %s |",
        item.label,
        state.models[item.key] or "-",
        t.runs or 0,
        t.turns or 0,
        t.tool_calls or 0,
        format_tokens(t.input_tokens),
        format_tokens(t.output_tokens),
        format_duration(t.duration_ms)
      )
    )
  end
  return table.concat(rows, "\n")
end

local function format_changed_files_summary(changes)
  if not changes or not changes.is_git then
    return "_Workspace is not a Git repository._"
  end
  local lines = {}
  if changes.changed_files and #changes.changed_files > 0 then
    table.insert(lines, "- **Modified:** `" .. table.concat(changes.changed_files, "`, `") .. "`")
  end
  if changes.new_files and #changes.new_files > 0 then
    table.insert(lines, "- **New files:** `" .. table.concat(changes.new_files, "`, `") .. "`")
  end
  if #lines == 0 then
    return "_No uncommitted workspace changes detected._"
  end
  return table.concat(lines, "\n")
end

--- Render instructions telling the outer agent to post a brief progress update
--- in chat and immediately call the next stage tool (no user pause).
local function render_handoff_directive(opts)
  -- opts: { stage_label, next_label, next_model, next_call }
  local lines = {
    "---",
    "## Action Required From Orchestrator (Auto-Advance — Do NOT Pause)",
    "1. Post a concise progress update to the user in chat summarizing what **"
      .. opts.stage_label
      .. "** just completed (model, elapsed time, number of commands/tools run, notable commands or files touched) and announcing that you are now starting **"
      .. opts.next_label
      .. "** on `"
      .. tostring(opts.next_model)
      .. "`.",
    "2. **Immediately** call `" .. opts.next_call .. "` in the same turn. Do NOT wait for user input and do NOT edit repository files yourself.",
  }
  return table.concat(lines, "\n")
end

--- Render instructions telling the outer agent how to present a gate to the user
--- (using ACP elicitation `question` when available, or normal chat pause otherwise).
local function render_gate_directive(opts)
  -- opts: { use_question, header, prompt, options, notes_prompt, mapping_lines, present_label }
  local lines = {
    "---",
    "## Action Required From Orchestrator (Do NOT Skip)",
    "1. First, present **" .. opts.present_label .. "** above to the user clearly and verbatim (do not omit blocking issues or file references), along with a brief note of the commands/tools executed, so they can read it before deciding.",
  }

  if opts.use_question then
    table.insert(
      lines,
      "2. Immediately after presenting it, call the native **`question`** tool (ACP elicitation / TUI form) with these 2 questions:"
    )
    table.insert(lines, "   - **Question 1** (`header`: `" .. opts.header .. "`, `multiSelect`: `false`):")
    table.insert(lines, "     - `question`: `" .. opts.prompt .. "`")
    table.insert(lines, "     - `options`:")
    for _, opt in ipairs(opts.options) do
      table.insert(
        lines,
        string.format('       - `{ "label": %q, "description": %q }`', opt.label, opt.description)
      )
    end
    table.insert(lines, "   - **Question 2** (`header`: `Notes`, no `options` — optional free-text field):")
    table.insert(lines, "     - `question`: `" .. opts.notes_prompt .. "`")
    table.insert(
      lines,
      "3. If the user dismisses the form (`(question dismissed by user)`), do NOT advance the workflow—tell them they can inspect the diff and reply in chat whenever ready, then end your turn."
    )
    table.insert(
      lines,
      "4. Once the user submits their choice, call `triad_step` using the exact mapping below (verbatim reviews are stored in plugin state—you do NOT need to copy the review text into `user_feedback`):"
    )
  else
    table.insert(
      lines,
      "2. List the numbered options below clearly so the user can reply with a choice number, short decision, or their own review/message, then **END YOUR TURN** and wait for their reply. Do NOT call any further tools until the user responds."
    )
    for i, opt in ipairs(opts.options) do
      table.insert(lines, string.format("   %d. **%s** — %s", i, opt.label, opt.description))
    end
    table.insert(
      lines,
      "3. When the user replies, call `triad_step` using the exact mapping below (verbatim reviews are already stored in plugin state—only pass the user's own text in `user_feedback`):"
    )
  end

  for _, m in ipairs(opts.mapping_lines) do
    table.insert(lines, "   - " .. m)
  end

  return table.concat(lines, "\n")
end

--- Stage 1 auto-handoff (when pause_after_plan is false): Research & Plan -> Implement.
function M.plan_handoff(state)
  local duo = is_duo(state)
  local stage_label = duo and "Stage 1/3 (Research & Plan — Model 1)" or "Stage 1/3 (Research & Plan — Architect)"
  local next_label = duo and "Stage 2/3 (Implementation — Model 1)" or "Stage 2/3 (Implementation — Model 2)"
  local sections = {
    string.format("# %s Stage 1/3 Complete — Research & Plan (Rev %d)", duo and "Triad (2-Model Duo)" or "Triad", state.plan_revision),
    duo
        and string.format("- **Researcher (Model 1):** `%s` (checkpoint saved)", state.models.implementer)
      or string.format("- **Architect (Model 1):** `%s` (checkpoint saved)", state.models.architect),
    string.format("- **Next Stage:** %s on `%s`", next_label, state.models.implementer),
    state.artifacts.plan and ("- **Saved plan:** `" .. state.artifacts.plan .. "`") or nil,
    "",
    "## Stage 1 Command & Tool Activity",
    format_latest_activity(state),
    "",
    "## Research & Implementation Outline (Model 1)",
    state.plan or "",
    "",
    render_handoff_directive({
      stage_label = stage_label,
      next_label = next_label,
      next_model = state.models.implementer,
      next_call = 'triad_step({ action = "implement" })',
    }),
  }

  local out = {}
  for _, s in ipairs(sections) do
    if s ~= nil then
      table.insert(out, s)
    end
  end
  return table.concat(out, "\n")
end

--- Stage 2 auto-handoff (when auto_initial_review is true): Implement -> Peer Review.
function M.implement_handoff(state, changes)
  local duo = is_duo(state)
  local stage_label = duo and "Stage 2/3 (Implementation — Model 1)" or "Stage 2/3 (Implementation — Model 2)"
  local next_label = duo and "Stage 3/3 (Review — Model 2)" or "Stage 3/3 (Peer Review — Model 3)"
  local sections = {
    string.format("# %s Stage 2/3 Complete — Implementation (Round %d)", duo and "Triad (2-Model Duo)" or "Triad", state.implementation_round),
    duo
        and string.format("- **Implementer (Model 1):** `%s` (checkpoint saved)", state.models.implementer)
      or string.format("- **Implementer (Model 2):** `%s` (checkpoint saved)", state.models.implementer),
    string.format("- **Next Stage:** %s on `%s`", next_label, state.models.reviewer),
    "",
    "## Workspace Changes",
    format_changed_files_summary(changes),
    "",
    "## Stage 2 Command & Tool Activity",
    format_latest_activity(state),
    "",
    "## Implementer Summary",
    state.latest_implementation or "_No summary recorded._",
    "",
    render_handoff_directive({
      stage_label = stage_label,
      next_label = next_label,
      next_model = state.models.reviewer,
      next_call = 'triad_step({ action = "peer_review" })',
    }),
  }
  return table.concat(sections, "\n")
end

--- Refinement auto-handoff: Implementer Refinement -> Senior Review or Peer Review.
function M.refine_handoff(state, changes, next_action)
  local duo = is_duo(state)
  local is_senior = next_action == "senior_review"
  local impl_label = duo and "Model 1 (Implementer)" or "Model 2 (Implementer)"
  local next_label = is_senior and "Senior Review (Model 1)"
    or (duo and "Re-Review (Model 2)" or "Peer Re-Review (Model 3)")
  local next_model = is_senior and state.models.architect or state.models.reviewer
  local sections = {
    string.format(
      "# %s Refinement Complete (Implementation Round %d)",
      duo and "Triad (2-Model Duo)" or "Triad",
      state.implementation_round
    ),
    string.format("- **%s:** `%s` (checkpoint updated)", impl_label, state.models.implementer),
    string.format("- **Next Stage:** %s on `%s`", next_label, next_model),
    "",
    "## Workspace Changes",
    format_changed_files_summary(changes),
    "",
    "## Refinement Command & Tool Activity",
    format_latest_activity(state),
    "",
    "## Refinement Summary",
    state.latest_implementation or "_No summary recorded._",
    "",
    render_handoff_directive({
      stage_label = "Refinement (" .. impl_label .. ")",
      next_label = next_label,
      next_model = next_model,
      next_call = string.format('triad_step({ action = %q })', next_action),
    }),
  }
  return table.concat(sections, "\n")
end

--- Gate 0 (optional): Pause right after Stage 1 Research & Plan.
function M.plan_gate(state, use_question)
  local duo = is_duo(state)
  local sections = {
    string.format("# %s Stage 1 Complete — Research & Plan (Rev %d)", duo and "Triad (2-Model Duo)" or "Triad", state.plan_revision),
    duo
        and string.format("- **Researcher + Implementer (Model 1):** `%s`", state.models.implementer)
      or string.format("- **Architect (Model 1):** `%s`", state.models.architect),
    duo
        and string.format("- **Next:** Model 1 implements → Reviewer (Model 2) `%s`", state.models.reviewer)
      or string.format("- **Next:** Implementer `%s` → Peer Reviewer `%s`", state.models.implementer, state.models.reviewer),
    state.artifacts.plan and ("- **Saved plan:** `" .. state.artifacts.plan .. "`") or nil,
    "",
    "## Stage 1 Command & Tool Activity",
    format_latest_activity(state),
    "",
    "## Research & Implementation Outline (Model 1)",
    state.plan or "",
    "",
    "## Usage So Far",
    M.format_usage_table(state),
    "",
    render_gate_directive({
      use_question = use_question,
      present_label = "Model 1's Research & Implementation Outline",
      header = "Plan",
      prompt = "How would you like to proceed with Model 1's implementation plan?",
      notes_prompt = duo
          and "Optional: extra notes for Model 1 (implementation) or revision feedback for the plan."
        or "Optional: extra notes for Model 2 (implementer) or revision feedback for Model 1 (architect).",
      options = {
        {
          label = "Approve & start implementation (Recommended)",
          description = duo
              and "Have Model 1 implement this plan (resuming its research checkpoint), then run Model 2 review."
            or "Send this plan verbatim to Model 2 to implement, then run Model 3 peer review.",
        },
        {
          label = "Revise plan with Model 1",
          description = "Send your notes back to Model 1 to update the research/plan before editing code.",
        },
        {
          label = "Cancel workflow",
          description = "Stop without modifying any files.",
        },
      },
      mapping_lines = {
        'Approve (no notes): `triad_step({ action = "approve_plan" })`',
        'Approve with extra notes: `triad_step({ action = "approve_plan", user_feedback = "<notes>" })`',
        'Revise plan: `triad_step({ action = "revise_plan", user_feedback = "<notes>" })`',
        'Cancel: `triad_step({ action = "cancel" })`',
      },
    }),
  }

  local out = {}
  for _, s in ipairs(sections) do
    if s ~= nil then
      table.insert(out, s)
    end
  end
  return table.concat(out, "\n")
end

--- Gate 1: After Peer Review (3-model) or Reviewer pass (2-model duo).
function M.peer_review_gate(state, changes, use_question)
  if is_duo(state) then
    local has_review = (state.peer_review_round or 0) > 0
    local options = {}
    local mapping_lines = {}
    if has_review then
      options = {
        {
          label = "Send review as-is to Model 1 (Recommended)",
          description = "Forward Model 2's verbatim review to Model 1 to refine the implementation.",
        },
        {
          label = "Send review + my notes to Model 1",
          description = "Send Model 2's verbatim review plus your notes/overrides to Model 1.",
        },
        {
          label = "Send only my own review to Model 1",
          description = "Discard Model 2's review and send only your feedback to Model 1.",
        },
        {
          label = "Refine & re-review with Model 2",
          description = "Send feedback to Model 1, then have Model 2 review the updated diff again.",
        },
        {
          label = "Accept as done / Stop (skip refinement)",
          description = "Finish the workflow now without further model calls.",
        },
      }
      mapping_lines = {
        'Send review as-is to Model 1: `triad_step({ action = "refine_final", feedback_mode = "review_only" })`',
        'Send review + user notes to Model 1: `triad_step({ action = "refine_final", feedback_mode = "review_plus_user", user_feedback = "<user notes>" })`',
        'Send only user review to Model 1: `triad_step({ action = "refine_final", feedback_mode = "user_only", user_feedback = "<user review>" })`',
        'Refine & re-review with Model 2: `triad_step({ action = "refine_and_peer_review", feedback_mode = "review_only" | "review_plus_user" | "user_only", user_feedback = "<optional>" })`',
        'Accept & finish: `triad_step({ action = "complete" })`',
      }
    else
      options = {
        {
          label = "Run Model 2 review now (Recommended)",
          description = "Send the workspace diff to Model 2 for an independent code review.",
        },
        {
          label = "Send my own feedback to Model 1",
          description = "Send your custom instructions directly to Model 1 for refinement.",
        },
        {
          label = "Accept as done / Stop",
          description = "Finish the workflow now without further model calls.",
        },
      }
      mapping_lines = {
        'Run Model 2 review: `triad_step({ action = "peer_review" })`',
        'Send user feedback to Model 1: `triad_step({ action = "refine_final", feedback_mode = "user_only", user_feedback = "<user feedback>" })`',
        'Accept & finish: `triad_step({ action = "complete" })`',
      }
    end

    local sections = {
      has_review
          and string.format("# Triad (2-Model Duo) — Review Complete (Round %d)", state.peer_review_round)
        or string.format("# Triad (2-Model Duo) — Implementation Complete (Round %d)", state.implementation_round),
      string.format("- **Researcher + Implementer (Model 1):** `%s` (round %d, checkpoint saved)", state.models.implementer, state.implementation_round),
      string.format("- **Reviewer (Model 2):** `%s`", state.models.reviewer),
      "",
      "## Workspace Changes",
      format_changed_files_summary(changes),
      "",
      has_review and "## Reviewer Command & Tool Activity" or "## Implementer Command & Tool Activity",
      format_latest_activity(state),
      "",
      "## Implementer Summary (Model 1)",
      state.latest_implementation or "_No summary recorded._",
      "",
      has_review and "## Review (Model 2 — Verbatim)" or nil,
      has_review and (state.latest_peer_review or "_No review recorded._") or nil,
      has_review and "" or nil,
      "## Usage So Far",
      M.format_usage_table(state),
      "",
      render_gate_directive({
        use_question = use_question,
        present_label = has_review and "Model 2's Review" or "Model 1's Implementation Summary",
        header = "Review",
        prompt = has_review
            and "How should Model 1 (implementer) handle Model 2's review?"
          or "How would you like to proceed with Model 1's implementation?",
        notes_prompt = "Optional: your own review, notes, or overrides for Model 1 (required if choosing 'my own review' or '+ my notes').",
        options = options,
        mapping_lines = mapping_lines,
      }),
    }

    local out = {}
    for _, s in ipairs(sections) do
      if s ~= nil then
        table.insert(out, s)
      end
    end
    return table.concat(out, "\n")
  end

  local has_peer = (state.peer_review_round or 0) > 0
  local sections = {
    string.format(
      "# Triad Checkpoint 1 — Peer Review Complete (Round %d)",
      state.peer_review_round
    ),
    string.format("- **Architect (Model 1):** `%s` (checkpoint saved for senior review)", state.models.architect),
    string.format("- **Implementer (Model 2):** `%s` (round %d, checkpoint saved)", state.models.implementer, state.implementation_round),
    string.format("- **Peer Reviewer (Model 3):** `%s`", state.models.reviewer),
    "",
    "## Workspace Changes",
    format_changed_files_summary(changes),
    "",
    has_peer and "## Stage 3 Command & Tool Activity" or "## Stage 2 Command & Tool Activity",
    format_latest_activity(state),
    "",
    "## Implementer Summary (Model 2)",
    state.latest_implementation or "_No summary recorded._",
    "",
    "## Initial Peer Review (Model 3 — Verbatim)",
    state.latest_peer_review or "_No peer review recorded._",
    "",
    "## Usage So Far",
    M.format_usage_table(state),
    "",
    render_gate_directive({
      use_question = use_question,
      present_label = "Model 3's Initial Peer Review",
      header = "Peer Review",
      prompt = "How should Model 2 (implementer) handle Model 3's initial review?",
      notes_prompt = "Optional: your own review, notes, or overrides for Model 2 (required if choosing 'my own review' or '+ my notes').",
      options = {
        {
          label = "Send review as-is -> Senior review (Recommended)",
          description = "Forward Model 3's verbatim review to Model 2 to refine, then send the semi-final result to Model 1.",
        },
        {
          label = "Send review + my notes -> Senior review",
          description = "Send Model 3's verbatim review plus your notes to Model 2, then run Model 1's senior review.",
        },
        {
          label = "Send only my own review -> Senior review",
          description = "Discard Model 3's review and send only your feedback to Model 2, then run Model 1's senior review.",
        },
        {
          label = "Refine & re-review with Model 3 first",
          description = "Send feedback to Model 2 and run another cheap Model 3 peer review before calling Model 1.",
        },
        {
          label = "Skip refinement -> Go straight to Model 1 review",
          description = "Keep Model 2's current implementation as-is and send it directly to Model 1 for senior review.",
        },
        {
          label = "Accept as done / Stop",
          description = "Finish the workflow now without further model calls.",
        },
      },
      mapping_lines = {
        'Send review as-is -> Senior review: `triad_step({ action = "refine_and_senior_review", feedback_mode = "review_only" })`',
        'Send review + user notes -> Senior review: `triad_step({ action = "refine_and_senior_review", feedback_mode = "review_plus_user", user_feedback = "<user notes>" })`',
        'Send only user review -> Senior review: `triad_step({ action = "refine_and_senior_review", feedback_mode = "user_only", user_feedback = "<user review>" })`',
        'Refine & re-review with Model 3: `triad_step({ action = "refine_and_peer_review", feedback_mode = "review_only" | "review_plus_user" | "user_only", user_feedback = "<optional>" })`',
        'Skip refinement -> Model 1 senior review: `triad_step({ action = "senior_review" })`',
        'Accept & finish: `triad_step({ action = "complete" })`',
      },
    }),
  }

  return table.concat(sections, "\n")
end

--- Gate 2: After Model 1 Senior Review (user decides whether to send to Model 2 or finish).
function M.senior_review_gate(state, changes, use_question)
  local sections = {
    string.format(
      "# Triad Checkpoint 2 — Senior Review Complete (Round %d)",
      state.senior_review_round
    ),
    string.format("- **Senior Reviewer (Model 1):** `%s` (resumed from research checkpoint)", state.models.architect),
    string.format("- **Implementer (Model 2):** `%s` (round %d, checkpoint saved)", state.models.implementer, state.implementation_round),
    "",
    "## Workspace Changes",
    format_changed_files_summary(changes),
    "",
    "## Senior Review Command & Tool Activity",
    format_latest_activity(state),
    "",
    "## Senior Review (Model 1 — Verbatim)",
    state.latest_senior_review or "_No senior review recorded._",
    "",
    "## Usage So Far",
    M.format_usage_table(state),
    "",
    render_gate_directive({
      use_question = use_question,
      present_label = "Model 1's Senior Review",
      header = "Senior Review",
      prompt = "How should we proceed after Model 1's senior review?",
      notes_prompt = "Optional: your own message/instructions for Model 2 based on Model 1's review.",
      options = {
        {
          label = "Send senior review as-is to Model 2 (Recommended)",
          description = "Forward Model 1's verbatim review to Model 2 for final fixes.",
        },
        {
          label = "Send senior review + my notes to Model 2",
          description = "Forward Model 1's verbatim review along with your notes/overrides to Model 2.",
        },
        {
          label = "Send only my own message to Model 2",
          description = "Send only your custom instructions (based on the review) to Model 2.",
        },
        {
          label = "Refine & re-review with Model 1",
          description = "Send feedback to Model 2, then have Model 1 verify the updated diff again.",
        },
        {
          label = "Accept implementation as done (skip Model 2)",
          description = "Do not send to Model 2; complete the workflow right now.",
        },
      },
      mapping_lines = {
        'Send senior review as-is: `triad_step({ action = "refine_final", feedback_mode = "review_only" })`',
        'Send senior review + notes: `triad_step({ action = "refine_final", feedback_mode = "review_plus_user", user_feedback = "<user notes>" })`',
        'Send only user message: `triad_step({ action = "refine_final", feedback_mode = "user_only", user_feedback = "<user message>" })`',
        'Refine & re-review with Model 1: `triad_step({ action = "refine_and_re_senior_review", feedback_mode = "review_only" | "review_plus_user" | "user_only", user_feedback = "<optional>" })`',
        'Accept as done (do not send to Model 2): `triad_step({ action = "complete" })`',
      },
    }),
  }

  return table.concat(sections, "\n")
end

--- Post-final refinement summary (user can accept or trigger another loop).
function M.final_confirm(state, changes, use_question)
  local duo = is_duo(state)
  local impl_label = duo and "Model 1" or "Model 2"
  local options, mapping_lines
  if duo then
    options = {
      {
        label = "Accept & finish (Recommended)",
        description = "Mark the workflow complete.",
      },
      {
        label = "Re-review with Model 2 (Reviewer)",
        description = "Have Model 2 verify the updated diff before finishing.",
      },
      {
        label = "Send another message to Model 1",
        description = "Pass your notes below directly to Model 1 for another tweak.",
      },
    }
    mapping_lines = {
      'Accept & finish: `triad_step({ action = "complete" })`',
      'Re-review with Model 2: `triad_step({ action = "peer_review" })`',
      'Send another message to Model 1: `triad_step({ action = "refine_final", feedback_mode = "user_only", user_feedback = "<notes>" })`',
    }
  else
    options = {
      {
        label = "Accept & finish (Recommended)",
        description = "Mark the Triad workflow complete.",
      },
      {
        label = "Re-review with Model 1 (Senior)",
        description = "Have Model 1 verify the final diff before finishing.",
      },
      {
        label = "Re-review with Model 3 (Peer)",
        description = "Run a quick Model 3 peer review on the final diff.",
      },
      {
        label = "Send another message to Model 2",
        description = "Pass your notes below directly to Model 2 for another tweak.",
      },
    }
    mapping_lines = {
      'Accept & finish: `triad_step({ action = "complete" })`',
      'Re-review with Model 1: `triad_step({ action = "senior_review" })`',
      'Re-review with Model 3: `triad_step({ action = "peer_review" })`',
      'Send another message to Model 2: `triad_step({ action = "refine_final", feedback_mode = "user_only", user_feedback = "<notes>" })`',
    }
  end

  local sections = {
    string.format(
      "# %s Final Refinement Complete (Implementation Round %d)",
      duo and "Triad (2-Model Duo)" or "Triad",
      state.implementation_round
    ),
    string.format("- **%s:** `%s`", duo and "Researcher + Implementer (Model 1)" or "Implementer (Model 2)", state.models.implementer),
    "",
    "## Workspace Changes",
    format_changed_files_summary(changes),
    "",
    "## Final Refinement Command & Tool Activity",
    format_latest_activity(state),
    "",
    string.format("## Final Implementer Summary (%s)", impl_label),
    state.latest_implementation or "_No summary recorded._",
    "",
    "## Total Usage",
    M.format_usage_table(state),
    "",
    render_gate_directive({
      use_question = use_question,
      present_label = impl_label .. "'s Final Refinement Summary",
      header = "Finalize",
      prompt = impl_label .. " applied the changes. Wrap up or run another pass?",
      notes_prompt = "Optional: further instructions for " .. impl_label .. " if you want one more refinement pass.",
      options = options,
      mapping_lines = mapping_lines,
    }),
  }

  return table.concat(sections, "\n")
end

--- Workflow completed cleanly.
function M.completed(state, changes)
  local duo = is_duo(state)
  local sections = {
    "# Triad Workflow Complete",
    string.format("- **Mode:** `%s` (%s)", state.mode or "triad", duo and "2-model" or "3-model"),
    string.format("- **Run ID:** `%s`", state.run_id),
    string.format("- **Task:** %s", state.task),
    "",
    "## Final Workspace Changes",
    format_changed_files_summary(changes),
    "",
    "## Total Usage Across Providers",
    M.format_usage_table(state),
    "",
    "Present a brief closing summary of the completed work and final diff to the user.",
  }
  return table.concat(sections, "\n")
end

--- Full chronological command & tool activity log across every completed stage.
function M.activity_log(state)
  local lines = {
    "# Triad Command & Tool Activity Log",
    string.format("- **Run ID:** `%s`", state.run_id or "unknown"),
    string.format("- **Stage:** `%s`", state.stage or "unknown"),
    "",
  }
  if type(state.history) ~= "table" or #state.history == 0 then
    table.insert(lines, "_No stages have completed yet._")
    return table.concat(lines, "\n")
  end
  for i, entry in ipairs(state.history) do
    table.insert(
      lines,
      string.format("## %d. `%s` (%s — `%s`)", i, tostring(entry.step), tostring(entry.role), tostring(entry.model))
    )
    table.insert(lines, "- **Stats:** " .. format_step_stats_line(entry))
    table.insert(lines, Trace.render_markdown(entry.calls, { max_entries = false, expected_count = entry.tool_calls }))
    table.insert(lines, "")
  end
  return table.concat(lines, "\n")
end

--- Workflow status summary.
function M.status(state)
  local duo = is_duo(state)
  local lines = {
    "# Triad Workflow Status",
    string.format("- **Mode:** `%s` (%s)", state.mode or "triad", duo and "2-model" or "3-model"),
    string.format("- **Run ID:** `%s`", state.run_id),
    string.format("- **Stage:** `%s`", state.stage or "unknown"),
    string.format("- **Task:** %s", state.task),
  }
  if duo then
    table.insert(
      lines,
      string.format(
        "- **Model 1 (Researcher + Implementer):** `%s` (round %d, checkpoint: %s)",
        state.models.implementer,
        state.implementation_round or 0,
        tostring(state.has_implementer_checkpoint)
      )
    )
    table.insert(
      lines,
      string.format("- **Model 2 (Reviewer):** `%s` (round %d)", state.models.reviewer, state.peer_review_round or 0)
    )
  else
    table.insert(
      lines,
      string.format(
        "- **Model 1 (Architect):** `%s` (checkpoint: %s)",
        state.models.architect,
        tostring(state.has_architect_checkpoint)
      )
    )
    table.insert(
      lines,
      string.format(
        "- **Model 2 (Implementer):** `%s` (round %d, checkpoint: %s)",
        state.models.implementer,
        state.implementation_round or 0,
        tostring(state.has_implementer_checkpoint)
      )
    )
    table.insert(
      lines,
      string.format("- **Model 3 (Peer Reviewer):** `%s` (round %d)", state.models.reviewer, state.peer_review_round or 0)
    )
    table.insert(lines, string.format("- **Senior Review Rounds:** %d", state.senior_review_round or 0))
  end

  if state.last_error then
    table.insert(lines, string.format("- **Last Failed Step:** `%s` — %s", tostring(state.failed_step), state.last_error))
    table.insert(lines, '- **Recovery:** Call `triad_step({ action = "retry" })` to resume from the failed stage without redoing earlier stages.')
  end

  if type(state.history) == "table" and #state.history > 0 then
    table.insert(lines, "\n## Completed Stages")
    for i, entry in ipairs(state.history) do
      table.insert(
        lines,
        string.format(
          "%d. `%s` (`%s`) — %s",
          i,
          tostring(entry.step),
          tostring(entry.model),
          format_step_stats_line(entry)
        )
      )
    end
    table.insert(lines, '- Run `triad_status({ artifact = "activity" })` for the full per-command trace.')
  end

  if type(state.images) == "table" and #state.images > 0 then
    table.insert(lines, "\n## Attached Images")
    for i, img in ipairs(state.images) do
      local meta = {}
      if img.origin == "session" then
        table.insert(meta, "pasted in chat")
      else
        table.insert(meta, "attached file")
      end
      if img.width and img.height then
        table.insert(meta, string.format("%dx%d", img.width, img.height))
      end
      table.insert(lines, string.format("%d. `%s` (%s)", i, tostring(img.path), table.concat(meta, ", ")))
    end
  end

  if state.artifacts and next(state.artifacts) ~= nil then
    table.insert(lines, "\n## Saved Artifacts")
    local keys = {}
    for k in pairs(state.artifacts) do
      table.insert(keys, k)
    end
    table.sort(keys)
    for _, k in ipairs(keys) do
      table.insert(lines, string.format("- **%s:** `%s`", k, state.artifacts[k]))
    end
  end

  table.insert(lines, "\n## Usage Summary")
  table.insert(lines, M.format_usage_table(state))
  return table.concat(lines, "\n")
end

return M
