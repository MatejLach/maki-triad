-- Deterministic 3-model workflow engine for maki-triad.
-- Orchestrates Model 1 (Architect), Model 2 (Implementer), and Model 3 (Peer Reviewer)
-- across independent providers with persisted checkpoints, verbatim review handoffs,
-- repeatable refinement loops, and crash/cancel retry recovery.

local Config = require("maki_triad.config")
local Format = require("maki_triad.format")
local Git = require("maki_triad.git")
local Images = require("maki_triad.images")
local Prompts = require("maki_triad.prompts")
local Runner = require("maki_triad.runner")
local State = require("maki_triad.state")

local M = {}

local STAGES = State.STAGES

local VALID_FEEDBACK_MODES = {
  review_only = true,
  review_plus_user = true,
  user_only = true,
}

local function trim(s)
  if type(s) ~= "string" then
    return nil
  end
  local out = s:match("^%s*(.-)%s*$")
  return out ~= "" and out or nil
end

local function error_result(msg)
  return { llm_output = "error: " .. msg, is_error = true }
end

local function markdown_result(text, annotation)
  return {
    llm_output = text,
    format = "markdown",
    annotation = annotation,
  }
end

local function fail_step(host, paths, state, failed_step, err_msg)
  state.stage = STAGES.FAILED
  state.failed_step = failed_step
  state.last_error = err_msg
  local _, save_err = State.save(host, paths, state)
  if save_err and host.log and host.log.warn then
    host.log.warn("maki-triad: " .. save_err)
  end
  return error_result(
    string.format(
      'Stage "%s" failed: %s\n\nAll completed stages and checkpoints are preserved. '
        .. 'Call `triad_step({ action = "retry" })` to resume from "%s" without redoing earlier stages.',
      failed_step,
      err_msg,
      failed_step
    )
  )
end

local function resolve_feedback(input, saved_review, reviewer_label)
  local user_text = trim(input and input.user_feedback)
  local mode = trim(input and input.feedback_mode)

  if mode and not VALID_FEEDBACK_MODES[mode] then
    return nil, nil, 'invalid feedback_mode "' .. mode .. '" (expected "review_only", "review_plus_user", or "user_only")'
  end

  if not mode then
    if user_text and saved_review and saved_review ~= "" then
      mode = "review_plus_user"
    elseif user_text then
      mode = "user_only"
    else
      mode = "review_only"
    end
  end

  if mode == "user_only" then
    if not user_text then
      return nil, nil, 'user_feedback is required when feedback_mode is "user_only"'
    end
    return mode, user_text, nil
  end

  if not saved_review or saved_review == "" then
    return nil, nil, "no saved " .. reviewer_label .. " review is available; pass feedback_mode = \"user_only\" with user_feedback"
  end

  if mode == "review_plus_user" and not user_text then
    -- User selected "+ my notes" in a form but left the optional notes field blank.
    mode = "review_only"
  end

  return mode, user_text, nil
end

local function is_duo(state)
  return state and state.mode == "duo"
end

local function build_images_section(state, role, run_ctx)
  local pending, is_update = Images.pending_for_role(state, role, run_ctx.resumed == true)
  return Images.format_prompt_section(pending, {
    supports_vision = run_ctx.supports_vision == true,
    is_update = is_update,
  })
end

local function run_architect_plan(host, ctx, paths, state, extra_context, override_model, override_thinking)
  local duo = is_duo(state)
  local role = duo and "implementer" or "architect"
  local model_spec = override_model or (duo and state.models.implementer or state.models.architect)
  local thinking = override_thinking ~= nil and override_thinking
    or (duo and state.thinking.implementer or state.thinking.architect)
  local checkpoint_path = duo and paths.implementer_checkpoint or paths.architect_checkpoint

  local res, err = Runner.run_subagent(host, ctx, {
    role = role,
    display_name = (duo and "duo:researcher (" or "triad:architect (") .. model_spec .. ")",
    model_spec = model_spec,
    thinking = thinking,
    audience = "research_sub",
    prompt_id = "research",
    mcp = duo and state.options.include_mcp_implementer or state.options.include_mcp_architect,
    extra_system = duo and Prompts.DUO_RESEARCHER_SYSTEM_ADDENDUM or Prompts.ARCHITECT_SYSTEM_ADDENDUM,
    build_message = function(run_ctx)
      return Prompts.research_plan(state.task, extra_context, duo, build_images_section(state, role, run_ctx))
    end,
    checkpoint_path = checkpoint_path,
    load_checkpoint = false,
    save_checkpoint = true,
  })
  if err then
    return nil, err
  end

  Images.mark_seen(state, role, res.supports_vision)
  if duo then
    state.models.implementer = model_spec
    state.has_implementer_checkpoint = res.checkpoint_saved == true
  else
    state.models.architect = model_spec
    state.has_architect_checkpoint = res.checkpoint_saved == true
  end
  state.plan = res.text
  state.plan_revision = (state.plan_revision or 0) + 1
  state.failed_step = nil
  state.last_error = nil
  State.record_step(state, role, "research_plan", model_spec, res.metrics, res.trace)
  State.write_artifact(host, paths, state, "plan", string.format("01-plan-r%d.md", state.plan_revision), res.text)
  return res, nil
end

local function run_architect_revise_plan(host, ctx, paths, state, user_feedback, override_model, override_thinking)
  local duo = is_duo(state)
  local role = duo and "implementer" or "architect"
  local model_spec = override_model or (duo and state.models.implementer or state.models.architect)
  local thinking = override_thinking ~= nil and override_thinking
    or (duo and state.thinking.implementer or state.thinking.architect)
  local checkpoint_path = duo and paths.implementer_checkpoint or paths.architect_checkpoint
  local has_cp = duo and (state.has_implementer_checkpoint == true) or (state.has_architect_checkpoint == true)

  local res, err = Runner.run_subagent(host, ctx, {
    role = role,
    display_name = (duo and "duo:researcher-revise (" or "triad:architect-revise (") .. model_spec .. ")",
    model_spec = model_spec,
    thinking = thinking,
    audience = "research_sub",
    prompt_id = "research",
    mcp = duo and state.options.include_mcp_implementer or state.options.include_mcp_architect,
    extra_system = duo and Prompts.DUO_RESEARCHER_SYSTEM_ADDENDUM or Prompts.ARCHITECT_SYSTEM_ADDENDUM,
    build_message = function(run_ctx)
      return Prompts.revise_plan(
        state.task,
        state.plan,
        user_feedback,
        run_ctx.resumed == true,
        duo,
        build_images_section(state, role, run_ctx)
      )
    end,
    checkpoint_path = checkpoint_path,
    load_checkpoint = has_cp,
    save_checkpoint = true,
  })
  if err then
    return nil, err
  end

  Images.mark_seen(state, role, res.supports_vision)
  if duo then
    state.models.implementer = model_spec
    state.has_implementer_checkpoint = res.checkpoint_saved == true
  else
    state.models.architect = model_spec
    state.has_architect_checkpoint = res.checkpoint_saved == true
  end
  state.plan = res.text
  state.plan_revision = (state.plan_revision or 0) + 1
  state.failed_step = nil
  state.last_error = nil
  State.record_step(state, role, "revise_plan", model_spec, res.metrics, res.trace)
  State.write_artifact(host, paths, state, "plan", string.format("01-plan-r%d.md", state.plan_revision), res.text)
  return res, nil
end

local function run_implementer_initial(host, ctx, paths, state, user_notes, override_model, override_thinking)
  local duo = is_duo(state)
  local model_spec = override_model or state.models.implementer
  local thinking = override_thinking ~= nil and override_thinking or state.thinking.implementer
  -- In 2-model duo mode, Model 1 seamlessly resumes its own Stage 1 research checkpoint with write tools.
  local can_resume_research = duo and (state.has_implementer_checkpoint == true)

  local res, err = Runner.run_subagent(host, ctx, {
    role = "implementer",
    display_name = (duo and "duo:implementer (" or "triad:implementer (") .. model_spec .. ")",
    model_spec = model_spec,
    thinking = thinking,
    audience = "general_sub",
    prompt_id = "general",
    mcp = state.options.include_mcp_implementer,
    extra_system = duo and Prompts.DUO_IMPLEMENTER_SYSTEM_ADDENDUM or Prompts.IMPLEMENTER_SYSTEM_ADDENDUM,
    build_message = function(run_ctx)
      return Prompts.implement_initial(
        state.task,
        state.plan or "",
        user_notes,
        run_ctx.resumed == true,
        build_images_section(state, "implementer", run_ctx)
      )
    end,
    checkpoint_path = paths.implementer_checkpoint,
    load_checkpoint = can_resume_research,
    save_checkpoint = true,
  })
  if err then
    return nil, err
  end

  Images.mark_seen(state, "implementer", res.supports_vision)
  state.models.implementer = model_spec
  state.implementation_round = (state.implementation_round or 0) + 1
  state.latest_implementation = res.text
  state.has_implementer_checkpoint = res.checkpoint_saved == true
  state.failed_step = nil
  state.last_error = nil
  State.record_step(state, "implementer", "implement_initial", model_spec, res.metrics, res.trace)
  State.write_artifact(
    host,
    paths,
    state,
    "implementation",
    string.format("02-implementation-r%d.md", state.implementation_round),
    res.text
  )
  return res, nil
end

local function run_implementer_refine(host, ctx, paths, state, refine_opts, override_model, override_thinking)
  local duo = is_duo(state)
  local model_spec = override_model or state.models.implementer
  local thinking = override_thinking ~= nil and override_thinking or state.thinking.implementer

  local changes = Git.collect_changes(host, state.baseline, state.options.max_diff_bytes)

  local res, err = Runner.run_subagent(host, ctx, {
    role = "implementer",
    display_name = (duo and "duo:implementer-refine (" or "triad:implementer-refine (") .. model_spec .. ")",
    model_spec = model_spec,
    thinking = thinking,
    audience = "general_sub",
    prompt_id = "general",
    mcp = state.options.include_mcp_implementer,
    extra_system = duo and Prompts.DUO_IMPLEMENTER_SYSTEM_ADDENDUM or Prompts.IMPLEMENTER_SYSTEM_ADDENDUM,
    build_message = function(run_ctx)
      return Prompts.refine_implementation({
        task = state.task,
        plan = state.plan,
        reviewer_label = refine_opts.reviewer_label,
        review_text = refine_opts.review_text,
        feedback_mode = refine_opts.feedback_mode,
        user_feedback = refine_opts.user_feedback,
        resumed = run_ctx.resumed == true,
        changes = changes,
        images_section = build_images_section(state, "implementer", run_ctx),
      })
    end,
    checkpoint_path = paths.implementer_checkpoint,
    load_checkpoint = state.has_implementer_checkpoint == true,
    save_checkpoint = true,
  })
  if err then
    return nil, err
  end

  Images.mark_seen(state, "implementer", res.supports_vision)
  state.models.implementer = model_spec
  state.implementation_round = (state.implementation_round or 0) + 1
  state.latest_implementation = res.text
  state.has_implementer_checkpoint = res.checkpoint_saved == true
  state.failed_step = nil
  state.last_error = nil
  State.record_step(state, "implementer", refine_opts.step_name or "refine", model_spec, res.metrics, res.trace)
  State.write_artifact(
    host,
    paths,
    state,
    "implementation",
    string.format("04-refinement-r%d.md", state.implementation_round),
    res.text
  )
  return res, nil
end

local function run_peer_review(host, ctx, paths, state, override_model, override_thinking)
  local duo = is_duo(state)
  local model_spec = override_model or state.models.reviewer
  local thinking = override_thinking ~= nil and override_thinking or state.thinking.reviewer

  local changes = Git.collect_changes(host, state.baseline, state.options.max_diff_bytes)
  local next_round = (state.peer_review_round or 0) + 1

  local res, err = Runner.run_subagent(host, ctx, {
    role = "reviewer",
    display_name = (duo and "duo:reviewer (" or "triad:peer-reviewer (") .. model_spec .. ")",
    model_spec = model_spec,
    thinking = thinking,
    audience = "research_sub",
    prompt_id = "research",
    mcp = state.options.include_mcp_reviewer,
    extra_system = duo and Prompts.DUO_REVIEWER_SYSTEM_ADDENDUM or Prompts.REVIEWER_SYSTEM_ADDENDUM,
    build_message = function(run_ctx)
      return Prompts.peer_review(
        state.task,
        state.plan,
        state.latest_implementation,
        changes,
        next_round,
        duo,
        build_images_section(state, "reviewer", run_ctx)
      )
    end,
    checkpoint_path = nil,
    transcript_path = paths.reviewer_transcript,
    load_checkpoint = false,
    save_checkpoint = false,
  })
  if err then
    return nil, nil, err
  end

  Images.mark_seen(state, "reviewer", res.supports_vision)
  state.models.reviewer = model_spec
  state.peer_review_round = next_round
  state.latest_peer_review = res.text
  state.failed_step = nil
  state.last_error = nil
  State.record_step(state, "reviewer", "peer_review", model_spec, res.metrics, res.trace)
  State.write_artifact(
    host,
    paths,
    state,
    "peer_review",
    string.format("03-peer-review-r%d.md", state.peer_review_round),
    res.text
  )
  return res, changes, nil
end

local function run_senior_review(host, ctx, paths, state, override_model, override_thinking)
  local model_spec = override_model or state.models.architect
  local thinking = override_thinking ~= nil and override_thinking or state.thinking.architect

  local changes = Git.collect_changes(host, state.baseline, state.options.max_diff_bytes)
  local next_round = (state.senior_review_round or 0) + 1

  local res, err = Runner.run_subagent(host, ctx, {
    role = "architect",
    display_name = "triad:senior-reviewer (" .. model_spec .. ")",
    model_spec = model_spec,
    thinking = thinking,
    audience = "research_sub",
    prompt_id = "research",
    mcp = state.options.include_mcp_architect,
    extra_system = Prompts.ARCHITECT_SYSTEM_ADDENDUM,
    build_message = function(run_ctx)
      return Prompts.senior_review({
        task = state.task,
        plan = state.plan,
        impl_summary = state.latest_implementation,
        peer_review = state.latest_peer_review,
        changes = changes,
        round_num = next_round,
        resumed = run_ctx.resumed == true,
        images_section = build_images_section(state, "architect", run_ctx),
      })
    end,
    checkpoint_path = paths.architect_checkpoint,
    load_checkpoint = state.has_architect_checkpoint == true,
    save_checkpoint = true,
  })
  if err then
    return nil, nil, err
  end

  Images.mark_seen(state, "architect", res.supports_vision)
  state.models.architect = model_spec
  state.senior_review_round = next_round
  state.latest_senior_review = res.text
  state.has_architect_checkpoint = res.checkpoint_saved == true
  state.failed_step = nil
  state.last_error = nil
  State.record_step(state, "architect", "senior_review", model_spec, res.metrics, res.trace)
  State.write_artifact(
    host,
    paths,
    state,
    "senior_review",
    string.format("05-senior-review-r%d.md", state.senior_review_round),
    res.text
  )
  return res, changes, nil
end

local function finish_plan_stage(host, ctx, paths, state)
  if state.options.pause_after_plan then
    state.stage = STAGES.AWAITING_PLAN_APPROVAL
    local _, save_err = State.save(host, paths, state)
    if save_err then
      return error_result(save_err)
    end
    local use_question = Format.should_use_question(host, ctx, state.options.interaction)
    return markdown_result(Format.plan_gate(state, use_question), "plan ready")
  end

  state.stage = STAGES.READY_FOR_IMPLEMENT
  local _, save_err = State.save(host, paths, state)
  if save_err then
    return error_result(save_err)
  end
  return markdown_result(Format.plan_handoff(state), "research complete -> implement")
end

local function finish_initial_implementation(host, ctx, paths, state, user_notes, override_model, override_thinking)
  local _, impl_err = run_implementer_initial(host, ctx, paths, state, user_notes, override_model, override_thinking)
  if impl_err then
    state.pending_user_notes = user_notes
    return fail_step(host, paths, state, "implement_initial", impl_err)
  end
  state.pending_user_notes = nil

  local changes = Git.collect_changes(host, state.baseline, state.options.max_diff_bytes)

  if state.options.auto_initial_review then
    state.stage = STAGES.READY_FOR_PEER_REVIEW
    local _, save_err = State.save(host, paths, state)
    if save_err then
      return error_result(save_err)
    end
    return markdown_result(
      Format.implement_handoff(state, changes),
      "implemented (r" .. tostring(state.implementation_round) .. ") -> review"
    )
  end

  local use_question = Format.should_use_question(host, ctx, state.options.interaction)
  state.stage = STAGES.AWAITING_PEER_DECISION
  local _, save_err = State.save(host, paths, state)
  if save_err then
    return error_result(save_err)
  end
  return markdown_result(
    Format.peer_review_gate(state, changes, use_question),
    "implemented (r" .. tostring(state.implementation_round) .. ")"
  )
end

--- Start a new 3-model (triad) or 2-model (duo) workflow.
function M.start(host, base_cfg, input, ctx)
  input = input or {}
  local task = trim(input.task)
  if not task then
    return error_result("task is required and must be a non-empty description of the feature or bug fix")
  end

  local cfg, cfg_err = Config.resolve_run_config(base_cfg, input)
  if cfg_err then
    return error_result(cfg_err)
  end

  local resolved, val_err = Runner.validate_models(host, ctx, {
    architect = cfg.architect_model,
    implementer = cfg.implementer_model,
    reviewer = cfg.reviewer_model,
  }, cfg.mode)
  if val_err then
    return error_result(val_err)
  end

  local dir, dir_err = State.storage_dir(host, ctx)
  if dir_err then
    return error_result(dir_err)
  end
  local paths = State.paths(host, dir)
  State.clear_checkpoints(host, paths)

  local baseline = Git.capture_baseline(host)
  local state = State.new_run({
    mode = cfg.mode,
    task = task,
    models = {
      architect = resolved.architect and resolved.architect.spec or nil,
      implementer = resolved.implementer.spec,
      reviewer = resolved.reviewer.spec,
    },
    thinking = {
      architect = cfg.architect_thinking,
      implementer = cfg.implementer_thinking,
      reviewer = cfg.reviewer_thinking,
    },
    options = {
      interaction = cfg.interaction,
      pause_after_plan = cfg.pause_after_plan,
      auto_initial_review = cfg.auto_initial_review,
      include_mcp_architect = cfg.include_mcp_architect,
      include_mcp_implementer = cfg.include_mcp_implementer,
      include_mcp_reviewer = cfg.include_mcp_reviewer,
      max_diff_bytes = cfg.max_diff_bytes,
      save_artifacts_dir = cfg.save_artifacts_dir,
      forward_session_images = cfg.forward_session_images,
    },
    baseline = baseline,
  })
  state.extra_context = trim(input.extra_context)

  local _, img_err = Images.collect_initial(host, ctx, paths, state, {
    forward_session_images = cfg.forward_session_images,
    explicit_paths = input.images,
  })
  if img_err then
    return error_result(img_err)
  end

  local _, save_err = State.save(host, paths, state)
  if save_err then
    return error_result(save_err)
  end

  local _, plan_err = run_architect_plan(host, ctx, paths, state, state.extra_context)
  if plan_err then
    return fail_step(host, paths, state, "research_plan", plan_err)
  end

  return finish_plan_stage(host, ctx, paths, state)
end

local function execute_refine_flow(host, ctx, paths, state, opts)
  -- opts: { reviewer_kind, follow_up, feedback_mode, user_feedback, override_model, override_thinking }
  local is_senior = opts.reviewer_kind == "senior"
  local review_text = is_senior and state.latest_senior_review or state.latest_peer_review
  local reviewer_label = is_senior and "Senior Reviewer (Model 1)"
    or (is_duo(state) and "Reviewer (Model 2)" or "Peer Reviewer (Model 3)")

  local step_key = "refine_final"
  if opts.follow_up == "senior_review" then
    step_key = is_senior and "refine_for_re_senior" or "refine_for_senior"
  elseif opts.follow_up == "peer_review" then
    step_key = "refine_for_peer"
  end

  state.pending_refine = {
    reviewer_kind = opts.reviewer_kind,
    follow_up = opts.follow_up,
    feedback_mode = opts.feedback_mode,
    user_feedback = opts.user_feedback,
  }

  local _, ref_err = run_implementer_refine(host, ctx, paths, state, {
    reviewer_label = reviewer_label,
    review_text = review_text,
    feedback_mode = opts.feedback_mode,
    user_feedback = opts.user_feedback,
    step_name = step_key,
  }, opts.override_model, opts.override_thinking)
  if ref_err then
    return fail_step(host, paths, state, step_key, ref_err)
  end

  state.pending_refine = nil
  local changes = Git.collect_changes(host, state.baseline, state.options.max_diff_bytes)

  if opts.follow_up == "senior_review" then
    state.stage = STAGES.READY_FOR_SENIOR_REVIEW
    local _, save_err = State.save(host, paths, state)
    if save_err then
      return error_result(save_err)
    end
    return markdown_result(
      Format.refine_handoff(state, changes, "senior_review"),
      "refined (r" .. tostring(state.implementation_round) .. ") -> senior review"
    )
  elseif opts.follow_up == "peer_review" then
    state.stage = STAGES.READY_FOR_PEER_REVIEW
    local _, save_err = State.save(host, paths, state)
    if save_err then
      return error_result(save_err)
    end
    return markdown_result(
      Format.refine_handoff(state, changes, "peer_review"),
      "refined (r" .. tostring(state.implementation_round) .. ") -> review"
    )
  else
    local use_question = Format.should_use_question(host, ctx, state.options.interaction)
    state.stage = STAGES.AWAITING_FINAL_CONFIRM
    local _, save_err = State.save(host, paths, state)
    if save_err then
      return error_result(save_err)
    end
    return markdown_result(
      Format.final_confirm(state, changes, use_question),
      "refined (r" .. tostring(state.implementation_round) .. ")"
    )
  end
end

--- Advance the active Triad workflow according to the user's decision or stage handoff.
function M.step(host, _base_cfg, input, ctx)
  input = input or {}
  local action = trim(input.action)
  if not action then
    return error_result("action is required")
  end

  local dir, dir_err = State.storage_dir(host, ctx)
  if dir_err then
    return error_result(dir_err)
  end
  local paths = State.paths(host, dir)

  local state, load_err = State.load(host, paths)
  if load_err then
    return error_result(load_err)
  end
  if not state then
    return error_result("no active Triad workflow found in this session; call `triad_start` first")
  end

  local override_model = trim(input.model)
  if override_model then
    local info, val_err = Runner.validate_single_model(host, ctx, "model override", override_model)
    if val_err then
      return error_result(val_err)
    end
    override_model = info.spec
  end
  local override_thinking = trim(input.thinking)

  local use_question = Format.should_use_question(host, ctx, state.options.interaction)

  if action == "complete" then
    state.stage = STAGES.COMPLETED
    state.failed_step = nil
    state.last_error = nil
    state.pending_refine = nil
    local _, save_err = State.save(host, paths, state)
    if save_err then
      return error_result(save_err)
    end
    local changes = Git.collect_changes(host, state.baseline, state.options.max_diff_bytes)
    return markdown_result(Format.completed(state, changes), "completed")
  end

  if action == "cancel" then
    state.stage = STAGES.CANCELLED
    state.pending_refine = nil
    local _, save_err = State.save(host, paths, state)
    if save_err then
      return error_result(save_err)
    end
    return markdown_result(
      "# Triad Workflow Cancelled\n- **Run ID:** `" .. state.run_id .. "`\n- Workspace files were left untouched.",
      "cancelled"
    )
  end

  if state.stage ~= STAGES.CANCELLED then
    local _, img_err = Images.sync_new(host, ctx, paths, state, {
      forward_session_images = state.options and state.options.forward_session_images ~= false,
      explicit_paths = input.images,
    })
    if img_err then
      return error_result(img_err)
    end
  end

  if action == "retry" then
    if state.stage ~= STAGES.FAILED or not state.failed_step then
      return error_result(
        'nothing to retry: current stage is "' .. tostring(state.stage) .. '"'
      )
    end
    local failed = state.failed_step
    if failed == "research_plan" then
      local _, plan_err = run_architect_plan(host, ctx, paths, state, state.extra_context, override_model, override_thinking)
      if plan_err then
        return fail_step(host, paths, state, "research_plan", plan_err)
      end
      return finish_plan_stage(host, ctx, paths, state)
    elseif failed == "revise_plan" then
      local fb = state.pending_plan_feedback or trim(input.user_feedback)
      if not fb then
        return error_result("cannot retry revise_plan without user_feedback")
      end
      local _, rev_err = run_architect_revise_plan(host, ctx, paths, state, fb, override_model, override_thinking)
      if rev_err then
        return fail_step(host, paths, state, "revise_plan", rev_err)
      end
      state.pending_plan_feedback = nil
      state.stage = STAGES.AWAITING_PLAN_APPROVAL
      local _, save_err = State.save(host, paths, state)
      if save_err then
        return error_result(save_err)
      end
      return markdown_result(Format.plan_gate(state, use_question), "plan rev " .. tostring(state.plan_revision))
    elseif failed == "implement_initial" then
      return finish_initial_implementation(host, ctx, paths, state, state.pending_user_notes, override_model, override_thinking)
    elseif failed == "peer_review" then
      local _, changes, rev_err = run_peer_review(host, ctx, paths, state, override_model, override_thinking)
      if rev_err then
        return fail_step(host, paths, state, "peer_review", rev_err)
      end
      state.stage = STAGES.AWAITING_PEER_DECISION
      local _, save_err = State.save(host, paths, state)
      if save_err then
        return error_result(save_err)
      end
      return markdown_result(
        Format.peer_review_gate(state, changes, use_question),
        (is_duo(state) and "review #" or "peer review #") .. tostring(state.peer_review_round)
      )
    elseif failed == "senior_review" then
      local _, changes, rev_err = run_senior_review(host, ctx, paths, state, override_model, override_thinking)
      if rev_err then
        return fail_step(host, paths, state, "senior_review", rev_err)
      end
      state.stage = STAGES.AWAITING_SENIOR_DECISION
      local _, save_err = State.save(host, paths, state)
      if save_err then
        return error_result(save_err)
      end
      return markdown_result(
        Format.senior_review_gate(state, changes, use_question),
        "senior review #" .. tostring(state.senior_review_round)
      )
    elseif failed == "refine_for_senior" or failed == "refine_for_peer" or failed == "refine_final" or failed == "refine_for_re_senior" then
      local pr = state.pending_refine
      if not pr then
        return error_result("missing saved refinement parameters for retry; re-submit your desired triad_step action")
      end
      return execute_refine_flow(host, ctx, paths, state, {
        reviewer_kind = pr.reviewer_kind,
        follow_up = pr.follow_up,
        feedback_mode = pr.feedback_mode,
        user_feedback = pr.user_feedback,
        override_model = override_model,
        override_thinking = override_thinking,
      })
    else
      return error_result('unknown failed step "' .. tostring(failed) .. '"')
    end
  end

  if state.stage == STAGES.CANCELLED then
    return error_result("workflow was cancelled; call `triad_start` to begin a new run")
  end

  if action == "implement" or action == "approve_plan" then
    if state.stage ~= STAGES.READY_FOR_IMPLEMENT and state.stage ~= STAGES.AWAITING_PLAN_APPROVAL then
      return error_result(
        action
          .. ' is only valid when ready_for_implement or awaiting_plan_approval (current stage: "'
          .. tostring(state.stage)
          .. '")'
      )
    end
    return finish_initial_implementation(host, ctx, paths, state, trim(input.user_feedback), override_model, override_thinking)
  end

  if action == "revise_plan" then
    if state.stage ~= STAGES.AWAITING_PLAN_APPROVAL then
      return error_result('revise_plan is only valid when awaiting_plan_approval (current stage: "' .. tostring(state.stage) .. '")')
    end
    local fb = trim(input.user_feedback)
    if not fb then
      return error_result("user_feedback is required for revise_plan")
    end
    state.pending_plan_feedback = fb
    local _, rev_err = run_architect_revise_plan(host, ctx, paths, state, fb, override_model, override_thinking)
    if rev_err then
      return fail_step(host, paths, state, "revise_plan", rev_err)
    end
    state.pending_plan_feedback = nil
    state.stage = STAGES.AWAITING_PLAN_APPROVAL
    local _, save_err = State.save(host, paths, state)
    if save_err then
      return error_result(save_err)
    end
    return markdown_result(Format.plan_gate(state, use_question), "plan rev " .. tostring(state.plan_revision))
  end

  if action == "peer_review" then
    if state.implementation_round < 1 then
      return error_result("cannot run peer_review before initial implementation is complete")
    end
    local _, changes, rev_err = run_peer_review(host, ctx, paths, state, override_model, override_thinking)
    if rev_err then
      return fail_step(host, paths, state, "peer_review", rev_err)
    end
    state.stage = STAGES.AWAITING_PEER_DECISION
    local _, save_err = State.save(host, paths, state)
    if save_err then
      return error_result(save_err)
    end
    return markdown_result(
      Format.peer_review_gate(state, changes, use_question),
      (is_duo(state) and "review #" or "peer review #") .. tostring(state.peer_review_round)
    )
  end

  if action == "senior_review" then
    if is_duo(state) then
      return error_result(
        'senior_review is only available in 3-model (triad) mode; in 2-model (duo) mode use "peer_review", "refine_final", "refine_and_peer_review", or "complete"'
      )
    end
    if state.implementation_round < 1 then
      return error_result("cannot run senior_review before Model 2 has implemented the plan")
    end
    local _, changes, rev_err = run_senior_review(host, ctx, paths, state, override_model, override_thinking)
    if rev_err then
      return fail_step(host, paths, state, "senior_review", rev_err)
    end
    state.stage = STAGES.AWAITING_SENIOR_DECISION
    local _, save_err = State.save(host, paths, state)
    if save_err then
      return error_result(save_err)
    end
    return markdown_result(
      Format.senior_review_gate(state, changes, use_question),
      "senior review #" .. tostring(state.senior_review_round)
    )
  end

  if action == "refine_and_senior_review" then
    if is_duo(state) then
      return error_result(
        'refine_and_senior_review is only available in 3-model (triad) mode; in 2-model (duo) mode use "refine_final" or "refine_and_peer_review"'
      )
    end
    if state.implementation_round < 1 then
      return error_result("cannot refine before Model 2 has completed initial implementation")
    end
    local mode, user_text, fb_err = resolve_feedback(input, state.latest_peer_review, "peer")
    if fb_err then
      return error_result(fb_err)
    end
    return execute_refine_flow(host, ctx, paths, state, {
      reviewer_kind = "peer",
      follow_up = "senior_review",
      feedback_mode = mode,
      user_feedback = user_text,
      override_model = override_model,
      override_thinking = override_thinking,
    })
  end

  if action == "refine_and_peer_review" then
    if state.implementation_round < 1 then
      return error_result("cannot refine before initial implementation is complete")
    end
    local mode, user_text, fb_err = resolve_feedback(input, state.latest_peer_review, is_duo(state) and "reviewer" or "peer")
    if fb_err then
      return error_result(fb_err)
    end
    return execute_refine_flow(host, ctx, paths, state, {
      reviewer_kind = "peer",
      follow_up = "peer_review",
      feedback_mode = mode,
      user_feedback = user_text,
      override_model = override_model,
      override_thinking = override_thinking,
    })
  end

  if action == "refine_final" then
    if state.implementation_round < 1 then
      return error_result("cannot refine before initial implementation is complete")
    end
    local reviewer_kind = (not is_duo(state) and state.latest_senior_review and state.latest_senior_review ~= "")
        and "senior"
      or "peer"
    local saved_review = reviewer_kind == "senior" and state.latest_senior_review or state.latest_peer_review
    local label = reviewer_kind == "senior" and "senior" or (is_duo(state) and "reviewer" or "peer")
    local mode, user_text, fb_err = resolve_feedback(input, saved_review, label)
    if fb_err then
      return error_result(fb_err)
    end
    return execute_refine_flow(host, ctx, paths, state, {
      reviewer_kind = reviewer_kind,
      follow_up = nil,
      feedback_mode = mode,
      user_feedback = user_text,
      override_model = override_model,
      override_thinking = override_thinking,
    })
  end

  if action == "refine_and_re_senior_review" then
    if is_duo(state) then
      return error_result(
        'refine_and_re_senior_review is only available in 3-model (triad) mode; in 2-model (duo) mode use "refine_and_peer_review" or "refine_final"'
      )
    end
    if state.implementation_round < 1 then
      return error_result("cannot refine before Model 2 has completed initial implementation")
    end
    local mode, user_text, fb_err = resolve_feedback(input, state.latest_senior_review, "senior")
    if fb_err then
      return error_result(fb_err)
    end
    return execute_refine_flow(host, ctx, paths, state, {
      reviewer_kind = "senior",
      follow_up = "senior_review",
      feedback_mode = mode,
      user_feedback = user_text,
      override_model = override_model,
      override_thinking = override_thinking,
    })
  end

  return error_result(
    'unknown action "'
      .. action
      .. '". Valid actions: implement, approve_plan, revise_plan, refine_and_senior_review, refine_and_peer_review, '
      .. "senior_review, peer_review, refine_final, refine_and_re_senior_review, retry, complete, cancel"
  )
end

--- Inspect active workflow state or read a saved verbatim artifact.
function M.status(host, input, ctx)
  input = input or {}
  local dir, dir_err = State.storage_dir(host, ctx, { create = false })
  if dir_err then
    return error_result(dir_err)
  end
  local paths = State.paths(host, dir)

  local state, load_err = State.load(host, paths)
  if load_err then
    return error_result(load_err)
  end
  if not state then
    return markdown_result("No active Triad workflow in this session. Start one with `triad_start`.", "idle")
  end

  local artifact = trim(input.artifact)
  if artifact then
    if artifact == "activity" then
      return markdown_result(Format.activity_log(state), "activity")
    end
    local map = {
      plan = state.plan,
      implementation = state.latest_implementation,
      peer_review = state.latest_peer_review,
      senior_review = state.latest_senior_review,
    }
    if map[artifact] == nil then
      return error_result(
        'artifact "' .. artifact .. '" is not available (valid keys: plan, implementation, peer_review, senior_review, activity)'
      )
    end
    return markdown_result(map[artifact], artifact)
  end

  return markdown_result(Format.status(state), state.stage or "active")
end

return M
