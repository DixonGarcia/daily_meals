---
name: build-spec
description: Guide for creating a formal feature specification inside _product/<domain>/ before any implementation begins. Creates a feat/ branch from a fresh main.
---

# Build a Feature Specification (`build-spec`)

Use this skill whenever you need to outline, design, or write a specification for a new feature or domain in DailyMeals before any code is written.

---

## 🔄 Lifecycle State

**This is Step 1 of the feature lifecycle.**

Before starting, perform the pre-flight check:
1. Read `History.md` — verify no entry is marked `[OPEN]`.
2. Confirm `_product/current.yml` does **not** exist. If it does, a feature is already in progress — stop and resolve it first.
3. Determine the next sequential `FEAT-XX` or `FIX-XX` ID from `History.md`.

**After completing all spec files**, create `_product/current.yml` with the following structure:

```yaml
# _product/current.yml
# Active feature lifecycle tracker. Created by build-spec. Deleted by close-feature.
# Do not edit manually — updated by each lifecycle skill.

feature:
  id: FEAT-XX          # e.g., FEAT-03
  slug: short-slug     # e.g., shopping-list
  domain: domain_name  # e.g., shopping_list

branches:
  feat: feat/FEAT-XX-short-slug    # e.g., feat/feat-11-weekly-budget

lifecycle:
  build-spec:            { status: done, completed_at: "YYYY-MM-DD" }
  choose-mockup:         { status: pending }
  merge-spec:            { status: pending }
  build-feature:         { status: pending }
  review-implementation: { status: pending }
  qa:                    { status: pending }
  close-feature:         { status: pending }

current_step: choose-mockup
```

---

## 📂 Output Structure

Every feature specification must live in its own directory `_product/<domain>/` and consist of:

1. **`overview.md`** — Business logic, concepts, rules, and domain explanations. Use [`overview_template.md`](./resources/overview_template.md).
2. **`implementation.md`** — Technical specifications: models, DB schemas, controllers, routes, i18n keys, acceptance criteria. Use [`implementation_template.md`](./resources/implementation_template.md).
3. **`mockups/`** — A folder of static HTML mockups. Required for any feature with a frontend.

---

## 🌿 Git Workflow (Run First)

Before creating any spec file, synchronize with the remote and create the feature branch (since `main` is protected, spec and implementation share one feature branch and merge via a single PR at `close-feature`, pausing for user spec approval before implementation begins):

```bash
# Standalone feature (branched from main):
git checkout main
git pull --ff-only origin main
git checkout -b feat/<FEAT-XX>-<short-slug>
# e.g.: git checkout -b feat/feat-08-guest-view

# Stacked feature (branched from the previous open PR's branch):
git checkout <parent-feat-branch>
git checkout -b feat/<FEAT-XX>-<short-slug>
```

> The branch name must include the feature ID and a short lowercase hyphenated slug describing the domain.
> In **Stacked PR mode** (see `orchestrate-stack`), record the parent branch in `_product/current.yml` (`branches.base: <parent-feat-branch>`) so `close-feature` targets the correct base branch.
> All spec files (`overview.md`, `implementation.md`, `mockups/`) are committed to this branch first, and implementation only begins after the user (or delegated orchestrator) approves the spec and mockup.

---

## 🔍 Parallel Research Rules

Before writing the spec, run a research phase to gather context. Follow these rules strictly:

- **No sequential research** — Run operations in parallel (concurrent tasks or a dedicated subagent) rather than blocking sequential reads.
- **Don't re-read context** — Check what files are already in the prompt context. Do NOT re-read files you already have full visibility of.
- **Single research subagent** — If needed, dispatch a single research subagent (`TypeName: "research"`) for bulk codebase exploration. Do not spin up multiple research subagents.

---

## 🎨 Mockup Design Rules

For any UI components, design and save mockups in `_product/<domain>/mockups/`.

- **Always provide 2 variants** — Every UI must have a Variant 1 and a Variant 2 using the same data and context, allowing a side-by-side comparison.
- **Interactive states** — Mockups must demonstrate interactive behavior using vanilla JS and CSS:
  - Toggleable dropdowns, modals, active selections.
  - Form validation states (error vs. success).
  - Empty states vs. loaded states.
  - Dynamic row append/remove.
- **Realistic localized data** — No placeholder text (no Lorem Ipsum). Use realistic Spanish content appropriate for the domain (e.g., real dish names like *"Milanesa de pollo con puré"*, real grocery sections like *"Carnicería"*).
- **Variant switcher** — Include an overlay bar or control at the top of the page allowing the user to toggle between Variant 1 and Variant 2 dynamically in the browser.
- **Biteclub theme** — Both variants must use:
  - Background: white (`#ffffff` / `#f8f9fa`).
  - Accent colors: Charcoal (`#141414`), Lime Green (`#9bc024`), Action Blue (`#0094e4`).
  - Thin borders (`#e9e9e9`), soft shadows (`box-shadow: 0 4px 20px rgba(0,0,0,0.05)`).
  - CSS variables matching the Rails `application.css` configuration.

---

## 🚀 Step-by-Step Workflow

### Step 1: Pre-flight & Git Setup
1. Read `History.md` and `_product/current.yml` (pre-flight checks above).
2. Run the git workflow to create the `feat/<FEAT-XX>-<slug>` branch.

### Step 2: Research Context
1. Check your current context for relevant models, controllers, and rules already loaded.
2. Inspect the existing DB schema (`db/schema.rb`), routes (`config/routes.rb`), and any related models/controllers in parallel.
3. If additional details are needed, spawn **one** research subagent with a clear objective.

### Step 3: Create the Folder Structure
```bash
mkdir -p _product/<domain>/mockups
```

### Step 4: Write `overview.md`
Use [`overview_template.md`](./resources/overview_template.md). Describe business requirements and core constraints.

### Step 5: Write `implementation.md`
Use [`implementation_template.md`](./resources/implementation_template.md). Ensure:
- Data models, columns, controllers, routes, variable names, and API response keys are in **English**.
- Front-end labels, views, buttons, flash alerts, and stored database data are in **Spanish** (via `es.yml`).
- **Mandatory PR Stack Plan**: Whenever the feature is estimated to exceed **~400 LOC** total, include a `## 5. PR Stack Plan` table breaking the implementation into small, independently green stacked PRs (`p1..pN`, targeting **200–400 LOC** each, hard soft-ceiling **~500 LOC**, with no upper limit on PR count — 6 or 10+ PRs is completely fine for clean manual review). See `orchestrate-stack` for the standard slice blueprint.

### Step 6: Design and Save Mockups
Create two distinct variants (e.g., `variant_1_list.html` and `variant_2_card.html`) under `_product/<domain>/mockups/`. Both must present identical data to allow a direct comparison.

### Step 7: Commit the Spec and Create State File
```bash
git add _product/<domain>/
git commit -m "spec(<domain>): add FEAT-XX overview, implementation spec, and mockups"
```
Then create `_product/current.yml` on disk (see Lifecycle State section above).
> `current.yml` is listed in `.gitignore` — it is **never committed to git**. It is a local-only state file that persists across skill invocations on the same machine.
