defmodule TradingOptionsSimWeb.ExperimentsUiTest do
  @moduledoc "TrackExperiment's pages and embeds, mounted in this app."
  use TradingOptionsSimWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias TradingOptionsSim.Sim

  defp version(name) do
    {:ok, s} = Sim.create_strategy(%{name: name})

    {:ok, v} =
      Sim.create_strategy_version(s, %{
        version: 1,
        position_sizing: %{"method" => "fixed_qty", "qty" => 1}
      })

    v
  end

  defp running_experiment do
    a = version("UI Arm A")
    b = version("UI Arm B")

    {:ok, exp} =
      TrackExperiment.create_experiment(%{
        slug: "stop-ab-2026-11-27",
        title: "Stop sizing A/B on 83e0",
        kind: "paired_ab",
        hypothesis: "B beats A",
        compare_from: ~D[2026-11-27],
        arms: [
          %{label: "A", role: "control", strategy_version_id: a.id},
          %{label: "B", role: "treatment", control: "A", strategy_version_id: b.id}
        ]
      })

    {:ok, exp} = TrackExperiment.start(exp, actor: "test")
    {exp, a, b}
  end

  test "the experiment pages mount inside the app layout", %{conn: conn} do
    {_exp, _a, _b} = running_experiment()

    {:ok, _view, html} = live(conn, ~p"/experiments")
    assert html =~ "stop-ab-2026-11-27"
    # The host navbar wraps the library page.
    assert html =~ ~s(href="/settings")

    {:ok, _view, html} = live(conn, ~p"/experiments/stop-ab-2026-11-27")
    assert html =~ "Stop sizing A/B on 83e0"

    {:ok, _view, html} = live(conn, ~p"/experiments/learnings")
    assert html =~ ~r/learnings/i
    assert html =~ ~s(href="/settings")
    refute html =~ "Stop sizing A/B on 83e0"
  end

  test "the Settings page shows the experiments card", %{conn: conn} do
    running_experiment()
    {:ok, view, html} = live(conn, ~p"/settings")
    assert html =~ "Experiments"
    # One "Open Experiments" link: the host button, not the card's own link.
    assert has_element?(view, ~s(a.btn.btn-primary[href="/experiments"]), "Open Experiments")
    refute html =~ "Open experiments →"
    # The card links to a status tab and the learnings page.
    # The seeded running experiment is counted.
    assert has_element?(view, ~s(a[href="/experiments?status=running"]), "1")
    assert has_element?(view, ~s(a[href="/experiments?status=draft"]), "0")
    assert has_element?(view, ~s(a[href="/experiments/learnings"]))
  end

  test "an arm's version page shows its experiment badge; other versions show none", %{
    conn: conn
  } do
    {_exp, a, _b} = running_experiment()
    {:ok, _view, html} = live(conn, ~p"/strategy_versions/#{a.id}")
    assert html =~ "stop-ab-2026-11-27"

    other = version("UI Not An Arm")
    {:ok, _view, html} = live(conn, ~p"/strategy_versions/#{other.id}")
    refute html =~ "stop-ab-2026-11-27"
  end
end
