module Agents
  module Evals
    # Deterministic offline LLM adapter for the Agent Eval Harness.
    # Reads real ToolRegistry responses from `contents`, builds valid weekly plans
    # honoring scenario rules, and intentionally exercises deterministic self-correction
    # on `dietary_self_correction` so the full Agents::Runner loop is verified with 0 network calls.
    class ScriptedAdapter
      # Initializes the scripted adapter for a specific evaluation scenario.
      #
      # @param scenario [Agents::Evals::Scenarios::Scenario]
      def initialize(scenario:)
        @scenario = scenario
        @turn = 0
      end

      # Returns the provider identifier recorded on evaluation AgentRuns.
      #
      # @return [String]
      def provider_name
        "eval-scripted"
      end

      # Simulates multi-turn Gemini function calling using real tool outputs from `contents`.
      #
      # @param system_instruction [String]
      # @param contents [Array<Hash>]
      # @param tool_declarations [Array<Hash>]
      # @param read_timeout [Integer]
      # @return [Hash]
      def chat_with_tools(system_instruction:, contents:, tool_declarations:, read_timeout: 45)
        @turn += 1
        responses = extract_tool_responses(contents)

        case @turn
        when 1
          build_turn(
            calls: [
              { name: "get_pantry_inventory", args: {} },
              { name: "get_recent_meal_history", args: { "weeks" => 2 } },
              { name: "get_diet_guidelines", args: {} },
              { name: "search_dishes", args: {} }
            ],
            input_tokens: 420,
            output_tokens: 95
          )
        when 2
          if @scenario.expect_self_correction
            invalid_plan = build_plan_from_responses(responses, inject_forbidden_dish: true)
            build_turn(
              calls: [ { name: "validate_plan", args: { "proposed_plan" => invalid_plan } } ],
              input_tokens: 680,
              output_tokens: 180
            )
          else
            valid_plan = build_plan_from_responses(responses, inject_forbidden_dish: false)
            calls = [ { name: "validate_plan", args: { "proposed_plan" => valid_plan } } ]
            if @scenario.required_tools.include?("preview_shopping_list")
              calls << { name: "preview_shopping_list", args: { "proposed_plan" => valid_plan } }
            end
            build_turn(calls: calls, input_tokens: 650, output_tokens: 190)
          end
        when 3
          valid_plan = build_plan_from_responses(responses, inject_forbidden_dish: false)
          if @scenario.expect_self_correction
            build_turn(
              calls: [
                { name: "validate_plan", args: { "proposed_plan" => valid_plan } },
                {
                  name: "save_weekly_draft",
                  args: {
                    "week" => @scenario.target_week_key,
                    "plan" => valid_plan,
                    "rationale" => "Borrador autocorregido respetando estrictamente las restricciones de dieta y aprovechando la despensa."
                  }
                }
              ],
              input_tokens: 720,
              output_tokens: 210
            )
          else
            build_turn(
              calls: [
                {
                  name: "save_weekly_draft",
                  args: {
                    "week" => @scenario.target_week_key,
                    "plan" => valid_plan,
                    "rationale" => "Borrador semanal optimizado priorizando frescos en nevera, variedad reciente y compras mínimas."
                  }
                }
              ],
              input_tokens: 580,
              output_tokens: 160
            )
          end
        else
          build_turn(calls: [], text: "Draft saved.", input_tokens: 100, output_tokens: 20)
        end
      end

      private

      # Formats a Gemini-compatible adapter turn payload.
      #
      # @param calls [Array<Hash>] Function call specifications (`{ name:, args: }`).
      # @param text [String] Optional assistant text response when no function calls are emitted.
      # @param input_tokens [Integer] Simulated prompt token count.
      # @param output_tokens [Integer] Simulated candidate token count.
      # @return [Hash]
      def build_turn(calls:, text: "", input_tokens: 200, output_tokens: 60)
        raw_parts = calls.map { |c| { "functionCall" => { "name" => c[:name], "args" => c[:args] } } }
        raw_parts << { "text" => text } if raw_parts.empty?

        {
          model: "eval-scripted-v1",
          text: text,
          function_calls: calls.map { |c| c.merge(thought_signature: nil) },
          raw_model_content: { "role" => "model", "parts" => raw_parts },
          usage: { input_tokens: input_tokens, output_tokens: output_tokens }
        }
      end

      # Extracts tool response payloads keyed by tool name from prior conversation turns.
      #
      # @param contents [Array<Hash>]
      # @return [Hash{String => Hash}]
      def extract_tool_responses(contents)
        result = {}
        Array(contents).each do |msg|
          Array(msg[:parts] || msg["parts"]).each do |part|
            fr = part[:functionResponse] || part["functionResponse"]
            next unless fr

            result[(fr[:name] || fr["name"]).to_s] = fr[:response] || fr["response"] || {}
          end
        end
        result
      end

      # Builds a deterministic Monday..Sunday plan from actual search_dishes / pantry / history / diet tool outputs.
      #
      # @param responses [Hash{String => Hash}]
      # @param inject_forbidden_dish [Boolean]
      # @return [Array<Hash>]
      def build_plan_from_responses(responses, inject_forbidden_dish: false)
        dishes = Array(responses.dig("search_dishes", :dishes) || responses.dig("search_dishes", "dishes"))
        return [] if dishes.empty?

        recent_cooked = collect_recent_cooked_names(responses["get_recent_meal_history"])
        stale_names = collect_stale_ingredient_names(responses["get_pantry_inventory"])
        pantry_names = collect_pantry_ingredient_names(responses["get_pantry_inventory"])
        forbidden_dish = dishes.find { |d| d[:name].to_s.downcase.include?("cerdo") }

        eligible = dishes.reject do |d|
          name_down = d[:name].to_s.downcase
          recent_cooked.include?(name_down) || (!inject_forbidden_dish && name_down.include?("cerdo"))
        end
        eligible = dishes if eligible.empty?

        ranked = eligible.sort_by do |d|
          ing_names = Array(d[:ingredients]).map { |i| i[:name].to_s.downcase }
          stale_hits = ing_names.count { |n| stale_names.include?(n) }
          pantry_hits = ing_names.count { |n| pantry_names.include?(n) }
          [ -stale_hits, -pantry_hits, d[:id].to_i ]
        end

        pool = ranked.dup
        if inject_forbidden_dish && forbidden_dish
          pool.delete_if { |d| d[:id] == forbidden_dish[:id] }
          pool.unshift(forbidden_dish)
        end

        MealPlan::DAYS_OF_WEEK.each_with_index.map do |day, idx|
          lunch = pool[(idx * 2) % pool.size]
          dinner = pool[((idx * 2) + 1) % pool.size]
          {
            "day" => day,
            "lunch_dish_id" => lunch[:id].to_i,
            "dinner_dish_id" => dinner[:id].to_i
          }
        end
      end

      # Collects lowercased names of recently cooked dishes from get_recent_meal_history payload.
      #
      # @param history_payload [Hash, nil]
      # @return [Set<String>]
      def collect_recent_cooked_names(history_payload)
        names = Set.new
        Array(history_payload&.dig(:weeks)).each do |week|
          Array(week[:days]).each do |day|
            names << day[:lunch].downcase if day[:lunch].present? && day[:lunch_cooked]
            names << day[:dinner].downcase if day[:dinner].present? && day[:dinner_cooked]
          end
        end
        names
      end

      # Collects lowercased names of stale perishable ingredients from get_pantry_inventory payload.
      #
      # @param pantry_payload [Hash, nil]
      # @return [Set<String>]
      def collect_stale_ingredient_names(pantry_payload)
        Array(pantry_payload&.dig(:stale_perishables)).map { |i| i[:name].to_s.downcase }.to_set
      end

      # Collects lowercased names of all in_stock/low ingredients from get_pantry_inventory payload.
      #
      # @param pantry_payload [Hash, nil]
      # @return [Set<String>]
      def collect_pantry_ingredient_names(pantry_payload)
        items = Array(pantry_payload&.dig(:in_stock)) + Array(pantry_payload&.dig(:low_stock))
        items.map { |i| i[:name].to_s.downcase }.to_set
      end
    end
  end
end
