defmodule EvoGit.Agent.Result do
  @moduledoc """
  Structured result of a completed agent run.

  When an agent finishes its work — by replying with no tool calls, whose text
  IS the report — it produces
  a `%Result{}` struct capturing the outcome — including the human-readable
  result string, the commit SHA of any changes made, and optional metadata
  such as tag, branch, base commit, `repo_id` (string identifying which
  repo this result belongs to, `nil` for backward compat), cumulative
  `usage` (token and cost tracking, `nil` for backward compat),
  `agent_count` (total agents spawned including subagents, `nil` for
  backward compat) and `member_commits` (map of WORKSPACE member `id` → that
  member's commit SHA for a workspace run, default `%{}` and empty for every
  other run).

  A WORKSPACE run additionally records the commit that landed the workspace's
  own `CONTEXT.md` on the agent's VCT branch (`workspace_commit`) and that
  branch's name (`workspace_branch`); both are `nil` for every other run.
  """

  alias EvoGit.Agent.Usage

  @enforce_keys [:result, :commit_sha]
  defstruct [
    :result,
    :commit_sha,
    tag: nil,
    branch: nil,
    base_commit: nil,
    repo_id: nil,
    usage: nil,
    agent_count: nil,
    member_commits: %{},
    workspace_commit: nil,
    workspace_branch: nil
  ]

  @type t :: %__MODULE__{
          result: String.t(),
          # `nil` means NO commit / repo-less run (a repo-less agent has no
          # worktree), so consumers must not treat this field as total.
          commit_sha: String.t() | nil,
          tag: String.t() | nil,
          branch: String.t() | nil,
          base_commit: String.t() | nil,
          repo_id: String.t() | nil,
          usage: Usage.t() | nil,
          agent_count: pos_integer() | nil,
          # WORKSPACE runs only: one commit SHA per member `id` (the agent's own
          # commits, collected in the agent process). Empty for every ordinary
          # run, so a single-repo result is byte-identical.
          member_commits: %{String.t() => String.t()},
          # WORKSPACE runs only: the commit that landed the workspace's own
          # `CONTEXT.md` on the agent's VCT branch, and that branch's name.
          # `nil` for every other run.
          workspace_commit: String.t() | nil,
          workspace_branch: String.t() | nil
        }

  @doc """
  Creates a new `EvoGit.Agent.Result` struct.

  ## Parameters

    * `result`      — human-readable summary of what the agent accomplished
    * `commit_sha`  — SHA of the commit produced by the agent, or `nil` when the
      run produced no commit (a repo-less agent has no worktree)
    * `opts`        — optional keyword list (`:tag`, `:branch`, `:base_commit`, `:repo_id`, `:usage`, `:agent_count`, `:member_commits`, `:workspace_commit`, `:workspace_branch`)

  ## Examples

      iex> EvoGit.Agent.Result.new("Fixed the bug", "abc123", tag: "fix")
      %EvoGit.Agent.Result{result: "Fixed the bug", commit_sha: "abc123", tag: "fix"}
  """
  @spec new(String.t(), String.t() | nil, keyword()) :: t()
  def new(result, commit_sha, opts \\ []) do
    %__MODULE__{
      result: result,
      commit_sha: commit_sha,
      tag: Keyword.get(opts, :tag),
      branch: Keyword.get(opts, :branch),
      base_commit: Keyword.get(opts, :base_commit),
      repo_id: Keyword.get(opts, :repo_id),
      usage: Keyword.get(opts, :usage),
      agent_count: Keyword.get(opts, :agent_count),
      member_commits: Keyword.get(opts, :member_commits, %{}),
      workspace_commit: Keyword.get(opts, :workspace_commit),
      workspace_branch: Keyword.get(opts, :workspace_branch)
    }
  end
end
