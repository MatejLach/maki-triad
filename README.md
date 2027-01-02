# maki-triad

A **[Maki](https://maki.sh)** Lua plugin + ACP slash command and skill that coordinates **3 models** (or optionally **2 models**) across different providers to research, implement, and review features and bug fixes:

**3-Model Triad Mode (default when all 3 models are configured):**
1. **Model 1 — Architect & Senior Reviewer (bigger model):** Performs deep read-only codebase research and produces a concrete implementation outline tailored to orient a smaller model (saving its conversation checkpoint). Later, resumes that exact checkpoint to review the semi-final implementation against its original research and plan.
2. **Model 2 — Implementer (smaller model):** Implements the feature using Model 1's verbatim outline and keeps a persisted checkpoint across every refinement round so it remembers what it built and why.
3. **Model 3 — Peer Reviewer (smaller model, third provider):** Independently reviews the ground-truth workspace `git diff` (including newly created untracked files) with read-only codebase tools before you spend bigger-model tokens on a senior review.

**Optional 2-Model Duo Mode (automatic when only 2 models are configured, or via `mode = "duo"`):**
1. **Model 1 — Researcher + Implementer:** Performs read-only codebase research & outlines, then **resumes its own research checkpoint** with full editing tools to implement and refine without re-reading the repo.
2. **Model 2 — Reviewer:** Independently reviews the ground-truth workspace `git diff` with read-only codebase tools, with repeatable review/refine checkpoints.

Built specifically for **Maki over ACP** in **Zed** and **JetBrains IDEs**, while working seamlessly in Maki's terminal UI as well.

---

## Table of Contents

- [How the Workflow Runs](#how-the-workflow-runs)
- [Why a Plugin + ACP Command/Skill?](#why-a-plugin--acp-commandskill)
- [Prerequisites](#prerequisites)
- [Installation](#installation)
  - [Step 1: Install the Maki Plugin](#step-1-install-the-maki-plugin)
  - [Step 2: Install the ACP Slash Command & Skill](#step-2-install-the-acp-slash-command--skill)
- [Configuration](#configuration)
  - [3-Model Triad Configuration](#3-model-triad-configuration)
  - [2-Model Duo Configuration (Optional)](#2-model-duo-configuration-optional)
  - [Multi-Provider Setup Examples](#multi-provider-setup-examples)
  - [Per-Project Overrides](#per-project-overrides)
  - [All Configuration Options](#all-configuration-options)
- [Editor Setup (Zed & JetBrains over ACP)](#editor-setup-zed--jetbrains-over-acp)
- [How to Invoke & Use It](#how-to-invoke--use-it)
  - [Starting a Workflow](#starting-a-workflow)
  - [Checkpoint 1: After Model 3's Initial Peer Review](#checkpoint-1-after-model-3s-initial-peer-review)
  - [Checkpoint 2: After Model 1's Senior Review](#checkpoint-2-after-model-1s-senior-review)
  - [Optional Plan Pause (`pause_after_plan = true`)](#optional-plan-pause-pause_after_plan--true)
  - [Repeatable Review Loops](#repeatable-review-loops)
  - [Inspecting Status & Saved Artifacts](#inspecting-status--saved-artifacts)
  - [Recovering from Errors or Cancellations](#recovering-from-errors-or-cancellations)
- [Tools, Actions & Permissions Reference](#tools-actions--permissions-reference)
- [Troubleshooting](#troubleshooting)
- [Development & Testing](#development--testing)
- [License](#license)

---

## How the Workflow Runs

### 3-Model Triad Mode

```text
/user:triad <feature or bug fix>
   │
   ▼
[Stage 1] Model 1 (Architect, read-only, Provider A)
   │  • Explores the repo with index/grep/glob/read
   │  • Writes detailed research dossier & implementation outline
   │  • Saves architect checkpoint + 01-plan-r1.md
   │  • (Optional pause if pause_after_plan = true)
   ▼
[Stage 2] Model 2 (Implementer, full tools, Provider B)
   │  • Receives original task + Model 1's verbatim outline
   │  • Implements changes & runs tests (permission prompts forward to Zed/JetBrains)
   │  • Saves implementer checkpoint + 02-implementation-r1.md
   ▼
[Stage 3] Model 3 (Peer Reviewer, read-only, Provider C)
   │  • Receives ground-truth git diff + newly created untracked files + read tools
   │  • Produces initial peer review (03-peer-review-r1.md)
   ▼
═══════════════ Checkpoint 1 (ACP Form or Chat Pause) ═══════════════
   │  You read Model 3's full review in Markdown and choose:
   │    • Send review as-is -> Model 2 refines -> Model 1 senior review
   │    • Send review + your notes -> Model 2 refines -> Model 1 senior review
   │    • Send only your own review -> Model 2 refines -> Model 1 senior review
   │    • Refine & re-review with Model 3 first (extra cheap loop)
   │    • Skip refinement -> go straight to Model 1 senior review
   │    • Accept & finish now
   ▼
[Stage 4] Model 2 Refines (resumes its Stage 2 checkpoint)
   ▼
[Stage 5] Model 1 Senior Review (resumes its Stage 1 research checkpoint)
   │  • Reviews fresh ground-truth git diff + modified files against its original plan
   │  • Produces senior review (05-senior-review-r1.md)
   ▼
═══════════════ Checkpoint 2 (ACP Form or Chat Pause) ═══════════════
   │  You read Model 1's full review in Markdown and choose:
   │    • Send senior review as-is -> Model 2 final polish
   │    • Send senior review + your notes -> Model 2 final polish
   │    • Send only your own message -> Model 2 final polish
   │    • Refine & re-review with Model 1 (extra senior loop)
   │    • Accept implementation as done (skip Model 2)
   ▼
[Stage 6] Optional Model 2 Final Polish (resumes checkpoint) -> Accept / Re-review
```

### 2-Model Duo Mode (Optional)

```text
/user:triad <feature or bug fix>   (with 2 models configured, or mode="duo")
   │
   ▼
[Stage 1] Model 1 (Researcher + Implementer, read-only, Provider A)
   │  • Explores the repo and produces the implementation outline
   │  • Saves checkpoint + 01-plan-r1.md (optional pause if pause_after_plan = true)
   ▼
[Stage 2] Model 1 Implements (resumes its Stage 1 checkpoint with full tools)
   │  • Keeps all research context in memory—zero wasted re-reads
   │  • Implements changes & runs tests, updates checkpoint
   ▼
[Stage 3] Model 2 (Reviewer, read-only, Provider B)
   │  • Reviews ground-truth git diff + newly created untracked files
   ▼
═══════════════ Checkpoint (ACP Form or Chat Pause) ═══════════════
   │  You read Model 2's full review verbatim and choose:
   │    • Send review as-is to Model 1 -> Refine & finish
   │    • Send review + your notes to Model 1 -> Refine & finish
   │    • Send only your own review to Model 1 -> Refine & finish
   │    • Refine & re-review with Model 2 (repeatable loop)
   │    • Accept as done (skip refinement)
```

---

## Why a Plugin + ACP Command/Skill?

- **Persisted subagent checkpoints:** Maki's built-in `task` tool deletes saved transcripts on success. `maki-triad` uses `maki.agent.session()`, `Session:save_to()`, and `maki.agent.load_checkpoint()` so implementers retain memory of their edits across review rounds (and in 2-model Duo mode, carry Stage 1 research straight into Stage 2 implementation) and Model 1 retains its original deep-research context for senior reviews.
- **Zero telephone game:** Plans and reviews are saved verbatim in Maki's per-session plugin data directory. When you choose "send review as-is", Lua feeds the exact saved review directly to the implementer—the outer session model never paraphrases or drops findings.
- **Ground-truth diffs:** Before every review, the plugin runs `git status` and `git diff` (plus newly created untracked files, while separating pre-existing dirty files) and equips reviewers with read-only codebase tools (`read`, `grep`, `glob`, `index`, `list`).
- **Stage-by-stage ACP progress & full command traces:** Each model stage (`research`, `implement`, `review`, `refine`, `senior review`) runs in its own tool card and returns a full chronological activity log of **every** tool call and command the subagent executed (including read-only and auto-allowed `bash` commands from `permissions.toml` / `maki-sandbox-guard`), with brief live progress updates streamed in chat between stages.
- **ACP-native UX:** Never calls TUI-only APIs (`maki.model.set`, `maki.ui.open_win`, or Lua slash commands). Automatically detects whether your editor supports ACP form elicitation (`question` tool) and falls back cleanly to normal chat pauses if not—or if you dismiss a form to inspect diffs and type a longer review in chat.
- **Resumable on failure:** Every completed stage and checkpoint is saved atomically. If a provider errors or you cancel mid-run, `retry` picks up from the failed stage without re-running completed stages (and includes the commands executed before failure).

---

## Prerequisites

1. **Maki `0.8.2` or newer** (`maki --version`).
2. **Authenticate the providers** for the 2 or 3 models you plan to use:
   - Via OAuth/login: `maki auth login <provider>` (e.g. `openai`, `copilot`)
   - Or via API key environment variables (e.g. `MISTRAL_API_KEY` from [Mistral AI](https://mistral.ai), `OPENAI_API_KEY`, `GEMINI_API_KEY`, `DEEPSEEK_API_KEY`, `OPENROUTER_API_KEY`, `ZHIPU_API_KEY`, `OLLAMA_HOST`, or custom endpoints in `~/.config/maki/providers.toml`).
3. Ensure none of your chosen models are blocked by `provider.allowed_models` or `provider.excluded_models` in `~/.config/maki/init.lua`.

> `triad_start` validates all active `provider/model-id` specs upfront before running Stage 1, so typos or unauthenticated providers fail immediately at zero token cost.

---

## Installation

> **Important for ACP-only users (Zed / JetBrains):**
> Maki only displays interactive `maki.pack.add` install and permission-approval prompts in its terminal TUI (`maki`). When running headless under `maki acp`, an unapproved managed package logs a startup warning and is skipped.
>
> - **Option A (Manual `site/pack` install)** works immediately in `maki acp` with **no TUI step required**.
> - **Option B (`maki.pack.add`)** is managed via `pack-lock.json` and `/packupdate`, and just requires launching `maki` once in a terminal to approve the package and its `plugin.toml` permissions.

### Step 1: Install the Maki Plugin

#### Option A: Manual Package Install (Recommended for ACP-Only Setups)

Clone directly into Maki's manual `start` package directory (Maki trusts manually placed packages automatically and grants the permissions listed in `plugin.toml`):

**Linux / macOS:**

```bash
mkdir -p ~/.local/share/maki/site/pack/local/start
git clone https://github.com/MatejLach/maki-triad.git \
  ~/.local/share/maki/site/pack/local/start/maki-triad
```

**Windows (PowerShell):**

```powershell
New-Item -ItemType Directory -Force "$env:APPDATA\maki\site\pack\local\start" | Out-Null
git clone https://github.com/MatejLach/maki-triad.git `
  "$env:APPDATA\maki\site\pack\local\start\maki-triad"
```

To update later, run `git -C ~/.local/share/maki/site/pack/local/start/maki-triad pull`.

#### Option B: Managed Install via `maki.pack.add`

Add `maki-triad` to your global `~/.config/maki/init.lua` (Windows: `%APPDATA%\maki\init.lua`):

```lua
maki.pack.add({
  "https://github.com/MatejLach/maki-triad",
})
```

Then run `maki` **once** in a regular terminal to confirm the install and approve `plugin.toml` permissions. After that, `maki acp` loads it automatically in Zed and JetBrains. Update anytime from the TUI with `/packupdate maki-triad`.

---

### Step 2: Install the ACP Slash Command & Skill

Maki does not expose Lua-registered slash commands over ACP yet, but it **does** expose custom Markdown commands (`commands/*.md`) and skills (`skills/*/SKILL.md`) over ACP. Installing both gives you `/user:triad` right in Zed's and JetBrains' `/` command palette and ensures the outer orchestrator model follows the checkpoint protocol reliably.

#### Global Install (available in every project)

**If you used Option A (Manual Install) — Linux / macOS:**

```bash
mkdir -p ~/.config/maki/commands ~/.config/maki/skills
ln -sf ~/.local/share/maki/site/pack/local/start/maki-triad/commands/triad.md \
  ~/.config/maki/commands/triad.md
ln -sfn ~/.local/share/maki/site/pack/local/start/maki-triad/skills/maki-triad \
  ~/.config/maki/skills/maki-triad
```

**If you used Option A (Manual Install) — Windows (PowerShell):**

```powershell
New-Item -ItemType Directory -Force "$env:APPDATA\maki\commands", "$env:APPDATA\maki\skills\maki-triad" | Out-Null
Copy-Item "$env:APPDATA\maki\site\pack\local\start\maki-triad\commands\triad.md" `
  "$env:APPDATA\maki\commands\triad.md"
Copy-Item "$env:APPDATA\maki\site\pack\local\start\maki-triad\skills\maki-triad\SKILL.md" `
  "$env:APPDATA\maki\skills\maki-triad\SKILL.md"
```

**If you used Option B (`maki.pack.add`) — Linux / macOS:**

Managed checkouts live under versioned commit directories (`~/.local/share/maki/site/pack/core/maki-triad/<commit>/`), so copy the two Markdown files instead of symlinking to a commit folder:

```bash
mkdir -p ~/.config/maki/commands ~/.config/maki/skills/maki-triad
curl -fsSL https://raw.githubusercontent.com/MatejLach/maki-triad/main/commands/triad.md \
  -o ~/.config/maki/commands/triad.md
curl -fsSL https://raw.githubusercontent.com/MatejLach/maki-triad/main/skills/maki-triad/SKILL.md \
  -o ~/.config/maki/skills/maki-triad/SKILL.md
```

#### Project-Only Install (optional)

To scope the command (`/project:triad`) and skill to a single repository instead, place them at:

- `<repo>/.maki/commands/triad.md`
- `<repo>/.maki/skills/maki-triad/SKILL.md`

---

## Configuration

Add the `plugins["maki-triad"]` block to `~/.config/maki/init.lua` (Windows: `%APPDATA%\maki\init.lua`).

### 3-Model Triad Configuration

When all 3 models (`architect_model`, `implementer_model`, `reviewer_model`) are configured, `maki-triad` automatically runs in **3-model Triad mode**:

```lua
maki.setup({
  -- IMPORTANT for ACP workflows with a small outer model:
  -- Maki clamps every subagent's thinking level to the parent session's thinking
  -- ceiling. Setting "adaptive" (or "high") here allows Model 1 to use deep
  -- thinking while Models 2 & 3 use lower/off thinking levels below.
  always_thinking = "adaptive",

  plugins = {
    ["maki-triad"] = {
      -- Each can be a different provider ("provider/model-id")
      architect_model = "mistral/mistral-large-latest", -- Model 1: deep research + senior review (https://mistral.ai)
      implementer_model = "deepseek/deepseek-chat",     -- Model 2: implementation + refinements
      reviewer_model = "google/gemini-2.5-flash",       -- Model 3: initial peer review

      -- Optional per-role thinking levels ("off"|"adaptive"|"minimal"|"low"|"medium"|"high"|"xhigh"|"max"|"<token budget>")
      architect_thinking = "high",
      implementer_thinking = "low",
      reviewer_thinking = "medium",

      -- Optional checkpoint & artifact settings
      interaction = "auto",        -- "auto" (ACP question form if supported, else chat) | "question" | "chat"
      pause_after_plan = false,    -- true: review/edit Stage 1's plan before editing files
      auto_initial_review = true,  -- true: automatically run the reviewer right after implementation
      max_diff_bytes = 65536,      -- cap inline git diff in review prompts (reviewers still have read/grep/index)
      -- save_artifacts_dir = ".maki/triad", -- optional: also write plan & reviews into the workspace so you can open them in editor tabs
    },
  },
})
```

### 2-Model Duo Configuration (Optional)

If you only want **2 models**—**one Researcher + Implementer** and **one Reviewer**—simply omit `architect_model` (or omit `implementer_model`) and provide `reviewer_model`:

```lua
maki.setup({
  always_thinking = "adaptive",

  plugins = {
    ["maki-triad"] = {
      -- With only 2 models set, mode = "auto" automatically uses 2-model Duo mode:
      implementer_model = "deepseek/deepseek-chat",     -- Model 1: research & plan -> implement -> refine
      reviewer_model = "mistral/mistral-large-latest",  -- Model 2: independent diff review (https://mistral.ai)

      implementer_thinking = "medium",
      reviewer_thinking = "high",
      interaction = "auto",
    },
  },
})
```

*(You can also keep all 3 defaults configured globally and switch to 2-model mode for a specific project via `mode = "duo"` in `.maki/init.lua`, or for a single run via `mode=duo` in your `/user:triad` prompt.)*

> **Note on `maki.pack.add` with a custom `load` hook:** If you prefer passing config directly inside `maki.pack.add` instead of `plugins["maki-triad"]`, `require("maki_triad").setup(opts)` accepts both flat keys (`architect_model`, ...) and nested tables (`models = { architect = ..., implementer = ..., reviewer = ... }`, `thinking = { ... }`, `mcp = { ... }`).

### Multi-Provider Setup Examples

Any provider configured in Maki (`mistral` via [Mistral AI](https://mistral.ai), `openai`, `google`, `deepseek`, `openrouter`, `zai`, `copilot`, `ollama`, `llamacpp`, custom `providers.toml` endpoints) can fill any role:

| Role | Cloud Trio (3-Model) | Hybrid Local (3-Model) | 2-Model Duo |
| --- | --- | --- | --- |
| **Architect** (`architect_model`) | `mistral/mistral-large-latest` | `openai/gpt-5.4` | _(omitted)_ |
| **Implementer** (`implementer_model`) | `deepseek/deepseek-chat` | `ollama/qwen2.5-coder:32b` | `deepseek/deepseek-chat` *(also researches)* |
| **Reviewer** (`reviewer_model`) | `google/gemini-2.5-flash` | `mistral/devstral-small` | `mistral/mistral-large-latest` |

### Per-Project Overrides

You can override any option for a single repository in `<repo>/.maki/init.lua`:

```lua
maki.setup({
  plugins = {
    ["maki-triad"] = {
      implementer_model = "mistral/devstral-small",
      pause_after_plan = true,
      save_artifacts_dir = ".maki/triad",
    },
  },
})
```

Because `maki acp` never shows interactive folder-trust prompts, trust the repository once so `.maki/init.lua` loads over ACP:

```bash
cd /path/to/your/repo
maki trust add
```

(Or add a matching glob under `trust = { paths = { "~/code/*" } }` in your global `~/.config/maki/init.lua`.)

### All Configuration Options

| Option | Type | Default | Description |
| --- | --- | --- | --- |
| `mode` | `string` | `"auto"` | `"auto"` (3-model `triad` if all 3 models are set; 2-model `duo` if `reviewer_model` + one of `implementer_model`/`architect_model` is set), `"triad"`, or `"duo"`. |
| `architect_model` | `string` | `nil` | Model 1 (`provider/model-id`) in 3-model mode (research, outline, senior review); in 2-model mode, optional alias for the researcher+implementer if `implementer_model` is omitted. |
| `implementer_model` | `string` | `nil` | Model 2 (`provider/model-id`) in 3-model mode, or Model 1 (researcher+implementer) in 2-model mode. |
| `reviewer_model` | `string` | `nil` | Reviewer (`provider/model-id`): Model 3 (peer reviewer) in 3-model mode, or Model 2 (reviewer) in 2-model mode. |
| `architect_thinking` | `string` | `nil` | Optional thinking level or token budget for Model 1. |
| `implementer_thinking` | `string` | `nil` | Optional thinking level or token budget for the implementer (or researcher+implementer in 2-model mode). |
| `reviewer_thinking` | `string` | `nil` | Optional thinking level or token budget for the reviewer. |
| `interaction` | `string` | `"auto"` | `"auto"` (native ACP `question` form when supported, else chat pause), `"question"`, or `"chat"`. |
| `pause_after_plan` | `boolean` | `false` | Pause after Stage 1's research/outline for approval or plan revision before editing files. |
| `auto_initial_review` | `boolean` | `true` | Automatically run the reviewer immediately after initial implementation finishes. |
| `include_mcp_architect` | `boolean` | `false` | Expose session MCP tools to the architect (or researcher+implementer in 2-model mode). |
| `include_mcp_implementer` | `boolean` | `false` | Expose session MCP tools to the implementer. |
| `include_mcp_reviewer` | `boolean` | `false` | Expose session MCP tools to the reviewer. |
| `max_diff_bytes` | `integer` | `65536` | Max bytes of inline `git diff` + new untracked files embedded in review prompts (min `4096`). |
| `save_artifacts_dir` | `string` | `nil` | Optional workspace-relative directory (e.g. `".maki/triad"`) to mirror Markdown plan & review files. |
| `forward_session_images` | `boolean` | `true` | Automatically extract images pasted in the outer chat session into Maki's session data dir so vision-capable subagents can inspect them via `view_image`. |

---

## Editor Setup (Zed & JetBrains over ACP)

### Zed (`~/.config/zed/settings.json`)

Pick a **fast, cheap model** as the outer session model in Zed—it only invokes `triad_start` / `triad_step` and displays saved reviews while the 3 configured models do all the work:

```json
{
  "agent_servers": {
    "Maki": {
      "type": "custom",
      "command": "maki",
      "args": ["acp"],
      "default_config_options": {
        "model": "google/gemini-2.5-flash"
      },
      "env": {}
    }
  }
}
```

### JetBrains IDEs (IntelliJ IDEA, RustRover, PyCharm, WebStorm, GoLand, etc.)

Configure Maki as an ACP agent running:

- **Command:** `maki` (or full path, e.g. `~/.local/bin/maki`)
- **Arguments:** `["acp"]`
- **Model dropdown:** Pick a fast/cheap model for the outer session; `maki-triad` automatically routes Stages 1–6 to your 3 configured models.

### Verify Your Setup

Open a Maki ACP thread in Zed or JetBrains and check two things:

1. Type `/` in the prompt box — **`/user:triad`** should appear in autocomplete.
2. Ask `Check triad_status` — Maki should call `triad_status` and reply that no workflow is active yet (confirming the Lua plugin loaded cleanly).

---

## How to Invoke & Use It

### Starting a Workflow

#### 1. Using the ACP Slash Command (recommended)

```text
/user:triad Add OAuth2 PKCE refresh token rotation to the auth service, preserving backwards compatibility with existing session cookies
```

*(If you installed the command per-project under `.maki/commands/triad.md`, use `/project:triad ...`.)*

#### 2. Natural Language (works without the slash command)

```text
Use the Triad workflow to fix the deadlocks in the job scheduler and add regression tests.
```

#### 3. With Per-Run Overrides

Override the mode (`triad` or `duo`), models, thinking levels, or flags for a single run directly in your prompt:

```text
/user:triad Refactor the SQLite migration runner (pause_after_plan=true, architect_model=openai/gpt-5.4, implementer_model=ollama/qwen2.5-coder:32b, reviewer_model=mistral/devstral-small)
```

Or run a lighter **2-model Duo** pass (one researcher + implementer, one reviewer) even when 3 defaults are configured:

```text
/user:triad Add CSV export for usage reports (mode=duo, implementer_model=deepseek/deepseek-chat, reviewer_model=mistral/mistral-large-latest)
```

While the implementer runs, any file edits or shell commands requiring approval appear as normal permission prompts in Zed/JetBrains prefixed with `triad:implementer (<provider/model>)` (or `duo:implementer (<provider/model>)`).

#### 4. Screenshots & Pasted Images

When you paste screenshot(s) in Zed/JetBrains chat (either in the same message as `/user:triad` or in an earlier turn of the same thread, or even mid-workflow before a refinement pass):

- `triad_start` and `triad_step` automatically extract the pasted image(s) into Maki's per-session plugin data directory (`~/.local/state/maki/sessions/data/<session>/maki-triad/attachments/`, keeping your Git working tree clean and compatible with `maki-acp-sandbox`).
- Every Triad/Duo subagent whose configured model has vision enabled in Maki automatically receives instructions to inspect the image(s) via Maki's built-in `view_image` tool (with zero extra permission prompts).
- Resumed checkpoints only ask the subagent to view *newly* pasted images; any text-only subagent model automatically falls back to the written task/plan description without attempting to call `view_image`.
- You can also pass explicit image file paths via `images = { "docs/mockup.png" }`, or disable automatic outer-chat extraction per run with `include_session_images = false` (or globally with `forward_session_images = false`).

---

### Checkpoint 1: After Model 3's Initial Peer Review

By default (`pause_after_plan = false`, `auto_initial_review = true`), the workflow automatically steps through three separate tool cards—**`triad_start` (Model 1 Research/Plan) → `triad_step("implement")` (Model 2 Implement) → `triad_step("peer_review")` (Model 3 Peer Review)**—posting a brief live progress update and full per-stage command/tool trace after each model finishes, and then displays Model 3's full review verbatim in Markdown along with the changed file list and per-model token usage.

- **If your editor supports ACP form elicitation** (or in Maki TUI), a native 2-field form pops up right beneath the review:
  1. **Decision** — pick one of:
     - `Send review as-is -> Senior review (Recommended)`
     - `Send review + my notes -> Senior review`
     - `Send only my own review -> Senior review`
     - `Refine & re-review with Model 3 first`
     - `Skip refinement -> Go straight to Model 1 review`
     - `Accept as done / Stop`
  2. **Notes** — optional free-text box for your additions, overrides, or custom review.
- **If your editor does not support elicitation** (or if you set `interaction = "chat"`, **or if you dismiss/cancel the form** so you can inspect diffs in your IDE tabs and write a multi-line review), the turn ends cleanly and you simply reply in normal chat:
  - `"Send Model 3's review to Model 2 as-is."`
  - `"Send Model 3's review plus this note: keep AuthError::Expired unchanged for public API compatibility."`
  - `"Ignore Model 3's review. Tell Model 2 to split verify_pkce into its own module and add a test for empty verifiers."`
  - `"Skip refinement and send straight to Model 1 for senior review."`

When you send feedback to Model 2, `maki-triad` **resumes Model 2's saved checkpoint**, feeds Model 3's exact verbatim review (and/or your notes), and then **resumes Model 1's Stage 1 research checkpoint** to perform the senior review on the updated diff.

---

### Checkpoint 2: After Model 1's Senior Review

Model 1 reviews the semi-final `git diff` and modified files with full memory of its original research & outline, and returns its senior review verbatim.

Again, you decide via the native ACP form or a plain chat reply:

- `"Send Model 1's review as-is to Model 2."` -> Model 2 resumes its checkpoint and applies final fixes.
- `"Send Model 1's review + tell Model 2 to skip item #3."` -> Model 2 applies verbatim review + your override.
- `"Write my own message to Model 2: only fix the constant-time comparison in src/pkce.rs:18 and re-run cargo test."` -> Model 2 receives only your message.
- `"Send to Model 2 and have Model 1 re-review afterward."` -> Runs another Model 2 → Model 1 verification loop.
- `"Looks good, accept as done — don't send to Model 2."` -> Completes the workflow immediately without calling Model 2.

---

### Optional Plan Pause (`pause_after_plan = true`)

When `pause_after_plan = true` (in `init.lua` or passed in your prompt), `triad_start` stops right after Stage 1 and shows Model 1's full research & implementation outline before Model 2 touches any file. You can:

1. **Approve & start implementation** (optionally with extra notes for Model 2) -> runs Model 2 → Model 3.
2. **Revise plan with Model 1** -> resumes Model 1's checkpoint with your feedback and returns an updated outline.
3. **Cancel workflow** -> stops cleanly with zero files modified.

---

### Repeatable Review Loops

Nothing locks you into a single pass:

- At **Checkpoint 1**, choose **Refine & re-review with Model 3 first** (`refine_and_peer_review`) to iterate cheaply between Model 2 and Model 3 as many times as you like before invoking Model 1.
- At **Checkpoint 2**, choose **Refine & re-review with Model 1** (`refine_and_re_senior_review`) to have Model 1 verify Model 2's final fixes.
- Even after final refinement (`AWAITING_FINAL_CONFIRM`), you can ask Maki to run another `peer_review`, another `senior_review`, or send one more tweak to Model 2 before finishing.

---

### Inspecting Status & Saved Artifacts

- Ask `"Show triad status"` (calls `triad_status`) to see the current stage, active models, checkpoint flags, completed stage timeline, token/turn/duration table across all providers, and saved artifact paths.
- Ask `"Show the saved plan verbatim"`, `"Show the peer review again"`, or `"Show all triad commands/activity"` (calls `triad_status({ artifact = "plan" | "implementation" | "peer_review" | "senior_review" | "activity" })`).
- If you set `save_artifacts_dir = ".maki/triad"` in `init.lua`, every stage also mirrors its Markdown output (`01-plan-r1.md`, `02-implementation-r1.md`, `03-peer-review-r1.md`, `04-refinement-r2.md`, `05-senior-review-r1.md`) directly into `.maki/triad/` so you can open them side-by-side in Zed or JetBrains tabs. (Add `.maki/triad/` to `.gitignore` if you don't want them tracked.)

---

### Recovering from Errors or Cancellations

If a provider returns a 503/rate-limit error or you hit Cancel mid-stage, all earlier stages and checkpoints remain safely saved on disk. Simply tell Maki:

```text
Retry the failed Triad stage
```

Maki calls `triad_step({ action = "retry" })`, which resumes directly from the failed stage (e.g. re-running only Model 3 if Model 3 failed, without repeating Model 1 or Model 2). You can even pass a one-step model override if a provider is having an outage:

```text
Retry the failed Triad stage using openai/gpt-5.4-mini instead
```

---

## Tools, Actions & Permissions Reference

### Registered Tools (`main` audience only — subagents never see them)

| Tool | Purpose |
| --- | --- |
| `triad_start` | Validate active models, snapshot git baseline, run Stage 1 (Research & Plan) with full command trace, and return either a plan gate (`pause_after_plan = true`) or an Auto-Advance handoff to `implement`. |
| `triad_step` | Run one model stage (`implement`, `peer_review`, `senior_review`, or refinement with Auto-Advance handoff), retry a failed stage, complete, or cancel. |
| `triad_status` | Show current stage, models, checkpoint status, completed stage timeline, usage table, and artifact paths — or read a saved artifact verbatim (including `activity`). |

### `triad_step` Actions

| Action | Behavior |
| --- | --- |
| `implement` | Run Stage 2 initial implementation on the implementer model, then auto-hand off to `peer_review` (when `auto_initial_review = true`). |
| `approve_plan` | From plan gate: launch Stage 2 initial implementation (accepts optional `user_feedback` notes) and auto-hand off to `peer_review`. |
| `revise_plan` | From plan gate: resume Model 1 with `user_feedback` to revise the research/plan. |
| `refine_and_senior_review` | Resume Model 2 with peer review / user feedback, then auto-hand off to `senior_review`. |
| `refine_and_peer_review` | Resume the implementer with feedback, then auto-hand off to `peer_review`. |
| `senior_review` | Send current workspace diff directly to Model 1 (resumed from research checkpoint) for Senior Review. |
| `peer_review` | Run or re-run the reviewer model on the current workspace diff. |
| `refine_final` | Resume the implementer with senior/peer review or user message for final fixes, then confirm completion. |
| `refine_and_re_senior_review` | Resume Model 2 with senior review / user feedback, then auto-hand off to `senior_review`. |
| `retry` | Resume from the last failed/cancelled stage without repeating completed stages. |
| `complete` | Accept current workspace changes and mark the workflow complete. |
| `cancel` | Stop the workflow without modifying files or making further model calls. |

**`feedback_mode` values (for refine actions):**

- `review_only` — forward the exact saved Model 3 or Model 1 review verbatim.
- `review_plus_user` — forward the exact saved review plus your `user_feedback` (your instructions take precedence if anything conflicts).
- `user_only` — discard the model's review and send only your `user_feedback` to Model 2.

### `plugin.toml` Permissions

`maki-triad` requests the same permission set as Maki's bundled `task` plugin (`fs_read`, `fs_write`, `net`, `run`, `env`, `agent`, `session_read`, `session_write`, `session_settings`). Maki enforces delegated reach: a plugin must hold every permission used by the tools it hands to `research_sub` and `general_sub` subagents (including `batch` and `code_execution`), plus `fs_read`/`fs_write`/`session_read` for checkpoint files and `run` for `git status`/`git diff`. Every edit or shell command Model 2 runs still obeys your normal Maki permission rules and ACP prompts.

---

## Troubleshooting

- **`/user:triad` does not show up in Zed/JetBrains `/` autocomplete:**
  Make sure you completed [Step 2](#step-2-install-the-acp-slash-command--skill) and placed `triad.md` in `~/.config/maki/commands/triad.md` (or `.maki/commands/triad.md`), then start a new ACP thread (and ensure `maki acp` is not started with `--no-commands`).
- **Plugin is ignored when running `maki acp`:**
  If you installed via `maki.pack.add`, run `maki` once in a terminal to approve `plugin.toml` permissions—ACP never shows startup package-approval prompts. Alternatively, use [Option A (Manual Package Install)](#option-a-manual-package-install-recommended-for-acp-only-setups).
- **Model 1 isn't using extended thinking:**
  Maki caps subagent thinking to the parent session's thinking ceiling. Set `always_thinking = "adaptive"` (or `"high"`) in `~/.config/maki/init.lua` and configure per-role `architect_thinking` / `implementer_thinking` / `reviewer_thinking`.
- **`Invalid Model X "provider/model"` error at `triad_start`:**
  Verify the exact spec format (`provider/model-id`), check that you are logged in (`maki auth login <provider>` or API key env var is visible to the editor's environment), and check `provider.allowed_models` / `provider.excluded_models`.
- **Project `.maki/init.lua` model overrides are ignored over ACP:**
  Run `maki trust add` inside the project directory once (or add it to `trust.paths` in global `~/.config/maki/init.lua`).
- **Inspecting plugin logs:**
  Check `~/.local/logs/maki/maki.log` (run with `MAKI_LOG=debug` or `maki --no-jit acp` for full Lua backtraces).

---

## Development & Testing

```text
maki-triad/
├── plugin.toml                     # Manifest & permissions
├── plugin/maki-triad.lua           # Package entrypoint
├── lua/
│   ├── maki_triad.lua              # Public setup(), tool registrations, prompt hint
│   └── maki_triad/
│       ├── config.lua              # Option specs, validation & per-run override merging
│       ├── state.lua               # Persistent state, checkpoints & artifact mirroring
│       ├── git.lua                 # Baseline snapshot & ground-truth diff collector
│       ├── prompts.lua             # Prompt builders for Model 1, Model 2, Model 3
│       ├── runner.lua              # Multi-provider subagent runner & checkpoint resume
│       ├── format.lua              # ACP elicitation / chat-fallback directives & tables
│       └── engine.lua              # Deterministic state machine & retry recovery
├── commands/triad.md               # ACP custom slash command (/user:triad)
├── skills/maki-triad/SKILL.md      # Orchestrator skill playbook
└── tests/spec.lua                  # Unit & integration test suite
```

Run the test suite with Lua 5.4:

```bash
lua5.4 tests/spec.lua
```

## License

MIT — see [LICENSE](LICENSE).
