# DailyMeals — Product Documentation

This directory holds permanent feature overviews and the living [product backlog](BACKLOG.md) for **DailyMeals**.

> **Authoritative current state**: Each `_product/<domain>/overview.md` is a permanent point-in-time record of what that feature shipped. For the up-to-date architectural and runtime map, see [`.agents/AGENTS.md`](../.agents/AGENTS.md) and [`History.md`](../History.md).

## Directory Structure

- **`_product/BACKLOG.md`** — Living backlog of upcoming features, pre-spec brainstorms, and deferred Phase 2 ideas.
- **`_product/ai_chat/overview.md`** — Canonical overview of the current conversational `/ai_chat` Menu workspace (`FEAT-26`–`FEAT-31`, `FIX-07`, `FIX-10`).
- **`_product/<domain>/overview.md`** — Permanent specification overviews for shipped features (`FEAT-02`–`FEAT-31`), covering business context, domain concepts, core rules, and selected mockup variants. Older AI Chat overviews (`conversational_ai_planner`, `dedicated_ai_chat_nav`, `whatsapp_chat_history`, `week_shopping_chat`, `ai_copilot`) carry superseded/legacy banners and are retained for historical reference.
- **Legacy `specification.md` files** (`inventory_management`, `meal_planning`, `shopping_list`, `ai_copilot`, `dashboard`) — Original `FEAT-00` bootstrap specifications retained for historical reference.

## Temporary Lifecycle Artifacts

During an active feature cycle (`build-spec` → `choose-mockup` → `merge-spec` → `build-feature` → `review-implementation` → `qa` → `close-feature`), the following temporary files are created and automatically deleted when `close-feature` runs:

- `_product/<domain>/implementation.md` — Technical implementation plan.
- `_product/<domain>/mockups/` — Interactive HTML layout variants.
- `_product/current.yml` — Gitignored local lifecycle state tracker.
