# Mobile UI Minimalism & Phone Layout Polish (FEAT-16)

## Overview

DailyMeals is primarily used on phones (`390x844` / `412x915`) during grocery runs, daily cooking checks, and evening meal planning. **FEAT-16** applies mobile-first minimalism across all primary screens while keeping desktop (`1280x800+`) layouts intact.

## Core Principles

1. **Eliminate Chrome Redundancy on Mobile**: When the active top navbar tab already identifies the current screen (`Calendario`, `Compras`, `Configuración`), hide duplicate page `<h1>`/`<h2>` headers on `<= 640px` viewports so primary content and controls sit immediately below the navbar.
2. **Above-the-Fold First**: Tighten vertical spacing, navbar height (~76–80px on `<= 640px`), and secondary metadata so the primary task fits above the 844px fold:
   - **Home Day View (`/`)**: Both **Almuerzo** and **Cena** cards fit above the fold.
   - **AI Chat (`/ai_chat`)**: The message input and `Enviar` button remain visibly above the fold.
3. **Single-Row Navigation & Segmented Controls**: Prevent 2-line wrapping on segmented controls, settings tabs, week bars, and sticky bottom docks at 390px width.
4. **Progressive Disclosure**: Collapse infrequently edited planning parameters on `/ai_chat` into a native `<details>` disclosure with a live summary pill while keeping all inputs inside the chat form.
5. **Zero Inline Styles & Clean Biteclub Styling**: Replace legacy inline styles with semantic CSS classes adhering to the Biteclub design palette.

## Screen-by-Screen Improvements

- **Global Mobile Navbar (`<= 640px`)**: Reduced vertical padding and logo height to ~76–80px while preserving touch targets and preventing horizontal overflow.
- **Home Calendar (`/`)**:
  - Removed `.mobile-quick-jumps` pill bar and its dead CSS (replaced by the persistent top navbar).
  - Hid `.calendar-main-title` on mobile and centered a compact `.view-toggle`.
  - Tightened `.week-compact-bar` so the week range and status tag fit on one row with compact `Esta semana` / `Próxima semana` pills below.
  - Removed `.sidebar-panel` (`.shopping-summary-card`) and its unused `ShoppingListGenerator` query completely from `/` (Shopping List lives in its dedicated `🛒 Compras` tab), rendering the calendar in a focused single-column container across desktop and mobile.
  - Unified active pill/tab accents across Calendar (`.quick-week-pill.active`), Shopping List (`.shopping-week-tab.active`), and AI Chat (`.copilot-week-pill`, `.copilot-phase-step.is-active`) to Biteclub Lime Green (`#9bc024`) with dark charcoal (`#141414` / `#262626`) text for crisp WCAG AAA contrast.
  - Removed the decorative calendar emoji from non-today Week View day cards.
  - Styled the empty-week banner actions (`Copiar semana anterior` + `Planificar con IA`) side-by-side in a compact row with secondary outline styling on the AI CTA, and hid the verbose save hint on mobile when no unsaved changes exist.
- **Dedicated AI Chat (`/ai_chat`)**:
  - Removed dashed outer border and outer card padding on `<= 640px` for a native full-width mobile chat experience.
  - Wrapped planning parameters inside a closed-by-default `<details class="copilot-params-disclosure">` with a live summary (e.g., `⚙️ Sem 49 · Lun a Vie · Alm + Cena`).
  - Tightened header and starter prompt spacing so the composer sits above the 844px fold.
- **Dish Detail (`/dishes/:id`)**:
  - Fixed overlapping action buttons (`← Volver al Calendario` and `✏️ Editar Plato`) using a flex `.dish-show-actions` container.
  - Hid the redundant page title on mobile and migrated all inline styles to semantic CSS classes.
  - Styled mobile ingredient rows as compact 2-column horizontal rows (name + subtle section on the left, bold quantity on the right).
- **Settings (`/settings`)**:
  - Hid the redundant `⚙️ Configuración` heading on mobile and kept all 3 `.settings-tabs` on a single horizontal row at 390px.
  - Placed `🥕 Ingredientes` and `➕ Agregar Nuevo Plato` side-by-side on mobile and flattened card-inside-card nesting on the Dishes tab.
  - Updated `api_keys.index.no_keys` Spanish copy from `"a la derecha"` to `"arriba"` for mobile accuracy.
- **Shopping List (`/shopping_list`)**:
  - Hid the redundant `🛒 Lista de Compras` title on mobile so the servings stepper sits cleanly at the top.
  - Kept the week switcher tabs strictly 2 lines, the 3 segmented tabs (`Frescos`, `Despensa`, `Extras`) on 1 single line, and the sticky bottom dock on 1 compact line at 390px.
