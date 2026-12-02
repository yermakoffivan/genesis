defmodule EvoDashWeb.ProjectsLive.WorkspaceSlugNavigationTest do
  @moduledoc """
  A saved workspace SLUG change MOVES the point, so the routed Workspace Settings
  page must navigate to the NEW `vct:///workspaces/<slug>` URL (the old point no
  longer names the workspace).

  The slug RPC is stubbed through the `:workspace_slug_runner` seam (an
  application-wide `Application.put_env/3`), which is why this module is
  `async: false`. Every other registry read runs against a private VCT instance.
  """

  use EvoDashWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias EvoDash.NodeContext
  alias EvoDash.Test.SettingsAwait
  alias EvoDashWeb.ProjectsLive.Workspace
  alias EvoGit.VCT

  @editor "#project-settings-editor"
  @details "#{@editor} #workspace-details-form"
  @wait_ms 30_000

  setup %{conn: conn} do
    root = EvoDash.Test.ConfigDir.isolate!("workspace_slug_navigation_config")
    vct = EvoDash.Test.IsolatedVCT.isolate!(prefix: "workspace_slug_navigation_vct")
    EvoGit.Config.VersionState.complete_onboarding()
    EvoDash.ActiveTasks.invalidate(nil, node())
    {:ok, conn: Plug.Test.init_test_session(conn, %{}), root: root, vct: vct}
  end

  test "a saved slug change navigates the settings page to the new point", %{
    conn: conn,
    root: root
  } do
    {point, _links} = workspace!(root, ["alpha"])
    entry = persisted_entry(point)
    test_pid = self()
    new_slug = "renamed-" <> Integer.to_string(System.unique_integer([:positive]))
    new_point = "vct:///workspaces/" <> new_slug
    new_path = ~p"/projects/settings?#{%{project: new_point}}"

    install_slug_runner!(fn node, key, slug ->
      send(test_pid, {:slug_runner_called, node, key, slug})
      {:ok, %{entry | slug: new_slug, point: new_point}}
    end)

    {:ok, view, _html} = live(conn, ~p"/projects/settings?#{%{project: point}}")

    SettingsAwait.await_rendered(
      view,
      ~s{#{@editor} [data-workspace-point="#{point}"]}
    )

    params = %{
      "name" => entry.name,
      "description" => entry.description || "",
      "slug" => new_slug
    }

    form = element(view, @details)
    render_change(form, params)
    render_submit(form, params)

    assert_receive {:slug_runner_called, msg_node, key, ^new_slug}, @wait_ms
    assert msg_node == node()
    assert key == point

    # The page redirects (live-navigates) to the route naming the NEW point...
    flash = assert_redirect(view, new_path, @wait_ms)

    # ...carrying the user-visible success flash onto the destination page.
    assert flash["info"] == "Workspace slug changed."

    {:ok, destination, destination_html} =
      follow_redirect({:error, {:live_redirect, %{to: new_path, flash: flash}}}, conn)

    assert destination.module == EvoDashWeb.ProjectsLive
    assert destination_html =~ "Workspace slug changed."

    # ...and the OLD point is gone from that URL.
    assert new_path =~ URI.encode_www_form(new_point)
    refute new_path =~ URI.encode_www_form(point)
  end

  defp install_slug_runner!(fun) do
    original = Application.fetch_env(:evo_dash, :workspace_slug_runner)
    Application.put_env(:evo_dash, :workspace_slug_runner, fun)

    on_exit(fn ->
      case original do
        {:ok, previous} -> Application.put_env(:evo_dash, :workspace_slug_runner, previous)
        :error -> Application.delete_env(:evo_dash, :workspace_slug_runner)
      end
    end)
  end

  defp repo!(root, name) do
    path = Path.join(root, name)
    File.mkdir_p!(path)
    assert {:ok, link} = VCT.link(path, name: name)
    link
  end

  # The display name doubles as the workspace SLUG in this core, so it must be a
  # valid one-segment value (the slug rule refuses whitespace).
  defp workspace!(root, names, opts \\ []) do
    links = Enum.map(names, &repo!(root, &1))

    name =
      Keyword.get(
        opts,
        :name,
        "navigation-" <> Integer.to_string(System.unique_integer([:positive]))
      )

    refs = Enum.map(links, &%{"point" => &1.point})
    assert {:ok, workspace} = VCT.create_workspace(name, nil, refs, [])
    {workspace.point, links}
  end

  defp persisted_entry(point), do: Workspace.entry(NodeContext.workspace_entries(node()), point)
end
