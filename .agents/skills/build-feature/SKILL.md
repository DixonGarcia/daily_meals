---
name: build-feature
description: Guide for implementing a DailyMeals feature from an approved specification using TDD, Rails 8, English/Spanish separation, and the Biteclub theme on the active feat/ branch.
---

# Implement a Feature (`build-feature`)

Use this skill to build and implement a feature after its specification files have been approved and sealed on the feature branch via `merge-spec`.

---

## 🔄 Lifecycle State

**This is Step 4 of the feature lifecycle.**

**Prerequisite check** — Before proceeding, read `_product/current.yml` and verify:
```bash
cat _product/current.yml
```
- The file exists.
- `lifecycle.merge-spec.status` is `done`.
- `current_step` is `build-feature`.

If the prerequisite is not met, stop and tell the user which step needs to be completed first.

**After the Green phase passes** (all specs green), update `_product/current.yml`:
- Set `lifecycle.build-feature.status` to `done` and add `completed_at: "YYYY-MM-DD"`.
- Set `branches.feat` to the actual branch name (e.g., `feat/feat-03-shopping-list`).
- Set `current_step` to `review-implementation`.

---

## Workflow Overview

```
Git Setup  →  Read Spec  →  Migrations  →  Write Specs (Red)  →  Implement (Green)  →  Refactor & Verify
```

---

## Step 1: Git Setup & Small PR Budget (Run First)

Check the **PR Stack Plan** in `_product/<domain>/implementation.md`:
- **Small feature/fix (≤ 400 LOC total)**: Implement on a single `feat/<FEAT-XX>-<short-slug>` branch.
- **Medium/large feature (> 400 LOC total — Mandatory Stacked PRs)**: **Never** bundle the entire feature into one giant PR. Follow `orchestrate-stack` and implement **one small cohesive slice per stacked branch** (`feat/feat-XX-p1-<slice>` → `feat/feat-XX-p2-<slice>` → ... → `feat/feat-XX-pN-<slice>`), targeting **200–400 LOC** per PR (hard soft-ceiling **~500 LOC**, no limit on PR count). Each slice must be independently green (`rspec`, `rubocop`, `brakeman`) and open its own stacked PR targeting the previous slice's branch before starting the next slice.

Verify you are on the active slice or feature branch:

```bash
git branch --show-current
# Single PR:  feat/<FEAT-XX>-<short-slug>
# Stacked PR: feat/<FEAT-XX>-p<k>-<slice>
```

> Before finishing any slice, run `git diff --stat <parent-branch>..HEAD`. If a slice grows past ~500 LOC, split it into two smaller stacked branches.

---

## Step 2: Read & Analyze Specification Files

1. Read the approved specification files on the active branch:
   - `_product/<domain>/overview.md`
   - `_product/<domain>/implementation.md`
2. Also inspect the existing codebase in parallel:
   - `db/schema.rb` — current table structure to avoid duplicate migrations.
   - `config/routes.rb` — existing routes to understand what to add/extend.
   - Related existing models and controllers for conventions to follow.
3. From the spec, identify:
   - Data models and schema migrations (in **English**).
   - Controller actions and routes (in **English**).
   - UI views (ERB) and locale strings (`config/locales/es.yml` in **Spanish**).
   - The selected mockup variant and its styling decisions.
   - Acceptance criteria that will drive the specs.

---

## Step 3: Database Migrations First

Before writing RSpec tests, create and run all necessary migrations. Tests cannot run against a schema that doesn't exist yet.

```bash
bin/rails generate migration CreateXxx ...
bin/rails db:migrate
bin/rails db:migrate RAILS_ENV=test
```

> Verify the migration landed correctly in `db/schema.rb` before proceeding to specs.

---

## Step 4: Test-Driven Development (TDD) Cycle

### 4.1. Write Unit Specs (Models & Services)
Create tests in `spec/models/<model_name>_spec.rb`:
- Test association macros using `reflect_on_association`.
- Test validations and custom model methods.

### 4.2. Write Integration/Request Specs (Controllers)
Create tests in `spec/requests/<controller_name>_spec.rb`:
- Test HTTP status codes and responses.
- Test parameter handling with `params.expect`.
- Test database state mutations and flash messages.

### 4.3. Run Tests (Red Phase)
Verify that tests fail before writing any implementation code:
```bash
bundle exec rspec spec/models/<model_name>_spec.rb spec/requests/<controller_name>_spec.rb
```
> If tests pass without any implementation code, the specs are not testing the right things. Revisit them.

---

## Step 5: Implementation (Green Phase)

Write the minimal code needed to pass all specs.

### 5.1. Language Separation
- **Code & DB (English)** — Models, attributes, controllers, service objects, helpers, variable names, and JSON payload keys must be in **English**.
- **UI & Data (Spanish)** — ERB templates, buttons, labels, and flash messages must use Spanish text via `config/locales/es.yml`. Stored database content must also be in **Spanish**.

### 5.2. Rails 8 Best Practices
- **Params** — Use `params.expect` (Rails 8+), not `params.require`.
- **Exceptions** — Use bang methods (`save!`, `create!`, `update!`, `destroy!`) to fail loudly, unless graceful failure is explicitly designed.
- **Service Objects** — Extract complex calculations (e.g., ingredient consolidation, list generation) into `app/services/`.
- **Transactions** — Wrap multi-record mutations in `ActiveRecord::Base.transaction`.

### 5.3. Biteclub Theme, Typography & Mobile UI Guardrails
- Use CSS tokens defined in `app/assets/stylesheets/application.css`. Do not introduce ad-hoc inline styles or `.html_safe`.
- **Palette & Button Semantics**:
  - Surfaces: `#ffffff` / `#f8f9fa`, thin borders `#e9e9e9`, soft shadow `box-shadow: 0 4px 20px rgba(0,0,0,0.05)`.
  - Neutral / utility buttons (arrows, jump pills like `← Hoy`, secondary actions): white `#ffffff` background, `#e0e2e5` border, Charcoal `#141414` text (`font-weight: 500`), `#9bc024` lime hover/focus border. **Never** add ad-hoc blue-tinted buttons when no sibling button uses blue.
  - Active / selected pills & primary positive actions: Biteclub Lime Green `#9bc024` with `#141414` text (or solid Charcoal `#141414` with `#ffffff` text for selected day chips). Reserve Action Blue `#0094e4` strictly for primary submit CTAs (e.g., `Enviar`) and subtle text links.
- **4-Tier Typography Scale**: Stick strictly to `400` (body/muted), `500` (interactive controls/tabs/pills), `600` (section titles/active states/primary dish names), and `700` (brand/page display titles only). **Never** use `font-weight: 800` or `850`.
- **No Emoji UI Controls**: Never use Unicode emojis (`↩️`, `①`, `②`, `③`) for navigation arrows, buttons, or step indicators — use crisp typographic arrows (`←`, `→`, `‹`, `›`) or CSS circular badges + connector tracks.
- **Mobile Minimalism (`390x844`)**:
  - Never duplicate top-level navbar destinations (`Calendario`, `Compras`, `Chat IA`, `Configuración`) as redundant cards or quick-jump buttons inside pages.
  - Full-height interactive views (such as `/ai_chat`) must use `100dvh` flex layouts with a single inner scroll region — zero double scrollbars and zero horizontal overflow.
- Use vanilla JS clone/append methods for dynamic form rows — no JS framework dependencies.

### 5.4. Navigation
If the feature introduces new views, verify that the application layout (`app/views/layouts/application.html.erb`) or shared nav partial includes a link to the new section. Users must be able to reach the feature from the main navigation.

---

## Step 6: Verification & Refactoring

### 6.1. Full Test Suite & Static Checks
Run the complete suite and CI linters/scanners to guarantee zero regressions, offenses, or deprecation warnings:
```bash
bundle exec rspec
bin/rubocop
bundle exec brakeman --no-pager --except EOLRails
```

### 6.2. Refactor & Document
- Refactor for clarity and remove any shortcuts made during the Green phase.
- Add YARD documentation to all public classes, modules, and non-trivial methods (`@param`, `@return`, `@raise`).
- Verify all user-facing text is localized in `config/locales/es.yml` — no hardcoded Spanish strings in views or controllers.

### 6.3. Commit Green + Update State + Refactor
```bash
# After Green phase (all specs pass) — update current.yml on disk first:
# set build-feature: done, current_step: review-implementation

git add .
git commit -m "feat(<domain>): implement FEAT-XX — <short description>"

# After Refactor:
git add .
git commit -m "refactor(<domain>): FEAT-XX — YARD docs, i18n cleanup, code polish"
```
