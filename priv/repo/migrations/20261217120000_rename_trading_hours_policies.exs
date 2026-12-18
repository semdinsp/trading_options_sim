defmodule TradingOptionsSim.Repo.Migrations.RenameTradingHoursPolicies do
  use Ecto.Migration

  # trading_hours_policy moves to IBKR's three trading sessions, the values
  # trading_live now stores (see TradingOptionsSim.TradingSessions).
  # "extended_only" blocked every order, so it maps to the narrowest
  # session, never a wider one.
  @mapping [
    {"regular_hours_only", "regular_hours"},
    {"regular_and_extended", "extended_23_5"},
    {"extended_only", "regular_hours"},
    {"unrestricted", "trading_24_7"}
  ]

  def up do
    for {old, new} <- @mapping do
      execute(
        "UPDATE strategy_versions SET trading_hours_policy = '#{new}' WHERE trading_hours_policy = '#{old}'"
      )
    end

    execute(
      "ALTER TABLE strategy_versions ALTER COLUMN trading_hours_policy SET DEFAULT 'regular_hours'"
    )
  end

  def down do
    # extended_only can't be told apart from regular_hours_only after the
    # rename; both come back as regular_hours_only.
    for {old, new} <- [
          {"regular_hours", "regular_hours_only"},
          {"extended_23_5", "regular_and_extended"},
          {"trading_24_7", "unrestricted"}
        ] do
      execute(
        "UPDATE strategy_versions SET trading_hours_policy = '#{old}' WHERE trading_hours_policy = '#{new}'"
      )
    end

    execute(
      "ALTER TABLE strategy_versions ALTER COLUMN trading_hours_policy SET DEFAULT 'regular_hours_only'"
    )
  end
end
