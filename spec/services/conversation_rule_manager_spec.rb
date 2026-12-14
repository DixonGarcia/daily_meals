require "rails_helper"

RSpec.describe ConversationRuleManager do
  include ActiveSupport::Testing::TimeHelpers

  let(:today) { Date.new(2026, 12, 14) } # Monday
  let(:horizon) { PlanningHorizon.new(today: today) }
  let(:session) { AiChatSession.create!(title: "Plan Semanal", mode: "menu", week_start_date: today) }
  let(:manager) { described_class.new }

  around do |example|
    travel_to(Time.zone.local(2026, 12, 14, 10, 0, 0)) { example.run }
  end

  describe "#apply_turn_rules!" do
    it "persists day_exception rules (all_day and per-slot) inside the 2-week horizon and rejects out-of-horizon dates" do
      rules = manager.apply_turn_rules!(
        session: session,
        horizon: horizon,
        raw_rules: [
          {
            "action" => "add",
            "kind" => "day_exception",
            "date" => "2026-12-17",
            "slot" => "all_day",
            "exception_kind" => "eating_out",
            "label" => "Fuera de casa",
            "text" => "El jueves comemos fuera"
          },
          {
            "action" => "add",
            "kind" => "day_exception",
            "date" => "2026-12-18",
            "slot" => "dinner",
            "exception_kind" => "delivery",
            "label" => "Pedido · Pizza",
            "text" => "El viernes pedimos pizza para cenar"
          },
          {
            "action" => "add",
            "kind" => "day_exception",
            "date" => "2027-01-15",
            "slot" => "all_day",
            "exception_kind" => "eating_out",
            "label" => "Fuera de casa",
            "text" => "Fecha fuera del horizonte"
          }
        ]
      )

      expect(rules.size).to eq(2)
      expect(session.reload.conversation_rules.size).to eq(2)

      thursday = rules.find { |r| r["date"] == "2026-12-17" }
      expect(thursday["id"]).to eq("rule-exc-2026-12-17-all_day")
      expect(thursday["kind"]).to eq("day_exception")
      expect(thursday["slot"]).to eq("all_day")
      expect(thursday["exception_kind"]).to eq("eating_out")
      expect(thursday["label"]).to eq("Fuera de casa")
      expect(thursday["date_label"]).to eq("Jueves 17 dic")

      friday = rules.find { |r| r["date"] == "2026-12-18" }
      expect(friday["id"]).to eq("rule-exc-2026-12-18-dinner")
      expect(friday["slot"]).to eq("dinner")
      expect(friday["exception_kind"]).to eq("delivery")
      expect(friday["label"]).to eq("Pedido · Pizza")
    end

    it "persists week_constraint rules and deduplicates repeated statements" do
      manager.apply_turn_rules!(
        session: session,
        horizon: horizon,
        raw_rules: [
          { "action" => "add", "kind" => "week_constraint", "label" => "Sin cerdo", "text" => "Esta semana sin cerdo" }
        ]
      )

      rules = manager.apply_turn_rules!(
        session: session,
        horizon: horizon,
        raw_rules: [
          { "action" => "add", "kind" => "week_constraint", "label" => "Sin cerdo", "text" => "esta semana sin cerdo" }
        ]
      )

      expect(rules.size).to eq(1)
      expect(rules.first["kind"]).to eq("week_constraint")
      expect(rules.first["label"]).to eq("Sin cerdo")
      expect(rules.first["text"]).to eq("Esta semana sin cerdo")
    end

    it "removes an existing rule when Gemini emits action: remove with its rule_id" do
      added = manager.apply_turn_rules!(
        session: session,
        horizon: horizon,
        raw_rules: [
          { "action" => "add", "kind" => "week_constraint", "label" => "Sin cerdo", "text" => "Esta semana sin cerdo" },
          {
            "action" => "add",
            "kind" => "day_exception",
            "date" => "2026-12-17",
            "slot" => "all_day",
            "exception_kind" => "eating_out",
            "label" => "Fuera de casa",
            "text" => "El jueves comemos fuera"
          }
        ]
      )
      pork_rule_id = added.find { |r| r["kind"] == "week_constraint" }["id"]

      remaining = manager.apply_turn_rules!(
        session: session,
        horizon: horizon,
        raw_rules: [
          { "action" => "remove", "rule_id" => pork_rule_id, "text" => "Quitar regla sin cerdo" }
        ]
      )

      expect(remaining.size).to eq(1)
      expect(remaining.first["date"]).to eq("2026-12-17")
      expect(session.reload.conversation_rules.size).to eq(1)
    end

    it "prevents conflicting all_day and per-slot exceptions on the same date while allowing lunch + dinner coexistence" do
      manager.apply_turn_rules!(
        session: session,
        horizon: horizon,
        raw_rules: [
          {
            "action" => "add",
            "kind" => "day_exception",
            "date" => "2026-12-17",
            "slot" => "all_day",
            "exception_kind" => "eating_out",
            "label" => "Fuera de casa",
            "text" => "El jueves comemos fuera"
          }
        ]
      )

      # Narrowing Thursday to lunch-only supersedes the all_day rule on that date
      narrowed = manager.apply_turn_rules!(
        session: session,
        horizon: horizon,
        raw_rules: [
          {
            "action" => "add",
            "kind" => "day_exception",
            "date" => "2026-12-17",
            "slot" => "lunch",
            "exception_kind" => "eating_out",
            "label" => "Almuerzo fuera",
            "text" => "Solo almorzamos fuera el jueves"
          }
        ]
      )
      expect(narrowed.map { |r| r["id"] }).to eq([ "rule-exc-2026-12-17-lunch" ])

      # Adding dinner on the same date coexists with lunch
      both_slots = manager.apply_turn_rules!(
        session: session,
        horizon: horizon,
        raw_rules: [
          {
            "action" => "add",
            "kind" => "day_exception",
            "date" => "2026-12-17",
            "slot" => "dinner",
            "exception_kind" => "delivery",
            "label" => "Pedido · Pizza",
            "text" => "Pedimos pizza el jueves para cenar"
          }
        ]
      )
      expect(both_slots.map { |r| r["id"] }).to contain_exactly("rule-exc-2026-12-17-lunch", "rule-exc-2026-12-17-dinner")

      # Upgrading back to all_day supersedes both lunch and dinner rules for that date
      full_day = manager.apply_turn_rules!(
        session: session,
        horizon: horizon,
        raw_rules: [
          {
            "action" => "add",
            "kind" => "day_exception",
            "date" => "2026-12-17",
            "slot" => "all_day",
            "exception_kind" => "eating_out",
            "label" => "Fuera de casa",
            "text" => "Todo el jueves fuera"
          }
        ]
      )
      expect(full_day.map { |r| r["id"] }).to eq([ "rule-exc-2026-12-17-all_day" ])
    end
  end

  describe "#remove_rule!" do
    it "removes the specified rule by ID and returns true, or false if not found" do
      added = manager.apply_turn_rules!(
        session: session,
        horizon: horizon,
        raw_rules: [
          { "action" => "add", "kind" => "week_constraint", "label" => "Sin cerdo", "text" => "Esta semana sin cerdo" }
        ]
      )
      rule_id = added.first["id"]

      expect(manager.remove_rule!(session: session, rule_id: rule_id)).to be(true)
      expect(session.reload.conversation_rules).to eq([])
      expect(manager.remove_rule!(session: session, rule_id: "nonexistent")).to be(false)
    end
  end
end
