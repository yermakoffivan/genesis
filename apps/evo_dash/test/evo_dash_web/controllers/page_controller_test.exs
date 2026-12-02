Code.require_file("../live/workbench_client.exs", __DIR__)

defmodule EvoDashWeb.PageControllerTest do
  # This suite seeds the process-global ActiveTasks hub under the local key,
  # which other page mounts could replace or clear if run concurrently.
  use EvoDashWeb.ConnCase, async: false

  alias EvoDashWeb.WorkbenchTestClient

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

      # A connected Projects page auto-activates the newest workspace. Keep
      # unrelated suites' workspaces out of this test's shell-scope handshake.
      if path == "/", do: EvoDash.Test.IsolatedVCT.isolate!(prefix: "evogit_page_test_vct")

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

      {page, shell} = WorkbenchTestClient.mount(conn, path)
      WorkbenchTestClient.bind_shell(page, shell)

      # HTTP success or an empty shell alone would not exercise the regression.
      # The valid task must survive sanitization and reach the detached sidebar.
      links =
        shell
        |> WorkbenchTestClient.html()
        |> Floki.parse_fragment!()
        |> Floki.attribute("#sidebar [data-sidebar-task-link]", "href")

      assert links == ["/agents?task=seeded-hub-task"]
    end
  end
end
