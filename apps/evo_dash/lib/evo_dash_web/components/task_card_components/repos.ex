defmodule EvoDashWeb.TaskCardComponents.Repos do
  @moduledoc """
  Per-repository facts for the task card.

  A WORKSPACE RUN is a multi-repo task (`docs/workspace-model.md` §3): its
  result carries `repos: %{member_id => %{commit_sha, branch_name, base_sha}}`
  with an entry per member — an UNCHANGED member keeps an entry with a nil
  branch ("no changes") — and the primary member is mirrored into the top-level
  `commit_sha`/`branch_name`.

  Three readers, one presentation:

    * `workspace_repos/2` — the roster-aware one: ONE entry per workspace
      member in MEMBER ORDER (primary first, never alphabetical), each
      `%{id, name, role, commit_sha, branch_name, changed?, known?}`;
    * `task_repos/2` — the COLLAPSED card's indicator: the roster from the task
      SUMMARY enriched by the lazily-fetched `detail` result for a workspace
      run (one entry per member even before that result lands, each carrying
      `known?: false` until the result reports it), and the RESULT's `repos` map
      (primary from the summary) for a legacy task — `nil` until that
      lazily-fetched detail reports a repository beyond the primary;
    * `result_repos/1` — the legacy result normalization (`repos` map with no
      roster around it): the `"primary"` entry first, then the rest sorted by
      id, so a task created before the workspace model renders unchanged.

  `result_repos_badges/1` renders either entry shape as one compact row per
  repository: a known entry shows its commit/branch and a muted "no changes"
  when its branch is nil, while an entry whose facts are not known yet renders
  the member name alone — unknown is never reported as "no changes".
  """

  use EvoDashWeb, :html

  alias EvoDashWeb.TaskCardComponents.{ResultRender, Workspace}
  alias EvoDashWeb.WorkspaceFacts

  # ---------------------------------------------------------------------------
  # Public helpers — workspace_repos/2 (roster-aware)
  # ---------------------------------------------------------------------------

  @doc """
  The workspace run's per-member repository entries, in MEMBER ORDER (primary
  first): `%{id, name, role, commit_sha, branch_name, changed?, known?}`.

  `subject` provides the roster (a task summary, an opts keyword list, a
  result — anything `EvoDashWeb.WorkspaceFacts` reads) and `result` the
  `repos` facts; when `result` is nil the subject's own result is used.

  `known?` states whether those facts exist yet: `false` while the resolved
  result reports no `repos` entry for the member (the member is on the roster,
  its outcome is simply not known yet), `true` once it does — and only then
  does `changed?` mean anything.

  Returns `nil` for a task that is not a workspace run, so the caller renders
  nothing and a legacy card is byte-identical.
  """
  @spec workspace_repos(term(), term()) :: [map()] | nil
  def workspace_repos(subject, result \\ nil) do
    if WorkspaceFacts.workspace?(subject) do
      resolved = if is_nil(result), do: WorkspaceFacts.result_of(subject), else: result
      reported = resolved |> WorkspaceFacts.result_repos() |> Map.keys() |> MapSet.new()

      entries =
        subject
        |> WorkspaceFacts.repo_entries(resolved)
        |> Enum.map(fn entry ->
          %{
            id: entry.id,
            name: entry.name || entry.id,
            role: entry.role,
            commit_sha: entry.commit_sha,
            branch_name: entry.branch_name,
            changed?: entry.changed?,
            known?: MapSet.member?(reported, entry.id)
          }
        end)

      case entries do
        [] -> nil
        entries -> entries
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Public helpers — task_repos/2 (COLLAPSED card indicator)
  # ---------------------------------------------------------------------------

  @doc """
  The COLLAPSED card's per-repo indicator.

  For a WORKSPACE run: one entry per member in MEMBER ORDER, derived from the
  summary's workspace roster and enriched by the lazily-fetched `detail`
  result. Every member is listed as soon as the roster is known — an entry
  whose member the result does not report yet carries `known?: false`, so the
  card shows the member without claiming an outcome (`nil` only when the
  roster itself is empty).

  For a LEGACY task (created before the workspace model): the primary entry
  comes from the summary's `commit_sha`/`branch_name` (filled in from the
  result's `primary` entry when the summary lacks them) and the remaining
  repository ids from the lazily-fetched detail result's `repos` map, ordered
  primary first. `nil` — so the caller renders nothing — before that detail has
  landed and for a result reporting no repository besides `"primary"`.

  TOTAL: `task` may be odd, `opts` nil, entries non-maps, `detail` nil or
  `:loading`/`:error` — none of it raises.
  """
  def task_repos(task, detail) do
    detail_result = detail_result(detail)

    if WorkspaceFacts.workspace?(task) do
      workspace_repos(task, detail_result)
    else
      legacy_task_repos(task, detail_result)
    end
  end

  # `detail.task`'s result — nil while the detail is missing, still loading or
  # errored out (all treated identically: no repositories reported).
  defp detail_result(%{state: :ok, task: lite}) when is_map(lite), do: Map.get(lite, :result)
  defp detail_result(_detail), do: nil

  # A legacy task (created before the workspace model) reports its repositories
  # from the RESULT alone: the primary entry comes from the SUMMARY (its
  # `commit_sha`/`branch_name`, filled in from the result's `primary` entry when
  # the summary lacks them) and every other repository id from the detail
  # result's `repos` map (`docs/workspace-model.md` §4 — a stored
  # `opts[:foreign_repos]` is never read). Nothing renders before the lazily
  # fetched detail lands, and a result reporting only `"primary"` is a
  # single-repo run.
  defp legacy_task_repos(task, detail_result) do
    detail_repos = result_repos(detail_result)

    if multi_repo_result?(detail_repos) do
      task = if is_map(task), do: task, else: %{}

      summary_primary = %{
        id: "primary",
        commit_sha: Map.get(task, :commit_sha),
        branch_name: Map.get(task, :branch_name)
      }

      [summary_primary | Enum.reject(detail_repos, &(&1.id == "primary"))]
      |> merge_detail_repos(detail_repos)
      |> primary_first()
    end
  end

  # The result makes a legacy task multi-repo when it reports ANY repository
  # besides the primary one: the primary is mirrored from the SUMMARY, so a
  # `repos` map carrying only `"primary"` is still a single-repo run.
  defp multi_repo_result?(repos) when is_list(repos) do
    length(repos) > 1 or Enum.any?(repos, &(&1.id != "primary"))
  end

  defp multi_repo_result?(_repos), do: false

  # A non-nil detail value wins over the summary value, a nil one keeps it.
  defp merge_detail_repos(entries, detail_repos) do
    Enum.reduce(detail_repos, entries, fn %{id: id} = detail_entry, acc ->
      case Enum.find_index(acc, &(&1.id == id)) do
        nil ->
          [detail_entry | acc]

        index ->
          List.update_at(acc, index, fn entry ->
            %{
              entry
              | commit_sha: detail_entry.commit_sha || entry.commit_sha,
                branch_name: detail_entry.branch_name || entry.branch_name
            }
          end)
      end
    end)
  end

  # ---------------------------------------------------------------------------
  # Public helpers — result_repos/1 (legacy result normalization)
  # ---------------------------------------------------------------------------

  @doc """
  Normalizes the `repos` result key into a deterministic list of per-repo
  entries `%{id:, commit_sha:, branch_name:}` — the `"primary"` repo first,
  then the remaining repos sorted by id. Returns `nil` when the result carries
  no usable `repos` map (legacy single-repo results, error/crash results,
  summary maps) so callers can guard with `if repos = result_repos(...) do` and
  render nothing.

  This is the ROSTER-LESS reader: it serves a result handed over without its
  task (`render_result_full/1` from the Full Result modal) and every task
  created before the workspace model. Use `workspace_repos/2` when the roster
  is available — member order and display names only come from it.

  Shape notes (see `EvoGit.Runtime.Helpers.report_map/5` + the Store Codec):
  the `repos` value is `%{repo_id => %{"commit_sha" => sha, "branch_name" =>
  branch | nil}}` with STRING keys — after the `EvoGit.Store.Codec` round trip
  the top-level `"repos"` key is NOT in `@result_data_fields`, so it stays a
  string key with string-keyed inner maps (unknown keys are never atomized).
  Both atom and string keys are read defensively so in-memory (pre-encode)
  results work identically. Non-map entries are dropped; a nil `branch_name`
  means "no changes".
  """
  def result_repos({:ok, data}) when is_map(data), do: result_repos(data)

  def result_repos(data) when is_map(data) do
    case Map.get(data, :repos) || Map.get(data, "repos") do
      repos when is_map(repos) and map_size(repos) > 0 ->
        entries =
          Enum.flat_map(repos, fn
            {id, entry} when is_map(entry) ->
              [
                %{
                  id: to_string(id),
                  commit_sha: Map.get(entry, :commit_sha) || Map.get(entry, "commit_sha"),
                  branch_name: Map.get(entry, :branch_name) || Map.get(entry, "branch_name")
                }
              ]

            _ ->
              []
          end)

        case entries do
          [] -> nil
          entries -> primary_first(entries)
        end

      _ ->
        nil
    end
  end

  def result_repos(_), do: nil

  # `"primary"` first (the legacy contract: always present), then the remaining
  # repos sorted by id for deterministic rendering.
  defp primary_first(entries) do
    {primary, rest} = Enum.split_with(entries, &(&1.id == "primary"))
    primary ++ Enum.sort_by(rest, & &1.id)
  end

  # ---------------------------------------------------------------------------
  # Public helpers — result_repos_badges/1 (shared badge row)
  # ---------------------------------------------------------------------------

  attr(:repos, :list, required: true)
  attr(:size_class, :string, default: "text-xs")

  @doc """
  Renders the per-repository commit/branch badges for a task result carrying
  the `repos` key: one compact row per repository —
  `name: <short sha> (<branch>)` — in the order the entries arrive (member
  order for a workspace run, primary first for a legacy result).

  An entry whose facts are not known yet (`known?: false` — a workspace member
  the run's result does not report) renders as JUST its name chip: no sha, no
  branch and no "no changes" claim, because an unknown outcome is not "no
  changes". A known entry with a nil branch renders a muted "no changes" — for
  EVERY such entry, not just the primary one: a workspace member without
  changes keeps its entry with a nil branch (`docs/workspace-model.md` §3).
  A sha always renders with its short form; the full value stays in the
  badge's `title`.
  """
  def result_repos_badges(assigns) do
    ~H"""
    <div class={["flex flex-wrap items-center gap-x-3 gap-y-1.5", @size_class]}>
      <%= for repo <- @repos do %>
        <% known? = facts_known?(repo) %>
        <span class="inline-flex items-center gap-1.5 min-w-0">
          <span class="badge badge-ghost font-mono font-medium">
            {repo_label(repo)}{if known?, do: ":"}
          </span>
          <%= if known? do %>
            <%= if sha = entry_binary(repo, :commit_sha) do %>
              <span class="badge badge-ghost font-mono" title={sha}>
                <.icon name="hero-code-bracket" class="size-3 mr-1 opacity-60" />
                {Workspace.short_sha(sha)}
              </span>
            <% end %>
            <%= if branch = entry_binary(repo, :branch_name) do %>
              <span class={ResultRender.branch_badge_class()}>
                <.icon name="hero-code-bracket-square" class="size-3 mr-1 shrink-0" />
                <span class="truncate min-w-0">{branch}</span>
              </span>
            <% else %>
              <span :if={no_changes?(repo)} class="badge badge-ghost font-mono opacity-60">
                <%!-- zh_CN: 该仓库本次无改动 --%>{gettext("no changes")}
              </span>
            <% end %>
          <% end %>
        </span>
      <% end %>
    </div>
    """
  end

  # An entry is "known" unless it explicitly says otherwise: a legacy entry
  # carries no `known?` key at all and always renders today's full row.
  defp facts_known?(repo), do: entry_field(repo, :known?, true) != false

  # A workspace entry carries a display name; a legacy entry is id-only.
  defp repo_label(repo) do
    case entry_field(repo, :name) do
      name when is_binary(name) and name != "" -> name
      _absent -> to_string(entry_field(repo, :id))
    end
  end

  # Workspace entries answer through `changed?`; a legacy entry has no such key,
  # so its historical rule (only the primary repo got the hint) still applies.
  defp no_changes?(repo) do
    case entry_field(repo, :changed?, :missing) do
      false -> true
      :missing -> entry_field(repo, :id) == "primary"
      _changed -> false
    end
  end

  # Reads one entry field without ever raising: `@repos` is a caller-supplied
  # list, so an odd (non-map) entry degrades to the default.
  defp entry_field(repo, key, default \\ nil) do
    case repo do
      %{} = map -> Map.get(map, key, default)
      _other -> default
    end
  end

  # A non-blank binary field (a sha / a branch name), or nil for anything else.
  defp entry_binary(repo, key) do
    case entry_field(repo, key) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          trimmed -> trimmed
        end

      _other ->
        nil
    end
  end
end
