defmodule EvoDashWeb.WorkbenchTopBar do
  @moduledoc """
  The workbench top bar's recent-projects quick switcher: ONE `<details>` in
  `#workbench-top-actions` listing at most eight workspace shortcuts, so a
  switch never has to go through the sidebar first.

  The rows are the SIDEBAR's rows (`EvoDashWeb.WorkbenchProjects`), read from
  the same `:project_registry` transport cache and shaped by the same helper —
  this component only asks for the top bar's own href (`wb_open: true`, i.e. a
  click opens the workspace instead of landing on the overview) and renders an
  empty state instead of a spinner, because "no recent workspaces" is a real,
  actionable answer rather than a load in progress.

  The registry read is a cross-node `:erpc`/GenServer call, so it never runs in
  this process: ONE component-owned `start_async` task per host that has a node
  (each call still inside `EvoDash.SafeCall.run/1`), keyed with the monotonic
  request sequence AND the host's node, so a result that arrives after a reset
  (a refresh, a project/node switch) is dropped instead of rendered.

  The bar also mounts `EvoDashWeb.WorkbenchGitHub` — the ONE owner of dashboard
  GitHub state — as its last action. The top bar resolves the two facts that
  component cannot know on its own: the PRIMARY member repository's OS path
  (from the SAME registry result the rows use, never a `vct:` point) and the
  parent's connection gate (`EvoDashWeb.RemoteGateComponents`).

  The GitHub selection is `active_project_path || project || cached`, where the
  cache is the transport-scoped `:active_project` entry written as
  `{node_id, selection}`: a page that passes no page-level project (every page
  but `/projects`) still resolves the last workspace the browser opened, while
  an entry recorded for another node is ignored. With no selection at all the
  cache get yields nil and the cluster renders nothing — absence stays a state.
  """

  use EvoDashWeb, :live_component

  alias EvoDash.{NodeContext, SafeCall, WorkbenchSidebarCache}
  alias EvoDashWeb.{DraftScope, RemoteGateComponents, WorkbenchComponent, WorkbenchProjects}
  alias EvoDashWeb.ProjectsLive.Workspace

  # The sidebar keeps its own cap (5, in `EvoDashWeb.WorkbenchComponent`): the
  # top bar is the wider "jump somewhere else" surface and STILL stays a short
  # menu, never a second projects page.
  @recent_project_limit 8

  # The assigns the layout feeds the switcher (`refresh` is handled and then
  # dropped: it is a one-shot instruction, never a stored state).
  @attrs [
    :project,
    :active_project_path,
    :node_id,
    :current_node,
    :targets,
    :statuses,
    :git_project,
    :launch
  ]

  attr :project, :string, default: nil
  attr :active_project_path, :string, default: nil
  attr :node_id, :string, default: nil
  attr :current_node, :atom, default: nil
  attr :targets, :list, default: []
  attr :statuses, :map, default: %{}
  attr :git_project, :string, default: nil
  attr :launch, :map, default: %{}
  attr :refresh, :boolean, default: false

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       project: nil,
       active_project_path: nil,
       selection: nil,
       node_id: nil,
       current_node: nil,
       targets: [],
       statuses: %{},
       git_project: nil,
       launch: %{},
       refresh: false,
       hosts: [],
       identity: nil,
       result: nil,
       pending: [],
       seq: 0
     )}
  end

  @impl true
  def update(%{refresh: true} = assigns, socket) do
    socket = socket |> assign(Map.take(assigns, @attrs)) |> resolve_active_project()
    hosts = WorkbenchComponent.hosts(socket.assigns.targets || [], socket.assigns.statuses || %{})

    socket =
      socket
      |> assign(hosts: hosts, identity: {socket.assigns.project, socket.assigns.node_id, hosts})
      # Forwarded to `WorkbenchGitHub` for THIS render only: the next page
      # render passes the attr default `false`, which clears it again.
      |> assign(:refresh, true)
      |> reset()

    {:ok, read(socket, false)}
  end

  def update(assigns, socket) do
    socket = socket |> assign(Map.take(assigns, @attrs)) |> resolve_active_project()
    hosts = WorkbenchComponent.hosts(socket.assigns.targets || [], socket.assigns.statuses || %{})
    identity = {socket.assigns.project, socket.assigns.node_id, hosts}

    socket =
      if socket.assigns.identity == identity do
        assign(socket, :hosts, hosts)
      else
        socket
        |> assign(hosts: hosts, identity: identity)
        |> reset()
      end

    # A plain re-render always resets the one-shot: it can never stay stuck at
    # `true` after a `send_update(refresh: true)` was delivered once.
    {:ok, socket |> assign(:refresh, false) |> read(true)}
  end

  # A component cannot own a `handle_info/2` (the message would land in the
  # parent LiveView), so the read is a component-owned `start_async` task whose
  # result LiveView routes back HERE. The key carries the request sequence and
  # the host's node, so a result of a previous scope is dropped, not rendered.
  @impl true
  def handle_async({:workbench_recent, seq, host_id, node}, result, socket) do
    if seq == socket.assigns.seq and live_host?(socket.assigns.hosts, host_id, node) do
      socket =
        socket
        |> assign(:pending, List.delete(socket.assigns.pending, {host_id, node}))
        |> record(host_id, async_entries(result))
        |> finish_read()

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def render(assigns) do
    rows =
      assigns.hosts
      |> WorkbenchProjects.recent_projects(
        assigns.result || %{},
        assigns.selection,
        assigns.node_id,
        wb_open: true
      )
      |> Enum.take(@recent_project_limit)

    assigns = assign(assigns, :rows, rows)

    ~H"""
    <div id="workbench-top-actions" class="workbench-top-actions">
      <%!-- zh_CN: 最近项目 — 顶栏的快速切换入口，不列出没有工作区的仓库 --%>
      <details id="workbench-recent" class="workbench-recent">
        <summary
          class="workbench-icon-button"
          aria-label={gettext("Recent projects")}
          title={gettext("Recent projects")}
        >
          <.icon name="hero-clock" class="size-5" />
        </summary>
        <div class="workbench-create-menu workbench-top-menu">
          <.link
            :for={{_host, row} <- @rows}
            navigate={row.href}
            class="workbench-row workbench-top-menu-item"
            aria-current={row.active && "page"}
          >
            <span class="workbench-top-menu-name">{row.name}</span>
            <span :if={row.repo not in [nil, ""]} class="workbench-top-menu-repo">{row.repo}</span>
          </.link>
          <%!-- An empty list is an answer, not a pending load: ONE entry point to
          the projects page, never a spinner. --%>
          <.link
            :if={@rows == []}
            navigate={WorkbenchComponent.navigation_path("/projects", @node_id)}
            class="workbench-row workbench-top-menu-item"
          >
            {gettext("No recent projects")}
          </.link>
        </div>
      </details>
      <%!-- zh_CN: GitHub Issues — 顶栏的仓库入口，由组件自身检测并发布状态 --%>
      <.live_component
        module={EvoDashWeb.WorkbenchGitHub}
        id="workbench-github-owner"
        project={@selection}
        active_project_path={@selection}
        git_project={@git_project}
        detection_path={detection_path(assigns)}
        current_node_id={@node_id}
        current_node={@current_node}
        targets={@targets}
        statuses={@statuses}
        gate_active?={gate_active?(assigns)}
        launch_assigns={@launch}
        refresh={@refresh}
      />
    </div>
    """
  end

  # -- GitHub owner inputs --------------------------------------------------

  # The path that may reach the `gh` seam: the PRIMARY member repository of the
  # selected workspace, resolved from the SAME registry result the rows use.
  # A `vct:` point is an identity, never a filesystem path — with no matching
  # workspace entry there is nothing to detect in.
  defp detection_path(assigns) do
    selection = assigns.selection

    entry =
      (assigns.result || %{})
      |> Map.get(assigns.node_id, [])
      |> List.wrap()
      |> Enum.find(&(is_map(&1) and Map.get(&1, :point) == selection))

    cond do
      is_map(entry) -> Workspace.primary_path(entry)
      is_binary(selection) and not DraftScope.point?(selection) -> selection
      true -> nil
    end
  end

  # -- selection ------------------------------------------------------------

  @doc """
  The top bar's GitHub selection: `active_project_path || project || cached`.

  `cached` is the transport-scoped `:active_project` value as it is stored,
  `{node_id, selection}`: an entry recorded for another node is ignored, so a
  node switch never reuses another node's project. Returns nil when no source
  carries a selection, which keeps the GitHub cluster off the page.
  """
  @spec resolve_selection(term(), term(), term(), term()) :: term()
  def resolve_selection(active_project_path, project, cached, node_id) do
    active_project_path || project || cached_selection(cached, node_id)
  end

  defp cached_selection({cached_node_id, selection}, node_id)
       when cached_node_id == node_id and is_binary(selection) and selection != "",
       do: selection

  defp cached_selection(_cached, _node_id), do: nil

  # ONE resolution for the whole cluster: the rows, the `WorkbenchGitHub`
  # identity and the upstream detection all read `:selection`, and a present
  # selection is remembered for the NEXT page on this transport.
  defp resolve_active_project(socket) do
    node_id = socket.assigns.node_id

    selection =
      resolve_selection(
        socket.assigns.active_project_path,
        socket.assigns.project,
        WorkbenchSidebarCache.get(socket, :active_project),
        node_id
      )

    socket = assign(socket, :selection, selection)

    if is_binary(selection) and selection != "" do
      WorkbenchSidebarCache.put(socket, :active_project, {node_id, selection})
      socket
    else
      socket
    end
  end

  # The parent's connection gate, computed from this bar's own statuses.
  defp gate_active?(assigns) do
    RemoteGateComponents.gate_active?(%{
      current_node_id: assigns.node_id,
      remote_status: Map.get(assigns.statuses || %{}, assigns.node_id)
    })
  end

  # -- read path ------------------------------------------------------------

  # `seed?` is false on a refresh: a refresh must re-read the servers, so the
  # transport cache is not consulted (it would hand back the value being
  # discarded). A seed only accelerates the first paint — it never cancels the
  # read, because a stale or empty cached roster must not answer for the
  # registry.
  defp read(socket, seed?) do
    {socket, seeded?} = if seed?, do: seed(socket), else: {socket, false}

    if seeded? or is_nil(socket.assigns.result), do: start_reads(socket), else: socket
  end

  # The SAME cache rule as the sidebar: only the entry written for THESE hosts
  # is a hit (a stale host list would list another node's workspaces). The seed
  # reports whether it landed, so `read/2` still starts the one read.
  defp seed(%{assigns: %{result: nil, hosts: hosts}} = socket) do
    case WorkbenchSidebarCache.get(socket, :project_registry) do
      {^hosts, projects} -> {assign(socket, :result, projects), true}
      _ -> {socket, false}
    end
  end

  defp seed(socket), do: {socket, false}

  defp start_reads(%{assigns: %{pending: []}} = socket) do
    if connected?(socket) do
      socket.assigns.hosts
      |> Enum.filter(& &1.node)
      |> Enum.reduce(socket, &start_host/2)
      |> finish_read()
    else
      socket
    end
  end

  defp start_reads(socket), do: socket

  defp start_host(host, socket) do
    key = {:workbench_recent, socket.assigns.seq, host.id, host.node}

    # `EvoDash.SafeCall.run/1` keeps the exit-safe boundary; `start_async`
    # delivers `{:ok, value}` or `{:exit, reason}` exactly once, so no bookkeeping
    # can wait forever on a spawn that never happened.
    socket =
      start_async(socket, key, fn ->
        SafeCall.run(fn ->
          if host.node, do: NodeContext.workspace_entries(host.node), else: []
        end)
      end)

    assign(socket, :pending, [{host.id, host.node} | socket.assigns.pending])
  end

  defp finish_read(%{assigns: %{pending: []}} = socket) do
    hosts = socket.assigns.hosts
    result = complete_result(hosts, socket.assigns.result || %{})

    WorkbenchSidebarCache.put(socket, :project_registry, {hosts, result})
    assign(socket, :result, result)
  end

  defp finish_read(socket), do: socket

  defp record(socket, host_id, entries) do
    assign(socket, :result, Map.put(socket.assigns.result || %{}, host_id, entries))
  end

  # `start_async` wraps the function's own value in `{:ok, value}` and a crash in
  # `{:exit, reason}`. A failed read (error tuple, non-list, exit) is a VALUE:
  # that host has no rows, recorded as `nil` exactly as a failed sidebar read is.
  defp async_entries({:ok, {:ok, entries}}) when is_list(entries), do: entries
  defp async_entries(_result), do: nil

  # Every CURRENT host gets a key, so the cache entry has the same shape the
  # sidebar writes (`%{host_id => [workspace_entry] | nil}`): a host without a
  # node reads as `[]` (nothing to ask), a failed read as `nil`.
  defp complete_result(hosts, result) do
    Map.new(hosts, fn host ->
      {host.id, Map.get(result, host.id) || if(host.node, do: nil, else: [])}
    end)
  end

  # The sequence is bumped on EVERY reset, so an in-flight task of the previous
  # scope can never land on the new one (its tag carries the old sequence).
  defp reset(socket) do
    assign(socket, result: nil, pending: [], seq: socket.assigns.seq + 1)
  end

  # A result is live only for the host/node it was started for: the node of a
  # reconnected target is a different process tree, so its rows are re-read.
  defp live_host?(hosts, host_id, node) do
    Enum.any?(hosts, &(&1.id == host_id and &1.node == node))
  end
end
