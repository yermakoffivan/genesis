defmodule EvoGit.ToolRuntime do
  @moduledoc """
  The MANAGED tool-call runtime: one request struct in, one function, and the
  agent owns no concurrency logic.

  `EvoGit.Agent.ToolDispatch.batch_execute_tools/5` resolves a
  `EvoGit.ToolRuntime.Request` from the agent's process dictionary and the
  scheduler, then hands the whole batch here. Everything execution-shaped lives
  in this node:

    * batch partition (serial file-mutating calls first, then the concurrent
      group) and result ordering — `EvoGit.ToolRuntime.Executor`;
    * per-call timeout resolution, the scheduler tool-slot gate, the spawned
      tool task and its failure containment — `EvoGit.ToolRuntime.Executor`;
    * `:tool_call` tracking in `EvoGit.ProcessManager` (record → terminal status,
      OS-handle kill on timeout) — `EvoGit.ToolRuntime.Tracking`;
    * installation of the per-call context (tmpdir, owner identity, role-guard
      inputs, virtual-node marker, execution id) inside every spawned tool task
      — because a spawned task does NOT inherit the caller's process dictionary;
    * the sanitize/truncation-feedback pipeline — `EvoGit.ToolRuntime.Output`.

  What stays AGENT-side: delegation-hint bookkeeping and the redundant-cd
  warning, which are process-dictionary state of the long-lived agent process
  and are applied afterwards, in request order, by
  `EvoGit.Agent.ToolDispatch.apply_tool_output_tracking/3`.
  """

  alias EvoGit.ToolRuntime.Executor
  alias EvoGit.ToolRuntime.Request

  @typedoc """
  The sanitized output of ONE tool call.

  A plain binary for an all-text result (the legacy shape), a
  `%EvoGit.Agent.ToolOutput{}` when the tool attached media, or `nil` when the
  tool produced no output at all.
  """
  @type output :: String.t() | EvoGit.Agent.ToolOutput.t() | nil

  @typedoc """
  One entry of a completed batch: `{index, tool_call_id, name, output}`.

  `index` is the call's position in the request (results come back sorted by
  it), `tool_call_id` is the provider's call id or a fallback identifier, `name`
  is the model-facing tool name (`nil` when the call carried none) and `output`
  is the sanitized `output()` — sanitized but NOT hint-adjusted.
  """
  @type result :: {non_neg_integer(), String.t(), String.t() | nil, output()}

  @doc """
  Executes a batch of standard (non-subagent) tool calls.

  `indexed_calls` is `[{ReqLLM.ToolCall.t(), index}]`; the request carries the
  agent/role identity the runtime needs. Returns
  `[{index, tool_call_id, name, output}]` SORTED BY INDEX, where `output` is the
  sanitized output (a plain binary for an all-text result, a
  `%EvoGit.Agent.ToolOutput{}` when media was attached, `nil` for no output) —
  sanitized but NOT hint-adjusted.
  """
  @spec execute_batch([{ReqLLM.ToolCall.t(), non_neg_integer()}], Request.t()) :: [result()]
  def execute_batch(indexed_calls, %Request{} = request) do
    Executor.execute_batch(indexed_calls, install_caller_role(request))
  end

  # `Request.new/1` is called from the AGENT process (`EvoGit.Agent.ToolDispatch`),
  # which owns the role markers on its process dictionary. Fold the virtual-node
  # marker in HERE so it always reaches the generated tool tasks even if the
  # request builder has not copied it: `:virtual_node` is ON when either the
  # request role or the calling process says so, and `:vct_point` falls back to
  # the caller's point. A normal agent has neither, so the role stays
  # `virtual_node: false, vct_point: nil`.
  #
  # The WORKSPACE-run facts are forwarded the same way and stay absent
  # (`nil`/`%{}`) for an ordinary agent: the request role wins, and a caller
  # value fills a gap the request builder left.
  defp install_caller_role(%Request{role: role} = request) do
    %{
      request
      | role: %{
          role
          | virtual_node: role.virtual_node == true or Process.get(:virtual_node) == true,
            vct_point: role.vct_point || caller_vct_point(),
            workspace: role.workspace || caller_map(:workspace),
            workspace_view: role.workspace_view || caller_path(:workspace_view),
            member_worktrees: member_worktrees(role.member_worktrees),
            workspace_context_root:
              role.workspace_context_root || caller_path(:workspace_context_root),
            workspace_primary_worktree:
              role.workspace_primary_worktree || caller_path(:workspace_primary_worktree),
            workspace_point: role.workspace_point || caller_path(:workspace_point)
        }
    }
  end

  defp caller_vct_point, do: caller_path(:vct_point)

  defp caller_path(key) do
    case Process.get(key) do
      value when is_binary(value) and value != "" -> value
      _absent -> nil
    end
  end

  defp caller_map(key) do
    case Process.get(key) do
      value when is_map(value) and map_size(value) > 0 -> value
      _absent -> nil
    end
  end

  defp member_worktrees(role_worktrees)
       when is_map(role_worktrees) and map_size(role_worktrees) > 0,
       do: role_worktrees

  defp member_worktrees(_absent), do: caller_map(:member_worktrees) || %{}
end
