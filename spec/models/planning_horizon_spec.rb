require "rails_helper"

RSpec.describe PlanningHorizon, type: :model do
  include ActiveSupport::Testing::TimeHelpers

  describe ".current and horizon boundaries" do
    it "anchors start_date at Caracas Date.current and end_date at next week's Sunday" do
      # Monday, Dec 14, 2026 in Caracas (UTC-4)
      travel_to Time.find_zone("Caracas").local(2026, 12, 14, 10, 0, 0) do
        horizon = described_class.current

        expect(horizon.today).to eq(Date.new(2026, 12, 14))
        expect(horizon.start_date).to eq(Date.new(2026, 12, 14))
        expect(horizon.current_week.key).to eq("2026-W51")
        expect(horizon.next_week.key).to eq("2026-W52")
        expect(horizon.end_date).to eq(Date.new(2026, 12, 27))
        expect(horizon.dates.size).to eq(14)
      end
    end

    it "classifies dates accurately with #include?, #past?, and #beyond_horizon?" do
      travel_to Date.new(2026, 12, 16) do # Wednesday of W51; next Sunday is Dec 27
        horizon = described_class.current

        expect(horizon.include?(Date.new(2026, 12, 15))).to be false
        expect(horizon.past?(Date.new(2026, 12, 15))).to be true
        expect(horizon.beyond_horizon?(Date.new(2026, 12, 15))).to be false

        expect(horizon.include?(Date.new(2026, 12, 16))).to be true
        expect(horizon.include?("2026-12-27")).to be true
        expect(horizon.past?(Date.new(2026, 12, 16))).to be false
        expect(horizon.beyond_horizon?(Date.new(2026, 12, 27))).to be false

        expect(horizon.include?(Date.new(2026, 12, 28))).to be false
        expect(horizon.beyond_horizon?(Date.new(2026, 12, 28))).to be true
        expect(horizon.include?("not-a-date")).to be false
        expect(horizon.include?(nil)).to be false
      end
    end
  end

  describe "#format_spanish_date" do
    it "formats dates as capitalized Spanish weekday, day number, and short month" do
      horizon = described_class.new(today: Date.new(2026, 12, 14))

      expect(horizon.format_spanish_date(Date.new(2026, 12, 15))).to eq("Martes 15 dic")
      expect(horizon.format_spanish_date(Date.new(2026, 12, 16))).to eq("Miércoles 16 dic")
      expect(horizon.format_spanish_date(Date.new(2026, 12, 20))).to eq("Domingo 20 dic")
    end
  end

  describe "#nearest_upcoming_weekday and #nearest_upcoming_weekdays" do
    it "resolves weekdays to the nearest upcoming future date within the 2-week horizon" do
      # Monday Dec 14, 2026
      horizon = described_class.new(today: Date.new(2026, 12, 14))

      expect(horizon.nearest_upcoming_weekday("Tuesday")).to eq(Date.new(2026, 12, 15))
      expect(horizon.nearest_upcoming_weekday("martes")).to eq(Date.new(2026, 12, 15))
      expect(horizon.nearest_upcoming_weekday("lunes")).to eq(Date.new(2026, 12, 21))
      expect(horizon.nearest_upcoming_weekday("domingo")).to eq(Date.new(2026, 12, 20))

      map = horizon.nearest_upcoming_weekdays
      expect(map["martes"]).to eq({ date: "2026-12-15", spanish_label: "Martes 15 dic" })
      expect(map["lunes"]).to eq({ date: "2026-12-21", spanish_label: "Lunes 21 dic" })
    end

    it "rolls past weekdays in the current week into next week" do
      # Wednesday Dec 16, 2026
      horizon = described_class.new(today: Date.new(2026, 12, 16))

      expect(horizon.nearest_upcoming_weekday("martes")).to eq(Date.new(2026, 12, 22))
      expect(horizon.nearest_upcoming_weekday("jueves")).to eq(Date.new(2026, 12, 17))
      expect(horizon.nearest_upcoming_weekday("miércoles")).to eq(Date.new(2026, 12, 23))
    end
  end

  describe "#calendar_entries" do
    it "builds structured entries from today through next Sunday with relative labels" do
      horizon = described_class.new(today: Date.new(2026, 12, 14))
      entries = horizon.calendar_entries

      expect(entries.first).to eq({
        date: "2026-12-14",
        day: "Monday",
        spanish_label: "Lunes 14 dic",
        week: "current_week",
        relative: "hoy"
      })
      expect(entries.second).to eq({
        date: "2026-12-15",
        day: "Tuesday",
        spanish_label: "Martes 15 dic",
        week: "current_week",
        relative: "mañana"
      })
      expect(entries.last).to eq({
        date: "2026-12-27",
        day: "Sunday",
        spanish_label: "Domingo 27 dic",
        week: "next_week"
      })
    end
  end
end
