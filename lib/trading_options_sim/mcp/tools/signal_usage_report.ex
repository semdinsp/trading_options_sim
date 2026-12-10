defmodule TradingOptionsSim.MCP.Tools.SignalUsageReport do
  @moduledoc """
  trading_signal's `signal_usage_report` (schema_version 1): per
  non-deleted strategy version, the signals its rules reference and its
  closed simulated trades' P&L. Built by `TradingOptionsSim.Sim.SignalUsage`;
  the contract is trading_signal's `SIGNAL_USAGE.md`. Read-only, no scope
  required (any valid token), no arguments.
  """

  use Anubis.Server.Component, type: :tool

  alias Anubis.Server.Response
  alias TradingOptionsSim.MCP.CallGuard
  alias TradingOptionsSim.Sim.SignalUsage

  @impl true
  def description do
    """
    Signal usage report for trading_signal (schema_version 1): one entry per non-deleted strategy version (retired included) with its signal_refs (signal and value_signal leaves of the entry and exit rules) and its closed trades under trades.paper.USD: closed, wins, pnl_net and pnl_gross (decimal strings), closed_without_pnl. Trades are closed, entered sim runs, excluding churn and excluded runs. No arguments.
    """
  end

  schema do
  end

  @impl true
  def execute(_params, frame) do
    case CallGuard.run(&SignalUsage.report/0) do
      {:error, :timeout} ->
        {:error, Anubis.MCP.Error.execution("timed out building the signal usage report"), frame}

      report ->
        {:reply, Response.json(Response.tool(), report), frame}
    end
  end
end
