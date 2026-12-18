require "rails_helper"

RSpec.describe HouseholdSetting, type: :model do
  describe "validations" do
    it "is valid with servings_multiplier between 1 and 10" do
      setting = described_class.new(servings_multiplier: 2, diet_guidelines: "Plan 2172 kcal Venezuela")
      expect(setting).to be_valid
    end

    it "is invalid when servings_multiplier is outside 1..10" do
      expect(described_class.new(servings_multiplier: 0)).not_to be_valid
      expect(described_class.new(servings_multiplier: 11)).not_to be_valid
      expect(described_class.new(servings_multiplier: nil)).not_to be_valid
    end

    it "is invalid when auto_plan_enabled is nil" do
      expect(described_class.new(servings_multiplier: 2, auto_plan_enabled: nil)).not_to be_valid
    end

    it "defaults pantry_auto_apply_enabled to true and rejects nil" do
      setting = described_class.new(servings_multiplier: 2)
      expect(setting.pantry_auto_apply_enabled?).to be(true)
      expect(described_class.new(servings_multiplier: 2, pantry_auto_apply_enabled: nil)).not_to be_valid
    end
  end

  describe ".current_or_default" do
    it "returns an unsaved default with pantry_auto_apply_enabled true without writing to the DB" do
      expect {
        setting = described_class.current_or_default
        expect(setting.pantry_auto_apply_enabled?).to be(true)
      }.not_to change(described_class, :count)
    end
  end

  describe ".current" do
    it "creates and returns a default singleton record when none exists" do
      expect { described_class.current }.to change(described_class, :count).by(1)
      setting = described_class.current
      expect(setting.servings_multiplier).to eq(2)
      expect(setting.diet_guidelines).to eq("")
      expect(setting.guidelines_present?).to be(false)
    end

    it "reuses the existing record on subsequent calls" do
      existing = described_class.create!(servings_multiplier: 3, diet_guidelines: "Meal prep en 2 tandas")
      expect(described_class.current).to eq(existing)
      expect(existing.guidelines_present?).to be(true)
    end
  end

  describe "#append_diet_guideline! and #includes_guideline?" do
    it "appends prefixed lines idempotently and detects duplicates accent-insensitively" do
      setting = described_class.create!(servings_multiplier: 2, diet_guidelines: "Plan 2172 kcal")

      expect(setting.append_diet_guideline!(kind: "allergy", text: "camarón")).to be(true)
      expect(setting.reload.diet_guidelines).to eq("Plan 2172 kcal\nAlergia: camarón")

      expect(setting.includes_guideline?(kind: "allergy", text: "CAMARON")).to be(true)
      expect(setting.append_diet_guideline!(kind: "allergy", text: "camaron")).to be(false)

      expect(setting.append_diet_guideline!(kind: "preparation", text: "el pescado solo al horno")).to be(true)
      expect(setting.reload.diet_guideline_lines).to eq([
        "Plan 2172 kcal",
        "Alergia: camarón",
        "Preparación: el pescado solo al horno"
      ])
    end

    it "collapses embedded newlines and detects allergies inside comma/conjunction lists" do
      setting = described_class.create!(servings_multiplier: 2, diet_guidelines: "Alergia: camarón, maní y nueces")

      expect(setting.includes_guideline?(kind: "allergy", text: "camarón")).to be(true)
      expect(setting.includes_guideline?(kind: "allergy", text: "al maní")).to be(true)
      expect(setting.includes_guideline?(kind: "allergy", text: "almendras")).to be(false)

      expect(setting.append_diet_guideline!(kind: "preparation", text: "el pescado\nsolo al horno")).to be(true)
      expect(setting.reload.diet_guideline_lines).to include("Preparación: el pescado solo al horno")
    end
  end
end
