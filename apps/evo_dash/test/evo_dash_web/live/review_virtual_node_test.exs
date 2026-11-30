# Permanent coverage for the REVIEW page's VCT VIRTUAL-NODE handling.
#
# A task started on a workspace point (`vct:///workspaces/<slug>`) executes in
# the VCT tree and owns no git repository: no branch, no worktree, no commit,
# `repos: %{}`. Its opts carry `virtual_node: true` + `vct_point`, and its
# result's `vct` entry records the VCT ROOT commit. The page must state that
# honestly — one minimal repo entry, the VCT root commit, and NONE of the
# merge/PR/auto-resolve/reject/Extract-Skills machinery — with no git read.
Code.require_file("review_test_helper.exs", __DIR__)

defmodule EvoDashWeb.ReviewLiveVirtualNodeTest do
  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import EvoDashWeb.ReviewLiveTest.Helpers

  alias EvoDashWeb.ReviewLive.LoadData

  setup_all do
    # Building a real repo is required by ONLY the "no git read" probe below:
    # the probe proves the virtual-node path ignores a live task-branch. Every
    # other test here mounts a repo-less virtual node.
    setup_review_templates!([{"main", nil}])
  end

  setup context do
    setup_async_review(context)
  end

  describe "LoadData.load/3 on a VCT virtual node" do
    test "returns the virtual-node facts and ONE minimal repo entry" do
      task_id = seed_virtual_node_task!()
      point = virtual_node_point()
      root_sha = virtual_node_root_sha()

      assert {:ok, loaded} = LoadData.load(node(), task_id)

      assert loaded.is_virtual_node == true
      assert loaded.vct_point == point
      assert loaded.vct_commit_sha == root_sha
      # The point resolves to an OS path on the viewed node (best-effort; the
      # card omits the line when it cannot).
      assert is_binary(loaded.vct_physical_path)
      assert String.contains?(loaded.vct_physical_path, "workspaces")
      # Nothing to resume from — a virtual node has no branch/worktree.
      assert loaded.can_resume == false

      assert [repo] = loaded.review_repos
      assert repo.repo_id == "primary"
      assert repo.repo_path == nil
      assert repo.branch_name == nil
      assert repo.commit_sha == nil
      assert repo.base_sha == nil
      assert repo.branch_exists == false
      assert repo.merge_targets == []
      assert repo.default_merge_target == nil
      assert repo.review_data == nil
      assert Map.get(repo, :virtual_node?) == true

      # Exactly the labelled VCT ROOT commit, nothing else.
      assert [commit] = repo.commits
      assert commit.sha == root_sha
      assert commit.short_sha == String.slice(root_sha, 0, 7)
      assert commit.message == "VCT root commit"

      # The flat assigns project the one primary entry.
      assert loaded.branch_exists == false
      assert loaded.merge_targets == []
      assert loaded.commits == repo.commits

      # No changes anywhere: the completed task is dismissed via "Mark as read".
      assert loaded.is_no_changes == true
      assert loaded.stats.commits_count == 1
      assert loaded.stats.files_count == 0
    end

    test "skips every git read even when the opts name a real repo with a live task-branch" do
      {repo_dir, change_sha, _base_sha} =
        copy_review_template!("evogit_virtual_probe_", "main", nil)

      point = virtual_node_point()
      root_sha = virtual_node_root_sha()

      # Adversarial fixture: the opts DO name a real repo, and the result
      # carries a branch_name/commit_sha that the ordinary path WOULD resolve.
      task_id =
        seed_virtual_node_task!(
          opts: [
            virtual_node: true,
            vct_point: point,
            path: repo_dir,
            objective: "Test objective"
          ],
          result:
            {:ok,
             %{
               "vct" => %{"point" => point, "commit_sha" => root_sha},
               "commit_sha" => change_sha,
               "branch_name" => "task-branch",
               "result" => "Agent summary",
               "pr_url" => nil,
               "pr_title" => nil,
               "repos" => %{
                 "primary" => %{"commit_sha" => change_sha, "branch_name" => "task-branch"}
               }
             }}
        )

      assert {:ok, loaded} = LoadData.load(node(), task_id)
      assert [repo] = loaded.review_repos

      # The branch really exists, so the ordinary builder would have reported
      # it — the virtual-node path must not have consulted git at all.
      assert EvoGit.Review.branch_exists?(repo_dir, "task-branch") == true
      assert repo.repo_path == nil
      assert repo.branch_name == nil
      assert repo.branch_exists == false
      assert repo.review_data == nil
      assert repo.merge_targets == []

      assert [%{message: "VCT root commit", sha: ^root_sha}] = repo.commits
      refute Enum.any?(repo.commits, &(&1.sha == change_sha))
    end
  end

  describe "the review page for a VCT virtual node" do
    test "renders the honest virtual-node card and none of the merge machinery", %{conn: conn} do
      task_id = seed_virtual_node_task!()
      point = virtual_node_point()

      {:ok, view, _html} = live(conn, ~p"/review/#{task_id}")
      html = flush_review_load(view)

      assert assigns(view).is_virtual_node == true
      assert assigns(view).can_resume == false

      # The point's identity chip in the header.
      assert has_element?(view, "#review-vct-point-header", point)

      # The honest substitute for the per-repo cards.
      assert has_element?(view, "#review-virtual-node")
      assert html =~ "VCT virtual node"
      assert html =~ "This task ran on a VCT virtual node — nothing to merge."

      # No repo cards, no batch merge, no per-repo merge form.
      refute has_element?(view, "#review-repo-cards")
      refute has_element?(view, "#merge-all-repositories")
      refute has_element?(view, "#merge-form-primary")
      refute html =~ "Merge into"

      # No PR / Extract-Skills / auto-resolve / reject control at all.
      refute html =~ "Create GitHub PR"
      refute html =~ "Extract Skills"
      refute html =~ "Auto-resolve conflict"

      for event <- ~w(merge merge_all reject auto_resolve create_pr extract_skills) do
        refute html =~ ~s(phx-click="#{event}"), "found a #{event} control on a virtual node"
      end

      # No repo selector / merge-target selection either.
      refute html =~ ~s(phx-value-repo_id="primary")
    end

    test "the Commits tab shows the labelled VCT root commit with no commit links", %{conn: conn} do
      task_id = seed_virtual_node_task!()
      root_sha = virtual_node_root_sha()
      short_sha = String.slice(root_sha, 0, 7)

      {:ok, view, _html} = live(conn, ~p"/review/#{task_id}")
      flush_review_load(view)

      view
      |> element(~s(#review-tabs button[phx-value-tab="commits"]))
      |> render_click()

      html = render(view)

      [commits] = Floki.find(Floki.parse_document!(html), "#review-vct-commits")
      assert Floki.text(commits) =~ "VCT root commit"
      assert Floki.text(commits) =~ short_sha
      # The VCT root commit is a STATIC row — never a link to the :commit route.
      refute Floki.raw_html(commits) =~ "/commit/"

      # Not the ordinary commits list, and the "nothing recorded" state is not
      # shown (one root commit WAS recorded).
      refute html =~ ~s(id="review-commits")
      refute html =~ ~s(id="review-vct-no-commit")
    end

    test "the Files-changed tab states there is no code diff", %{conn: conn} do
      task_id = seed_virtual_node_task!()

      {:ok, view, _html} = live(conn, ~p"/review/#{task_id}")
      flush_review_load(view)

      view
      |> element(~s(#review-tabs button[phx-value-tab="files_changed"]))
      |> render_click()

      html = render(view)

      assert has_element?(view, "#review-virtual-node-no-diff")
      assert html =~ "A virtual node produces no code diff."
      # The split diff layout (tree sidebar + diff viewer) is never rendered.
      refute has_element?(view, "#diff-viewer")
      refute has_element?(view, "#review-file-filter")
    end

    test "the :commit route is a no-diff page, never 'Commit unavailable'", %{conn: conn} do
      task_id = seed_virtual_node_task!()
      root_sha = virtual_node_root_sha()
      short_sha = String.slice(root_sha, 0, 7)

      {:ok, view, _html} = live(conn, ~p"/review/#{task_id}/commit/#{root_sha}")
      html = flush_review_load(view)

      assert assigns(view).is_virtual_node == true
      assert assigns(view).commit_header.message == "VCT root commit"
      assert assigns(view).commit_data == nil

      assert html =~ "VCT root commit"
      assert html =~ short_sha
      assert has_element?(view, "#review-virtual-node-no-diff")
      assert html =~ "A virtual node produces no code diff."

      refute html =~ "Commit unavailable"
      refute has_element?(view, "#review-commit-error")
    end

    test "forged merge-machinery events are server-side no-ops", %{conn: conn} do
      task_id = seed_virtual_node_task!()

      {:ok, view, _html} = live(conn, ~p"/review/#{task_id}")
      flush_review_load(view)

      before = assigns(view)
      assert before.review_action == nil
      assert before.action_loading == false
      assert before.merge_status == nil

      forged = [
        {"merge", %{"repo_id" => "primary"}},
        {"merge_all", %{}},
        {"reject", %{"repo_id" => "primary"}},
        {"auto_resolve", %{}},
        {"merge_target_change", %{"repo_id" => "primary", "target_branch" => "main"}},
        {"create_pr", %{}},
        {"resume", %{}},
        {"extract_skills", %{}},
        {"confirm_extract_skills", %{"user_note" => "forged"}}
      ]

      for {event, params} <- forged do
        render_click(view, event, params)
        applied = assigns(view)

        # Each guard returns BEFORE `next_action_seq/1`, so neither an action
        # marker, nor a busy repo, nor a spawned action/result ever appears.
        assert applied.review_action == nil, "#{event} started a review action"
        assert applied.action_loading == false, "#{event} set action_loading"
        assert applied.action_seq == before.action_seq, "#{event} advanced the action counter"
        assert applied.busy_repos == MapSet.new(), "#{event} marked a repo busy"
        assert applied.show_extract_modal == false, "#{event} opened the Extract Skills modal"
        # The merge-check / merge-target handlers never issue an RPC or mutate
        # the merge state for a virtual node.
        assert applied.merge_status == nil, "#{event} set a merge status"
        assert applied.merge_targets == [], "#{event} populated merge targets"
        assert applied.default_merge_target == nil
      end
    end
  end
end
