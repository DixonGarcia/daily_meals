---
name: orchestrate-stack
description: Playbook for orchestrating small, reviewable stacked Pull Request chains in DailyMeals — both for splitting a single medium/large feature into small stacked PRs (≤400-500 LOC each) and for multi-feature chains — using specialized subagents with safe sequential async merging.
---

# Orchestrate a Stacked PR Chain (`orchestrate-stack`)

Use this skill whenever:
1. A **single feature (`FEAT-XX`)** is medium or large (estimated **> 400 LOC** total) and must be split into a **stack of small, easily reviewable PRs** (e.g., 3 to 10+ PRs — as many as needed so each PR can be manually reviewed in <5 minutes).
2. Multiple planned features (`FEAT-XX`..`FEAT-YY`) are delivered as a **stacked Pull Request chain** on GitHub.

---

## 📏 Small PR Budget & Mandatory Slicing Rule

Large monolithic PRs (1,000+ LOC mixing migrations, services, controllers, views, CSS, and JS) are **strictly prohibited** in DailyMeals.

- **Target diff per PR**: **200–400 LOC** changed (hard soft-ceiling **~500 LOC**, excluding generated `db/schema.rb` noise).
- **No limit on PR count**: A single `FEAT-XX` may span **4, 6, or 10+ stacked PRs** if needed. Always optimize for fast, clear human code review over minimizing PR count.
- **Every PR in the stack MUST be**:
  - **Cohesive**: One clear responsibility (e.g., schema + models, one service, one controller/route slice, or one UI surface).
  - **Independently green**: Passes `bundle exec rspec`, `bin/rubocop`, and `bundle exec brakeman --no-pager --except EOLRails` on its own CI run.
  - **Sequentially stacked**: `PR 1` targets `main`; `PR k` targets `PR (k-1)`'s branch (`--base <prev-branch>`).

### Standard Slice Blueprint for a Single `FEAT-XX`
Branch naming: `feat/feat-XX-p1-<slice>` → `feat/feat-XX-p2-<slice>` → ... → `feat/feat-XX-pN-<slice>`
PR title format: `feat(FEAT-XX 1/N): <short slice summary>`

| Slice | Branch Example | Scope (Target ≤400 LOC each) |
| :--- | :--- | :--- |
| **1. Schema & Models** | `feat/feat-XX-p1-schema-models` | Approved `_product/<domain>/overview.md` + migrations + model validations/scopes/helpers + model specs. |
| **2. Service A** | `feat/feat-XX-p2-<service-a>` | One service (e.g., `GeminiClient` changes) + unit specs. |
| **3. Service B** | `feat/feat-XX-p3-<service-b>` | Next cohesive service (e.g., `PantryCopilotService` / `ShoppingListGenerator`) + unit specs. |
| **4. Controllers & Routes** | `feat/feat-XX-p4-controllers` | Routes + owner/guest controller actions + request specs (auth, `params.expect`, edge cases). |
| **5. UI Surface A** | `feat/feat-XX-p5-ui-<surface-a>` | First view partial + CSS + vanilla JS + `es.yml` keys + view/request specs. |
| **6. UI Surface B / PWA** | `feat/feat-XX-p6-ui-<surface-b>` | Second UI surface (e.g., Shopping List badges / PWA manifest & SW) + specs. |
| **N. Visual QA Polish & Close** | `feat/feat-XX-pN-close` *(or on final slice)* | Visual QA fixes (if any) + `History.md` entry + removal of temporary `implementation.md` / `mockups/` + `_product/current.yml`. |

> Split any slice further (e.g., `p5a` / `p5b` for CSS/JS or separate sub-views) whenever its diff approaches **500 LOC**.
> Keep `implementation.md` and `mockups/` out of intermediate PRs (or remove them in the final `close-feature` PR so reviewers aren't forced to scroll through temporary spec/HTML files in every diff).

---

## 🎯 Core Orchestration Principles

1. **Clear Role Separation (No Self-Grading)**:
   - **Orchestrator (You)**: Owns architecture alignment, the **PR Stack Plan** (breaking `FEAT-XX` into ≤400 LOC slices before coding), branch ordering, finding triage, and final user communication.
   - **Builder Subagent (`self`)**: Implements **one small slice per branch** via TDD (`build-feature`), verifies diff size (`git diff --stat <parent-branch>..HEAD`), runs `rspec`, `rubocop`, `brakeman`, and reports back.
   - **Independent Reviewer Subagent (`research`)**: Fresh-context staff-level code review on `git diff <parent-branch>..HEAD` for each slice (or grouped at logical boundaries) following `review-implementation`.
   - **Visual QA Subagent (`self`)**: Runs Playwright Chrome on Desktop (`1280×800`) and Mobile (`390×844`) once UI slices are in place, captures screenshots into scratch/artifacts, inspects them via `read_file`, and verifies zero console/network/overflow errors.
2. **Keep the Stack Linear & Clean**:
   - Branch 1 bases on `main` (`PR #1 → main`).
   - Branch `k` bases on Branch `k-1` (`PR #k → <branch-(k-1)>`).
   - **Rule for follow-up polish**:
     - Small visual/i18n/bug fixes that belong to an open PR's scope (or sit cleanly on the top PR without rebasing downstream branches) → commit directly to the **top PR of the stack** (`git push`).
     - New user-facing capabilities or cross-screen redesigns → open a **new stacked PR** on top of the current tip.

---

## 🚀 End-to-End Orchestration Workflow

### Phase 1: Per-Slice / Per-PR Cycle (Repeat for each slice `1..N` in the stack)
1. **Branch & Plan**:
   - Before coding slice 1, complete `build-spec` → `choose-mockup` → `merge-spec` and write a concrete **PR Stack Plan** in `implementation.md` listing every slice (`p1..pN`) and its estimated LOC (≤400 LOC each).
   - Create `feat/feat-XX-p<k>-<slice>` from `<parent-branch>` (`main` for `p1`).
2. **Build (`Builder` subagent)**: Implement **only** slice `k` via TDD, check `git diff --stat <parent-branch>..HEAD` to confirm it stays within the ~400–500 LOC budget, enforce Biteclub UI & Typography Guardrails (`build-feature`), and run `bundle exec rspec`, `bin/rubocop`, and `bundle exec brakeman --no-pager --except EOLRails`.
3. **Independent Review (`Reviewer` subagent)**: Spawn a fresh `research` subagent against `git diff <parent-branch>..HEAD`. Fix all **Critical / High / High-leverage Medium** issues immediately on the slice branch.
4. **Open Stacked PR for Slice `k`**:
   - Push `feat/feat-XX-p<k>-<slice>` and open a focused PR targeting `<parent-branch>`:
     ```bash
     gh pr create --base <parent-branch> --title "feat(FEAT-XX <k>/<N>): <short slice summary>" --fill
     ```
   - Verify CI (`scan_ruby`, `lint`, `test`) passes before branching slice `k+1` on top of it.
   - *Note*: Do **not** run `close-feature` (`History.md` + deleting `_product/current.yml`) on intermediate slices `1..N-1`.
5. **Visual Gate (`Visual QA` subagent — mandatory once UI slices are built)**:
   - Boot local Rails server on port `3001`, run Playwright Chrome at `1280×800` and `390×844`, inspect screenshots with `read_file`, fix any visual defects on the top UI slice (or a dedicated polish slice), restore dev DB baseline, and shut down the server.
6. **Close on the Final Slice (`close-feature` on slice `N/N`)**:
   - Append the prose entry to `History.md`, delete temporary `implementation.md`, `mockups/`, and `_product/current.yml`, push the final slice branch, open `PR N/N`, and confirm green CI.

---

### Phase 2: Stack-Wide Verification (Before Asking User for Merge Approval)
Once the top PR of the stack is open and green:

1. **5-Layer Test Plan & Execution** (recommended for multi-PR stacks):
   - **Agent A (`research` — QA Test Architect)**: Writes a 5-layer Test Plan artifact (`test_plan.md`) covering Smoke, Unit, Integration, Happy Paths, and Playwright Chrome E2E (Desktop + Mobile).
   - **Agent B (`self` — QA Test Executor)**: Executes all 5 layers against the stack tip, writes `test_report.md` (`GO` / `NO-GO`), restores dev DB, and leaves `git status` clean.
2. **Holistic Production & Migration Audit (`research` subagent on `main..HEAD`)**:
   - Verify **all cumulative migrations** run safely on live PostgreSQL 16 with existing production data **while the final top-of-stack model code is loaded** (zero live AR model calls in data migrations, Caracas time zone, safe defaults/backfills, idempotent `db/seeds.rb`).
   - Verify zero guest auth bypasses across all new routes, zero `Caddyfile`/`ci.yml` drift, and zero orphaned i18n keys or dead CSS.

---

### Phase 3: User Review Pause & Sequential Async Merge
1. **Mandatory Pause**: Present the complete PR stack table (links, summaries, CI status, QA report, and production audit verdict) to the user and **wait for explicit merge approval**. Never merge into protected `main` without explicit approval.
2. **Sequential Async Merge (Bottom → Top)** once approved:
   - GitHub blocks standard `gh pr merge` / synchronous `PUT /pulls/{n}/merge` on stacked PRs. Use the asynchronous merge REST endpoint in strict order (`PR #1` → `PR #N`):
     ```bash
     gh api -X PUT repos/<owner>/<repo>/pulls/<PR_NUMBER>/merge-async -f merge_method=merge
     ```
   - Poll `GET /repos/<owner>/<repo>/pulls/<PR_NUMBER>/merge-async/<uuid>` until `status == "merged"`.
   - Wait for GitHub to automatically retarget the next PR to `main` and finish its CI run (`mergeStateStatus == "CLEAN"`) before merging it.
   - If the final PR becomes `DIRTY` after GitHub auto-rebases intermediate branches, rebase only its own commits onto `origin/main`:
     ```bash
     git fetch origin --prune
     git rebase --onto origin/main <old-parent-sha>
     git push --force-with-lease origin <top-branch>
     ```
     Wait for green CI, then merge.
3. **Post-Merge Cleanup**:
   - Switch local workspace to `main`, `git pull --ff-only`, delete merged local/remote feature branches, and report the live GitHub Actions deploy run URL to the user.
