class AddStockTrackingToIngredients < ActiveRecord::Migration[8.0]
  def change
    add_column :ingredients, :stock_status, :string, default: "out_of_stock", null: false
    add_column :ingredients, :stock_quantity, :string
    add_column :ingredients, :stock_updated_at, :datetime
    add_index :ingredients, :stock_status
  end
end
