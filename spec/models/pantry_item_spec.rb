require "rails_helper"

RSpec.describe PantryItem, type: :model do
  include ActiveSupport::Testing::TimeHelpers

  describe "validations" do
    it "is valid with a Spanish name and default stock_status" do
      item = described_class.new(name: "Sobras de pasta")
      expect(item).to be_valid
      expect(item.stock_status).to eq("in_stock")
    end

    it "requires name and enforces case-insensitive uniqueness" do
      described_class.create!(name: "Salsa preparada")
      duplicate = described_class.new(name: "  salsa PREPARADA ")

      expect(duplicate).not_to be_valid
      expect(duplicate.errors[:name]).to be_present
    end

    it "validates stock_status inclusion" do
      item = described_class.new(name: "Sobras de arroz", stock_status: "invalid")
      expect(item).not_to be_valid
      expect(item.errors[:stock_status]).to be_present
    end

    it "enforces length limits on name, stock_quantity, and notes" do
      item = described_class.new(
        name: "a" * 121,
        stock_quantity: "b" * 121,
        notes: "c" * 251
      )

      expect(item).not_to be_valid
      expect(item.errors[:name]).to be_present
      expect(item.errors[:stock_quantity]).to be_present
      expect(item.errors[:notes]).to be_present
    end
  end

  describe "scopes and freshness helpers (Caracas time zone)" do
    it "flags items older than 7 days in stock or low as stale_perishable?" do
      travel_to Time.zone.local(2026, 12, 9, 12, 0, 0) do
        fresh = described_class.create!(name: "Sobras de pasta", stock_status: "in_stock", stock_updated_at: 2.days.ago)
        stale_in = described_class.create!(name: "Salsa boloñesa", stock_status: "in_stock", stock_updated_at: 8.days.ago)
        stale_low = described_class.create!(name: "Pollo horneado", stock_status: "low", stock_updated_at: 9.days.ago)
        out = described_class.create!(name: "Arepa asada", stock_status: "out_of_stock", stock_updated_at: 10.days.ago)

        expect(fresh.stale_perishable?).to be(false)
        expect(stale_in.stale_perishable?).to be(true)
        expect(stale_low.stale_perishable?).to be(true)
        expect(out.stale_perishable?).to be(false)

        expect(described_class.in_pantry).to contain_exactly(fresh, stale_in, stale_low)
        expect(described_class.stale_perishables).to contain_exactly(stale_in, stale_low)
        expect(stale_in.stock_age_days).to eq(8)
        expect(described_class.ordered_for_pantry.in_pantry.to_a).to eq([ stale_low, stale_in, fresh ])
      end
    end
  end

  describe "#update_stock!" do
    it "updates status, preserves omitted quantity/notes, and clears quantity on out_of_stock" do
      travel_to Time.zone.local(2026, 12, 9, 14, 0, 0) do
        item = described_class.create!(
          name: "Sobras de pasta",
          stock_status: "in_stock",
          stock_quantity: "2 porciones",
          notes: "En tupper rojo",
          stock_updated_at: 8.days.ago
        )

        item.update_stock!(status: "low")
        expect(item.reload.stock_status).to eq("low")
        expect(item.stock_quantity).to eq("2 porciones")
        expect(item.notes).to eq("En tupper rojo")
        expect(item.stock_updated_at).to eq(Time.current)
        expect(item.stale_perishable?).to be(false)

        item.update_stock!(status: "out_of_stock")
        expect(item.reload.stock_status).to eq("out_of_stock")
        expect(item.stock_quantity).to be_nil
      end
    end
  end

  describe ".find_or_create_normalized!" do
    it "finds existing item case-insensitively or creates a new one without touching Ingredient" do
      existing = described_class.create!(name: "Salsa de ajo preparada", stock_status: "out_of_stock")

      expect {
        found = described_class.find_or_create_normalized!(name: "  salsa DE ajo preparada ")
        expect(found.id).to eq(existing.id)
      }.not_to change(described_class, :count)

      expect {
        created = described_class.find_or_create_normalized!(
          name: "Sobras de carne mechada",
          stock_status: "in_stock",
          stock_quantity: "1 taza",
          notes: "Del domingo"
        )
        expect(created.name).to eq("Sobras de carne mechada")
        expect(created.stock_quantity).to eq("1 taza")
        expect(created.notes).to eq("Del domingo")
      }.to change(described_class, :count).by(1).and change(Ingredient, :count).by(0)
    end

    it "recovers cleanly if a concurrent insert raises RecordInvalid on uniqueness" do
      existing = described_class.create!(name: "Sopa de pollo", stock_status: "in_stock")
      allow(described_class).to receive(:where).and_call_original
      calls = 0
      allow(described_class).to receive(:where).with("LOWER(name) = ?", "sopa de pollo") do |*args|
        calls += 1
        calls == 1 ? described_class.none : described_class.unscoped.where(*args)
      end

      found = described_class.find_or_create_normalized!(name: "Sopa de pollo")
      expect(found.id).to eq(existing.id)
    end
  end
end
