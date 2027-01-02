-- Prompt builders for the Triad (3-model) and Duo (2-model) workflows:
--   3-model Triad:
--     Model 1 (Architect):  Deep research/outline + final senior review
--     Model 2 (Implementer): Guided implementation + review-driven refinement
--     Model 3 (Reviewer):   Independent peer review on ground-truth workspace diff
--   2-model Duo:
--     Model 1 (Researcher + Implementer): Research/outline -> implementation -> refinement
--     Model 2 (Reviewer):   Independent review on ground-truth workspace diff

local M = {}

M.ARCHITECT_SYSTEM_ADDENDUM = [[
You are Model 1 (Architect & Senior Reviewer) in a 3-model coding workflow.
- You have read-only tools. Never attempt to modify files directly.
- Your research and implementation outlines are consumed by a smaller implementation model: be concrete, cite exact file paths, line ranges, symbol names, invariants, and test commands so the smaller model can orient immediately without guessing.
- During final review, verify the actual workspace files with your read-only tools rather than trusting summaries alone.
]]

M.IMPLEMENTER_SYSTEM_ADDENDUM = [[
You are Model 2 (Implementer) in a 3-model coding workflow.
- You receive a thorough research brief and implementation outline prepared by an architect model. Use it to orient quickly, while verifying exact file contents before editing.
- Keep changes minimal, idiomatic, and tightly scoped to the requested feature/fix.
- Run relevant build, lint, or test commands to verify your work whenever feasible.
- When refining code from a review, address every accepted point faithfully and re-run verification.
]]

M.REVIEWER_SYSTEM_ADDENDUM = [[
You are Model 3 (Peer Reviewer) in a 3-model coding workflow.
- You have read-only tools. Never attempt to edit files.
- Review the actual diff and inspect surrounding files with read/grep/index tools to check callers, types, edge cases, and regressions.
- Be concrete and high-signal: cite exact file:line locations and actionable fixes. Do not invent padding nitpicks when the implementation is sound.
]]

M.DUO_RESEARCHER_SYSTEM_ADDENDUM = [[
You are Model 1 (Researcher & Implementer) in a 2-model coding workflow.
- In this research and planning phase, you have read-only tools. Never attempt to modify files yet.
- Produce a thorough, concrete implementation outline citing exact file paths, line ranges, symbol names, invariants, and verification commands.
- Your outline will guide your own upcoming implementation phase and will also be given to an independent reviewer model.
]]

M.DUO_IMPLEMENTER_SYSTEM_ADDENDUM = [[
You are Model 1 (Researcher & Implementer) in a 2-model coding workflow.
- Implement the task following your research and implementation outline, verifying exact file contents before editing.
- Keep changes minimal, idiomatic, and tightly scoped to the requested feature/fix.
- Run relevant build, lint, or test commands to verify your work whenever feasible.
- When refining code from Model 2's review (or user feedback), address every accepted point faithfully and re-run verification.
]]

M.DUO_REVIEWER_SYSTEM_ADDENDUM = [[
You are Model 2 (Independent Reviewer) in a 2-model coding workflow.
- You have read-only tools. Never attempt to edit files.
- Review the actual workspace diff and inspect surrounding files with read/grep/index tools to check completeness, callers, types, edge cases, security, and regressions.
- Be concrete and high-signal: cite exact file:line locations and actionable fixes. Do not invent padding nitpicks when the implementation is sound.
]]

local function format_workspace_changes(changes)
  if not changes or not changes.is_git then
    return table.concat({
      "### Workspace Changes",
      (changes and changes.status_summary) or "Git diff unavailable; inspect files directly with read/grep/index.",
    }, "\n")
  end

  local parts = {
    "### Workspace Status (`git status --porcelain`)",
    "```text",
    changes.status_summary or "(working tree clean)",
    "```",
  }

  if changes.preexisting_dirty and #changes.preexisting_dirty > 0 then
    table.insert(
      parts,
      "\n> Note: These paths already had uncommitted changes before the workflow started: `"
        .. table.concat(changes.preexisting_dirty, "`, `")
        .. "`."
    )
  end

  if changes.diff_stat and changes.diff_stat ~= "" then
    table.insert(parts, "\n### Diff Summary (`git diff --stat`)")
    table.insert(parts, "```text\n" .. changes.diff_stat .. "\n```")
  end

  if changes.diff_text and changes.diff_text ~= "" then
    table.insert(parts, "\n### Ground-Truth Diff")
    table.insert(parts, "```diff\n" .. changes.diff_text .. "\n```")
  else
    table.insert(parts, "\n### Ground-Truth Diff\n(No tracked diff or new untracked file contents detected.)")
  end

  return table.concat(parts, "\n")
end

--- Stage 1: Deep research and implementation outline.
function M.research_plan(task, extra_context, is_duo, images_section)
  local intro = is_duo
      and "Perform in-depth codebase research for the following task and produce a concrete implementation outline to guide your upcoming implementation and later independent code review."
    or "Perform in-depth codebase research for the following task and produce a concrete implementation outline for a smaller implementation model."
  local sections = {
    intro,
    "",
    "## Task",
    task,
  }

  if extra_context and extra_context ~= "" then
    table.insert(sections, "")
    table.insert(sections, "## Additional User Context")
    table.insert(sections, extra_context)
  end

  if images_section and images_section ~= "" then
    table.insert(sections, "")
    table.insert(sections, images_section)
  end

  table.insert(sections, [[

## Required Output Structure
Write a clear, self-contained Markdown brief with these sections:

1. **Problem & Goals** — Exact behavioral requirements and non-goals.
2. **Codebase Findings** — Relevant files, key types/functions with exact `path:line` references, architectural patterns, conventions, and invariants discovered in the repo.
3. **Implementation Outline** — Ordered, step-by-step plan detailing:
   - Exact files to create or modify
   - Concrete design (interfaces, signatures, data flow, error handling)
   - Existing helpers/utilities to reuse
   - Things explicitly NOT to change
4. **Edge Cases & Pitfalls** — Subtle interactions, concurrency/state concerns, backwards-compatibility constraints, or common mistakes to avoid.
5. **Verification Plan** — Exact test/build/lint commands to run and specific unit/integration test cases to add or update.

Use your read-only tools thoroughly before writing the outline. Do not guess file paths or APIs—verify them in the repo.]])

  return table.concat(sections, "\n")
end

--- Optional Stage 1b: Revise the implementation plan based on user feedback.
function M.revise_plan(task, previous_plan, user_feedback, resumed, is_duo, images_section)
  local sections = {}
  if resumed then
    table.insert(sections, "The user reviewed your implementation plan and requested revisions.")
  else
    table.insert(sections, "Revise the implementation plan below based on the user's feedback.")
    table.insert(sections, "\n## Original Task\n" .. task)
    table.insert(sections, "\n## Previous Plan\n" .. (previous_plan or "(unavailable)"))
  end

  table.insert(sections, "\n## User Feedback on Plan\n" .. user_feedback)
  if images_section and images_section ~= "" then
    table.insert(sections, "\n" .. images_section)
  end
  local closing = is_duo
      and "\nInspect any additional files if needed, then return the **complete updated Markdown research & implementation outline** ready to guide the implementation phase."
    or "\nInspect any additional files if needed, then return the **complete updated Markdown research & implementation outline** ready to hand directly to the implementation model."
  table.insert(sections, closing)
  return table.concat(sections, "\n")
end

--- Stage 2: Initial implementation seeded with (or resumed from) Stage 1's research/outline.
function M.implement_initial(task, plan, user_notes, resumed, images_section)
  local sections
  if resumed then
    sections = {
      "You now have full editing and command tools. Implement the requested task following the research and implementation outline you just prepared above.",
    }
  else
    sections = {
      "Implement the requested task using the research and implementation outline below as your starting guide.",
      "",
      "## Original Task",
      task,
      "",
      "## Research & Implementation Outline",
      plan,
    }
  end

  if user_notes and user_notes ~= "" then
    table.insert(sections, "")
    table.insert(sections, "## Additional User Instructions (take precedence if anything conflicts with the outline)")
    table.insert(sections, user_notes)
  end

  if images_section and images_section ~= "" then
    table.insert(sections, "")
    table.insert(sections, images_section)
  end

  table.insert(sections, [[

## Execution Guidelines
- Verify current file contents before editing; if you discover a minor discrepancy in the outline (e.g., line numbers or helper signature), adapt cleanly to the real codebase and note it in your summary.
- Follow the repository's existing style, types, and conventions.
- Add or update tests as outlined and run the relevant verification commands.
- When finished, respond with a concise Markdown summary containing:
  1. **Files Changed** (created / modified)
  2. **Implementation Summary** (key changes and any deviations from the outline)
  3. **Verification** (exact commands run and their results)
  4. **Notes / Caveats** (if any)]])

  return table.concat(sections, "\n")
end

--- Stage 3 (and repeatable review loops): Reviewer pass on ground-truth workspace diff.
function M.peer_review(task, plan, impl_summary, changes, round_num, is_duo, images_section)
  local heading = is_duo
      and string.format("Perform Independent Code Review Round #%d of the implementation below.", round_num or 1)
    or string.format("Perform Peer Review Round #%d of the implementation below.", round_num or 1)
  local plan_heading = is_duo and "## Research & Implementation Outline (Reference)" or "## Architect Outline (Reference)"
  local sections = {
    heading,
    "",
    "## Original Task",
    task,
    "",
    plan_heading,
    plan or "(none)",
  }
  if images_section and images_section ~= "" then
    table.insert(sections, "")
    table.insert(sections, images_section)
  end
  table.insert(sections, "")
  table.insert(sections, "## Implementer's Summary")
  table.insert(sections, impl_summary or "(none)")
  table.insert(sections, "")
  table.insert(sections, format_workspace_changes(changes))
  table.insert(sections, [[

## Review Instructions
Inspect the diff above and use your read-only tools (`read`, `grep`, `index`, `glob`) to verify surrounding code, call sites, types, and tests.
Provide a clear, actionable Markdown review with:

1. **Verdict**: `APPROVE`, `NEEDS_CHANGES`, or `BLOCKED`
2. **Blocking Issues** (bugs, correctness/logic errors, missing requirements, edge cases, regressions, security issues) — cite `file:line`, explain impact, and give a concrete fix. Write "None" if none.
3. **Non-Blocking Improvements** (clarity, maintainability, error messages, minor refactors) — concise and actionable. Write "None" if none.
4. **Tests & Verification Gaps** — missing test cases or unverified behavior.

Focus on real defects and plan alignment. Do not invent fluff if the implementation is solid.]])
  return table.concat(sections, "\n")
end

--- Stage 4 & Stage 6: Model 2 refines its implementation from peer/senior review and/or user feedback.
function M.refine_implementation(opts)
  -- opts: { task, plan, reviewer_label, review_text, feedback_mode, user_feedback, resumed, changes, images_section }
  local sections = {}

  if opts.resumed then
    table.insert(
      sections,
      "Refine your implementation based on the review feedback below. You are continuing your previous implementation session."
    )
  else
    table.insert(
      sections,
      "Refine the current workspace implementation based on the review feedback below."
    )
    table.insert(sections, "\n## Original Task\n" .. (opts.task or ""))
    if opts.plan and opts.plan ~= "" then
      table.insert(sections, "\n## Architect Outline\n" .. opts.plan)
    end
    if opts.changes then
      table.insert(sections, "\n" .. format_workspace_changes(opts.changes))
    end
  end

  local mode = opts.feedback_mode or "review_only"
  local reviewer_label = opts.reviewer_label or "Reviewer"

  if mode == "review_only" then
    table.insert(sections, "\n## " .. reviewer_label .. " Feedback\n" .. (opts.review_text or ""))
  elseif mode == "review_plus_user" then
    table.insert(sections, "\n## " .. reviewer_label .. " Feedback\n" .. (opts.review_text or ""))
    table.insert(
      sections,
      "\n## User Notes & Overrides (user instructions take precedence over reviewer suggestions)\n"
        .. (opts.user_feedback or "")
    )
  elseif mode == "user_only" then
    table.insert(sections, "\n## User Review & Instructions\n" .. (opts.user_feedback or ""))
  end

  if opts.images_section and opts.images_section ~= "" then
    table.insert(sections, "\n" .. opts.images_section)
  end

  table.insert(sections, [[

## Refinement Guidelines
- Re-read any file you are about to modify to avoid stale edits.
- Address all requested issues cleanly; if a reviewer suggestion turns out to be invalid against the actual code, briefly explain why rather than introducing a bug.
- Re-run tests/build/lint commands after your edits.
- Return a concise summary of:
  1. **Changes Made** (mapped to the feedback items)
  2. **Verification Results** (exact commands and outcomes)
  3. **Declined / Deferred Items** (if any, with rationale)]])

  return table.concat(sections, "\n")
end

--- Stage 5 (and repeatable senior loops): Model 1 senior architectural & correctness review.
function M.senior_review(opts)
  -- opts: { task, plan, impl_summary, peer_review, changes, round_num, resumed, images_section }
  local sections = {}

  if opts.resumed then
    table.insert(
      sections,
      string.format(
        "The smaller implementation model has completed its semi-final implementation based on your earlier research & outline. Perform Senior Review Round #%d.",
        opts.round_num or 1
      )
    )
  else
    table.insert(
      sections,
      string.format(
        "Perform Senior Review Round #%d of the semi-final implementation below against the original task and architectural outline.",
        opts.round_num or 1
      )
    )
    table.insert(sections, "\n## Original Task\n" .. (opts.task or ""))
    table.insert(sections, "\n## Architect Outline\n" .. (opts.plan or "(none)"))
  end

  if opts.images_section and opts.images_section ~= "" then
    table.insert(sections, "\n" .. opts.images_section)
  end

  if opts.peer_review and opts.peer_review ~= "" then
    table.insert(
      sections,
      "\n## Earlier Peer Review Context (Model 3 — already seen by the user/implementer)\n" .. opts.peer_review
    )
  end

  table.insert(sections, "\n## Latest Implementer Summary (Model 2)\n" .. (opts.impl_summary or "(none)"))
  table.insert(sections, "\n" .. format_workspace_changes(opts.changes))

  table.insert(sections, [[

## Senior Review Instructions
Use your read-only tools (`read`, `grep`, `index`) to verify the actual modified files and surrounding code—do not rely solely on the diff excerpt or implementer summary.
Evaluate:
- Completeness against the original task and your research outline
- Correctness, subtle edge cases, error handling, concurrency/state invariants, and security
- Architectural fit, idiomatic style, and unintended regressions
- Test coverage and verification quality

Return a crisp, actionable Markdown review with:
1. **Verdict**: `APPROVE`, `NEEDS_CHANGES`, or `BLOCKED`
2. **Must-Fix Issues** (with exact `file:line`, why it matters, and specific fix guidance for the implementer model) — or "None"
3. **Recommended Improvements** (worth fixing if sending back to the implementer) — or "None"
4. **Verification & Edge-Case Assessment**]])

  return table.concat(sections, "\n")
end

return M
