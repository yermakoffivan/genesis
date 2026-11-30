Code.require_file("../review_test_helper.exs", __DIR__)

defmodule EvoDashWeb.AgentsLive.TaskNavigationTest do
  # The real scheduler read-model rows are visible to every /agents mount;
  # the async AgentsLiveTest asserts on exact unfiltered lists and also
  # replaces the app-global list runner. Unique fixture IDs alone cannot isolate us.
  use EvoDashWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias EvoDash.Test.Seam
  alias EvoDashWeb.ReviewLiveTest.ConnectionManager
  alias EvoDashWeb.TestHelpers
  alias EvoGit.{AgentSpec, Store, TaskInfo}
  alias EvoGit.AgentScheduler.{AgentState, SchedMeta}
  alias EvoGit.Core.{ContextNode, PhyloGraphNode}

  @async_wait_budget_ms 30_000
  @moduletag :tmp_dir

  test "the shared task filter changes the roster and restores All agents", %{
    conn: conn,
    tmp_dir: project
  } do
    first = seed_task!(project)
    second = seed_task!(project)
    root = seed_agent!(first, project)
    child = seed_agent!(first, project, root)
    other = seed_agent!(second, project)
    install_choices([first, second])
    stub_commit_graph()

    {:ok, view, _html} = live(conn, ~p"/agents")
    settle_agents(view)
    settle_choices(view)

    # Same node AND same repository: the task ID, not the project, distinguishes the agents.
    assert_generic_shell(view)
    assert_task_filter(view, "", "All agents")

    assert has_element?(
             view,
             ~s(#agents-task-select optgroup[label="Recent Tasks"] option[value="#{first}"]),
             task_label(first)
           )

    assert has_element?(
             view,
             ~s(#agents-task-select optgroup[label="Recent Tasks"] option[value="#{second}"]),
             task_label(second)
           )

    assert_agent_cards(view, [root, child, other])

    change_task(view, first)
    assert_agents_patch(view, %{"task" => first})
    settle_agents(view)
    assert_agent_cards(view, [root, child])
    assert_task_shell(view, first)
    assert_task_filter(view, first, task_label(first))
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

  test "a direct link to a pending task without agents still carries that task's identity", %{
    conn: conn,
    tmp_dir: project
  } do
    pending = seed_task!(project, :pending)
    unrelated = seed_task!(project)
    seed_agent!(unrelated, project)
    install_choices([unrelated])

    {:ok, view, _html} = live(conn, task_agents_path(pending))
    settle_agents(view)
    settle_choices(view)

    assert_task_shell(view, pending)
    assert_task_filter(view, pending, task_label(pending))
    # A deep link outside the recent page still gets its objective from the scoped task.
    assert has_element?(view, ~s(#agents-task-select > option[value="#{pending}"][selected]))
    assert has_element?(view, "#scoped-agents-empty", "No live agents for this task.")
    assert_agent_cards(view, [])

    missing = "#{pending}-missing"
    render_patch(view, task_agents_path(missing))
    settle_agents(view)
    assert_task_filter(view, missing, missing)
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
    install_choices([task])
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

    # This is the node selector's navigation message. Delivering it directly
    # avoids starting a real SSH connection while the target is pending.
    send(view.pid, {:node_selected, target})
    render(view)
    assert_agents_patch(view, %{"task" => task, "node" => target})
    assert has_element?(view, "#main-content p", "Connecting to #{name}…")
    assert_task_shell(view, task, target)
    refute has_element?(view, "#agents-task-filter")
    assert %{scope: nil, choices: []} = assigns(view).task_filter
    assert_agent_cards(view, [])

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

    change_task(view, "")
    assert_agents_patch(view, %{"node" => target})
    settle_agents(view)
    assert_task_filter(view, "", "All agents")

    change_task(view, task)
    assert_agents_patch(view, %{"task" => task, "node" => target})
    settle_agents(view)

    send(view.pid, {:node_selected, "local"})
    render(view)
    assert_agents_patch(view, %{"task" => task})
    settle_agents(view)
    assert_task_shell(view, task)
    assert_agent_cards(view, [local_agent])
  end

  test "older-task pages and objective search keep the URL-selected task until the select changes",
       %{
         conn: conn,
         tmp_dir: project
       } do
    active = seed_task!(project)
    agent = seed_agent!(active, project)
    match = seed_task!(project, :pending)
    older = "older-task"
    recent = [choice(active) | Enum.map(2..25, &choice("recent-task-#{&1}"))]
    owner = self()
    beam = node()

    Seam.put(:agents_task_choices_runner, fn ^beam, opts ->
      send(owner, {:choices_requested, opts})

      case opts do
        [limit: 25, offset: 0] -> %{rows: recent, total: 26}
        [limit: 25, offset: 25] -> %{rows: [choice(older)], total: 26}
        [limit: 25, offset: 0, search: "Inspect"] -> %{rows: [choice(match)], total: 1}
      end
    end)

    {:ok, view, _html} = live(conn, task_agents_path(active))
    assert_receive {:choices_requested, [limit: 25, offset: 0]}, @async_wait_budget_ms
    settle_agents(view)
    settle_choices(view)
    load_generation = assigns(view).load_generation

    refute has_element?(view, "#agents-task-search-form")
    view |> element("#agents-task-search-toggle") |> render_click()

    assert has_element?(
             view,
             ~s(#agents-task-search-form #agents-task-search[aria-controls="agents-task-select"])
           )

    assert has_element?(view, "#agents-task-previous[disabled]")
    assert has_element?(view, "#agents-task-next:not([disabled])")

    view |> element("#agents-task-next") |> render_click()
    assert_receive {:choices_requested, [limit: 25, offset: 25]}, @async_wait_budget_ms
    settle_choices(view, "Loading tasks…")
    assert has_element?(view, "#agents-task-search-controls [aria-live]", "Page 2")

    assert has_element?(
             view,
             ~s(#agents-task-select optgroup[label="Older tasks"] option[value="#{older}"])
           )

    assert has_element?(view, "#agents-task-next[disabled]")
    assert has_element?(view, ~s(#agents-task-select > option[value="#{active}"][selected]))

    view |> element("#agents-task-previous") |> render_click()
    assert has_element?(view, "#agents-task-search-controls [aria-live]", "Page 1")
    assert has_element?(view, "#agents-task-previous[disabled]")

    assert has_element?(
             view,
             ~s(#agents-task-select optgroup[label="Recent Tasks"] option[value="#{active}"][selected])
           )

    # Changing the objective query from page 2 starts a new search at offset 0.
    view |> element("#agents-task-next") |> render_click()
    assert_receive {:choices_requested, [limit: 25, offset: 25]}, @async_wait_budget_ms
    settle_choices(view, "Loading tasks…")
    search_tasks(view, " Inspect ")

    assert_receive {:choices_requested, [limit: 25, offset: 0, search: "Inspect"]},
                   @async_wait_budget_ms

    settle_choices(view, "Loading tasks…")

    assert has_element?(view, ~s(#agents-task-search[value="Inspect"]))
    assert has_element?(view, "#agents-task-search-controls [aria-live]", "Page 1")
    assert has_element?(view, "#agents-task-previous[disabled]")
    assert has_element?(view, "#agents-task-next[disabled]")

    assert has_element?(
             view,
             ~s(#agents-task-select optgroup[label="Matching tasks"] option[value="#{match}"]),
             task_label(match)
           )

    refute has_element?(view, ~s(#agents-task-select option[value="#{older}"]))
    assert has_element?(view, ~s(#agents-task-select > option[value="#{active}"][selected]))
    assert_task_filter(view, active, task_label(active))
    assert_task_shell(view, active)
    assert_agent_cards(view, [agent])
    assert assigns(view).load_generation == load_generation

    change_task(view, match)
    assert_agents_patch(view, %{"task" => match})
    settle_agents(view)
    assert_task_shell(view, match)
    assert_task_filter(view, match, task_label(match))
  end

  test "a superseded objective search cannot populate the current chooser", %{conn: conn} do
    owner = self()
    beam = node()

    Seam.put(:agents_task_choices_runner, fn ^beam, opts ->
      case opts do
        [limit: 25, offset: 0] ->
          %{rows: [], total: 0}

        [limit: 25, offset: 0, search: "obsolete"] ->
          held_choices(owner, {:obsolete_search}, %{rows: [choice("obsolete-task")], total: 1})

        [limit: 25, offset: 0, search: "current"] ->
          held_choices(owner, {:current_search}, %{rows: [choice("current-task")], total: 1})
      end
    end)

    {:ok, view, _html} = live(conn, ~p"/agents")
    settle_agents(view)
    settle_choices(view)
    view |> element("#agents-task-search-toggle") |> render_click()
    search_tasks(view, "obsolete")
    assert_receive {:obsolete_search, obsolete}, @async_wait_budget_ms

    try do
      search_tasks(view, "current")
      assert has_element?(view, ~s(#agents-task-search[value="current"]))
      assert %{page: {"current", 0}, request: {"obsolete", 0}} = assigns(view).task_filter
    after
      send(obsolete, :release_choices)
    end

    # The current worker starts only after the superseded result was processed.
    assert_receive {:current_search, current}, @async_wait_budget_ms

    try do
      refute has_element?(view, ~s(#agents-task-select option[value="obsolete-task"]))
      assert has_element?(view, "#agents-task-filter-status", "Loading tasks…")
    after
      send(current, :release_choices)
    end

    settle_choices(view, "Loading tasks…")
    assert has_element?(view, ~s(#agents-task-select option[value="current-task"]))
    refute has_element?(view, ~s(#agents-task-select option[value="obsolete-task"]))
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
             "Could not load recent tasks."
           )

    refute has_element?(view, "#agents-load-error")
    before_retry = assigns(view)
    view |> element("#agents-task-filter-retry") |> render_click()
    beam = node()
    assert_receive {:choices_retry, worker, ^beam, [limit: 25, offset: 0]}, @async_wait_budget_ms

    try do
      assert %{scope: {nil, ^beam} = scope, seq: seq, status: :loading} =
               assigns(view).task_filter

      assert seq > before_retry.task_filter.seq
      stale = {:ok, {:ok, {[%{id: "stale-task", label: "Stale objective"}], 1}}}

      send(view.pid, {{:agents_task_choices_loaded, scope, before_retry.task_filter.seq}, stale})
      send(view.pid, {{:agents_task_choices_loaded, {"other-target", beam}, seq}, stale})

      assert %{status: :loading, choices: []} = assigns(view).task_filter
      assert assigns(view).load_generation == before_retry.load_generation
    after
      send(worker, :release_choices)
    end

    settle_choices(view)
    assert has_element?(view, ~s(#agents-task-select optgroup option[value="#{task}"][selected]))
    refute has_element?(view, "#agents-task-filter-retry")
    assert_agent_cards(view, [agent])
  end

  defp search_tasks(view, query) do
    view |> form("#agents-task-search-form", %{"query" => query}) |> render_change()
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

  defp install_choices(tasks) do
    Seam.put(:agents_task_choices_runner, fn _beam, _opts ->
      %{rows: Enum.map(tasks, &choice/1)}
    end)
  end

  defp choice(task), do: %{id: task, opts: [objective: objective(task)]}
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

  defp assigns(view), do: :sys.get_state(view.pid, @async_wait_budget_ms).socket.assigns

  defp settle_choices(view, loading \\ "Loading recent tasks…") do
    TestHelpers.flush_loading(
      view,
      loading,
      "Task choices did not finish loading",
      @async_wait_budget_ms
    )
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

  # Populate just the read models consumed by RemoteAPI.list_agents/0; no
  # scheduler workflow, real LLM, or agent session can start from these rows.
  defp seed_agent!(task, project, parent \\ nil) do
    id = System.unique_integer([:positive]) + 10_000_000
    context = %ContextNode{path: "./", repo: project}

    meta = %SchedMeta{
      id: id,
      depth: if(parent, do: 1, else: 0),
      parent_id: parent,
      task_id: task,
      status: :running,
      spec: %AgentSpec{
        context_node: context,
        phylo_node: %PhyloGraphNode{},
        agent_module: EvoGit.Agents.Manager,
        objective: "Fixture agent for #{task}"
      }
    }

    summary = %AgentState{
      context_node: context,
      repo_root: project,
      llm_model: "test-model",
      max_retries: 1,
      max_depth: 1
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
