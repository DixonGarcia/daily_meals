# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.0].define(version: 2026_12_08_132236) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "agent_runs", force: :cascade do |t|
    t.string "trigger", default: "manual", null: false
    t.string "status", default: "running", null: false
    t.string "target_week_key", null: false
    t.date "week_start_date", null: false
    t.text "goal_prompt", default: "", null: false
    t.jsonb "parameters", default: {}, null: false
    t.string "provider", default: "gemini", null: false
    t.string "llm_model"
    t.integer "duration_ms"
    t.integer "input_tokens", default: 0, null: false
    t.integer "output_tokens", default: 0, null: false
    t.integer "steps_count", default: 0, null: false
    t.jsonb "draft_plan", default: [], null: false
    t.text "rationale", default: "", null: false
    t.jsonb "validation_summary", default: {}, null: false
    t.jsonb "shopping_preview", default: {}, null: false
    t.text "error_message"
    t.datetime "approved_at"
    t.datetime "discarded_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_at"], name: "index_agent_runs_on_created_at"
    t.index ["status", "created_at"], name: "index_agent_runs_on_status_and_created_at"
    t.index ["target_week_key"], name: "index_agent_runs_on_target_week_key"
  end

  create_table "agent_steps", force: :cascade do |t|
    t.bigint "agent_run_id", null: false
    t.integer "step_number", null: false
    t.string "tool_name", null: false
    t.jsonb "arguments_json", default: {}, null: false
    t.text "result_summary", default: "", null: false
    t.jsonb "result_payload", default: {}, null: false
    t.integer "duration_ms", default: 0, null: false
    t.boolean "self_correction", default: false, null: false
    t.string "status", default: "ok", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["agent_run_id", "step_number"], name: "index_agent_steps_on_agent_run_id_and_step_number", unique: true
  end

  create_table "ai_chat_messages", force: :cascade do |t|
    t.bigint "ai_chat_session_id", null: false
    t.string "role", null: false
    t.text "content", null: false
    t.jsonb "proposed_plan", default: [], null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "proposed_dishes", default: [], null: false
    t.index ["ai_chat_session_id"], name: "index_ai_chat_messages_on_ai_chat_session_id"
  end

  create_table "ai_chat_sessions", force: :cascade do |t|
    t.string "title", null: false
    t.jsonb "parameters", default: {}, null: false
    t.jsonb "proposed_plan", default: [], null: false
    t.string "status", default: "active", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "proposed_dishes", default: [], null: false
    t.date "week_start_date"
    t.string "phase", default: "discussing", null: false
    t.jsonb "shortlist", default: [], null: false
    t.boolean "ready_to_generate", default: false, null: false
    t.string "mode", default: "menu", null: false
    t.jsonb "pending_pantry_changes", default: [], null: false
    t.index ["mode"], name: "index_ai_chat_sessions_on_mode"
  end

  create_table "api_keys", force: :cascade do |t|
    t.string "name", null: false
    t.string "token_digest", null: false
    t.boolean "active", default: true, null: false
    t.datetime "last_used_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["token_digest"], name: "index_api_keys_on_token_digest", unique: true
  end

  create_table "dish_ingredients", force: :cascade do |t|
    t.bigint "dish_id", null: false
    t.bigint "ingredient_id", null: false
    t.string "suggested_quantity", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["dish_id", "ingredient_id"], name: "index_dish_ingredients_on_dish_id_and_ingredient_id", unique: true
    t.index ["dish_id"], name: "index_dish_ingredients_on_dish_id"
    t.index ["ingredient_id"], name: "index_dish_ingredients_on_ingredient_id"
  end

  create_table "dishes", force: :cascade do |t|
    t.string "name", null: false
    t.string "category", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "categories", default: [], null: false
    t.index ["categories"], name: "index_dishes_on_categories", using: :gin
    t.index ["name"], name: "index_dishes_on_name", unique: true
  end

  create_table "household_settings", force: :cascade do |t|
    t.integer "servings_multiplier", default: 2, null: false
    t.text "diet_guidelines", default: "", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
  end

  create_table "ingredients", force: :cascade do |t|
    t.string "name", null: false
    t.string "supermarket_section", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "pantry_staple", default: false, null: false
    t.string "stock_status", default: "out_of_stock", null: false
    t.string "stock_quantity"
    t.datetime "stock_updated_at"
    t.index ["name"], name: "index_ingredients_on_name", unique: true
    t.index ["stock_status"], name: "index_ingredients_on_stock_status"
  end

  create_table "meal_plans", force: :cascade do |t|
    t.bigint "lunch_dish_id"
    t.bigint "dinner_dish_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.date "date", null: false
    t.boolean "lunch_cooked", default: true, null: false
    t.boolean "dinner_cooked", default: true, null: false
    t.index ["date"], name: "index_meal_plans_on_date", unique: true
    t.index ["dinner_dish_id"], name: "index_meal_plans_on_dinner_dish_id"
    t.index ["lunch_dish_id"], name: "index_meal_plans_on_lunch_dish_id"
  end

  create_table "shopping_list_checkoffs", force: :cascade do |t|
    t.string "week_key", null: false
    t.bigint "ingredient_id", null: false
    t.boolean "checked", default: false, null: false
    t.datetime "client_updated_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["ingredient_id"], name: "index_shopping_list_checkoffs_on_ingredient_id"
    t.index ["week_key", "ingredient_id"], name: "index_shopping_list_checkoffs_on_week_key_and_ingredient_id", unique: true
    t.index ["week_key", "updated_at"], name: "index_shopping_list_checkoffs_on_week_key_and_updated_at"
  end

  add_foreign_key "agent_steps", "agent_runs", on_delete: :cascade
  add_foreign_key "ai_chat_messages", "ai_chat_sessions", on_delete: :cascade
  add_foreign_key "dish_ingredients", "dishes"
  add_foreign_key "dish_ingredients", "ingredients"
  add_foreign_key "meal_plans", "dishes", column: "dinner_dish_id", on_delete: :nullify
  add_foreign_key "meal_plans", "dishes", column: "lunch_dish_id", on_delete: :nullify
  add_foreign_key "shopping_list_checkoffs", "ingredients", on_delete: :cascade
end
