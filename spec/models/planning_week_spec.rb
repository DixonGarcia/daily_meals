require "rails_helper"

RSpec.describe PlanningWeek, type: :model do
  include ActiveSupport::Testing::TimeHelpers

  describe ".current and .upcoming" do
    it "resolves ISO week boundaries in Caracas time zone" do
      travel_to Time.find_zone("Caracas").local(2026, 11, 29, 23, 30, 0) do
        expect(described_class.current.key).to eq("2026-W48")
        expect(described_class.current.start_date).to eq(Date.new(2026, 11, 23))
        expect(described_class.current.end_date).to eq(Date.new(2026, 11, 29))

        expect(described_class.upcoming.key).to eq("2026-W49")
        expect(described_class.upcoming.start_date).to eq(Date.new(2026, 11, 30))
      end
    end
  end

  describe ".parse" do
    it "parses valid ISO week keys including 53-week years" do
      w49 = described_class.parse("2026-W49")
      expect(w49.start_date).to eq(Date.new(2026, 11, 30))
      expect(w49.end_date).to eq(Date.new(2026, 12, 6))

      w53 = described_class.parse("2026-W53")
      expect(w53.start_date).to eq(Date.new(2026, 12, 28))
      expect(w53.next.key).to eq("2027-W01")
      expect(w53.next.start_date).to eq(Date.new(2027, 1, 4))
    end

    it "falls back to current week for blank, malformed, or out-of-range keys" do
      travel_to Date.new(2026, 11, 30) do
        expect(described_class.parse(nil).key).to eq("2026-W49")
        expect(described_class.parse("").key).to eq("2026-W49")
        expect(described_class.parse("not-a-week").key).to eq("2026-W49")
        expect(described_class.parse("2026-W99").key).to eq("2026-W49")
      end
    end
  end

  describe "#current?, #upcoming?, #past?, and #guest_accessible?" do
    it "classifies weeks accurately relative to Date.current" do
      travel_to Date.new(2026, 11, 30) do
        past = described_class.parse("2026-W48")
        current = described_class.parse("2026-W49")
        upcoming = described_class.parse("2026-W50")
        far_future = described_class.parse("2026-W51")

        expect(past).to be_past
        expect(past).not_to be_guest_accessible

        expect(current).to be_current
        expect(current).to be_guest_accessible

        expect(upcoming).to be_upcoming
        expect(upcoming).to be_guest_accessible

        expect(far_future).to be_upcoming
        expect(far_future).not_to be_guest_accessible
      end
    end
  end

  describe ".default_for_planning" do
    it "returns current week on Monday through Thursday" do
      [ Date.new(2026, 11, 30), Date.new(2026, 12, 3) ].each do |weekday|
        travel_to weekday do
          expect(described_class.default_for_planning).to eq(described_class.current)
          expect(described_class.default_for_planning.key).to eq("2026-W49")
        end
      end
    end

    it "returns upcoming week on Friday through Sunday" do
      [ Date.new(2026, 12, 4), Date.new(2026, 12, 5), Date.new(2026, 12, 6) ].each do |weekend_day|
        travel_to weekend_day do
          expect(described_class.default_for_planning).to eq(described_class.upcoming)
          expect(described_class.default_for_planning.key).to eq("2026-W50")
        end
      end
    end
  end
end
