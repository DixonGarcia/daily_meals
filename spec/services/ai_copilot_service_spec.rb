require 'rails_helper'

RSpec.describe AiCopilotService do
  let!(:dish1) { Dish.create!(name: 'Carne molida con papas', category: 'Lunch') }
  let!(:dish2) { Dish.create!(name: 'Pasta boloñesa', category: 'Dinner') }
  let(:service) { described_class.new }

  describe '#export_catalog' do
    it 'exports all dishes and includes user restrictions' do
      result = service.export_catalog('Plan Monday to Friday. No chicken.')

      expect(result[:restrictions]).to eq('Plan Monday to Friday. No chicken.')
      expect(result[:dish_catalog]).to be_an(Array)
      expect(result[:dish_catalog].size).to eq(2)
      expect(result[:dish_catalog]).to include(
        { id: dish1.id, name: 'Carne molida con papas', category: 'Lunch', categories: [ 'Lunch' ] },
        { id: dish2.id, name: 'Pasta boloñesa', category: 'Dinner', categories: [ 'Dinner' ] }
      )
    end
  end

  describe '#import_plan' do
    it 'imports a valid JSON payload and updates MealPlan records' do
      payload = {
        status: 'success',
        meal_plan: [
          { day: 'Monday', lunch_dish_id: dish1.id, dinner_dish_id: dish2.id },
          { day: 'Tuesday', lunch_dish_id: dish2.id, dinner_dish_id: nil }
        ]
      }.to_json

      expect(service.import_plan(payload)).to be true

      monday_plan = MealPlan.find_by!(date: PlanningWeek.current.date_for_weekday('Monday'))
      expect(monday_plan.lunch_dish).to eq(dish1)
      expect(monday_plan.dinner_dish).to eq(dish2)

      tuesday_plan = MealPlan.find_by!(date: PlanningWeek.current.date_for_weekday('Tuesday'))
      expect(tuesday_plan.lunch_dish).to eq(dish2)
      expect(tuesday_plan.dinner_dish).to be_nil
    end

    it 'returns false and rolls back if payload is invalid JSON' do
      expect(service.import_plan('invalid json')).to be false
      expect(MealPlan.count).to eq(0)
    end
  end

  describe '#converse! (Phase 1 discussing & Phase 3 refinement)' do
    let(:chat_session) { AiChatSession.create!(title: 'Planificación Semanal') }
    let(:gemini_client) { instance_double(GeminiClient) }
    let(:service_with_client) { described_class.new(gemini_client: gemini_client) }

    it 'in Phase 1 (discussing) calls generate_discussion_response, updates shortlist/ready_to_generate, and NEVER writes proposed_plan' do
      allow(gemini_client).to receive(:generate_discussion_response).and_return({
        reply: 'Anoté Carne molida con papas y Pollo al curry. ¿Algún día ocupado?',
        new_dishes: [
          {
            'name' => 'Pollo al curry',
            'categories' => [ 'Lunch' ],
            'ingredients' => [
              { 'name' => 'Pechuga de pollo', 'supermarket_section' => 'Carnicería', 'suggested_quantity' => '150g' },
              { 'name' => 'Leche de coco', 'supermarket_section' => 'Sección inventada', 'suggested_quantity' => '1 lata' }
            ]
          }
        ],
        shortlisted_dish_ids: [ dish1.id, 999_999 ],
        shortlisted_new_dish_names: [ 'Pollo al curry', 'carne molida con papas' ],
        ready_to_generate: true
      })

      params_hash = { 'days_scope' => 'weekdays', 'include_lunch' => true, 'include_dinner' => true, 'avoid_repetition' => true }
      assistant_msg = service_with_client.converse!(
        session: chat_session,
        user_message: 'Tengo carne molida y quiero probar pollo al curry',
        parameters: params_hash
      )

      expect(chat_session.ai_chat_messages.count).to eq(2)
      expect(assistant_msg.role).to eq('assistant')
      expect(assistant_msg.proposed_plan).to eq([])

      chat_session.reload
      expect(chat_session.discussing?).to be true
      expect(chat_session.proposed_plan).to eq([])
      expect(chat_session.ready_to_generate?).to be true
      expect(chat_session.shortlist).to eq([
        { 'dish_id' => dish1.id, 'name' => 'Carne molida con papas' },
        { 'dish_id' => nil, 'name' => 'Pollo al curry' }
      ])
      expect(chat_session.proposed_dishes.size).to eq(1)
      expect(chat_session.proposed_dishes.first['ingredients'].last['supermarket_section']).to eq('Otros')
    end

    it 'does not persist an orphaned user message when GeminiClient raises ApiError' do
      allow(gemini_client).to receive(:generate_discussion_response).and_raise(GeminiClient::ApiError.new('HTTP 500'))

      expect {
        service_with_client.converse!(
          session: chat_session,
          user_message: 'Mensaje fallido',
          parameters: {}
        )
      }.to raise_error(GeminiClient::ApiError)

      expect(chat_session.ai_chat_messages.count).to eq(0)
    end

    it 'in Phase 3 (proposed) calls generate_plan_response with refinement context and updates proposed_plan' do
      chat_session.update!(
        phase: 'proposed',
        proposed_plan: [
          { 'day' => 'Monday', 'lunch_dish_id' => dish1.id, 'dinner_dish_id' => dish2.id }
        ]
      )

      captured_instruction = nil
      allow(gemini_client).to receive(:generate_plan_response) do |args|
        captured_instruction = args[:system_instruction]
        {
          reply: 'Cambié la cena del lunes por Carne molida con papas.',
          new_dishes: [],
          meal_plan: [
            { 'day' => 'Monday', 'lunch_dish_id' => dish1.id, 'dinner_dish_id' => dish1.id }
          ]
        }
      end

      service_with_client.converse!(
        session: chat_session,
        user_message: 'Cambia la cena del lunes',
        parameters: {}
      )

      expect(captured_instruction).to include('CURRENT_PROPOSED_PLAN')
      chat_session.reload
      expect(chat_session.proposed?).to be true
      expect(chat_session.proposed_plan).to eq([
        { 'day' => 'Monday', 'lunch_dish_id' => dish1.id, 'dinner_dish_id' => dish1.id }
      ])
    end
  end

  describe '#generate_menu! (Phase 2)' do
    let(:gemini_client) { instance_double(GeminiClient) }
    let(:service_with_client) { described_class.new(gemini_client: gemini_client) }

    it 'uses shortlist + history + RECENT_WEEKS, transitions to proposed, and resets ready_to_generate' do
      chat_session = AiChatSession.create!(
        title: 'Plan semanal',
        week_start_date: Date.new(2026, 12, 7),
        shortlist: [ { 'dish_id' => dish1.id, 'name' => dish1.name } ],
        ready_to_generate: true
      )
      chat_session.ai_chat_messages.create!(role: 'user', content: 'Quiero carne molida esta semana')

      captured_instruction = nil
      allow(gemini_client).to receive(:generate_plan_response) do |args|
        captured_instruction = args[:system_instruction]
        {
          reply: '¡Menú semanal listo!',
          new_dishes: [],
          meal_plan: [
            { 'day' => 'Monday', 'lunch_dish_id' => dish1.id, 'dinner_dish_id' => 999_999 },
            { 'day' => 'Tuesday', 'lunch_dish_id' => dish2.id, 'dinner_dish_id' => dish1.id }
          ]
        }
      end

      msg = service_with_client.generate_menu!(session: chat_session)

      expect(msg.role).to eq('assistant')
      expect(captured_instruction).to include('SHORTLIST')
      expect(captured_instruction).to include(dish1.name)
      expect(captured_instruction).to include('RECENT_WEEKS')

      chat_session.reload
      expect(chat_session.proposed?).to be true
      expect(chat_session.ready_to_generate?).to be false
      expect(chat_session.proposed_plan).to eq([
        { 'day' => 'Monday', 'lunch_dish_id' => dish1.id, 'dinner_dish_id' => nil },
        { 'day' => 'Tuesday', 'lunch_dish_id' => dish2.id, 'dinner_dish_id' => dish1.id }
      ])
    end
  end

  describe '#remove_shortlist_item! and #back_to_discussion!' do
    it 'removes a shortlisted item case-insensitively and persists' do
      chat_session = AiChatSession.create!(
        title: 'Shortlist',
        shortlist: [
          { 'dish_id' => dish1.id, 'name' => 'Carne molida con papas' },
          { 'dish_id' => nil, 'name' => 'Tacos de pescado' }
        ]
      )

      service.remove_shortlist_item!(chat_session, name: 'tacos de pescado')

      expect(chat_session.reload.shortlist).to eq([
        { 'dish_id' => dish1.id, 'name' => 'Carne molida con papas' }
      ])
    end

    it 'transitions from proposed back to discussing while keeping shortlist and proposed_dishes' do
      chat_session = AiChatSession.create!(
        title: 'Volver a conversar',
        phase: 'proposed',
        shortlist: [ { 'dish_id' => dish1.id, 'name' => dish1.name } ],
        proposed_dishes: [ { 'name' => 'Tacos', 'categories' => [ 'Dinner' ], 'ingredients' => [] } ],
        proposed_plan: [ { 'day' => 'Monday', 'lunch_dish_id' => dish1.id } ]
      )

      service.back_to_discussion!(chat_session)

      chat_session.reload
      expect(chat_session.discussing?).to be true
      expect(chat_session.proposed_plan).to eq([])
      expect(chat_session.shortlist.size).to eq(1)
      expect(chat_session.proposed_dishes.size).to eq(1)
    end
  end

  describe '#apply_session_plan!' do
    it 'applies a proposed session plan to MealPlan and resets phase, shortlist, and status' do
      chat_session = AiChatSession.create!(
        title: 'Plan Semanal',
        phase: 'proposed',
        week_start_date: PlanningWeek.current.start_date,
        shortlist: [ { 'dish_id' => dish1.id, 'name' => dish1.name } ],
        ready_to_generate: true,
        proposed_plan: [
          { 'day' => 'Wednesday', 'lunch_dish_id' => dish1.id, 'dinner_dish_id' => dish2.id }
        ]
      )

      expect(service.apply_session_plan!(chat_session)).to be true
      chat_session.reload
      expect(chat_session.applied?).to be true
      expect(chat_session.discussing?).to be true
      expect(chat_session.proposed_plan).to eq([])
      expect(chat_session.shortlist).to eq([])
      expect(chat_session.ready_to_generate?).to be false

      wednesday = MealPlan.find_by!(date: chat_session.target_week.date_for_weekday('Wednesday'))
      expect(wednesday.lunch_dish).to eq(dish1)
      expect(wednesday.dinner_dish).to eq(dish2)
    end

    it 'applies user plan_overrides including catalog IDs, new:<name>, and blank (untouched) slots' do
      MealPlan.create!(date: PlanningWeek.current.date_for_weekday('Thursday'), lunch_dish: dish1, dinner_dish: dish2)

      chat_session = AiChatSession.create!(
        title: 'Plan con Overrides',
        phase: 'proposed',
        week_start_date: PlanningWeek.current.start_date,
        proposed_dishes: [
          {
            'name' => 'Pollo al curry',
            'categories' => [ 'Lunch', 'Dinner' ],
            'ingredients' => [
              { 'name' => 'Pechuga de pollo', 'supermarket_section' => 'Carnicería', 'suggested_quantity' => '150g' }
            ]
          }
        ],
        proposed_plan: [
          { 'day' => 'Thursday', 'lunch_dish_id' => dish2.id, 'dinner_dish_id' => dish1.id }
        ]
      )

      plan_overrides = {
        'Thursday' => {
          'lunch_dish_id' => '',
          'dinner_dish_id' => 'new:Pollo al curry'
        }
      }

      expect(service.apply_session_plan!(chat_session, plan_overrides: plan_overrides)).to be true

      new_dish = Dish.find_by!(name: 'Pollo al curry')
      thursday = MealPlan.find_by!(date: chat_session.target_week.date_for_weekday('Thursday'))
      expect(thursday.lunch_dish).to eq(dish1) # blank override preserved existing lunch
      expect(thursday.dinner_dish).to eq(new_dish)
    end

    it 'creates new dishes and checked ingredients with overridden quantities and links them to MealPlan' do
      existing_ing = Ingredient.create!(name: 'Pechuga de pollo', supermarket_section: 'Carnicería')

      chat_session = AiChatSession.create!(
        title: 'Plan con Platos Nuevos',
        phase: 'proposed',
        week_start_date: PlanningWeek.current.start_date,
        proposed_dishes: [
          {
            'name' => 'Pollo al curry',
            'category' => 'Lunch',
            'ingredients' => [
              { 'name' => 'pechuga de pollo', 'supermarket_section' => 'Carnicería', 'suggested_quantity' => '500g' },
              { 'name' => 'Leche de coco', 'supermarket_section' => 'Víveres', 'suggested_quantity' => '1 lata' },
              { 'name' => 'Cilantro', 'supermarket_section' => 'Verdulería', 'suggested_quantity' => '1 manojo' }
            ]
          }
        ],
        proposed_plan: [
          { 'day' => 'Thursday', 'lunch_dish_id' => nil, 'lunch_new_dish_name' => 'Pollo al curry', 'dinner_dish_id' => dish2.id }
        ]
      )

      overrides = {
        '0' => {
          'included' => '1',
          'name' => 'Pollo al curry',
          'category' => 'Lunch',
          'ingredients' => {
            '0' => { 'included' => '1', 'name' => 'pechuga de pollo', 'supermarket_section' => 'Carnicería', 'suggested_quantity' => '750g' },
            '1' => { 'included' => '1', 'name' => 'Leche de coco', 'supermarket_section' => 'Víveres', 'suggested_quantity' => '2 latas' },
            '2' => { 'included' => '0', 'name' => 'Cilantro', 'supermarket_section' => 'Verdulería', 'suggested_quantity' => '1 manojo' }
          }
        }
      }

      expect {
        expect(service.apply_session_plan!(chat_session, dish_overrides: overrides)).to be true
      }.to change(Dish, :count).by(1).and change(Ingredient, :count).by(1)

      new_dish = Dish.find_by!(name: 'Pollo al curry')
      expect(new_dish.ingredients).to contain_exactly(existing_ing, Ingredient.find_by!(name: 'Leche de coco'))
      expect(new_dish.dish_ingredients.find_by(ingredient: existing_ing).suggested_quantity).to eq('750g')
      expect(Ingredient.find_by(name: 'Cilantro')).to be_nil

      thursday = MealPlan.find_by!(date: chat_session.target_week.date_for_weekday('Thursday'))
      expect(thursday.lunch_dish).to eq(new_dish)
      expect(thursday.dinner_dish).to eq(dish2)
    end

    it 'in discussing phase persists proposed_dishes only, clears proposed_dishes, stays in discussing, and does not touch MealPlan' do
      MealPlan.create!(date: PlanningWeek.current.date_for_weekday('Monday'), lunch_dish: dish1, dinner_dish: dish2)
      chat_session = AiChatSession.create!(
        title: 'Solo platos en discusión',
        phase: 'discussing',
        shortlist: [ { 'dish_id' => nil, 'name' => 'Pescado al vapor' } ],
        proposed_dishes: [
          {
            'name' => 'Pescado al vapor',
            'categories' => [ 'Lunch', 'Dinner' ],
            'ingredients' => [
              { 'name' => 'Pescado', 'supermarket_section' => 'Carnicería', 'suggested_quantity' => '300g' }
            ]
          }
        ]
      )

      expect(service.apply_session_plan!(chat_session)).to be true
      expect(Dish.find_by!(name: 'Pescado al vapor').categories).to eq([ 'Lunch', 'Dinner' ])

      chat_session.reload
      expect(chat_session.discussing?).to be true
      expect(chat_session.proposed_dishes).to eq([])
      expect(chat_session.shortlist.size).to eq(1)

      monday = MealPlan.find_by!(date: PlanningWeek.current.date_for_weekday('Monday'))
      expect(monday.lunch_dish).to eq(dish1)
      expect(monday.dinner_dish).to eq(dish2)
    end
  end

  describe '#suggest_ingredients_for_dish' do
    let(:gemini_client) { instance_double(GeminiClient) }
    let(:service_with_client) { described_class.new(gemini_client: gemini_client) }

    it 'returns normalized category and ingredients with existing ingredient IDs matched' do
      existing = Ingredient.create!(name: 'Carne molida', supermarket_section: 'Carnicería')
      allow(gemini_client).to receive(:suggest_dish_ingredients).and_return({
        category: 'Dinner',
        ingredients: [
          { 'name' => 'carne molida', 'supermarket_section' => 'Carnicería', 'suggested_quantity' => '400g' },
          { 'name' => 'Tortillas de maíz', 'supermarket_section' => 'Panadería', 'suggested_quantity' => '1 paquete' }
        ]
      })

      result = service_with_client.suggest_ingredients_for_dish('Tacos de carne')
      expect(result[:category]).to eq('Dinner')
      expect(result[:categories]).to eq([ 'Dinner' ])
      expect(result[:ingredients].first[:ingredient_id]).to eq(existing.id)
      expect(result[:ingredients].first[:name]).to eq('Carne molida')
      expect(result[:ingredients].last[:ingredient_id]).to be_nil
      expect(result[:ingredients].last[:name]).to eq('Tortillas de maíz')
    end
  end

  describe 'FEAT-06 slot preservation, duplicate-day merging & multi-category' do
    let(:gemini_client) { instance_double(GeminiClient) }
    let(:service_with_client) { described_class.new(gemini_client: gemini_client) }

    it 'merges duplicate day entries returned by Gemini and preserves existing lunch when updating only dinner' do
      MealPlan.create!(date: PlanningWeek.current.date_for_weekday('Monday'), lunch_dish: dish1, dinner_dish: nil)
      chat_session = AiChatSession.create!(
        title: 'Solo cenas',
        week_start_date: PlanningWeek.current.start_date,
        parameters: { 'days_scope' => 'weekdays', 'include_lunch' => false, 'include_dinner' => true, 'avoid_repetition' => true }
      )

      allow(gemini_client).to receive(:generate_plan_response).and_return({
        reply: 'Cenas listas sin tocar almuerzos.',
        new_dishes: [
          {
            'name' => 'Hígado encebollado',
            'categories' => [ 'Lunch', 'Dinner' ],
            'ingredients' => [
              { 'name' => 'Hígado', 'supermarket_section' => 'Carnicería', 'suggested_quantity' => '250g' }
            ]
          }
        ],
        meal_plan: [
          { 'day' => 'Monday', 'lunch_dish_id' => dish1.id, 'dinner_dish_id' => nil },
          { 'day' => 'Monday', 'lunch_dish_id' => nil, 'dinner_new_dish_name' => 'Hígado encebollado' }
        ]
      })

      service_with_client.generate_menu!(
        session: chat_session,
        parameters: { 'days_scope' => 'weekdays', 'include_lunch' => false, 'include_dinner' => true }
      )

      chat_session.reload
      expect(chat_session.proposed_plan.size).to eq(1)
      expect(chat_session.proposed_dishes.first['categories']).to eq([ 'Lunch', 'Dinner' ])

      expect(service_with_client.apply_session_plan!(chat_session)).to be true

      monday = MealPlan.find_by!(date: PlanningWeek.current.date_for_weekday('Monday'))
      expect(monday.lunch_dish).to eq(dish1)
      expect(monday.dinner_dish.name).to eq('Hígado encebollado')
      expect(monday.dinner_dish.categories).to eq([ 'Lunch', 'Dinner' ])

      chat_session.reload
      expect(chat_session.proposed_plan).to eq([])
      expect(chat_session.proposed_dishes).to eq([])
    end
  end

  describe 'FEAT-10 household diet profile injection' do
    let(:gemini_client) { instance_double(GeminiClient) }
    let(:service_with_client) { described_class.new(gemini_client: gemini_client) }

    it 'injects HouseholdSetting diet_guidelines and servings_multiplier into Gemini system instruction' do
      HouseholdSetting.current.update!(
        servings_multiplier: 2,
        diet_guidelines: 'Pareja joven en Venezuela. Priorizar meal prep en 2 tandas.'
      )
      chat_session = AiChatSession.create!(title: 'Plan semanal')

      captured_instruction = nil
      allow(gemini_client).to receive(:generate_discussion_response) do |args|
        captured_instruction = args[:system_instruction]
        { reply: 'Listo.', new_dishes: [], shortlisted_dish_ids: [], shortlisted_new_dish_names: [], ready_to_generate: false }
      end

      service_with_client.converse!(
        session: chat_session,
        user_message: 'Arma mi semana',
        parameters: { 'days_scope' => 'weekdays', 'include_lunch' => true, 'include_dinner' => true }
      )

      expect(captured_instruction).to include('Pareja joven en Venezuela. Priorizar meal prep en 2 tandas.')
      expect(captured_instruction).to include('Household size: 2')
    end
  end

  describe 'FEAT-12 target week persistence, recent weeks context, and target-week apply' do
    let(:gemini_client) { instance_double(GeminiClient) }
    let(:service_with_client) { described_class.new(gemini_client: gemini_client) }

    it 'persists target_week, injects target schedule and RECENT_WEEKS into Gemini prompt, and applies to target_week' do
      MealPlan.create!(date: Date.new(2026, 11, 24), lunch_dish: dish1)
      MealPlan.create!(date: Date.new(2026, 12, 1), dinner_dish: dish2)
      MealPlan.create!(date: Date.new(2026, 12, 7), lunch_dish: dish2)

      chat_session = AiChatSession.create!(title: 'Plan próxima semana', week_start_date: Date.new(2026, 11, 30))

      captured_instruction = nil
      allow(gemini_client).to receive(:generate_plan_response) do |args|
        captured_instruction = args[:system_instruction]
        {
          reply: 'Menú listo para la próxima semana.',
          new_dishes: [],
          meal_plan: [
            { 'day' => 'Wednesday', 'lunch_dish_id' => dish1.id, 'dinner_dish_id' => dish2.id }
          ]
        }
      end

      service_with_client.generate_menu!(
        session: chat_session,
        parameters: { 'days_scope' => 'weekdays', 'include_lunch' => true, 'include_dinner' => true },
        target_week: '2026-W50'
      )

      expect(chat_session.reload.week_start_date).to eq(Date.new(2026, 12, 7))
      expect(captured_instruction).to include('Target week: 2026-W50')
      expect(captured_instruction).to include('RECENT_WEEKS')
      expect(captured_instruction).to include('2026-W48')
      expect(captured_instruction).to include('2026-W49')
      expect(captured_instruction).to include(dish1.name)
      expect(captured_instruction).to include(dish2.name)
      expect(captured_instruction).to include("\"lunch_dish_id\":#{dish2.id}")

      expect(service_with_client.apply_session_plan!(chat_session)).to be true
      w50_wednesday = MealPlan.find_by!(date: Date.new(2026, 12, 9))
      expect(w50_wednesday.lunch_dish).to eq(dish1)
      expect(w50_wednesday.dinner_dish).to eq(dish2)
      expect(MealPlan.find_by(date: Date.new(2026, 12, 2))).to be_nil
    end
  end

  describe 'FEAT-13 cooked status context in RECENT_WEEKS' do
    let(:gemini_client) { instance_double(GeminiClient) }
    let(:service_with_client) { described_class.new(gemini_client: gemini_client) }

    it 'passes lunch_cooked and dinner_cooked flags in RECENT_WEEKS and instructs Gemini to distinguish cooked vs uncooked dishes' do
      MealPlan.create!(
        date: Date.new(2026, 12, 1),
        lunch_dish: dish1,
        lunch_cooked: false,
        dinner_dish: dish2,
        dinner_cooked: true
      )
      chat_session = AiChatSession.create!(title: 'Plan próxima semana', week_start_date: Date.new(2026, 12, 7))

      captured_instruction = nil
      allow(gemini_client).to receive(:generate_plan_response) do |args|
        captured_instruction = args[:system_instruction]
        { reply: 'Listo.', new_dishes: [], meal_plan: [] }
      end

      service_with_client.generate_menu!(
        session: chat_session,
        parameters: { 'days_scope' => 'weekdays', 'include_lunch' => true, 'include_dinner' => true },
        target_week: '2026-W50'
      )

      expect(captured_instruction).to include('"lunch_cooked":false')
      expect(captured_instruction).to include('"dinner_cooked":true')
      expect(captured_instruction).to include('cooked')
    end
  end

  describe 'FEAT-19 pantry inventory context and prioritize_pantry' do
    include ActiveSupport::Testing::TimeHelpers

    let(:gemini_client) { instance_double(GeminiClient) }
    let(:service_with_client) { described_class.new(gemini_client: gemini_client) }

    it 'injects PANTRY_INVENTORY, CURRENT_DATE_CARACAS, temporal guidance, and prioritize_pantry into prompts' do
      travel_to Time.zone.local(2026, 12, 4, 10, 0, 0) do
        Ingredient.create!(
          name: 'Pechuga de pollo',
          supermarket_section: 'Carnicería',
          pantry_staple: false,
          stock_status: 'in_stock',
          stock_quantity: '1 kg',
          stock_updated_at: 1.day.ago
        )
        chat_session = AiChatSession.create!(title: 'Plan con despensa', week_start_date: Date.new(2026, 12, 7))

        captured_instruction = nil
        allow(gemini_client).to receive(:generate_discussion_response) do |args|
          captured_instruction = args[:system_instruction]
          {
            reply: 'Podemos usar tu pechuga de pollo.',
            new_dishes: [],
            shortlisted_dish_ids: [],
            shortlisted_new_dish_names: [],
            ready_to_generate: false
          }
        end

        service_with_client.converse!(
          session: chat_session,
          user_message: 'Usa lo que tenemos en la nevera',
          parameters: { 'prioritize_pantry' => true },
          target_week: '2026-W50'
        )

        expect(captured_instruction).to include('CURRENT_DATE_CARACAS: 2026-12-04')
        expect(captured_instruction).to include('PANTRY_INVENTORY')
        expect(captured_instruction).to include('Pechuga de pollo')
        expect(captured_instruction).to include('1 kg')
        expect(captured_instruction).to include('Prioritize pantry: YES')
      end
    end

    it 'injects AD_HOC_PANTRY_AND_LEFTOVERS with early-week priority guidance into discussion and plan prompts' do
      travel_to Time.zone.local(2026, 12, 9, 10, 0, 0) do
        PantryItem.create!(
          name: 'Sobras de pasta',
          stock_status: 'in_stock',
          stock_quantity: '2 porciones',
          notes: 'Hecha ayer',
          stock_updated_at: 1.day.ago
        )
        PantryItem.create!(
          name: 'Salsa vieja',
          stock_status: 'in_stock',
          stock_updated_at: 8.days.ago
        )
        PantryItem.create!(
          name: 'Arroz agotado',
          stock_status: 'out_of_stock',
          stock_updated_at: 1.day.ago
        )

        chat_session = AiChatSession.create!(title: 'Plan con sobras', week_start_date: Date.new(2026, 12, 7))
        captured_discussion = nil
        allow(gemini_client).to receive(:generate_discussion_response) do |args|
          captured_discussion = args[:system_instruction]
          {
            reply: 'Aprovechemos las sobras de pasta al inicio de la semana.',
            new_dishes: [],
            shortlisted_dish_ids: [],
            shortlisted_new_dish_names: [],
            ready_to_generate: true
          }
        end

        service_with_client.converse!(
          session: chat_session,
          user_message: '¿Qué comemos esta semana?',
          parameters: { 'prioritize_pantry' => true },
          target_week: '2026-W50'
        )

        expect(captured_discussion).to include('AD_HOC_PANTRY_AND_LEFTOVERS')
        expect(captured_discussion).to include('Sobras de pasta')
        expect(captured_discussion).to include('2 porciones')
        expect(captured_discussion).to include('Salsa vieja')
        expect(captured_discussion).not_to include('Arroz agotado')
        expect(captured_discussion).to include('early in the week')

        captured_plan = nil
        allow(gemini_client).to receive(:generate_plan_response) do |args|
          captured_plan = args[:system_instruction]
          { reply: 'Plan listo.', new_dishes: [], meal_plan: [] }
        end

        service_with_client.generate_menu!(session: chat_session)
        expect(captured_plan).to include('AD_HOC_PANTRY_AND_LEFTOVERS')
        expect(captured_plan).to include('Sobras de pasta')
        expect(captured_plan).to include('early in the week')
      end
    end
  end
end
