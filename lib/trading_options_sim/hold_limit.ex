defmodule TradingOptionsSim.HoldLimit do
  @moduledoc """
  The time stop: `params["max_hold_sessions"]` closes a position once it
  has been held for that many trading sessions, with exit reason
  `"max_hold"`. Used by `ContractMonitor` and `ComboMonitor`.

  Name, count, exit reason and order match trading_pairs and
  trading_live. The count is `TradingCore.MarketHours.sessions_held/2`: US
  trading days after the entry day whose 09:30 ET open has passed, so an
  entry on Friday at 10:00 is at 0 until Monday's open, then 1. It is
  checked after the stop and target and before the rule exit, only while
  the session is open, and `min_hold_seconds` does not delay it.

  A version that doesn't hold overnight is flattened at the close, before
  it can reach 1, so there the param never fires.

  The limit is read from the version at check time, not kept in monitor
  state, so a code reload doesn't meet running monitors that lack the key.
  """

  alias TradingCore.MarketHours

  @doc "The version's limit, or nil when unset (or not a positive integer)."
  @spec max_sessions(map() | nil) :: pos_integer() | nil
  def max_sessions(%{params: %{"max_hold_sessions" => n}}) when is_integer(n) and n > 0, do: n
  def max_sessions(_version), do: nil

  @doc "Whether an open position has been held for its version's limit."
  @spec reached?(map(), DateTime.t()) :: boolean()
  def reached?(
        %{position_open?: true, strategy_version: version, entered_at: %DateTime{} = entered_at},
        now
      ) do
    case max_sessions(version) do
      nil -> false
      max -> MarketHours.sessions_held(entered_at, now) >= max
    end
  end

  def reached?(_state, _now), do: false
end
