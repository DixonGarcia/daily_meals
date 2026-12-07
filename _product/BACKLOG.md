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
- [x] **FEAT-21A** *(originally scoped as `FEAT-20A`)*: Autonomous Weekly Planner Agent — Core Runtime, Tool Calling & Split Inspector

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

### [FEAT-21B] *(originally `[FEAT-20B]`)* Scheduled Background Autonomy (`Solid Queue`) & Agent Eval Harness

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
