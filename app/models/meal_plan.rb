# Represents the planned meals (lunch and dinner) for a specific calendar date.
#
# @attr [Date] date Calendar date (unique).
# @attr [Integer, nil] lunch_dish_id The ID of the Dish planned for lunch.
# @attr [Integer, nil] dinner_dish_id The ID of the Dish planned for dinner.
# @attr [Boolean] lunch_cooked Whether the planned lunch was cooked (defaults to true).
# @attr [Boolean] dinner_cooked Whether the planned dinner was cooked (defaults to true).
# @attr [String, nil] lunch_exception_kind Optional exception category ("eating_out", "delivery", "other") for lunch.
# @attr [String, nil] lunch_exception_label Optional Spanish display label for a lunch exception.
# @attr [String, nil] dinner_exception_kind Optional exception category ("eating_out", "delivery", "other") for dinner.
# @attr [String, nil] dinner_exception_label Optional Spanish display label for a dinner exception.
class MealPlan < ApplicationRecord
  # Canonical ordered English weekday names used for translations and API compatibility.
  DAYS_OF_WEEK = [ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" ].freeze
  # Supermarket sections whose ingredients typically need overnight defrosting in the fridge.
  DEFROST_SECTIONS = [ "Carnicería", "Congelados" ].freeze
  # Supported non-dish slot exception categories (persisted from AI chat conversations).
  EXCEPTION_KINDS = %w[eating_out delivery other].freeze
  # Maximum character length for a slot exception display label.
  MAX_EXCEPTION_LABEL_LENGTH = 60

  belongs_to :lunch_dish, class_name: "Dish", optional: true
  belongs_to :dinner_dish, class_name: "Dish", optional: true

  scope :with_dishes_and_ingredients, lambda {
    includes(
      lunch_dish: { dish_ingredients: :ingredient },
      dinner_dish: { dish_ingredients: :ingredient }
    )
  }

  scope :in_week, ->(week) { where(date: week.start_date..week.end_date).order(:date) }

  before_validation :normalize_slot_exceptions

  validates :date, presence: true, uniqueness: true
  validates :lunch_exception_kind, inclusion: { in: EXCEPTION_KINDS }, allow_nil: true
  validates :dinner_exception_kind, inclusion: { in: EXCEPTION_KINDS }, allow_nil: true
  validates :lunch_exception_label, length: { maximum: MAX_EXCEPTION_LABEL_LENGTH }, allow_nil: true
  validates :dinner_exception_label, length: { maximum: MAX_EXCEPTION_LABEL_LENGTH }, allow_nil: true
  validate :validate_slot_exception_invariants

  # Returns the default localized Spanish display label for a given exception kind.
  #
  # @param kind [String, nil]
  # @return [String, nil]
  def self.default_exception_label(kind)
    return nil unless EXCEPTION_KINDS.include?(kind.to_s)

    I18n.t("meal_plans.index.exceptions.#{kind}")
  end

  # Checks whether the given PlanningWeek already has at least one assigned dish or planned exception.
  # Explicitly ignores cleared MealPlan rows where both dish and exception columns are NULL.
  #
  # @param week [PlanningWeek] Target ISO week to inspect.
  # @return [Boolean]
  def self.planned_in_week?(week)
    in_week(week).where(
      "lunch_dish_id IS NOT NULL OR dinner_dish_id IS NOT NULL OR lunch_exception_kind IS NOT NULL OR dinner_exception_kind IS NOT NULL"
    ).exists?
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
        plan.clear_slot_exception("lunch") if plan.lunch_dish_id.present?
        plan.clear_slot_exception("dinner") if plan.dinner_dish_id.present?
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

        if source_plan.lunch_dish_id.present? && (overwrite || (target_plan.lunch_dish_id.blank? && !target_plan.lunch_exception?))
          target_plan.lunch_dish_id = source_plan.lunch_dish_id
          target_plan.lunch_cooked = true
          target_plan.clear_slot_exception("lunch")
          copied_slots += 1
          changed = true
        end

        if source_plan.dinner_dish_id.present? && (overwrite || (target_plan.dinner_dish_id.blank? && !target_plan.dinner_exception?))
          target_plan.dinner_dish_id = source_plan.dinner_dish_id
          target_plan.dinner_cooked = true
          target_plan.clear_slot_exception("dinner")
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

  # Checks whether the lunch slot is marked as a non-dish exception (e.g. eating out or delivery).
  #
  # @return [Boolean]
  def lunch_exception?
    lunch_exception_kind.present?
  end

  # Checks whether the dinner slot is marked as a non-dish exception (e.g. eating out or delivery).
  #
  # @return [Boolean]
  def dinner_exception?
    dinner_exception_kind.present?
  end

  # Checks whether the given slot ("lunch" or "dinner") is marked as an exception.
  #
  # @param slot [String, Symbol]
  # @return [Boolean]
  def slot_exception?(slot)
    case slot.to_s
    when "lunch" then lunch_exception?
    when "dinner" then dinner_exception?
    else false
    end
  end

  # Returns the display label for the given slot's exception, or nil when no exception is set.
  #
  # @param slot [String, Symbol]
  # @return [String, nil]
  def slot_exception_label(slot)
    case slot.to_s
    when "lunch"
      return nil unless lunch_exception?

      lunch_exception_label.presence || self.class.default_exception_label(lunch_exception_kind)
    when "dinner"
      return nil unless dinner_exception?

      dinner_exception_label.presence || self.class.default_exception_label(dinner_exception_kind)
    end
  end

  # Marks the given slot ("lunch" or "dinner") as a non-dish exception, clearing any assigned dish.
  #
  # @param slot [String, Symbol]
  # @param kind [String] One of EXCEPTION_KINDS.
  # @param label [String, nil] Optional Spanish display label (defaults to kind's localized label).
  # @return [self]
  def set_slot_exception(slot, kind:, label: nil)
    normalized_kind = EXCEPTION_KINDS.include?(kind.to_s) ? kind.to_s : "eating_out"
    cleaned_label = label.to_s.strip.truncate(MAX_EXCEPTION_LABEL_LENGTH, omission: "").presence ||
                    self.class.default_exception_label(normalized_kind)

    if slot.to_s == "lunch"
      self.lunch_dish_id = nil
      self.lunch_cooked = true
      self.lunch_exception_kind = normalized_kind
      self.lunch_exception_label = cleaned_label
    elsif slot.to_s == "dinner"
      self.dinner_dish_id = nil
      self.dinner_cooked = true
      self.dinner_exception_kind = normalized_kind
      self.dinner_exception_label = cleaned_label
    end

    self
  end

  # Clears any exception markers on the given slot ("lunch" or "dinner").
  #
  # @param slot [String, Symbol]
  # @return [self]
  def clear_slot_exception(slot)
    if slot.to_s == "lunch"
      self.lunch_exception_kind = nil
      self.lunch_exception_label = nil
    elsif slot.to_s == "dinner"
      self.dinner_exception_kind = nil
      self.dinner_exception_label = nil
    end

    self
  end

  # Returns assigned dishes for slots that are still marked as cooked (active).
  # Excludes unassigned slots, exception slots, and slots marked as not cooked ("No se cocinó").
  #
  # @return [Array<Dish>]
  def active_dishes
    [
      (lunch_dish if lunch_cooked? && !lunch_exception?),
      (dinner_dish if dinner_cooked? && !dinner_exception?)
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

  private

  # Normalizes blank exception fields to nil and fills default Spanish labels when kind is set.
  #
  # @return [void]
  def normalize_slot_exceptions
    self.lunch_exception_kind = lunch_exception_kind.to_s.strip.presence
    self.lunch_exception_label = lunch_exception_label.to_s.strip.presence
    self.lunch_exception_label ||= self.class.default_exception_label(lunch_exception_kind) if lunch_exception_kind.present?

    self.dinner_exception_kind = dinner_exception_kind.to_s.strip.presence
    self.dinner_exception_label = dinner_exception_label.to_s.strip.presence
    self.dinner_exception_label ||= self.class.default_exception_label(dinner_exception_kind) if dinner_exception_kind.present?
  end

  # Validates mutual exclusivity between assigned dishes and slot exceptions, and ensures
  # exception labels are never orphaned without an exception kind.
  #
  # @return [void]
  def validate_slot_exception_invariants
    if lunch_dish_id.present? && (lunch_exception_kind.present? || lunch_exception_label.present?)
      errors.add(:lunch_exception_kind, :invalid)
    end
    if dinner_dish_id.present? && (dinner_exception_kind.present? || dinner_exception_label.present?)
      errors.add(:dinner_exception_kind, :invalid)
    end
    if lunch_exception_kind.blank? && lunch_exception_label.present?
      errors.add(:lunch_exception_label, :invalid)
    end
    if dinner_exception_kind.blank? && dinner_exception_label.present?
      errors.add(:dinner_exception_label, :invalid)
    end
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
