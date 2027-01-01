---
name: maki-triad
description: Orchestrate a 3-model, multi-provider feature/bug-fix workflow (Model 1 bigger architect researches & outlines -> Model 2 smaller implementer builds -> Model 3 smaller peer reviewer reviews -> user decides -> Model 2 refines -> Model 1 senior reviews -> user decides -> optional final refinement).
---

# Maki Triad — 3-Model Multi-Provider Workflow

Use this skill whenever the user asks to develop a feature or bug fix using the **Triad** (3-model) workflow, invokes `/user:triad` or `/project:triad`, or wants a bigger architect model to plan and final-review work implemented and peer-reviewed by smaller models across different providers.

## Core Orchestrator Rules

1. **Delegate all research, coding, and reviewing to the Triad plugin tools** (`triad_start`, `triad_step`, `triad_status`). Do NOT manually read the whole repo, edit source files, or write your own code review in place of the 3 configured models.
2. **Never summarize away or rewrite reviews.** When `triad_start` or `triad_step` returns Model 1's plan, Model 3's peer review, or Model 1's senior review, display the review **verbatim** in Markdown so the user sees every blocking issue and `file:line` reference before choosing what to do.
3. **Zero telephone game on handoffs.** The plugin stores every plan and review verbatim in session state and resumes persisted subagent checkpoints for Model 1 and Model 2. When calling `triad_step`:
   - Pass `feedback_mode = "review_only"` to forward the saved review verbatim (do NOT copy the review into `user_feedback`).
   - Pass `feedback_mode = "review_plus_user"` with ONLY the user's extra notes/overrides in `user_feedback`.
   - Pass `feedback_mode = "user_only"` with ONLY the user's custom review/message in `user_feedback`.
4. **Respect the checkpoint interaction mode** emitted by the plugin:
   - **Native `question` form (ACP elicitation / TUI):** Stream the full review/plan in your assistant message first, then immediately invoke the `question` tool with the 2 questions specified in the tool output (`Decision` single-select + `Notes` optional free-text).
     - If the user **dismisses** the form (`(question dismissed by user)`), do NOT advance—let them know the workflow is paused so they can inspect diffs in Zed/JetBrains and reply in normal chat whenever ready, then end your turn.
     - If the user **submits** the form, map their answer directly to `triad_step` and call it right away.
   - **Chat fallback (non-elicitation ACP clients or `interaction = "chat"`):** Stream the full review/plan verbatim, show the numbered options, and **end your turn** without calling more tools until the user replies.

## Typical Lifecycle

1. **Start:** Call `triad_start({ task = "<user request>", ... })`.
   - Optional overrides if the user mentions them: `architect_model`, `implementer_model`, `reviewer_model`, `architect_thinking`, `implementer_thinking`, `reviewer_thinking`, `pause_after_plan`, `interaction`.
   - If `pause_after_plan` is `true`, present Model 1's plan and wait for `approve_plan`, `revise_plan`, or `cancel`.
   - Otherwise, `triad_start` runs **Model 1 (Research/Plan) → Model 2 (Implement) → Model 3 (Peer Review)** and returns Checkpoint 1.
2. **Checkpoint 1 (after Model 3 Peer Review):**
   - **Send review as-is → Senior review:** `triad_step({ action = "refine_and_senior_review", feedback_mode = "review_only" })`
   - **Send review + user notes → Senior review:** `triad_step({ action = "refine_and_senior_review", feedback_mode = "review_plus_user", user_feedback = "..." })`
   - **Send user's own review only → Senior review:** `triad_step({ action = "refine_and_senior_review", feedback_mode = "user_only", user_feedback = "..." })`
   - **Refine & re-review with Model 3 (extra cheap loop):** `triad_step({ action = "refine_and_peer_review", feedback_mode = "...", user_feedback = "..." })`
   - **Skip refinement → Model 1 Senior Review directly:** `triad_step({ action = "senior_review" })`
   - **Accept & finish early:** `triad_step({ action = "complete" })`
3. **Checkpoint 2 (after Model 1 Senior Review):**
   - **Send senior review as-is to Model 2:** `triad_step({ action = "refine_final", feedback_mode = "review_only" })`
   - **Send senior review + user notes to Model 2:** `triad_step({ action = "refine_final", feedback_mode = "review_plus_user", user_feedback = "..." })`
   - **Send user's own message to Model 2:** `triad_step({ action = "refine_final", feedback_mode = "user_only", user_feedback = "..." })`
   - **Refine & re-review with Model 1 (extra senior loop):** `triad_step({ action = "refine_and_re_senior_review", feedback_mode = "...", user_feedback = "..." })`
   - **Accept as done (do not send to Model 2):** `triad_step({ action = "complete" })`
4. **Post-Final / Recovery:**
   - After `refine_final`, the user can `complete`, request another `senior_review` or `peer_review`, or send one more tweak to Model 2.
   - If any stage errors or is cancelled mid-way, earlier checkpoints are preserved—call `triad_step({ action = "retry" })` when the user wants to resume from the failed stage.
   - Use `triad_status()` anytime to inspect stage, token totals, or retrieve a saved verbatim artifact (`plan`, `implementation`, `peer_review`, `senior_review`).
