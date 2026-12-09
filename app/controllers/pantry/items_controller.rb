# Owner-only endpoints for creating, updating, and removing ad-hoc fridge items and leftovers
# (`PantryItem`) without polluting the reusable `Ingredient` catalog used in `/dishes/new`.
class Pantry::ItemsController < ApplicationController
  # Allowed initial statuses when manually adding an active leftover or fridge item.
  ALLOWED_CREATE_STATUSES = %w[in_stock low].freeze

  # POST /pantry/items
  # Creates a new ad-hoc PantryItem (or reactivates/updates an existing one case-insensitively).
  #
  # @return [void]
  def create
    item_params = params.expect(pantry_item: [ :name, :stock_status, :stock_quantity, :notes ])
    cleaned_name = item_params[:name].to_s.strip
    target_status = item_params[:stock_status].to_s.strip.presence || "in_stock"

    if cleaned_name.blank?
      return render_validation_error(t("pantry.items.name_required"))
    end

    unless ALLOWED_CREATE_STATUSES.include?(target_status)
      return render_validation_error(t("pantry.manual_entry.invalid_status"))
    end

    item = nil
    ActiveRecord::Base.transaction do
      item = PantryItem.find_or_create_normalized!(
        name: cleaned_name,
        stock_status: target_status,
        stock_quantity: item_params[:stock_quantity],
        notes: item_params[:notes]
      )
      unless item.previously_new_record?
        item.update_stock!(
          status: target_status,
          quantity: item_params.key?(:stock_quantity) ? item_params[:stock_quantity] : :keep,
          notes: item_params.key?(:notes) ? item_params[:notes] : :keep
        )
      end
    end

    respond_to do |format|
      format.json do
        render json: serialize_item(item).merge(message: t("pantry.items.added", name: item.name)),
               status: :created
      end
      format.html do
        redirect_to pantry_redirect_path, notice: t("pantry.items.added", name: item.name)
      end
    end
  rescue ActiveRecord::RecordInvalid => e
    render_validation_error(e.record.errors.full_messages.to_sentence)
  end

  # PATCH /pantry/items/:id
  # Updates an ad-hoc PantryItem's stock_status, stock_quantity, and/or notes without overwriting omitted fields.
  #
  # @return [void]
  def update
    item = PantryItem.find(params.expect(:id))
    item_params = params.expect(pantry_item: [ :stock_status, :stock_quantity, :notes ])

    target_status = item_params.key?(:stock_status) ? item_params[:stock_status] : item.stock_status
    quantity_arg = item_params.key?(:stock_quantity) ? item_params[:stock_quantity] : :keep
    notes_arg = item_params.key?(:notes) ? item_params[:notes] : :keep

    item.update_stock!(status: target_status, quantity: quantity_arg, notes: notes_arg)

    respond_to do |format|
      format.json { render json: serialize_item(item), status: :ok }
      format.html do
        redirect_to pantry_redirect_path, notice: t("pantry.items.updated", name: item.name)
      end
    end
  rescue ActiveRecord::RecordInvalid => e
    render_validation_error(e.record.errors.full_messages.to_sentence)
  end

  # DELETE /pantry/items/:id
  # Permanently removes an ad-hoc PantryItem record.
  #
  # @return [void]
  def destroy
    item = PantryItem.find(params.expect(:id))
    item_name = item.name
    item.destroy!

    respond_to do |format|
      format.json do
        render json: { id: item.id, deleted: true, message: t("pantry.items.deleted", name: item_name) },
               status: :ok
      end
      format.html do
        redirect_to pantry_redirect_path, notice: t("pantry.items.deleted", name: item_name)
      end
    end
  end

  private

  # Serializes a PantryItem with English JSON keys for frontend sync.
  #
  # @param item [PantryItem]
  # @return [Hash]
  def serialize_item(item)
    {
      id: item.id,
      name: item.name,
      stock_status: item.stock_status,
      stock_quantity: item.stock_quantity,
      notes: item.notes,
      stale_perishable: item.stale_perishable?,
      stock_updated_at: item.stock_updated_at&.iso8601
    }
  end

  # Renders a 422 JSON error or redirects with an HTML flash alert.
  #
  # @param message [String]
  # @return [void]
  def render_validation_error(message)
    respond_to do |format|
      format.json { render json: { error: message }, status: :unprocessable_content }
      format.html { redirect_to pantry_redirect_path, alert: message }
    end
  end

  # Resolves an allowlisted redirect destination for HTML pantry mutations.
  #
  # @return [String]
  def pantry_redirect_path
    params[:return_to] == "settings" ? settings_path(tab: "pantry") : ai_chat_path(mode: "pantry", tab: "inventory")
  end
end
