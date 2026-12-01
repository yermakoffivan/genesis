defmodule EvoDashWeb.Components.WorkbenchTopBarTest do
  @moduledoc """
  Coverage contract for `EvoDashWeb.WorkbenchTopBar`, the shell's recent-projects
  quick switcher.

  The split:
    * `resolve_selection/4` plus the transport `:active_project` cache are PURE
      units — the cross-page fallback (`active_project_path || project || cached`)
      and the "absence is a state" rule (a mismatched node, a blank/non-binary
      cached value or no cache entry all resolve to nil).
    * The recent menu itself is rendered through REAL pages: `/projects` for the
      active workspace row and the eight-row cap, `/tasks` for a page with no
      project identity at all. Rows are read out of the DOM (name, primary repo,
      href, `aria-current`), never out of assigns.
    * `send_update(refresh: true)` re-reads the registry: the isolated VCT
      receives the read and a workspace seeded AFTER mount only reaches the menu
      through a second read, while a plain component re-render keeps the rows it
      already has.
    * The page-driven refresh (`{:vct_updated, node}`) is exercised on
      `/projects`, which subscribes to the shared `"vct"` topic. A
      `:project_registry` cache seed is PROVISIONAL: it may paint the first
      frame, but an EMPTY or stale seed never answers for the registry, so the
      one registry read still runs (the seed can only accelerate, never cancel).

  The remote `&node=<id>` href shape is a row-shaping unit: this VM stays
  undistributed, so a mounted page can never hold a connected remote host
  (`WorkbenchComponent.hosts/2` resolves remote nodes through `Node.list/1`).
  """

  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias EvoDash.WorkbenchSidebarCache
  alias EvoDashWeb.{WorkbenchComponent, WorkbenchProjects, WorkbenchTopBar}

  # `:sys.get_state/2` and the render round-trips can be starved on a shared
  # host, so every wait carries an explicit budget instead of the 5 s default.
  @assigns_timeout_ms 30_000
  @async_wait_budget_ms 30_000
  @topbar_id "workbench-top-actions"

  # A bounded poll cadence, written as a receive timeout (never a fixed sleep).
  @poll_ms 2

  setup do
    # The page's config dir and project registry are per-test: onboarding is
    # completed in the private dir and the registry is this test's own
    # `EvoGit.VCT` instance, resolved by the mounted page through `VCTScope`.
    EvoDash.Test.ConfigDir.isolate!("workbench_topbar_test_config")
    EvoDash.Test.IsolatedVCT.isolate!()
    EvoGit.Config.VersionState.complete_onboarding()
    :ok
  end

  describe "resolve_selection/4 — the cross-page fallback contract" do
    test "active_project_path wins over project and a cached entry" do
      assert WorkbenchTopBar.resolve_selection(
               "vct:///workspaces/active",
               "project",
               {nil, "c"},
               nil
             ) == "vct:///workspaces/active"
    end

    test "project is used when no active_project_path is supplied" do
      assert WorkbenchTopBar.resolve_selection(nil, "project", {nil, "cached"}, nil) == "project"
    end

    test "the cached selection is used only when the node ids match" do
      cached = {"remote-1", "vct:///workspaces/cached"}

      assert WorkbenchTopBar.resolve_selection(nil, nil, cached, "remote-1") ==
               "vct:///workspaces/cached"

      assert WorkbenchTopBar.resolve_selection(nil, nil, {nil, "vct:///workspaces/local"}, nil) ==
               "vct:///workspaces/local"
    end

    test "a cached entry recorded for another node is ignored" do
      assert WorkbenchTopBar.resolve_selection(
               nil,
               nil,
               {"remote-1", "vct:///workspaces/cached"},
               nil
             ) ==
               nil

      assert WorkbenchTopBar.resolve_selection(
               nil,
               nil,
               {nil, "vct:///workspaces/local"},
               "remote-1"
             ) == nil
    end

    test "a blank or non-binary cached selection resolves to nil" do
      for cached <- [{nil, ""}, {nil, nil}, {nil, 42}, {nil, {:point, "x"}}] do
        assert WorkbenchTopBar.resolve_selection(nil, nil, cached, nil) == nil
      end
    end

    test "nothing cached resolves to nil" do
      for cached <- [nil, :none, "vct:///workspaces/unwrapped", %{}] do
        assert WorkbenchTopBar.resolve_selection(nil, nil, cached, nil) == nil
      end
    end
  end

  describe "recent-projects menu through a real page" do
    test "/projects lists at most eight workspaces with their name and primary repo", %{
      conn: conn
    } do
      seeded = for i <- 1..9, do: seed_workspace!("Workspace #{i}", "repo-#{i}")

      {:ok, view, _html} = live(conn, ~p"/projects")
      rows = await_topbar_rows(view, 8)

      # The registry is newest-first; the ninth (oldest) workspace must not fit.
      assert length(rows) == 8
      assert rows |> Enum.map(& &1.name) |> Enum.uniq() |> length() == 8
      assert Enum.all?(rows, &(&1.name in Enum.map(seeded, fn {_point, name, _repo} -> name end)))

      by_name = Map.new(seeded, fn {point, name, repo} -> {name, {point, repo}} end)

      for row <- rows do
        {point, repo} = Map.fetch!(by_name, row.name)
        assert row.repo == repo
        assert row.href == expected_href(point)
        refute String.contains?(row.href, repo_path(repo))
      end
    end

    test "the active workspace row carries aria-current=page and links to its point", %{
      conn: conn
    } do
      {_alpha, "Workspace Alpha", _repo} = seed_workspace!("Workspace Alpha", "alpha-api")
      {beta, "Workspace Beta", "beta-web"} = seed_workspace!("Workspace Beta", "beta-web")
      {_gamma, "Workspace Gamma", _repo} = seed_workspace!("Workspace Gamma", "gamma-ui")

      {:ok, view, _html} = live(conn, "/projects?project=#{URI.encode_www_form(beta)}")
      rows = await_topbar_rows(view, 3)

      active = Enum.filter(rows, &(&1.aria_current == "page"))
      assert [row] = active
      assert row.name == "Workspace Beta"
      assert row.repo == "beta-web"
      assert row.href == expected_href(beta)
      assert Enum.count(rows, &is_nil(&1.aria_current)) == length(rows) - 1
    end

    test "an empty registry renders the 'No recent projects' link to /projects", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/projects")

      assert has_element?(
               view,
               "#workbench-recent a.workbench-top-menu-item[href='/projects']",
               "No recent projects"
             )

      assert topbar_rows(view) == []
    end

    test "a remote host row carries &node=<id> and never a repository path" do
      point = "vct:///workspaces/remote-space"

      host = %{id: "remote-1", name: "Remote box", node: :remote_host@example}

      entry = %{
        point: point,
        name: "Remote workspace",
        members: [%{"name" => "remote-repo", "path" => "/srv/checkouts/remote-repo"}]
      }

      assert [{%{id: "remote-1"}, row}] =
               WorkbenchProjects.recent_projects(
                 [host],
                 %{"remote-1" => [entry]},
                 nil,
                 "remote-1",
                 wb_open: true
               )

      assert row.name == "Remote workspace"
      assert row.repo == "remote-repo"

      assert row.href ==
               WorkbenchComponent.navigation_path("/projects", "remote-1",
                 project: point,
                 wb_open: "1"
               )

      assert row.href =~ "node=remote-1"
      assert row.href =~ "wb_open=1"
      refute row.href =~ "/srv/checkouts/remote-repo"
    end
  end

  describe "the active-project fallback and the transport cache" do
    test "a page with no project identity renders no GitHub action", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = await_topbar_read(view)

      assert has_element?(view, "#workbench-top-actions #workbench-recent")
      refute has_element?(view, "#workbench-github-button")

      refute has_element?(
               view,
               "#workbench-recent a.workbench-top-menu-item[aria-current='page']"
             )
    end

    test "the transport cache round-trips {node_id, selection} for a later page" do
      socket = %Phoenix.LiveView.Socket{transport_pid: self(), assigns: %{__changed__: %{}}}
      point = "vct:///workspaces/remembered"

      assert WorkbenchSidebarCache.get(socket, :active_project) == nil
      assert :ok = WorkbenchSidebarCache.put(socket, :active_project, {nil, point})

      cached = WorkbenchSidebarCache.get(socket, :active_project)
      assert cached == {nil, point}

      assert WorkbenchTopBar.resolve_selection(nil, nil, cached, nil) == point
      assert WorkbenchTopBar.resolve_selection(nil, nil, cached, "remote-1") == nil

      assert WorkbenchTopBar.resolve_selection(nil, nil, {nil, ""}, nil) == nil
      assert WorkbenchTopBar.resolve_selection(nil, nil, nil, nil) == nil
    end

    test "a socket without a transport pid can neither cache nor read a selection" do
      socket = %Phoenix.LiveView.Socket{}

      assert WorkbenchSidebarCache.get(socket, :active_project) == nil

      assert :ok =
               WorkbenchSidebarCache.put(socket, :active_project, {nil, "vct:///workspaces/x"})
    end
  end

  describe "refresh re-reads the registry without polling" do
    test "a plain re-render keeps the rows it has; send_update(refresh: true) re-reads", %{
      conn: conn
    } do
      {alpha_point, "Workspace Alpha", _repo} = seed_workspace!("Workspace Alpha", "alpha-api")
      vct = trace_vct_reads()

      {:ok, view, _html} = live(conn, ~p"/tasks")
      rows = await_topbar_rows(view, 1)
      assert Enum.map(rows, & &1.name) == ["Workspace Alpha"]
      assert take_vct_reads(vct, 5_000) >= 1

      # Seeded AFTER the first read: only a NEW read can put Beta in the menu.
      # The Tasks page is not subscribed to "vct", so this mutation is silent.
      {_beta_point, "Workspace Beta", _repo} = seed_workspace!("Workspace Beta", "beta-web")

      # A PLAIN update (no `refresh`): the new selection is observable on the
      # rendered Alpha row, so the update provably ran — yet it must not read
      # the registry and Beta must stay out of the menu.
      Phoenix.LiveView.send_update(view.pid, WorkbenchTopBar,
        id: @topbar_id,
        active_project_path: alpha_point
      )

      _ = :sys.get_state(view.pid, @assigns_timeout_ms)
      rows = topbar_rows(view)
      assert [%{name: "Workspace Alpha", aria_current: "page"}] = rows
      assert take_vct_reads(vct, 200) == 0

      Phoenix.LiveView.send_update(view.pid, WorkbenchTopBar, id: @topbar_id, refresh: true)
      rows = await_topbar_rows(view, 2)

      assert Enum.any?(rows, &(&1.name == "Workspace Beta"))
      assert take_vct_reads(vct, 5_000) >= 1
    end

    test "the page's {:vct_updated, node} path refreshes the top bar too", %{conn: conn} do
      {_alpha_point, "Workspace Alpha", _repo} = seed_workspace!("Workspace Alpha", "alpha-api")

      {:ok, view, _html} = live(conn, ~p"/projects")
      assert Enum.any?(await_topbar_rows(view, 1), &(&1.name == "Workspace Alpha"))

      {_beta_point, "Workspace Beta", _repo} = seed_workspace!("Workspace Beta", "beta-web")

      rows = await_topbar_rows(view, 2)
      assert Enum.any?(rows, &(&1.name == "Workspace Beta"))
    end
  end

  describe "a provisional cache seed never cancels the one registry read" do
    # Both cases drive the seed through the REAL transport cache, keyed by the
    # host list: on `/tasks` (no remote targets) that list is exactly
    # `WorkbenchComponent.hosts([], %{})`, so the mount's own `finish_read/1`
    # writes the entry the NEXT update on the same transport seeds from.
    test "an EMPTY cache seed still starts the registry read", %{conn: conn} do
      vct = trace_vct_reads()

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = await_topbar_read(view)
      assert topbar_rows(view) == []
      # The mount's read has settled and cached this host list's EMPTY roster
      # (`%{nil => []}`): the seed the next update is about to hit. The witness
      # counts EVERY reader at the isolated VCT, so the sidebar's own mount read
      # is in here too; only the count AFTER the update must be exactly one.
      assert take_vct_reads(vct, 5_000) >= 1

      {alpha_point, "Workspace Alpha", _repo} = seed_workspace!("Workspace Alpha", "alpha-api")

      # `project` changes the component identity (`{project, node_id, hosts}`),
      # so `update/2` resets and re-seeds. The HOST LIST is unchanged, so the
      # cached (empty) entry matches and the seed LANDS.
      Phoenix.LiveView.send_update(view.pid, WorkbenchTopBar,
        id: @topbar_id,
        project: alpha_point
      )

      rows = await_topbar_name(view, "Workspace Alpha", 1)
      assert Enum.map(rows, & &1.name) == ["Workspace Alpha"]

      # Exactly one read, and it is the one that filled the menu. Pre-fix the
      # landed empty seed made `result` non-nil, so `start_reads/1` never ran
      # and the menu kept rendering the "No recent projects" empty state.
      assert take_vct_reads(vct, 5_000) == 1
    end

    test "a non-empty cache seed does not cancel the read either", %{conn: conn} do
      {_alpha_point, "Workspace Alpha", _repo} = seed_workspace!("Workspace Alpha", "alpha-api")
      vct = trace_vct_reads()

      {:ok, view, _html} = live(conn, ~p"/tasks")
      assert Enum.any?(await_topbar_rows(view, 1), &(&1.name == "Workspace Alpha"))
      # The mount has settled and cached a NON-EMPTY roster for this host list
      # (the sidebar shares this mount read, hence the lower bound).
      assert take_vct_reads(vct, 5_000) >= 1

      {beta_point, "Workspace Beta", _repo} = seed_workspace!("Workspace Beta", "beta-web")

      Phoenix.LiveView.send_update(view.pid, WorkbenchTopBar,
        id: @topbar_id,
        project: beta_point
      )

      rows = await_topbar_name(view, "Workspace Beta", 2)
      # `ensure_current_project/4` may add the selection row, so assert on the
      # names being present, never on an exact row count.
      assert Enum.any?(rows, &(&1.name == "Workspace Beta"))

      # The read answered for the registry, not the seed. Pre-fix the
      # non-empty seed cancelled the read, so Beta never reached the menu.
      assert take_vct_reads(vct, 5_000) == 1
    end
  end

  # -- fixtures --------------------------------------------------------------

  # ONE workspace over ONE linked repository (the product's primary-member
  # shape). The repository path is never required to exist; the workspace name
  # is the row's primary line and the repository basename its muted label.
  defp seed_workspace!(name, repo) do
    path = repo_path(repo)
    {:ok, link} = EvoGit.VCT.link(path, name: repo)

    {:ok, workspace} =
      EvoGit.VCT.create_workspace(name, nil, [%{"path" => path, "point" => link.point}], [])

    {workspace.point, name, repo}
  end

  defp repo_path(repo), do: Path.join(System.tmp_dir!(), "workbench_topbar_#{repo}")

  defp expected_href(point) do
    WorkbenchComponent.navigation_path("/projects", nil, project: point, wb_open: "1")
  end

  # -- DOM reads -------------------------------------------------------------

  defp topbar_rows(view) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find("#workbench-recent a.workbench-top-menu-item")
    |> Enum.filter(&(Floki.find(&1, ".workbench-top-menu-name") != []))
    |> Enum.map(fn row ->
      %{
        name: row |> Floki.find(".workbench-top-menu-name") |> Floki.text() |> String.trim(),
        repo: row |> Floki.find(".workbench-top-menu-repo") |> Floki.text() |> String.trim(),
        href: row |> Floki.attribute("href") |> List.first() |> normalize_href(),
        aria_current: row |> Floki.attribute("aria-current") |> List.first()
      }
    end)
  end

  defp normalize_href(nil), do: nil
  defp normalize_href(href), do: String.replace(href, "&amp;", "&")

  # -- bounded waits ---------------------------------------------------------

  # The registry read is a component-owned `start_async`, so the rows appear
  # only after the page applied its result. Poll a fresh render (a synchronous
  # round-trip) at a 2 ms cadence until the expected count or the deadline.
  defp await_topbar_rows(view, count) do
    do_await_topbar_rows(view, count, System.monotonic_time(:millisecond) + @async_wait_budget_ms)
  end

  defp do_await_topbar_rows(view, count, deadline) do
    rows = topbar_rows(view)

    cond do
      length(rows) >= count ->
        rows

      System.monotonic_time(:millisecond) >= deadline ->
        rows

      true ->
        receive do
        after
          @poll_ms -> :ok
        end

        do_await_topbar_rows(view, count, deadline)
    end
  end

  # Until the registry answers, `ensure_current_project/4` synthesizes the
  # selection row from the point (its name is the point's slug), so a row-count
  # wait can return that provisional row. Wait for the REAL row by name at the
  # same bounded, sleep-free cadence.
  defp await_topbar_name(view, name, count) do
    do_await_topbar_name(
      view,
      name,
      count,
      System.monotonic_time(:millisecond) + @async_wait_budget_ms
    )
  end

  defp do_await_topbar_name(view, name, count, deadline) do
    rows = topbar_rows(view)

    cond do
      length(rows) >= count and Enum.any?(rows, &(&1.name == name)) ->
        rows

      System.monotonic_time(:millisecond) >= deadline ->
        rows

      true ->
        receive do
        after
          @poll_ms -> :ok
        end

        do_await_topbar_name(view, name, count, deadline)
    end
  end

  # A page with no seedable rows still has to finish its read; wait for the
  # component to settle its assigns (and render that settled frame).
  defp await_topbar_read(view) do
    _ = :sys.get_state(view.pid, @assigns_timeout_ms)
    render(view)
  end

  # -- registry-read witness -------------------------------------------------

  # Trace the isolated VCT process for `:receive`; a registry read arrives as
  # `{:"$gen_call", from, {:workspace_entries, opts}}`. Only this test's
  # instance is traced, so no concurrent module can contribute a message.
  defp trace_vct_reads do
    pid = EvoGit.VCT.server() |> Process.whereis()
    _ = :erlang.trace(pid, true, [:receive])
    on_exit(fn -> :erlang.trace(pid, false, [:receive]) end)
    pid
  end

  # Counts `{:workspace_entries, _}` receives, waiting up to `timeout` for the
  # first trace message and then draining everything already queued.
  defp take_vct_reads(pid, timeout) do
    receive do
      {:trace, ^pid, :receive, message} ->
        count = if workspace_entries_call?(message), do: 1, else: 0
        count + take_vct_reads(pid, 0)
    after
      timeout -> 0
    end
  end

  defp workspace_entries_call?({:"$gen_call", _from, {:workspace_entries, _opts}}), do: true
  defp workspace_entries_call?(_message), do: false
end
