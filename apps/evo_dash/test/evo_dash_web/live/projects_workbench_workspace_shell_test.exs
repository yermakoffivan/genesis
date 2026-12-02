Code.require_file("workbench_client.exs", __DIR__)

defmodule EvoDashWeb.ProjectsWorkbenchWorkspaceShellTest do
  use EvoDashWeb.ConnCase, async: true

  alias EvoDashWeb.WorkbenchTestClient, as: WorkbenchClient
  alias Phoenix.LiveView.{Channel, Debug}
  alias Phoenix.LiveViewTest.Diff
  alias Phoenix.Socket.{Message, Reply}

  @budget 5_000

  @tag :tmp_dir
  test "a private workspace roster change updates the already-bound Projects sidebar", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    EvoDash.Test.ConfigDir.isolate!("workbench_workspace_shell_config")
    EvoGit.Config.VersionState.complete_onboarding()
    EvoDash.Test.IsolatedVCT.isolate!(prefix: "workbench_workspace_shell_vct")

    [first, second] =
      for dir <- ["first", "second"] do
        path = Path.join(tmp_dir, dir)
        File.mkdir_p!(path)
        assert {:ok, checkout} = EvoGit.VCT.link(path)
        checkout.point
      end

    slug = "workbench-shell-#{System.unique_integer([:positive])}"
    name = "Sidebar workspace #{slug}"

    assert {:ok, %{point: point}} =
             EvoGit.VCT.create_workspace(name, [%{"point" => first}], slug: slug)

    path = ~p"/projects?#{%{project: point}}"
    conn = conn |> Plug.Test.init_test_session(%{}) |> get(path)
    html = conn |> html_response(200) |> Floki.parse_document!()

    # LiveViewTest connects only the routed root. Join both HTTP-rendered roots
    # with the test process as their shared transport, like two browser joins.
    transport = %Phoenix.Socket{
      endpoint: @endpoint,
      transport_pid: self(),
      serializer: Phoenix.ChannelTest.NoopSerializer,
      private: %{connect_info: %{session: Plug.Conn.get_session(conn)}}
    }

    page =
      join_root(transport, html, "[data-phx-main][data-phx-session]", @endpoint.url() <> path)

    shell = join_root(transport, html, "#workbench-shell[data-phx-session]", nil)
    transport_pid = self()
    %{pid: page_pid} = page
    %{pid: shell_pid} = shell

    assert {:ok, %{view: EvoDashWeb.ProjectsLive, parent_pid: nil, transport_pid: ^transport_pid}} =
             Debug.socket(page_pid)

    assert {:ok,
            %{view: EvoDashWeb.WorkbenchShell, parent_pid: nil, transport_pid: ^transport_pid}} =
             Debug.socket(shell_pid)

    {_, token} =
      await_render(page, "loaded workspace scope token", fn dom ->
        with [_] <- Floki.find(dom, ~s(#overview-title[data-overview-name="#{name}"])),
             [token] when token != "" <-
               Floki.attribute(
                 dom,
                 ~s(#workbench-page[data-workbench-project="#{point}"]),
                 "data-workbench-shell-scope"
               ) do
          token
        else
          _ -> nil
        end
      end)

    # Send the browser's initial binding hook once, using the routed page's
    # token. From here on the only stimulus is the public VCT mutation.
    ref = "bind-workbench-shell"
    topic = shell.topic

    send(shell_pid, %Message{
      topic: topic,
      ref: ref,
      event: "event",
      payload: %{"type" => "hook", "event" => "workbench_scope", "value" => %{"token" => token}}
    })

    assert_receive %Reply{topic: ^topic, ref: ^ref, status: :ok}, @budget
    binding = await_binding(shell_pid, deadline())
    assert {_, {^transport_pid, _}, %{workbench_project: ^point}} = binding

    {shell, [_]} = await_sidebar_count(shell, point, name, 1)
    assert {:ok, %{point: ^point}} = EvoGit.VCT.add_workspace_member(point, %{"point" => second})
    {shell, [_]} = await_sidebar_count(shell, point, name, 2)

    assert sidebar_rows(dom(shell), point, name, 1) == []

    assert {:ok, %{point: ^point}} = EvoGit.VCT.remove_workspace_member(point, second)
    {shell, [_]} = await_sidebar_count(shell, point, name, 1)
    assert sidebar_rows(dom(shell), point, name, 2) == []

    # Rename last: the page can issue a new scope token for the new name, but
    # this VCT update should refresh the sidebar before any client rebind.
    renamed = "Renamed sidebar workspace #{slug}"
    assert {:ok, %{point: ^point}} = EvoGit.VCT.rename_workspace(point, renamed)
    {shell, [row]} = await_sidebar_count(shell, point, renamed, 1)

    assert [label] = Floki.find(row, ".workbench-project-name")
    assert Floki.text(label) == renamed
    assert sidebar_rows(dom(shell), point, name, 1) == []

    assert {:ok, %{assigns: %{active_binding: ^binding, pending_binding: nil}}} =
             Debug.socket(shell_pid)
  end

  test "a disconnected picker target contributes no rows to the Projects sidebar", %{conn: conn} do
    fixture = EvoDash.Test.ConfigDir.isolate!("workbench_workspace_shell_config")
    EvoGit.Config.VersionState.complete_onboarding()
    EvoDash.Test.IsolatedVCT.isolate!(prefix: "workbench_workspace_shell_vct")

    id = "disconnected-#{System.unique_integer([:positive])}"
    assert {:ok, _} = EvoGit.RemoteConnections.save(%{id: id, ssh_target: "user@host"})

    checkout = Path.join(fixture, "local-checkout")
    File.mkdir_p!(checkout)
    assert {:ok, link} = EvoGit.VCT.link(checkout)

    assert {:ok, %{point: point}} =
             EvoGit.VCT.create_workspace("Local workspace", [%{"point" => link.point}])

    # Use an explicit idle workspace so auto-activation cannot replace the
    # page's scope token while the shell is confirming its binding.
    path = ~p"/projects?#{%{project: point, wb_home: "1"}}"
    {page, shell} = WorkbenchClient.mount(conn, path)
    WorkbenchClient.bind_shell(page, shell)

    # Binding can finish before the page's async remote-context load. Wait for
    # the configured target to reach the bound shell before checking its rows.
    WorkbenchClient.wait_for("configured target #{id} in the bound shell", fn ->
      %{socket: %{assigns: %{chrome: chrome}}} = :sys.get_state(shell.pid, 30_000)
      match?(%{workbench_project: ^point, remote_targets: [%{id: ^id}]}, chrome)
    end)

    # Drain the projection's diff so a previously settled local-only sidebar
    # cannot satisfy the row check while the new host list is still loading.
    WorkbenchClient.render(shell)

    sidebar =
      WorkbenchClient.await_html(shell, "settled local workspace row", fn html ->
        match?([_], sidebar_rows(Floki.parse_fragment!(html), point, "Local workspace", 1))
      end)

    document = Floki.parse_fragment!(sidebar)
    assert [row] = sidebar_rows(document, point, "Local workspace", 1)
    assert Floki.attribute(row, "data-workbench-node") == [""]
    assert Floki.find(document, ~s(#workbench-projects [data-workbench-node="#{id}"])) == []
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

    %{pid: pid, topic: topic, rendered: Diff.merge_diff(%{}, diff)}
  end

  defp await_sidebar_count(shell, point, name, count) do
    await_render(shell, "#{name} at #{point} with #{count} members", fn dom ->
      case sidebar_rows(dom, point, name, count) do
        [row] -> [row]
        _ -> nil
      end
    end)
  end

  defp sidebar_rows(dom, point, name, count) do
    Floki.find(
      dom,
      ~s(#workbench-projects[data-workbench-projects-loading="false"] ) <>
        ~s([data-workbench-project-row][data-workbench-project-members="#{count}"] ) <>
        ~s(.workbench-project-link[data-workbench-project-point="#{point}"][data-workbench-project-name="#{name}"])
    )
  end

  defp dom(view) do
    view.rendered
    |> Phoenix.LiveView.Diff.to_iodata()
    |> IO.iodata_to_binary()
    |> Floki.parse_fragment!()
  end

  defp await_render(view, description, match, deadline \\ deadline()) do
    if result = match.(dom(view)) do
      {view, result}
    else
      receive do
        %Message{topic: topic, event: "diff", payload: diff} when topic == view.topic ->
          view = %{view | rendered: Diff.merge_diff(view.rendered, diff)}
          await_render(view, description, match, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          flunk("#{view.topic} did not render #{description}")
      end
    end
  end

  defp await_binding(pid, deadline) do
    assert {:ok, %{assigns: %{active_binding: binding, pending_binding: pending}}} =
             Debug.socket(pid)

    cond do
      binding && is_nil(pending) ->
        binding

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("the detached shell did not confirm its page binding")

      true ->
        Process.sleep(2)
        await_binding(pid, deadline)
    end
  end

  defp deadline, do: System.monotonic_time(:millisecond) + @budget
end
