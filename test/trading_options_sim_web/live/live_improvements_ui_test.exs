defmodule TradingOptionsSimWeb.LiveImprovementsUiTest do
  use TradingOptionsSimWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias TradingOptionsSim.{LiveImprovements, Repo, Sim}
  alias TradingOptionsSim.Sim.SimRun

  @live_name "LI Donchian Put"
  @created ~U[2026-11-02 00:00:00Z]

  setup do
    :persistent_term.erase({LiveImprovements, :summary})
    on_exit(fn -> :persistent_term.erase({LiveImprovements, :summary}) end)
    :ok
  end

  defp version(name, attrs) do
    {:ok, s} = Sim.create_strategy(%{name: name})

    {:ok, v} =
      Sim.create_strategy_version(s, %{
        version: 1,
        position_sizing: %{"method" => "fixed_qty", "qty" => 1},
        option_leg_config: %{"right" => Map.get(attrs, :right, "P"), "dte_target" => 45}
      })

    v
    |> Ecto.Changeset.change(
      Map.merge(
        %{activated_at: ~U[2026-11-01 00:00:00Z], inserted_at: @created},
        Map.drop(attrs, [:right])
      )
    )
    |> Repo.update!()
  end

  defp run(v, day, r) do
    at = DateTime.new!(day, ~T[15:00:00.000000], "Etc/UTC")

    Repo.insert!(%SimRun{
      strategy_version_id: v.id,
      symbol: "SPY",
      expiry: "20270115",
      strike: Decimal.new("700"),
      right: "P",
      status: "closed",
      entry_at: at,
      exit_at: DateTime.add(at, 600, :second),
      risk_at_entry: Decimal.new("100"),
      realized_pnl_net: Decimal.from_float(r * 100)
    })
  end

  defp days(n), do: for(i <- 0..(n - 1), do: Date.add(~D[2026-11-03], i))

  defp setup_family do
    live =
      version(@live_name, %{live_strategy_active: true, live_strategy_id: Ecto.UUID.generate()})

    better = version(@live_name <> " [Exit: 10m Channel]", %{parent_version_id: live.id})
    worse = version(@live_name <> " [Gate: Flow Agrees]", %{parent_version_id: live.id})
    # A grandchild still counts.
    deeper =
      version(@live_name <> " [Exit: 10m Channel] [Cooldown 30m]", %{parent_version_id: better.id})

    # Left out: the opposite right, and an inactive fork.
    flip = version("LI Donchian Call [Flip]", %{parent_version_id: live.id, right: "C"})

    off =
      version(@live_name <> " [Off]", %{
        parent_version_id: live.id,
        deactivated_at: ~U[2026-11-02 00:00:00Z]
      })

    for {d, i} <- Enum.with_index(days(12)) do
      x = :math.sin(i + 1) * 0.01
      run(live, d, 0.02 + x)
      run(better, d, 0.06 + x)
      run(worse, d, -0.01 + x)
      if i < 3, do: run(deeper, d, 0.03)
      run(flip, d, 0.5)
      run(off, d, 0.5)
    end

    %{live: live, better: better, worse: worse, deeper: deeper, flip: flip, off: off}
  end

  test "Active shows the Live improvements panel with the adopt row", %{conn: conn} do
    f = setup_family()
    {:ok, view, _html} = live(conn, ~p"/active_strategies")
    html = render_async(view)

    assert html =~ "Live improvements"
    assert has_element?(view, "#live-improvements a[href='/strategy_versions/#{f.live.id}']")
    assert has_element?(view, "#live-improvements tr.bg-success\\/10", "[Exit: 10m Channel]")
    assert html =~ "1 adopt"
    # The opposite-right fork isn't an improvement candidate.
    refute has_element?(view, "#live-improvements", "[Flip]")
  end

  test "the navbar shows Live ↑N once a summary with an adopt fork is cached", %{conn: conn} do
    setup_family()
    {:ok, _view, html} = live(conn, ~p"/runs")
    refute html =~ "Live ↑"

    LiveImprovements.refresh()
    {:ok, view, _html} = live(conn, ~p"/runs")
    assert has_element?(view, "a[href='/active_strategies#live-improvements']", "Live ↑1")
  end

  test "a live version's page shows its improvements; other versions don't", %{conn: conn} do
    f = setup_family()
    {:ok, view, _html} = live(conn, ~p"/strategy_versions/#{f.live.id}")
    assert render_async(view) =~ "[Exit: 10m Channel]"

    {:ok, view, _html} = live(conn, ~p"/strategy_versions/#{f.better.id}")
    refute render_async(view) =~ "Live improvements"
  end
end
