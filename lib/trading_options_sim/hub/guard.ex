defmodule TradingOptionsSim.Hub.Guard do
  @moduledoc """
  trading_options_sim is paper-only: it never places, modifies or cancels
  an order. Real orders go through trading_live, which has the risk
  controls (position and loss limits, kill switch), after a version is
  promoted and exported to it (`TradingOptionsSim.Sim.PromotionExport`).

  Every call this app makes to trading_hub goes through `call_hub/5`,
  which allows only the market-data and contract-lookup calls below and
  refuses anything else (`{:error, {:forbidden_hub_call, {module,
  function}}}`) without sending it. Adding a call means adding it here, and
  it must not be one that trades. `TradingOptionsSim.NoOrdersGuardTest`
  checks the code for any other route to the hub (direct `call_hub`,
  `:erpc`/`:rpc`, a broadcast on the hub's bus, an order module).
  """

  require Logger

  @allowed MapSet.new([
             # Live prices from IBKR's market-data manager: underlyings and
             # option lines, plus the line list HubLineSweep releases from.
             {TradingHub.MarketData.Manager, :subscribe_symbol},
             {TradingHub.MarketData.Manager, :unsubscribe_symbol},
             {TradingHub.MarketData.Manager, :get_subscriptions},
             {TradingHub.MarketData.Manager, :get_last_price},
             # Live prices from Polygon's socket.
             {TradingHub.Polygon.WebSocketClient, :subscribe_symbol},
             {TradingHub.Polygon.WebSocketClient, :unsubscribe_symbol},
             {TradingHub.Polygon.WebSocketClient, :get_subscriptions},
             # Read-only: an option contract's details (con_id, listing).
             {TradingHub.IBKR.ContractResolver, :resolve},
             # Read-only: whether the hub's ContractResolver has resolve/5.
             {:erlang, :function_exported}
           ])

  @doc "The `{module, function}` calls this app may make to trading_hub."
  def allowed, do: @allowed

  def allowed?(module, function), do: MapSet.member?(@allowed, {module, function})

  @doc """
  `IbPortfolio.HubClient.call_hub/5`, for an allowed call only. Anything
  else is refused and logged, and never reaches the hub.
  """
  def call_hub(client, module, function, args, timeout) do
    if allowed?(module, function) do
      IbPortfolio.HubClient.call_hub(client, module, function, args, timeout)
    else
      Logger.error(
        "Hub.Guard: refused #{inspect(module)}.#{function}/#{length(args)}: " <>
          "trading_options_sim is paper-only; orders go through trading_live"
      )

      {:error, {:forbidden_hub_call, {module, function}}}
    end
  end
end
