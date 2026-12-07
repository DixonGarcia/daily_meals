require "rails_helper"

RSpec.describe Agents::PlanValidator do
  let(:target_week) { PlanningWeek.parse_strict("2026-W50") }

  let!(:chicken) do
    Ingredient.create!(
      name: "Pechuga de pollo",
      supermarket_section: "Carnicería",
      stock_status: "in_stock",
      stock_quantity: "500g",
      stock_updated_at: 2.days.ago
    )
  end

  let!(:spinach) do
    Ingredient.create!(
      name: "Espinaca",
      supermarket_section: "Verdulería",
      stock_status: "in_stock",
      stock_quantity: "1 manojo",
      stock_updated_at: 9.days.ago
    )
  end

  let!(:pork) do
    Ingredient.create!(
      name: "Chuleta de cerdo",
      supermarket_section: "Carnicería",
      stock_status: "out_of_stock"
    )
  end

  let!(:dishes) do
    (1..16).map do |i|
      dish = Dish.create!(name: "Plato #{i}", categories: [ "Lunch", "Dinner" ])
      DishIngredient.create!(dish: dish, ingredient: chicken, suggested_quantity: "150g") if i == 1
      DishIngredient.create!(dish: dish, ingredient: spinach, suggested_quantity: "50g") if i == 2
      DishIngredient.create!(dish: dish, ingredient: pork, suggested_quantity: "150g") if i == 16
      dish
    end
  end

  def build_full_week_plan(dish_list)
    MealPlan::DAYS_OF_WEEK.each_with_index.map do |day, idx|
      {
        "day" => day,
        "lunch_dish_id" => dish_list[idx * 2]&.id,
        "dinner_dish_id" => dish_list[(idx * 2) + 1]&.id
      }
    end
  end

  it "validates a complete Mon-Sun plan with pantry usage and defrost alerts" do
    plan = build_full_week_plan(dishes[0, 14])
    result = described_class.new(target_week: target_week).validate(plan)

    expect(result[:valid]).to be true
    expect(result[:errors]).to be_empty
    expect(result[:stats][:planned_slots]).to eq(14)
    expect(result[:stats][:pantry_ingredients_used]).to eq(2)
    expect(result[:stats][:stale_perishables_used]).to eq(1)
    expect(result[:stats][:defrost_days].map { |d| d[:day] }).to include("Monday")
  end

  it "rejects hallucinated dish IDs and missing days" do
    plan = [
      { "day" => "Monday", "lunch_dish_id" => 999_999, "dinner_dish_id" => dishes[0].id }
    ]
    result = described_class.new(target_week: target_week).validate(plan)

    expect(result[:valid]).to be false
    expect(result[:errors].join(" ")).to include("999999")
    expect(result[:errors].join(" ")).to include("Tuesday")
  end

  it "rejects dishes cooked in the last 2 weeks but allows dishes marked as not cooked" do
    # Dish 0 was cooked last week
    MealPlan.create!(
      date: target_week.previous.start_date,
      lunch_dish: dishes[0],
      lunch_cooked: true,
      dinner_dish: dishes[1],
      dinner_cooked: false
    )

    plan = build_full_week_plan(dishes[0, 14])
    result = described_class.new(target_week: target_week).validate(plan)

    expect(result[:valid]).to be false
    expect(result[:errors].join(" ")).to include("Plato 1")
    expect(result[:errors].join(" ")).not_to include("Plato 2")
  end

  it "applies anti-deadlock guard when the catalog has fewer dishes than required slots" do
    # Destroy extra dishes so only 3 remain for 14 slots
    dishes[3..].each(&:destroy!)
    small_dishes = dishes[0, 3]

    plan = MealPlan::DAYS_OF_WEEK.map do |day|
      { "day" => day, "lunch_dish_id" => small_dishes[0].id, "dinner_dish_id" => small_dishes[1].id }
    end

    result = described_class.new(target_week: target_week).validate(plan)
    expect(result[:valid]).to be true
    expect(result[:warnings]).not_to be_empty
    expect(result[:warnings].first).to include("Platos repetidos")
  end

  it "flags explicit negative dietary constraints from HouseholdSetting#diet_guidelines (accent-insensitive)" do
    HouseholdSetting.current.update!(diet_guidelines: "Dieta ligera, sin cerdo y alta en proteína.")

    plan = build_full_week_plan(dishes[0, 13] + [ dishes[15] ])
    result = described_class.new(target_week: target_week).validate(plan)

    expect(result[:valid]).to be false
    expect(result[:errors].join(" ").downcase).to include("cerdo")
  end

  it "deduplicates repeated day entries so slot stats stay accurate" do
    plan = build_full_week_plan(dishes[0, 14])
    plan << { "day" => "Monday", "lunch_dish_id" => dishes[0].id, "dinner_dish_id" => dishes[1].id }

    result = described_class.new(target_week: target_week).validate(plan)
    expect(result[:valid]).to be true
    expect(result[:stats][:planned_slots]).to eq(14)
  end
end
