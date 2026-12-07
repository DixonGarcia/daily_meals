# Consolidates secondary configuration views (Household Diet Profile, Pantry Index, Dishes Catalog, and API Integrations).
class SettingsController < ApplicationController
  # Allowed tab identifiers for /settings.
  VALID_TABS = %w[diet pantry dishes integrations].freeze

  # GET /settings
  # Renders the consolidated settings view with the requested active tab.
  #
  # @return [void]
  def show
    requested_tab = params[:tab].to_s
    @active_tab = VALID_TABS.include?(requested_tab) ? requested_tab : "diet"
    load_settings_collections
  end

  # PATCH /settings/household
  # Updates the singleton HouseholdSetting record (servings_multiplier and diet_guidelines).
  #
  # @return [void]
  def update_household
    @household_setting = HouseholdSetting.current

    if @household_setting.update(household_setting_params)
      redirect_to settings_path(tab: "diet"), notice: t("settings.diet.saved_notice")
    else
      @active_tab = "diet"
      load_settings_collections(preserve_household: true)
      render :show, status: :unprocessable_content
    end
  end

  private

  # Loads only the collections required by the active settings tab.
  #
  # @param preserve_household [Boolean] Keep @household_setting with validation errors when re-rendering.
  # @return [void]
  def load_settings_collections(preserve_household: false)
    case @active_tab
    when "diet"
      @household_setting ||= HouseholdSetting.current unless preserve_household
    when "pantry"
      load_pantry_index
    when "dishes"
      @dishes = Dish.includes(:ingredients).order(:name)
    when "integrations"
      @api_keys = ApiKey.order(created_at: :desc)
      @api_key = ApiKey.new
      @return_to = "settings"
    end
  end

  # Loads active household pantry items, out-of-stock staples, and Quick Add catalog groups in a single query.
  #
  # @return [void]
  def load_pantry_index
    all_ingredients = Ingredient.order(:name).to_a
    active_items, out_of_stock_items = all_ingredients.partition(&:available_at_home?)
    @out_of_stock_staples = out_of_stock_items.select(&:pantry_staple?)
    @pantry_catalog_out_of_stock = out_of_stock_items
    @pantry_catalog_in_pantry = active_items

    grouped = active_items.group_by(&:supermarket_section)
    ordered_keys = grouped.keys.sort_by { |section| Ingredient::SECTIONS.index(section) || Ingredient::SECTIONS.length }

    @pantry_sections = ordered_keys.each_with_object({}) { |section, hash| hash[section] = grouped[section] }
    @pantry_in_stock_count = active_items.count(&:in_stock?)
    @pantry_low_stock_count = active_items.count(&:low_stock?)
    @pantry_stale_count = active_items.count(&:stale_perishable?)
  end

  # Permits strong parameters for HouseholdSetting using Rails 8 params.expect.
  #
  # @return [ActionController::Parameters]
  def household_setting_params
    params.expect(household_setting: [ :servings_multiplier, :diet_guidelines ])
  end
end
