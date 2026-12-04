# Feature Technical Implementation: Persistent Pantry & Fridge Inventory + Voice-Enabled AI Chat (`FEAT-19`)

## 1. Data Model & Database Schema Changes

All code, columns, enums, services, controllers, and JSON keys are in **English**. End-user UI labels and stored culinary data remain in **Spanish**.

### 1.1 Migration 1: Add Inventory Columns to `ingredients`
Create migration `AddStockTrackingToIngredients`:

```ruby
class AddStockTrackingToIngredients < ActiveRecord::Migration[8.0]
  def change
    add_column :ingredients, :stock_status, :string, default: "out_of_stock", null: false
    add_column :ingredients, :stock_quantity, :string
    add_column :ingredients, :stock_updated_at, :datetime
    add_index :ingredients, :stock_status
  end
end
```

- **Model**: `Ingredient` (`app/models/ingredient.rb`)
  - Constants:
    - `STOCK_STATUSES = %w[out_of_stock low in_stock].freeze`
    - `STALE_PERISHABLE_DAYS = 7`
  - Validations:
    - `validates :stock_status, presence: true, inclusion: { in: STOCK_STATUSES }`
    - `validates :stock_quantity, length: { maximum: 120 }, allow_blank: true`
  - Scopes:
    - `scope :in_pantry, -> { where(stock_status: %w[in_stock low]) }`
    - `scope :in_stock, -> { where(stock_status: "in_stock") }`
    - `scope :low_stock, -> { where(stock_status: "low") }`
    - `scope :stale_perishables, -> { in_pantry.where(pantry_staple: false).where("stock_updated_at < ?", STALE_PERISHABLE_DAYS.days.ago) }`
  - Instance helpers (positive boolean naming):
    - `in_stock?` → `stock_status == "in_stock"`
    - `low_stock?` → `stock_status == "low"`
    - `out_of_stock?` → `stock_status == "out_of_stock"`
    - `available_at_home?` → `in_stock? || low_stock?`
    - `stale_perishable?` → `!pantry_staple? && available_at_home? && stock_updated_at.present? && stock_updated_at < STALE_PERISHABLE_DAYS.days.ago`
    - `stock_age_days` → returns `((Time.current - stock_updated_at) / 1.day).floor` when `stock_updated_at.present?`, else `nil` (computed in Caracas TZ via `Time.current`).
    - `update_stock!(status:, quantity: :keep)` → updates `stock_status`, clears `stock_quantity` when `status == "out_of_stock"` or `pantry_staple?`, sets `stock_quantity` when provided for perishables, and stamps `stock_updated_at: Time.current`.

### 1.2 Migration 2: Add Mode & Pending Pantry Changes to `ai_chat_sessions`
Create migration `AddPantryModeToAiChatSessions`:

```ruby
class AddPantryModeToAiChatSessions < ActiveRecord::Migration[8.0]
  def change
    add_column :ai_chat_sessions, :mode, :string, default: "menu", null: false
    add_column :ai_chat_sessions, :pending_pantry_changes, :jsonb, default: [], null: false
    add_index :ai_chat_sessions, :mode
  end
end
```

- **Model**: `AiChatSession` (`app/models/ai_chat_session.rb`)
  - Constants:
    - `MODES = %w[menu pantry].freeze`
    - Add `"prioritize_pantry" => false` to `DEFAULT_PARAMETERS`.
  - Validations:
    - `validates :mode, presence: true, inclusion: { in: MODES }`
  - Scopes:
    - `scope :menu_mode, -> { where(mode: "menu") }`
    - `scope :pantry_mode, -> { where(mode: "pantry") }`
  - Helpers:
    - `menu_mode?` → `mode == "menu"`
    - `pantry_mode?` → `mode == "pantry"`
    - `pending_pantry_changes?` → `Array(pending_pantry_changes).any?`
- **Schema Cache Guard**: Update `AiCopilotService#ensure_latest_schema_cache!` to include `mode` and `pending_pantry_changes` for `AiChatSession` and `stock_status`, `stock_quantity`, `stock_updated_at` for `Ingredient`.

### 1.3 Pending Pantry Change JSONB Shape
Each entry in `ai_chat_sessions.pending_pantry_changes` is a sanitized Hash:
```json
{
  "change_id": "chg-0",
  "ingredient_id": 42,
  "name": "Pechuga de pollo",
  "supermarket_section": "Carnicería",
  "pantry_staple": false,
  "stock_status": "in_stock",
  "stock_quantity": "1 kg",
  "previous_status": "out_of_stock",
  "is_new": false
}
```

---

## 2. Services & Dual-Model Gemini Routing

### 2.1 `GeminiClient` (`app/services/gemini_client.rb`)
- **Dual-Model Routing**:
  - `DEFAULT_MENU_MODEL = "gemini-2.5-flash"` (configurable via `ENV["GEMINI_MODEL"]`)
  - `DEFAULT_PANTRY_MODEL = "gemini-3.1-flash-lite"` (configurable via `ENV["GEMINI_PANTRY_MODEL"]`)
  - `MENU_FALLBACK_MODELS = %w[gemini-2.5-flash gemini-flash-latest gemini-3.1-flash-lite gemini-flash-lite-latest].freeze`
  - `LITE_FALLBACK_MODELS = %w[gemini-3.1-flash-lite gemini-flash-lite-latest gemini-2.5-flash gemini-flash-latest].freeze`
  - `initialize(api_key: nil, model: nil, profile: :menu)`:
    - `:menu` resolves `model || ENV["GEMINI_MODEL"] || DEFAULT_MENU_MODEL` with `MENU_FALLBACK_MODELS`.
    - `:lite` resolves `model || ENV["GEMINI_PANTRY_MODEL"] || DEFAULT_PANTRY_MODEL` with `LITE_FALLBACK_MODELS`.
- **New Structured Schema `PANTRY_UPDATE_SCHEMA`**:
  - `reply` (`STRING`, required): Friendly Spanish confirmation summarizing detected changes or asking a brief follow-up.
  - `transcript` (`STRING`, nullable): Clean Spanish transcription of the user's audio when audio was provided (null for text turns).
  - `changes` (`ARRAY` of `OBJECT`, required):
    - `ingredient_id` (`INTEGER`, nullable): Matching `id` from `EXISTING_INGREDIENTS` when found.
    - `name` (`STRING`, required): Canonical Spanish ingredient name.
    - `supermarket_section` (`STRING`, required): One of `Ingredient::SECTIONS`.
    - `pantry_staple` (`BOOLEAN`, required): True for dry/long-life staples (rice, oil, pasta, salt, condiments), false for fresh/perishable items.
    - `stock_status` (`STRING`, required): `"in_stock"`, `"low"`, or `"out_of_stock"`.
    - `stock_quantity` (`STRING`, nullable): Human-readable Spanish quantity for perishables (e.g., `"1 kg"`, `"4 unidades"`), null for pantry staples or `out_of_stock`.
- **New Method `generate_pantry_update(system_instruction:, messages:, audio_bytes: nil, audio_mime_type: nil)`**:
  - Uses `PANTRY_UPDATE_SCHEMA` and `:lite` fallback chain.
  - When `audio_bytes` is present, appends an `inlineData: { mimeType: audio_mime_type, data: Base64.strict_encode64(audio_bytes) }` part to the final user message alongside a concise instruction part (`"Escucha este audio de despensa, transcribe lo dicho en `transcript` y extrae los cambios de inventario en `changes`."`).
  - Never writes audio to disk.
- **Dish Ingredient Autocomplete**: `AiCopilotService#suggest_ingredients_for_dish` instantiates `GeminiClient.new(profile: :lite)` so autocomplete also uses Flash-Lite.

### 2.2 `PantryCopilotService` (`app/services/pantry_copilot_service.rb`)
Dedicated service for `🥫 Despensa` conversational turns and atomic confirmation/discard:
- Constants:
  - `MAX_AUDIO_BYTES = 2.megabytes`
  - `ALLOWED_AUDIO_MIME_TYPES = %w[audio/webm audio/mp4 audio/mpeg audio/ogg audio/wav audio/x-m4a].freeze`
- **`converse!(session:, user_message: nil, audio_upload: nil)`**:
  - Validates `session.pantry_mode?`.
  - If `audio_upload` is present: validates byte size ≤ `MAX_AUDIO_BYTES` and base MIME type (stripping codec params like `;codecs=opus`) is in `ALLOWED_AUDIO_MIME_TYPES`; raises `InvalidAudioError` otherwise.
  - Builds system instruction with `EXISTING_INGREDIENTS` (`id`, `name`, `supermarket_section`, `pantry_staple`, `stock_status`, `stock_quantity`) and strict matching rules (map plurals, accents, and Venezuelan cuts like *pechuga*, *caraotas*, *plátano maduro* to existing IDs).
  - Calls `GeminiClient.new(profile: :lite).generate_pantry_update(...)`.
  - Sanitizes `changes`: validates `ingredient_id` against DB (or falls back to case-insensitive `LOWER(name)` match), normalizes `supermarket_section`, validates `stock_status`, strips `stock_quantity` for `pantry_staple` or `out_of_stock`, and merges into `session.pending_pantry_changes` (deduplicating by `ingredient_id` or downcased `name`).
  - Persists inside `ActiveRecord::Base.transaction`:
    - User `AiChatMessage` with `content: audio_upload ? "🎤 #{transcript}" : cleaned_message`.
    - Assistant `AiChatMessage` with `content: reply`.
    - Updates `session.pending_pantry_changes`.
- **`apply_pending_changes!(session:, selected_change_ids: nil)`**:
  - Runs inside `ActiveRecord::Base.transaction`.
  - Filters `session.pending_pantry_changes` by `selected_change_ids` (if provided).
  - For each selected change: finds by `ingredient_id` or `Ingredient.find_or_create_normalized!(name:, supermarket_section:)` (setting `pantry_staple` on creation), then calls `ingredient.update_stock!(status:, quantity:)`.
  - Clears `session.update!(pending_pantry_changes: [])` and returns count of applied items.
- **`discard_pending_changes!(session:)`**:
  - Calls `session.update!(pending_pantry_changes: [])`.

### 2.3 `AiCopilotService` (`app/services/ai_copilot_service.rb`) — Meal Planning Integration
- Update `build_shared_context(params, target_week:)`:
  - Query `pantry_items = Ingredient.in_pantry.order(:supermarket_section, :name)` and serialize:
    `{ id:, name:, supermarket_section:, pantry_staple:, stock_status:, stock_quantity:, updated_days_ago: ing.stock_age_days, stale: ing.stale_perishable? }`.
  - Include `prioritize_pantry: cast_bool(params["prioritize_pantry"])`.
  - Inject `CURRENT_DATE_CARACAS` (`Date.current.iso8601`), `TARGET_WEEK` (`target_week.start_date..target_week.end_date`), and `PANTRY_INVENTORY (JSON)` into Phase 1 (`build_discussion_system_instruction`), Phase 2 (`build_plan_system_instruction`), and Phase 3 (`build_refinement_system_instruction`) prompts.
  - Add explicit temporal guidance:
    - Compare `CURRENT_DATE_CARACAS` against `TARGET_WEEK`. Perishables (`pantry_staple: false`) updated today are ideal for the current week or early next week, but do not assume fresh produce will last into distant weeks or when `stale: true` (ask/mention before relying on stale items).
    - When `prioritize_pantry` is `true`, strongly prioritize dishes that use `in_stock` perishables first, then `in_stock` pantry staples.

### 2.4 `ShoppingListGenerator` (`app/services/shopping_list_generator.rb`)
- Extend each generated item hash in `generate` with:
  - `stock_status: ingredient.stock_status`
  - `stock_quantity: ingredient.stock_quantity`
  - `stale_perishable: ingredient.stale_perishable?`
- Extend `generate_grouped` to partition `pantry` into:
  - `:pantry` — `out_of_stock` and `low` pantry staples (displayed in the main Pantry tab; `low` shows `⚠️ Queda poco`).
  - `:pantry_in_stock` — `in_stock` pantry staples (auto-collapsed inside `"🏠 Ya tienes en casa"` `<details>` in the Pantry tab).
  - `:pantry_in_stock_count` — count of collapsed in-stock staples.
  - Note: `:pantry_count` reflects active staples needing attention (`out_of_stock` + `low`), while `:total_count` remains `fresh_count + pantry_count` so progress bars reflect items actually needed to buy.

---

## 3. Controllers & Routing

### 3.1 Routes (`config/routes.rb`)
```ruby
resources :ai_chat_sessions, only: [ :create, :destroy ] do
  member do
    patch :switch
    post :apply
    post :generate_menu
    patch :back_to_discussion
    delete :remove_shortlist_item
    post :apply_pantry
    delete :discard_pantry
  end
  resources :ai_chat_messages, only: [ :create ]
end

namespace :pantry do
  resources :ingredients, only: [ :update ], controller: "ingredients"
  post :clear_stale, to: "ingredients#clear_stale"
  post :restock_from_shopping, to: "ingredients#restock_from_shopping"
end
```

### 3.2 `AiChatSessionsController` (`app/controllers/ai_chat_sessions_controller.rb`)
- **`GET /ai_chat`** (`show`):
  - Resolves `@mode = params[:mode] == "pantry" ? "pantry" : "menu"`.
  - Resolves `@pantry_tab = params[:tab] == "inventory" ? "inventory" : "chat"` when `@mode == "pantry"`.
  - When `@mode == "menu"`:
    - Resolves active session strictly from `AiChatSession.menu_mode` (`session[:active_ai_chat_session_id]`).
    - `@chat_sessions` queries only `AiChatSession.menu_mode` (strict isolation).
  - When `@mode == "pantry"`:
    - Resolves or creates the dedicated `AiChatSession.pantry_mode` session (`session[:active_pantry_chat_session_id]`).
    - Loads `@pantry_sections` (`Ingredient.in_pantry.order(:name)` grouped in canonical `Ingredient::SECTIONS` order) and `@stale_perishables_count = Ingredient.stale_perishables.count`.
    - Does not query `Dish` or `MealPlan` unnecessarily.
- **`POST /ai_chat_sessions`** (`create`):
  - Accepts optional `mode` param (`menu` or `pantry`). Creates a new session in that mode and redirects to `ai_chat_path(mode: mode)`.
- **`POST /ai_chat_sessions/:id/apply_pantry`** (`apply_pantry`):
  - Owner-only. Extracts `selected_change_ids = Array(params[:change_ids]).map(&:to_s)`.
  - Calls `PantryCopilotService.new.apply_pending_changes!(session: @chat_session, selected_change_ids: selected_change_ids)`.
  - Redirects to `ai_chat_path(mode: "pantry", tab: params[:return_tab].presence || "chat")` with Spanish flash notice.
- **`DELETE /ai_chat_sessions/:id/discard_pantry`** (`discard_pantry`):
  - Owner-only. Calls `PantryCopilotService.new.discard_pending_changes!(session: @chat_session)`.
  - Redirects to `ai_chat_path(mode: "pantry")` with Spanish flash notice.

### 3.3 `AiChatMessagesController` (`app/controllers/ai_chat_messages_controller.rb`)
- Keep `rate_limit to: 15, within: 5.minutes, only: :create`.
- Branch on `chat_session.pantry_mode?`:
  - **Menu mode** (`chat_session.menu_mode?`):
    - Add `:prioritize_pantry` to `params.expect(ai_chat_message: %i[content days_scope include_lunch include_dinner avoid_repetition prioritize_pantry target_week])`.
    - Pass `"prioritize_pantry" => ActiveModel::Type::Boolean.new.cast(msg_params[:prioritize_pantry])` to `AiCopilotService#converse!`.
  - **Pantry mode** (`chat_session.pantry_mode?`):
    - Accepts either text (`params.expect(ai_chat_message: [ :content ])` or `params.dig(:ai_chat_message, :content)`) or multipart audio upload (`params[:audio]`).
    - Rejects blank turn (neither content nor audio) with HTTP `:unprocessable_content` (for JSON/fetch) or redirect with alert.
    - Calls `PantryCopilotService.new.converse!(session: chat_session, user_message: content, audio_upload: params[:audio])`.
    - Supports both HTML redirect (`ai_chat_path(mode: "pantry")`) and JSON response (`{ ok: true, redirect_url: ai_chat_path(mode: "pantry") }`) so the `fetch` + `FormData` voice recorder can reload cleanly or display inline errors (`422 :unprocessable_content` on invalid/oversized audio).

### 3.4 `Pantry::IngredientsController` (`app/controllers/pantry/ingredients_controller.rb`)
Owner-only (`< ApplicationController`, no `allow_guest_access`):
- **`PATCH /pantry/ingredients/:id`** (`update`):
  - Uses `pantry_params = params.expect(ingredient: [ :stock_status, :stock_quantity ])`.
  - Calls `@ingredient.update_stock!(status: pantry_params[:stock_status], quantity: pantry_params.key?(:stock_quantity) ? pantry_params[:stock_quantity] : :keep)`.
  - Responds to HTML (redirect to `ai_chat_path(mode: "pantry", tab: "inventory")`) and JSON (`{ id:, stock_status:, stock_quantity:, stale_perishable: }`) for instant 1-tap feedback.
- **`POST /pantry/clear_stale`** (`clear_stale`):
  - Runs inside `ActiveRecord::Base.transaction`: updates all `Ingredient.stale_perishables` to `stock_status: "out_of_stock"`, `stock_quantity: nil`, `stock_updated_at: Time.current`.
  - Redirects to `ai_chat_path(mode: "pantry", tab: "inventory")` with count notice.
- **`POST /pantry/restock_from_shopping`** (`restock_from_shopping`):
  - Accepts `items` array (`[{ ingredient_id:, quantity: }]`) via `params.expect(items: [ [ :ingredient_id, :quantity ] ])` (or safe permitted array of hashes).
  - Runs inside `ActiveRecord::Base.transaction`: finds matching `Ingredient` records, calls `update_stock!(status: "in_stock", quantity: ingredient.pantry_staple? ? nil : item_qty)` for each.
  - Returns JSON `{ updated_count: count, message: t("pantry.restock.success", count: count) }` (status `:ok`, or `:unprocessable_content` if empty).

### 3.5 `ShoppingListsController` (`app/controllers/shopping_lists_controller.rb`)
- Keep `allow_guest_access only: :show` with **zero DB writes**.
- Assign `@pantry_in_stock_sections = @grouped_list[:pantry_in_stock]`, `@pantry_in_stock_count = @grouped_list[:pantry_in_stock_count]`, and `@is_future_week = @week > @current_week`.

---

## 4. UI, Views, PWA & Locale i18n

### 4.1 Views & Partials
- `app/views/ai_chat_sessions/show.html.erb` & `_workspace.html.erb`:
  - Top mode switcher pill (`📅 Menú` → `ai_chat_path(mode: "menu")` | `🥫 Despensa` → `ai_chat_path(mode: "pantry")`).
  - Clean offline notice banner (`hidden` by default, toggled via `navigator.onLine` + `online`/`offline` events).
  - In `📅 Menú` mode: add `🥫 Priorizar despensa` checkbox chip inside the `⚙️` parameters disclosure.
  - In `🥫 Despensa` mode: render `app/views/ai_chat_sessions/_pantry_workspace.html.erb`:
    - Segmented sub-toggle (`💬 Chat` | `🥫 Inventario`).
    - Persistent amber pending-changes banner (`"Tienes cambios pendientes por confirmar"`) whenever `@active_chat_session.pending_pantry_changes?`, visible on both sub-tabs.
    - `💬 Chat` sub-tab: chat thread, checkable pending-changes confirmation card (`Confirmar cambios` / `Descartar`), text composer + native `MediaRecorder` mic button (with live 60s countdown timer, 2 MB check, `X-CSRF-Token` `fetch` + `FormData`, auto-hidden if unsupported).
    - `🥫 Inventario` sub-tab: `"Limpiar frescos viejos"` bulk button (shown when `@stale_perishables_count > 0`), ingredients grouped by `Ingredient::SECTIONS`, stale warning badge (`"¿Aún disponible? (hace X días)"`), and 1-tap `Hay` / `Poco` / `Agotado` buttons.
- `app/views/shopping_lists/show.html.erb` & `_section_cards.html.erb`:
  - Fresh items show `🏠 En casa: <qty>` (or `🏠 En casa hoy: <qty>` when `@is_future_week`) for `in_stock`, and `⚠️ Queda poco` for `low`.
  - Pantry tab shows active (`out_of_stock` / `low`) staples first, followed by a collapsed `<details class="shopping-pantry-in-stock">` (`"🏠 Ya tienes en casa (N)"`) containing `@pantry_in_stock_sections`.
  - Sticky bottom dock shows owner-only `"📥 Pasar marcados a Despensa"` button (`if authenticated?`) that reads checked `ing-<id>` rows from `localStorage` and POSTs them to `pantry_restock_from_shopping_path`.
- **PWA (`app/views/pwa/manifest.json.erb` & `app/views/pwa/service-worker.js`)**:
  - Add `shortcuts` entry in `manifest.json.erb` with `name: "Actualizar Despensa"`, `short_name: "Despensa"`, `url: "/ai_chat?mode=pantry"`.
  - Bump `CACHE_NAME` to `"dailymeals-v5"` in `service-worker.js` and add `url.pathname.startsWith("/pantry")` to the bypass list.

### 4.2 Locale Keys (`config/locales/es.yml`)
```yaml
es:
  ai_chat_sessions:
    mode_menu: "📅 Menú"
    mode_pantry: "🥫 Despensa"
    offline_notice: "Sin conexión a internet. El Chat IA requiere conexión para procesar mensajes y audios."
    prioritize_pantry_label: "🥫 Priorizar despensa"
    pantry:
      subtab_chat: "💬 Chat"
      subtab_inventory: "🥫 Inventario"
      pending_banner: "Tienes cambios pendientes por confirmar"
      pending_banner_cta: "Revisar cambios"
      empty_chat_title: "Cuéntame qué compraste o qué se acabó"
      empty_chat_subtitle: "Puedes escribir o grabar una nota de voz rápida (máx. 60s) para actualizar tu nevera y despensa."
      input_placeholder: "Ej: Compramos 1 kg de pollo, 4 plátanos y se acabó el aceite..."
      mic_start_aria: "Grabar nota de voz"
      mic_stop_aria: "Detener y enviar audio"
      mic_recording: "Grabando..."
      mic_processing: "Procesando audio..."
      mic_permission_denied: "Permite el acceso al micrófono para grabar notas de voz."
      mic_too_large: "El audio supera el límite de 2 MB. Intenta con una nota más corta."
      confirm_card_title: "Cambios propuestos en tu despensa"
      confirm_button: "Confirmar cambios"
      discard_button: "Descartar"
      new_ingredient_badge: "Nuevo"
      status_in_stock: "Hay"
      status_low: "Queda poco"
      status_low_short: "Poco"
      status_out_of_stock: "Agotado"
      stale_badge: "¿Aún disponible? (hace %{days} días)"
      clear_stale_button: "Limpiar frescos viejos (%{count})"
      clear_stale_confirm: "¿Marcar %{count} frescos con más de 7 días como agotados?"
      inventory_empty_title: "Tu despensa está vacía por ahora"
      inventory_empty_subtitle: "Usa el Chat IA con voz o texto para registrar lo que tienes en casa."
      applied_notice:
        one: "Se actualizó 1 ingrediente en tu despensa."
        other: "Se actualizaron %{count} ingredientes en tu despensa."
      discarded_notice: "Cambios pendientes descartados."
      none_selected_alert: "Selecciona al menos un ingrediente para confirmar."
  pantry:
    ingredients:
      updated: "Estado de %{name} actualizado."
      stale_cleared:
        one: "Se marcó 1 fresco viejo como agotado."
        other: "Se marcaron %{count} frescos viejos como agotados."
      no_stale: "No hay ingredientes frescos vencidos para limpiar."
    restock:
      button: "📥 Pasar marcados a Despensa"
      empty_selection: "Marca primero los ingredientes que compraste."
      success:
        one: "1 ingrediente guardado en tu despensa."
        other: "%{count} ingredientes guardados en tu despensa."
      error: "No se pudieron actualizar los ingredientes en tu despensa."
  shopping_lists:
    show:
      in_home_badge: "🏠 En casa: %{qty}"
      in_home_badge_no_qty: "🏠 En casa"
      in_home_today_badge: "🏠 En casa hoy: %{qty}"
      in_home_today_badge_no_qty: "🏠 En casa hoy"
      low_stock_badge: "⚠️ Queda poco"
      already_at_home_summary: "🏠 Ya tienes en casa (%{count})"
```

---

## 5. Acceptance Criteria

- **Scenario 1: Strict Mode Isolation in `/ai_chat`**
  - **Given** an authenticated owner has both `menu` and `pantry` chat sessions
  - **When** the owner visits `/ai_chat` (`mode=menu`) and opens the History modal
  - **Then** only `menu` sessions appear, and the 3-step meal stepper is visible
  - **When** the owner switches to `/ai_chat?mode=pantry`
  - **Then** the 3-step meal stepper and week toolbar are hidden, and the `💬 Chat | 🥫 Inventario` sub-toggle is displayed.

- **Scenario 2: Text & Voice Pantry Update with Human-in-the-Loop Confirmation**
  - **Given** an authenticated owner is in `/ai_chat?mode=pantry`
  - **When** the owner sends a text message or a valid ≤2 MB WebM/MP4 voice recording
  - **Then** `PantryCopilotService` calls `GeminiClient` with `:lite` profile, discards raw audio bytes, persists `"🎤 #{transcript}"` for voice turns, and stores sanitized proposals in `session.pending_pantry_changes` without mutating `ingredients` yet
  - **And** the persistent `"Tienes cambios pendientes por confirmar"` banner appears on both `💬 Chat` and `🥫 Inventario` sub-tabs until confirmed or discarded
  - **When** the owner unchecks one item and clicks `"Confirmar cambios"`
  - **Then** only the checked items update `ingredients.stock_status`, `stock_quantity`, and `stock_updated_at` atomically, and `pending_pantry_changes` is cleared.

- **Scenario 3: 1-Tap Inventory & Stale Perishable Cleanup**
  - **Given** *Plátano maduro* (`pantry_staple: false`, `in_stock`) has `stock_updated_at` 8 days ago and *Arroz blanco* (`pantry_staple: true`, `in_stock`) has `stock_updated_at` 14 days ago
  - **When** the owner views `🥫 Inventario`
  - **Then** *Plátano maduro* shows `"¿Aún disponible? (hace 8 días)"` while *Arroz blanco* does not
  - **When** the owner taps `"Limpiar frescos viejos"`
  - **Then** *Plátano maduro* becomes `out_of_stock` while *Arroz blanco* stays `in_stock`.

- **Scenario 4: Pantry-Aware Meal Planning (`📅 Menú`)**
  - **Given** *Pechuga de pollo* is `in_stock` (`1 kg`, updated today)
  - **When** the owner enables `🥫 Priorizar despensa` and sends a message in `📅 Menú`
  - **Then** the system prompt sent to `GeminiClient` (`:menu` profile) includes `PANTRY_INVENTORY`, `CURRENT_DATE_CARACAS`, `TARGET_WEEK` temporal guidance, and `prioritize_pantry: true`.

- **Scenario 5: Pantry-Aware Shopping List & Guest Read-Only Safety**
  - **Given** *Pechuga de pollo* is `in_stock` (`1 kg`), *Aceite vegetal* (`pantry_staple: true`) is `low`, and *Arroz blanco* (`pantry_staple: true`) is `in_stock`
  - **When** an unauthenticated guest visits `/shopping_list` for the upcoming week (`@week > @current_week`)
  - **Then** *Pechuga de pollo* shows `🏠 En casa hoy: 1 kg` (not subtracted), *Aceite vegetal* stays visible in Pantry with `⚠️ Queda poco`, *Arroz blanco* is auto-collapsed inside `"🏠 Ya tienes en casa"`, zero DB writes occur, and `"📥 Pasar marcados a Despensa"` is hidden
  - **When** an authenticated owner checks items on `/shopping_list` and clicks `"📥 Pasar marcados a Despensa"`
  - **Then** `POST /pantry/restock_from_shopping` marks those ingredients `in_stock` with fresh quantities and updates `stock_updated_at`.

- **Scenario 6: Audio Validation & Security**
  - **Given** an unauthenticated request to `PATCH /pantry/ingredients/:id`, `POST /pantry/clear_stale`, or `POST /pantry/restock_from_shopping`
  - **Then** the server redirects to login (`302`) and mutates zero records
  - **Given** an authenticated owner uploads an audio file > 2 MB or unsupported MIME type
  - **Then** the server rejects it with `:unprocessable_content` (`422`) and does not call Gemini.
