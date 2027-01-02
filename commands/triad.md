---
name: triad
description: Run the multi-provider Triad (3-model) or Duo (2-model) research -> implement -> review workflow
argument-hint: <feature or bug fix description>
---
Load the `maki-triad` skill (if available) and run the `maki-triad` workflow (3-model Triad or 2-model Duo depending on config/overrides) for the following task:

$ARGUMENTS

Instructions:
1. Do NOT research or edit repository files yourself—call `triad_start` with the task above (plus any explicit overrides the user mentioned, such as `mode` (`"triad"` or `"duo"`), `architect_model`, `implementer_model`, `reviewer_model`, `pause_after_plan`, or explicit `images`). If the user pasted screenshot(s) in chat, `triad_start` / `triad_step` automatically forward them to vision-capable subagents via `view_image`; still include a concise text description of visual symptoms in `task` for any text-only subagent model.
2. Follow every "Action Required From Orchestrator" directive returned by `triad_start` and `triad_step` strictly:
   - **Auto-Advance handoffs (between model stages):** Post a concise progress update in chat summarizing what the stage just finished (model, duration, tool calls / notable commands, files touched) and immediately invoke the specified next `triad_step` without pausing for user input.
   - **User Decision Gates:** Display every returned plan or review **verbatim** (along with a brief summary of commands/tools run) so the user can read it cleanly before deciding.
   - If instructed to use the `question` tool (ACP elicitation / TUI form), call `question` immediately after showing the review. If the user dismisses the form, stop and wait for their chat reply.
   - If instructed to pause in chat (non-elicitation ACP clients or `interaction = "chat"`), present the numbered options and end your turn to wait for the user's reply.
   - Never re-paste a saved review into `user_feedback`—the plugin already forwards saved reviews verbatim when you set `feedback_mode`.
