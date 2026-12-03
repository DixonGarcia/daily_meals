# DailyMeals — Product Documentation

This directory holds permanent feature overviews and the living [product backlog](BACKLOG.md) for **DailyMeals**.

> **Authoritative current state**: Each `_product/<domain>/overview.md` is a permanent point-in-time record of what that feature shipped. For the up-to-date architectural and runtime map, see [`.agents/AGENTS.md`](../.agents/AGENTS.md) and [`History.md`](../History.md).

## Directory Structure

- **`_product/BACKLOG.md`** — Living backlog of upcoming features, pre-spec brainstorms, and deferred Phase 2 ideas.
- **`_product/<domain>/overview.md`** — Permanent specification overview for each shipped feature (`FEAT-02`–`FEAT-18`), covering business context, domain concepts, core rules, user stories, and the selected mockup variant.
- **Legacy `specification.md` files** (`inventory_management`, `meal_planning`, `shopping_list`, `ai_copilot`, `dashboard`) — Original `FEAT-00` bootstrap specifications retained for historical reference.

## Temporary Lifecycle Artifacts

During an active feature cycle (`build-spec` → `choose-mockup` → `merge-spec` → `build-feature` → `review-implementation` → `qa` → `close-feature`), the following temporary files are created and automatically deleted when `close-feature` runs:

- `_product/<domain>/implementation.md` — Technical implementation plan.
- `_product/<domain>/mockups/` — Interactive HTML layout variants.
- `_product/current.yml` — Gitignored local lifecycle state tracker.
