# Feature Overview: Week-Aware Shopping List & AI Copilot Target Week (`FEAT-12`)

> **Partially superseded**: `PlanningWeek.default_for_planning`, week-aware `/shopping_list`, `AiChatSession#week_start_date`, and `RECENT_WEEKS` prompt context remain current, while the inline AI Copilot panel on `/` and its `Parámetros de Planificación` box were replaced by the dedicated conversational `/ai_chat` workspace (`FEAT-15`, `FEAT-26`–`FEAT-31`, `FIX-10`). See [`_product/ai_chat/overview.md`](../ai_chat/overview.md) for the current `/ai_chat` specification.

## 1. Business Logic & Domain Context
With `FEAT-11` introducing dated `meal_plans` rows and the `PlanningWeek` value object, the household can plan both the current week and upcoming weeks independently. However, the Shopping List (`/shopping_list`) and the Gemini AI Copilot remained pinned to `PlanningWeek.current`, which created friction on weekends (when households shop and plan for the *upcoming* week) and prevented the AI Copilot from avoiding dishes eaten in the immediately preceding weeks.

**FEAT-12** makes both `/shopping_list` and the AI Copilot fully week-aware:
- Introduces a smart planning default (`PlanningWeek.default_for_planning`) that automatically targets the **upcoming week** on Friday–Sunday (`cwday >= 5`) and the **current week** on Monday–Thursday (`cwday <= 4`), strictly in the `Caracas` time zone (`UTC-4`).
- Adds inline week switching (`Esta semana` / `Próxima semana`) to `/shopping_list` while preserving per-week `localStorage` check-offs, offline extras, servings scaling, and guest access boundaries.
- Persists a target week (`week_start_date`) on `AiChatSession`, lets the owner choose `Esta semana` vs. `Próxima semana` directly inside the AI Copilot parameters panel, injects the previous 2 weeks of meals (`RECENT_WEEKS`) into Gemini's system prompt to prevent repetitive menus, and redirects to the applied week in Week View upon accepting a proposal.

## 2. Concepts & Domain Terminology
- **Smart Planning Default (`PlanningWeek.default_for_planning`)**: Returns `PlanningWeek.upcoming` on Friday, Saturday, and Sunday (`Date.current.cwday >= 5`), and `PlanningWeek.current` on Monday through Thursday.
- **Shopping List Target Week**: Resolved from `?week=YYYY-Www` when present, otherwise `PlanningWeek.default_for_planning`. Unauthenticated guests are strictly clamped to `guest_accessible?` weeks (current or upcoming), falling back to `PlanningWeek.default_for_planning`.
- **AI Copilot Target Week (`AiChatSession#target_week`)**: Backed by nullable `ai_chat_sessions.week_start_date` (Monday of the target ISO week). New sessions initialize to `PlanningWeek.default_for_planning.start_date`; legacy sessions with `nil` fall back to `PlanningWeek.default_for_planning`.
- **Recent Weeks Summary (`MealPlan.recent_weeks_summary`)**: Single eager-loaded query summarizing the preceding `count` (default `2`) ISO weeks before the Copilot's target week so Gemini avoids repeating recent dishes.

## 3. Core Business Rules
- **Smart Weekend Default**: Opening `/shopping_list` without `?week=` or starting a new AI Copilot session on Friday–Sunday automatically defaults to next week; on Monday–Thursday it defaults to the current week.
- **Guest Boundaries on Shopping List**: Unauthenticated household members can view and interact with both `Esta semana` and `Próxima semana` on `/shopping_list`, but any past or far-future `?week=` parameter is clamped server-side to `PlanningWeek.default_for_planning`.
- **Per-Week Local State & Servings Preservation**: `@week_key = @week.key` isolates `localStorage` check-offs (`dailymeals_checked_<week_key>`) and offline extras (`dailymeals_extras_<week_key>`) per ISO week. Adjusting servings (`−` / `+`) preserves the active `week` query parameter.
- **Dashboard Context Continuity**: Links from `/` to `/shopping_list` pass `week: @week.key` whenever the viewed week is guest-accessible or the user is authenticated, and the sidebar shopping summary reflects the currently viewed week.
- **Copilot Target Week Validation & Persistence**: `AiChatMessagesController#create` accepts optional `ai_chat_message[target_week]`, validated strictly via `PlanningWeek.parse_strict`. Valid keys update `session.week_start_date`; invalid keys are ignored safely without raising errors.
- **Recent-Weeks Prompt Context**: `AiCopilotService#build_system_instruction` loads `CURRENT_WEEKLY_SCHEDULE` for `target_week` and injects `RECENT_WEEKS` (up to 2 preceding weeks) in a single eager-loaded query (zero N+1).
- **Direct Post-Apply Navigation**: Applying an AI Copilot meal plan writes to `session.target_week` and redirects to `root_path(view: "week", week: session.target_week.key)` so the owner immediately verifies the applied week.

## 4. Selected UI Design (Biteclub Theme)
- **Shopping List (`/shopping_list`)**: Inline Biteclub week switcher tabs (`Esta semana` / `Próxima semana`) inside the hero card, displaying each week's localized label (`Semana N · rango`) and highlighting the active week in Biteclub Charcoal (`#141414`), above the progress bar and `Frescos` / `Despensa` / `Extras` tabs.
- **AI Copilot Panel (`/`)**: Compact target-week radio pills (`Esta semana` / `Próxima semana` with compact week number and date range) embedded cleanly inside the Copilot's `Parámetros de Planificación` box, paired with target-week-aware slot comparison in the proposed menu preview.
