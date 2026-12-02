defmodule EvoGit.TaskCommitGraphTest do
  @moduledoc """
  Exercises `EvoGit.TaskCommitGraph` (`resolve_refs/1`, `resolve/1`,
  `for_task/4`, the workspace-member projection `member_entries/1` /
  `member_entry/2` / `task_repo_path/1`, and the
  `EvoGit.RemoteNode.list_task_commit_graph/5` delegation) against REAL git
  repositories created on throwaway temp dirs plus an ISOLATED `EvoGit.Store` +
  `EvoGit.TaskRegistry` pair (`EvoGit.TaskRegistryCase`).

  Workspace cases drive a TWO-member fixture (`alpha` primary, `beta` member):
  one real repository per member, each with a base commit on `main` plus ONE
  commit on the shared branch `evogit-agent-T1-A1` — so a per-member graph, a
  per-member review action and the cross-member isolation pins are all real git
  work, never a stub.

  Isolation: `EvoGit.TaskRegistryCase` starts uniquely-named Store/Registry
  instances and points `EvoGit.TaskRegistry.server/0` at them via the
  `:evogit_task_registry_server` process-dictionary key — `async: true` is safe
  because nothing app-global is touched. The git fixture follows
  `commit_graph_test.exs`: a REAL repo per test, deterministic repo-local
  identity written via raw `git config` BEFORE the first adapter call.
  """

  use EvoGit.TaskRegistryCase, async: true

  alias EvoGit.Adapters.Git
  alias EvoGit.Core.Workspace
  alias EvoGit.Review
  alias EvoGit.TaskCommitGraph

  @author_name "Test Author"
  @author_email "author@example.com"

  # ONE branch name shared by every member of a workspace task.
  @branch "evogit-agent-T1-A1"
  @workspace_point "vct:///workspaces/demo"

  setup do
    {:ok, %{repo: new_repo!("single")}}
  end

  describe "resolve_refs/1 (pure)" do
    test "a nil task yields the empty ref map" do
      assert TaskCommitGraph.resolve_refs(nil) ==
               %{base_sha: nil, tips: [], project_path: nil}
    end

    test "gathers commit_sha, branch_name and the result's repos entries" do
      task = %TaskInfo{
        id: "t1",
        type: :evolve,
        project_path: "/repo",
        base_sha: "base-1",
        commit_sha: "durable-commit",
        branch_name: "genesis/agent_deadbeef",
        result: %{
          "repos" => %{
            "primary" => %{"commit_sha" => "primary-sha", "branch_name" => "b1"},
            "original" => %{"commit_sha" => "foreign-sha", "branch_name" => "b2"}
          }
        }
      }

      refs = TaskCommitGraph.resolve_refs(task)

      assert refs.base_sha == "base-1"
      assert refs.project_path == "/repo"

      assert Enum.sort(refs.tips) ==
               Enum.sort([
                 "durable-commit",
                 "genesis/agent_deadbeef",
                 "primary-sha",
                 "b1",
                 "foreign-sha",
                 "b2"
               ])
    end

    test "drops blanks, nils, and duplicate tips; a legacy/nil result never crashes" do
      task = %TaskInfo{
        id: "t2",
        type: :evolve,
        project_path: "/repo",
        base_sha: "   ",
        commit_sha: "dup",
        branch_name: "dup",
        result: %{"repos" => %{"primary" => %{"commit_sha" => nil, "branch_name" => ""}}}
      }

      refs = TaskCommitGraph.resolve_refs(task)

      assert refs.base_sha == nil
      assert refs.tips == ["dup"]

      legacy = %TaskInfo{id: "t3", type: :genesis, result: nil}

      assert TaskCommitGraph.resolve_refs(legacy) ==
               %{base_sha: nil, tips: [], project_path: nil}

      no_repos = %TaskInfo{id: "t4", type: :genesis, commit_sha: "c", result: %{"other" => 1}}
      assert TaskCommitGraph.resolve_refs(no_repos).tips == ["c"]
    end
  end

  describe "resolve/1 (isolated registry)" do
    test "reads the durable refs off the persisted task row" do
      task_id = "resolve_#{System.unique_integer([:positive])}"

      EvoGit.Store.put_task(store(), %TaskInfo{
        id: task_id,
        type: :evolve,
        status: :completed,
        project_path: "/repo",
        opts: [path: "/repo"],
        result:
          {:ok, %{"repos" => %{"primary" => %{"commit_sha" => "p-sha", "branch_name" => "p-b"}}}}
      })

      EvoGit.TaskRegistry.set_review_metadata(task_id, "the-base", "the-commit")
      # Sync so the cast has been processed.
      EvoGit.TaskRegistry.list_tasks()

      refs = TaskCommitGraph.resolve(task_id)

      assert refs.base_sha == "the-base"
      assert refs.project_path == "/repo"
      assert Enum.sort(refs.tips) == ["p-b", "p-sha", "the-commit"]
    end

    test "a nil/unknown task degrades to the empty ref map" do
      assert TaskCommitGraph.resolve("does-not-exist") ==
               %{base_sha: nil, tips: [], project_path: nil}

      assert TaskCommitGraph.resolve(nil) == %{base_sha: nil, tips: [], project_path: nil}
    end
  end

  describe "for_task/4" do
    test "live-agent tips alone drive the graph when no durable task ref exists", %{repo: repo} do
      c1 = commit!(repo, "f1.txt", "1\n", "one")
      c2 = commit!(repo, "f2.txt", "2\n", "two (base)")

      # The live agent commits on its own branch, so HEAD (main) stays at the
      # task base.
      git!(repo, ["checkout", "-b", "agent"])
      c3 = commit!(repo, "f3.txt", "3\n", "three (agent tip)")
      git!(repo, ["checkout", "main"])

      # Unknown task id -> no durable refs; the merge-base of HEAD (at the base)
      # and the live tip recovers the task base.
      assert {:ok, %{commits: commits, refs: refs}} =
               TaskCommitGraph.for_task("no-such-task", repo, [c3], [])

      assert Enum.map(commits, & &1.sha) == [c3, c2]
      refute Enum.any?(commits, &(&1.sha == c1))
      assert "main" in refs[c2]
      assert refs[c3] == ["agent"]
    end

    test "a durable task commit alone drives the graph with no live agents", %{repo: repo} do
      c1 = commit!(repo, "f1.txt", "1\n", "one")
      c2 = commit!(repo, "f2.txt", "2\n", "two (base)")
      c3 = commit!(repo, "f3.txt", "3\n", "three (durable result commit)")

      task_id = "durable_#{System.unique_integer([:positive])}"

      EvoGit.Store.put_task(store(), %TaskInfo{
        id: task_id,
        type: :evolve,
        status: :completed,
        project_path: repo,
        opts: [path: repo]
      })

      EvoGit.TaskRegistry.set_review_metadata(task_id, c2, c3)
      EvoGit.TaskRegistry.list_tasks()

      assert {:ok, %{commits: commits}} = TaskCommitGraph.for_task(task_id, repo, [], [])

      assert Enum.map(commits, & &1.sha) == [c3, c2]
      refute Enum.any?(commits, &(&1.sha == c1))
    end

    test "opts[:base_sha] overrides every other base source", %{repo: repo} do
      c1 = commit!(repo, "f1.txt", "1\n", "one")
      c2 = commit!(repo, "f2.txt", "2\n", "two")
      c3 = commit!(repo, "f3.txt", "3\n", "three")

      assert {:ok, %{commits: commits}} =
               TaskCommitGraph.for_task("no-such-task", repo, [c3], base_sha: c1)

      # base = c1 (override), not the merge-base with HEAD (which is c3).
      assert Enum.map(commits, & &1.sha) == [c3, c2, c1]
    end

    test "an opts :foreign_repos list is IGNORED for an ordinary task graph", %{repo: repo} do
      c1 = commit!(repo, "f1.txt", "1\n", "one")
      c2 = commit!(repo, "f2.txt", "2\n", "two")
      c3 = commit!(repo, "f3.txt", "3\n", "three")

      task_id = "stale_#{System.unique_integer([:positive])}"

      EvoGit.Store.put_task(store(), %TaskInfo{
        id: task_id,
        type: :evolve,
        status: :completed,
        project_path: repo,
        opts: [path: repo, foreign_repos: [%{"id" => "alias", "root" => repo, "base_sha" => c1}]]
      })

      EvoGit.TaskRegistry.set_review_metadata(task_id, c1, c3)

      # `docs/workspace-model.md` §4: the retired key is never read, so the graph
      # equals the one built WITHOUT it — the stale `c1` base claim changes
      # nothing (the task row's own base wins, then the merge-base fallback).
      plain = TaskCommitGraph.for_task(task_id, repo, [])

      stale =
        TaskCommitGraph.for_task(task_id, repo, [],
          foreign_repos: [%{"id" => "alias", "root" => repo, "base_sha" => c2}],
          base_sha: nil
        )

      assert stale == plain
      assert {:ok, %{commits: commits}} = stale
      # The graph still runs up to the TASK row's base (`c1`), never the stale
      # claim `c2`.
      assert List.last(commits).sha == c1
    end

    test "degrades to an empty graph for an unresolvable everything", %{repo: repo} do
      _c1 = commit!(repo, "f1.txt", "1\n", "one")

      assert TaskCommitGraph.for_task("no-such-task", repo, [], []) ==
               {:ok, %{commits: [], refs: %{}, truncated: false}}
    end

    # A WORKSPACE run (a `vct:///workspaces/<slug>` task) reports its commits
    # per member, never as one worktree/branch pair on the task row.
    # branch, and its persisted result carries `commit_sha: nil`,
    # `branch_name: nil`, `"repos" => %{}` plus a `"vct"` map. Nothing in that
    # row may be treated as a repo branch source, and the task's physical dir
    # (a plain temp dir in this fixture; a PRODUCTION workspace lives at
    # `<data_dir>/vct/workspaces/<slug>`) must never be handed to git.
    test "a workspace-shaped result yields an empty graph and never touches git" do
      unique = System.unique_integer([:positive])
      physical = Path.join(System.tmp_dir!(), "evogit_vnode_physical_#{unique}")
      File.mkdir_p!(physical)
      on_exit(fn -> File.rm_rf!(physical) end)

      task_id = "vnode_#{unique}"

      EvoGit.Store.put_task(store(), %TaskInfo{
        id: task_id,
        type: :evolve,
        status: :completed,
        project_path: physical,
        opts: [path: physical, workspace_point: "vct:///workspaces/demo"],
        commit_sha: nil,
        branch_name: nil,
        base_sha: nil,
        result:
          {:ok,
           %{
             "commit_sha" => nil,
             "branch_name" => nil,
             "repos" => %{},
             "vct" => %{"point" => "vct:///workspaces/demo", "commit_sha" => "abc1234"}
           }}
      })

      # Sync so the cast has been processed.
      EvoGit.TaskRegistry.list_tasks()

      assert TaskCommitGraph.resolve_refs(%TaskInfo{
               id: task_id,
               type: :evolve,
               project_path: physical,
               result:
                 {:ok,
                  %{
                    "commit_sha" => nil,
                    "branch_name" => nil,
                    "repos" => %{},
                    "vct" => %{"point" => "vct:///workspaces/demo"}
                  }}
             }) == %{base_sha: nil, tips: [], project_path: physical}

      assert TaskCommitGraph.for_task(task_id, physical, [], []) ==
               {:ok, %{commits: [], refs: %{}, truncated: false}}

      # No git call ran in the node's physical directory: it stays untouched.
      refute File.exists?(Path.join(physical, ".git"))
      refute File.exists?(Path.join(physical, ".genesis"))
    end

    test "carries truncated through the whole resolve → range-fetch pipeline", %{repo: repo} do
      shas = for i <- 1..5, do: commit!(repo, "f#{i}.txt", "#{i}\n", "commit #{i}")
      [base | _] = shas
      tip = List.last(shas)

      # Exactly at the limit: the 4-commit range == limit 4 → not truncated.
      assert {:ok, %{truncated: false}} =
               TaskCommitGraph.for_task("no-such-task", repo, [tip], base_sha: base, limit: 4)

      # Above the limit: 4-commit range > limit 2 → truncated.
      assert {:ok, %{commits: commits, truncated: true}} =
               TaskCommitGraph.for_task("no-such-task", repo, [tip], base_sha: base, limit: 2)

      assert length(commits) == 3
    end
  end

  test "RemoteNode.list_task_commit_graph/5 unwraps the local call", %{repo: repo} do
    c1 = commit!(repo, "f1.txt", "1\n", "one")
    c2 = commit!(repo, "f2.txt", "2\n", "two (base)")
    c3 = commit!(repo, "f3.txt", "3\n", "three")

    assert EvoGit.RemoteNode.list_task_commit_graph(node(), "no-such-task", repo, [c3], []) ==
             TaskCommitGraph.for_task("no-such-task", repo, [c3], [])

    # The truncation flag survives the RPC plumbing verbatim (local path):
    # base c2 → the c2..c3 range holds exactly 1 commit == limit 1 → not
    # truncated; base c1 → the c1..c3 range holds 2 commits > limit 1 →
    # truncated. Both asserted against the identical direct call.
    assert EvoGit.RemoteNode.list_task_commit_graph(node(), "no-such-task", repo, [c3],
             base_sha: c2,
             limit: 1
           ) ==
             TaskCommitGraph.for_task("no-such-task", repo, [c3], base_sha: c2, limit: 1)

    assert {:ok, %{truncated: false}} =
             EvoGit.RemoteNode.list_task_commit_graph(node(), "no-such-task", repo, [c3],
               base_sha: c2,
               limit: 1
             )

    assert {:ok, %{truncated: true}} =
             EvoGit.RemoteNode.list_task_commit_graph(node(), "no-such-task", repo, [c3],
               base_sha: c1,
               limit: 1
             )
  end

  describe "member_entries/1 (workspace members)" do
    test "reports one entry per member, in stored order, each with its own repo facts" do
      alpha = member_repo!("alpha")
      beta = member_repo!("beta")
      task = two_member_task!(alpha, beta)

      entries = TaskCommitGraph.member_entries(task)

      assert Enum.map(entries, & &1.member_id) == ["alpha", "beta"]
      assert Enum.map(entries, & &1.role) == ["primary", "member"]
      assert Enum.map(entries, & &1.name) == ["Alpha", "Beta"]
      assert Enum.map(entries, & &1.repo_path) == [alpha.repo, beta.repo]
      assert Enum.map(entries, & &1.commit_sha) == [alpha.tip, beta.tip]
      assert Enum.map(entries, & &1.base_sha) == [alpha.base, beta.base]
      assert Enum.map(entries, & &1.branch_name) == [@branch, @branch]
      assert Enum.all?(entries, & &1.changed?)
      assert Enum.all?(entries, & &1.repo_present?)

      # Every key of the entry contract, pinned exactly for the primary member.
      assert hd(entries) == %{
               member_id: "alpha",
               role: "primary",
               name: "Alpha",
               point: "vct:///projects/alpha",
               repo_path: alpha.repo,
               branch_name: @branch,
               commit_sha: alpha.tip,
               base_sha: alpha.base,
               changed?: true,
               repo_present?: true
             }

      # The second entry is its OWN member's, never a copy of the primary's.
      assert Enum.at(entries, 1) == %{
               member_id: "beta",
               role: "member",
               name: "Beta",
               point: nil,
               repo_path: beta.repo,
               branch_name: @branch,
               commit_sha: beta.tip,
               base_sha: beta.base,
               changed?: true,
               repo_present?: true
             }
    end

    test "a member with a nil or blank branch records changed?: false and no branch" do
      alpha = member_repo!("alpha")
      beta = member_repo!("beta")
      workspace = two_member_workspace(alpha, beta)

      for blank <- [nil, "", "   "] do
        task =
          workspace_task!(workspace, %{
            "alpha" => %{
              "commit_sha" => alpha.tip,
              "branch_name" => @branch,
              "base_sha" => alpha.base
            },
            "beta" => %{
              "commit_sha" => beta.base,
              "branch_name" => blank,
              "base_sha" => beta.base
            }
          })

        assert [alpha_entry, beta_entry] = TaskCommitGraph.member_entries(task)

        assert alpha_entry.changed?
        assert alpha_entry.branch_name == @branch

        refute beta_entry.changed?
        assert beta_entry.branch_name == nil
        # An unchanged member still reports the commit it rests on.
        assert beta_entry.commit_sha == beta.base
        assert beta_entry.base_sha == beta.base
        assert beta_entry.repo_present?
      end
    end

    test "a missing recorded base falls back to the member repo's HEAD" do
      alpha = member_repo!("alpha")
      beta = member_repo!("beta")
      workspace = two_member_workspace(alpha, beta)

      task =
        workspace_task!(workspace, %{
          "alpha" => %{"commit_sha" => alpha.tip, "branch_name" => @branch}
        })

      assert [alpha_entry, beta_entry] = TaskCommitGraph.member_entries(task)

      assert {:ok, alpha_head} = Git.rev_parse(alpha.repo)
      assert alpha_head == alpha.base
      assert alpha_entry.base_sha == alpha_head
      assert alpha_entry.commit_sha == alpha.tip

      # A member with NO result entry at all falls back to its own HEAD too.
      assert {:ok, beta_head} = Git.rev_parse(beta.repo)
      assert beta_entry.base_sha == beta_head
      refute beta_entry.changed?
      assert beta_entry.commit_sha == nil
      assert beta_entry.branch_name == nil
    end

    test "a vanished member repository degrades to per-entry data, never a raise" do
      alpha = member_repo!("alpha")

      gone =
        Path.join(System.tmp_dir!(), "evogit_member_gone_#{System.unique_integer([:positive])}")

      workspace =
        workspace!([
          member("alpha", "primary", "Alpha", alpha.repo, "vct:///projects/alpha"),
          member("beta", "member", "Beta", gone)
        ])

      task =
        workspace_task!(workspace, %{
          "beta" => %{
            "commit_sha" => "b0b0b0b0",
            "branch_name" => @branch,
            "base_sha" => "a1a1a1a1"
          }
        })

      assert [alpha_entry, beta_entry] = TaskCommitGraph.member_entries(task)

      assert alpha_entry.repo_present?
      refute beta_entry.repo_present?
      refute File.dir?(gone)

      # The recorded facts are KEPT as-is; only the HEAD fallback is unavailable.
      assert beta_entry.branch_name == @branch
      assert beta_entry.commit_sha == "b0b0b0b0"
      assert beta_entry.base_sha == "a1a1a1a1"

      without_base =
        workspace_task!(workspace, %{
          "beta" => %{"commit_sha" => "b0b0b0b0", "branch_name" => @branch}
        })

      entry = TaskCommitGraph.member_entry(without_base, "beta")
      refute entry.repo_present?
      assert entry.base_sha == nil
      assert entry.commit_sha == "b0b0b0b0"
    end
  end

  describe "member_entries/1, member_entry/2 and task_repo_path/1 (isolated registry)" do
    test "resolve a persisted workspace task by id and degrade for anything else" do
      alpha = member_repo!("alpha")
      beta = member_repo!("beta")
      task = two_member_task!(alpha, beta)

      EvoGit.Store.put_task(store(), task)

      assert Enum.map(TaskCommitGraph.member_entries(task.id), & &1.member_id) ==
               ["alpha", "beta"]

      assert TaskCommitGraph.member_entry(task.id, "beta") ==
               Enum.at(TaskCommitGraph.member_entries(task.id), 1)

      assert TaskCommitGraph.member_entry(task.id, "alpha").repo_path == alpha.repo
      assert TaskCommitGraph.member_entry(task.id, "nope") == nil
      assert TaskCommitGraph.member_entry(task.id, nil) == nil

      # A TASK-LEVEL action gets the ONE repository it may touch.
      assert TaskCommitGraph.task_repo_path(task.id) == alpha.repo

      # Unknown / absent ids.
      assert TaskCommitGraph.member_entries("no-such-task") == []
      assert TaskCommitGraph.member_entry("no-such-task", "alpha") == nil
      assert TaskCommitGraph.task_repo_path("no-such-task") == nil
      assert TaskCommitGraph.member_entries(nil) == []
      assert TaskCommitGraph.member_entry(nil, "alpha") == nil
      assert TaskCommitGraph.task_repo_path(nil) == nil

      # A NON-workspace task has no members and its own project path.
      plain_id = "plain_#{System.unique_integer([:positive])}"

      EvoGit.Store.put_task(store(), %TaskInfo{
        id: plain_id,
        type: :evolve,
        status: :completed,
        project_path: alpha.repo,
        opts: [path: alpha.repo]
      })

      assert TaskCommitGraph.member_entries(plain_id) == []
      assert TaskCommitGraph.member_entry(plain_id, "alpha") == nil
      assert TaskCommitGraph.task_repo_path(plain_id) == alpha.repo

      plain = %TaskInfo{id: "plain", type: :evolve, project_path: alpha.repo}
      assert TaskCommitGraph.member_entries(plain) == []
      assert TaskCommitGraph.member_entry(plain, "alpha") == nil
      assert TaskCommitGraph.task_repo_path(plain) == alpha.repo
    end

    test "task_repo_path/1 follows the ROLE, not the position: a middle primary wins" do
      alpha = member_repo!("alpha")
      beta = member_repo!("beta")

      middle =
        Path.join(
          System.tmp_dir!(),
          "evogit_middle_primary_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(middle)
      on_exit(fn -> File.rm_rf!(middle) end)

      workspace =
        workspace!([
          member("one", "member", "One", alpha.repo),
          member("two", "primary", "Two", middle),
          member("three", "member", "Three", beta.repo)
        ])

      task =
        workspace_task!(workspace, %{
          "two" => %{
            "commit_sha" => "c2c2c2c2",
            "branch_name" => @branch,
            "base_sha" => "d1d1d1d1"
          }
        })

      assert TaskCommitGraph.task_repo_path(task) == middle

      assert Enum.map(TaskCommitGraph.member_entries(task), &{&1.member_id, &1.role}) ==
               [{"one", "member"}, {"two", "primary"}, {"three", "member"}]

      # The task-level projection follows the same primary member.
      refs = TaskCommitGraph.resolve_refs(task)
      assert refs.project_path == middle
      assert refs.base_sha == "d1d1d1d1"
    end
  end

  describe "resolve_refs/1 (workspace projection)" do
    test "projects onto the PRIMARY member and lets no stray repos entry contribute" do
      alpha = member_repo!("alpha")
      beta = member_repo!("beta")
      workspace = two_member_workspace(alpha, beta)

      task =
        workspace_task!(
          workspace,
          %{
            "alpha" => %{
              "commit_sha" => alpha.tip,
              "branch_name" => @branch,
              "base_sha" => alpha.base
            },
            "beta" => %{
              "commit_sha" => beta.tip,
              "branch_name" => @branch,
              "base_sha" => beta.base
            },
            "original" => %{
              "commit_sha" => "ffff",
              "branch_name" => "stray-branch",
              "base_sha" => beta.base
            }
          }
        )

      refs = TaskCommitGraph.resolve_refs(task)

      assert refs.project_path == alpha.repo
      assert refs.base_sha == alpha.base
      assert refs.tips == [alpha.tip, @branch]

      # The PRIMARY member entry's base wins over the task row's own base…
      assert TaskCommitGraph.resolve_refs(%{task | base_sha: "task-base"}).base_sha == alpha.base

      # …which is the fallback when the entry recorded none.
      no_base =
        workspace_task!(workspace, %{
          "alpha" => %{"commit_sha" => alpha.tip, "branch_name" => @branch}
        })

      assert TaskCommitGraph.resolve_refs(%{no_base | base_sha: "task-base"}).base_sha ==
               "task-base"
    end
  end

  describe "for_task/4 (per member)" do
    test "graphs ONE member repository at a time" do
      alpha = member_repo!("alpha")
      beta = member_repo!("beta")
      task = two_member_task!(alpha, beta)

      EvoGit.Store.put_task(store(), task)

      assert {:ok, %{commits: alpha_commits, refs: alpha_refs}} =
               TaskCommitGraph.for_task(task.id, alpha.repo, [])

      assert Enum.map(alpha_commits, & &1.sha) == [alpha.tip, alpha.base]
      refute Enum.any?(alpha_commits, &(&1.sha in [beta.base, beta.tip]))
      assert @branch in Map.get(alpha_refs, alpha.tip, [])

      assert {:ok, %{commits: beta_commits}} =
               TaskCommitGraph.for_task(task.id, beta.repo, [])

      assert Enum.map(beta_commits, & &1.sha) == [beta.tip, beta.base]
      refute Enum.any?(beta_commits, &(&1.sha in [alpha.base, alpha.tip]))

      # A trailing separator names the SAME member repository.
      assert TaskCommitGraph.for_task(task.id, alpha.repo <> "/", []) ==
               TaskCommitGraph.for_task(task.id, alpha.repo, [])
    end

    test "an opts :foreign_repos list is IGNORED for a member graph" do
      alpha = member_repo!("alpha")
      beta = member_repo!("beta")
      task = two_member_task!(alpha, beta)

      # `docs/workspace-model.md` §4: the retired key is never read, so a stale
      # entry claiming BOTH the beta repository and its TIP as the base changes
      # nothing — the graph equals the one built without the key.
      plain = TaskCommitGraph.for_task(task, beta.repo, [])

      stale =
        TaskCommitGraph.for_task(task, beta.repo, [],
          foreign_repos: [
            %{"id" => "beta-alias", "root" => beta.repo, "base_sha" => beta.tip}
          ]
        )

      assert stale == plain
      assert {:ok, %{commits: commits}} = stale
      assert Enum.map(commits, & &1.sha) == [beta.tip, beta.base]

      # An explicit caller override still wins.
      assert {:ok, %{commits: [only]}} =
               TaskCommitGraph.for_task(task, beta.repo, [],
                 base_sha: beta.tip,
                 foreign_repos: [
                   %{"id" => "beta-alias", "root" => beta.repo, "base_sha" => beta.tip}
                 ]
               )

      assert only.sha == beta.tip
    end

    test "the workspace directory answers the empty graph and is never touched by git" do
      alpha = member_repo!("alpha")
      beta = member_repo!("beta")
      task = two_member_task!(alpha, beta)

      assert File.dir?(task.project_path)

      assert TaskCommitGraph.for_task(task, task.project_path, []) ==
               {:ok, %{commits: [], refs: %{}, truncated: false}}

      refute File.exists?(Path.join(task.project_path, ".git"))
      refute File.exists?(Path.join(task.project_path, ".genesis"))
    end
  end

  describe "per-member review isolation (driven by member_entries/1)" do
    test "merge_branch/2 on the primary member leaves the other member untouched" do
      alpha = member_repo!("alpha")
      beta = member_repo!("beta")
      task = two_member_task!(alpha, beta)

      entries = TaskCommitGraph.member_entries(task)
      primary = Enum.find(entries, &(&1.member_id == "alpha"))
      other = Enum.find(entries, &(&1.member_id == "beta"))
      before_other = snapshot!(other.repo_path)

      assert Review.default_merge_target(primary.repo_path) == {:ok, "main"}
      assert {:ok, merged} = Review.merge_branch(primary.repo_path, primary.branch_name)

      assert merged == alpha.tip
      assert Git.rev_parse(primary.repo_path, "main") == {:ok, merged}
      refute Review.branch_exists?(primary.repo_path, primary.branch_name)

      # The OTHER member's repository did not move at all: same HEAD, same
      # branch tip, same branch listing, same working tree.
      assert snapshot!(other.repo_path) == before_other
      assert Review.branch_exists?(other.repo_path, other.branch_name)
      assert Git.rev_parse(other.repo_path, other.branch_name) == {:ok, beta.tip}
      assert Git.rev_parse(other.repo_path, "main") == {:ok, beta.base}
    end

    test "reject_branch/2 on one member leaves the other member's branch" do
      alpha = member_repo!("alpha")
      beta = member_repo!("beta")
      task = two_member_task!(alpha, beta)

      entries = TaskCommitGraph.member_entries(task)
      primary = Enum.find(entries, &(&1.member_id == "alpha"))
      other = Enum.find(entries, &(&1.member_id == "beta"))

      assert Review.default_merge_target(other.repo_path) == {:ok, "main"}
      assert :ok = Review.reject_branch(other.repo_path, other.branch_name)

      refute Review.branch_exists?(other.repo_path, other.branch_name)
      assert Git.rev_parse(other.repo_path, "main") == {:ok, beta.base}

      # The primary member's branch is a FRESH, untouched one.
      assert Review.branch_exists?(primary.repo_path, primary.branch_name)
      assert Git.rev_parse(primary.repo_path, primary.branch_name) == {:ok, alpha.tip}
      assert Git.rev_parse(primary.repo_path, "main") == {:ok, alpha.base}
    end

    test "check_merge/3 per member is a dry run that mutates neither repository" do
      alpha = member_repo!("alpha")
      beta = member_repo!("beta")
      task = two_member_task!(alpha, beta)

      entries = TaskCommitGraph.member_entries(task)
      primary = Enum.find(entries, &(&1.member_id == "alpha"))
      other = Enum.find(entries, &(&1.member_id == "beta"))

      before_primary = snapshot!(primary.repo_path)
      before_other = snapshot!(other.repo_path)

      assert {:ok, :clean} =
               Review.check_merge(primary.repo_path, primary.branch_name, "main")

      assert {:ok, :clean} = Review.check_merge(other.repo_path, other.branch_name, "main")

      assert snapshot!(primary.repo_path) == before_primary
      assert snapshot!(other.repo_path) == before_other

      # No temporary worktree was ever created in either member repository.
      refute File.exists?(Path.join(primary.repo_path, ".genesis"))
      refute File.exists?(Path.join(other.repo_path, ".genesis"))
    end

    test "default_merge_target/1 answers the member repository's own branch" do
      alpha = member_repo!("alpha")

      assert Review.default_merge_target(alpha.repo) == {:ok, "main"}
      assert Review.list_branches(alpha.repo) == {:ok, Enum.sort([@branch, "main"])}
    end
  end

  # A fresh REAL repository in its own temp dir: raw `git init` + repo-local
  # identity so no `EvoGit.GitEnv` identity resolution is memoized before the
  # repo-local identity is configured.
  defp new_repo!(label) do
    repo =
      Path.join(
        System.tmp_dir!(),
        "evogit_task_commit_graph_#{label}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(repo)
    on_exit(fn -> File.rm_rf!(repo) end)

    git!(repo, ["init", "-b", "main"])
    git!(repo, ["config", "user.name", @author_name])
    git!(repo, ["config", "user.email", @author_email])
    repo
  end

  # ONE workspace member's repository: a base commit on `main`, then ONE commit
  # on the shared agent branch, leaving HEAD back on `main` (so HEAD == base and
  # the member's commits are visible only through the branch).
  defp member_repo!(label) do
    repo = new_repo!(label)
    base = commit!(repo, "base.txt", "#{label} base\n", "#{label}: base")

    git!(repo, ["checkout", "-b", @branch])
    tip = commit!(repo, "change.txt", "#{label} change\n", "#{label}: tip")
    git!(repo, ["checkout", "main"])

    %{repo: repo, base: base, tip: tip}
  end

  defp member(id, role, name, path, point \\ nil) do
    %Workspace.Member{id: id, role: role, name: name, path: path, point: point}
  end

  # A workspace with its OWN materialized directory (a real, NON-git directory
  # standing in for `<data_dir>/vct/workspaces/demo`) and the given members in
  # stored order.
  defp workspace!(members) do
    workspace_path =
      Path.join(System.tmp_dir!(), "evogit_member_view_#{System.unique_integer([:positive])}")

    File.mkdir_p!(workspace_path)
    on_exit(fn -> File.rm_rf!(workspace_path) end)

    %Workspace{
      point: @workspace_point,
      slug: "demo",
      name: "Demo Workspace",
      path: workspace_path,
      members: members
    }
  end

  # The standard two-member workspace: `alpha` (primary) and `beta` (member).
  defp two_member_workspace(alpha, beta) do
    workspace!([
      member("alpha", "primary", "Alpha", alpha.repo, "vct:///projects/alpha"),
      member("beta", "member", "Beta", beta.repo)
    ])
  end

  # A persisted-shape WORKSPACE task whose two members both recorded changes on
  # the shared branch.
  defp two_member_task!(alpha, beta) do
    two_member_workspace(alpha, beta)
    |> workspace_task!(%{
      "alpha" => %{
        "commit_sha" => alpha.tip,
        "branch_name" => @branch,
        "base_sha" => alpha.base
      },
      "beta" => %{
        "commit_sha" => beta.tip,
        "branch_name" => @branch,
        "base_sha" => beta.base
      }
    })
  end

  # A task carrying the STRING-keyed `:workspace` opt (`Workspace.to_map/1`) plus
  # the STRING-keyed result `repos` map a JSON round trip produces, with the
  # top-level facts mirrored from the PRIMARY member exactly as
  # `EvoGit.Runtime.Workspace` reports them.
  defp workspace_task!(%Workspace{} = workspace, repos, extra_opts \\ []) do
    primary = Workspace.primary(workspace)
    entry = Map.get(repos, primary.id) || %{}
    commit_sha = entry["commit_sha"]
    branch_name = entry["branch_name"]

    %TaskInfo{
      id: "workspace_#{System.unique_integer([:positive])}",
      type: :evolve,
      status: :completed,
      project_path: workspace.path,
      commit_sha: commit_sha,
      branch_name: branch_name,
      base_sha: nil,
      opts:
        [
          path: workspace.path,
          workspace_point: workspace.point,
          workspace: Workspace.to_map(workspace)
        ] ++ extra_opts,
      result:
        {:ok,
         %{
           "commit_sha" => commit_sha,
           "branch_name" => branch_name,
           "repos" => repos,
           "vct" => %{"point" => workspace.point, "commit_sha" => String.duplicate("c", 40)}
         }}
    }
  end

  # A repository's observable state: HEAD, current branch, branch listing,
  # tracked files and working tree. Two equal snapshots mean nothing moved.
  defp snapshot!(repo) do
    %{
      head: Git.rev_parse(repo, "HEAD"),
      branch: Git.current_branch(repo),
      branches: Git.list_branches(repo),
      tracked: git!(repo, ["ls-tree", "-r", "--name-only", "HEAD"]),
      status: git!(repo, ["status", "--porcelain"])
    }
  end

  # Writes/overwrites a file, stages it, commits, and returns the full SHA.
  defp commit!(repo, filename, content, message) do
    File.write!(Path.join(repo, filename), content)
    {:ok, _} = Git.add(repo, filename)
    {:ok, _} = Git.commit(repo, message)
    {:ok, sha} = Git.rev_parse(repo, "HEAD")
    sha
  end

  defp git!(dir, args) do
    {output, status} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)

    if status != 0 do
      flunk("git #{Enum.join(args, " ")} failed in #{dir}: #{output}")
    end

    String.trim(output)
  end
end
