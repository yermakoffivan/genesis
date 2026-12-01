# The layout half of the render checks renders the REAL `Layouts.app/1`
# through `render_component/2` (a DEAD render), so the shared helper module is
# loaded explicitly here — this suite must run alone.
Code.require_file("layouts_test_helper.exs", __DIR__)

defmodule EvoDashWeb.WorkspaceSettingsComponentTest.RemoteHarness do
  @moduledoc """
  The same host with `remote: true` — the state a `?node=` (remote) mount is in.
  """
  use Phoenix.LiveView

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component
      module={EvoDashWeb.WorkspaceSettingsComponent}
      id="workspace-settings-dialog"
      dialog?={true}
      node={node()}
      node_id="remote-node"
      remote={true}
    />
    """
  end
end

defmodule EvoDashWeb.WorkspaceSettingsComponentTest.Harness do
  @moduledoc """
  A minimal LiveView that hosts ONLY `EvoDashWeb.WorkspaceSettingsComponent`
  (id `"ws"`, dialog mode), so the component can be driven through
  `live_isolated/3` without the /projects page and its own editor.
  Defined ABOVE the case module: `live_isolated/3` resolves it at run time.
  Plain `Phoenix.LiveView` (not `EvoDashWeb, :live_view`): the dashboard's
  `on_mount` hooks read router params (`params["node"]`), which a
  `live_isolated/3` mount does not have.
  """
  use Phoenix.LiveView

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component
      module={EvoDashWeb.WorkspaceSettingsComponent}
      id="workspace-settings-dialog"
      dialog?={true}
      node={node()}
    />
    """
  end
end

defmodule EvoDashWeb.WorkspaceSettingsComponentTest.InlineHarness do
  @moduledoc """
  The same host in the INLINE shape (`dialog?={false}`, id
  `"workspace-settings-inline"`) — exactly how the /projects composer mounts
  the component inside its own disclosure body.
  """
  use Phoenix.LiveView

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component
      module={EvoDashWeb.WorkspaceSettingsComponent}
      id="workspace-settings-inline"
      dialog?={false}
      node={node()}
    />
    """
  end
end

defmodule EvoDashWeb.WorkspaceSettingsComponentTest.UnavailablePicker do
  @moduledoc """
  A picker seam that can never open a dialog: `pick/2` refuses immediately, the
  shape `EvoDash.DirectoryPicker` answers when wx is missing.
  """
  def pick(_reply_to, _picker_id), do: {:error, :unavailable}
end

defmodule EvoDashWeb.WorkspaceSettingsComponentTest do
  @moduledoc """
  The self-contained workspace/project-settings editor LiveComponent: the
  drop-in replacement for the /projects page's editor state machine.

  It is driven exactly like production does it — a `prepare` event carrying a
  workspace point (the Workbench JS hook's `pushEventTo`) and then the
  `phx-target`-routed events of the shared settings body — and every fixture
  is REAL and private: `EvoDash.Test.IsolatedVCT.isolate!/1` boots one
  `EvoGit.VCT` over its own store, the repositories are real directories under
  a unique temp root, and assertions read either the PERSISTED entry
  (`EvoDash.NodeContext.workspace_entries/1`) or this component's rendered
  markup.

  The component's own assigns (including the `:flash` it puts) are NOT the
  LiveView's: they live in the LiveView's component table, keyed by the
  component id (`component_assigns/2`).
  """
  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import EvoDashWeb.LayoutsTest.Helpers

  alias EvoDash.NodeContext
  alias EvoDashWeb.ProjectsLive.Workspace
  alias EvoGit.VCT

  @component_id "workspace-settings-dialog"
  @dialog_id "#workspace-settings-dialog"
  @inline_component_id "workspace-settings-inline"
  @inline_id "#workspace-settings-inline"
  @async_wait_budget_ms 30_000
  @assigns_timeout_ms 30_000
  @wait_poll_ms 2

  setup %{conn: conn} do
    EvoDash.Test.ConfigDir.isolate!("workspace_settings_component_config")
    EvoDash.Test.IsolatedVCT.isolate!(prefix: "workspace_settings_component_vct")
    EvoGit.Config.VersionState.complete_onboarding()
    EvoDash.ActiveTasks.invalidate(nil, node())
    {:ok, conn: Plug.Test.init_test_session(conn, %{})}
  end

  describe "the dialog shell" do
    test "mounts as #workspace-settings-dialog with the window chrome and no I/O", %{conn: conn} do
      view = mount_component(conn)

      assert has_element?(view, @dialog_id)
      assert has_element?(view, "#{@dialog_id} #workbench-project-settings-window")
      assert has_element?(view, "#workbench-project-settings-window-title", "Project settings")

      assert has_element?(
               view,
               "#workbench-project-settings-window [data-workbench-close-window]"
             )

      # The BODY is withheld until `prepare` (see the prepare cases below): the
      # chrome lives on every page, so a host page that renders its own inline
      # editor must never carry the shared body's element ids (or its HTML
      # comments) twice.
      assert Floki.find(parse(render(view)), "#project-workspace-details") == []
      assert Floki.find(parse(render(view)), "#workspace-details-form") == []
      refute render(view) =~ "<!--"

      # Mount performs NO read and renders no error/alert.
      assert Floki.find(parse(render(view)), "[role=alert]") == []
    end

    test "the app layout mounts the global dialog on every page" do
      doc = parse(render_app(current_page: :dashboard))

      assert [_] = Floki.find(doc, "#workspace-settings-dialog")
      assert [_] = Floki.find(doc, "#workbench-project-settings-window")
      # Only the chrome: the editor body mounts on `prepare`, so the /projects
      # page (which renders the same body inline) has no duplicate element ids
      # and no authoring HTML comments in its client markup.
      assert Floki.find(doc, "#workspace-details-form") == []
    end
  end

  describe "prepare" do
    test "loads the display name, the description and the member roster", %{conn: conn} do
      root = tmp_root!()
      workspace = workspace!(root, ["alpha", "beta"], description: "Two repos")
      name = workspace.name

      view = mount_component(conn)
      prepare(view, workspace.point)
      await(view, fn -> has_element?(view, "#workspace-name-input[value='#{name}']") end)

      assert has_element?(view, "#workspace-description-input", "Two repos")
      assert has_element?(view, "[data-workspace-point='#{workspace.point}']")
      assert has_element?(view, "#workspace-member-add")
      assert rendered_member_ids(view) == workspace.member_ids
    end

    test "a prepare for an unknown point renders the not-found alert instead of crashing", %{
      conn: conn
    } do
      view = mount_component(conn)
      prepare(view, "vct:///workspaces/does-not-exist-#{System.unique_integer([:positive])}")

      await(view, fn -> has_element?(view, "#workspace-settings-load-error") end)

      assert has_element?(
               view,
               "#workspace-settings-load-error[role=alert]",
               "This project no longer exists."
             )

      # The controls fall back to the disabled "no workspace" state.
      assert has_element?(view, "#project-workspace-details", "Loading project…")
    end

    test "a blank point never raises", %{conn: conn} do
      view = mount_component(conn)
      prepare(view, "")

      await(view, fn -> has_element?(view, "#workspace-settings-load-error") end)
    end
  end

  describe "saving the details" do
    test "a rename persists and the component reloads its own entry", %{conn: conn} do
      root = tmp_root!()
      workspace = workspace!(root, ["alpha", "beta"])
      before = persisted_entry(workspace.point)
      view = mount_component(conn)
      prepare(view, workspace.point)
      await_loaded(view, workspace)

      form = element(view, "#workspace-details-form")
      params = %{"name" => "Renamed project", "description" => "A renamed scope"}
      render_change(form, params)
      render_submit(form, params)

      # The rendered input already carries the DRAFT the moment `render_change`
      # ran, so the draft value alone is not a settle signal: wait for the
      # component's own in-flight marker to clear and its drafts to be dropped
      # (both happen only after the save answered and the entry was reloaded).
      await_idle(view)
      await(view, fn -> has_element?(view, "#workspace-name-input[value='Renamed project']") end)

      entry = persisted_entry(workspace.point)
      assert entry.name == "Renamed project"
      assert entry.description == "A renamed scope"
      # The identity (point/slug) and the stored order are untouched.
      assert entry.point == before.point
      assert entry.slug == before.slug
      assert Workspace.ordered_member_ids(entry) == Workspace.ordered_member_ids(before)
      assert has_element?(view, "#workspace-description-input", "A renamed scope")
    end
  end

  describe "member mutations" do
    test "adding a repository that does not exist is refused, flashes the real reason and keeps the input",
         %{conn: conn} do
      root = tmp_root!()
      workspace = workspace!(root, ["alpha"])
      view = mount_component(conn)
      prepare(view, workspace.point)
      await_loaded(view, workspace)

      missing = Path.join(root, "not-a-directory")
      form = element(view, "#workspace-member-add")
      render_change(form, %{"member" => missing})
      render_submit(form, %{"member" => missing})

      await(view, fn -> flash_error(view) == Workspace.error_message(:repository_not_found) end)

      assert Workspace.error_message(:repository_not_found) ==
               "That repository folder does not exist."

      # The typed value STAYS on screen so it can be corrected.
      assert has_element?(view, "#workspace-member-input[value='#{missing}']")
      # And nothing was written.
      assert rendered_member_ids(view) == workspace.member_ids
    end

    test "a member moves one step and the roster re-renders in the new order", %{conn: conn} do
      root = tmp_root!()
      workspace = workspace!(root, ["alpha", "beta", "gamma"])
      [first, second, third] = workspace.member_ids
      view = mount_component(conn)
      prepare(view, workspace.point)
      await_loaded(view, workspace)

      view
      |> element(
        "button[phx-click=move_workspace_member][phx-value-member-id='#{third}']" <>
          "[phx-value-direction=up]"
      )
      |> render_click()

      await(view, fn -> rendered_member_ids(view) == [first, third, second] end)

      assert Workspace.ordered_member_ids(persisted_entry(workspace.point)) ==
               [first, third, second]
    end

    test "a member is removed and the row disappears", %{conn: conn} do
      root = tmp_root!()
      workspace = workspace!(root, ["alpha", "beta", "gamma"])
      [first, second, third] = workspace.member_ids
      view = mount_component(conn)
      prepare(view, workspace.point)
      await_loaded(view, workspace)

      view
      |> element("button[phx-click=remove_workspace_member][phx-value-member-id='#{second}']")
      |> render_click()

      await(view, fn -> rendered_member_ids(view) == [first, third] end)
      assert Workspace.ordered_member_ids(persisted_entry(workspace.point)) == [first, third]
      refute has_element?(view, "[data-workspace-member-id='#{second}']")
    end
  end

  describe "the visible error alert" do
    test "a refusal renders the real reason in BOTH mount shapes and dismissal clears it",
         %{conn: conn} do
      root = tmp_root!()
      workspace = workspace!(root, ["alpha"])
      missing = Path.join(root, "not-a-directory")
      refusal = Workspace.error_message(:repository_not_found)

      assert refusal == "That repository folder does not exist."

      for {view, target, component_id} <- [
            {mount_component(conn), @dialog_id, @component_id},
            {mount_inline(conn), @inline_id, @inline_component_id}
          ] do
        prepare_at(view, target, workspace.point)
        await_loaded(view, workspace)

        form = element(view, "#workspace-member-add")
        render_change(form, %{"member" => missing})
        render_submit(form, %{"member" => missing})

        # The refusal is visible from the component's OWN markup — neither host
        # renders a flash group — with the store's real refusal text.
        await(view, fn ->
          has_element?(view, "#workspace-settings-error[role=alert]", refusal)
        end)

        # The flash put alongside it is preserved for hosts that render one.
        assert flash_error(view, component_id) == refusal

        view
        |> element("button[phx-click=dismiss_workspace_error]")
        |> render_click()

        refute has_element?(view, "#workspace-settings-error")
      end
    end
  end

  describe "the stale-result guard" do
    test "a prepare for B immediately after A never renders A's roster", %{conn: conn} do
      root = tmp_root!()
      first = workspace!(root, ["alpha", "beta"])
      second = workspace!(root, ["delta"])

      view = mount_component(conn)
      prepare(view, first.point)
      prepare(view, second.point)

      await(view, fn -> rendered_member_ids(view) == second.member_ids end)

      assert has_element?(view, "[data-workspace-point='#{second.point}']")
      assert has_element?(view, "#workspace-name-input[value='#{second.name}']")
      # A's name and A's member rows are nowhere in the final frame.
      refute render(view) =~ first.name

      refute Enum.any?(
               first.member_ids,
               &has_element?(view, "[data-workspace-member-id='#{&1}']")
             )
    end
  end

  describe "the member-add directory picker" do
    test "a local pick fills the member input without submitting", %{conn: conn} do
      install_fake_picker!()
      root = tmp_root!()
      workspace = workspace!(root, ["alpha"])
      view = mount_component(conn)
      prepare(view, workspace.point)
      await_loaded(view, workspace)

      assert has_element?(view, "#workspace-member-browse[phx-click=pick_member_directory]")

      view
      |> element("#workspace-member-browse")
      |> render_click()

      await(view, fn ->
        has_element?(view, "#workspace-member-input[value='/fake/picked/dir']")
      end)

      # The form is NOT auto-submitted: the roster is unchanged.
      assert rendered_member_ids(view) == workspace.member_ids
    end

    test "a remote mount renders the member editor without the Browse button", %{conn: conn} do
      root = tmp_root!()
      workspace = workspace!(root, ["alpha"])

      {:ok, view, _html} =
        live_isolated(conn, EvoDashWeb.WorkspaceSettingsComponentTest.RemoteHarness)

      prepare(view, workspace.point)
      await_loaded(view, workspace)

      # The roster is there, but the picker button is deliberately ABSENT: a
      # `?node=` mount must never pop a wx dialog on the remote node.
      assert has_element?(view, "#workspace-member-add")
      refute has_element?(view, "#workspace-member-browse")
    end

    test "an unavailable picker reports it instead of opening a dialog", %{conn: conn} do
      install_picker!(EvoDashWeb.WorkspaceSettingsComponentTest.UnavailablePicker)
      root = tmp_root!()
      workspace = workspace!(root, ["alpha"])
      view = mount_component(conn)
      prepare(view, workspace.point)
      await_loaded(view, workspace)

      assert has_element?(view, "#workspace-member-browse[phx-click=pick_member_directory]")

      view
      |> element("#workspace-member-browse")
      |> render_click()

      # The worker's refusal comes back through `send_update/3` and the
      # component both announces it to the hook and shows the fallback hint.
      await(view, fn -> has_element?(view, "#workspace-settings-picker-hint") end)

      assert_push_event(view, "picker_result:workspace_member", %{unavailable: true})
      assert has_element?(view, "#workspace-settings-picker-hint", "file picker is unavailable")

      # Nothing is auto-submitted: the roster is unchanged.
      assert rendered_member_ids(view) == workspace.member_ids
    end
  end

  ## Fixtures

  defp mount_component(conn) do
    {:ok, view, _html} = live_isolated(conn, EvoDashWeb.WorkspaceSettingsComponentTest.Harness)
    view
  end

  defp mount_inline(conn) do
    {:ok, view, _html} =
      live_isolated(conn, EvoDashWeb.WorkspaceSettingsComponentTest.InlineHarness)

    view
  end

  defp tmp_root! do
    root =
      Path.join(
        System.tmp_dir!(),
        "workspace_settings_component-#{System.pid()}-#{System.unique_integer([:positive])}-" <>
          Integer.to_string(:rand.uniform(4_294_967_296) - 1, 16)
      )

    File.mkdir_p!(root)
    on_exit(fn -> EvoDash.Test.FsCleanup.rm_rf!(root) end)
    root
  end

  defp repo!(root, basename) do
    path = Path.join(root, basename)
    File.mkdir_p!(path)
    assert {:ok, link} = VCT.link(path, name: basename)
    link
  end

  # A workspace over one member per basename (member POINTS, the shape the
  # dashboard itself writes), answering everything a test needs about it.
  defp workspace!(root, basenames, opts \\ []) do
    links = Enum.map(basenames, &repo!(root, &1))
    name = Keyword.get(opts, :name, "Settings #{System.unique_integer([:positive])}")
    description = Keyword.get(opts, :description)

    assert {:ok, workspace} =
             VCT.create_workspace(
               name,
               description,
               Enum.map(links, &%{"point" => &1.point}),
               []
             )

    entry = persisted_entry(workspace.point)

    %{
      point: workspace.point,
      name: name,
      links: links,
      member_ids: Workspace.ordered_member_ids(entry)
    }
  end

  ## Driving the component

  # What the Workbench JS hook does: push `prepare` AT the component (its
  # `pushEventTo("#workspace-settings-dialog", …)`).
  defp prepare(view, point), do: prepare_at(view, @dialog_id, point)

  defp prepare_at(view, target, point) do
    view |> with_target(target) |> render_click("prepare", %{"point" => point})
    view
  end

  defp await_loaded(view, workspace) do
    await(view, fn -> has_element?(view, "#workspace-name-input[value='#{workspace.name}']") end)
  end

  defp install_fake_picker! do
    install_picker!(EvoDash.DirectoryPicker.Fake)
  end

  # Swaps the picker seam for one test and restores the previous value.
  defp install_picker!(module) do
    original = Application.get_env(:evo_dash, :directory_picker_module)
    Application.put_env(:evo_dash, :directory_picker_module, module)

    on_exit(fn ->
      if original do
        Application.put_env(:evo_dash, :directory_picker_module, original)
      else
        Application.delete_env(:evo_dash, :directory_picker_module)
      end
    end)

    :ok
  end

  ## Assertion helpers

  defp rendered_member_ids(view) do
    view
    |> render()
    |> parse()
    |> Floki.find("[data-workspace-member-id]")
    |> Enum.map(fn row -> row |> Floki.attribute("data-workspace-member-id") |> List.first() end)
  end

  defp persisted_entry(point) when is_binary(point) do
    Workspace.entry(NodeContext.workspace_entries(node()), point)
  end

  # The component's OWN assigns — `:sys.get_state/1` on the LiveView keeps them
  # in its component table, NOT at the top level of its socket assigns.
  defp component_assigns(view, component_id \\ @component_id) do
    %{components: {cids, _ids, _uuids}} = :sys.get_state(view.pid, @assigns_timeout_ms)

    Enum.find_value(cids, fn {_cid, {_module, id, assigns, _private, _prints}} ->
      if id == component_id, do: assigns
    end)
  end

  defp flash_error(view, component_id \\ @component_id) do
    case component_assigns(view, component_id) do
      %{flash: %{"error" => message}} -> message
      _none -> nil
    end
  end

  # The host view is accepted for call-site symmetry: the settle predicates
  # read the component's own assigns, never the view.
  defp await(_view, fun), do: wait_until("the workspace settings component settled", fun)

  # The component's OWN in-flight predicate: nothing is saving and both drafts
  # are nil (a successful save reloads the entry and drops them).
  defp await_idle(view) do
    await(view, fn ->
      assigns = component_assigns(view)

      assigns[:saving] == nil and assigns[:name_input] == nil and
        assigns[:description_input] == nil
    end)
  end

  defp wait_until(description, fun, budget_ms \\ @async_wait_budget_ms) do
    deadline = System.monotonic_time(:millisecond) + budget_ms
    poll_until(description, fun, deadline)
  end

  defp poll_until(description, fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("timed out after #{@async_wait_budget_ms} ms waiting until #{description}")

      true ->
        Process.sleep(@wait_poll_ms)
        poll_until(description, fun, deadline)
    end
  end
end
