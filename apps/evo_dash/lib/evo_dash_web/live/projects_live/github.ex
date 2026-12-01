defmodule EvoDashWeb.ProjectsLive.GitHub do
  @moduledoc """
  Pure, socket-free helpers of `EvoDashWeb.WorkbenchGitHub`.

  `EvoDashWeb.WorkbenchGitHub` owns all of the GitHub socket plumbing (async
  detection, the issue list with its filter, the modal and the fix-issue flow);
  this module only carries the total helpers it and `EvoDashWeb.ProjectGit`
  share: the idle issue-list shape, the usable-node predicate and the display
  title of an issue.

  No function here takes or returns a socket, spawns a task, flashes or reads
  application env. All GitHub data access goes through the node-aware
  `EvoDash.NodeContext` (the `gh` CLI runs on the node where the repo lives —
  local OR SSH remote; the dashboard never touches gh/git directly).
  """

  @doc """
  The default `:github_issues` assign — modal closed, filter "open".
  """
  @spec idle_issues() :: map()
  def idle_issues, do: %{status: :idle, error: nil, state_filter: "open", issues: []}

  @doc """
  True when the viewed node can answer a GitHub call.

  Local (`current_node_id` nil) requires the resolved node to BE this node; a
  selected remote target requires a DIFFERENT, resolved node that is not behind
  the connection gate. A selected-but-disconnected target resolves to the LOCAL
  node, so `remote?` alone is never the answer: it is false in that pending
  context.

  The gate flag is passed IN (`gate_active?`, the parent's
  `EvoDashWeb.RemoteGateComponents.gate_active?/1` result) — this module never
  computes it. Total: any non-map or missing key answers false.
  """
  @spec usable_node?(map() | term()) :: boolean()
  def usable_node?(assigns) when is_map(assigns) do
    if is_nil(Map.get(assigns, :current_node_id)) do
      Map.get(assigns, :current_node) == node()
    else
      Map.get(assigns, :current_node) not in [nil, node()] and
        Map.get(assigns, :gate_active?, false) != true
    end
  end

  def usable_node?(_assigns), do: false

  @doc """
  The display title of an issue map, falling back to `"GitHub issue #<number>"`
  for a missing/blank title. Not a user-facing label of its own: it becomes
  part of the fix task's agent objective.
  """
  @spec issue_title(map() | term(), integer()) :: String.t()
  def issue_title(issue, number) when is_map(issue) do
    title = Map.get(issue, :title)

    if is_binary(title) and String.trim(title) != "" do
      title
    else
      "GitHub issue ##{number}"
    end
  end

  def issue_title(_issue, number), do: "GitHub issue ##{number}"
end
