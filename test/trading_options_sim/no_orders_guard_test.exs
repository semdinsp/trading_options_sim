defmodule TradingOptionsSim.NoOrdersGuardTest do
  @moduledoc """
  trading_options_sim is paper-only: no strategy here may send an order to
  trading_hub. Only trading_live, which has the risk controls, trades.
  These tests fail if any route to the hub other than
  `TradingOptionsSim.Hub.Guard`'s allowlist appears in `lib/`.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias TradingOptionsSim.Hub.Guard

  @lib_files Path.wildcard(Path.expand("../../lib/**/*.ex", __DIR__))

  defp sources,
    do:
      Map.new(@lib_files, &{Path.relative_to(&1, Path.expand("../..", __DIR__)), File.read!(&1)})

  defp files_matching(regex),
    do: for({path, src} <- sources(), Regex.match?(regex, src), do: path) |> Enum.sort()

  test "the guard refuses an order call without sending it" do
    log =
      capture_log(fn ->
        # A client that doesn't exist: an allowed call would exit; a refused
        # one never gets that far.
        assert {:error, {:forbidden_hub_call, {TradingHub.Orders.Manager, :place_order}}} =
                 Guard.call_hub(
                   :no_such_client,
                   TradingHub.Orders.Manager,
                   :place_order,
                   [%{}],
                   100
                 )
      end)

    assert log =~ "paper-only"
    refute Guard.allowed?(TradingHub.Orders.Manager, :place_order)
  end

  test "the allowlist is market data and contract lookups only" do
    for {mod, fun} <- Guard.allowed() do
      assert {mod, fun} in [
               {TradingHub.MarketData.Manager, :subscribe_symbol},
               {TradingHub.MarketData.Manager, :unsubscribe_symbol},
               {TradingHub.MarketData.Manager, :get_subscriptions},
               {TradingHub.MarketData.Manager, :get_last_price},
               {TradingHub.Polygon.WebSocketClient, :subscribe_symbol},
               {TradingHub.Polygon.WebSocketClient, :unsubscribe_symbol},
               {TradingHub.Polygon.WebSocketClient, :get_subscriptions},
               {TradingHub.IBKR.ContractResolver, :resolve},
               {:erlang, :function_exported}
             ]
    end
  end

  test "every call to trading_hub goes through the guard" do
    assert files_matching(~r/IbPortfolio\.HubClient\.\w+\(/) == [
             "lib/trading_options_sim/hub/guard.ex"
           ]

    # The scan sees the real call sites (it isn't vacuously passing).
    assert length(files_matching(~r/Hub\.Guard\.call_hub\(/)) >= 6
  end

  test "nothing in lib names an order API" do
    assert files_matching(
             ~r/TradingHub\.Orders|IbPortfolio\.OrderParams|TwsApi\.|\b(place|submit|cancel|modify)_order\b/
           ) == []
  end

  test "remote calls only go to trading_signal, never the hub" do
    allowed = [
      "lib/trading_options_sim/daily_atr.ex",
      "lib/trading_options_sim/signal_connection.ex"
    ]

    files = files_matching(~r/:erpc\.|:rpc\.|Node\.spawn/)
    assert files -- allowed == []

    for path <- files, do: refute(sources()[path] =~ "hub_node", path)
  end

  test "nothing broadcasts on trading_hub's bus" do
    found =
      for {path, src} <- sources(),
          [_, arg] <-
            Regex.scan(
              ~r/PubSub\.(?:broadcast|broadcast_from|local_broadcast|direct_broadcast)!?\(\s*([^,\s]+)/,
              src
            ) do
        assert arg == "TradingOptionsSim.PubSub", "#{path} broadcasts on #{arg}"
        arg
      end

    assert files_matching(~r/Message\.broadcast/) == []

    # The scan really sees the app's broadcasts (it isn't vacuously empty).
    assert length(found) >= 4
  end

  test "the only trading_hub modules named are market data, contract lookup and its message format" do
    # Named in comments only, as the source of data this app reads.
    allowed =
      ~w(Message PubSub MarketData.Manager Polygon.WebSocketClient IBKR.ContractResolver) ++
        ~w(MarketData.PolygonStreamer IBKR.Subscriptions IBKR.MessageHandler)

    for {path, src} <- sources(),
        [_, mod] <- Regex.scan(~r/TradingHub((?:\.[A-Z]\w*)+)/, src) do
      mod = String.trim_leading(mod, ".")
      assert mod in allowed, "#{path} names TradingHub.#{mod}"
    end
  end
end
