# Feature Overview: Conversational AI Chat (`/ai_chat`)

> **Canonical reference**: This document is the authoritative product overview of DailyMeals' current `/ai_chat` Menu workspace, consolidating `FEAT-26` through `FEAT-31`, `FIX-07`, and the `FIX-10` cleanup of legacy `FEAT-14` 3-phase planner routes/columns. For Pantry mode (`?mode=pantry`), see [`_product/pantry_inventory/overview.md`](../pantry_inventory/overview.md).

---

## 1. Business Logic & Domain Context

`/ai_chat` is an **intent-driven, single-stream conversational meal planner** powered by Google Gemini (`GeminiClient::INTENT_CHAT_SCHEMA`). Instead of forcing the owner through a rigid 3-phase wizard (`Discuss → Generate Menu → Review Grid`) with parameter panels and manual shortlists, the owner chats naturally in Spanish about anything from tonight's dinner to a full two-week plan, and the assistant responds with either a concise answer, a clarifying question with quick-reply chips, or a live, checkable change card embedded directly inside the assistant's message bubble.

The workspace is strictly isolated into two modes via the top segmented switcher (`Menú | Despensa`):
- **`menu` mode (default, `/ai_chat`)**: Conversational meal planning within a 2-week Caracas (`UTC-4`) planning horizon.
- **`pantry` mode (`/ai_chat?mode=pantry`)**: Voice/text fridge & pantry inventory updates with auto-apply and 1-tap undo, plus a 1-tap Inventory tab.

---

## 2. Core Capabilities

### 2.1. Intent-Driven Conversation & 2-Week Planning Horizon (`FEAT-26`)
- Every user turn is sent directly via `POST /ai_chat_sessions/:id/ai_chat_messages` with just `ai_chat_message[content]` (plus optional `target_week`)—no parameter panels or manual phase switches.
- `PlanningHorizon.current` bounds all proposals and day exceptions to the **current and upcoming ISO weeks** in Caracas time (`UTC-4`). Requests beyond the 2-week window are politely declined (`intent: "decline_out_of_horizon"`) with the exact furthest valid date.
- Supported intents: `ask_today`, `plan_slot`, `adjust_partial`, `plan_full_week`, `clarify_ambiguous`, and `decline_out_of_horizon`.
- Server-side date echoing ensures every proposed change includes a canonical Spanish date label (e.g., `"Martes 15 dic"`), and clarifying questions or non-proposing turns (`ask_today`, `clarify_ambiguous`, `decline_out_of_horizon`) never overwrite an active proposal.
- **Quick-reply chips**: Rendered inside the last assistant bubble as standalone POST forms (`POST /ai_chat_sessions/:id/ai_chat_messages`) when Gemini asks a clarifying question or offers immediate choices, and omitted from earlier messages.
- **Home `?week=` CTA pre-targeting**: Opening `/ai_chat?week=YYYY-Www` updates `AiChatSession#week_start_date` when the session has no staged plan (`!staged_plan?`) and no active `AiChatProposal`.

### 2.2. Living Proposal & Embedded Change Card (`FEAT-27`, `FEAT-29`)
- Each menu session has **at most one active `AiChatProposal`** (`status: "active"`), enforced by a partial unique index.
- The active proposal renders as a unified Biteclub card (`.living-proposal-card`) **embedded inside the assistant bubble** below `.chat-bubble-text`. Older proposals (`applied`, `superseded`, `discarded`) collapse into 1-line `.living-proposal-history-pill` summaries.
- **Selective application**: Every slot row (`chg-YYYY-MM-DD-slot`) has a persisted checkbox (`"selected"` boolean inside `proposed_changes`), allowing the owner to uncheck individual slots and apply only the desired changes (`POST /ai_chat_sessions/:id/proposals/:id/apply`) without closing the conversation.
- **Integrated new dishes**: Newly proposed dishes appear inside the same card with 1-click cascading `×` removal (`DELETE /ai_chat_sessions/:id/proposals/:id/remove_new_dish`).
- **In-place refinement**: Follow-up messages mutate the active proposal in place:
  - Missing minor ingredients on a catalog dish leave the proposal unchanged.
  - Missing main ingredients swap the dish on the same stable row.
  - Newly proposed dishes update their recipe and name in place across referencing slots.
  - Existing catalog recipes are never mutated from chat.
- **Sticky pending jump bar**: When the active proposal card scrolls out of view, `#copilot-pending-jump-bar` (*"Propuesta pendiente · N cambios · Ver"*) appears so the owner can jump straight back to it.

### 2.3. Conversation Rules & Calendar Exceptions (`FEAT-28`)
- One-off constraints mentioned in chat—such as eating out on Thursday, ordering pizza on Friday, or avoiding pork this week—are persisted as structured `day_exception` and `week_constraint` entries on `AiChatSession#conversation_rules` via `ConversationRuleManager`.
- Active rules are injected into every subsequent Gemini turn and displayed as removable `×` chips in `#copilot-rules-strip` directly above the composer (`DELETE /ai_chat_sessions/:id/remove_rule`).
- Applied day exceptions write directly to `MealPlan` (`*_exception_kind` / `*_exception_label`, mutually exclusive with `*_dish_id`) and are excluded from `ShoppingListGenerator` and defrost alerts.

### 2.4. Async Chat Send & In-Place Micro-Actions (`FEAT-30`)
- Submitting a message or tapping a starter/quick-reply chip appends an optimistic user bubble and an assistant `"Pensando…"` bubble (`.chat-bubble-assistant.is-thinking`), locks the composer until the response settles, and swaps the thread, rules strip, and pending jump bar in place via vanilla JS `fetch` + server-rendered ERB fragments.
- Network or HTTP failures mark the optimistic bubble as failed with a `"Reintentar"` button and restore the typed message to the composer.
- Micro-actions (toggling a proposal slot checkbox via `PATCH .../proposals/:id/toggle_change`, removing a proposed new dish, or removing a rule chip) update the DOM in place while preserving `#copilot-chat-thread` scroll position, with full HTML redirect fallbacks intact.

### 2.5. Diet-Profile Suggestions & Strict Allergen Guard (`FEAT-31`, `FIX-07`)
- Lasting household preferences mentioned in chat (`allergy`, `dislike`, `preparation`) are surfaced once per session in an inline `.profile-suggestions-card` beneath the assistant bubble with **`Sí, guardar`** (requiring explicit confirmation for allergies) and **`Solo esta vez`**. Temporary or one-off statements are discarded.
- `ProfileSaveClaimGuard` strips any premature save claims from Gemini's reply before persistence so the assistant never claims a preference was saved prior to owner confirmation.
- Accepted suggestions append canonical Spanish lines (`Alergia:`, `No nos gusta:`, `Preparación:`) to `HouseholdSetting#diet_guidelines`. Saved allergies are strictly enforced across five defense-in-depth layers via `AllergenGuard` (catalog filtering, chat turn filtering, immediate active-proposal purging upon acceptance, proposal/plan application blocking, and weekly planner agent search/validation).

### 2.6. Mobile-First Header, **Más** Menu & Agent Drafts (`FEAT-29`, `FEAT-21A`)
- On mobile (`390px`–`412px`), `/ai_chat` fills `100dvh` with a single-row header (`Menú | Despensa`, `+ Nuevo`, and `<details id="copilot-more-menu">` **Más** dropdown) and a single inner scrollable thread.
- The **Más** dropdown links to **Historial** (`#chat-history-modal`, up to 30 recent menu sessions loaded in one query), **Dieta del hogar** (`/settings?tab=diet`), and **Planificador agente** (`/agent_runs`, where autonomous weekly drafts generated by the background planner agent can be inspected, approved, or discarded).

---

## 3. Security & Access Control

- `/ai_chat`, `/ai_chat_sessions/*`, `/ai_chat_sessions/:id/ai_chat_messages`, and `/ai_chat_sessions/:id/proposals/*` are strictly **owner-only** (`before_action :require_authentication!`).
- Unauthenticated guests receive `302` redirects to `/session/new` for HTML/`*/*` requests and `401 Unauthorized` JSON (`{ ok: false, redirect_url: "/session/new" }`) for JSON requests, with zero `AiChatSession` or `HouseholdSetting` writes.
- `AiChatMessagesController#create` is rate-limited (`15/5m`), and menu vs. pantry actions enforce strict mode isolation (`require_menu_mode!` / `require_pantry_mode!`).
