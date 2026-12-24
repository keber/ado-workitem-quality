# Roadmap

Derived from [context.md](context.md). Each step lists what it covers and when it is done.

## Scope decision (2026-11-30)

The goal is a tool that works end to end, not a perfect one. **Version 1 is closed**: the seven
steps below are the whole list, and nothing is added to it. Anything new goes to "After v1".
Quality defects found while building v1 are recorded as known limitations, not fixed, unless they
block a v1 "done when".

What v1 means: the monitor detects changes in ADO on its own and runs the full family review for
each changed family; the QA approver (one person, on the machine that runs the monitor) gets one
Teams card per family and reads the review folder locally. A second ADO project runs with config
only.

Already built and kept as it is (no further work in v1): the family review pipeline (reader,
evaluator, proposer, cross-reference gate, validator, one correction round), cost-based severity
with the `C?` security exception, the context port, and the Feature-level check (run by hand, not
triggered by the monitor).

## Version 1

**Status: complete (2026-12-23), tagged `v1`.** Every "done when" below was met in live operation.
Step 6 needed one general change first: the ADO organization and project moved into
`projects/<name>/config.json`, so further projects need configuration only. One addition outside
the list was accepted by the owner: families already closed in ADO are not reviewed.

### 1. Detection by change, grouped by family

- Query `[System.AreaPath] UNDER '<area>'` instead of `=`.
- Trigger on `System.ChangedDate` instead of `System.CreatedDate`. Keep per work item a hash of
  title + description + acceptance criteria and treat the item as changed only when that hash
  changes (edits to other fields do not trigger a review).
- Group changed items by family (parent User Story, or the Task alone when it has no parent).

**Done when:** in a non-posting dry-run mode, a replayed bulk load and a content edit to an
existing item are each detected once, grouped into one entry per family, and an edit to a
non-content field is not detected.

### 2. Quiet period

A family is reviewed only after none of its items changed for a configurable quiet period
(default 30 minutes). People edit in bursts while writing; reviewing a half-written item wastes a
full pipeline run.

**Done when:** a family edited twice within the quiet period is reviewed once, after the last
edit.

### 3. Monitor runs the family review

Replace the single-call `claude -p` rubric evaluation with a headless `claude -p` run of the
family review procedure in `CLAUDE.md`, per due family, writing to `reviews/<project>/<us-id>/`
(previous run archived first). The headless run gets a restricted tool allowlist: ADO read only,
no writes to ADO, no other network.

**Done when:** a detected family produces a complete review folder with a `validation.md` verdict,
started by the Scheduled Task with no interactive session.

### 4. Run guards

- A lock file: a cycle that finds a run in progress exits without starting another.
- A cap of families per cycle (configurable, default 3); the rest stay queued for the next cycle.
- A failed family run is logged and reported in its card; it runs again only when the family
  changes again (no automatic retries).

**Done when:** a cycle started during a running cycle does nothing, five due families are
reviewed over two cycles, and a forced failure produces a failure card and no retry.

### 5. One Teams card per family

The card carries the family ID and title, the verdict, the number of open questions per item,
and the local path of the review folder. It replaces the per-item free-text card.

**Done when:** each reviewed family produces exactly one card with those fields (or a failure
card), and no card is posted for a family that was not reviewed.

### 6. Second ADO project

Onboard a second real ADO project (organization, project and area in its
`projects/<name>/config.json`; its own context manifest or none) following the generalization
checklist in [context-manifest.md](context-manifest.md).

**Done when:** the second project is detected and reviewed by its own Scheduled Task, side by side
with the first, with no change to agents, rubric or code.

### 7. Freeze and document known limitations

List in `docs/context.md` the known defects that v1 ships with (for example: pending scope does
not always propagate to Task criteria; the cross-reference gate misses references without an
item ID; some medium findings vary between evaluator runs).

**Done when:** the list exists, each entry says what the QA approver should check by hand, and
v1 is tagged.

## Built after v1

The first three are optional keys of `projects/<name>/config.json`; see "Monitor (v1)" in
[context.md](context.md).

- `rootWorkItemIds`: limit a monitored project to the descendants of one or more Epics or Features,
  for products that share an ADO project and area.
- `monthlyBudgetUsd`: spending limit per project and month, with a Teams notice when it is reached.
- `teamsWebhookEnvVar`: Teams channel per project, by the name of the variable with its webhook.
- Access alert: Teams notice when ADO rejects the access of the monitor in two consecutive cycles (a
  monitor once failed silently that way for days). Always on, no key.
- Product owner questions: each reviewed family gets `po-questions.md`, and its card shows the same
  questions in a collapsible panel. Always on, no key. QA still filters and forwards them.

## After v1 (not designed, not scheduled)

- Run without depending on one machine: an ADO pipeline, a cron job or a service, with secrets in
  a vault.
- QA approval flow: approval state per proposal, corrections logged for rubric tuning.
- Deliver approved proposals to work item creators (e-mail or chat).
- Monitor triggers the Feature-level check.
- Pipeline quality: proposer self-check for pending scope (rule 9), cross-reference gate coverage
  of references without an item ID, exit code 2 for wrong parameter names in
  `check-feature-analysis.ps1`.
- Per-project rubric overrides, and delivery channels other than Teams.
