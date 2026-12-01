# Feature Overview: Dated Weekly Calendar (`FEAT-11`)

## 1. Business Logic & Domain Context
DailyMeals previously modeled the meal calendar as 7 fixed, undated rows in `meal_plans` (`day_of_week` unique from `"Monday"` to `"Sunday"`), paired with a separate `meal_plan_histories` table that copied JSONB snapshots on every manual save or AI apply. This design prevented planning next week without overwriting the current week, caused Sunday updates to overwrite the closing week's history snapshot, caused Sunday's tomorrow-defrost radar to look up the *same* week's Monday instead of next Monday, and duplicated every current week across two tables.

**FEAT-11** replaces the 7 undated rows with **one database row per calendar date** (`meal_plans.date`, unique, with foreign keys to `dishes` using `on_delete: :nullify`) and removes `MealPlanHistory` entirely. Every week becomes a natural date range (`Monday..Sunday`) managed by a dedicated `PlanningWeek` value object in the Caracas time zone (`UTC-4`). Planning next week simply writes rows for next week's dates; viewing past weeks is simply navigating backward in the calendar; and starting a new empty week is streamlined with a one-click **"Copiar semana anterior"** action.

### Product Roadmap Context
FEAT-11 is the foundational PR in a multi-PR evolution of DailyMeals:
- **FEAT-11 (this spec)**: Dated `meal_plans`, `PlanningWeek`, calendar week navigation, `"Copiar semana anterior"`, dated defrost radar, guest week clamping (current + next week only), `MealPlanHistory` removal, and week-aware `/api/v1/meal_plans`.
- **FEAT-12 (next)**: Week-aware Shopping List (`/shopping_list?week=`, Fri–Sun default to next week) + target week selector and recent-weeks context in the AI Copilot chat.
- **FEAT-13 (planned)**: Per-slot `"No se cocinó"` (skipped/not cooked) status so mid-week deviations (e.g., eating out) stay visible without daily friction and are excluded from defrost alerts, shopping lists, and AI repetition penalties.
- **FEAT-14 (implemented)**: 3-phase conversational AI Copilot (**Discuss** with removable *"Platos en la mira"* shortlist chips → **Generate Menu** → **Editable Review Grid & Accept**).
- **FEAT-15 (implemented)**: Dedicated `/ai_chat` workspace, minimalist mobile-first `/` dashboard, and navbar reorganization (`Calendario`, `Compras`, `Chat IA`, `Configuración` with `Platos` tab inside `/settings`).
- **FEAT-16 (implemented)**: Mobile UI minimalism across the navbar, home calendar, collapsible AI chat parameters, dish detail, and shopping list.
- **FEAT-17 (implemented)**: WhatsApp-style full-screen mobile AI chat, ephemeral suggestion chips, and conversation history modal (`#chat-history-modal`).
- **FEAT-18 (future backlog)**: Persistent Pantry & Fridge Inventory database + server-backed shopping list check-offs (marking what was actually purchased vs. not purchased) so the AI Copilot can recommend dishes based on ingredients currently on hand in the fridge/pantry.

## 2. Concepts & Domain Terminology
- **PlanningWeek**: An immutable ISO-8601 week value object (Monday through Sunday) calculated strictly in the `Caracas` time zone (`Date.current`). Identified by its canonical ISO key `%G-W%V` (e.g., `2026-W49`, correctly handling 53-week ISO years like `2026-W53` → `2027-W01`).
- **MealPlan (Dated Row)**: A single calendar date (`date: Date`, unique) storing optional `lunch_dish_id` and `dinner_dish_id` references. Its weekday name (`day_of_week`) is derived from `date.strftime("%A")`.
- **Week State**:
  - *Current week* (`current?`): Contains `Date.current`.
  - *Upcoming week* (`upcoming?`): Starts after `Date.current` (e.g., next week).
  - *Past week* (`past?`): Ended before `Date.current` (serves as automatic read/editable history for the owner).
- **Copy Previous Week**: An owner-only action that copies lunch/dinner assignments from `week.previous` into `week`, filling only empty slots by default so manual edits are never clobbered.

## 3. Core Business Rules
- **Single Source of Truth**: `meal_plans` is uniquely indexed by `date`. `meal_plan_histories` is dropped along with its model, controller, routes, and the `Historial` tab in `/settings` (default Settings tab becomes `diet`).
- **Referential Safety**: Foreign keys `meal_plans.lunch_dish_id` and `meal_plans.dinner_dish_id` use `on_delete: :nullify` so deleting a dish from the catalog never breaks historical or future weeks.
- **Smart Default View**:
  - **Day View (`?view=day`, default on `/`)**: Always opens on `Date.current` (today) unless an explicit `?date=YYYY-MM-DD` is provided. Tomorrow's defrost radar always reads `selected_date + 1` (naturally crossing Sunday → next Monday).
  - **Week View (`?view=week`)**: Opens on the current week by default, with one-tap navigation to `Próxima semana →` and `← Semana anterior`.
- **Guest Access Boundaries**: Unauthenticated guests can browse **only** the current week and the upcoming week (in read-only mode) on `/`. Any guest request for a past week or a week beyond next week is safely clamped server-side to the current week, and edit/copy controls are never rendered.
- **Empty New Weeks**: Future weeks start empty rather than auto-repeating the previous week. When a week has empty slots (and the previous week has dishes), authenticated owners see a **"Copiar semana anterior"** action that fills only empty slots.
- **Safe Parameter Parsing**: Invalid `?week=` or `?date=` query parameters fall back gracefully to the current week / today without raising `500` errors. Out-of-week dates submitted to `PATCH /meal_plans/update_week` or `POST /api/v1/meal_plans/import` are rejected with HTTP `422 Unprocessable Content`.
- **Minimal Compatibility for Unchanged Surfaces**: Until FEAT-12 ships, `ShoppingListsController#show` and `AiCopilotService` operate cleanly on `PlanningWeek.current` with zero regressions.

## 4. User Stories
- **User Story 1 (Plan Next Week Without Overwriting Today)**: As the household owner, I want to switch to next week in the calendar and assign lunches and dinners for those specific dates so I can plan ahead without altering this week's meals.
- **User Story 2 (Browse Past Weeks Automatically)**: As the household owner, I want to navigate backward week-by-week in the calendar instead of managing manual history snapshots and restores, so my real weekly history is always one click away.
- **User Story 3 (Copy Previous Week)**: As the household owner, I want a one-click "Copiar semana anterior" button when looking at an empty week so I can reuse last week's menu as a starting point without overwriting any slots I already filled.
- **User Story 4 (Accurate Sunday Defrost Radar)**: As the household owner or partner, I want Sunday's Day View radar to show next Monday's planned dishes and defrost proteins so I never forget to thaw Monday's meat on Sunday night.
- **User Story 5 (Partner Read-Only Next Week)**: As a guest (household partner without login), I want to view both this week and next week in read-only mode without being exposed to past weeks or edit buttons.
- **User Story 6 (Week-Aware REST API)**: As an automation consumer (Telegram/WhatsApp notifier), I want `GET /api/v1/meal_plans?week=2026-W49` to return dated meal plans and defrost items for a specific week.

## 5. Mockup Variations Overview
Two interactive Biteclub HTML mockups are provided under `_product/dated_weekly_calendar/mockups/`:
- **Calendar Week Navigator & Empty Week Experience**:
  - **Variant 1 (`variant_1_compact_bar.html`)**: **Compact Integrated Week Bar** — Places `‹ Semana 49 · 30 nov – 6 dic ›` inside a single sleek horizontal bar directly below the title/view toggle, paired with inline quick-jump pills (`Esta semana`, `Próxima semana`) and a slim contextual banner when a week is empty (`📋 Copiar semana anterior` + `🤖 Planificar con IA`). Maximizes vertical space on mobile (`390px`).
  - **Variant 2 (`variant_2_segmented_header.html`)**: **Segmented Week Switcher Card** — Groups week navigation into a dedicated white Biteclub header card with a prominent status badge (`Semana actual`, `Planificando`, `Semana pasada`), larger touch-friendly prev/next buttons, and a centered empty-state card with dual action buttons when a week has no dishes yet.

## 6. Selected Variant
- **Selected Layout**: **Variant 1 (`variant_1_compact_bar.html` — Compact Integrated Week Bar)**
- **Rationale**: Maximizes vertical space on mobile (`390px` / `412px`) by combining week navigation arrows, week range + status badge, and quick-jump pills (`Esta semana` / `Próxima semana`) into a single compact Biteclub bar, paired with a slim empty-week banner (`📋 Copiar semana anterior` + `🤖 Planificar con IA`).

