defmodule EvoGit.AgentSpec do
  @moduledoc """
  A structured specification for spawning an agent through the AgentScheduler.

  Contains all the information the scheduler needs to prepare a worktree,
  register the agent, and begin execution:

  - `context_node` — the spatial state (ContextNode)
  - `phylo_node` — the temporal state (PhyloGraphNode)
  - `agent_module` — the module implementing `use EvoGit.Agent`
  - `objective` — a natural language directive string
  - `repo_id` — string identifying which repo this agent belongs to (`"primary"` for the main project, or a workspace member id). Determines where worktrees are created and which git database is used.
  - `opts` — keyword list of options
  - `workspace` — the `%EvoGit.Core.Workspace{}` facts of a WRITABLE WORKSPACE run (one agent over the member repositories of a VCT workspace point), or `nil`. Every non-workspace spec keeps `nil`, so its behaviour is byte-identical.
  - `workspace_view` — the agent's workspace directory (`<vct worktree>/workspaces/<slug>`) inside its git worktree of the VCT root repository (`EvoGit.VCT.root_dir/0`), holding one directory symlink per member id plus the workspace `CONTEXT.md`; it is the cwd a workspace run's agent sits in, or `nil`.
  """

  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.PhyloGraphNode
  alias EvoGit.Core.Workspace

  @enforce_keys [:context_node, :phylo_node, :agent_module, :objective]
  defstruct [
    :context_node,
    :phylo_node,
    :agent_module,
    :objective,
    :model_id,
    :model_spec,
    repo_id: "primary",
    opts: [],
    repo_notes: nil,
    workspace: nil,
    workspace_view: nil
  ]

  @type t :: %__MODULE__{
          context_node: ContextNode.t(),
          phylo_node: PhyloGraphNode.t(),
          agent_module: module(),
          objective: String.t(),
          model_id: String.t() | nil,
          model_spec: map() | nil,
          repo_id: String.t(),
          opts: keyword(),
          repo_notes: String.t() | nil,
          workspace: Workspace.t() | nil,
          workspace_view: String.t() | nil
        }

  @doc """
  Creates a new AgentSpec.

  ## Options

  - `:repo_id` — string identifying which repo this agent belongs to (`"primary"` for main, or a workspace member id)
  - `:model_id` — legacy provider/model profile id (`nil` → configured default)
  - `:model_spec` — task selection map with `provider_profile_id`, `model`, and optional `reasoning_effort` (not a ReqLLM model identifier)
  - `:repo_notes` — the already-rendered git-submodules note block (markdown text) for this agent's repo tree, or `nil` when the repo has no submodules (or detection failed)
  - `:archive` — whether task archiving is enabled
  - `:persistent_state` — whether durable per-run agent-state checkpoints are enabled for this task (threaded through `opts`)
  - `:task_id` — optional explicit task ID override
  - `:workspace` — the WRITABLE WORKSPACE run facts: a `%EvoGit.Core.Workspace{}`
    or its atom-/string-keyed map form (normalized with
    `EvoGit.Core.Workspace.from_opts/1`); `nil`/absent for every other spec.
  - `:workspace_view` — the agent's workspace directory
    (`<vct worktree>/workspaces/<slug>`) inside its git worktree of the VCT
    root repository: one directory symlink per member id plus the workspace
    `CONTEXT.md`.
  """
  @spec new(ContextNode.t(), PhyloGraphNode.t(), module(), String.t(), keyword()) :: t()
  def new(context_node, phylo_node, agent_module, objective, opts \\ []) do
    %__MODULE__{
      context_node: context_node,
      phylo_node: phylo_node,
      agent_module: agent_module,
      objective: objective,
      model_id: Keyword.get(opts, :model_id),
      model_spec: Keyword.get(opts, :model_spec),
      repo_id: Keyword.get(opts, :repo_id, "primary"),
      opts: opts,
      repo_notes: Keyword.get(opts, :repo_notes),
      workspace: normalize_workspace(Keyword.get(opts, :workspace)),
      workspace_view: Keyword.get(opts, :workspace_view)
    }
  end

  # Only a map/struct is a workspace; anything else (an absent opt, a stray
  # string) stays `nil` so a non-workspace spec is byte-identical.
  defp normalize_workspace(%_{} = workspace), do: Workspace.from_opts(workspace)
  defp normalize_workspace(%{} = workspace), do: Workspace.from_opts(workspace)
  defp normalize_workspace(_workspace), do: nil
end
