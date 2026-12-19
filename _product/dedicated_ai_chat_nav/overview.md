# Feature Overview: Dedicated AI Chat Screen, Minimalist Mobile Dashboard & Settings Dishes Tab (`FEAT-15`)

> **Partially superseded**: The dedicated `/ai_chat` route, minimalist `/` dashboard, role-aware navbar, `?week=` pre-targeting, and `/settings?tab=dishes` remain current, while the 3-phase AI planner UI and routes described below were replaced by the conversational AI Chat flow (`FEAT-26`–`FEAT-31`, `FIX-10`). See [`_product/ai_chat/overview.md`](../ai_chat/overview.md) for the current `/ai_chat` specification.

## 1. Business Logic & Domain Context
Following the introduction of the 3-phase conversational AI Copilot (`FEAT-14`), embedding the full chat thread, shortlist chips, planning parameters, and editable weekly review grid inside the right-hand sidebar of `/` crowded the home dashboard — especially on mobile (`390px`–`412px`), where users primarily open DailyMeals to check today's meal, tomorrow's defrost radar, or the shopping list summary.

**FEAT-15** separates daily execution from conversational planning:
1. **Dedicated AI Chat Workspace (`GET /ai_chat`)**: Moves the entire 3-phase Gemini AI Copilot out of `/` into its own clean, centered, mobile-first screen (`max-width: 780px` on desktop, full-width on mobile).
2. **Minimalist Home Dashboard (`/`)**: Streamlines `/` to focus strictly on the dated daily/weekly meal calendar, tomorrow defrost radar, and compact shopping list summary card. Contextual CTAs (`🤖 Chat Gemini` mobile quick jump and `🤖 Planificar con IA` in empty weeks) link directly to `/ai_chat?week=<week_key>`, pre-targeting the chat to that week.
3. **Navbar Reorganization & Dishes Tab in Settings**: Keeps the mobile navbar within the 4-link budget by giving the owner direct top-level access to `Chat IA` while moving the `Platos` catalog into `Configuración` (`/settings?tab=dishes`). Guests continue to see `Platos` directly in the navbar in read-only mode.

## 2. Core Business Rules
- **Owner-Only `/ai_chat`**: `GET /ai_chat` (`AiChatSessionsController#show`) requires owner authentication; unauthenticated guests are redirected to `/session/new`. The PWA service worker skips caching `/ai_chat` alongside `/settings` and `/session`.
- **Optional Week Pre-Targeting**: When `/ai_chat?week=YYYY-Www` is requested with a valid ISO week key while the active session is in `discussing?` phase with no active `proposed_plan`, the session's `week_start_date` updates to that week automatically.
- **Clean Redirect Flows**:
  - All conversational turns, session resets/switches/deletes, shortlist removals, menu generation, back-to-discussion transitions, Phase 1 dish-only saves, and error states redirect back to `ai_chat_path`.
  - Applying a generated weekly menu (`POST /ai_chat_sessions/:id/apply` when a proposed plan is present) redirects to `root_path(view: "week", week: target_week.key)` with a prominent Biteclub flash notice confirming the menu was loaded.
- **Role-Aware Top Navigation**:
  - **Authenticated Owner (4 links + Salir)**: `📆 Calendario` (`/`), `🛒 Compras` (`/shopping_list`), `🤖 Chat IA` (`/ai_chat`), `⚙️ Configuración` (`/settings` — active for `settings`, `api_keys`, `dishes`, `ingredients`).
  - **Unauthenticated Guest (3 links + Entrar)**: `📆 Calendario` (`/`), `🛒 Compras` (`/shopping_list`), `🍽️ Platos` (`/dishes`).
- **Dishes Tab Inside `/settings`**: `SettingsController` accepts `VALID_TABS = %w[diet dishes integrations]` (default `"diet"`), lazily loading `@dishes` only when `tab == "dishes"`. Both `/settings?tab=dishes` and `/dishes` share a single DRY catalog partial (`app/views/dishes/_catalog.html.erb`). Standalone `/dishes` and `/dishes/:id` routes remain fully functional for both guests and the owner.

## 3. User Stories
- **User Story 1 (Focused AI Planning)**: As the household owner, I want a dedicated `/ai_chat` screen with comfortable reading width and zero dashboard clutter so I can converse with Gemini, curate my shortlist, and review/edit weekly menus comfortably on mobile and desktop.
- **User Story 2 (Minimalist Daily Dashboard)**: As the household owner or partner, I want `/` to load cleanly with just my calendar and shopping summary so checking today's lunch/dinner and tomorrow's defrost items is instant.
- **User Story 3 (One-Tap Week Pre-Targeting)**: As the household owner viewing an empty upcoming week on `/`, I want tapping "🤖 Planificar con IA" to open `/ai_chat` already aimed at that week.
- **User Story 4 (Instant Feedback After Applying Menu)**: As the household owner, when I click "Cargar este Menú en el Calendario" in `/ai_chat`, I want to land directly on that week in the calendar with a clear confirmation toast.
- **User Story 5 (Clean Mobile Navbar & Settings Dishes Tab)**: As the household owner, I want `Chat IA` in my top navbar without exceeding 4 links, while managing `Platos` and `Ingredientes` neatly inside `Configuración`.
