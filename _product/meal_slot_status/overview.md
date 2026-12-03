# Feature Overview: Per-Slot "No se cocinó" (Cooked/Skipped) Status (`FEAT-13`)

## 1. Business Logic & Domain Context
Household meal plans are real-world schedules: plans occasionally change (eating out, leftovers, or an unexpected evening), leaving a scheduled lunch or dinner uncooked. Previously, the only way to reflect that a meal was skipped was to delete the dish from the calendar, which erased the household's planning context and could not distinguish between "nothing was planned" and "this dish was planned, its ingredients may still be in the fridge, and it was never cooked."

**FEAT-13** introduces a zero-friction **cooked-by-default** status per meal slot (`lunch_cooked` and `dinner_cooked` on `meal_plans`):
- Every planned slot defaults to `cooked: true` so the household never has to check off normal daily meals.
- With a single tap in Day View (or a compact toggle in Week View), the owner can mark any assigned slot as **"No se cocinó"** (`false`) and restore it back to cooked (`true`) at any time.
- Skipped slots are automatically excluded from the **Shopping List** (`ShoppingListGenerator`) and **Tomorrow's Defrost Radar** (`MealPlan#defrost_ingredient_names` and the Day View radar strip).
- The **Gemini AI Copilot** receives per-slot `lunch_cooked` and `dinner_cooked` flags in `RECENT_WEEKS`, allowing it to avoid repeating recently *cooked* dishes while freely re-suggesting *not cooked* dishes (whose ingredients may still be available).

## 2. Concepts & Domain Terminology
- **Cooked-by-Default Flags (`lunch_cooked`, `dinner_cooked`)**: Non-null boolean columns on `meal_plans` defaulting to `true`. Positive boolean naming (`lunch_cooked?`, `dinner_cooked?`) ensures zero daily logging friction.
- **Active Dishes (`MealPlan#active_dishes`)**: Returns only assigned dishes whose corresponding `*_cooked?` flag is `true`. Used by `ShoppingListGenerator` and `MealPlan#defrost_ingredient_names`.
- **Skipped Slot ("No se cocinó")**: An assigned meal slot whose `*_cooked` flag is `false`. Preserves the dish assignment for visibility and AI context without counting toward shopping quantities or overnight defrost alerts.

## 3. Core Business Rules
- **Zero-Friction Default**: New `MealPlan` rows and copied weeks (`MealPlan.copy_week!`) always initialize `lunch_cooked: true` and `dinner_cooked: true`.
- **Automatic Reset on Dish Change**: Updating a day (`MealPlansController#update_day`) or saving a week (`MealPlan.save_week!`) automatically resets `*_cooked` to `true` whenever a slot's dish is cleared or changed to a different dish without an explicit cooked flag.
- **Owner-Only Mutations**: `PATCH /meal_plans/toggle_slot_cooked` requires owner authentication (`require_authentication!`). Guests see the dimmed visual state and `"No se cocinó"` badge in read-only views but never see mutation controls.
- **Shopping & Defrost Exclusion**: `ShoppingListGenerator` and `MealPlan#defrost_ingredient_names` iterate over `plan.active_dishes`, excluding skipped slots. Day View's tomorrow radar strip displays only active dishes for the next day.
- **AI Copilot Context**: `MealPlan.recent_weeks_summary` includes `lunch_cooked` and `dinner_cooked` booleans for each summarized day, and `AiCopilotService` instructs Gemini to avoid repeating recently cooked dishes while treating uncooked dishes as good candidates for re-suggestion.
- **API Exposure**: `GET /api/v1/meal_plans` includes `lunch_cooked` and `dinner_cooked` booleans in each day payload alongside `defrost_items` computed from active dishes.

## 4. Selected UI Design (Biteclub Theme)
- **Day View (`/`, `?view=day`)**: Each assigned read-only meal slot card displays a compact Biteclub action button (`No se cocinó` / `Marcar cocinado`) via an isolated `button_to` form outside any outer form. Skipped slots render with `.meal-slot-skipped` (muted background, dashed border, line-through dish title, and a subtle `"No se cocinó"` pill badge).
- **Week View (`/`, `?view=week`)**: Because all 7 day cards live inside `#weekly-meal-plan-form`, no nested `<form>` or `button_to` is rendered. Instead, each assigned slot displays a compact Biteclub `"No se cocinó"` checkbox submitted atomically with `PATCH /meal_plans/update_week`. Guests see the read-only `.meal-slot-skipped` visual state without interactive controls.
