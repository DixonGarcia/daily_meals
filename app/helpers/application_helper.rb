# Global helper methods available across all views in the application.
module ApplicationHelper
  # CSS badge class mapping for Dish::CATEGORIES values.
  DISH_CATEGORY_CLASSES = {
    "Breakfast" => "tag-breakfast",
    "Lunch" => "tag-lunch",
    "Dinner" => "tag-dinner",
    "Snack" => "tag-snack"
  }.freeze

  # Returns the Biteclub CSS badge class for a dish category.
  #
  # @param category [String] Canonical Dish category name.
  # @return [String] CSS modifier class name.
  def dish_category_badge_class(category)
    DISH_CATEGORY_CLASSES.fetch(category.to_s, "tag-other")
  end

  # Formats a pantry stock snapshot hash (stock_status + optional stock_quantity) as a concise Spanish label.
  #
  # @param snapshot [Hash, nil] Snapshot containing "stock_status" and optional "stock_quantity".
  # @return [String] Localized label such as "Hay · 1 kg", "Queda poco", or "Agotado".
  def pantry_snapshot_label(snapshot)
    data = snapshot.is_a?(Hash) ? snapshot : {}
    status_label = case data["stock_status"].to_s
    when "in_stock" then t("ai_chat_sessions.pantry.status_in_stock")
    when "low" then t("ai_chat_sessions.pantry.status_low")
    else t("ai_chat_sessions.pantry.status_out_of_stock")
    end
    quantity = data["stock_quantity"].to_s.strip.presence
    quantity ? "#{status_label} · #{quantity}" : status_label
  end
end
