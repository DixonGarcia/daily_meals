---
name: orchestrate-stack
description: Playbook for orchestrating a multi-feature stacked PR chain in DailyMeals using specialized subagents (Builder, Independent Staff Code Reviewer, Visual QA Checker, Holistic Prod Auditor, and 5-Layer QA Executor) with safe sequential async merging.
---

# Orchestrate a Stacked PR Chain (`orchestrate-stack`)

Use this skill when the user asks you to act as an **Orchestrator** across multiple planned features (`FEAT-XX`..`FEAT-YY`) delivered as a **stacked Pull Request chain** on GitHub, delegating implementation, code review, and visual/E2E verification to specialized subagents.

---

## 🎯 Core Orchestration Principles

1. **Clear Role Separation (No Self-Grading)**:
   - **Orchestrator (You)**: Owns architecture alignment, UX/mockup decisions (when delegated by the user), branch ordering, finding triage, and final user communication.
   - **Builder Subagent (`self`)**: Implements one `FEAT-XX` per branch via TDD (`build-spec` → `build-feature`), runs `rspec`, `rubocop`, `brakeman`, and reports back.
   - **Independent Reviewer Subagent (`research`)**: Fresh-context staff-level code review on `git diff <base>..HEAD` following `review-implementation` (Security, Stability, Migration Drift Safety, Orphan Cleanup, i18n, Performance).
   - **Visual QA Subagent (`self`)**: Runs Playwright Chrome on Desktop (`1280×800`) and Mobile (`390×844`), captures screenshots into scratch/artifacts, inspects them via `read_file`, and verifies zero console/network/overflow errors.
2. **Keep the Stack Linear & Clean**:
   - Branch 1 bases on `main` (`PR #1 → main`).
   - Branch `k` bases on Branch `k-1` (`PR #k → feat/<FEAT-(k-1)>-...`).
   - **Rule for follow-up polish**:
     - Small visual/i18n/bug fixes that belong to an open PR's scope (or sit cleanly on the top PR without rebasing downstream branches) → commit directly to the **top PR of the stack** (`git push`).
     - New user-facing capabilities or cross-screen redesigns → open a **new `FEAT-XX` PR** stacked on top of the current tip.

---

## 🚀 End-to-End Orchestration Workflow

### Phase 1: Per-Feature Cycle (Repeat for each `FEAT-XX` in the stack)
1. **Branch & Spec**: Create `feat/<FEAT-XX>-<slug>` from `<parent-branch>` (`main` for the first PR). Write `_product/<domain>/overview.md` (permanent) and `implementation.md` (temporary). If UI changes need user alignment, present 2 mockup variants; if the user delegated UI decisions to the orchestrator, select the cleanest Biteclub variant and document why.
2. **Build (`Builder` subagent)**: Implement via TDD, enforce Biteclub UI & Typography Guardrails (`build-feature`), run `bundle exec rspec`, `bin/rubocop`, and `bundle exec brakeman --no-pager --except EOLRails`.
3. **Independent Review (`Reviewer` subagent)**: Spawn a fresh `research` subagent against `git diff <parent-branch>..HEAD`. Triage findings:
   - Fix all **Critical / High / High-leverage Medium** issues immediately.
   - Document why low-value nits were deferred.
4. **Visual Gate (`Visual QA` subagent — mandatory whenever views/CSS changed)**:
   - Boot local Rails server on port `3001`, run Playwright Chrome at `1280×800` and `390×844`, inspect screenshots with `read_file` (both subagent and orchestrator when critical), restore dev DB baseline, and shut down the server.
5. **Close & Open Stacked PR (`close-feature`)**:
   - Append prose entry to `History.md`, delete `implementation.md`, `mockups/`, and `_product/current.yml`.
   - Push branch and open PR against `<parent-branch>`:
     ```bash
     gh pr create --base <parent-branch> --title "feat: FEAT-XX <short title>" --fill
     ```
   - Verify CI (`scan_ruby`, `lint`, `test`) passes before moving to the next feature in the stack.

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
