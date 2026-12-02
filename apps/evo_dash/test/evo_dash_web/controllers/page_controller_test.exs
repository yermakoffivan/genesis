defmodule EvoDashWeb.PageControllerTest do
  # This suite seeds the process-global ActiveTasks hub under the local key,
  # which other page mounts could replace or clear if run concurrently.
  use EvoDashWeb.ConnCase, async: false

  alias Phoenix.LiveView.Channel
  alias Phoenix.LiveViewTest.Diff
  alias Phoenix.Socket.{Message, Reply}

  @shell_timeout 5_000

  # ProjectsLive (GET /) and HomeLive (GET /assistant) both redirect first-time
  # users to /welcome via server-based detection
  # (EvoGit.Config.VersionState.onboarding_needed?/0). Isolate the config dir
  # to a per-test temp directory (the override lives in the TEST process'
  # dictionary and reaches the mounted pages through OTP's `:"$callers"` chain)
  # and mark onboarding complete so both routes render their pages instead of
  # redirecting.
  setup do
    # `isolate!/1` creates a unique temp dir, activates it for this process and
    # registers the `File.rm_rf!` cleanup itself. The layout is
    # `<temp dir>/genesis`, the layout `EvoGit.Platform.config_dir/0` expects.
    EvoDash.Test.ConfigDir.isolate!("evogit_page_test_config")

    if Code.ensure_loaded?(EvoGit.Config.VersionState) do
      EvoGit.Config.VersionState.complete_onboarding()
    end

    :ok
  end

  test "GET / renders the Projects page and GET /assistant the chat page", %{conn: conn} do
    html = html_response(get(conn, ~p"/"), 200)
    assert html =~ ~s(id="workbench-idle")
    assert html =~ "No projects"
    refute html =~ ~s(id="project-omnibox")
    refute html =~ ~s(id="task-form")
    refute html =~ ~s(id="chat-form")

    # The Home chat page is the other entry point (HomeLive at /assistant; the
    # legacy /help route 302s there — see redirect_controller_test.exs).
    chat_html = html_response(get(conn, ~p"/assistant"), 200)
    assert chat_html =~ ~s(id="chat-form")

    heading =
      chat_html
      |> Floki.parse_document!()
      |> Floki.find("h1")
      |> Floki.text()
      |> String.trim()

    assert heading == "Genesis Assistant"
  end

  for {path, running_junk, pending_junk} <- [
        {"/", [:c], []},
        {"/assistant", [], ["junk"]},
        {"/tasks", [:c], ["junk"]}
      ] do
    @tag :capture_log
    test "the detached sidebar on #{path} renders with malformed ActiveTasks entries",
         %{conn: conn} do
      path = unquote(path)

      # Keep the seeded snapshot in use until the shell binds: the connected
      # page's normal async reload would race the assertion and replace it.
      EvoDash.Test.Seam.put(:node_aware_task_supervisor, :page_test_no_sidebar_supervisor)

      task = %{
        id: "seeded-hub-task",
        status: :running,
        project_path: "/tmp/seeded_hub_project",
        started_at: DateTime.utc_now()
      }

      EvoDash.ActiveTasks.put(nil, node(), [task | unquote(running_junk)], unquote(pending_junk))

      conn = conn |> Plug.Test.init_test_session(%{}) |> get(path)
      dom = conn |> html_response(200) |> Floki.parse_document!()

      # The HTTP shell has only route metadata. Join the two real roots on a
      # shared transport and forward the scope token just as the browser does.
      transport = %Phoenix.Socket{
        endpoint: @endpoint,
        transport_pid: self(),
        serializer: Phoenix.ChannelTest.NoopSerializer,
        private: %{connect_info: %{session: get_session(conn)}}
      }

      page =
        join_root(transport, dom, "[data-phx-main][data-phx-session]", @endpoint.url() <> path)

      shell = join_root(transport, dom, "#workbench-shell[data-phx-session]", nil)

      assert [token] =
               Floki.attribute(
                 rendered_dom(page.rendered),
                 "#workbench-page",
                 "data-workbench-shell-scope"
               )

      assert token != ""

      topic = shell.topic
      ref = "bind-#{path}"

      send(shell.pid, %Message{
        topic: topic,
        ref: ref,
        event: "event",
        payload: %{"type" => "hook", "event" => "workbench_scope", "value" => %{"token" => token}}
      })

      assert_receive %Reply{topic: ^topic, ref: ^ref, status: :ok}, @shell_timeout

      # HTTP success or an empty shell alone would not exercise the regression.
      # The valid task must survive sanitization and reach the detached sidebar.
      assert await_sidebar_links(shell) == ["/agents?task=seeded-hub-task"]
    end
  end

  defp join_root(transport, dom, selector, url) do
    assert [root] = Floki.find(dom, selector)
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

  defp await_sidebar_links(shell) do
    deadline = System.monotonic_time(:millisecond) + @shell_timeout
    await_sidebar_links(shell.topic, shell.rendered, deadline)
  end

  defp await_sidebar_links(topic, rendered, deadline) do
    case Floki.attribute(rendered_dom(rendered), "#sidebar [data-sidebar-task-link]", "href") do
      [] ->
        receive do
          %Message{topic: ^topic, event: "diff", payload: diff} ->
            await_sidebar_links(topic, Diff.merge_diff(rendered, diff), deadline)
        after
          max(deadline - System.monotonic_time(:millisecond), 0) ->
            flunk("#{topic} did not render the seeded Active Tasks row")
        end

      links ->
        links
    end
  end

  defp rendered_dom(rendered) do
    rendered
    |> Phoenix.LiveView.Diff.to_iodata()
    |> IO.iodata_to_binary()
    |> Floki.parse_fragment!()
  end
end
