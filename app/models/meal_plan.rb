# Represents the planned meals (lunch and dinner) for a specific calendar date.
#
# @attr [Date] date Calendar date (unique).
# @attr [Integer, nil] lunch_dish_id The ID of the Dish planned for lunch.
# @attr [Integer, nil] dinner_dish_id The ID of the Dish planned for dinner.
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
          copied_slots += 1
          changed = true
        end

        if source_plan.dinner_dish_id.present? && (overwrite || target_plan.dinner_dish_id.blank?)
          target_plan.dinner_dish_id = source_plan.dinner_dish_id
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
          dinner: mp.dinner_dish&.name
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

  # Returns sorted unique ingredient names scheduled for this day that belong to DEFROST_SECTIONS.
  #
  # @return [Array<String>]
  def defrost_ingredient_names
    [ lunch_dish, dinner_dish ].compact.flat_map do |dish|
      dish.dish_ingredients.filter_map do |di|
        ingredient = di.ingredient
        next unless ingredient && DEFROST_SECTIONS.include?(ingredient.supermarket_section)

        ingredient.name
      end
    end.uniq.sort
  end

  private_class_method def self.resolve_entry_date(week, item)
    raw_date = item[:date] || item["date"]
    return PlanningWeek.parse_date(raw_date) if raw_date.present?

    raw_day = item[:day] || item["day"]
    week.date_for_weekday(raw_day) if raw_day.present?
  end
end
