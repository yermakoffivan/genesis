defmodule EvoGit.Agent.ContextBuilder do
  @moduledoc """
  Dynamic context building helpers extracted from `EvoGit.Agent.__using__/1`.

  Builds the context tree, virtual context tree and linked-projects sections
  for the first user prompt, provides XML-like block wrappers for the
  context/objective framing, and handles syncing agent state (context, usage,
  turn, tokens) to ETS.
  Also provides turn-tagging and creation-time timestamp stamping utilities
  for messages in the chat context (timestamps are Unix seconds).

  ## The Virtual Context Tree — teaching the location, not a second chain

  Every prompt carries ONE short `# Virtual Context Tree` section
  (`build_virtual_context_tree_section/1`) naming the `vct:///` point the agent
  works in and that point's physical path; a VIRTUAL NODE additionally gets the
  read-only paragraph (only `write_context`/`edit_context` may change the node's
  own context) and its linked member projects. It is rendered from the RESOLVED
  point (`:vct_point`, else `EvoGit.VCT.link_for_path/1` on `:repo_path`), so it
  says where the agent is without duplicating the CONTEXT.md chain, the linked
  projects table or the tool documentation (`docs/vct-links.md` §7).

  ## The Workspace — a writable multi-repo project

  A WORKSPACE run (the `%EvoGit.Agent.State{}` carries a non-empty
  `:workspace` map, `:workspace_view` and `:member_worktrees`) renders ONE
  `# Workspace` section
  (`build_workspace_section/1`) in the SAME slot as the virtual-tree /
  linked-projects pair, and it REPLACES both: the workspace display name, its
  VCT point, its physical path, the ordered member table (`id`, role, repo path,
  cwd-relative path), the per-member git rule, the role authority statement and
  the delegation clause (wording lives in
  `EvoGit.Agents.PromptFragments.workspace_clause/0` and
  `workspace_spawn_clause/0`). A workspace run never carries `:virtual_node`,
  and `:virtual_node`/`:linked_roots`/`:foreign_repos` render exactly as
  before for every non-workspace run.

  ## `foreign_repos` is a LEGACY input adapter

  `# Linked Projects` (`build_linked_projects_section/1`) is ONE neutral table,
  fed by the funnel `EvoGit.Core.LinkedRoot.for_task/2`: `foreign_repos` is from
  here on a legacy task/config input that contributes roots to the same
  representation as a workspace's members, so a prompt, a read grant and a
  read-only rule are written once and its eventual removal is a deletion
  (`docs/vct-links.md` §8). An empty merged list renders `""`, keeping
  single-repo and repo-less tasks token-neutral.

  ## The runtime-context snapshot carries a CLOCK

  The `<context>…</context>` snapshot (`build_context_block/1`) ends with a
  one-line clock (`build_clock_section/1`) — the current local date/time, e.g.
  `Current local time: 2025-06-14 09:32 (Europe/Berlin)` — so an agent can tell
  how stale a commit, log line or issue is. It is the LAST section (environment
  band last: stable sections first, volatile environment data last).

  Two invariants hold:

    * **Byte-identity of message #1** — the clock is re-rendered into the
      APPENDED refresh message (`build_context_refresh_message/2`), never into
      the system message or the original first user message, so the provider's
      cacheable prefix stays byte-identical across compression cycles.
    * **`:now` test seam** — every section builder reads the clock through a
      `:now` key on its plain-map input (`build_clock_section/1`,
      `build_context_block/1`, `build_context_refresh_message/2`,
      `refresh_first_user_message/2`); a `%DateTime{}`/`%NaiveDateTime{}` pins
      the rendered line exactly, `nil`/absent (the production case) means
      "the real local clock, now".
  """

  alias EvoGit.Agent.BackgroundJobNotice
  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.ForeignRepo
  alias EvoGit.Core.LinkedRoot
  alias EvoGit.Platform
  alias EvoGit.VCT
  alias EvoGit.VCT.Link

  # The zone the clock section falls back to when no local zone name can be
  # resolved — `NaiveDateTime.local_now/1`'s own default (Elixir's "local now").
  @default_time_zone "Etc/UTC"
  # --- Dynamic Context Building ---

  @doc """
  Builds the context tree string for a given node path and repo path.

  Renders through `ContextNode.build_context/3`, handing it the VCT location
  facts the prompt already knows: `virtual:` from `:virtual_node` (a workspace
  point runs with NO worktree) and `vct_point:` from `resolve_vct_point/1` —
  the explicit `:vct_point`, else the point CONTAINING `:repo_path`. A
  non-virtual task with no resolvable point is byte-identical to the 2-arity
  form (`ContextNode`'s own contract).

  A WORKSPACE run also hands over `:workspace`, `:workspace_root` (the
  workspace's physical directory, `workspace["path"]`), `:member_worktrees`
  and `:view_dir` (`:workspace_view`, else `:repo_path`), so the chain renders
  the workspace's own `CONTEXT.md` followed by each reached member's chain read
  from its worktree. Every key is read with `Map.get/2`, so a `%State{}` that
  does not carry the workspace fields renders exactly as before.
  """
  def build_dynamic_context(state) do
    workspace = Map.get(state, :workspace)

    case ContextNode.build_context(
           state.node_path,
           state.repo_path,
           virtual: Map.get(state, :virtual_node) == true,
           vct_point: resolve_vct_point(state),
           workspace: workspace,
           workspace_root: workspace_root(workspace),
           member_worktrees: Map.get(state, :member_worktrees) || %{},
           view_dir: Map.get(state, :workspace_view) || state.repo_path
         ) do
      {:ok, context} -> context
      {:error, _} -> "Current Path: '#{state.node_path}'."
    end
  end

  # The workspace's PHYSICAL directory (where its own CONTEXT.md lives), taken
  # from the workspace facts. `nil` for a non-workspace run.
  defp workspace_root(%{} = workspace), do: Map.get(workspace, "path")
  defp workspace_root(_workspace), do: nil

  # --- Virtual Context Tree (prompt teaching) ---

  # The one-sentence concept EVERY task gets (`docs/vct-links.md` §7): the point
  # is a name, the bytes live at the physical path, a linked project is a
  # symlink inside the node's directory.
  @vct_concept "A `vct:///` point is a LOCATION NAME in the Virtual Context Tree: " <>
                 "a point's bytes live at its physical path, and a linked project " <>
                 "appears as a symlink inside a node's directory."

  # The read-only rule and its ONE exception — rendered for a VIRTUAL NODE only.
  @vct_read_only "This node is READ-ONLY: reading anywhere inside it (including every linked " <>
                   "project) is fine, but every write tool is blocked, and only " <>
                   "`write_context` / `edit_context` may change this node's own context (`CONTEXT.md`)."

  @doc """
  Builds the `# Virtual Context Tree` markdown section of the first user prompt.

  Input: the same plain map `build_context_block/1` receives, reading
  `:vct_point` (`"vct:///…"`, explicit — for a virtual node it is
  `vct:///workspaces/<slug>`), `:repo_path` (the physical path), `:virtual_node`
  (boolean, default `false`), `:linked_roots` (`[%EvoGit.Core.LinkedRoot{}]`, a
  virtual node's resolved member projects) and `:linked_missing` (member point
  strings that resolved to nothing). Pure apart from the TOTAL
  `EvoGit.VCT.link_for_path/1` fallback.

  Degradation (`docs/vct-links.md` §7): when NO point resolves — a repo-less
  task, a dead VCT server, an unlinked repo — the whole section is omitted
  (`""`), never rendered with empty fields. Same empty-string convention as
  `build_authority_section/1`, so the caller's blank-filter drops it.
  """
  @spec build_virtual_context_tree_section(map()) :: String.t()
  def build_virtual_context_tree_section(%{} = state) do
    case resolve_vct_point(state) do
      nil ->
        ""

      point ->
        [
          "# Virtual Context Tree",
          @vct_concept,
          point_line(point, Map.get(state, :repo_path)),
          virtual_read_only_line(Map.get(state, :virtual_node)),
          linked_members_line(Map.get(state, :linked_roots)),
          missing_members_line(Map.get(state, :linked_missing))
        ]
        |> Enum.reject(&blank?/1)
        |> Enum.join("\n\n")
    end
  end

  defp point_line(point, repo_path) when is_binary(repo_path) do
    "This task runs at point `#{point}`, whose physical path is `#{repo_path}`."
  end

  defp point_line(point, _repo_path), do: "This task runs at point `#{point}`."

  defp virtual_read_only_line(true), do: @vct_read_only
  defp virtual_read_only_line(_virtual), do: ""

  # The member roster: each linked project as point + physical path, in the
  # order the execution cluster supplied. Nothing to list → no paragraph.
  defp linked_members_line(roots) when is_list(roots) do
    case Enum.map(roots, &member_line/1) |> Enum.reject(&is_nil/1) do
      [] -> ""
      lines -> "Linked projects:\n" <> Enum.join(lines, "\n")
    end
  end

  defp linked_members_line(_roots), do: ""

  defp member_line(%{root: root} = linked) when is_binary(root) do
    case Map.get(linked, :point) do
      point when is_binary(point) ->
        if blank?(point), do: "- `#{root}`", else: "- `#{point}` — `#{root}`"

      _no_point ->
        "- `#{root}`"
    end
  end

  defp member_line(_linked), do: nil

  # A member that resolved to nothing is REPORTED, never silently dropped.
  defp missing_members_line(points) when is_list(points) do
    case Enum.filter(points, &EvoGit.Util.Strings.present?/1) do
      [] ->
        ""

      present ->
        "Missing linked projects (their link no longer resolves): " <> points_list(present) <> "."
    end
  end

  defp missing_members_line(_points), do: ""

  defp points_list(points) do
    points |> Enum.map(&"`#{&1}`") |> Enum.join(", ")
  end

  # The point this prompt teaches: the EXPLICIT one when given, else the link
  # CONTAINING `:repo_path` (so a subdirectory agent sees its project's point).
  # `EvoGit.VCT.link_for_path/1` is TOTAL (`%Link{} | nil`), so an unlinked or
  # unreachable VCT degrades to `nil` instead of crashing the prompt.
  defp resolve_vct_point(%{} = state) do
    case Map.get(state, :vct_point) do
      point when is_binary(point) ->
        if blank?(point), do: point_for_path(Map.get(state, :repo_path)), else: point

      _absent ->
        point_for_path(Map.get(state, :repo_path))
    end
  end

  defp point_for_path(repo_path) when is_binary(repo_path) do
    case VCT.link_for_path(repo_path) do
      %Link{point: point} when is_binary(point) -> if blank?(point), do: nil, else: point
      _unlinked -> nil
    end
  end

  defp point_for_path(_repo_path), do: nil

  @doc """
  Builds the ONE `# Workspace` section of the first user prompt.

  Rendered for a WORKSPACE run only — the input map carries a non-empty
  `:workspace` facts map (`%{"point", "slug", "name", "description", "path",
  "members" => [%{"id", "role", "name", "path", "point"}]}`, scope-limited to
  the members THIS agent may touch, supplied by the execution cluster) plus the
  optional `:parent_id` used for the role authority statement. It REPLACES both
  `build_virtual_context_tree_section/1` and
  `build_linked_projects_section/1` for a workspace run (a workspace run never
  carries `:virtual_node`).

  Content: the display name, the VCT point, the physical path, the ordered
  member table (`id | role | repo path | cwd-relative path`), the per-member git
  rule and write authority (`EvoGit.Agents.PromptFragments.workspace_clause/0`),
  the ROOT/NESTED authority statement, and the delegation clause
  (`workspace_spawn_clause/0`).

  Returns `""` for a non-workspace run, mirroring
  `build_authority_section/1`'s empty-string convention so the caller's
  blank-filter drops it.
  """
  @spec build_workspace_section(map()) :: String.t()
  def build_workspace_section(%{} = state) do
    case workspace_facts(state) do
      nil ->
        ""

      workspace ->
        [
          "# Workspace",
          workspace_facts_lines(workspace),
          workspace_member_table(workspace),
          EvoGit.Agents.PromptFragments.workspace_clause(),
          workspace_authority_line(Map.get(state, :parent_id)),
          EvoGit.Agents.PromptFragments.workspace_spawn_clause()
        ]
        |> Enum.reject(&blank?/1)
        |> Enum.join("\n\n")
    end
  end

  # A non-empty string-keyed workspace facts map, or `nil` for an ordinary run.
  defp workspace_facts(%{} = state) do
    case Map.get(state, :workspace) do
      %{} = workspace when map_size(workspace) > 0 -> workspace
      _absent -> nil
    end
  end

  # The workspace's identity facts, one per line, omitting whatever is absent.
  defp workspace_facts_lines(workspace) do
    [
      workspace_fact("Name", Map.get(workspace, "name")),
      workspace_fact("VCT point", Map.get(workspace, "point")),
      workspace_fact("Physical path", Map.get(workspace, "path")),
      workspace_fact("Description", Map.get(workspace, "description"))
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp workspace_fact(_label, value) when not is_binary(value), do: nil

  defp workspace_fact(_label, value) when value == "", do: nil

  defp workspace_fact(label, value) do
    "#{label}: `#{value}`"
  end

  # The ORDERED member table: the workspace facts' order IS the workspace's
  # member order. No members (a malformed/degraded fact map) renders nothing.
  defp workspace_member_table(workspace) do
    case workspace_members(workspace) do
      [] ->
        ""

      members ->
        rows = Enum.map_join(members, "\n", &workspace_member_row/1)

        "| id | role | repo path | cwd-relative path |\n" <>
          "|----|------|-----------|-------------------|\n" <> rows
    end
  end

  defp workspace_member_row(member) do
    id = workspace_member_field(member, "id", "member")
    role = workspace_member_field(member, "role", "member")
    path = workspace_member_field(member, "path", "(unresolved)")

    "| `#{id}` | #{role} | `#{path}` | `./#{id}` |"
  end

  defp workspace_member_field(%{} = member, key, default) do
    case Map.get(member, key) do
      value when is_binary(value) -> if blank?(value), do: default, else: value
      _absent -> default
    end
  end

  defp workspace_members(%{} = workspace) do
    case Map.get(workspace, "members") do
      members when is_list(members) -> Enum.filter(members, &is_map/1)
      _absent -> []
    end
  end

  # Role AUTHORITY statement: the root owns every member repository, a nested
  # agent only touches the members its node path reaches and reports upward.
  defp workspace_authority_line(nil) do
    "- **Workspace authority**: You are the **ROOT agent** of this task: every member repository belongs to this workspace run, and writes go to your own per-member worktrees. The context tools write the workspace's own `CONTEXT.md`."
  end

  defp workspace_authority_line(_parent_id) do
    "- **Workspace authority**: You are a **NESTED agent**: you only touch the members your node path reaches, and you report changes that belong outside that scope up to your parent agent (the higher level in the delegation chain)."
  end

  @doc """
  Builds the `# Linked Projects` markdown section of the first user prompt.

  ONE neutral table for every EXTRA root this agent may read, whatever its
  origin: `:foreign_repos` is funnelled by `EvoGit.Core.LinkedRoot.for_task/2`
  (its legacy input adapter) and `:linked_roots` — a virtual node's resolved
  workspace members, supplied by the execution cluster — is appended, the two
  deduped by physical root path (first wins, so a project reached through both
  inputs is granted once).

  Columns: point/id, root (the physical path; a WRITABLE foreign repo also
  exposes its persistent worktree path), description, and the access marker
  (`writable` only for a foreign repo marked `writable: true` — a workspace
  member is read-only by construction).

  Input: a plain map with `:foreign_repos` and the optional `:linked_roots`.
  Returns `""` when the merged list is empty (single-repo and repo-less tasks
  stay token-neutral), mirroring `build_authority_section/1`'s convention.
  """
  @spec build_linked_projects_section(map()) :: String.t()
  def build_linked_projects_section(%{} = state) do
    {funnel_roots, _missing} =
      LinkedRoot.for_task(Map.get(state, :foreign_repos) || [], [])

    roots = merge_linked_roots(funnel_roots, Map.get(state, :linked_roots) || [])

    case roots do
      [] ->
        ""

      [first | _] ->
        rows = Enum.map(roots, &linked_row/1) |> Enum.join("\n")

        notes =
          [
            "Use absolute paths (e.g. `#{first.root}`) when reading or delegating inside a linked project.",
            "Every entry without the `writable` marker is read-only: read anywhere inside it, never write through it.",
            writable_note(roots)
          ]
          |> Enum.reject(&blank?/1)
          |> Enum.join(" ")

        "# Linked Projects\n\n" <>
          "| Point | Root | Description | Access |\n" <>
          "|------|------|-------------|--------|\n" <> rows <> "\n\n" <> notes
    end
  end

  defp linked_row(linked) do
    "| #{point_cell(linked)} | #{root_cell(linked)} | " <>
      "#{description_cell(linked)} | #{access_cell(linked)} |"
  end

  # The point is the location name; the id stays visible because a foreign
  # repo's id is what the task result's `repos` map is keyed by.
  defp point_cell(linked) do
    id = linked_cell_id(linked)

    case Map.get(linked, :point) do
      point when is_binary(point) ->
        if blank?(point), do: ":#{id}", else: "`#{point}` (:#{id})"

      _unlinked ->
        ":#{id}"
    end
  end

  # A WRITABLE foreign repo additionally exposes its persistent worktree path
  # (a read-only checkout of the latest committed state);
  # `ForeignRepo.worktree_path/1` is the ONE place that convention lives.
  defp root_cell(%{writable: true, kind: :foreign_repo, id: id, root: root}) do
    worktree = ForeignRepo.worktree_path(%ForeignRepo{id: id, root: root})
    "#{root} (worktree: #{worktree})"
  end

  defp root_cell(%{root: root}), do: root

  defp linked_cell_id(linked) do
    case Map.get(linked, :id) do
      id when is_binary(id) -> if blank?(id), do: "linked-root", else: id
      _absent -> "linked-root"
    end
  end

  defp description_cell(linked) do
    case Map.get(linked, :description) do
      description when is_binary(description) ->
        if blank?(description), do: "(no description)", else: description

      _absent ->
        "(no description)"
    end
  end

  defp access_cell(%{writable: true}), do: "writable"
  defp access_cell(_linked), do: "read-only"

  defp writable_note(roots) do
    if Enum.any?(roots, &(Map.get(&1, :writable) == true)) do
      "A `writable` entry is where delegated write work happens; its worktree is a read-only checkout of the latest committed state."
    else
      ""
    end
  end

  # Funnel roots first (their order is the caller's), then the workspace
  # members, deduped by normalized absolute path so the same project reached
  # through both inputs renders once.
  defp merge_linked_roots(funnel_roots, extra_roots) when is_list(extra_roots) do
    (funnel_roots ++ extra_roots)
    |> Enum.filter(&match?(%{root: root} when is_binary(root), &1))
    |> Enum.uniq_by(fn %{root: root} -> root_key(root) end)
  end

  defp merge_linked_roots(funnel_roots, _extra_roots), do: merge_linked_roots(funnel_roots, [])

  defp root_key(root) do
    root
    |> Platform.safe_expand()
    |> Platform.normalize_separators()
    |> Platform.trim_trailing_separators()
  end

  @doc """
  Builds the delegation-authority markdown section for the first user prompt.

  Authoritatively tells THIS agent whether it is the ROOT agent of the task
  (`parent_id` nil == depth 0) or a NESTED agent, and which foreign-repo spawn
  authority that role carries. Pinned wording — do not paraphrase.

  Input: a plain map `%{parent_id: integer | nil, repo_less: boolean,
  foreign_repos: [ForeignRepo.t()]}` — pure function, never reads the process
  dictionary. Returns `""` when the agent is repo-less (the chat persona must
  not read a task-role statement) or when the task has no non-primary foreign
  repos (single-repo tasks stay token-neutral), mirroring
  `build_linked_projects_section/1`'s empty-string convention so the runner's
  existing blank-filter drops the section.
  """
  def build_authority_section(%{repo_less: true}), do: ""

  def build_authority_section(%{parent_id: parent_id, foreign_repos: foreign_repos}) do
    repos =
      foreign_repos
      |> Enum.reject(&ForeignRepo.primary?(&1.id))

    cond do
      repos == [] ->
        ""

      is_nil(parent_id) ->
        "- **Delegation authority**: You are the **ROOT agent** of this task (depth 0 — you were not spawned by a parent). You MAY spawn write-capable (`:read_write`) subagents into writable foreign repos, one at a time (serialized: spawn one, wait for it to complete, then spawn the next — never parallel writable foreign-repo subagents). Read-only foreign-repo spawns (subagent_investigator / subagent_task_scheduler / subagent_context_extractor) are unrestricted for any agent at any depth."

      true ->
        "- **Delegation authority**: You are a **NESTED agent** (spawned by a parent agent — you are NOT the root agent of this task). You may spawn read-only agents (subagent_investigator / subagent_task_scheduler / subagent_context_extractor) into foreign repos freely, but you may NOT spawn write-capable (`:read_write`) subagents into a foreign repo. If the task needs writable changes in a foreign repo, report the need back up to your parent agent (the higher level in the delegation chain), which will handle it."
    end
  end

  @doc """
  Builds the quality-level guidance markdown section for the first user prompt.

  Returns the ROOT agent's `:quality_level` guidance block (FAST speed block /
  HIGH QUALITY block) via `EvoGit.QualityLevel.guidance/1`, or `""` when no
  extra guidance applies. Purely a root-agent concern:

    * `""` when the agent is repo-less (`repo_less: true`) — the chat persona
      must never receive a task-mode statement;
    * `""` for any NESTED agent (`parent_id` not nil) — subagents are unaffected;
    * otherwise `EvoGit.QualityLevel.guidance(quality_level)`, which itself
      returns `""` for `"balanced"`/absent/anything unknown.

  Input: a plain map with keys `:parent_id`, `:repo_less`, `:quality_level` —
  pure function, never reads the process dictionary, robust to missing keys
  (`Map.get/3`). Mirrors `build_authority_section/1`'s empty-string convention
  so the runner's existing blank-filter drops the section.
  """
  def build_quality_guidance_section(%{} = state) do
    cond do
      Map.get(state, :repo_less) == true -> ""
      not is_nil(Map.get(state, :parent_id)) -> ""
      true -> EvoGit.QualityLevel.guidance(Map.get(state, :quality_level))
    end
  end

  @doc """
  Builds the ONE-LINE clock section of the runtime-context snapshot.

  Agents otherwise have no clock at all, so any "how stale is this?" reasoning
  is blind. Format is terse, plain, no emoji, no markdown header, and at MINUTE
  granularity (no seconds, so the value is stable within a minute):

      Current local time: 2025-06-14 09:32 (Europe/Berlin)

  The trailing zone name is rendered only when the value KNOWS one (a
  `%DateTime{}` carries its `:time_zone`); when it is unavailable the line
  degrades to `Current local time: 2025-06-14 09:32`.

  Input: a plain map with an optional `:now` key — the deterministic TEST SEAM:

    * `%DateTime{}` — its own wall-clock value + its own zone name;
    * `%NaiveDateTime{}` — its wall-clock value, no zone name;
    * `nil`/absent (the production case) — the current local time, computed at
      CALL time, degrading to UTC (`#{@default_time_zone}`) when local-zone
      resolution is unavailable.

  Pure and TOTAL: never raises (an unusable `TZ` value or a missing time-zone
  database falls back to the naive local wall clock), never reads the process
  dictionary. Mirrors `build_authority_section/1`'s "plain map, robust to
  missing keys" convention; the rendered line is never blank.
  """
  @spec build_clock_section(map()) :: String.t()
  def build_clock_section(%{} = state) do
    {naive, zone} = clock_value(Map.get(state, :now))

    "Current local time: " <> Calendar.strftime(naive, "%Y-%m-%d %H:%M") <> zone_suffix(zone)
  end

  defp zone_suffix(zone) when is_binary(zone) and zone != "", do: " (" <> zone <> ")"
  defp zone_suffix(_zone), do: ""

  # Resolves the `:now` seam to `{%NaiveDateTime{} (second precision), zone | nil}`.
  defp clock_value(%DateTime{time_zone: zone} = now) do
    {now |> DateTime.to_naive() |> NaiveDateTime.truncate(:second), zone_name(zone)}
  end

  defp clock_value(%NaiveDateTime{} = now), do: {NaiveDateTime.truncate(now, :second), nil}

  defp clock_value(_absent), do: current_clock()

  defp zone_name(zone) when is_binary(zone) do
    case String.trim(zone) do
      "" -> nil
      name -> name
    end
  end

  defp zone_name(_zone), do: nil

  # The real clock, computed at CALL time. `NaiveDateTime.local_now/0` is the
  # OS local wall clock (`:calendar.local_time/0`, which honors `TZ`) and needs
  # no time-zone database — unlike `local_now/1`, which converts through the
  # wall-clock database and would raise when none is installed. The zone LABEL
  # is resolved separately (Elixir exposes no portable "the OS's zone name"
  # API). Defensive: an unusable clock source must never take an agent down, so
  # the value degrades to UTC.
  defp current_clock do
    {NaiveDateTime.truncate(NaiveDateTime.local_now(), :second), local_zone_name()}
  rescue
    _ -> utc_clock()
  catch
    _kind, _reason -> utc_clock()
  end

  defp utc_clock do
    {NaiveDateTime.truncate(NaiveDateTime.utc_now(), :second), @default_time_zone}
  end

  # Best-effort local zone NAME — the cheapest hints are the `TZ` environment
  # variable (e.g. `Europe/Berlin`; POSIX allows a leading `:`) and the
  # `/etc/localtime` symlink into the IANA `zoneinfo` tree. Nothing resolvable →
  # `nil`, and the line renders the wall-clock value without a zone name.
  defp local_zone_name do
    zone_name(System.get_env("TZ") |> strip_zone_prefix()) || zone_name(zoneinfo_link())
  rescue
    _ -> nil
  catch
    _kind, _reason -> nil
  end

  defp strip_zone_prefix(zone) when is_binary(zone) do
    case String.trim_leading(zone, ":") do
      "" -> nil
      name -> name
    end
  end

  defp strip_zone_prefix(_zone), do: nil

  # `/etc/localtime` may not exist or may not be a symlink: `File.read_link/1`
  # answers `{:error, reason}` for both, so the `else` arm covers it and no
  # inner rescue is needed — `local_zone_name/0`, the only caller, already
  # contains any raise.
  defp zoneinfo_link do
    with {:ok, link} <- File.read_link("/etc/localtime"),
         [_prefix, name] <- String.split(link, "zoneinfo/", parts: 2) do
      name
    else
      _unresolvable -> nil
    end
  end

  @doc """
  Builds the git-submodules note section for the first user prompt.

  `repo_notes` is the ALREADY-RENDERED markdown block (produced by
  `EvoGit.Runtime.Helpers.load_repo_notes/2` at root spec build) or `nil` when
  the repo has no gitlink/submodule entries (or detection failed). Returns the
  text as-is (trimmed), or `""` when nil/blank — mirroring
  `build_linked_projects_section/1`'s "empty string when absent" convention so
  the runner's existing blank-filter drops it and no noise reaches prompts for
  repos without submodules.
  """
  def build_repo_notes_section(repo_notes) do
    if blank?(repo_notes), do: "", else: String.trim(repo_notes)
  end

  @doc """
  Builds the FULL `<context>...</context>` block of the first user prompt.

  The single shared assembly path used BOTH at run start
  (`EvoGit.Agent.Session.Setup.build_initial_state/3`) and by the mid-run
  compression refresh
  (`refresh_first_user_message/2`), so the two can never drift.

  Input: a plain map with keys `:node_path, :repo_path, :parent_id,
  :repo_less, :foreign_repos, :repo_notes, :quality_level` plus the optional
  clock seam `:now` (a `%DateTime{}`/`%NaiveDateTime{}` pins the rendered
  `Current local time:` line; `nil`/absent means the real local clock, now —
  see `build_clock_section/1`), the optional `:background_jobs` list (the
  agent's live/finished background shell jobs, rendered by
  `EvoGit.Agent.BackgroundJobNotice.section/1`; absent/`nil`/`[]` renders
  nothing, so the block stays byte-identical for an agent with no jobs), the
  optional VCT location facts `:virtual_node`, `:vct_point`, `:linked_roots`,
  `:linked_missing` (see `build_virtual_context_tree_section/1` and
  `build_linked_projects_section/1`), and the optional WORKSPACE facts
  `:workspace`, `:workspace_view`, `:member_worktrees` (see
  `build_workspace_section/1`). A `%EvoGit.Agent.State{}` satisfies this.
  Purely reads the CONTEXT.md chain from disk via `build_dynamic_context/1` —
  so calling it again later re-reads the CURRENT chain — plus the static
  sections, drops blank ones, joins them with `"\\n\\n"`, and wraps them via
  `context_block/1`.

  Section order is pinned (environment band LAST, so the stable sections form a
  cacheable prefix): `context tree`, `workspace` OR
  `virtual context tree` + `linked projects`, delegation authority,
  repo notes, quality guidance, background jobs, then the CLOCK line. A
  workspace run renders the ONE `# Workspace` section in the pair's slot and
  omits both virtual-tree sections.

  Returns `""` when the joined body is blank (matching `context_block/1`'s
  convention), so the caller's blank-filter drops it.

  Robust to missing keys (`Map.get/3`), mirroring
  `build_authority_section/1`/`build_quality_guidance_section/1`.
  """
  @spec build_context_block(map()) :: String.t()
  def build_context_block(%{} = state) do
    repo_less = Map.get(state, :repo_less) == true
    foreign_repos = Map.get(state, :foreign_repos) || []
    parent_id = Map.get(state, :parent_id)
    workspace = Map.get(state, :workspace)

    context_tree =
      if Map.get(state, :agent_module) == EvoGit.Agents.SelfReflective do
        ""
      else
        build_dynamic_context(%{
          node_path: Map.get(state, :node_path),
          repo_path: Map.get(state, :repo_path),
          virtual_node: Map.get(state, :virtual_node),
          vct_point: Map.get(state, :vct_point),
          workspace: workspace,
          workspace_root: workspace_root(workspace),
          member_worktrees: Map.get(state, :member_worktrees) || %{},
          workspace_view: Map.get(state, :workspace_view)
        })
      end

    # A workspace run renders ONE `# Workspace` section in the SAME slot as the
    # virtual-tree / linked-projects pair and REPLACES both.
    workspace_section = build_workspace_section(state)

    {virtual_section, linked_section} =
      case workspace_section do
        "" -> {build_virtual_context_tree_section(state), build_linked_projects_section(state)}
        _workspace -> {"", ""}
      end

    body =
      [
        context_tree,
        workspace_section,
        virtual_section,
        build_authority_section(%{
          parent_id: parent_id,
          repo_less: repo_less,
          foreign_repos: foreign_repos
        }),
        linked_section,
        build_repo_notes_section(Map.get(state, :repo_notes)),
        build_quality_guidance_section(%{
          parent_id: parent_id,
          repo_less: repo_less,
          quality_level: Map.get(state, :quality_level)
        }),
        BackgroundJobNotice.section(Map.get(state, :background_jobs)),
        build_clock_section(%{now: Map.get(state, :now)})
      ]
      |> Enum.reject(&blank?/1)
      |> Enum.join("\n\n")

    context_block(body)
  end

  # --- Blank Detection ---

  @doc """
  Treats `nil` or whitespace-only strings/binaries as blank.

  Public one-line delegate to `EvoGit.Util.Strings.blank?/1`, kept on this
  module because callers such as `EvoGit.Agent.Session.Setup` address the
  predicate as `EvoGit.Agent.ContextBuilder.blank?/1`.
  """
  @spec blank?(term()) :: boolean()
  def blank?(value), do: EvoGit.Util.Strings.blank?(value)

  # --- XML-like Block Wrappers ---

  @doc """
  Wraps the environment/context body in an XML-like block. Returns \"\" when
  the body is blank so the caller can drop it without leaving an empty
  `<context></context>` block.
  """
  def context_block(body) do
    if blank?(body), do: "", else: "<context>\n#{body}\n</context>"
  end

  @doc """
  Wraps the objective body in an XML-like block. Returns \"\" when the body
  is blank so the caller can drop it without leaving an empty
  `<objective></objective>` block.
  """
  def objective_block(body) do
    if blank?(body), do: "", else: "<objective>\n#{body}\n</objective>"
  end

  @doc """
  Assembles the two initial messages (`[system, user]`) for an agent run.

  Pure — never reads the process dictionary. `combined_prompt` is the already
  joined context/objective block text (a plain `String.t()`); the objective
  stays a string end-to-end. Media attachments (images/audio, see
  `EvoGit.Attachments`) ride on the ROOT agent's first user message ONLY: when
  `parent_id` is nil (this agent is the task root — exactly equivalent to
  SchedMeta depth 0) AND `attachments` is a non-empty list, the user message
  is built as a content-part list —
  `ReqLLM.Context.user([ContentPart.text(combined_prompt) | image/file parts])`
  with parts in input order. Otherwise the legacy binary fast path
  `ReqLLM.Context.user(combined_prompt)` is used, producing a byte-identical
  message shape. Subagents (non-nil `parent_id`) never inherit attachments;
  pass `nil` for `attachments` to force the plain-text path.

  This root gate applies to the `:attachments` TASK OPT ONLY. Media reaching an
  agent through any OTHER channel is not gated — in particular a mid-run
  INJECTED user message may carry attachments for an agent at ANY depth (see
  `build_injected_message/2`).
  """
  @spec build_initial_messages(String.t(), String.t(), integer() | nil, term()) ::
          [ReqLLM.Message.t()]
  def build_initial_messages(system_prompt, combined_prompt, parent_id, attachments) do
    [
      ReqLLM.Context.system(system_prompt),
      build_first_user_message(combined_prompt, parent_id, attachments)
    ]
  end

  @doc """
  Builds the agent's first USER message (the `[system, user]` user half).

  Pure — never reads the process dictionary. `combined_prompt` is the already
  joined context/objective block text (a plain `String.t()`). Media
  attachments (images/audio, see `EvoGit.Attachments`) ride on the ROOT
  agent's first user message ONLY: when `parent_id` is nil (this agent is the
  task root — exactly equivalent to SchedMeta depth 0) AND `attachments` is a
  non-empty list, the message is built as a content-part list —
  `ReqLLM.Context.user([ContentPart.text(combined_prompt) | image/file parts])`
  with parts in input order. Otherwise the legacy binary fast path
  `ReqLLM.Context.user(combined_prompt)` is used, producing a byte-identical
  message shape. Subagents (non-nil `parent_id`) never inherit attachments;
  pass `nil` for `attachments` to force the plain-text path.

  The returned message carries whatever metadata `ReqLLM.Context.user/1`
  assigns (typically none) — turn-tagging happens at the call site
  (`tag_context_messages_with_turn/2`). Extracted verbatim from
  `build_initial_messages/4` so the compression refresh
  (`refresh_first_user_message/2`) reproduces exactly the same message shape.
  """
  @spec build_first_user_message(String.t(), integer() | nil, term()) :: ReqLLM.Message.t()
  def build_first_user_message(combined_prompt, parent_id, attachments) do
    case {is_nil(parent_id), attachments} do
      {true, [_ | _]} ->
        ReqLLM.Context.user(EvoGit.Attachments.to_content_parts(combined_prompt, attachments))

      _ ->
        ReqLLM.Context.user(combined_prompt)
    end
  end

  @doc """
  Rebuilds the agent's first user message with a FRESH `<context>` block.

  Kept public for backward compatibility (and covered by tests). Compression
  itself no longer rewrites message #1 — doing so would break the provider's
  cached prefix, which is why the mid-run refresh is delivered as an APPENDED
  message instead (`build_context_refresh_message/2`). The context tree (the
  CONTEXT.md chain for the agent's node) is otherwise frozen at run start, so an
  agent that edited or created CONTEXT.md files in its worktree during the run
  would keep seeing the stale chain.

  `msg` is the EXISTING first user message (as it sits in the conversation);
  `state` is a plain map (a `%EvoGit.Agent.State{}`) carrying
  `:node_path, :repo_path, :parent_id, :repo_less, :foreign_repos,
  :repo_notes, :quality_level` PLUS:

    * `:objective` — the RAW objective string (re-rendered through the SAME
      `objective_block/1`, so the `<objective>` block stays byte-identical);
    * `:attachments` — the SAME value originally passed to
      `build_initial_messages/4` (already `nil` for repo-less agents), so media
      content parts on the root agent's first message are reproduced
      byte-identically from the stored base64;
    * `:now` — the CLOCK seam (see `build_clock_section/1`). Production never
      sets it (absent = the real local clock at call time), so a refreshed
      message carries a FRESH `Current local time:` line; a test that compares
      a refreshed message against the original must pass the SAME fixed `:now`
      on both sides.

  The returned message preserves the ORIGINAL message's metadata
  (`%{refreshed | metadata: msg.metadata}`) so the turn-0 tag + creation
  timestamp survive. When the CONTEXT.md chain did NOT change and `:now` is
  pinned to the same value, the refreshed message is structurally identical to
  the original.
  """
  @spec refresh_first_user_message(ReqLLM.Message.t(), map()) :: ReqLLM.Message.t()
  def refresh_first_user_message(%ReqLLM.Message{} = msg, %{} = state) do
    objective_body =
      case Map.get(state, :objective) do
        objective when is_binary(objective) -> if blank?(objective), do: "", else: objective
        _ -> ""
      end

    combined_prompt =
      [
        build_context_block(state),
        objective_block(objective_body)
      ]
      |> Enum.reject(&blank?/1)
      |> Enum.join("\n\n---\n\n")

    refreshed =
      build_first_user_message(
        combined_prompt,
        Map.get(state, :parent_id),
        Map.get(state, :attachments)
      )

    %{refreshed | metadata: msg.metadata}
  end

  # The refresh notice prepended to every runtime-context refresh message. The
  # wording is pinned: it must (a) say the message is machine-generated, (b) say
  # it SUPERSEDES every earlier `<context>` snapshot, (c) say the `<objective>`
  # block is unchanged, and (d) forbid acknowledging it, so a compressed agent
  # neither re-sends a stale context tree nor spends a turn on pleasantries.
  @context_refresh_notice "This is an automatically generated runtime-context refresh. " <>
                            "It SUPERSEDES any earlier <context> snapshot in this conversation, " <>
                            "including the one in the first user message. " <>
                            "The <objective> block is unchanged. " <>
                            "Continue the task directly — do NOT acknowledge this refresh."

  @doc """
  Builds an appenedable `<context>` REFRESH message carrying the CURRENT context
  tree.

  Used by `EvoGit.Agent.ContextCompression.compress_if_needed/2` on EVERY
  compression event (both the prune-only and the summarising path) instead of
  rewriting message #1: the first two messages (system prompt + original user
  message) must stay BYTE-IDENTICAL so the provider's prompt cache keeps hitting
  and the verbatim objective is never re-rendered. The freshness is delivered as
  a NEW final `:user` message (`build_context_block/1` — the same assembly the
  first user message uses, so a CONTEXT.md edit made in the worktree mid-run is
  now visible).

  The `## Background Jobs` snapshot is supplied ONLY by the summarising path,
  which puts it on `state[:background_jobs]`; the prune-only path passes a state
  without that key, so its refresh message carries no jobs section.

  The message states that it SUPERSEDES any earlier `<context>` snapshot and
  that the `<objective>` block is unchanged; it deliberately carries NO
  objective block of its own (the objective stays verbatim in message #1).
  Its trailing CLOCK line (`build_clock_section/1`) is re-rendered from the
  `:now` seam on `state` — absent in production, so every refresh carries a
  FRESH `Current local time:` reading while message #1 keeps the run-start one.

  `turn` — when an integer, the message is turn-tagged exactly like every other
  appended message via `tag_message_turn/2`; `nil` leaves it untagged.

  Returns `nil` when `build_context_block/1` renders blank (nothing to refresh),
  so the caller can skip appending rather than injecting an empty message.
  """
  @spec build_context_refresh_message(map(), integer() | nil) :: ReqLLM.Message.t() | nil
  def build_context_refresh_message(%{} = state, turn) do
    case build_context_block(state) do
      context when is_binary(context) and context != "" ->
        message = ReqLLM.Context.user(@context_refresh_notice <> "\n\n" <> context)

        case turn do
          turn when is_integer(turn) -> tag_message_turn(message, turn)
          _ -> message
        end

      _blank ->
        nil
    end
  end

  @doc """
  True only for a runtime-context refresh message built by
  `build_context_refresh_message/2`.

  A refresh message is a `%ReqLLM.Message{role: :user}` whose text content
  STARTS WITH the pinned `#{@context_refresh_notice}` notice. TOTAL: any other
  value — `nil`, another struct or map, a non-`:user` role, missing/empty
  content, or a malformed content part with a non-binary `:text` — returns
  `false` and never raises.
  """
  @spec refresh_message?(term()) :: boolean()
  def refresh_message?(%ReqLLM.Message{role: :user, content: content}) do
    # The `:text` content parts of a message's content, joined with "".
    # `EvoGit.Util.Strings.content_text/1` is TOTAL over non-list content,
    # non-map parts and non-binary `:text` values.
    content
    |> EvoGit.Util.Strings.content_text()
    |> String.starts_with?(@context_refresh_notice)
  end

  def refresh_message?(_message), do: false

  @doc """
  Materializes ONE injected (mid-run) user message into an LLM user message.

  Injected messages travel through the pending-message queue
  (`EvoGit.AgentScheduler.send_user_message/2` → the `pending_user_messages`
  drain) either as a legacy plain `String.t()` or as a `%{text:,
  attachments:}` map (`EvoGit.Attachments.message/1` normalizes both), so this
  helper normalizes first and then materializes:

    * a legacy binary, or a map whose attachments are `nil`/`[]` →
      `ReqLLM.Context.user(text)` — the plain-text fast path;
    * a map carrying attachments →
      `ReqLLM.Context.user([ContentPart.text(text) | image/file parts])` via
      `EvoGit.Attachments.to_content_parts/2`, parts in input order.

  NO root gate: unlike the `:attachments` TASK OPT (root agent's first user
  message only — see `build_initial_messages/4`), ANY agent at ANY depth may
  receive an injected message carrying media.

  `turn` — when an integer, the message is turn-tagged exactly as every other
  injected message via `tag_message_turn/2` (that also stamps a creation-time
  timestamp); `nil` skips tagging entirely, so the returned message is the raw
  `ReqLLM.Context.user/1` result. Pure — never reads the process dictionary;
  a malformed message map raises a descriptive `ArgumentError` (spec-error
  style, see `EvoGit.Attachments.validate_message!/1`).
  """
  @spec build_injected_message(String.t() | map(), integer() | nil) :: ReqLLM.Message.t()
  def build_injected_message(message, turn) do
    %{text: text, attachments: attachments} = EvoGit.Attachments.message(message)

    user_message =
      case attachments do
        [_ | _] -> ReqLLM.Context.user(EvoGit.Attachments.to_content_parts(text, attachments))
        _ -> ReqLLM.Context.user(text)
      end

    case turn do
      turn when is_integer(turn) -> tag_message_turn(user_message, turn)
      _ -> user_message
    end
  end

  @doc """
  Materializes ONE injected (mid-run) user message that a USER actually sent,
  marking it `:user_authored => true` (see `EvoGit.Agent.MessageMarker`).

  This is exactly `build_injected_message/2` plus the marker, and it is the
  ONLY injected-message builder a user-send transport may use. The sibling
  `build_injected_message/2` deliberately stamps NO marker: it is the neutral
  builder every SYNTHETIC injection goes through (background-job notices,
  merge-conflict notes, …), so the marker stays opt-in and can never leak onto
  harness text.

  `turn` behaves exactly as in `build_injected_message/2` (integer → turn tag +
  creation timestamp; `nil` → raw untagged message); the marker merges into
  whichever metadata results, so `:turn` and `:timestamp` survive.
  """
  @spec build_user_authored_message(String.t() | map(), integer() | nil) :: ReqLLM.Message.t()
  def build_user_authored_message(message, turn) do
    message
    |> build_injected_message(turn)
    |> EvoGit.Agent.MessageMarker.mark_user_authored()
  end

  # --- Turn Tagging ---

  @doc """
  Tags a single message struct with the given turn number via its metadata.
  Also stamps a creation-time timestamp (Unix seconds, read from
  `EvoGit.Agent.Clock.now_seconds/0` — the real clock unless the exchange/turn
  opts pin it via `:now`) on the metadata, idempotently — an already-present
  timestamp is preserved.
  """
  def tag_message_turn(%ReqLLM.Message{} = msg, turn) when is_integer(turn) do
    metadata = Map.put(msg.metadata || %{}, :turn, turn)
    metadata = Map.put_new(metadata, :timestamp, EvoGit.Agent.Clock.now_seconds())
    %{msg | metadata: metadata}
  end

  @doc """
  Stamps a single message struct with a creation-time timestamp (Unix seconds,
  read from `EvoGit.Agent.Clock.now_seconds/0` — the real clock unless the
  exchange/turn opts pin it via `:now`) via its metadata, idempotently — an
  already-present timestamp is preserved. Tolerates `metadata: nil`. For append
  sites that are NOT turn-tagged.
  """
  def tag_message_timestamp(%ReqLLM.Message{} = msg) do
    metadata = msg.metadata || %{}
    %{msg | metadata: Map.put_new(metadata, :timestamp, EvoGit.Agent.Clock.now_seconds())}
  end

  @doc """
  Tags the last message in a context with the given turn number.
  """
  def tag_context_tail_with_turn(%ReqLLM.Context{} = context, turn)
      when is_integer(turn) do
    case context.messages do
      [] ->
        context

      msgs ->
        last = List.last(msgs)
        tagged = tag_message_turn(last, turn)
        %{context | messages: List.replace_at(msgs, length(msgs) - 1, tagged)}
    end
  end

  @doc """
  Tags ALL messages in a context with the given turn number (for initial setup).
  """
  def tag_context_messages_with_turn(%ReqLLM.Context{} = context, turn)
      when is_integer(turn) do
    tagged_msgs = Enum.map(context.messages, &tag_message_turn(&1, turn))
    %{context | messages: tagged_msgs}
  end
end
