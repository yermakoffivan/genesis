defmodule EvoGit.Agent.WorkspacePrompt do
  @moduledoc """
  The ONE `# Workspace` prompt section of a WORKSPACE run.

  Rendered for a workspace run only — the state map carries a non-empty
  `:workspace` facts map (`%{"point", "slug", "name", "description", "path",
  "members" => [%{"id", "role", "name", "path", "point"}]}`, scope-limited to
  the members THIS agent may touch, supplied by the execution cluster) plus the
  optional `:parent_id` used for the role authority statement.

  It occupies the ONE extra-root prompt slot — the retired `# Linked Projects`
  table is gone, so a workspace run is the only run that renders an extra-root
  section.
  Content: the display name, the VCT point, the
  physical path, the ordered member table (`id | role | repo path |
  cwd-relative path`), then ONE of two teaching variants:

    * a WRITABLE WORKSPACE run — the per-member git rule and write authority
      (`EvoGit.Agents.PromptFragments.workspace_clause/0`), the ROOT/NESTED
      authority statement, and the delegation clause
      (`EvoGit.Agents.PromptFragments.workspace_spawn_clause/0`);
    * the READ-ONLY, repo-less workspace-scoped Assistant session
      (`repo_less: true`, no `:workspace_dir` and no `:member_worktrees`) —
      `EvoGit.Agents.PromptFragments.workspace_read_only_clause/0` alone: the
      same member symlinks for reads, no code writes (changes are delegated by
      starting tasks), the workspace's own `CONTEXT.md` still writable, and no
      worktree/subagent-worktree prose.

  `:workspace_dir` names the run agent's workspace DIRECTORY — the
  `workspaces/<slug>` subdirectory of its own worktree of the VCT root
  repository — not a view onto the members: it IS the agent's cwd, and the
  whole of this module's writable variant describes working there.

  The teaching wording lives in `EvoGit.Agents.PromptFragments`; this module
  only interpolates the facts and keeps the member order.
  """

  @doc """
  Renders the `# Workspace` section, or `""` for a non-workspace run
  (mirroring the empty-string convention of the other section builders so the
  caller's blank-filter drops it).
  """
  @spec section(map()) :: String.t()
  def section(%{} = state) do
    case workspace_facts(state) do
      nil ->
        ""

      workspace ->
        if read_only?(state) do
          [
            "# Workspace",
            workspace_facts_lines(workspace),
            workspace_member_table(workspace),
            EvoGit.Agents.PromptFragments.workspace_read_only_clause()
          ]
          |> Enum.reject(&blank?/1)
          |> Enum.join("\n\n")
        else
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
  end

  # The READ-ONLY variant: the workspace-scoped Assistant session carries
  # `repo_less: true` and provisions no worktree. `:repo_less` is the
  # authoritative flag (the state map carries it from the spec opts); the
  # absent `:workspace_dir` / `:member_worktrees` are the same fact seen in the
  # provisioning fields, so either shape renders the read-only clause. A
  # WRITABLE workspace run always carries BOTH provisioning fields (its own
  # workspace directory and its per-member worktrees, even when every member
  # worktree map is empty), so the two arms never overlap.
  defp read_only?(%{} = state) do
    Map.get(state, :repo_less) == true or
      is_nil(Map.get(state, :workspace_dir)) or
      is_nil(Map.get(state, :member_worktrees))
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

  defp blank?(value), do: EvoGit.Util.Strings.blank?(value)
end
