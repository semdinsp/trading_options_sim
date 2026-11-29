defmodule TradingOptionsSim.LiveImprovementsTest do
  use TradingOptionsSim.DataCase, async: false

  alias TradingOptionsSim.{LiveImprovements, Repo, Sim}
  alias TradingOptionsSim.Sim.SimRun

  @live_name "LI Donchian Put"
  @created ~U[2026-11-02 00:00:00Z]

  setup do
    # The cache is node-global; start each test without one.
    :persistent_term.erase({LiveImprovements, :summary})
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

  test "compares each same-trade active fork with the live version" do
    f = setup_family()

    assert [entry] = LiveImprovements.compute().live
    assert entry.version.id == f.live.id

    by_id = Map.new(entry.forks, &{&1.id, &1})
    assert Map.keys(by_id) |> Enum.sort() == Enum.sort([f.better.id, f.worse.id, f.deeper.id])

    assert %{decision: :adopt, sessions: 12, change: "[Exit: 10m Channel]"} = by_id[f.better.id]
    assert_in_delta by_id[f.better.id].mean, 0.04, 1.0e-9
    assert by_id[f.better.id].lcb > 0

    assert %{decision: :drop} = by_id[f.worse.id]
    # Three sessions of its own; the other nine count as 0 for it.
    assert %{decision: :drop, sessions: 12} = by_id[f.deeper.id]

    # Adopt first.
    assert hd(entry.forks).id == f.better.id
    assert entry.counts == %{adopt: 1, drop: 2}
  end

  test "summary caches; cached/0 and adopt_count/0 never compute" do
    setup_family()

    assert LiveImprovements.cached() == nil
    assert LiveImprovements.adopt_count() == 0

    first = LiveImprovements.summary()
    assert LiveImprovements.cached() == first
    assert LiveImprovements.adopt_count() == 1
    # Within the TTL the cached result comes back unchanged.
    assert LiveImprovements.summary().computed_at == first.computed_at
  end

  test "for_version/1 returns the live version's entry, nil for others" do
    f = setup_family()
    assert %{version: %{id: id}} = LiveImprovements.for_version(f.live.id)
    assert id == f.live.id
    assert LiveImprovements.for_version(f.better.id) == nil
  end

  test "change/2 strips the live name prefix" do
    assert LiveImprovements.change("A", "A [X]") == "[X]"
    assert LiveImprovements.change("A", "B [X]") == "B [X]"
    assert LiveImprovements.change("A", "A") == "A"
  end
end
