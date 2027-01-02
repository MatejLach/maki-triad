---
name: maki-triad
description: Orchestrate a multi-provider 3-model (Triad: architect -> implementer -> peer reviewer -> senior review) or 2-model (Duo: researcher+implementer -> independent reviewer) coding workflow with user decision gates.
---

# Maki Triad — 3-Model & 2-Model Multi-Provider Workflow

Use this skill whenever the user asks to develop a feature or bug fix using the **Triad** (3-model) or **Duo** (2-model) workflow, invokes `/user:triad` or `/project:triad`, or wants separate models across providers to research, implement, and independently review code.

## Core Orchestrator Rules

1. **Delegate all research, coding, and reviewing to the Triad plugin tools** (`triad_start`, `triad_step`, `triad_status`). Do NOT manually read the whole repo, edit source files, or write your own code review in place of the configured models.
2. **Stage-by-stage progress (Auto-Advance handoffs):** Each `triad_start` / `triad_step` call runs **one model stage** and returns its full command & tool activity trace (including read-only and auto-allowed commands). Whenever a tool returns an **Auto-Advance** directive (`research -> implement`, `implement -> peer_review`, `refine -> senior_review`, `refine -> peer_review`), post a concise live status update in chat (stage, model, elapsed time, commands/tools run, files changed) and **immediately** call the specified next `triad_step` without pausing for user input.
3. **Never summarize away or rewrite reviews.** At User Decision Gates, display the returned plan or review **verbatim** in Markdown so the user sees every blocking issue and `file:line` reference before choosing what to do.
4. **Zero telephone game on handoffs.** The plugin stores every plan and review verbatim in session state and resumes persisted subagent checkpoints. When calling `triad_step`:
   - Pass `feedback_mode = "review_only"` to forward the saved review verbatim (do NOT copy the review into `user_feedback`).
   - Pass `feedback_mode = "review_plus_user"` with ONLY the user's extra notes/overrides in `user_feedback`.
   - Pass `feedback_mode = "user_only"` with ONLY the user's custom review/message in `user_feedback`.
5. **Pasted images & screenshots:** When the user pastes screenshot(s) in chat (either in the current turn or earlier in the same thread), `triad_start` and `triad_step` **automatically extract** them into Maki's session data directory so every **vision-capable** Triad/Duo subagent can inspect them directly via `view_image` (and you can also pass workspace file paths in `images`). Do NOT tell the user that the subagent models cannot see the image—still include a concise text summary of visual symptoms in `task` so any non-vision subagent model can follow along too.
6. **Respect the checkpoint interaction mode** emitted by the plugin:
   - **Native `question` form (ACP elicitation / TUI):** Stream the full review/plan in your assistant message first, then immediately invoke the `question` tool with the 2 questions specified in the tool output (`Decision` single-select + `Notes` optional free-text).
     - If the user **dismisses** the form (`(question dismissed by user)`), do NOT advance—let them know the workflow is paused so they can inspect diffs in Zed/JetBrains and reply in normal chat whenever ready, then end your turn.
     - If the user **submits** the form, map their answer directly to `triad_step` and call it right away.
   - **Chat fallback (non-elicitation ACP clients or `interaction = "chat"`):** Stream the full review/plan verbatim, show the numbered options, and **end your turn** without calling more tools until the user replies.

## Modes & Lifecycle

1. **Start (Stage 1 -> Stage 2 -> Stage 3, one card per model):**
   - Call `triad_start({ task = "<user request>", ... })` -> runs **Stage 1 (Research & Plan)** on Model 1.
   - Optional overrides if the user mentions them: `mode` (`"auto"`, `"triad"`, or `"duo"`), `architect_model`, `implementer_model`, `reviewer_model`, `architect_thinking`, `implementer_thinking`, `reviewer_thinking`, `pause_after_plan`, `interaction`, `images`, `include_session_images`.
   - **Mode detection:** `mode = "auto"` runs **3-model Triad** when all 3 models are configured, or **2-model Duo** (Model 1 = researcher + implementer, Model 2 = reviewer) when only `reviewer_model` + one of `implementer_model`/`architect_model` is configured. Passing `mode = "duo"` forces 2-model mode even when all 3 defaults are set.
   - If `pause_after_plan` is `true`, present the Stage 1 plan and wait for `approve_plan`, `revise_plan`, or `cancel`.
   - Otherwise, post a brief Stage 1 progress update and immediately call `triad_step({ action = "implement" })` (Stage 2), then post a brief Stage 2 progress update and immediately call `triad_step({ action = "peer_review" })` (Stage 3, unless `auto_initial_review` is `false`).
2. **In 3-Model Triad Mode:**
   - **Checkpoint 1 (after Model 3 Peer Review):**
     - `refine_and_senior_review` (`review_only` / `review_plus_user` / `user_only`) -> runs Model 2 refinement, then auto-advances to `senior_review`
     - `refine_and_peer_review` -> runs Model 2 refinement, then auto-advances to `peer_review`
     - `senior_review` (skip refinement -> Model 1)
     - `complete` (accept & finish early)
   - **Checkpoint 2 (after Model 1 Senior Review):**
     - `refine_final` (`review_only` / `review_plus_user` / `user_only`)
     - `refine_and_re_senior_review` -> runs Model 2 refinement, then auto-advances to `senior_review`
     - `complete` (accept without calling Model 2)
3. **In 2-Model Duo Mode (Model 1 Researcher+Implementer, Model 2 Reviewer):**
   - `triad_start` (Model 1 read-only research/plan, checkpoint saved) -> `triad_step({ action = "implement" })` (Model 1 resumes checkpoint with write tools to implement) -> `triad_step({ action = "peer_review" })` (Model 2 independent diff review).
   - **Checkpoint (after Model 2 Review):**
     - `refine_final` (`review_only` / `review_plus_user` / `user_only`) -> Model 1 refines, then final confirm
     - `refine_and_peer_review` -> Model 1 refines, then auto-advances to `peer_review`
     - `complete` (accept & finish without calling Model 1 again)
   - Do NOT call `senior_review`, `refine_and_senior_review`, or `refine_and_re_senior_review` in 2-model Duo mode.
4. **Post-Final / Recovery:**
   - After `refine_final`, the user can `complete`, request another `peer_review` (or `senior_review` in 3-model mode), or send one more tweak (`refine_final` with `user_only`).
   - If any stage errors or is cancelled mid-way, earlier checkpoints are preserved—call `triad_step({ action = "retry" })` when the user wants to resume from the failed stage.
   - Use `triad_status()` anytime to inspect mode, stage, stage history, token totals, or retrieve a saved verbatim artifact (`plan`, `implementation`, `peer_review`, `senior_review`, `activity`).
