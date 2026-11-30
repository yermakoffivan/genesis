defmodule EvoGit.TaskRegistry.MergeContextTest do
  @moduledoc """
  Tests for `EvoGit.TaskRegistry.MergeContext` — the merge-conflict-resolution
  context builder used by TaskExecutor when an evolve task is created with
  `:merge_from`/`:merge_target` opts.

  Uses `EvoGit.TaskRegistryCase` for an isolated Store + TaskRegistry on a
  temporary SQLite database, mirroring the persistence-test fixture pattern, so
  `EvoGit.TaskRegistry.get_task/1` returns persisted `%TaskInfo{}` fixtures.

  The TaskExecutor integration hook (`execute_task(:evolve, ...)`) is
  deliberately NOT tested here — it would invoke the full Evolution runtime
  (LLM). The pure `MergeContext` functions are the coverage.

  The pure `build_merge_context_block/2` tests now live in
  `EvoGit.TaskRegistry.MergeContextBlockTest` (`async: true`) — they build a
  local `%TaskInfo{}` and never touch the Store or the registry, so they do not
  need this module's heavy fixture.

  Runs `async: true`: the `EvoGit.TaskRegistryCase` fixture is an isolated
  `EvoGit.Store` + `EvoGit.TaskRegistry` under UNIQUE registered names, and the
  test process is pointed at them via the process dictionary — so
  `EvoGit.TaskRegistry.get_task/1` and `store()` resolve to this test's own
  instances and no BEAM-global state (app env, `:evogit_*` ETS, global
  scheduler config) is mutated. Task ids are per-test unique.
  """

  use EvoGit.TaskRegistryCase, async: true

  alias EvoGit.Core.Workspace
  alias EvoGit.TaskRegistry.MergeContext

  describe "apply_merge_context/4" do
    test "strips merge keys, overrides starting_commit, and prepends the block" do
      prev =
        insert_prev_task!(
          opts: [
            path: "/tmp/merge-context-prev",
            mode: "simple"
          ]
        )

      # Persisted round trip: the registry hands back a `%TaskInfo{}`.
      fetched = TaskRegistry.get_task(prev.id)
      assert %TaskInfo{} = fetched

      result =
        MergeContext.apply_merge_context(caller_opts(prev.id), "next_task_id", prev.id, "main")

      refute Keyword.has_key?(result, :merge_from)
      refute Keyword.has_key?(result, :merge_target)

      # Unrelated caller opts pass through untouched.
      assert Keyword.get(result, :path) == "/tmp/merge-context-next"
      assert Keyword.get(result, :mode) == "simple"

      # The previous task's end commit overrides the caller's starting_commit.
      assert Keyword.get(result, :starting_commit) == "commit222"
      assert Keyword.get(result, :starting_commit) == fetched.commit_sha

      # Objective = context block + blank line + original objective.
      block = MergeContext.build_merge_context_block(fetched, "main")
      objective = Keyword.get(result, :objective)
      assert String.starts_with?(objective, block)
      assert objective == block <> "\n\n" <> "Resolve the conflict on the merged code."
    end

    test "preserves the caller's starting_commit when the previous task's commit_sha is nil or empty" do
      prev_nil = insert_prev_task!(commit_sha: nil)

      result_nil =
        MergeContext.apply_merge_context(caller_opts(prev_nil.id), "task_1", prev_nil.id, "main")

      assert Keyword.get(result_nil, :starting_commit) == "caller_start"

      prev_empty = insert_prev_task!(commit_sha: "")

      result_empty =
        MergeContext.apply_merge_context(
          caller_opts(prev_empty.id),
          "task_2",
          prev_empty.id,
          "main"
        )

      assert Keyword.get(result_empty, :starting_commit) == "caller_start"
    end

    test "returns the stripped opts unchanged when the previous task is not found" do
      merge_from = "missing_task_#{System.unique_integer([:positive])}"
      opts = caller_opts(merge_from)

      result = MergeContext.apply_merge_context(opts, "task_1", merge_from, "main")

      assert result == Keyword.drop(opts, [:merge_from, :merge_target])
      refute Keyword.has_key?(result, :merge_from)
      refute Keyword.has_key?(result, :merge_target)
      # No block was prepended.
      assert Keyword.get(result, :objective) == "Resolve the conflict on the merged code."
    end
  end

  describe "apply_merge_context/4 — a WORKSPACE run" do
    test "seeds per-member bases and never sets starting_commit" do
      point = "vct:///workspaces/ws"

      prev =
        insert_prev_task!(
          opts: [
            path: "/tmp/merge-context-prev",
            mode: "simple"
          ],
          result:
            {:ok,
             %{
               "repos" => %{
                 "one" => %{"commit_sha" => "sha-one", "branch_name" => "b"},
                 "two" => %{"commit_sha" => ""}
               }
             }}
        )

      opts = [
        path: "/physical/workspace-view",
        mode: "simple",
        objective: "Resolve the conflict on the merged code.",
        merge_from: prev.id,
        merge_target: "main",
        workspace: workspace_map(point)
      ]

      result = MergeContext.apply_merge_context(opts, "next_task_id", prev.id, "main")

      # Intersection of the previous result's `repos` keys and THIS workspace's
      # member ids; a blank commit is dropped (that member then starts at HEAD).
      assert Keyword.get(result, :workspace_bases) == %{"one" => "sha-one"}

      # A workspace run seeds no single-repo starting commit.
      refute Keyword.has_key?(result, :starting_commit)

      # The merge block was prepended to the objective.
      fetched = TaskRegistry.get_task(prev.id)
      block = MergeContext.build_merge_context_block(fetched, "main")
      objective = Keyword.get(result, :objective)
      assert String.starts_with?(objective, block)
      assert objective == block <> "\n\n" <> "Resolve the conflict on the merged code."
    end

    test "omits :workspace_bases when no current member has a usable commit" do
      prev =
        insert_prev_task!(
          result: {:ok, %{"repos" => %{"ghost" => %{"commit_sha" => "sha-ghost"}}}}
        )

      opts = [
        path: "/physical/workspace-view",
        mode: "simple",
        objective: "Resolve the conflict on the merged code.",
        merge_from: prev.id,
        merge_target: "main",
        workspace: workspace_map("vct:///workspaces/ws")
      ]

      result = MergeContext.apply_merge_context(opts, "task_1", prev.id, "main")

      refute Keyword.has_key?(result, :workspace_bases)
      refute Keyword.has_key?(result, :starting_commit)
    end
  end

  describe "a task row still carrying the retired :foreign_repos opt" do
    test "an ordinary merge task ignores it in EITHER key spelling" do
      # `docs/workspace-model.md` §4: a stored task created by an older build may
      # still carry the retired key; such a task renders no extra repos and no
      # surface reads it — the merge opts equal the same task WITHOUT the key.
      plain = insert_prev_task!(result: {:ok, %{"repos" => %{"orig" => %{"commit_sha" => "s1"}}}})

      atom_keyed =
        insert_prev_task!(
          opts: [
            path: "/tmp/merge-context-prev",
            mode: "simple",
            foreign_repos: [%{"id" => "orig", "root" => "/tmp/orig", "writable" => true}]
          ],
          result: {:ok, %{"repos" => %{"orig" => %{"commit_sha" => "s1"}}}}
        )

      plain_result =
        MergeContext.apply_merge_context(caller_opts(plain.id), "task_1", plain.id, "main")

      stale_result =
        MergeContext.apply_merge_context(
          caller_opts(atom_keyed.id),
          "task_1",
          atom_keyed.id,
          "main"
        )

      refute Keyword.has_key?(stale_result, :foreign_repos)

      assert Keyword.get(stale_result, :starting_commit) ==
               Keyword.get(plain_result, :starting_commit)

      assert Keyword.get(stale_result, :workspace_bases) ==
               Keyword.get(plain_result, :workspace_bases)

      # The ONLY difference between the two objectives is the previous task id.
      assert String.replace(Keyword.get(stale_result, :objective), atom_keyed.id, plain.id) ==
               Keyword.get(plain_result, :objective)
    end

    test "a workspace merge task ignores it too — the member bases are the only seed" do
      point = "vct:///workspaces/ws"

      stale =
        insert_prev_task!(
          opts: [
            path: "/tmp/merge-context-prev",
            mode: "simple",
            foreign_repos: [%{"id" => "stale", "root" => "/tmp/stale", "writable" => true}]
          ],
          result: {:ok, %{"repos" => %{"one" => %{"commit_sha" => "sha-one"}}}}
        )

      plain =
        insert_prev_task!(result: {:ok, %{"repos" => %{"one" => %{"commit_sha" => "sha-one"}}}})

      opts = fn prev ->
        [
          path: "/physical/workspace-view",
          mode: "simple",
          objective: "Resolve the conflict on the merged code.",
          merge_from: prev.id,
          merge_target: "main",
          workspace: workspace_map(point)
        ]
      end

      stale_result =
        MergeContext.apply_merge_context(opts.(stale), "task_1", stale.id, "main")

      plain_result =
        MergeContext.apply_merge_context(opts.(plain), "task_1", plain.id, "main")

      assert Keyword.get(stale_result, :workspace_bases) == %{"one" => "sha-one"}
      refute Keyword.has_key?(stale_result, :foreign_repos)

      assert Keyword.get(stale_result, :workspace_bases) ==
               Keyword.get(plain_result, :workspace_bases)
    end
  end

  # --- fixtures ---

  # One canonical STRING-keyed workspace map (`EvoGit.Core.Workspace.to_map/1`)
  # with two RESOLVED members: `Workspace.from_opts/1` drops a member whose path
  # is nil, and the per-member bases are keyed by the surviving member ids.
  defp workspace_map(point) do
    Workspace.to_map(%Workspace{
      point: point,
      slug: point |> String.split("/", trim: true) |> List.last(),
      name: "WS",
      members: [
        %Workspace.Member{id: "one", role: "primary", name: "one", path: "/repos/one"},
        %Workspace.Member{id: "two", role: "member", name: "two", path: "/repos/two"}
      ]
    })
  end

  defp build_task(overrides) do
    unique = System.unique_integer([:positive])

    base = %TaskInfo{
      id: "merge_ctx_prev_#{unique}",
      type: :evolve,
      status: :completed,
      opts: [path: "/tmp/merge-context-prev", mode: "simple"],
      ref: nil,
      started_at: DateTime.utc_now(),
      finished_at: DateTime.utc_now(),
      logs: [],
      result: nil,
      base_sha: "base111",
      commit_sha: "commit222",
      branch_name: "genesis/agent_prev"
    }

    struct!(base, overrides)
  end

  defp persist_task!(%TaskInfo{} = task) do
    EvoGit.Store.put_task(store(), task)
    task
  end

  defp insert_prev_task!(overrides) do
    build_task(overrides) |> persist_task!()
  end

  defp caller_opts(prev_id) do
    [
      path: "/tmp/merge-context-next",
      mode: "simple",
      objective: "Resolve the conflict on the merged code.",
      starting_commit: "caller_start",
      merge_from: prev_id,
      merge_target: "main"
    ]
  end
end
