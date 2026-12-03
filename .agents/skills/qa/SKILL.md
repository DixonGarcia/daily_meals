---
name: qa
description: Guide for running automated visual and functional QA using Playwright (Chrome/Chromium) against a live local DailyMeals server, capturing screenshot evidence, and generating a structured report with findings.
---

# Visual & Functional Quality Assurance (`qa`)

Use this skill to perform an end-to-end visual and interactive check of a newly implemented feature (or bug fix) in a real headless/headed Chrome browser via Playwright. It verifies visual fidelity against the approved mockup and Biteclub theme, tests interactive flows, monitors browser console/network errors, captures screenshot evidence, and produces a structured QA report with findings.

---

## 🔄 Lifecycle State

**This is Step 6 of the feature lifecycle (after `review-implementation` and before `close-feature`).**
*(Note: Can also be invoked standalone at any time when requested by the user.)*

**Prerequisite check** — When running as part of a feature cycle, read `_product/current.yml` and verify:
```bash
cat _product/current.yml
```
- The file exists.
- `lifecycle.review-implementation.status` is `done`.
- `current_step` is `qa`.

**After completing QA with zero blocking findings**, update `_product/current.yml` on disk:
- Set `lifecycle.qa.status` to `done` and add `completed_at: "YYYY-MM-DD"`.
- Set `current_step` to `close-feature`.

> If blocking findings (bugs, broken flows, or critical visual regressions) are discovered, keep `current_step: qa`, report the findings to the user, fix them, and re-run QA before advancing to `close-feature`.

---

## 🎯 What QA Validates (Mandatory Visual Gate for UI PRs)

Every PR that modifies views, CSS, or user-facing flows **must** pass this visual & functional gate in Playwright Chrome **before** `close-feature` opens the PR:

1. **Visual Fidelity, Biteclub Tokens & Typography**
   - Matches the winning mockup in `_product/<domain>/mockups/` (when applicable).
   - Palette & button consistency: neutral controls use `#ffffff` / `#141414` / `#e0e2e5`, active states use Lime `#9bc024` or Charcoal `#141414` — flag any ad-hoc blue buttons, mismatched active states, or Unicode emojis (`↩️`, `① ② ③`) used as UI controls/steppers.
   - Typography hierarchy: verify `font-weight` stays within `400/500/600/700` (no `800`/`850` visual noise) and WCAG AA contrast on muted labels/links.
   - No broken layouts, overlapping buttons, redundant navbar links, double scrollbars (`100dvh` views), or horizontal overflow (`scrollWidth > innerWidth`).
2. **Responsive Layout**
   - **Desktop viewport**: `1280x800`
   - **Mobile viewport**: `390x844`
3. **Interactive Flows & States**
   - Guest view (unauthenticated read-only behavior, if applicable) vs. Authenticated Owner view (signing in via `/session/new`).
   - Modals open/close cleanly, dynamic JS rows clone/remove properly, forms submit and render flash messages.
   - Empty states vs. populated states.
4. **Localization (Spanish UI)**
   - 100% Spanish user-facing text.
   - Zero `.translation_missing` elements or raw English model/attribute leaks in the DOM.
5. **Browser Console & Network Health**
   - Zero uncaught JavaScript exceptions (`pageerror`), console errors, failed asset loads, or unexpected HTTP `4xx`/`5xx` responses.

---

## 🚀 Step-by-Step QA Workflow

### Step 1: Build the QA Test Plan
1. Read `_product/current.yml` to identify the active `<domain>` and `<FEAT-XX>`.
2. Read `_product/<domain>/overview.md`, `_product/<domain>/implementation.md`, and the winning mockup in `_product/<domain>/mockups/index.html`.
3. List the target routes, user personas (Guest vs. Owner), interactive actions, and viewports to inspect.

### Step 2: Prepare the Local Server & Evidence Directory
1. Prefer saving screenshots in the conversation scratch directory (`<artifactDir>/scratch/qa_evidence/`) so the git repository stays clean (or use `tmp/qa_evidence/` if standalone and clean up before committing).
2. Check if the Rails server is already listening, or start a dedicated background QA server on port `3001` with `APP_ACCESS_PASSWORD` configured:
   ```bash
   bin/rails server -p 3001 -d -P tmp/pids/qa_server.pid
   ```
3. Verify the server responds `200 OK` on `http://localhost:3001/up`.

### Step 3: Run Playwright Chrome Inspection
Write and execute a self-contained Playwright script (e.g., `tmp/qa_runner.mjs` or `tmp/qa_runner.py` using the local Playwright Python/Node environment) that launches Chromium/Chrome and performs the visual and functional checks:

- **Browser Setup**:
  - Launch Chromium/Chrome (`headless: true` by default, or `headless: false` if live visual window playback is requested).
  - Attach listeners for `page.on("console")`, `page.on("pageerror")`, and `page.on("response")` (flagging any status `>= 400`).
- **Execution & Evidence Capture**:
  - For each target view/flow:
    1. Navigate to the route and wait for network/DOM stability.
    2. Capture a full-page or viewport screenshot (`01_<step_name>_desktop.png`).
    3. Trigger interactive states (open modals, fill forms, toggle tabs, test error/empty states) and capture screenshot evidence of each state.
    4. Switch to mobile viewport (`390x844`) and capture mobile evidence (`02_<step_name>_mobile.png`).
    5. Run DOM assertions: check for `.translation_missing`, horizontal overflow (`document.documentElement.scrollWidth > window.innerWidth`), and expected visible elements.
- **Inspect Captured Screenshots (Mandatory)**:
  - Use `read_file` on **every** generated `.png` screenshot to visually inspect the rendered UI and compare it against the approved mockup and Biteclub guardrails. Never declare QA `PASS` based solely on DOM assertions.

### Step 4: Teardown Temporary Processes & Restore Dev DB
Always stop the dedicated QA Rails server, remove the temporary runner script, and clean up any synthetic test records created in the development database during interactive E2E runs:
```bash
kill $(cat tmp/pids/qa_server.pid) 2>/dev/null || true
rm -f tmp/qa_runner.mjs tmp/qa_runner.py
```
Verify `git status` is clean and the dev database is back to its baseline before closing QA.

### Step 5: Deliver the QA Report with Evidence & Findings
Present the final report to the user using the structure below.

---

## 📝 Output Format (QA Report)

```markdown
# 🧪 QA Report — [FEAT-XX] <Feature Title>

**Verdict**: [✅ PASS | ⚠️ PASS WITH OBSERVATIONS | ❌ FAIL]
**Branch**: `feat/<FEAT-XX>-<slug>`
**Viewports Tested**: Desktop (`1280x800`), Mobile (`390x844`)

---

## 📸 Visual Evidence & Flows Verified

1. **<Flow / Screen 1 Name>**
   - **Action performed**: [What Playwright navigated to / clicked / submitted]
   - **Result**: [What was verified visually and functionally]
   - **Evidence**: ![<Screen 1>](/absolute/path/to/screenshot_1.png)

2. **<Flow / Screen 2 Name (Mobile / Interactive State)>**
   - **Action performed**: [...]
   - **Result**: [...]
   - **Evidence**: ![<Screen 2>](/absolute/path/to/screenshot_2.png)

---

## 🔎 Findings

> If no issues were found, explicitly state: *"No visual, functional, localization, or console findings detected."*

### 🔴 Blockers / Functional Bugs (Must fix before closing)
- **[FINDING-01] <Short Title>**
  - **Location**: `<route or view file>`
  - **Description**: [What happened vs. what was expected]
  - **Evidence**: [Reference to screenshot or console error]
  - **Proposed Fix**: [Concrete root-cause fix]

### 🟠 Visual & Biteclub Theme Drift
- **[FINDING-02] <Short Title>**
  - **Location**: `<route or CSS selector>`
  - **Description**: [Deviation from winning mockup, spacing, overflow, or palette]
  - **Evidence**: [Reference to screenshot]

### 🟡 UX, Responsive & Localization Observations
- **[FINDING-03] <Short Title>**
  - **Description**: [Minor responsive alignment, missing i18n polish, etc.]

---

## 🖥️ Console & Network Health
- **JS Console Errors**: [0 / list]
- **Uncaught Page Exceptions**: [0 / list]
- **HTTP 4xx/5xx Responses**: [0 / list]
- **Untranslated i18n Keys**: [0 / list]
```
