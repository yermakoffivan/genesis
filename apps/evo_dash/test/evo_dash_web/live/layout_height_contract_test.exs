defmodule EvoDashWeb.LayoutHeightContractTest do
  # These tests only read rendered markup; onboarding is isolated per process.
  use EvoDashWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  # The HTTP root owns viewport height. Its routed page host and detached
  # chrome are siblings: the shell's page slot supplies geometry, but never
  # contains #main-content. In-shell pages fill #main-content with .shell-fill
  # instead of computing their own viewport height. The static CSS half of
  # this contract lives in assets/css/layout_contract.test.cjs.
  @shell_ids ~w(app-layout workbench-page-host main-content workbench-shell workbench-chrome shell-row sidebar workbench-left-resize workbench-page-slot)
  @chrome "#app-layout > #workbench-page-host + #workbench-shell > #workbench-chrome"

  setup do
    EvoDash.Test.ConfigDir.isolate!("evogit_layout_height_contract_config")
    EvoGit.Config.VersionState.complete_onboarding()
    :ok
  end

  describe "in-shell height contract" do
    test "the shared shell owns the viewport height exactly once", %{conn: conn} do
      # The HTTP response includes the full frame and both roots; live/2
      # renders only the connected routed root.
      doc = agents_document(conn)

      assert Enum.filter(Floki.attribute(doc, "[id]", "id"), &(&1 in @shell_ids)) == @shell_ids
      assert_classes(doc, "body", ~w(h-dvh overflow-hidden))
      assert_classes(doc, "#app-layout", ~w(flex h-dvh overflow-hidden flex-col))
      assert_classes(doc, "#app-layout > #workbench-page-host", ~w(contents))

      assert_classes(
        doc,
        "#app-layout > #workbench-shell",
        ~w(flex flex-1 flex-col min-h-0 min-w-0)
      )

      assert_classes(doc, @chrome, ~w(flex flex-1 flex-col min-h-0 min-w-0))
      assert_classes(doc, "#{@chrome} > #shell-row", ~w(flex flex-1 min-h-0 min-w-0))

      # The fixed mobile drawer keeps the full viewport height; on desktop
      # it fills the shell row below the title bar instead.
      assert_classes(doc, "#shell-row > aside#sidebar", ~w(h-dvh lg:h-full))

      # Keep the sibling selectors used by the sidebar and resize CSS.
      main = "#shell-row > #sidebar + #workbench-left-resize + .workbench-main"
      assert [_header] = Floki.find(doc, "#{main} header.workbench-top")
      assert [{_, _, []}] = Floki.find(doc, "#{main} #workbench-page-slot")
      assert [_content] = Floki.find(doc, "#app-layout > #workbench-page-host main#main-content")
    end

    test "a browser shell renders no desktop title bar and reserves no strip space", %{
      conn: conn
    } do
      # The browser default is used without flipping desktop mode globally.
      doc = agents_document(conn)

      assert [] == Floki.find(doc, ~s([id="desktop-titlebar"], [id^="desktop-titlebar-"]))
      assert [] == Floki.find(doc, "[data-tauri-drag-region]")
      assert [] == Floki.attribute(doc, "#app-layout", "data-desktop")

      # The missing strip is an omitted slot, not a missing shell.
      assert [_shell_row] = Floki.find(doc, "#{@chrome} > #shell-row:first-child")
    end

    test "the agents page root fills main via shell-fill and carries no viewport math", %{
      conn: conn
    } do
      {:ok, _view, html} = live(conn, ~p"/agents")

      assert_classes(Floki.parse_fragment!(html), ".agents-page-layout", ~w(shell-fill))
      refute html =~ "100vh", "the agents page must not compute height from 100vh"
      refute html =~ "100dvh", "the agents page must not compute height from 100dvh"
    end

    test "the LiveDashboard iframe fills main via shell-fill, not calc(100vh - …)", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/dashboard")

      iframe = Regex.run(~r/<iframe\b[^>]*>/, html) |> List.first()

      assert iframe,
             "the LiveDashboard route must render an <iframe> inside the shell"

      assert iframe =~ ~r/class="[^"]*\bshell-fill\b/,
             "the LiveDashboard iframe must carry shell-fill instead of its own height math"

      refute iframe =~ "min-height: calc(100vh",
             "the LiveDashboard iframe must not size itself from the viewport"
    end
  end

  defp agents_document(conn) do
    conn |> get(~p"/agents") |> html_response(200) |> Floki.parse_document!()
  end

  defp assert_classes(doc, selector, expected) do
    assert [element] = Floki.find(doc, selector)
    assert [classes] = Floki.attribute(element, "class")
    assert expected -- String.split(classes) == [], "#{selector} must carry #{inspect(expected)}"
  end
end
