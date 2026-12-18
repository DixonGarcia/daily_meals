# Deterministic 2-week planning horizon anchored at Caracas Date.current
# through next week's Sunday (PlanningWeek.new(today).next.end_date).
# Centralizes date bounds, Spanish date formatting ("Martes 15 dic"),
# and nearest-upcoming weekday resolution for intent-driven AI chat.
class PlanningHorizon
  # Maps lowercase Spanish (with and without accents) and English weekday names to ISO cwday (1=Monday..7=Sunday).
  WEEKDAY_NAME_TO_CWDAY = {
    "lunes" => 1, "monday" => 1,
    "martes" => 2, "tuesday" => 2,
    "miércoles" => 3, "miercoles" => 3, "wednesday" => 3,
    "jueves" => 4, "thursday" => 4,
    "viernes" => 5, "friday" => 5,
    "sábado" => 6, "sabado" => 6, "saturday" => 6,
    "domingo" => 7, "sunday" => 7
  }.freeze

  # Ordered canonical lowercase Spanish weekday keys (Monday..Sunday).
  SPANISH_WEEKDAY_KEYS = %w[lunes martes miércoles jueves viernes sábado domingo].freeze

  attr_reader :today, :current_week, :next_week

  # Builds a PlanningHorizon anchored to today's date in the application time zone (Caracas).
  #
  # @return [PlanningHorizon]
  def self.current
    new(today: Date.current)
  end

  # Initializes a 2-week planning horizon starting on `today` and ending on next week's Sunday.
  #
  # @param today [Date, Time, ActiveSupport::TimeWithZone, nil]
  def initialize(today: Date.current)
    @today = (today || Date.current).to_date
    @current_week = PlanningWeek.new(@today)
    @next_week = @current_week.next
  end

  # Returns the first plannable date (today).
  #
  # @return [Date]
  def start_date
    today
  end

  # Returns the last plannable date (Sunday of next week).
  #
  # @return [Date]
  def end_date
    next_week.end_date
  end

  # Returns all plannable Date objects from today through next week's Sunday.
  #
  # @return [Array<Date>]
  def dates
    (start_date..end_date).to_a
  end

  # Checks whether the given date falls within the plannable 2-week horizon (today..end_date).
  #
  # @param raw_date [Date, String, nil]
  # @return [Boolean]
  def include?(raw_date)
    parsed = PlanningWeek.parse_date(raw_date)
    return false unless parsed

    (start_date..end_date).cover?(parsed)
  end

  # Checks whether the given date is strictly before today.
  #
  # @param raw_date [Date, String, nil]
  # @return [Boolean]
  def past?(raw_date)
    parsed = PlanningWeek.parse_date(raw_date)
    return false unless parsed

    parsed < start_date
  end

  # Checks whether the given date is strictly after next week's Sunday.
  #
  # @param raw_date [Date, String, nil]
  # @return [Boolean]
  def beyond_horizon?(raw_date)
    parsed = PlanningWeek.parse_date(raw_date)
    return false unless parsed

    parsed > end_date
  end

  # Formats a Date into concise Spanish display format (e.g. "Martes 15 dic").
  #
  # @param raw_date [Date, String]
  # @return [String]
  def format_spanish_date(raw_date)
    date = PlanningWeek.parse_date(raw_date)
    return "" unless date

    day_key = date.strftime("%A").downcase
    day_label = I18n.t("days_of_week.#{day_key}")
    short_month = I18n.t("planning_week.short_months")[date.month - 1]
    "#{day_label} #{date.day} #{short_month}"
  end

  # Resolves a weekday name (Spanish or English) or ISO cwday (1..7) to the nearest
  # upcoming future Date (1..7 days after today), always guaranteed inside the 2-week horizon.
  #
  # @param weekday [String, Integer]
  # @return [Date, nil]
  def nearest_upcoming_weekday(weekday)
    target_cwday = if weekday.is_a?(Integer)
                     (1..7).cover?(weekday) ? weekday : nil
    else
                     WEEKDAY_NAME_TO_CWDAY[weekday.to_s.strip.downcase]
    end
    return nil unless target_cwday

    offset = (target_cwday - today.cwday) % 7
    offset = 7 if offset.zero?
    today + offset
  end

  # Builds a lookup hash mapping each lowercase Spanish weekday name to its nearest
  # upcoming future ISO date and formatted Spanish label.
  #
  # @return [Hash{String => Hash}]
  def nearest_upcoming_weekdays
    SPANISH_WEEKDAY_KEYS.each_with_index.each_with_object({}) do |(key, idx), map|
      date = nearest_upcoming_weekday(idx + 1)
      map[key] = {
        date: date.iso8601,
        spanish_label: format_spanish_date(date)
      }
    end
  end

  # Builds the precomputed calendar array (from today through next week's Sunday)
  # injected into Gemini's system instruction to eliminate LLM date-math errors.
  #
  # @return [Array<Hash>]
  def calendar_entries
    dates.map do |date|
      entry = {
        date: date.iso8601,
        day: date.strftime("%A"),
        spanish_label: format_spanish_date(date),
        week: current_week.include?(date) ? "current_week" : "next_week"
      }
      if date == today
        entry[:relative] = "hoy"
      elsif date == today + 1
        entry[:relative] = "mañana"
      end
      entry
    end
  end
end
