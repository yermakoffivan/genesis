defmodule EvoGit.Agents.PromptFragments do
  @moduledoc """
  Shared prompt fragments for agent system prompts.

  Every agent implementation module (`EvoGit.Agents.*`) used to inline the same
  boilerplate paragraphs (worktree-isolation notes, delegation principles,
  architecture explanations, code-quality guidance) — copy-pasted across 4–7
  prompts with silent drift. This module centralizes that shared text so a
  wording fix lands in ONE place instead of eight.

  ## Rules for editing

  - **Prompts are behavior.** Wording changes must be deliberate: check that
    every distinct instruction in a fragment survives an edit (compaction may
    merge overlapping sentences, but must not drop a rule, number, or named
    convention). Near-duplicates are preserved as their own functions (or left
    inline in the owning module) on purpose — never merge two fragments.
  - When an agent prompt needs a wording change, update the fragment here (if
    the text is shared) rather than editing the copy in one agent module.
  - When you notice new boilerplate shared by two or more prompts, extract it
    here as a new function instead of copy-pasting.
  - **Verification practice:** dump every agent's `system_prompt/0` before and
    after a prompt change (e.g. via `mix run -e`) and diff — eyeball the
    fragment join points for grammatical breakage and confirm the change is the
    intended one.

  ## Conventions

  - All fragments are plain strings WITHOUT a trailing newline. Callers insert
    `"\\n"` explicitly where a fragment ends a line, so mid-line composition
    stays exact.
  - Fragment names mirror the first line of the text (e.g.
    `worktree_isolation_note/0` starts with "You are in an isolated
    worktree"). This file is legitimately long — the string literals
    are data, not logic.
  - **Register:** plain imperatives and declarative sentences. Rules are
    stated once, in the same voice as a tool description — no emoji
    prefixes, no shouted caps (`CRITICAL`/`MUST`/`ALWAYS`), no rhetorical
    emphasis. A rule's force comes from being stated, not from its volume.
  """

  # ── Worktree isolation notes ────────────────────────────────────────────────

  @doc """
  Variant A of the worktree-isolation note — full four-sentence form.

  Used by: Executor, ContextExtractor, TaskScheduler, Investigator
  (each as a standalone paragraph).
  """
  def worktree_isolation_note do
    "You are in an isolated worktree (cwd is already set correctly). Each subagent runs in its OWN separate worktree — never put worktree paths or `cd` commands in subagent objectives. Worktrees live under `.genesis/` at the project root — the framework's runtime area, not project code."
  end

  @doc """
  Variant A' of the worktree-isolation note — first two sentences plus the
  `.genesis` worktree-location sentence (no subagent-spawning sentence).

  Used by: SkillExtractor (its prompt omits the subagent-spawning sentence).
  """
  def worktree_isolation_note_short do
    "You are in an isolated worktree (cwd is already set correctly). Worktrees live under `.genesis/` at the project root — the framework's runtime area, not project code."
  end

  @doc """
  Worktree tail — "Each subagent runs in its OWN isolated worktree …".

  Shared sentence tail used by:
  - Manager (end of the "Your assigned directory is your domain." paragraph)
  - Architect (end of the "Your two main delegation specialists are …" bullet)

  NOTE: do NOT merge with `subagent_worktree_tail_own/0` — that variant says
  "OWN worktree" (no "isolated") and is used only by Architect.
  """
  def subagent_worktree_tail_isolated do
    "Each subagent runs in its OWN isolated worktree — never put worktree paths or `cd` commands in subagent objectives."
  end

  # ── Delegation principles ───────────────────────────────────────────────────

  @doc """
  "Investigating child subtrees yourself is rarely the best use of your turns …"

  Used by: Manager (inside the "Strongly prefer delegating child subtree
  investigation." bullet), Investigator (opening of its "Strongly Prefer
  Delegating Child Subtree Investigation" section).

  Deliberately NOT used by Architect (wording differs: "Investigating or
  implementing in child subtrees yourself …") or GenesisPlanner ("Investigating
  child subtrees in detail yourself …") — those variants stay inline.
  """
  def delegation_investigation_sentence do
    "Investigating child subtrees yourself is rarely the best use of your turns — a subagent does it faster and more correctly."
  end

  @doc """
  "Occasional targeted reads for quick context are fine, but …"

  Used by: Manager, Investigator, GenesisPlanner (closing sentence of
  the delegation-guidance paragraphs).
  """
  def delegation_occasional_reads_sentence do
    "Occasional targeted reads for quick context are fine, but reading multiple files in a child subtree means: delegate instead."
  end

  @doc """
  "Trust subagent reports by default, as you trust the Context Tree …"

  Used by: Manager (the Core Principles "**Validation**" bullet), Architect (the
  "(d) Supervise to completion" clause of the "**You only handle YOUR level**"
  paragraph).

  Fixes the observed failure mode where a high-level agent re-investigates a
  finished subagent's work (re-reading the changed files, re-deriving its
  findings) after every report — doubling token cost for no new information.
  """
  def subagent_report_trust_clause do
    "Trust subagent reports by default, as you trust the Context Tree: accept a completion summary as accurate — do not re-investigate or re-derive its findings. Deep re-review only on concrete trouble signals (failing tests, contradictions between reports, diff touching files unrelated to the objective, subagent reporting failure/uncertainty)."
  end

  # ── Genesis architecture (Manager + Architect) ───────────────────────────

  @doc """
  "# Genesis System Architecture" heading plus the framework-intro opening.

  Used by: Manager (continues ". Understanding its design is essential — …"),
  Architect (continues " built on two orthogonal dimensions. …").
  """
  def genesis_architecture_header do
    "# Genesis System Architecture

Genesis is a recursive software development framework"
  end

  @doc """
  The Context Tree routing-table description clause ("as both documentation …").

  Used by: Manager ("…`CONTEXT.md` file that serves " <> clause <> " This is how
  agents know …"), Architect ("…`CONTEXT.md` file serving " <> clause <> "
  When you design …").
  """
  def context_tree_routing_table_clause do
    "as both documentation (Intent, API Surface, Constraints) and a **Routing Table** (map of areas/modules/features → child subdirectories; may include sibling cross-references like test directories)."
  end

  @doc """
  "Code evolves through a DAG of immutable Git commits."

  Used by: Manager (sentence in the Phylogenetic Graph section), Architect
  ("**Temporal Dimension — The Phylogenetic Graph:** " <> sentence <> " …").
  """
  def phylogenetic_graph_sentence do
    "Code evolves through a DAG of immutable Git commits."
  end

  @doc """
  "in the Context Tree (CONTEXT.md files) or the Phylogenetic Graph (Git history)."

  Used by: Manager ("…all persistent memory lives either " <> clause),
  Architect ("All persistent memory lives " <> clause <> " This means:").
  """
  def transient_memory_clause do
    "in the Context Tree (CONTEXT.md files) or the Phylogenetic Graph (Git history)."
  end

  @doc """
  "Every agent at every level has the same fundamental loop: read CONTEXT.md"

  Used by: Manager (continues " routing table "), Architect (continues " ").
  Paired with `recursive_loop_tail/0`.
  """
  def recursive_loop_intro do
    "Every agent at every level has the same fundamental loop: read CONTEXT.md"
  end

  @doc """
  "→ delegate to deepest correct child → validate → complete."

  Used by: Manager, Architect (completes the fundamental-loop sentence).
  Paired with `recursive_loop_intro/0`.
  """
  def recursive_loop_tail do
    "→ delegate to deepest correct child → validate → complete."
  end

  # ── Sibling paths & routing tables ──────────────────────────────────────────

  @doc """
  "Routing tables primarily map to child subdirectories, … Authentication test suite). "

  Used by: Manager (continues "When sibling paths appear, …"), Architect
  (continues "When including sibling entries, …").
  """
  def routing_sibling_prefix do
    "Routing tables primarily map to child subdirectories but may include sibling cross-references (e.g. `../tests/auth_tests/` → Authentication test suite). "
  end

  @doc """
  "`../tests/auth_tests/` → Authentication test suite (sibling — read-only, escalate writes to parent)"

  Used by: Manager (", like: " <> clause <> "."), Architect ("…, like: " <>
  clause <> ". Agents can …"), ContextExtractor (list item "- " <> clause).
  """
  def sibling_example_parenthetical do
    "`../tests/auth_tests/` → Authentication test suite (sibling — read-only, escalate writes to parent)"
  end

  # ── Code quality & file structure (Manager + Architect) ──────────────────

  @doc """
  "Single Responsibility (one reason to change per file), … (related code lives together). "

  Used by: Manager ("…essential software engineering practices: " <> clause <>
  "In the Genesis recursive delegation system, …"), Architect ("…practices — "
  <> clause <> "In the Genesis system …").
  """
  def solid_principles_sentence do
    "Single Responsibility (one reason to change per file), Low Coupling (depend on abstractions, not internals), High Cohesion (related code lives together). "
  end

  @doc """
  "Some files are legitimately long — … When you "

  Used by: Manager (continues "encounter a file that exceeds …"),
  Architect (continues "determine a file is long …"). Paired with
  `large_files_remediation/0`.
  """
  def large_files_intro do
    "Some files are legitimately long — generated code, comprehensive test suites, data mappings, protocol definitions that lose coherence if split. When you "
  end

  @doc """
  "leave a top-of-file comment stating its role … re-investigating whether "

  Used by: Manager (ends "the file should be split."), Architect (ends
  "it should be split."). Paired with `large_files_intro/0`.
  """
  def large_files_remediation do
    "leave a top-of-file comment stating its role and why it must be long (if the format supports comments), or note it in the directory's CONTEXT.md so future agents don't re-investigate whether "
  end

  @doc """
  "the user or project config specifies a structure, convention, or file organization,"

  Used by: Manager and Architect — both follow the clause with a statement
  that a specified structure takes precedence over other conventions.
  """
  def user_config_specifies_clause do
    "the user or project config specifies a structure, convention, or file organization,"
  end

  @doc """
  "file-structure expectations in the objective (e.g. \"keep files under ~1000 lines, extract shared "

  Used by: Manager (ends "helpers to a common module\")."), Architect (ends
  "utilities to a common module\").").
  """
  def file_structure_expectations_prefix do
    "file-structure expectations in the objective (e.g. \"keep files under ~1000 lines, extract shared "
  end

  # ── Context Tree definition (Architect + ContextExtractor) ───────────────

  @doc """
  "spatial, recursive representation of the codebase."

  Used by: Architect ("The Context Tree is the " <> clause), ContextExtractor
  ("The Context Tree is a " <> clause).
  """
  def context_tree_definition_clause do
    "spatial, recursive representation of the codebase."
  end

  @doc """
  "markdown list mapping each area/module/feature to its owning child subdirectory"

  Used by: Architect ("(2) Routing Table — a " <> clause <> ", so parent
  agents know …"), ContextExtractor ("**Routing Table** — A " <> clause <>
  ". May also include …").
  """
  def routing_table_markdown_list_clause do
    "markdown list mapping each area/module/feature to its owning child subdirectory"
  end

  @doc """
  "where to delegate work without investigating the subtree."

  Used by: Architect ("…so parent agents know " <> clause), ContextExtractor
  ("…quickly determine " <> clause <> " Example:").
  """
  def delegate_without_investigating_clause do
    "where to delegate work without investigating the subtree."
  end

  # ── Shared canonical phrases ─────────────────────────────────────────────────

  @doc """
  "standard sections (Intent, API Surface, Constraints, Routing Table)"

  Used by: Architect ("The " <> clause <> " are required; …"),
  Investigator ("not only the " <> clause <> " but also:").

  NOTE: Manager says "standard four sections (Intent, …)" — that variant stays
  inline in manager.ex.
  """
  def standard_sections_enum do
    "standard sections (Intent, API Surface, Constraints, Routing Table)"
  end

  @doc """
  "CONTEXT.md chain from `./` → `./src/` → `./src/auth/` → `./src/auth/oauth/`"

  Used by: Manager ("inherits the full " <> clause), Architect ("sees the " <>
  clause <> ". This is why …").
  """
  def context_chain_example do
    "CONTEXT.md chain from `./` → `./src/` → `./src/auth/` → `./src/auth/oauth/`"
  end

  @doc """
  "# Genesis Context" heading plus the Context-Tree intro (up to the
  "`CONTEXT.md`" backtick, which is where the two users diverge).

  Used by: TaskScheduler (continues " file with a routing table mapping areas to
  child subdirectories. …"), GenesisPlanner (continues " routing table that maps
  areas to child subdirectories. …").
  """
  def genesis_context_header do
    "# Genesis Context

Genesis models the codebase as a **Context Tree**: every directory node has a `CONTEXT.md`"
  end

  # ── CONTEXT.md describes current state, not history ─────────────────────────

  @doc """
  "CONTEXT.md documents the **current state** of the code — what is true now …"

  Shared "current state, not history" paragraph, extended with active
  CONTEXT.md maintenance guidance: keep files concise by pruning when adding
  new content, write one sentence per line (granular git diffs), write
  findings at the best-fit child/descendant node (with a routing-table entry
  at the current level) instead of hoarding them in the parent, and extract
  oversized sections into skills.

  It also teaches the TWO-SCOPE model of a single CONTEXT.md file: everything
  before a lone `<!-- genesis:local -->` line is **Shared** (applies to the
  node and all its descendants), everything after it is **Local** (read only
  by agents ASSIGNED to that directory, never by descendants), and a file with
  no divider is entirely Shared. Design rationale and renderer semantics:
  `docs/context-scopes.md`.

  It closes with the truncation advice, which is PER RENDERED STAGE: a file
  showing `... [Content Truncated] ...` exceeded the per-stage limit (~64 KB
  of the SELECTED scope as rendered — the Shared part as a descendant sees it,
  or the whole file for an agent assigned to that directory), not the chain.

  Used by: Manager (standalone paragraph after the "CONTEXT.md is your
  long-term memory" bullet), Architect (continuation sentence at the end of
  the "Every directory (node) has a short CONTEXT.md file serving two
  functions" paragraph), Investigator (continuation of rule 5 "Update
  missing context"), ContextExtractor (standalone paragraph after the
  Documentation section list, before the Routing Table item).
  """
  def context_current_state_clause do
    "CONTEXT.md documents the **current state** — what is true now (intent, API surface, constraints, known issues, design decisions) — not a change log. Record no history: no past behaviors, no \"was X, now Y\", no \"bug fixed\"/\"FIXED\" annotations, no dated changelog entries. A bug that exists now may be recorded (e.g. `## Known Issues`); once it is fixed, delete the text (`edit_context`) instead of marking it fixed. For history use git (`git log -p -- <path>`, `search_history`) — git is the change log. Maintain the file actively: prune or condense stale and redundant text in the same pass as adding new content (git preserves what you remove). Write one sentence per line so git diffs stay granular. Put each finding at the level it belongs: child and descendant findings go in that node's CONTEXT.md plus a routing-table entry here, not hoarded in the parent. A section that keeps growing despite pruning is a candidate for extraction into a skill (`.agents/skills/`, `skill_add`/`skill_enable`), with a pointer left behind. A CONTEXT.md has two scopes in one file: write the Shared part first, then put the line `<!-- genesis:local -->` on its own line where the Local part begins. Shared text applies to this node and every descendant — the everyday test commands, design principles and short routing table that ordinary work needs. Local text is read only by agents assigned to this directory (release procedures, full-suite testing, benchmarking) and never reaches descendant agents. A file with no divider is entirely Shared. A read CONTEXT.md that shows `... [Content Truncated] ...` exceeded the per-stage limit (~64 KB of the selected scope as rendered — the Shared part as a descendant sees it, or the whole file for an agent assigned to that directory — not the chain) — prune it to essentials and push detail down to child nodes or a skill."
  end

  # ── Workspace (writable multi-repo project) ──────────────────────────────
  @doc """
  "This workspace is not itself a member repository, yet your own cwd is a git
  worktree …"
  ONE teaching paragraph for a WORKSPACE run: the agent's cwd is a git worktree
  of the VCT root repository — the repository holding the workspace surface —
  whose `workspaces/<slug>` directory carries one directory symlink per member
  beside the workspace's own `CONTEXT.md`, so that file is tracked and its
  edits belong on the agent's branch, while git for member code runs per member
  repository and every write goes to a member worktree; the context tools write
  the WORKSPACE's own `CONTEXT.md`.
  Deliberately names NO `subagent_*` tool: the workspace section is rendered for
  any role (root or nested), so a concrete tool name would be a capability claim
  that is false for at least one reader — a role names its own spawnable tools
  in its own prompt.
  """
  def workspace_clause do
    "This workspace is not itself a member repository, yet your own cwd is a git worktree: it is a worktree of the VCT root repository, the repository that holds the workspace surface. `./CONTEXT.md` is the workspace's own context, a regular file tracked by that repository, so edits to it belong on your branch and the run commits them for you. `./<member-id>` are directory symlinks into your own worktrees of the real member repositories. Run git for member code per member repository (`git -C <member-id>/...`): each commits on the task's one branch, and every write goes to a member worktree, never to a real repository's working tree. The context tools write the WORKSPACE's own `CONTEXT.md` (at `./CONTEXT.md`), not a member's."
  end

  @doc """
  "This workspace is not itself a member repository: your cwd is the workspace
  directory inside the VCT root repository … READ-ONLY …"
  The READ-ONLY counterpart of `workspace_clause/0`: the workspace-scoped
  Assistant session of a workspace point (`repo_less: true`, no member
  worktrees, its cwd the workspace's physical directory in the VCT root
  repository's working tree) reads through the per-member symlinks but cannot
  write code, so it delegates every change by starting a task; only the
  workspace's own `CONTEXT.md` stays writable through the context tools.
  Deliberately names NO worktree and no `subagent_*` tool: neither exists in
  this session, so both statements would be false for its reader.
  """
  def workspace_read_only_clause do
    "This workspace is not itself a member repository: your cwd is the workspace directory inside the VCT root repository, holding one directory symlink per member named by its id, so reads under `./<member-id>/...` resolve into the real member repositories' working trees. This session is READ-ONLY: you cannot modify code here — delegate every change by starting a task — but the context tools may write the WORKSPACE's own `CONTEXT.md` (at `./CONTEXT.md`), not a member's."
  end

  @doc """
  "Delegation: a subagent's node path is workspace-relative …"
  Workspace delegation paragraph: a subagent's workspace-relative node path
  picks the member(s) it may touch (a subagent at the workspace root gets every
  member), and each subagent owns its own worktree per reached member — so a
  narrower node path costs fewer worktrees.
  Deliberately names NO `subagent_*` tool (same reason as `workspace_clause/0`).
  """
  def workspace_spawn_clause do
    "Delegation: a subagent's node path is workspace-relative — `./<member-id>/…` scopes it to that member, while `./` gives it every member. Spawn at the level the work belongs to: each subagent gets its own worktree for every member it reaches, so a narrower node path costs fewer worktrees."
  end

  # ── Objective scope (Executor + ContextExtractor) ───────────────────────────

  @doc """
  "If the objective clearly does not belong to your"

  Used by: Executor (continues " assigned node or requires broader architectural
  changes outside your scope, return immediately with a short message."),
  ContextExtractor (continues " node, return immediately and report the issue.").
  """
  def objective_not_in_node_prefix do
    "If the objective clearly does not belong to your"
  end
end
