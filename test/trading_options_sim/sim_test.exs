defmodule TradingOptionsSim.SimTest do
  use TradingOptionsSim.DataCase, async: true

  alias TradingOptionsSim.Sim

  defp strategy_fixture(attrs \\ %{}) do
    {:ok, strategy} = Sim.create_strategy(Map.merge(%{name: "Test Strategy"}, attrs))
    strategy
  end

  defp target_pool_fixture(attrs \\ %{}) do
    {:ok, pool} = Sim.create_target_pool(Map.merge(%{name: "Mega Cap Tech"}, attrs))
    pool
  end

  defp version_fixture(strategy, attrs \\ %{}) do
    {:ok, version} =
      Sim.create_strategy_version(
        strategy,
        Map.merge(%{version: 1, position_sizing: %{"method" => "fixed_qty", "qty" => 1}}, attrs)
      )

    version
  end

  defp backdate_activated_at(version, activated_at) do
    version
    |> Ecto.Changeset.change(activated_at: activated_at)
    |> TradingOptionsSim.Repo.update!()
  end

  describe "create_strategy_version/2" do
    test "defaults lifecycle_stage to discovery" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      assert version.lifecycle_stage == "discovery"
    end

    test "requires position_sizing" do
      strategy = strategy_fixture()

      assert {:error, changeset} = Sim.create_strategy_version(strategy, %{version: 1})
      assert "can't be blank" in errors_on(changeset).position_sizing
    end
  end

  describe "promote_strategy_version/2 — discovery -> quarantine" do
    test "requires a target_pool_id" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      assert {:error, :no_target_pool} = Sim.promote_strategy_version(version, "quarantine")
    end

    test "succeeds with a target pool, sets quarantine_started_at and resets trading_days" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})

      assert {:ok, promoted} = Sim.promote_strategy_version(version, "quarantine")
      assert promoted.lifecycle_stage == "quarantine"
      assert promoted.quarantine_trading_days == 0
      refute is_nil(promoted.quarantine_started_at)
    end
  end

  describe "promote_strategy_version/2 — quarantine -> test_portfolio" do
    test "succeeds from quarantine" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")

      assert {:ok, promoted} = Sim.promote_strategy_version(version, "test_portfolio")
      assert promoted.lifecycle_stage == "test_portfolio"
      refute is_nil(promoted.test_portfolio_at)
    end

    test "quarantine -> test_portfolio leaves promoted_at (the trading_system import field) alone" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")
      assert is_nil(version.test_portfolio_at)

      {:ok, promoted} = Sim.promote_strategy_version(version, "test_portfolio")
      assert is_nil(promoted.promoted_at)
      assert Sim.get_strategy_version!(version.id).test_portfolio_at == promoted.test_portfolio_at
    end

    test "fails from discovery" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      assert {:error, :invalid_transition} =
               Sim.promote_strategy_version(version, "test_portfolio")
    end
  end

  describe "promote_strategy_version/2 — unretire" do
    test "retired -> discovery succeeds" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, retired} = Sim.downgrade_strategy_version(version, "retired")

      assert {:ok, unretired} = Sim.promote_strategy_version(retired, "discovery")
      assert unretired.lifecycle_stage == "discovery"
    end

    test "retired -> discovery clears retired_reason" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, retired} = Sim.downgrade_strategy_version(version, "retired", "lifecycle_review")
      assert retired.retired_reason == "lifecycle_review"

      {:ok, unretired} = Sim.promote_strategy_version(retired, "discovery")
      assert unretired.retired_reason == nil
      assert Sim.get_strategy_version!(version.id).retired_reason == nil
    end

    test "discovery -> discovery is an invalid transition" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      assert {:error, :invalid_transition} = Sim.promote_strategy_version(version, "discovery")
    end
  end

  describe "downgrade_strategy_version/3" do
    test "discovery -> retired succeeds with default reason" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      assert {:ok, retired} = Sim.downgrade_strategy_version(version, "retired")
      assert retired.lifecycle_stage == "retired"
      assert retired.retired_reason == "manual"
    end

    test "quarantine -> retired succeeds" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")

      assert {:ok, retired} =
               Sim.downgrade_strategy_version(version, "retired", "failed_quarantine")

      assert retired.lifecycle_stage == "retired"
      assert retired.retired_reason == "failed_quarantine"
    end

    test "test_portfolio -> quarantine succeeds (the only way back to a live-eligible stage)" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")
      {:ok, version} = Sim.promote_strategy_version(version, "test_portfolio")

      assert {:ok, downgraded} = Sim.downgrade_strategy_version(version, "quarantine")
      assert downgraded.lifecycle_stage == "quarantine"
    end

    test "retiring an active version by hand deactivates it" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, version} = Sim.mark_activated(version)

      assert version.id in Enum.map(Sim.list_active_strategy_versions(), & &1.id)

      {:ok, retired} = Sim.downgrade_strategy_version(version, "retired")

      assert retired.lifecycle_stage == "retired"
      assert %DateTime{} = retired.deactivated_at
      refute is_nil(retired.activated_at)
      assert Sim.get_strategy_version!(version.id).deactivated_at == retired.deactivated_at
    end

    test "retiring an already-deactivated version keeps its deactivated_at" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, version} = Sim.mark_activated(version)
      earlier = ~U[2026-11-01 12:00:00Z]

      {:ok, version} =
        version
        |> Ecto.Changeset.change(deactivated_at: earlier)
        |> TradingOptionsSim.Repo.update()

      {:ok, retired} = Sim.downgrade_strategy_version(version, "retired")

      assert retired.deactivated_at == earlier
    end

    test "retiring a never-activated version leaves it unactivated" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      {:ok, retired} = Sim.downgrade_strategy_version(version, "retired")

      assert is_nil(retired.activated_at)
      assert is_nil(retired.deactivated_at)
    end

    test "retired -> quarantine is an invalid transition" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, retired} = Sim.downgrade_strategy_version(version, "retired")

      assert {:error, :invalid_transition} = Sim.downgrade_strategy_version(retired, "quarantine")
    end
  end

  describe "link_live_strategy/3" do
    test "succeeds from test_portfolio, keeps lifecycle_stage unchanged" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")
      {:ok, version} = Sim.promote_strategy_version(version, "test_portfolio")

      live_strategy_id = Ecto.UUID.generate()

      assert {:ok, linked} =
               Sim.link_live_strategy(version, "trading_live", live_strategy_id)

      assert linked.lifecycle_stage == "test_portfolio"
      assert linked.live_strategy_app == "trading_live"
      assert linked.live_strategy_id == live_strategy_id
      assert linked.live_strategy_active == true
      refute is_nil(linked.live_linked_at)
    end

    test "re-linking the same live record keeps the first live_linked_at" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")
      {:ok, version} = Sim.promote_strategy_version(version, "test_portfolio")
      live_strategy_id = Ecto.UUID.generate()
      first_at = ~U[2026-10-01 14:00:00.000000Z]

      {:ok, linked} = Sim.link_live_strategy(version, "trading_live", live_strategy_id)

      {:ok, linked} =
        linked
        |> Ecto.Changeset.change(live_linked_at: first_at)
        |> TradingOptionsSim.Repo.update()

      assert {:ok, relinked} = Sim.link_live_strategy(linked, "trading_live", live_strategy_id)
      assert relinked.live_linked_at == first_at
      assert relinked.live_strategy_active == true
    end

    test "linking a different live record takes a new live_linked_at" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")
      {:ok, version} = Sim.promote_strategy_version(version, "test_portfolio")
      first_at = ~U[2026-10-01 14:00:00.000000Z]

      {:ok, linked} = Sim.link_live_strategy(version, "trading_live", Ecto.UUID.generate())

      {:ok, linked} =
        linked
        |> Ecto.Changeset.change(live_linked_at: first_at)
        |> TradingOptionsSim.Repo.update()

      new_id = Ecto.UUID.generate()
      assert {:ok, relinked} = Sim.link_live_strategy(linked, "trading_live", new_id)
      assert relinked.live_strategy_id == new_id
      assert DateTime.compare(relinked.live_linked_at, first_at) == :gt
    end

    test "fails from discovery" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      assert {:error, :invalid_transition} =
               Sim.link_live_strategy(version, "trading_live", "id")
    end

    test "the same live record linking again after an unlink undoes the retirement" do
      {version, live_strategy_id} = unlinked_version_fixture()
      assert version.lifecycle_stage == "quarantine"

      assert {:ok, relinked} = Sim.link_live_strategy(version, "trading_live", live_strategy_id)
      assert relinked.lifecycle_stage == "test_portfolio"
      assert relinked.live_strategy_active == true
      assert relinked.live_unlinked_at == nil
      assert relinked.live_linked_at == version.live_linked_at
      assert relinked.test_portfolio_at == ~U[2026-10-17 21:00:00Z]
      assert Enum.map(relinked.tags, & &1.name) == ["keep-me"]

      # A later restart links again, and a later deactivate still retires it.
      assert {:ok, relinked} = Sim.link_live_strategy(relinked, "trading_live", live_strategy_id)
      assert {:ok, unlinked} = Sim.unlink_live_strategy(relinked)
      assert unlinked.lifecycle_stage == "quarantine"
    end

    test "another live copy linking after the last one unlinked undoes the retirement" do
      {version, copy_a} = unlinked_version_fixture()
      copy_b = Ecto.UUID.generate()

      # Both copies run, A stops (the link moves to B), then B stops.
      {:ok, _} = Sim.link_live_strategy(version, "trading_live", copy_a)
      {:ok, on_b} = Sim.link_live_strategy(version, "trading_live", copy_b)
      {:ok, unlinked} = Sim.unlink_live_strategy(on_b)
      assert unlinked.live_strategy_id == copy_b
      assert unlinked.lifecycle_stage == "quarantine"

      assert {:ok, relinked} = Sim.link_live_strategy(unlinked, "trading_live", copy_a)
      assert relinked.lifecycle_stage == "test_portfolio"
      assert relinked.live_strategy_id == copy_a
      assert relinked.live_strategy_active == true
      assert relinked.live_unlinked_at == nil
      assert DateTime.compare(relinked.live_linked_at, unlinked.live_linked_at) == :gt
      assert relinked.test_portfolio_at == ~U[2026-10-17 21:00:00Z]
      assert Enum.map(relinked.tags, & &1.name) == ["keep-me"]

      # And back again: A stops, B starts.
      assert {:ok, unlinked} = Sim.unlink_live_strategy(relinked)
      assert unlinked.lifecycle_stage == "quarantine"
      assert {:ok, back_on_b} = Sim.link_live_strategy(unlinked, "trading_live", copy_b)
      assert back_on_b.lifecycle_stage == "test_portfolio"
      assert back_on_b.live_strategy_id == copy_b
    end

    test "a different app can't link a version retired from live" do
      {version, live_strategy_id} = unlinked_version_fixture()

      assert {:error, :invalid_transition} =
               Sim.link_live_strategy(version, "other_app", live_strategy_id)

      assert Sim.get_strategy_version!(version.id).lifecycle_stage == "quarantine"
    end

    test "linking after a promotion by hand clears the retirement markers too" do
      {version, live_strategy_id} = unlinked_version_fixture()
      {:ok, version} = Sim.promote_strategy_version(version, "test_portfolio")

      assert {:ok, linked} = Sim.link_live_strategy(version, "trading_live", live_strategy_id)
      assert linked.live_strategy_active == true
      assert linked.live_unlinked_at == nil
      assert Enum.map(linked.tags, & &1.name) == ["keep-me"]
    end

    test "a version moved to quarantine by hand before the unlink is restored too" do
      {version, live_strategy_id} = unlinked_version_fixture()
      {:ok, linked} = Sim.link_live_strategy(version, "trading_live", live_strategy_id)
      {:ok, demoted} = Sim.downgrade_strategy_version(linked, "quarantine")
      {:ok, unlinked} = Sim.unlink_live_strategy(demoted)

      assert {:ok, relinked} = Sim.link_live_strategy(unlinked, "trading_live", live_strategy_id)
      assert relinked.lifecycle_stage == "test_portfolio"
    end

    test "a stale struct can't bring back a version retired since it was loaded" do
      {stale, live_strategy_id} = unlinked_version_fixture()
      {:ok, _retired} = Sim.downgrade_strategy_version(stale, "retired")

      assert {:error, :invalid_transition} =
               Sim.link_live_strategy(stale, "trading_live", live_strategy_id)

      assert Sim.get_strategy_version!(stale.id).lifecycle_stage == "retired"
    end

    test "a version moved to quarantine by hand while linked stays there on a re-link" do
      {version, live_strategy_id} = unlinked_version_fixture()
      {:ok, linked} = Sim.link_live_strategy(version, "trading_live", live_strategy_id)
      {:ok, demoted} = Sim.downgrade_strategy_version(linked, "quarantine")

      assert {:error, :invalid_transition} =
               Sim.link_live_strategy(demoted, "trading_live", live_strategy_id)

      assert {:error, :invalid_transition} =
               Sim.link_live_strategy(demoted, "trading_live", Ecto.UUID.generate())

      assert Sim.get_strategy_version!(version.id).lifecycle_stage == "quarantine"
    end

    test "re-linking is refused without the retired-live tag, or once retired" do
      {version, live_strategy_id} = unlinked_version_fixture()
      {:ok, untagged} = Sim.put_strategy_version_tags(version, [])

      assert {:error, :invalid_transition} =
               Sim.link_live_strategy(untagged, "trading_live", live_strategy_id)

      {:ok, retired} = Sim.downgrade_strategy_version(version, "retired")

      assert {:error, :invalid_transition} =
               Sim.link_live_strategy(retired, "trading_live", live_strategy_id)
    end

    defp unlinked_version_fixture do
      pool = target_pool_fixture()
      version = version_fixture(strategy_fixture(), %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")
      {:ok, version} = Sim.promote_strategy_version(version, "test_portfolio")

      {:ok, version} =
        version
        |> Ecto.Changeset.change(test_portfolio_at: ~U[2026-10-17 21:00:00Z])
        |> TradingOptionsSim.Repo.update()

      {:ok, version} = Sim.add_tag_to_strategy_version_by_name(version, "keep-me")
      live_strategy_id = Ecto.UUID.generate()
      {:ok, version} = Sim.link_live_strategy(version, "trading_live", live_strategy_id)
      {:ok, version} = Sim.unlink_live_strategy(version)
      {version, live_strategy_id}
    end
  end

  describe "unlink_live_strategy/1" do
    test "succeeds when currently linked" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")
      {:ok, version} = Sim.promote_strategy_version(version, "test_portfolio")
      {:ok, version} = Sim.link_live_strategy(version, "trading_live", Ecto.UUID.generate())

      assert {:ok, unlinked} = Sim.unlink_live_strategy(version)
      assert unlinked.live_strategy_active == false
      refute is_nil(unlinked.live_unlinked_at)
      # History is preserved, not erased:
      assert unlinked.live_strategy_app == "trading_live"
      refute is_nil(unlinked.live_linked_at)
    end

    test "moves a test_portfolio version back to quarantine and tags it retired-live" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")
      {:ok, version} = Sim.promote_strategy_version(version, "test_portfolio")
      {:ok, version} = Sim.add_tag_to_strategy_version_by_name(version, "keep-me")
      {:ok, version} = Sim.link_live_strategy(version, "trading_live", Ecto.UUID.generate())

      assert {:ok, unlinked} = Sim.unlink_live_strategy(version)
      assert unlinked.lifecycle_stage == "quarantine"
      tag_names = Enum.map(unlinked.tags, & &1.name)
      assert Sim.retired_live_tag() in tag_names
      assert "keep-me" in tag_names
      # Still linked as history, which is what keeps the auto-retire jobs off it.
      refute is_nil(unlinked.live_strategy_id)
    end

    test "tags a version that is already in quarantine without changing its stage" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")
      {:ok, version} = Sim.promote_strategy_version(version, "test_portfolio")
      {:ok, version} = Sim.link_live_strategy(version, "trading_live", Ecto.UUID.generate())
      {:ok, version} = Sim.downgrade_strategy_version(version, "quarantine")

      assert {:ok, unlinked} = Sim.unlink_live_strategy(version)
      assert unlinked.lifecycle_stage == "quarantine"
      assert Sim.retired_live_tag() in Enum.map(unlinked.tags, & &1.name)
    end

    test "does not deactivate the version, so it keeps paper trading" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")
      {:ok, version} = Sim.promote_strategy_version(version, "test_portfolio")
      {:ok, version} = Sim.link_live_strategy(version, "trading_live", Ecto.UUID.generate())

      assert {:ok, unlinked} = Sim.unlink_live_strategy(version)
      assert unlinked.activated_at == version.activated_at
      assert unlinked.deactivated_at == version.deactivated_at
    end

    test "a struct loaded before the version was linked still unlinks it" do
      stale = version_fixture(strategy_fixture(), %{target_pool_id: target_pool_fixture().id})
      {:ok, version} = Sim.promote_strategy_version(stale, "quarantine")
      {:ok, version} = Sim.promote_strategy_version(version, "test_portfolio")
      {:ok, _linked} = Sim.link_live_strategy(version, "trading_live", Ecto.UUID.generate())

      assert {:ok, unlinked} = Sim.unlink_live_strategy(stale)
      assert unlinked.live_strategy_active == false
      assert unlinked.lifecycle_stage == "quarantine"
    end

    test "fails when not currently linked" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      assert {:error, :not_linked} = Sim.unlink_live_strategy(version)
    end
  end

  describe "update_trading_hours_settings/2" do
    test "defaults to regular_hours and overnight_hold false" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      assert version.trading_hours_policy == "regular_hours"
      assert version.overnight_hold == false
    end

    test "updates trading_hours_policy" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      assert {:ok, updated} =
               Sim.update_trading_hours_settings(version, %{
                 trading_hours_policy: "extended_23_5"
               })

      assert updated.trading_hours_policy == "extended_23_5"
    end

    test "stores an old policy name as its IBKR session" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      for {old, new} <- [
            {"regular_hours_only", "regular_hours"},
            {"regular_and_extended", "extended_23_5"},
            {"extended_only", "regular_hours"},
            {"unrestricted", "trading_24_7"}
          ] do
        assert {:ok, updated} =
                 Sim.update_trading_hours_settings(version, %{trading_hours_policy: old})

        assert updated.trading_hours_policy == new
      end
    end

    test "rejects an invalid trading_hours_policy" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      assert {:error, changeset} =
               Sim.update_trading_hours_settings(version, %{trading_hours_policy: "bogus"})

      assert "is invalid" in errors_on(changeset).trading_hours_policy
    end

    test "updates overnight_hold independently" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      assert {:ok, updated} = Sim.update_trading_hours_settings(version, %{overnight_hold: true})
      assert updated.overnight_hold == true
      assert updated.trading_hours_policy == "regular_hours"
    end
  end

  describe "tags" do
    test "get_or_create_tag/1 upserts by exact name match" do
      assert {:ok, tag1} = Sim.get_or_create_tag("no exit")
      assert {:ok, tag2} = Sim.get_or_create_tag("no exit")
      assert tag1.id == tag2.id
    end

    test "add_tag_to_strategy_version_by_name/2 is a no-op if already present" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      {:ok, version} = Sim.add_tag_to_strategy_version_by_name(version, "needs review")
      {:ok, version} = Sim.add_tag_to_strategy_version_by_name(version, "needs review")

      assert length(version.tags) == 1
    end

    test "put_strategy_version_tags/2 replaces the full tag set" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, tag_a} = Sim.get_or_create_tag("a")
      {:ok, tag_b} = Sim.get_or_create_tag("b")

      {:ok, version} = Sim.put_strategy_version_tags(version, [tag_a.id, tag_b.id])
      assert length(version.tags) == 2

      {:ok, version} = Sim.put_strategy_version_tags(version, [])
      assert version.tags == []
    end

    test "remove_tag_from_strategy_version/2 removes only the given tag" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, version} = Sim.add_tag_to_strategy_version_by_name(version, "keep")
      {:ok, version} = Sim.add_tag_to_strategy_version_by_name(version, "remove me")
      tag_to_remove = Enum.find(version.tags, &(&1.name == "remove me"))

      {:ok, version} = Sim.remove_tag_from_strategy_version(version, tag_to_remove.id)

      assert Enum.map(version.tags, & &1.name) == ["keep"]
    end

    test "remove_tag_from_strategy_version/2 is a no-op if the tag isn't applied" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, version} = Sim.add_tag_to_strategy_version_by_name(version, "keep")

      {:ok, version} = Sim.remove_tag_from_strategy_version(version, Ecto.UUID.generate())

      assert Enum.map(version.tags, & &1.name) == ["keep"]
    end

    test "delete_tag/1 removes it from every strategy version and run it was applied to" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, version} = Sim.add_tag_to_strategy_version_by_name(version, "doomed")
      tag = hd(version.tags)

      assert {:ok, _} = Sim.delete_tag(tag)

      version = Sim.get_strategy_version!(version.id) |> TradingOptionsSim.Repo.preload(:tags)
      assert version.tags == []
      assert Sim.list_tags() == []
    end

    test "add_tag_to_run_by_name/2 is a no-op if already present" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      {:ok, run} =
        Sim.open_sim_run(version, %{
          symbol: "AAPL",
          expiry: "20271231",
          strike: Decimal.new("150.00"),
          right: "C",
          multiplier: 100,
          direction: "long"
        })

      {:ok, run} = Sim.add_tag_to_run_by_name(run, "needs review")
      {:ok, run} = Sim.add_tag_to_run_by_name(run, "needs review")

      assert length(run.tags) == 1
    end

    test "put_run_tags/2 replaces the full tag set" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      {:ok, run} =
        Sim.open_sim_run(version, %{
          symbol: "AAPL",
          expiry: "20271231",
          strike: Decimal.new("150.00"),
          right: "C",
          multiplier: 100,
          direction: "long"
        })

      {:ok, tag_a} = Sim.get_or_create_tag("a")
      {:ok, tag_b} = Sim.get_or_create_tag("b")

      {:ok, run} = Sim.put_run_tags(run, [tag_a.id, tag_b.id])
      assert length(run.tags) == 2

      {:ok, run} = Sim.put_run_tags(run, [])
      assert run.tags == []
    end
  end

  describe "list_strategy_versions/1" do
    test "returns every version across every strategy when stage is nil" do
      strategy = strategy_fixture()
      version_fixture(strategy, %{version: 1})
      version_fixture(strategy, %{version: 2})

      assert length(Sim.list_strategy_versions()) == 2
    end

    test "filters to one lifecycle_stage" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      discovery_version = version_fixture(strategy, %{version: 1})
      quarantine_version = version_fixture(strategy, %{version: 2, target_pool_id: pool.id})
      {:ok, quarantine_version} = Sim.promote_strategy_version(quarantine_version, "quarantine")

      discovery_ids = Sim.list_strategy_versions("discovery") |> Enum.map(& &1.id)
      quarantine_ids = Sim.list_strategy_versions("quarantine") |> Enum.map(& &1.id)

      assert discovery_version.id in discovery_ids
      refute quarantine_version.id in discovery_ids
      assert quarantine_version.id in quarantine_ids
    end

    test "preloads :strategy and :tags" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, _version} = Sim.add_tag_to_strategy_version_by_name(version, "reviewed")

      [loaded] = Sim.list_strategy_versions()
      assert loaded.strategy.id == strategy.id
      assert Enum.map(loaded.tags, & &1.name) == ["reviewed"]
    end
  end

  describe "strategy_version_stage_counts/0" do
    test "counts versions per lifecycle_stage across every strategy" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version_fixture(strategy, %{version: 1})
      version_fixture(strategy, %{version: 2})
      quarantine_version = version_fixture(strategy, %{version: 3, target_pool_id: pool.id})
      {:ok, _} = Sim.promote_strategy_version(quarantine_version, "quarantine")

      counts = Sim.strategy_version_stage_counts()

      assert counts["discovery"] == 2
      assert counts["quarantine"] == 1
      refute Map.has_key?(counts, "retired")
    end

    test "returns an empty map when no versions exist" do
      assert Sim.strategy_version_stage_counts() == %{}
    end
  end

  describe "list_sim_runs/1" do
    defp run_fixture(version, symbol, attrs \\ %{}) do
      {:ok, run} =
        Sim.open_sim_run(
          version,
          Map.merge(
            %{
              symbol: symbol,
              expiry: "20271231",
              strike: Decimal.new("150.00"),
              right: "C",
              multiplier: 100,
              direction: "long"
            },
            attrs
          )
        )

      run
    end

    defp close_run(run) do
      now = DateTime.utc_now()

      {:ok, {_fill, run}} =
        Sim.record_entry_fill(
          run,
          %{action: "buy", quantity: 1, fill_price: Decimal.new("5.00"), filled_at: now},
          %{entry_at: now, entry_price: Decimal.new("5.00")}
        )

      {:ok, {_fill, run}} =
        Sim.record_exit_fill(
          run,
          %{action: "sell", quantity: 1, fill_price: Decimal.new("6.00"), filled_at: now},
          %{
            exit_at: now,
            exit_price: Decimal.new("6.00"),
            exit_reason: "rule_exit",
            realized_pnl: Decimal.new("1.00")
          }
        )

      run
    end

    test "returns every run across every version when status is nil" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      run_fixture(version, "AAPL")
      close_run(run_fixture(version, "MSFT"))

      symbols = Sim.list_sim_runs() |> Enum.map(& &1.symbol)
      assert Enum.sort(symbols) == ["AAPL", "MSFT"]
    end

    test "filters to only open runs" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      run_fixture(version, "AAPL")
      close_run(run_fixture(version, "MSFT"))

      assert Sim.list_sim_runs("open") |> Enum.map(& &1.symbol) == ["AAPL"]
    end

    test "filters to only closed runs" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      run_fixture(version, "AAPL")
      close_run(run_fixture(version, "MSFT"))

      assert Sim.list_sim_runs("closed") |> Enum.map(& &1.symbol) == ["MSFT"]
    end

    test "preloads strategy_version and its strategy" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      run_fixture(version, "AAPL")

      [run] = Sim.list_sim_runs()
      assert run.strategy_version.id == version.id
      assert run.strategy_version.strategy.id == strategy.id
    end
  end

  describe "list_recent_fills_for_version/2" do
    test "returns entry and exit fills across every member's contract, most recent first" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      close_run(run_fixture(version, "AAPL"))
      close_run(run_fixture(version, "MSFT"))

      fills = Sim.list_recent_fills_for_version(version)

      assert length(fills) == 4
      assert Enum.map(fills, & &1.kind) |> Enum.frequencies() == %{"entry" => 2, "exit" => 2}
    end

    test "preloads sim_run so symbol/contract fields are available" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      close_run(run_fixture(version, "AAPL"))

      [fill | _] = Sim.list_recent_fills_for_version(version)

      assert fill.sim_run.symbol == "AAPL"
    end

    test "ignores fills belonging to a different strategy version" do
      strategy = strategy_fixture()
      version_a = version_fixture(strategy, %{version: 1})
      version_b = version_fixture(strategy, %{version: 2})
      close_run(run_fixture(version_a, "AAPL"))
      close_run(run_fixture(version_b, "MSFT"))

      fills = Sim.list_recent_fills_for_version(version_a)

      assert Enum.all?(fills, &(&1.sim_run.symbol == "AAPL"))
    end

    test "respects the limit" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      close_run(run_fixture(version, "AAPL"))
      close_run(run_fixture(version, "MSFT"))

      assert length(Sim.list_recent_fills_for_version(version, 2)) == 2
    end

    test "returns an empty list when there are no fills yet" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      assert Sim.list_recent_fills_for_version(version) == []
    end
  end

  describe "last_closed_sim_run/2" do
    test "returns nil when no closed run exists for the symbol" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      run_fixture(version, "AAPL")

      assert Sim.last_closed_sim_run(version, "AAPL") == nil
    end

    test "returns the most recently closed run for that symbol" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      close_run(run_fixture(version, "AAPL"))
      newer = close_run(run_fixture(version, "AAPL"))

      assert Sim.last_closed_sim_run(version, "AAPL").id == newer.id
    end

    test "ignores closed runs for a different symbol" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      close_run(run_fixture(version, "MSFT"))

      assert Sim.last_closed_sim_run(version, "AAPL") == nil
    end
  end

  describe "last_exited_sim_run/2" do
    test "skips a run closed without an entry" do
      version = version_fixture(strategy_fixture())
      exited = close_run(run_fixture(version, "AAPL"))
      {:ok, _} = Sim.close_run_without_entry(run_fixture(version, "AAPL"), "manual_no_entry")

      assert Sim.last_closed_sim_run(version, "AAPL").exit_reason == "manual_no_entry"
      assert Sim.last_exited_sim_run(version, "AAPL").id == exited.id
    end

    test "returns nil when the only closed run never entered" do
      version = version_fixture(strategy_fixture())
      {:ok, _} = Sim.close_run_without_entry(run_fixture(version, "AAPL"), "manual_no_entry")

      assert Sim.last_exited_sim_run(version, "AAPL") == nil
    end
  end

  describe "list_active_strategy_versions/0" do
    test "returns only versions with activated_at set and deactivated_at nil" do
      strategy = strategy_fixture()
      activated_version = version_fixture(strategy, %{version: 1})
      never_activated_version = version_fixture(strategy, %{version: 2})
      deactivated_version = version_fixture(strategy, %{version: 3})

      {:ok, activated_version} = Sim.mark_activated(activated_version)
      {:ok, deactivated_version} = Sim.mark_activated(deactivated_version)
      {:ok, deactivated_version} = Sim.mark_deactivated(deactivated_version)

      active_ids = Sim.list_active_strategy_versions() |> Enum.map(& &1.id)

      assert activated_version.id in active_ids
      refute never_activated_version.id in active_ids
      refute deactivated_version.id in active_ids
    end

    # A retired row left with deactivated_at nil (retired before
    # downgrade_strategy_version/3 deactivated, as three were until
    # 2026-11-20) must still not count as active.
    test "excludes a retired version even if never explicitly deactivated" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, version} = Sim.mark_activated(version)

      {:ok, retired} =
        version
        |> Ecto.Changeset.change(lifecycle_stage: "retired")
        |> TradingOptionsSim.Repo.update()

      refute is_nil(retired.activated_at)
      assert is_nil(retired.deactivated_at)
      refute retired.id in Enum.map(Sim.list_active_strategy_versions(), & &1.id)
    end

    # A version stays "active" while flat — it's the activated_at/
    # deactivated_at pair that decides membership, not whether it
    # happens to have an open run right now (see those fields' own doc
    # on why: this is exactly the distinction that was missing before
    # 2026-09-15, when a flat-but-active version's monitor was silently
    # lost on every app restart).
    test "includes an activated version with zero open runs (flat, not deactivated)" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, version} = Sim.mark_activated(version)
      close_run(run_fixture(version, "AAPL"))

      [active] = Sim.list_active_strategy_versions()

      assert active.id == version.id
      assert active.sim_runs == []
    end

    test "preloads :strategy and only the open sim_runs" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, version} = Sim.mark_activated(version)
      run_fixture(version, "AAPL")
      close_run(run_fixture(version, "MSFT"))

      [active] = Sim.list_active_strategy_versions()

      assert active.strategy.id == strategy.id
      assert Enum.map(active.sim_runs, & &1.symbol) == ["AAPL"]
    end
  end

  describe "mark_activated/1 and mark_deactivated/1" do
    test "mark_activated/1 sets activated_at and clears deactivated_at" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, version} = Sim.mark_activated(version)
      {:ok, version} = Sim.mark_deactivated(version)

      {:ok, reactivated} = Sim.mark_activated(version)

      refute is_nil(reactivated.activated_at)
      assert is_nil(reactivated.deactivated_at)
    end

    test "mark_activated/1 keeps activated_at when the version is already active" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, version} = Sim.mark_activated(version)
      original = ~U[2026-09-01 14:00:00Z]
      backdate_activated_at(version, original)

      {:ok, reactivated} = Sim.mark_activated(version)

      assert reactivated.activated_at == original
      assert is_nil(reactivated.deactivated_at)
    end

    test "mark_activated/1 restamps activated_at after a deactivation" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, version} = Sim.mark_activated(version)
      original = ~U[2026-09-01 14:00:00Z]
      backdate_activated_at(version, original)
      {:ok, version} = Sim.mark_deactivated(version)

      {:ok, reactivated} = Sim.mark_activated(version)

      assert DateTime.compare(reactivated.activated_at, original) == :gt
      assert is_nil(reactivated.deactivated_at)
    end

    test "mark_deactivated/1 sets deactivated_at, leaves activated_at as history" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, version} = Sim.mark_activated(version)

      {:ok, deactivated} = Sim.mark_deactivated(version)

      refute is_nil(deactivated.activated_at)
      refute is_nil(deactivated.deactivated_at)
    end
  end

  describe "get_close_before_minutes/1" do
    test "returns the mapped session's close_before_minutes" do
      exchange = "TEST_EX_#{System.unique_integer([:positive])}"

      {:ok, hours} =
        %TradingOptionsSim.Sim.ExchangeTradingHours{}
        |> TradingOptionsSim.Sim.ExchangeTradingHours.changeset(%{
          name: exchange,
          timezone: "Etc/UTC",
          start_time: ~T[00:00:00],
          end_time: ~T[23:59:59],
          days_of_week: [1, 2, 3, 4, 5],
          close_before_minutes: 15
        })
        |> Repo.insert()

      {:ok, _session} =
        %TradingOptionsSim.Sim.ExchangeSession{}
        |> TradingOptionsSim.Sim.ExchangeSession.changeset(%{
          exchange: exchange,
          exchange_trading_hours_id: hours.id
        })
        |> Repo.insert()

      assert Sim.get_close_before_minutes(exchange) == 15
    end

    test "returns nil for an unmapped exchange" do
      assert Sim.get_close_before_minutes("NEVER_MAPPED") == nil
    end
  end

  describe "list_strategy_versions_page/2" do
    test "paginates and returns total_count across the whole filtered set" do
      strategy = strategy_fixture()
      for v <- 1..5, do: version_fixture(strategy, %{version: v})

      {page1, total} = Sim.list_strategy_versions_page(nil, limit: 2, offset: 0)
      assert total == 5
      assert length(page1) == 2

      {page2, total} = Sim.list_strategy_versions_page(nil, limit: 2, offset: 2)
      assert total == 5
      assert length(page2) == 2

      assert Enum.map(page1, & &1.id) != Enum.map(page2, & &1.id)
    end

    test "filters by lifecycle_stage" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      discovery_version = version_fixture(strategy, %{version: 1})
      quarantined = version_fixture(strategy, %{version: 2, target_pool_id: pool.id})
      {:ok, _quarantined} = Sim.promote_strategy_version(quarantined, "quarantine")

      {versions, total} = Sim.list_strategy_versions_page("discovery", limit: 20, offset: 0)
      assert total == 1
      assert [%{id: id}] = versions
      assert id == discovery_version.id
    end

    test "clamps limit to the max page size" do
      strategy = strategy_fixture()
      for v <- 1..3, do: version_fixture(strategy, %{version: v})

      {versions, _total} = Sim.list_strategy_versions_page(nil, limit: 10_000, offset: 0)
      assert length(versions) == 3
    end

    test "preloads :strategy and :tags" do
      strategy = strategy_fixture()
      version_fixture(strategy, %{version: 1})

      {[version], _total} = Sim.list_strategy_versions_page(nil, limit: 20, offset: 0)
      assert %TradingOptionsSim.Sim.Strategy{} = version.strategy
      assert version.tags == []
    end
  end

  describe "runs_page/1" do
    defp page_run(version, symbol) do
      {:ok, run} =
        Sim.open_sim_run(version, %{
          symbol: symbol,
          expiry: "20271231",
          strike: Decimal.new("150.00"),
          right: "C",
          multiplier: 100,
          direction: "long"
        })

      run
    end

    setup do
      {:ok, strategy} = Sim.create_strategy(%{name: "Paging 100%_Test"})

      {:ok, version} =
        Sim.create_strategy_version(strategy, %{version: 1, position_sizing: %{"qty" => 1}})

      runs = for s <- ~w(RP1 RP2 RP3), do: page_run(version, s)
      %{runs: runs, strategy: strategy}
    end

    # Runs created in the same millisecond have no creation order to
    # recover (UUIDv7 is ordered only to the ms), but (inserted_at, id)
    # is a total order, so paging covers every run exactly once.
    test "pages cover every run exactly once, with the total", %{runs: runs} do
      assert {page1, 3} = Sim.runs_page(per_page: 2, page: 1)
      assert {page2, 3} = Sim.runs_page(per_page: 2, page: 2)
      assert {[], 3} = Sim.runs_page(per_page: 2, page: 3)
      assert length(page1) == 2

      assert Enum.sort(Enum.map(page1 ++ page2, & &1.id)) == Enum.sort(Enum.map(runs, & &1.id))
    end

    test "orders newest first" do
      {:ok, strategy} = Sim.create_strategy(%{name: "Order Test"})

      {:ok, version} =
        Sim.create_strategy_version(strategy, %{version: 1, position_sizing: %{"qty" => 1}})

      older = page_run(version, "OLDER")

      {:ok, _} =
        older
        |> Ecto.Changeset.change(inserted_at: DateTime.add(older.inserted_at, -60, :second))
        |> TradingOptionsSim.Repo.update()

      newer = page_run(version, "NEWER")
      {[first, second], 2} = Sim.runs_page(search: "Order Test")
      assert {first.id, second.id} == {newer.id, older.id}
    end

    test "preloads what the runs page renders", %{runs: [r1 | _]} do
      {runs, _} = Sim.runs_page(search: String.slice(r1.id, -12, 12))

      assert [
               %{
                 tags: [],
                 sim_fills: [],
                 strategy_version: %{strategy: %{name: "Paging 100%_Test"}}
               }
             ] = runs
    end

    # LIKE metacharacters in a search are literal, not wildcards.
    test "search escapes % and _" do
      assert {_, 3} = Sim.runs_page(search: "100%_t")
      assert {[], 0} = Sim.runs_page(search: "100_%")
    end

    test "a short hex word matches names only, not ids" do
      assert {[], 0} = Sim.runs_page(search: "dead")
    end
  end

  describe "list_sim_runs_page/2" do
    defp page_run_fixture(version, attrs \\ %{}) do
      {:ok, run} =
        Sim.open_sim_run(
          version,
          Map.merge(
            %{
              symbol: "AAPL",
              expiry: "20270115",
              strike: Decimal.new("150.00"),
              right: "C",
              multiplier: 100,
              direction: "long"
            },
            attrs
          )
        )

      run
    end

    test "paginates and returns total_count" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      for _ <- 1..5, do: page_run_fixture(version)

      {page1, total} = Sim.list_sim_runs_page(nil, limit: 2, offset: 0)
      assert total == 5
      assert length(page1) == 2
    end

    test "filters by status" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      open_run = page_run_fixture(version)
      closed_run = page_run_fixture(version)

      now = DateTime.utc_now()

      {:ok, {_fill, closed_run}} =
        Sim.record_entry_fill(
          closed_run,
          %{action: "buy", quantity: 1, fill_price: Decimal.new("5.00"), filled_at: now},
          %{entry_at: now, entry_price: Decimal.new("5.00")}
        )

      {:ok, {_fill, _closed_run}} =
        Sim.record_exit_fill(
          closed_run,
          %{action: "sell", quantity: 1, fill_price: Decimal.new("4.00"), filled_at: now},
          %{
            exit_at: now,
            exit_price: Decimal.new("4.00"),
            exit_reason: "stopped_out",
            realized_pnl: Decimal.new("-100.00")
          }
        )

      {open_runs, open_total} = Sim.list_sim_runs_page("open", limit: 20, offset: 0)
      assert open_total == 1
      assert [%{id: id}] = open_runs
      assert id == open_run.id

      {closed_runs, closed_total} = Sim.list_sim_runs_page("closed", limit: 20, offset: 0)
      assert closed_total == 1
      assert [%{id: id}] = closed_runs
      assert id == closed_run.id
    end

    test "preloads :tags and strategy_version: :strategy" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      page_run_fixture(version)

      {[run], _total} = Sim.list_sim_runs_page(nil, limit: 20, offset: 0)
      assert run.tags == []
      assert %TradingOptionsSim.Sim.StrategyVersion{} = run.strategy_version
      assert %TradingOptionsSim.Sim.Strategy{} = run.strategy_version.strategy
    end
  end

  describe "snapshot_version/2" do
    defp closed_run_fixture(version, attrs) do
      {:ok, run} =
        Sim.open_sim_run(
          version,
          Map.merge(
            %{
              symbol: "SNAP1",
              expiry: "20271231",
              strike: Decimal.new("150.00"),
              right: "C",
              multiplier: 100,
              direction: "long"
            },
            attrs
          )
        )

      now = DateTime.utc_now()

      {:ok, {_fill, run}} =
        Sim.record_entry_fill(
          run,
          %{
            action: "buy",
            quantity: 1,
            fill_price: Decimal.new("5.00"),
            filled_at: now,
            commission: Decimal.new("1.68")
          },
          %{entry_at: now, entry_price: Decimal.new("5.00")}
        )

      {:ok, {_fill, run}} =
        Sim.record_exit_fill(
          run,
          %{
            action: "sell",
            quantity: 1,
            fill_price: Decimal.new("6.00"),
            filled_at: now,
            commission: Decimal.new("1.68")
          },
          %{
            exit_at: now,
            exit_price: Decimal.new("6.00"),
            exit_reason: "target_hit",
            realized_pnl: Decimal.new("100.00"),
            realized_pnl_net: Decimal.new("96.64")
          }
        )

      run
    end

    test "ignores runs closed without an entry" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      closed_run_fixture(version, %{})

      {:ok, flat} =
        Sim.open_sim_run(version, %{
          symbol: "SNAP1",
          expiry: "20271231",
          strike: Decimal.new("155.00"),
          right: "C",
          multiplier: 100,
          direction: "long"
        })

      {:ok, _} = Sim.close_run_without_entry(flat, "manual_no_entry")

      {:ok, snapshot} = Sim.snapshot_version(version)
      assert snapshot.n_trades == 1
      assert snapshot.n_losses == 0
      assert Sim.today_stats_for_version(version).n_trades == 1
    end

    test "is a no-op when the version has no closed runs" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      assert Sim.snapshot_version(version) == :ok
      assert Sim.list_performance_snapshots(version) == []
    end

    test "computes n_trades/win_rate/gross+net pnl/commission from closed runs" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, version} = Sim.mark_activated(version)

      closed_run_fixture(version, %{symbol: "SNAP2"})

      assert {:ok, snapshot} = Sim.snapshot_version(version)
      assert snapshot.n_trades == 1
      assert snapshot.n_wins == 1
      assert snapshot.n_losses == 0
      assert Decimal.equal?(snapshot.win_rate, Decimal.new(1))
      assert Decimal.equal?(snapshot.realized_pnl_gross, Decimal.new("100.00"))
      assert Decimal.equal?(snapshot.realized_pnl_net, Decimal.new("96.64"))
      assert Decimal.equal?(snapshot.total_commission, Decimal.new("3.36"))
      assert snapshot.lifecycle_stage == "discovery"
    end

    test "period_start is the version's activated_at when set" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      {:ok, version} = Sim.mark_activated(version)
      closed_run_fixture(version, %{symbol: "SNAP3"})

      assert {:ok, snapshot} = Sim.snapshot_version(version)
      assert DateTime.compare(snapshot.period_start, version.activated_at) == :eq
    end

    test "period_start falls back to inserted_at when never activated" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      closed_run_fixture(version, %{symbol: "SNAP4"})

      assert {:ok, snapshot} = Sim.snapshot_version(version)
      assert DateTime.compare(snapshot.period_start, version.inserted_at) == :eq
    end
  end

  describe "snapshot_all_active_versions/0" do
    test "snapshots discovery/quarantine/test_portfolio versions with closed runs, skips the rest" do
      strategy = strategy_fixture()

      traded_version = version_fixture(strategy, %{version: 1})
      closed_run_fixture(traded_version, %{symbol: "SNAPALL1"})

      untraded_version = version_fixture(strategy, %{version: 2})

      pool = target_pool_fixture()
      retired_version = version_fixture(strategy, %{version: 3, target_pool_id: pool.id})
      {:ok, retired_version} = Sim.downgrade_strategy_version(retired_version, "retired")
      closed_run_fixture(retired_version, %{symbol: "SNAPALL3"})

      counts = Sim.snapshot_all_active_versions()

      assert counts.snapshotted == 1
      assert counts.skipped == 1

      assert [_snapshot] = Sim.list_performance_snapshots(traded_version)
      assert Sim.list_performance_snapshots(untraded_version) == []
      assert Sim.list_performance_snapshots(retired_version) == []
    end
  end

  describe "list_performance_snapshots/1" do
    test "returns snapshots most-recent-first" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      closed_run_fixture(version, %{symbol: "SNAPLIST1"})

      {:ok, _first} = Sim.snapshot_version(version, ~U[2026-09-14 21:00:00Z])
      {:ok, _second} = Sim.snapshot_version(version, ~U[2026-09-15 21:00:00Z])

      [most_recent, oldest] = Sim.list_performance_snapshots(version)
      assert DateTime.compare(most_recent.period_end, oldest.period_end) == :gt
    end
  end

  describe "full_universe_version_metrics/0" do
    defp candidate_run_fixture(version, attrs) do
      direction = Map.get(attrs, :direction, "long")

      {:ok, run} =
        Sim.open_sim_run(
          version,
          Map.merge(
            %{
              symbol: "CAND1",
              expiry: "20271231",
              strike: Decimal.new("150.00"),
              right: "C",
              multiplier: 100,
              direction: direction
            },
            Map.take(attrs, [:symbol])
          )
        )

      exit_at = DateTime.utc_now()
      entry_at = DateTime.add(exit_at, -Map.get(attrs, :hold_seconds, 0), :second)
      entry_price = Decimal.new("5.00")
      risk_at_entry = Sim.compute_risk_at_entry(entry_price, 100, 1)

      {:ok, {_fill, run}} =
        Sim.record_entry_fill(
          run,
          %{
            action: if(direction == "short", do: "sell", else: "buy"),
            quantity: 1,
            fill_price: entry_price,
            filled_at: entry_at,
            commission: Decimal.new("1.68"),
            pricing_snapshot: Map.get(attrs, :entry_pricing, %{})
          },
          %{entry_at: entry_at, entry_price: entry_price, risk_at_entry: risk_at_entry}
        )

      {:ok, {_fill, run}} =
        Sim.record_exit_fill(
          run,
          %{
            action: if(direction == "short", do: "buy", else: "sell"),
            quantity: 1,
            fill_price: Map.fetch!(attrs, :exit_price),
            filled_at: exit_at,
            commission: Decimal.new("1.68"),
            pricing_snapshot: Map.get(attrs, :exit_pricing, %{})
          },
          %{
            exit_at: exit_at,
            exit_price: Map.fetch!(attrs, :exit_price),
            exit_reason: Map.get(attrs, :exit_reason, "target_hit"),
            realized_pnl: Map.fetch!(attrs, :realized_pnl),
            realized_pnl_net: Map.fetch!(attrs, :realized_pnl)
          }
        )

      run
    end

    # 2026-09-23: 1,144 runs traded against a frozen IBKR book. Marking
    # them stale_ibkr_data must take them out of every score while
    # leaving the version's other runs scored exactly as before.
    test "excluded runs are not scored, and healthy runs still are" do
      strategy = strategy_fixture()
      version = version_fixture(strategy, %{version: 1})

      for _ <- 1..2 do
        candidate_run_fixture(version, %{
          symbol: "EXCL1",
          exit_price: Decimal.new("6.00"),
          realized_pnl: Decimal.new("100.00")
        })
      end

      bad =
        for _ <- 1..3 do
          candidate_run_fixture(version, %{
            symbol: "EXCL1",
            exit_price: Decimal.new("4.99"),
            realized_pnl: Decimal.new("-1.00")
          })
        end

      assert {:ok, 3} = Sim.exclude_runs(Enum.map(bad, & &1.id), "stale_ibkr_data")

      [row] =
        Sim.full_universe_version_metrics()
        |> Enum.filter(&(&1.strategy_version_id == version.id))

      assert row.n_closes == 2
      # Not churn: a data outage must not move the churn gate.
      assert row.excluded_count == 0
      assert Decimal.equal?(Decimal.new(to_string(row.realized_pnl)), Decimal.new("200.00"))
      assert row.expectancy_r > 0
    end

    test "exclude_runs/2 rejects an unknown reason and leaves runs alone" do
      strategy = strategy_fixture()
      version = version_fixture(strategy, %{version: 1})

      run =
        candidate_run_fixture(version, %{
          symbol: "EXCL2",
          exit_price: Decimal.new("6.00"),
          realized_pnl: Decimal.new("100.00")
        })

      assert {:error, :invalid_reason} = Sim.exclude_runs([run.id], "because")
      assert Sim.get_sim_run!(run.id).excluded_reason == nil
    end

    test "computes n_closes/expectancy_r/realized_pnl for a discovery version" do
      strategy = strategy_fixture()
      version = version_fixture(strategy, %{version: 1})

      for _ <- 1..2 do
        candidate_run_fixture(version, %{
          symbol: "CAND2",
          exit_price: Decimal.new("6.00"),
          realized_pnl: Decimal.new("100.00")
        })
      end

      [row] =
        Sim.full_universe_version_metrics()
        |> Enum.filter(&(&1.strategy_version_id == version.id))

      assert row.n_closes == 2
      assert row.lifecycle_stage == "discovery"
      refute is_nil(row.expectancy_r)
      assert Decimal.equal?(row.realized_pnl, Decimal.new("200.00"))
    end

    test "excludes churned runs from expectancy_r/realized_pnl but counts them as excluded" do
      strategy = strategy_fixture()
      version = version_fixture(strategy, %{version: 1})

      run =
        candidate_run_fixture(version, %{
          symbol: "CAND3",
          exit_price: Decimal.new("6.00"),
          realized_pnl: Decimal.new("100.00")
        })

      {:ok, _run} = run |> TradingOptionsSim.Sim.SimRun.churn_changeset() |> Repo.update()

      [row] =
        Sim.full_universe_version_metrics()
        |> Enum.filter(&(&1.strategy_version_id == version.id))

      assert row.n_closes == 0
      assert row.excluded_count == 1
      assert Decimal.equal?(row.excluded_pnl, Decimal.new("100.00"))
    end

    test "only returns discovery/quarantine versions, not retired ones" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{version: 1, target_pool_id: pool.id})
      {:ok, version} = Sim.downgrade_strategy_version(version, "retired")

      refute Sim.full_universe_version_metrics()
             |> Enum.any?(&(&1.strategy_version_id == version.id))
    end

    test "returns test_portfolio versions only when that stage is requested" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{version: 1, target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")
      {:ok, version} = Sim.promote_strategy_version(version, "test_portfolio")

      refute Sim.full_universe_version_metrics()
             |> Enum.any?(&(&1.strategy_version_id == version.id))

      assert [row] =
               Sim.full_universe_version_metrics(["test_portfolio"])
               |> Enum.filter(&(&1.strategy_version_id == version.id))

      assert row.lifecycle_stage == "test_portfolio"
      assert is_map(TradingOptionsSim.CandidateGates.evaluate(row))
    end

    test "version_metrics/1 returns one version's row at any stage, nil once deleted" do
      strategy = strategy_fixture()
      pool = target_pool_fixture()
      version = version_fixture(strategy, %{version: 1, target_pool_id: pool.id})
      {:ok, version} = Sim.promote_strategy_version(version, "quarantine")
      {:ok, version} = Sim.promote_strategy_version(version, "test_portfolio")

      assert %{strategy_version_id: id, lifecycle_stage: "test_portfolio", n_closes: 0} =
               Sim.version_metrics(version.id)

      assert id == version.id

      {:ok, _} =
        version
        |> Ecto.Changeset.change(deleted_at: DateTime.utc_now() |> DateTime.truncate(:second))
        |> Repo.update()

      assert Sim.version_metrics(version.id) == nil
    end

    test "builds an exit_reason_histogram across closed runs" do
      strategy = strategy_fixture()
      version = version_fixture(strategy, %{version: 1})

      candidate_run_fixture(version, %{
        symbol: "CAND4",
        exit_price: Decimal.new("6.00"),
        realized_pnl: Decimal.new("100.00"),
        exit_reason: "rule_exit"
      })

      candidate_run_fixture(version, %{
        symbol: "CAND4",
        exit_price: Decimal.new("4.00"),
        realized_pnl: Decimal.new("-100.00"),
        exit_reason: "expiry"
      })

      [row] =
        Sim.full_universe_version_metrics()
        |> Enum.filter(&(&1.strategy_version_id == version.id))

      assert row.exit_reason_histogram == %{"rule_exit" => 1, "expiry" => 1}
    end

    test "computes capital_hours/avg_hold_seconds/scored_total_r/final_score, long and short alike" do
      strategy = strategy_fixture()
      version = version_fixture(strategy, %{version: 1})

      # risk_at_entry = 5.00 * 100 * 1 = 500 for both runs (direction
      # doesn't change the magnitude of premium at risk).
      candidate_run_fixture(version, %{
        symbol: "CAND5",
        direction: "long",
        exit_price: Decimal.new("6.00"),
        realized_pnl: Decimal.new("100.00"),
        # 1 hour
        hold_seconds: 3600
      })

      candidate_run_fixture(version, %{
        symbol: "CAND5",
        direction: "short",
        exit_price: Decimal.new("4.00"),
        realized_pnl: Decimal.new("50.00"),
        # 2 hours
        hold_seconds: 7200
      })

      [row] =
        Sim.full_universe_version_metrics()
        |> Enum.filter(&(&1.strategy_version_id == version.id))

      # capital_hours = 500*1 + 500*2 = 1500
      assert Decimal.equal?(Decimal.round(row.capital_hours, 2), Decimal.new("1500.00"))
      assert_in_delta Decimal.to_float(row.avg_hold_seconds), 5400.0, 0.5

      # scored_total_r = sum of per-run R-multiples = 100/500 + 50/500 = 0.3
      assert Decimal.equal?(Decimal.round(row.scored_total_r, 4), Decimal.new("0.3000"))

      # final_score = scored_total_r / capital_hours * 1_000_000
      #            = 0.3/1500 * 1e6 = 200. The scale is what makes this
      # eyeball-comparable with trading_system's own final_score; the
      # raw 0.0002 this used to assert was the same ratio a factor of
      # 10^6 off the shared vocabulary. See 0_SPEC.md.
      assert Decimal.equal?(Decimal.round(row.final_score, 4), Decimal.new("200.0000"))
      assert row.final_score_scale == 1_000_000

      # The population labels that make this row joinable to
      # trading_system's without silently comparing different
      # quantities.
      assert row.r_denominator == "premium_at_risk"
      assert row.capital_basis == "premium_at_risk"
      assert row.basis == "net"
      assert row.churn == "excluded"
      assert row.cost_basis == "measured"

      # Reconciliation identity: total_r == n_closes * expectancy_r.
      assert Decimal.equal?(
               Decimal.round(row.total_r, 4),
               Decimal.round(Decimal.mult(row.expectancy_r, row.n_closes), 4)
             )
    end

    test "session grain: sum(daily_r) reconciles with total_r, per 0_SPEC.md" do
      strategy = strategy_fixture()
      version = version_fixture(strategy, %{version: 1})

      # Two runs, same UTC calendar date of exit -> one session.
      candidate_run_fixture(version, %{
        symbol: "CANDS1",
        exit_price: Decimal.new("6.00"),
        realized_pnl: Decimal.new("100.00"),
        hold_seconds: 3600
      })

      candidate_run_fixture(version, %{
        symbol: "CANDS1",
        exit_price: Decimal.new("4.00"),
        realized_pnl: Decimal.new("50.00"),
        hold_seconds: 3600
      })

      [row] =
        Sim.full_universe_version_metrics()
        |> Enum.filter(&(&1.strategy_version_id == version.id))

      # Both closes land on one date, so one session whose daily_r is
      # the whole total_r -- which is the identity the spec requires to
      # hold BECAUSE both grains are computed from the same filtered
      # population.
      assert row.n_sessions == 1
      assert Decimal.equal?(Decimal.round(row.mean_daily_r, 4), Decimal.round(row.total_r, 4))

      # sd_daily_r is nil below 2 sessions, matching the n >= 2 guard
      # that already governs lcb95.
      assert is_nil(row.sd_daily_r)
      assert is_nil(row.sr_session)
    end

    # trading_live's review (2026-10-22): is there an edge BEFORE costs,
    # and does it survive paying the touch? Worked by hand, risk 500:
    #   net   = 100 / 500                                  = 0.2
    #   mid   = (100 + (0.10 + 0.10) * 100) / 500          = 0.24
    #   touch = (100 + (0.20 - (0.20 + 0.20)) * 100 - 3.36) / 500 = 0.15328
    test "per-session R before costs (mid) and at the touch, with the cost share" do
      strategy = strategy_fixture()
      version = version_fixture(strategy, %{version: 1})

      candidate_run_fixture(version, %{
        symbol: "COST1",
        exit_price: Decimal.new("6.00"),
        realized_pnl: Decimal.new("100.00"),
        hold_seconds: 3600,
        entry_pricing: %{
          "fill_basis" => "quote",
          "fill_bid" => "4.80",
          "fill_ask" => "5.20",
          "fill_slippage" => "0.10"
        },
        exit_pricing: %{
          "fill_basis" => "quote",
          "fill_bid" => "5.80",
          "fill_ask" => "6.20",
          "fill_slippage" => "0.10"
        }
      })

      [row] =
        Sim.full_universe_version_metrics()
        |> Enum.filter(&(&1.strategy_version_id == version.id))

      assert_in_delta Decimal.to_float(row.mean_daily_r), 0.2, 1.0e-9
      assert_in_delta row.mean_daily_r_mid, 0.24, 1.0e-9
      assert_in_delta row.mean_daily_r_touch, 0.15328, 1.0e-9
      assert_in_delta row.cost_share, 0.04 / 0.24, 1.0e-9
      assert row.quote_fill_share == 1.0
      # One session: no sd, as for the net pair.
      assert is_nil(row.sd_daily_r_mid) and is_nil(row.sd_daily_r_touch)

      assert [%{n: 1, r_mid: mid, r_net: net, r_touch: touch}] = Sim.session_evidence(version.id)
      assert_in_delta mid, 0.24, 1.0e-9
      assert_in_delta net, 0.2, 1.0e-9
      assert_in_delta touch, 0.15328, 1.0e-9
    end

    # Healthy input: a fill with no quote has no slippage or spread to add
    # back, so all three bases agree apart from commission at the touch.
    test "model-priced fills count as mid on every basis" do
      strategy = strategy_fixture()
      version = version_fixture(strategy, %{version: 1})

      candidate_run_fixture(version, %{
        symbol: "COST2",
        exit_price: Decimal.new("6.00"),
        realized_pnl: Decimal.new("100.00"),
        hold_seconds: 3600
      })

      [row] =
        Sim.full_universe_version_metrics()
        |> Enum.filter(&(&1.strategy_version_id == version.id))

      assert_in_delta row.mean_daily_r_mid, 0.2, 1.0e-9
      assert_in_delta row.mean_daily_r_touch, (100 - 3.36) / 500, 1.0e-9
      assert row.cost_share == 0.0
      assert row.quote_fill_share == 0.0
    end

    test "cost_share is nil when there was no edge before costs" do
      strategy = strategy_fixture()
      version = version_fixture(strategy, %{version: 1})

      candidate_run_fixture(version, %{
        symbol: "COST3",
        exit_price: Decimal.new("4.00"),
        realized_pnl: Decimal.new("-100.00"),
        hold_seconds: 3600
      })

      [row] =
        Sim.full_universe_version_metrics()
        |> Enum.filter(&(&1.strategy_version_id == version.id))

      assert is_nil(row.cost_share)
    end

    test "final_score is nil (not a huge number) when capital_hours is near zero" do
      strategy = strategy_fixture()
      version = version_fixture(strategy, %{version: 1})

      candidate_run_fixture(version, %{
        symbol: "CAND6",
        exit_price: Decimal.new("6.00"),
        realized_pnl: Decimal.new("100.00"),
        hold_seconds: 0
      })

      [row] =
        Sim.full_universe_version_metrics()
        |> Enum.filter(&(&1.strategy_version_id == version.id))

      assert Decimal.equal?(row.capital_hours, Decimal.new(0))
      assert is_nil(row.final_score)
    end
  end

  describe "compute_short_risk_at_entry/6" do
    defp d(s), do: Decimal.new(s)

    # Worked by hand: premium + max(20% x spot - OTM, 10% floor), x 100.
    test "an OTM put: 20% of spot less the OTM amount, plus the premium" do
      # 0.20*760 - (760-740) = 132; floor 0.10*740 = 74; (5 + 132) * 100
      assert Decimal.equal?(
               Sim.compute_short_risk_at_entry(d("5.00"), d("740"), "P", d("760"), 100, 1),
               d("13700.00")
             )
    end

    test "an OTM call, scaled by quantity" do
      # 0.20*760 - (780-760) = 132; floor 0.10*760 = 76; (4 + 132) * 100 * 2
      assert Decimal.equal?(
               Sim.compute_short_risk_at_entry(d("4.00"), d("780"), "C", d("760"), 100, 2),
               d("27200.00")
             )
    end

    test "a far-OTM put falls to the 10%-of-strike floor" do
      # 0.20*760 - 160 = -8 < floor 0.10*600 = 60; (0.50 + 60) * 100
      assert Decimal.equal?(
               Sim.compute_short_risk_at_entry(d("0.50"), d("600"), "P", d("760"), 100, 1),
               d("6050.00")
             )
    end

    test "with no spot price the strike stands in for it" do
      # spot = 740, OTM 0: 0.20*740 = 148; (5 + 148) * 100
      assert Decimal.equal?(
               Sim.compute_short_risk_at_entry(d("5.00"), d("740"), "P", nil, 100, 1),
               d("15300.00")
             )
    end

    test "a short version's metrics row is labelled reg_t_margin, a long one premium_at_risk" do
      strategy = strategy_fixture()
      short = version_fixture(strategy, %{version: 1, direction: "short"})
      long = version_fixture(strategy, %{version: 2})

      rows = Map.new(Sim.full_universe_version_metrics(), &{&1.strategy_version_id, &1})

      assert rows[short.id].r_denominator == "reg_t_margin"
      assert rows[short.id].capital_basis == "reg_t_margin"
      assert rows[long.id].r_denominator == "premium_at_risk"
    end
  end

  describe "trade_outcome/1" do
    # Entry 5.00 x 100 x 1 = $500 of premium, so the scratch band is +/-$5.
    defp outcome_run(pnl) do
      %TradingOptionsSim.Sim.SimRun{
        entry_price: Decimal.new("5.00"),
        multiplier: 100,
        realized_pnl: pnl && Decimal.new(pnl),
        sim_fills: [%TradingOptionsSim.Sim.SimFill{kind: "entry", quantity: 1}]
      }
    end

    test "break-even and near-zero results are scratches" do
      for pnl <- ["0", "4.99", "-4.99", "5", "-5"],
          do: assert(Sim.trade_outcome(outcome_run(pnl)) == :scratch, "pnl #{pnl}")
    end

    test "beyond the band is a win or a loss" do
      assert Sim.trade_outcome(outcome_run("5.01")) == :win
      assert Sim.trade_outcome(outcome_run("20")) == :win
      assert Sim.trade_outcome(outcome_run("-5.01")) == :loss
    end

    test "the band scales with quantity" do
      run = %{
        outcome_run("8")
        | sim_fills: [%TradingOptionsSim.Sim.SimFill{kind: "entry", quantity: 2}]
      }

      assert Sim.trade_outcome(run) == :scratch
    end

    test "no realized P&L counts as a loss" do
      assert Sim.trade_outcome(outcome_run(nil)) == :loss
    end
  end

  describe "today_stats_for_version/1" do
    test "returns nil when nothing has closed today" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      assert Sim.today_stats_for_version(version) == nil
    end

    # An entry filled today on a still-open position is a fill today:
    # the strip must show it rather than "No fills yet today".
    test "counts today's entry fill on a still-open position" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      {:ok, run} =
        Sim.open_sim_run(version, %{
          symbol: "TODAYOPEN1",
          expiry: "20271231",
          strike: Decimal.new("150.00"),
          right: "C",
          multiplier: 100,
          direction: "long"
        })

      now = DateTime.utc_now()

      {:ok, _} =
        Sim.record_entry_fill(
          run,
          %{action: "buy", quantity: 1, fill_price: Decimal.new("5.00"), filled_at: now},
          %{entry_at: now, entry_price: Decimal.new("5.00")}
        )

      stats = Sim.today_stats_for_version(version)

      assert stats.fill_count == 1
      assert stats.n_trades == 0
      assert Decimal.equal?(stats.realized_pnl_gross, Decimal.new(0))
    end

    test "counts buys, sells, scratches and open positions" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)
      now = DateTime.utc_now()

      open_run = fn symbol ->
        {:ok, run} =
          Sim.open_sim_run(version, %{
            symbol: symbol,
            expiry: "20271231",
            strike: Decimal.new("150.00"),
            right: "C",
            multiplier: 100,
            direction: "long"
          })

        {:ok, {_fill, run}} =
          Sim.record_entry_fill(
            run,
            %{action: "buy", quantity: 1, fill_price: Decimal.new("5.00"), filled_at: now},
            %{entry_at: now, entry_price: Decimal.new("5.00")}
          )

        run
      end

      close = fn run, price, pnl ->
        {:ok, _} =
          Sim.record_exit_fill(
            run,
            %{action: "sell", quantity: 1, fill_price: Decimal.new(price), filled_at: now},
            %{
              exit_at: now,
              exit_price: Decimal.new(price),
              exit_reason: "rule_exit",
              realized_pnl: Decimal.new(pnl)
            }
          )
      end

      close.(open_run.("STRIP1"), "5.00", "0")
      close.(open_run.("STRIP2"), "5.20", "20")
      _still_open = open_run.("STRIP3")

      stats = Sim.today_stats_for_version(version)

      assert stats.n_trades == 2
      assert {stats.n_wins, stats.n_scratch, stats.n_losses} == {1, 1, 0}
      assert {stats.buy_fills, stats.sell_fills, stats.fill_count} == {3, 2, 5}
      assert stats.open_positions == 1
    end

    test "aggregates today's closed runs" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      closed_run_fixture(version, %{symbol: "TODAYSTATS1"})

      stats = Sim.today_stats_for_version(version)

      assert stats.n_trades == 1
      assert stats.n_wins == 1
      assert stats.n_losses == 0
      assert stats.fill_count == 2
      assert Decimal.equal?(stats.realized_pnl_gross, Decimal.new("100.00"))
      assert Decimal.equal?(stats.realized_pnl_net, Decimal.new("96.64"))
    end

    test "does not count a run closed before today" do
      strategy = strategy_fixture()
      version = version_fixture(strategy)

      run = closed_run_fixture(version, %{symbol: "TODAYSTATS2"})
      yesterday = DateTime.add(DateTime.utc_now(), -1, :day)

      {:ok, _run} =
        Sim.get_sim_run!(run.id)
        |> Ecto.Changeset.change(exit_at: yesterday)
        |> Repo.update()

      # Its fills happened yesterday too, or they'd count as today's.
      Repo.update_all(
        Ecto.Query.where(TradingOptionsSim.Sim.SimFill, sim_run_id: ^run.id),
        set: [filled_at: yesterday]
      )

      assert Sim.today_stats_for_version(version) == nil
    end
  end
end
