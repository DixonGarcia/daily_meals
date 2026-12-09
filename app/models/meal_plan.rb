# Represents the planned meals (lunch and dinner) for a specific calendar date.
#
# @attr [Date] date Calendar date (unique).
# @attr [Integer, nil] lunch_dish_id The ID of the Dish planned for lunch.
# @attr [Integer, nil] dinner_dish_id The ID of the Dish planned for dinner.
# @attr [Boolean] lunch_cooked Whether the planned lunch was cooked (defaults to true).
# @attr [Boolean] dinner_cooked Whether the planned dinner was cooked (defaults to true).
class MealPlan < ApplicationRecord
  # Canonical ordered English weekday names used for translations and API compatibility.
  DAYS_OF_WEEK = [ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" ].freeze
  # Supermarket sections whose ingredients typically need overnight defrosting in the fridge.
  DEFROST_SECTIONS = [ "Carnicería", "Congelados" ].freeze

  belongs_to :lunch_dish, class_name: "Dish", optional: true
  belongs_to :dinner_dish, class_name: "Dish", optional: true

  scope :with_dishes_and_ingredients, lambda {
    includes(
      lunch_dish: { dish_ingredients: :ingredient },
      dinner_dish: { dish_ingredients: :ingredient }
    )
  }

  scope :in_week, ->(week) { where(date: week.start_date..week.end_date).order(:date) }

  validates :date, presence: true, uniqueness: true

  # Checks whether the given PlanningWeek already has at least one assigned lunch or dinner dish.
  # Explicitly ignores cleared MealPlan rows where both lunch_dish_id and dinner_dish_id are NULL.
  #
  # @param week [PlanningWeek] Target ISO week to inspect.
  # @return [Boolean]
  def self.planned_in_week?(week)
    in_week(week).where("lunch_dish_id IS NOT NULL OR dinner_dish_id IS NOT NULL").exists?
  end

  # Returns a hash keyed by Date for all 7 days of the given PlanningWeek,
  # instantiating in-memory MealPlan records for dates with no saved row yet.
  #
  # @param week [PlanningWeek]
  # @return [Hash{Date => MealPlan}]
  def self.for_week(week)
    existing = with_dishes_and_ingredients.in_week(week).index_by(&:date)
    week.dates.each_with_object({}) do |date, hash|
      hash[date] = existing[date] || new(date: date)
    end
  end

  # Atomically upserts meal plan entries for a specific PlanningWeek inside a transaction.
  # Each entry may identify its target day by :date (must belong to week) or :day (weekday name).
  # Rolls back and returns false if any entry has an invalid or out-of-week date or fails validation.
  #
  # @param week [PlanningWeek]
  # @param entries [Array<Hash, ActionController::Parameters>]
  # @return [Boolean]
  def self.save_week!(week, entries)
    return false unless entries.is_a?(Array)

    existing_by_date = in_week(week).index_by(&:date)
    success = true
    ActiveRecord::Base.transaction do
      entries.each do |item|
        target_date = resolve_entry_date(week, item)
        unless target_date && week.include?(target_date)
          success = false
          raise ActiveRecord::Rollback
        end

        plan = existing_by_date[target_date] ||= new(date: target_date)
        plan.lunch_dish_id = (item[:lunch_dish_id] || item["lunch_dish_id"]).presence
        plan.dinner_dish_id = (item[:dinner_dish_id] || item["dinner_dish_id"]).presence
        apply_cooked_flag!(plan, item, :lunch)
        apply_cooked_flag!(plan, item, :dinner)

        unless plan.save
          success = false
          raise ActiveRecord::Rollback
        end
      end
    end
    success
  rescue ActiveRecord::InvalidForeignKey
    false
  end

  # Atomically imports an array of schedule entries into the given PlanningWeek (defaults to current week).
  #
  # @param entries [Array<Hash, ActionController::Parameters>]
  # @param week [PlanningWeek]
  # @return [Boolean]
  def self.import_schedule!(entries, week: PlanningWeek.current)
    save_week!(week, entries)
  end

  # Copies meal assignments from one PlanningWeek to another matching by weekday offset (Monday..Sunday).
  # Preserves already-filled target slots unless overwrite is true.
  #
  # @param from [PlanningWeek]
  # @param to [PlanningWeek]
  # @param overwrite [Boolean]
  # @return [Integer] Number of meal slots copied.
  def self.copy_week!(from:, to:, overwrite: false)
    source_by_date = in_week(from).index_by(&:date)
    return 0 if source_by_date.empty?

    target_by_date = in_week(to).index_by(&:date)
    copied_slots = 0
    ActiveRecord::Base.transaction do
      from.dates.each_with_index do |source_date, offset|
        source_plan = source_by_date[source_date]
        next unless source_plan

        target_date = to.start_date + offset
        target_plan = target_by_date[target_date] ||= new(date: target_date)
        changed = false

        if source_plan.lunch_dish_id.present? && (overwrite || target_plan.lunch_dish_id.blank?)
          target_plan.lunch_dish_id = source_plan.lunch_dish_id
          target_plan.lunch_cooked = true
          copied_slots += 1
          changed = true
        end

        if source_plan.dinner_dish_id.present? && (overwrite || target_plan.dinner_dish_id.blank?)
          target_plan.dinner_dish_id = source_plan.dinner_dish_id
          target_plan.dinner_cooked = true
          copied_slots += 1
          changed = true
        end

        target_plan.save! if changed
      end
    end

    copied_slots
  end

  # Returns a structured summary of meals from the preceding `count` ISO weeks before `before`.
  # Uses a single eager-loaded query for lunch/dinner dishes (no N+1) and omits empty weeks.
  #
  # @param before [PlanningWeek] Reference week whose predecessors should be summarized.
  # @param count [Integer] Number of preceding weeks to inspect (defaults to 2).
  # @return [Array<Hash>] Array of `{ week: String, days: Array<Hash> }` ordered oldest to newest.
  def self.recent_weeks_summary(before:, count: 2)
    return [] if count <= 0

    range_start = before.start_date - (count * 7)
    range_end = before.start_date - 1

    plans_by_week = includes(:lunch_dish, :dinner_dish)
                    .where(date: range_start..range_end)
                    .order(:date)
                    .group_by { |mp| PlanningWeek.new(mp.date).key }

    (1..count).to_a.reverse.filter_map do |offset|
      week = PlanningWeek.new(before.start_date - (offset * 7))
      week_plans = plans_by_week[week.key]
      next if week_plans.blank?

      days = week_plans.filter_map do |mp|
        next if mp.lunch_dish.nil? && mp.dinner_dish.nil?

        {
          day: mp.day_of_week,
          lunch: mp.lunch_dish&.name,
          lunch_cooked: mp.lunch_cooked?,
          dinner: mp.dinner_dish&.name,
          dinner_cooked: mp.dinner_cooked?
        }
      end
      next if days.empty?

      { week: week.key, days: days }
    end
  end

  # Resolves the canonical English weekday name from the row's date.
  #
  # @return [String, nil]
  def day_of_week
    date&.strftime("%A")
  end

  # Returns assigned dishes for slots that are still marked as cooked (active).
  # Excludes unassigned slots and slots marked as not cooked ("No se cocinó").
  #
  # @return [Array<Dish>]
  def active_dishes
    [
      (lunch_dish if lunch_cooked?),
      (dinner_dish if dinner_cooked?)
    ].compact
  end

  # Returns sorted unique ingredient names scheduled for active (cooked) dishes on this day
  # that belong to DEFROST_SECTIONS.
  #
  # @return [Array<String>]
  def defrost_ingredient_names
    active_dishes.flat_map do |dish|
      dish.dish_ingredients.filter_map do |di|
        ingredient = di.ingredient
        next unless ingredient && DEFROST_SECTIONS.include?(ingredient.supermarket_section)

        ingredient.name
      end
    end.uniq.sort
  end

  private_class_method def self.apply_cooked_flag!(plan, item, slot)
    dish_attr = :"#{slot}_dish_id"
    cooked_attr = :"#{slot}_cooked"
    str_key = cooked_attr.to_s

    if plan.public_send(dish_attr).blank?
      plan.public_send(:"#{cooked_attr}=", true)
      return
    end

    if plan.persisted? && plan.will_save_change_to_attribute?(dish_attr) && plan.attribute_was(dish_attr).present?
      plan.public_send(:"#{cooked_attr}=", true)
      return
    end

    has_explicit_flag = item.key?(cooked_attr) || item.key?(str_key)
    if has_explicit_flag
      raw_flag = item.key?(cooked_attr) ? item[cooked_attr] : item[str_key]
      casted = ActiveModel::Type::Boolean.new.cast(raw_flag)
      plan.public_send(:"#{cooked_attr}=", casted.nil? ? true : casted)
    elsif plan.will_save_change_to_attribute?(dish_attr)
      plan.public_send(:"#{cooked_attr}=", true)
    end
  end

  private_class_method def self.resolve_entry_date(week, item)
    raw_date = item[:date] || item["date"]
    return PlanningWeek.parse_date(raw_date) if raw_date.present?

    raw_day = item[:day] || item["day"]
    week.date_for_weekday(raw_day) if raw_day.present?
  end
end
