# Coverage for the REVIEW page of a WORKSPACE RUN — the top-level unit of the
# workspace model (`docs/workspace-model.md` §1/§3).
#
# A workspace groups one or more projects: one `vct:///workspaces/<slug>` point over an
# ORDERED member roster of real git repositories. A task admitted on that
# point is a WORKSPACE RUN, so the review page renders ONE CARD PER MEMBER IN
# ROSTER ORDER: an unchanged member keeps its card ("no changes") and a member
# whose repository no longer resolves keeps its entry too — the roster, not the
# result's `repos` map, is the source of the entries. The point's slug is
# editable (a saved slug change moves the point).
#
# Merge/reject are PER MEMBER (against real repositories), while the task-level
# actions (Create PR / Extract Skills / auto-resolve / follow-up) are
# PRIMARY-scoped and a workspace run is NEVER resumable. The run's
# workspace-context commit lives in the VCT ROOT repository, never on a member
# branch. A LEGACY task (no `:workspace` opt) still yields exactly ONE
# `"primary"` entry and renders the single-repo view unchanged.
#
# The mutation-free contracts run async; the module that CLICKS a
# task-mutating action is `async: false` (see its own header comment).
Code.require_file("review_test_helper.exs", __DIR__)

defmodule EvoDashWeb.ReviewLiveWorkspaceTest.Fixtures do
  @moduledoc false

  # Defined ABOVE both case modules on purpose: every function here is used at
  # RUNTIME (a fixture builder, a DOM reader, a bounded poll), and a helper
  # module below an `async: true` case module can still be compiling while that
  # module's first test runs — which would degrade into a `{:error, :nofile}`.
  import ExUnit.Assertions
  import ExUnit.Callbacks
  import EvoDashWeb.ReviewLiveTest.Helpers

  @poll_ms 2
  @wait_budget_ms 30_000

  @doc """
  The canonical workspace fixture: four roster members, ids stable and
  deliberately NOT alphabetical.

    * `"web"` — the PRIMARY member, a real repo with a `task-branch` change;
    * `"api"` — a real repo with the template change PLUS one commit of its own
      (`"api: add endpoint"`), so the Commits tab can prove it lists THAT
      member's history;
    * `"docs"` — a real repo whose result entry carries a nil branch but the
      SAME non-nil commit/base SHA (NO CHANGES): the zero-diff shape a workspace
      run records for a member that produced nothing;
    * `"legacy"` — an UNRESOLVED member (nil path, no `repos` entry at all).

  A roster that sorted by id would render `api, docs, legacy, web`; the page
  must keep the roster order instead.
  """
  def build_workspace! do
    {web_dir, web_sha, web_base} = copy_review_template!("evogit_ws_web_", "main", nil)
    {api_dir, _template_sha, api_base} = copy_review_template!("evogit_ws_api_", "main", nil)
    {docs_dir, _docs_sha, docs_base} = copy_review_template!("evogit_ws_docs_", "main", nil)

    git!(api_dir, ["checkout", "task-branch"])
    File.write!(Path.join(api_dir, "endpoint.txt"), "endpoint\n")
    git!(api_dir, ["add", "endpoint.txt"])
    git!(api_dir, ["commit", "-m", "api: add endpoint"])
    [api_sha] = api_dir |> git!(["rev-parse", "HEAD"]) |> String.split()
    git!(api_dir, ["checkout", "main"])

    members = [
      workspace_member("web", "web", web_dir, role: "primary"),
      workspace_member("api", "api", api_dir),
      workspace_member("docs", "docs", docs_dir),
      workspace_member("legacy", "legacy", nil)
    ]

    repos = %{
      "web" => %{"commit_sha" => web_sha, "branch_name" => "task-branch", "base_sha" => web_base},
      "api" => %{"commit_sha" => api_sha, "branch_name" => "task-branch", "base_sha" => api_base},
      "docs" => %{
        "commit_sha" => docs_base,
        "branch_name" => nil,
        "base_sha" => docs_base
      }
    }

    %{
      members: members,
      repos: repos,
      web_dir: web_dir,
      api_dir: api_dir,
      web_sha: web_sha,
      web_base: web_base,
      api_sha: api_sha,
      docs_base: docs_base
    }
  end

  @doc "The rendered `#repo-card-*` ids, in DOM order, without the prefix."
  def repo_card_ids(html) do
    html
    |> Floki.parse_document!()
    |> Floki.find("[id^='repo-card-']")
    |> Enum.map(fn node ->
      node |> Floki.attribute("id") |> List.first() |> String.replace_prefix("repo-card-", "")
    end)
  end

  @doc "ONE repo card's parsed DOM node (flunks when the card is missing)."
  def card(html, repo_id) do
    case html |> Floki.parse_document!() |> Floki.find("#repo-card-#{repo_id}") do
      [node] -> node
      other -> flunk("expected exactly one #repo-card-#{repo_id}, got #{length(other)}")
    end
  end

  @doc "One repo's `resolution` from the page's `@review_repos`."
  def repo_resolution(view, repo_id) do
    assigns(view).review_repos
    |> Enum.find(&(&1.repo_id == repo_id))
    |> case do
      nil -> flunk("no review repo #{inspect(repo_id)} on the page")
      repo -> repo.resolution
    end
  end

  @doc "The rendered `#repo-resolution-<id>` badge text of ONE card."
  def badge_text(html, repo_id) do
    html
    |> Floki.parse_document!()
    |> Floki.find("#repo-resolution-#{repo_id}")
    |> Floki.text()
  end

  # Every review action runs OFF-PROCESS (supervised task + `{:review_action_result,
  # …}`), so a click proves DISPATCH only: poll the page's own in-progress marker
  # until it clears. (The equivalent helper in `review_live_test.exs` is
  # file-local to that suite and cannot be imported here.)
  def await_action_settled(view, timeout \\ @wait_budget_ms) do
    wait_until(fn -> assigns(view)[:review_action] == nil end, timeout)
    Phoenix.LiveViewTest.render(view)
  catch
    # A stopped view (the page navigated away) is settled by definition.
    :exit, _ -> ""
  end

  @doc "Bounded 2 ms poll — never a fixed sleep."
  def wait_until(fun, timeout \\ @wait_budget_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) > deadline do
        flunk("timed out waiting for #{inspect(fun)}")
      else
        Process.sleep(@poll_ms)
        do_wait_until(fun, deadline)
      end
    end
  end

  @doc """
  Puts a stub `gh` FIRST on `PATH` that records its working directory into
  `marker` and fails. `create_pr` reaches the core's `gh`-based remote creation
  with `cd: repo_path`, so the recorded directory is the repository the page
  chose to open the PR from.

  `PATH` is PROCESS-GLOBAL — only an `async: false` module may call this.
  """
  def install_recording_gh_stub! do
    dir = review_tmp_path("evogit_ws_gh_")
    File.mkdir_p!(dir)
    marker = Path.join(dir, "cwd.txt")
    exe = Path.join(dir, "gh")

    File.write!(exe, "#!/bin/sh\npwd > \"#{marker}\"\nexit 1\n")
    File.chmod!(exe, 0o755)

    previous = System.get_env("PATH") || ""
    System.put_env("PATH", dir <> ":" <> previous)

    on_exit(fn ->
      System.put_env("PATH", previous)
      File.rm_rf!(dir)
    end)

    %{dir: dir, marker: marker}
  end
end

defmodule EvoDashWeb.ReviewLiveWorkspaceRunTest do
  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import EvoDashWeb.ReviewLiveTest.Helpers
  import EvoDashWeb.ReviewLiveWorkspaceTest.Fixtures

  alias EvoDashWeb.ReviewLive.LoadData

  setup_all do
    setup_review_templates!([{"main", nil}])
  end

  setup context do
    setup_async_review(context)
  end

  describe "LoadData.load/3 on a workspace run" do
    test "returns one entry per member in ROSTER ORDER, primary projected flat" do
      fx = build_workspace!()
      task_id = seed_workspace_task!(fx.members, fx.repos)

      assert {:ok, loaded} = LoadData.load(node(), task_id)

      # MEMBER ORDER, not id order: an alphabetical roster would be
      # ["api", "docs", "legacy", "web"].
      assert Enum.map(loaded.review_repos, & &1.repo_id) == ["web", "api", "docs", "legacy"]

      for repo <- loaded.review_repos do
        assert repo.member_id == repo.repo_id
        assert is_binary(repo.member_name) and String.trim(repo.member_name) != ""
      end

      assert Map.new(loaded.review_repos, &{&1.repo_id, &1.member_role}) == %{
               "web" => "primary",
               "api" => "member",
               "docs" => "member",
               "legacy" => "member"
             }

      assert Map.new(loaded.review_repos, &{&1.repo_id, &1.changed?}) == %{
               "web" => true,
               "api" => true,
               "docs" => false,
               "legacy" => false
             }

      # The flat assigns are PROJECTED from the primary member.
      assert loaded.primary_repo.repo_id == "web"
      assert loaded.primary_repo.member_role == "primary"
      assert loaded.repo_path == fx.web_dir
      assert loaded.branch_name == "task-branch"
      assert loaded.commit_sha == fx.web_sha
      assert loaded.base_sha == fx.web_base

      # The workspace identity + the commit the run recorded in the VCT ROOT.
      assert loaded.vct_point == workspace_point()
      assert loaded.vct_commit_sha == workspace_root_sha()
      assert loaded.workspace_name == "Review Demo"

      # A workspace run owns no single branch/worktree to resume from, and it is
      # not a "no changes" dismissal while a member changed.
      assert loaded.can_resume == false
      assert loaded.is_no_changes == false

      # Aggregate stats SUM across members: web 1 commit / 1 file,
      # api 2 commits / 2 files, docs and legacy nothing.
      assert loaded.stats.files_count == 3
      assert loaded.stats.commits_count == 3
      assert loaded.stats.additions > 0
      assert loaded.stats.deletions == 0
    end

    test "an unchanged member keeps its card entry and an unresolved member keeps its entry" do
      fx = build_workspace!()
      task_id = seed_workspace_task!(fx.members, fx.repos)

      assert {:ok, loaded} = LoadData.load(node(), task_id)
      assert length(loaded.review_repos) == 4

      docs = Enum.find(loaded.review_repos, &(&1.repo_id == "docs"))
      assert docs.member_name == "docs"
      assert docs.branch_name == nil
      # The unchanged member reports the SAME non-nil commit/base SHA. The
      # from-SHAs snapshot reader is CHANGE-gated, so neither a metadata map nor
      # a commit list is derived from that equal pair.
      assert docs.commit_sha == fx.docs_base
      assert docs.base_sha == fx.docs_base
      assert docs.commit_sha == docs.base_sha
      assert docs.review_data == nil
      assert docs.commits == []
      assert docs.changed? == false
      assert docs.resolution == nil
      # The unchanged member still OWNS a resolved repository path.
      assert Path.basename(docs.repo_path) =~ "evogit_ws_docs_"
      assert File.dir?(docs.repo_path)

      legacy = Enum.find(loaded.review_repos, &(&1.repo_id == "legacy"))
      assert legacy.member_name == "legacy"
      assert legacy.repo_path == nil
      assert legacy.branch_exists == false
      assert legacy.merge_targets == []
      assert legacy.default_merge_target == nil
      assert legacy.review_data == nil
      assert legacy.commits == []
      assert legacy.changed? == false
      assert legacy.resolution == nil
    end
  end

  describe "the review page for a workspace run" do
    test "renders ONE card per member in MEMBER ORDER with per-member merge forms", %{
      conn: conn
    } do
      fx = build_workspace!()
      task_id = seed_workspace_task!(fx.members, fx.repos)

      {:ok, view, _html} = live(conn, ~p"/review/#{task_id}")
      html = flush_review_load(view)

      assert repo_card_ids(html) == ["web", "api", "docs", "legacy"]

      # Member identity: the primary badge on the first card only.
      primary_card = card(html, "web")
      assert Floki.text(primary_card) =~ "Primary"
      assert Floki.text(primary_card) =~ "web"
      refute Floki.text(card(html, "api")) =~ "Primary"
      assert Floki.text(card(html, "api")) =~ "api"
      assert Floki.text(card(html, "docs")) =~ "docs"

      # Per-member merge forms: each change-bearing member owns ONE form with its
      # OWN repo_id + target_branch — never a fan-out across members.
      for id <- ["web", "api"] do
        assert [form] = Floki.find(card(html, id), "#merge-form-#{id}")
        assert Floki.attribute(form, "phx-submit") == ["merge"]
        assert form |> Floki.find("input[name='repo_id']") |> Floki.attribute("value") == [id]
        assert Floki.find(form, "select[name='target_branch']") != []
        assert Floki.find(card(html, id), "[phx-click='reject']") != []
      end

      # The unchanged member and the unresolved member offer NO merge/reject and
      # are stated honestly instead of disappearing.
      for id <- ["docs", "legacy"] do
        assert Floki.find(card(html, id), "#merge-form-#{id}") == []
        assert Floki.find(card(html, id), "[phx-click='merge']") == []
        assert Floki.find(card(html, id), "[phx-click='reject']") == []
        assert Floki.find(card(html, id), "[phx-click='ignore']") == []
      end

      assert Floki.text(card(html, "docs")) =~ "No code changes in this repository."

      # Zero-diff regression: the equal-SHA unchanged member renders NO zero
      # stat line (`+0` / `−0` U+2212 / `0 files`) and NO diff affordance, and
      # every change-bearing member keeps its own.
      docs_html = Floki.raw_html(card(html, "docs"))
      refute docs_html =~ "+0"
      refute docs_html =~ "−0"
      refute docs_html =~ "0 files"
      assert Floki.find(card(html, "docs"), "[phx-click='open_repo_diff']") == []
      refute docs_html =~ "View diff"

      for id <- ["web", "api"] do
        assert Floki.find(card(html, id), "[phx-click='open_repo_diff']") != []
      end

      assert Floki.text(card(html, "legacy")) =~ "Repository path unavailable"
    end

    test "the header carries the workspace point and the context commit, and the Commits tab lists each member's own history",
         %{conn: conn} do
      fx = build_workspace!()
      task_id = seed_workspace_task!(fx.members, fx.repos)
      short = String.slice(workspace_root_sha(), 0, 7)

      {:ok, view, _html} = live(conn, ~p"/review/#{task_id}")
      html = flush_review_load(view)

      assert has_element?(view, "#review-vct-point-header", workspace_point())
      assert html =~ "Workspace context commit"
      # The chip's short sha, and the full value in its title.
      assert html =~ short
      assert html =~ ~s(title="#{workspace_root_sha()}")

      # Commits tab: the ACTIVE repo is the primary member.
      view |> element(~s(#review-tabs button[phx-value-tab="commits"])) |> render_click()
      html = render(view)

      assert assigns(view).active_repo_id == "web"

      assert Floki.text(Floki.find(Floki.parse_document!(html), "#review-commits")) =~
               "Agent change commit"

      refute html =~ "api: add endpoint"

      # Switching the repo selector lists the API member's OWN commits.
      html =
        view
        |> element("#commits-repo-switch-form")
        |> render_change(%{"repo_id" => "api"})

      assert assigns(view).active_repo_id == "api"

      assert Floki.text(Floki.find(Floki.parse_document!(html), "#review-commits")) =~
               "api: add endpoint"
    end

    test "the :commit route for the workspace-context commit has no diff", %{conn: conn} do
      fx = build_workspace!()
      task_id = seed_workspace_task!(fx.members, fx.repos)
      root_sha = workspace_root_sha()

      {:ok, view, _html} = live(conn, ~p"/review/#{task_id}/commit/#{root_sha}")
      html = flush_review_load(view)

      # The context commit is SYNTHESIZED (it lives in the VCT root repository,
      # never on a member branch) and carries no diff: no member repo is read.
      assert assigns(view).commit_header.message == "Workspace context commit"
      assert assigns(view).commit_header.sha == root_sha
      assert assigns(view).commit_data == nil

      # The commit-inspection shell (back link + the context commit's sha badge).
      assert html =~ "Back to review"
      assert html =~ ~s(title="#{root_sha}")
      refute has_element?(view, "#diff-viewer")
      refute has_element?(view, "#review-empty-diff")

      # PRODUCTION MISMATCH (reported, not fixed here): the page passes
      # `unavailable: is_nil(@commit_data)` to `commit_detail_header/1`, so this
      # deliberately diff-less context commit currently renders the
      # "Commit unavailable" headline + `#review-commit-error` instead of the
      # "Workspace context commit" label. This suite pins the DATA contract
      # (header message, nil diff, no diff layout, no member git read); the
      # rendered copy is left unpinned until production decides.
    end
  end

  describe "a legacy repository-scoped task" do
    test "still yields exactly ONE primary entry and the single-repo view", %{conn: conn} do
      {repo_dir, change_sha, base_sha} = copy_review_template!("evogit_ws_legacy_", "main", nil)
      task_id = seed_review_task!(repo_dir, change_sha, base_sha)

      assert {:ok, loaded} = LoadData.load(node(), task_id)
      assert [repo] = loaded.review_repos
      assert repo.repo_id == "primary"
      assert repo.member_id == nil
      assert repo.member_role == nil
      assert repo.member_name == nil
      assert repo.changed? == true

      # No workspace facts at all — the ordinary path, byte for byte.
      assert loaded.vct_point == nil
      assert loaded.vct_commit_sha == nil
      assert loaded.workspace_name == nil

      {:ok, view, _html} = live(conn, ~p"/review/#{task_id}")
      html = flush_review_load(view)

      assert repo_card_ids(html) == ["primary"]
      refute has_element?(view, "#review-vct-point-header")
      refute html =~ "Workspace context commit"
      # The legacy card keeps its own label and offers the ordinary action row.
      assert Floki.text(card(html, "primary")) =~ "Primary repository"
      assert [form] = Floki.find(card(html, "primary"), "#merge-form-primary")

      assert form |> Floki.find("input[name='repo_id']") |> Floki.attribute("value") == [
               "primary"
             ]

      # A single repo means NO repo selector on the Commits tab.
      view |> element(~s(#review-tabs button[phx-value-tab="commits"])) |> render_click()
      assert repo_select_state(render(view)).values == []
    end
  end
end

# The mutation-free contracts above stay `async: true`; this module CLICKS
# task-mutating review actions and is therefore `async: false`, with two
# forcing globals:
#
#   1. a mutating review action persists the aggregate review status, which
#      broadcasts `{:task_updated, …}` on the global `"tasks"` PubSub topic and
#      arms EVERY mounted page's reload debounce (a concurrent module's quiet
#      assertions would see it);
#   2. `install_recording_gh_stub!/0` prepends to the PROCESS-GLOBAL `PATH` so
#      `create_pr`'s `gh` call is captured instead of hitting GitHub.
defmodule EvoDashWeb.ReviewLiveWorkspaceActionsTest do
  use EvoDashWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import EvoDashWeb.ReviewLiveTest.Helpers
  import EvoDashWeb.ReviewLiveWorkspaceTest.Fixtures

  setup_all do
    setup_review_templates!([{"main", nil}])
  end

  setup context do
    setup_async_review(context)
  end

  describe "per-member merge and reject on REAL repositories" do
    test "each action settles on ONE member's card and leaves the siblings untouched", %{
      conn: conn
    } do
      fx = build_workspace!()
      task_id = seed_workspace_task!(fx.members, fx.repos)

      {:ok, view, _html} = live(conn, ~p"/review/#{task_id}")
      flush_review_load(view)

      assert EvoGit.Review.branch_exists?(fx.web_dir, "task-branch") == true
      assert EvoGit.Review.branch_exists?(fx.api_dir, "task-branch") == true

      # MERGE the primary member through its OWN form (hidden repo_id + select).
      view
      |> element("#merge-form-web")
      |> render_submit(%{"target_branch" => "main"})

      html = await_action_settled(view)

      assert repo_resolution(view, "web") == %{state: :merged, target: "main"}
      assert repo_resolution(view, "api") == nil
      assert badge_text(html, "web") =~ "Merged into main"
      # REAL git evidence: web's task-branch was merged into main and deleted,
      # while the api member's branch is untouched.
      assert EvoGit.Review.branch_exists?(fx.web_dir, "task-branch") == false
      assert File.exists?(Path.join(fx.web_dir, "feature.txt"))
      assert EvoGit.Review.branch_exists?(fx.api_dir, "task-branch") == true

      # REJECT the api member: one click on THAT card's own button, so the
      # `phx-value-repo_id` it carries is what scopes the action.
      view |> element("#repo-card-api [phx-click='reject']") |> render_click()
      await_action_settled(view)

      # Both cards settle independently: web stays merged, api becomes rejected.
      # Polled (a self-triggered reload may be in flight) and asserted through
      # the rendered badges.
      wait_until(fn ->
        html = render(view)
        badge_text(html, "web") =~ "Merged" and badge_text(html, "api") =~ "Rejected"
      end)

      assert EvoGit.Review.branch_exists?(fx.api_dir, "task-branch") == false
      # The unchanged member never acquires a resolution.
      assert repo_resolution(view, "docs") == nil
    end
  end

  describe "PRIMARY-scoped task actions" do
    test "PR / Extract Skills / auto-resolve target the primary member and the run is not resumable",
         %{conn: conn} do
      fx = build_workspace!()
      task_id = seed_workspace_task!(fx.members, fx.repos)

      {:ok, view, _html} = live(conn, ~p"/review/#{task_id}")
      html = flush_review_load(view)

      # The primary member IS the task-action scope.
      assert assigns(view).primary_repo.repo_path == fx.web_dir
      assert assigns(view).primary_repo.member_role == "primary"
      assert assigns(view).primary_repo.member_id == "web"

      # A workspace run is NEVER resumable: no follow-up control at all (the
      # `phx-click="resume"` selector is pinned positively by
      # `review_live_test.exs` for a `can_resume: true` page).
      assert assigns(view).can_resume == false
      refute html =~ ~s(phx-click="resume")
      refute has_element?(view, "button[phx-click='resume']")

      # Auto-resolve is PRIMARY-scoped and refused without a primary conflict
      # (nothing is spawned, no task is started). Its button only renders inside
      # a DETECTED-conflict strip, so the server-side guard is driven directly.
      render_click(view, "auto_resolve")
      assert assigns(view).flash["error"] =~ "Auto-resolve unavailable"
      assert assigns(view).review_action == nil

      # Extract Skills opens its modal on the primary member; the confirm submit
      # is deliberately NOT exercised (it would start a real core task), so the
      # primary scoping is pinned through the assign the handler reads.
      view |> element("[phx-click='extract_skills']") |> render_click()
      assert assigns(view).show_extract_modal == true

      # The modal carries TWO cancel affordances (backdrop + Cancel button), so
      # its close event is driven directly.
      render_click(view, "cancel_extract_skills")
      assert assigns(view).show_extract_modal == false

      # Create PR reads the PRIMARY member's repository path: shadow `gh` with a
      # stub that records its working directory.
      gh = install_recording_gh_stub!()

      ExUnit.CaptureLog.capture_log(fn ->
        view |> element("[phx-click='create_pr']") |> render_click()
        await_action_settled(view)
        wait_until(fn -> File.exists?(gh.marker) end)
      end)

      recorded = gh.marker |> File.read!() |> String.trim()
      assert Path.basename(recorded) == Path.basename(fx.web_dir)
      refute Path.basename(recorded) == Path.basename(fx.api_dir)
      assert File.dir?(Path.join(recorded, ".git"))
    end
  end
end
