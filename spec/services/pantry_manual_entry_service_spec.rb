require "rails_helper"

RSpec.describe PantryManualEntryService do
  include ActiveSupport::Testing::TimeHelpers

  let!(:chicken) do
    Ingredient.create!(
      name: "Pechuga de pollo",
      supermarket_section: "Carnicería",
      pantry_staple: false,
      stock_status: "out_of_stock"
    )
  end

  let!(:rice) do
    Ingredient.create!(
      name: "Arroz blanco",
      supermarket_section: "Víveres",
      pantry_staple: true,
      stock_status: "out_of_stock"
    )
  end

  describe "#call!" do
    it "adds an existing fresh ingredient with status, quantity, and Caracas timestamp" do
      travel_to Time.zone.local(2026, 12, 7, 14, 30, 0) do
        ingredient = described_class.new(
          mode: "existing",
          ingredient_id: chicken.id,
          stock_status: "in_stock",
          stock_quantity: "1 kg"
        ).call!

        expect(ingredient.id).to eq(chicken.id)
        expect(ingredient.reload.stock_status).to eq("in_stock")
        expect(ingredient.stock_quantity).to eq("1 kg")
        expect(ingredient.stock_updated_at).to eq(Time.current)
      end
    end

    it "clears stock_quantity for existing pantry staples per FEAT-19 rule" do
      ingredient = described_class.new(
        mode: "existing",
        ingredient_id: rice.id,
        stock_status: "in_stock",
        stock_quantity: "2 kg"
      ).call!

      expect(ingredient.reload.stock_status).to eq("in_stock")
      expect(ingredient.stock_quantity).to be_nil
    end

    it "creates a new fresh ingredient with section, status, and optional quantity" do
      expect {
        ingredient = described_class.new(
          mode: "new",
          name: "Aguacate criollo",
          supermarket_section: "Verdulería",
          pantry_staple: false,
          stock_status: "low",
          stock_quantity: "2 unidades"
        ).call!

        expect(ingredient.name).to eq("Aguacate criollo")
        expect(ingredient.supermarket_section).to eq("Verdulería")
        expect(ingredient.pantry_staple?).to be(false)
        expect(ingredient.stock_status).to eq("low")
        expect(ingredient.stock_quantity).to eq("2 unidades")
      }.to change(Ingredient, :count).by(1)
    end

    it "creates a new pantry staple and ignores stock_quantity" do
      ingredient = described_class.new(
        mode: "new",
        name: "Avena en hojuelas",
        supermarket_section: "Víveres",
        pantry_staple: true,
        stock_status: "in_stock",
        stock_quantity: "500 g"
      ).call!

      expect(ingredient.pantry_staple?).to be(true)
      expect(ingredient.stock_status).to eq("in_stock")
      expect(ingredient.stock_quantity).to be_nil
    end

    it "deduplicates case-insensitively when creating a new ingredient that already exists" do
      expect {
        ingredient = described_class.new(
          mode: "new",
          name: "  pechuga DE pollo ",
          supermarket_section: "Carnicería",
          pantry_staple: false,
          stock_status: "in_stock",
          stock_quantity: "800 g"
        ).call!

        expect(ingredient.id).to eq(chicken.id)
        expect(ingredient.reload.stock_status).to eq("in_stock")
        expect(ingredient.stock_quantity).to eq("800 g")
      }.not_to change(Ingredient, :count)
    end

    it "raises ValidationError when mode is invalid" do
      expect {
        described_class.new(
          mode: "invalid_mode",
          ingredient_id: chicken.id,
          stock_status: "in_stock"
        ).call!
      }.to raise_error(PantryManualEntryService::ValidationError, I18n.t("pantry.manual_entry.invalid_mode"))
    end

    it "recovers gracefully when concurrent creation triggers ActiveRecord::RecordNotUnique" do
      allow(Ingredient).to receive(:create!).and_raise(ActiveRecord::RecordNotUnique, "duplicate key")
      allow(Ingredient).to receive(:where).and_call_original
      first_lookup = true
      allow(Ingredient).to receive(:where).with("LOWER(name) = ?", "pechuga de pollo").and_wrap_original do |original, *args|
        if first_lookup
          first_lookup = false
          Ingredient.none
        else
          original.call(*args)
        end
      end

      ingredient = described_class.new(
        mode: "new",
        name: "Pechuga de pollo",
        supermarket_section: "Carnicería",
        pantry_staple: false,
        stock_status: "in_stock",
        stock_quantity: "500 g"
      ).call!

      expect(ingredient.id).to eq(chicken.id)
      expect(ingredient.reload.stock_status).to eq("in_stock")
      expect(ingredient.stock_quantity).to eq("500 g")
    end

    it "raises ValidationError when stock_status is not in_stock or low" do
      expect {
        described_class.new(
          mode: "existing",
          ingredient_id: chicken.id,
          stock_status: "out_of_stock"
        ).call!
      }.to raise_error(PantryManualEntryService::ValidationError, I18n.t("pantry.manual_entry.invalid_status"))
    end

    it "raises ValidationError when existing ingredient_id is missing or unknown" do
      expect {
        described_class.new(
          mode: "existing",
          ingredient_id: nil,
          stock_status: "in_stock"
        ).call!
      }.to raise_error(PantryManualEntryService::ValidationError, I18n.t("pantry.manual_entry.ingredient_required"))

      expect {
        described_class.new(
          mode: "existing",
          ingredient_id: 999_999,
          stock_status: "in_stock"
        ).call!
      }.to raise_error(PantryManualEntryService::ValidationError, I18n.t("pantry.manual_entry.ingredient_required"))
    end

    it "raises ValidationError when new ingredient name or supermarket_section is invalid" do
      expect {
        described_class.new(
          mode: "new",
          name: "   ",
          supermarket_section: "Verdulería",
          stock_status: "in_stock"
        ).call!
      }.to raise_error(PantryManualEntryService::ValidationError, I18n.t("pantry.manual_entry.name_required"))

      expect {
        described_class.new(
          mode: "new",
          name: "Lechosa",
          supermarket_section: "Sección Inventada",
          stock_status: "in_stock"
        ).call!
      }.to raise_error(PantryManualEntryService::ValidationError, I18n.t("pantry.manual_entry.invalid_section"))
    end

    it "raises ActiveRecord::RecordInvalid when stock_quantity exceeds 120 characters" do
      expect {
        described_class.new(
          mode: "existing",
          ingredient_id: chicken.id,
          stock_status: "in_stock",
          stock_quantity: "a" * 121
        ).call!
      }.to raise_error(ActiveRecord::RecordInvalid)
    end
  end
end
