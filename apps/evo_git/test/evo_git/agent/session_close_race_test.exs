defmodule EvoGit.Agent.Session.CloseRaceTest.InteractiveAgent do
  @moduledoc """
  The interactive stub role: yields instead of completing, so the session parks in
  `:awaiting_input` and a second exchange can be started on the same pid.
  """
  use EvoGit.Agent
  def system_prompt, do: "You are the close-race session stub agent."
  def available_tools, do: []
  def session_mode, do: :interactive
end

defmodule EvoGit.Agent.Session.CloseRaceTest do
  @moduledoc """
  The late-close contract of an interactive session.

  An interactive session publishes `{:agent_session_yield, agent_id, session_pid, text}`
  to the scheduler, and a consumer that reacts to it (the dashboard's "close" button)
  may call `EvoGit.Agent.Session.close/1` in the window where the exchange worker has
  already ended but the session has not settled its outcome. That close is PARKED and
  answered by the outcome (`:ok` on a yield), never refused as `{:bad_state, :running}`;
  a genuinely live exchange is still refused, and a worker that dies without an outcome
  answers the parked close instead of leaving it hanging.
  """
  use ExUnit.Case, async: true

  alias EvoGit.Agent.Session
  alias EvoGit.AgentScheduler.{AgentState, SchedMeta}
  alias EvoGit.AgentScheduler.Store, as: SchedStore

  @agent_id_base 9_980_000
  @await_budget_ms 30_000

  setup do
    agent_id = @agent_id_base + System.unique_integer([:positive])
    tmp_dir = Path.join(System.tmp_dir!(), "close_race_#{agent_id}")
    File.mkdir_p!(tmp_dir)
    :ok = SchedStore.put_agent_state(agent_id, agent_state(agent_id))
    :ok = SchedStore.put_sched_meta(agent_id, sched_meta(agent_id))

    on_exit(fn ->
      SchedStore.delete_agent_state(agent_id)
      SchedStore.delete_sched_meta(agent_id)
      SchedStore.clear_cancel_requested(agent_id)
      File.rm_rf(tmp_dir)
    end)

    %{agent_id: agent_id, tmp_dir: tmp_dir}
  end

  defp agent_state(_agent_id) do
    %AgentState{
      context_node: %EvoGit.Core.ContextNode{path: "./", repo: "[system]"},
      objective: "close race registration objective",
      parent_id: nil,
      archive: false,
      llm_model: nil,
      model_id: "close-race-test",
      max_turns: 128,
      max_retries: 3,
      max_depth: nil,
      repo_id: "primary",
      llm_context_window: 200_000,
      llm_generation_params: [temperature: 0.2]
    }
  end

  defp sched_meta(agent_id) do
    %SchedMeta{
      id: agent_id,
      depth: 0,
      task_id: "task-#{agent_id}",
      from: {self(), make_ref()},
      spec: %EvoGit.AgentSpec{
        context_node: %EvoGit.Core.ContextNode{path: "./", repo: "[system]"},
        phylo_node: nil,
        agent_module: EvoGit.Agent.Session.CloseRaceTest.InteractiveAgent,
        objective: "close race test objective",
        opts: [repo_less: true]
      }
    }
  end

  defp dispatch_ctx(ctx) do
    spec = %EvoGit.AgentSpec{
      context_node: %EvoGit.Core.ContextNode{path: "./", repo: "[system]"},
      phylo_node: nil,
      agent_module: EvoGit.Agent.Session.CloseRaceTest.InteractiveAgent,
      objective: "close race test objective",
      opts: [repo_less: true, task_tmpdir: ctx.tmp_dir]
    }

    meta = %EvoGit.AgentScheduler.SchedMeta{
      id: ctx.agent_id,
      depth: 0,
      spec: spec,
      task_id: "task-#{ctx.agent_id}"
    }

    [
      agent_id: ctx.agent_id,
      depth: 0,
      repo_root: ctx.tmp_dir,
      repo_id: "primary",
      worktree_path: Path.join(ctx.tmp_dir, "worker"),
      retries: 0,
      spec: spec,
      meta: meta,
      repo_less: true,
      repo_less_repo_path: ctx.tmp_dir,
      notify: self(),
      scheduler: self(),
      exchange_opts: ctx.exchange_opts
    ]
  end

  defp start_session(ctx, llm_call) do
    {:ok, pid} =
      Session.start_link(
        dispatch_ctx(%{
          agent_id: ctx.agent_id,
          tmp_dir: ctx.tmp_dir,
          exchange_opts: [llm_call: llm_call]
        })
      )

    Process.unlink(pid)
    ref = Process.monitor(pid)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    {ctx.agent_id, pid, ref}
  end

  defp blocking_llm_call(test_pid) do
    fn context, _tools, _params, _agent_id, _retries ->
      unless Process.get(:close_race_released) do
        send(test_pid, {:llm_blocked, self()})

        receive do
          :release -> Process.put(:close_race_released, true)
        after
          5_000 -> Process.put(:close_race_released, true)
        end
      end

      {:implicit_completion, response(context, "released yield"), "released yield"}
    end
  end

  defp yielding_llm_call(text) do
    fn context, _tools, _params, _agent_id, _retries ->
      {:implicit_completion, response(context, text), text}
    end
  end

  defp response(context, text) do
    message = %ReqLLM.Message{
      role: :assistant,
      content: [ReqLLM.Message.ContentPart.text(text)],
      tool_calls: nil
    }

    %ReqLLM.Response{
      id: "close-race-test-response",
      model: "test:model",
      context: ReqLLM.Context.append(context, message),
      message: message,
      usage: %{input_tokens: 100, output_tokens: 20, total_tokens: 120}
    }
  end

  # A `%Task{}` whose process is provably DEAD: the shape a `:running` session has in
  # the window between its exchange worker's exit and the queued outcome.
  defp dead_task do
    task = Task.async(fn -> :ok end)
    assert :ok = Task.await(task, 5_000)
    task
  end

  defp await_phase(pid, phase, timeout \\ @await_budget_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_await_phase(pid, phase, deadline)
  end

  defp do_await_phase(pid, phase, deadline) do
    case Session.inspect(pid, 200) do
      {:ok, %{phase: ^phase}} ->
        true

      _other ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(10)
          do_await_phase(pid, phase, deadline)
        else
          false
        end
    end
  end

  defp await_queue_len(pid, n, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_await_queue_len(pid, n, deadline)
  end

  defp do_await_queue_len(pid, n, deadline) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, len} when len >= n ->
        :ok

      _other ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(5)
          do_await_queue_len(pid, n, deadline)
        else
          flunk("session #{inspect(pid)} never queued #{n} message(s)")
        end
    end
  end

  describe "a close issued while the exchange worker has already ended" do
    test "is PARKED and settled :ok by the yield outcome", ctx do
      {id, pid, _ref} = start_session(ctx, blocking_llm_call(self()))
      assert_receive {:llm_blocked, worker}, @await_budget_ms
      assert await_phase(pid, :running)
      {:ok, %{state: state}} = Session.inspect(pid)

      :sys.suspend(pid)
      dead = dead_task()
      :sys.replace_state(pid, fn {phase, data} -> {phase, %{data | worker: dead}} end)

      close = Task.async(fn -> Session.close(pid) end)
      assert :ok = await_queue_len(pid, 1)
      :sys.resume(pid)

      # Parked: the close is NOT answered while the outcome is still in flight.
      assert Task.yield(close, 300) == nil

      send(pid, {:exchange_finished, dead.pid, {:yield, state, "parked yield"}})

      assert Task.await(close, @await_budget_ms) == :ok
      # The parked close finalizes DIRECTLY: no yield notice is published for a run that
      # is already closing, and the ONE terminal result still arrives.
      refute_receive {:agent_session_yield, ^id, ^pid, _text}, 200
      assert_receive {:agent_session_result, ^id, ^pid, _result}, @await_budget_ms
      # A second close after the parked one finalized is `:finished`, never a second result.
      assert Session.close(pid) in [{:error, :finished}, {:error, :not_found}]
      send(worker, :release)
    end

    test "is ANSWERED {:error, :finished} when the worker dies without an outcome", ctx do
      {id, pid, ref} = start_session(ctx, blocking_llm_call(self()))
      assert_receive {:llm_blocked, worker}, @await_budget_ms
      assert await_phase(pid, :running)

      :sys.suspend(pid)
      dead = dead_task()
      :sys.replace_state(pid, fn {phase, data} -> {phase, %{data | worker: dead}} end)

      close = Task.async(fn -> Session.close(pid) end)
      assert :ok = await_queue_len(pid, 1)
      :sys.resume(pid)
      assert Task.yield(close, 300) == nil

      # The worker's monitor fires instead of an outcome: the parked close is answered.
      send(pid, {:DOWN, make_ref(), :process, dead.pid, :shutdown})

      assert Task.await(close, @await_budget_ms) == {:error, :finished}
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, @await_budget_ms
      refute_receive {:agent_session_result, ^id, ^pid, _result}, 200
      send(worker, :release)
    end
  end

  test "a close on a genuinely LIVE exchange is still refused", ctx do
    {_id, pid, _ref} = start_session(ctx, blocking_llm_call(self()))
    assert_receive {:llm_blocked, worker}, @await_budget_ms
    assert await_phase(pid, :running)

    assert Session.close(pid) == {:error, {:bad_state, :running}}
    send(worker, :release)
    assert await_phase(pid, :awaiting_input)
  end

  test "a close issued on the yield notice always answers :ok, with exactly ONE result", ctx do
    {id, pid, _ref} = start_session(ctx, yielding_llm_call("first reply"))

    assert_receive {:agent_session_yield, ^id, ^pid, "first reply"}, @await_budget_ms

    assert Session.close(pid) == :ok
    assert_receive {:agent_session_result, ^id, ^pid, _result}, @await_budget_ms
    assert Session.close(pid) in [{:error, :finished}, {:error, :not_found}]
    refute_receive {:agent_session_result, ^id, ^pid, _second}, 300
  end
end
