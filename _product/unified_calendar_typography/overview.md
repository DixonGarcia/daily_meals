# Unified Calendar Header Bar & Biteclub 4-Tier Typography Hierarchy (FEAT-18)

## Overview

FEAT-18 refines DailyMeals' primary calendar navigation and establishes a disciplined, application-wide typography scale within the Biteclub minimalist light theme:

1. **Unified Native Calendar Header Bar (Proposal 1)**: Merges the separate page-level Day/Week toggle bar and two-row week switcher into a single cohesive card (`.calendar-unified-bar`) modeled after native calendar apps.
2. **Biteclub 4-Tier Typography Hierarchy**: Eliminates all overly heavy `800`/`850` font weights across the stylesheet and views, standardizing the entire UI onto four intentional weights (`400`, `500`, `600`, `700`) and softening overused `<strong>` tags in ERB partials.

---

## Part 1: Unified Calendar Header Bar (Proposal 1)

### Structure
- **Single Card Container (`.calendar-unified-bar`)**:
  - **Left — Week Navigator (`.calendar-week-nav`)**:
    - Previous week arrow (`‹`, disabled when outside guest boundaries).
    - Compact two-line date stack: date range (`30 nov – 6 dic` at `font-weight: 600`) above a subtle status subline with a semantic dot (`Sem. 49 · Actual` / `Planificando` / `Semana pasada` at `font-weight: 400`–`500`).
    - Next week arrow (`›`, disabled when outside guest boundaries).
  - **Right — Controls (`.calendar-right-controls`)**:
    - Segmented view toggle (`Día | Semana`) on a neutral `#f1f3f5` track with an elevated `#ffffff` active segment (`#141414`, `font-weight: 600`), inactive segment at `font-weight: 500`, and no calendar emojis.
    - Contextual single quick-jump chip (inline on desktop, slim sub-row on mobile):
      - When viewing the current week (and today in Day View, or in Week View): **`Próxima semana →`** (`root_path(view: @view_mode, week: @upcoming_week.key)`).
      - When viewing any other week or a non-today date in Day View: **`← Hoy`** (`root_path(view: @view_mode)`) styled in the unified neutral Biteclub pill palette (`font-weight: 500`).
  - **Connected AI Chat Stepper (`/ai_chat`)**: Upgraded the 3-step phase bar to a connected horizontal progress stepper (`1 — 2 — 3` with numbered circular badges, `✓` completion badges, and animated Lime connector lines).
  - **Integrated Day Strip (Day View)**: The 7-day Monday–Sunday chip bar sits cleanly inside the unified shell beneath a hairline divider, reducing vertical chrome on mobile (`390px`) while keeping zero horizontal overflow.

### Guest Access Boundaries
- `can_go_prev` and `can_go_next` enforce `authenticated? || target_week.guest_accessible?`.
- Both contextual jump targets (current week / today and upcoming week) are always guest-accessible.

---

## Part 2: Biteclub 4-Tier Typography Hierarchy

All `font-weight: 800` and `font-weight: 850` declarations are removed in favor of a clear 4-tier scale:

| Tier | Weight | Usage |
| :--- | :--- | :--- |
| **Primary Focal Points** | `700` | Brand logo (`.nav-logo`), headings (`h1`–`h6`, `.section-title`, `.vault-title`), shopping section headers, day card headers, primary dish links, filled primary CTAs, active day chip number. |
| **Active States & Key Values** | `600` | Active navigation/tab/toggle labels, eyebrows and section labels (`.meal-label`, `.tomorrow-radar-label`, `.form-label`), stepper controls, quantities (`.shopping-qty-pill`, `.shopping-item-qty`, `.dish-ing-qty`), catalog links, secondary filled/AI buttons, calendar date range. |
| **Utility Controls & Metadata** | `500` | Inactive navigation/tabs/toggles, secondary/utility/danger buttons, table headers, badges/pills/status tags, day chips, quick-jump chips, suggestion chips, parameter chips, ingredient quantities in day pills, tomorrow radar dish names. |
| **Body & Muted Sub-labels** | `400` | Standard body text, muted date sub-ranges (`.shopping-week-tab-range`, `.copilot-week-pill-body small`, calendar week subline). |

### ERB `<strong>` Softening
- `app/views/meal_plans/_readonly_meal_slot.html.erb`: Ingredient quantities use `<span class="day-ing-qty">` (`font-weight: 500`).
- `app/views/meal_plans/index.html.erb`: Tomorrow radar dish names use `<span class="tomorrow-radar-dish">` (`font-weight: 500`).
- `app/views/ai_chat_sessions/_workspace.html.erb`: Target week pill titles use `<span class="copilot-week-pill-title">` (`font-weight: 500`, `600` when checked).
- `app/views/api_keys/_manager.html.erb`: API key names use `<span class="api-key-name">` (`font-weight: 600`), eliminating inline styling.
