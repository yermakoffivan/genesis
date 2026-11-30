defmodule EvoGit.TaskRegistry.ResumeContextTest do
  @moduledoc """
  Tests for `EvoGit.TaskRegistry.ResumeContext` — the resume-context builder
  used by TaskExecutor when an evolve task resumes from a previous task
  (`:resume_from`).

  The pure `build_resume_context_block/1` + `extract_result_summary/1` tests
  now live in `EvoGit.TaskRegistry.ResumeContextBlockTest` (they need no git/DB
  fixture and run `async: true` there). What remains here is
  `apply_resume_context/3`, which calls `EvoGit.TaskRegistry.get_task/1` plus
  the Store-backed runtime-opts builder, so it runs on
  `EvoGit.TaskRegistryCase` — an isolated TaskRegistry + Store on a temporary
  SQLite database (mirroring the merge-context test fixture pattern).

  Runs `async: true`: the fixture's instances are UNIQUELY named and the test
  process resolves them through the process dictionary, so
  `EvoGit.TaskRegistry.get_task/1` and `store()` hit this test's own
  Store/registry and no BEAM-global state (app env, `:evogit_*` ETS, global
  scheduler config) is mutated. Task ids are per-test unique.
  """

  use EvoGit.TaskRegistryCase, async: true

  alias EvoGit.Core.ForeignRepo
  alias EvoGit.Core.Workspace
  alias EvoGit.TaskRegistry.PrevTaskRepos
  alias EvoGit.TaskRegistry.ResumeContext

  describe "apply_resume_context/3" do
    test "nil previous task: normalizes string-keyed caller foreign_repos into structs" do
      resume_from = "missing_task_#{System.unique_integer([:positive])}"

      {objective, runtime_opts} =
        ResumeContext.apply_resume_context(
          [
            path: "/tmp/resume-context-next",
            mode: "simple",
            objective: "Continue the work.",
            foreign_repos: [
              %{"id" => "orig", "root" => "/tmp/orig", "writable" => true, "base_sha" => "b1"}
            ],
            resume_from: resume_from
          ],
          "task_1",
          resume_from
        )

      # The caller's string-keyed map (a Codec round-trip shape) is normalized
      # back into a %ForeignRepo{} struct with writable/base_sha intact.
      assert [%ForeignRepo{id: "orig", root: "/tmp/orig", writable: true, base_sha: "b1"}] =
               Keyword.get(runtime_opts, :foreign_repos)

      # No previous task — the objective is not prepended with a context block.
      assert objective == "Continue the work."
    end

    test "found previous task: threads struct foreign_repos and overrides starting_commit" do
      prev = insert_prev_task!(result: {:ok, %{result: "Done."}})

      {objective, runtime_opts} =
        ResumeContext.apply_resume_context(
          [
            path: "/tmp/resume-context-next",
            mode: "simple",
            objective: "Continue the work.",
            foreign_repos: [
              %ForeignRepo{id: "orig", root: "/tmp/orig", writable: true, base_sha: "b1"}
            ],
            resume_from: prev.id
          ],
          "task_1",
          prev.id
        )

      # The previous task's end commit takes priority as :starting_commit.
      assert Keyword.get(runtime_opts, :starting_commit) == "commit222"

      # Struct inputs pass through normalized (writable/base_sha intact).
      assert [%ForeignRepo{id: "orig", root: "/tmp/orig", writable: true, base_sha: "b1"}] =
               Keyword.get(runtime_opts, :foreign_repos)

      # The previous task's context block is prepended to the objective.
      assert String.starts_with?(objective, "--- Previous Task Context ---")
    end

    test "overrides a caller repo's base_sha from the previous task's result repos map" do
      prev =
        insert_prev_task!(result: {:ok, %{"repos" => %{"orig" => %{"commit_sha" => "new_sha"}}}})

      {_objective, runtime_opts} =
        ResumeContext.apply_resume_context(
          [
            path: "/tmp/resume-context-next",
            mode: "simple",
            objective: "Continue the work.",
            foreign_repos: [
              %ForeignRepo{id: "orig", root: "/tmp/orig", writable: true, base_sha: "old_sha"}
            ],
            resume_from: prev.id
          ],
          "task_1",
          prev.id
        )

      assert [%ForeignRepo{id: "orig", writable: true, base_sha: "new_sha"}] =
               Keyword.get(runtime_opts, :foreign_repos)
    end

    test "does not add a :foreign_repos key when the caller has none (nil previous task)" do
      resume_from = "missing_task_#{System.unique_integer([:positive])}"

      {_objective, runtime_opts} =
        ResumeContext.apply_resume_context(
          [
            path: "/tmp/resume-context-next",
            mode: "simple",
            objective: "Continue the work.",
            resume_from: resume_from
          ],
          "task_1",
          resume_from
        )

      refute Keyword.has_key?(runtime_opts, :foreign_repos)
    end

    test "does not add a :foreign_repos key when the caller has none (previous task found)" do
      prev = insert_prev_task!()

      {_objective, runtime_opts} =
        ResumeContext.apply_resume_context(
          [
            path: "/tmp/resume-context-next",
            mode: "simple",
            objective: "Continue the work.",
            resume_from: prev.id
          ],
          "task_1",
          prev.id
        )

      refute Keyword.has_key?(runtime_opts, :foreign_repos)
    end

    test "carries the VCT location keys of a continued task into runtime_opts" do
      resume_from = "missing_task_#{System.unique_integer([:positive])}"
      point = "vct:///workspaces/foo"

      {_objective, runtime_opts} =
        ResumeContext.apply_resume_context(
          [
            path: "/physical/workspace-view",
            mode: "simple",
            objective: "Continue the work.",
            vct_point: point,
            workspace_point: point,
            workspace: member_workspace_map(point),
            resume_from: resume_from
          ],
          "task_1",
          resume_from
        )

      # `:resume_from` is stripped; the location admission recorded survives, so
      # a continued workspace point stays a workspace run — its facts ride into
      # the runtime opts and it stays non-persistent, which is what
      # `admit_persistent_state/1` forced.
      refute Keyword.has_key?(runtime_opts, :resume_from)
      assert Keyword.get(runtime_opts, :repo_path) == "/physical/workspace-view"
      assert Keyword.get(runtime_opts, :vct_point) == point
      assert Keyword.get(runtime_opts, :workspace_point) == point
      assert Keyword.get(runtime_opts, :workspace) == member_workspace_map(point)
      assert Keyword.get(runtime_opts, :persistent_state) == false
    end

    test "carries the DECODED (string-keyed) spelling of the location keys too" do
      prev = insert_prev_task!()

      {_objective, runtime_opts} =
        ResumeContext.apply_resume_context(
          [
            {:path, "/physical/workspace-view"},
            {:mode, "simple"},
            {:objective, "Continue the work."},
            {"vct_point", "vct:///projects/foo/../../workspaces/bar"},
            {"workspace_point", "vct:///workspaces/bar"},
            {"workspace", workspace_map("vct:///workspaces/bar")},
            {:resume_from, prev.id}
          ],
          "task_1",
          prev.id
        )

      assert Keyword.get(runtime_opts, :workspace_point) == "vct:///workspaces/bar"
      assert Keyword.get(runtime_opts, :workspace) == workspace_map("vct:///workspaces/bar")
      refute Keyword.has_key?(runtime_opts, :virtual_node)
    end

    test "a plain repository resume carries NO workspace facts" do
      resume_from = "missing_task_#{System.unique_integer([:positive])}"

      {_objective, runtime_opts} =
        ResumeContext.apply_resume_context(
          [path: "/tmp/repo", mode: "simple", objective: "Continue.", resume_from: resume_from],
          "task_1",
          resume_from
        )

      refute Keyword.has_key?(runtime_opts, :workspace)
      refute Keyword.has_key?(runtime_opts, :workspace_point)
      refute Keyword.has_key?(runtime_opts, :vct_point)
      assert Keyword.get(runtime_opts, :persistent_state) == true
    end

    test "resuming FROM a workspace task seeds the PRIMARY member's commit as :starting_commit" do
      # The PREVIOUS task is a WORKSPACE run: its persisted row carries the
      # string-keyed location facts a decoded row hands back plus the
      # workspace-style report — a top-level commit_sha mirrored from the
      # PRIMARY member, a per-member `repos` map and the `vct` close-out.
      point = "vct:///workspaces/ws"

      prev =
        insert_prev_task!(
          opts: [
            {:path, "/physical/workspace-view"},
            {:mode, "simple"},
            {:objective, "Shipped the workspace run."},
            {"vct_point", point},
            {"workspace_point", point},
            {"workspace", member_workspace_map(point)}
          ],
          base_sha: "base111",
          commit_sha: "member_one_sha",
          branch_name: "evogit-agent-T1-A1",
          result:
            {:ok,
             %{
               "commit_sha" => "member_one_sha",
               "branch_name" => "evogit-agent-T1-A1",
               "repos" => %{
                 "member_one" => %{
                   "commit_sha" => "member_one_sha",
                   "branch_name" => "evogit-agent-T1-A1",
                   "base_sha" => "base111"
                 },
                 "member_two" => %{
                   "commit_sha" => "member_two_sha",
                   "branch_name" => "evogit-agent-T1-A1",
                   "base_sha" => "base111"
                 }
               },
               "vct" => %{"point" => point, "commit_sha" => "vct_sha"}
             }}
        )

      {objective, runtime_opts} =
        ResumeContext.apply_resume_context(
          [
            path: "/tmp/resume-context-next",
            mode: "simple",
            objective: "Continue the work.",
            resume_from: prev.id
          ],
          "task_1",
          prev.id
        )

      # The NEW task is an ordinary single-repo run: it is seeded from the
      # previous task's TOP-LEVEL commit_sha (mirrored from the PRIMARY member),
      # never from a secondary member's commit.
      assert Keyword.get(runtime_opts, :starting_commit) == "member_one_sha"
      refute Keyword.get(runtime_opts, :starting_commit) == "member_two_sha"

      # No per-member seeding and no foreign repos: a plain run has neither.
      refute Keyword.has_key?(runtime_opts, :workspace_bases)
      refute Keyword.has_key?(runtime_opts, :foreign_repos)

      # The previous task's workspace facts are NOT inherited by the new run.
      refute Keyword.has_key?(runtime_opts, :workspace)
      refute Keyword.has_key?(runtime_opts, :workspace_point)
      refute Keyword.has_key?(runtime_opts, :vct_point)

      # It stays an ordinary persistent single-repo task.
      assert Keyword.get(runtime_opts, :repo_path) == "/tmp/resume-context-next"
      assert Keyword.get(runtime_opts, :persistent_state) == true

      # The context block names the previous run's commits (`base..end`) and
      # carries no Writable-foreign-repos line (the previous task has none).
      assert String.starts_with?(objective, "--- Previous Task Context ---")
      assert objective =~ "Previous task commits: base111..member_one_sha"
      refute objective =~ "Writable foreign repos:"
      assert objective =~ "Continue the work."
    end
  end

  describe "apply_resume_context/3 — a WORKSPACE run" do
    test "seeds :workspace_bases on runtime_opts, drops foreign_repos and omits the writable line" do
      point = "vct:///workspaces/ws"

      prev =
        insert_prev_task!(
          opts: [
            path: "/tmp/resume-context-prev",
            mode: "simple",
            # A STALE foreign repo on the previous task must never surface for a
            # workspace run — not in the opts, not in the context block.
            foreign_repos: [
              %ForeignRepo{id: "stale", root: "/tmp/stale", writable: true, base_sha: "s1"}
            ]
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

      {objective, runtime_opts} =
        ResumeContext.apply_resume_context(
          [
            path: "/physical/workspace-view",
            mode: "simple",
            objective: "Continue the work.",
            workspace: member_workspace_map(point),
            resume_from: prev.id
          ],
          "task_1",
          prev.id
        )

      # The per-member bases ride the BUILT runtime opts through
      # build_common_runtime_opts/3's :workspace_bases whitelist slot, forwarded
      # only for a non-empty map.
      assert Keyword.get(runtime_opts, :workspace_bases) == %{"one" => "sha-one"}

      # A workspace run seeds no single-repo starting commit and never carries
      # foreign repos — neither the caller's (none here) nor the previous task's.
      refute Keyword.has_key?(runtime_opts, :foreign_repos)
      refute Keyword.has_key?(runtime_opts, :starting_commit)
      refute Keyword.has_key?(runtime_opts, :resume_from)

      # The location facts still survive, and the run stays non-persistent.
      assert Keyword.get(runtime_opts, :workspace) == member_workspace_map(point)
      assert Keyword.get(runtime_opts, :persistent_state) == false

      # The context block was prepended and has NO Writable-foreign-repos line
      # even though the previous task carries one.
      assert String.starts_with?(objective, "--- Previous Task Context ---")
      assert objective =~ "Continue the work."
      refute objective =~ "Writable foreign repos:"
    end

    test "omits :workspace_bases when no current member has a usable commit" do
      prev =
        insert_prev_task!(
          result: {:ok, %{"repos" => %{"ghost" => %{"commit_sha" => "sha-ghost"}}}}
        )

      {_objective, runtime_opts} =
        ResumeContext.apply_resume_context(
          [
            path: "/physical/workspace-view",
            mode: "simple",
            objective: "Continue the work.",
            workspace: member_workspace_map("vct:///workspaces/ws"),
            resume_from: prev.id
          ],
          "task_1",
          prev.id
        )

      refute Keyword.has_key?(runtime_opts, :workspace_bases)
      refute Keyword.has_key?(runtime_opts, :foreign_repos)
    end

    test "a legacy current task keeps the caller foreign_repos seeding byte-identically" do
      # Regression pin for the restructured builder: without a :workspace marker
      # the SAME previous task is threaded the legacy way — normalized caller
      # foreign repos with per-repo starting commits, and :starting_commit from
      # the previous task's end commit.
      prev =
        insert_prev_task!(
          opts: [
            path: "/tmp/resume-context-prev",
            mode: "simple",
            foreign_repos: [
              %ForeignRepo{id: "orig", root: "/tmp/orig", writable: true, base_sha: "old_sha"}
            ]
          ],
          result: {:ok, %{"repos" => %{"orig" => %{"commit_sha" => "new_sha"}}}}
        )

      {objective, runtime_opts} =
        ResumeContext.apply_resume_context(
          [
            path: "/tmp/resume-context-next",
            mode: "simple",
            objective: "Continue the work.",
            foreign_repos: [
              %ForeignRepo{id: "orig", root: "/tmp/orig", writable: true, base_sha: "old_sha"}
            ],
            resume_from: prev.id
          ],
          "task_1",
          prev.id
        )

      assert Keyword.get(runtime_opts, :starting_commit) == "commit222"

      assert [%ForeignRepo{id: "orig", writable: true, base_sha: "new_sha"}] =
               Keyword.get(runtime_opts, :foreign_repos)

      refute Keyword.has_key?(runtime_opts, :workspace_bases)
      assert String.starts_with?(objective, "--- Previous Task Context ---")
      assert objective =~ "Writable foreign repos: orig@old_sha"
    end
  end

  describe "PrevTaskRepos.workspace_bases/2" do
    test "a nil/garbage previous task or workspace answers %{}" do
      assert PrevTaskRepos.workspace_bases(nil, member_workspace_map("vct:///workspaces/ws")) ==
               %{}

      assert PrevTaskRepos.workspace_bases(nil, nil) == %{}
      assert PrevTaskRepos.workspace_bases(nil, "garbage") == %{}

      task = build_task(result: {:ok, %{"repos" => %{"one" => %{"commit_sha" => "sha-one"}}}})
      assert PrevTaskRepos.workspace_bases(task, "garbage") == %{}
      assert PrevTaskRepos.workspace_bases(task, nil) == %{}
    end

    test "intersects the previous result repos with the CURRENT member ids and drops blanks" do
      task =
        build_task(
          result:
            {:ok,
             %{
               "repos" => %{
                 "one" => %{"commit_sha" => "sha-one"},
                 "two" => %{"commit_sha" => ""},
                 "ghost" => %{"commit_sha" => "sha-ghost"}
               }
             }}
        )

      assert PrevTaskRepos.workspace_bases(task, member_workspace_map("vct:///workspaces/ws")) ==
               %{"one" => "sha-one"}
    end
  end

  # --- fixtures ---

  # One canonical STRING-keyed workspace map (`EvoGit.Core.Workspace.to_map/1`).
  defp workspace_map(point) do
    EvoGit.Core.Workspace.to_map(%EvoGit.Core.Workspace{
      point: point,
      slug: point |> String.split("/", trim: true) |> List.last(),
      name: "WS",
      path: "/physical/workspace-view",
      members: [
        %EvoGit.Core.Workspace.Member{
          id: "alpha",
          role: "primary",
          name: "alpha",
          path: "/repos/alpha",
          point: "vct:///projects/alpha"
        }
      ]
    })
  end

  # One canonical STRING-keyed workspace map with two RESOLVED members
  # (`Workspace.from_opts/1` drops a member without a path).
  defp member_workspace_map(point) do
    Workspace.to_map(%Workspace{
      point: point,
      slug: point |> String.split("/", trim: true) |> List.last(),
      name: "WS",
      path: "/physical/workspace-view",
      members: [
        %Workspace.Member{id: "one", role: "primary", name: "one", path: "/repos/one"},
        %Workspace.Member{id: "two", role: "member", name: "two", path: "/repos/two"}
      ]
    })
  end

  defp build_task(overrides) do
    unique = System.unique_integer([:positive])

    base = %TaskInfo{
      id: "resume_ctx_prev_#{unique}",
      type: :evolve,
      status: :completed,
      opts: [path: "/tmp/resume-context-prev", mode: "simple"],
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

  defp insert_prev_task!(overrides \\ []) do
    build_task(overrides) |> persist_task!()
  end
end
