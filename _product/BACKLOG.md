# DailyMeals — Product Backlog

Living backlog of upcoming ideas and unstarted features for **DailyMeals**. Once an item is ready to be designed and built, it enters the formal feature lifecycle (`build-spec` → `choose-mockup` → `merge-spec` → `build-feature` → `review-implementation` → `qa` → `close-feature`).

---

## Previous Roadmap Status (All Done)

Every item from the `FEAT-11` multi-PR roadmap has been completed and logged in [History.md](../History.md):

- [x] **FEAT-11**: Dated Weekly Calendar, `PlanningWeek`, Week Navigation & History Removal
- [x] **FEAT-12**: Week-Aware Shopping List & AI Copilot Target Week
- [x] **FEAT-13**: Per-Slot `"No se cocinó"` (Cooked/Skipped) Status
- [x] **FEAT-14**: 3-Phase Conversational AI Copilot, Shortlist & Editable Review Grid
- [x] **FEAT-15**: Dedicated `/ai_chat` Screen, Minimalist Dashboard & Settings Dishes Tab
- [x] **FEAT-16**: Mobile UI Minimalism & Phone Layout Polish
- [x] **FEAT-17**: WhatsApp-Style Full-Screen Mobile AI Chat, Ephemeral Suggestions & Conversation History
- [x] **FEAT-18**: Unified Native Calendar Header Bar & 4-Tier Biteclub Typography Hierarchy

*(The original `FEAT-18` backlog placeholder — Persistent Pantry & Fridge Inventory + server-backed shopping list check-offs — moved to **FEAT-19** and **Phase 2** below and expanded with voice-enabled chat.)*

---

## Next Up (Brainstorming / Pre-Spec)

### [FEAT-19] Persistent Pantry & Fridge Inventory + Voice-Enabled AI Chat (MVP)

**Goal**: Track what is currently in stock in the fridge and pantry with minimal daily friction from both household Android phones, keep AI meal planning aware of available ingredients, and prevent duplicate purchases on the Shopping List without fragile quantity math.

#### Agreed Product Decisions
- **Couple Access (Both Phones Logged In)**: Both partners stay signed into the PWA on Android using `APP_ACCESS_PASSWORD` (60-day encrypted cookie), giving both full access to `🤖 Chat IA`, `🥫 Despensa`, and owner-only pantry actions with zero multi-user auth complexity.
- **Single Entry Point (`🤖 Chat IA`) — Strictly Isolated Modes**:
  - Add a 2-mode pill inside `/ai_chat` (`📅 Menú` | `🥫 Despensa`).
  - Isolate `menu` vs. `pantry` session state so pantry updates never pollute meal-planning conversation context or clog the History modal; hide the 3-step meal stepper and week parameter toolbar in `🥫 Despensa` mode.
- **Inside `🥫 Despensa` (Voice/Chat + 1-Tap Inventory)**:
  - **Conversational updates**: Text input + native `MediaRecorder` voice notes (strict cap: ≤60s / ≤2 MB, `audio/webm;codecs=opus` with `audio/mp4` fallback, `fetch` + `FormData` with CSRF token, graceful hide/disable when `getUserMedia` is unavailable on non-HTTPS LAN). Discard raw audio after Gemini responds and persist `"🎤 #{transcript}"` as `AiChatMessage#content`.
  - **Checkable confirmation card**: Gemini returns structured add/update/out-of-stock proposals for review before saving to PostgreSQL.
  - **1-Tap Inventory view/drawer**: Browse current `in_stock` / `low` items grouped by section with 1-tap `Agotado` / `Poco` buttons (solves quick wet-hands updates for a single item without needing AI) plus a 1-tap *"Limpiar frescos viejos"* cleanup action.
- **Free-Tier Dual-Model Routing (`GeminiClient`)**:
  - **`📅 Menú` (Full Flash — e.g., `GEMINI_MODEL=gemini-2.5-flash` or `gemini-3.8-flash`)**: Handles Phase 1 brainstorming and Phase 2 weekly menu generation with its own Flash-first fallback chain.
  - **`🥫 Despensa` & Ingredient Autocomplete (Flash-Lite — e.g., `GEMINI_PANTRY_MODEL=gemini-3.1-flash-lite`)**: Runs on a separate per-model AI Studio free-tier quota with its own Lite-first fallback chain. Verify `audio/webm` + `responseSchema` compatibility across primary and fallback models.
- **Catalog-Grounded Matching (Prevent Duplicate Ingredients)**:
  - Pass `EXISTING_INGREDIENTS` with `{ id, name, supermarket_section, pantry_staple }` to Gemini so spoken plurals, missing accents, or common cuts (*"tomates"*, *"platano"*, *"pechuga de pollo"*) map to existing `ingredient_id`s instead of creating duplicate catalog rows.
- **Fuzzy-Friendly, Stale-Aware Data Model (`ingredients`)**:
  - Add `stock_status` (`out_of_stock` default / `low` / `in_stock`), `stock_quantity` (nullable human-readable string, e.g., `"1 kg"`, `"3 unidades"`, `"medio paquete"`), and `stock_updated_at` directly on `ingredients`.
  - **Pantry staples (`pantry_staple: true`)** use the 3-state level (`Hay` / `Queda poco` / `Agotado`) with zero gram math.
  - **Perishables (`pantry_staple: false`)** older than **7 days** (`stock_updated_at < 7.days.ago`) are flagged as stale (*"¿Aún disponible? (hace X días)"*) in both the UI and Gemini prompts to prevent "pantry rot."
  - **No automatic deduction** when calendar days pass.
- **Android PWA Shortcut**:
  - Add an Android home-screen App Shortcut in `manifest.json.erb` pointing straight to `/ai_chat?mode=pantry`, with a clean offline notice when opened without signal.
- **Meal Planning (`📅 Menú`) Integration**:
  - Inject current pantry items + `stock_updated_at` age into `AiCopilotService` prompts, with explicit temporal guidance comparing `Date.current` against `target_week` (so Friday's fresh perishables aren't scheduled for next Thursday).
  - Add a `🥫 Priorizar despensa` parameter chip inside the `⚙️` disclosure.
- **Shopping List (`🛒 Compras`) Integration (Zero Offline Regression)**:
  - Keep `localStorage` check-offs untouched for offline supermarket reliability and guest read-only compatibility.
  - Show `🏠 En casa: <qty>` / `⚠️ Queda poco` badges next to matching items (never blind-subtract fresh items; optionally dim/collapse `in_stock` pantry staples).
  - Add an owner-only **"📥 Pasar marcados a Despensa"** action to bulk-send checked `ing-<id>` items from `localStorage` into pantry stock when back on signal.

#### Friction Points & Pre-Spec Questions to Sort Before `build-spec`
1. **Inventory placement inside `🥫 Despensa`**: Segmented sub-toggle (`Chat` | `Inventario`) vs. collapsible drawer above the chat thread?
2. **Unconfirmed pantry cards**: Show a persistent `"Tienes cambios pendientes por confirmar"` banner if the user locks their phone and returns later?
3. **Shopping List staple display**: Keep `in_stock` pantry staples visible with `🏠 En casa` badges, or auto-collapse them into a `"🏠 Ya tienes en casa"` group?
4. **Voice composer UX**: Ship native `MediaRecorder` mic button alongside text input in FEAT-19 MVP, or split voice upload into a fast-follow PR right after text pantry chat?
5. **Next-week badge wording**: Label fresh badges explicitly (`🏠 En casa hoy: 500g`) when viewing next week's shopping list so Friday's fridge stock isn't confused with next week's groceries?

---

### [FEAT-20A] Autonomous Weekly Planner Agent — Core Runtime, Tool Calling & Inspector (Post-Pantry)

**Goal**: Evolve DailyMeals from single-turn structured-output prompting into a true production **agentic system** with a bounded Ruby tool-calling loop, deterministic self-correction, Human-in-the-Loop (HITL) approval, and full database observability—leveraging **FEAT-19** pantry stock to minimize food waste and grocery spend.

#### Agreed Product & Architecture Decisions
- **Phased Delivery**: Split into **FEAT-20A** (core agentic runtime + manual on-demand execution + Inspector + HITL approval) and **FEAT-20B** (scheduled background autonomy via `solid_queue` + automated Eval Harness).
- **Agent Runtime Inside Rails (`AgentRunner`)**:
  - Extend `GeminiClient` to support Gemini `v1beta` Function Calling (`tools` / `functionDeclarations` → `functionCall` → `functionResponse`), keeping the client interface clean enough to evaluate/swap LLM providers later (e.g., OpenAI or other free-tier providers if quotas change).
  - Default to **Full Flash (`GEMINI_MODEL`)** with its existing Flash-first fallback chain, keeping Flash-Lite reserved for `🥫 Despensa` and ingredient autocomplete.
  - Run a bounded ReAct / tool-calling loop (`MAX_STEPS = 8`, per-run timeout, graceful failure handling).
- **Domain Tools Exposed to the Agent (Read-Only + Draft-Only Write)**:
  1. `get_pantry_inventory` — Reads FEAT-19 `ingredients` stock (`in_stock`, `low`, and flags aging perishables to prioritize early in the week).
  2. `get_recent_meal_history(weeks: 2)` — Reads recent cooked and `"No se cocinó"` slots to prevent repetition.
  3. `get_diet_guidelines` — Reads `HouseholdSetting#diet_guidelines`.
  4. `search_dishes(category:, ingredient:, query:)` — Queries real `Dish` + `DishIngredient` records so the agent never hallucinates IDs.
  5. `preview_shopping_list(proposed_plan)` — Calls `ShoppingListGenerator` to compute net new items to buy vs. items already `in_stock`, allowing the agent to optimize cost and reduce waste.
  6. `validate_plan(proposed_plan)` — Deterministic Ruby validator checking Mon–Sun coverage, zero recent repeats, defrost alerts, and dietary constraints; returns structured errors so the agent **self-corrects** on the next iteration.
  7. `save_weekly_draft(week:, plan:, rationale:)` — Final tool that persists a draft proposal in `awaiting_approval` status along with a concise Spanish rationale of its decisions.
- **Strict Production Guardrails & HITL**:
  - **Zero silent writes to `meal_plans`**: No tool can mutate the live calendar directly. Changes apply only when the owner explicitly clicks **"Aprobar y aplicar semana"** (with optional pre-apply edits).
- **Observability & Auditability (`agent_runs` + `agent_steps`)**:
  - Persist every run in PostgreSQL: trigger (`manual` / `scheduled`), status (`running` / `awaiting_approval` / `approved` / `rejected` / `failed`), `target_week`, goal prompt, model used, total duration, token usage, draft JSON, and rationale.
  - Persist every loop step in `agent_steps`: `step_number`, `tool_name`, `arguments_json`, `result_summary`, `duration_ms`, and error/self-correction markers.
- **Mobile-First UI Integration (Navbar Budget Preserved)**:
  - Keep the 4-link mobile navbar intact (`Calendario`, `Compras`, `Chat IA`, `Configuración`).
  - Surface pending drafts via a lightweight notification banner/indicator on `/` (Calendar) and/or navbar badge—no external push/Telegram integrations required in MVP.
  - Include a collapsible **"Agent Run Inspector"** timeline alongside the draft review screen so every tool call, latency, and self-correction step is inspectable live.

#### Pre-Spec Questions to Sort Before `build-spec`
1. **Manual trigger entry point**: Trigger from a button inside `🤖 Chat IA` (e.g., *"✨ Planificar automáticamente"*), directly from an empty next-week Calendar view, or both?
2. **Draft editing before approval**: Reuse the existing FEAT-14 editable review grid for approving/tweaking an agent draft, or provide a dedicated lightweight draft review card?
3. **Provider abstraction**: Keep `GeminiClient` as the sole provider for FEAT-20A with an adapter interface ready for future providers, or benchmark alternative providers (OpenAI / Groq / OpenRouter) during pre-spec?

---

### [FEAT-20B] Scheduled Background Autonomy (`Solid Queue`) & Agent Eval Harness

**Goal**: Make the Weekly Planner Agent truly autonomous in production on the Hetzner VPS using PostgreSQL-backed background jobs (zero Redis), and add an automated evaluation suite to measure plan quality and catch prompt/model regressions.

#### Agreed Product & Architecture Decisions
- **Zero-Redis Background Execution (`solid_queue`)**:
  - Add Rails 8 `solid_queue` running on the existing PostgreSQL 16 database inside `compose.production.yml`.
  - Configure a recurring Friday afternoon job (`config/recurring.yml`, Caracas time zone) that automatically prepares a draft for the upcoming week (`PlanningWeek.upcoming`).
- **Idempotency & Quota Protection**:
  - Skip the scheduled run automatically if the upcoming week already has planned meals or an existing `awaiting_approval` / `approved` `AgentRun` (never waste LLM quota).
- **Automated Eval Harness**:
  - Build a deterministic evaluation suite (Rake task / tagged RSpec evals) with fixed scenarios (e.g., aging fridge proteins + dietary restrictions + recent meal history) that scores tool usage accuracy, constraint pass rate on `validate_plan`, self-correction rate, and latency/token budget.

---

## Deferred / Phase 2 Backlog (FEAT-21+)

- **Server-Backed Shopping List Check-Offs**: Persist shopping list check-offs in PostgreSQL for real-time sync across household phones (requires solving offline supermarket queue/sync and guest write permissions).
- **Hands-Free Voice Webhooks (`POST /api/v1/pantry`)**: Accept natural-language text or audio from Android automation apps (Tasker / MacroDroid) or Home Assistant using existing Bearer `ApiKey` authentication.
- **Ad-Hoc Pantry & Leftovers (`pantry_items`)**: Support non-catalog fridge items (e.g., *"sobras de pasta"*, *"salsa preparada"*) without polluting `Ingredient` dropdowns in `/dishes/new`.
- **Auto-Apply + 1-Tap Undo for Pantry Chat**: Once real-world Flash-Lite accuracy is validated via confirmation cards in FEAT-19, optionally auto-apply high-confidence updates to existing ingredients with an instant **"Deshacer"** button, reserving confirmation cards for brand-new ingredients.
