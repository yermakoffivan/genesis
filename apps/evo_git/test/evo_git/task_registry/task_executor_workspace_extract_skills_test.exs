defmodule EvoGit.TaskRegistry.TaskExecutorWorkspaceExtractSkillsTest do
  @moduledoc """
  Pins which repository `EvoGit.TaskRegistry.TaskExecutor`'s `:extract_skills`
  arm reads for a WORKSPACE task.

  Skill extraction is single-repository work: it reads ONE repository's history.
  On a workspace task that repository must be the workspace's PRIMARY MEMBER —
  a real git repository — and NEVER the workspace's own physical directory,
  which in production is a mirror directory inside the VCT root repository (one
  symlink per member), not a git repository. `TaskExecutor`'s `@doc false` seam
  `extract_skills_repo_path/1` is the ONE code path the `:extract_skills` arm
  executes, so pinning it pins the routing:

    * a workspace task (a non-nil workspace fact under the atom `:workspace` key
      or the string `"workspace"` key) answers the PRIMARY member's OS path
      (`EvoGit.Core.Workspace.from_opts/1` + `primary/1`), and raises
      `ArgumentError` when the workspace has no usable primary;
    * every other task answers `opts[:path]` verbatim (`Keyword.fetch!/2`, so a
      missing `:path` raises `KeyError`), and a `workspace: nil` fact is NOT a
      workspace task.

  `async: true`: nothing global is touched — every repository and workspace
  directory is a per-test unique temp dir, no config is read, no app-env seam
  is installed and the VCT is never started. The only cross-process write is
  the per-repo-path `EvoGit.GitEnv` identity memo, which is async-safe by
  convention in this suite (it is keyed by the unique path and holds the same
  value a fresh read would produce).
  """

  use ExUnit.Case, async: true

  alias EvoGit.Adapters.Git
  alias EvoGit.Core.Workspace
  alias EvoGit.TaskRegistry.TaskExecutor

  setup do
    base = temp_dir!("evogit_ws_extract_skills")
    on_exit(fn -> File.rm_rf(base) end)

    workspace_dir = Path.join(base, "workspace")
    File.mkdir_p!(workspace_dir)

    primary_repo = member_repo!(Path.join(base, "primary"))
    secondary_repo = member_repo!(Path.join(base, "secondary"))

    %{
      base: base,
      workspace_dir: workspace_dir,
      primary_repo: primary_repo,
      secondary_repo: secondary_repo,
      facts:
        workspace_facts(workspace_dir, [
          workspace_member("primary", "primary", primary_repo),
          workspace_member("secondary", "member", secondary_repo)
        ])
    }
  end

  test "answers the PRIMARY member's repository, never the workspace directory", %{
    workspace_dir: workspace_dir,
    primary_repo: primary_repo,
    secondary_repo: secondary_repo,
    facts: facts
  } do
    answer = TaskExecutor.extract_skills_repo_path(path: workspace_dir, workspace: facts)

    # The primary member's REAL repository, not the workspace mirror directory
    # and not another member.
    assert answer == primary_repo
    assert answer != workspace_dir
    assert answer != secondary_repo

    # The answer is a usable repository: `.git` genuinely exists (the fixture
    # committed into it) and `Runtime.ensure_repo/1` is an idempotent no-op on
    # an existing repository.
    assert File.dir?(Path.join(answer, ".git"))
    assert EvoGit.Runtime.ensure_repo(answer) == :ok

    # The workspace directory is untouched and stays a NON-repository.
    refute File.dir?(Path.join(workspace_dir, ".git"))
    assert File.ls!(workspace_dir) == []
  end

  test "accepts the decoded string-keyed workspace spelling", %{
    workspace_dir: workspace_dir,
    primary_repo: primary_repo,
    facts: facts
  } do
    # A leniently decoded persisted row hands the workspace fact back under the
    # STRING key; `:path` stays atom-keyed (it feeds `Keyword.fetch!/2`).
    answer =
      TaskExecutor.extract_skills_repo_path([{:path, workspace_dir}, {"workspace", facts}])

    assert answer == primary_repo
  end

  test "selects the member whose role is primary even when it is listed after another member",
       %{workspace_dir: workspace_dir, primary_repo: primary_repo, secondary_repo: secondary_repo} do
    facts =
      workspace_facts(workspace_dir, [
        workspace_member("secondary", "member", secondary_repo),
        workspace_member("primary", "primary", primary_repo)
      ])

    assert TaskExecutor.extract_skills_repo_path(path: workspace_dir, workspace: facts) ==
             primary_repo
  end

  test "raises ArgumentError when the workspace has no usable primary member path", %{
    workspace_dir: workspace_dir
  } do
    facts = workspace_facts(workspace_dir, [])

    error =
      assert_raise ArgumentError, fn ->
        TaskExecutor.extract_skills_repo_path(path: workspace_dir, workspace: facts)
      end

    assert error.message =~ ~r/needs a resolvable primary member with an OS path/
    # The message names the offending workspace through `Workspace.describe/1`.
    assert error.message =~ "vct:///workspaces/extract"
  end

  test "raises ArgumentError for a garbage workspace fact", %{workspace_dir: workspace_dir} do
    error =
      assert_raise ArgumentError, fn ->
        TaskExecutor.extract_skills_repo_path(path: workspace_dir, workspace: "garbage")
      end

    # A non-map workspace fact resolves to no workspace at all, which
    # `Workspace.describe/1` renders as the unknown-workspace label.
    assert error.message =~ "workspace '(unknown)'"

    # A member list whose ONLY member has no path is dropped by the resolver, so
    # it is the same unusable-primary case.
    pathless = workspace_facts(workspace_dir, [workspace_member("one", "primary", nil)])

    pathless_error =
      assert_raise ArgumentError, fn ->
        TaskExecutor.extract_skills_repo_path(path: workspace_dir, workspace: pathless)
      end

    assert pathless_error.message =~ ~r/needs a resolvable primary member with an OS path/
    assert pathless_error.message =~ "vct:///workspaces/extract"
  end

  test "answers opts[:path] byte-identically for a non-workspace task", %{
    primary_repo: primary_repo
  } do
    assert TaskExecutor.extract_skills_repo_path(path: primary_repo, objective: "x") ==
             primary_repo

    # A `nil` workspace fact is NOT a workspace task — it falls through to
    # `opts[:path]`.
    assert TaskExecutor.extract_skills_repo_path(path: primary_repo, workspace: nil) ==
             primary_repo
  end

  test "raises KeyError when a non-workspace task has no :path" do
    assert_raise KeyError, fn ->
      TaskExecutor.extract_skills_repo_path(objective: "x")
    end
  end

  ## Fixtures

  # A fresh temp dir owned by THIS BEAM: the OS pid component is required because
  # `System.unique_integer/0` is unique only within one BEAM.
  defp temp_dir!(prefix) do
    Path.join(
      System.tmp_dir!(),
      "#{prefix}_#{:os.getpid()}_#{System.unique_integer([:positive])}"
    )
  end

  # A REAL git repository with history, so `.git` genuinely exists and the path
  # is a usable repository — not just a directory that happens to be named so.
  defp member_repo!(path) do
    File.mkdir_p!(path)
    {:ok, _} = Git.init(path)
    File.write!(Path.join(path, "README.md"), "# #{Path.basename(path)}\n")
    {:ok, _} = Git.add(path)
    {:ok, _} = Git.commit(path, "Initial commit")
    path
  end

  defp workspace_member(id, role, path) do
    %Workspace.Member{id: id, role: role, name: id, path: path}
  end

  # The STRING-keyed workspace fact a task opt carries
  # (`EvoGit.Core.Workspace.to_map/1`'s shape).
  defp workspace_facts(workspace_dir, members) do
    %Workspace{
      point: "vct:///workspaces/extract",
      slug: "extract",
      name: "Extract",
      path: workspace_dir,
      members: members
    }
    |> Workspace.to_map()
  end
end
