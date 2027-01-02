-- Persistent workflow state, checkpoint paths, and Markdown artifact storage.
-- State lives in Maki's per-session plugin data directory so workflows survive
-- across chat turns, ACP session reloads, and crash/cancel recovery without
-- polluting the user's git working tree.

local M = {}

M.STAGES = {
  AWAITING_PLAN_APPROVAL = "awaiting_plan_approval",
  READY_FOR_IMPLEMENT = "ready_for_implement",
  READY_FOR_PEER_REVIEW = "ready_for_peer_review",
  AWAITING_PEER_DECISION = "awaiting_peer_decision",
  READY_FOR_SENIOR_REVIEW = "ready_for_senior_review",
  AWAITING_SENIOR_DECISION = "awaiting_senior_decision",
  AWAITING_FINAL_CONFIRM = "awaiting_final_confirm",
  FAILED = "failed",
  COMPLETED = "completed",
  CANCELLED = "cancelled",
}

local STATE_FILE = "state.json"
local ARCHITECT_CHECKPOINT = "architect.checkpoint.json"
local IMPLEMENTER_CHECKPOINT = "implementer.checkpoint.json"
local REVIEWER_TRANSCRIPT = "reviewer.transcript.json"
local ATTACHMENTS_DIR = "attachments"

local function sanitize_segment(s)
  return tostring(s or "default"):gsub("[^%w_%-]", "_")
end

--- Resolve the directory used to persist state and subagent checkpoints for this session.
function M.storage_dir(host, ctx, opts)
  local create = not (opts and opts.create == false)
  local sid = ctx and ctx.session_id and ctx:session_id() or nil
  local dir, err
  if sid and host.session and host.session.data_dir then
    dir, err = host.session.data_dir({ session = sid })
  end
  if not dir and host.env and host.env.state_dir then
    local base, base_err = host.env.state_dir()
    if base then
      dir = host.fs.joinpath(base, "triad", sanitize_segment(sid or "default"))
      err = nil
    else
      err = base_err or err
    end
  end
  if not dir then
    return nil, "could not resolve maki-triad storage directory: " .. tostring(err or "unknown error")
  end
  if create then
    local _, mkdir_err = host.fs.mkdir(dir, { parents = true })
    if mkdir_err then
      return nil, "could not create storage directory " .. dir .. ": " .. tostring(mkdir_err)
    end
  end
  return dir, nil
end

function M.paths(host, dir)
  return {
    dir = dir,
    state = host.fs.joinpath(dir, STATE_FILE),
    architect_checkpoint = host.fs.joinpath(dir, ARCHITECT_CHECKPOINT),
    implementer_checkpoint = host.fs.joinpath(dir, IMPLEMENTER_CHECKPOINT),
    reviewer_transcript = host.fs.joinpath(dir, REVIEWER_TRANSCRIPT),
    attachments_dir = host.fs.joinpath(dir, ATTACHMENTS_DIR),
  }
end

--- Create a fresh workflow state record.
function M.new_run(opts)
  return {
    version = 1,
    mode = opts.mode or "triad",
    run_id = opts.run_id or ("triad-" .. tostring(os.time())),
    created_at = os.time(),
    updated_at = os.time(),
    task = opts.task,
    stage = nil,
    models = {
      architect = opts.models.architect,
      implementer = opts.models.implementer,
      reviewer = opts.models.reviewer,
    },
    thinking = {
      architect = opts.thinking.architect,
      implementer = opts.thinking.implementer,
      reviewer = opts.thinking.reviewer,
    },
    options = {
      interaction = opts.options.interaction,
      pause_after_plan = opts.options.pause_after_plan,
      auto_initial_review = opts.options.auto_initial_review,
      include_mcp_architect = opts.options.include_mcp_architect,
      include_mcp_implementer = opts.options.include_mcp_implementer,
      include_mcp_reviewer = opts.options.include_mcp_reviewer,
      max_diff_bytes = opts.options.max_diff_bytes,
      save_artifacts_dir = opts.options.save_artifacts_dir,
      forward_session_images = opts.options.forward_session_images ~= false,
    },
    baseline = opts.baseline,
    images = {},
    next_image_seq = 1,
    last_synced_msg_index = 0,
    role_seen_images = { architect = 0, implementer = 0, reviewer = 0 },
    plan = nil,
    plan_revision = 0,
    implementation_round = 0,
    latest_implementation = nil,
    peer_review_round = 0,
    latest_peer_review = nil,
    senior_review_round = 0,
    latest_senior_review = nil,
    has_architect_checkpoint = false,
    has_implementer_checkpoint = false,
    failed_step = nil,
    last_error = nil,
    artifacts = {},
    history = {},
    totals = {
      architect = { turns = 0, tool_calls = 0, input_tokens = 0, output_tokens = 0, duration_ms = 0, runs = 0 },
      implementer = { turns = 0, tool_calls = 0, input_tokens = 0, output_tokens = 0, duration_ms = 0, runs = 0 },
      reviewer = { turns = 0, tool_calls = 0, input_tokens = 0, output_tokens = 0, duration_ms = 0, runs = 0 },
    },
  }
end

--- Accumulate subagent usage stats into the workflow totals and append a history record.
function M.record_step(state, role, step_name, model_spec, metrics, trace)
  metrics = metrics or {}
  trace = trace or {}
  local bucket = state.totals[role]
  if bucket then
    bucket.runs = (bucket.runs or 0) + 1
    bucket.turns = (bucket.turns or 0) + (metrics.turns or 0)
    bucket.tool_calls = (bucket.tool_calls or 0) + (metrics.tool_calls or 0)
    bucket.input_tokens = (bucket.input_tokens or 0) + (metrics.input_tokens or 0)
    bucket.output_tokens = (bucket.output_tokens or 0) + (metrics.output_tokens or 0)
    bucket.duration_ms = (bucket.duration_ms or 0) + (metrics.duration_ms or 0)
  end
  local entry = {
    step = step_name,
    role = role,
    model = model_spec,
    supports_vision = metrics.supports_vision,
    timestamp = os.time(),
    turns = metrics.turns or 0,
    tool_calls = metrics.tool_calls or 0,
    failed_tool_calls = metrics.failed_tool_calls or 0,
    retries = metrics.retries or trace.retries or 0,
    input_tokens = metrics.input_tokens or 0,
    output_tokens = metrics.output_tokens or 0,
    duration_ms = metrics.duration_ms or 0,
    calls = trace.calls or {},
  }
  table.insert(state.history, entry)
  return entry
end

--- Remove old checkpoint, transcript, and extracted attachment files before starting a brand-new workflow run in the same session.
function M.clear_checkpoints(host, paths)
  for _, p in ipairs({ paths.architect_checkpoint, paths.implementer_checkpoint, paths.reviewer_transcript }) do
    local _, rm_err = host.fs.rm(p, { force = true })
    if rm_err and host.log and host.log.warn then
      host.log.warn("maki-triad: could not remove old checkpoint " .. p .. ": " .. tostring(rm_err))
    end
  end
  if paths.attachments_dir then
    local _, rm_err = host.fs.rm(paths.attachments_dir, { recursive = true, force = true })
    if rm_err and host.log and host.log.warn then
      host.log.warn("maki-triad: could not remove old attachments dir " .. paths.attachments_dir .. ": " .. tostring(rm_err))
    end
  end
end

--- Save workflow state atomically to disk.
function M.save(host, paths, state)
  state.updated_at = os.time()
  local encoded, enc_err = host.json.encode(state)
  if not encoded then
    return nil, "failed to encode workflow state: " .. tostring(enc_err)
  end
  local ok, write_err = host.fs.atomic_write(paths.state, encoded)
  if not ok then
    return nil, "failed to persist workflow state: " .. tostring(write_err)
  end
  return true, nil
end

--- Load persisted workflow state for the current session (returns nil, nil if none exists).
function M.load(host, paths)
  local meta = host.fs.metadata(paths.state)
  if not meta then
    return nil, nil
  end
  local raw, read_err = host.fs.read(paths.state)
  if not raw then
    return nil, "failed to read workflow state: " .. tostring(read_err)
  end
  local decoded, dec_err = host.json.decode(raw, { luanil = { object = true, array = true } })
  if not decoded then
    return nil, "failed to parse workflow state: " .. tostring(dec_err)
  end
  return decoded, nil
end

--- Write a Markdown artifact inside the session storage dir and optionally mirror to save_artifacts_dir.
function M.write_artifact(host, paths, state, key, filename, content)
  local primary = host.fs.joinpath(paths.dir, filename)
  local _, err = host.fs.atomic_write(primary, content)
  if err and host.log and host.log.warn then
    host.log.warn("maki-triad: could not write artifact " .. primary .. ": " .. tostring(err))
  end

  local mirrored = nil
  local mirror_dir = state.options and state.options.save_artifacts_dir
  if mirror_dir and mirror_dir ~= "" then
    local cwd = host.uv and host.uv.cwd and host.uv.cwd() or nil
    local target_dir = mirror_dir
    if cwd and not mirror_dir:match("^/") and not mirror_dir:match("^~") then
      target_dir = host.fs.joinpath(cwd, mirror_dir)
    end
    local _, mk_err = host.fs.mkdir(target_dir, { parents = true })
    if not mk_err then
      local target_file = host.fs.joinpath(target_dir, filename)
      local _, w_err = host.fs.atomic_write(target_file, content)
      if not w_err then
        mirrored = target_file
      elseif host.log and host.log.warn then
        host.log.warn("maki-triad: could not mirror artifact " .. target_file .. ": " .. tostring(w_err))
      end
    end
  end

  state.artifacts[key] = mirrored or primary
  return state.artifacts[key]
end

return M
