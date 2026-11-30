# Feature Technical Implementation: Dated Weekly Calendar (`FEAT-11`)

## 1. Data Model & Database Schema Changes

### Migration 1: `ConvertMealPlansToDatedRows`
Converts `meal_plans` from 7 fixed `day_of_week` rows into dated rows (`date` unique) and updates foreign keys to `on_delete: :nullify`.
- **Up**:
  1. `add_column :meal_plans, :date, :date`
  2. Backfill existing weekday rows into the current Caracas ISO week (`monday = Time.find_zone("Caracas").today.beginning_of_week(:monday)`), mapping `"Monday" => monday + 0` through `"Sunday" => monday + 6` via parameterized SQL.
  3. Delete any orphaned rows where `date IS NULL`.
  4. `change_column_null :meal_plans, :date, false`
  5. `remove_index :meal_plans, :day_of_week` and `remove_column :meal_plans, :day_of_week, :string`
  6. `add_index :meal_plans, :date, unique: true`
  7. Replace foreign keys on `lunch_dish_id` and `dinner_dish_id` with `on_delete: :nullify`.
- **Down**: Re-adds `day_of_week`, maps current-week dates back to weekday names, restores unique index on `day_of_week`, removes `date`, and restores standard foreign keys.

### Migration 2: `DropMealPlanHistories`
- Drops `meal_plan_histories` table (`drop_table :meal_plan_histories` with reversible block recreating columns and unique `[year, week_number]` index).

### New Value Object: `PlanningWeek` (`app/models/planning_week.rb`)
Immutable ISO-8601 week object (Monday–Sunday) in Caracas time zone (`Date.current`):
- `KEY_FORMAT = "%G-W%V".freeze`
- `PlanningWeek.current` → `new(Date.current)`
- `PlanningWeek.upcoming` → `new(Date.current.next_week(:monday))`
- `PlanningWeek.parse(key)` → parses `"%G-W%V-%u"` (`"#{key}-1"`), validates format `/\A\d{4}-W(?:0[1-9]|[1-4]\d|5[0-3])\z/`, falls back to `current` on invalid/blank input.
- `PlanningWeek.for_date(raw_date)` → parses `Date.iso8601` safely, falling back to `current`.
- Instance methods: `#start_date`, `#end_date` (`start_date + 6`), `#dates` (`(start_date..end_date).to_a`), `#key` (`start_date.strftime(KEY_FORMAT)`), `#week_number` (`start_date.cweek`), `#year` (`start_date.cwyear`), `#next`, `#previous`, `#include?(date)`, `#current?`, `#upcoming?`, `#past?`, `#guest_accessible?` (`current? || self == self.class.upcoming`), `#==`, `#eql?`, `#hash`.

### Updated Model: `MealPlan` (`app/models/meal_plan.rb`)
- Keep `DAYS_OF_WEEK` constant for weekday translation/API compatibility and `DEFROST_SECTIONS = [ "Carnicería", "Congelados" ].freeze`.
- Remove `day_of_week` uniqueness/inclusion validations and `self.next_day_for`.
- **Validations**: `validates :date, presence: true, uniqueness: true`.
- **Scopes**:
  - `with_dishes_and_ingredients` (unchanged eager loading)
  - `in_week(week)` → `where(date: week.start_date..week.end_date).order(:date)`
- **Instance methods**:
  - `#day_of_week` → `date&.strftime("%A")`
  - `#defrost_ingredient_names` (unchanged)
- **Class methods**:
  - `self.for_week(week)` → returns `{ Date => MealPlan }` hash for all 7 `week.dates`, instantiating in-memory `MealPlan.new(date: d)` for missing dates.
  - `self.save_week!(week, entries)` → transactional upsert by `date`. Accepts entries keyed by `:date` (must be within `week.dates`, else returns `false` / raises rollback) or `:day` (mapped to the matching weekday in `week`).
  - `self.import_schedule!(entries, week: PlanningWeek.current)` → delegates to `save_week!(week, entries)` for API and AI Copilot compatibility.
  - `self.copy_week!(from:, to:, overwrite: false)` → transactional copy from `from` (`PlanningWeek`) to `to` (`PlanningWeek`) matching by `cwday` offset (`0..6`). When `overwrite: false`, only populates blank `lunch_dish_id` / `dinner_dish_id` slots on `to`. Returns count of copied slots (`Integer`).

### Deleted Files
- `app/models/meal_plan_history.rb`
- `app/controllers/meal_plan_histories_controller.rb`
- `spec/models/meal_plan_history_spec.rb`
- `spec/requests/meal_plan_histories_spec.rb`

---

## 2. Controllers & Routing

### Routes (`config/routes.rb`)
- Under `resources :meal_plans, only: [ :index ] do collection do ... end end`:
  - `patch :update_day`
  - `patch :update_week`
  - `post :copy_previous_week` **[NEW]**
- **Remove** `resources :meal_plan_histories` block completely.

### `MealPlansController` (`app/controllers/meal_plans_controller.rb`)
- `allow_guest_access only: :index`
- `index`:
  - Resolves `@view_mode = params[:view] == "week" ? "week" : "day"`.
  - Resolves `@today = Date.current`.
  - In **Day View**: parses `@selected_date` from `params[:date]` (default `@today`), resolves `@week = PlanningWeek.new(@selected_date)`. If guest and `!@week.guest_accessible?`, clamps `@selected_date = @today` and `@week = PlanningWeek.current`.
  - In **Week View**: resolves `@week = params[:week].present? ? PlanningWeek.parse(params[:week]) : PlanningWeek.current`. If guest and `!@week.guest_accessible?`, clamps `@week = PlanningWeek.current`. Sets `@selected_date = @week.include?(@today) ? @today : @week.start_date`.
  - Loads `@meal_plans_by_date = MealPlan.for_week(@week)` (using `with_dishes_and_ingredients`).
  - Loads `@tomorrow_date = @selected_date + 1`, `@tomorrow_plan = @meal_plans_by_date[@tomorrow_date] || MealPlan.with_dishes_and_ingredients.find_by(date: @tomorrow_date) || MealPlan.new(date: @tomorrow_date)`, `@tomorrow_defrost_items = @tomorrow_plan.defrost_ingredient_names`.
  - Computes `@week_empty = @meal_plans_by_date.values.all? { |p| p.lunch_dish_id.blank? && p.dinner_dish_id.blank? }`.
  - Computes `@has_previous_week_meals = authenticated? && MealPlan.in_week(@week.previous).where("lunch_dish_id IS NOT NULL OR dinner_dish_id IS NOT NULL").exists?`.
  - Loads `@shopping_summary = ShoppingListGenerator.new(servings: @servings, meal_plans: MealPlan.with_dishes_and_ingredients.in_week(PlanningWeek.current).to_a).generate_grouped`.
- `update_day`:
  - Uses `params.expect(:date)` (ISO date string). Parses date safely; rejects invalid date with redirect + alert.
  - Updates/creates `MealPlan.find_or_initialize_by(date: target_date)` with `lunch_dish_id` and `dinner_dish_id`.
  - Removes `MealPlanHistory.record_current_week!`.
  - Redirects back preserving `view` and `date`/`week`.
- `update_week`:
  - Uses `params.expect(:week)` to resolve `week = PlanningWeek.parse(params[:week])` and validates every submitted date key belongs to `week.dates` (returns `:unprocessable_content` or redirects with alert if invalid).
  - Expects `days` keyed by ISO date string (`YYYY-MM-DD`) with `[ :lunch_dish_id, :dinner_dish_id ]`.
  - Saves atomically inside `ActiveRecord::Base.transaction` without `MealPlanHistory`.
  - Redirects to `root_path(view: "week", week: week.key)`.
- `copy_previous_week` **[NEW]**:
  - Owner-only. Resolves `week = PlanningWeek.parse(params.expect(:week))`.
  - Calls `copied = MealPlan.copy_week!(from: week.previous, to: week, overwrite: false)`.
  - Redirects to `root_path(view: "week", week: week.key)` with notice (`copied > 0`) or alert when nothing could be copied.

### Minimal Compatibility Updates in Other Controllers & Services
- `SettingsController`: `VALID_TABS = %w[diet integrations].freeze`, default tab `"diet"`, remove `@histories = MealPlanHistory...`.
- `ApiKeysController`: remove `@histories = MealPlanHistory...` in `render_validation_error`.
- `ShoppingListsController#show`: pass `meal_plans: MealPlan.with_dishes_and_ingredients.in_week(PlanningWeek.current).to_a` to `ShoppingListGenerator`.
- `AiCopilotService`: remove all `MealPlanHistory.record_current_week!` calls; adapt `build_current_schedule_json` and `apply_selective_meal_plan!` to query/save `PlanningWeek.current` via `MealPlan.for_week` and `date` (week selector comes in FEAT-12).
- `Api::V1::MealPlansController`:
  - `GET /api/v1/meal_plans` accepts optional `?week=2026-W49` (defaults to `PlanningWeek.current`). Returns:
    ```json
    {
      "week": "2026-W49",
      "start_date": "2026-11-30",
      "end_date": "2026-12-06",
      "days": [
        {
          "id": 12,
          "date": "2026-11-30",
          "day_of_week": "Monday",
          "lunch_dish_id": 1,
          "dinner_dish_id": 2,
          "lunch_dish": { "id": 1, "name": "...", "ingredients": [] },
          "dinner_dish": { "id": 2, "name": "...", "ingredients": [] },
          "defrost_items": []
        }
      ]
    }
    ```
  - `POST /api/v1/meal_plans/import` accepts optional `week` (defaults to `PlanningWeek.current`) and `meal_plan: [ [ :date, :day, :lunch_dish_id, :dinner_dish_id ] ]` via `params.expect`, rejecting dates outside the target week with `:unprocessable_content`.

---

## 3. UI, Views & Locale i18n

### Views
- `app/views/meal_plans/index.html.erb`:
  - Add week navigator bar/header (following the chosen mockup variant) with `←` / `→` buttons (hidden for past/beyond-next when guest), week label (`Semana 49 · 30 nov – 6 dic`), quick pills (`Esta semana`, `Próxima semana`), and contextual week badge (`Planificando` / `Semana pasada`).
  - Update day chips in Day View to show short weekday + day number (`Lun 30`, `Mar 1`, ...) and link with `?view=day&date=YYYY-MM-DD`.
  - Update tomorrow radar strip link to `?view=day&date=<tomorrow_iso>`.
  - Add empty-week action bar/card when `@view_mode == "week" && @week_empty && authenticated?` with `📋 Copiar semana anterior` (POST `copy_previous_week_meal_plans_path(week: @week.key)`) and `🤖 Planificar con IA` (`#ai-copilot-panel`).
  - Update `#weekly-meal-plan-form` to include `hidden_field_tag :week, @week.key`.
- `app/views/meal_plans/_day_card.html.erb`:
  - Accept `date:` (and `plan:`, `today:`, `view_mode:`, `detailed:`) instead of string `day:`.
  - Display localized weekday + day number (e.g., `Lunes 30`).
  - Submit `days[#{date.iso8601}][lunch_dish_id]` / `dinner_dish_id` in Week View, and `date: date.iso8601` in Day View inline edit form.
- `app/views/settings/show.html.erb`:
  - Remove the `📚 Historial` tab button and history panel; keep `🥗 Dieta y Hogar` (now default) and `🔌 Integraciones`.
- `app/views/pwa/service-worker.js`:
  - Bump `CACHE_NAME = "dailymeals-v3"`.

### Locale Keys (`config/locales/es.yml`)
Add under `es.meal_plans.index` and `es.meal_plans.controller`:
```yaml
es:
  meal_plans:
    index:
      week_label: "Semana %{number} · %{range}"
      this_week: "Esta semana"
      next_week: "Próxima semana"
      previous_week_aria: "Semana anterior"
      next_week_aria: "Semana siguiente"
      badge_upcoming: "Planificando"
      badge_past: "Semana pasada"
      empty_week_title: "Esta semana aún no tiene comidas planificadas"
      empty_week_hint: "Puedes copiar el menú de la semana anterior o armarlo con el asistente."
      copy_previous_week: "📋 Copiar semana anterior"
      plan_with_ai: "🤖 Planificar con IA"
    controller:
      invalid_date: "La fecha seleccionada no es válida."
      invalid_week_dates: "Las fechas enviadas no pertenecen a la semana seleccionada."
      copied_previous_week: "Se copiaron %{count} comidas de la semana anterior."
      nothing_to_copy: "No hubo comidas disponibles para copiar de la semana anterior."
```

---

## 4. Acceptance Criteria

- **Scenario 1: Planning next week without modifying the current week**
  - **Given** I am authenticated and `2026-W49` has dishes scheduled on Monday–Sunday
  - **When** I navigate to `/?view=week&week=2026-W50` and save new dishes for `2026-12-07`
  - **Then** `2026-W50` displays the saved dishes and `2026-W49` remains completely unchanged.

- **Scenario 2: Navigating ISO year boundaries (`2026-W53` → `2027-W01`)**
  - **Given** today is `2026-12-31` (`2026-W53`)
  - **When** I request `PlanningWeek.current.next`
  - **Then** the resulting week key is `"2027-W01"` starting on `2027-01-04`.

- **Scenario 3: Copy previous week without overwriting existing slots**
  - **Given** `2026-W49` has lunch and dinner planned for Monday and Tuesday
  - **And** `2026-W50` already has a custom lunch on Monday (`2026-12-07`)
  - **When** I trigger `POST /meal_plans/copy_previous_week?week=2026-W50`
  - **Then** Monday's custom lunch is preserved, Monday's dinner and Tuesday's meals are copied from `2026-W49`, and a Spanish confirmation flash is shown.

- **Scenario 4: Accurate Sunday tomorrow-defrost radar**
  - **Given** today is Sunday `2026-12-06` (`2026-W49`)
  - **And** Monday `2026-12-07` (`2026-W50`) has a dish containing a `Carnicería` ingredient
  - **When** I visit `/` (Day View)
  - **Then** the tomorrow radar strip displays `2026-12-07`'s dishes and shows the defrost alert for that protein.

- **Scenario 5: Guest access restricted to current and upcoming week**
  - **Given** I am an unauthenticated guest
  - **When** I visit `/?view=week&week=2026-W48` (a past week)
  - **Then** the server clamps the view to the current week and renders no edit or copy controls
  - **When** I visit `/?view=week&week=2026-W50` (next week)
  - **Then** I see next week's dishes in read-only mode.

- **Scenario 6: Deleting a dish does not break past or future weeks**
  - **Given** a dish is scheduled in a past week and in next week
  - **When** the dish is deleted from `/dishes`
  - **Then** both `meal_plans` slots are set to `NULL` via `on_delete: :nullify` and the calendar renders cleanly.

- **Scenario 7: Week-aware REST API**
  - **Given** a valid Bearer token
  - **When** I send `GET /api/v1/meal_plans?week=2026-W50`
  - **Then** the response returns `{ week: "2026-W50", start_date: "...", end_date: "...", days: [...] }` with each day's `date`, `day_of_week`, dishes, ingredients, and `defrost_items`.
