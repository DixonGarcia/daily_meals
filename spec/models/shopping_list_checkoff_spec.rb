require "rails_helper"

RSpec.describe ShoppingListCheckoff, type: :model do
  let!(:chicken) { Ingredient.create!(name: "Pechuga de pollo", supermarket_section: "Carnicería") }
  let!(:potato) { Ingredient.create!(name: "Papa", supermarket_section: "Verdulería") }

  describe "associations" do
    it "belongs to an ingredient" do
      association = described_class.reflect_on_association(:ingredient)
      expect(association.macro).to eq(:belongs_to)
    end

    it "is destroyed when its ingredient is destroyed" do
      described_class.create!(
        week_key: "2026-W50",
        ingredient: chicken,
        checked: true,
        client_updated_at: Time.current
      )

      expect { chicken.destroy! }.to change(described_class, :count).by(-1)
    end
  end

  describe "validations" do
    it "is valid with a valid ISO week key, ingredient, checked flag, and client_updated_at" do
      record = described_class.new(
        week_key: "2026-W50",
        ingredient: chicken,
        checked: true,
        client_updated_at: Time.current
      )

      expect(record).to be_valid
    end

    it "rejects blank or malformed ISO week keys" do
      [ "", "2026-W00", "2026-W54", "2025-W53", "invalid" ].each do |bad_key|
        record = described_class.new(
          week_key: bad_key,
          ingredient: chicken,
          checked: true,
          client_updated_at: Time.current
        )
        expect(record).not_to be_valid, "Expected #{bad_key.inspect} to be invalid"
        expect(record.errors[:week_key]).to be_present
      end
    end

    it "enforces uniqueness of ingredient_id scoped to week_key" do
      described_class.create!(
        week_key: "2026-W50",
        ingredient: chicken,
        checked: true,
        client_updated_at: Time.current
      )

      duplicate = described_class.new(
        week_key: "2026-W50",
        ingredient: chicken,
        checked: false,
        client_updated_at: Time.current
      )
      expect(duplicate).not_to be_valid

      other_week = described_class.new(
        week_key: "2026-W51",
        ingredient: chicken,
        checked: true,
        client_updated_at: Time.current
      )
      expect(other_week).to be_valid
    end

    it "requires client_updated_at" do
      record = described_class.new(
        week_key: "2026-W50",
        ingredient: chicken,
        checked: true,
        client_updated_at: nil
      )

      expect(record).not_to be_valid
      expect(record.errors[:client_updated_at]).to be_present
    end
  end

  describe "scopes and serialization helpers" do
    let(:t1) { Time.utc(2026, 12, 8, 12, 0, 0) }
    let(:t2) { Time.utc(2026, 12, 8, 12, 5, 0) }

    before do
      described_class.create!(week_key: "2026-W50", ingredient: chicken, checked: true, client_updated_at: t1)
      described_class.create!(week_key: "2026-W50", ingredient: potato, checked: false, client_updated_at: t2)
      described_class.create!(week_key: "2026-W49", ingredient: chicken, checked: true, client_updated_at: t1)
    end

    it "filters by week_key and checked status" do
      expect(described_class.for_week("2026-W50").count).to eq(2)
      expect(described_class.for_week("2026-W50").checked_only.pluck(:ingredient_id)).to eq([ chicken.id ])
    end

    it "serializes week checkoffs keyed by ing-<id> with ISO8601 timestamps" do
      serialized = described_class.serialized_for_week("2026-W50")

      expect(serialized).to eq(
        "ing-#{chicken.id}" => { checked: true, client_updated_at: t1.iso8601(3) },
        "ing-#{potato.id}" => { checked: false, client_updated_at: t2.iso8601(3) }
      )
    end

    it "produces a deterministic etag key that changes when rows change" do
      key_before = described_class.etag_key_for_week("2026-W50")
      expect(key_before).to be_present

      described_class.find_by!(week_key: "2026-W50", ingredient: potato).update!(
        checked: true,
        client_updated_at: t2 + 10.seconds
      )

      key_after = described_class.etag_key_for_week("2026-W50")
      expect(key_after).not_to eq(key_before)
    end

    it "returns matching checkoffs and weak etag from snapshot_for_week in one query" do
      snapshot = described_class.snapshot_for_week("2026-W50")

      expect(snapshot[:checkoffs]).to eq(described_class.serialized_for_week("2026-W50"))
      expect(snapshot[:etag]).to eq(described_class.etag_for_week("2026-W50"))
    end

    it "changes etag when checked state flips even if updated_at and client_updated_at are unchanged" do
      record = described_class.find_by!(week_key: "2026-W50", ingredient: potato)
      etag_before = described_class.etag_for_week("2026-W50")

      record.update_columns(checked: true) # rubocop:disable Rails/SkipsModelValidations
      etag_after = described_class.etag_for_week("2026-W50")

      expect(etag_after).not_to eq(etag_before)
    end
  end
end
