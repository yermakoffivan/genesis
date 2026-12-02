# Dashboard LiveView test suite.
#
# NOTE: this file is intentionally long — it is the comprehensive test suite
# for the full dashboard UX, including the remote-node contexts (node-aware
# render gate, palette, per-node state persistence) from the `aa4605cc`
# workstream.

# ---------------------------------------------------------------------------
# The suite is split across three modules for one reason: everything that
# touches a MUTABLE process-wide global shared with another `async: true`
# module lives in the sync module at the bottom of this file, so the bulk of
# the suite can run async. Precedent: review_live_test.exs (async modules
# first, sync module last, shared helpers hoisted into a Helpers module).
#
# `EvoDashWeb.ProjectsLiveTest.Helpers` owns the fixtures, the bounded-poll
# waits and the per-test setup callbacks; bodies are unchanged apart from
# `defp` -> `def` (one module imports them, they are no longer file-private).
#
# ORDER MATTERS: every helper module (Helpers, and the fake
# `ConnectionManager` GenServer) is defined BEFORE the first test module.
# A module defined AFTER a test module is not guaranteed to be loaded when
# that module's tests run (`start_supervised!` would raise "…was given as a
# child to a supervisor but it does not exist"), so the trailing fake module
# was moved to the top of this file.
#
# Config isolation is the per-process `:config_dir_fun` seam
# (`EvoDash.Test.ConfigDir.isolate!/1` in `set_onboarding_completed/1`), NOT
# the BEAM-global `XDG_CONFIG_HOME`: the config dir is unique per test, so
# the path-keyed `EvoGit.Config` / `VersionState` caches stay cache-safe, and
# the mounted view + its supervised load tasks inherit the override through
# `$callers`.
# The PROJECT REGISTRY is isolated the same way and for the same reason
# (`EvoDash.Test.IsolatedVCT.isolate!/1`, also in `set_onboarding_completed/1`):
# `EvoGit.VCT` is a run-wide store-backed singleton, so every module here gets
# a private instance designated through `:evogit_vct_server` and inherited by
# the view + its load tasks through `EvoDash.VCTScope`'s spawn-chain walk.

# A minimal GenServer standing in for a real remote connection manager in
# `EvoGit.RemoteConnection.Registry` (same pattern as
# EvoDashWeb.NodeAwareTest.ConnectionManager). `connect/1` on the real manager
# resolves the registered pid via the Registry and calls `:connect`; the fake
# answers with a configurable result so `retry_remote_connection` /
# `select_node` never start real SSH machinery. The process dies (and its
# Registry entry is auto-removed) at test end via `start_supervised!`.
#
# Startup shapes (preserving the original 2-tuple for existing call sites):
#   * `{target_id, status}` — `:connect` answers `{:ok, :connecting}`
#   * `{target_id, status, opts}` — `opts` may set `:connect_result` (the
#     `:connect` reply, default `{:ok, :connecting}`) and an optional
#     `:connect_delay_ms` (sleep before replying). NOTE: the off-process property
#     is proven by the recorded caller pid (see `:callers` below), NOT by any
#     delay — the caller-pid assertion is delay-independent.
#
# Extra calls used by the event-driven async-connect tests:
#   * `{:set_status, status}` — test-driven phase mutation (the broadcast →
#     gate reconciliation path re-reads the LIVE manager, so the stored status
#     must flip before the broadcast is sent)
#   * `:calls` / `:callers` — recorded `:connect` invocation count / caller
#     pids (a caller that is neither the LiveView process nor the test process
#     proves the connect ran on `EvoDash.TaskSupervisor`).
defmodule EvoDashWeb.ProjectsLiveTest.ConnectionManager do
  use GenServer

  def start_link(args) do
    GenServer.start_link(__MODULE__, args)
  end

  @impl true
  def init({target_id, status}) do
    init({target_id, status, []})
  end

  def init({target_id, status, opts}) do
    Registry.register(EvoGit.RemoteConnection.Registry, target_id, :status)

    {:ok,
     %{
       status: status,
       connect_result: Keyword.get(opts, :connect_result, {:ok, :connecting}),
       connect_delay_ms: Keyword.get(opts, :connect_delay_ms),
       connect_callers: []
     }}
  end

  @impl true
  def handle_call(:status, _from, state), do: {:reply, state.status, state}

  @impl true
  def handle_call(:connect, from, state) do
    # The delay sleeps INSIDE the fake (a GenServer handle_call) so any caller
    # that blocks on the connect synchronously would stall; recording the
    # caller pid lets the test prove the connect ran on a separate process.
    if delay = state.connect_delay_ms, do: Process.sleep(delay)

    {:reply, state.connect_result,
     %{state | connect_callers: [elem(from, 0) | state.connect_callers]}}
  end

  @impl true
  def handle_call({:set_status, status}, _from, state),
    do: {:reply, :ok, %{state | status: status}}

  @impl true
  def handle_call(:calls, _from, state), do: {:reply, length(state.connect_callers), state}

  @impl true
  def handle_call(:callers, _from, state), do: {:reply, state.connect_callers, state}
end

defmodule EvoDashWeb.ProjectsLiveTest.Helpers do
  @moduledoc false
  # Fixtures + helpers shared by the async and the sync ProjectsLive modules below.
  # Public instead of private because the suite is split across modules; bodies are
  # unchanged apart from `defp` -> `def`. `use EvoDashWeb, :verified_routes` is
  # needed for the `~p` sigil in any helper body, and the `Phoenix.ConnTest` /
  # `Phoenix.LiveViewTest` imports cover `live/2`, `render/1` and `render_click/3
  # (the helper bodies call them).

  use EvoDashWeb, :verified_routes
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import ExUnit.Assertions
  import ExUnit.Callbacks

  alias EvoGit.TaskInfo

  # Load-tolerant budgets for waits on ASYNC page work (the mount load batch,
  # remote activation/resume reads, GitHub runners). That work runs in
  # supervised tasks on a shared host whose scheduling swings 10-30x
  # (test/CONTEXT.md), so the previous 2-5 s budgets intermittently expired.
  # The waits stay bounded and still fail loudly — only the deadlines moved.
  @async_wait_budget_ms 30_000
  # `:sys.get_state/2` timeout for `assigns/1`: the LiveView can be starved for
  # seconds on a loaded host, where the 5 s default exits the test.
  @assigns_timeout_ms 30_000

  # The same load-tolerant budget for `assert_receive` handshakes in the test
  # modules below (module attributes are not importable across modules).
  def async_wait_budget, do: @async_wait_budget_ms

  # Builds the module-wide git fixture template ONCE per suite module (called
  # from each module's `setup_all`) and copies it per test. Every git fixture
  # needs a real repository with one (empty) commit, and `git init` +
  # `git commit` cost ~13ms of subprocess time per fixture (~28 fixtures per
  # run). Build that repository ONCE and copy it per test instead
  # (`File.cp_r!` is ~3.5ms).
  #
  # Each copy stays a REAL, INDEPENDENT repository: it is a plain recursive
  # BYTE copy — never `cp -l`/hard links and never `git clone --shared` into
  # the template's object store — so a test may freely commit into or mutate
  # its copy. The template is quiescent when copied (no index.lock, no in-flight
  # process) and its `.git/hooks` sample scripts are dropped: they are inert
  # samples and the biggest part of the copy cost.
  def install_git_template(_context) do
    {template, sha} = build_git_template!()
    key = {__MODULE__, :git_template}
    :persistent_term.put(key, {template, sha})

    on_exit(fn ->
      # Guarded erase: both suite modules build a template, so never erase a key
      # that has already been replaced by the other module's value.
      if :persistent_term.get(key, nil) == {template, sha} do
        :persistent_term.erase(key)
      end
    end)

    :ok
  end

  # The module-OWNED variant of `install_git_template/1`: the template rides the
  # test context (`context.git_template`) instead of the BEAM-global
  # `:persistent_term` slot.
  #
  # The shared slot belongs to whichever module installed it LAST and is erased
  # by THAT module's `on_exit`, so a THIRD module running concurrently with the
  # two shared-key modules loses the template mid-run (observed as
  # `ArgumentError ... no persistent term stored with this key` raised from
  # `git_template!/0` in whichever of the two shared-key modules was still
  # running). An owned template is built once per module, is unreachable from
  # any other module and is removed by this module's own `on_exit` only.
  def install_owned_git_template(_context) do
    {:ok, git_template: build_git_template!()}
  end

  # Builds ONE real git fixture template (a repository carrying one empty
  # commit) in a fresh temp dir, registers its removal on exit and returns
  # `{template_path, head_sha}`. The CALLER owns the reference: the shared
  # `install_git_template/1` stores it in `:persistent_term`, the owned variant
  # keeps it in the test context.
  def build_git_template! do
    template = Path.join(System.tmp_dir!(), "evogit_git_template_#{System.unique_integer()}")
    File.mkdir_p!(template)
    {_, 0} = System.cmd("git", ["init", template], stderr_to_stdout: true)

    {_, 0} =
      System.cmd(
        "git",
        [
          "-c",
          "user.email=t@example.com",
          "-c",
          "user.name=t",
          "commit",
          "--allow-empty",
          "-m",
          "init"
        ],
        cd: template,
        stderr_to_stdout: true
      )

    File.rm_rf!(Path.join(template, ".git/hooks"))
    {sha, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: template)

    on_exit(fn ->
      # Teardown-only rescue: a cleanup failure must never mask a test failure.
      try do
        File.rm_rf!(template)
      rescue
        _ -> :ok
      end
    end)

    {template, String.trim(sha)}
  end

  def git_template!, do: :persistent_term.get({__MODULE__, :git_template})

  def setup_temp_dir(%{} = context) do
    tmp_dir =
      Path.join(System.tmp_dir!(), "evogit_test_" <> to_string(System.unique_integer()))

    File.mkdir_p!(tmp_dir)

    on_exit(fn ->
      # Cleanup in on_exit: rescue so teardown failures don't mask real test failures.
      try do
        EvoGit.VCT.forget(tmp_dir)
      rescue
        _ -> :ok
      end

      EvoDash.Test.FsCleanup.rm_rf!(tmp_dir)
    end)

    {:ok, Map.put(context, :tmp_dir, tmp_dir)}
  end

  # The ProjectsLive mount redirects first-time users to /welcome via
  # server-based detection (EvoGit.Config.VersionState.onboarding_needed?/0,
  # which is true when no version-state file exists). To keep the dashboard
  # tests deterministic regardless of host state, isolate the config dir to a
  # per-test temp directory through the `:config_dir_fun` seam
  # (`EvoDash.Test.ConfigDir.isolate!/1` -> `EvoGit.Platform.config_dir/0`,
  # inherited by the mounted view and its supervised load tasks through
  # `$callers`) and mark onboarding complete by writing a version-state file
  # there. The layout is `<dir>/genesis/...` (what `EvoGit.Platform.config_dir/0`
  # expects); the mechanism is per-process, never a BEAM-global env var.
  def set_onboarding_completed(%{conn: conn} = _context) do
    EvoDash.Test.ConfigDir.isolate!("evogit_dashboard_test_config")

    # The project registry is a run-wide, store-backed SINGLETON (`EvoGit.VCT`):
    # without this, every mount ANY concurrently running test makes is visible
    # to this test's page (which then auto-activates a stranger's project) and
    # this test's `clear_projects/0` destroys other tests' fixtures. This boots
    # a private instance and designates it through `:evogit_vct_server`, which
    # `EvoDash.VCTScope` resolves for the mounted view and its load tasks.
    EvoDash.Test.IsolatedVCT.isolate!()

    # Create the version-state file so onboarding_needed?/0 returns false.
    EvoGit.Config.VersionState.complete_onboarding()

    # `isolate!/1` registers the directory's ONLY cleanup (drain-backed, then
    # deadline-bounded removal); registering a second raw `File.rm_rf!/1` here
    # would run FIRST (LIFO) with no drain and race a supervised page-load
    # writer — the `File.Error ... file already exists` teardown flake.
    {:ok, conn: Plug.Test.init_test_session(conn, %{})}
  end

  # ActiveTasks is a process-less public ETS table shared by the whole run and
  # NOT terminated by the per-test isolation above — clear it so one test's
  # sidebar snapshot never leaks into the next. Scoped to the LOCAL
  # `{nil, node()}` context because this callback also runs in the `async: true`
  # module, where a whole-table `reset/0` would delete a concurrent module's
  # per-test snapshot between its put and its get; the sync module's hub
  # assertions are local-context only, so one clear serves both.
  def reset_active_tasks_hub(_context) do
    EvoDash.ActiveTasks.invalidate(nil, node())
    :ok
  end

  # Forgets every link of THIS test's own, already-isolated VCT instance
  # (`EvoDash.Test.IsolatedVCT`), so the palette is provably empty for tests
  # that assert on list CONTENT — several call it right after linking, or
  # after `seed_project/2` seeded a fixture they want gone.
  #
  # It cannot destroy a concurrent test's fixtures: the table it sweeps belongs
  # to this test alone. (It USED to be a run-wide wipe, which is exactly the
  # class of interference the instance isolation removes.)
  def clear_projects do
    for project <- EvoGit.VCT.projects() do
      _ = EvoGit.VCT.forget(project.point)
    end

    :ok
  end

  # Opens `path` as the active project in ONE event turn.
  #
  # This is the SAME handler the palette's open-path form submits to
  # (`open_project_palette` → `palette_mode "open_path"` → form submit is only
  # a way of REACHING `handle_event("open_project", %{"path" => ...})`), and
  # its render already carries the post-`push_patch` (activated) DOM, so the
  # tests that merely need an active project — so the task form renders —
  # save the two palette-opening round-trips. Tests that assert palette UI
  # (the "opening a project" / "project palette" describes) keep driving the
  # clicks themselves.
  #
  # Selecting a project now lands on the PROJECT OVERVIEW, not in the composer,
  # so this helper steps into the composer the way a user does
  # (`enter_composer/1`): the composer these callers were written for is exactly
  # what they then exercise.
  #
  # It returns a SETTLED frame: see the comment in the body for why both turns'
  # async batch is awaited before the render it hands back.
  def open_project!(view, path) do
    point = open_workspace_point!(view, path)
    render_click(view, "open_workspace", %{"point" => point})
    _ = enter_composer(view)
    # SETTLE THE PAGE'S OWN ASYNC WORK BEFORE RETURNING. Both turns above run
    # the page's ONE async batch (`AsyncLoad.maybe_spawn/2` on the activation's
    # `handle_params` and again on `compose_task`'s patch), so the frame
    # `enter_composer/1` returns can still carry the mount defaults
    # (`custom_agents: []`, `projects: []`, `model_selection_ready?: false`).
    # Callers assert on exactly that batch-seeded state — on the assigns AND on
    # the returned HTML (`assert html =~ "Bug Hunter"`) — so wait for the batch
    # (the file's monitor-based, deadline-bounded `await_async_loads/1`) and
    # hand back a FRESH render of the settled frame. A caller that must observe
    # the transient LOADING state (`#model-selection-loading`) cannot use this
    # helper; it drives the patch itself.
    await_async_loads(view)
    render(view)
  end

  # Steps from the PROJECT OVERVIEW into the task composer through its "New
  # task" entry point (`compose_task` → `push_patch` with `wb_task=1`), exactly
  # as a user leaves the overview. Returns the resulting rendered HTML so
  # callers can assert on composer markup the way they did when the composer
  # was the landing surface.
  #
  # A page that is NOT on the overview (already composing, the idle workbench,
  # a remote gate, or a remote activation whose async result has not landed
  # yet) is left untouched — the click is only issued where the overview
  # actually owns the surface.
  def enter_composer(view) do
    if has_element?(view, "#workbench-project-overview") do
      render_click(view, "compose_task", %{})
    else
      render(view)
    end
  end

  # Links a project in THIS test's own VCT instance (returns the
  # `%EvoGit.VCT.Link{}` so callers can assert its `point` instead of
  # hardcoding `vct:///projects/<name>`) and registers on_exit cleanup so the
  # row does not even outlive the test's own table. `EvoGit.VCT.link/2` is
  # called from the TEST process, which carries the instance designation
  # (`EvoDash.Test.IsolatedVCT`), so it lands in the private table.
  # Seeds ONE workspace over `path` in THIS test's private VCT instance and
  # returns its flat workspace ENTRY (`:point`, `:slug`, `:name`, `:members`,
  # …). A workspace IS the project unit (`docs/workspace-model.md`), so a
  # repo-path fixture is seeded exactly the way the product creates it: the
  # repository is linked and becomes the workspace's FIRST (primary) member.
  # `EvoDash.Test.IsolatedVCT` boots a private stack per test and removes it in
  # its own `on_exit`, so the rows themselves need no individual cleanup.
  def seed_project(path, name \\ nil) do
    name = name || Path.basename(path)
    assert {:ok, link} = EvoGit.VCT.link(path, name: Path.basename(path))
    members = [%{"path" => path, "point" => link.point}]

    assert {:ok, %EvoGit.VCT.Link{}} =
             EvoDash.NodeContext.create_workspace(node(), name, nil, members, [])

    assert {:ok, entry} = EvoDash.NodeContext.workspace_for_path(node(), path)
    entry
  end

  # The workspace point that owns `path`, seeding the workspace (as the product
  # does when a repository is opened for the first time) when the registry has
  # none. A workspace mutation broadcasts `{:vct_updated, node()}` on the shared
  # `"vct"` topic, so a mounted page reloads its roster by itself; the caller
  # still waits for that roster (`open_workspace_point!/2`) before clicking a
  # row, because the palette accepts only an ALREADY LOADED point.
  def workspace_point_for(path) do
    case EvoDash.NodeContext.workspace_for_path(node(), path) do
      {:ok, entry} -> entry.point
      _ -> seed_project(path).point
    end
  end

  # `workspace_point_for/1` PLUS a wait for the mounted page's roster to carry
  # the point (the seed's `{:vct_updated, node()}` broadcast drives a reload).
  def open_workspace_point!(view, path) do
    point = workspace_point_for(path)
    wait_for_projects(view, [point])
    point
  end

  # Drives ONE palette request through the REAL entry point and the page's own
  # answer continuation, both on the MOUNTED page's socket.
  #
  # `fun` is `&ProjectFlow.open_project(&1, %{"path" => value})` or
  # `&ProjectFlow.select_project(&1, %{"path" => value})`. The resolution is the
  # real thing: `request_open/3` starts the supervised
  # `WorkspaceEdit.resolve_open/2` child, whose
  # `{{:workspace_opened, seq, node, value}, result}` answer is delivered to the
  # CALLER (this test process).
  #
  # Returns `{request_socket, answer, applied_socket}`: the in-flight request
  # assigns the palette produced, the resolver's SEMANTIC answer
  # (`{:ok, entry | nil} | {:error, reason}`), and the socket the page's
  # continuation produced from the transport envelope (its flash assign is the
  # refusal line).
  def resolve_via_palette(view, fun) do
    socket = :sys.get_state(view.pid, @assigns_timeout_ms).socket
    requested = fun.(socket)
    value = requested.assigns.workspace_open_requested
    seq = requested.assigns.workspace_open_seq
    me = node()

    assert is_binary(value), "the palette recorded no in-flight request"
    assert requested.assigns.remote_project_loading == value
    assert requested.assigns.project_palette_open == false

    envelope =
      receive do
        {{:workspace_opened, ^seq, ^me, ^value}, result} -> result
      after
        @async_wait_budget_ms -> flunk("the resolver never answered #{inspect(value)}")
      end

    # `EvoDash.SafeCall.start/4` delivers `{tag, run(fun)}`, i.e.
    # `{:ok, resolver_answer}` on a clean answer (a transport failure stays a
    # bare `{:error, reason}`), and `Info.handle/2` unwraps exactly ONE layer of
    # that envelope. `answer` below is the resolver's own semantic result.
    {:noreply, applied} =
      EvoDashWeb.ProjectsLive.Info.handle(
        {{:workspace_opened, seq, me, value}, envelope},
        requested
      )

    answer =
      case envelope do
        {:ok, answer} -> answer
        {:error, _reason} = transport_error -> transport_error
      end

    {requested, answer, applied}
  end

  # A hand-built `%Phoenix.LiveView.Socket{}` in the state `handle_params/3`
  # leaves behind, for driving `ProjectFlow`/`Info` at the page boundary.
  # `overrides` carries the node context of the case under test
  # (`current_node`, `current_node_id`, `remote?`).
  #
  # `transport_pid` is the test process, so `connected?/1` answers true exactly
  # as it does on a mounted page: `ProjectFlow.request_open/3` refuses to start
  # a resolution on a DISCONNECTED socket, and the explicit gate cases below
  # drive that refusal through the node context instead of through a dead
  # transport.
  #
  # The assigns are seeded DIRECTLY on the struct (never through
  # `Phoenix.Component.assign/3`): `:flash` is a reserved LiveView assign, so
  # folding the base map through `assign/3` raises
  # `ArgumentError: :flash is a reserved assign by LiveView`. A socket struct
  # with a plain `assigns` map plus `__changed__: %{}` is exactly what a mounted
  # LiveView hands to the page callbacks, and every later `assign/3` the
  # production code performs works on it normally.
  def project_socket(overrides \\ %{}) do
    base = %{
      current_node_id: nil,
      current_node: node(),
      remote_status: %{phase: :connected},
      remote?: false,
      workbench_reconnect_params: %{},
      task_resume_from: "",
      current_path: ~p"/projects",
      active_project: nil,
      active_project_path: nil,
      workspace_open_seq: 0,
      projects_load_seq: 0,
      projects_seq: 0,
      workspaces_seq: 0,
      flash: %{},
      task_mode: "evolve_simple",
      task_mode_info: nil,
      compose_task?: false,
      show_project_settings: false
    }

    %Phoenix.LiveView.Socket{
      assigns: base |> Map.merge(overrides) |> Map.put(:__changed__, %{}),
      redirected: nil,
      transport_pid: self()
    }
  end

  # Applies the page's `{{:workspace_opened, seq, node, value}, result}`
  # continuation to `requested` (the socket the request turn produced), exactly
  # as the LiveView's `handle_info/2` would. `result` is the TRANSPORT payload
  # `EvoDash.SafeCall.start/4` delivers — `{:ok, resolver_answer}` on a clean
  # answer, a bare `{:error, reason}` on a transport failure — which the page
  # unwraps one layer before deciding between activation and the refusal flash.
  def apply_workspace_opened(requested, result) do
    {:noreply, applied} =
      EvoDashWeb.ProjectsLive.Info.handle(
        {{:workspace_opened, requested.assigns.workspace_open_seq, requested.assigns.current_node,
          requested.assigns.workspace_open_requested}, result},
        requested
      )

    applied
  end

  # Extracts the inner HTML of the edit-mode path-suggestion datalist so
  # option ordering/uniqueness can be asserted precisely.
  def path_suggestions_datalist(html) do
    case Regex.run(~r{<datalist id="path-suggestions">(.*?)</datalist>}s, html) do
      [_, inner] -> inner
      _ -> ""
    end
  end

  # Extracts ONE palette ROW's markup from the rendered palette.
  #
  # The whole-page HTML contains every linked project (this file's suite runs
  # concurrently with others that seed their own links), so a page-wide
  # `string_index/2` comparison cannot say anything about the ORDER of a single
  # row's identity lines. Each row is wrapped in `<div class="relative group">`,
  # so splitting on that wrapper yields one chunk per row; the chunk carrying
  # `phx-value-path="<path>"` is that project's row (rows are rendered
  # newest-opened first, so the chunk ends at the next row's wrapper).
  def palette_row(html, path_or_point) do
    point =
      if String.starts_with?(path_or_point, "vct://"),
        do: path_or_point,
        else: workspace_point_for(path_or_point)

    case Enum.find(
           String.split(html, ~s(<div class="relative group">)),
           &String.contains?(&1, ~s(phx-value-point="#{point}"))
         ) do
      nil -> flunk("no palette row found for #{inspect(path_or_point)}")
      row -> row
    end
  end

  # Returns the byte index of the first occurrence of `pattern` in `string`,
  # or nil if it is not present.
  def string_index(string, pattern) do
    case :binary.match(string, pattern) do
      {idx, _len} -> idx
      :nomatch -> nil
    end
  end

  # Inserts a task directly into the shared SQLite store (bypassing the async
  # task spawn that `start_task/2` triggers) and registers on_exit cleanup so
  # the fixture never leaks into other tests in this file (the shared store
  # persists across tests). Returns the inserted %TaskInfo{}.
  def insert_task_fixture!(overrides) do
    id = "fixture_#{System.unique_integer([:positive])}"

    task =
      %TaskInfo{
        id: id,
        type: :genesis,
        status: :completed,
        opts: Keyword.merge([path: "/tmp/test"], Keyword.get(overrides, :opts, [])),
        ref: nil,
        started_at: DateTime.utc_now(),
        finished_at: DateTime.utc_now(),
        logs: [],
        result: nil
      }
      |> Map.merge(Enum.into(overrides, %{}))

    EvoGit.Store.put_task(EvoGit.Store, task)

    on_exit(fn ->
      # Cleanup in on_exit: rescue so teardown failures don't mask real test failures.
      try do
        EvoGit.Store.delete_task(EvoGit.Store, id)
      rescue
        _ -> :ok
      end
    end)

    task
  end

  # Extracts the task id from the "task started with ID: <id>" flash of a
  # task_submit render, registers on_exit cancel+delete cleanup (the shared
  # SQLite store persists across tests in this file), waits (bounded) for the
  # task to reach a terminal status, and returns the id so the test can
  # inspect the persisted task's opts. Mirrors the inline pattern used by the
  # existing launch tests.
  #
  # The wait is the load-bearing part: the wrapper's short life runs git ports
  # under tmp_dir, and if the setup on_exit File.rm_rf!(tmp_dir) fired while a
  # port was still spawning there, ERTS prints an uncatchable
  # "spawn: Could not cd to <tmp_dir>" line on stderr — test-output noise. The
  # wait returns almost immediately: on a SEEDED git repo (make_git_repo!/1)
  # the doomed wrapper runs one instant `git rev-parse` port and then dies at
  # node-path validation. Callers that call wait_for_task_terminal/2
  # themselves just wait a second time (a no-op once terminal).
  #
  # No in-body cancel_task/1: the wrapper is already terminal by the time the
  # wait returns, and cancelling a live wrapper would drag the scheduler's
  # graceful-cancel machinery (marker writes, broadcasts, grace turns) into
  # the test for zero assertion value. The on_exit cancel is a rescued safety
  # net only (on a terminal row it is a no-op {:error, :not_running}).
  def cleanup_launched_task(html) do
    [id] = Regex.run(~r/task started with ID: ([a-f0-9]{16})/, html, capture: :all_but_first)

    on_exit(fn ->
      # Cleanup in on_exit: rescue so teardown failures don't mask real test failures.
      try do
        EvoGit.TaskRegistry.cancel_task(id)
      rescue
        _ -> :ok
      end

      try do
        EvoGit.TaskRegistry.delete_task(id)
      rescue
        _ -> :ok
      end
    end)

    wait_for_task_terminal(id)

    id
  end

  # Waits (bounded) for a launched task to reach a terminal status so its
  # wrapper process has finished spawning git ports under the project's
  # directory — otherwise the setup's on_exit File.rm_rf!(tmp_dir) can race a
  # still-spawning port and ERTS prints an uncatchable "spawn: Could not cd to
  # <tmp_dir>" line on stderr. Best-effort: on timeout the test proceeds (the
  # on_exit cleanups are rescued).
  #
  # DEADLINE based, not attempt based, exactly like `wait_assigns/3`: the poll
  # cadence is 2ms, so a wrapper that has already gone terminal is seen on the
  # next tick instead of eating a fixed sleep, while the 10s budget — the part
  # that protects against a wedge — is unchanged.
  def wait_for_task_terminal(id, timeout_ms \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    loop = fn loop ->
      case EvoGit.TaskRegistry.get_task(id) do
        nil ->
          :ok

        %TaskInfo{status: status} when status in [:completed, :failed, :cancelled] ->
          :ok

        _ ->
          if System.monotonic_time(:millisecond) < deadline do
            Process.sleep(2)
            loop.(loop)
          else
            :ok
          end
      end
    end

    loop.(loop)
  end

  # Decoded task opts are a list of mixed atom/string-key tuples (the Store
  # codec atomizes only its whitelist), so string keys must be looked up via
  # Map.new — Access.get/3 and Keyword.has_key?/2 reject non-atom keys on
  # keyword lists.
  def opt(task, key), do: Map.get(Map.new(task.opts || []), key)

  def has_opt?(task, key), do: Map.has_key?(Map.new(task.opts || []), key)

  # The speed ↔ quality opt is threaded as :quality_level with a STRING value
  # ("fast"/"high_quality"). The persisted row round-trips through
  # EvoGit.Store.Codec, which atomizes ONLY its known-opt-key whitelist (see
  # `opt(task, "agent")` above for the same shape): a key outside the whitelist
  # decodes as a STRING key. Read BOTH forms so this assertion holds whether or
  # not the key is (ever) whitelisted — no dependency on the core opt whitelist.
  def quality_level_opt(task) do
    opts = Map.new(task.opts || [])
    Map.get(opts, :quality_level) || Map.get(opts, "quality_level")
  end

  def has_quality_level_opt?(task) do
    opts = Map.new(task.opts || [])
    Map.has_key?(opts, :quality_level) or Map.has_key?(opts, "quality_level")
  end

  # The persist-agent-state opt is always sent explicitly
  # (`:persistent_state`, boolean). `:persistent_state` is not in
  # `EvoGit.Store.Codec`'s known-opt whitelist, so read BOTH the atom and the
  # string key — a `Map.get/3`-OR chain would lose `false`, hence the
  # `Map.fetch/2` + `has_key?` pair.
  def persistent_state_opt(task) do
    opts = Map.new(task.opts || [])

    case Map.fetch(opts, :persistent_state) do
      {:ok, value} -> value
      :error -> Map.get(opts, "persistent_state")
    end
  end

  def has_persistent_state_opt?(task) do
    opts = Map.new(task.opts || [])
    Map.has_key?(opts, :persistent_state) or Map.has_key?(opts, "persistent_state")
  end

  # The active segment of the speed ↔ quality control is the button whose
  # aria-pressed is "true" and whose class carries capsule-stop-active
  # (fused-capsule markup; component-side contract in
  # task_form_provider_selection_test.exs).
  def quality_step_active?(html, level) do
    [btn] = html |> Floki.parse_document!() |> Floki.find("button#quality-level-#{level}")
    class = btn |> Floki.attribute("class") |> List.first() |> to_string()
    aria_pressed = btn |> Floki.attribute("aria-pressed") |> List.first()
    class =~ "capsule-stop-active" and aria_pressed == "true"
  end

  # Saves a unique remote connection target under the test's isolated config
  # dir (set_onboarding_completed activates a per-test `:config_dir_fun`
  # override) and
  # registers cleanup. Returns the target id. Each test uses a unique id so the
  # TOML file never has colliding entries across tests.
  def save_target!(name \\ "Test Target") do
    id = "test-target-#{System.unique_integer([:positive])}"

    {:ok, _target} =
      EvoGit.RemoteConnections.save(%{ssh_target: "user@host", id: id, name: name})

    on_exit(fn ->
      # Cleanup in on_exit: rescue so teardown failures don't mask real test failures.
      try do
        EvoGit.RemoteConnections.delete(id)
      rescue
        _ -> :ok
      end
    end)

    id
  end

  # Creates a REAL git repo fixture at `Path.join(tmp_dir, name)` with an
  # initial commit, returning `{path, head_sha}`. The new foreign-repo
  # validation checks git-ness via `EvoGit.Adapters.Git.rev_parse/1` (runs
  # `git rev-parse HEAD`, which FAILS on an empty repo), so fixture repos MUST
  # contain at least one commit — the module-wide template in `setup_all`
  # carries that `--allow-empty` commit. Registers on_exit cleanup.
  def git_repo_fixture!(tmp_dir, name) do
    path = Path.join(tmp_dir, name)
    {template, head_sha} = git_template!()
    File.cp_r!(template, path)

    on_exit(fn ->
      # Cleanup in on_exit: rescue so teardown failures don't mask real test failures.
      try do
        File.rm_rf!(path)
      rescue
        _ -> :ok
      end
    end)

    {path, head_sha}
  end

  # Seeds `path` as a REAL git repository with an initial (empty) commit —
  # synchronously, in the test process (a byte copy of the module-wide template
  # built in `setup_all`) — before a task is launched against it.
  # This is the quiet-launch contract shared by every launch test in this file.
  #
  # The task-form launch tests submit `node_path: "./nonexistent-dir"`: the
  # spawned wrapper dies AT VALIDATION, by design, BEFORE any agent dispatch —
  # `EvoGit.Runtime.Helpers.validate_node_path/2` runs after ensure_repo and
  # starting-commit resolution but before run_mode spawns any agent — so no
  # LLM call can ever happen. That matters because the scheduler's model
  # profiles come from the boot-time ambient config, NOT the per-test
  # config-dir isolation: a VALID node path would proceed to
  # AgentScheduler.run_agent and reach the real LLM, which is exactly why the
  # invalid path is load-bearing and must stay.
  #
  # The seeded repo keeps the doomed wrapper's brief life pure validation: a
  # pre-existing .git directory short-circuits Runtime.ensure_repo/1 (no
  # `git init`/`add`/`commit` ports under tmp_dir, no repo mutation) and
  # `git rev-parse HEAD` succeeds, so the wrapper spawns a couple of instant
  # ports and then returns the node-path error. Without the seed the wrapper
  # git-inits the project itself — port spawns racing the setup's on_exit
  # rm_rf! printed uncatchable "spawn: Could not cd to <tmp_dir>" lines, and
  # the repo mutation bought no assertion anything.
  # `owned_template` is a `{template_path, head_sha}` pair from
  # `install_owned_git_template/1` — the module-local alternative to the shared
  # `:persistent_term` template (see that callback).
  def make_git_repo!(path, owned_template \\ nil) do
    {template, _head_sha} = owned_template || git_template!()
    File.cp_r!(template, path)

    path
  end

  # Stubs the async GitHub-upstream check (Project.GitHub.maybe_check/1
  # spawns it on every non-genesis_new project activation, and the default
  # runner shells out to `git remote get-url origin` in the project path).
  # Tests whose tmp_dir is non-empty (foreign-repo fixtures, staged .png
  # files) activate as genesis_existing/evolve_simple and would otherwise
  # spawn a REAL git port under tmp_dir that can still be starting when the
  # setup on_exit rm_rf! fires — ERTS prints an uncatchable
  # "spawn: Could not cd to <tmp_dir>" line. These tests assert nothing
  # GitHub-related, so the stub is pure noise elimination.
  #
  # Called per-test/per-helper at the EXPOSED activation sites only (the
  # GitHub-issue-integration describe stubs its own seams via
  # put_github_seams/1 and must not be clobbered; an empty tmp_dir
  # auto-detects genesis_new, which never checks). Conflict-free: the stub goes
  # through `EvoDash.Test.Seam.put/2`, so it is resolved by THIS test's page and
  # load tasks only — a concurrently mounted page owns its own seam resolution
  # and the assertion surface is unchanged either way (an :error status renders
  # no GitHub UI).
  def stub_github_upstream_check! do
    EvoDash.Test.Seam.put(:github_runner, fn _node, _path -> {:error, :no_github_upstream} end)
    :ok
  end

  # The Phoenix.LiveViewTest View struct exposes no assigns accessor in this
  # version, so read the LiveView socket assigns directly from the process
  # state (same pattern as welcome_live_test.exs / settings_live_test.exs).
  def assigns(view), do: :sys.get_state(view.pid, @assigns_timeout_ms).socket.assigns

  # Bounded poll on the LiveView assigns (async remote-project activation runs
  # in a supervised Task and lands a frame later via handle_info). `predicate`
  # receives the assigns map; flunks after the budget (default 3s) so a wedged
  # async flow fails loudly instead of hanging.
  #
  # DEADLINE based, not attempt based: the poll cadence is 2ms (an async
  # message that has already landed is seen within one tick instead of eating a
  # 10ms sleep), while the total budget — the part that protects against a
  # wedge — is unchanged. `assigns/1` is a `:sys.get_state` round-trip, so a
  # successful poll also guarantees the view has processed every message the
  # TEST process queued before it (Erlang signal order per sender pair).
  def wait_assigns(view, predicate, timeout_ms \\ @async_wait_budget_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    poll = fn poll ->
      cond do
        predicate.(assigns(view)) ->
          :ok

        System.monotonic_time(:millisecond) >= deadline ->
          flunk("wait_assigns timed out. Last assigns: #{inspect(assigns(view))}")

        true ->
          Process.sleep(2)
          poll.(poll)
      end
    end

    poll.(poll)
  end

  # Waits until the connected mount's ASYNC load batch has applied the seeded
  # projects. `ProjectsLive.mount/3` seeds `projects: []` and the
  # real list arrives one frame later via the
  # `{:async_project_load, ...}` continuation (see
  # `EvoDashWeb.ProjectsLive.AsyncLoad`), so every test that seeds projects and
  # then asserts palette / datalist / auto-activation state MUST wait for the
  # batch first — otherwise the assertion races the continuation (seed
  # dependent). Bounded through `wait_assigns/2`, so real breakage still fails
  # loudly instead of hanging.
  def wait_for_projects(view, paths) do
    wait_assigns(view, fn assigns ->
      entries = assigns[:projects] || []

      Enum.all?(List.wrap(paths), fn wanted ->
        Enum.any?(entries, fn entry ->
          Map.get(entry, :point) == wanted or Map.get(entry, :path) == wanted or
            Enum.any?(Map.get(entry, :members) || [], fn member ->
              Map.get(member, :path) == wanted or Map.get(member, :point) == wanted
            end)
        end)
      end)
    end)
  end

  # Mounts `/projects` on the workspace point that owns `path` (seeding the
  # workspace first), so a URL-driven test never asks the page to resolve a raw
  # OS path — that transient selection is pinned in-process by
  # `WorkspaceEdit.resolve_open/2` tests instead.
  def mount_project(conn, path, params \\ %{}) do
    point = workspace_point_for(path)
    query = URI.encode_query(Map.put(params, "project", point))
    live(conn, "/projects?" <> query)
  end

  # Waits until the async batch has SEEDED the notified-terminal-id set.
  # Notification scanning is skipped entirely until
  # `notified_task_ids_ready?` is true (diffing against an unseeded empty set
  # would notify for every historical task), so tests that exercise the
  # notification path must wait for readiness instead of racing it.
  def wait_notified_ids_ready(view) do
    wait_assigns(view, fn assigns -> assigns[:notified_task_ids_ready?] == true end)
  end

  # Awaits the ASYNC task launch's ack (see `do_task_submit/4` + the
  # `handle_info({{:task_started, ...}, result})` continuation): the start call
  # runs in a supervised task, so until the ack lands `:task_launching` is true
  # and the flash, the reset form and the pushed `clear_prompt` event do not
  # exist yet. Polls the assigns (deadline based, through `wait_assigns/2`, no
  # fixed sleep) and then re-renders so the returned HTML carries the ack's
  # flash.
  #
  # `min_seq` makes a test that submits MORE THAN ONCE await the newer ack only:
  # pass the `:task_launch_seq` observed BEFORE the submit (the seq is
  # monotonic, so a superseded launch's ack can never satisfy the wait).
  def await_task_launch(view, min_seq \\ 0) do
    wait_assigns(view, fn assigns ->
      Map.get(assigns, :task_launch_seq, 0) > min_seq and
        Map.get(assigns, :task_launching, false) == false
    end)

    render(view)
  end

  # Installs the ProjectsLive async-batch seam, resolved AT SPAWN TIME by
  # `AsyncLoad.maybe_spawn/2`. The whole batch runs inside
  # `EvoDash.SafeCall.run/1`, so a fun that exits/raises sends NO result
  # message at all and the page keeps the defaults `mount/3` seeded.
  def install_projects_async_load_runner(fun) do
    EvoDash.Test.Seam.put(:projects_async_load_runner, fun)
  end

  # `install_projects_async_load_runner/1` PLUS a per-spawn report to the test
  # process (`{:batch_started, task_pid, callers}`), so a test can COUNT the
  # batches a page actually started instead of inferring a spawn from its
  # effects. `batch_fun` is the 0-arity batch body, resolved (and run) inside
  # the supervised task like the real loader.
  #
  # The report carries the child's `$callers` because a page can spawn several
  # batches (Retry, a config broadcast, a node switch): the caller chain is what
  # attributes a spawn to the page under test (`await_view_batch/2`). The seam
  # itself is chain-scoped (`EvoDash.Test.Seam.put/2`), so a concurrently
  # mounted page of another module never runs this fun at all.
  def install_reporting_async_load_runner(batch_fun) when is_function(batch_fun, 0) do
    test_pid = self()

    install_projects_async_load_runner(fn ->
      send(test_pid, {:batch_started, self(), Process.get(:"$callers") || []})
      batch_fun.()
    end)
  end

  # Bounded wait for the next async-batch spawn attributable to `view_pid`
  # (a mounted view's pid, or `self()` for a directly driven socket), returning
  # the batch task's pid. A report from another page sharing the app-env seam is
  # skipped instead of failing the wait.
  def await_view_batch(view_pid, timeout_ms \\ @async_wait_budget_ms) do
    await_view_batch_until(view_pid, System.monotonic_time(:millisecond) + timeout_ms)
  end

  defp await_view_batch_until(view_pid, deadline) do
    receive do
      {:batch_started, task_pid, callers} ->
        if view_pid in callers,
          do: task_pid,
          else: await_view_batch_until(view_pid, deadline)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        flunk("await_view_batch timed out waiting for a batch spawned by #{inspect(view_pid)}")
    end
  end

  # Connects a fake remote target whose BEAM node does not exist, so every
  # `EvoDash.NodeContext` round trip on that target fails fast. The workspace
  # model resolves an open OFF-PROCESS through `WorkspaceEdit.resolve_open/2`,
  # which reads the node's registry/filesystem (`workspace_for_path/2`,
  # `dir?/2`) — a real `:erpc` call no test may reach, so a remote target can
  # only be pinned down to its documented refusals here (never a fake success:
  # the deleted `:remote_project_load_runner` / `:remote_resume_task_runner`
  # seams are gone). Returns `{target_id, remote_node_atom}`.
  def install_remote_target! do
    id = save_target!()
    remote_node = String.to_atom("projects_url_#{id}@127.0.0.1")

    start_supervised!(
      {EvoDashWeb.ProjectsLiveTest.ConnectionManager,
       {id, %{phase: :connected, node: to_string(remote_node), last_error: nil}}}
    )

    {id, remote_node}
  end

  def restore_registry_on_exit do
    on_exit(fn ->
      if Process.whereis(EvoGit.TaskRegistry) do
        try do
          :sys.resume(EvoGit.TaskRegistry)
        catch
          :exit, _ -> :ok
        end
      end
    end)
  end

  # Bounded poll on the fake connection manager's recorded `:connect` caller
  # list: keeps polling until `predicate` returns a truthy value over the
  # callers, then returns it. `predicate` returns nil to keep polling. Flunks
  # after the budget (default 3s) so a connect that never lands fails loudly
  # instead of hanging. Deadline + 2ms cadence for the same reasons as
  # `wait_assigns/3`.
  def wait_for_fake_callers(fake, predicate, timeout_ms \\ @async_wait_budget_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    poll = fn poll ->
      case predicate.(GenServer.call(fake, :callers)) do
        nil ->
          if System.monotonic_time(:millisecond) >= deadline do
            flunk(
              "wait_for_fake_callers timed out. Callers: #{inspect(GenServer.call(fake, :callers))}"
            )
          else
            Process.sleep(2)
            poll.(poll)
          end

        result ->
          result
      end
    end

    poll.(poll)
  end

  # Waits until every `EvoDash.TaskSupervisor` child started by THIS LiveView
  # process has exited, then flushes their result messages into the view.
  # Used for the mount-time load AND for a later `?node=` patch's load.
  #
  # `EvoDashWeb.ProjectsLive.AsyncLoad.maybe_spawn/2` starts ONE supervised
  # task per connected `handle_params` run. Its result
  # (`{:async_project_load, node, prev_node_id, path, results}`) is applied by
  # `handle_result/5`, whose stale-guard compares ONLY the captured node and
  # the active project path. A LOCAL mount spawns with `node = node()` and
  # `path = nil`; after a `?node=` switch to a `:connecting` target
  # `current_node` is STILL the local node and `active_project_path` is back to
  # nil — so a result that lands AFTER the switch passes the guard and
  # re-applies its captured `projects`, clobbering the just-cleared
  # assigns. (The `?node=` patch's own task is the ONLY writer of the cleared
  # `projects` for a `:connecting` target, and `render_patch/2` does not
  # wait for it either.) Draining the tasks before asserting removes that race
  # deterministically.
  #
  # `Task.Supervisor` records the spawning process in the child's `$callers`
  # process-dictionary entry, so matching it against the view pid targets
  # exactly this view's tasks — a leftover task from another test is never
  # waited on (and cannot block the mount). (Copied from
  # review_live_test.exs / settings_live_test.exs, where the same pattern fixed
  # an intermittent full-suite flake.)
  def await_async_loads(view) do
    # Synchronous mailbox drain FIRST: `:sys.get_state` is ordered after every
    # message the TEST process already sent to the view (Erlang signal order per
    # sender pair), so a `send(view.pid, :node_aware_reload_tasks)` sitting in
    # the mailbox is handled — and the supervised tasks it spawns exist — before
    # the monitor snapshot below. Without it the snapshot can race the send and
    # return an empty pid list.
    _ = assigns(view)

    view.pid
    |> mount_async_task_pids()
    |> Enum.map(&Process.monitor/1)
    |> Enum.each(fn ref ->
      # A task that already exited delivers its :DOWN immediately (reason
      # :noproc); the send/2 that carries its result always happens BEFORE the
      # process exits, so the message is queued by the time the monitor fires.
      receive do
        {:DOWN, ^ref, :process, _pid, _reason} -> :ok
      after
        @async_wait_budget_ms -> :ok
      end
    end)

    _ = render(view)
    :ok
  end

  def mount_async_task_pids(view_pid) do
    EvoDash.TaskSupervisor
    |> DynamicSupervisor.which_children()
    |> Enum.flat_map(fn
      {_, pid, _, _} when is_pid(pid) ->
        if view_pid in task_callers(pid), do: [pid], else: []

      _ ->
        []
    end)
  end

  def task_callers(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dict} -> Keyword.get(dict, :"$callers", [])
      _ -> []
    end
  end

  # Deterministically settles a `:node_aware_reload_tasks` turn AND the
  # notification scan it spawns, so the "no browser notification" refutes below
  # can use a ZERO timeout instead of a 100 ms observation window (8 of them
  # cost ~0.8s of pure wall clock and detect nothing new).
  #
  # Chain, each step ordered by signal order rather than by a sleep:
  #   1. `await_async_loads/1` (which starts with a `get_state` drain) processes
  #      the reload message and waits for every task it spawned — the scan
  #      sends `{:task_notifications, ...}` BEFORE it exits, so the message is
  #      queued in the view's mailbox when the monitor fires.
  #   2. `assigns/1` (`:sys.get_state`) is queued after that message, so the
  #      view handles the scan result — pushing any `task_notification` event
  #      into a render diff — before replying.
  #   3. `render(view)` round-trips the client proxy, which relays the diff's
  #      pushed events into THIS process's mailbox before the render reply.
  # A refute with timeout 0 is then conclusive: anything the scan would have
  # pushed is already here. Returns the final rendered HTML so callers do not
  # need an extra `render/1` round-trip.
  def drain_task_reload(view) do
    await_async_loads(view)
    _ = assigns(view)
    render(view)
  end

  # Installs the fake directory picker module (test/support) for the binary
  # attach flow and restores the prior app env on exit — mirrors the inline
  # per-test idiom of the text file_pick tests above.
  def install_fake_picker! do
    original = Application.get_env(:evo_dash, :directory_picker_module)
    Application.put_env(:evo_dash, :directory_picker_module, EvoDash.DirectoryPicker.Fake)

    on_exit(fn ->
      # Restore the prior config so other tests are unaffected.
      if original do
        Application.put_env(:evo_dash, :directory_picker_module, original)
      else
        Application.delete_env(:evo_dash, :directory_picker_module)
      end
    end)

    :ok
  end

  # Opens `tmp_dir` as the active project through the command palette
  # (open-path mode). The task form's launch panel + staged-attachment chip
  # row render ONLY when a project is active (@disabled == false), so the
  # staging tests that launch a task (or exercise the enabled-form flow)
  # open a project first — exactly like the existing task_submit /
  # custom-agent tests.
  #
  # Every caller writes staging files (a .png/.mp3 fixture) into tmp_dir
  # BEFORE activating, so detect_mode/1 resolves genesis_existing and the
  # activation spawns the REAL `git remote get-url origin` GitHub-upstream
  # check under tmp_dir — the spawn: "Could not cd" noise source. Stub the
  # :github_runner seam here (all 5 callers stage files; none stubs its own
  # GitHub seams) so this shared helper stays the single wiring point.
  def open_staging_project(view, tmp_dir) do
    stub_github_upstream_check!()
    clear_projects()

    open_project!(view, tmp_dir)

    assert assigns(view)[:active_project_path] == workspace_point_for(tmp_dir)
    view
  end

  # Runs the native binary attach pick ("file_pick" on the given image/audio
  # picker channel) against `path`, re-setting the fake's file-mode result
  # first (the fake's default "/fake/picked/file.txt" would fail image/audio
  # extension validation).
  def pick_staged(view, picker_id, kind, path) do
    EvoDash.DirectoryPicker.Fake.set_file_result({:ok, path})
    render_hook(view, "file_pick", %{picker_id: picker_id, prompt: "", kind: kind})
    view
  end

  # Awaits the OFF-PROCESS attachment read started by a pick on `picker_id`
  # (see `EvoDashWeb.ProjectsLive.AttachFile`): `file_pick` /
  # `file_pick_manual` only snapshots the base prompt into `:file_pick_bases`
  # and records `:attach_pending` (`picker_id => base`); the file itself is
  # read in a supervised task and applied in `handle_info({{:attachment_loaded,
  # ...}, result})`. Polls the assigns (deadline based, through
  # `wait_assigns/2`) until that pick is no longer pending AND `effect` (the
  # read's expected assign/HTML consequence) holds, then re-renders so a
  # rendered-HTML assertion sees the settled frame.
  def await_attachment(view, picker_id, effect) do
    wait_assigns(view, fn assigns ->
      not Map.has_key?(Map.get(assigns, :attach_pending, %{}), picker_id) and effect.(assigns)
    end)

    render(view)
  end

  def put_github_seams(overrides) do
    defaults = [
      {:github_runner, fn _node, _path -> {:error, :no_github_upstream} end},
      {:github_issues_runner, fn _node, _path, _opts -> {:ok, []} end},
      {:github_issue_markdown_runner,
       fn _node, _path, _number ->
         {:error, :gh_not_available}
       end}
    ]

    seams = Keyword.merge(defaults, overrides)
    EvoDash.Test.Seam.put_all(seams)
    :ok
  end

  def ok_upstream_runner do
    fn _node, _path ->
      {:ok,
       %{
         owner: "acme",
         repo: "widgets",
         gh_available: true,
         url: "https://github.com/acme/widgets"
       }}
    end
  end

  # Opens `path` through the project palette (open-path mode) — the same
  # flow as the "opening a project" tests. Activating a project with a
  # non-genesis_new mode spawns the async GitHub-upstream check.
  #
  # Driven as ONE `open_project` event: that is the exact handler the
  # open-path form submits to, and its render already carries the
  # post-`push_patch` (activated) DOM. The two palette-opening clicks only
  # exist to reach the form, and nothing here asserts on them.
  #
  # The activation lands on the PROJECT OVERVIEW, so the helper also steps into
  # the composer (`enter_composer/1`) and keeps returning the view.
  #
  # The same two turns spawn the page's async batch, so the chrome and the
  # batch-seeded assigns (`projects`, `custom_agents`, the picker bundle) settle
  # only a frame later: wait for them here (`await_async_loads/1`) instead of
  # making every caller remember to.
  def open_project(view, path) do
    point = open_workspace_point!(view, path)
    render_click(view, "open_workspace", %{"point" => point})
    _ = enter_composer(view)
    await_async_loads(view)

    view
  end

  # Makes `tmp_dir` an evolve_simple project (a CONTEXT.md file) so the
  # GitHub-upstream check is spawned — genesis_new projects never check.
  def make_evolve_project(tmp_dir) do
    File.write!(Path.join(tmp_dir, "CONTEXT.md"), "# Test project\n")
  end

  # Polls the LiveView socket assigns until `predicate/1` is truthy. The
  # GitHub runners run in supervised Tasks and report back via self-messages
  # handled by handle_info, so polling the assigns (with a generous budget)
  # is the deterministic way to wait for an async result.
  def wait_until(view, predicate, timeout_ms \\ @async_wait_budget_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    poll = fn poll ->
      cond do
        predicate.(assigns(view)) ->
          :ok

        System.monotonic_time(:millisecond) >= deadline ->
          flunk("Timed out waiting for async GitHub state — assigns: #{inspect(assigns(view))}")

        true ->
          Process.sleep(2)
          poll.(poll)
      end
    end

    poll.(poll)
  end

  # Bounded wait for a RENDERED flash message, returning the last render.
  #
  # Only the ASYNC `task_submit` launch bumps `:task_launch_seq`, so
  # `await_task_launch/2` would time out on a path that never spawns one: the
  # unconfigured-project guard refuses the submit BEFORE the spawn, and the
  # GitHub-issue fix starts its task inside the `{:github_fix_result, ...}`
  # continuation. Those tests await the effect the server actually produces —
  # the flash it pushes — instead of a launch seq it never sets.
  def wait_for_flash(view, kind, text) do
    selector = "#flash-#{kind}"
    wait_assigns(view, fn _assigns -> has_element?(view, selector, text) end)
    render(view)
  end

  # Use the real provider-profile TOML boundary, not a forged picker bundle.
  # Two models with different effort defaults expose accidental fallback to the
  # provider default in either task-submission path.
  def write_provider_profile_config do
    config_path = EvoGit.Config.config_path()
    File.mkdir_p!(Path.dirname(config_path))

    File.write!(config_path, """
    [llm]
    default_provider_profile = "account-a"

    [[llm.providers]]
    id = "account-a"
    name = "Test account"
    provider = "anthropic"
    api_key_env_var = "EVOGIT_PROJECTS_TEST_API_KEY"
    default_model = "claude-sonnet-5"
    concurrency = 3

    [[llm.providers.models]]
    model = "claude-sonnet-5"
    reasoning_efforts = ["low", "high"]
    default_reasoning_effort = "low"

    [[llm.providers.models]]
    model = "claude-opus-5"
    reasoning_efforts = ["low", "high"]
    default_reasoning_effort = "high"
    """)
  end

  def point_registry_at_test_config! do
    # Sync launch tests own the global TaskRegistry: admission and its spawned
    # executor now resolve config there, outside the LiveView's $callers chain.
    registry = Process.whereis(EvoGit.TaskRegistry)
    config_dir = Process.get(:evogit_config_dir)
    assert is_binary(config_dir)
    {:dictionary, dictionary} = Process.info(registry, :dictionary)
    previous = Keyword.get(dictionary, :evogit_config_dir)

    :sys.replace_state(registry, fn state ->
      Process.put(:evogit_config_dir, config_dir)
      state
    end)

    on_exit(fn ->
      # Teardown-only: a failed test may have already stopped the registry.
      try do
        :sys.replace_state(registry, fn state ->
          if is_nil(previous),
            do: Process.delete(:evogit_config_dir),
            else: Process.put(:evogit_config_dir, previous)

          state
        end)
      catch
        :exit, _ -> :ok
      end
    end)
  end

  def assert_task_model_selection(task, spec) do
    # Store.Codec may atomize known option names, but canonical spec fields
    # must remain string-keyed and contain only the exact user selection.
    assert (opt(task, :model_spec) || opt(task, "model_spec")) == spec
    assert (opt(task, :model_id_locked) || opt(task, "model_id_locked")) == true
    refute has_opt?(task, :model_id)
    refute has_opt?(task, "model_id")
    # The task row may expose a runtime-derived model id; only the submitted
    # opts define the dashboard's canonical selection/lock contract.
  end

  def assert_task_auto_selection(task) do
    for key <- [
          :model_spec,
          "model_spec",
          :model_id_locked,
          "model_id_locked",
          :model_id,
          "model_id"
        ] do
      refute has_opt?(task, key)
    end

    assert task.model_id == nil
  end

  # Poll the parsed DOM and return the exact render that satisfied `predicate`.
  # The page keeps NO GitHub assigns: `EvoDashWeb.WorkbenchGitHub`, mounted in
  # the workbench top bar, publishes its status via `#workbench-github-button`
  # and `#github-issues-modal`.
  def wait_for_github_dom(view, predicate, timeout_ms \\ @async_wait_budget_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    poll = fn poll ->
      html = render(view)

      cond do
        predicate.(Floki.parse_fragment!(html)) ->
          html

        System.monotonic_time(:millisecond) >= deadline ->
          flunk(
            "Timed out waiting for the rendered GitHub surface — " <>
              github_dom_diagnostics(view) <> "HTML:\n" <> html
          )

        true ->
          Process.sleep(2)
          poll.(poll)
      end
    end

    poll.(poll)
  end

  # Timeout diagnostics for `wait_for_github_dom/3`, called ONLY after the DOM
  # wait already failed. The owner renders NOTHING until the top bar's
  # `detection_path` resolves, so a bare HTML dump cannot say which half of the
  # chain stalled: an owner with `github_status: nil, detect_key: nil` never
  # STARTED its check (the top bar handed it no path), while a `:checking`
  # owner whose request never lands means the result was dropped.
  defp github_dom_diagnostics(view) do
    {components, _, _} = :sys.get_state(view.pid, @assigns_timeout_ms).components

    owner =
      Enum.find_value(components, fn {_cid, {module, _id, assigns, _p, _pr}} ->
        module == EvoDashWeb.WorkbenchGitHub &&
          Map.take(assigns, [:github_status, :detect_key, :detection_path, :identity])
      end)

    topbar =
      Enum.find_value(components, fn {_cid, {module, _id, assigns, _p, _pr}} ->
        module == EvoDashWeb.WorkbenchTopBar &&
          Map.take(assigns, [:result, :seq, :selection, :identity, :pending])
      end)

    "github owner=#{inspect(owner)} topbar=#{inspect(topbar)}\n"
  catch
    # Diagnostics must never mask the real assertion: a dead/unresponsive page
    # degrades to a note instead of raising over the timeout.
    :exit, reason -> "github component state unavailable: #{inspect(reason)}\n"
  end

  # Waits for the owner's GitHub entry point and returns the fresh render: the
  # button exists only once upstream detection resolved to a usable repository.
  def await_github_button(view) do
    wait_for_github_dom(view, &(Floki.find(&1, "#workbench-github-button") != []))
  end

  # Waits for the owner's upstream check to SETTLE (terminal `:ok` or `:error`)
  # and returns a fresh render. A failed / unresolvable check renders NOTHING, so
  # "the check finished" has no DOM to poll: the settle signal is the owner
  # component's own status slot. This only WAITS — every assertion stays on the
  # rendered DOM (the button's absence, no modal, no flash).
  def await_github_check(view, timeout_ms \\ @async_wait_budget_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    poll = fn poll ->
      settled? = match?(%{state: state} when state in [:ok, :error], github_owner_status(view))

      cond do
        settled? ->
          render(view)

        System.monotonic_time(:millisecond) >= deadline ->
          flunk("Timed out waiting for the GitHub owner to settle — HTML:\n#{render(view)}")

        true ->
          Process.sleep(2)
          poll.(poll)
      end
    end

    poll.(poll)
  end

  # Waits for the issues MODAL's fetched list (the loading spinner is gone: the
  # list or its empty/error state is rendered) and returns the fresh render.
  def await_github_issues(view) do
    wait_for_github_dom(view, fn dom ->
      Floki.find(dom, "#github-issues-modal") != [] and
        Floki.find(dom, "#github-issues-modal .loading.loading-spinner") == []
    end)
  end

  # The owner component's status map (`nil` before its check resolves). Read from
  # LiveView's component state because the page carries no `:github_status`
  # assign: the owner publishes its state as DOM and only that DOM is asserted on.
  defp github_owner_status(view) do
    {components, _, _} = :sys.get_state(view.pid, @assigns_timeout_ms).components

    Enum.find_value(components, fn {_cid, {module, _id, component_assigns, _private, _prints}} ->
      if module == EvoDashWeb.WorkbenchGitHub,
        do: Map.get(component_assigns, :github_status)
    end)
  end

  # The upstream answer `EvoDash.NodeContext.github_upstream/2` returns for a
  # repository with a resolvable GitHub remote (the `:github_runner` seam's
  # success shape).
  def github_upstream_result(overrides \\ %{}) do
    Map.merge(
      %{
        owner: "acme",
        repo: "widgets",
        gh_available: true,
        url: "https://github.com/acme/widgets"
      },
      overrides
    )
  end
end

defmodule EvoDashWeb.ProjectsLiveTest do
  # `async: true` — nothing in this module mutates a process-wide global that a
  # concurrently running `async: true` module also touches. The tests that DO
  # (the frozen `EvoGit.TaskRegistry` probes, the real task launches whose
  # `{:task_updated, ...}` broadcast arms every mounted page's NodeAware
  # debounce, the run-wide-store `clear_task_history` sweep, the `/help` mount
  # that writes the process-wide `EvoDash.ChatHistory`, and the `:directory_picker`
  # config shared with `directory_picker_test`) live in
  # `EvoDashWeb.ProjectsLiveSyncTest` below. Every RUNNER seam of this family
  # (`:projects_async_load_runner`, `:projects_overview_runner`,
  # `:remote_project_load_runner`, `:remote_resume_task_runner`,
  # `:remote_path_expand_runner`, `:github_*_runner`) is installed through
  # `EvoDash.Test.Seam.put/2` and resolved by `EvoDash.Seam.get/2` on the CALLER's
  # spawn chain, so a fixture reaches this test's own page and load tasks only and
  # is never a shared BEAM-global. The per-test `ActiveTasks` clear is
  # node-scoped (`invalidate(nil, node())`), so it can only touch the LOCAL
  # `{nil, node()}` context — the same async-safe contract `EvoDashWeb.ConnCase`
  # uses.
  use EvoDashWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import EvoDashWeb.ProjectsLiveTest.Helpers

  alias EvoGit.TaskInfo

  setup [:setup_temp_dir, :set_onboarding_completed, :reset_active_tasks_hub]
  setup_all [:install_git_template]

  describe "dashboard without active project" do
    setup do
      # Clear all projects so auto-load doesn't activate a stale project
      for project <- EvoGit.VCT.projects() do
        EvoGit.VCT.forget(project.point)
      end

      :ok
    end

    test "the empty workbench only shows its no-project message", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/projects")

      # Pass the suite's async deadline explicitly: `render_async/2`'s 100 ms default is a fixed-load assumption, while this page's async work is scheduled by the shared BEAM.
      render_async(view, async_wait_budget())

      assert has_element?(view, "#workbench-idle [data-workbench-idle-projects]", "No projects")
      assert has_element?(view, "#workbench-new-project[data-workbench-attention=true]")
      refute has_element?(view, "#project-omnibox")
      refute has_element?(view, "#task-form")
      refute html =~ "New to Genesis? Start with an example"
    end
  end

  describe "root route (GET /)" do
    setup do
      # Clear all projects so auto-load doesn't activate a stale project
      for project <- EvoGit.VCT.projects() do
        EvoGit.VCT.forget(project.point)
      end

      :ok
    end

    test "a fresh project sidebar has no project rows or server groups", %{conn: conn} do
      for path <- ["/", "/projects"] do
        {:ok, view, html} = live(conn, path)

        assert html =~ "No projects"
        refute html =~ "task-launch-button"
        refute html =~ "chat-form"
        refute html =~ "project-omnibox"

        render_async(view, async_wait_budget())
        assert has_element?(view, "#workbench-new-project[data-workbench-attention=true]")
        refute has_element?(view, "#workbench-projects [data-workbench-project-row]")
        refute has_element?(view, "#workbench-project-search")
        refute has_element?(view, ".workbench-location")
        assert has_element?(view, "#workbench-create [data-workbench-project-window=create]")
      end
    end

    test "a project row carries its location and the create actions sit in the recents header", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      entry = seed_project(tmp_dir, "Workbench project")
      {:ok, view, _html} = mount_project(conn, tmp_dir, %{wb_home: "1"})
      render_async(view, async_wait_budget())
      # The recent-project sidebar can render before Projects confirms the scope.
      wait_for_projects(view, [entry.point])

      # The recents list ships WORKSPACE rows: ONE row per workspace (never per
      # repository), identified by the workspace POINT rather than an OS
      # checkout path — a workspace executes through its member repositories
      # and owns no path of its own, so its repository location is never the row
      # identity and the row comes from the registry, labelled with the
      # workspace's stored display name, exactly what `seed_project/2` seeded it
      # with.
      assert has_element?(
               view,
               "#workbench-projects [data-workbench-project='#{entry.point}'][data-workbench-project-point='#{entry.point}'][data-workbench-project-name='#{entry.name}']"
             )

      assert has_element?(view, "#workbench-projects .workbench-project-server", "Local")
      refute has_element?(view, "#workbench-projects [data-workbench-new-task]")
      refute has_element?(view, "#workbench-projects [data-workbench-new-conversation]")

      # The create actions now live in the workbench-projects component — the
      # recents header's action row — not in the tab rail's plus menu: the same
      # project-window Create/Open entries, and NOTHING that would start a task
      # on a path (`data-workbench-new-task` / `-new-conversation` are keyed by
      # the shell's project scope).
      actions = "#workbench-projects .workbench-project-actions"

      assert has_element?(
               view,
               "#{actions} #workbench-new-project[data-workbench-project-window='create'][title='Create New Project']"
             )

      assert has_element?(
               view,
               "#{actions} #workbench-open-directory[data-workbench-project-window='open'][title='Open Existing Project']"
             )

      refute has_element?(view, "#{actions} [data-workbench-new-task]")
      refute has_element?(view, "#{actions} [data-workbench-new-conversation]")
      # The rail's plus menu is keyed by the SAME workspace point now, so it
      # offers the task entry points INSTEAD of a second copy of the project
      # window's Create/Open actions.
      assert has_element?(view, "#workbench-create [data-workbench-new-task]", "New task")
      refute has_element?(view, "#workbench-create [data-workbench-project-window]")

      # TWO identities, never mixed: the shell's `data-workbench-project` scope
      # is the workspace POINT (the workbench is keyed by it end to end), while
      # the Source Control pane needs a REAL OS checkout and keeps NO project
      # scope for this selection — a workspace owns no checkout, so
      # `workbench_git_project` is nil and the pane itself is absent. Those
      # panel contracts stay pinned by the workbench suites, which mount them
      # against a real repository.
      assert has_element?(view, "#app-layout[data-workbench-project='#{entry.point}']")
      assert has_element?(view, "#dashboard-root[data-project='#{entry.point}']")
      assert has_element?(view, "#workbench-history-toggle")
      refute has_element?(view, "#workbench-git-toggle")
      refute has_element?(view, "#workbench-git-content[data-workbench-git-scope]")
      refute has_element?(view, "#dashboard-root[data-workbench-compose=true]")

      # The idle sliver groups itself by that scope: the selected WORKSPACE is
      # the shell's project, so the window half is the visible one and the
      # "No projects" half is hidden.
      refute has_element?(view, "#workbench-idle [data-workbench-idle-projects]:not([hidden])")

      assert has_element?(
               view,
               "#workbench-idle [data-workbench-idle-window]:not([hidden])",
               "No window selected"
             )

      refute has_element?(view, "#task-form")
      refute has_element?(view, "#app-layout[data-workbench-default-draft]")
    end
  end

  describe "opening a project" do
    # Keep the VCT-dependent overview check in the module that clears the project roster.
    test "Chat with Assistant links to /assistant with the project path and a draft id",
         %{conn: conn, tmp_dir: tmp_dir} do
      path = make_git_repo!(Path.join(tmp_dir, "overview assistant"))
      %{point: point} = entry = seed_project(path, "Overview Assistant")
      {:ok, view, _html} = mount_project(conn, path)
      wait_for_projects(view, [entry.point])

      overview = "#workbench-project-overview[data-overview-kind=workspace]"
      assert has_element?(view, "#{overview} [data-overview-point]", point)

      link =
        view
        |> element("#{overview} a#overview-chat-assistant", "Chat with Assistant")
        |> render()
        |> Floki.parse_fragment!()

      assert [href] = Floki.attribute(link, "a", "href")
      assert %URI{path: "/assistant", query: query} = URI.parse(href)
      assert %{"wb_project" => wb_project, "wb_draft" => draft} = params = URI.decode_query(query)
      assert wb_project == point
      assert params |> Map.keys() |> Enum.sort() == ["wb_draft", "wb_project"]
      assert draft =~ ~r/\A[0-9a-f]{24}\z/
    end

    test "can open project via palette rows", %{conn: conn, tmp_dir: tmp_dir} do
      # An explicit starting project prevents VCT auto-activation from resetting the palette.
      initial_path = Path.join(tmp_dir, "initial")
      File.mkdir!(initial_path)
      initial = seed_project(initial_path, "Initial")
      target = seed_project(tmp_dir, "Target project")
      {:ok, view, _html} = mount_project(conn, initial_path, %{wb_open: "1"})
      wait_for_projects(view, [initial.point, target.point])

      # A palette row IS the open action: every row carries the workspace
      # `phx-value-point` (never an OS path), so there is no "open by path"
      # step between the palette and the selection any more.
      view
      |> element("#project-palette [data-workbench-project-point='#{target.point}']")
      |> render_click()

      assert_patch(view, ~p"/projects?#{%{project: target.point}}")

      enter_composer(view)

      assert has_element?(view, "#task-form #task-launch-button")
      # A project IS a workspace now: the retired foreign-repository editor is gone.
      refute has_element?(view, "#workbench-task-settings", "Foreign Repositories")
      refute has_element?(view, "#example-task-objective")
    end

    test "detects genesis_new mode for empty directory", %{conn: conn, tmp_dir: tmp_dir} do
      entry = seed_project(tmp_dir, Path.basename(tmp_dir))
      {:ok, view, _html} = mount_project(conn, tmp_dir)
      wait_for_projects(view, [entry.point])

      html = enter_composer(view)

      # Should detect mode and show the genesis mode label
      assert html =~ "genesis" or html =~ "Genesis"
    end

    test "shows project info in selector after opening", %{conn: conn, tmp_dir: tmp_dir} do
      entry = seed_project(tmp_dir, "Selector project")
      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_for_projects(view, [entry.point])

      html = render_click(view, "open_project_palette", %{})

      assert html =~ "Selector project"
      assert html =~ ~s(phx-value-point="#{entry.point}")
    end

    # Settings are in the composer. Target the test's own project explicitly:
    # a bare mount may auto-activate another async test's VCT project and close
    # the palette. The rendered open-path form is exercised separately above.
    test "project settings panel shows config status", %{conn: conn, tmp_dir: tmp_dir} do
      {:ok, view, _html} = mount_project(conn, tmp_dir, %{wb_task: "1"})

      assert has_element?(
               view,
               "details#workbench-task-settings p",
               "No genesis.toml — using global defaults"
             )
    end

    test "a local project open resolves off-process to its workspace point", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      {:ok, view, _html} = live(conn, ~p"/projects")
      await_async_loads(view)

      # A local open is ASYNC now: the event turn only RECORDS the in-flight
      # request (nothing is selected while the resolver runs off-process), and
      # the `WorkspaceEdit.resolve_open/2` child answers with the workspace that
      # owns the raw path.
      {requested, result, applied} =
        resolve_via_palette(
          view,
          &EvoDashWeb.ProjectsLive.ProjectFlow.open_project(&1, %{"path" => tmp_dir})
        )

      assert requested.assigns.remote_project_loading == tmp_dir
      assert requested.assigns.workspace_open_requested == tmp_dir
      assert requested.assigns.workspace_open_seq == 1
      assert requested.assigns.project_palette_open == false
      assert requested.assigns.active_project_path == nil

      point = workspace_point_for(tmp_dir)

      # The resolver's semantic answer is the workspace POINT, never the raw path.
      assert {:ok, %{point: ^point}} = result
      assert String.starts_with?(point, "vct:///workspaces/")

      # The page's continuation selects the POINT (a workspace owns no OS path).
      assert applied.assigns.active_project_path == point

      # ...and the mounted page really reaches that selection.
      wait_for_projects(view, [point])
      render_click(view, "open_workspace", %{"point" => point})
      await_async_loads(view)
      assert assigns(view)[:active_project_path] == point
    end
  end

  describe "opening project via URL params" do
    test "activates project from URL query param", %{conn: conn, tmp_dir: tmp_dir} do
      # `wb_task=1` is the explicit compose request, so this mount targets the
      # task composer (selecting a project alone lands on the overview).
      {:ok, view, html} = mount_project(conn, tmp_dir, %{wb_task: "1"})

      assert html =~ Path.basename(tmp_dir)
      assert has_element?(view, "#task-form #task-launch-button")
      assert has_element?(view, "details#workbench-task-settings > summary", "Project Settings")
    end

    # A LOCAL `?project=<absolute path>` is only a TRANSIENT selection: the
    # page activates it and asks `ProjectFlow.request_open/3` to resolve it to
    # the workspace that owns it. The resolver's answer arrives inside the
    # `EvoDash.SafeCall.start/4` transport envelope (`{:ok, {:ok, entry}}`),
    # which `Info.handle/2` unwraps for the continuation, so exactly one
    # `push_patch` lands on the resolved `vct:///workspaces/<slug>` point with
    # `remote_project_loading` cleared — never the raw path again.
    test "a raw-path ?project= mount resolves ONCE to its workspace point", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      project = Path.join(tmp_dir, "raw-path-url-#{System.unique_integer([:positive])}")
      File.mkdir_p!(project)

      {:ok, view, _html} =
        live(conn, "/projects?" <> URI.encode_query(%{"project" => project}))

      # The raw-path selection is transient: the resolver may already have
      # settled by the time `live/2` returns, so await the settled point instead
      # of asserting the pre-settle assign.
      wait_assigns(view, fn a ->
        is_binary(a[:active_project_path]) and
          String.starts_with?(a[:active_project_path], "vct:///workspaces/")
      end)

      settled = assigns(view)
      point = settled[:active_project_path]

      assert String.starts_with?(point, "vct:///workspaces/")
      assert point != project
      # EXACTLY ONE resolution request: capture the settled sequence, then prove
      # it never advances again, so the settled page is not re-requesting its own
      # URL.
      first_seq = settled[:workspace_open_seq]
      assert is_integer(first_seq) and first_seq == 1
      assert settled[:workspace_open_seq] == first_seq
      assert settled[:remote_project_loading] == nil
      assert settled[:workspace_open_requested] == nil
      # The mount registered the workspace that owns the raw path under the SAME
      # point the page is now showing.
      assert {:ok, %{point: ^point}} = EvoDash.NodeContext.workspace_for_path(node(), project)
      # ...and the URL was patched to the point, never back to the raw path.
      assert_patch(
        view,
        "/projects?" <> URI.encode_query(%{"project" => point}),
        async_wait_budget()
      )

      # Nothing re-requests the raw path after the settle either.
      refute_receive {{:workspace_opened, _, _, ^project}, _}, 0
      assert assigns(view)[:active_project_path] == point
    end
  end

  # The task-form draft identity is `{node, EvoDashWeb.DraftScope.token(...)}`.
  # A project IS a workspace, so a selection's token is its workspace point
  # (`vct:///workspaces/<slug>`): the render attribute `data-task-draft-scope`
  # and the persisted `scope_token` are that point, while `DraftScope.path/1`
  # stays OS-only (nil for a workspace) and `exec_path/1` answers the point.
  # A repository the registry does not know yet still has a raw-OS-path token,
  # keyed byte-identically to the legacy path entry the hook adopts. Both the
  # raw-path fallback and the legacy adoption are pinned on the PURE functions;
  # the raw-path MOUNT settling on its workspace point is covered above.
  describe "task form draft scope" do
    test "renders the VCT point as the draft scope for a linked project", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      project = Path.join(tmp_dir, "draft-scope-point-#{System.unique_integer([:positive])}")
      File.mkdir_p!(project)
      # Seeding a repository links it AND makes it the primary member of its
      # workspace, so the selection's point IS the workspace point.
      point = seed_project(project, Path.basename(project)).point

      assert is_binary(point)
      assert String.starts_with?(point, "vct:///workspaces/")
      # A workspace point carries no OS path of its own; its EXEC path (task
      # admission / session start / link_project) is the point.
      assert EvoDashWeb.DraftScope.path(point) == nil
      assert EvoDashWeb.DraftScope.exec_path(point) == point

      {:ok, view, _html} = mount_project(conn, project)
      # The mount selects the workspace POINT (the `?project=` value).
      wait_assigns(view, &(&1[:active_project_path] == point))
      wait_for_projects(view, [point])

      html = render(view)
      assert html =~ ~s(data-task-draft-scope="#{point}")
      # `data-task-draft-project` is the SAME selection (the mounted `?project=`
      # point) so the DOM and the persisted scope can never disagree.
      assert html =~ ~s(data-task-draft-project="#{point}")
    end

    # The raw-OS-path fallback is pinned on the PURE functions (never a raw-path
    # mount): a repository no loaded workspace covers keeps its absolute path as
    # the token, and that raw token's store key is byte-identical to the legacy
    # path-keyed entry the hook adopts.
    test "falls back to the raw OS path when no workspace covers it", %{tmp_dir: tmp_dir} do
      project = Path.join(tmp_dir, "draft-scope-bare-#{System.unique_integer([:positive])}")

      assert EvoDashWeb.DraftScope.token(project) == project
      assert EvoDashWeb.DraftScope.path(project) == project

      assigns = %{
        workbench_reconnect_params: %{"project" => project},
        active_project: nil,
        active_project_path: project,
        projects: []
      }

      assert EvoDashWeb.ProjectsLive.StatePersistence.draft_scope(assigns) == project

      assert EvoDashWeb.DraftScope.store_key("local", project) ==
               EvoDashWeb.DraftScope.legacy_store_key("local", %{path: project})
    end

    # The render attribute and the persisted payload come from ONE computation,
    # so the browser can never store a draft under a scope the DOM disagrees
    # with. Only a VCT POINT is stamped server-side (a raw-path scope is the
    # payload's own `project` identity, which the hook stamps on its writes).
    test "persist_state carries the point as its scope token", %{conn: conn, tmp_dir: tmp_dir} do
      project = Path.join(tmp_dir, "draft-persist-#{System.unique_integer([:positive])}")
      File.mkdir_p!(project)
      point = seed_project(project, Path.basename(project)).point
      {:ok, view, _html} = mount_project(conn, project)
      wait_assigns(view, &(&1[:active_project_path] == point))
      wait_for_projects(view, [point])

      render_click(view, "select_quality_level", %{"level" => "fast"})

      # The persisted `project` identity AND the `scope_token` are both the
      # workspace point.
      assert_push_event(view, "persist_state", %{
        project: ^point,
        scope_token: ^point,
        node: "local"
      })
    end

    # Point-wins separation, asserted at the pure helper boundary: the roster
    # lookup resolves a raw OS path to the point that covers it, so two points
    # over one path stay separate drafts; an active workspace's OWN point wins
    # over a stale roster link.
    test "different points scope the same OS path separately" do
      project =
        Path.join(System.tmp_dir!(), "draft-scope-pure-#{System.unique_integer([:positive])}")

      assigns = %{workbench_reconnect_params: %{"project" => project}, projects: []}

      one =
        EvoDashWeb.ProjectsLive.StatePersistence.draft_scope(%{
          assigns
          | projects: [%{path: project, point: "vct:///workspaces/one"}]
        })

      two =
        EvoDashWeb.ProjectsLive.StatePersistence.draft_scope(%{
          assigns
          | projects: [%{path: project, point: "vct:///workspaces/two"}]
        })

      assert one == "vct:///workspaces/one"
      assert two == "vct:///workspaces/two"
      assert one != two
      # Unlinked, the same path is its own token — never a point.
      assert EvoDashWeb.ProjectsLive.StatePersistence.draft_scope(assigns) == project
      # The active WORKSPACE's own point wins over the (stale) roster link …
      assert EvoDashWeb.ProjectsLive.StatePersistence.draft_scope(
               Map.put(assigns, :active_project, %{
                 path: nil,
                 point: "vct:///workspaces/active"
               })
               |> Map.put(:projects, [%{path: project, point: "vct:///workspaces/stale"}])
             ) == "vct:///workspaces/active"

      # … and a page with no project at all has no scope at all.
      assert is_nil(
               EvoDashWeb.ProjectsLive.StatePersistence.draft_scope(%{
                 workbench_reconnect_params: %{},
                 projects: []
               })
             )
    end

    # `restore_state` gates on node + project, never on the scope token, so a
    # payload WITHOUT a `scope_token` (the legacy path-keyed shape) is still
    # accepted, and a scoped payload restores identically. The actual legacy
    # OS-path → point ADOPTION is a KEY-shape identity, pinned purely: a raw-path
    # token is keyed byte-identically to the legacy path entry, while a workspace
    # point is a distinct key and has NO path-keyed legacy form (no OS path).
    test "restore_state accepts a path-keyed payload without a scope token", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      project = Path.join(tmp_dir, "draft-restore-#{System.unique_integer([:positive])}")
      File.mkdir_p!(project)
      point = seed_project(project, Path.basename(project)).point

      # Legacy adoption, pinned on the pure key functions.
      assert EvoDashWeb.DraftScope.store_key("local", project) ==
               EvoDashWeb.DraftScope.legacy_store_key("local", %{path: project})

      assert EvoDashWeb.DraftScope.store_key("local", point) !=
               EvoDashWeb.DraftScope.legacy_store_key("local", %{path: project})

      # A workspace owns no OS path, so it has no path-keyed legacy entry.
      assert is_nil(EvoDashWeb.DraftScope.legacy_store_key("local", %{point: point}))

      {:ok, view, _html} = mount_project(conn, project)
      wait_assigns(view, &(&1[:active_project_path] == point))

      # No `scope_token` (the legacy path-keyed shape) → still restored.
      render_hook(view, "restore_state", %{
        "project" => point,
        "task_prompt" => "legacy path-keyed draft"
      })

      assert assigns(view)[:task_prompt] == "legacy path-keyed draft"

      # A scope-stamped payload of the same project restores identically — the
      # handler gates on node + project, never on the token.
      render_hook(view, "restore_state", %{
        "project" => point,
        "scope_token" => point,
        "task_prompt" => "scoped draft"
      })

      assert assigns(view)[:task_prompt] == "scoped draft"
    end
  end

  describe "opening invalid directory" do
    setup do
      for project <- EvoGit.VCT.projects() do
        EvoGit.VCT.forget(project.point)
      end

      :ok
    end

    # A value only ever becomes a SELECTION through its workspace, and the
    # off-process resolver (`ProjectFlow.request_open/3` →
    # `WorkspaceEdit.resolve_open/2`) is the authority on that; the page maps
    # its refusal to the invalid-repository flash. Both halves are driven on
    # the mounted page's socket, through the same continuation the event
    # dispatcher ends in.
    test "shows error for non-existent directory", %{conn: conn} do
      missing = "/nonexistent/directory/path"

      # A non-point value that is not a directory on the node is an INVALID
      # REPOSITORY — only a workspace-point lookup miss answers `:not_found`.
      assert {:error, {:invalid_member, ^missing}} =
               EvoDashWeb.ProjectsLive.WorkspaceEdit.resolve_open(node(), missing)

      {:ok, view, _html} = live(conn, ~p"/projects")

      {requested, result, applied} =
        resolve_via_palette(
          view,
          &EvoDashWeb.ProjectsLive.ProjectFlow.open_project(&1, %{"path" => missing})
        )

      # The palette closes and records the in-flight request while it resolves …
      assert requested.assigns.workspace_open_requested == missing
      assert result == {:error, {:invalid_member, missing}}

      # … and the continuation flashes the mapped refusal, selecting nothing.
      assert applied.assigns.flash["error"] == "Invalid repository: #{missing}"
      assert is_nil(applied.assigns.workspace_open_requested)
      assert is_nil(applied.assigns.active_project)
      assert is_nil(applied.assigns.active_project_path)
    end
  end

  describe "removed /settings/project route" do
    test "/settings/project returns 404", %{conn: conn} do
      conn = get(conn, "/settings/project")
      assert conn.status == 404
    end
  end

  describe "settings page has no project settings link" do
    test "settings page has no Project Settings link", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/settings")

      refute html =~ "Project Settings"
      refute html =~ "Foreign Repos"
    end
  end

  describe "prompt textarea with phx-update=ignore" do
    # One mount, both event paths: the three sibling tests this replaces each
    # re-mounted the page just to re-pin `phx-update="ignore"` (the attribute
    # itself is pinned component-side in
    # task_form_components_test.exs: "textarea keeps AdaptiveInput +
    # phx-update=ignore with no per-keystroke server event"). The unique
    # behaviour here is that the SERVER-side handlers leave @task_prompt alone
    # when the textarea is client-owned — asserted directly on the assign.
    test "the textarea is client-owned across select_model and task_change", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      write_provider_profile_config()
      {:ok, view, _html} = live(conn, ~p"/projects")
      await_async_loads(view)

      # Open a project so the task form renders
      open_project!(view, tmp_dir)
      await_async_loads(view)

      # Seed the prompt the way the client does, then assert the textarea is
      # client-owned: phx-update="ignore" means LiveView re-renders (on model /
      # mode switches) never clobber it.
      render_change(view, "restore_state", %{"task_prompt" => "my objective"})
      assert assigns(view)[:task_prompt] == "my objective"
      assert render(view) =~ ~s(phx-update="ignore")

      # A successful canonical picker transition must not touch the prompt.
      html = render_change(view, "select_model", %{"model" => "claude-opus-5"})
      assert assigns(view)[:selected_model_spec]["model"] == "claude-opus-5"
      assert html =~ ~s(phx-update="ignore")
      assert assigns(view)[:task_prompt] == "my objective"

      # ...and neither must task_change
      html = render_change(view, "task_change", %{"mode" => "evolve_simple"})
      assert html =~ ~s(phx-update="ignore")
      assert assigns(view)[:task_prompt] == "my objective"
    end
  end

  describe "task configuration" do
    setup do
      clear_projects()
    end

    test "the composer exposes one set of inline options without a project path selector", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      {:ok, view, _html} = mount_project(conn, tmp_dir, %{wb_task: "1"})

      options =
        "#workbench-task-composer section#task-options[aria-labelledby=task-options-title]"

      settings = "details#workbench-task-settings"

      # The mode settle consults the SELECTED WORKSPACE ENTRY
      # (`TaskSubmit.settle_ui_mode/3`), so the roster must have landed before
      # the click — otherwise the entry is nil and the click would settle for
      # the wrong reason.
      await_async_loads(view)
      point = workspace_point_for(tmp_dir)
      assert Enum.any?(assigns(view)[:projects], &(Map.get(&1, :point) == point))

      # A workspace whose selected entry resolves a primary member OS path CAN
      # run genesis (the core routes it to that primary member), so an explicit
      # genesis pick in the composer is KEPT.
      render_change(view, "task_change", %{"mode" => "genesis_new"})
      assert assigns(view)[:task_mode] == "genesis_new"

      assert has_element?(
               view,
               "#mode-speed-capsule #mode-option-genesis_new.capsule-item-active"
             )

      # The very same event keeps the conservative settle for a workspace whose
      # entry resolves NO primary member path — page-level proof lives in the
      # empty-workspace test in the "workspace overview" describe, which drives
      # this same `task_change` on a zero-resolvable-member workspace.
      assert EvoDashWeb.ProjectsLive.TaskSubmit.settle_ui_mode(
               "genesis_new",
               "vct:///workspaces/ghost",
               %{
                 point: "vct:///workspaces/ghost",
                 members: [%{"point" => "vct:///projects/ghost", "path" => nil}]
               }
             ) == "evolve_simple"

      html = render(view)
      doc = Floki.parse_document!(html)

      assert [_] = Floki.find(doc, "#task-form")
      assert [_] = Floki.find(doc, "#task-options")
      assert [_] = Floki.find(doc, "#persist-agent-state-toggle")
      # A KEPT genesis mode renders its genesis-only Build System field
      # (`task_options_components.ex:36`).
      assert [_] = Floki.find(doc, "select[name=build_system]")
      refute has_element?(view, ".project-palette-trigger")

      assert has_element?(view, "#{options} h2#task-options-title", "Task Options")

      assert has_element?(view, "#{options} select[name=build_system][form=task-form]")

      assert has_element?(
               view,
               "#{settings}:not([open]) > summary#workbench-task-settings-title",
               "Project Settings"
             )

      refute has_element?(view, "#{settings} [form=task-form]")
      refute has_element?(view, "#task-form [aria-controls=workbench-task-settings]")
      refute has_element?(view, "dialog#workbench-task-settings")
      refute has_element?(view, "#task-form dialog")
    end
  end

  describe "activation task mode (open existing vs create)" do
    # The page's PRE-PROJECT default mode is `"genesis_new"` (`Assigns`), and
    # `GitHub.maybe_check/1` never detects upstream for it, so the DISTINCTION
    # between the two activation intents is what keeps upstream detection (and
    # the evolve default) working when an existing project is opened.
    test "opening an EXISTING project settles a leftover genesis mode, create keeps it" do
      entry = activation_entry("vct:///workspaces/existing", "/nonexistent/existing")

      base =
        project_socket(%{task_mode: "genesis_new", task_mode_info: "", projects: [entry]})

      # A plain activation — what every `?project=` mount, palette row click,
      # `open_workspace`/`open_project`/`open_by_path` and `handle_params` run
      # lands in — settles a leftover genesis mode on the evolve default.
      opened = EvoDashWeb.ProjectsLive.ProjectFlow.activate(base, entry.point)
      assert opened.assigns.task_mode == "evolve_simple"

      assert opened.assigns.task_mode_info ==
               EvoDashWeb.Helpers.mode_info_message("evolve_simple")

      # Creating a project (the palette's "Create New Project" action marks the
      # intent before it requests the open) KEEPS the genesis mode: that is the
      # one activation that asked for a new codebase.
      created =
        base
        |> Phoenix.Component.assign(:project_create_intent, true)
        |> then(&EvoDashWeb.ProjectsLive.ProjectFlow.activate(&1, entry.point))

      assert created.assigns.task_mode == "genesis_new"
      # One-shot: the activation CONSUMED it...
      assert created.assigns.project_create_intent == nil
      # ...so the next plain activation cannot inherit it and settles again.
      assert EvoDashWeb.ProjectsLive.ProjectFlow.activate(created, entry.point).assigns.task_mode ==
               "evolve_simple"
    end

    test "a plain open drops a create intent left over from an earlier action" do
      entry = activation_entry("vct:///workspaces/reused", "/nonexistent/reused")

      base =
        project_socket(%{task_mode: "genesis_new", task_mode_info: "", projects: [entry]})

      # `open_workspace/2` is the palette row / open-by-path entry point for an
      # EXISTING project, so it clears the intent instead of carrying it into
      # the `activate/2` that follows the `push_patch`.
      opened =
        base
        |> Phoenix.Component.assign(:project_create_intent, true)
        |> then(&EvoDashWeb.ProjectsLive.ProjectFlow.open_project(&1, %{"path" => entry.point}))

      assert opened.assigns.project_create_intent == nil

      assert opened.redirected ==
               {:live, :patch,
                %{to: "/projects?project=#{URI.encode_www_form(entry.point)}", kind: :push}}

      assert EvoDashWeb.ProjectsLive.ProjectFlow.activate(opened, entry.point).assigns.task_mode ==
               "evolve_simple"
    end

    test "a create attempt that starts no resolution drops the intent per attempt" do
      entry = activation_entry("vct:///workspaces/never-created", "/nonexistent/never-created")

      # The palette's "Create New Project" action on the DISCONNECTED static
      # render: the directory is created, but the connection gate inside
      # `request_open/3` starts no resolution — so the one-shot intent must be
      # dropped with the attempt instead of surviving for a later plain open to
      # inherit (which would keep genesis and mis-settle the mode).
      dir =
        Path.join(
          System.tmp_dir!(),
          "genesis-create-intent-#{System.unique_integer([:positive, :monotonic])}"
        )

      on_exit(fn -> File.rm_rf(dir) end)

      base =
        project_socket(%{task_mode: "genesis_new", task_mode_info: "", projects: [entry]})

      created =
        EvoDashWeb.ProjectsLive.ProjectFlow.create_project(
          %{base | transport_pid: nil},
          %{"path" => dir}
        )

      assert created.assigns.project_create_intent == nil
      assert Map.get(created.assigns, :workspace_open_requested) == nil
      # Nothing settled the mode yet: the create attempt itself never ran an
      # activation, so the page still sits on its pre-project default.
      assert created.assigns.task_mode == "genesis_new"

      # The plain activation that follows cannot inherit the dropped intent: it
      # settles the leftover genesis mode on the evolve default.
      assert EvoDashWeb.ProjectsLive.ProjectFlow.activate(created, entry.point).assigns.task_mode ==
               "evolve_simple"

      # Contrast: an activation that DOES carry the intent keeps genesis (the
      # created workspace's primary member runs it), and consumes it.
      kept =
        base
        |> Phoenix.Component.assign(:project_create_intent, true)
        |> then(&EvoDashWeb.ProjectsLive.ProjectFlow.activate(&1, entry.point))

      assert kept.assigns.task_mode == "genesis_new"
      assert kept.assigns.project_create_intent == nil
    end
  end

  # A flat `EvoGit.VCT.workspace_entry/0` fixture for the activation-intent
  # tests: ONE primary member resolving the OS path `member_path`.
  defp activation_entry(point, member_path) do
    %{
      slug: String.replace_prefix(point, "vct:///workspaces/", ""),
      name: "activation",
      description: nil,
      point: point,
      path: nil,
      members: [
        %{"id" => "member-1", "role" => "primary", "path" => member_path, "point" => nil}
      ],
      missing: [],
      nested: []
    }
  end

  test "an unknown explicit remote target cannot activate a local path", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    target = "no-longer-configured"
    params = %{node: target, project: tmp_dir}
    {:ok, view, _html} = live(conn, ~p"/projects?#{params}")
    await_async_loads(view)

    # The unknown `?node=` value stays the viewed target id (it never silently
    # becomes the local node), but it cannot resolve anything: the raw path is
    # only RECORDED as the pending selection — `active_project.point` is nil and
    # no repository is activated — while the remote gate blocks any resolution
    # from starting (`remote_project_loading` stays nil), so nothing here
    # patches the URL to a workspace point.
    assert assigns(view)[:current_node_id] == target
    assert assigns(view)[:active_project_path] == tmp_dir
    assert assigns(view)[:active_project][:point] == nil
    assert assigns(view)[:remote_project_loading] == nil
    refute has_element?(view, "#workbench-task-composer")
    refute has_element?(view, "#workbench-git-toggle")
    refute Enum.any?(EvoGit.VCT.projects(), &(&1.path == tmp_dir))
  end

  describe "project palette" do
    setup do
      clear_projects()
    end

    test "open_project_palette opens and close_project_palette closes it", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/projects")

      # Closed: the search input and backdrop are not rendered
      assert html =~ "No projects"
      refute html =~ ~s(id="palette-search-input")

      html = render_click(view, "open_project_palette", %{})
      assert html =~ ~s(id="palette-search-input")
      assert html =~ ~s(phx-click="close_project_palette")

      html = render_click(view, "close_project_palette", %{})
      refute html =~ ~s(id="palette-search-input")
      assert html =~ "No projects"
    end

    test "palette_mode switches to open_path mode showing the path input", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/projects")

      render_click(view, "open_project_palette", %{})

      html = render_click(view, "palette_mode", %{"mode" => "open_path"})
      assert html =~ ~s(id="project-path-input")
      assert html =~ ~s(<datalist id="path-suggestions">)
    end

    test "entering open_path mode seeds the datalist with project paths", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      project_a = Path.join(tmp_dir, "project-alpha")
      project_b = Path.join(tmp_dir, "project-beta")
      File.mkdir_p!(project_a)
      File.mkdir_p!(project_b)
      seed_project(project_a, "project-alpha")
      seed_project(project_b, "project-beta")

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_for_projects(view, [project_a, project_b])

      render_click(view, "open_project_palette", %{})
      html = render_click(view, "palette_mode", %{"mode" => "open_path"})

      datalist = path_suggestions_datalist(html)
      assert datalist =~ ~s(<option value="#{project_a}"></option>)
      assert datalist =~ ~s(<option value="#{project_b}"></option>)
    end

    test "open_path mode keeps UNC/WSL project paths in the datalist", %{conn: conn} do
      # UNC/WSL paths are absolute and must survive the projects absolute-path
      # filter (never dropped as relative). They do NOT exist on the test host
      # — seed them via the public TaskRegistry API and assert the filtered
      # palette datalist renders them (the same surface the POSIX/Windows
      # projects use; the mount's auto-load silently skips non-existent paths).
      wsl_path = "//wsl.localhost/Ubuntu-22.04/home/user/proj"
      unc_path = "\\\\server\\share\\proj"
      seed_project(wsl_path, "wsl-proj")
      seed_project(unc_path, "unc-proj")

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_for_projects(view, [wsl_path, unc_path])

      render_click(view, "open_project_palette", %{})
      html = render_click(view, "palette_mode", %{"mode" => "open_path"})

      datalist = path_suggestions_datalist(html)
      assert datalist =~ ~s(<option value="#{wsl_path}"></option>)
      assert datalist =~ ~s(<option value="#{unc_path}"></option>)
    end

    test "palette_menu shows VCT projects as clickable items", %{conn: conn, tmp_dir: tmp_dir} do
      project_a = Path.join(tmp_dir, "my-alpha")
      File.mkdir_p!(project_a)
      seed_project(project_a, "my-alpha")

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_for_projects(view, [project_a])

      html = render_click(view, "open_project_palette", %{})
      assert html =~ "my-alpha"
      assert html =~ ~s(phx-click="open_workspace")
      assert html =~ ~s(phx-value-point="#{workspace_point_for(project_a)}")
    end

    # A project's DISPLAY identity is the workspace `name` (the editable label
    # a rename changes), with the resolved MEMBER ROSTER as the secondary line —
    # never the OS path. The VCT `point` stays the registry/search/forget
    # identity and is what every row event carries. Unique workspace names keep
    # the VCT's `-N` dedup suffix out of the picture, and the expected point is
    # derived from the seeded entry (never hardcoded).
    test "palette_menu shows the workspace name as the identity with the roster secondary", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      project_a = Path.join(tmp_dir, "vct-identity-#{System.unique_integer([:positive])}")
      File.mkdir_p!(project_a)
      entry = seed_project(project_a, "Renamable identity")

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_for_projects(view, [entry.point])

      # A workspace's point IS its identity, and its slug is immutable.
      assert is_binary(entry.point)
      assert String.starts_with?(entry.point, "vct:///workspaces/")
      assert entry.name == "Renamable identity"

      html = render_click(view, "open_project_palette", %{})
      row = palette_row(html, entry.point)

      # PRIMARY line: the editable workspace name (never the OS path).
      assert row =~ ~r{>\s*#{Regex.escape(entry.name)}\s*</div>}
      # SECONDARY line: the member roster, not the OS path.
      secondary = EvoDashWeb.ProjectsLive.Workspace.secondary_line(entry)
      assert is_binary(secondary)
      # A plain `=~` with a binary is a SUBSTRING test, so the roster line needs
      # no `Regex.escape/1` (which would smuggle literal backslashes into the
      # needle).
      assert row =~ secondary

      # Row + Forget both carry the workspace POINT: one row per workspace.
      assert row =~ ~s(phx-click="open_workspace")
      assert row =~ ~s(phx-click="forget_project")
      assert row =~ ~s(phx-value-point="#{entry.point}")
      refute row =~ ~s(phx-value-path=)
    end

    # Newest-opened first: `EvoGit.VCT.projects/1` sorts by `last_opened_at`
    # DESC, so the row seeded LAST must render ABOVE the earlier one. Other
    # suites may have linked their own projects concurrently, so the
    # assertion compares the RELATIVE positions of this test's own two rows.
    test "palette_menu lists the newest VCT project first", %{conn: conn, tmp_dir: tmp_dir} do
      unique = System.unique_integer([:positive])
      project_a = Path.join(tmp_dir, "order-alpha-#{unique}")
      project_b = Path.join(tmp_dir, "order-bravo-#{unique}")
      File.mkdir_p!(project_a)
      File.mkdir_p!(project_b)

      seed_project(project_a, Path.basename(project_a))
      # Seed b LAST so it is the newest-opened link.
      seed_project(project_b, Path.basename(project_b))

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_for_projects(view, [project_a, project_b])

      html = render_click(view, "open_project_palette", %{})

      index_a = string_index(html, ~s(phx-value-point="#{workspace_point_for(project_a)}"))
      index_b = string_index(html, ~s(phx-value-point="#{workspace_point_for(project_b)}"))
      assert is_integer(index_a)
      assert is_integer(index_b)
      assert index_b < index_a
    end

    test "palette_search matches the VCT point", %{conn: conn, tmp_dir: tmp_dir} do
      unique = System.unique_integer([:positive])
      # Neither basename can be a substring of the other, so the query below
      # matches exactly one row.
      project_a = Path.join(tmp_dir, "vct-search-alpha-#{unique}")
      project_b = Path.join(tmp_dir, "vct-search-bravo-#{unique}")
      File.mkdir_p!(project_a)
      File.mkdir_p!(project_b)
      link_a = seed_project(project_a, Path.basename(project_a))
      seed_project(project_b, Path.basename(project_b))

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_for_projects(view, [project_a, project_b])

      assert is_binary(link_a.point)

      render_click(view, "open_project_palette", %{})

      html =
        render_change(view, "palette_search", %{
          "palette_search" => link_a.point,
          "_target" => ["palette_search"]
        })

      assert html =~ ~s(phx-value-point="#{workspace_point_for(project_a)}")
      refute html =~ ~s(phx-value-point="#{workspace_point_for(project_b)}")

      # Exactly ONE project row is rendered (the filter did not fall back to
      # the full list); each row button carries exactly one select event.
      assert length(String.split(html, ~s(phx-click="open_workspace"))) == 2
    end

    test "palette_search matches the project name", %{conn: conn, tmp_dir: tmp_dir} do
      unique = System.unique_integer([:positive])
      project_a = Path.join(tmp_dir, "name-alpha-#{unique}")
      project_b = Path.join(tmp_dir, "name-bravo-#{unique}")
      File.mkdir_p!(project_a)
      File.mkdir_p!(project_b)
      seed_project(project_a, Path.basename(project_a))
      seed_project(project_b, Path.basename(project_b))

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_for_projects(view, [project_a, project_b])

      render_click(view, "open_project_palette", %{})

      html =
        render_change(view, "palette_search", %{
          "palette_search" => Path.basename(project_a),
          "_target" => ["palette_search"]
        })

      assert html =~ ~s(phx-value-point="#{workspace_point_for(project_a)}")
      refute html =~ ~s(phx-value-point="#{workspace_point_for(project_b)}")
      assert length(String.split(html, ~s(phx-click="open_workspace"))) == 2
    end

    test "palette_search matches the OS path", %{conn: conn, tmp_dir: tmp_dir} do
      unique = System.unique_integer([:positive])
      project_a = Path.join(tmp_dir, "ospath-alpha-#{unique}")
      project_b = Path.join(tmp_dir, "ospath-bravo-#{unique}")
      File.mkdir_p!(project_a)
      File.mkdir_p!(project_b)
      seed_project(project_a, Path.basename(project_a))
      seed_project(project_b, Path.basename(project_b))

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_for_projects(view, [project_a, project_b])

      render_click(view, "open_project_palette", %{})

      html =
        render_change(view, "palette_search", %{
          "palette_search" => "ospath-alpha-#{unique}",
          "_target" => ["palette_search"]
        })

      assert html =~ ~s(phx-value-point="#{workspace_point_for(project_a)}")
      refute html =~ ~s(phx-value-point="#{workspace_point_for(project_b)}")
      assert length(String.split(html, ~s(phx-click="open_workspace"))) == 2
    end

    test "selecting a project shows its name and point in the top bar", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      project_a = Path.join(tmp_dir, "vct-topbar-#{System.unique_integer([:positive])}")
      File.mkdir_p!(project_a)
      entry = seed_project(project_a, "Topbar identity")

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_for_projects(view, [entry.point])

      assert is_binary(entry.point)

      render_click(view, "open_project_palette", %{})
      _ = render_click(view, "open_workspace", %{"point" => entry.point})

      # The selection IS the workspace point.
      assert assigns(view)[:active_project_path] == entry.point
      assert assigns(view)[:active_project].point == entry.point

      html = enter_composer(view)

      # The omnibox closes and the composer carries this workspace identity.
      refute html =~ ~s(id="palette-search-input")
      assert html =~ entry.name

      # The shell carries this workspace identity as its project SCOPE — the
      # POINT, never an OS path — on `#app-layout[data-workbench-project]` (the
      # top bar and the whole workbench key off it) and on its
      # `#dashboard-root[data-project]` mirror. ONE element each, the
      # single-occurrence pin the retired `[data-workspace-point]` block held.
      assert [_] =
               html
               |> Floki.parse_fragment!()
               |> Floki.find(~s(#app-layout[data-workbench-project="#{entry.point}"]))

      assert [_] =
               html
               |> Floki.parse_fragment!()
               |> Floki.find(~s(#dashboard-root[data-project="#{entry.point}"]))

      # The draft scope of a workspace selection is its point (the slug never
      # changes, so a rename cannot re-key the draft).
      assert html =~ ~s(data-task-draft-scope="#{entry.point}")
    end

    test "palette_menu renders a per-entry forget button wired to the VCT point", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      project_a = Path.join(tmp_dir, "my-alpha-#{System.unique_integer([:positive])}")
      File.mkdir_p!(project_a)
      link = seed_project(project_a, Path.basename(project_a))

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_for_projects(view, [project_a])

      html = render_click(view, "open_project_palette", %{})

      # The forget button is a SIBLING of the row button (never nested) and
      # stops propagation, so clicking it can never trigger select_project.
      # It carries the VCT POINT, not the OS path.
      assert html =~ ~s(phx-click="forget_project")
      assert html =~ ~s(phx-value-point="#{link.point}")
      assert html =~ ~s(phx-stop-propagation)
      assert html =~ "hero-trash"
      assert html =~ "Forget project"
      assert html =~ ~s(aria-label="Forget #{Path.basename(project_a)}")
    end

    test "forget_project drops the entry without activating the project", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      unique = System.unique_integer([:positive])
      project_a = Path.join(tmp_dir, "my-alpha-#{unique}")
      project_b = Path.join(tmp_dir, "my-beta-#{unique}")
      File.mkdir_p!(project_a)
      File.mkdir_p!(project_b)
      link_a = seed_project(project_a, Path.basename(project_a))
      # Seed b LAST so the mount auto-load activates project_b, not project_a
      link_b = seed_project(project_b, Path.basename(project_b))

      {:ok, view, _html} = live(conn, ~p"/projects")
      # The project list AND the most-recent-project auto-activation both arrive
      # in the connected mount's async batch (ProjectsLive.AsyncLoad), so wait
      # for that continuation before asserting which project is active.
      wait_assigns(view, fn assigns ->
        assigns[:active_project_path] == workspace_point_for(project_b) and
          Enum.any?(assigns[:projects] || [], &(&1.point == link_a.point))
      end)

      render_click(view, "open_project_palette", %{})

      html = render_click(view, "forget_project", %{"point" => link_a.point})

      # Removed from the palette UI OPTIMISTICALLY (this render): no row and no
      # per-entry forget button for it. (The sidebar's own recents section is
      # refreshed by the later `:vct_updated` broadcast, so it may still carry
      # the point in its title until then.) The point is read from the SEEDED
      # entry, never re-derived through `workspace_point_for/1`: that helper
      # RE-CREATES a workspace whose link has just been deleted, which would
      # resurrect the row behind the async continuation.
      refute html =~ ~s(phx-value-point="#{link_a.point}")
      refute html =~ ~s(aria-label="Forget #{Path.basename(project_a)}")
      # The row's open-project action did NOT fire — project_b is still active
      assert assigns(view)[:active_project_path] == link_b.point
      # The palette stays open so more entries can be managed
      assert assigns(view)[:project_palette_open] == true
      assert assigns(view)[:palette_selected_index] == 0

      # The forget continuation re-reads the AUTHORITATIVE roster, so the row
      # disappears from the page's `:projects` assign too — and the deletion
      # really happened in the VCT registry (the member project link survives:
      # forgetting a workspace removes only its workspace row).
      await_async_loads(view)

      wait_assigns(view, fn assigns ->
        not Enum.any?(assigns[:projects] || [], &(&1.point == link_a.point))
      end)

      refute Enum.any?(assigns(view)[:projects], &(&1.point == link_a.point))
      refute render(view) =~ ~s(phx-value-point="#{link_a.point}")
      assert {:error, :not_found} = EvoDash.NodeContext.workspace_for_path(node(), project_a)
      refute Enum.any?(EvoGit.VCT.workspace_entries(), &(&1.point == link_a.point))
      assert Enum.any?(EvoGit.VCT.projects(), &(&1.path == project_a))
    end

    # Covers the SEED-FREE half of `palette_keydown` clamping: the index bound
    # is derived from the view's OWN loaded list (`n` workspace rows + the 2
    # action rows — Open Project by Path and Create New Project), so concurrent
    # links elsewhere in the BEAM cannot skew it.
    test "forget_project resets the selection index for keyboard nav", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      unique = System.unique_integer([:positive])
      project_a = Path.join(tmp_dir, "my-alpha-#{unique}")
      project_b = Path.join(tmp_dir, "my-beta-#{unique}")
      File.mkdir_p!(project_a)
      File.mkdir_p!(project_b)
      link_a = seed_project(project_a, Path.basename(project_a))
      seed_project(project_b, Path.basename(project_b))

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_for_projects(view, [project_a, project_b])

      render_click(view, "open_project_palette", %{})
      assert assigns(view)[:palette_selected_index] == 0

      # ArrowDown/ArrowUp move the index by one and clamp at the action rows
      # (n projects + 2 actions, so the last index is n + 1).
      render_click(view, "palette_keydown", %{"key" => "ArrowDown"})
      assert assigns(view)[:palette_selected_index] == 1
      render_click(view, "palette_keydown", %{"key" => "ArrowUp"})
      assert assigns(view)[:palette_selected_index] == 0

      n = length(assigns(view)[:projects])
      for _ <- 1..(n + 5), do: render_click(view, "palette_keydown", %{"key" => "ArrowDown"})
      assert assigns(view)[:palette_selected_index] == n + 1
      render_click(view, "palette_keydown", %{"key" => "ArrowUp"})
      assert assigns(view)[:palette_selected_index] == n

      html = render_click(view, "forget_project", %{"point" => link_a.point})

      assert assigns(view)[:palette_selected_index] == 0
      refute html =~ ~s(phx-value-point="#{workspace_point_for(project_a)}")
      refute html =~ ~s(aria-label="Forget #{Path.basename(project_a)}")
    end

    test "palette_menu shows Create New Project and Open by Path actions", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/projects")

      html = render_click(view, "open_project_palette", %{})
      assert html =~ "Open Project by Path"
      assert html =~ "Create New Project"
    end

    test "palette_mode switches to new_project mode", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/projects")

      render_click(view, "open_project_palette", %{})

      html = render_click(view, "palette_mode", %{"mode" => "new_project"})
      assert html =~ ~s(id="new-project-path-input")
    end

    test "palette_search filters projects by name", %{conn: conn, tmp_dir: tmp_dir} do
      project_a = Path.join(tmp_dir, "my-alpha")
      project_b = Path.join(tmp_dir, "my-beta")
      File.mkdir_p!(project_a)
      File.mkdir_p!(project_b)
      seed_project(project_a, "my-alpha")
      seed_project(project_b, "my-beta")

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_for_projects(view, [project_a, project_b])

      render_click(view, "open_project_palette", %{})

      html =
        render_change(view, "palette_search", %{
          "palette_search" => "alpha",
          "_target" => ["palette_search"]
        })

      # Filtered: alpha shows as a clickable select_project item
      assert html =~ "my-alpha"
      # beta's path should NOT appear as a select_project target in the palette
      refute html =~ ~s(phx-value-point="#{workspace_point_for(project_b)}")
    end

    test "palette_keydown Escape closes the palette", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/projects")
      render_click(view, "open_project_palette", %{})

      html = render_click(view, "palette_keydown", %{"key" => "Escape"})
      refute html =~ ~s(id="palette-search-input")
    end

    test "palette_keydown Enter activates selected project", %{conn: conn, tmp_dir: tmp_dir} do
      project = Path.join(tmp_dir, "enter-project")
      File.mkdir_p!(project)
      seed_project(project, "enter-project")

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_for_projects(view, [project])
      render_click(view, "open_project_palette", %{})

      # Enter on index 0 (the only project) selects it
      html = render_click(view, "palette_keydown", %{"key" => "Enter"})
      assert html =~ "enter-project"
    end
  end

  describe "path input suggestions" do
    setup do
      clear_projects()
    end

    test "path_input lists matching projects before filesystem suggestions", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      project_path = Path.join(tmp_dir, "alpha")
      fs_only_path = Path.join(tmp_dir, "alpha-extra")
      File.mkdir_p!(project_path)
      File.mkdir_p!(fs_only_path)
      seed_project(project_path, "alpha")

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_for_projects(view, [project_path])
      render_click(view, "open_project_palette", %{})
      render_click(view, "palette_mode", %{"mode" => "open_path"})

      html = render_change(view, "path_input", %{"path" => project_path})

      datalist = path_suggestions_datalist(html)

      # (a) the project path (which is also a real directory) is
      # suggested, and so is the filesystem-only sibling
      assert datalist =~ ~s(<option value="#{project_path}"></option>)
      assert datalist =~ ~s(<option value="#{fs_only_path}"></option>)

      # (c) exact ordering from the rendered HTML: the project match comes first
      project_idx = string_index(datalist, ~s(value="#{project_path}"))
      fs_idx = string_index(datalist, ~s(value="#{fs_only_path}"))
      assert project_idx != nil and fs_idx != nil
      assert project_idx < fs_idx
    end

    test "path_input deduplicates paths present in both projects and filesystem", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      project_path = Path.join(tmp_dir, "alpha")
      File.mkdir_p!(project_path)
      seed_project(project_path, "alpha")

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_for_projects(view, [project_path])
      render_click(view, "open_project_palette", %{})
      render_click(view, "palette_mode", %{"mode" => "open_path"})

      html = render_change(view, "path_input", %{"path" => project_path})

      datalist = path_suggestions_datalist(html)

      # (b) the path exists in projects AND on disk (a filesystem suggestion),
      # but the datalist renders it exactly once
      assert datalist =~ ~s(<option value="#{project_path}"></option>)
      assert length(String.split(datalist, ~s(value="#{project_path}"))) == 2
    end

    # The page's initial project seed is ASYNC ("one frame later"), and its
    # deferred AUTO-ACTIVATION must never take the surface away from a palette
    # the user has already opened: activating the newest project CLOSES the
    # palette and resets its mode, which drops the open-path form and its
    # `path-suggestions` datalist from the render. That is exactly how the
    # dedup assertion above used to flake (a VCT broadcast reload satisfies
    # `wait_for_projects` while the mount batch is still in flight, and the
    # late batch then closed the palette).
    #
    # The ordering is FORCED, not timed: the batch body is held by the
    # `:projects_async_load_runner` seam until this test releases it AFTER
    # opening the palette, and the same `{:vct_updated, node}` broadcast a
    # concurrently running test would make populates `:projects` meanwhile.
    test "a seed landing after the palette opens keeps the open-path datalist", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      project_path = Path.join(tmp_dir, "alpha")
      File.mkdir_p!(project_path)
      seed_project(project_path, "alpha")
      test_pid = self()

      install_projects_async_load_runner(fn ->
        send(test_pid, {:batch_started, self()})

        receive do
          :release ->
            EvoDashWeb.ProjectsLive.AsyncLoad.default_batch(node(), false, nil, nil, true, true)
        after
          5_000 ->
            EvoDashWeb.ProjectsLive.AsyncLoad.default_batch(node(), false, nil, nil, true, true)
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/projects")
      assert_receive {:batch_started, batch_pid}, async_wait_budget()

      # Another test's VCT mutation (the broadcast is shared, every page reacts
      # to it) makes THIS page reload the registry, so `:projects` is already
      # populated while the mount batch is still in flight.
      Phoenix.PubSub.broadcast(EvoGit.PubSub, "vct", {:vct_updated, node()})
      wait_for_projects(view, [project_path])

      render_click(view, "open_project_palette", %{})
      render_click(view, "palette_mode", %{"mode" => "open_path"})

      # ORDERING PROOF: the batch is still held, so nothing can have activated a
      # project yet (a leaked batch fails HERE instead of passing silently).
      assert is_nil(assigns(view)[:active_project])

      # The held batch now lands — the deferred auto-activation's chance to
      # steal the palette. `notified_task_ids_ready?` flips when the result is
      # APPLIED (the batch carries the terminal-id seed), so the assertions
      # below run after the continuation, not before it.
      send(batch_pid, :release)
      wait_assigns(view, fn assigns -> assigns[:notified_task_ids_ready?] == true end)

      assert assigns(view)[:project_palette_open] == true
      assert assigns(view)[:palette_mode] == :open_path
      assert is_nil(assigns(view)[:active_project])

      datalist =
        path_suggestions_datalist(render_change(view, "path_input", %{"path" => project_path}))

      assert datalist =~ ~s(<option value="#{project_path}"></option>)
      assert length(String.split(datalist, ~s(value="#{project_path}"))) == 2
    end
  end

  describe "new project path input suggestions" do
    test "input carries autocomplete wiring and recomputes suggestions on change", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      {:ok, view, _html} = live(conn, ~p"/projects")

      # Open the palette and switch to Create New Project mode
      render_click(view, "open_project_palette", %{})
      render_click(view, "palette_mode", %{"mode" => "new_project"})

      # Typing into the path input fires the phx-change handler, which
      # recomputes `@path_suggestions` for the typed parent directory (the
      # create-new-project palette is local-only, so these resolve against the
      # local filesystem).
      html = render_change(view, "new_project_path_input", %{"path" => tmp_dir})

      assert html =~ ~s(id="new-project-path-input")
      assert html =~ ~s(phx-hook="PathAutocomplete")
      assert html =~ ~s(list="new-project-path-suggestions")
      assert html =~ ~s(phx-change="new_project_path_input")
      assert html =~ ~s(phx-debounce="150")
      assert html =~ ~s(<datalist id="new-project-path-suggestions">)

      # tmp_dir exists on disk, so it must appear among the recomputed suggestions
      assert Enum.member?(assigns(view)[:path_suggestions], tmp_dir)
      assert html =~ ~s(<option value="#{tmp_dir}"></option>)
    end
  end

  describe "select_project" do
    setup do
      clear_projects()
    end

    test "activates the selected workspace point", %{conn: conn, tmp_dir: tmp_dir} do
      entry = seed_project(tmp_dir, "Selected project")
      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_for_projects(view, [entry.point])

      html = render_click(view, "open_workspace", %{"point" => entry.point})

      assert assigns(view)[:active_project_path] == entry.point
      assert html =~ "Selected project"
    end

    test "shows an error for a non-existent path", %{conn: conn} do
      missing = "/nonexistent/select/project"

      assert {:error, {:invalid_member, ^missing}} =
               EvoDashWeb.ProjectsLive.WorkspaceEdit.resolve_open(node(), missing)

      {:ok, view, _html} = live(conn, ~p"/projects")

      {requested, result, applied} =
        resolve_via_palette(
          view,
          &EvoDashWeb.ProjectsLive.ProjectFlow.select_project(&1, %{"path" => missing})
        )

      assert requested.assigns.workspace_open_requested == missing
      assert result == {:error, {:invalid_member, missing}}
      assert applied.assigns.flash["error"] == "Invalid repository: #{missing}"
      assert is_nil(applied.assigns.active_project_path)
    end
  end

  describe "create_project" do
    setup do
      clear_projects()
    end

    # `create_project/2` creates the directory and then opens the path, which
    # resolves to the owning workspace. The directory-creation half is pure and
    # pinned here; the registration + activation half runs through
    # `WorkspaceEdit.resolve_open/2` (see the "workspace activation" describe).
    test "creates a fully non-existent nested path recursively", %{tmp_dir: tmp_dir} do
      full_path = Path.join(tmp_dir, "new/nested/project")

      assert File.dir?(full_path) == false

      assert EvoDashWeb.ProjectsLive.ProjectFlow.create_local_directory(full_path) ==
               {:ok, full_path}

      assert File.dir?(full_path) == true
    end

    test "reuses an existing directory", %{tmp_dir: tmp_dir} do
      existing = Path.join(tmp_dir, "existing-project")
      File.mkdir_p!(existing)

      assert EvoDashWeb.ProjectsLive.ProjectFlow.create_local_directory(existing) ==
               {:ok, existing}

      assert File.dir?(existing)
    end

    # The create → open happy path, driven at the `Events`/`ProjectFlow`
    # boundary: `Events.Project.handle/3` answers the LiveView tuple, the
    # directory is created, and the off-process resolver links the workspace
    # (with the new repo as its primary member). The resolver's answer is the
    # real transport envelope (`{:ok, {:ok, entry}}`), which the page's
    # continuation unwraps to activate the workspace POINT.
    test "create_project creates + links the workspace and requests its open",
         %{tmp_dir: tmp_dir} do
      full_path = Path.join(tmp_dir, "created-via-palette-#{System.unique_integer([:positive])}")

      assert File.dir?(full_path) == false

      assert {:noreply, %Phoenix.LiveView.Socket{} = created} =
               EvoDashWeb.ProjectsLive.Events.Project.handle(
                 "create_project",
                 %{"path" => full_path},
                 project_socket()
               )

      assert created.assigns.flash["info"] =~ "Project created"
      assert File.dir?(full_path) == true

      # The creation also REQUESTED the open (off-process resolution), so the
      # workspace the path resolves to is what a page-level activation would
      # select.
      assert created.assigns.remote_project_loading == full_path
      assert created.assigns.workspace_open_requested == full_path
      seq = created.assigns.workspace_open_seq

      assert_receive {{:workspace_opened, ^seq, local_node, ^full_path}, answer},
                     async_wait_budget()

      assert local_node == node()
      # `SafeCall.start/4` delivers `{tag, run(fun)}`, i.e. the resolver's own
      # `{:ok, entry}` doubled.
      assert {:ok, {:ok, entry}} = answer
      assert String.starts_with?(entry.point, "vct:///workspaces/")
      assert entry.name == Path.basename(full_path)
      assert [primary] = entry.members
      assert primary.role == "primary"
      assert primary.path == full_path
      assert {:ok, ^entry} = EvoDash.NodeContext.workspace_for_path(node(), full_path)

      # The continuation unwraps the transport envelope and activates the point.
      applied = apply_workspace_opened(created, answer)
      assert applied.assigns[:active_project_path] == entry.point
      assert is_nil(applied.assigns[:remote_project_loading])

      assert applied.redirected ==
               {:live, :patch,
                %{to: "/projects?project=#{URI.encode_www_form(entry.point)}", kind: :push}}
    end

    # The REAL event dispatch on a mounted, connected page: a handler that
    # returned a bare socket would raise "invalid return from handle_event/3"
    # and take the LiveView down before the click returns. Each entry point
    # records one open request and its off-process resolution completes it.
    test "create_project, open_project and select_project dispatch without crashing the page",
         %{conn: conn, tmp_dir: tmp_dir} do
      created = Path.join(tmp_dir, "dispatch-create-#{System.unique_integer([:positive])}")
      opened = Path.join(tmp_dir, "dispatch-open-#{System.unique_integer([:positive])}")
      selected = Path.join(tmp_dir, "dispatch-select-#{System.unique_integer([:positive])}")
      File.mkdir_p!(opened)
      File.mkdir_p!(selected)
      {:ok, view, _html} = live(conn, ~p"/projects")

      for {event, path} <- [
            {"create_project", created},
            {"open_project", opened},
            {"select_project", selected}
          ] do
        seq_before = assigns(view)[:workspace_open_seq]
        render_click(view, event, %{"path" => path})
        assert File.dir?(path)

        # The request was recorded and its resolution completed on this page.
        wait_assigns(view, fn a ->
          a[:workspace_open_seq] > seq_before and is_nil(a[:remote_project_loading])
        end)

        assert {:ok, entry} = EvoDash.NodeContext.workspace_for_path(node(), path)
        assert assigns(view)[:active_project_path] == entry.point
      end
    end
  end

  describe "workspace rename" do
    test "a rename updates both the palette row and the composer top bar",
         %{conn: conn, tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "rename-me-#{System.unique_integer([:positive])}")
      File.mkdir_p!(path)
      entry = seed_project(path, "Original label")

      {:ok, view, _html} = live(conn, ~p"/projects")
      open_project!(view, path)

      # The composer top bar renders the ACTIVE PROJECT's cached name.
      assert render(view) =~ "Original label"
      refute render(view) =~ "Renamed label"

      # Rename through the REAL inline editor: the composer's Project Settings
      # disclosure now hosts ONE `WorkspaceSettingsComponent`
      # (`#workspace-settings-inline`) whose body is the shared workspace form,
      # so the inputs + save are driven ON THE COMPONENT, exactly as a user
      # types (change) and submits. The component's `save_details` runs the
      # rename OFF-PROCESS and its `{:workspace_settings_saved, node, point}`
      # notify makes the page reload the authoritative VCT roster (there is no
      # page-wide reload).
      form = element(view, "#workspace-settings-inline #workspace-details-form")

      render_change(form, %{
        "name" => "Renamed label",
        "description" => "renamed description"
      })

      render_submit(form)

      wait_assigns(view, fn assigns ->
        Enum.any?(assigns[:projects] || [], fn e ->
          Map.get(e, :point) == entry.point and Map.get(e, :name) == "Renamed label"
        end)
      end)

      # The registry fact really changed.
      assert {:ok, renamed} = EvoDash.NodeContext.workspace_for_path(node(), path)
      assert renamed.name == "Renamed label"
      assert renamed.point == entry.point

      # The PALETTE row is re-projected from the reloaded roster: new name,
      # same (immutable) point.
      palette = render_click(view, "open_project_palette", %{})
      row = palette_row(palette, entry.point)
      # The display NAME is re-projected: new label on the identity line.
      assert row =~ ~r{>\s*Renamed label\s*</div>}
      refute row =~ ~r{>\s*Original label\s*</div>}
      # The POINT still encodes the creation-time slug (a slug is immutable).
      assert row =~ ~s(phx-value-point="#{entry.point}")

      # The rename continuation also refreshes the SELECTION's display name, so
      # the composer top bar follows without a re-activation or a remount. The
      # point (the selection identity) is untouched.
      render_click(view, "close_project_palette", %{})
      top_bar = render(view)
      assert top_bar =~ "Renamed label · Local"
      refute top_bar =~ "Original label · Local"
      assert assigns(view)[:active_project].name == "Renamed label"
      assert assigns(view)[:active_project].point == entry.point
      assert assigns(view)[:active_project_path] == entry.point
    end
  end

  describe "project path normalization regression" do
    setup do
      clear_projects()
      :ok
    end

    test "create_project rejects relative paths without creating a directory or registering the project",
         %{
           conn: conn
         } do
      # Unique bare name so the File.dir? assertions can never collide with a
      # pre-existing directory in the BEAM cwd.
      relative = "Test#{System.unique_integer([:positive])}"

      # `create_project/2` is driven on the mounted page's socket: the
      # relative branch is pure, it flashes and creates nothing.
      assert {:error, message} =
               EvoDashWeb.ProjectsLive.ProjectFlow.create_local_directory(relative)

      assert message =~ "Enter a full path"

      {:ok, view, _html} = live(conn, ~p"/projects")
      socket = :sys.get_state(view.pid, async_wait_budget()).socket

      applied =
        EvoDashWeb.ProjectsLive.ProjectFlow.create_project(socket, %{"path" => relative})

      assert applied.assigns.flash["error"] =~ "Enter a full path"

      # No directory created — neither relative to the palette cwd nor
      # cwd-joined against the BEAM cwd (the old Path.expand behavior)
      refute File.dir?(relative)
      refute File.dir?(Path.join(File.cwd!(), relative))

      # No project registration for the bogus path (bare or cwd-joined)
      projects = EvoGit.VCT.projects()
      refute Enum.any?(projects, &(&1.path == relative))
      refute Enum.any?(projects, &(&1.path == Path.join(File.cwd!(), relative)))
    end

    # A relative value never normalizes: the resolver refuses it BEFORE any
    # directory check, so it can never be cwd-joined into a selection.
    test "open_project rejects relative paths instead of cwd-joining them", %{conn: conn} do
      relative = "Test#{System.unique_integer([:positive])}"

      assert EvoDashWeb.ProjectsLive.ProjectFlow.normalize_project_path(relative) ==
               {:error, :relative}

      assert {:error, {:invalid_member, ^relative}} =
               EvoDashWeb.ProjectsLive.WorkspaceEdit.resolve_open(node(), relative)

      {:ok, view, _html} = live(conn, ~p"/projects")

      {_requested, result, applied} =
        resolve_via_palette(
          view,
          &EvoDashWeb.ProjectsLive.ProjectFlow.open_project(&1, %{"path" => relative})
        )

      assert result == {:error, {:invalid_member, relative}}
      assert applied.assigns.flash["error"] == "Invalid repository: #{relative}"
      refute File.dir?(relative)
      refute File.dir?(Path.join(File.cwd!(), relative))
      refute Enum.any?(EvoGit.VCT.projects(), &(&1.path == Path.join(File.cwd!(), relative)))
    end

    test "select_project rejects relative paths the same way", %{conn: conn} do
      relative = "Test#{System.unique_integer([:positive])}"

      assert {:error, {:invalid_member, ^relative}} =
               EvoDashWeb.ProjectsLive.WorkspaceEdit.resolve_open(node(), relative)

      {:ok, view, _html} = live(conn, ~p"/projects")

      {_requested, result, applied} =
        resolve_via_palette(
          view,
          &EvoDashWeb.ProjectsLive.ProjectFlow.select_project(&1, %{"path" => relative})
        )

      assert result == {:error, {:invalid_member, relative}}
      assert applied.assigns.flash["error"] == "Invalid repository: #{relative}"
      refute File.dir?(Path.join(File.cwd!(), relative))
    end

    test "open_project with an absolute-but-missing directory still refuses to select anything",
         %{
           conn: conn
         } do
      missing =
        Path.join(System.tmp_dir!(), "genesis_nonexistent_#{System.unique_integer([:positive])}")

      assert {:error, {:invalid_member, ^missing}} =
               EvoDashWeb.ProjectsLive.WorkspaceEdit.resolve_open(node(), missing)

      {:ok, view, _html} = live(conn, ~p"/projects")

      {_requested, result, applied} =
        resolve_via_palette(
          view,
          &EvoDashWeb.ProjectsLive.ProjectFlow.open_project(&1, %{"path" => missing})
        )

      # Absolute-but-missing is the SAME refusal as a relative value: one
      # invalid-repository line, never a selection.
      assert result == {:error, {:invalid_member, missing}}
      assert applied.assigns.flash["error"] == "Invalid repository: #{missing}"
      assert is_nil(applied.assigns.active_project_path)
      refute File.dir?(missing)
    end

    # A relative `?project=` value is never a selection: the same resolver the
    # palette uses refuses it and the page reports the invalid-repository line —
    # the exact path `?project=` runs (`ProjectFlow.request_open/3` →
    # `WorkspaceEdit.resolve_open/2` → `Info.handle/2`).
    test "relative ?project= URL param never becomes a project", %{conn: conn} do
      assert {:error, {:invalid_member, "Test"}} =
               EvoDashWeb.ProjectsLive.WorkspaceEdit.resolve_open(node(), "Test")

      {:ok, view, _html} = live(conn, ~p"/projects")

      {_requested, result, applied} =
        resolve_via_palette(
          view,
          &EvoDashWeb.ProjectsLive.ProjectFlow.select_project(&1, %{"path" => "Test"})
        )

      # No crash and no selection: the value is resolved off-process, refused,
      # and flashed; the raw relative value never becomes the active project.
      assert result == {:error, {:invalid_member, "Test"}}
      assert applied.assigns.flash["error"] == "Invalid repository: Test"
      assert is_nil(applied.assigns.active_project_path)
      refute render(view) =~ "Enter a full path"
    end

    test "create_project with a blank path still flashes Invalid project name", %{conn: conn} do
      assert EvoDashWeb.ProjectsLive.ProjectFlow.create_local_directory("   ") ==
               {:error, "Invalid project name"}

      {:ok, view, _html} = live(conn, ~p"/projects")
      socket = :sys.get_state(view.pid, async_wait_budget()).socket

      applied = EvoDashWeb.ProjectsLive.ProjectFlow.create_project(socket, %{"path" => "   "})

      assert applied.assigns.flash["error"] == "Invalid project name"
    end
  end

  describe "task notifications" do
    setup do
      clear_projects()
      :ok
    end

    # The two tests LEFT in this describe are content-pinned POSITIVE
    # assertions: `assert_push_event` scans the mailbox for the exact
    # `{title, body}` pair derived from this test's OWN fixture (a unique
    # prompt / `pr_title`), so a concurrent module's notification — which
    # carries different content — cannot satisfy or break them. A zero-timeout
    # `refute_push_event` could not stay here.
    test "notification fires only for newly-terminal ids with matching content", %{conn: conn} do
      # Terminal before mount -> part of the mount seed -> never notified
      insert_task_fixture!(status: :completed, opts: [prompt: "old task"])

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_notified_ids_ready(view)

      # Becomes terminal after mount -> newly-terminal -> notification pushed
      new_task =
        insert_task_fixture!(
          status: :completed,
          opts: [prompt: "notify me"],
          result: {:ok, %{pr_title: "PR title"}}
        )

      send(view.pid, :node_aware_reload_tasks)
      drain_task_reload(view)

      {title, body} = EvoDashWeb.ProjectsLive.Project.task_notification_content(new_task)
      assert_push_event(view, "task_notification", %{title: ^title, body: ^body})
    end

    test "a newly-terminal task that carries an archive still notifies (lite read)", %{
      conn: conn
    } do
      # Terminal before mount -> part of the mount seed -> never notified
      insert_task_fixture!(status: :completed, opts: [prompt: "old task"])

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_notified_ids_ready(view)

      # The result still carries the legacy `archive_records` payload (older
      # rows), but the per-agent archive itself is no longer a task-row column.
      # The notification only needs opts/result/type, so the lite read must not
      # change the pushed content either way.
      new_task =
        insert_task_fixture!(
          status: :completed,
          opts: [prompt: "notify archived"],
          result: {:ok, %{pr_title: "Archived PR title", archive_records: [%{"agent_id" => 1}]}}
        )

      send(view.pid, :node_aware_reload_tasks)
      drain_task_reload(view)

      {title, body} = EvoDashWeb.ProjectsLive.Project.task_notification_content(new_task)
      assert title == "Archived PR title"
      assert_push_event(view, "task_notification", %{title: ^title, body: ^body})
    end

    # MOVED: "user-initiated delete_task does not notify", "user-initiated
    # clear_task_history does not notify" AND "no notification for a task
    # already terminal before mount" live in
    # `EvoDashWeb.ProjectsLiveSyncTest` below — each zero-timeout refute is a
    # claim about GLOBAL quiet (no `task_notification` at all). The scan behind
    # it (`EvoDashWeb.ProjectsLive.Notifications`) diffs terminal ids read from
    # the RUN-WIDE `EvoGit.Store`, so any `:completed` row a concurrent async
    # module inserts after this view's mount seed is "newly terminal" here and
    # pushes its own `task_notification`; the delete/clear mutations add a
    # `"tasks"` broadcast from the process-global registry (and the clear sweeps
    # every FINISHED task out of the RUN-WIDE store, which would delete another
    # async module's live fixture mid-test).
  end

  describe "async mount loads + notification scan (exit-safe)" do
    setup do
      clear_projects()
      :ok
    end

    test "the async batch really fills projects a frame after mount", %{conn: conn} do
      async_path =
        Path.join(System.tmp_dir!(), "evogit_async_projects_#{System.unique_integer()}")

      File.mkdir_p!(async_path)
      on_exit(fn -> File.rm_rf(async_path) end)

      test_pid = self()

      # Block the batch body until the test has observed the mount defaults,
      # so "not present before the message" is deterministic instead of a race.
      install_projects_async_load_runner(fn ->
        send(test_pid, {:batch_started, self()})

        receive do
          :proceed -> :ok
        after
          5_000 -> :ok
        end

        %{
          model_selection: EvoDashWeb.LLMSelection.from_config(%{}, false),
          projects: [
            %{
              point: "vct:///projects/async-project",
              path: async_path,
              name: "async-project"
            }
          ],
          terminal_ids: MapSet.new(),
          auto_activate?: false
        }
      end)

      {:ok, view, _html} = live(conn, ~p"/projects")

      assert_receive {:batch_started, task_pid}, async_wait_budget()
      # The batch runs OFF the LiveView process.
      assert task_pid != view.pid
      assert task_pid != test_pid

      # Mount defaults are still in place while the batch is blocked.
      assert assigns(view)[:projects] == []
      assert assigns(view)[:notified_task_ids_ready?] == false
      refute render(view) =~ "async-project"

      send(task_pid, :proceed)

      wait_for_projects(view, [async_path])
      # Readiness flips with the same batch (terminal_ids seeded).
      assert assigns(view)[:notified_task_ids_ready?] == true
      # The palette renders the async-loaded entry (the trigger stays closed).
      assert render_click(view, "open_project_palette", %{}) =~ "async-project"

      await_async_loads(view)
    end

    # MOVED: "the notified-id seed never notifies for pre-existing terminal
    # tasks" lives in `EvoDashWeb.ProjectsLiveSyncTest` below — its final
    # zero-timeout refute follows a real reload, whose scan diffs the RUN-WIDE
    # store, so it is the same GLOBAL-quiet claim as the other moved tests.
  end

  describe "async project-load stale guards" do
    # The `{:projects_loaded, seq, node_id, node, result}` continuation (the
    # authoritative VCT roster reload) is stale-guarded on the monotonic seq,
    # the viewed target id AND the viewed BEAM node. A result carrying a
    # FOREIGN node or an OLDER seq must be DROPPED — otherwise a late answer
    # for a node the user already left would replace the current roster with
    # another node's projects. The boundary is driven directly (a hand-built
    # socket) so the guard is proven without racing a live broadcast.
    test "a projects_loaded result from a foreign node or an older seq is dropped" do
      row = %{
        point: "vct:///workspaces/foreign-node-row",
        slug: "foreign-node-row",
        name: "Foreign node row",
        path: nil,
        members: [],
        missing: [],
        nested: []
      }

      socket =
        project_socket(%{
          projects: [],
          projects_seq: 3,
          current_node: node(),
          current_node_id: nil
        })

      foreign_node = :"foreign_projects_page@127.0.0.1"

      # A CURRENT seq/target id carrying another node's roster is dropped.
      assert {:noreply, foreign} =
               EvoDashWeb.ProjectsLive.Info.handle(
                 {:projects_loaded, 3, nil, foreign_node, {:ok, [row]}},
                 socket
               )

      assert foreign.assigns.projects == []

      # An OLDER seq on THIS node is dropped too.
      assert {:noreply, stale} =
               EvoDashWeb.ProjectsLive.Info.handle(
                 {:projects_loaded, 2, nil, node(), {:ok, [row]}},
                 socket
               )

      assert stale.assigns.projects == []

      # POSITIVE CONTROL: the same message with the CURRENT seq and node applies,
      # so the two refutes above pin the guard and not a broken message shape.
      assert {:noreply, applied} =
               EvoDashWeb.ProjectsLive.Info.handle(
                 {:projects_loaded, 3, nil, node(), {:ok, [row]}},
                 socket
               )

      assert applied.assigns.projects == [row]
    end
  end

  describe "remote node contexts" do
    setup do
      clear_projects()
      :ok
    end

    test "node switch clears local form state before rendering the remote gate", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      id = save_target!()

      start_supervised!(
        {EvoDashWeb.ProjectsLiveTest.ConnectionManager, {id, %{phase: :connecting, node: nil}}}
      )

      {:ok, view, _html} = live(conn, ~p"/projects")

      # Settle the MOUNT-time async load before driving events: its result
      # carries the mount-time `projects` and is dropped only when the
      # captured node/path changed — after the `?node=` switch below the
      # captured local node + nil path still match (a `:connecting` target
      # keeps `current_node` local and the switch clears the active path back
      # to nil), so a late arrival would re-populate the just-cleared
      # `projects` with the local links registered below. Draining it
      # first makes the cleared-state assertions deterministic.
      await_async_loads(view)

      # Open a local project and fill in form state
      open_project!(view, tmp_dir)

      # task_prompt_change no longer exists (per-keystroke server event removed);
      # restore_state is the still-supported way to set the persisted prompt.
      render_change(view, "restore_state", %{"task_prompt" => "some objective"})
      render_click(view, "toggle_advanced", %{})

      assert assigns(view)[:task_prompt] == "some objective"
      assert assigns(view)[:show_advanced] == true
      assert assigns(view)[:active_project] != nil

      # Switch to the remote node context: handle_params re-runs and clears all
      # persisted/project state (each node context owns its own session state).
      html = render_patch(view, "/projects?node=" <> id)

      # This handle_params run spawns its OWN `AsyncLoad` task. For a
      # `:connecting` target it is the ONLY thing that clears `projects`
      # to `[]` (the node-switch clearing owns the form/project assigns, not
      # projects; `AsyncLoad.load_projects/3` returns `[]` whenever
      # `current_node_id` is a binary) — and `render_patch/2` does not wait for
      # it. Wait for the spawned task and drain its queued
      # `{:async_project_load, ...}` apply before asserting, otherwise a slow
      # task leaves the pre-switch local projects (the project opened above) in
      # place.
      await_async_loads(view)

      assert assigns(view)[:current_node_id] == id
      assert assigns(view)[:task_prompt] == ""
      assert assigns(view)[:show_advanced] == false
      assert assigns(view)[:active_project] == nil
      assert assigns(view)[:active_project_path] == nil
      assert assigns(view)[:projects] == []

      # The connecting gate renders — no local form/project data leaks through
      assert html =~ ~s(data-node-id="#{id}")
      # The draft scope was cleared with the project, so the browser hook falls
      # back to its un-scoped key instead of adopting another node's draft.
      refute html =~ "data-task-draft-scope"
      assert html =~ ~s(class="loading loading-spinner loading-lg text-info")
      assert html =~ "Connecting to Test Target"
      refute html =~ ~s(id="prompt")
      refute html =~ "task-launch-button"
      refute html =~ "Recent Projects"
    end

    test "connected remote without a selected project shows the workbench empty state", %{
      conn: conn
    } do
      id = save_target!()

      start_supervised!(
        {EvoDashWeb.ProjectsLiveTest.ConnectionManager,
         {id, %{phase: :connected, node: "genesis_remote@127.0.0.1", last_error: nil}}}
      )

      {:ok, view, html} = live(conn, "/projects?node=" <> id)

      # The connected view must render on the FIRST pass — `remote?` is derived
      # from the post-assign_node socket so a page load at a connected `?node=`
      # URL never falls through to the error gate.
      assert assigns(view)[:current_node_id] == id
      assert assigns(view)[:current_node] == :"genesis_remote@127.0.0.1"
      assert assigns(view)[:remote?] == true
      # erpc to the fake BEAM node fails fast — no projects, no hang risk
      assert assigns(view)[:projects] == []

      assert has_element?(view, "#workbench-idle")
      assert html =~ ~s(data-node-id="#{id}")
      refute has_element?(view, "#task-form")
      refute html =~ "Cannot connect"

      # Remote palette: Open by Path yes, Create New Project hidden. The
      # per-row Forget action renders on LOCAL and REMOTE nodes alike, so with
      # an unreachable remote node (empty project list) there is simply no row.
      html = render_click(view, "open_project_palette", %{})
      assert html =~ "Open Project by Path"
      refute has_element?(view, "button[phx-click=palette_mode][phx-value-mode=new_project]")
      assert has_element?(view, "#workbench-new-project")
      refute html =~ ~s(phx-click="forget_project")
    end

    test "forget_project renders on remote nodes and routes through the node RPC", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      project_a = Path.join(tmp_dir, "my-alpha-#{System.unique_integer([:positive])}")
      File.mkdir_p!(project_a)
      entry = seed_project(project_a, "my-alpha")

      id = save_target!()
      remote_node = :"genesis_remote@127.0.0.1"

      start_supervised!(
        {EvoDashWeb.ProjectsLiveTest.ConnectionManager,
         {id, %{phase: :connected, node: "genesis_remote@127.0.0.1", last_error: nil}}}
      )

      {:ok, view, _html} = live(conn, "/projects?node=" <> id)
      assert assigns(view)[:remote?] == true

      # The remote project list arrives off-process (`NodeContext.projects/1`
      # degrades to [] for the fake BEAM node), so inject the remote node's
      # list as the async batch continuation would. The seq is read from the
      # VIEW (a synchronous round-trip), not assumed: the continuation is
      # stale-guarded on it.
      seq = assigns(view)[:projects_seq]

      send(
        view.pid,
        {:projects_loaded, seq, id, remote_node, {:ok, [entry]}}
      )

      assert [injected] = assigns(view)[:projects]

      # Open the palette — the per-row Forget action only renders inside it.
      html = render_click(view, "open_project_palette", %{})

      # The Forget action IS rendered on remote nodes now.
      assert html =~ ~s(phx-click="forget_project")
      assert html =~ ~s(phx-value-point="#{injected.point}")
      assert html =~ ~s(aria-label="Forget my-alpha")

      # Clicking it routes through the remote node RPC, which fails for the
      # fake BEAM node: the row disappears optimistically and the async
      # continuation settles with the failure flash.
      html = render_click(view, "forget_project", %{"point" => injected.point})
      refute html =~ ~s(phx-value-point="#{injected.point}")
      assert assigns(view)[:palette_selected_index] == 0

      # No local leak: forgetting on a remote node never touches the LOCAL
      # link registry — the repository is still linked there (the workspace
      # POINT the palette row carries is a roster entry, the registry rows are
      # the project links).
      assert Enum.any?(EvoGit.VCT.projects(), &(&1.path == project_a))

      await_async_loads(view)
      html = render(view)
      assert html =~ "Failed to forget project"
      refute html =~ ~s(phx-value-point="#{injected.point}")
    end

    test "error-phase remote context renders the error gate with actions", %{conn: conn} do
      id = save_target!()

      fake =
        start_supervised!(
          {EvoDashWeb.ProjectsLiveTest.ConnectionManager,
           {id, %{phase: :error, last_error: "boom", node: nil}}}
        )

      {:ok, view, html} = live(conn, "/projects?node=" <> id)

      assert html =~ "Cannot connect to Test Target"
      assert html =~ "boom"
      assert html =~ ~s(phx-click="retry_remote_connection")
      # Manage Connections href carries NO ?node= param (connection management
      # is a local dashboard concern)
      assert html =~ ~s(href="/settings?category=remote_connections")
      refute html =~ ~s(href="/settings?category=remote_connections?node=)
      assert html =~ ~s(phx-click="switch_to_local")

      # No local project data / task form leaks into the error state
      refute html =~ ~s(id="prompt")
      refute html =~ "task-launch-button"
      refute html =~ "Recent Projects"

      # Retry calls the (fake) connection manager and deliberately ignores the
      # result — no crash, error state stays rendered.
      #
      # The click only SPAWNS the connect (NodeAware.initiate_remote_connect/2
      # runs it on EvoDash.TaskSupervisor), so the action is wrapped in a
      # capture window and the spawned connect is AWAITED INSIDE it: without the
      # await the spawned task can outlive this test — and therefore the fake
      # ConnectionManager — after which its connect falls through to the REAL
      # EvoGit.RemoteConnection, which logs "No distribution cookie
      # configured…" and opens a real `ssh` tunnel from a process the per-test
      # capture window no longer covers (console noise in the between-test gap).
      {html, log} =
        ExUnit.CaptureLog.with_log(fn ->
          retry_html = render_click(view, "retry_remote_connection", %{})

          # Event-driven await (no sleep): poll the fake until the spawned
          # connect lands on it, proving the real core path was never entered.
          wait_for_fake_callers(fake, fn callers ->
            if callers == [], do: nil, else: :ok
          end)

          retry_html
        end)

      # The capture holds the real-connection warning: the fake answered, so the
      # real `connect` (and its SSH machinery) never ran.
      refute log =~ "No distribution cookie configured"

      assert html =~ "boom"
      assert html =~ ~s(phx-click="retry_remote_connection")
    end

    test "connecting a disconnected target in the project picker runs off-process",
         %{conn: conn} do
      id = save_target!()

      # A synchronous connect would run in the PARENT LiveView process
      # (LiveComponent events run in the parent), stalling the click. The
      # off-process property is asserted below via the recorded connect caller
      # pid: the fake records `elem(from, 0)` on every `:connect` call, and the
      # caller must be neither the LiveView process nor the test process —
      # which is exactly what a `EvoDash.TaskSupervisor` spawn produces. No
      # `:connect_delay_ms` is passed: the fake records the caller only in its
      # serialized `handle_call(:connect)` reply, so a delayed reply would just
      # make the test's `:callers` read block for the whole delay (300ms of
      # wall clock) without adding assertion power — the pid assertion is
      # delay-independent.
      fake =
        start_supervised!(
          {EvoDashWeb.ProjectsLiveTest.ConnectionManager,
           {id, %{phase: :disconnected, node: nil, last_error: nil},
            [connect_result: {:ok, :connecting}]}}
        )

      {:ok, view, _html} = live(conn, ~p"/projects")

      refute has_element?(view, "#workbench-projects [data-workbench-node='#{id}']")

      render_hook(with_target(view, "#workbench-project-window-component"), "prepare", %{
        "mode" => "open"
      })

      render_change(element(view, "#project-location-form"), %{"location" => id})
      render_click(element(view, "#workbench-project-window [phx-click=connect_location]"))

      # The :connect call landed on the fake from a process that is NEITHER the
      # LiveView process NOR the test process — i.e. it ran on
      # EvoDash.TaskSupervisor.
      caller =
        wait_for_fake_callers(fake, fn callers ->
          Enum.find(callers, fn pid -> pid not in [view.pid, self()] end)
        end)

      refute caller in [view.pid, self()]
      assert GenServer.call(fake, :calls) >= 1
    end

    test "remote_connections broadcast reconciles the gate from connecting to error (async re-read)",
         %{conn: conn} do
      id = save_target!()

      fake =
        start_supervised!(
          {EvoDashWeb.ProjectsLiveTest.ConnectionManager,
           {id, %{phase: :connecting, node: nil, last_error: nil}}}
        )

      {:ok, view, html} = live(conn, "/projects?node=" <> id)

      # The pending gate renders first (spinner + target name)
      assert assigns(view)[:current_node_id] == id
      assert html =~ ~s(class="loading loading-spinner loading-lg text-info")
      assert html =~ "Connecting to Test Target"

      # Mid-session phase change: the manager's STORED status flips to :error,
      # then the broadcast arrives. NodeAware.handle_connection_status
      # recomputes @remote_status from the LIVE manager (never from the
      # broadcast payload), so the gate must flip to the error state without
      # any page reload — distinct from the static-error mount tests above.
      GenServer.call(
        fake,
        {:set_status, %{phase: :error, last_error: "tunnel refused", node: nil}}
      )

      send(
        view.pid,
        {:remote_connection_status, id, %{phase: :error, last_error: "tunnel refused", node: nil}}
      )

      wait_assigns(view, fn a ->
        match?(%{phase: :error, last_error: "tunnel refused"}, a[:remote_status])
      end)

      html = render(view)

      assert html =~ "Cannot connect to Test Target"
      assert html =~ "tunnel refused"
      assert html =~ ~s(phx-click="retry_remote_connection")
      assert html =~ ~s(phx-click="switch_to_local")
      refute html =~ ~s(id="prompt")
    end

    test "retry from the gate delegates to the shared connect helper and flashes the sync error",
         %{conn: conn} do
      id = save_target!()

      fake =
        start_supervised!(
          {EvoDashWeb.ProjectsLiveTest.ConnectionManager,
           {id, %{phase: :error, last_error: "boom", node: nil},
            [connect_result: {:error, :retry_bomb}]}}
        )

      {:ok, view, _html} = live(conn, "/projects?node=" <> id)

      # retry_remote_connection returns immediately (never blocks the LiveView):
      # it delegates to NodeAware.initiate_remote_connect/2, which spawns the
      # connect on EvoDash.TaskSupervisor. No crash, gate stays rendered.
      html = render_click(view, "retry_remote_connection", %{})
      assert html =~ "Cannot connect to Test Target"
      assert html =~ ~s(phx-click="retry_remote_connection")

      # The helper's spawned connect lands on the fake...
      wait_for_fake_callers(fake, fn callers ->
        if callers == [], do: nil, else: :ok
      end)

      # ...and its {:error, :retry_bomb} result is self-messaged back as
      # {:remote_connect_result, id, {:error, :retry_bomb}} and flashed by
      # projects_live.ex's sync-error fallback (no "remote_connections"
      # broadcast ever arrives on this arm).
      wait_assigns(view, fn a -> match?(%{"error" => _}, a[:flash]) end)

      assert assigns(view)[:flash]["error"] == "Remote connect failed: :retry_bomb"
    end

    test "saved target with no connection manager shows the generic error", %{conn: conn} do
      id = save_target!()

      {:ok, view, html} = live(conn, "/projects?node=" <> id)

      # No fake manager registered → status degrades to the disconnected default
      assert assigns(view)[:current_node_id] == id
      assert %{phase: :disconnected} = assigns(view)[:remote_status]

      assert html =~ "Connection lost or failed"
      assert html =~ ~s(phx-click="switch_to_local")
      refute html =~ ~s(id="prompt")
      refute html =~ "task-launch-button"
    end

    test "switch to local patches back to the local UI without the ?node= param", %{
      conn: conn
    } do
      id = save_target!()

      start_supervised!(
        {EvoDashWeb.ProjectsLiveTest.ConnectionManager,
         {id, %{phase: :error, last_error: "boom", node: nil}}}
      )

      {:ok, view, _html} = live(conn, "/projects?node=" <> id)

      render_click(view, "switch_to_local", %{})

      # handle_node_selected push_patches to the current path WITHOUT ?node=
      # One extra render flushes the {:node_selected, _} self-message so the
      # push_patch lands before assert_patch polls.
      render(view)
      assert_patch(view, "/projects")

      html = render(view)

      assert assigns(view)[:current_node_id] == nil
      # Local UI is back: the task form renders again
      assert has_element?(view, "#workbench-idle")
      refute html =~ ~s(id="prompt")
      assert html =~ "No projects"
    end

    test "connecting-phase gate suppresses the palette trigger", %{conn: conn} do
      id = save_target!()

      start_supervised!(
        {EvoDashWeb.ProjectsLiveTest.ConnectionManager, {id, %{phase: :connecting, node: nil}}}
      )

      {:ok, view, html} = live(conn, "/projects?node=" <> id)

      # The pending gate is active: the target is the current node and the
      # manager's stored phase is :connecting (the spinner markup itself is
      # pinned component-side in remote_gate_components_test.exs).
      assert assigns(view)[:current_node_id] == id
      assert %{phase: :connecting} = assigns(view)[:remote_status]
      assert html =~ ~s(data-node-id="#{id}")

      refute html =~ ~s(phx-click="open_project_palette")
      refute has_element?(view, "#task-options")
      refute has_element?(view, "#workbench-task-settings")
    end

    test "open_project_palette event is ignored while the gate is active", %{conn: conn} do
      id = save_target!()

      start_supervised!(
        {EvoDashWeb.ProjectsLiveTest.ConnectionManager, {id, %{phase: :connecting, node: nil}}}
      )

      {:ok, view, _html} = live(conn, "/projects?node=" <> id)

      # Forged/raced event: the guard must reject it and leave the palette closed
      render_click(view, "open_project_palette", %{})

      assert assigns(view)[:project_palette_open] == false
    end

    test "open_project during the :connecting gate refuses to start a resolution",
         %{
           conn: conn,
           tmp_dir: tmp_dir
         } do
      id = save_target!()

      start_supervised!(
        {EvoDashWeb.ProjectsLiveTest.ConnectionManager, {id, %{phase: :connecting, node: nil}}}
      )

      {:ok, view, _html} = live(conn, "/projects?node=" <> id)

      # The gate lives in `ProjectFlow.request_open/3` itself, so EVERY entry
      # point that ends there (the palette's open-by-path, `create_project/2`,
      # `open_project/2`, `select_project/2`) is refused while the viewed target
      # is still connecting: the socket comes back unchanged — no in-flight
      # marker, no sequence bump, no resolver spawn — and the path is never
      # linked in the registry.
      value = tmp_dir

      seq_before = assigns(view)[:workspace_open_seq]

      requested =
        EvoDashWeb.ProjectsLive.ProjectFlow.open_project(
          :sys.get_state(view.pid, async_wait_budget()).socket,
          %{"path" => value}
        )

      assert requested.assigns[:remote_project_loading] == nil
      assert requested.assigns[:workspace_open_requested] == nil
      assert requested.assigns[:workspace_open_seq] == seq_before
      assert requested.assigns[:active_project_path] == nil
      # No supervised resolver was started for it.
      refute_receive {{:workspace_opened, _, _, ^value}, _}, 0
      refute Enum.any?(EvoGit.VCT.projects(), &(&1.path == value))
      assert assigns(view)[:active_project_path] == nil
      assert assigns(view)[:remote_project_loading] == nil

      # The page-level guard refuses the same value on the same socket.
      gated_value = Path.join(tmp_dir, "gated-request-#{System.unique_integer([:positive])}")
      mounted = :sys.get_state(view.pid, async_wait_budget()).socket
      refused = EvoDashWeb.ProjectsLive.maybe_request_open(mounted, gated_value)

      assert refused.assigns[:remote_project_loading] == nil
      assert refused.assigns[:workspace_open_requested] == nil
      assert refused.assigns[:active_project_path] == nil
      refute Enum.any?(EvoGit.VCT.projects(), &(&1.path == gated_value))
    end

    test "opening a repository path resolves its workspace off-process with the repo as primary member",
         %{tmp_dir: tmp_dir} do
      repo_path = Path.join(tmp_dir, "open-by-path-#{System.unique_integer([:positive])}")
      File.mkdir_p!(repo_path)

      # A hand-built LOCAL socket in the state `handle_params/3` leaves behind.
      requested =
        EvoDashWeb.ProjectsLive.ProjectFlow.open_project(project_socket(), %{"path" => repo_path})

      # The event turn only records the in-flight marker; the resolution itself
      # runs OFF-PROCESS inside `EvoDash.SafeCall`.
      assert requested.assigns[:remote_project_loading] == repo_path
      assert requested.assigns[:workspace_open_requested] == repo_path
      assert requested.assigns[:project_palette_open] == false
      assert requested.assigns[:active_project_path] == nil
      seq = requested.assigns[:workspace_open_seq]

      # The resolver LINKED the repository, created its workspace with the repo
      # as the FIRST/primary member and named the workspace after the directory.
      assert_receive {{:workspace_opened, ^seq, local_node, ^repo_path}, answer},
                     async_wait_budget()

      assert local_node == node()
      # `SafeCall.start/4` sends `{tag, run(fun)}`, so a clean resolution
      # arrives DOUBLE-wrapped around the resolver's own `{:ok, entry}`.
      assert {:ok, {:ok, entry}} = answer
      assert entry.point =~ ~r"^vct:///workspaces/"
      assert entry.name == Path.basename(repo_path)
      assert [primary] = entry.members
      assert primary.role == "primary"
      assert primary.path == repo_path
      # A workspace owns no OS path of its own; its members do.
      refute entry.path == repo_path
      # The same entry is the registry's answer for the repository's own path.
      assert {:ok, ^entry} = EvoDash.NodeContext.workspace_for_path(node(), repo_path)

      # The continuation unwraps the transport envelope, activates the resolved
      # workspace POINT and patches `?project=<point>` — never the raw OS path
      # (which would re-issue the resolution).
      applied = apply_workspace_opened(requested, answer)
      assert applied.assigns[:remote_project_loading] == nil
      assert applied.assigns[:workspace_open_requested] == nil
      assert applied.assigns[:active_project_path] == entry.point
      assert applied.assigns[:active_project].point == entry.point

      assert applied.redirected ==
               {:live, :patch,
                %{to: "/projects?project=#{URI.encode_www_form(entry.point)}", kind: :push}}
    end

    test "the workspace-opened continuation activates the POINT when it receives the entry itself",
         %{tmp_dir: tmp_dir} do
      repo_path = Path.join(tmp_dir, "open-by-point-#{System.unique_integer([:positive])}")
      File.mkdir_p!(repo_path)
      entry = seed_project(repo_path, Path.basename(repo_path))

      requested =
        EvoDashWeb.ProjectsLive.ProjectFlow.open_project(project_socket(), %{"path" => repo_path})

      seq = requested.assigns[:workspace_open_seq]

      assert_receive {{:workspace_opened, ^seq, node_now, ^repo_path}, answer},
                     async_wait_budget()

      assert node_now == node()
      # The real transport envelope: `SafeCall.start/4` sends `{tag, run(fun)}`,
      # i.e. the resolver's own `{:ok, entry}` doubled.
      assert {:ok, {:ok, resolved}} = answer
      assert resolved.point == entry.point
      # The continuation unwraps it, activates the POINT and patches
      # `?project=<point>`.
      applied = apply_workspace_opened(requested, answer)
      assert applied.assigns[:active_project_path] == entry.point
      assert applied.assigns[:active_project].point == entry.point
      assert applied.assigns[:remote_project_loading] == nil

      assert applied.redirected ==
               {:live, :patch,
                %{to: "/projects?project=#{URI.encode_www_form(entry.point)}", kind: :push}}
    end

    test "restore_state tagged with the local node restores persisted values", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      {:ok, view, _html} = live(conn, ~p"/projects")

      # A payload tagged with a DIFFERENT node is ignored (folded in from the
      # former standalone "different node context" test: same handler, weaker
      # inverse — proven here on the same mount).
      render_hook(view, "restore_state", %{
        "node" => "some-remote",
        "task_prompt" => "leak",
        "task_resume_from" => "abc",
        "project" => tmp_dir
      })

      assert assigns(view)[:task_prompt] == ""
      assert assigns(view)[:task_resume_from] == ""
      assert assigns(view)[:active_project] == nil

      render_hook(view, "restore_state", %{
        "node" => "local",
        "task_prompt" => "my objective",
        "task_resume_from" => "task-123",
        "project" => tmp_dir
      })

      assert assigns(view)[:task_prompt] == "my objective"
      assert assigns(view)[:task_resume_from] == "task-123"
      assert assigns(view)[:active_project] != nil
    end

    test "restore_state tagged local never leaks into a remote pending context", %{
      conn: conn
    } do
      id = save_target!()

      start_supervised!(
        {EvoDashWeb.ProjectsLiveTest.ConnectionManager, {id, %{phase: :connecting, node: nil}}}
      )

      {:ok, view, _html} = live(conn, "/projects?node=" <> id)

      render_hook(view, "restore_state", %{
        "node" => "local",
        "task_prompt" => "leak",
        "task_resume_from" => "abc",
        "project" => "/nonexistent"
      })

      # Gate: saved node ("local") != current node (remote id) → nothing restored
      assert assigns(view)[:task_prompt] == ""
      assert assigns(view)[:task_resume_from] == ""
      assert assigns(view)[:active_project] == nil
    end

    test "restore_state stays with the project in the explicit task draft URL", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      {:ok, view, _html} = mount_project(conn, tmp_dir, %{wb_task: "1"})
      # A workspace IS the project unit, so the URL/draft scope is its POINT
      # (`vct:///workspaces/<slug>`), never the raw OS path.
      point = workspace_point_for(tmp_dir)

      render_hook(view, "restore_state", %{
        "node" => "local",
        "project" => Path.join(tmp_dir, "other-project"),
        "task_prompt" => "another project's draft",
        "task_starting_commit" => "foreign-commit"
      })

      assert assigns(view)[:active_project_path] == point
      assert assigns(view)[:task_prompt] == ""
      assert assigns(view)[:task_starting_commit] == ""

      render_hook(view, "restore_state", %{
        "node" => "local",
        "project" => point,
        "task_prompt" => "the selected project's draft"
      })

      assert assigns(view)[:task_prompt] == "the selected project's draft"
    end

    test "remote open_project accepts a POSIX absolute path and resolves it on the REMOTE node",
         %{} do
      id = save_target!()
      remote_node = :"genesis_remote@127.0.0.1"

      start_supervised!(
        {EvoDashWeb.ProjectsLiveTest.ConnectionManager,
         {id, %{phase: :connected, node: "genesis_remote@127.0.0.1", last_error: nil}}}
      )

      # Cross-OS bug vector: `/home/user/proj` is a POSIX absolute path that a
      # LOCAL normalization misclassifies on a Windows dashboard
      # (`Path.type/1` → :volumerelative → the "Enter a full path" flash). The
      # remote-aware normalization must accept it verbatim and fail ONLY at the
      # remote `dir?` validation (no real daemon answers the RPC in tests).
      remote_path = "/home/user/proj-#{System.unique_integer([:positive])}"

      requested =
        EvoDashWeb.ProjectsLive.ProjectFlow.open_project(
          project_socket(%{current_node: remote_node, current_node_id: id, remote?: true}),
          %{"path" => remote_path}
        )

      assert requested.assigns[:flash] == %{}
      assert requested.assigns[:remote_project_loading] == remote_path
      assert requested.assigns[:workspace_open_requested] == remote_path
      seq = requested.assigns[:workspace_open_seq]

      assert_receive {{:workspace_opened, ^seq, ^remote_node, ^remote_path}, answer},
                     async_wait_budget()

      # The remote branch ran (the resolution was issued against the REMOTE
      # node) and the unreachable daemon refused it.
      assert {:ok, {:error, _reason}} = answer
      # The refused remote validation must NOT register the path locally
      # (proves the remote branch ran, not the local one).
      refute Enum.any?(EvoGit.VCT.projects(), &(&1.path == remote_path))

      # The refusal reaches the `{:error, reason}` arm: the mapped error is
      # flashed, the in-flight marker is cleared and NOTHING is activated —
      # neither the remote path nor an invented workspace point.
      applied = apply_workspace_opened(requested, answer)
      assert applied.assigns[:remote_project_loading] == nil
      assert applied.assigns[:workspace_open_requested] == nil
      assert applied.assigns[:active_project_path] == nil
      assert applied.assigns[:active_project] == nil
      assert is_binary(applied.assigns.flash["error"])
      assert applied.redirected == nil
    end

    test "a workspace-opened answer for another value never activates a remote project", %{} do
      id = save_target!()
      remote_node = :"genesis_remote@127.0.0.1"

      start_supervised!(
        {EvoDashWeb.ProjectsLiveTest.ConnectionManager,
         {id, %{phase: :connected, node: "genesis_remote@127.0.0.1", last_error: nil}}}
      )

      requested =
        EvoDashWeb.ProjectsLive.ProjectFlow.open_project(
          project_socket(%{current_node: remote_node, current_node_id: id, remote?: true}),
          %{"path" => "/remote/requested/project"}
        )

      seq = requested.assigns[:workspace_open_seq]

      # A forged SUCCESS for a DIFFERENT value — dropped by the stale-guard (the
      # captured value must equal the in-flight `workspace_open_requested`), so
      # the /wrong/path project never activates.
      forged =
        {:noreply, applied} =
        EvoDashWeb.ProjectsLive.Info.handle(
          {{:workspace_opened, seq, remote_node, "/wrong/path"},
           {:ok, %{point: "vct:///workspaces/wrong", slug: "wrong", name: "wrong", members: []}}},
          requested
        )

      assert applied == requested
      assert applied.assigns[:active_project] == nil
      assert applied.assigns[:active_project_path] == nil
      # The genuine request is still in flight.
      assert applied.assigns[:remote_project_loading] == "/remote/requested/project"
      assert forged == {:noreply, requested}

      # A forged answer for the RIGHT value under an OLD sequence is dropped too:
      # the selection and its in-flight marker survive untouched.
      {:noreply, stale} =
        EvoDashWeb.ProjectsLive.Info.handle(
          {{:workspace_opened, seq - 1, remote_node, "/remote/requested/project"},
           {:ok, {:error, :not_found}}},
          requested
        )

      assert stale == requested
      assert stale.assigns[:remote_project_loading] == "/remote/requested/project"
      assert stale.assigns[:flash] == %{}

      # Drain the real resolver's answer so it cannot leak into the next test.
      assert_receive {{:workspace_opened, ^seq, ^remote_node, "/remote/requested/project"}, _},
                     async_wait_budget()
    end

    test "local render carries data-node-id=local on the dashboard root", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/projects")

      assert html =~ ~s(data-node-id="local")
    end
  end

  describe "directory picker" do
    # wx-based directory picker flow (EvoDash.DirectoryPicker + the
    # "directory_pick" event in projects_live.ex). These tests must NEVER
    # invoke real wx — a modal dialog would hang the suite on machines with a
    # display. Safety comes from: (a) the `enabled: false` flag set in
    # test_helper.exs (checked first in pick/2), (b) wx being pruned from the
    # test code path (real picker degrades to unavailable anyway), and (c) the
    # happy path using the injectable fake module.

    test "directory_pick on a remote node pushes unavailable without any picker involvement", %{
      conn: conn
    } do
      id = save_target!()

      start_supervised!(
        {EvoDashWeb.ProjectsLiveTest.ConnectionManager,
         {id, %{phase: :connected, node: "genesis_remote@127.0.0.1", last_error: nil}}}
      )

      {:ok, view, _html} = live(conn, "/projects?node=" <> id)

      # Proves the remote context is active — the remote branch short-circuits
      # and never touches the picker module (real or fake).
      assert assigns(view)[:current_node] == :"genesis_remote@127.0.0.1"

      render_hook(view, "directory_pick", %{picker_id: "project"})
      assert_push_event(view, "picker_result:project", %{unavailable: true}, async_wait_budget())
    end

    test "remote render never shows the browse button even when tauri is detected", %{
      conn: conn
    } do
      id = save_target!()

      start_supervised!(
        {EvoDashWeb.ProjectsLiveTest.ConnectionManager,
         {id, %{phase: :connected, node: "genesis_remote@127.0.0.1", last_error: nil}}}
      )

      {:ok, view, _html} = live(conn, "/projects?node=" <> id)

      # Tauri-shell detection is orthogonal to the node context: the desktop
      # app can view a remote node, but the native picker runs on the LOCAL
      # machine, so the open-path palette must hide its browse button (the
      # manual path input stays rendered).
      render_hook(view, "tauri_detected", %{"tauri" => true})
      render_click(view, "open_project_palette", %{})
      html = render_click(view, "palette_mode", %{"mode" => "open_path"})

      assert assigns(view)[:current_node] == :"genesis_remote@127.0.0.1"
      refute html =~ "project-path-browse-button"
      assert html =~ ~s(id="project-path-input")
    end

    test "directory_pick with the fake picker module pushes the picked path", %{conn: conn} do
      original = Application.get_env(:evo_dash, :directory_picker_module)
      Application.put_env(:evo_dash, :directory_picker_module, EvoDash.DirectoryPicker.Fake)

      on_exit(fn ->
        # Restore the prior config so other tests are unaffected.
        if original do
          Application.put_env(:evo_dash, :directory_picker_module, original)
        else
          Application.delete_env(:evo_dash, :directory_picker_module)
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/projects")

      # The fake sends its result synchronously during handle_event; the
      # handle_info-driven push is delivered to the client afterwards.
      render_hook(view, "directory_pick", %{picker_id: "foreign-repo"})

      assert_push_event(
        view,
        "picker_result:foreign-repo",
        %{path: "/fake/picked/dir"},
        async_wait_budget()
      )
    end
  end

  describe "file attach" do
    # Attach-file flow for the objective editor ("file_pick" event + the
    # "objective_file" picker id in projects_live.ex). Same picker machinery as
    # "directory picker", but in :file mode: the picked file's content is read
    # with EvoDash.AttachedFile and appended to the prompt. Uses the injectable
    # fake picker module, which delivers its result synchronously during
    # render_hook so handle_info runs and the pushed event arrives.

    setup do
      on_exit(fn ->
        # Clear the fake's per-test file result so it never leaks across tests.
        EvoDash.DirectoryPicker.Fake.reset()
      end)

      :ok
    end

    test "file_pick with the fake picker appends the file content to the prompt", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      original = Application.get_env(:evo_dash, :directory_picker_module)
      Application.put_env(:evo_dash, :directory_picker_module, EvoDash.DirectoryPicker.Fake)

      on_exit(fn ->
        # Restore the prior config so other tests are unaffected.
        if original do
          Application.put_env(:evo_dash, :directory_picker_module, original)
        else
          Application.delete_env(:evo_dash, :directory_picker_module)
        end
      end)

      file_path = Path.join(tmp_dir, "note.txt")
      File.write!(file_path, "Hello file content")

      EvoDash.DirectoryPicker.Fake.set_file_result({:ok, file_path})

      {:ok, view, _html} = live(conn, ~p"/projects")

      render_hook(view, "file_pick", %{picker_id: "objective_file", prompt: "my base prompt"})

      block = "\n\n---\n## Attached file: note.txt\n\nHello file content\n"
      expected = "my base prompt" <> block

      assert_push_event(
        view,
        "picker_result:objective_file",
        %{
          prompt: ^expected,
          block: ^block,
          attached: true,
          name: "note.txt"
        },
        # The push rides `{:directory_picker_result, ...}` -> `handle_info` ->
        # an off-process read in `EvoDash.TaskSupervisor`, so its 100 ms default
        # is a load assumption, never a correctness bound.
        async_wait_budget()
      )

      assert assigns(view)[:task_prompt] == expected
      # The snapshot base is consumed after the append, proving the snapshot
      # (not the stale @task_prompt) was used as the base.
      assert assigns(view)[:file_pick_bases] == %{}
    end

    test "file_pick with a missing file shows an error flash and keeps the prompt", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      original = Application.get_env(:evo_dash, :directory_picker_module)
      Application.put_env(:evo_dash, :directory_picker_module, EvoDash.DirectoryPicker.Fake)

      on_exit(fn ->
        # Restore the prior config so other tests are unaffected.
        if original do
          Application.put_env(:evo_dash, :directory_picker_module, original)
        else
          Application.delete_env(:evo_dash, :directory_picker_module)
        end
      end)

      missing = Path.join(tmp_dir, "missing.txt")

      EvoDash.DirectoryPicker.Fake.set_file_result({:ok, missing})

      {:ok, view, _html} = live(conn, ~p"/projects")
      before = assigns(view)[:task_prompt]

      render_hook(view, "file_pick", %{picker_id: "objective_file", prompt: "my base prompt"})
      assert_push_event(view, "picker_result:objective_file", %{error: true}, async_wait_budget())

      assert render(view) =~ "Failed to attach file"
      assert assigns(view)[:task_prompt] == before
    end

    test "file_pick cancelled leaves the prompt untouched", %{conn: conn} do
      original = Application.get_env(:evo_dash, :directory_picker_module)
      Application.put_env(:evo_dash, :directory_picker_module, EvoDash.DirectoryPicker.Fake)

      on_exit(fn ->
        # Restore the prior config so other tests are unaffected.
        if original do
          Application.put_env(:evo_dash, :directory_picker_module, original)
        else
          Application.delete_env(:evo_dash, :directory_picker_module)
        end
      end)

      EvoDash.DirectoryPicker.Fake.set_file_result(:cancelled)

      {:ok, view, _html} = live(conn, ~p"/projects")
      before = assigns(view)[:task_prompt]

      render_hook(view, "file_pick", %{picker_id: "objective_file", prompt: "my base prompt"})

      assert_push_event(
        view,
        "picker_result:objective_file",
        %{cancelled: true},
        async_wait_budget()
      )

      refute render(view) =~ "Failed to attach file"
      assert assigns(view)[:task_prompt] == before
    end

    test "file_pick unavailable pushes unavailable", %{conn: conn} do
      original = Application.get_env(:evo_dash, :directory_picker_module)
      Application.put_env(:evo_dash, :directory_picker_module, EvoDash.DirectoryPicker.Fake)

      on_exit(fn ->
        # Restore the prior config so other tests are unaffected.
        if original do
          Application.put_env(:evo_dash, :directory_picker_module, original)
        else
          Application.delete_env(:evo_dash, :directory_picker_module)
        end
      end)

      EvoDash.DirectoryPicker.Fake.set_file_result(:unavailable)

      {:ok, view, _html} = live(conn, ~p"/projects")

      render_hook(view, "file_pick", %{picker_id: "objective_file", prompt: "my base prompt"})

      assert_push_event(
        view,
        "picker_result:objective_file",
        %{unavailable: true},
        async_wait_budget()
      )
    end

    test "file_pick on a remote node pushes unavailable without any picker involvement", %{
      conn: conn
    } do
      id = save_target!()

      start_supervised!(
        {EvoDashWeb.ProjectsLiveTest.ConnectionManager,
         {id, %{phase: :connected, node: "genesis_remote@127.0.0.1", last_error: nil}}}
      )

      {:ok, view, _html} = live(conn, "/projects?node=" <> id)

      # Proves the remote context is active — the remote branch short-circuits
      # and never touches the picker module (real or fake).
      assert assigns(view)[:current_node] == :"genesis_remote@127.0.0.1"

      render_hook(view, "file_pick", %{picker_id: "objective_file", prompt: "my base prompt"})

      assert_push_event(
        view,
        "picker_result:objective_file",
        %{unavailable: true},
        async_wait_budget()
      )
    end

    test "file_pick_manual with a valid path appends the file content to the prompt", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      file_path = Path.join(tmp_dir, "manual-note.txt")
      File.write!(file_path, "Hello manual file")

      {:ok, view, _html} = live(conn, ~p"/projects")

      render_hook(view, "file_pick_manual", %{
        picker_id: "objective_file",
        path: file_path,
        prompt: "my base prompt"
      })

      block = "\n\n---\n## Attached file: manual-note.txt\n\nHello manual file\n"
      expected = "my base prompt" <> block

      assert_push_event(
        view,
        "picker_result:objective_file",
        %{
          prompt: ^expected,
          block: ^block,
          attached: true,
          name: "manual-note.txt"
        },
        async_wait_budget()
      )

      assert assigns(view)[:task_prompt] == expected
      # The snapshot base is consumed after the append, proving the snapshot
      # (not the stale @task_prompt) was used as the base.
      assert assigns(view)[:file_pick_bases] == %{}
    end

    test "file_pick_manual with an empty path pushes an error and keeps the prompt", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/projects")
      before = assigns(view)[:task_prompt]

      render_hook(view, "file_pick_manual", %{
        picker_id: "objective_file",
        path: "",
        prompt: "my base prompt"
      })

      assert_push_event(
        view,
        "picker_result:objective_file",
        %{
          error: true,
          reason: "Please enter a file path."
        },
        async_wait_budget()
      )

      assert render(view) =~ "Please enter a file path."
      assert assigns(view)[:task_prompt] == before
    end

    test "file_pick_manual with a nil path pushes an error without crashing", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/projects")
      before = assigns(view)[:task_prompt]

      render_hook(view, "file_pick_manual", %{
        picker_id: "objective_file",
        path: nil,
        prompt: "my base prompt"
      })

      assert_push_event(
        view,
        "picker_result:objective_file",
        %{
          error: true,
          reason: "Please enter a file path."
        },
        async_wait_budget()
      )

      assert assigns(view)[:task_prompt] == before
    end

    test "file_pick_manual with missing params pushes an error without crashing", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/projects")

      # No path and no picker_id at all — must not crash the LiveView (the
      # handler falls back to @attach_picker_id for the push channel).
      render_hook(view, "file_pick_manual", %{})
      assert_push_event(view, "picker_result:objective_file", %{error: true}, async_wait_budget())
    end

    test "file_pick_manual with a nonexistent file pushes an error and keeps the prompt", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      missing = Path.join(tmp_dir, "missing-manual.txt")

      {:ok, view, _html} = live(conn, ~p"/projects")
      before = assigns(view)[:task_prompt]

      render_hook(view, "file_pick_manual", %{
        picker_id: "objective_file",
        path: missing,
        prompt: "my base prompt"
      })

      assert_push_event(
        view,
        "picker_result:objective_file",
        %{
          error: true,
          reason: "File not found: " <> ^missing
        },
        async_wait_budget()
      )

      assert render(view) =~ "File not found"
      assert assigns(view)[:task_prompt] == before
    end

    # --- Staged image/audio attachment tests (binary attach flow) ---

    test "image pick stages a raw-bytes attachment and pushes the image channel", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      install_fake_picker!()

      png_path = Path.join(tmp_dir, "pic.png")
      png_bytes = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13>>
      File.write!(png_path, png_bytes)

      {:ok, view, _html} = live(conn, ~p"/projects")
      open_staging_project(view, tmp_dir)

      pick_staged(view, "objective_file_image", "image", png_path)

      assert_push_event(
        view,
        "picker_result:objective_file_image",
        %{
          attached: true,
          name: "pic.png",
          kind: "image"
        },
        # Every `picker_result:*` push is an ASYNC handshake: the fake picker
        # sends `{:directory_picker_result, ...}`, the page starts the read in
        # `EvoDash.TaskSupervisor` from its `handle_info`, and only that read's
        # result pushes. The 100 ms default is a load assumption.
        async_wait_budget()
      )

      # Staged entries are STRING-keyed maps; "data" holds the raw binary
      # (server-side only — never rendered, so reading the written bytes back
      # for the comparison is fine).
      assert assigns(view)[:staged_attachments] == [
               %{
                 "type" => "image",
                 "name" => "pic.png",
                 "media_type" => "image/png",
                 "data" => png_bytes
               }
             ]

      # The chip row now renders in the LiveView's re-rendered HTML — both
      # task_form call sites in projects_live.ex forward @staged_attachments.
      # Assert the chip appears with its metadata (basename + one remove
      # button); the raw "data" binary must never leak into the rendered HTML
      # regardless.
      html = render(view)
      doc = Floki.parse_document!(html)

      assert [row] = Floki.find(doc, "div#staged-attachments")
      assert Floki.text(row) =~ "pic.png"

      assert [
               {"button", _, _}
             ] =
               Floki.find(
                 doc,
                 ~s(div#staged-attachments button[phx-click="remove_staged_attachment"])
               )

      refute html =~ Base.encode64(png_bytes)
      refute html =~ png_bytes
    end

    test "audio pick stages symmetric to image on the audio channel", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      install_fake_picker!()

      mp3_path = Path.join(tmp_dir, "note.mp3")
      mp3_bytes = <<255, 251, 144, 64>>
      File.write!(mp3_path, mp3_bytes)

      {:ok, view, _html} = live(conn, ~p"/projects")
      open_staging_project(view, tmp_dir)

      pick_staged(view, "objective_file_audio", "audio", mp3_path)

      assert_push_event(
        view,
        "picker_result:objective_file_audio",
        %{
          attached: true,
          name: "note.mp3",
          kind: "audio"
        },
        async_wait_budget()
      )

      assert assigns(view)[:staged_attachments] == [
               %{
                 "type" => "audio",
                 "name" => "note.mp3",
                 "media_type" => "audio/mpeg",
                 "data" => mp3_bytes
               }
             ]

      # The staged chip row renders in the LiveView's re-rendered HTML (both
      # task_form call sites forward @staged_attachments): the audio chip shows
      # its basename + one remove button, and the raw bytes never leak.
      html = render(view)
      doc = Floki.parse_document!(html)

      assert [row] = Floki.find(doc, "div#staged-attachments")
      assert Floki.text(row) =~ "note.mp3"

      assert length(
               Floki.find(
                 doc,
                 ~s(div#staged-attachments button[phx-click="remove_staged_attachment"])
               )
             ) == 1

      refute html =~ mp3_bytes
    end

    test "remove_staged_attachment removes a staged attachment by index down to empty", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      install_fake_picker!()

      png_path = Path.join(tmp_dir, "pic.png")
      mp3_path = Path.join(tmp_dir, "note.mp3")
      mp3_bytes = <<255, 251, 144, 64>>
      File.write!(png_path, <<137, 80, 78, 71>>)
      File.write!(mp3_path, mp3_bytes)

      {:ok, view, _html} = live(conn, ~p"/projects")
      open_staging_project(view, tmp_dir)

      pick_staged(view, "objective_file_image", "image", png_path)

      assert_push_event(
        view,
        "picker_result:objective_file_image",
        %{attached: true},
        async_wait_budget()
      )

      pick_staged(view, "objective_file_audio", "audio", mp3_path)

      assert_push_event(
        view,
        "picker_result:objective_file_audio",
        %{attached: true},
        async_wait_budget()
      )

      assert length(assigns(view)[:staged_attachments]) == 2

      # Removing index 0 drops the image and keeps the audio.
      render_hook(view, "remove_staged_attachment", %{"index" => "0"})

      assert assigns(view)[:staged_attachments] == [
               %{
                 "type" => "audio",
                 "name" => "note.mp3",
                 "media_type" => "audio/mpeg",
                 "data" => mp3_bytes
               }
             ]

      # The chip row tracks removals in the LiveView's re-rendered HTML (both
      # task_form call sites forward @staged_attachments): after dropping the
      # image, only the audio chip remains.
      html = render(view)
      doc = Floki.parse_document!(html)

      assert [row] = Floki.find(doc, "div#staged-attachments")
      assert Floki.text(row) =~ "note.mp3"
      refute Floki.text(row) =~ "pic.png"

      # Removing the remaining index 0 empties the staged list.
      render_hook(view, "remove_staged_attachment", %{"index" => "0"})
      assert assigns(view)[:staged_attachments] == []

      # With nothing staged the whole chip row disappears from the HTML.
      refute render(view) =~ "staged-attachments"
      assert Floki.find(Floki.parse_document!(render(view)), "div#staged-attachments") == []
    end

    test "staging a 5th attachment is rejected by the per-task count cap", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      install_fake_picker!()

      png_path = Path.join(tmp_dir, "pic.png")
      File.write!(png_path, <<137, 80, 78, 71>>)

      {:ok, view, _html} = live(conn, ~p"/projects")

      # Four identical valid image picks reach the cap. Each pick's push is
      # consumed so the staged assign is settled before the next pick.
      for _ <- 1..4 do
        pick_staged(view, "objective_file_image", "image", png_path)

        assert_push_event(
          view,
          "picker_result:objective_file_image",
          %{attached: true},
          async_wait_budget()
        )
      end

      assert length(assigns(view)[:staged_attachments]) == 4

      # The count-cap check runs BEFORE the file is read, so a 5th pick fails
      # fast and the staged list stays at 4.
      pick_staged(view, "objective_file_image", "image", png_path)

      assert_push_event(
        view,
        "picker_result:objective_file_image",
        %{error: true},
        async_wait_budget()
      )

      assert render(view) =~ "Maximum of 4 attachments per task"
      assert length(assigns(view)[:staged_attachments]) == 4
    end

    test "image pick with an unsupported extension shows an error flash and stages nothing", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      install_fake_picker!()

      txt_path = Path.join(tmp_dir, "notes.txt")
      File.write!(txt_path, "plain text is not an image")

      {:ok, view, _html} = live(conn, ~p"/projects")

      pick_staged(view, "objective_file_image", "image", txt_path)

      assert_push_event(
        view,
        "picker_result:objective_file_image",
        %{error: true},
        async_wait_budget()
      )

      assert render(view) =~ "Unsupported file type for attachment: .txt"
      assert assigns(view)[:staged_attachments] == []
    end

    test "image pick with an oversized file shows an error flash and stages nothing", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      install_fake_picker!()

      big_path = Path.join(tmp_dir, "huge.png")
      # SPARSE file of the same logical size: the size cap is enforced on the
      # BYTES READ, so a 15 MiB+1 hole reads back as zeros — writing 15 MiB of
      # real bytes here only cost wall clock.
      {:ok, fd} = File.open(big_path, [:write, :binary])
      {:ok, _} = :file.position(fd, 15 * 1024 * 1024)
      :ok = IO.binwrite(fd, <<0>>)
      :ok = File.close(fd)
      assert File.stat!(big_path).size == 15 * 1024 * 1024 + 1

      {:ok, view, _html} = live(conn, ~p"/projects")

      pick_staged(view, "objective_file_image", "image", big_path)

      assert_push_event(
        view,
        "picker_result:objective_file_image",
        %{error: true},
        async_wait_budget()
      )

      assert render(view) =~ "File is too large (max 15 MiB)"
      assert assigns(view)[:staged_attachments] == []
    end

    test "file_pick_manual with kind image stages the file like the native pick", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      png_path = Path.join(tmp_dir, "pic.png")
      png_bytes = <<137, 80, 78, 71>>
      File.write!(png_path, png_bytes)

      {:ok, view, _html} = live(conn, ~p"/projects")
      open_staging_project(view, tmp_dir)

      # The manual fallback routes through the same handle_binary_attach_result
      # pipeline, so the push payload is identical to the native pick's.
      render_hook(view, "file_pick_manual", %{
        picker_id: "objective_file_image",
        path: png_path,
        prompt: "x",
        kind: "image"
      })

      assert_push_event(
        view,
        "picker_result:objective_file_image",
        %{
          attached: true,
          name: "pic.png",
          kind: "image"
        },
        # Every `picker_result:*` push is an ASYNC handshake: the fake picker
        # sends `{:directory_picker_result, ...}`, the page starts the read in
        # `EvoDash.TaskSupervisor` from its `handle_info`, and only that read's
        # result pushes. The 100 ms default is a load assumption.
        async_wait_budget()
      )

      assert assigns(view)[:staged_attachments] == [
               %{
                 "type" => "image",
                 "name" => "pic.png",
                 "media_type" => "image/png",
                 "data" => png_bytes
               }
             ]

      # The manual fallback routes through the same handle_binary_attach_result
      # pipeline, so the staged chip row renders in the LiveView's re-rendered
      # HTML too (both task_form call sites forward @staged_attachments).
      html = render(view)
      doc = Floki.parse_document!(html)

      assert [row] = Floki.find(doc, "div#staged-attachments")
      assert Floki.text(row) =~ "pic.png"

      assert length(
               Floki.find(
                 doc,
                 ~s(div#staged-attachments button[phx-click="remove_staged_attachment"])
               )
             ) == 1
    end

    test "image pick with a missing file shows the file-not-found error flash", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      install_fake_picker!()

      missing = Path.join(tmp_dir, "missing.png")

      {:ok, view, _html} = live(conn, ~p"/projects")

      pick_staged(view, "objective_file_image", "image", missing)

      assert_push_event(
        view,
        "picker_result:objective_file_image",
        %{error: true},
        async_wait_budget()
      )

      assert render(view) =~ "File not found:"
      assert assigns(view)[:staged_attachments] == []
    end
  end

  describe "custom agent selection" do
    setup do
      clear_projects()

      # The module-level set_onboarding_completed already activates a per-test
      # config-dir override, so agents.toml lands in a temp dir.
      {:ok, _agent} =
        EvoGit.CustomAgents.save(%{
          name: "Bug Hunter",
          prompt: "You hunt bugs in code.",
          id: "my-agent"
        })

      # Bust the ModelSelector persistent_term cache so the new file is seen.
      EvoGit.CustomAgents.reload()
      :ok
    end

    test "renders the agent select with Auto (recommended) + agent name", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      {:ok, view, _html} = live(conn, ~p"/projects")

      # No project open → controls row hidden; open one so the select renders.
      html = open_project!(view, tmp_dir)

      assert html =~ ~s(name="agent")
      assert html =~ "Auto (recommended)"
      assert html =~ "Bug Hunter"
    end

    test "select_agent updates the assign and marks the option selected", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      {:ok, view, _html} = live(conn, ~p"/projects")

      open_project!(view, tmp_dir)

      assert assigns(view)[:selected_agent_id] == nil

      html = render_change(view, "select_agent", %{"agent" => "my-agent"})

      assert assigns(view)[:selected_agent_id] == "my-agent"
      assert html =~ ~s(<option value="my-agent" selected)
    end

    test "renders the Custom Agent mode option", %{conn: conn, tmp_dir: tmp_dir} do
      {:ok, view, _html} = live(conn, ~p"/projects")

      open_project!(view, tmp_dir)

      # 4th mode option next to genesis_new / genesis_existing / evolve_simple.
      assert render(view) =~ "Custom Agent"
    end

    test "task_change to custom_agent auto-selects the first custom agent", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      {:ok, view, _html} = live(conn, ~p"/projects")

      open_project!(view, tmp_dir)
      # `selected_agent_id == "my-agent"` below needs `@custom_agents` to have
      # been seeded by the mount's async batch — await it, exactly like the
      # `evolve_simple` sibling.
      await_async_loads(view)

      assert assigns(view)[:selected_agent_id] == nil

      html = render_change(view, "task_change", %{"mode" => "custom_agent"})

      assert assigns(view)[:task_mode] == "custom_agent"
      assert assigns(view)[:selected_agent_id] == "my-agent"
      assert html =~ ~s(<option value="my-agent" selected)

      # The Auto option is hidden in custom mode (an agent MUST be chosen).
      refute html =~ "Auto (recommended)"
    end

    test "task_change to evolve_simple keeps the previously selected agent", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      {:ok, view, _html} = live(conn, ~p"/projects")

      open_project!(view, tmp_dir)
      await_async_loads(view)

      render_change(view, "select_agent", %{"agent" => "my-agent"})
      render_change(view, "task_change", %{"mode" => "evolve_simple"})

      assert assigns(view)[:task_mode] == "evolve_simple"
      assert assigns(view)[:selected_agent_id] == "my-agent"
    end

    test "custom_agent submit without a selected agent flashes an error and starts nothing", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      {:ok, view, _html} = live(conn, ~p"/projects")

      open_project!(view, tmp_dir)

      # Submit DIRECTLY (no task_change first — it would auto-select the first
      # agent) so the selected_agent_id assign is still nil.
      html =
        view
        |> element("#task-form")
        |> render_submit(%{
          prompt: "do it",
          mode: "custom_agent",
          node_path: "./nonexistent-dir"
        })

      assert html =~ "Custom Agent mode requires selecting a custom agent."
      refute html =~ "task started with ID:"
    end

    test "custom_agent mode persists/restores across form state", %{conn: conn, tmp_dir: tmp_dir} do
      {:ok, view, _html} = live(conn, ~p"/projects")

      open_project!(view, tmp_dir)

      # The draft/restore identity is the workspace POINT (`restore_state` gates
      # on the URL's `project`, i.e. the selection), so a raw OS path is
      # rejected by the gate.
      point = workspace_point_for(tmp_dir)

      # Simulate a sessionStorage restore on reload: the node gate passes and
      # the already-active project skips activate_project's mode re-detection,
      # so the persisted custom_agent choice survives.
      render_hook(view, "restore_state", %{
        "node" => "local",
        "task_mode" => "custom_agent",
        "selected_agent_id" => "my-agent",
        "project" => point
      })

      assert assigns(view)[:task_mode] == "custom_agent"
      assert assigns(view)[:selected_agent_id] == "my-agent"
    end
  end

  describe "task submit guards" do
    setup do
      clear_projects()
      :ok
    end

    test "repo mode submit without a project is still blocked", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/projects")

      refute has_element?(view, "#task-form")

      html =
        render_submit(view, "task_submit", %{
          "prompt" => "build me a thing",
          "mode" => "evolve_simple"
        })

      assert html =~ "No project selected. Please open a project first."
      refute html =~ "task started with ID:"
    end
  end

  describe "custom agents — none configured" do
    setup do
      clear_projects()
      :ok
    end

    test "agent select is absent", %{conn: conn, tmp_dir: tmp_dir} do
      {:ok, view, _html} = live(conn, ~p"/projects")

      html = open_project!(view, tmp_dir)

      refute html =~ ~s(name="agent")
      refute html =~ "Auto (recommended)"
    end
  end

  describe "node-aware provider/model picker" do
    setup do
      clear_projects()
      write_provider_profile_config()
      :ok
    end

    test "a pending remote target never borrows local providers or consumes its saved picker", %{
      conn: conn
    } do
      id = save_target!()

      start_supervised!(
        {EvoDashWeb.ProjectsLiveTest.ConnectionManager, {id, %{phase: :connecting, node: nil}}}
      )

      {:ok, view, _html} = live(conn, "/projects?node=" <> id)
      await_async_loads(view)

      assert assigns(view)[:remote?] == false
      assert assigns(view)[:current_node_id] == id
      assert assigns(view)[:model_selection] == nil
      assert assigns(view)[:provider_profiles] == []
      assert assigns(view)[:selected_model_spec] == nil

      saved = %{"provider_profile_id" => "remote-account", "model" => "remote-model"}
      render_hook(view, "restore_state", %{"node" => id, "model_spec" => saved})
      assert assigns(view)[:pending_model_selection] == saved

      # Even a current-generation local result cannot validate a remote restore
      # while the target is connecting. This must not consume or clear it.
      data = EvoDashWeb.ProjectsLive.Project.load_model_selection(node(), false)
      cur = assigns(view)

      send(
        view.pid,
        {:async_project_load, node(), id, cur[:active_project_path],
         %{
           model_selection: data,
           load_scope: %{seq: cur[:projects_load_seq], node_id: id, selection: saved}
         }}
      )

      assert assigns(view)[:pending_model_selection] == saved
      assert assigns(view)[:model_selection] == nil
      assert assigns(view)[:provider_profiles] == []
      assert assigns(view)[:selected_model_spec] == nil
    end

    test "an unreachable connected remote stays unavailable and preserves its saved selection", %{
      conn: conn
    } do
      id = save_target!()

      start_supervised!(
        {EvoDashWeb.ProjectsLiveTest.ConnectionManager,
         {id, %{phase: :connected, node: "genesis_remote@127.0.0.1", last_error: nil}}}
      )

      {:ok, view, _html} = live(conn, "/projects?node=" <> id)
      await_async_loads(view)

      # The fake node cannot answer :erpc. Its failed config read must not
      # silently fall back to account-a on the dashboard host.
      assert assigns(view)[:remote?] == true
      assert assigns(view)[:provider_profiles] == []
      assert assigns(view)[:model_selections] == []
      assert assigns(view)[:selected_model_spec] == nil
      assert assigns(view)[:model_selection] == nil
      assert assigns(view)[:model_selection_ready?] == false
      assert assigns(view)[:model_selection_error] != nil
      refute render(view) =~ "Auto (by rules)"

      saved = %{"provider_profile_id" => "remote-account", "model" => "remote-model"}
      render_hook(view, "restore_state", %{"node" => id, "model_spec" => saved})
      assert assigns(view)[:pending_model_selection] == saved
      assert assigns(view)[:selected_model_spec] == nil

      # A further failed read cannot consume the pending explicit choice or
      # turn it into Auto; only an owned, successful remote bundle can do that.
      cur = assigns(view)

      send(
        view.pid,
        {:async_project_load, cur[:current_node], id, cur[:active_project_path],
         %{
           model_selection: {:error, :unavailable},
           load_scope: %{seq: cur[:projects_load_seq], node_id: id, selection: saved}
         }}
      )

      assert assigns(view)[:pending_model_selection] == saved
      assert assigns(view)[:selected_model_spec] == nil
      assert assigns(view)[:model_selection_error] == :unavailable

      # Recovery must be owned by the genuine remote BEAM and target, not an
      # unstamped local bundle. The saved choice is consumed only on success.
      bundle =
        EvoDashWeb.ProjectsLive.Project.load_model_selection_from_config(
          %{
            llm: %{
              default_provider_profile: "remote-account",
              providers: [
                %{
                  "id" => "remote-account",
                  "provider" => "anthropic",
                  "default_model" => "remote-model",
                  "models" => [%{"model" => "remote-model"}]
                }
              ]
            }
          },
          false
        )

      send(
        view.pid,
        {:async_project_load, cur[:current_node], id, cur[:active_project_path],
         %{
           model_selection: bundle,
           load_scope: %{seq: cur[:projects_load_seq], node_id: id, selection: saved}
         }}
      )

      assert assigns(view)[:selected_model_spec] == saved
      assert assigns(view)[:pending_model_selection] == nil
      assert assigns(view)[:model_selection_scope] == {id, cur[:current_node]}
      assert assigns(view)[:model_selection_ready?] == true
      assert assigns(view)[:model_selection_error] == nil
      assert_push_event(view, "persist_model_selection", %{model_spec: ^saved, node: ^id})

      # A subsequent unavailable refresh must preserve the now-selected value
      # as well as the pending-restore value exercised above.
      send(
        view.pid,
        {:async_project_load, cur[:current_node], id, cur[:active_project_path],
         %{
           model_selection: {:error, :unavailable},
           load_scope: %{seq: cur[:projects_load_seq], node_id: id, selection: saved}
         }}
      )

      assert assigns(view)[:selected_model_spec] == saved
      assert assigns(view)[:model_selection_ready?] == false
      assert assigns(view)[:model_selection_error] == :unavailable
    end

    test "canonical picker events persist exact fields and restore only within their node", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      {:ok, view, _html} = live(conn, ~p"/projects")
      await_async_loads(view)
      open_project!(view, tmp_dir)
      await_async_loads(view)

      assert assigns(view)[:selected_model_spec] == %{
               "provider_profile_id" => "account-a",
               "model" => "claude-sonnet-5",
               "reasoning_effort" => "low"
             }

      render_change(view, "select_model", %{"model" => "claude-opus-5"})
      assert assigns(view)[:selected_model_spec]["reasoning_effort"] == "high"
      render_change(view, "select_reasoning_effort", %{"reasoning_effort" => "0"})

      spec = %{
        "provider_profile_id" => "account-a",
        "model" => "claude-opus-5",
        "reasoning_effort" => "low"
      }

      assert assigns(view)[:selected_model_spec] == spec

      assert_push_event(
        view,
        "persist_model_selection",
        %{model_spec: ^spec, node: "local"} = persisted
      )

      refute Map.has_key?(persisted, :selected_model_id)
      refute Map.has_key?(persisted, :model_selection)
      refute Map.has_key?(persisted, :provider_profiles)
      refute Map.has_key?(persisted, :api_key_env_var)

      # Invalid upstream/downstream values leave the current selection intact.
      for {event, params} <- [
            {"select_provider_profile", %{"provider_profile_id" => "missing"}},
            {"select_model", %{"model" => "missing"}},
            {"select_reasoning_effort", %{"reasoning_effort" => "99"}}
          ] do
        render_change(view, event, params)
        assert assigns(view)[:selected_model_spec] == spec
      end

      render_hook(view, "restore_state", %{"node" => "other-target", "model_spec" => %{}})
      assert assigns(view)[:selected_model_spec] == spec

      # Canonical state wins over a stale legacy id, including explicit Auto.
      render_hook(view, "restore_state", %{
        "node" => "local",
        "model_spec" => %{},
        "selected_model_id" => "account-a"
      })

      assert assigns(view)[:selected_model_spec] == %{}
      auto = %{}
      assert_push_event(view, "persist_model_selection", %{model_spec: ^auto, node: "local"})

      render_hook(view, "restore_state", %{"node" => "local", "model_spec" => spec})
      assert assigns(view)[:selected_model_spec] == spec
      assert_push_event(view, "persist_model_selection", %{model_spec: ^spec, node: "local"})

      # Node, target id, path and generation guards are exercised through the
      # mounted page's actual result handler, not direct socket mutations.
      cur = assigns(view)
      bundle = cur[:model_selection]
      scope = %{seq: cur[:projects_load_seq], node_id: nil, selection: spec}
      changed_bundle = Map.put(bundle, :config, %{})

      for {message_node, path, stamp} <- [
            {:"stale@127.0.0.1", tmp_dir, scope},
            {node(), tmp_dir, %{scope | node_id: "other-target"}},
            {node(), tmp_dir, %{scope | seq: scope.seq - 1}},
            {node(), tmp_dir <> "/stale", scope}
          ] do
        send(
          view.pid,
          {:async_project_load, message_node, nil, path,
           %{model_selection: changed_bundle, load_scope: stamp}}
        )

        assert assigns(view)[:model_selection] == bundle
        assert assigns(view)[:selected_model_spec] == spec
      end

      # A matching but delayed load also cannot undo a more recent Auto click.
      render_change(view, "select_provider_profile", %{"provider_profile_id" => ""})

      send(
        view.pid,
        {:async_project_load, node(), nil, tmp_dir, %{model_selection: bundle, load_scope: scope}}
      )

      assert assigns(view)[:selected_model_spec] == %{}
    end
  end

  describe "config-change driven model picker reload" do
    setup do
      clear_projects()
      :ok
    end

    # REGRESSION: a config written by Settings/CLI/MCP/another tab used to be
    # invisible to an already-mounted task form — the picker stayed in
    # "Loading models…" (`ready? == false` with no error) until a remount. The
    # page now subscribes to the core's `"config"` topic and re-runs the SAME
    # scoped batch, so the write reaches the live page.
    test "a config reload on the viewed node refreshes the picker without a remount", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      # The per-test isolated config dir holds NO provider profile yet: the
      # picker loads successfully but has nothing to offer.
      # `wb_task=1`: the composer owns the picker controls asserted below.
      {:ok, view, _html} = mount_project(conn, tmp_dir, %{wb_task: "1"})
      await_async_loads(view)

      assert assigns(view)[:model_selection_ready?] == true
      assert assigns(view)[:model_selection_error] == nil
      assert assigns(view)[:model_selections] == []
      assert assigns(view)[:provider_profiles] == []
      assert assigns(view)[:config_generation] == nil
      assert has_element?(view, "#task-model-setup")
      refute has_element?(view, "#model-selection-loading")

      # Write the account the way a Settings save does, then raise the SAME
      # event the core raises on a content-fingerprint change: the snapshot is
      # re-read from disk and `{:config_reloaded, node, dir, generation}` is
      # broadcast on `"config"` (the mount's read built snapshot generation 1).
      write_provider_profile_config()
      config_dir = EvoGit.Config.config_dir()
      assert %{generation: generation} = EvoGit.Config.Cache.reload()
      assert generation > 1

      # No remount: the broadcast alone re-runs the batch and re-renders.
      wait_assigns(view, fn assigns ->
        assigns[:config_generation] == {config_dir, generation}
      end)

      wait_assigns(view, fn assigns -> assigns[:model_selections] != [] end)

      assert [
               %{
                 provider_profile_id: "account-a",
                 provider: "anthropic",
                 model: "claude-sonnet-5"
               }
               | _
             ] = assigns(view)[:model_selections]

      assert [%{"id" => "account-a", "provider" => "anthropic"} | _] =
               assigns(view)[:provider_profiles]

      assert assigns(view)[:model_selection_ready?] == true
      assert assigns(view)[:model_selection_error] == nil
      assert assigns(view)[:model_selection_scope] == {nil, node()}

      # The launchable bundle the task form submits from now carries the new
      # account's inventory. The picker STATE stays the Auto snapshot the
      # mount reconciled to (there was no inventory to select from then) — a
      # refresh never overwrites a live selection.
      assert {:ok, bundle} = EvoDashWeb.ProjectsLive.ModelSelectionScope.bundle(assigns(view))
      assert [%{provider_profile_id: "account-a"} | _] = bundle.model_selections
      assert assigns(view)[:selected_model_spec] == %{}

      # The form left its "no model configured" state without a remount.
      refute has_element?(view, "#model-selection-loading")
      refute has_element?(view, "#task-model-setup")
      await_async_loads(view)
    end

    # The guards around the reload: a repeat/older generation, a foreign BEAM
    # node and a pending remote target must NOT pile up loads. Driven through
    # the public `handle_info/2` on a hand-built LOCAL socket so no other
    # mounted page can observe the message (the topic is globally broadcast, a
    # direct call is not), and proven structurally: a spawn ALWAYS bumps
    # `projects_load_seq` (and records `config_generation`), so an unchanged
    # socket is conclusive evidence that nothing was started.
    test "a config reload is ignored for a repeat or older generation and for another node" do
      config_dir = EvoGit.Config.config_dir()
      bundle = EvoDashWeb.ProjectsLive.Project.load_model_selection_from_config(%{}, false)

      test_pid = self()

      install_reporting_async_load_runner(fn ->
        if test_pid in (Process.get(:"$callers") || []) do
          send(test_pid, {:config_batch_ran, self()})
        end

        %{
          custom_agents: [],
          projects: [],
          terminal_ids: nil,
          auto_activate?: false,
          model_selection: bundle
        }
      end)

      # A load generation ALREADY in flight, taken from the same monotonic
      # counter the page allocates from: the assertion below then proves a
      # spawn happened (a fresh integer is strictly greater) without depending
      # on how many spawns earlier tests in this run happened to make.
      in_flight_seq = System.unique_integer([:positive, :monotonic])

      socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: nil,
          current_node: node(),
          current_node_id: nil,
          active_project_path: "/repo/a",
          remote?: false,
          projects: [],
          projects_load_seq: in_flight_seq,
          notified_task_ids_ready?: true,
          auto_activate_candidate?: false,
          config_generation: {config_dir, 4},
          model_selection: bundle,
          model_selection_scope: {nil, node()},
          model_selection_ready?: true,
          model_selection_error: nil,
          selected_model_spec: %{}
        },
        transport_pid: self()
      }

      for message <- [
            # A repeat of the generation already handled.
            {:config_reloaded, node(), config_dir, 4},
            # An older generation for the same dir.
            {:config_reloaded, node(), config_dir, 3},
            # A broadcast from another BEAM (a remote target's own config).
            {:config_reloaded, :"genesis_remote@127.0.0.1", config_dir, 5}
          ] do
        assert {:noreply, ^socket} = EvoDashWeb.ProjectsLive.handle_info(message, socket)
      end

      # A strictly NEWER generation spawns exactly one batch and records it, so
      # a repeat of that same generation can never spawn again.
      assert {:noreply, updated} =
               EvoDashWeb.ProjectsLive.handle_info(
                 {:config_reloaded, node(), config_dir, 5},
                 socket
               )

      assert updated.assigns.config_generation == {config_dir, 5}
      assert updated.assigns.projects_load_seq > socket.assigns.projects_load_seq
      assert updated.assigns.model_selection_ready? == false
      assert updated.assigns.model_selection_error == nil
      assert_receive :load_config_status, async_wait_budget()
      assert is_pid(await_view_batch(self()))

      assert_receive {:async_project_load, local, nil, "/repo/a",
                      %{load_scope: %{seq: seq, node_id: nil}}},
                     async_wait_budget()

      assert local == node()
      assert seq == updated.assigns.projects_load_seq
      assert_receive {:config_batch_ran, _task}, async_wait_budget()

      # The repeat of the accepted generation is dropped by the unchanged
      # `config_generation` — no second batch starts. (`^updated` above is the
      # conclusive witness; the refute is caller-scoped so another async
      # module's page sharing the seam can never make it flake.)
      assert {:noreply, ^updated} =
               EvoDashWeb.ProjectsLive.handle_info(
                 {:config_reloaded, node(), config_dir, 5},
                 updated
               )

      refute_received {:config_batch_ran, _task}
    end

    # A connecting/disconnected remote target (and an unresolved connection
    # gate) owns its own UX: a batch spawned then would be dropped by the
    # pending guard anyway, so the reload must not consume the saved picker.
    test "a pending remote target never lets the reload consume its saved picker" do
      config_dir = EvoGit.Config.config_dir()
      bundle = EvoDashWeb.ProjectsLive.Project.load_model_selection_from_config(%{}, false)

      socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: nil,
          current_node: node(),
          current_node_id: "target-a",
          remote_status: %{phase: :connecting},
          active_project_path: "/remote/repo",
          remote?: false,
          projects: [],
          projects_load_seq: 4,
          notified_task_ids_ready?: true,
          auto_activate_candidate?: false,
          config_generation: nil,
          model_selection: bundle,
          model_selection_scope: {nil, node()},
          model_selection_ready?: true,
          model_selection_error: nil,
          selected_model_spec: %{}
        },
        transport_pid: self()
      }

      assert {:noreply, ^socket} =
               EvoDashWeb.ProjectsLive.handle_info(
                 {:config_reloaded, node(), config_dir, 2},
                 socket
               )
    end

    # The retired `start_async(:workbench_project_selection)` registration is
    # GONE: a project activation is synchronous now (`ProjectFlow.activate/2`
    # from `handle_params/3`), so the page's ONE async batch belongs to the
    # activation's own `handle_params` run — it snapshots the POST-activation
    # selection, and a repeat navigation to the same point is not a new
    # generation (no second batch, no seq bump). Both halves are driven on a
    # REAL mounted page; `projects_load_seq` is the monotonic witness, because
    # `AsyncLoad.maybe_spawn/2` is its only writer.
    test "a project navigation spawns exactly one batch for its own activation and a repeat spawns none",
         %{
           conn: conn,
           tmp_dir: tmp_dir
         } do
      {:ok, view, _html} = live(conn, ~p"/projects")
      await_async_loads(view)

      path = Path.join(tmp_dir, "activation-batch")
      File.mkdir_p!(path)
      point = workspace_point_for(path)
      wait_for_projects(view, [point])
      await_async_loads(view)

      seq_before = assigns(view)[:projects_load_seq]

      render_click(view, "open_workspace", %{"point" => point})
      await_async_loads(view)

      # Exactly ONE new generation, and its load scope is the activation's own
      # POST-activation selection (the point, on the local node).
      seq_after = assigns(view)[:projects_load_seq]
      assert seq_after > seq_before
      assert assigns(view)[:active_project_path] == point
      assert assigns(view)[:model_selection_ready?] == true
      assert assigns(view)[:model_selection_scope] == {nil, node()}

      # A repeat navigation to the SAME point is not a new activation: the
      # guard on `prev_project_param`/node leaves the generation untouched.
      render_click(view, "open_workspace", %{"point" => point})
      assert assigns(view)[:projects_load_seq] == seq_after
      assert assigns(view)[:active_project_path] == point
    end
  end

  describe "GitHub issue integration" do
    # All three async GitHub runners (resolved from application env at spawn
    # time by EvoDashWeb.ProjectsLive.GitHub) are stubbed for every test in
    # this block so the real gh/git adapters are NEVER reachable — a project
    # activation without a stubbed :github_runner would shell out to git/gh.
    # Individual tests override the runners they exercise via
    # put_github_seams/1.

    setup do
      clear_projects()

      put_github_seams([])

      :ok
    end

    test "hides the GitHub button when the upstream check fails", %{conn: conn, tmp_dir: tmp_dir} do
      make_evolve_project(tmp_dir)
      test_pid = self()

      # A failing check: the owner publishes the failure as ABSENCE, so the
      # runner reports back to the test (proving the check DISPATCHED) before the
      # assertions look at the DOM.
      put_github_seams(
        github_runner: fn _node, path ->
          send(test_pid, {:github_detected, path})
          {:error, :no_github_upstream}
        end
      )

      {:ok, view, _html} = live(conn, ~p"/projects")
      open_project(view, tmp_dir)

      assert_receive {:github_detected, _path}, async_wait_budget()
      html = await_github_check(view)

      # The status resolved to :error — no GitHub button, no owner/repo text, no
      # modal and no error flash (absence is the state).
      refute has_element?(view, "#workbench-github-button")
      refute has_element?(view, "#github-issues-modal")
      refute html =~ "acme/widgets"
      refute html =~ "Could not load GitHub issues"
    end

    test "hides the GitHub button when gh is unavailable", %{conn: conn, tmp_dir: tmp_dir} do
      make_evolve_project(tmp_dir)

      # A resolved upstream with gh_available: false (exactly what the runner
      # answers when the gh CLI is missing) is treated as :error. The seam must
      # be installed BEFORE the activation that spawns the check — the owner
      # resolves it at spawn time.
      put_github_seams(
        github_runner: fn _node, _path ->
          {:ok, github_upstream_result(%{gh_available: false})}
        end
      )

      {:ok, view, _html} = live(conn, ~p"/projects")
      open_project(view, tmp_dir)

      html = await_github_check(view)

      refute has_element?(view, "#workbench-github-button")
      refute has_element?(view, "#github-issues-modal")
      refute html =~ "acme/widgets"
    end

    test "a workspace selection carries the resolved upstream but renders no Git pane to show it",
         %{
           conn: conn,
           tmp_dir: tmp_dir
         } do
      make_evolve_project(tmp_dir)
      put_github_seams(github_runner: ok_upstream_runner())

      {:ok, view, _html} = live(conn, ~p"/projects")
      open_project(view, tmp_dir)

      await_github_button(view)

      html = render(view)
      # The entry point is the ONE global owner mounted in the workbench top bar
      # (`EvoDashWeb.WorkbenchGitHub` inside `header.workbench-top`) — present on
      # every page, and carrying the resolved `owner/repo` the Git pane's footer
      # used to render. The page itself keeps NO GitHub state.
      assert has_element?(view, "#workbench-github-owner #workbench-github-button")
      assert has_element?(view, "#workbench-github-button.workbench-icon-button")
      assert has_element?(view, "#workbench-github-button .workbench-github-repo", "acme/widgets")
      assert has_element?(view, "#workbench-github-button svg")
      # The ONE `open_github_issues` control is the owner's own button: neither
      # the retired task-form toolbar button nor a Git pane footer carries it.
      assert [issues_control] =
               Floki.find(html |> Floki.parse_fragment!(), "[phx-click=open_github_issues]")

      assert Floki.attribute(issues_control, "id") == ["workbench-github-button"]
      # A workspace POINT owns no checkout, so the projects shell renders no
      # Source Control pane at all: the GitHub affordance lives in the top bar,
      # not in a Git pane footer, and `workbench_git_project` stays nil.
      assert Floki.find(html |> Floki.parse_fragment!(), "#workbench-git") == []
      refute has_element?(view, "#workbench-git-content")
      refute has_element?(view, "#workbench-git-content[data-workbench-git-scope]")
      refute has_element?(view, "#workbench-git-toggle")
    end

    test "opens the issues modal and renders the issue list", %{conn: conn, tmp_dir: tmp_dir} do
      make_evolve_project(tmp_dir)

      put_github_seams(
        github_runner: ok_upstream_runner(),
        github_issues_runner: fn _node, _path, _opts ->
          {:ok,
           [
             %{
               number: 42,
               title: "Fix the thing",
               state: "open",
               labels: ["bug"],
               url: "https://github.com/acme/widgets/issues/42",
               author: "octocat",
               created_at: "2026-08-01T10:00:00Z"
             }
           ]}
        end
      )

      {:ok, view, _html} = live(conn, ~p"/projects")
      open_project(view, tmp_dir)
      await_github_button(view)

      # Clicking the RENDERED entry point opens the modal (the owner's own
      # `open_github_issues` handler).
      html = view |> element("#workbench-github-button") |> render_click()

      # The modal opens immediately (loading state) while the list is fetched.
      assert html =~ "github-issues-modal"

      html = await_github_issues(view)

      # Issue number, title, state badge, label badge, author + created date,
      # and the external GitHub link.
      assert html =~ "#42"
      assert html =~ "Fix the thing"
      assert html =~ ~r/class="badge badge-sm shrink-0 badge-success">\s*Open\s*<\/span>/s
      assert html =~ ~s(class="badge badge-outline badge-xs">bug</span>)
      assert html =~ "https://github.com/acme/widgets/issues/42"
      assert html =~ "octocat"
      assert html =~ "2026-08-01"
      # State filter buttons (open/closed/all) render alongside the list.
      assert has_element?(view, "#github-issues-modal button[phx-value-state='open']", "Open")
      assert has_element?(view, "#github-issues-modal button[phx-value-state='closed']", "Closed")
      assert has_element?(view, "#github-issues-modal button[phx-value-state='all']", "All")
    end

    test "surfaces the gh CLI error message in the modal", %{conn: conn, tmp_dir: tmp_dir} do
      make_evolve_project(tmp_dir)

      put_github_seams(
        github_runner: ok_upstream_runner(),
        github_issues_runner: fn _node, _path, _opts ->
          {:error, {:gh, 1, "gh auth login required"}}
        end
      )

      {:ok, view, _html} = live(conn, ~p"/projects")
      open_project(view, tmp_dir)
      await_github_button(view)

      view |> element("#workbench-github-button") |> render_click()

      html = await_github_issues(view)

      assert html =~ "github-issues-modal"
      assert html =~ "gh auth login required"
    end

    test "shows the empty state when there are no open issues", %{conn: conn, tmp_dir: tmp_dir} do
      make_evolve_project(tmp_dir)

      put_github_seams(github_runner: ok_upstream_runner())

      {:ok, view, _html} = live(conn, ~p"/projects")
      open_project(view, tmp_dir)
      await_github_button(view)

      view |> element("#workbench-github-button") |> render_click()

      html = await_github_issues(view)

      assert html =~ "No open issues"
    end

    test "filtering re-fetches the issue list with the new state", %{conn: conn, tmp_dir: tmp_dir} do
      make_evolve_project(tmp_dir)

      test_pid = self()

      put_github_seams(
        github_runner: ok_upstream_runner(),
        github_issues_runner: fn _node, _path, opts ->
          state = Keyword.get(opts, :state)
          send(test_pid, {:issues_runner_opts, opts})

          {:ok,
           [
             %{
               number: 1,
               title: "Issue for #{state}",
               state: "open",
               labels: [],
               url: "https://github.com/acme/widgets/issues/1",
               author: "",
               created_at: "2026-01-01T00:00:00Z"
             }
           ]}
        end
      )

      {:ok, view, _html} = live(conn, ~p"/projects")
      open_project(view, tmp_dir)
      await_github_button(view)

      view |> element("#workbench-github-button") |> render_click()
      html = await_github_issues(view)

      # The default filter is "open" — the runner receives it as an opt.
      assert_receive {:issues_runner_opts, [state: "open"]}
      assert html =~ "Issue for open"

      # The modal's OWN filter button re-fetches with the new state.
      view
      |> element("#github-issues-modal button[phx-value-state='closed']")
      |> render_click()

      html =
        wait_for_github_dom(view, fn dom ->
          dom |> Floki.find("#github-issues-modal") |> Floki.text() =~ "Issue for closed"
        end)

      assert_receive {:issues_runner_opts, [state: "closed"]}, async_wait_budget()

      assert html =~ "Issue for closed"
      refute html =~ "Issue for open"
    end

    for {failure, reason, message} <- [
          {"CLI output", {:gh, 1, "HTTP 401: Bad credentials"}, "HTTP 401: Bad credentials"},
          {"gh unavailable", :gh_not_available,
           "Could not load GitHub issues. Make sure the GitHub CLI (gh) is installed and authenticated."}
        ] do
      test "Fix failure (#{failure}) surfaces the error inline and leaves Fix available", %{
        conn: conn,
        tmp_dir: tmp_dir
      } do
        make_evolve_project(tmp_dir)
        reason = unquote(Macro.escape(reason))

        put_github_seams(
          github_runner: ok_upstream_runner(),
          github_issues_runner: fn _node, _path, _opts ->
            {:ok,
             [
               %{
                 number: 7,
                 title: "Broken issue",
                 state: "open",
                 labels: [],
                 url: "https://github.com/acme/widgets/issues/7",
                 author: "",
                 created_at: "2026-01-01T00:00:00Z"
               }
             ]}
          end,
          github_issue_markdown_runner: fn _node, _path, _number -> {:error, reason} end
        )

        {:ok, view, _html} = live(conn, ~p"/projects")
        open_project(view, tmp_dir)
        await_github_button(view)

        view |> element("#workbench-github-button") |> render_click()
        await_github_issues(view)

        fix_button = "#github-issues-modal button[phx-value-number='7']"
        view |> element(fix_button) |> render_click()

        # The failure is an inline alert inside the still-open modal, not a
        # page flash. The same issue is ready to retry.
        alert_selector = "#github-issues-modal #github-fix-error[role='alert']"
        html = wait_for_github_dom(view, &(Floki.find(&1, alert_selector) != []))
        dom = Floki.parse_fragment!(html)

        assert [alert] = Floki.find(dom, alert_selector)
        assert alert |> Floki.text() |> String.trim() == unquote(message)
        assert [retry] = Floki.find(dom, fix_button)
        assert Floki.attribute(retry, "disabled") == []
        assert Floki.find(dom, "#flash-error") == []
      end
    end

    # The GitHub upstream identity is the SELECTION (a workspace's point), never
    # the repository path the answer names: the owner dispatches its check in the
    # selected workspace's PRIMARY MEMBER path while it guards the answer by its
    # own request scope, so the page's own answer lands by itself and a previous
    # selection's answer can never survive a switch.
    test "a workspace's upstream result names the primary member path and IS applied by its scope",
         %{conn: conn, tmp_dir: tmp_dir} do
      test_pid = self()
      make_evolve_project(tmp_dir)

      other_dir = tmp_dir <> "-other"
      File.mkdir_p!(other_dir)
      make_evolve_project(other_dir)
      on_exit(fn -> File.rm_rf(other_dir) end)

      issues = [
        %{
          number: 7,
          title: "Broken issue",
          state: "open",
          labels: [],
          url: "https://github.com/acme/widgets/issues/7",
          author: "",
          created_at: "2026-01-01T00:00:00Z"
        }
      ]

      put_github_seams(
        github_runner: fn _node, path ->
          # The second workspace's check is HELD in flight: the switch's own
          # reset (and never a stale `:ok` from the first workspace) is what the
          # test observes while it is pending.
          if path == other_dir do
            send(test_pid, {:github_check_blocked, path, self()})

            receive do
              :release_github_check -> {:error, :no_github_upstream}
            after
              async_wait_budget() -> raise "The second GitHub check was never released"
            end
          else
            send(test_pid, {:github_detected, path})
            {:ok, github_upstream_result()}
          end
        end,
        github_issues_runner: fn _node, path, _opts ->
          send(test_pid, {:issues_runner_path, path})
          {:ok, issues}
        end
      )

      {:ok, view, _html} = live(conn, ~p"/projects")
      open_project(view, tmp_dir)

      # Opening the path registered its workspace; its PRIMARY MEMBER is the
      # repository directory every gh call must run in (the workspace point is
      # the selection identity, not a checkout).
      assert {:ok, mounted_entry} = EvoDash.NodeContext.workspace_for_path(node(), tmp_dir)
      member_path = EvoDashWeb.ProjectsLive.Workspace.primary_path(mounted_entry)
      assert member_path == tmp_dir

      # (a) The check dispatched for the PRIMARY MEMBER path, never the point.
      assert_receive {:github_detected, ^member_path}, async_wait_budget()
      refute member_path =~ "vct:"

      # (b) That very answer IS applied by its scope: the owner renders the entry
      # point with the resolved owner/repo.
      await_github_button(view)
      assert has_element?(view, "#workbench-github-button .workbench-github-repo", "acme/widgets")

      # (d) The issue fetch follows the same identity: it runs in the PRIMARY
      # MEMBER's directory, never in the workspace point.
      view |> element("#workbench-github-button") |> render_click()

      assert_receive {:issues_runner_path, ^member_path}, async_wait_budget()
      refute member_path =~ "vct://"

      html = await_github_issues(view)
      assert html =~ "Broken issue"

      # (c) A result belonging to a DIFFERENT selection is not carried over: the
      # switch drops the first workspace's `:ok`, so while the second workspace's
      # check is still in flight NO GitHub button (and no stale owner/repo) is
      # rendered.
      other_point = open_workspace_point!(view, other_dir)
      render_click(view, "open_workspace", %{"point" => other_point})

      # The runner start acknowledges the switch. Draining async loads here
      # would wait on the very check this test is holding.
      assert_receive {:github_check_blocked, ^other_dir, blocked_check}, async_wait_budget()

      try do
        html = render(view)
        assert Floki.find(Floki.parse_fragment!(html), "#workbench-github-button") == []
        refute html =~ "acme/widgets"
        assert Process.alive?(blocked_check)
      after
        send(blocked_check, :release_github_check)
      end

      html = await_github_check(view)
      assert Floki.find(Floki.parse_fragment!(html), "#workbench-github-button") == []
      refute html =~ "acme/widgets"
    end

    # A workspace project's GitHub upstream is detected in its PRIMARY MEMBER
    # repository — an OS path. A `vct:` point is the selection identity, never a
    # checkout, so it must never reach the `gh` seam.
    test "a workspace's GitHub button comes from its primary member's OS path",
         %{conn: conn, tmp_dir: tmp_dir} do
      test_pid = self()
      make_evolve_project(tmp_dir)

      put_github_seams(
        github_runner: fn _node, path ->
          send(test_pid, {:github_detected, path})
          {:ok, github_upstream_result()}
        end
      )

      {:ok, view, _html} = live(conn, ~p"/projects")
      open_project(view, tmp_dir)

      assert {:ok, entry} = EvoDash.NodeContext.workspace_for_path(node(), tmp_dir)
      primary_path = EvoDashWeb.ProjectsLive.Workspace.primary_path(entry)
      assert primary_path == tmp_dir
      assert entry.point != primary_path

      # The seam RECEIVES the primary member's OS path.
      assert_receive {:github_detected, ^primary_path}, async_wait_budget()
      refute primary_path =~ "vct:"

      # ... and the resolved upstream renders the entry point with owner/repo.
      await_github_button(view)
      assert has_element?(view, "#workbench-github-button .workbench-github-repo", "acme/widgets")
    end

    # The DEFAULT seam answers `{:error, :no_github_upstream}` — a workspace whose
    # primary member has no GitHub remote. Absence is the state: the owner
    # renders no affordance and no error/flash.
    test "a workspace whose primary member has no GitHub remote renders no affordance",
         %{conn: conn, tmp_dir: tmp_dir} do
      make_evolve_project(tmp_dir)

      {:ok, view, _html} = live(conn, ~p"/projects")
      open_project(view, tmp_dir)

      html = await_github_check(view)

      refute has_element?(view, "#workbench-github-button")
      refute has_element?(view, "#github-issues-modal")
      refute html =~ "acme/widgets"
      refute html =~ "Could not load GitHub issues"
      refute has_element?(view, "#flash-error")
    end

    # A plain REPOSITORY project (the selection IS an OS path, not a workspace
    # point) keeps today's behaviour: detection runs in that path and the
    # resolved upstream renders the same entry point.
    test "a plain repository project keeps the GitHub button on a resolved upstream",
         %{conn: conn, tmp_dir: tmp_dir} do
      make_evolve_project(tmp_dir)
      put_github_seams(github_runner: ok_upstream_runner())

      {:ok, view, _html} = live(conn, "/projects?" <> URI.encode_query(%{"project" => tmp_dir}))
      await_async_loads(view)

      await_github_button(view)
      assert has_element?(view, "#workbench-github-button .workbench-github-repo", "acme/widgets")
    end
  end

  # Speed ↔ quality capsule control — the 3-step control on the task form's
  # bottom toolbar (#mode-speed-capsule, component-side markup contract is
  # covered in task_form_components_test.exs). Projectslive owns the assign
  # (@quality_level, default "balanced"), the whitelisted select_quality_level
  # event, and the submit threading: do_task_submit/4 adds the :quality_level
  # task opt ONLY for "fast"/"high_quality" — "balanced" (the default) adds NO
  # key, so the untouched case keeps the task opts byte-identical to before.
  describe "speed ↔ quality control" do
    setup do
      clear_projects()
      :ok
    end

    test "select_quality_level updates the assign and moves the active step", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      {:ok, view, _html} = live(conn, ~p"/projects")

      html = open_project!(view, tmp_dir)

      # Default state: the middle (balanced) step is the active one.
      assert assigns(view)[:quality_level] == "balanced"
      assert quality_step_active?(html, "balanced")
      refute quality_step_active?(html, "fast")
      refute quality_step_active?(html, "high_quality")

      # Clicking the fast step (via its element → phx-value-level="fast") moves
      # the selection and the highlight.
      html = view |> element("#quality-level-fast") |> render_click()

      assert assigns(view)[:quality_level] == "fast"
      assert quality_step_active?(html, "fast")
      refute quality_step_active?(html, "balanced")

      # …and the high-quality step likewise. (The return-to-balanced cycle is
      # covered by the default-state assertion above plus the component-level
      # step tests in task_form_components_test.exs.)
      html = view |> element("#quality-level-high_quality") |> render_click()

      assert assigns(view)[:quality_level] == "high_quality"
      assert quality_step_active?(html, "high_quality")
      refute quality_step_active?(html, "fast")
    end

    test "an unknown level is ignored and the selection is unchanged", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      {:ok, view, _html} = live(conn, ~p"/projects")

      open_project!(view, tmp_dir)

      render_click(view, "select_quality_level", %{"level" => "fast"})
      assert assigns(view)[:quality_level] == "fast"

      # Not a whitelisted level → the catch-all clause returns the socket
      # unchanged (the current selection stays "fast").
      render_click(view, "select_quality_level", %{"level" => "bogus"})
      assert assigns(view)[:quality_level] == "fast"

      # A missing level param is likewise a no-op.
      render_click(view, "select_quality_level", %{})
      assert assigns(view)[:quality_level] == "fast"
    end

    # Both non-default levels thread their STRING into the task opts on ONE
    # mount (formerly one test per level — byte-identical apart from the value).
  end

  # Persist agent state (default ON) — the Task Options tab toggle
  # (#persist-agent-state-toggle). The checkbox carries NO name/form
  # association, so the assign is the single source of truth: a click that
  # leaves it CHECKED sends %{"value" => "true"}, an UNCHECKED click omits the
  # key entirely. The submit threading itself lives in `LaunchOptions` and is
  # asserted by the real launches in the sync module.
  describe "persist agent state toggle" do
    setup do
      clear_projects()
      :ok
    end

    test "the assign defaults to true on mount", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/projects")

      assert assigns(view)[:persist_agent_state?] == true
    end

    test "a click that unchecks it clears the assign, a value=true click sets it", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/projects")

      # Unchecked semantics: no "value" key in the params.
      render_click(view, "toggle_persist_agent_state", %{})
      assert assigns(view)[:persist_agent_state?] == false

      render_click(view, "toggle_persist_agent_state", %{"value" => "true"})
      assert assigns(view)[:persist_agent_state?] == true
    end

    test "restore_state applies an explicit false and leaves the default alone without the key",
         %{
           conn: conn
         } do
      {:ok, view, _html} = live(conn, ~p"/projects")

      # No persisted key → the mount-time default (ON) stays.
      render_change(view, "restore_state", %{"task_prompt" => "hello"})
      assert assigns(view)[:persist_agent_state?] == true

      render_change(view, "restore_state", %{"persist_agent_state?" => "false"})
      assert assigns(view)[:persist_agent_state?] == false
    end
  end
end

# ---------------------------------------------------------------------------
# Project overview step (the surface between selecting a project and the
# composer) — `EvoDashWeb.ProjectsLive.Overview`.
# ---------------------------------------------------------------------------
defmodule EvoDashWeb.ProjectsLiveOverviewTest do
  @moduledoc """
  Pins the PROJECT OVERVIEW step the Projects page shows before the task
  composer (`EvoDashWeb.ProjectsLive.Overview`): scope identity, the two entry
  points (New task -> composer, Chat with Assistant), the `wb_task=1` bypass,
  the restored-draft rule, workspace framing/member selection, the remote
  (viewed) node case and the recent-activity block.

  `async: true`: every test isolates its own XDG config dir, its own VCT
  registry (`EvoDash.Test.IsolatedVCT`) and temp repo, and deletes its own task
  rows, so no concurrent module sees a live fixture here.
  """

  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import EvoDashWeb.ProjectsLiveTest.Helpers

  alias EvoDashWeb.ProjectsLive.Overview
  alias EvoDashWeb.ProjectsLive.TaskSubmit
  alias EvoGit.VCT

  setup [:setup_temp_dir, :set_onboarding_completed, :reset_active_tasks_hub]

  # The git fixture TEMPLATE is module-owned (`install_owned_git_template/1`)
  # rather than the suite's shared `:persistent_term` slot: this module runs
  # CONCURRENTLY with the two modules that share that slot and erase it between
  # them (a third concurrent module lost the key mid-run). The template rides
  # the test context; `repo!/1` hands it to the shared `make_git_repo!/2`.
  setup_all [:install_owned_git_template]

  setup %{git_template: git_template} do
    Process.put(:overview_git_template, git_template)
    :ok
  end

  describe "overview renders the selected project" do
    test "replaces the composer and carries the workspace scope identity", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      path = repo!(Path.join(tmp_dir, "overview-scope"))
      point = workspace_point_for(path)
      view = open_overview!(conn, path)
      assert has_element?(view, "#workbench-project-overview")
      # A project IS a workspace: the selection resolves to its workspace POINT,
      # so the overview frames it as a workspace (it owns no OS checkout).
      assert has_element?(view, ~s(#workbench-project-overview[data-overview-kind="workspace"]))

      assert has_element?(
               view,
               ~s(h1#overview-title[data-overview-name="#{Path.basename(path)}"])
             )

      assert has_element?(view, "[data-overview-point]", point)
      refute has_element?(view, "[data-overview-path]")
      assert has_element?(view, "[data-overview-node]", "Local")
      assert has_element?(view, "[data-overview-head]", "Managed per member repository")
      # The composer is an explicit step now, never the landing surface.
      refute has_element?(view, "#workbench-task-composer")
      refute has_element?(view, "#task-launch-button")
    end

    test "New task moves the page into the composer", %{conn: conn, tmp_dir: tmp_dir} do
      path = repo!(Path.join(tmp_dir, "overview-new-task"))
      view = open_overview!(conn, path)

      assert has_element?(view, "button#overview-new-task")
      render_click(view, "compose_task", %{})

      assert has_element?(view, "#workbench-task-composer")
      assert has_element?(view, "button#task-launch-button")
      refute has_element?(view, "#workbench-project-overview")
      assert assigns(view).compose_task? == true

      # The URL carries the explicit composer step; assert the PARAMS so the
      # test is tolerant of encoding/ordering choices.
      query = view |> assert_patch() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      # The workspace POINT is the selection identity the URL carries.
      assert query["project"] == workspace_point_for(path)
      assert query["wb_task"] == "1"
    end

    test "wb_task=1 mounts straight into the composer", %{conn: conn, tmp_dir: tmp_dir} do
      path = repo!(Path.join(tmp_dir, "overview-wb-task"))

      {:ok, view, _html} = mount_project(conn, path, %{wb_task: "1"})

      assert has_element?(view, "#workbench-task-composer")
      refute has_element?(view, "#workbench-project-overview")
    end

    test "a restored draft lands in the composer, not on the overview", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      path = repo!(Path.join(tmp_dir, "overview-restored-draft"))
      point = workspace_point_for(path)
      view = open_overview!(conn, path)

      assert has_element?(view, "#workbench-project-overview")

      # The draft identity is the workspace POINT (the URL's selection), so a
      # raw OS path would be dropped by the restore gate.
      render_click(view, "restore_state", %{
        "task_prompt" => "carry on with the saved objective",
        "node" => "local",
        "project" => point
      })

      assert has_element?(view, "#workbench-task-composer")
      refute has_element?(view, "#workbench-project-overview")
    end
  end

  describe "workspace scope" do
    test "frames the workspace by its point and lists its members",
         %{conn: conn, tmp_dir: tmp_dir} do
      first = seed_member!(tmp_dir, unique("overview-ws-first"))
      second = seed_member!(tmp_dir, unique("overview-ws-second"))

      workspace =
        seed_workspace!(
          unique("overview-workspace"),
          [member_ref(first), member_ref(second)],
          "overview workspace"
        )

      {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: workspace.point}}")
      wait_for_workspace(view, workspace.point)
      assert has_element?(view, "#workbench-project-overview")
      assert has_element?(view, ~s(#workbench-project-overview[data-overview-kind="workspace"]))
      assert has_element?(view, "[data-overview-point]", workspace.point)
      assert has_element?(view, ~s(#overview-title[data-overview-name="#{workspace.name}"]))
      # A workspace owns no OS checkout: the Path row is not rendered and the
      # git identity is delegated to its members.
      refute has_element?(view, "[data-overview-path]")
      assert has_element?(view, "[data-overview-head]", "Managed per member repository")
      # The POINT is the execution target — no member is ever substituted, so
      # the member-selection form is gone entirely.
      refute has_element?(view, "select#overview-member-select")
      refute has_element?(view, "[data-overview-execution-member]")
      refute has_element?(view, "#overview-member-form")
      # Every RESOLVED member keeps its own row. The retired "Open member
      # project" button (a `phx-click="overview_open_member"` affordance) no
      # longer exists in the overview, so the rows are read-only identity.
      assert [_, _] = Floki.find(Floki.parse_document!(render(view)), "li[data-overview-member]")
      assert has_element?(view, "[data-overview-member]", first.path)
      assert has_element?(view, "[data-overview-member]", second.path)
      refute has_element?(view, "button[phx-click=overview_open_member]")
      scope = Overview.scope(assigns(view))
      assert scope.kind == :workspace
      assert scope.path == nil
      assert scope.point == workspace.point
      assert scope.exec_path == workspace.point
      assert scope.available? == true
    end

    test "a workspace with no resolvable member keeps its point but refuses to launch",
         %{conn: conn} do
      # A real provider profile BEFORE the mount: the composer's launch bundle
      # is read by the mount-time batch, so the launch decision is about the
      # MEMBER ROSTER, not a missing model.
      write_provider_profile_config()
      point_registry_at_test_config!()
      ghost_point = unique("vct:///projects/overview-ghost")
      ghost = %{"point" => ghost_point, "path" => nil}
      workspace = seed_workspace!(unique("overview-empty-workspace"), [ghost], "empty workspace")
      {:ok, view, _html} = live(conn, ~p"/projects?#{%{project: workspace.point}}")
      wait_for_workspace(view, workspace.point)
      assert has_element?(view, "#workbench-project-overview")
      assert has_element?(view, ~s(#workbench-project-overview[data-overview-kind="workspace"]))
      assert has_element?(view, "[data-overview-point]", workspace.point)
      # The zero-member note is a neutral STATUS, never an error.
      assert has_element?(view, "#overview-no-members[role=status]")
      # The stored missing ref is ALWAYS rendered as a `data-overview-missing`
      # row, even when every member is unresolved: this workspace stores exactly
      # one ghost ref whose point never resolves, so its point text is listed.
      assert has_element?(view, "[data-overview-missing]", ghost_point)
      refute has_element?(view, "[data-overview-member-option]")
      # A loaded workspace with no resolved member BLOCKS launch: the overview
      # disables the composer entry point and points at Add a repository in the
      # empty state instead.
      assert has_element?(view, "button#overview-new-task[disabled]")
      assert has_element?(view, "button#overview-add-repository", "Add a repository")
      # The POINT is still an execution path, so the composer remains reachable
      # by driving the server event directly (a disabled DOM button cannot
      # patch on its own).
      render_click(view, "compose_task")
      assert_patch(view, ~p"/projects?#{%{project: workspace.point, wb_task: "1"}}")
      assert has_element?(view, "#workbench-task-composer")
      # ...but the dashboard's submit boundary REFUSES an empty workspace: the
      # composer carries the roster note and disables the launch button.
      # A zero-member workspace still opens its composer, because the point IS
      # the execution target; the launch affordance itself is gated by
      # `Workspace.launch_blocked?/1`.
      assert has_element?(view, "#task-form-no-members")
      refute has_element?(view, "#task-form-workspace-members:not([hidden])")
      assert has_element?(view, "#task-launch-button[disabled]")
      refute has_element?(view, "#workbench-project-overview")

      # The empty-state CTA flips the PAGE-owned disclosure state, and the
      # disclosure now FOLLOWS that assign (it used to ignore `open` entirely).
      assert has_element?(view, "button#task-form-add-repository", "Add a repository")
      refute has_element?(view, "details#workbench-task-settings[open]")

      view |> element("button#task-form-add-repository") |> render_click()

      assert assigns(view)[:show_project_settings] == true
      assert has_element?(view, "details#workbench-task-settings[open]")

      # An unrelated re-render while the panel is open keeps it open: the page
      # state (synced from the summary click/CTA) owns `open`, not a one-shot
      # DOM flip.
      view |> element("#task-options #persist-agent-state-toggle") |> render_click()
      assert has_element?(view, "details#workbench-task-settings[open]")
      assert assigns(view)[:compose_task?] == true
      # The capsule renders every mode stop (the retired client-side
      # virtual-node disable + `#mode-capsule-virtual-node-hint` no longer
      # exist); evolve is the settled default and the SERVER settles a forged
      # genesis choice below.
      assert has_element?(view, "#mode-speed-capsule #mode-option-genesis_new")
      assert has_element?(view, "#mode-speed-capsule #mode-option-genesis_existing")
      refute has_element?(view, "#mode-speed-capsule #mode-capsule-virtual-node-hint")

      assert has_element?(
               view,
               "#mode-speed-capsule #mode-option-evolve_simple.capsule-item-active"
             )

      assert assigns(view)[:task_mode] == "evolve_simple"
      # A forged/restored genesis mode can never select a genesis task for the
      # point: the server settles it on evolve/simple.
      render_click(view, "task_change", %{"mode" => "genesis_new"})
      assert assigns(view)[:task_mode] == "evolve_simple"
      # The submit boundary REFUSES the empty workspace before admission.
      assert {:error, :no_resolved_members} =
               TaskSubmit.build_opts(
                 "walk the workspace",
                 :evolve,
                 "simple",
                 workspace.point,
                 %{},
                 assigns(view)
               )

      # A genesis request for the same point still settles on evolve/simple (the
      # mode settle is independent of the member guard).
      assert TaskSubmit.settle(TaskSubmit.mode("genesis_new"), workspace.point) ==
               {:evolve, "simple"}

      # The REAL rendered submit is refused with the launch-refusal flash and
      # starts nothing.
      html =
        view
        |> element("#task-form")
        |> render_submit(%{
          prompt: "walk the workspace",
          mode: "genesis_new",
          node_path: "./nonexistent-dir"
        })

      assert html =~ "This project has no repository yet"
      refute html =~ "task started with ID:"

      refute Enum.any?(EvoGit.TaskRegistry.list_tasks(), fn task ->
               Map.new(task.opts)[:vct_point] == workspace.point
             end)
    end
  end

  describe "remote URL-driven project activation — tilde expansion" do
    test "a remote ?project= tilde path expands on the REMOTE node, never via the local HOME", %{
      tmp_dir: tmp_dir
    } do
      remote_home = "/remote/home/#{Path.basename(tmp_dir)}/remote-proj"
      {id, remote_node} = install_remote_target!()
      test_pid = self()

      # Resolved at CALL time through the chain-scoped `EvoDash.Seam.get/2`, so
      # the fake reaches exactly this test's supervised resolution task. Match
      # the target identity and the RAW input exactly: a local `Path.expand/1`
      # would have rewritten `~/remote-proj` against THIS host's HOME before the
      # seam could see it.
      EvoDash.Test.Seam.put(:remote_path_expand_runner, fn ^remote_node, "~/remote-proj" ->
        send(test_pid, {:remote_path_expanded, remote_node, "~/remote-proj"})
        {:ok, remote_home}
      end)

      # The URL-driven request is the page's OWN entry point
      # (`ProjectFlow.open_project/2` → `request_open/3`), driven on the socket
      # a remote mount produces.
      requested =
        EvoDashWeb.ProjectsLive.ProjectFlow.open_project(
          project_socket(%{current_node: remote_node, current_node_id: id, remote?: true}),
          %{"path" => "~/remote-proj"}
        )

      assert_receive {:remote_path_expanded, ^remote_node, "~/remote-proj"},
                     async_wait_budget()

      # The in-flight marker and the `{:workspace_opened, …}` value tag carry
      # the RAW request — the tilde expansion happens INSIDE the off-process
      # resolver (`WorkspaceEdit.resolve_open/2` →
      # `normalize_remote_project_path/2`), so the page never sees the expanded
      # path before the answer lands. What matters here is that the local HOME
      # never enters the value and the expander ran on the REMOTE node.
      assert requested.assigns[:remote_project_loading] == "~/remote-proj"
      refute requested.assigns[:remote_project_loading] =~ System.user_home()
      seq = requested.assigns[:workspace_open_seq]

      # The expansion happened on the REMOTE node; the `dir?` validation that
      # follows is a real `:erpc` on a fake node, so the open is refused instead
      # of activating a path this host invented.
      assert_receive {{:workspace_opened, ^seq, ^remote_node, "~/remote-proj"}, answer},
                     async_wait_budget()

      assert {:ok, {:error, _reason}} = answer

      # The refusal is FLASHED and the raw value is never activated as a
      # selection: no `~/remote-proj` selection, no invented workspace point,
      # and no `remote_home` link this dashboard made up.
      applied = apply_workspace_opened(requested, answer)
      assert is_binary(applied.assigns.flash["error"])
      assert is_nil(applied.assigns[:remote_project_loading])
      assert is_nil(applied.assigns[:workspace_open_requested])
      assert is_nil(applied.assigns[:active_project])
      assert is_nil(applied.assigns[:active_project_path])
      assert is_nil(applied.redirected)
      refute Enum.any?(EvoGit.VCT.projects(), &(&1.path == remote_home))
    end
  end

  describe "remote (viewed) node" do
    test "a remote ?project= the daemon cannot resolve never activates and never reaches the composer",
         %{tmp_dir: tmp_dir} do
      remote_path = "/remote/projects/#{Path.basename(tmp_dir)}-unresolvable"
      {id, remote_node} = install_remote_target!()

      requested =
        EvoDashWeb.ProjectsLive.ProjectFlow.open_project(
          project_socket(%{current_node: remote_node, current_node_id: id, remote?: true}),
          %{"path" => remote_path}
        )

      # A remote workspace open resolves ON the remote node
      # (`WorkspaceEdit.resolve_open/2` → `workspace_for_path/2` + `dir?/2`); an
      # unreachable daemon cannot validate the path, so the resolution is
      # refused and the page keeps no selection.
      seq = requested.assigns[:workspace_open_seq]

      assert_receive {{:workspace_opened, ^seq, ^remote_node, ^remote_path}, answer},
                     async_wait_budget()

      assert {:ok, {:error, _reason}} = answer

      # The refusal is FLASHED, the in-flight marker clears and NO selection is
      # made — neither the unresolved remote path nor an invented point.
      applied = apply_workspace_opened(requested, answer)
      assert is_binary(applied.assigns.flash["error"])
      assert is_nil(applied.assigns[:remote_project_loading])
      assert is_nil(applied.assigns[:workspace_open_requested])
      assert is_nil(applied.assigns[:active_project])
      assert is_nil(applied.assigns[:active_project_path])
      assert is_nil(applied.redirected)
      # The failed resolution never registered the path on THIS dashboard.
      refute Enum.any?(EvoGit.VCT.projects(), &(&1.path == remote_path))
    end

    # A REMOTE (viewed) node renders the project OVERVIEW and never drops into
    # the composer. The assigns are driven at the page boundary — exactly what
    # `handle_params/3` leaves for a CONNECTED remote target while its raw path
    # is the selection (`ProjectFlow.activate/2`) — and the OVERVIEW surface is
    # rendered from those assigns.
    test "renders the overview in the remote context and never in the composer" do
      remote_path = "/remote/projects/remote-overview"
      remote_node = :"genesis_remote@127.0.0.1"
      id = "remote-overview-target"

      activated =
        EvoDashWeb.ProjectsLive.ProjectFlow.activate(
          project_socket(%{
            current_node: remote_node,
            current_node_id: id,
            remote?: true,
            remote_status: %{phase: :connected}
          }),
          remote_path
        )

      assert activated.assigns.active_project_path == remote_path
      assert activated.assigns.active_project.path == nil

      # The overview OWNS the surface; the composer does not.
      assert Overview.visible?(activated.assigns)
      refute Overview.compose_task?(activated.assigns)
      assert Overview.scope(activated.assigns).kind == :project

      html = render_component(&Overview.overview/1, page: activated.assigns)

      assert html =~ ~s(id="workbench-project-overview")
      assert html =~ ~s(data-overview-kind="project")
      # The remote path and the viewed NODE are what the overview shows.
      assert html =~ remote_path
      assert html =~ ~s(data-overview-path)
      assert html =~ ~s(data-overview-node)
      assert html =~ id
      # Both entry points, and no composer markup at all.
      assert html =~ ~s(id="overview-new-task")
      refute html =~ ~s(id="workbench-task-composer")
      refute html =~ ~s(id="task-launch-button")
    end
  end

  describe "recent activity" do
    test "shows a project task with an honest status", %{conn: conn, tmp_dir: tmp_dir} do
      path = repo!(Path.join(tmp_dir, "overview-activity"))
      # The runner receives the SELECTION (the workspace point), not the OS path.
      point = workspace_point_for(path)

      # Point-guarded: the fixture answers the row only for THIS project's
      # selection, so a re-read after an in-page selection change still sees an
      # empty payload. The seam itself is chain-scoped
      # (`EvoDash.Test.Seam.put/2`), so no other module's page runs this fun at all.
      install_overview_runner(fn _node, candidate ->
        if candidate == point do
          %{
            git: nil,
            tasks: [
              %{
                id: 4242,
                status: :completed,
                started_at: "2026-01-02T03:04:05Z",
                opts: [objective: "Fix the build"]
              }
            ]
          }
        else
          %{git: nil, tasks: []}
        end
      end)

      view = open_overview!(conn, path)

      wait_until(view, fn assigns ->
        Enum.any?(assigns[:overview_tasks] || [], &(&1.id == 4242))
      end)

      assert has_element?(view, ~s([data-overview-task-id="4242"]))
      row = overview_row(view, 4242)
      assert row =~ "Fix the build"
      assert row =~ ~r/[Cc]omplet/
    end

    test "omits the activity block when the project has no tasks", %{conn: conn, tmp_dir: tmp_dir} do
      path = repo!(Path.join(tmp_dir, "overview-no-activity"))
      view = open_overview!(conn, path)

      # A freshly created repo has no task rows, and the block is simply absent
      # (no empty state, nothing blocking the two entry points).
      refute has_element?(view, "[data-overview-task-id]")
      assert has_element?(view, "button#overview-new-task")
    end
  end

  describe "Overview pure helpers" do
    test "draft ids are 24 hex characters" do
      draft = Overview.draft_id()
      assert String.length(draft) == 24
      assert String.match?(draft, ~r/^[0-9a-f]{24}$/)
      assert Overview.draft_id() != draft
    end

    test "member options, workspace slug, point scope and missing refs" do
      # A workspace ENTRY is the flat `workspace_entry` the page's roster holds
      # (`:point`, `:name`, `:members`, `:missing`, `:nested`); `member_options/1`
      # reads its RESOLVED members, each `%{id:, role:, name:, path:, point:}`.
      entry = %{
        point: "vct:///workspaces/my-slug",
        name: "W",
        members: [
          %{
            id: "alpha",
            name: "alpha",
            role: "primary",
            path: "/tmp/alpha",
            point: "vct:///projects/alpha"
          },
          %{id: "beta", name: "beta", role: "member", path: "/tmp/beta", point: nil}
        ],
        missing: [%{"point" => "vct:///projects/gone", "path" => nil}],
        nested: []
      }

      options = Overview.member_options(entry)
      assert Enum.map(options, & &1.path) == ["/tmp/alpha", "/tmp/beta"]
      # A member's key is its VCT point, falling back to the raw path.
      assert Enum.map(options, & &1.key) == ["vct:///projects/alpha", "/tmp/beta"]
      assert Enum.map(options, & &1.label) == ["alpha", "beta"]
      assert Enum.map(options, & &1.role) == ["primary", "member"]

      assert Overview.workspace_slug("vct:///workspaces/my-slug") == "my-slug"
      assert Overview.workspace_slug(nil) == nil
      assert Overview.workspace_slug(42) == nil

      # `scope/1` describes the SELECTION: a workspace point plus the loaded
      # roster entry that owns it.
      scope =
        Overview.scope(%{
          active_project_path: entry.point,
          projects: [entry],
          current_node_name: "Local"
        })

      # A workspace is a POINT-only project: `exec_path` is the point (the
      # core rewrites it), never a member path.
      assert scope.kind == :workspace
      assert scope.name == "W"
      assert scope.path == nil
      assert scope.point == entry.point
      assert scope.exec_path == entry.point
      assert scope.available? == true
      assert length(scope.members) == 2
      assert scope.node_label == "Local"

      missing = Overview.missing_refs(entry)
      assert missing == ["vct:///projects/gone"]
    end

    test "load/2 reads a point's recent tasks by the point and never a git identity" do
      point = "vct:///workspaces/load-unit"
      dir = Path.join(System.tmp_dir!(), "overview-load-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> EvoDash.Test.FsCleanup.rm_rf!(dir) end)

      # A point is read with NO filesystem work: its recent tasks are the rows
      # whose denormalized `project_path` IS the point (that is the key
      # `load/2` filters on) and its git identity is always nil. `load/2` runs
      # in the CALLER process, so a process-dictionary VCT transport stub
      # proves the physical-path RPC is never consulted.
      test_pid = self()

      Process.put(:node_context_vct_rpc, fn _node, _mod, _fun, _args ->
        send(test_pid, :vct_rpc_consulted)
        {:ok, {:error, :vct_unavailable}}
      end)

      on_exit(fn -> Process.delete(:node_context_vct_rpc) end)

      # (a) A point reads its own recent tasks and reports no git identity.
      fixture = insert_task_fixture!(opts: [path: point], status: :completed)

      assert %{git: nil, tasks: tasks} = Overview.load(node(), point)
      assert Enum.any?(tasks, &(&1.id == fixture.id))

      # (b) A point with no recorded task reads nothing at all.
      assert %{git: nil, tasks: []} = Overview.load(node(), "vct:///workspaces/other")

      # (c) An ordinary OS path keeps the git + tasks shape.
      assert %{git: git, tasks: path_tasks} = Overview.load(node(), dir)
      assert is_list(path_tasks)
      assert is_nil(git) or is_map(git)

      # No physical-path resolution, no File read: the VCT transport was never
      # consulted for any of the three reads above.
      refute_received :vct_rpc_consulted
    end
  end

  # ---------------------------------------------------------------------------
  # Fixtures / waits
  # ---------------------------------------------------------------------------

  # The overview is the LANDING surface, so reaching the composer explicitly
  # (what `Helpers.open_project!/2` does) cannot be reused here. A path is
  # opened by mounting ITS WORKSPACE POINT directly — the point that
  # path→workspace resolution answers — because that is the identity the
  # landing route settles on.
  defp open_overview!(conn, path) do
    # The mount's workspace seeding registers this child path, not the parent
    # tmp_dir that setup_temp_dir cleans up. Forget only the link it creates.
    on_exit(fn -> forget_quietly(path) end)
    {:ok, view, _html} = mount_project(conn, path)
    # The landing `handle_params` run spawns the page's async batch (project
    # list, picker bundle) AND the overview read; the callers below assert on
    # the settled frame (`[data-overview-head]`, the recent-activity block, the
    # scope identity), so drain this view's supervised loads here instead of
    # making each test remember to.
    await_async_loads(view)
    view
  end

  # A REAL git repository (one empty commit) seeded from this module's OWN
  # template, built through the shared `make_git_repo!/2` fixture builder.
  defp repo!(path), do: make_git_repo!(path, Process.get(:overview_git_template))

  # ONE recent-activity row as markup: the row's `<li>` chunk carrying the task
  # id (the id span alone excludes the objective/badge it sits beside).
  defp overview_row(view, id) do
    row =
      view
      |> render()
      |> String.split("<li")
      |> Enum.find(&String.contains?(&1, ~s(data-overview-task-id="#{id}")))

    assert row, "no recent-activity row rendered for task #{id}"
    row
  end

  defp install_overview_runner(fun) do
    EvoDash.Test.Seam.put(:projects_overview_runner, fun)
    :ok
  end

  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  # A workspace MEMBER linked at a RESERVED point (`vct:///<name>` — outside
  # both `vct:///projects/…` and `vct:///workspaces/…`).
  # The table this fixture writes to belongs to THIS test alone
  # (`EvoDash.Test.IsolatedVCT`), so a concurrent `clear_projects/0` can no
  # longer sweep the member away between the seed and the page's
  # `workspace_entries/1` read; the reserved point is now only a fixture
  # choice that keeps the member out of the project list this module reads,
  # and the member-resolution semantics under test (`point`-first lookup, an
  # option value = the member's point, the first resolvable member as the
  # execution target) are identical to a project link's.
  defp seed_member!(tmp_dir, basename) do
    path = Path.join(tmp_dir, basename)
    File.mkdir_p!(path)
    point = "vct:///overview-member-" <> basename
    assert {:ok, link} = VCT.ensure_link(point, path, name: basename)
    link
  end

  defp seed_workspace!(name, members, description) do
    assert {:ok, link} = VCT.create_workspace(name, members, description: description)
    on_exit(fn -> forget_quietly(link.point) end)
    link
  end

  defp member_ref(%{point: point, path: path}), do: %{"point" => point, "path" => path}

  defp forget_quietly(key) do
    try do
      VCT.forget(key)
    rescue
      # Teardown-only rescue: a cleanup failure must never mask a test failure.
      _ -> :ok
    end
  end

  # The workspace roster IS the page's project roster now (`Workspace.selected/1`
  # reads `assigns[:projects]`), so the loaded entry arrives through the same
  # async project batch every other selection waits on. Reading assigns through
  # `:sys.get_state` proves the LOAD landed, not that the resulting diff reached
  # the test process, so the DOM half is awaited too: the overview's POINT plus
  # a member "Open member project" row (or, for a workspace with nothing
  # resolvable, its `data-overview-no-member` note) is rendered only from the
  # loaded entry.
  defp wait_for_workspace(view, point) do
    wait_for_projects(view, [point])

    wait_assigns(view, fn _assigns ->
      has_element?(view, "[data-overview-point]") and
        (has_element?(view, "[data-overview-member]") or
           has_element?(view, "#overview-no-members"))
    end)
  end
end

defmodule EvoDashWeb.ProjectsLiveSyncTest do
  # `async: false` — these tests depend on process-wide state or events that
  # async modules can change. ExUnit drains all async modules first:
  #
  #   * broadcasts on the global `"config"` topic can spawn a batch in the
  #     same mounted view as the Retry click, even for another test's config dir.
  #
  #   * `:sys.suspend(EvoGit.TaskRegistry)` — freezing the one serialized registry
  #     would deadlock any concurrent suite that touches it.
  #   * real task launches (`render_submit` -> `TaskRegistry.start_task`) — every
  #     task mutation broadcasts `{:task_updated, ...}` on the process-global
  #     `EvoGit.PubSub`, which arms `NodeAware`'s 300 ms reload debounce on EVERY
  #     mounted page in the BEAM (the documented `agents_live_test`
  #     `:tasks_reload_pending` canary), plus the `on_exit` cancel/delete of the
  #     launched row.
  #   * user-initiated `delete_task` — the SAME process-global `"tasks"`
  #     broadcast (`{:task_deleted, ...}`), and the test it drives asserts that
  #     NO `task_notification` is pushed at all, which is only conclusive while
  #     no concurrent module can publish one.
  #   * user-initiated `clear_task_history` — `TaskRegistry.clear_finished_tasks/0`
  #     sweeps EVERY finished task out of the RUN-WIDE `EvoGit.Store` all suites
  #     share, so under `async: true` it deletes another async module's live
  #     fixture mid-test (seen once: `ReviewLiveArchiveTest`'s task disappeared
  #     between insert and `LoadData.load/2`). Its refute is also the same
  #     GLOBAL-quiet claim as the delete test.
  #   * the store-global notification scan — `EvoDashWeb.ProjectsLive.Notifications`
  #     diffs terminal ids against the RUN-WIDE `EvoGit.Store`, so a `:completed`
  #     row a concurrent async module inserts after a view's mount seed is
  #     "newly terminal" for that view and pushes its own `task_notification`.
  #     Every zero-timeout `refute_push_event(view, "task_notification", %{}, 0)`
  #     is therefore a GLOBAL-quiet claim and belongs here.
  #   * `:directory_picker` (`enabled`) — `test/evo_dash/directory_picker_test.exs`
  #     is `async: true` and flips it to `enabled: true` for its own module; a
  #     concurrent `enabled: false` here (or a real pick there) is the conflict.
  #   * mounting the Assistant page (`/assistant`, reached from the legacy
  #     `/help` alias via a 302) — a connected `EvoDash.HomeLive` mount calls
  #     `EvoDash.ChatHistory.current_chat_id() || new_chat()` + `put_state`,
  #     i.e. it WRITES the process-wide ChatHistory ETS table, while the
  #     `async: true` `EvoDash.ChatHistoryTest` asserts exact GLOBAL contents
  #     (`list_chats()`, `current_chat_id()`).
  #
  # The runner seams (`:github_runner` / `:github_issues_runner` /
  # `:github_issue_markdown_runner` / `:projects_async_load_runner` /
  # `:projects_overview_runner` / `:remote_*_runner`) are chain-scoped, so they
  # ride the async module; only the singleton-consumed `:directory_picker` /
  # `:directory_picker_module` config stays global.
  use EvoDashWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import EvoDashWeb.ProjectsLiveTest.Helpers

  alias EvoGit.TaskInfo

  setup [:setup_temp_dir, :set_onboarding_completed, :reset_active_tasks_hub]
  setup_all [:install_git_template]

  # A real task launch runs inside the CORE (`EvoGit.TaskRegistry.start_task/2`),
  # which resolves a workspace point against the RUN-WIDE `EvoGit.VCT` singleton
  # — NOT the per-test instance `set_onboarding_completed/1` designates
  # (`EvoDash.Test.IsolatedVCT`). A task submitted on a private workspace point
  # would therefore be refused by the core with `:vct_link_unresolvable`, even
  # though the mounted page resolved it fine. This module is `async: false`
  # (ExUnit runs it alone, see the moduledoc above), so it drops that
  # designation and drives the GLOBAL registry exactly as production does: the
  # mounted page and the core then resolve the SAME workspace rows.
  #
  # Rows this test created are removed in `on_exit`, which ExUnit runs outside
  # the test process — with no designation it also resolves the global instance
  # — keeping later sync suites' registries clean. `forget/1` only answers for
  # project links (a workspace owns no OS path), so the owning workspace is
  # deleted explicitly first.
  setup %{tmp_dir: tmp_dir} do
    Process.delete(:evogit_vct_server)

    on_exit(fn ->
      # Teardown-only rescue: a cleanup failure must not mask the real result.
      try do
        case EvoGit.VCT.workspace_for_path(tmp_dir) do
          {:ok, entry} -> EvoGit.VCT.delete_workspace(entry.point)
          _ -> :ok
        end

        EvoGit.VCT.forget(tmp_dir)
      rescue
        _ -> :ok
      end
    end)

    :ok
  end

  # Retry must start a fresh batch even when the original is still running.
  test "the loading state offers a retry that re-runs the batch", %{conn: conn, tmp_dir: tmp_dir} do
    test_pid = self()
    release = make_ref()

    install_reporting_async_load_runner(fn ->
      owner_ref = Process.monitor(test_pid)

      receive do
        ^release ->
          Process.demonitor(owner_ref, [:flush])
          EvoDashWeb.ProjectsLive.AsyncLoad.default_batch(node(), false, nil, nil, true, false)

        {:DOWN, ^owner_ref, :process, ^test_pid, _reason} ->
          # Don't leave a blocked child or run a load after the test has failed.
          Process.exit(self(), :kill)
      end
    end)

    # `wb_task=1`: the composer owns the picker controls asserted below.
    {:ok, view, _html} = mount_project(conn, tmp_dir, %{wb_task: "1"})

    first_task = await_view_batch(view.pid)
    assert first_task != view.pid
    assert first_task != test_pid

    assert assigns(view)[:model_selection_ready?] == false
    assert assigns(view)[:model_selection_error] == nil

    html = render(view)
    assert html =~ ~s(id="model-selection-loading")
    assert html =~ "Loading models…"

    assert has_element?(view, "#model-selection-loading-retry[phx-click=retry_model_selection]")

    first_seq = assigns(view)[:projects_load_seq]
    render_click(element(view, "#model-selection-loading-retry"))
    retry_seq = assigns(view)[:projects_load_seq]
    assert retry_seq > first_seq

    second_task = await_view_batch(view.pid)
    assert second_task != first_task

    # Both batches are blocked; the loading state stays retryable.
    assert assigns(view)[:model_selection_ready?] == false
    assert has_element?(view, "#model-selection-loading")

    # Only Retry can make the picker ready: keep the original blocked until
    # the new generation applies, then drain the now-stale original result.
    send(second_task, release)

    wait_assigns(view, fn assigns ->
      assigns[:projects_load_seq] == retry_seq and assigns[:model_selection_ready?] == true and
        assigns[:model_selection_error] == nil
    end)

    assert Process.alive?(first_task)
    send(first_task, release)
    await_async_loads(view)
    refute Process.alive?(first_task)

    assert assigns(view)[:projects_load_seq] == retry_seq
    assert assigns(view)[:model_selection_ready?] == true
    assert assigns(view)[:model_selection_error] == nil
    refute has_element?(view, "#model-selection-loading")
    refute has_element?(view, "#model-selection-loading-retry")
    # An empty (but loaded) inventory renders the explicit setup action.
    assert has_element?(view, "#task-model-setup")
  end

  # Moved here from the async module: a connected `HomeLive` mount writes the
  # process-wide `EvoDash.ChatHistory` table, which the async
  # `EvoDash.ChatHistoryTest` asserts on by exact global contents. Sync
  # placement keeps those two from overlapping; the assertions are unchanged.
  describe "Home chat route (/assistant)" do
    test "mounts HomeLive at /assistant", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/assistant")

      heading =
        html
        |> Floki.parse_document!()
        |> Floki.find("h1")
        |> Floki.text()
        |> String.trim()

      assert heading == "Genesis Assistant"
      assert html =~ ~s(id="chat-form")
    end
  end

  describe "async mount loads + notification scan (exit-safe)" do
    setup do
      clear_projects()
      :ok
    end

    test "mount does no synchronous task-store work and survives an exiting async batch", %{
      conn: conn
    } do
      # The whole batch body is delegated to the seam; an exiting body sends NO
      # result message, so the page must keep mount/3's seeded defaults.
      install_projects_async_load_runner(fn -> exit(:boom) end)

      # FREEZE the single, serialized task registry while the page mounts: any
      # SYNCHRONOUS store call on the mount path would block here and `live/2`
      # could not return. (The injected batch exits immediately and needs no
      # store access at all.)
      :ok = :sys.suspend(EvoGit.TaskRegistry)
      restore_registry_on_exit()

      # Dead render: renders normally, zero store work.
      static = get(conn, ~p"/projects")
      assert html_response(static, 200) =~ "No projects"

      # Connected mount: renders normally, zero store work, page stays alive.
      {:ok, view, _html} = live(conn, ~p"/projects")

      assert Process.alive?(view.pid)
      assert assigns(view)[:projects] == []
      assert assigns(view)[:notified_task_ids_ready?] == false
      assert render(view) =~ "No projects"

      # A debounced reload while the id set is unseeded must not scan (and so
      # can never notify), and the handler returns while the store is still
      # frozen — no synchronous read.
      send(view.pid, :node_aware_reload_tasks)
      assert assigns(view)[:task_notifications_seq] == 0

      :ok = :sys.resume(EvoGit.TaskRegistry)
      drain_task_reload(view)

      refute_push_event(view, "task_notification", %{}, 0)
    end

    test "the notification scan runs off-process and notifies only a newly terminal task", %{
      conn: conn
    } do
      insert_task_fixture!(status: :completed, opts: [prompt: "old task"])

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_notified_ids_ready(view)

      new_task = insert_task_fixture!(status: :completed, opts: [prompt: "notify me"])

      # FREEZE the registry: the scan's store reads now block, so the handler
      # finishing synchronously (the :sys.get_state round-trip below) proves
      # the scan was handed to a supervised task instead of running inline.
      :ok = :sys.suspend(EvoGit.TaskRegistry)
      restore_registry_on_exit()

      send(view.pid, :node_aware_reload_tasks)

      assert assigns(view)[:task_notifications_seq] == 1
      # Off-process work exists: the scan (and the sidebar fetch) are live
      # supervised children owned by this view, blocked on the frozen store.
      assert mount_async_task_pids(view.pid) != []

      :ok = :sys.resume(EvoGit.TaskRegistry)
      drain_task_reload(view)

      {title, body} = EvoDashWeb.ProjectsLive.Project.task_notification_content(new_task)
      assert_push_event(view, "task_notification", %{title: ^title, body: ^body})

      # The old (seeded) task produced no second notification.
      refute_push_event(view, "task_notification", %{}, 0)
      assert MapSet.member?(assigns(view)[:notified_task_ids], new_task.id)
    end
  end

  # Moved here from the async module: this test's refute is a claim about
  # GLOBAL quiet (no `task_notification` at all), and the `delete_task` it
  # drives publishes `{:task_deleted, ...}` on the process-global `"tasks"`
  # topic — which both reaches this view through `NodeAware` and arms every
  # OTHER mounted page's reload debounce in the BEAM. `async: true` would let a
  # concurrently running module's newly-terminal task push its own
  # `task_notification` into this view between the drain and the refute. Sync
  # placement keeps the assertion (and its zero window) exactly as it was.
  describe "user-initiated task mutations do not notify" do
    setup do
      clear_projects()
      :ok
    end

    test "user-initiated delete_task does not notify", %{conn: conn} do
      task = insert_task_fixture!(status: :running)

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_notified_ids_ready(view)

      render_hook(view, "delete_task", %{"task_id" => task.id})

      # delete_task is a cast — a synchronous registry call afterwards
      # guarantees the store deletion was processed before the reload snapshot.
      EvoGit.TaskRegistry.list_tasks()

      send(view.pid, :node_aware_reload_tasks)
      drain_task_reload(view)

      refute_push_event(view, "task_notification", %{}, 0)
    end

    # Same reasoning as the delete test above, plus a second, sharper hazard:
    # `clear_task_history` runs `TaskRegistry.clear_finished_tasks/0`, which
    # sweeps EVERY finished task out of the RUN-WIDE store the whole suite
    # shares — under `async: true` that deletes another module's live fixture
    # mid-test (observed once: `ReviewLiveArchiveTest`'s task vanished between
    # its fixture insert and its `LoadData.load/2`). Serial placement means the
    # sweep can only ever see fixtures of tests that already finished.
    # The refute also stays conclusive: no concurrent module can push its own
    # `task_notification` into this view between the drain and the refute.
    test "user-initiated clear_task_history does not notify", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/projects")

      # Terminal AFTER mount — would be newly-terminal on reload if the user
      # had not cleared the history.
      insert_task_fixture!(status: :completed, opts: [prompt: "cleared task"])

      render_hook(view, "clear_task_history", %{})

      # The clear re-seeds the notified-id set asynchronously; wait for that
      # readiness before triggering the scan.
      wait_notified_ids_ready(view)

      send(view.pid, :node_aware_reload_tasks)
      drain_task_reload(view)

      refute_push_event(view, "task_notification", %{}, 0)
    end
  end

  # Moved here from the async module: `EvoDashWeb.ProjectsLive.Notifications`
  # scans terminal ids in the RUN-WIDE `EvoGit.Store` and notifies every id the
  # view's mount seed did not already contain, so a `:completed` row any
  # concurrent `async: true` module inserts between this view's seed and its
  # reload is "newly terminal" for THIS view and pushes its own
  # `task_notification` (observed intermittently as `%{title: "Evolution task
  # completed", body: "Test objective"}` — a review-suite task fixture). The
  # zero-timeout refute below claims NOTHING pushes, which is only conclusive
  # once ExUnit has drained every async module; assertions are unchanged.
  describe "notification scan is store-global (refute needs global quiet)" do
    setup do
      clear_projects()
      :ok
    end

    test "no notification for a task already terminal before mount", %{conn: conn} do
      insert_task_fixture!(status: :completed)

      {:ok, view, _html} = live(conn, ~p"/projects")
      # The terminal-id SEED is part of the connected mount's async batch and
      # notification scanning is skipped until it lands — wait for it instead
      # of racing the continuation.
      wait_notified_ids_ready(view)

      # The seed pre-notifies terminal ids, so a reload must not push a
      # browser notification for them.
      send(view.pid, :node_aware_reload_tasks)
      # The scan runs off-process; settle it (and the diff that would carry a
      # pushed notification) before asserting, so the zero-timeout refute is
      # conclusive instead of a 100 ms observation window.
      html = drain_task_reload(view)

      refute_push_event(view, "task_notification", %{}, 0)
      # No active project in this describe (projects cleared, fixture
      # inserted directly into the store), so the launch panel is hidden
      refute html =~ "task-launch-button"
    end

    # Same hazard as the test above (moved from the async module for it): the
    # seed-subset assertions are placement-independent, but the REFUTES are a
    # GLOBAL-quiet claim about a scan that diffs the RUN-WIDE store.
    test "the notified-id seed never notifies for pre-existing terminal tasks", %{conn: conn} do
      ids = for _ <- 1..3, do: insert_task_fixture!(status: :completed).id

      {:ok, view, _html} = live(conn, ~p"/projects")
      wait_notified_ids_ready(view)

      # Every pre-existing terminal task is in the seed.
      assert MapSet.new(ids) |> MapSet.subset?(assigns(view)[:notified_task_ids])

      # No notification before the seed landed: the readiness poll above settles
      # the mount turn and the batch never pushes a notification itself, so a
      # zero-timeout refute is conclusive.
      refute_push_event(view, "task_notification", %{}, 0)

      # ...and none after a scan runs against the seeded set.
      send(view.pid, :node_aware_reload_tasks)
      drain_task_reload(view)

      refute_push_event(view, "task_notification", %{}, 0)
    end
  end

  describe "task_submit clears the prompt" do
    setup do
      clear_projects()
      :ok
    end

    test "clears the prompt assign and pushes the clear_prompt event on launch", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      write_provider_profile_config()
      point_registry_at_test_config!()

      {:ok, view, _html} = live(conn, ~p"/projects")

      # Open a project via the palette (open-path mode) and settle its picker.
      open_project!(view, tmp_dir)
      await_async_loads(view)

      # Seed the prompt the way the client does (restore_state is the
      # still-supported way to set the persisted prompt).
      render_change(view, "restore_state", %{"task_prompt" => "build me a thing"})
      assert assigns(view)[:task_prompt] == "build me a thing"

      # Seed a real git repo so the doomed wrapper's life is pure validation
      # (see make_git_repo!/1): ensure_repo short-circuits, rev-parse HEAD
      # succeeds, and the wrapper dies at node-path validation before any
      # agent dispatch — no LLM calls, no worktrees, no agents (which matters
      # because the scheduler's model profiles come from the boot-time
      # ambient config, not the per-test config-dir isolation).
      make_git_repo!(tmp_dir)

      # Launch an evolve task with a nonexistent node_path. The task still
      # launches successfully (start_task returns {:ok, task}); the spawned
      # wrapper then fails fast in EvoGit.Runtime.Evolution at the invalid
      # node path.
      _html =
        view
        |> element("#task-form")
        |> render_submit(%{
          prompt: "build me a thing",
          mode: "evolve_simple",
          node_path: "./nonexistent-dir"
        })

      html = await_task_launch(view)
      assert html =~ "task started with ID:"

      # The server-side prompt assign is reset to "" after a successful
      # launch, so the next render seeds the compact layout (the visible
      # textarea itself is cleared client-side — morphdom skips it under
      # phx-update="ignore").
      assert assigns(view)[:task_prompt] == ""

      # The client-side clear event is pushed: it empties the textarea and
      # removes the persisted draft so a reload can't resurrect the prompt.
      assert_push_event(view, "clear_prompt", %{})

      # The launch spawned a real task (which fails fast on the invalid node
      # path — terminal long before this point); register the on_exit
      # cancel+delete cleanup and wait for the terminal status so the wrapper
      # has finished spawning ports before the setup on_exit rm_rf!(tmp_dir).
      [id] = Regex.run(~r/task started with ID: ([a-f0-9]{16})/, html, capture: :all_but_first)

      on_exit(fn ->
        # Cleanup in on_exit: rescue so teardown failures don't mask real test failures.
        try do
          EvoGit.TaskRegistry.cancel_task(id)
        rescue
          _ -> :ok
        end

        try do
          EvoGit.TaskRegistry.delete_task(id)
        rescue
          _ -> :ok
        end
      end)

      wait_for_task_terminal(id)
    end
  end

  # REGRESSION: the fused mode+speed capsule removed the old
  # `<select name="mode" phx-change="task_change">` and for a while no field
  # carried "mode" at all, so the browser payload had no "mode" key and the
  # strict `handle_event("task_submit", %{"prompt" => _, "mode" => _})` clause
  # raised FunctionClauseError — /projects could not start ANY task. The other
  # submit tests hand-build a `mode:` param (which is exactly what hid the bug),
  # so this one submits the REAL rendered form: render_submit/2 collects the
  # form's DOM values (hidden inputs and `form="task-form"` inputs included) and
  # deep-merges the given map over them, never supplying :mode itself.
  describe "task_submit form contract" do
    setup do
      clear_projects()
      :ok
    end

    test "an unconfigured project blocks submissions on the server and offers model settings", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      {:ok, view, _html} = live(conn, ~p"/projects")
      open_project!(view, tmp_dir)
      await_async_loads(view)

      assert has_element?(view, "#task-model-setup")
      assert has_element?(view, "#task-launch-button[disabled]")

      tasks_before = EvoGit.TaskRegistry.list_task_ids()
      render_submit(view, "task_submit", %{"prompt" => "Draft", "mode" => "evolve_simple"})
      # The unconfigured-project guard refuses the submit BEFORE the async
      # launch is spawned (`LaunchOptions.apply/2` → `:no_task_model`), so no
      # `:task_launch_seq` bump ever happens and `await_task_launch/2` would
      # time out. Await the effect the server does produce: its rendered
      # refusal — the friendly, actionable line that points at the model
      # settings, NOT the generic "Failed to start task" wording.
      wait_for_flash(view, :error, "Configure a model on this server")
      assert has_element?(view, "#flash-error", "Configure a model on this server")
      # ...and nothing was enqueued: the refusal happens before any task row.
      assert EvoGit.TaskRegistry.list_task_ids() -- tasks_before == []
    end

    test "a real form submit with no hand-built mode param launches (hidden mode field)", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      write_provider_profile_config()
      point_registry_at_test_config!()

      {:ok, view, _html} = live(conn, ~p"/projects")

      open_project!(view, tmp_dir)
      await_async_loads(view)

      # A real git repo so the doomed wrapper dies at node-path validation
      # rather than spawning anything (see make_git_repo!/1).
      make_git_repo!(tmp_dir)

      # Move the server-side mode truth through the UI, exactly like clicking
      # the capsule's Layer-2 "Evolve" item; the hidden field mirrors it.
      render_click(view, "task_change", %{"mode" => "evolve_simple"})
      assert assigns(view)[:task_mode] == "evolve_simple"

      _html =
        view
        |> element("#task-form")
        |> render_submit(%{prompt: "build me a thing", node_path: "./nonexistent-dir"})

      html = await_task_launch(view)
      assert html =~ "task started with ID:"
      task_id = cleanup_launched_task(html)

      task = EvoGit.TaskRegistry.get_task(task_id)

      # "mode" reached the handler (hidden field) and mapped to the core mode
      # string; the rest of the payload's keys still arrive too.
      assert opt(task, :mode) == "simple"
      assert opt(task, :objective) == "build me a thing"
      assert opt(task, :node_path) == "./nonexistent-dir"

      # A PROJECT is a workspace: the submitted `:path` IS the workspace point,
      # which the core ADMITS by rewriting `:path` to the workspace's
      # materialized directory and stamping the point/workspace markers on the
      # persisted opts (never the member repo path this fixture seeded).
      point = workspace_point_for(tmp_dir)
      assert opt(task, :vct_point) == point
      assert opt(task, :workspace_point) == point
      assert is_map(opt(task, :workspace))
      assert opt(task, :path) != tmp_dir
      assert is_binary(opt(task, :path))
    end
  end

  # Persist agent state reaches the task opts through `LaunchOptions`, which
  # always puts `:persistent_state` EXPLICITLY (never omits it) so the opt stays
  # self-describing. A PROJECT is a workspace, so a real launch is a WORKSPACE
  # run: the core FORCES the admitted `:persistent_state` to `false` (there is no
  # restorable one-repo run), so the persisted opt is `false` in both directions.
  # The dashboard half (the Task Options toggle flipping its assign and always
  # threading an explicit boolean) is what these tests pin, plus the key staying
  # present and self-describing.
  describe "persist agent state opt threading" do
    setup do
      clear_projects()
      :ok
    end

    test "an untouched submit threads the toggle and a workspace run forces persistent_state: false",
         %{conn: conn, tmp_dir: tmp_dir} do
      write_provider_profile_config()
      point_registry_at_test_config!()

      {:ok, view, _html} = live(conn, ~p"/projects")
      open_project!(view, tmp_dir)
      await_async_loads(view)
      # A real git repo so the doomed wrapper dies at node-path validation
      # rather than spawning an agent (see make_git_repo!/1).
      make_git_repo!(tmp_dir)

      # The toggle is ON by default (the dashboard threads `true`).
      assert assigns(view)[:persist_agent_state?] == true

      _html =
        view
        |> element("#task-form")
        |> render_submit(%{
          prompt: "build me a thing",
          mode: "evolve_simple",
          node_path: "./nonexistent-dir"
        })

      html = await_task_launch(view)
      assert html =~ "task started with ID:"
      task = EvoGit.TaskRegistry.get_task(cleanup_launched_task(html))
      # The dashboard put an explicit boolean (self-describing) and the core
      # forced the admitted workspace run to non-persistent.
      assert has_persistent_state_opt?(task)
      assert persistent_state_opt(task) == false
    end

    test "toggling the control off before submitting carries persistent_state: false", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      write_provider_profile_config()
      point_registry_at_test_config!()

      {:ok, view, _html} = live(conn, ~p"/projects")
      open_project!(view, tmp_dir)
      await_async_loads(view)
      make_git_repo!(tmp_dir)
      # Unchecked-click semantics: no "value" key in the params.
      render_click(view, "toggle_persist_agent_state", %{})
      assert assigns(view)[:persist_agent_state?] == false

      _html =
        view
        |> element("#task-form")
        |> render_submit(%{
          prompt: "build me a thing",
          mode: "evolve_simple",
          node_path: "./nonexistent-dir"
        })

      html = await_task_launch(view)
      assert html =~ "task started with ID:"
      task = EvoGit.TaskRegistry.get_task(cleanup_launched_task(html))
      assert has_persistent_state_opt?(task)
      assert persistent_state_opt(task) == false
    end
  end

  describe "directory picker" do
    test "directory_pick with the picker disabled pushes unavailable", %{conn: conn} do
      # Explicit and self-documenting (test_helper.exs already sets it, but
      # state it here so this test reads standalone). The disabled flag is
      # checked FIRST in EvoDash.DirectoryPicker.pick/2, so this exercises the
      # real synchronous {:error, :unavailable} path without ever touching wx.
      original = Application.get_env(:evo_dash, :directory_picker)
      Application.put_env(:evo_dash, :directory_picker, enabled: false)

      on_exit(fn ->
        # Restore the prior config so other tests are unaffected.
        if original do
          Application.put_env(:evo_dash, :directory_picker, original)
        else
          Application.delete_env(:evo_dash, :directory_picker)
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/projects")

      render_hook(view, "directory_pick", %{picker_id: "new-project"})

      assert_push_event(
        view,
        "picker_result:new-project",
        %{unavailable: true},
        async_wait_budget()
      )
    end
  end

  describe "file attach" do
    setup do
      on_exit(fn ->
        # Clear the fake's per-test file result so it never leaks across tests.
        EvoDash.DirectoryPicker.Fake.reset()
      end)

      :ok
    end

    test "file_pick with the picker disabled pushes unavailable", %{conn: conn} do
      # Explicit and self-documenting (test_helper.exs already sets it, but
      # state it here so this test reads standalone). The disabled flag is
      # checked FIRST in EvoDash.DirectoryPicker.pick/3, so this exercises the
      # real synchronous {:error, :unavailable} path with the real picker
      # module (the env seam defaults to it).
      original = Application.get_env(:evo_dash, :directory_picker)
      Application.put_env(:evo_dash, :directory_picker, enabled: false)

      on_exit(fn ->
        # Restore the prior config so other tests are unaffected.
        if original do
          Application.put_env(:evo_dash, :directory_picker, original)
        else
          Application.delete_env(:evo_dash, :directory_picker)
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/projects")

      render_hook(view, "file_pick", %{picker_id: "objective_file", prompt: "my base prompt"})

      assert_push_event(
        view,
        "picker_result:objective_file",
        %{unavailable: true},
        async_wait_budget()
      )
    end

    test "submitting with a staged attachment threads base64 attachments and clears the staged list",
         %{
           conn: conn,
           tmp_dir: tmp_dir
         } do
      write_provider_profile_config()
      point_registry_at_test_config!()

      install_fake_picker!()

      png_path = Path.join(tmp_dir, "pic.png")
      png_bytes = <<137, 80, 78, 71, 13, 10, 26, 10>>
      File.write!(png_path, png_bytes)

      # The staged .png makes tmp_dir non-empty → activation auto-detects
      # genesis_existing and spawns the real GitHub-upstream git port under
      # tmp_dir — stub the runner (this test asserts no GitHub behavior).
      stub_github_upstream_check!()

      {:ok, view, _html} = live(conn, ~p"/projects")
      open_staging_project(view, tmp_dir)

      pick_staged(view, "objective_file_image", "image", png_path)

      # `pick_staged` only STARTS the off-process read (the fake picker sends
      # its result, the page spawns the read in `EvoDash.TaskSupervisor` and
      # applies `{{:attachment_loaded, ...}}` a frame later), so a bare
      # `assigns/1` read races that apply — under load it can observe the
      # pre-apply `[]`. Await the APPLIED assign through the file's documented
      # load-tolerant helper, then pin its exact contents below.
      await_attachment(view, "objective_file_image", fn assigns ->
        assigns[:staged_attachments] != []
      end)

      assert assigns(view)[:staged_attachments] == [
               %{
                 "type" => "image",
                 "name" => "pic.png",
                 "media_type" => "image/png",
                 "data" => png_bytes
               }
             ]

      # Seed a real git repo so the doomed wrapper's life is pure validation
      # (make_git_repo!/1) — the invalid node_path kills the wrapper at
      # validation, before any agent dispatch (no LLM calls, no worktrees, no
      # agents — see the "task_submit clears the prompt" describe).
      make_git_repo!(tmp_dir)
      await_async_loads(view)

      # Launch an evolve task with a nonexistent node_path — the task launches
      # successfully but the wrapper fails fast at validation.
      _html =
        view
        |> element("#task-form")
        |> render_submit(%{
          prompt: "build me a thing",
          mode: "evolve_simple",
          node_path: "./nonexistent-dir"
        })

      html = await_task_launch(view)
      assert html =~ "task started with ID:"

      # A successful launch clears the staged attachments.
      assert assigns(view)[:staged_attachments] == []

      id = cleanup_launched_task(html)

      # The persisted task opts carry the attachment as BASE64 (raw bytes never
      # cross the task-opts boundary — this is the whole point of encoding at
      # submit). The :attachments opt key is not codec-whitelisted, so it
      # round-trips as the STRING "attachments" — read tolerantly for either
      # key shape.
      task = EvoGit.TaskRegistry.get_task(id)
      opts_map = Map.new(task.opts || [])
      attachments = Map.get(opts_map, "attachments") || Map.get(opts_map, :attachments)

      assert [%{} = att] = attachments
      assert att["type"] == "image"
      assert att["name"] == "pic.png"
      assert att["media_type"] == "image/png"
      assert att["data"] == Base.encode64(png_bytes)
    end
  end

  describe "custom agent selection" do
    setup do
      clear_projects()

      # Each test's isolated config-dir seam gives agents.toml a temp home.
      {:ok, _agent} =
        EvoGit.CustomAgents.save(%{
          name: "Bug Hunter",
          prompt: "You hunt bugs in code.",
          id: "my-agent"
        })

      # Bust the ModelSelector persistent_term cache so the new file is seen.
      EvoGit.CustomAgents.reload()
      :ok
    end

    test "selecting a custom agent threads :agent into the task opts", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      write_provider_profile_config()
      point_registry_at_test_config!()

      {:ok, view, _html} = live(conn, ~p"/projects")

      open_project!(view, tmp_dir)
      await_async_loads(view)

      render_change(view, "select_agent", %{"agent" => "my-agent"})

      # Seed a real git repo so the doomed wrapper's life is pure validation
      # (make_git_repo!/1): the invalid node_path kills it at validation,
      # before any agent dispatch (see "task_submit clears the prompt").
      make_git_repo!(tmp_dir)

      _html =
        view
        |> element("#task-form")
        |> render_submit(%{
          prompt: "build me a thing",
          mode: "evolve_simple",
          node_path: "./nonexistent-dir"
        })

      html = await_task_launch(view)
      assert html =~ "task started with ID:"
      task_id = cleanup_launched_task(html)
      task = EvoGit.TaskRegistry.get_task(task_id)

      # The persisted task opts round-trip through EvoGit.Store.Codec, which
      # atomizes only its known-key whitelist — :agent decodes as a string key.
      assert opt(task, "agent") == "my-agent"
    end

    test "Auto (default) threads no :agent opt", %{conn: conn, tmp_dir: tmp_dir} do
      write_provider_profile_config()
      point_registry_at_test_config!()

      {:ok, view, _html} = live(conn, ~p"/projects")

      open_project!(view, tmp_dir)
      await_async_loads(view)

      # Seed a real git repo so the doomed wrapper's life is pure validation
      # (make_git_repo!/1) — see "task_submit clears the prompt".
      make_git_repo!(tmp_dir)

      _html =
        view
        |> element("#task-form")
        |> render_submit(%{
          prompt: "build me a thing",
          mode: "evolve_simple",
          node_path: "./nonexistent-dir"
        })

      html = await_task_launch(view)
      assert html =~ "task started with ID:"
      task_id = cleanup_launched_task(html)
      task = EvoGit.TaskRegistry.get_task(task_id)
      refute has_opt?(task, "agent")
    end

    test "custom_agent submit with a selected agent starts an evolve task with mode custom", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      write_provider_profile_config()
      point_registry_at_test_config!()

      {:ok, view, _html} = live(conn, ~p"/projects")

      open_project!(view, tmp_dir)
      await_async_loads(view)

      render_change(view, "select_agent", %{"agent" => "my-agent"})

      # Seed a real git repo so the doomed wrapper's life is pure validation
      # (make_git_repo!/1) — see "task_submit clears the prompt".
      make_git_repo!(tmp_dir)

      _html =
        view
        |> element("#task-form")
        |> render_submit(%{
          prompt: "build me a thing",
          mode: "custom_agent",
          node_path: "./nonexistent-dir"
        })

      html = await_task_launch(view)
      assert html =~ "task started with ID:"
      task_id = cleanup_launched_task(html)
      task = EvoGit.TaskRegistry.get_task(task_id)

      assert task.type == :evolve
      # :mode/:objective are in the Store codec's atomization whitelist, so the
      # round-tripped opts decode them as atom keys with STRING values; :agent
      # is not whitelisted, so it stays a string key.
      assert opt(task, :mode) == "custom"
      assert opt(task, "agent") == "my-agent"
      assert opt(task, :objective) == "build me a thing"
    end
  end

  describe "model selection auto/lock semantics" do
    setup do
      clear_projects()
      :ok
    end

    test "with model-selection rules, explicit Auto submits no model spec, lock or legacy id",
         %{conn: conn, tmp_dir: tmp_dir} do
      write_provider_profile_config()
      point_registry_at_test_config!()
      :ok = EvoGit.CustomAgents.save_model_selection_script(~s("account-a"))
      EvoGit.CustomAgents.reload()

      {:ok, view, _html} = live(conn, ~p"/projects")
      await_async_loads(view)
      # Rules expose Auto; the configured default still initializes the picker.
      assert assigns(view)[:selected_model_spec]["provider_profile_id"] == "account-a"
      assert assigns(view)[:model_selection_enabled] == true

      open_project!(view, tmp_dir)
      await_async_loads(view)
      html = render_change(view, "select_provider_profile", %{"provider_profile_id" => ""})
      assert assigns(view)[:selected_model_spec] == %{}
      assert html =~ "Auto (by rules)"

      # The capsule's Auto row is the blank provider item (selected, active)
      # and the drill row mirrors it; there is no provider `<select>` at all.
      refute has_element?(view, "#task-llm-selection select")

      assert has_element?(
               view,
               ~s(#task-llm-selection-provider-list [role="option"][phx-value-provider_profile_id=""][aria-selected="true"])
             )

      assert has_element?(
               view,
               "#task-llm-selection-provider .capsule-drill-value",
               "Auto (by rules)"
             )

      # Seed a real git repo so the doomed wrapper's life is pure validation
      # (make_git_repo!/1) — see "task_submit clears the prompt".
      make_git_repo!(tmp_dir)

      _html =
        view
        |> element("#task-form")
        |> render_submit(%{
          prompt: "build me a thing",
          mode: "evolve_simple",
          node_path: "./nonexistent-dir"
        })

      html = await_task_launch(view)
      assert html =~ "task started with ID:"
      task_id = cleanup_launched_task(html)
      task = EvoGit.TaskRegistry.get_task(task_id)

      assert_task_auto_selection(task)
    end

    test "an explicit model and slider choice persist exactly and lock out model-selection rules",
         %{
           conn: conn,
           tmp_dir: tmp_dir
         } do
      write_provider_profile_config()
      point_registry_at_test_config!()
      :ok = EvoGit.CustomAgents.save_model_selection_script(~s("account-a"))
      EvoGit.CustomAgents.reload()

      {:ok, view, _html} = live(conn, ~p"/projects")
      await_async_loads(view)
      open_project!(view, tmp_dir)
      await_async_loads(view)

      render_change(view, "select_provider_profile", %{"provider_profile_id" => "account-a"})
      render_change(view, "select_model", %{"model" => "claude-opus-5"})
      render_change(view, "select_reasoning_effort", %{"reasoning_effort" => "0"})

      spec = %{
        "provider_profile_id" => "account-a",
        "model" => "claude-opus-5",
        "reasoning_effort" => "low"
      }

      assert assigns(view)[:selected_model_spec] == spec

      # Seed a real git repo so the doomed wrapper's life is pure validation
      # (make_git_repo!/1) — see "task_submit clears the prompt".
      make_git_repo!(tmp_dir)

      _html =
        view
        |> element("#task-form")
        |> render_submit(%{
          prompt: "build me a thing",
          mode: "evolve_simple",
          node_path: "./nonexistent-dir"
        })

      html = await_task_launch(view)
      assert html =~ "task started with ID:"
      task_id = cleanup_launched_task(html)
      task = EvoGit.TaskRegistry.get_task(task_id)

      assert_task_model_selection(task, spec)
    end

    test "without rules the configured provider/model/effort default is submitted as a locked spec",
         %{conn: conn, tmp_dir: tmp_dir} do
      write_provider_profile_config()
      point_registry_at_test_config!()

      {:ok, view, _html} = live(conn, ~p"/projects")
      await_async_loads(view)

      spec = %{
        "provider_profile_id" => "account-a",
        "model" => "claude-sonnet-5",
        "reasoning_effort" => "low"
      }

      assert assigns(view)[:selected_model_spec] == spec
      assert assigns(view)[:model_selection_enabled] == false

      open_project!(view, tmp_dir)
      await_async_loads(view)
      refute render(view) =~ "Auto (by rules)"

      # Both fused capsules carry the shared client hook; only the model capsule
      # declares an initial `data-capsule-view`, and no provider `<select>` or
      # `phx-change` selection control exists anywhere in the picker.
      assert has_element?(view, ~s(#mode-speed-capsule[phx-hook="CapsulePanel"]))

      assert has_element?(
               view,
               ~s(#task-llm-selection[phx-hook="CapsulePanel"][data-capsule-view="model"])
             )

      assert has_element?(view, ~s(#task-llm-selection .capsule-view[data-view="model"]))
      assert has_element?(view, ~s(#task-llm-selection .capsule-view[data-view="provider"]))
      assert has_element?(view, ~s(#task-llm-selection-provider[data-capsule-drill="provider"]))
      assert has_element?(view, ~s(#task-llm-selection-provider-list[role="listbox"]))
      assert has_element?(view, ~s(#task-llm-selection .capsule-back[data-capsule-back]))
      refute has_element?(view, "#task-llm-selection select")
      refute render(view) =~ ~s(phx-change="select_provider_profile")

      # Ordered provider inventory (blank/Auto row first, then the configured
      # profile) and the selected row.
      assert render(view)
             |> Floki.parse_document!()
             |> Floki.find("#task-llm-selection-provider-list [role=\"option\"]")
             |> Floki.attribute("phx-value-provider_profile_id") == ["", "account-a"]

      assert has_element?(
               view,
               ~s(#task-llm-selection-provider-list [role="option"][phx-value-provider_profile_id="account-a"][aria-selected="true"])
             )

      assert has_element?(
               view,
               "#task-llm-selection-provider .capsule-drill-value",
               "Test account"
             )

      assert has_element?(
               view,
               ~s(#task-llm-selection-model .capsule-item-active[phx-value-model="claude-sonnet-5"])
             )

      [active_model] =
        render(view)
        |> Floki.parse_document!()
        |> Floki.find("#task-llm-selection-model .capsule-item-active")

      assert Floki.attribute(active_model, "phx-value-model") == ["claude-sonnet-5"]

      assert active_model |> Floki.find(".capsule-item-label") |> Floki.text() |> String.trim() ==
               "claude-sonnet-5"

      [reasoning_stop] =
        render(view)
        |> Floki.parse_document!()
        |> Floki.find("#task-llm-selection-reasoning .capsule-stop-active")

      assert Floki.attribute(reasoning_stop, "aria-pressed") == ["true"]
      assert reasoning_stop |> Floki.text() |> String.trim() == "Low"

      # Seed a real git repo so the doomed wrapper's life is pure validation
      # (make_git_repo!/1) — see "task_submit clears the prompt".
      make_git_repo!(tmp_dir)

      _html =
        view
        |> element("#task-form")
        |> render_submit(%{
          prompt: "build me a thing",
          mode: "evolve_simple",
          node_path: "./nonexistent-dir"
        })

      html = await_task_launch(view)
      assert html =~ "task started with ID:"
      task_id = cleanup_launched_task(html)
      task = EvoGit.TaskRegistry.get_task(task_id)

      assert_task_model_selection(task, spec)
    end
  end

  describe "GitHub issue integration" do
    setup do
      clear_projects()

      put_github_seams([])

      :ok
    end

    test "Fix persists the exact locked model spec, or omits all model options for Auto", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      write_provider_profile_config()
      point_registry_at_test_config!()
      :ok = EvoGit.CustomAgents.save_model_selection_script(~s("account-a"))
      EvoGit.CustomAgents.reload()
      make_evolve_project(tmp_dir)

      # Seed an EMPTY (initialized, zero-commit) git repo so the spawned
      # wrapper dies BEFORE any agent dispatch, by design: ensure_repo
      # short-circuits on the pre-existing .git directory (no git init/add/
      # commit ports, no repo mutation), then resolve_starting_commit fails
      # on the unborn HEAD (rev-parse HEAD errors) — Evolution returns the
      # error before node-path validation and run_mode, so no LLM is ever
      # reachable (which matters because the scheduler's model profiles come
      # from the boot-time ambient config, not the per-test config-dir
      # isolation). The fix flow builds its opts WITHOUT a node_path (it is
      # not a task-form param), so "./" validation would always pass — the
      # unborn-HEAD lever is what keeps this launch LLM-safe.
      {_, 0} = System.cmd("git", ["init", tmp_dir], stderr_to_stdout: true)

      markdown =
        "# GitHub Issue #42: Fix the thing\n" <>
          "URL: https://github.com/acme/widgets/issues/42 | State: open | Labels: bug\n\n" <>
          "Body text"

      put_github_seams(
        github_runner: ok_upstream_runner(),
        github_issues_runner: fn _node, _path, _opts ->
          {:ok,
           [
             %{
               number: 42,
               title: "Fix the thing",
               state: "open",
               labels: ["bug"],
               url: "https://github.com/acme/widgets/issues/42",
               author: "octocat",
               created_at: "2026-08-01T10:00:00Z"
             }
           ]}
        end,
        github_issue_markdown_runner: fn _node, _path, 42 -> {:ok, markdown} end
      )

      {:ok, view, _html} = live(conn, ~p"/projects")
      await_async_loads(view)
      open_project(view, tmp_dir)
      await_async_loads(view)
      await_github_button(view)

      spec = %{
        "provider_profile_id" => "account-a",
        "model" => "claude-opus-5",
        "reasoning_effort" => "low"
      }

      # `WorkbenchGitHub.start_fix_task/3` closes the modal, flashes the "task
      # started" notice AND `push_navigate`s to the started task in ONE event
      # (`workbench_github.ex`), so the outcome of a fix never lands on the view
      # that dispatched it: the flash arrives with the redirect and the client
      # lands on the task's own page. Every iteration therefore reads the
      # redirect and re-mounts at its destination instead of continuing on the
      # dispatching view.
      selection_point = assigns(view)[:active_project_path]
      destination = "/projects?" <> URI.encode_query(project: selection_point, wb_task: "1")

      _view =
        Enum.reduce([spec, %{}], view, fn selection, view ->
          if selection == %{} do
            render_change(view, "select_provider_profile", %{"provider_profile_id" => ""})
          else
            render_change(view, "select_provider_profile", %{"provider_profile_id" => "account-a"})

            render_change(view, "select_model", %{"model" => "claude-opus-5"})
            render_change(view, "select_reasoning_effort", %{"reasoning_effort" => "0"})
          end

          assert assigns(view)[:selected_model_spec] == selection
          view |> element("#workbench-github-button") |> render_click()
          await_github_issues(view)

          view
          |> element("#github-issues-modal button[phx-value-number='42']")
          |> render_click()

          # The markdown fetch is async; once it answers, the fix starts and the
          # owner navigates away. `assert_redirect/3` is the bounded await (the
          # same 30 s budget as every other async wait here) and returns the
          # flash carried by the redirect.
          flash = assert_redirect(view, destination, async_wait_budget())
          html = flash["info"]
          assert html =~ "task started with ID:"

          id = cleanup_launched_task(html)
          task = EvoGit.TaskRegistry.get_task(id)
          assert task.type == :evolve

          # The fix task runs on the SELECTION (the workspace point) and the
          # core's admission rewrites it to the workspace's PHYSICAL directory;
          # the point itself never survives into the stored opts.
          assert {:ok, physical} = EvoGit.VCT.physical_path(selection_point)
          assert task.opts[:path] == physical
          refute task.opts[:path] == selection_point
          assert task.opts[:mode] == "simple"
          assert task.opts[:objective] == "Fix Fix the thing\n\n" <> markdown

          if selection == %{} do
            assert_task_auto_selection(task)
          else
            assert_task_model_selection(task, selection)
          end

          # Follow the navigation the fix just pushed: the next selection is made
          # on the page the client lands on, and the modal is gone with it.
          {:ok, next_view, _html} = live(conn, destination)
          await_async_loads(next_view)
          await_github_button(next_view)
          refute has_element?(next_view, "#github-issues-modal")
          next_view
        end)
    end
  end

  describe "speed ↔ quality control" do
    setup do
      clear_projects()
      :ok
    end

    test "selecting fast threads :quality_level \"fast\" into the task opts", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      write_provider_profile_config()
      point_registry_at_test_config!()

      {:ok, view, _html} = live(conn, ~p"/projects")

      open_project!(view, tmp_dir)

      # Seed a real git repo so the doomed wrapper's life is pure validation
      # (make_git_repo!/1): the invalid node_path kills it at validation,
      # before any agent dispatch (see "task_submit clears the prompt").
      make_git_repo!(tmp_dir)
      await_async_loads(view)

      for level <- ["fast", "high_quality"] do
        render_click(view, "select_quality_level", %{"level" => level})
        assert assigns(view)[:quality_level] == level

        seq = assigns(view)[:task_launch_seq]

        _html =
          view
          |> element("#task-form")
          |> render_submit(%{
            prompt: "build me a thing",
            mode: "evolve_simple",
            node_path: "./nonexistent-dir"
          })

        html = await_task_launch(view, seq)
        assert html =~ "task started with ID:"
        task_id = cleanup_launched_task(html)
        task = EvoGit.TaskRegistry.get_task(task_id)

        assert quality_level_opt(task) == level
      end
    end

    test "the default balanced selection adds NO :quality_level opt", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      write_provider_profile_config()
      point_registry_at_test_config!()

      {:ok, view, _html} = live(conn, ~p"/projects")

      open_project!(view, tmp_dir)

      # Never touched → the assign keeps its "balanced" default.
      assert assigns(view)[:quality_level] == "balanced"

      make_git_repo!(tmp_dir)
      await_async_loads(view)

      _html =
        view
        |> element("#task-form")
        |> render_submit(%{
          prompt: "build me a thing",
          mode: "evolve_simple",
          node_path: "./nonexistent-dir"
        })

      html = await_task_launch(view)
      assert html =~ "task started with ID:"
      task_id = cleanup_launched_task(html)
      task = EvoGit.TaskRegistry.get_task(task_id)

      # "balanced" is identical to absent for the core, so the key is omitted.
      refute has_quality_level_opt?(task)
    end
  end
end
