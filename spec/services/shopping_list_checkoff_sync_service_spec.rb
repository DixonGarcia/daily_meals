require "rails_helper"

RSpec.describe ShoppingListCheckoffSyncService do
  include ActiveSupport::Testing::TimeHelpers

  let!(:chicken) { Ingredient.create!(name: "Pechuga de pollo", supermarket_section: "Carnicería") }
  let!(:potato) { Ingredient.create!(name: "Papa", supermarket_section: "Verdulería") }

  let(:now) { Time.utc(2026, 12, 8, 15, 0, 0) }

  before { travel_to now }
  after { travel_back }

  describe "#call!" do
    it "raises ValidationError when week_key is invalid" do
      service = described_class.new(week_key: "bad-week", changes: [])

      expect { service.call! }.to raise_error(ShoppingListCheckoffSyncService::ValidationError)
    end

    it "raises ValidationError when changes exceed MAX_CHANGES_PER_SYNC" do
      oversized = Array.new(described_class::MAX_CHANGES_PER_SYNC + 1) do
        { ingredient_id: chicken.id, checked: true, client_updated_at: now.iso8601(3) }
      end

      service = described_class.new(week_key: "2026-W50", changes: oversized)

      expect { service.call! }.to raise_error(ShoppingListCheckoffSyncService::ValidationError)
    end

    it "creates new check-off records atomically and returns serialized week state" do
      result = described_class.new(
        week_key: "2026-W50",
        changes: [
          { ingredient_id: chicken.id, checked: true, client_updated_at: (now - 10.seconds).iso8601(3) },
          { ingredient_id: potato.id, checked: false, client_updated_at: (now - 5.seconds).iso8601(3) }
        ]
      ).call!

      expect(result[:week_key]).to eq("2026-W50")
      expect(result[:applied_count]).to eq(2)
      expect(result[:stale_count]).to eq(0)
      expect(result[:checkoffs]["ing-#{chicken.id}"][:checked]).to be(true)
      expect(result[:checkoffs]["ing-#{potato.id}"][:checked]).to be(false)
      expect(ShoppingListCheckoff.for_week("2026-W50").count).to eq(2)
    end

    it "resolves conflicts via Last-Write-Wins (LWW) using client_updated_at" do
      existing = ShoppingListCheckoff.create!(
        week_key: "2026-W50",
        ingredient: chicken,
        checked: true,
        client_updated_at: now - 30.seconds
      )

      # Stale write from an offline phone (older timestamp) is ignored
      stale_result = described_class.new(
        week_key: "2026-W50",
        changes: [
          { ingredient_id: chicken.id, checked: false, client_updated_at: (now - 60.seconds).iso8601(3) }
        ]
      ).call!

      expect(stale_result[:applied_count]).to eq(0)
      expect(stale_result[:stale_count]).to eq(1)
      expect(existing.reload.checked).to be(true)

      # Newer write overwrites cleanly
      newer_ts = now - 5.seconds
      newer_result = described_class.new(
        week_key: "2026-W50",
        changes: [
          { ingredient_id: chicken.id, checked: false, client_updated_at: newer_ts.iso8601(3) }
        ]
      ).call!

      expect(newer_result[:applied_count]).to eq(1)
      expect(newer_result[:stale_count]).to eq(0)
      expect(existing.reload.checked).to be(false)
      expect(existing.client_updated_at).to be_within(0.01.seconds).of(newer_ts)
    end

    it "clamps far-future client_updated_at timestamps to server Time.current" do
      far_future = now + 2.hours

      described_class.new(
        week_key: "2026-W50",
        changes: [
          { ingredient_id: chicken.id, checked: true, client_updated_at: far_future.iso8601(3) }
        ]
      ).call!

      record = ShoppingListCheckoff.find_by!(week_key: "2026-W50", ingredient: chicken)
      expect(record.client_updated_at).to be_within(1.second).of(now)
    end

    it "deduplicates multiple changes for the same ingredient keeping the latest timestamp" do
      result = described_class.new(
        week_key: "2026-W50",
        changes: [
          { ingredient_id: chicken.id, checked: true, client_updated_at: (now - 20.seconds).iso8601(3) },
          { ingredient_id: chicken.id, checked: false, client_updated_at: (now - 10.seconds).iso8601(3) },
          { ingredient_id: chicken.id, checked: true, client_updated_at: (now - 30.seconds).iso8601(3) }
        ]
      ).call!

      expect(result[:applied_count]).to eq(1)
      expect(ShoppingListCheckoff.find_by!(week_key: "2026-W50", ingredient: chicken).checked).to be(false)
    end

    it "gracefully ignores unknown or deleted ingredient IDs while applying valid ones" do
      result = described_class.new(
        week_key: "2026-W50",
        changes: [
          { ingredient_id: 999_999, checked: true, client_updated_at: now.iso8601(3) },
          { ingredient_id: chicken.id, checked: true, client_updated_at: now.iso8601(3) }
        ]
      ).call!

      expect(result[:applied_count]).to eq(1)
      expect(ShoppingListCheckoff.for_week("2026-W50").pluck(:ingredient_id)).to eq([ chicken.id ])
    end

    it "keeps check-offs isolated per ISO week key" do
      described_class.new(
        week_key: "2026-W49",
        changes: [ { ingredient_id: chicken.id, checked: true, client_updated_at: now.iso8601(3) } ]
      ).call!

      result_w50 = described_class.new(
        week_key: "2026-W50",
        changes: [ { ingredient_id: chicken.id, checked: false, client_updated_at: now.iso8601(3) } ]
      ).call!

      expect(ShoppingListCheckoff.find_by!(week_key: "2026-W49", ingredient: chicken).checked).to be(true)
      expect(result_w50[:checkoffs]["ing-#{chicken.id}"][:checked]).to be(false)
    end

    it "recovers from a concurrent insert raising ActiveRecord::RecordInvalid (:taken) using LWW" do
      raced_record = ShoppingListCheckoff.create!(
        week_key: "2026-W50",
        ingredient: chicken,
        checked: true,
        client_updated_at: now - 30.seconds
      )

      # Simulate existing_by_id missing the row that another transaction committed right before create!
      first_call = true
      allow(ShoppingListCheckoff).to receive(:for_week).and_wrap_original do |original, *args|
        if first_call
          first_call = false
          ShoppingListCheckoff.none
        else
          original.call(*args)
        end
      end

      result = described_class.new(
        week_key: "2026-W50",
        changes: [
          { ingredient_id: chicken.id, checked: false, client_updated_at: (now - 5.seconds).iso8601(3) }
        ]
      ).call!

      expect(result[:applied_count]).to eq(1)
      expect(result[:stale_count]).to eq(0)
      expect(raced_record.reload.checked).to be(false)
      expect(result[:checkoffs]["ing-#{chicken.id}"][:checked]).to be(false)
    end

    it "recovers from a concurrent insert raising ActiveRecord::RecordNotUnique using LWW" do
      raced_record = ShoppingListCheckoff.create!(
        week_key: "2026-W50",
        ingredient: chicken,
        checked: true,
        client_updated_at: now - 5.seconds
      )

      first_call = true
      allow(ShoppingListCheckoff).to receive(:for_week).and_wrap_original do |original, *args|
        if first_call
          first_call = false
          ShoppingListCheckoff.none
        else
          original.call(*args)
        end
      end
      allow(ShoppingListCheckoff).to receive(:create!).and_raise(ActiveRecord::RecordNotUnique, "duplicate key")

      result = described_class.new(
        week_key: "2026-W50",
        changes: [
          { ingredient_id: chicken.id, checked: false, client_updated_at: (now - 30.seconds).iso8601(3) }
        ]
      ).call!

      expect(result[:applied_count]).to eq(0)
      expect(result[:stale_count]).to eq(1)
      expect(raced_record.reload.checked).to be(true)
    end

    it "gracefully ignores ActiveRecord::InvalidForeignKey when an ingredient is deleted mid-sync" do
      allow(ShoppingListCheckoff).to receive(:create!).and_wrap_original do |original, **attrs|
        raise ActiveRecord::InvalidForeignKey, "fk_violation" if attrs[:ingredient_id] == chicken.id

        original.call(**attrs)
      end

      result = described_class.new(
        week_key: "2026-W50",
        changes: [
          { ingredient_id: chicken.id, checked: true, client_updated_at: now.iso8601(3) },
          { ingredient_id: potato.id, checked: true, client_updated_at: now.iso8601(3) }
        ]
      ).call!

      expect(result[:applied_count]).to eq(1)
      expect(result[:stale_count]).to eq(1)
      expect(ShoppingListCheckoff.for_week("2026-W50").pluck(:ingredient_id)).to eq([ potato.id ])
    end
  end
end
