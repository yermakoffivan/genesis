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
      `%{id, name, role, commit_sha, branch_name, changed?}`;
    * `task_repos/2` — the COLLAPSED card's indicator: the roster from the task
      SUMMARY enriched by the lazily-fetched `detail` result, and `nil` for a
      legacy task (or a workspace run whose result has not landed);
    * `result_repos/1` — the legacy result normalization (`repos` map with no
      roster around it): the `"primary"` entry first, then the rest sorted by
      id, so a task created before the workspace model renders unchanged.

  `result_repos_badges/1` renders either entry shape as one compact row per
  repository, and a muted "no changes" for EVERY entry whose branch is nil.
  """

  use EvoDashWeb, :html

  alias EvoDashWeb.TaskCardComponents.{ResultRender, Workspace}
  alias EvoDashWeb.WorkspaceFacts

  # ---------------------------------------------------------------------------
  # Public helpers — workspace_repos/2 (roster-aware)
  # ---------------------------------------------------------------------------

  @doc """
  The workspace run's per-member repository entries, in MEMBER ORDER (primary
  first): `%{id, name, role, commit_sha, branch_name, changed?}`.

  `subject` provides the roster (a task summary, an opts keyword list, a
  result — anything `EvoDashWeb.WorkspaceFacts` reads) and `result` the
  `repos` facts; when `result` is nil the subject's own result is used.

  Returns `nil` for a task that is not a workspace run, so the caller renders
  nothing and a legacy card is byte-identical.
  """
  @spec workspace_repos(term(), term()) :: [map()] | nil
  def workspace_repos(subject, result \\ nil) do
    if WorkspaceFacts.workspace?(subject) do
      entries =
        if is_nil(result) do
          WorkspaceFacts.repo_entries(subject)
        else
          WorkspaceFacts.repo_entries(subject, result)
        end
        |> Enum.map(fn entry ->
          %{
            id: entry.id,
            name: entry.name || entry.id,
            role: entry.role,
            commit_sha: entry.commit_sha,
            branch_name: entry.branch_name,
            changed?: entry.changed?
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
  result. While no result has landed there is no per-repo outcome to report, so
  the indicator is `nil` (the workspace badges and the VCT point identify the
  task instead).

  For a LEGACY task (created before the workspace model): the primary entry
  comes from the summary's `commit_sha`/`branch_name`, the extra repository ids
  from the summary's persisted legacy `opts[:foreign_repos]` list, and both are
  enriched by the lazily-fetched detail result's `repos` map (a non-nil detail
  value wins). `nil` — so the caller renders nothing — for a single-repo task.

  TOTAL: `task` may be odd, `opts` nil, entries non-maps, `detail` nil or
  `:loading`/`:error` — none of it raises.
  """
  def task_repos(task, detail) do
    detail_result = detail_result(detail)

    if WorkspaceFacts.workspace?(task) do
      case WorkspaceFacts.result_repos(detail_result) do
        empty when map_size(empty) == 0 -> nil
        _reported -> workspace_repos(task, detail_result)
      end
    else
      legacy_task_repos(task, detail_result)
    end
  end

  # `detail.task`'s result — nil while the detail is missing, still loading or
  # errored out (all treated identically: no enrichment).
  defp detail_result(%{state: :ok, task: lite}) when is_map(lite), do: Map.get(lite, :result)
  defp detail_result(_detail), do: nil

  # A legacy multi-repo task (created before the workspace model): the primary
  # repo comes from the SUMMARY, the remaining repos from the summary's
  # persisted legacy `opts[:foreign_repos]` list, and both are enriched by the
  # detail result's `repos` map once it has landed. A single-repo task renders
  # no indicator at all.
  defp legacy_task_repos(task, detail_result) do
    task = if is_map(task), do: task, else: %{}

    summary_primary = %{
      id: "primary",
      commit_sha: Map.get(task, :commit_sha),
      branch_name: Map.get(task, :branch_name)
    }

    summary_foreign = foreign_repo_entries(Map.get(task, :opts))
    detail_repos = result_repos(detail_result)

    if summary_foreign == [] and not multi_repo_result?(detail_repos) do
      nil
    else
      [summary_primary | summary_foreign]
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

  # LEGACY compatibility shim: a task created before the workspace model
  # persists its extra repositories as a legacy `opts[:foreign_repos]` list of
  # structs or maps. Only the stable `id` is used — the card never reports a
  # foreign repo's path, description or writability — and the opt is read
  # STRUCTURALLY, so there is no dependency on `EvoGit.Core.ForeignRepo`.
  # Decoded opts keep an unknown key in its STORED spelling, so both
  # `:foreign_repos` and `"foreign_repos"` are accepted. Entries without a
  # usable string id, and any entry whose id is `"primary"`, are skipped.
  defp foreign_repo_entries(opts) do
    opts
    |> foreign_repo_list()
    |> Enum.flat_map(fn entry ->
      case foreign_repo_id(entry) do
        nil -> []
        id -> [%{id: id, commit_sha: nil, branch_name: nil}]
      end
    end)
  end

  defp foreign_repo_list(opts) when is_list(opts) do
    Enum.find_value(opts, [], fn
      {key, repos} when key in [:foreign_repos, "foreign_repos"] and is_list(repos) -> repos
      _other -> nil
    end)
  end

  defp foreign_repo_list(opts) when is_map(opts) do
    case Map.get(opts, :foreign_repos) || Map.get(opts, "foreign_repos") do
      repos when is_list(repos) -> repos
      _absent -> []
    end
  end

  defp foreign_repo_list(_opts), do: []

  defp foreign_repo_id(entry) when is_map(entry) do
    case Map.get(entry, :id) || Map.get(entry, "id") do
      id when is_binary(id) and id != "" and id != "primary" -> id
      _absent -> nil
    end
  end

  defp foreign_repo_id(_entry), do: nil

  # A non-nil detail value wins over the summary value, a nil one keeps it.
  defp merge_detail_repos(entries, detail_repos) when is_list(detail_repos) do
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

  defp merge_detail_repos(entries, _detail_repos), do: entries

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

  A nil branch renders a muted "no changes" — for EVERY entry, not just the
  primary one: a workspace member without changes keeps its entry with a nil
  branch (`docs/workspace-model.md` §3). A sha always renders with its short
  form; the full value stays in the badge's `title`.
  """
  def result_repos_badges(assigns) do
    ~H"""
    <div class={["flex flex-wrap items-center gap-x-3 gap-y-1.5", @size_class]}>
      <%= for repo <- @repos do %>
        <span class="inline-flex items-center gap-1.5 min-w-0">
          <span class="badge badge-ghost font-mono font-medium">
            {repo_label(repo)}:
          </span>
          <%= if repo.commit_sha do %>
            <span class="badge badge-ghost font-mono" title={repo.commit_sha}>
              <.icon name="hero-code-bracket" class="size-3 mr-1 opacity-60" />
              {Workspace.short_sha(repo.commit_sha)}
            </span>
          <% end %>
          <%= if repo.branch_name do %>
            <span class={ResultRender.branch_badge_class()}>
              <.icon name="hero-code-bracket-square" class="size-3 mr-1 shrink-0" />
              <span class="truncate min-w-0">{repo.branch_name}</span>
            </span>
          <% else %>
            <span :if={no_changes?(repo)} class="badge badge-ghost font-mono opacity-60">
              <%!-- zh_CN: 该仓库本次无改动 --%>{gettext("no changes")}
            </span>
          <% end %>
        </span>
      <% end %>
    </div>
    """
  end

  # A workspace entry carries a display name; a legacy entry is id-only.
  defp repo_label(repo) do
    case Map.get(repo, :name) do
      name when is_binary(name) and name != "" -> name
      _absent -> to_string(repo.id)
    end
  end

  # Workspace entries answer through `changed?`; a legacy entry has no such key,
  # so its historical rule (only the primary repo got the hint) still applies.
  defp no_changes?(repo) do
    case Map.fetch(repo, :changed?) do
      {:ok, changed?} -> changed? == false
      :error -> repo.id == "primary"
    end
  end
end
