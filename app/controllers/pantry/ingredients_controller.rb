# Owner-only endpoints for manual pantry entry, 1-tap household pantry inventory updates,
# inline quantity editing, stale perishable cleanup, and bulk restocking from checked shopping list items.
class Pantry::IngredientsController < ApplicationController
  # POST /pantry/ingredients
  # Adds an existing catalog ingredient or creates a new ingredient and sets its active pantry stock.
  #
  # @return [void]
  def create
    entry_params = params.expect(
      pantry_entry: [ :mode, :ingredient_id, :name, :supermarket_section, :pantry_staple, :stock_status, :stock_quantity ]
    )

    ingredient = PantryManualEntryService.new(
      mode: entry_params[:mode],
      ingredient_id: entry_params[:ingredient_id],
      name: entry_params[:name],
      supermarket_section: entry_params[:supermarket_section],
      pantry_staple: entry_params[:pantry_staple],
      stock_status: entry_params[:stock_status],
      stock_quantity: entry_params[:stock_quantity]
    ).call!

    respond_to do |format|
      format.json do
        render json: {
          id: ingredient.id,
          name: ingredient.name,
          supermarket_section: ingredient.supermarket_section,
          pantry_staple: ingredient.pantry_staple?,
          stock_status: ingredient.stock_status,
          stock_quantity: ingredient.stock_quantity,
          stale_perishable: ingredient.stale_perishable?,
          stock_updated_at: ingredient.stock_updated_at&.iso8601,
          message: t("pantry.ingredients.added", name: ingredient.name)
        }, status: :created
      end
      format.html do
        redirect_to pantry_redirect_path,
                    notice: t("pantry.ingredients.added", name: ingredient.name)
      end
    end
  rescue PantryManualEntryService::ValidationError => e
    respond_to do |format|
      format.json { render json: { error: e.message }, status: :unprocessable_content }
      format.html { redirect_to pantry_redirect_path, alert: e.message }
    end
  rescue ActiveRecord::RecordInvalid => e
    respond_to do |format|
      format.json { render json: { error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_content }
      format.html { redirect_to pantry_redirect_path, alert: e.record.errors.full_messages.to_sentence }
    end
  end

  # PATCH /pantry/ingredients/:id
  # Updates a single ingredient's stock_status and/or inline stock_quantity without overwriting omitted fields.
  #
  # @return [void]
  def update
    ingredient = Ingredient.find(params.expect(:id))
    pantry_params = params.expect(ingredient: [ :stock_status, :stock_quantity ])

    if pantry_params.empty?
      respond_to do |format|
        format.json { render json: { error: t("pantry.ingredients.empty_update") }, status: :unprocessable_content }
        format.html { redirect_to pantry_redirect_path, alert: t("pantry.ingredients.empty_update") }
      end
      return
    end

    target_status = pantry_params.key?(:stock_status) ? pantry_params[:stock_status] : ingredient.stock_status
    quantity_arg = pantry_params.key?(:stock_quantity) ? pantry_params[:stock_quantity] : :keep
    ingredient.update_stock!(status: target_status, quantity: quantity_arg)

    respond_to do |format|
      format.json do
        render json: {
          id: ingredient.id,
          stock_status: ingredient.stock_status,
          stock_quantity: ingredient.stock_quantity,
          stale_perishable: ingredient.stale_perishable?,
          stock_updated_at: ingredient.stock_updated_at&.iso8601
        }, status: :ok
      end
      format.html do
        redirect_to pantry_redirect_path,
                    notice: t("pantry.ingredients.updated", name: ingredient.name)
      end
    end
  rescue ActiveRecord::RecordInvalid => e
    respond_to do |format|
      format.json { render json: { error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_content }
      format.html { redirect_to pantry_redirect_path, alert: e.record.errors.full_messages.to_sentence }
    end
  end

  # POST /pantry/clear_stale
  # Atomically marks all stale non-staple perishables (> 7 days old) as out_of_stock.
  #
  # @return [void]
  def clear_stale
    cleared_count = 0

    ActiveRecord::Base.transaction do
      stale_items = Ingredient.stale_perishables.to_a
      stale_items.each do |ingredient|
        ingredient.update_stock!(status: "out_of_stock", quantity: nil)
        cleared_count += 1
      end
    end

    notice = cleared_count.positive? ?
      t("pantry.ingredients.stale_cleared", count: cleared_count) :
      t("pantry.ingredients.no_stale")

    redirect_to pantry_redirect_path, notice: notice
  end

  # POST /pantry/restock_from_shopping
  # Atomically marks checked shopping list ingredients as in_stock with their consolidated fresh quantities.
  #
  # @return [void]
  def restock_from_shopping
    raw_items = extract_restock_items
    if raw_items.empty?
      render json: { error: t("pantry.restock.empty_selection") }, status: :unprocessable_content
      return
    end

    deduped_items = raw_items.each_with_object({}) do |item, map|
      ing_id = item[:ingredient_id].to_i
      next unless ing_id.positive?

      map[ing_id] = item
    end

    ingredients_by_id = Ingredient.where(id: deduped_items.keys).index_by(&:id)

    updated_count = 0
    ActiveRecord::Base.transaction do
      deduped_items.each do |ing_id, item|
        ingredient = ingredients_by_id[ing_id]
        next unless ingredient

        raw_qty = item[:quantity].to_s.strip.presence
        qty = ingredient.pantry_staple? ? nil : raw_qty&.slice(0, 120)
        ingredient.update_stock!(status: "in_stock", quantity: qty)
        updated_count += 1
      end
    end

    if updated_count.zero?
      render json: { error: t("pantry.restock.empty_selection") }, status: :unprocessable_content
      return
    end

    render json: {
      updated_count: updated_count,
      message: t("pantry.restock.success", count: updated_count)
    }, status: :ok
  rescue ActiveRecord::RecordInvalid => e
    render json: { error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_content
  end

  private

  # Resolves an allowlisted redirect destination for HTML pantry mutations.
  #
  # @return [String]
  def pantry_redirect_path
    params[:return_to] == "settings" ? settings_path(tab: "pantry") : ai_chat_path(mode: "pantry", tab: "inventory")
  end

  # Safely extracts permitted restock items ({ ingredient_id:, quantity: }) from JSON/form params.
  #
  # @return [Array<Hash>]
  def extract_restock_items
    raw = params[:items]
    return [] unless raw.is_a?(Array)

    raw.filter_map do |entry|
      next unless entry.is_a?(ActionController::Parameters) || entry.is_a?(Hash)

      permitted = entry.is_a?(ActionController::Parameters) ? entry.permit(:ingredient_id, :quantity) : entry
      ing_id = permitted[:ingredient_id] || permitted["ingredient_id"]
      next if ing_id.blank?

      {
        ingredient_id: ing_id,
        quantity: permitted[:quantity] || permitted["quantity"]
      }
    end
  end
end
