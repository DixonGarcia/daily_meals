class ConvertMealPlansToDatedRows < ActiveRecord::Migration[8.0]
  DAYS_OF_WEEK = %w[Monday Tuesday Wednesday Thursday Friday Saturday Sunday].freeze

  def up
    add_column :meal_plans, :date, :date

    monday = Time.find_zone("Caracas").today.beginning_of_week(:monday)
    DAYS_OF_WEEK.each_with_index do |day, offset|
      target_date = monday + offset
      execute ActiveRecord::Base.sanitize_sql_array([ "UPDATE meal_plans SET date = ? WHERE day_of_week = ?", target_date, day ])
    end

    execute "DELETE FROM meal_plans WHERE date IS NULL"
    change_column_null :meal_plans, :date, false

    remove_index :meal_plans, :day_of_week
    remove_column :meal_plans, :day_of_week, :string
    add_index :meal_plans, :date, unique: true

    remove_foreign_key :meal_plans, column: :lunch_dish_id
    remove_foreign_key :meal_plans, column: :dinner_dish_id
    add_foreign_key :meal_plans, :dishes, column: :lunch_dish_id, on_delete: :nullify
    add_foreign_key :meal_plans, :dishes, column: :dinner_dish_id, on_delete: :nullify
  end

  def down
    remove_foreign_key :meal_plans, column: :lunch_dish_id
    remove_foreign_key :meal_plans, column: :dinner_dish_id
    add_foreign_key :meal_plans, :dishes, column: :lunch_dish_id
    add_foreign_key :meal_plans, :dishes, column: :dinner_dish_id

    add_column :meal_plans, :day_of_week, :string

    monday = Time.find_zone("Caracas").today.beginning_of_week(:monday)
    DAYS_OF_WEEK.each_with_index do |day, offset|
      target_date = monday + offset
      execute ActiveRecord::Base.sanitize_sql_array([ "UPDATE meal_plans SET day_of_week = ? WHERE date = ?", day, target_date ])
    end

    execute "DELETE FROM meal_plans WHERE day_of_week IS NULL"
    change_column_null :meal_plans, :day_of_week, false

    remove_index :meal_plans, :date
    remove_column :meal_plans, :date, :date
    add_index :meal_plans, :day_of_week, unique: true
  end
end
