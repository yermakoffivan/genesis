Code.require_file("../review_test_helper.exs", __DIR__)

defmodule EvoDashWeb.AgentsLive.TaskNavigationTest do
  # The real scheduler read-model rows are visible to every /agents mount;
  # the async AgentsLiveTest asserts on exact unfiltered lists and also
  # replaces the app-global list runner. Unique fixture IDs alone cannot isolate us.
  use EvoDashWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias EvoDash.Test.{Seam, SettingsAwait}
  alias EvoDashWeb.ReviewLiveTest.ConnectionManager
  alias EvoDashWeb.TestHelpers
  alias EvoGit.{AgentSpec, Store, TaskInfo}
  alias EvoGit.AgentScheduler.{AgentState, SchedMeta}
  alias EvoGit.Core.{ContextNode, PhyloGraphNode}

  @async_wait_budget_ms 30_000
  @moduletag :tmp_dir

  test "only running choices change the roster and All agents restores it in the same view", %{
    conn: conn,
    tmp_dir: project
  } do
    first = seed_task!(project)
    second = seed_task!(project)
    root = seed_agent!(first, project)
    child = seed_agent!(first, project, root)
    other = seed_agent!(second, project)

    excluded =
      for status <- [:pending, :awaiting_input, :paused, :completed],
          do: choice("not-#{status}", status)

    missing_status = Map.delete(choice("missing-status"), :status)
    preview = String.duplicate("x", 91)
    long_choice = %{choice(first) | opts: [objective: "Fix\n\t#{preview}not shown"]}
    label = "Fix #{preview}… — #{first}"
    install_choices([long_choice, choice(second), missing_status | excluded])
    stub_commit_graph()

    {:ok, view, _html} = live(conn, ~p"/agents")
    settle_agents(view)
    settle_choices(view)

    # Same node AND same repository: the task ID, not the project, distinguishes the agents.
    assert_generic_shell(view)
    assert_task_filter(view, "", "All agents")

    options = view |> render() |> Floki.parse_document!()
    assert Floki.attribute(options, "#agents-task-select option", "value") == ["", first, second]
    assert has_element?(view, running_option(first), label)
    assert has_element?(view, running_option(second), task_label(second))
    refute has_element?(view, "#agents-task-search-toggle")

    # Rejected values cannot patch the URL even if sent directly to the form.
    generation = assigns(view).load_generation
    render_change(view, "select_agents_task", %{"task" => "not-paused"})
    assert assigns(view).load_generation == generation
    assert_task_filter(view, "", "All agents")
    assert_agent_cards(view, [root, child, other])

    change_task(view, first)
    assert_agents_patch(view, %{"task" => first})
    settle_agents(view)
    assert_agent_cards(view, [root, child])
    assert_task_shell(view, first)
    assert_task_filter(view, first, label)
    project_name = Path.basename(project)

    assert has_element?(
             view,
             ~s(.workbench-tab-rail > .workbench-context-title[title="#{project_name}"]),
             project_name
           )

    change_task(view, second)
    assert_agents_patch(view, %{"task" => second})
    settle_agents(view)
    assert_agent_cards(view, [other])
    assert_task_shell(view, second)
    assert_task_filter(view, second, task_label(second))

    view |> element("#left-view-commits") |> render_click()
    assert has_element?(view, "#agents-tree-body-commits")
    assert_task_filter(view, second, task_label(second))

    change_task(view, "")
    assert_agents_patch(view, %{})
    settle_agents(view)
    assert_generic_shell(view)
    assert has_element?(view, "#agents-tree-body-commits")
    assert_task_filter(view, "", "All agents")

    view |> element("#left-view-tree") |> render_click()
    assert_agent_cards(view, [root, child, other])
  end

  test "pending, completed and missing deep links keep their current-only task identity", %{
    conn: conn,
    tmp_dir: project
  } do
    pending = seed_task!(project, :pending)
    unrelated = seed_task!(project)
    seed_agent!(unrelated, project)
    completed = seed_task!(project, :completed)
    install_choices([choice(unrelated), choice(pending, :pending), choice(completed, :completed)])

    {:ok, view, _html} = live(conn, task_agents_path(pending))
    settle_agents(view)
    settle_choices(view)

    assert_task_shell(view, pending)
    assert_task_filter(view, pending, task_label(pending))
    assert_current_only(view, pending)
    assert has_element?(view, "#scoped-agents-empty", "No live agents for this task.")
    assert_agent_cards(view, [])

    render_patch(view, task_agents_path(completed))
    settle_agents(view)
    assert_task_shell(view, completed)
    assert_task_filter(view, completed, task_label(completed))
    assert_current_only(view, completed)
    assert has_element?(view, "#scoped-agents-empty", "No live agents for this task.")
    assert_agent_cards(view, [])

    missing = "#{pending}-missing"
    render_patch(view, task_agents_path(missing))
    settle_agents(view)
    assert_task_filter(view, missing, missing)
    assert_current_only(view, missing)
    assert has_element?(view, "#scoped-agents-missing", "Task not found on this node.")
    assert_agent_cards(view, [])
  end

  test "switching nodes retains the task URL and does not expose local agents on the pending target",
       %{
         conn: conn,
         tmp_dir: project
       } do
    task = seed_task!(project)
    local_agent = seed_agent!(task, project)
    rows = [choice(task)]
    owner = self()
    reads = :atomics.new(1, [])

    Seam.put(:agents_task_choices_runner, fn _beam, status: :running ->
      case :atomics.add_get(reads, 1, 1) do
        2 -> held_choices(owner, {:local_refresh}, rows)
        _ -> rows
      end
    end)

    stub_commit_graph()
    EvoDash.Test.ConfigDir.isolate!("agents-task-navigation")
    target = "agents-navigation-#{System.unique_integer([:positive])}"
    name = "Agents navigation target"

    assert {:ok, _} =
             EvoGit.RemoteConnections.save(%{ssh_target: "user@host", id: target, name: name})

    manager =
      start_supervised!(
        {ConnectionManager, {target, %{phase: :connecting, node: nil, last_error: nil}}}
      )

    local_path = task_agents_path(task)
    {:ok, view, _html} = live(conn, local_path)
    settle_agents(view)
    settle_choices(view)
    assert_agent_cards(view, [local_agent])
    assert_task_filter(view, task, task_label(task))
    send(view.pid, {:task_updated, "other-task", :running, node()})
    assert_receive {:local_refresh, worker}, @async_wait_budget_ms

    try do
      assert %{request?: true} = local_choices = assigns(view).task_filter

      # Deliver the node selector's navigation message without starting real SSH.
      send(view.pid, {:node_selected, target})
      render(view)
      assert_agents_patch(view, %{"task" => task, "node" => target})
      assert has_element?(view, "#main-content p", "Connecting to #{name}…")
      assert_task_shell(view, task, target)
      refute has_element?(view, "#agents-task-filter")

      pending_choices = assigns(view).task_filter
      assert %{scope: nil, choices: [], request?: false} = pending_choices
      assert pending_choices.seq > local_choices.seq

      # Inject the held request's receipt so this state read is ordered after delivery.
      send(view.pid, choices_receipt(local_choices.scope, local_choices.seq, task))
      assert assigns(view).task_filter == pending_choices
      assert_agent_cards(view, [])
    after
      send(worker, :release_choices)
    end

    # Let the fake target advertise this test VM. This exercises the connected
    # target's URL identity without distribution or an SSH connection.
    status = %{phase: :connected, node: Atom.to_string(node()), last_error: nil}
    assert :ok = GenServer.call(manager, {:set_status, status}, @async_wait_budget_ms)
    send(view.pid, {:remote_connection_status, target, status})
    render(view)
    assert_agents_patch(view, %{"task" => task, "node" => target})
    settle_agents(view)
    settle_choices(view)
    assert_task_filter(view, task, task_label(task))
    view |> element("#left-view-commits") |> render_click()
    assert has_element?(view, "#agents-tree-body-commits")

    change_task(view, "")
    assert_agents_patch(view, %{"node" => target})
    settle_agents(view)
    assert has_element?(view, "#agents-tree-body-commits")
    assert_task_filter(view, "", "All agents")

    change_task(view, task)
    assert_agents_patch(view, %{"task" => task, "node" => target})
    settle_agents(view)
    view |> element("#left-view-tree") |> render_click()

    send(view.pid, {:node_selected, "local"})
    render(view)
    assert_agents_patch(view, %{"task" => task})
    settle_agents(view)
    assert_task_shell(view, task)
    assert_agent_cards(view, [local_agent])
  end

  test "a lifecycle departure or deletion evicts running choices before a stale refresh returns",
       %{
         conn: conn,
         tmp_dir: project
       } do
    active = seed_task!(project)
    agent = seed_agent!(active, project)
    departing = seed_task!(project)
    deleted = seed_task!(project)
    newcomer = seed_task!(project)
    initial = Enum.map([active, departing, deleted], &choice/1)
    owner = self()
    beam = node()
    reads = :atomics.new(1, [])

    Seam.put(:agents_task_choices_runner, fn ^beam, status: :running ->
      case :atomics.add_get(reads, 1, 1) do
        1 -> initial
        2 -> held_choices(owner, {:obsolete_refresh}, initial)
        _ -> held_choices(owner, {:current_refresh}, [choice(active), choice(newcomer)])
      end
    end)

    {:ok, view, _html} = live(conn, task_agents_path(active))
    settle_agents(view)
    settle_choices(view)
    generation = assigns(view).load_generation
    assert has_element?(view, running_option(departing))
    assert has_element?(view, running_option(deleted))
    refute has_element?(view, running_option(newcomer))

    send(view.pid, {:task_updated, newcomer, :running, beam})
    assert_receive {:obsolete_refresh, obsolete}, @async_wait_budget_ms

    try do
      # Other nodes cannot evict a choice from this node.
      send(view.pid, {:task_deleted, deleted, :foreign@host})
      assert Enum.any?(assigns(view).task_filter.choices, &(&1.id == deleted))

      send(view.pid, {:task_updated, departing, :completed, beam})
      send(view.pid, {:task_deleted, deleted, beam})
      assert %{request?: true, choices: [%{id: ^active}]} = assigns(view).task_filter
      refute has_element?(view, running_option(departing))
      refute has_element?(view, running_option(deleted))
    after
      send(obsolete, :release_choices)
    end

    # The follow-up starts only after the stale snapshot has been discarded.
    assert_receive {:current_refresh, current}, @async_wait_budget_ms

    try do
      assert %{request?: true, choices: [%{id: ^active}]} = assigns(view).task_filter
      assert_task_filter(view, active, task_label(active))
      refute has_element?(view, running_option(departing))
      refute has_element?(view, running_option(deleted))
    after
      send(current, :release_choices)
    end

    settle_choices(view)
    assert has_element?(view, running_option(newcomer), task_label(newcomer))
    refute has_element?(view, running_option(departing))
    refute has_element?(view, running_option(deleted))
    assert_task_shell(view, active)
    assert_agent_cards(view, [agent])
    assert assigns(view).load_generation == generation
  end

  test "a failed choices load leaves scoped agents usable and retry rejects stale receipts", %{
    conn: conn,
    tmp_dir: project
  } do
    task = seed_task!(project)
    agent = seed_agent!(task, project)
    owner = self()
    attempts = :atomics.new(1, [])

    Seam.put(:agents_task_choices_runner, fn beam, opts ->
      case :atomics.add_get(attempts, 1, 1) do
        1 ->
          exit(:fixture_choices_unavailable)

        _ ->
          held_choices(owner, {:choices_retry, beam, opts}, %{rows: [choice(task)]})
      end
    end)

    {:ok, view, _html} = live(conn, task_agents_path(task))
    settle_agents(view)
    settle_choices(view)
    assert_agent_cards(view, [agent])
    assert_task_filter(view, task, task_label(task))

    assert has_element?(
             view,
             "#agents-task-filter-status",
             "Could not load running tasks."
           )

    refute has_element?(view, "#agents-load-error")
    before_retry = assigns(view)
    view |> element("#agents-task-filter-retry") |> render_click()
    beam = node()
    assert_receive {:choices_retry, worker, ^beam, [status: :running]}, @async_wait_budget_ms

    try do
      assert %{scope: {nil, ^beam} = scope, seq: seq, status: :loading} =
               assigns(view).task_filter

      assert seq > before_retry.task_filter.seq
      send(view.pid, choices_receipt(scope, before_retry.task_filter.seq, "stale-task"))
      send(view.pid, choices_receipt({"other-target", beam}, seq, "foreign-task"))

      assert %{status: :loading, choices: []} = assigns(view).task_filter
      assert assigns(view).load_generation == before_retry.load_generation
    after
      send(worker, :release_choices)
    end

    settle_choices(view)
    assert has_element?(view, running_option(task) <> "[selected]")
    refute has_element?(view, "#agents-task-filter-retry")
    assert_agent_cards(view, [agent])
    after_retry = assigns(view)
    assert after_retry.load_generation == before_retry.load_generation
    assert after_retry.refresh_seq == before_retry.refresh_seq
  end

  # A VCT virtual-node task (`vct:///workspaces/<slug>`) owns no git repository
  # and no branch, so its temporal (commit-history) view is meaningless: the
  # scoped page shows the spatial agent tree only and never issues a commit-graph
  # RPC. The fact assigns arrive with the SCOPED load (opts first, then the
  # result's `vct` entry).
  test "a virtual-node scoped task hides the temporal view and never fetches a commit graph",
       %{
         conn: conn,
         tmp_dir: project
       } do
    point = "vct:///workspaces/agents-virtual-#{System.unique_integer([:positive])}"
    sha = "0123456789abcdef0123456789abcdef01234567"
    task = seed_virtual_task!(project, point: point, root_commit: sha)
    agent = seed_agent!(task, project)
    install_choices([choice(task)])
    install_commit_graph_probe()

    {:ok, view, _html} = live(conn, task_agents_path(task))
    settle_agents(view)
    settle_choices(view)

    scoped = assigns(view)
    assert scoped.virtual_node_task == true
    assert scoped.vct_point == point
    assert scoped.vct_root_commit == sha
    # A virtual-node task always shows the spatial agent tree.
    assert scoped.left_view == :tree

    notice = view |> element("#agents-virtual-node-notice") |> render()

    assert notice =~
             "This task runs on a VCT virtual node — it has no git history. " <>
               "Its context changes are recorded in the VCT root commit."

    assert notice =~ "VCT point: #{point}"
    assert notice =~ "VCT root commit: #{sha}"
    assert notice =~ String.slice(sha, 0, 7)

    # The whole segmented switch is hidden (not merely disabled), so neither view
    # can be requested from the rendered controls.
    refute has_element?(view, "#left-view-tree")
    refute has_element?(view, "#left-view-commits")
    # No temporal surface renders at all.
    assert has_element?(view, "#agents-tree-body-tree")
    refute has_element?(view, "#agents-tree-body-commits")
    refute has_element?(view, "#commit-graph")
    assert has_element?(view, "#agents-legend-running")
    refute has_element?(view, "#agents-legend-commit")
    # The spatial tree is untouched by the virtual-node scope.
    assert_agent_cards(view, [agent])
    assert_task_filter(view, task, task_label(task))

    # A forced switch event is refused: the injected commit-graph runner is never
    # called. The refusal is SYNCHRONOUS (`left_view` stays `:tree`; no fetch is
    # spawned, so `commit_graph_loading` stays false; no throttle tick is armed),
    # and the 0-timeout refute adds the "already delivered" half. Together the
    # three checks are exhaustive without a wall clock: no fetch in flight, no
    # tick pending, no call recorded.
    render_click(view, "switch_left_view", %{"view" => "commits"})

    after_switch = assigns(view)
    assert after_switch.left_view == :tree
    assert after_switch.commit_graph_loading == false
    assert after_switch.commit_graph_tick_scheduled == false
    refute has_element?(view, "#agents-tree-body-commits")
    refute has_element?(view, "#commit-graph")
    refute_receive {:commit_graph_call, _, _, _, _, _}, 0
  end

  # The companion half of the contract: an ORDINARY scoped task keeps the
  # temporal view (the virtual-node scope never leaks into it).
  test "an ordinary scoped task keeps the temporal view and still renders the graph",
       %{
         conn: conn,
         tmp_dir: project
       } do
    task = seed_task!(project)
    agent = seed_agent!(task, project, nil, base_commit: "b1", current_commit: "c1")
    install_choices([choice(task)])
    install_commit_graph_probe()

    {:ok, view, _html} = live(conn, task_agents_path(task))
    settle_agents(view)
    settle_choices(view)

    scoped = assigns(view)
    assert scoped.virtual_node_task == false
    assert scoped.vct_point == nil
    assert scoped.vct_root_commit == nil
    assert scoped.left_view == :tree

    refute has_element?(view, "#agents-virtual-node-notice")
    assert has_element?(view, "#left-view-tree")
    assert has_element?(view, "#left-view-commits")
    assert_agent_cards(view, [agent])

    view |> element("#left-view-commits") |> render_click()

    assert assigns(view).left_view == :commits

    assert_receive {:commit_graph_call, _node, ^task, repo_root, _live_tips, [limit: 100]},
                   @async_wait_budget_ms

    assert repo_root == project
    assert has_element?(view, "#agents-tree-body-commits")
    assert has_element?(view, "#commit-graph")
    assert has_element?(view, "#agents-legend-commit")
    refute has_element?(view, "#agents-tree-body-tree")
    refute has_element?(view, "#agents-virtual-node-notice")

    view |> element("#left-view-tree") |> render_click()
    assert assigns(view).left_view == :tree
    assert_agent_cards(view, [agent])
  end

  defp choices_receipt(scope, seq, task) do
    {{:agents_task_choices_loaded, scope, seq},
     {:ok, {:ok, [%{id: task, label: task_label(task), status: :running}]}}}
  end

  defp held_choices(owner, tag, page) do
    owner_ref = Process.monitor(owner)
    send(owner, Tuple.insert_at(tag, 1, self()))

    receive do
      :release_choices -> page
      {:DOWN, ^owner_ref, :process, ^owner, _reason} -> {:error, :test_ended}
    after
      @async_wait_budget_ms -> {:error, :choices_not_released}
    end
  end

  defp change_task(view, task) do
    view |> form("#agents-task-filter", %{"task" => task}) |> render_change()
  end

  defp assert_task_filter(view, value, label) do
    assert has_element?(view, "#agents-task-filter label[for=agents-task-select]", "Task")
    assert has_element?(view, ~s(#agents-task-filter #agents-task-select[name="task"]))
    assert has_element?(view, ~s(#agents-task-select option[value="#{value}"][selected]), label)
    refute has_element?(view, "#agents-task-scope")
    refute has_element?(view, "#agents-clear-task-scope")
    refute has_element?(view, "#main-content h1")

    html = view |> render() |> Floki.parse_document!()
    assert [_form] = Floki.find(html, "#agents-task-filter")
    assert [] = Floki.find(html, "[id^=agents-tree-body-] #agents-task-filter")
    assert [^value] = Floki.attribute(html, "#agents-task-select option[selected]", "value")
  end

  defp assert_current_only(view, task) do
    assert has_element?(
             view,
             ~s(#agents-task-select > option[value="#{task}"][selected][disabled])
           )

    refute has_element?(view, running_option(task))
  end

  defp running_option(task),
    do: ~s(#agents-task-select optgroup[label="Running tasks"] option[value="#{task}"])

  defp install_choices(rows) do
    Seam.put(:agents_task_choices_runner, fn _beam, status: :running -> %{rows: rows} end)
  end

  defp choice(task, status \\ :running),
    do: %{id: task, status: status, opts: [objective: objective(task)]}

  defp objective(task), do: "Inspect #{task}"
  defp task_label(task), do: "#{objective(task)} — #{task}"

  # This legacy runner is app-env-only; this mounted suite already runs serially.
  defp stub_commit_graph do
    previous = Application.fetch_env(:evo_dash, :agents_commit_graph_runner)

    on_exit(fn ->
      case previous do
        {:ok, runner} -> Application.put_env(:evo_dash, :agents_commit_graph_runner, runner)
        :error -> Application.delete_env(:evo_dash, :agents_commit_graph_runner)
      end
    end)

    Application.put_env(:evo_dash, :agents_commit_graph_runner, fn _, _, _, _, _ ->
      {:ok, %{commits: [], refs: %{}}}
    end)
  end

  # Installs the same `:agents_commit_graph_runner` seam as a PROBE: every call is
  # recorded to the test process as the 6-tuple
  # {:commit_graph_call, node, task_id, repo_root, live_tips, opts} and answers an
  # empty (but successful) graph. App-env, like `stub_commit_graph/0`, because the
  # SPAWNED fetch child resolves the seam inside the task.
  defp install_commit_graph_probe do
    previous = Application.fetch_env(:evo_dash, :agents_commit_graph_runner)
    test_pid = self()

    on_exit(fn ->
      case previous do
        {:ok, runner} -> Application.put_env(:evo_dash, :agents_commit_graph_runner, runner)
        :error -> Application.delete_env(:evo_dash, :agents_commit_graph_runner)
      end
    end)

    Application.put_env(:evo_dash, :agents_commit_graph_runner, fn node,
                                                                   task_id,
                                                                   repo_root,
                                                                   live_tips,
                                                                   opts ->
      send(test_pid, {:commit_graph_call, node, task_id, repo_root, live_tips, opts})
      {:ok, %{commits: [], refs: %{}}}
    end)
  end

  defp assigns(view), do: :sys.get_state(view.pid, @async_wait_budget_ms).socket.assigns

  defp settle_choices(view) do
    SettingsAwait.await_assigns(view, "task choices to settle", fn assigns ->
      match?(
        %{request?: false, status: status} when status in [:ready, :error],
        assigns.task_filter
      )
    end)
  end

  defp assert_agents_patch(view, params) do
    uri = view |> assert_patch(@async_wait_budget_ms) |> URI.parse()
    assert uri.path == "/agents"
    assert URI.decode_query(uri.query || "") == params
  end

  defp task_agents_path(task), do: ~p"/agents?#{[task: task]}"

  # This is the server side of the tab contract. LiveViewTest does not run
  # the browser hook: the node/task pair here is the same pair used on Tasks
  # and Review, while the page marker identifies the current destination.
  defp assert_task_shell(view, task, node_id \\ "") do
    assert has_element?(
             view,
             ~s(#app-layout[data-workbench-page="agents"][data-workbench-node="#{node_id}"][data-workbench-task="#{task}"])
           )
  end

  defp assert_generic_shell(view) do
    assert has_element?(view, ~s(#app-layout[data-workbench-page="agents"]))
    refute has_element?(view, ~s|#app-layout[data-workbench-task]:not([data-workbench-task=""])|)

    assert has_element?(
             view,
             ~s(.workbench-tab-rail > .workbench-context-title:first-child[title="Agents"]),
             "Agents"
           )
  end

  defp assert_agent_cards(view, ids) do
    cards =
      view
      |> render()
      |> Floki.parse_document!()
      |> Floki.find(~s(#main-content [id^="agent-card-"]))
      |> Floki.attribute("id")

    assert Enum.sort(cards) == Enum.sort(Enum.map(ids, &"agent-card-#{&1}"))
  end

  defp settle_agents(view) do
    TestHelpers.flush_loading(
      view,
      "Loading agents…",
      "Agents tree did not finish loading",
      @async_wait_budget_ms
    )
  end

  defp seed_task!(project, status \\ :running) do
    task = "agents-task-#{System.unique_integer([:positive])}"

    assert :ok =
             Store.put_task(%TaskInfo{
               id: task,
               type: :evolve,
               status: status,
               started_at: DateTime.utc_now(),
               opts: [path: project, objective: objective(task)]
             })

    on_exit(fn -> Store.delete_task(task) end)
    task
  end

  # A REAL persisted VCT virtual-node task: `virtual_node: true` + `:vct_point`
  # in the opts, the canonical `vct` entry in the result. The physical directory
  # is the fixture project, exactly like a workspace task's dispatch dir.
  defp seed_virtual_task!(project, point: point, root_commit: root_commit) do
    task = "agents-vnode-task-#{System.unique_integer([:positive])}"

    assert :ok =
             Store.put_task(%TaskInfo{
               id: task,
               type: :evolve,
               status: :running,
               started_at: DateTime.utc_now(),
               opts: [
                 path: project,
                 objective: objective(task),
                 virtual_node: true,
                 vct_point: point
               ],
               commit_sha: nil,
               branch_name: nil,
               result:
                 {:ok,
                  %{
                    "commit_sha" => nil,
                    "branch_name" => nil,
                    "repos" => %{},
                    "vct" => %{"point" => point, "commit_sha" => root_commit}
                  }}
             })

    on_exit(fn -> Store.delete_task(task) end)
    task
  end

  # Populate just the read models consumed by RemoteAPI.list_agents/0; no
  # scheduler workflow, real LLM, or agent session can start from these rows.
  # Optional `:base_commit` / `:current_commit` make the row eligible for the
  # temporal view's commit-graph grouping (both must be binaries there).
  defp seed_agent!(task, project, parent \\ nil, commits \\ []) do
    id = System.unique_integer([:positive]) + 10_000_000
    context = %ContextNode{path: "./", repo: project}
    base_commit = Keyword.get(commits, :base_commit)
    current_commit = Keyword.get(commits, :current_commit)

    meta = %SchedMeta{
      id: id,
      depth: if(parent, do: 1, else: 0),
      parent_id: parent,
      task_id: task,
      status: :running,
      spec: %AgentSpec{
        context_node: context,
        phylo_node: %PhyloGraphNode{
          repo: project,
          base_commit: base_commit,
          current_commit: current_commit
        },
        agent_module: EvoGit.Agents.Manager,
        objective: "Fixture agent for #{task}"
      }
    }

    summary = %AgentState{
      context_node: context,
      repo_root: project,
      llm_model: "test-model",
      max_retries: 1,
      max_depth: 1,
      current_commit: current_commit
    }

    on_exit(fn ->
      :ets.delete(:evogit_sched_meta, id)
      :ets.delete(:evogit_agent_summary, id)
    end)

    :ets.insert(:evogit_sched_meta, {id, meta})
    :ets.insert(:evogit_agent_summary, {id, summary})
    id
  end
end
