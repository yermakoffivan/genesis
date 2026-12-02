defmodule EvoGit.Store.Operations.WorkspaceLinks do
  @moduledoc """
  Task → workspace ANNOTATION operations for the EvoGit task store.

  These are the ONLY writers of `tasks.linked_workspace_point` (migration 13),
  and they are deliberately NON-EXECUTION: nothing here reads or writes a task
  fact. The annotation is a purely descriptive "this legacy project task
  belongs to workspace `vct:///workspaces/<slug>`" marker, so a workspace-scoped
  filter/overview can include tasks that ran before the workspace model
  existed.

  ## What a write here NEVER touches

    * `tasks.opts` — `:workspace` in that JSON column is the ONE execution-mode
      switch (`EvoGit.TaskRegistry`'s `TaskExecutor`); only
      `relink_workspace_point/3` rewrites the POINT STRINGS inside it, and only
      where the stored value is exactly the old point;
    * `tasks.project_path` — the legacy column name for the task's RESOLVED
      execution path (the workspace directory for a workspace run) stays
      authoritative for every path-keyed read;
    * `tasks.updated_at` — a link is an annotation, not a task update, so the
      changed-since / list ordering of the task is unaffected;
    * `%EvoGit.TaskInfo{}` — the annotation is not a domain field, so it can
      never round-trip through `put_task/2` (which additionally EXCLUDES the
      column from its conflict replacement — see
      `EvoGit.Store.Operations.Tasks.put_task/2`).

  ## `link_tasks_to_workspaces/2`

  `pairs` is `[{os_path, workspace_point}]` — one OS path of a legacy project
  task and the workspace point that now groups its project. Each pair is
  ONE `UPDATE … WHERE project_path = ? AND linked_workspace_point IS NULL
  AND <not already workspace-scoped>`, all of them inside ONE `:immediate`
  transaction, so a caller sees either none or all of the links.

  The `<not already workspace-scoped>` guard keeps a task that is ALREADY a
  workspace task out of the annotation (it would be a second, contradictory
  source of truth):

      json_valid(opts) = 0
      OR (json_extract(opts, '$.workspace_point') IS NULL
          AND (json_extract(opts, '$.vct_point') IS NULL
               OR json_extract(opts, '$.vct_point') NOT LIKE 'vct:///workspaces/%'))

  `json_valid(opts) = 0` covers a NULL/unparseable `opts` cell (a legacy row),
  which is exactly the row this operation is FOR.

  ## `relink_workspace_point/3`

  The follow-up repair path for a workspace whose SLUG changed: (a) every row
  annotated with `old_point` is re-annotated with `new_point`, and (b) the JSON
  references to the old point are rewritten — `$.vct_point`,
  `$.workspace_point` and `$.workspace.point` — but ONLY where the current
  value equals `old_point`. Because `json_set/3` CREATES a missing path, each
  rewrite is guarded by an EQUALITY on that same path (`json_extract(opts, path)
  = old_point`, which is SQL NULL — hence false — when the key is absent), so
  no key is ever invented and every other key keeps its stored value.

  ## Idempotency

  Both mutations are IDEMPOTENT: `link_tasks_to_workspaces/2` only fills a NULL
  annotation, and `relink_workspace_point/3` only rewrites values that still
  name the OLD point, so a re-run changes nothing and reports `0` (and an
  `old_point == new_point` call short-circuits to zeros).

  ## Crash philosophy (inherited from the sibling Operations modules)

  There is NO try/rescue: a failed statement raises out of `EvoGit.Repo.*` and
  the facade converts the disk-full class to `{:error, :disk_full}` at its write
  choke point (`write_call/2`), or crashes the store for a genuinely broken
  database. Bad INPUT is never an error — a pair that is not
  `{binary, binary}` is skipped, and non-binary arguments answer the documented
  zero result.
  """

  import Ecto.Query

  require Logger

  alias EvoGit.Repo
  alias EvoGit.Store.RepoScope
  alias EvoGit.Store.Schemas.TaskRowRaw

  @typedoc "One `{os_path, workspace_point}` annotation pair."
  @type pair :: {String.t(), String.t()}

  # The JSON keys a workspace point can be persisted under (see the moduledoc):
  # the admission-written `$.vct_point`, the workspace-run `$.workspace_point`
  # and `$.workspace.point` inside the workspace map.
  @vct_point_key "$.vct_point"
  @workspace_point_key "$.workspace_point"
  @workspace_map_point_key "$.workspace.point"

  @doc """
  Annotates legacy project tasks with the workspace that groups their
  repository.

  `pairs` is `[{os_path, workspace_point}]`; malformed entries (anything that
  is not a `{binary, binary}` pair) are SKIPPED, so a caller's dirty input can
  never raise here.

  Returns `{:ok, updated_count}` — the number of rows annotated by THIS call (a
  row already carrying a non-NULL annotation, or already a workspace-scoped
  task, is never matched, so a re-run reports `0`). `{:error, :disk_full}`
  propagates from the facade's write choke point like every other write.
  """
  @spec link_tasks_to_workspaces(pid(), [term()]) :: {:ok, non_neg_integer()}
  def link_tasks_to_workspaces(repo, pairs) do
    case valid_pairs(pairs) do
      [] ->
        {:ok, 0}

      valid ->
        RepoScope.with_repo(repo, fn ->
          {:ok, updated} =
            Repo.transaction(
              fn ->
                Enum.reduce(valid, 0, fn {path, point}, acc ->
                  acc + link_pair(path, point)
                end)
              end,
              mode: :immediate
            )

          {:ok, updated}
        end)
    end
  end

  @doc """
  Re-points the workspace annotation after a workspace SLUG change.

  (a) every row whose `linked_workspace_point` equals `old_point` is
  re-annotated with `new_point`, and (b) the JSON references to `old_point`
  stored under `$.vct_point`, `$.workspace_point` and `$.workspace.point` are
  rewritten in the SAME rows/table — but only where the current value equals
  `old_point`, so no key is invented and no other value changes.

  Returns `{:ok, %{linked: n, rewritten: m}}` where `n` counts the re-annotated
  rows and `m` the rows whose stored JSON references were rewritten.
  Non-binary arguments answer `{:ok, %{linked: 0, rewritten: 0}}`, and an
  `old_point == new_point` call is a zero-reporting no-op (idempotent re-run).
  `updated_at` is never bumped. `{:error, :disk_full}` propagates like every
  other write.
  """
  @spec relink_workspace_point(pid(), term(), term()) ::
          {:ok, %{linked: non_neg_integer(), rewritten: non_neg_integer()}}
  def relink_workspace_point(repo, old_point, new_point)

  def relink_workspace_point(_repo, old_point, _new_point) when not is_binary(old_point),
    do: {:ok, %{linked: 0, rewritten: 0}}

  def relink_workspace_point(_repo, _old_point, new_point) when not is_binary(new_point),
    do: {:ok, %{linked: 0, rewritten: 0}}

  def relink_workspace_point(_repo, point, point), do: {:ok, %{linked: 0, rewritten: 0}}

  def relink_workspace_point(repo, old_point, new_point) do
    RepoScope.with_repo(repo, fn ->
      {:ok, counts} =
        Repo.transaction(
          fn ->
            # Counted BEFORE any rewrite (same transaction, same snapshot):
            # the total must be the number of DISTINCT rows held by the old
            # point, not a sum over the three per-key statements below.
            rewritten = count_json_references(old_point)

            {linked, _} =
              TaskRowRaw
              |> where([t], t.linked_workspace_point == ^old_point)
              |> Repo.update_all(set: [linked_workspace_point: new_point])

            rewrite_reference(@vct_point_key, old_point, new_point)
            rewrite_reference(@workspace_point_key, old_point, new_point)
            rewrite_reference(@workspace_map_point_key, old_point, new_point)

            %{linked: linked, rewritten: rewritten}
          end,
          mode: :immediate
        )

      {:ok, counts}
    end)
  end

  @doc """
  Counts the tasks annotated with `workspace_point` (`COUNT(*)` on the
  annotation column, served by `idx_tasks_linked_workspace_point`).

  A cheap read — it never decodes a row. A non-binary argument answers `0`.
  """
  @spec count_tasks_linked_to(pid(), term()) :: non_neg_integer()
  def count_tasks_linked_to(repo, workspace_point) when is_binary(workspace_point) do
    RepoScope.with_repo(repo, fn ->
      TaskRowRaw
      |> where([t], t.linked_workspace_point == ^workspace_point)
      |> Repo.aggregate(:count)
    end)
  end

  def count_tasks_linked_to(_repo, _workspace_point), do: 0

  ## Private — input validation

  # Only `{binary, binary}` pairs are meaningful; everything else is skipped
  # (never an error: this is an annotation backfill, and one bad entry must not
  # take the batch down).
  defp valid_pairs(pairs) when is_list(pairs) do
    Enum.flat_map(pairs, fn
      {path, point} when is_binary(path) and is_binary(point) -> [{path, point}]
      _other -> []
    end)
  end

  defp valid_pairs(_other), do: []

  ## Private — writes

  # ONE statement per pair: annotate every non-workspace-scoped project task of
  # that OS path whose annotation is still NULL. `Repo.update_all/2` writes
  # ONLY `linked_workspace_point`, so `updated_at`/`opts`/`project_path` are
  # untouched.
  defp link_pair(path, point) do
    {count, _} =
      TaskRowRaw
      |> where([t], t.project_path == ^path and is_nil(t.linked_workspace_point))
      |> where([t], ^not_workspace_scoped())
      |> Repo.update_all(set: [linked_workspace_point: point])

    count
  end

  # The "already a workspace task" guard (see the moduledoc). Expressed as a
  # literal SQL fragment because it is three `json_extract` probes in one
  # predicate; `json_valid` comes FIRST so malformed/legacy `opts` text is
  # admitted (it IS the legacy shape this operation exists for) instead of
  # raising inside `json_extract`.
  defp not_workspace_scoped do
    dynamic(
      [t],
      fragment(
        "(json_valid(?) = 0 OR (json_extract(?, '$.workspace_point') IS NULL AND (json_extract(?, '$.vct_point') IS NULL OR json_extract(?, '$.vct_point') NOT LIKE 'vct:///workspaces/%')))",
        t.opts,
        t.opts,
        t.opts,
        t.opts
      )
    )
  end

  # Rewrites ONE JSON key of every row whose stored value at that same key is
  # exactly `old_point`.
  #
  # Raw SQL on purpose: `json_set(opts, <path>, <value>)` must be applied to
  # the column's CURRENT value, and the WHERE clause has to repeat the same
  # dynamic JSON path — Ecto's `update_all/2` only accepts literal values in
  # `set:`, so the equivalent Ecto query cannot exist. Every placeholder is a
  # bound parameter (no interpolation), and the equality guard means
  # `json_set/3` never creates a key that was not already there.
  defp rewrite_reference(json_path, old_point, new_point) do
    %{num_rows: rows} =
      Repo.query!(
        "UPDATE tasks SET opts = json_set(opts, ?, ?) " <>
          "WHERE json_valid(opts) AND json_extract(opts, ?) = ?",
        [json_path, new_point, json_path, old_point]
      )

    if rows > 0 do
      Logger.debug(
        "Store: re-linked #{rows} task row(s) — rewrote #{json_path} " <>
          "from #{old_point} to #{new_point}"
      )
    end

    rows
  end

  # How many rows hold `point` under ANY of the three JSON keys — the DISTINCT
  # row count `relink_workspace_point/3` reports as `rewritten`.
  defp count_json_references(point) do
    TaskRowRaw
    |> where(
      [t],
      fragment(
        "json_valid(?) AND (json_extract(?, '$.vct_point') = ? OR json_extract(?, '$.workspace_point') = ? OR (json_type(?, '$.workspace.point') = 'text' AND json_extract(?, '$.workspace.point') = ?))",
        t.opts,
        t.opts,
        ^point,
        t.opts,
        ^point,
        t.opts,
        t.opts,
        ^point
      )
    )
    |> Repo.aggregate(:count)
  end
end
