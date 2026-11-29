defmodule TradingOptionsSim.Repo.Migrations.AddTrackExperiment do
  use Ecto.Migration

  def up, do: TrackExperiment.Migrations.up(version: 1)
  def down, do: TrackExperiment.Migrations.down(version: 1)
end
