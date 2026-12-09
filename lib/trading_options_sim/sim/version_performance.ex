defmodule TradingOptionsSim.Sim.VersionPerformance do
  @moduledoc """
  One version's realized results, broken down two ways for its detail
  page: by New York session (performance over time, with running
  totals) and by underlying symbol (where the edge comes from).

  Counts the same runs the leaderboard scores: closed, entered, not
  churn and not excluded. R is `realized_pnl_net / risk_at_entry`, net
  of costs; a run without a positive `risk_at_entry` counts towards
  trades and P&L but not towards R. Sessions are keyed by the entry's
  New York date, as track_experiment's `session_date_from: :entry` does,
  so a late trade isn't moved to the next UTC day.
  """

  import Ecto.Query

  alias TradingOptionsSim.Repo
  alias TradingOptionsSim.Sim.SimRun

  @type session_row :: %{
          date: Date.t(),
          trades: non_neg_integer(),
          wins: non_neg_integer(),
          net_pnl: float(),
          r: float(),
          cum_pnl: float(),
          cum_r: float()
        }

  @type symbol_row :: %{
          symbol: String.t(),
          trades: non_neg_integer(),
          wins: non_neg_integer(),
          win_rate: float(),
          net_pnl: float(),
          mean_r: float() | nil,
          sum_r: float(),
          sessions: non_neg_integer()
        }

  @doc "Per-session rows, oldest first, with cumulative net P&L and R."
  @spec by_session(Ecto.UUID.t()) :: [session_row()]
  def by_session(version_id) do
    version_id
    |> scored_runs()
    |> group_by(
      [r],
      fragment("((? at time zone 'UTC') at time zone 'America/New_York')::date", r.entry_at)
    )
    |> order_by(
      [r],
      fragment("((? at time zone 'UTC') at time zone 'America/New_York')::date", r.entry_at)
    )
    |> select([r], %{
      date:
        fragment("((? at time zone 'UTC') at time zone 'America/New_York')::date", r.entry_at),
      trades: count(r.id),
      wins: filter(count(r.id), r.realized_pnl_net > 0),
      net_pnl: sum(r.realized_pnl_net),
      r:
        sum(
          fragment(
            "CASE WHEN ? > 0 THEN ? / ? END",
            r.risk_at_entry,
            r.realized_pnl_net,
            r.risk_at_entry
          )
        )
    })
    |> Repo.all()
    |> Enum.map_reduce({0.0, 0.0}, fn row, {cp, cr} ->
      pnl = to_f(row.net_pnl)
      r = to_f(row.r)
      row = %{row | net_pnl: pnl, r: r} |> Map.merge(%{cum_pnl: cp + pnl, cum_r: cr + r})
      {row, {cp + pnl, cr + r}}
    end)
    |> elem(0)
  end

  @doc "Per-symbol rows, best net P&L first. `mean_r` is E[R] per trade."
  @spec by_symbol(Ecto.UUID.t()) :: [symbol_row()]
  def by_symbol(version_id) do
    version_id
    |> scored_runs()
    |> group_by([r], r.symbol)
    |> select([r], %{
      symbol: r.symbol,
      trades: count(r.id),
      wins: filter(count(r.id), r.realized_pnl_net > 0),
      net_pnl: sum(r.realized_pnl_net),
      mean_r:
        avg(
          fragment(
            "CASE WHEN ? > 0 THEN ? / ? END",
            r.risk_at_entry,
            r.realized_pnl_net,
            r.risk_at_entry
          )
        ),
      sum_r:
        sum(
          fragment(
            "CASE WHEN ? > 0 THEN ? / ? END",
            r.risk_at_entry,
            r.realized_pnl_net,
            r.risk_at_entry
          )
        ),
      sessions:
        count(
          fragment(
            "DISTINCT ((? at time zone 'UTC') at time zone 'America/New_York')::date",
            r.entry_at
          )
        )
    })
    |> Repo.all()
    |> Enum.map(fn row ->
      %{
        row
        | net_pnl: to_f(row.net_pnl),
          sum_r: to_f(row.sum_r),
          mean_r: row.mean_r && to_f(row.mean_r)
      }
      |> Map.put(:win_rate, if(row.trades > 0, do: row.wins / row.trades, else: 0.0))
    end)
    |> Enum.sort_by(& &1.net_pnl, :desc)
  end

  defp scored_runs(version_id) do
    from r in SimRun,
      where:
        r.strategy_version_id == ^version_id and r.status == "closed" and
          not is_nil(r.entry_at) and not r.is_churn and is_nil(r.excluded_reason)
  end

  defp to_f(nil), do: 0.0
  defp to_f(%Decimal{} = d), do: Decimal.to_float(d)
  defp to_f(n) when is_number(n), do: n * 1.0
end
