---
name: close-feature
description: Mandatory last step of every feature or fix cycle. Writes a prose entry in History.md, deletes implementation artifacts and lifecycle state, pushes the branch, opens a Pull Request to main, verifies CI, and pauses for explicit user approval before merge.
---

# Close a Feature (`close-feature`)

**This step is mandatory and cannot be skipped.** It must run as the final action after every `build-feature` or significant fix cycle is complete and all specs are green.

> **Stacked Small-PR Mode (Single Feature Split Across `1..N` PRs)**:
> When a feature is split into multiple small stacked PRs (`feat/feat-XX-p1-...` through `feat/feat-XX-pN-...` per `orchestrate-stack`), intermediate slices `1..N-1` push their branch and open a stacked PR (`gh pr create --base <prev-slice-branch> --title "feat(FEAT-XX k/N): <slice>"`) **without** running `close-feature`. Run `close-feature` strictly on the **final slice (`N/N`)** so `History.md` is written once and temporary spec artifacts (`implementation.md`, `mockups/`, `_product/current.yml`) are removed cleanly at the tip of the stack.

---

## 🔄 Lifecycle State

**This is Step 7 (final) of the feature lifecycle.**

**Prerequisite check** — Before proceeding, read `_product/current.yml` and verify:
```bash
cat _product/current.yml
```
- The file exists.
- `lifecycle.review-implementation.status` is `done`.
- `lifecycle.qa.status` is `done` or `skipped`.
- `current_step` is `close-feature`.

If the prerequisite is not met, stop and tell the user which step needs to be completed first.

**At the end of this skill**, `_product/current.yml` is deleted — it is the signal that no feature is currently open. The permanent record is in `History.md`.

---

## 🚫 Hard Rules

- **Never skip this step.** If a new feature is requested, you MUST verify that `_product/current.yml` does not exist (or that all steps are `done`) before starting.
- **No bullets in History.md entries.** Dense prose only — 1 to 3 paragraphs per entry.
- **No relative dates.** All dates must be ISO 8601 absolute format: `YYYY-MM-DD`.
- **Real names only.** Use actual class names, table names, file names, and route paths — never vague descriptions.
- **Do not invent.** Write only what was actually implemented and tested.
- **English only.** `History.md`, skills, and agent files must be written in English.

---

## 🔢 ID Convention

Every feature or fix must carry a sequential ID prefix:

- New capabilities → `FEAT-XX` (e.g., `FEAT-01`, `FEAT-02`)
- Bug fixes or patches → `FIX-XX` (e.g., `FIX-01`, `FIX-02`)

Read the feature ID from `_product/current.yml` (`feature.id`).

---

## 🚀 Step-by-Step Closing Workflow

### Step 1: Verify All Tests & CI Checks Pass
Run the full RSpec suite, RuboCop, and Brakeman. Do not close the feature if there are failures, offenses, warnings, or deprecations.
```bash
bundle exec rspec
bin/rubocop
bundle exec brakeman --no-pager --except EOLRails
```

### Step 2: Verify Lifecycle State
Read `_product/current.yml` and confirm `review-implementation` is `done` (see Lifecycle State section above).

### Step 3: Append the History.md Entry
Append a new entry at the **top** of `History.md` (newest-first) using this exact structure:

```markdown
---

## [FEAT-XX | FIX-XX] Short Title — YYYY-MM-DD

Paragraph 1: What problem was solved or what capability was added. Mention the domain, the business need, and the user-facing outcome.

Paragraph 2: Which classes, tables, controllers, routes, or services were created or modified. Be specific — use real names like `ApiKey`, `api_keys`, `Api::V1::BaseController`, `/api/v1/dishes`.

Paragraph 3 (optional): Notable design decisions, constraints, or deviations from the original spec. Include test coverage summary (number of examples, 0 failures).
```

### Step 4: Delete Implementation Artifacts
Once the code exists, `implementation.md` (the "how" scaffold) and `mockups/` (the visual proposals) are redundant — the design intent now lives in the code:
```bash
rm _product/<domain>/implementation.md
rm -rf _product/<domain>/mockups/
```
> **Keep**: `overview.md` (business context, permanent).

### Step 5: Commit, Open Pull Request, Verify CI, and Wait for User PR Review
```bash
# Delete the state file from disk (gitignored, never tracked)
rm _product/current.yml

# Commit History.md update and artifact deletions
git add History.md _product/<domain>/
git commit -m "chore: close FEAT-XX — History.md entry and spec artifacts removed"

# Push the feature branch and open a Pull Request against protected main (or <parent-branch> in stacked PR mode)
git push -u origin feat/<FEAT-XX>-<slug>
gh pr create --base main --title "feat: FEAT-XX <short title>" --fill
# Stacked PR mode:
# gh pr create --base <parent-feat-branch> --title "feat: FEAT-XX <short title>" --fill

# Wait for required GitHub Actions status checks (scan_ruby, lint, test) to pass
gh pr checks --watch --fail-fast
```
> **Mandatory pause & server boundary**: Present the Pull Request link to the user and **wait for explicit user review/approval** before merging (merging into `main` triggers GitHub Actions to deploy automatically). The AI agent must **never** SSH into or interact directly with the remote VPS server unless explicitly requested by the user.

> **Merging Stacked PRs (after explicit user approval)**: GitHub rejects standard `gh pr merge` / synchronous `PUT /pulls/{n}/merge` calls on stacked PRs. Merge sequentially from bottom to top using the asynchronous REST endpoint:
> ```bash
> gh api -X PUT repos/<owner>/<repo>/pulls/<PR_NUMBER>/merge-async -f merge_method=merge
> ```
> Poll `GET /repos/<owner>/<repo>/pulls/<PR_NUMBER>/merge-async/<uuid>` until `status == "merged"`. Wait for GitHub to auto-retarget the next PR to `main` and finish its CI run (`mergeStateStatus == "CLEAN"`) before merging the next PR. If the top PR becomes `DIRTY` due to GitHub auto-rebasing intermediate branches, rebase only its own commits onto `origin/main` (`git rebase --onto origin/main <old-parent-sha>`), push with `--force-with-lease`, wait for green CI, and merge.

### Step 6: Confirm Closure & PR Status
Reply to the user confirming:
1. The `History.md` entry was written (include the ID and title).
2. `implementation.md` and `mockups/` were deleted from `_product/<domain>/`.
3. `_product/current.yml` was removed — no feature is currently open.
4. Branch `feat/<FEAT-XX>-<slug>` (or `fix/<FIX-XX>-<slug>`) was pushed, the Pull Request against `main` was opened with link provided, CI checks (`scan_ruby`, `lint`, `test`) passed, and the PR is awaiting explicit user approval before merging.
5. The next available feature ID (e.g., "Next: FEAT-11").

---

## 📄 History.md Format Reference

```markdown
# History

Development log for DailyMeals. Entries are newest-first. Each entry covers one logical feature or fix cycle.

---

## [FEAT-01] Short Title — YYYY-MM-DD

Prose paragraph...

---

## [FEAT-02] Another Title — YYYY-MM-DD

Prose paragraph...
```

---

## ⚠️ Pre-Feature Checklist (enforced before `build-spec`)

Before starting any `build-spec`, the agent must:
1. Confirm `_product/current.yml` does **not** exist (no open feature).
2. Read `History.md` to find the next sequential ID.
3. If `current.yml` exists → read it, identify the blocked step, and resolve it before proceeding.
