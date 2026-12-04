# Feature Overview: Persistent Pantry & Fridge Inventory + Voice-Enabled AI Chat (MVP) (`FEAT-19`)

## 1. Business Logic & Domain Context
DailyMeals currently lets a Venezuelan couple plan Monday–Sunday meals, converse with a Gemini AI culinary planner, and generate a weekly shopping list grouped by Venezuelan market stops. However, the app has no memory of what food is actually in the kitchen right now. As a result:

1. **Redundant shopping**: When shopping for the week, the couple has to mentally remember whether they already have chicken breast in the freezer, plantains on the counter, or rice and cooking oil in the pantry.
2. **Wasted perishables**: Without visibility into ingredients already on hand (and how old fresh items are), the AI meal planner cannot prioritize using up leftovers or perishables before they spoil.
3. **High-friction logging**: Traditional grocery-inventory apps fail in real households because tapping through dozens of forms after unpacking groceries is tedious. Recording a 10-second voice note (*"Compramos un kilo de pechuga de pollo, cuatro plátanos maduros y se nos acabó el aceite"*) or tapping a single quick-action button while standing in front of the fridge is the only sustainable UX.

`FEAT-19` introduces a **lightweight, human-in-the-loop persistent pantry & fridge inventory** integrated directly into the existing **🤖 Chat IA** workspace (keeping the mobile navbar strictly within its 4-link budget), powered by **voice + text conversational updates** via Gemini Flash-Lite, **1-tap manual inventory controls**, **pantry-aware AI meal planning**, and **pantry-aware shopping lists** with bulk restock from checked items.

## 2. Concepts & Domain Terminology
- **Inventory Stock Status (`stock_status`)**: Every `Ingredient` in the catalog tracks one of three discrete household availability states:
  - `out_of_stock` (*Agotado* — default): Not currently available at home.
  - `low` (*Queda poco*): Running low; should be flagged on the shopping list and restocked soon.
  - `in_stock` (*Hay*): Available at home.
- **Stock Quantity (`stock_quantity`)**: Optional free-text Spanish description of how much is on hand for perishables/fresh items (e.g., `"1 kg"`, `"4 unidades"`, `"medio paquete"`). Pantry staples intentionally rely on the 3-state level (`Hay` / `Queda poco` / `Agotado`) with zero gram math.
- **Stale Perishable**: Any non-staple (`pantry_staple: false`) ingredient whose `stock_status` is `in_stock` or `low` and whose `stock_updated_at` is older than 7 days (`stock_updated_at < 7.days.ago` in Caracas time zone). Displayed with a soft warning badge (`"¿Aún disponible? (hace X días)"`) and clearable in one tap via `"Limpiar frescos viejos"`.
- **Chat Mode (`mode`)**: `AiChatSession` is strictly isolated into two modes inside `/ai_chat`:
  - `menu` (`📅 Menú`, default): Existing 3-phase weekly meal planning workflow.
  - `pantry` (`🥫 Despensa`): Dedicated inventory workspace with a segmented sub-toggle (`💬 Chat` | `🥫 Inventario`).
- **Pending Pantry Changes (`pending_pantry_changes`)**: JSONB array stored on the active `pantry` `AiChatSession` holding Gemini's structured proposals (ingredient matches, target status, optional quantity, or new ingredient creation) awaiting explicit owner confirmation before any `Ingredient` rows are mutated.
- **Dual-Model Routing**: `GeminiClient` routes `📅 Menú` turns to full Flash (`ENV["GEMINI_MODEL"]`, default `gemini-2.5-flash`) for complex weekly planning, and routes `🥫 Despensa` (text + audio) and dish ingredient autocomplete to Flash-Lite (`ENV["GEMINI_PANTRY_MODEL"]`, default `gemini-3.1-flash-lite`) for fast, low-cost structured extraction.

## 3. Core Business Rules
1. **Couple Access & Privacy**:
   - Both partners stay signed in via `APP_ACCESS_PASSWORD` (60-day encrypted session cookie).
   - All pantry mutations (`PATCH /pantry/ingredients/:id`, `POST /pantry/clear_stale`, `POST /pantry/restock_from_shopping`, `POST /ai_chat_sessions/:id/apply_pantry`, `DELETE /ai_chat_sessions/:id/discard_pantry`, and `/ai_chat` messages) are strictly owner-only (`require_authentication!`).
   - `/shopping_list` remains guest-accessible read-only (`allow_guest_access`) with **zero database writes** for guests. Guests see read-only pantry badges and collapsed staples, while the `"📥 Pasar marcados a Despensa"` action is hidden for guests.
2. **Strict Mode Isolation in `/ai_chat`**:
   - `menu` sessions and `pantry` sessions never mix.
   - The Conversation History modal in `📅 Menú` lists only `mode: "menu"` sessions.
   - `🥫 Despensa` uses a dedicated active `pantry` session and hides the 3-step meal stepper, week selector, and meal parameter toolbar.
   - Inside `🥫 Despensa`, a segmented sub-toggle switches between `💬 Chat` and `🥫 Inventario`.
3. **Human-in-the-Loop Confirmation & Persistent Pending Banner**:
   - Gemini never mutates `ingredients` directly. Every conversational update produces a checkable confirmation card persisted in `pending_pantry_changes`.
   - Whenever `pending_pantry_changes` is non-empty, a persistent banner (`"Tienes cambios pendientes por confirmar"`) appears at the top of `🥫 Despensa` across page reloads and even when viewing the `🥫 Inventario` sub-tab, with a button to jump directly to the confirmation card.
   - Owners can check/uncheck individual proposed changes and click `"Confirmar cambios"` (atomic DB transaction) or `"Descartar"` (clears `pending_pantry_changes`).
4. **Voice Input Guardrails**:
   - Native browser `MediaRecorder` mic button sits alongside the text input in `🥫 Despensa` → `💬 Chat`.
   - Hard client + server caps: **≤ 60 seconds** recording duration and **≤ 2 MB** audio payload size.
   - Preferred MIME type: `audio/webm;codecs=opus` with `audio/mp4` fallback (Safari/iOS compatibility).
   - Graceful degradation: if `navigator.mediaDevices?.getUserMedia` or `MediaRecorder` is unavailable (e.g., non-HTTPS LAN), the mic button is cleanly hidden/disabled without breaking text chat.
   - Raw audio bytes are never stored on disk or in the database; they are sent inline to Gemini, discarded after response, and persisted as `"🎤 #{transcript}"` in `AiChatMessage#content`.
5. **Grounded Ingredient Matching & Zero Auto-Deduction**:
   - Gemini receives `EXISTING_INGREDIENTS` (`id`, `name`, `supermarket_section`, `pantry_staple`) so plurals, accents, and Venezuelan cuts map to existing `ingredient_id`s rather than creating duplicates.
   - DailyMeals **never** auto-deducts inventory when calendar days pass; all stock transitions happen explicitly via voice/text confirmation, 1-tap inventory buttons, `"Limpiar frescos viejos"`, or `"📥 Pasar marcados a Despensa"`.
6. **Pantry-Aware Meal Planning (`📅 Menú`)**:
   - `AiCopilotService` injects current `in_stock` and `low` ingredients (with `stock_updated_at` age in days and `stale` boolean) into Phase 1, Phase 2, and Phase 3 prompts, with explicit temporal guidance comparing `Date.current` (Caracas TZ) against `target_week` so Gemini does not assume today's perishables will still be fresh two weeks from now.
   - A `prioritize_pantry` boolean parameter (`🥫 Priorizar despensa` chip inside the `⚙️` disclosure) tells Gemini to actively build the menu around available ingredients (especially perishables).
7. **Pantry-Aware Shopping List (`🛒 Compras`)**:
   - Existing `localStorage` check-offs (`dailymeals_checked_<weekKey>`, `ing-<id>`) remain untouched.
   - **Fresh items** (`pantry_staple: false`): never blind-subtracted. Instead, display informational badges:
     - When `in_stock`: `🏠 En casa: <qty>` (or `🏠 En casa` if quantity is blank) for current/past weeks, and **`🏠 En casa hoy: <qty>`** (or `🏠 En casa hoy`) when viewing a future week (`@week > @current_week`).
     - When `low`: `⚠️ Queda poco`.
   - **Pantry staples** (`pantry_staple: true`):
     - `in_stock` staples are automatically collapsed into a `"🏠 Ya tienes en casa"` `<details>` section at the bottom of the Pantry tab so they stay out of the way while remaining inspectable.
     - `low` staples stay visible in the main Pantry list with a `⚠️ Queda poco` badge.
   - **Bulk Restock**: Authenticated owners see a `"📥 Pasar marcados a Despensa"` button in the shopping list dock that sends all currently checked `ing-<id>` items from `localStorage` to `POST /pantry/restock_from_shopping`, marking them `in_stock` (setting `stock_quantity` from the consolidated shopping quantity for fresh items, and updating `stock_updated_at`).
8. **Android PWA Shortcut & Offline Handling**:
   - `manifest.json.erb` includes a PWA shortcut (`"Actualizar Despensa"`) pointing to `/ai_chat?mode=pantry`.
   - `service-worker.js` bumps `CACHE_NAME` to `"dailymeals-v5"` and keeps `/ai_chat` and `/pantry` excluded from SW caching.
   - `/ai_chat` displays a clean offline notice banner whenever `navigator.onLine === false`.

## 4. User Stories
- **User Story 1 (Voice Inventory Logging)**: As a household owner unpacking groceries, I want to tap a microphone button in `🤖 Chat IA` → `🥫 Despensa`, speak for 15 seconds about what I bought or finished, review a checkable confirmation card, and tap `"Confirmar cambios"` so my kitchen inventory stays accurate in seconds.
- **User Story 2 (1-Tap Kitchen Maintenance)**: As a household owner checking the fridge, I want to switch to the `🥫 Inventario` sub-tab to see everything currently in stock grouped by supermarket section, tap `Poco` or `Agotado` on any item, or tap `"Limpiar frescos viejos"` to clear 7+ day old perishables in one click.
- **User Story 3 (Persistent Pending Reminder)**: As a household owner who recorded an update and switched tabs or reloaded the page before confirming, I want a persistent `"Tienes cambios pendientes por confirmar"` banner at the top of `🥫 Despensa` so I never accidentally lose unapplied changes.
- **User Story 4 (Pantry-First Weekly Planning)**: As a household owner planning next week's menu in `📅 Menú`, I want to toggle `🥫 Priorizar despensa` so Gemini sees what we have at home (and how fresh it is relative to the target week) and suggests dishes that use up our ingredients.
- **User Story 5 (Smarter Shopping & Restocking)**: As a shopper in the supermarket using `🛒 Compras`, I want `in_stock` pantry staples auto-collapsed under `"🏠 Ya tienes en casa"`, fresh items annotated with `🏠 En casa` / `🏠 En casa hoy` or `⚠️ Queda poco`, and a `"📥 Pasar marcados a Despensa"` button when I finish shopping so checked items immediately update my pantry.

## 5. Mockup Variations Overview
Two interactive Biteclub HTML mockups have been designed under `_product/pantry_inventory/mockups/` using identical realistic Venezuelan household data (*Pechuga de pollo — 1 kg*, *Plátano maduro — 4 unidades (hace 8 días)*, *Arroz blanco — Hay*, *Aceite vegetal — Queda poco*, *Tomate perita — 500 g*):

- **`index.html`**: Central gallery and side-by-side comparison linking to both variants.
- **Variant 1 — Clean Segmented Workspace (`variant_1_clean_tabs.html`)**:
  - Spacious Biteclub card hierarchy with a dedicated top mode pill (`📅 Menú | 🥫 Despensa`) and a secondary full-width segmented sub-toggle (`💬 Chat | 🥫 Inventario`).
  - Persistent amber pending-changes banner with a `"Revisar cambios"` jump CTA.
  - WhatsApp-style voice + text chat composer with inline recording pulse/timer, rich checkable confirmation card with per-item checkboxes and status pills, spacious 1-tap inventory rows grouped by market section (`Hay / Poco / Agotado`), and an interactive Shopping List preview tab (`🏠 En casa hoy` badges, collapsible `🏠 Ya tienes en casa` staples, and `📥 Pasar marcados a Despensa`).
- **Variant 2 — Dense Mobile-First Utility (`variant_2_compact_strip.html`)**:
  - Ultra-compact Biteclub layout tuned for `390px` mobile viewports: merges the mode pill and `💬 Chat | 🥫 Inventario` sub-toggle into a single compact header strip to maximize vertical chat/inventory viewport height.
  - Compact confirmation sheet card, 2-column compact inventory chips/rows with 1-tap status toggles, inline floating mic tap pill with recording timer, and the same interactive Shopping List preview tab.

## 6. Selected Variant
- **Winning Layout**: **Variant 1 — Clean Segmented Workspace (`variant_1_clean_tabs.html`)** (selected by user on 2026-12-04).
- **Rationale**: Provides maximum readability on mobile (`390px`) and desktop (`1280px`), clean two-level hierarchy (`📅 Menú | 🥫 Despensa` + `💬 Chat | 🥫 Inventario`), comfortable 1-tap `Hay / Poco / Agotado` inventory rows, a persistent amber pending-changes banner, and a WhatsApp-style voice + text composer. Variant 2 (`variant_2_compact_strip.html`) was discarded and removed.
