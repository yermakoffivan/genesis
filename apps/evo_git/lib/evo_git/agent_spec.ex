defmodule EvoGit.AgentSpec do
  @moduledoc """
  A structured specification for spawning an agent through the AgentScheduler.

  Contains all the information the scheduler needs to prepare a worktree,
  register the agent, and begin execution:

  - `context_node` — the spatial state (ContextNode)
  - `phylo_node` — the temporal state (PhyloGraphNode)
  - `agent_module` — the module implementing `use EvoGit.Agent`
  - `objective` — a natural language directive string
  - `repo_id` — string identifying which repo this agent belongs to (`"primary"` for the main project, or a foreign repo id). Determines where worktrees are created and which git database is used.
  - `opts` — keyword list of options
  - `virtual_node` — `true` for a VCT virtual-node run: the agent works in a real directory (a workspace's physical directory) that is NOT its own git repository, READ-ONLY, with no worktree, no branch, no merge and no git init. Every scheduler worktree/git seam treats it like the repo-less path except that `context_node.repo` is that real working directory.
  - `workspace` — the `%EvoGit.Core.Workspace{}` facts of a WRITABLE WORKSPACE run (one agent over the member repositories of a VCT workspace point), or `nil`. Every non-workspace spec keeps `nil`, so its behaviour is byte-identical.
  - `workspace_view` — the agent's private workspace VIEW directory (`EvoGit.Runtime.Workspace.View`), i.e. the cwd a workspace run's agent sits in, or `nil`.
  """

  alias EvoGit.Core.ContextNode
  alias EvoGit.Core.ForeignRepo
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
    foreign_repos: [],
    repo_notes: nil,
    virtual_node: false,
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
          foreign_repos: [ForeignRepo.t()],
          repo_notes: String.t() | nil,
          virtual_node: boolean(),
          workspace: Workspace.t() | nil,
          workspace_view: String.t() | nil
        }

  @doc """
  Creates a new AgentSpec.

  ## Options

  - `:repo_id` — string identifying which repo this agent belongs to (`"primary"` for main, or a foreign repo id)
  - `:model_id` — legacy provider/model profile id (`nil` → configured default)
  - `:model_spec` — task selection map with `provider_profile_id`, `model`, and optional `reasoning_effort` (not a ReqLLM model identifier)
  - `:foreign_repos` — list of foreign repos available to this agent
  - `:repo_notes` — the already-rendered git-submodules note block (markdown text) for this agent's repo tree, or `nil` when the repo has no submodules (or detection failed)
  - `:archive` — whether task archiving is enabled
  - `:persistent_state` — whether durable per-run agent-state checkpoints are enabled for this task (threaded through `opts`)
  - `:task_id` — optional explicit task ID override
  - `:virtual_node` — `true` for a VCT virtual-node run (see the moduledoc). It is
    the flag every scheduler worktree/git seam reads to skip worktree creation,
    branch allocation, commits and merges for a node that has no repository of
    its own; `opts[:virtual_node]` is also carried on the spec so a persisted
    row round-trips the flag.
  - `:workspace` — the WRITABLE WORKSPACE run facts: a `%EvoGit.Core.Workspace{}`
    or its atom-/string-keyed map form (normalized with
    `EvoGit.Core.Workspace.from_opts/1`); `nil`/absent for every other spec.
  - `:workspace_view` — the agent's private workspace VIEW directory.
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
      foreign_repos: Keyword.get(opts, :foreign_repos, []),
      repo_notes: Keyword.get(opts, :repo_notes),
      virtual_node: Keyword.get(opts, :virtual_node, false) == true,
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
