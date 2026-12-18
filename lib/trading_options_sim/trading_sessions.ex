defmodule TradingOptionsSim.TradingSessions do
  @moduledoc """
  The three IBKR trading sessions a strategy can trade in, matching the
  Trading Session dropdown IBKR added to its order ticket in December 2026
  (it replaced "Fill outside RTH" and the "Early"/"Early + Day" time in
  force). Times are US Eastern:

    * `"regular_hours"` — Regular Hours: Mon–Fri 9:30–16:00, the exchange
      session (`TradingCore.MarketHours.open?/2`, holidays and early closes
      included).
    * `"extended_23_5"` — Extended (23/5): Sun 21:00 to Fri 20:00, pre-market,
      regular, post-market and the weeknight overnight session.
    * `"trading_24_7"` — 24/7 Trading: Extended plus Fri 20:00 to Mon 20:00,
      so weekends too.

  Each session contains the one before it. Outside regular hours IBKR
  takes limit orders only, and holidays are closed (its weekend venue,
  Bruce Markets ATS, does not cover them). A trade made after 20:00 counts
  toward the next day's trade date, and a weekend trade toward Monday's;
  a session is closed when that trade date is a holiday.

  Extended and 24/7 apply only to US stocks. An option, or a stock on any
  other exchange, keeps its regular exchange session whatever the policy
  says.

  Every weekday there is a short pause between the overnight session and
  pre-market (03:50–04:00, `@overnight_pause`); both wider sessions are
  closed during it. Early-close days end the regular session early, which
  `regular_hours` follows; the wider sessions don't model them yet.

  Ported from trading_live's `TradingLive.TradingSessions` (branch
  claude/ibkr-trading-sessions) with the same rules, so paper results here
  agree with trading_live. This app trades only options, so
  `ContractMonitor.session_open?/1` keeps every policy on the regular
  session; the wider sessions are here for the policy values, their
  labels and any future stock signal or stock leg.

  Pure: no process, no Ecto.
  """

  alias TradingCore.MarketHours
  alias TradingCore.MarketHours.Session

  @policies ~w(regular_hours extended_23_5 trading_24_7)

  @labels %{
    "regular_hours" => "Regular Hours",
    "extended_23_5" => "Extended (23/5)",
    "trading_24_7" => "24/7 Trading"
  }

  # Names used before the IBKR sessions (and still sent by
  # trading_options_sim's export). "extended_only" blocked every order,
  # so it maps to the narrowest session, never a wider one.
  @legacy %{
    "regular_hours_only" => "regular_hours",
    "regular_and_extended" => "extended_23_5",
    "extended_only" => "regular_hours",
    "unrestricted" => "trading_24_7"
  }

  @timezone "America/New_York"
  # After this time a trade counts toward the next day's trade date.
  @trade_date_rollover ~T[20:00:00]
  # Extended opens Sunday at 21:00 and closes Friday at 20:00.
  @extended_sunday_open ~T[21:00:00]
  @overnight_pause {~T[03:50:00], ~T[04:00:00]}

  @doc "Every valid policy value, narrowest first."
  @spec policies() :: [String.t()]
  def policies, do: @policies

  @doc "The label IBKR's order ticket uses for `policy`."
  @spec label(String.t()) :: String.t()
  def label(policy), do: Map.fetch!(@labels, normalize(policy))

  @doc """
  A policy value in today's vocabulary: an old name becomes its new one, a
  current one is returned as is, anything else is `nil`.
  """
  @spec normalize(term()) :: String.t() | nil
  def normalize(policy) when policy in @policies, do: policy
  def normalize(policy) when is_map_key(@legacy, policy), do: Map.fetch!(@legacy, policy)
  def normalize(_policy), do: nil

  @doc """
  Whether `session` (the symbol's exchange session) is open for trading at
  `now` under `policy`. `opts`: `option?: true` keeps the regular session
  (options don't trade outside it).
  """
  @spec window_open?(String.t(), Session.t(), DateTime.t(), keyword()) :: boolean()
  def window_open?(policy, %Session{} = session, %DateTime{} = now, opts \\ []) do
    cond do
      MarketHours.open?(session, now) -> true
      Keyword.get(opts, :option?, false) -> false
      session.market != "US_EQUITIES" -> false
      true -> wider_session_open?(normalize(policy), session, now)
    end
  end

  @doc """
  Whether `now` falls inside regular hours for `session`. Same check as
  `regular_hours`, for callers that must tell "open in a wider session"
  apart from "open for regular trading".
  """
  @spec regular_open?(Session.t(), DateTime.t()) :: boolean()
  def regular_open?(%Session{} = session, %DateTime{} = now), do: MarketHours.open?(session, now)

  defp wider_session_open?("extended_23_5", session, now) do
    local = local(now)
    trade_date = trade_date(local)

    weekday?(trade_date) and not holiday?(session, trade_date) and not paused?(local) and
      not before_sunday_open?(local)
  end

  defp wider_session_open?("trading_24_7", session, now) do
    local = local(now)
    trade_date = local |> trade_date() |> roll_to_weekday()

    not holiday?(session, trade_date) and
      not (weekday?(DateTime.to_date(local)) and paused?(local))
  end

  defp wider_session_open?(_regular_or_unknown, _session, _now), do: false

  defp local(now) do
    {:ok, local} = DateTime.shift_zone(now, @timezone)
    local
  end

  defp trade_date(local) do
    date = DateTime.to_date(local)

    if Time.compare(DateTime.to_time(local), @trade_date_rollover) == :lt,
      do: date,
      else: Date.add(date, 1)
  end

  defp roll_to_weekday(date) do
    case Date.day_of_week(date) do
      6 -> Date.add(date, 2)
      7 -> Date.add(date, 1)
      _ -> date
    end
  end

  defp weekday?(date), do: Date.day_of_week(date) in 1..5

  defp holiday?(session, date) do
    MarketHours.holiday?(session.market, date) or date in (session.extra_holidays || [])
  end

  defp paused?(local) do
    {from, to} = @overnight_pause
    time = DateTime.to_time(local)
    Time.compare(time, from) != :lt and Time.compare(time, to) == :lt
  end

  # Sunday 20:00–21:00 already has Monday's trade date but Extended hasn't
  # opened yet.
  defp before_sunday_open?(local) do
    Date.day_of_week(DateTime.to_date(local)) == 7 and
      Time.compare(DateTime.to_time(local), @extended_sunday_open) == :lt
  end
end
