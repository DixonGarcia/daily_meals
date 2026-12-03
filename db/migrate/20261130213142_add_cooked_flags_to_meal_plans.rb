class AddCookedFlagsToMealPlans < ActiveRecord::Migration[8.0]
  def change
    add_column :meal_plans, :lunch_cooked, :boolean, default: true, null: false
    add_column :meal_plans, :dinner_cooked, :boolean, default: true, null: false
  end
end
