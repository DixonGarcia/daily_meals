require "rails_helper"

RSpec.describe MealPlan, type: :model do
  let(:dish_1) { Dish.create!(name: "Carne molida con papas", category: "Lunch") }
  let(:dish_2) { Dish.create!(name: "Pasta boloñesa", category: "Dinner") }
  let(:monday) { Date.new(2026, 11, 30) }

  describe "validations" do
    it "is valid with a date and optional dishes" do
      expect(described_class.new(date: monday, lunch_dish: dish_1, dinner_dish: dish_2)).to be_valid
      expect(described_class.new(date: monday + 1, lunch_dish: nil, dinner_dish: nil)).to be_valid
    end

    it "is invalid without a date" do
      expect(described_class.new(date: nil, lunch_dish: dish_1)).not_to be_valid
    end

    it "enforces uniqueness of date" do
      described_class.create!(date: monday, lunch_dish: dish_1)
      duplicate = described_class.new(date: monday, dinner_dish: dish_2)
      expect(duplicate).not_to be_valid
    end
  end

  describe "associations and referential integrity" do
    it "belongs to lunch_dish and dinner_dish optionally" do
      lunch_assoc = described_class.reflect_on_association(:lunch_dish)
      expect(lunch_assoc.macro).to eq(:belongs_to)
      expect(lunch_assoc.options[:class_name]).to eq("Dish")
      expect(lunch_assoc.options[:optional]).to be_truthy

      dinner_assoc = described_class.reflect_on_association(:dinner_dish)
      expect(dinner_assoc.macro).to eq(:belongs_to)
      expect(dinner_assoc.options[:class_name]).to eq("Dish")
      expect(dinner_assoc.options[:optional]).to be_truthy
    end

    it "nullifies dish references when a scheduled dish is destroyed" do
      plan = described_class.create!(date: monday, lunch_dish: dish_1, dinner_dish: dish_2)
      dish_1.destroy!
      expect(plan.reload.lunch_dish_id).to be_nil
      expect(plan.dinner_dish_id).to eq(dish_2.id)
    end
  end

  describe "#day_of_week" do
    it "derives the canonical English weekday name from date" do
      expect(described_class.new(date: Date.new(2026, 11, 30)).day_of_week).to eq("Monday")
      expect(described_class.new(date: Date.new(2026, 12, 6)).day_of_week).to eq("Sunday")
    end
  end

  describe ".for_week and .save_week!" do
    let(:week) { PlanningWeek.parse("2026-W49") }

    it "returns a 7-day hash keyed by Date with in-memory defaults for missing dates" do
      described_class.create!(date: monday, lunch_dish: dish_1)
      by_date = described_class.for_week(week)

      expect(by_date.keys).to eq(week.dates)
      expect(by_date[monday]).to be_persisted
      expect(by_date[monday].lunch_dish).to eq(dish_1)
      expect(by_date[monday + 1]).to be_new_record
    end

    it "saves entries by date or weekday atomically and rejects out-of-week dates" do
      ok = described_class.save_week!(week, [
        { date: monday.iso8601, lunch_dish_id: dish_1.id, dinner_dish_id: dish_2.id },
        { day: "Tuesday", lunch_dish_id: dish_2.id, dinner_dish_id: nil }
      ])
      expect(ok).to be(true)
      expect(described_class.find_by!(date: monday).lunch_dish).to eq(dish_1)
      expect(described_class.find_by!(date: monday + 1).lunch_dish).to eq(dish_2)

      bad = described_class.save_week!(week, [
        { date: (monday + 10).iso8601, lunch_dish_id: dish_1.id }
      ])
      expect(bad).to be(false)
    end
  end

  describe ".copy_week!" do
    let(:week_49) { PlanningWeek.parse("2026-W49") }
    let(:week_50) { PlanningWeek.parse("2026-W50") }

    it "copies slots into target week without overwriting already-filled slots" do
      described_class.create!(date: Date.new(2026, 11, 30), lunch_dish: dish_1, dinner_dish: dish_2)
      described_class.create!(date: Date.new(2026, 12, 1), lunch_dish: dish_2)
      described_class.create!(date: Date.new(2026, 12, 7), lunch_dish: dish_2, dinner_dish: nil)

      copied = described_class.copy_week!(from: week_49, to: week_50)

      expect(copied).to eq(2)
      next_mon = described_class.find_by!(date: Date.new(2026, 12, 7))
      expect(next_mon.lunch_dish).to eq(dish_2)
      expect(next_mon.dinner_dish).to eq(dish_2)
      expect(described_class.find_by!(date: Date.new(2026, 12, 8)).lunch_dish).to eq(dish_2)
    end
  end

  describe "#defrost_ingredient_names" do
    it "returns sorted unique ingredient names belonging to Carnicería or Congelados" do
      chicken = Ingredient.create!(name: "Pechuga de pollo", supermarket_section: "Carnicería")
      frozen_peas = Ingredient.create!(name: "Guisantes congelados", supermarket_section: "Congelados")
      broccoli = Ingredient.create!(name: "Brócoli", supermarket_section: "Verdulería")

      DishIngredient.create!(dish: dish_1, ingredient: chicken, suggested_quantity: "90g")
      DishIngredient.create!(dish: dish_1, ingredient: broccoli, suggested_quantity: "200g")
      DishIngredient.create!(dish: dish_2, ingredient: chicken, suggested_quantity: "90g")
      DishIngredient.create!(dish: dish_2, ingredient: frozen_peas, suggested_quantity: "150g")

      plan = described_class.create!(date: monday + 3, lunch_dish: dish_1, dinner_dish: dish_2)
      expect(plan.defrost_ingredient_names).to eq([ "Guisantes congelados", "Pechuga de pollo" ])
    end
  end

  describe ".recent_weeks_summary" do
    it "returns chronological summaries of the preceding count weeks and excludes empty or out-of-range weeks" do
      target_week = PlanningWeek.parse("2026-W49") # starts 2026-11-30
      # W46 (3 weeks before — should be excluded when count: 2)
      described_class.create!(date: Date.new(2026, 11, 9), lunch_dish: dish_1)
      # W47 (2 weeks before)
      described_class.create!(date: Date.new(2026, 11, 16), lunch_dish: dish_1, dinner_dish: dish_2)
      # W48 (1 week before)
      described_class.create!(date: Date.new(2026, 11, 24), lunch_dish: dish_2, dinner_dish: nil)
      # W49 (target week itself — should be excluded)
      described_class.create!(date: Date.new(2026, 11, 30), lunch_dish: dish_1)

      summary = described_class.recent_weeks_summary(before: target_week, count: 2)

      expect(summary).to eq([
        {
          week: "2026-W47",
          days: [ { day: "Monday", lunch: dish_1.name, lunch_cooked: true, dinner: dish_2.name, dinner_cooked: true } ]
        },
        {
          week: "2026-W48",
          days: [ { day: "Tuesday", lunch: dish_2.name, lunch_cooked: true, dinner: nil, dinner_cooked: true } ]
        }
      ])
    end

    it "includes lunch_cooked and dinner_cooked flags for skipped slots" do
      target_week = PlanningWeek.parse("2026-W49")
      described_class.create!(
        date: Date.new(2026, 11, 24),
        lunch_dish: dish_1,
        lunch_cooked: false,
        dinner_dish: dish_2,
        dinner_cooked: true
      )

      summary = described_class.recent_weeks_summary(before: target_week, count: 1)

      expect(summary).to eq([
        {
          week: "2026-W48",
          days: [ { day: "Tuesday", lunch: dish_1.name, lunch_cooked: false, dinner: dish_2.name, dinner_cooked: true } ]
        }
      ])
    end

    it "omits weeks with no assigned dishes" do
      target_week = PlanningWeek.parse("2026-W49")
      described_class.create!(date: Date.new(2026, 11, 23), lunch_dish: nil, dinner_dish: nil)

      expect(described_class.recent_weeks_summary(before: target_week, count: 2)).to eq([])
    end
  end

  describe "cooked status flags (FEAT-13)" do
    let(:week_49) { PlanningWeek.parse("2026-W49") }
    let(:week_50) { PlanningWeek.parse("2026-W50") }

    it "defaults lunch_cooked and dinner_cooked to true" do
      plan = described_class.create!(date: monday, lunch_dish: dish_1, dinner_dish: dish_2)
      expect(plan.lunch_cooked?).to be(true)
      expect(plan.dinner_cooked?).to be(true)
    end

    it "returns only cooked assigned dishes from #active_dishes" do
      plan = described_class.create!(
        date: monday,
        lunch_dish: dish_1,
        lunch_cooked: false,
        dinner_dish: dish_2,
        dinner_cooked: true
      )
      expect(plan.active_dishes).to eq([ dish_2 ])
    end

    it "excludes skipped slots from #defrost_ingredient_names" do
      chicken = Ingredient.create!(name: "Pechuga de pollo", supermarket_section: "Carnicería")
      frozen_peas = Ingredient.create!(name: "Guisantes congelados", supermarket_section: "Congelados")
      DishIngredient.create!(dish: dish_1, ingredient: chicken, suggested_quantity: "90g")
      DishIngredient.create!(dish: dish_2, ingredient: frozen_peas, suggested_quantity: "150g")

      plan = described_class.create!(
        date: monday + 1,
        lunch_dish: dish_1,
        lunch_cooked: false,
        dinner_dish: dish_2,
        dinner_cooked: true
      )
      expect(plan.defrost_ingredient_names).to eq([ "Guisantes congelados" ])
    end

    it "saves explicit cooked flags in .save_week! and resets cooked to true when dish changes without explicit flag" do
      plan = described_class.create!(
        date: monday,
        lunch_dish: dish_1,
        lunch_cooked: false,
        dinner_dish: dish_2,
        dinner_cooked: false
      )

      ok = described_class.save_week!(week_49, [
        { date: monday.iso8601, lunch_dish_id: dish_2.id, dinner_dish_id: dish_2.id, dinner_cooked: "0" }
      ])
      expect(ok).to be(true)

      plan.reload
      expect(plan.lunch_dish).to eq(dish_2)
      expect(plan.lunch_cooked?).to be(true)
      expect(plan.dinner_dish).to eq(dish_2)
      expect(plan.dinner_cooked?).to be(false)

      # Clearing a dish resets cooked back to true
      described_class.save_week!(week_49, [
        { date: monday.iso8601, lunch_dish_id: dish_2.id, lunch_cooked: "0", dinner_dish_id: nil, dinner_cooked: "0" }
      ])
      plan.reload
      expect(plan.lunch_cooked?).to be(false)
      expect(plan.dinner_dish).to be_nil
      expect(plan.dinner_cooked?).to be(true)
    end

    it "always sets copied slots to cooked: true in .copy_week! even when target row had false" do
      described_class.create!(date: Date.new(2026, 11, 30), lunch_dish: dish_1, lunch_cooked: false, dinner_dish: dish_2)
      described_class.create!(date: Date.new(2026, 12, 7), lunch_dish: nil, lunch_cooked: false, dinner_dish: nil, dinner_cooked: false)

      copied = described_class.copy_week!(from: week_49, to: week_50)
      expect(copied).to eq(2)

      target = described_class.find_by!(date: Date.new(2026, 12, 7))
      expect(target.lunch_cooked?).to be(true)
      expect(target.dinner_cooked?).to be(true)
    end
  end

  describe "slot exceptions (FEAT-28)" do
    let(:week_49) { PlanningWeek.parse("2026-W49") }
    let(:week_50) { PlanningWeek.parse("2026-W50") }

    it "validates exception kinds and populates default Spanish labels when blank" do
      plan = described_class.create!(date: monday, lunch_exception_kind: "eating_out", dinner_exception_kind: "delivery")
      expect(plan.lunch_exception?).to be(true)
      expect(plan.dinner_exception?).to be(true)
      expect(plan.lunch_exception_label).to eq("Fuera de casa")
      expect(plan.dinner_exception_label).to eq("Pedido")

      invalid = described_class.new(date: monday + 1, lunch_exception_kind: "invalid_kind")
      expect(invalid).not_to be_valid
    end

    it "enforces mutual exclusivity between a slot dish and a slot exception" do
      conflict = described_class.new(date: monday, lunch_dish: dish_1, lunch_exception_kind: "eating_out")
      expect(conflict).not_to be_valid

      label_without_kind = described_class.new(date: monday + 1, dinner_exception_label: "Fuera de casa")
      expect(label_without_kind).not_to be_valid
    end

    it "supports set_slot_exception and clear_slot_exception helpers" do
      plan = described_class.create!(date: monday, lunch_dish: dish_1, dinner_dish: dish_2)
      plan.set_slot_exception("lunch", kind: "eating_out", label: "Almuerzo fuera")
      plan.save!

      expect(plan.lunch_dish_id).to be_nil
      expect(plan.lunch_exception?).to be(true)
      expect(plan.lunch_exception_label).to eq("Almuerzo fuera")
      expect(plan.dinner_dish_id).to eq(dish_2.id)

      plan.clear_slot_exception("lunch")
      plan.save!
      expect(plan.lunch_exception?).to be(false)
      expect(plan.lunch_exception_label).to be_nil
      expect(plan.slot_exception?("invalid")).to be(false)
      expect(plan.slot_exception_label("invalid")).to be_nil
      expect(plan.slot_exception?(nil)).to be(false)
      expect(plan.slot_exception_label(nil)).to be_nil
    end

    it "excludes exception slots from active_dishes and defrost_ingredient_names while counting week as planned" do
      chicken = Ingredient.create!(name: "Pechuga de pollo", supermarket_section: "Carnicería")
      DishIngredient.create!(dish: dish_1, ingredient: chicken, suggested_quantity: "200g")

      plan = described_class.create!(
        date: monday,
        lunch_exception_kind: "eating_out",
        lunch_exception_label: "Fuera de casa",
        dinner_dish: dish_2
      )

      expect(plan.active_dishes).to eq([ dish_2 ])
      expect(plan.defrost_ingredient_names).to eq([])
      expect(described_class.planned_in_week?(week_49)).to be(true)
    end

    it "clears an existing exception when a dish is saved to that slot in .save_week! and preserves exception when blank" do
      plan = described_class.create!(
        date: monday,
        lunch_exception_kind: "eating_out",
        lunch_exception_label: "Fuera de casa",
        dinner_exception_kind: "delivery",
        dinner_exception_label: "Pedido · Pizza"
      )

      ok = described_class.save_week!(week_49, [
        { date: monday.iso8601, lunch_dish_id: dish_1.id, dinner_dish_id: nil }
      ])
      expect(ok).to be(true)

      plan.reload
      expect(plan.lunch_dish).to eq(dish_1)
      expect(plan.lunch_exception?).to be(false)
      expect(plan.dinner_exception?).to be(true)
      expect(plan.dinner_exception_label).to eq("Pedido · Pizza")
    end

    it "preserves target exception slots in .copy_week! unless overwrite is true" do
      described_class.create!(date: Date.new(2026, 11, 30), lunch_dish: dish_1, dinner_dish: dish_2)
      described_class.create!(date: Date.new(2026, 12, 7), lunch_exception_kind: "eating_out", lunch_exception_label: "Fuera de casa")

      copied = described_class.copy_week!(from: week_49, to: week_50, overwrite: false)
      expect(copied).to eq(1)

      target = described_class.find_by!(date: Date.new(2026, 12, 7))
      expect(target.lunch_exception?).to be(true)
      expect(target.lunch_dish_id).to be_nil
      expect(target.dinner_dish).to eq(dish_2)
    end
  end
end
