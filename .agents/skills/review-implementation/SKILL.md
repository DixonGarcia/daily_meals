---
name: review-implementation
description: Guide for performing a thorough security, stability, localization, and performance review on DailyMeals implementation changes.
---

# Review an Implementation (`review-implementation`)

Use this skill whenever you need to review implementation code, database migrations, controllers, views, or pull requests in the DailyMeals application.

---

## 🤖 Independent Subagent Review & Triage Workflow (Mandatory)

To prevent self-review blind spots, **never rely solely on self-review**:

1. **Spawn an Independent Reviewer Subagent**: Launch a fresh-context subagent (`invoke_subagent`, e.g., `TypeName: "research"`, `Role: "Staff Code Reviewer"`) to inspect `git diff <base>..HEAD` and the touched files using the Review Framework below.
2. **Triage Findings (Orchestrator Decision)**: When the reviewer subagent returns its report, evaluate every finding against scope, risk, and maintainability:
   - **Worth Fixing Now**: Security bugs, data-integrity/transaction gaps, N+1 queries, guest-boundary leaks, broken edge cases, missing i18n, or high-leverage readability/DRY fixes. Apply these immediately and re-run `bundle exec rspec`, `bin/rubocop`, and `bundle exec brakeman --no-pager --except EOLRails`.
   - **Not Worth Changing / Defer**: Nitpicks, speculative abstractions, out-of-scope refactors, or premature optimizations. Explicitly note why they were skipped.

---

## 🔄 Lifecycle State

**This is Step 5 of the feature lifecycle.**

**Prerequisite check** — Before proceeding, read `_product/current.yml` and verify:
```bash
cat _product/current.yml
```
- The file exists.
- `lifecycle.build-feature.status` is `done`.
- `current_step` is `review-implementation`.

If the prerequisite is not met, stop and tell the user which step needs to be completed first.

**After completing the review**, update `_product/current.yml` on disk:
- Set `lifecycle.review-implementation.status` to `done` and add `completed_at: "YYYY-MM-DD"`.
- Set `current_step` to `qa` (or `close-feature` if there are no UI/user-facing changes and the user confirms skipping QA, marking `lifecycle.qa.status: skipped`).

> This is a local disk write only — `current.yml` is gitignored and never committed.

---

## 🔍 Review Framework

### 1. Security Analysis (Critical Priority)

- **Params & Status Codes** — Verify controllers use native Rails 8 `params.expect` (not `params.require`), `:unprocessable_content` (not deprecated `:unprocessable_entity`), and zero deprecation warnings.
- **SQL Injection** — Inspect raw SQL, AREL, and string interpolations inside `ActiveRecord` queries.
- **Authentication / Authorization** — Confirm all protected endpoints require authentication and guest-accessible (`allow_guest_access`) endpoints never write to the DB (e.g., use `HouseholdSetting.current_or_default`, guard `AiChatSession` creation).
- **XSS & Input Sanitization** — Verify HTML escaping in views (no `.html_safe` on untrusted data) and run `bundle exec brakeman --no-pager --except EOLRails` + `bin/rubocop`.

### 2. Stability Assessment (Critical Priority)

- **Fail Loudly** — Database mutations (creates, updates, deletes) must use bang methods (`save!`, `update!`, `destroy!`) so exceptions are raised, unless graceful handling is explicitly required.
- **Transactions** — Multi-record mutations (imports, consolidations) must be wrapped in `ActiveRecord::Base.transaction` to guarantee consistency.
- **Migration Drift Safety (Critical for Production & Stacked PRs)** — Data migrations must use parameterized raw SQL (`ActiveRecord::Base.sanitize_sql_array`) or inline anonymous model classes — **never** invoke live `app/models/` classes whose validations, scopes, or columns may change in later PRs. Verify `NOT NULL` columns have safe defaults or backfills, time-zone logic explicitly uses `Time.find_zone("Caracas")`, and `db/seeds.rb` stays strictly idempotent.
- **Nil Guards** — Check for potential `nil` reference errors; ensure safe navigation (`&.`) or guard clauses are in place.
- **Error Handling** — Verify that rescue blocks do not silently swallow critical errors.

### 3. Code Style, Localization, Cleanup & Theme (High Priority)

- **Language Separation**:
  - **Code & Database (strictly English)** — Schema names, model classes, variables, tables/columns, service objects, and JSON API payloads must be in **English**.
  - **UI & stored content (Spanish)** — ERB views, button labels, flash alerts, and select options must be in **Spanish** via `config/locales/es.yml`. Stored database records must also be in **Spanish**.
- **I18n & Orphan Cleanup** — No Spanish text hardcoded in controllers or views. Whenever a model, route, view, or UI element is removed or replaced, verify that obsolete keys in `config/locales/es.yml`, dead CSS selectors in `application.css`, and unused helpers/partials are pruned in the same PR.
- **YARD Documentation** — Classes, modules, and public methods must have structured YARD comments (`@param`, `@return`, `@raise`).
- **Biteclub Styling & Typography** — HTML views must conform to the minimalist Biteclub guidelines: white `#ffffff`/`#f8f9fa`, Charcoal `#141414`, Lime Green `#9bc024`, Action Blue `#0094e4`, thin borders `#e9e9e9`, shadow `0 4px 20px rgba(0,0,0,0.05)`, 4-tier typography (`400/500/600/700`, zero `800`/`850`), unified neutral button styles, and zero Unicode emojis as UI controls.
- **Positive Method Naming** — Use `active?` not `inactive?`, `visible?` not `hidden?`.
- **Controller-Model Alignment** — Keep controllers aligned with their models (`DishesController` for `Dish`, etc.).

### 4. Performance Evaluation (Important)

- **N+1 Queries** — Identify missing eager loading (`includes`, `joins`, `preload`) on associations.
- **Database Indexes** — Verify that migrations add indexes on foreign keys and commonly queried columns.
- **Memoization** — Flag expensive queries or calculations that could be memoized (`@list ||= ...`).

---

## 📝 Output Format

Structure the review output as follows:

```markdown
## Security Issues
[List vulnerabilities with severity and fix. Include file path on each item.]

## Stability Concerns
[List risks with impact assessment and solution. Include file path on each item.]

## Code Quality & Localization
[Review English/Spanish separation, hardcoded strings, i18n compliance, YARD docs, Biteclub adherence.]

## Performance Optimizations
[List improvements with expected impact (e.g., N+1 query fixes).]

## Positive Observations
[Acknowledge well-written code, solid test coverage, and good practices.]

## Summary
[Overall assessment and must-fix items before merging or deploying.]
```
