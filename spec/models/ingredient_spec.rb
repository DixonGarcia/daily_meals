require 'rails_helper'

RSpec.describe Ingredient, type: :model do
  describe 'validations' do
    it 'is valid with valid attributes' do
      ingredient = Ingredient.new(name: 'Carne molida', supermarket_section: 'Carnicería')
      expect(ingredient).to be_valid
    end

    it 'accepts Charcutería as a valid supermarket_section' do
      ingredient = Ingredient.new(name: 'Queso blanco', supermarket_section: 'Charcutería')
      expect(ingredient).to be_valid
    end

    it 'defaults pantry_staple to false and supports positive predicate pantry_staple?' do
      fresh = Ingredient.create!(name: 'Papa', supermarket_section: 'Verdulería')
      staple = Ingredient.create!(name: 'Aceite de oliva', supermarket_section: 'Despensa', pantry_staple: true)

      expect(fresh.pantry_staple?).to be(false)
      expect(staple.pantry_staple?).to be(true)
    end

    it 'orders SECTIONS in canonical Venezuelan market stop sequence' do
      expect(Ingredient::SECTIONS.first(3)).to eq([ 'Verdulería', 'Carnicería', 'Charcutería' ])
    end

    it 'is invalid without a name' do
      ingredient = Ingredient.new(name: nil, supermarket_section: 'Carnicería')
      expect(ingredient).not_to be_valid
    end

    it 'is invalid without a supermarket_section' do
      ingredient = Ingredient.new(name: 'Carne molida', supermarket_section: nil)
      expect(ingredient).not_to be_valid
    end

    it 'enforces uniqueness of name' do
      Ingredient.create!(name: 'Carne molida', supermarket_section: 'Carnicería')
      duplicate = Ingredient.new(name: 'Carne molida', supermarket_section: 'Víveres')
      expect(duplicate).not_to be_valid
    end
  end

  describe 'associations' do
    it 'has many dish_ingredients' do
      association = described_class.reflect_on_association(:dish_ingredients)
      expect(association.macro).to eq :has_many
    end

    it 'has many dishes through dish_ingredients' do
      association = described_class.reflect_on_association(:dishes)
      expect(association.macro).to eq :has_many
      expect(association.options[:through]).to eq :dish_ingredients
    end
  end

  describe 'pantry stock tracking' do
    include ActiveSupport::Testing::TimeHelpers

    it 'defaults stock_status to out_of_stock and validates allowed values and quantity length' do
      ingredient = Ingredient.create!(name: 'Plátano maduro', supermarket_section: 'Verdulería')
      expect(ingredient.stock_status).to eq('out_of_stock')
      expect(ingredient.out_of_stock?).to be(true)
      expect(ingredient.in_stock?).to be(false)
      expect(ingredient.low_stock?).to be(false)
      expect(ingredient.available_at_home?).to be(false)

      ingredient.stock_status = 'unknown'
      expect(ingredient).not_to be_valid

      ingredient.stock_status = 'in_stock'
      ingredient.stock_quantity = 'a' * 121
      expect(ingredient).not_to be_valid
    end

    it 'filters by in_stock, low_stock, in_pantry, and stale_perishables scopes' do
      travel_to Time.zone.local(2026, 12, 4, 12, 0, 0) do
        fresh_ok = Ingredient.create!(
          name: 'Pechuga de pollo', supermarket_section: 'Carnicería',
          pantry_staple: false, stock_status: 'in_stock', stock_quantity: '1 kg', stock_updated_at: 2.days.ago
        )
        fresh_stale = Ingredient.create!(
          name: 'Plátano maduro', supermarket_section: 'Verdulería',
          pantry_staple: false, stock_status: 'in_stock', stock_quantity: '4 unidades', stock_updated_at: 8.days.ago
        )
        staple_old = Ingredient.create!(
          name: 'Arroz blanco', supermarket_section: 'Víveres',
          pantry_staple: true, stock_status: 'in_stock', stock_updated_at: 14.days.ago
        )
        staple_low = Ingredient.create!(
          name: 'Aceite vegetal', supermarket_section: 'Despensa',
          pantry_staple: true, stock_status: 'low', stock_updated_at: 1.day.ago
        )
        out = Ingredient.create!(
          name: 'Cebolla', supermarket_section: 'Verdulería',
          pantry_staple: false, stock_status: 'out_of_stock'
        )

        expect(described_class.in_stock).to contain_exactly(fresh_ok, fresh_stale, staple_old)
        expect(described_class.low_stock).to contain_exactly(staple_low)
        expect(described_class.in_pantry).to contain_exactly(fresh_ok, fresh_stale, staple_old, staple_low)
        expect(described_class.stale_perishables).to contain_exactly(fresh_stale)

        expect(fresh_stale.stale_perishable?).to be(true)
        expect(fresh_stale.stock_age_days).to eq(8)
        expect(staple_old.stale_perishable?).to be(false)
        expect(fresh_ok.stale_perishable?).to be(false)
        expect(out.stock_age_days).to be_nil
      end
    end

    it 'returns active pantry items plus out-of-stock staples in for_pantry_index scope' do
      fresh_in = Ingredient.create!(
        name: 'Tomate perita', supermarket_section: 'Verdulería',
        pantry_staple: false, stock_status: 'in_stock'
      )
      fresh_low = Ingredient.create!(
        name: 'Cebolla blanca', supermarket_section: 'Verdulería',
        pantry_staple: false, stock_status: 'low'
      )
      fresh_out = Ingredient.create!(
        name: 'Cilantro fresco', supermarket_section: 'Verdulería',
        pantry_staple: false, stock_status: 'out_of_stock'
      )
      staple_out = Ingredient.create!(
        name: 'Harina PAN', supermarket_section: 'Víveres',
        pantry_staple: true, stock_status: 'out_of_stock'
      )
      staple_in = Ingredient.create!(
        name: 'Sal marina', supermarket_section: 'Despensa',
        pantry_staple: true, stock_status: 'in_stock'
      )

      expect(described_class.for_pantry_index).to contain_exactly(fresh_in, fresh_low, staple_out, staple_in)
      expect(described_class.for_pantry_index).not_to include(fresh_out)
    end

    it 'updates stock cleanly with update_stock! and clears quantity for out_of_stock or pantry staples' do
      travel_to Time.zone.local(2026, 12, 4, 15, 30, 0) do
        chicken = Ingredient.create!(name: 'Pollo', supermarket_section: 'Carnicería', pantry_staple: false)
        chicken.update_stock!(status: 'in_stock', quantity: '1 kg')
        expect(chicken.reload.stock_status).to eq('in_stock')
        expect(chicken.stock_quantity).to eq('1 kg')
        expect(chicken.stock_updated_at).to eq(Time.current)

        chicken.update_stock!(status: 'low')
        expect(chicken.reload.stock_quantity).to eq('1 kg')

        chicken.update_stock!(status: 'out_of_stock')
        expect(chicken.reload.stock_quantity).to be_nil

        rice = Ingredient.create!(name: 'Arroz', supermarket_section: 'Víveres', pantry_staple: true)
        rice.update_stock!(status: 'in_stock', quantity: '2 kg')
        expect(rice.reload.stock_status).to eq('in_stock')
        expect(rice.stock_quantity).to be_nil
      end
    end

    it 'restores exact stock_status, stock_quantity, and stock_updated_at via restore_stock!' do
      original_time = Time.zone.local(2026, 12, 1, 9, 15, 30)
      chicken = Ingredient.create!(
        name: 'Pechuga de pollo',
        supermarket_section: 'Carnicería',
        pantry_staple: false,
        stock_status: 'low',
        stock_quantity: '500g',
        stock_updated_at: original_time
      )

      chicken.update_stock!(status: 'in_stock', quantity: '1.5 kg')
      expect(chicken.reload.stock_status).to eq('in_stock')

      chicken.restore_stock!(
        status: 'low',
        quantity: '500g',
        updated_at: original_time.iso8601(6)
      )

      chicken.reload
      expect(chicken.stock_status).to eq('low')
      expect(chicken.stock_quantity).to eq('500g')
      expect(chicken.stock_updated_at).to be_within(0.001.seconds).of(original_time)

      chicken.restore_stock!(status: 'out_of_stock', quantity: 'ignored', updated_at: nil)
      chicken.reload
      expect(chicken.stock_status).to eq('out_of_stock')
      expect(chicken.stock_quantity).to be_nil
      expect(chicken.stock_updated_at).to be_nil
    end
  end
end
