defmodule TradingOptionsSimWeb.LiveImprovementsComponents do
  @moduledoc """
  The "Live improvements" panel: for each version trading_live runs now,
  its same-trade forks compared with it session by session
  (`TradingOptionsSim.LiveImprovements`). Shown at the top of Active and
  on a live version's detail page.
  """

  use Phoenix.Component

  import TradingOptionsSimWeb.CoreComponents, only: [icon: 1]

  @labels %{adopt: "Adopt", extend: "Keep testing", drop: "Drop", insufficient: "Too early"}

  attr :entries, :list, required: true, doc: "LiveImprovements summary entries"
  attr :show_title, :boolean, default: true

  attr :limit, :integer,
    default: 8,
    doc: "rows per live version (adopt rows always show)"

  def panel(assigns) do
    ~H"""
    <section id="live-improvements" class="border border-success/40 bg-base-100 mb-6">
      <header
        :if={@show_title}
        class="flex items-center gap-2 border-b border-success/40 bg-success/10 px-3 py-2"
      >
        <.icon name="hero-arrow-trending-up" class="h-4 w-4 text-success" />
        <h2 class="text-xs font-semibold uppercase tracking-wider">Live improvements</h2>
        <span class="text-xs text-base-content/50">
          Forks of the versions trading_live runs now, compared with them on the same sessions
          (net R per session, p90 lower bound, ≥ 10 sessions).
        </span>
      </header>

      <p :if={@entries == []} class="px-3 py-2 text-xs text-base-content/50">
        No version is live in trading_live right now.
      </p>

      <div :for={entry <- @entries} class="border-b border-base-300 last:border-b-0">
        <div class="flex flex-wrap items-center gap-2 px-3 py-2">
          <span class="badge badge-success badge-sm rounded-none font-data">LIVE</span>
          <.link
            navigate={"/strategy_versions/#{entry.version.id}"}
            class="text-sm font-bold uppercase tracking-wide hover:text-primary"
          >
            {entry.version.name}
          </.link>
          <span class="ml-auto font-data text-xs text-base-content/60">
            <span class={Map.get(entry.counts, :adopt, 0) > 0 && "text-success font-bold"}>
              {Map.get(entry.counts, :adopt, 0)} adopt
            </span>
            · {Map.get(entry.counts, :extend, 0)} keep testing
            · {Map.get(entry.counts, :drop, 0)} drop
            · {Map.get(entry.counts, :insufficient, 0)} too early
          </span>
        </div>

        <table :if={visible(entry.forks, @limit) != []} class="w-full text-xs">
          <thead class="text-[11px] uppercase tracking-wider text-base-content/50">
            <tr>
              <th class="px-3 py-1 text-left font-normal">Change</th>
              <th class="px-3 py-1 text-right font-normal">Sessions</th>
              <th class="px-3 py-1 text-right font-normal">Δ R / session</th>
              <th class="px-3 py-1 text-right font-normal">Lower bound</th>
              <th class="px-3 py-1 text-left font-normal">Verdict</th>
            </tr>
          </thead>
          <tbody>
            <tr
              :for={fork <- visible(entry.forks, @limit)}
              class={["border-t border-base-300", fork.decision == :adopt && "bg-success/10"]}
            >
              <td class="px-3 py-1">
                <.link navigate={"/strategy_versions/#{fork.id}"} class="hover:text-primary">
                  {fork.change}
                </.link>
              </td>
              <td class="px-3 py-1 text-right font-data">{fork.sessions}</td>
              <td class={["px-3 py-1 text-right font-data", sign_class(fork.mean)]}>
                {fmt(fork.mean)}
              </td>
              <td class={["px-3 py-1 text-right font-data", sign_class(fork.lcb)]}>
                {fmt(fork.lcb)}
              </td>
              <td class="px-3 py-1">
                <span class={["badge badge-sm rounded-none", badge_class(fork.decision)]}>
                  {label(fork.decision)}
                </span>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>
    """
  end

  @doc "Navbar marker: a link to the panel when any live fork is marked adopt."
  attr :count, :integer, required: true

  def navbar_marker(assigns) do
    ~H"""
    <a
      :if={@count > 0}
      href="/active_strategies#live-improvements"
      title={"#{@count} fork(s) beat a live version"}
      class="rounded-none border border-success/60 bg-success/10 text-success hover:bg-success/20"
    >
      <.icon name="hero-arrow-trending-up" class="h-4 w-4 mr-1" /> Live ↑{@count}
    </a>
    """
  end

  # Adopt rows always; then the rest with a verdict, up to `limit`.
  defp visible(forks, limit) do
    {adopt, rest} = Enum.split_with(forks, &(&1.decision == :adopt))

    adopt ++
      Enum.take(Enum.reject(rest, &(&1.decision == :insufficient)), max(limit - length(adopt), 0))
  end

  defp label(decision), do: Map.get(@labels, decision, to_string(decision))

  defp badge_class(:adopt), do: "badge-success"
  defp badge_class(:extend), do: "badge-info badge-outline"
  defp badge_class(:drop), do: "badge-error badge-outline"
  defp badge_class(_), do: "badge-ghost"

  defp sign_class(x) when is_number(x) and x > 0, do: "text-success"
  defp sign_class(x) when is_number(x) and x < 0, do: "text-error"
  defp sign_class(_), do: nil

  defp fmt(nil), do: "—"
  defp fmt(x) when is_number(x), do: :erlang.float_to_binary(x * 1.0, decimals: 3)
end
