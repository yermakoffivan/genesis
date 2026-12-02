Code.require_file("review_test_helper.exs", __DIR__)

defmodule EvoDashWeb.ReviewNavigationTest.ChannelClient do
  @moduledoc false
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised: 1]
  import Phoenix.ConnTest, only: [html_response: 2]
  import EvoDashWeb.ReviewLiveTest.Helpers, only: [async_wait_budget: 0, assigns: 1]

  alias EvoDashWeb.Endpoint
  alias Phoenix.LiveView.Channel
  alias Phoenix.LiveViewTest.Diff
  alias Phoenix.Socket.{Message, Reply}

  # LiveViewTest connects only the routed root. Join both roots from the same
  # HTTP response over one transport, then replay the browser's scope event.
  def mount_review(conn, path) do
    conn =
      conn
      |> Plug.Test.init_test_session(%{})
      |> Phoenix.ConnTest.dispatch(Endpoint, :get, path, nil)

    html = conn |> html_response(200) |> Floki.parse_document!()

    transport = %Phoenix.Socket{
      endpoint: Endpoint,
      transport_pid: self(),
      serializer: Phoenix.ChannelTest.NoopSerializer,
      private: %{connect_info: %{session: Plug.Conn.get_session(conn)}}
    }

    page = join_root(transport, html, "[data-phx-main][data-phx-session]", Endpoint.url() <> path)
    shell = join_root(transport, html, "#workbench-shell[data-phx-session]", nil)
    {page, shell}
  end

  defp join_root(transport, html, selector, url) do
    assert [root] = Floki.find(html, selector)
    assert [id] = Floki.attribute(root, "id")
    assert [session] = Floki.attribute(root, "data-phx-session")
    assert [static] = Floki.attribute(root, "data-phx-static")

    topic = "lv:#{id}"
    payload = %{"session" => session, "static" => static, "params" => %{"_mounts" => 0}}
    payload = if url, do: Map.put(payload, "url", url), else: payload
    join = %Message{event: "phx_join", topic: topic, ref: "join-#{id}", payload: payload}
    starter = fn _, _, spec -> start_supervised(%{spec | id: topic, restart: :temporary}) end

    assert {:ok, %{rendered: diff}, pid} =
             Phoenix.Channel.Server.join(transport, Channel, join, starter: starter)

    merge_diff(topic, diff)
    %{pid: pid, topic: topic}
  end

  def bind_shell(page, shell) do
    assert [token] = Floki.attribute(dom(page), "#workbench-page", "data-workbench-shell-scope")
    assert {:ok, owner, revision, scope} = EvoDashWeb.WorkbenchShell.Scope.verify(token, self())
    assert owner == page.pid

    event(shell, "hook", "workbench_scope", %{"token" => token})
    transport = self()

    wait_for("shell binding to Review revision #{revision}", fn ->
      match?(
        %{active_binding: {^revision, {^transport, _}, ^scope}, pending_binding: nil},
        assigns(shell)
      )
    end)
  end

  def click_patch(view, selector, text \\ "") do
    assert [link] =
             Floki.find(dom(view), selector <> "[data-phx-link=patch][data-phx-link-state=push]")

    assert Floki.text(link) =~ text
    assert [path] = Floki.attribute(link, "href")
    patch_page(view, path)
    path
  end

  def patch_page(view, path) do
    refute request(view, "live_patch", %{"url" => Endpoint.url() <> path})[:link_redirect]
    assert assigns(view).current_path == path
  end

  def assert_patch(%{topic: topic}, expected) do
    assert_receive %Message{topic: ^topic, event: "live_patch", payload: %{to: path}},
                   async_wait_budget()

    assert path == expected
  end

  def event(view, type, name, value) do
    request(view, "event", %{"type" => type, "event" => name, "value" => value})
  end

  defp request(%{pid: pid, topic: topic}, event, payload) do
    ref = Integer.to_string(System.unique_integer([:positive]))
    send(pid, %Message{topic: topic, ref: ref, event: event, payload: payload})
    await_reply(topic, ref, System.monotonic_time(:millisecond) + async_wait_budget())
  end

  defp await_reply(topic, ref, deadline) do
    receive do
      %Message{topic: ^topic, event: "diff", payload: diff} ->
        merge_diff(topic, diff)
        await_reply(topic, ref, deadline)

      %Reply{topic: ^topic, ref: ^ref, status: status, payload: reply} ->
        assert status == :ok, "Request #{ref} to #{topic} failed: #{inspect(reply)}"
        if diff = reply[:diff], do: merge_diff(topic, diff)
        reply
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        flunk("No successful reply from #{topic} for request #{ref}")
    end
  end

  def has_element?(view, selector, text \\ "") do
    Enum.any?(Floki.find(dom(view), selector), fn el -> Floki.text(el) =~ text end)
  end

  def dom(view), do: view |> render() |> Floki.parse_fragment!()

  def render(%{pid: pid, topic: topic}) do
    # The channel emits each render before replying to the barrier. Preserve
    # per-root diffs, including those produced before a later event reply.
    :sys.get_state(pid, async_wait_budget())
    drain(topic)
    Process.get({__MODULE__, topic}) |> Phoenix.LiveView.Diff.to_iodata() |> IO.iodata_to_binary()
  end

  defp merge_diff(topic, diff) do
    key = {__MODULE__, topic}
    Process.put(key, Diff.merge_diff(Process.get(key, %{}), diff))
  end

  defp drain(topic) do
    receive do
      %Message{topic: ^topic, event: "diff", payload: diff} ->
        merge_diff(topic, diff)
        drain(topic)
    after
      0 -> :ok
    end
  end

  def await_review_load(view), do: wait_for("Review load", fn -> not assigns(view).loading end)

  def wait_for(description, ready?) do
    wait_for(description, ready?, System.monotonic_time(:millisecond) + async_wait_budget())
  end

  defp wait_for(description, ready?, deadline) do
    cond do
      ready?.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("Timed out waiting for #{description}")

      true ->
        Process.sleep(2)
        wait_for(description, ready?, deadline)
    end
  end
end

defmodule EvoDashWeb.ReviewNavigationTest do
  use EvoDashWeb.ConnCase, async: true

  import EvoDashWeb.ReviewLiveTest.Helpers
  import EvoDashWeb.ReviewNavigationTest.ChannelClient

  alias EvoDashWeb.ReviewLive.LoadData
  alias EvoDashWeb.WorkbenchComponent
  alias EvoGit.Adapters.Git

  setup do
    EvoDash.Test.IsolatedTaskStore.assert_production!()
    :ok
  end

  describe "canonical workbench navigation" do
    test "History waits for the Review lookup, then reads only the resolved project", %{
      conn: conn
    } do
      {project, sha, base} = navigation_repo!("Agent change commit")
      task_id = seed_review_task!(project, sha, base)
      sibling_id = seed_review_task!(project, sha, base)
      other_id = seed_review_task!(review_tmp_path("review-other-project-"), sha, base)
      block_review_lookup(task_id)

      {view, shell} = mount_review(conn, ~p"/review/#{task_id}")
      local = node()
      assert_receive {:review_lookup_waiting, worker, ref, ^local, ^task_id}, async_wait_budget()

      assert has_element?(view, ~s(#workbench-page[data-workbench-history-scope-pending="true"]))
      bind_shell(view, shell)
      assert has_element?(shell, "#workbench-history-toggle")
      assert has_element?(shell, "#workbench-history-content [role=status]", "Resolving project…")
      refute has_element?(shell, "#workbench-git-toggle")
      refute has_element?(view, "#workbench-git-portal")
      refute_history_data(shell)

      # These fields are set before the component starts either History read.
      # Unlike absent rows or async pids, they also detect a fetch that already finished.
      assert %{
               scope_pending?: true,
               project: nil,
               request: nil,
               history_sig: nil,
               project_options_scope: nil
             } = history_assigns(shell)

      send(worker, {:release_review_lookup, ref})
      await_review_load(view)

      assert_review_shell(view, shell, task_id, project)
      refute has_element?(shell, "#workbench-history-content [role=status]", "Resolving project…")

      wait_for("resolved Review history", fn ->
        has_element?(shell, ~s(#workbench-history-rows [data-item-id="#{task_id}"]))
      end)

      assert has_element?(
               shell,
               ~s(#workbench-history-project-filter option[selected][value="#{project}"])
             )

      row_ids =
        shell
        |> dom()
        |> Floki.find("#workbench-history-rows [data-workbench-item=task]")
        |> Floki.attribute("data-item-id")

      refute other_id in row_ids
      assert Enum.sort(row_ids) == Enum.sort([task_id, sibling_id])
    end

    test "review, member commit detail and its back link keep one task and primary project", %{
      conn: conn
    } do
      {primary, primary_sha, base} = navigation_repo!("Agent change commit")
      {api_repo, api_sha, api_base} = navigation_repo!("Member change commit")

      # The commit page must not be able to read the SECOND MEMBER's commit from
      # the primary member's repository.
      assert {:error, _} = Git.run(["cat-file", "-e", api_sha <> "^{commit}"], primary)

      # A project IS a workspace: ONE ordered roster of member repositories, the
      # FIRST member being the primary. The ids are deliberately NOT in
      # alphabetical order, so a page that sorted them would fail below.
      members = [
        workspace_member("web", "web", primary, role: "primary"),
        workspace_member("api", "api", api_repo)
      ]

      repos = %{
        "web" => %{
          "commit_sha" => primary_sha,
          "branch_name" => "task-branch",
          "base_sha" => base
        },
        "api" => %{
          "commit_sha" => api_sha,
          "branch_name" => "task-branch",
          "base_sha" => api_base
        }
      }

      task_id = seed_workspace_task!(members, repos, base_sha: base)

      review = ~p"/review/#{task_id}"
      {view, shell} = mount_review(conn, review)
      await_review_load(view)
      # A workspace run owns no repository path of its own, so the shell scope is
      # the task's `project_path` when it has one and the PRIMARY member's repo
      # otherwise — which is what the seeded row (no `:path` opt) produces.
      assert_review_shell(view, shell, task_id, primary)

      generation = assigns(view).load_generation
      commits = ~p"/review/#{task_id}?#{%{tab: "commits"}}"
      patch_page(view, commits)
      assert assigns(view).load_generation == generation
      # The FIRST roster member is active by default — never the alphabetically
      # first id ("api" sorts before "web").
      assert repo_select_state(render(view)).selected == ["web"]

      assert has_element?(
               view,
               "#commits-repo-switch-form[phx-change=switch_repo] select[name=repo_id]"
             )

      event(view, "form", "switch_repo", "repo_id=api")

      assert repo_select_state(render(view)).selected == ["api"]
      assert assigns(view).repo_path == api_repo
      assert_review_shell(view, shell, task_id, primary, api_repo)

      commit = ~p"/review/#{task_id}/commit/#{api_sha}?#{%{repo: "api"}}"

      assert click_patch(view, ~s(#review-commits a[href="#{commit}"]), "Member change commit") ==
               commit

      await_review_load(view)

      assert has_element?(view, "#main-content h1", "Member change commit")
      refute has_element?(view, "#review-commit-error")
      refute has_element?(view, "#review-tabs")
      assert_review_shell(view, shell, task_id, primary, api_repo)

      back = ~p"/review/#{task_id}?#{%{repo: "api", tab: "commits"}}"
      assert click_patch(view, ~s(#main-content a[href="#{back}"]), "Back to review") == back
      await_review_load(view)

      assert has_element?(view, "#review-tabs [phx-value-tab=commits][aria-pressed=true]")
      assert repo_select_state(render(view)).selected == ["api"]
      assert_review_shell(view, shell, task_id, primary, api_repo)
    end

    test "the workspace-context commit renders its honest no-member-diff view", %{conn: conn} do
      {primary, primary_sha, base} = navigation_repo!("Agent change commit")

      members = [workspace_member("web", "web", primary, role: "primary")]

      repos = %{
        "web" => %{
          "commit_sha" => primary_sha,
          "branch_name" => "task-branch",
          "base_sha" => base
        }
      }

      task_id = seed_workspace_task!(members, repos, base_sha: base)

      # The workspace-context commit lives in the VCT ROOT repository, never on a
      # member branch: it is synthesized and deliberately diff-less.
      commit = ~p"/review/#{task_id}/commit/#{workspace_root_sha()}?#{%{repo: "web"}}"
      {view, _shell} = mount_review(conn, commit)
      await_review_load(view)

      assert assigns(view).workspace_context_commit
      assert assigns(view).commit_data == nil

      assert has_element?(view, "#main-content h1", "Workspace context commit")
      assert has_element?(view, "#review-workspace-context-commit")
      refute has_element?(view, "#review-commit-error")
      refute has_element?(view, "#main-content h1", "Commit unavailable")
      refute render(view) =~ "Commit unavailable"
      refute has_element?(view, "#review-tabs")
      refute has_element?(view, "#diff-viewer")
      refute has_element?(view, "#review-empty-diff")
    end

    test "node switch and reconnect keep the exact commit URL without leaking local scope", %{
      conn: conn
    } do
      EvoDash.Test.ConfigDir.isolate!("evogit_review_navigation")
      target = "review-navigation-#{System.unique_integer([:positive])}"
      name = "Review navigation target"

      assert {:ok, _} =
               EvoGit.RemoteConnections.save(%{ssh_target: "user@host", id: target, name: name})

      manager =
        start_supervised!(
          {EvoDashWeb.ReviewLiveTest.ConnectionManager,
           {target, %{phase: :connecting, node: nil, last_error: nil}}}
        )

      {primary, sha, base} = navigation_repo!("Agent change commit")
      task_id = seed_review_task!(primary, sha, base)
      connected = %{phase: :connected, node: "#{target}@127.0.0.1", last_error: nil}
      remote_node = String.to_atom(connected.node)
      block_review_lookup(task_id, remote_node)

      # Node navigation splices the node pair into the URL, not a decoded map.
      # Deliberately use a noncanonical encoding for the repo id.
      commit = ~p"/review/#{task_id}/commit/#{sha}" <> "?repo=prim%61ry&tab=commits"
      {view, shell} = mount_review(conn, commit)
      await_review_load(view)
      assert_review_shell(view, shell, task_id, primary)

      wait_for("local Review history before the node switch", fn ->
        has_element?(shell, ~s(#workbench-history-rows [data-item-id="#{task_id}"]))
      end)

      local_generation = assigns(view).load_generation

      send(view.pid, {:node_selected, target})
      remote_commit = commit <> "&node=" <> target
      assert_patch(view, remote_commit)
      assert has_element?(view, "#main-content p", "Connecting to #{name}…")
      bind_shell(view, shell)
      assert_unscoped_review(view, shell, target, task_id)

      assert %{task_id: ^task_id, current_node: local_node, load_generation: generation} =
               assigns(view)

      assert local_node == node()
      assert generation == local_generation + 1

      # A pending target still shares the local BEAM identity. An outstanding
      # reply for the same task and BEAM must not settle this new generation.
      send(
        view.pid,
        {:review_data_loaded, task_id, node(), local_generation, {:ok, %{summary_raw: true}}}
      )

      refute assigns(view).summary_raw
      refute assigns(view).page_ready?
      assert_unscoped_review(view, shell, target, task_id)

      set_review_connection(view, manager, target, connected)
      assert_patch(view, remote_commit)
      # Keep the remote lookup pending until the same shell has observed its
      # resolving scope, then assert that the failed lookup clears that scope.
      assert_receive {:review_lookup_waiting, worker, ref, ^remote_node, ^task_id},
                     async_wait_budget()

      bind_shell(view, shell)
      assert has_element?(shell, "#workbench-history-toggle")
      assert has_element?(shell, "#workbench-history-content [role=status]", "Resolving project…")

      assert %{scope_pending?: true, project: nil, request: nil, project_options_scope: nil} =
               history_assigns(shell)

      refute has_element?(shell, "#workbench-git-toggle")
      refute has_element?(view, "#workbench-git-portal")
      refute_history_data(shell)
      send(worker, {:release_review_lookup, ref})
      await_review_load(view)
      assert has_element?(view, "#review-load-error", "Task not found")
      bind_shell(view, shell)
      assert_unscoped_review(view, shell, target, task_id)

      disconnected = %{phase: :error, node: nil, last_error: "Test connection lost"}
      set_review_connection(view, manager, target, disconnected)
      assert_patch(view, remote_commit)
      assert has_element?(view, "#main-content p", "Cannot connect to #{name}")
      bind_shell(view, shell)
      assert_unscoped_review(view, shell, target, task_id)

      assert has_element?(view, ~s(#main-content button[phx-click="switch_to_local"]))
      event(view, "click", "switch_to_local", %{})
      assert_patch(view, commit)
      await_review_load(view)
      assert has_element?(view, "#main-content h1", "Agent change commit")
      refute has_element?(view, "#review-commit-error")
      assert_review_shell(view, shell, task_id, primary)
    end

    test "an unknown node does not publish a local task identity for a remote review URL", %{
      conn: conn
    } do
      EvoDash.Test.ConfigDir.isolate!("evogit_review_unknown_node")
      task_id = seed_orphaned_review_task!()
      review = ~p"/review/#{task_id}"
      {view, shell} = mount_review(conn, review)
      await_review_load(view)
      assert_review_shell(view, shell, task_id, "/nonexistent/repo/path")

      patch_page(view, ~p"/review/#{task_id}?node=unknown-review-target")
      assert has_element?(view, "#review-load-error", "the requested node is unavailable")
      bind_shell(view, shell)
      assert_unscoped_review(view, shell, "", nil)
    end

    defp block_review_lookup(task_id, lookup_node \\ node()) do
      owner = self()

      EvoDash.Test.Seam.put(:review_load_runner, fn
        ^lookup_node, ^task_id, opts ->
          ref = Process.monitor(owner)
          send(owner, {:review_lookup_waiting, self(), ref, lookup_node, task_id})

          receive do
            {:release_review_lookup, ^ref} ->
              Process.demonitor(ref, [:flush])
              LoadData.load(lookup_node, task_id, opts)

            {:DOWN, ^ref, :process, ^owner, _reason} ->
              {:error, "Test ended before releasing the Review lookup"}
          end

        node, other_task_id, opts ->
          LoadData.load(node, other_task_id, opts)
      end)
    end

    defp history_assigns(view) do
      # Read the mounted component's own assigns from the LiveView channel.
      %{components: {instances, ids, _next_cid}} = :sys.get_state(view.pid, async_wait_budget())
      id = "workbench-history-content"
      cid = ids |> Map.fetch!(WorkbenchComponent) |> Map.fetch!(id)
      {WorkbenchComponent, ^id, assigns, _private, _prints} = Map.fetch!(instances, cid)
      assigns
    end

    defp refute_history_data(view) do
      refute has_element?(view, "#workbench-history-filters")
      refute has_element?(view, "#workbench-history-rows")
    end

    # Review reads the persisted SHAs even after a task branch is gone. Keep
    # the commits on main so navigation needs neither a merge check nor its stub.
    defp navigation_repo!(subject) do
      repo = review_tmp_path("review-navigation-")

      on_exit(fn -> EvoDash.Test.FsCleanup.rm_rf!(repo) end)
      File.mkdir_p!(repo)
      git!(repo, ~w(init --template= --initial-branch=main))

      command = [
        "-c",
        "user.name=Test User",
        "-c",
        "user.email=test@example.com",
        "-c",
        "core.hooksPath=.git/hooks",
        "commit",
        "--no-gpg-sign"
      ]

      git!(repo, command ++ ~w(--allow-empty -m Base))
      File.write!(Path.join(repo, "feature.txt"), subject <> "\n")
      git!(repo, ~w(add --force -- feature.txt))
      git!(repo, command ++ ["-m", subject])

      assert {:ok, base} = Git.rev_parse(repo, "HEAD^")
      assert {:ok, sha} = Git.rev_parse(repo)
      {repo, sha, base}
    end

    # `project` is the workbench HISTORY scope (the task's own project: a
    # workspace run's `project_path`, or the PRIMARY member's repo when the row
    # stores none). The Source Control pane is scoped to the repo the page is
    # looking at — the active member — so it is passed separately when a test
    # switches members (`shell_git_project` = the page's `repo_path`).
    defp assert_review_shell(view, shell, task_id, project, git_project \\ nil) do
      git_project = git_project || project

      assert review_scope(view) == %{
               "data-workbench-page" => "review",
               "data-workbench-node" => "",
               "data-workbench-task" => task_id,
               "data-workbench-project" => project,
               "data-workbench-title" => "Test objective"
             }

      refute has_element?(view, "#workbench-page[data-workbench-history-scope-pending]")
      bind_shell(view, shell)
      assert %{project: ^project, scope_pending?: false} = history_assigns(shell)
      assert has_element?(shell, "#workbench-tabs[phx-update=ignore]")
      refute has_element?(shell, "#workbench-tabs > *")
      assert has_element?(shell, "#workbench-history-toggle")
      assert has_element?(shell, ~s(#workbench-git-toggle[aria-controls="workbench-git"]))
      assert has_element?(shell, "#workbench-git")

      assert has_element?(
               view,
               ~s(#workbench-git-portal[data-phx-portal="#workbench-git"] h2[title="#{git_project}"])
             )
    end

    defp assert_unscoped_review(view, shell, node_id, task_id) do
      expected = %{
        "data-workbench-page" => "review",
        "data-workbench-node" => node_id,
        "data-workbench-project" => ""
      }

      expected = if task_id, do: Map.put(expected, "data-workbench-task", task_id), else: expected
      assert review_scope(view) == expected
      refute has_element?(view, "#workbench-page[data-workbench-history-scope-pending]")

      assert %{scope_pending?: false, project: nil, request: nil, project_options_scope: nil} =
               history_assigns(shell)

      refute has_element?(shell, "#workbench-history-content [role=status]", "Resolving project…")
      refute_history_data(shell)
      refute has_element?(shell, "#workbench-history-toggle")
      refute has_element?(shell, "#workbench-git-toggle")
      refute has_element?(view, "#workbench-git-portal")
      refute has_element?(view, "#main-content h1", "Agent change commit")
      refute has_element?(view, "#main-content h1", "Test objective")
    end

    defp review_scope(view) do
      [{_, attrs, _}] = view |> dom() |> Floki.find("#workbench-page")

      Map.take(Map.new(attrs), ~w(data-workbench-page data-workbench-node data-workbench-task
        data-workbench-project data-workbench-title))
    end

    defp set_review_connection(view, manager, target, status) do
      :ok = GenServer.call(manager, {:set_status, status}, async_wait_budget())
      send(view.pid, {:remote_connection_status, target, status})
    end
  end
end
