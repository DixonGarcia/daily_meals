# Feature Overview: 3-Phase Conversational AI Copilot (`FEAT-14`)

> **Superseded**: The 3-phase planner (`phase`, `shortlist`, `ready_to_generate`, `parameters`, `generate_menu`, `back_to_discussion`, `remove_shortlist_item`, and the editable Phase 3 review grid) was replaced by the conversational AI Chat flow in `FEAT-26`–`FEAT-31` and its backend routes/columns were removed in `FIX-10`. Retained for historical reference; see [`_product/ai_chat/overview.md`](../ai_chat/overview.md) for the current specification.

## 1. Business Logic & Domain Context
Previously, every single message sent to the Gemini AI Copilot immediately generated a full weekly schedule (`proposed_plan`), even when the owner was only brainstorming cravings, checking what proteins were on hand, or adding new dishes to the catalog. This forced an unnatural "one-shot" planning loop and required a workaround (`days_scope: "none"`) just to chat without overwriting the preview.

**FEAT-14** redesigns the AI Copilot into a natural **3-phase conversational planner**:
- **① Conversar (`phase: "discussing"`)**: Gemini acts as a proactive culinary planning partner. Using `DISCUSSION_SCHEMA` (which contains **no `meal_plan` field**), it asks 1–2 concise questions per turn about cravings, dislikes, available proteins, or busy days, proposes missing catalog dishes (`new_dishes`), and curates a live **"Platos en la mira"** (`shortlist`) of dishes the household is considering. It also signals `ready_to_generate` once enough context has been gathered.
- **② Generar menú (`POST /ai_chat_sessions/:id/generate_menu`)**: When the owner clicks **"✨ Generar menú de la semana"** (highlighted when `ready_to_generate` is `true`), Gemini receives the full conversation history, the curated `shortlist`, the household diet profile, `CURRENT_WEEKLY_SCHEDULE`, and `RECENT_WEEKS` (including cooked vs. skipped flags) to generate a structured weekly schedule via `RESPONSE_SCHEMA`, transitioning the session to `phase: "proposed"`.
- **③ Revisar y aceptar (`phase: "proposed"`)**: The owner reviews the proposed schedule inside an **editable review grid** with per-day Almuerzo/Cena `<select>` dropdowns (including any newly proposed dishes as `🆕 <name>`), can ask Gemini for targeted refinements in chat while staying in `proposed`, can return to discussion via **"↩️ Seguir conversando"** (`PATCH /ai_chat_sessions/:id/back_to_discussion`) without losing the shortlist, or can accept and apply the final (possibly edited) schedule atomically to `target_week`.

## 2. Concepts & Domain Terminology
- **Session Phase (`AiChatSession#phase`)**: Non-null string enum (`"discussing"` | `"proposed"`), defaulting to `"discussing"`. Controls which Gemini schema and UI controls are active.
- **Shortlist ("Platos en la mira", `AiChatSession#shortlist`)**: Non-null JSONB array of `{ "dish_id" => Integer | nil, "name" => String }` entries, deduplicated case-insensitively. Tracks catalog and newly proposed dishes agreed upon during Phase 1 and allows one-tap chip removal (`DELETE /ai_chat_sessions/:id/remove_shortlist_item`).
- **Ready Signal (`AiChatSession#ready_to_generate`)**: Non-null boolean defaulting to `false`. Set by Gemini during Phase 1 when the conversation has enough preferences to generate a solid weekly menu, visually elevating the **"✨ Generar menú de la semana"** CTA.
- **Editable Review Grid (`plan_overrides`)**: Per-day form dropdowns rendered in Phase 3 inside the `apply` form. Each slot submits either an existing `Dish` ID, `"new:<dish_name>"` referencing a proposed dish being created in the same transaction, or `""` to leave the slot untouched/empty.

## 3. Core Business Rules
- **Strict Phase 1 Isolation**: While `session.discussing?`, `AiCopilotService#converse!` calls `GeminiClient#generate_discussion_response` (`DISCUSSION_SCHEMA`) and **never** modifies `proposed_plan`.
- **On-Demand Menu Generation**: `POST /ai_chat_sessions/:id/generate_menu` is owner-only and rate-limited (`15/5m`). It atomically persists the assistant reply, sets `phase: "proposed"`, `proposed_plan`, `proposed_dishes`, `ready_to_generate: false`, and `status: "active"`.
- **Phase 3 Refinement & Back-to-Discussion**: Sending a chat message while `session.proposed?` calls `GeminiClient#generate_plan_response` with refinement instructions to adjust the proposed schedule while preserving untouched slots. Clicking **"↩️ Seguir conversando"** sets `phase: "discussing"` and clears `proposed_plan: []` while preserving `shortlist` and `proposed_dishes`.
- **Flexible Apply**:
  - In `discussing?` with `proposed_dishes`: persists the checked new dishes into the catalog, clears `proposed_dishes`, and stays in `phase: "discussing"` without touching `MealPlan`.
  - In `proposed?`: merges `plan_overrides` (supporting catalog IDs, `"new:<dish_name>"`, and blank overrides), persists new dishes, selectively applies resolved slots to `session.target_week`, and resets `status: "applied"`, `phase: "discussing"`, `proposed_plan: []`, `proposed_dishes: []`, `shortlist: []`, `ready_to_generate: false`.
- **Legacy Parameter Normalization**: `AiChatSession#effective_parameters` normalizes legacy `days_scope: "none"` to `"weekdays"`, and the obsolete `🚫 Sin calendario` UI option is removed.

## 4. Selected UI Design (Biteclub Theme)
- **Extracted Partial (`app/views/meal_plans/_ai_copilot.html.erb`)**: Keeps the dashboard template modular and guarantees **zero nested `<form>` tags** and **zero inline styles**.
- **3-Step Phase Bar**: Compact Biteclub pill bar (`① Conversar · ② Propuesta · ③ Aceptar`) at the top of the copilot panel highlighting the active phase with Lime Green (`#9bc024`) / Action Blue (`#0094e4`) accents.
- **Shortlist Chips & Generate CTA (Phase 1)**: Horizontal wrap of removable Biteclub chips (`button_to ... method: :delete` outside any outer form) paired with a full-width **"✨ Generar menú de la semana"** button that gains `.btn-generate-ready` styling when `ready_to_generate?` is true.
- **Editable Review Grid (Phase 3)**: Compact per-day rows inside the `apply` form with Almuerzo (`☀️`) and Cena (`🌙`) `<select>` dropdowns pre-selected to Gemini's proposal, plus a separate **"↩️ Seguir conversando"** `button_to` (`method: :patch`) placed strictly outside the `apply` form.
