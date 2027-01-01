---
name: triad
description: Run the 3-model multi-provider workflow (Architect -> Implementer -> Peer Review -> Senior Review)
argument-hint: <feature or bug fix description>
---
Load the `maki-triad` skill (if available) and run the 3-model Triad workflow for the following task:

$ARGUMENTS

Instructions:
1. Do NOT research or edit repository files yourself—call `triad_start` with the task above (plus any explicit model overrides the user mentioned, such as `architect_model`, `implementer_model`, `reviewer_model`, or `pause_after_plan`).
2. Follow every "Action Required From Orchestrator" directive returned by `triad_start` and `triad_step` strictly:
   - Display every returned plan or review **verbatim** so the user can read it cleanly before deciding.
   - If instructed to use the `question` tool (ACP elicitation / TUI form), call `question` immediately after showing the review. If the user dismisses the form, stop and wait for their chat reply.
   - If instructed to pause in chat (non-elicitation ACP clients or `interaction = "chat"`), present the numbered options and end your turn to wait for the user's reply.
   - Never re-paste Model 3's or Model 1's review into `user_feedback`—the plugin already forwards saved reviews verbatim when you set `feedback_mode`.
