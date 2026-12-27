defmodule TradingOptionsSim.HoldLimit do
  @moduledoc """
  The time stop: `params["max_hold_sessions"]` closes a position once it
  has been held for that many trading sessions, with exit reason
  `"max_hold"`. Used by `ContractMonitor` and `ComboMonitor`.

  Name, count, exit reason and order match trading_pairs and
  trading_live's set strategies: sessions are US trading days after the
  entry day whose 09:30 ET open has passed, so an entry on Friday at
  10:00 is at 0 until Monday's open, then 1. It is checked after the stop
  and target and before the rule exit, only while the session is open,
  and `min_hold_seconds` does not delay it.

  A version that doesn't hold overnight is flattened at the close, before
  it can reach 1, so there the param never fires.

  The limit is read from the version at check time, not kept in monitor
  state, so a code reload doesn't meet running monitors that lack the key.
  """

  @market "US_EQUITIES"
  @tz "America/New_York"
  @open ~T[09:30:00]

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
      max -> sessions_held(entered_at, now) >= max
    end
  end

  def reached?(_state, _now), do: false

  @doc "US trading days after the entry day whose 09:30 ET open `now` has passed."
  @spec sessions_held(DateTime.t(), DateTime.t()) :: non_neg_integer()
  def sessions_held(entered_at, now) do
    entry_day = entered_at |> DateTime.shift_zone!(@tz) |> DateTime.to_date()
    local_now = DateTime.shift_zone!(now, @tz)
    today = DateTime.to_date(local_now)
    past_open? = Time.compare(DateTime.to_time(local_now), @open) != :lt

    if Date.after?(today, entry_day) do
      Date.range(Date.add(entry_day, 1), today)
      |> Enum.count(&(trading_day?(&1) and (Date.before?(&1, today) or past_open?)))
    else
      0
    end
  end

  defp trading_day?(date),
    do: Date.day_of_week(date) <= 5 and not TradingCore.MarketHours.holiday?(@market, date)
end
