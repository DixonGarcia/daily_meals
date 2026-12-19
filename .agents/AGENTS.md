# DailyMeals Agent Instructions

**DailyMeals** is a Ruby on Rails 8 app for planning Monday–Sunday meals, managing a multi-category dish/ingredient catalog, conversing with a Google Gemini AI planner, archiving weekly history, and generating interactive Venezuelan-market shopping lists.

This file (`.agents/AGENTS.md`) is the primary context map for every agent session. Read it before exploring the repo so you avoid redundant file scans.

> **Language rule**: All code, DB objects, comments, JSON/API keys, docs, skills, and agent files must be in **English**. **Spanish** is reserved exclusively for end-user UI copy (`config/locales/es.yml`) and stored culinary data (dish/ingredient names, supermarket sections).

---

## Tech Stack & Runtime Quirks

- **Runtime**: Ruby `3.3.5` (`.ruby-version`), Rails `~> 8.0.0` (`config.load_defaults 7.2`, `to_time_preserves_timezone = :zone`), PostgreSQL 16, Sprockets, RSpec, RuboCop (`rubocop-rails-omakase`), Brakeman.
- **Time zone**: `config.time_zone = "Caracas"` (`UTC-4`). Always use `Time.zone.today` / `Date.current` — never `Date.today` or server UTC (VPS is in Helsinki).
- **Frontend JS**: Although `turbo-rails` and `stimulus-rails` are in `Gemfile`, **Turbo/UJS JS is NOT loaded** in `app/views/layouts/application.html.erb`. Use vanilla JS; `data-confirm` / `data-turbo-confirm` is handled by a custom capture-phase listener in the layout.
- **Environment variables**: `config/boot.rb` loads `.env` in dev with zero gems (`ENV[key] ||= value`). Read `ENV` directly — never add custom `.env` file readers. Key vars: `APP_ACCESS_PASSWORD`, `GEMINI_API_KEY`, `GEMINI_MODEL` (default `gemini-3.1-flash-lite`), `RAILS_RELATIVE_URL_ROOT`, `FORCE_SSL`, `SITE_ADDRESS`.

---

## Domain, Schema & Services Map

### Models (`app/models/` — 8 tables in `db/schema.rb` + `PlanningWeek` value object)

| Model / Table | Key Columns & Constants | Notable Behavior / Invariants |
| :--- | :--- | :--- |
| `PlanningWeek` (value object) | `KEY_FORMAT = "%G-W%V"` | Immutable ISO week (`Monday..Sunday`) in Caracas time zone. Helpers: `.current`, `.upcoming`, `.parse`, `.parse_date`, `#guest_accessible?`, `#formatted_range`, `#date_for_weekday`. |
| `Dish` (`dishes`) | `name` (uniq), `categories` (JSONB GIN), `category` (legacy primary). `CATEGORIES`: `Breakfast`, `Lunch`, `Dinner`, `Snack`, `Other` | `categories=` and `before_validation` keep `category` synced with `categories.first`. Scope: `for_category(cat)`. Helper: `ApplicationHelper#dish_category_badge_class`. |
| `Ingredient` (`ingredients`) | `name` (uniq), `supermarket_section`, `pantry_staple` (bool, default `false`) | `SECTIONS` ordered by Venezuelan market stops (`Verdulería`, `Carnicería`, `Charcutería`, `Lácteos`, `Panadería`, `Víveres`, `Despensa`, `Congelados`, `Bebidas`, `Limpieza`, `Otros`). Helpers: `normalize_section`, `find_or_create_normalized!`. |
| `DishIngredient` (`dish_ingredients`) | `dish_id`, `ingredient_id` (uniq pair), `suggested_quantity` | Catalog quantities represent **single-serving (1 person)** portions. |
| `MealPlan` (`meal_plans`) | `date` (uniq), `lunch_dish_id`, `dinner_dish_id` (FK `on_delete: :nullify`) | `DEFROST_SECTIONS = %w[Carnicería Congelados]`. Scopes `with_dishes_and_ingredients`, `in_week(week)`; helpers `.for_week`, `.save_week!`, `.import_schedule!`, `.copy_week!`, `#day_of_week`, `#defrost_ingredient_names`. |
| `HouseholdSetting` (`household_settings`) | Singleton: `servings_multiplier` (`1..10`, default `2`), `diet_guidelines` (text) | **Important**: use `current_or_default` on guest/read paths (no DB write); use `current` on authenticated writes. |
| `AiChatSession` / `AiChatMessage` / `AiChatProposal` | `mode` (`menu`/`pantry`), `week_start_date`, `proposed_changes`, `proposed_plan`, `proposed_dishes`, `conversation_rules`, `pending_pantry_changes` (JSONB); cascade delete | Intent-driven conversational Gemini chat (Menu & isolated Pantry modes) with single active living proposal (`AiChatProposal`), conversation rules, diet-profile suggestions, and `staged_plan?` helper. |
| `ApiKey` (`api_keys`) | `name`, `token_digest` (SHA-256 uniq), `active`, `last_used_at` | Plaintext token shown once on creation; never stored in cleartext. |

### Services (`app/services/`) & Shared Views

- **`ShoppingListGenerator`**: Counts every repeated lunch/dinner occurrence (no SQL dedup), scales by `servings` (`1..10`, resolved via `ApplicationController#current_household_servings`: `shopping_servings` cookie → `HouseholdSetting`), normalizes metric weights/volumes/fractions/Spanish countables, returns `#generate_grouped` (`:fresh` vs `:pantry` via `pantry_staple`).
- **`GeminiClient`**: `Net::HTTP` REST client for Gemini `v1beta` Structured Outputs (`INTENT_CHAT_SCHEMA`, `PANTRY_RESPONSE_SCHEMA`, `DISH_SUGGESTION_SCHEMA`), aliases `gemini-3.1-flash` → `gemini-3.1-flash-lite`, retries `FALLBACK_MODELS` on `404/429/500/502/503`, timeouts `10s`/`45s`.
- **`AiCopilotService` / `AiProposalService` / `ConversationRuleManager` / `ProfileSuggestionManager` / `AllergenGuard` / `ProfileSaveClaimGuard`**: Intent-driven 2-week horizon chat (`PlanningHorizon`), injects `HouseholdSetting#diet_guidelines` and active conversation rules, transactional user+assistant persistence, living proposal upsert/refinement/apply, diet-profile suggestion confirmation & five-layer allergen blocking, `ensure_latest_schema_cache!`, and `suggest_ingredients_for_dish` (single-serving).
- **Reusable partials & helpers**: `app/views/shopping_lists/_section_cards.html.erb`, `app/views/meal_plans/_readonly_meal_slot.html.erb`, `app/views/api_keys/_manager.html.erb`, `ShoppingListsHelper`.

---

## Auth, Routes, Rate Limits & API

- **Single-owner auth (`ApplicationController`)**: `before_action :require_authentication!` compares SHA-256 of `ENV["APP_ACCESS_PASSWORD"]` against 60-day `cookies.encrypted[:owner_session]` via `secure_compare` (fails closed when blank).
- **Public guest read-only endpoints (`allow_guest_access`)**:
  - `GET /` (`MealPlansController#index` — defaults to Day View `?view=day`, Week View `?view=week`). Never instantiate `AiChatSession` or write `HouseholdSetting` for guests.
  - `GET /shopping_list` (`ShoppingListsController#show` — `localStorage` check-off & offline extras keyed by Caracas ISO week `%G-W%V`, WhatsApp export).
  - `GET /dishes` & `GET /dishes/:id` (`DishesController`).
- **Owner-only web routes**: `PATCH /meal_plans/update_day`, `PATCH /meal_plans/update_week` (single transactional Week View form), `POST /meal_plans/copy_previous_week`, `GET /ai_chat` (conversational AI chat in Menu & Pantry modes), `/ai_chat_sessions/*` (`switch`, `apply`, `remove_rule`, `accept_profile_suggestion`, `dismiss_profile_suggestion`, `apply_pantry`, `discard_pantry`, `undo_pantry`, plus nested `ai_chat_messages` and `proposals`), `/agent_runs/*`, `/ai_copilot/{export,import}`, `/dishes/{new,create,edit,update,destroy,suggest_ingredients}`, `/ingredients/*`, `GET /settings` (`tab=diet|dishes|integrations|pantry|agent`), `PATCH /settings/{household,pantry,agent}`, `/api_keys/*`.
- **Rate limits (`rate_limit`)**: `SessionsController#create` (`5/15m`), `AiChatMessagesController#create` (`15/5m`), `DishesController#suggest_ingredients` (`15/5m`).
- **JSON API (`/api/v1`)**: `Api::V1::BaseController < ActionController::API`, Bearer token (`ApiKey`). Exposes `GET` + `POST .../import` for `/api/v1/dishes` and `/api/v1/meal_plans` (includes nested `lunch_dish`/`dinner_dish`, ingredients, and `defrost_items`).

---

## UI, Biteclub Theme, Mobile & PWA

- **Biteclub palette (`app/assets/stylesheets/application.css`)**: `#ffffff` / `#f8f9fa` backgrounds, Charcoal `#141414`, Lime Green `#9bc024`, Action Blue `#0094e4`, `#e9e9e9` borders, `box-shadow: 0 4px 20px rgba(0,0,0,0.05)`. No heavy gradients, no inline styles, no `.html_safe`.
- **Mobile navbar budget (`390x844` / `412x915`)**: Keep max 4 top-level links — owner sees `Calendario`, `Compras`, `Chat IA`, `Configuración` (+ `Salir`), with `Platos` inside `/settings?tab=dishes` and `Ingredientes` inside the dishes catalog; guest sees `Calendario`, `Compras` (+ `Entrar`).
- **Daily UX**: Authenticated Day View is read-first with an on-demand edit toggle and clickable tomorrow defrost radar strip.
- **PWA & cache busting**: `app/views/pwa/manifest.json.erb` + `service-worker.js` (network-first cache `CACHE_NAME = "dailymeals-v4"` for `/`, `/shopping_list`, `/dishes`; skips `/api/`, `/session`, `/settings`, `/ai_chat`). When changing `public/icon.{svg,png}` or `public/favicon.ico`, bump both `?v=N` query strings and `CACHE_NAME`.
- **Privacy**: `<meta name="robots" content="noindex, nofollow">` and `public/robots.txt` disallow all crawlers.

---

## Repository & Agent Structure

- **`.agents/rules/claude.md`** — Detailed coding conventions, TDD, and Biteclub styling rules.
- **`.agents/skills/`** — Lifecycle skills loaded on demand:
  - `build-spec` — Start `feat/<FEAT-XX>-<slug>` from fresh `main`, write `overview.md`, `implementation.md`, and 2 HTML mockup variants.
  - `choose-mockup` — Present variants to the user, record winner, delete discarded HTML file.
  - `merge-spec` — Seal approved spec & mockup on the active `feat/` branch (no local merge to protected `main`).
  - `build-feature` — Run migrations and implement via TDD on the active `feat/` branch.
  - `review-implementation` — Staff-level security, stability, migration-drift, orphan-cleanup, i18n, and performance review via independent subagent.
  - `qa` — Playwright Chrome visual/functional gate on desktop (`1280x800`) and mobile (`390x844`) with mandatory screenshot inspection and dev DB cleanup.
  - `close-feature` — **Mandatory final step**: append prose entry to `History.md`, delete `implementation.md` + `mockups/` + `_product/current.yml`, push branch, open PR (to `main` or parent branch in stack mode), verify CI, and **pause for user review before merge**.
  - `orchestrate-stack` — Multi-feature stacked PR orchestration playbook (`Builder → Reviewer → Visual QA → Stacked PR → Holistic Prod Audit → 5-Layer QA → Async Merge`).
- **`_product/<domain>/`** — `overview.md` is permanent; `implementation.md` and `mockups/` are deleted by `close-feature`. `_product/current.yml` is gitignored local lifecycle state.
- **`History.md`** — Newest-first prose development log (`FEAT-XX` / `FIX-XX`). Read only the top entries during pre-flight to determine the next sequential ID. Written exclusively by `close-feature`.
- **`spec/`** — `models/`, `requests/`, `services/`, `db/seeds_spec.rb`, `deploy/caddy_config_spec.rb`.

---

## Feature Lifecycle (Small Stacked PRs on Protected `main`)

`main` is protected by GitHub Branch Protection requiring a Pull Request and passing `scan_ruby`, `lint`, and `test` checks.

- **Small PR Budget (Mandatory)**: Target **200–400 LOC per PR** (soft ceiling **~500 LOC** excluding generated schema noise). Small fixes/features (≤400 LOC) use a single PR (`feat/<FEAT-XX>-<slug>` or `fix/<FIX-XX>-<slug>`). Any medium or large feature (>400 LOC) **must be split into a linear chain of small, independently green stacked PRs** (`feat/feat-XX-p1-<slice>` → `feat/feat-XX-p2-<slice>` → ... → `feat/feat-XX-pN-<slice>`, with no upper limit on PR count — 6 or 10+ PRs is encouraged for fast manual review) following `.agents/skills/orchestrate-stack/SKILL.md`.

1. **Pre-flight** — Read top of `History.md` for next `FEAT-XX`/`FIX-XX` ID; confirm no `[OPEN]` entry and `_product/current.yml` does not exist.
2. **Spec (`build-spec`)** — `git checkout main && git pull --ff-only`, branch from `main`, write `overview.md`, `implementation.md` (including a **PR Stack Plan** if >400 LOC), and `mockups/`.
3. **Approval (`choose-mockup` → `merge-spec`)** — Wait for explicit user approval of spec + mockup, delete discarded variant, commit approved spec.
4. **TDD (`build-feature` / `orchestrate-stack`)** — Implement one small slice per stacked branch (≤400–500 LOC each): migrations/models → services → controllers → UI surfaces → PWA, verifying `rspec`, `rubocop`, and `brakeman` on every PR.
5. **Review (`review-implementation`)** — Audit security, stability, i18n, and performance per slice/PR.
6. **QA (`qa`)** — Verify rendered UI, responsive viewports, console/network health, and i18n in Playwright Chrome (when UI or user-facing flows changed).
7. **Close & PR (`close-feature` — cannot be skipped)** — On the final PR (`N/N`), write `History.md`, delete `implementation.md` + `mockups/` + `_product/current.yml`, push branch, open the final stacked PR, confirm CI passes across the stack, and **wait for explicit user approval before sequential async merging**.

---

## Coding Standards, Testing & CI Verification

Follow `.agents/rules/claude.md` plus these non-negotiable rules:
- **Rails 8 conventions**: Use native `params.expect` (not `params.require`), HTTP status `:unprocessable_content` (never deprecated `:unprocessable_entity`), bang methods (`save!`, `create!`, `update!`, `destroy!`) unless graceful failure is required, `ActiveRecord::Base.transaction` for multi-record writes, positive boolean naming (`active?`, `visible?`), YARD docs, strict `config/locales/es.yml` i18n, and **0 deprecation warnings**.
- **RSpec auth gotcha (`spec/rails_helper.rb`)**: All `type: :request` specs auto-authenticate in `before(:each)` (`APP_ACCESS_PASSWORD = "test-owner-secret-2026"`). Pass `:unauthenticated` metadata to test guest/logged-out behavior.
- **Seeds (`db/seeds.rb`)**: Must stay strictly idempotent (runs automatically on every production deploy), focused on Lunch/Dinner dishes with concrete Venezuelan produce, guarded by `spec/db/seeds_spec.rb`.
- **Required CI checks (run locally before opening/updating any PR)**:
  ```bash
  bundle exec rspec
  bin/rubocop
  bundle exec brakeman --no-pager --except EOLRails
  ```
  > When setting up a fresh test DB, use `bundle exec rails db:create db:schema:load RAILS_ENV=test` (never `db:prepare` in test, to avoid seeding the test DB).

---

## Production Deploy & VPS Guardrails

- **Stack**: `compose.production.yml` (PostgreSQL 16 + Puma + Caddy 2) on Hetzner VPS (`/opt/daily_meals`). Merging into `main` triggers `.github/workflows/ci.yml`'s `deploy` job (`git reset --hard origin/main`, rebuild containers, conditional Caddy recreate, `rails db:seed`).
- **Caddy multi-site rule (CRITICAL)**: `deploy/Caddyfile` must contain **only** DailyMeals (`{$SITE_ADDRESS::80}`) + `import /etc/caddy/sites/*.caddy`. Other VPS sites live in gitignored `deploy/caddy.d/*.caddy` (mounted `:ro` at `/etc/caddy/sites`). Guarded by `spec/deploy/caddy_config_spec.rb`.
- **Server boundary**: Never SSH into or interact with the remote VPS directly unless explicitly requested by the user. Never merge a PR to `main` without explicit user approval.

---

## Local Environment Workarounds

- **PostgreSQL role**: ensure system role `dixon` exists as a superuser (`psql -U postgres -c "CREATE ROLE dixon WITH SUPERUSER LOGIN;"`).
- **Linuxbrew native gem compilation**: if `bundle install` fails on missing `gmkdir`/`ginstall`:
  ```bash
  ln -sf /usr/bin/mkdir /home/linuxbrew/.linuxbrew/bin/gmkdir
  ln -sf /usr/bin/install /home/linuxbrew/.linuxbrew/bin/ginstall
  ```
