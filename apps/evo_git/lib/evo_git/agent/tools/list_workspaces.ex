defmodule EvoGit.Agent.Tools.ListWorkspaces do
  @moduledoc """
  Command handler for the `ListWorkspaces.list_workspaces` command, invoked by
  `EvoGit.CommandShell` via the `run_command` tool. Lists the Virtual Context
  Tree WORKSPACE links of this node, newest first, one line per workspace
  ending with its `physical path` field.
  """

  alias EvoGit.Agent.Tools.Shared

  @doc """
  Executes the list_workspaces handler.

  Reads the workspace links from `EvoGit.VCT` (a live read of its in-memory
  link cache) and formats each workspace on one line with its canonical
  `vct:///workspaces/<slug>` point, display name, ordered member refs,
  description and physical path (the workspace's real directory under the VCT
  root). `EvoGit.VCT.workspaces/1` is a TOTAL read — it answers `[]` when the
  VCT server is absent or dead — so there is no boundary guard here and an
  empty list is the only degradation. `EvoGit.VCT.physical_path/1` is total in
  the same way: an unavailable path renders the `<unavailable>` placeholder
  inside an otherwise successful listing, never an error tuple and never a
  raise.
  """
  def execute(_args, _repo_path, _repo_root) do
    EvoGit.VCT.workspaces() |> format_workspaces()
  end

  # --- Formatting ---
  defp format_workspaces([]), do: "No workspaces found."

  defp format_workspaces(workspaces) do
    workspaces
    |> Enum.map(&format_workspace_line/1)
    |> Enum.join("\n")
  end

  defp format_workspace_line(workspace) do
    point = Map.get(workspace, :point) || "<unknown>"
    name = workspace_name(Map.get(workspace, :name))
    members = format_members(Map.get(workspace, :members))
    description = Map.get(workspace, :description)
    physical = format_physical_path(Map.get(workspace, :point))

    "#{point} | name: #{name} | members: #{members} | description: #{description || "-"}" <>
      " | physical path: #{physical}"
  end

  # `EvoGit.VCT.physical_path/1` is TOTAL: an unavailable path (an absent/dead
  # VCT server or an unusable point) degrades to the placeholder rather than
  # failing the listing.
  defp format_physical_path(point) do
    case EvoGit.VCT.physical_path(point) do
      {:ok, path} -> path
      {:error, _reason} -> "<unavailable>"
    end
  end

  # `name` is optional; a missing/blank name renders the placeholder.
  defp workspace_name(name) when is_binary(name) and name != "", do: name
  defp workspace_name(_name), do: "<unknown>"

  # Members stay in STORED order; each ref renders through the ONE shared
  # renderer (its point when non-nil, else its path, elsewhere "<invalid>").
  # A workspace with no members renders "-".
  defp format_members(members) when is_list(members) and members != [] do
    members
    |> Enum.map(&EvoGit.VCT.Link.member/1)
    |> Enum.map(fn
      {:ok, ref} -> Shared.format_member_ref(ref)
      {:error, _reason} -> "<invalid>"
    end)
    |> Enum.join(", ")
  end

  defp format_members(_members), do: "-"
end
