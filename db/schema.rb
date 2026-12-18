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

ActiveRecord::Schema[8.0].define(version: 2026_12_14_174722) do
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
    t.string "skip_reason"
    t.index ["created_at"], name: "index_agent_runs_on_created_at"
    t.index ["status", "created_at"], name: "index_agent_runs_on_status_and_created_at"
    t.index ["target_week_key"], name: "index_agent_runs_on_target_week_key"
    t.index ["target_week_key"], name: "index_agent_runs_unique_running_per_week", unique: true, where: "((status)::text = 'running'::text)"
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
    t.jsonb "pantry_applied_batch", default: {}, null: false
    t.string "intent"
    t.boolean "needs_clarification", default: false, null: false
    t.jsonb "quick_replies", default: [], null: false
    t.jsonb "proposed_changes", default: [], null: false
    t.jsonb "rules", default: [], null: false
    t.jsonb "profile_suggestions", default: [], null: false
    t.index ["ai_chat_session_id"], name: "index_ai_chat_messages_on_ai_chat_session_id"
  end

  create_table "ai_chat_proposals", force: :cascade do |t|
    t.bigint "ai_chat_session_id", null: false
    t.bigint "ai_chat_message_id"
    t.string "status", default: "active", null: false
    t.jsonb "proposed_changes", default: [], null: false
    t.jsonb "proposed_dishes", default: [], null: false
    t.text "applied_summary"
    t.datetime "applied_at"
    t.datetime "superseded_at"
    t.datetime "discarded_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["ai_chat_message_id"], name: "index_ai_chat_proposals_on_ai_chat_message_id"
    t.index ["ai_chat_session_id", "created_at"], name: "index_ai_chat_proposals_on_session_and_created_at"
    t.index ["ai_chat_session_id"], name: "index_ai_chat_proposals_on_ai_chat_session_id"
    t.index ["ai_chat_session_id"], name: "index_ai_chat_proposals_unique_active_per_session", unique: true, where: "((status)::text = 'active'::text)"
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
    t.jsonb "proposed_changes", default: [], null: false
    t.jsonb "conversation_rules", default: [], null: false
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
    t.boolean "auto_plan_enabled", default: true, null: false
    t.boolean "pantry_auto_apply_enabled", default: true, null: false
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
    t.string "lunch_exception_kind"
    t.string "lunch_exception_label"
    t.string "dinner_exception_kind"
    t.string "dinner_exception_label"
    t.index ["date"], name: "index_meal_plans_on_date", unique: true
    t.index ["dinner_dish_id"], name: "index_meal_plans_on_dinner_dish_id"
    t.index ["lunch_dish_id"], name: "index_meal_plans_on_lunch_dish_id"
  end

  create_table "pantry_items", force: :cascade do |t|
    t.string "name", null: false
    t.string "stock_status", default: "in_stock", null: false
    t.string "stock_quantity"
    t.string "notes"
    t.datetime "stock_updated_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "lower((name)::text)", name: "index_pantry_items_on_lower_name", unique: true
    t.index ["stock_status"], name: "index_pantry_items_on_stock_status"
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

  create_table "solid_queue_batch_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.bigint "batch_id", null: false
    t.datetime "created_at", null: false
    t.index ["batch_id"], name: "index_solid_queue_batch_executions_on_batch_id"
    t.index ["job_id"], name: "index_solid_queue_batch_executions_on_job_id", unique: true
  end

  create_table "solid_queue_batches", force: :cascade do |t|
    t.string "active_job_batch_id"
    t.string "description"
    t.text "on_finish"
    t.text "on_success"
    t.text "on_failure"
    t.text "metadata"
    t.integer "total_jobs", default: 0, null: false
    t.integer "completed_jobs", default: 0, null: false
    t.integer "failed_jobs", default: 0, null: false
    t.datetime "enqueued_at"
    t.datetime "finished_at"
    t.datetime "failed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["active_job_batch_id"], name: "index_solid_queue_batches_on_active_job_batch_id", unique: true
    t.index ["finished_at"], name: "index_solid_queue_batches_on_finished_at"
  end

  create_table "solid_queue_blocked_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.string "queue_name", null: false
    t.integer "priority", default: 0, null: false
    t.string "concurrency_key", null: false
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.index ["concurrency_key", "priority", "job_id"], name: "index_solid_queue_blocked_executions_for_release"
    t.index ["expires_at", "concurrency_key"], name: "index_solid_queue_blocked_executions_for_maintenance"
    t.index ["job_id"], name: "index_solid_queue_blocked_executions_on_job_id", unique: true
  end

  create_table "solid_queue_claimed_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.bigint "process_id"
    t.datetime "created_at", null: false
    t.index ["job_id"], name: "index_solid_queue_claimed_executions_on_job_id", unique: true
    t.index ["process_id", "job_id"], name: "index_solid_queue_claimed_executions_on_process_id_and_job_id"
  end

  create_table "solid_queue_failed_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.text "error"
    t.datetime "created_at", null: false
    t.index ["job_id"], name: "index_solid_queue_failed_executions_on_job_id", unique: true
  end

  create_table "solid_queue_jobs", force: :cascade do |t|
    t.string "queue_name", null: false
    t.string "class_name", null: false
    t.text "arguments"
    t.integer "priority", default: 0, null: false
    t.string "active_job_id"
    t.datetime "scheduled_at"
    t.datetime "finished_at"
    t.string "concurrency_key"
    t.bigint "batch_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["active_job_id"], name: "index_solid_queue_jobs_on_active_job_id"
    t.index ["batch_id"], name: "index_solid_queue_jobs_on_batch_id"
    t.index ["class_name"], name: "index_solid_queue_jobs_on_class_name"
    t.index ["finished_at"], name: "index_solid_queue_jobs_on_finished_at"
    t.index ["queue_name", "finished_at"], name: "index_solid_queue_jobs_for_filtering"
    t.index ["scheduled_at", "finished_at"], name: "index_solid_queue_jobs_for_alerting"
  end

  create_table "solid_queue_pauses", force: :cascade do |t|
    t.string "queue_name", null: false
    t.datetime "created_at", null: false
    t.index ["queue_name"], name: "index_solid_queue_pauses_on_queue_name", unique: true
  end

  create_table "solid_queue_processes", force: :cascade do |t|
    t.string "kind", null: false
    t.datetime "last_heartbeat_at", null: false
    t.bigint "supervisor_id"
    t.integer "pid", null: false
    t.string "hostname"
    t.text "metadata"
    t.datetime "created_at", null: false
    t.string "name", null: false
    t.index ["last_heartbeat_at"], name: "index_solid_queue_processes_on_last_heartbeat_at"
    t.index ["name", "supervisor_id"], name: "index_solid_queue_processes_on_name_and_supervisor_id", unique: true
    t.index ["supervisor_id"], name: "index_solid_queue_processes_on_supervisor_id"
  end

  create_table "solid_queue_ready_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.string "queue_name", null: false
    t.integer "priority", default: 0, null: false
    t.datetime "created_at", null: false
    t.index ["job_id"], name: "index_solid_queue_ready_executions_on_job_id", unique: true
    t.index ["priority", "job_id"], name: "index_solid_queue_poll_all"
    t.index ["queue_name", "priority", "job_id"], name: "index_solid_queue_poll_by_queue"
  end

  create_table "solid_queue_recurring_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.string "task_key", null: false
    t.datetime "run_at", null: false
    t.datetime "created_at", null: false
    t.index ["job_id"], name: "index_solid_queue_recurring_executions_on_job_id", unique: true
    t.index ["task_key", "run_at"], name: "index_solid_queue_recurring_executions_on_task_key_and_run_at", unique: true
  end

  create_table "solid_queue_recurring_tasks", force: :cascade do |t|
    t.string "key", null: false
    t.string "schedule", null: false
    t.string "command", limit: 2048
    t.string "class_name"
    t.text "arguments"
    t.string "queue_name"
    t.integer "priority", default: 0
    t.boolean "static", default: true, null: false
    t.text "description"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["key"], name: "index_solid_queue_recurring_tasks_on_key", unique: true
    t.index ["static"], name: "index_solid_queue_recurring_tasks_on_static"
  end

  create_table "solid_queue_scheduled_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.string "queue_name", null: false
    t.integer "priority", default: 0, null: false
    t.datetime "scheduled_at", null: false
    t.datetime "created_at", null: false
    t.index ["job_id"], name: "index_solid_queue_scheduled_executions_on_job_id", unique: true
    t.index ["scheduled_at", "priority", "job_id"], name: "index_solid_queue_dispatch_all"
  end

  create_table "solid_queue_semaphores", force: :cascade do |t|
    t.string "key", null: false
    t.integer "value", default: 1, null: false
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["expires_at"], name: "index_solid_queue_semaphores_on_expires_at"
    t.index ["key", "value"], name: "index_solid_queue_semaphores_on_key_and_value"
    t.index ["key"], name: "index_solid_queue_semaphores_on_key", unique: true
  end

  add_foreign_key "agent_steps", "agent_runs", on_delete: :cascade
  add_foreign_key "ai_chat_messages", "ai_chat_sessions", on_delete: :cascade
  add_foreign_key "ai_chat_proposals", "ai_chat_messages", on_delete: :nullify
  add_foreign_key "ai_chat_proposals", "ai_chat_sessions", on_delete: :cascade
  add_foreign_key "dish_ingredients", "dishes"
  add_foreign_key "dish_ingredients", "ingredients"
  add_foreign_key "meal_plans", "dishes", column: "dinner_dish_id", on_delete: :nullify
  add_foreign_key "meal_plans", "dishes", column: "lunch_dish_id", on_delete: :nullify
  add_foreign_key "shopping_list_checkoffs", "ingredients", on_delete: :cascade
  add_foreign_key "solid_queue_batch_executions", "solid_queue_batches", column: "batch_id", on_delete: :cascade
  add_foreign_key "solid_queue_batch_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_blocked_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_claimed_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_failed_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_ready_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_recurring_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_scheduled_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
end
