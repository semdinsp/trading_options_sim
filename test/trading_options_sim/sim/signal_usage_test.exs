defmodule TradingOptionsSim.Sim.SignalUsageTest do
  use TradingOptionsSim.DataCase, async: true

  alias TradingOptionsSim.Repo
  alias TradingOptionsSim.Sim
  alias TradingOptionsSim.Sim.{SignalUsage, SimRun}

  @def_uuid "definition:1e47b99c-1e26-4af3-8c2c-e13050cdc1db"

  defp rules do
    %{
      "entry" => %{
        "all" => [
          %{"signal" => "sector_xli_trend", "op" => "gt", "value" => 0},
          %{"signal" => @def_uuid, "op" => "gt", "value_signal" => "sector_xli_trend"}
        ]
      },
      "exit" => %{
        "any" => [
          %{"signal" => @def_uuid, "op" => "lt", "value" => 0},
          %{"signal" => "regime_vol_ordinal", "op" => "gte", "value" => 2}
        ]
      }
    }
  end

  defp version_fixture(name, attrs \\ %{}) do
    {:ok, strategy} = Sim.create_strategy(%{name: name})

    {:ok, version} =
      Sim.create_strategy_version(
        strategy,
        Map.merge(
          %{
            version: 1,
            rules: rules(),
            position_sizing: %{"method" => "fixed_qty", "qty" => 1}
          },
          attrs
        )
      )

    {strategy, version}
  end

  defp run(version, attrs) do
    Repo.insert!(
      struct(
        %SimRun{
          strategy_version_id: version.id,
          symbol: "SPY",
          expiry: "20271231",
          strike: Decimal.new("500"),
          right: "C",
          multiplier: 100,
          direction: "long",
          status: "closed",
          entry_at: DateTime.utc_now()
        },
        attrs
      )
    )
  end

  defp pnl(net, gross),
    do: %{realized_pnl_net: Decimal.new(net), realized_pnl: Decimal.new(gross)}

  defp entry(report, version_id),
    do: Enum.find(report["strategies"], &(&1["version_id"] == version_id))

  test "reports the contract's shape with paper USD trades" do
    {strategy, version} = version_fixture("Usage A")
    run(version, pnl("120.50", "125.00"))
    run(version, pnl("-40.25", "-36.00"))
    run(version, pnl("10", "12"))

    report = SignalUsage.report()

    assert report["app"] == "trading_options_sim"
    assert report["schema_version"] == 1
    assert {:ok, _, 0} = DateTime.from_iso8601(report["generated_at"])
    ids = Enum.map(report["strategies"], & &1["version_id"])
    assert ids == Enum.sort(ids)

    e = entry(report, version.id)
    assert e["strategy_id"] == strategy.id
    assert e["strategy_name"] == "Usage A"
    assert e["version"] == "1"
    assert e["lifecycle_stage"] == "discovery"
    assert e["active"] == false
    assert e["source_app"] == nil and e["source_version_id"] == nil

    assert Enum.sort(e["signal_refs"]) ==
             Enum.sort([@def_uuid, "regime_vol_ordinal", "sector_xli_trend"])

    assert e["trades"] == %{
             "paper" => %{
               "USD" => %{
                 "closed" => 3,
                 "wins" => 2,
                 "pnl_net" => "90.25",
                 "pnl_gross" => "101.00",
                 "closed_without_pnl" => 0
               }
             }
           }

    assert {:ok, _} = Jason.encode(report)
  end

  test "an active version is reported active" do
    {_s, version} = version_fixture("Usage Active")
    {:ok, _} = Sim.mark_activated(version)

    assert entry(SignalUsage.report(), version.id)["active"] == true
  end

  test "churn, excluded, open and never-entered runs are left out" do
    {_s, version} = version_fixture("Usage B")
    run(version, pnl("50", "55"))
    run(version, Map.put(pnl("900", "905"), :is_churn, true))
    run(version, Map.put(pnl("800", "805"), :excluded_reason, "bad_fill"))
    run(version, Map.put(pnl("700", "705"), :status, "open"))
    run(version, %{entry_at: nil})

    bucket = entry(SignalUsage.report(), version.id)["trades"]["paper"]["USD"]
    assert bucket["closed"] == 1
    assert bucket["pnl_net"] == "50"
    assert bucket["closed_without_pnl"] == 0
  end

  test "runs with no net P&L count only in closed_without_pnl" do
    {_s, version} = version_fixture("Usage C")
    run(version, pnl("20", "22"))
    run(version, %{realized_pnl_net: nil, realized_pnl: Decimal.new("99")})
    run(version, %{})

    bucket = entry(SignalUsage.report(), version.id)["trades"]["paper"]["USD"]

    assert bucket == %{
             "closed" => 1,
             "wins" => 1,
             "pnl_net" => "20",
             "pnl_gross" => "22",
             "closed_without_pnl" => 2
           }
  end

  test "a version with no closed trades has empty trades" do
    {_s, version} = version_fixture("Usage D")
    assert entry(SignalUsage.report(), version.id)["trades"] == %{}
  end

  test "a retired version is included and a deleted one is not" do
    {_s, retired} = version_fixture("Usage Retired")
    retired = retired |> Ecto.Changeset.change(lifecycle_stage: "retired") |> Repo.update!()
    run(retired, pnl("-5", "-3"))
    {_s, deleted} = version_fixture("Usage Deleted")
    run(deleted, pnl("5", "6"))

    deleted
    |> Ecto.Changeset.change(deleted_at: DateTime.utc_now() |> DateTime.truncate(:second))
    |> Repo.update!()

    report = SignalUsage.report()
    r = entry(report, retired.id)
    assert r["lifecycle_stage"] == "retired"
    assert r["active"] == false
    assert r["trades"]["paper"]["USD"]["closed"] == 1
    assert entry(report, deleted.id) == nil
  end
end
