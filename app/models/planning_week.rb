# Immutable ISO-8601 planning week (Monday through Sunday) in the Caracas time zone.
# Centralizes all ISO week parsing, range calculations, and guest-visibility boundaries.
class PlanningWeek
  # Canonical ISO week key format (e.g. "2026-W49").
  KEY_FORMAT = "%G-W%V".freeze
  # Regex validating ISO week key syntax before parsing.
  KEY_REGEX = /\A\d{4}-W(?:0[1-9]|[1-4]\d|5[0-3])\z/.freeze

  attr_reader :start_date

  # Returns the current ISO week in the application's configured time zone (Caracas).
  #
  # @return [PlanningWeek]
  def self.current
    new(Date.current)
  end

  # Returns the upcoming ISO week (next Monday through Sunday).
  #
  # @return [PlanningWeek]
  def self.upcoming
    new(Date.current.next_week(:monday))
  end

  # Returns the default PlanningWeek for grocery shopping and AI meal planning.
  # On Friday through Sunday (cwday >= 5), returns the upcoming week;
  # on Monday through Thursday, returns the current week.
  #
  # @return [PlanningWeek]
  def self.default_for_planning
    Date.current.cwday >= 5 ? upcoming : current
  end

  # Parses an ISO week key strictly, returning nil when blank, malformed, or out of range.
  # Use this on mutating endpoints so invalid input never silently targets the current week.
  #
  # @param key [String, nil]
  # @return [PlanningWeek, nil]
  def self.parse_strict(key)
    raw = key.to_s.strip
    return nil unless raw.match?(KEY_REGEX)

    parsed_date = Date.strptime("#{raw}-1", "#{KEY_FORMAT}-%u")
    week = new(parsed_date)
    week.key == raw ? week : nil
  rescue ArgumentError, TypeError
    nil
  end

  # Parses an ISO week key (e.g. "2026-W49") into a PlanningWeek, falling back to current when invalid.
  #
  # @param key [String, nil]
  # @return [PlanningWeek]
  def self.parse(key)
    parse_strict(key) || current
  end

  # Parses an ISO date string safely, returning nil when blank or invalid.
  #
  # @param raw_date [String, Date, nil]
  # @return [Date, nil]
  def self.parse_date(raw_date)
    return raw_date if raw_date.is_a?(Date)

    cleaned = raw_date.to_s.strip
    return nil if cleaned.blank?

    Date.iso8601(cleaned)
  rescue ArgumentError, TypeError
    nil
  end

  # Initializes a PlanningWeek aligned to the Monday of the given date's ISO week.
  #
  # @param date [Date, Time, ActiveSupport::TimeWithZone]
  def initialize(date)
    @start_date = date.to_date.beginning_of_week(:monday)
  end

  # Returns the Sunday ending this ISO week.
  #
  # @return [Date]
  def end_date
    start_date + 6
  end

  # Returns all 7 Date objects from Monday through Sunday.
  #
  # @return [Array<Date>]
  def dates
    (start_date..end_date).to_a
  end

  # Returns the canonical ISO week key (e.g. "2026-W49").
  #
  # @return [String]
  def key
    start_date.strftime(KEY_FORMAT)
  end

  # Returns the ISO week number (1..53).
  #
  # @return [Integer]
  def week_number
    start_date.cweek
  end

  # Returns the ISO week-numbering year.
  #
  # @return [Integer]
  def year
    start_date.cwyear
  end

  # Returns the following ISO week (safe across 52/53-week year boundaries).
  #
  # @return [PlanningWeek]
  def next
    self.class.new(start_date + 7)
  end

  # Returns the preceding ISO week.
  #
  # @return [PlanningWeek]
  def previous
    self.class.new(start_date - 7)
  end

  # Checks whether a given date falls inside this week.
  #
  # @param date [Date]
  # @return [Boolean]
  def include?(date)
    return false unless date

    (start_date..end_date).cover?(date.to_date)
  end

  # Checks whether this week is the current ISO week.
  #
  # @return [Boolean]
  def current?
    start_date == Date.current.beginning_of_week(:monday)
  end

  # Checks whether this week starts after today.
  #
  # @return [Boolean]
  def upcoming?
    start_date > Date.current
  end

  # Checks whether this week ended before today.
  #
  # @return [Boolean]
  def past?
    end_date < Date.current
  end

  # Checks whether unauthenticated guests are allowed to view this week (current or next week only).
  #
  # @return [Boolean]
  def guest_accessible?
    current? || self == self.class.upcoming
  end

  # Returns a compact localized date range label (e.g. "30 nov – 6 dic").
  #
  # @return [String]
  def formatted_range
    short_months = I18n.t("planning_week.short_months")
    start_month = short_months[start_date.month - 1]
    end_month = short_months[end_date.month - 1]
    "#{start_date.day} #{start_month} – #{end_date.day} #{end_month}"
  end

  # Returns the Date within this week matching a canonical English weekday name (e.g. "Monday").
  #
  # @param day_name [String]
  # @return [Date, nil]
  def date_for_weekday(day_name)
    idx = MealPlan::DAYS_OF_WEEK.index(day_name.to_s)
    idx ? start_date + idx : nil
  end

  # Value equality based on Monday start_date.
  #
  # @param other [Object]
  # @return [Boolean]
  def ==(other)
    other.is_a?(PlanningWeek) && other.start_date == start_date
  end
  alias eql? ==

  # Hash key consistent with value equality.
  #
  # @return [Integer]
  def hash
    [ self.class, start_date ].hash
  end
end
