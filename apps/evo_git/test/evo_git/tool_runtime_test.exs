defmodule EvoGit.ToolRuntimeTest do
  @moduledoc """
  Pins the contract of the MANAGED tool-call runtime `EvoGit.ToolRuntime`
  (`execute_batch/2` → `EvoGit.ToolRuntime.Executor`) by driving it DIRECTLY
  with an explicit `%EvoGit.ToolRuntime.Request{}`:

    * batch PARTITION — the serial (file-mutating) group runs in request order
      and BEFORE the concurrent group, and results come back sorted by index;
    * real PARALLEL overlap — two non-serial calls are provably inside their
      tool bodies at the same time (each fake parks on `receive` until the test
      releases it, so no fixed sleep is involved);
    * the scheduler TOOL SLOT gate — a per-call permit attributed to the request's
      `agent_id`, released after completion or timeout, while cheap calls bypass it;
    * per-call TIMEOUT — the exact `Error: Tool execution timed out after …`
      result plus a `:killed` tracking record;
    * CONTEXT PROPAGATION into the spawned tool tasks — tmpdir, owner identity
      (`:evogit_agent_id` / `:evogit_task_id` / `:evogit_agent_pid`), repo paths
      and the ROLE-GUARD inputs (`:repo_less` / `:evogit_repo_id`) — the gap this runtime closed, because a spawned task
      has an EMPTY process dictionary;
    * `EvoGit.ProcessManager` TRACKING — one `:tool_call` execution per call,
      `command` set only for the platform shell call, the PER-CALL backend
      (`:builtin` for a tool that ran inside the BEAM, the batch's resolved
      sandbox backend for the shell call, classified by
      `Execution.builtin?/1` / `external?/1`) and the terminal facts
      (`:no_os_process`, `:timeout` with no exit code, `{:crashed, detail}`).

  ## The fake-tool seam (app env, test-only)

  `EvoGit.Agent.Tools.execute/5` consults the app env
  `:evo_git, :tool_dispatch_test_tools` — a map of
  `internal_tool_key => fun.(args, repo_path, repo_root, node_path)` — AFTER the
  two write guards and BEFORE built-in dispatch, passing the fun's return value
  through verbatim. The env is unset in production, so dispatch is
  byte-identical there; it is installed per test and restored in `on_exit`.

  The registry is keyed by the INTERNAL dispatch key (`ToolNames.normalize/1`
  runs first), so the platform shell tool's key is
  `EvoGit.Agent.ToolNames.shell_tool_name/0` while the tool call the runtime
  receives is named `bash` — which is also what makes the shell-command tracking
  assertion (alias-aware `command` detection) meaningful.

  ## Tracking isolation

  Every assertion is FILTERED by a per-test UNIQUE `agent_id`
  (`9_900_000 + :erlang.unique_integer([:positive])`), so the app-global
  `EvoGit.ProcessManager` registry and the app-global
  `EvoGit.AgentScheduler`'s `tool_permits` map are read in isolation — the
  runtime resolves `EvoGit.ProcessManager.server/0` from the CALLING process,
  and the concurrent group runs in `Task.async_stream` workers that do not
  inherit a test process dictionary, so no per-process registry override is
  possible here.

  Serialized (`async: false`) by the app-global scheduler capacity override in
  the saturation regression and the fake-tool registry app env
  `:evo_git, :tool_dispatch_test_tools` — a single BEAM-global key that needs a
  DIFFERENT value per test and is shared with `agent/tool_output_integration_test.exs`
  and `agent/tool_dispatch_containment_test.exs`, so the three modules must never
  overlap. Everything else here is concurrent-safe: no agent-state ETS rows are
  written at all (the runtime needs none — the slot gate is keyed by the request's
  `agent_id` and the tracking records are filtered by it).
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias EvoGit.Agent.ToolNames
  alias EvoGit.AgentScheduler
  alias EvoGit.ProcessManager
  alias EvoGit.ProcessManager.Execution
  alias EvoGit.TaskTmpdir
  alias EvoGit.ToolRuntime
  alias EvoGit.ToolRuntime.Tracking

  alias ReqLLM.ToolCall

  # Non-existent on purpose: the fake tools never touch the filesystem, and the
  # runtime only records the paths (tool `cwd`, tracking `cwd`/`repo_root`).
  @repo_path "/nonexistent/genesis-tool-runtime/worktree"
  @repo_root "/nonexistent/genesis-tool-runtime/repo"
  @node_path "./src/auth"
  # The workspace-run facts of the sandbox-grant section: the backend records
  # into this ETS table, and the VCT root repository is a REAL directory the
  # test creates (the sandbox derivation accepts it only when `File.dir?/1`).
  @grant_table :tool_runtime_sandbox_grant

  # Per-call ceiling the requests are built with. Generous so no case depends on
  # the ambient `[:scheduler, :max_tool_timeout]` configuration; the timeout case
  # uses an explicit `timeout` argument instead (which is what `resolve_timeout/4`
  # honours first).
  @max_timeout 30_000

  # Explicit timeout is distinct from the request ceiling and leaves time for
  # the tool body to report its held permit before the timer expires.
  @explicit_timeout 250

  # Upper bound for every "wait for another process" step. Event-driven (a
  # `receive` or a bounded poll), never a fixed sleep.
  @wait_ms 5_000

  setup do
    # Unique per test: every tracking / slot assertion filters on it.
    agent_id = 9_900_000 + :erlang.unique_integer([:positive])
    task_id = "tool_runtime_test_#{:erlang.unique_integer([:positive])}"

    %{agent_id: agent_id, task_id: task_id}
  end

  # ---------------------------------------------------------------------------
  # 1. Serial phase: request order, BEFORE the parallel phase
  # ---------------------------------------------------------------------------

  test "runs the serial (file-mutating) group in request order, before the parallel group", %{
    agent_id: agent_id,
    task_id: task_id
  } do
    parent = self()

    install_fake_tools(%{
      "write_file" => event_tool(parent, "write_file"),
      "edit_file" => event_tool(parent, "edit_file"),
      "read_file" => event_tool(parent, "read_file")
    })

    # Two SERIAL (`EvoGit.Agent.Tools.serial_tool?/1`) calls and one parallel
    # call, in request order.
    calls =
      indexed([
        tool_call("write_file", %{"file_path" => "./a.txt", "content" => "a"}),
        tool_call("edit_file", %{
          "file_path" => "./a.txt",
          "old_text" => "a",
          "new_text" => "b"
        }),
        tool_call("read_file", %{"file_path" => "./a.txt"})
      ])

    expected_ids = Enum.map(calls, fn {call, _index} -> call.id end)

    results = ToolRuntime.execute_batch(calls, request(agent_id, task_id))

    # The tool THE TEST observed running, in completion order: both file
    # mutations first (sequentially, in request order), then the concurrent one.
    assert collect_events() == ["write_file", "edit_file", "read_file"]

    assert [
             {0, write_id, "write_file", "write_file ok"},
             {1, edit_id, "edit_file", "edit_file ok"},
             {2, read_id, "read_file", "read_file ok"}
           ] = results

    assert [write_id, edit_id, read_id] == expected_ids
  end

  # ---------------------------------------------------------------------------
  # 2. Parallel phase: real overlap
  # ---------------------------------------------------------------------------

  test "overlaps two non-serial tool calls inside the concurrent group", %{
    agent_id: agent_id,
    task_id: task_id
  } do
    parent = self()

    # Two DISTINCT non-serial tools (`rg` and `glob`). Each fake announces that
    # it is inside the tool body and then PARKS until released, so receiving
    # BOTH announcements proves both were inside their tool at the same time.
    install_fake_tools(%{
      "rg" => blocking_tool(parent, "rg"),
      "glob" => blocking_tool(parent, "glob")
    })

    calls =
      indexed([
        tool_call("rg", %{"pattern" => "defmodule"}),
        tool_call("glob", %{"pattern" => "**/*.ex"})
      ])

    # `execute_batch/2` blocks its caller, so it runs in a task: the TEST process
    # has to stay free to release the parked tool bodies.
    batch =
      Task.async(fn -> ToolRuntime.execute_batch(calls, request(agent_id, task_id)) end)

    assert_receive {:tool_started, "rg", rg_pid}, @wait_ms
    assert_receive {:tool_started, "glob", glob_pid}, @wait_ms

    # Both tool tasks are alive and BLOCKED inside their tool body right now —
    # the concurrency is real, not merely an interleaving of fast calls.
    assert Process.alive?(rg_pid)
    assert Process.alive?(glob_pid)

    send(rg_pid, :release)
    send(glob_pid, :release)

    assert [{0, _, "rg", "rg ok"}, {1, _, "glob", "glob ok"}] =
             Task.await(batch, @wait_ms)
  end

  # ---------------------------------------------------------------------------
  # 3. Tool slot gate
  # ---------------------------------------------------------------------------

  test "holds the scheduler tool slot for the request's agent_id and releases it after the batch",
       %{
         agent_id: agent_id,
         task_id: task_id
       } do
    parent = self()

    install_fake_tools(%{
      "rg" => blocking_tool(parent, "rg")
    })

    # The unique id guarantees the slot is not held by anything else yet.
    refute slot_held?(agent_id)

    calls = indexed([tool_call("rg", %{"pattern" => "defmodule"})])

    batch =
      Task.async(fn -> ToolRuntime.execute_batch(calls, request(agent_id, task_id)) end)

    assert_receive {:tool_started, "rg", tool_pid}, @wait_ms

    # While the tool body runs, the REAL scheduler has granted the slot to this
    # agent id (read-only assertion: nothing is mutated by `:sys.get_state/1`).
    assert slot_held?(agent_id)

    send(tool_pid, :release)

    assert [{0, _, "rg", "rg ok"}] = Task.await(batch, @wait_ms)

    # Check the attributed permit is gone after the managed call returns.
    assert wait_until(fn -> not slot_held?(agent_id) end, @wait_ms)
  end

  @tag :tmp_dir
  test "real builtin reads and job listing progress while expensive dispatch is saturated", %{
    agent_id: agent_id,
    task_id: task_id,
    tmp_dir: tmp_dir
  } do
    # This test also mutates the app-global scheduler's capacity, restored below.
    previous = :sys.get_state(AgentScheduler).max_tool_concurrency
    AgentScheduler.update_config(max_tool_concurrency: 1)
    on_exit(fn -> AgentScheduler.update_config(max_tool_concurrency: previous) end)

    parent = self()
    install_fake_tools(%{"rg" => blocking_tool(parent, "rg")})
    owner = self()

    req =
      request(agent_id, task_id,
        agent_pid: owner,
        repo_path: tmp_dir,
        repo_root: tmp_dir,
        node_path: "./"
      )

    holder =
      Task.async(fn ->
        ToolRuntime.execute_batch(indexed([tool_call("rg", %{"pattern" => "held"})]), req)
      end)

    on_exit(fn -> if Process.alive?(holder.pid), do: Process.exit(holder.pid, :kill) end)
    assert_receive {:tool_started, "rg", tool_pid}, @wait_ms
    assert slot_held?(agent_id)

    competitor_id = agent_id + 1_000_000_000

    competitor =
      Task.async(fn ->
        ToolRuntime.execute_batch(
          indexed([tool_call("rg", %{"pattern" => "queued"})]),
          request(competitor_id, task_id, agent_pid: owner)
        )
      end)

    on_exit(fn -> if Process.alive?(competitor.pid), do: Process.exit(competitor.pid, :kill) end)

    assert wait_until(
             fn ->
               :sys.get_state(AgentScheduler).tool_permits
               |> Enum.any?(fn {_, entry} ->
                 entry.agent_id == competitor_id and entry.status == :waiting
               end)
             end,
             @wait_ms
           )

    File.write!(Path.join(tmp_dir, "cheap.txt"), "cheap dispatch made progress")

    # No fake for either name: these run the actual builtin implementations.
    cheap =
      Task.async(fn ->
        ToolRuntime.execute_batch(
          indexed([
            tool_call("read", %{"file_path" => "cheap.txt"}),
            tool_call("jobs", %{})
          ]),
          req
        )
      end)

    assert [{0, _, "read", text}, {1, _, "jobs", "(no background jobs)"}] =
             Task.await(cheap, @wait_ms)

    assert text =~ "cheap dispatch made progress"
    assert slot_held?(agent_id)
    refute slot_held?(competitor_id)
    refute_received {:tool_started, "rg", _}

    send(tool_pid, :release)
    assert [{0, _, "rg", "rg ok"}] = Task.await(holder, @wait_ms)
    assert_receive {:tool_started, "rg", competitor_pid}, @wait_ms
    assert slot_held?(competitor_id)
    send(competitor_pid, :release)
    assert [{0, _, "rg", "rg ok"}] = Task.await(competitor, @wait_ms)
    assert wait_until(fn -> not slot_held?(competitor_id) end, @wait_ms)
  end

  # ---------------------------------------------------------------------------
  # 4. Timeout
  # ---------------------------------------------------------------------------

  test "kills a timed-out call and reports the exact timeout message", %{
    agent_id: agent_id,
    task_id: task_id
  } do
    parent = self()

    install_fake_tools(%{
      "rg" => fn args, repo_path, repo_root, node_path ->
        send(parent, {:timeout_slot_held, slot_held?(agent_id), self()})
        never_returning_tool().(args, repo_path, repo_root, node_path)
      end
    })

    calls =
      indexed([
        tool_call("rg", %{
          "pattern" => "defmodule",
          "timeout" => @explicit_timeout
        })
      ])

    assert [{0, _, "rg", output}] =
             ToolRuntime.execute_batch(calls, request(agent_id, task_id))

    assert output ==
             "Error: Tool execution timed out after #{@explicit_timeout}ms. " <>
               "Some output may have been partially captured by the tool."

    assert_receive {:timeout_slot_held, true, tool_pid}, @wait_ms
    refute Process.alive?(tool_pid)
    assert wait_until(fn -> not slot_held?(agent_id) end, @wait_ms)

    # A subsequent expensive call can acquire capacity after timeout cleanup.
    install_fake_tools(%{"rg" => event_tool(self(), "rg")})

    assert [{0, _, "rg", "rg ok"}] =
             ToolRuntime.execute_batch(
               indexed([tool_call("rg", %{"pattern" => "after timeout"})]),
               request(agent_id, task_id)
             )

    # The tracking record settles as `:killed` and names the real timeout.
    assert [%{id: execution_id, status: :killed}] =
             Enum.filter(tool_executions(agent_id, "rg"), &(&1.status == :killed))

    assert {:ok, %{status: :killed, reason: :timeout, exit_code: nil}} =
             ProcessManager.get(execution_id)
  end

  # ---------------------------------------------------------------------------
  # 5. Context propagation (the gap this runtime closes)
  # ---------------------------------------------------------------------------

  test "installs the request's role, owner and tmpdir context inside the tool task", %{
    agent_id: agent_id,
    task_id: task_id
  } do
    install_fake_tools(%{"read_file" => echo_context_tool()})

    taskdir = "/nonexistent/genesis-tool-runtime/taskdir_#{:erlang.unique_integer([:positive])}"

    request =
      request(agent_id, task_id,
        agent_pid: self(),
        taskdir: taskdir,
        role: %{
          repo_less: true,
          repo_id: "lib"
        }
      )

    assert [{0, _, "read_file", output}] =
             ToolRuntime.execute_batch(
               indexed([tool_call("read_file", %{"file_path" => "./a.txt"})]),
               request
             )

    assert output =~ "repo_less=true"
    assert output =~ ~s(repo_id="lib")
    assert output =~ "agent_id=#{agent_id}"
    assert output =~ ~s(task_id="#{task_id}")
    # The AGENT pid, never the tool task's own pid.
    assert output =~ "agent_pid=#{inspect(self())}"
    assert output =~ ~s(repo_path="#{@repo_path}")
    assert output =~ ~s(repo_root="#{@repo_root}")
    assert output =~ ~s(taskdir="#{taskdir}")
  end

  test "installs the default empty role when the request carries none", %{
    agent_id: agent_id,
    task_id: task_id
  } do
    install_fake_tools(%{"read_file" => echo_context_tool()})

    assert [{0, _, "read_file", output}] =
             ToolRuntime.execute_batch(
               indexed([tool_call("read_file", %{"file_path" => "./a.txt"})]),
               request(agent_id, task_id)
             )

    assert output =~ "repo_less=false"
    assert output =~ "repo_id=nil"
    # A normal request installs NO workspace fact at all, so its tool task's
    # process dictionary stays byte-identical.
    assert output =~ "workspace_members="
    assert output =~ "workspace_point=nil"
    assert output =~ "member_worktrees="
    assert output =~ "vct_point=nil"
    assert output =~ "agent_id=#{agent_id}"
    assert output =~ ~s(task_id="#{task_id}")
    assert output =~ "agent_pid=#{inspect(self())}"
    assert output =~ ~s(taskdir=nil)
  end

  test "installs the workspace scope facts inside the tool task", %{
    agent_id: agent_id,
    task_id: task_id
  } do
    install_fake_tools(%{"read_file" => echo_context_tool()})

    point = "vct:///workspaces/demo"
    workspace = workspace_map(point, ["alpha", "beta"])

    request =
      request(agent_id, task_id,
        role: %{
          vct_point: point,
          workspace_point: point,
          workspace: workspace,
          workspace_view: "/nonexistent/vct/workspaces/demo",
          member_worktrees: %{"alpha" => "/nonexistent/workers/alpha"}
        }
      )

    assert [{0, _, "read_file", output}] =
             ToolRuntime.execute_batch(
               indexed([tool_call("read_file", %{"file_path" => "./a.txt"})]),
               request
             )

    assert output =~ "workspace_members=alpha,beta"
    assert output =~ ~s(workspace_point="#{point}")
    assert output =~ "member_worktrees=alpha"
    assert output =~ ~s(vct_point="#{point}")
  end

  test "folds the CALLER's workspace facts into the role when the request omits them", %{
    agent_id: agent_id,
    task_id: task_id
  } do
    install_fake_tools(%{"read_file" => echo_context_tool()})

    point = "vct:///workspaces/caller-fallback"
    Process.put(:workspace, workspace_map(point, ["gamma"]))
    Process.put(:workspace_point, point)
    Process.put(:vct_point, point)

    on_exit(fn ->
      Process.delete(:workspace)
      Process.delete(:workspace_point)
      Process.delete(:vct_point)
    end)

    # A request whose role carries NO workspace keys at all.
    assert [{0, _, "read_file", output}] =
             ToolRuntime.execute_batch(
               indexed([tool_call("read_file", %{"file_path" => "./a.txt"})]),
               request(agent_id, task_id)
             )

    assert output =~ "workspace_members=gamma"
    assert output =~ ~s(workspace_point="#{point}")
    assert output =~ ~s(vct_point="#{point}")
  end

  # ---------------------------------------------------------------------------
  # 5b. The workspace SANDBOX carrier reaches tool execution
  #
  # The defect this pins: `EvoGit.Sandbox.workspace_spec_opts/0` keys the member
  # write grant on `Process.get(:workspace_members)`, but a spawned tool task
  # starts with an EMPTY process dictionary. `install_workspace_role/1` must
  # re-install the SAME `[%{id, path, worktree}]` carrier the session/worker
  # uses, or every sandboxed shell in a workspace run falls back to the plain
  # `backend.run(cwd, …)` grant with cwd = the workspace directory only.
  #
  # The sandbox backend is pinned through the call-time seam and records the
  # opts the DISPATCHER built INSIDE the tool task, so the assertions read the
  # real spec inputs.
  # ---------------------------------------------------------------------------
  describe "the workspace sandbox grant reaches tool execution" do
    setup do
      :ets.new(@grant_table, [:named_table, :public, :bag])

      on_exit(fn ->
        case :ets.whereis(@grant_table) do
          :undefined -> :ok
          table -> :ets.delete(table)
        end
      end)

      previous = Application.get_env(:evo_git, :sandbox_backend_override)
      Application.put_env(:evo_git, :sandbox_backend_override, __MODULE__.SandboxGrantBackend)

      on_exit(fn ->
        case previous do
          nil -> Application.delete_env(:evo_git, :sandbox_backend_override)
          _ -> Application.put_env(:evo_git, :sandbox_backend_override, previous)
        end
      end)

      EvoGit.Sandbox.None.reset_read_only_warning()
      on_exit(fn -> EvoGit.Sandbox.None.reset_read_only_warning() end)

      # A REAL VCT root repository directory: the sandbox accepts the VCT root
      # only when `File.dir?/1` holds, and derives it from the workspace
      # directory's `<vct>/.genesis/workers/<worktree>/workspaces/<slug>` shape.
      vct_root =
        Path.join([
          System.tmp_dir!(),
          "genesis-tool-runtime",
          "vct-#{System.unique_integer([:positive])}"
        ])

      File.mkdir_p!(Path.join(vct_root, ".git"))
      on_exit(fn -> File.rm_rf(vct_root) end)

      workspace_dir =
        Path.join([vct_root, ".genesis", "workers", "worker_T1_A1", "workspaces", "demo"])

      %{vct_root: vct_root, workspace_dir: workspace_dir}
    end

    test "a 2-member workspace tool task gets every member write root, every member git dir and the VCT root",
         %{agent_id: agent_id, task_id: task_id, vct_root: vct_root, workspace_dir: workspace_dir} do
      install_fake_tools(%{"read_file" => sandbox_dispatch_tool()})
      point = "vct:///workspaces/demo"

      request =
        request(agent_id, task_id,
          role: %{
            workspace: workspace_map(point, ["alpha", "beta"]),
            workspace_view: workspace_dir,
            workspace_context_root: workspace_dir,
            member_worktrees: %{
              "alpha" => "/nonexistent/workers/alpha",
              "beta" => "/nonexistent/workers/beta"
            }
          }
        )

      assert [{0, _, "read_file", _output}] =
               ToolRuntime.execute_batch(
                 indexed([tool_call("read_file", %{"file_path" => "./a.txt"})]),
                 request
               )

      assert [{:backend_run, 5, args, opts}] = grant_records()
      # The tool task's cwd is the agent's workspace directory inside its VCT
      # worktree; the framework root stays the ordinary request repo root.
      assert args == [workspace_dir, "true", [], @repo_root]

      # ONE write root per member worktree, in workspace MEMBER order, plus the
      # workspace directory itself (the workspace `CONTEXT.md` anchor).
      assert opts[:write_roots] == [
               "/nonexistent/workers/alpha",
               "/nonexistent/workers/beta",
               workspace_dir
             ]

      # EVERY member's git metadata dir PLUS the VCT root repository's own,
      # derived from the workspace directory's `.genesis/workers/...` shape.
      assert opts[:git_metadata_dir] == [
               "/nonexistent/members/alpha/.git",
               "/nonexistent/members/beta/.git",
               Path.join(vct_root, ".git")
             ]

      # macOS narrowing: the workspace's OWN context path, always present.
      assert opts[:workspace_write_paths] == [workspace_dir]
    end

    test "an ordinary tool task keeps the byte-identical 4-arity dispatch",
         %{agent_id: agent_id, task_id: task_id} do
      install_fake_tools(%{"read_file" => sandbox_dispatch_tool()})

      assert [{0, _, "read_file", _output}] =
               ToolRuntime.execute_batch(
                 indexed([tool_call("read_file", %{"file_path" => "./a.txt"})]),
                 request(agent_id, task_id)
               )

      assert [{:backend_run, 4, [_cwd, "true", [], @repo_root]}] = grant_records()
    end

    test "the :none backend reports the tool-enforced workspace posture",
         %{agent_id: agent_id, task_id: task_id} do
      Application.put_env(:evo_git, :sandbox_backend_override, EvoGit.Sandbox.None)
      Application.put_env(:evo_git, :sandbox_mode_override, :disabled)

      on_exit(fn ->
        Application.delete_env(:evo_git, :sandbox_mode_override)
      end)

      install_fake_tools(%{"read_file" => sandbox_dispatch_tool()})
      point = "vct:///workspaces/demo"

      request =
        request(agent_id, task_id,
          role: %{
            workspace: workspace_map(point, ["alpha"]),
            workspace_context_root: "/nonexistent/vct/workspaces/demo",
            member_worktrees: %{"alpha" => "/nonexistent/workers/alpha"}
          }
        )

      log =
        capture_log(fn ->
          assert [{0, _, "read_file", _output}] =
                   ToolRuntime.execute_batch(
                     indexed([tool_call("read_file", %{"file_path" => "./a.txt"})]),
                     request
                   )
        end)

      assert log =~ "no OS-level sandbox"
      assert log =~ "member worktrees are writable but protected only by the tool layer"
    end
  end

  # The pinned sandbox backend of the section above: it records WHICH arity the
  # dispatcher used and, for `run/5`, the opts it built. Records land in the ETS
  # table the test creates, because the dispatch happens inside a spawned tool
  # task (a `send/2` to `self()` would only reach the tool task itself).
  defmodule SandboxGrantBackend do
    @moduledoc false
    def enabled?, do: false

    def run(cwd, executable, args, repo_root) do
      record({:backend_run, 4, [cwd, executable, args, repo_root]})
      {"", 0}
    end

    def run(cwd, executable, args, repo_root, opts) do
      record({:backend_run, 5, [cwd, executable, args, repo_root], opts})
      {"", 0}
    end

    defp record(record) do
      case :ets.whereis(:tool_runtime_sandbox_grant) do
        :undefined -> :ok
        table -> :ets.insert(table, record)
      end

      :ok
    end
  end

  # ---------------------------------------------------------------------------
  # 6. ProcessManager tracking
  # ---------------------------------------------------------------------------

  test "records one :tool_call execution per call, with a command only for the shell call", %{
    agent_id: agent_id,
    task_id: task_id
  } do
    install_fake_tools(%{
      ToolNames.shell_tool_name() => fn _args, _repo_path, _repo_root, _node_path ->
        "On branch main"
      end,
      "read_file" => fn _args, _repo_path, _repo_root, _node_path -> "file body" end
    })

    calls =
      indexed([
        tool_call("bash", %{"command" => "git status"}),
        tool_call("read_file", %{"file_path" => "./a.txt"})
      ])

    assert [{0, _, "bash", "On branch main"}, {1, _, "read_file", "file body"}] =
             ToolRuntime.execute_batch(calls, request(agent_id, task_id))

    executions = ProcessManager.list(agent_id: agent_id)
    assert length(executions) == 2

    Enum.each(executions, fn execution ->
      assert execution.kind == :tool_call
      assert execution.agent_id == agent_id
      assert execution.task_id == task_id
      assert execution.status == :completed
      assert execution.runtime == :foreground
      assert execution.owner_pid == self()
      assert execution.cwd == @repo_path
      assert execution.repo_root == @repo_root
    end)

    # The shell call (model-facing `bash`, dispatch key `run_bash`/`run_powershell`)
    # is the ONLY one that carries the command text and a command label.
    shell = Enum.find(executions, &(&1.tool == "bash"))
    assert shell.command == "git status"
    assert shell.label == "bash: git status"

    # A non-shell call is tracked too, but never as a shell command.
    read = Enum.find(executions, &(&1.tool == "read_file"))
    assert read.command == nil
    assert read.label == "read_file"

    # The per-call BACKEND is what ran the call, not where the agent sits: a
    # non-shell tool ran inside the BEAM (`:builtin`, no OS process at all),
    # while the shell call carries the batch's resolved sandbox backend.
    assert read.backend == :builtin
    assert Execution.builtin?(read)
    refute Execution.external?(read)
    assert read.reason == :no_os_process
    assert read.os_pid == nil

    assert shell.backend == Tracking.backend()
    assert Execution.external?(shell)
    refute Execution.builtin?(shell)
    # A fake shell tool never reached the OS, so its terminal fact is the
    # executor's own `:no_os_process` — no exit code is ever fabricated.
    assert shell.reason == :no_os_process
    assert shell.exit_code == nil
  end

  test "records a crashing tool as :failed while the batch still returns the crash result", %{
    agent_id: agent_id,
    task_id: task_id
  } do
    install_fake_tools(%{
      "read_file" => fn _args, _repo_path, _repo_root, _node_path -> raise "boom" end
    })

    assert [{0, _, "read_file", output}] =
             ToolRuntime.execute_batch(
               indexed([tool_call("read_file", %{"file_path" => "./a.txt"})]),
               request(agent_id, task_id)
             )

    # Contained: the agent gets a normal, self-correcting tool result ...
    assert output =~ "Error: Tool execution crashed: ** (RuntimeError) boom"

    # ... and the call is recorded as a FAILED execution naming the crash.
    assert [%{tool: "read_file", status: :failed} = execution] =
             tool_executions(agent_id, "read_file")

    assert {:crashed, message} = execution.reason
    assert message =~ "boom"
    assert execution.exit_code == nil
  end

  # ---------------------------------------------------------------------------
  # 7. Result ordering + tool_call_id fallback
  # ---------------------------------------------------------------------------

  test "orders results by index and falls back to the tool name when the call has no id", %{
    agent_id: agent_id,
    task_id: task_id
  } do
    install_fake_tools(%{
      "rg" => fn _args, _repo_path, _repo_root, _node_path -> "rg ok" end,
      "glob" => fn _args, _repo_path, _repo_root, _node_path -> "glob ok" end
    })

    rg = tool_call("rg", %{"pattern" => "defmodule"})

    # A call with NO id: `tool_call_id` falls back to the tool NAME.
    no_id = %ToolCall{
      id: nil,
      type: "function",
      function: %{name: "glob", arguments: Jason.encode!(%{"pattern" => "**/*.ex"})}
    }

    # Deliberately handed over out of index order.
    calls = [{rg, 5}, {no_id, 2}]

    assert [
             {2, "glob", "glob", "glob ok"},
             {5, rg_id, "rg", "rg ok"}
           ] = ToolRuntime.execute_batch(calls, request(agent_id, task_id))

    assert rg_id == rg.id
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # Installs the test-only fake-tool registry (app env) for the duration of the
  # test and restores the previous value afterwards.
  defp install_fake_tools(tools) when is_map(tools) do
    previous = Application.get_env(:evo_git, :tool_dispatch_test_tools)
    Application.put_env(:evo_git, :tool_dispatch_test_tools, tools)

    on_exit(fn ->
      case previous do
        nil -> Application.delete_env(:evo_git, :tool_dispatch_test_tools)
        _ -> Application.put_env(:evo_git, :tool_dispatch_test_tools, previous)
      end
    end)
  end

  # The ONE request the runtime is driven with: everything is explicit so no case
  # depends on ambient agent state, and `max_timeout` is pinned.
  defp request(agent_id, task_id, overrides \\ []) do
    attrs =
      Keyword.merge(
        [
          agent_id: agent_id,
          task_id: task_id,
          agent_pid: self(),
          repo_path: @repo_path,
          repo_root: @repo_root,
          node_path: @node_path,
          taskdir: nil,
          max_timeout: @max_timeout,
          delegation_level: :high,
          agent_module: EvoGit.Agents.Executor
        ],
        overrides
      )

    EvoGit.ToolRuntime.Request.new(attrs)
  end

  # `indexed_calls` shape the runtime expects: `[{call, index}]`.
  defp indexed(calls), do: Enum.with_index(calls)

  defp tool_call(name, args) do
    id = "call_#{name}_#{:erlang.unique_integer([:positive])}"
    ReqLLM.ToolCall.new(id, name, Jason.encode!(args))
  end

  # A fake tool that reports, from INSIDE its tool task, that it ran.
  defp event_tool(parent, name) do
    fn _args, _repo_path, _repo_root, _node_path ->
      send(parent, {:tool_event, name})
      "#{name} ok"
    end
  end

  # A fake tool that announces it is inside the tool body and then PARKS until
  # the test releases it — the proof of real overlap.
  defp blocking_tool(parent, name) do
    fn _args, _repo_path, _repo_root, _node_path ->
      send(parent, {:tool_started, name, self()})

      receive do
        :release -> "#{name} ok"
      after
        # Belt and braces: if the test never releases, answer instead of wedging
        # the suite (the assertion has already failed by then).
        @wait_ms -> "#{name} never released"
      end
    end
  end

  # A fake tool that never returns — only the per-call timeout can end it.
  defp never_returning_tool do
    fn _args, _repo_path, _repo_root, _node_path ->
      receive do
        :never -> :ok
      end
    end
  end

  # A fake tool that echoes the CONTEXT the runtime installed in ITS tool task
  # (a spawned task starts with an empty process dictionary).
  defp echo_context_tool do
    fn _args, _repo_path, _repo_root, _node_path ->
      [
        "repo_less=#{inspect(Process.get(:repo_less))}",
        "repo_id=#{inspect(Process.get(:evogit_repo_id))}",
        "agent_id=#{inspect(Process.get(:evogit_agent_id))}",
        "task_id=#{inspect(Process.get(:evogit_task_id))}",
        "agent_pid=#{inspect(Process.get(:evogit_agent_pid))}",
        "repo_path=#{inspect(Process.get(:repo_path))}",
        "repo_root=#{inspect(Process.get(:genesis_repo_root))}",
        "workspace_members=#{workspace_member_ids()}",
        "workspace_point=#{inspect(Process.get(:workspace_point))}",
        "member_worktrees=#{member_worktree_ids()}",
        "vct_point=#{inspect(Process.get(:vct_point))}",
        "taskdir=#{inspect(TaskTmpdir.current())}"
      ]
      |> Enum.join(";")
    end
  end

  # A fake tool that runs the REAL sandbox dispatcher from INSIDE its tool task,
  # so the recorded call shape is whatever the installed process dictionary
  # produced (the workspace carrier included).
  defp sandbox_dispatch_tool do
    fn _args, _repo_path, _repo_root, _node_path ->
      cwd =
        case Process.get(:workspace_view) do
          view when is_binary(view) and view != "" -> view
          _absent -> @repo_path
        end

      {"", 0} = EvoGit.Sandbox.run(cwd, "true", [], Process.get(:genesis_repo_root))
      "sandbox dispatched"
    end
  end

  # The sandbox backend records the pinned backend captured (:bag → newest last).
  defp grant_records, do: :ets.tab2list(@grant_table)

  # The ordered member ids of the workspace facts installed in THIS tool task.
  defp workspace_member_ids do
    case Process.get(:workspace) do
      %{"members" => members} when is_list(members) ->
        members |> Enum.map(&(&1["id"] || &1[:id])) |> Enum.join(",")

      _absent ->
        ""
    end
  end

  # The sorted member ids that own a worktree in THIS tool task.
  defp member_worktree_ids do
    case Process.get(:member_worktrees) do
      %{} = worktrees when map_size(worktrees) > 0 ->
        worktrees |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort() |> Enum.join(",")

      _absent ->
        ""
    end
  end

  # The string-keyed workspace facts a live agent carries (the shape the
  # scheduler installs on the process dictionary).
  defp workspace_map(point, member_ids) do
    members =
      member_ids
      |> Enum.with_index()
      |> Enum.map(fn {id, index} ->
        %{
          "id" => id,
          "role" => if(index == 0, do: "primary", else: "member"),
          "name" => id,
          "path" => "/nonexistent/members/#{id}",
          "point" => "vct:///projects/#{id}"
        }
      end)

    %{
      "point" => point,
      "slug" => point |> String.split("/", trim: true) |> List.last(),
      "name" => "demo",
      "description" => nil,
      "path" => "/nonexistent/vct/workspaces/demo",
      "members" => members
    }
  end

  # Drains the `{:tool_event, name}` messages the fake tools sent, in the order
  # the TEST process received them (the batch has already returned, so every
  # event is in the mailbox).
  defp collect_events(acc \\ []) do
    receive do
      {:tool_event, name} -> collect_events([name | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Explicit per-call permits, not the legacy agent-keyed tool_holders set.
  defp slot_held?(agent_id) do
    %{tool_permits: permits} = :sys.get_state(AgentScheduler)

    Enum.any?(permits, fn {_, entry} ->
      entry.agent_id == agent_id and entry.status == :granted
    end)
  end

  # Bounded poll for a cross-process condition (never a fixed sleep).
  defp wait_until(fun, timeout_ms) when is_function(fun, 0) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(1)
        do_wait_until(fun, deadline)
    end
  end

  # Every `:tool_call` execution this test's agent recorded for one tool.
  defp tool_executions(agent_id, tool) do
    agent_id
    |> then(&ProcessManager.list(agent_id: &1))
    |> Enum.filter(&(&1.kind == :tool_call and &1.tool == tool))
  end
end
