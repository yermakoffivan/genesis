defmodule EvoDashWeb.WorkbenchGitHub do
  @moduledoc """
  The ONE owner of GitHub state for the workbench shell.

  It owns upstream detection, the repository status, the issue list with its
  open/closed/all filter, the issues modal and the "Fix this issue" flow — for
  EVERY page that mounts it, so a fix started here is identical to one started
  from any other page. The Source-Control pane (`EvoDashWeb.ProjectGit`) never
  issues its own detection: it renders the status this component publishes.

  All GitHub data access goes through the node-aware `EvoDash.NodeContext`
  (`gh` runs on the node where the repository lives — local or SSH remote; the
  dashboard never touches gh/git directly). Nothing blocks the caller's
  render: every call runs in a `start_async/4` task (the `EvoDash.Seam` runner
  is resolved in the LiveView process at dispatch time so tests can stub it)
  and reports back with an opaque `{ref, target_id, selection}` scope that is
  compared against the CURRENT request before the result is applied.

  The `detection_path` attr is the PRIMARY member repository's OS path the
  parent resolved — the ONLY path that reaches the `gh` seam. A `vct:` point is
  never given to gh: the selection (`active_project_path`) is only the
  staleness/execution identity.

  The mounting parent forwards its model-picker bundle through `launch_assigns`,
  because the shared launch policy needs it and without it a fix honestly
  refuses with `:model_selection_not_loaded`.
  """

  use EvoDashWeb, :live_component

  alias EvoDash.NodeContext
  alias EvoDash.SafeCall
  alias EvoDash.Seam
  alias EvoDash.WorkbenchSidebarCache
  alias EvoDashWeb.GitHubComponents
  alias EvoDashWeb.ProjectsLive.FixIssue
  alias EvoDashWeb.ProjectsLive.GitHub

  @issue_states ~w(open closed all)

  attr(:project, :string, default: nil, doc: "the displayed project (workbench selection)")
  attr(:active_project_path, :string, default: nil, doc: "the current selection (identity)")

  attr(:git_project, :string,
    default: nil,
    doc: "the project whose Source-Control pane renders this status"
  )

  attr(:detection_path, :string,
    default: nil,
    doc:
      "the PRIMARY member repository OS path the upstream is detected in; nil = no resolvable " <>
        "repository, hence no GitHub affordance"
  )

  attr(:current_node_id, :string, default: nil, doc: "the viewed SSH target id (nil = local)")
  attr(:current_node, :atom, default: nil, doc: "the viewed BEAM node (nil while pending)")
  attr(:targets, :list, default: [], doc: "the known remote targets")
  attr(:statuses, :map, default: %{}, doc: "the per-target connection statuses")

  attr(:gate_active?, :boolean,
    default: false,
    doc: "the parent's connection-gate flag (`RemoteGateComponents.gate_active?/1`)"
  )

  attr(:refresh, :boolean,
    default: false,
    doc: "one-shot `send_update` trigger that re-runs detection"
  )

  attr(:github_status, :map,
    default: nil,
    doc:
      "CACHE SEED only (`%{state: :ok | :error, owner:, repo:}`); never clobbers the live status"
  )

  attr(:launch_assigns, :map,
    default: %{},
    doc:
      "extra assigns for the shared launch policy (`LaunchOptions.apply/2`) — the parent " <>
        "page forwards its model-picker bundle here; this component's own attrs always win"
  )

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       github_status: nil,
       github_status_request: nil,
       github_modal_open: false,
       github_issues: GitHub.idle_issues(),
       github_issues_request: nil,
       github_fixing: nil,
       github_fix_request: nil,
       identity: nil,
       detect_key: nil
     )}
  end

  @impl true
  def update(assigns, socket) do
    prev_identity = socket.assigns.identity
    new_identity = {Map.get(assigns, :current_node_id), Map.get(assigns, :active_project_path)}
    prev_path = Map.get(socket.assigns, :detection_path)
    new_path = Map.get(assigns, :detection_path)
    seed = Map.get(assigns, :github_status)

    socket =
      socket
      |> assign(Map.drop(assigns, [:github_status, :refresh]))
      |> assign(:identity, new_identity)

    socket =
      cond do
        prev_identity != new_identity ->
          # The old `maybe_reset/2` semantics: a selection/node switch drops
          # every GitHub fact AND every request/scope key it guarded, so a
          # result spawned for the previous identity can never look current.
          socket
          |> reset_state()
          |> put_github_status(seed_status(seed))
          |> maybe_check()

        prev_path != new_path ->
          # Another repository behind the same selection: the old status is a
          # fact about a different repository, so it must not survive.
          socket
          |> put_github_status(nil)
          |> maybe_check()

        Map.get(assigns, :refresh) == true ->
          socket |> maybe_check(force: true)

        true ->
          socket
      end

    {:ok, assign(socket, :refresh, false)}
  end

  @impl true
  def handle_event("open_github_issues", _params, socket) do
    socket =
      socket
      |> assign(:github_modal_open, true)
      |> assign(:github_fixing, nil)
      |> assign(:github_fix_request, nil)
      |> assign(:github_issues, GitHub.idle_issues())

    {:noreply, fetch_issues(socket, "open")}
  end

  def handle_event("close_github_modal", _params, socket), do: {:noreply, close_modal(socket)}

  def handle_event("github_filter_state", %{"state" => state}, socket)
      when state in @issue_states do
    socket =
      if socket.assigns.github_modal_open,
        do: fetch_issues(socket, state),
        else: socket

    {:noreply, socket}
  end

  def handle_event("github_filter_state", _params, socket), do: {:noreply, socket}

  def handle_event("github_fix_issue", %{"number" => number}, socket) when is_binary(number) do
    case Integer.parse(number) do
      {issue_number, ""} when issue_number > 0 -> {:noreply, fix_issue(socket, issue_number)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("github_fix_issue", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_async({:github_status_result, path, node, scope}, async_result, socket) do
    {:noreply, handle_status_result(socket, path, node, payload(scope, async_result))}
  end

  def handle_async({:github_issues_result, path, node, state, scope}, async_result, socket) do
    {:noreply, handle_issues_result(socket, path, node, state, payload(scope, async_result))}
  end

  def handle_async({:github_fix_result, path, node, number, scope}, async_result, socket) do
    {:noreply, handle_fix_result(socket, path, node, number, payload(scope, async_result))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="workbench-github-owner" class="contents">
      <%!-- zh_CN: 按钮提示语 = 打开当前仓库的 GitHub issue 列表（不是“新建 issue”） --%>
      <button
        :if={github_button?(@github_status, assigns)}
        id="workbench-github-button"
        type="button"
        class="workbench-icon-button workbench-github-button"
        phx-click="open_github_issues"
        title={gettext("Open GitHub Issues")}
        aria-label={gettext("GitHub Issues")}
      >
        <.icon name="brand-github" class="size-4 shrink-0" />
        <span class="workbench-github-repo">{@github_status.owner}/{@github_status.repo}</span>
      </button>

      <EvoDashWeb.GitHubComponents.issues_modal
        :if={@github_modal_open}
        github_status={@github_status}
        issues={@github_issues}
        fixing={@github_fixing}
      />
    </div>
    """
  end

  # The button is the ONLY GitHub affordance: an unusable node or an
  # unresolved repository (or a failed check) renders nothing at all.
  defp github_button?(%{state: :ok, owner: owner, repo: repo}, assigns)
       when is_binary(owner) and is_binary(repo),
       do: GitHub.usable_node?(assigns)

  defp github_button?(_status, _assigns), do: false

  # --- upstream detection ---------------------------------------------------

  # `force` re-runs a FAILED check (a resolved check is never repeated).
  defp maybe_check(socket, opts \\ []) do
    force = Keyword.get(opts, :force, false)
    status = Map.get(socket.assigns, :github_status)
    path = Map.get(socket.assigns, :detection_path)
    key = {Map.get(socket.assigns, :identity), path}

    cond do
      not connected?(socket) ->
        socket

      not present?(path) ->
        # No repository behind this project → no GitHub affordance. Absence is
        # a state, so the pane renders nothing rather than a spinner.
        put_github_status(socket, nil)

      not GitHub.usable_node?(socket.assigns) ->
        socket

      not (is_nil(status) or (force and match?(%{state: :error}, status))) ->
        socket

      Map.get(socket.assigns, :detect_key) == key ->
        socket

      true ->
        socket
        |> assign(:detect_key, key)
        |> put_github_status(%{state: :checking, owner: nil, repo: nil})
        |> start_status_request(path)
    end
  end

  defp start_status_request(socket, path) do
    node = Map.get(socket.assigns, :current_node)
    scope = new_scope(socket)
    runner = Seam.get(:github_runner) || (&NodeContext.github_upstream/2)

    socket
    |> assign(:github_status_request, scope)
    |> start_async({:github_status_result, path, node, scope}, fn ->
      {:github_request, scope, guarded(fn -> runner.(node, path) end)}
    end)
  end

  # Applies ONLY the current request: a result for a previous selection/request
  # or a status that is no longer `:checking` is dropped.
  defp handle_status_result(socket, path, result_node, {:github_request, scope, result}) do
    if current_request?(socket, :github_status_request, scope, path, result_node) and
         match?(%{state: :checking}, socket.assigns[:github_status]) do
      status =
        case result do
          {:ok, %{gh_available: true, owner: owner, repo: repo}}
          when is_binary(owner) and is_binary(repo) ->
            %{state: :ok, owner: owner, repo: repo}

          _ ->
            %{state: :error, owner: nil, repo: nil}
        end

      socket
      |> assign(:github_status_request, nil)
      |> assign(:detect_key, nil)
      |> put_github_status(status)
    else
      socket
    end
  end

  defp handle_status_result(socket, _path, _result_node, _result), do: socket

  # --- issue list -----------------------------------------------------------

  defp fetch_issues(socket, state) do
    path = Map.get(socket.assigns, :detection_path)

    if GitHub.usable_node?(socket.assigns) and present?(path) do
      node = socket.assigns.current_node
      scope = new_scope(socket)
      runner = Seam.get(:github_issues_runner) || (&NodeContext.list_github_issues/3)

      socket
      |> assign(:github_issues, %{
        status: :loading,
        error: nil,
        state_filter: state,
        issues: []
      })
      |> assign(:github_issues_request, scope)
      |> start_async({:github_issues_result, path, node, state, scope}, fn ->
        {:github_request, scope, guarded(fn -> runner.(node, path, state: state) end)}
      end)
    else
      # Unresolvable repository or unusable node: the modal stays open
      # unfetched instead of settling into an error.
      socket
    end
  end

  defp handle_issues_result(socket, path, result_node, state, {:github_request, scope, result}) do
    issues = socket.assigns.github_issues

    if current_request?(socket, :github_issues_request, scope, path, result_node) and
         socket.assigns.github_modal_open and issues.status == :loading and
         state == issues.state_filter do
      issues =
        case result do
          {:ok, list} when is_list(list) ->
            %{issues | status: :ok, error: nil, issues: list}

          {:error, reason} ->
            %{issues | status: :error, error: reason, issues: []}

          _ ->
            %{issues | status: :error, error: :fetch_failed, issues: []}
        end

      socket
      |> assign(:github_issues_request, nil)
      |> assign(:github_issues, issues)
    else
      socket
    end
  end

  defp handle_issues_result(socket, _path, _result_node, _state, _result), do: socket

  # --- fix issue ------------------------------------------------------------

  defp fix_issue(socket, number) do
    path = Map.get(socket.assigns, :detection_path)

    if socket.assigns.github_modal_open and GitHub.usable_node?(socket.assigns) and
         present?(path) and socket.assigns.github_fixing != number do
      node = socket.assigns.current_node
      scope = new_scope(socket)
      runner = Seam.get(:github_issue_markdown_runner) || (&NodeContext.github_issue_markdown/3)

      socket
      |> assign(:github_fixing, number)
      |> assign(:github_fix_request, scope)
      |> start_async({:github_fix_result, path, node, number, scope}, fn ->
        {:github_request, scope, guarded(fn -> runner.(node, path, number) end)}
      end)
    else
      socket
    end
  end

  defp handle_fix_result(socket, path, result_node, number, {:github_request, scope, result}) do
    if current_request?(socket, :github_fix_request, scope, path, result_node) and
         socket.assigns.github_modal_open and is_integer(number) and number > 0 and
         socket.assigns.github_fixing == number do
      socket =
        socket
        |> assign(:github_fixing, nil)
        |> assign(:github_fix_request, nil)

      case result do
        {:ok, markdown} when is_binary(markdown) ->
          start_fix_task(socket, number, markdown)

        {:error, reason} ->
          put_flash(socket, :error, GitHubComponents.error_message(reason))

        _ ->
          put_flash(socket, :error, GitHubComponents.error_message(:fetch_failed))
      end
    else
      socket
    end
  end

  defp handle_fix_result(socket, _path, _result_node, _number, _result), do: socket

  # The admission path is the SELECTION (a workspace's exec path is its own
  # point), never the detected primary member path.
  defp start_fix_task(socket, number, markdown) do
    title =
      case Enum.find(socket.assigns.github_issues.issues, &(&1[:number] == number)) do
        nil -> "GitHub issue ##{number}"
        issue -> GitHub.issue_title(issue, number)
      end

    extra =
      case Map.get(socket.assigns, :launch_assigns) do
        map when is_map(map) -> map
        _ -> %{}
      end

    case FixIssue.start(Map.merge(extra, socket.assigns), title, markdown) do
      {:ok, task, destination_url} ->
        socket
        |> put_flash(
          :info,
          gettext("%{type} task started with ID: %{id}", type: "Evolve", id: task.id)
        )
        |> close_modal()
        |> push_navigate(to: destination_url)

      # A refusal keeps the modal open: nothing was started, so nothing is
      # navigated to and no success is faked.
      {:error, message} ->
        put_flash(socket, :error, message)
    end
  end

  defp close_modal(socket) do
    assign(socket,
      github_modal_open: false,
      github_issues: GitHub.idle_issues(),
      github_fixing: nil,
      github_issues_request: nil,
      github_fix_request: nil
    )
  end

  # --- shared plumbing ------------------------------------------------------

  defp reset_state(socket) do
    assign(socket,
      github_status: nil,
      github_status_request: nil,
      github_modal_open: false,
      github_issues: GitHub.idle_issues(),
      github_issues_request: nil,
      github_fixing: nil,
      github_fix_request: nil,
      detect_key: nil
    )
  end

  # ONE publisher for every status transition: the transport-scoped sidebar
  # cache (so a remount of this component or the Source-Control pane re-seeds
  # instead of re-detecting) and the mounted `EvoDashWeb.ProjectGit` (which is
  # present on pages that render the git pane; a missing component only logs).
  defp put_github_status(socket, status) do
    if Map.get(socket.assigns, :github_status) == status do
      socket
    else
      WorkbenchSidebarCache.put(
        socket,
        :github_status,
        {{Map.get(socket.assigns, :current_node_id),
          Map.get(socket.assigns, :active_project_path)}, status}
      )

      Phoenix.LiveView.send_update(EvoDashWeb.ProjectGit,
        id: "workbench-git-content",
        github_status: status
      )

      assign(socket, :github_status, status)
    end
  end

  # A cache seed is only usable when it is a SETTLED check.
  defp seed_status(%{state: state} = status) when state in [:ok, :error], do: status
  defp seed_status(_status), do: nil

  defp new_scope(socket) do
    {make_ref(), Map.get(socket.assigns, :current_node_id),
     Map.get(socket.assigns, :active_project_path)}
  end

  # The stored scope carries the SELECTION at spawn time, so a selection change
  # drops an in-flight result even though the `path` argument (the detected
  # repository, e.g. a workspace's primary member) differs from it by design.
  defp current_request?(socket, key, {ref, target_id, selection} = scope, _path, result_node)
       when is_reference(ref) do
    GitHub.usable_node?(socket.assigns) and socket.assigns[key] == scope and
      target_id == Map.get(socket.assigns, :current_node_id) and
      selection == Map.get(socket.assigns, :active_project_path) and
      result_node == Map.get(socket.assigns, :current_node)
  end

  defp current_request?(_socket, _key, _scope, _path, _result_node), do: false

  # The async fun's whole body: the runner call, with every failure mode — a
  # dead node, an RPC timeout, a raise — turned into a value.
  defp guarded(fun) do
    case SafeCall.run(fun) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp payload(_scope, {:ok, payload}), do: payload
  defp payload(scope, {:exit, reason}), do: {:github_request, scope, {:error, reason}}

  defp present?(value), do: is_binary(value) and value != ""
end
