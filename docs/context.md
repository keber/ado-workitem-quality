# Project context: ADO work item quality reviewer

This document is the project memory: why it exists, what was decided, and what was learned
building the first version. Read it before changing the pipeline, the agents or the scripts.

## Goal

When a User Story or Task is created (or materially changed) in Azure DevOps, the system:

1. Detects it.
2. Reads it completely (description, acceptance criteria, attachments, revisions, comments,
   parent/child hierarchy).
3. Evaluates it against an explicit rubric: vagueness, ambiguity, missing or unverifiable
   acceptance criteria, scope problems, size problems.
4. Writes a justified rewrite proposal that addresses every objection.
5. Validates the proposal with an independent judge.
6. Delivers it: today to a QA approver; later, after QA approval, by email to the work item
   creator plus a Teams notification.

The purpose is to reduce the cognitive load of whoever writes the work item, to reduce defects
caused by ambiguity for developers, and to give technical and functional QA clear acceptance
criteria to test against.

Owner: Keber Flores. The first target was one product of a single ADO organization; the design
must stay generalizable to other ADO projects/areas (one config per project under `projects/`;
real instances are gitignored, `projects/example/` is the public template).

## Decisions (and why)

| Decision | Rationale |
|---|---|
| Polling with WIQL, not ADO Service Hooks | No public endpoint/infrastructure needed for the prototype. Webhooks are a future option. |
| Runs locally (Windows Scheduled Task) for now | Prototype stage. Moving to a service (ADO pipeline or Azure Function) is required before emailing third parties on behalf of the team. |
| Family review through Claude Code headless (`claude -p`) | Reuses the user's existing Claude Code auth; allows real judgment, not only regex. The monitor runs the whole family review procedure of `CLAUDE.md` headless from the repo root (so the `wi-*` subagents load), with a tool allowlist; see "Monitor (v1)". |
| Rubric lives in a plain text file (`rubric/rubric.md`) | QA can audit and edit criteria without touching code. |
| Rubric applied by detected content, not by declared work item type | In this team Tasks are often used as features (they carry "Como/Quiero/Para" and full scope). A Task that is really a feature gets a separate note, it does not block the evaluation. |
| QA approves every proposal before it reaches the creator | Protects credibility (generated proposals can contain errors), softens the human impact of automated criticism, and turns QA corrections into rubric tuning signal. Transitional: removing the approval step is a later decision. |
| Severity = cost of a wrong inference, not amount of missing text | The evaluator detects like a strict auditor (what is not stated does not exist), but rates each finding by inferibility (I1 source resolves it / I2 conventional default / I3 needs a decision) times the cost of a wrong guess (C1 presentation / C2 local rules / C3 destructive, money, external communication, documents, security, data used elsewhere). Hygiene findings (template text in a readiness field, root area) have fixed non-high severity. Rationale: developers fill gaps silently; the system exists to surface the risky silent decisions, not to punish brevity. |
| Evaluate by family (User Story + its Tasks), not item by item | The real context is spread across siblings and parents (designs attached to a sibling, revision history of another). Item-by-item evaluation produced contradictory proposals. |
| Proposals are written in neutral professional Spanish | Target context (ADO items, readers) is Spanish. Code, comments and agent prompts are English. |
| ADO PowerShell library vendored in `src/lib/ado-powershell` | The project must not depend on any particular QA repository to be generalizable. |
| Secrets only in `config.ps1` (gitignored) as environment variables | Org policy: never hardcode credentials. `config.example.ps1` documents the variables. |
| Project context through a manifest owned by the project repo | The context travels with the project and is maintained by the people who know it; the tool stays free of project-specific knowledge; the same tool can review one module today, the whole product tomorrow, or an unrelated product, by pointing at a different manifest. Contract: [context-manifest.md](context-manifest.md). |

## Pipeline

Project knowledge (specifications, business rules, glossary) enters only through the context
port defined in [context-manifest.md](context-manifest.md): the reader extracts excerpts into the
dossier and every dossier and evaluation declares its context state.

| Stage | Responsibility | Lesson behind it |
|---|---|---|
| 1. Detect | New OR modified items in scope | See "Detection gaps" below |
| 2. Read | Full content per the full-read protocol | A proposal written from description/AC/hierarchy alone can contradict the real sources (attachments, comments, revisions) |
| 3. Evaluate | Deterministic checks first (template placeholder, empty AC, size), then rubric judgment | "Task with 12 acceptance criteria" is detectable by counting, no LLM needed |
| 4. Propose | Justified rewrite, per family, consistent across items | Separately written proposals referenced each other with stale numbers |
| 5. Validate | Independent judge: consistency, invented rules, references, clean AC | Without it, errors reach the approver unchecked |
| 6. Deliver | QA approval, then email to creator + Teams | The QA approver gets one Teams card per reviewed family (v1); delivery to the creator is still pending |

## Detection gaps found in the legacy monitor (fixed by the v1 monitor)

Observed with a bulk-loaded sprint. Gaps 1-3 are fixed by the v1 monitor (see "Monitor (v1)");
the text below keeps the original diagnosis.

1. **Exact AreaPath match.** The legacy WIQL uses `[System.AreaPath] = '<area>'`. Items created
   at the project root area (`contoso-platform`) with root iteration were silently excluded. Use `UNDER` and decide explicitly how to treat items sitting at the
   project root (likely misclassified, probably in scope).
2. **Cursor by CreatedDate.** Items moved INTO the area after creation are never seen (their
   CreatedDate is already behind the cursor). Content edits are never seen either: a Task
   whose description is cut drastically in a later revision is evaluated only in its degraded
   form. Trigger on `System.ChangedDate` and keep, per
   work item, the last evaluated revision or a content hash; re-evaluate only when the evaluated
   content (title, description, acceptance criteria) changed.
3. **Bulk loads.** Bulk-loaded items share the same CreatedDate to the millisecond (bulk
   import). One card per item would flood the channel; group by parent User Story.

## Monitor (v1)

Entry point `src/monitor/poll-and-evaluate.ps1 -Project <name>` (Scheduled Task
`ADO-Quality-<name>`); logic in `src/monitor/lib/` (`detection.ps1`, `monitor-cycle.ps1`,
`family-review.ps1`, `family-card.ps1`, `po-questions.ps1`, `teams-webhook.ps1`,
`access-alert.ps1`); tests in `tests/monitor/`.

- **Scope.** `projects/<name>/config.json` may set `adoProject` (and `adoOrg`, only together with
  it); they win over `config.ps1` for the poller and for `wi-reader`. An `areaPath` outside that
  project aborts the cycle: the query would return nothing without any error. All projects share the
  credentials of `config.ps1`.
- **Detection.** WIQL `[System.AreaPath] UNDER '<area>'` on `System.ChangedDate` (day literal one
  day wider than the cursor, exact cut in .NET with a 10-minute overlap). An item counts as
  changed only when the SHA-256 of its normalized title + description + acceptance criteria
  changes; acceptance criteria equal to the field's process default count as empty. Changed items
  are grouped by family (parent User Story, type verified; else the item itself). Config
  `includeProjectRootArea` (default false) also queries items sitting exactly at the project root
  area: in the reference project most items of one sprint sat there.
- **Scope by root work items.** Optional config `rootWorkItemIds` (for example `[1001]`): only
  descendants of those items, at any depth, are detected (the roots too, if their type is watched).
  Every cycle checks that each root exists and fetches the descendants with a recursive
  `WorkItemLinks` WIQL; a missing root aborts the cycle, a root without descendants logs a warning.
  Changed IDs outside the set are dropped before their content is fetched. `-WorkItemId` ignores
  the filter, and a family already queued when the key is added is still reviewed.
- **Quiet period.** A family is due when none of its items changed for `quietPeriodMinutes`
  (default 30); a new content change restarts the wait.
- **Closed families.** Before the per-cycle cap, a due family whose root is in a Completed or
  Removed state category (from the type definition, so any process works) or no longer exists in
  ADO leaves the queue without a review or a card; the cycle log says why. Reopening it queues it
  again only when its content changes. `-WorkItemId` reviews it anyway.
- **Run guards.** Lock `state/<name>/monitor.lock` (a live owner, checked by PID and start time,
  makes the cycle exit); cap `maxFamiliesPerCycle` (default 3, oldest due first); a failed review
  is recorded, carded once and leaves the queue until the family changes again. Before each
  review an in-progress marker is saved; a cycle killed mid-review (Scheduled Task time limit) is
  recovered by the next cycle as a failure ("interrupted"), the orphan `claude` tree is killed and
  no re-review runs. The Scheduled Task time limit is `-ExecutionTimeLimitHours` (default 8) of
  `register-scheduled-task.ps1`; it must cover `maxFamiliesPerCycle` x review timeout
  (`reviewTimeoutMinutes`, default 120).
- **Monthly budget.** Optional config `monthlyBudgetUsd`. The state accumulates the cost of every
  launched review per UTC month (month of the cycle start), with or without a budget:
  `total_cost_usd` of the CLI output, or 15 USD when it is unknown (timeout, killed cycle,
  unreadable output; the most expensive review observed cost about 14). Before each review, spent
  >= budget starts no more; the due families stay queued until the month changes or the limit is
  raised. One Teams notice per month and limit, retried each blocked cycle until delivered.
  `-WorkItemId` is never blocked: it warns, and its cost counts when the state file exists.
- **Strict limits.** `rootWorkItemIds` or `monthlyBudgetUsd` present but malformed aborts the cycle:
  a typo must never mean "whole area" or "unlimited".
- **Headless review.** `claude -p --output-format json --permission-mode dontAsk
  --setting-sources project --strict-mcp-config` with an allowlist (subagents, read tools,
  writes under `reviews/**`, the shell) and denials (web tools). On Windows the headless CLI
  exposes the shell as the `PowerShell` tool, not `Bash`, and pattern rules on it
  (`PowerShell(powershell *)` and similar) are not honored in `dontAsk` mode: only the bare
  `PowerShell` rule works, so the shell is not narrowed. `wi-reader` and `wi-evaluator` declare
  both `Bash` and `PowerShell` for that reason. The child process does not inherit the PAT or the
  webhook variables. Previous family files are archived to `_archive/<id>/run-<n>/` first. Log per run in
  `state/<name>/logs/family-<id>-<UTC>.log`.
- **Cards.** One card per reviewed family (verdict, open questions per item, local folder path)
  or one failure card. A card whose POST fails is resent by later cycles (delivery only, never
  the review), at most 3 attempts in total; then it stays flagged `cardError` in the state.
- **Product owner questions.** After a finished review (approved or rejected) the monitor writes
  `po-questions.md` in the family folder: the questions of every proposal grouped by item, with
  their original numbers and without source tags, finding IDs or verdicts. No model runs. The card
  shows the same text in a panel opened with a button. Teams rejects messages over about 28 KB, so
  the card is limited to 24 KB: whole questions are included in order while they fit, and the card
  says how many are missing. A write error is only a warning. The text is a draft: QA filters it
  before forwarding it. By hand: `src/review/write-po-questions.ps1 -Folder <family folder>`.
- **Teams channel per project.** Optional config `teamsWebhookEnvVar`: the name of the
  `config.ps1` variable with the webhook of the project (`TEAMS_WEBHOOK_URL` or
  `TEAMS_WEBHOOK_URL_<SUFFIX>`, uppercase). Without it, `TEAMS_WEBHOOK_URL`. A malformed name (never
  echoed: it may be a pasted URL) or an unset variable aborts the cycle before any ADO query or
  card, with no fallback to the shared channel. The prefix is mandatory so that no other secret can
  be named and all webhook variables can be stripped from dry runs and from the headless review.
  Every card uses the webhook in force when it is sent: a pending card retried after the key
  changed goes to the new channel.
- **Access alert.** A regular cycle that aborts because ADO rejects the access (401, 403, the
  sign-in page instead of JSON, or no usable credential) is counted in
  `state/<name>/access-alert.json`. From the second consecutive one a Teams alert is posted, repeated
  every 24 h while it lasts; a failed post is retried by the next failing cycle. The first cycle that
  completes its ADO reads deletes the file, before any review starts. Network and other errors neither count nor clear, and neither do
  `-WorkItemId` runs or cycles skipped by the lock. The file is separate from the monitor state
  because a failing cycle may not hold the lock.
- **State.** `state/<name>/monitor-state.json` (schema 1, written through a temp file): cursor,
  per item hash, pending families, last run per family, pending cards, in-progress marker,
  `spend` per month, delivered budget notices, `baselineAt`. First run with only a legacy `cursor.json`: records baseline hashes, queues
  nothing. An item unknown to the state and created before `baselineAt` is compared with its
  content as of `baselineAt` (ADO `asOf`), so a non-content edit to an old item does not trigger
  a review. Cycle log: `state/<name>/logs/cycle-<date>.log`.
- **Dry run.** `-DryRun -StateDir <folder>` posts nothing (cards written to
  `<StateDir>/dry-run-cards/`) and runs no review unless `-DryRunReview`; it refuses the live
  state folder. `-ConfigRoot` reads `config.ps1` and `projects/<name>/config.json` from another
  checkout without copying them. `-Now`, `-QuietPeriodMinutes`, `-MaxFamiliesPerCycle` and
  `-IncludeProjectRootArea` override config. `-WorkItemId` reviews the given families now and
  records only the outcome.

## Technical gotchas (all confirmed with evidence; do not reintroduce)

Environment: Windows, Windows PowerShell 5.1 only (no `pwsh`), console codepage CP850.

1. `config.ps1`, the ADO library loader and the ADO queries must run in the SAME PowerShell
   invocation (`powershell -NoProfile -ExecutionPolicy Bypass -File <script>`). Calling a library
   function from a separate child script breaks `$script:AdoSession` in its default parameter
   values. Always pass `-Org/-Project/-ApiV/-Headers` explicitly.
2. WIQL date literals only accept day granularity. A literal with a non-midnight time
   (`'2025-01-24T13:04:31Z'`) returns 400 Bad Request. Filter by date in WIQL and apply the exact
   cutoff in PowerShell.
3. ADO omits unset fields from the payload. Under `Set-StrictMode`, read optional fields through
   `$fields.PSObject.Properties['Name']`.
4. A function returning `@()` yields `$null` to a caller that assigns it to a variable. Wrap
   calls in `@(...)` before reading `.Count`.
5. `Microsoft.VSTS.Common.AcceptanceCriteria` exists only on User Story in this process, not on
   Task. Its process `defaultValue` is the template example text; the ADO web UI renders that
   default when the field is empty, but the API omits the field. Compare against the default
   fetched dynamically from `_apis/wit/workitemtypes/{type}/fields`, never hardcoded. Note that
   some items have the template text actually SAVED in Description/AC (e.g. User Story 1001).
6. Encoding with native executables (`claude`) under PS 5.1: stdout is decoded with
   `[Console]::OutputEncoding` (CP850 by default) and piped input is encoded with
   `$OutputEncoding` (ASCII by default). Set both to UTF-8 without BOM at the top of any script
   that calls `claude`. Symptoms if missing: "est├í" in output, "env?o" in the prompt.
7. HTTP bodies: `Invoke-RestMethod` with a `[string]` body uses the system codepage. Send
   `[System.Text.Encoding]::UTF8.GetBytes($json)` with `application/json; charset=utf-8`.
8. `Get-Content` without `-Encoding UTF8` reads BOM-less files as Windows-1252. Keep `.ps1` files
   pure ASCII (PS 5.1 parses BOM-less scripts as Windows-1252).
9. `powershell -File script.ps1 -Param 1,2,3` passes "1,2,3" as ONE string. Declare list
   parameters as `[string[]]`, split on commas, validate, convert into a separate typed variable.
10. Task Scheduler `-RepetitionDuration ([TimeSpan]::MaxValue)` produces invalid task XML. Use a
    long finite duration (10 years).
11. To reproduce Scheduled Task conditions from a UTF-8 terminal:
    `cmd //c "chcp 850 >nul && powershell -NoProfile -ExecutionPolicy Bypass -File <absolute path>"`.
12. Rubric wording matters: a rule saying "use only ASCII" (meant for dashes/quotes) made the model
    drop every Spanish accent. Restrictions copied from a convention must carry their exceptions.
13. A 403 from ADO is not necessarily the PAT. An organization conditional-access policy
    (device, network or sign-in session) can reject a valid PAT: the error carries a service
    error code in the `X-TFS-ServiceError` response header, and renewing the PAT does not help.
    `ado-base.ps1` surfaces that header with a hint; always read it before concluding anything
    about credentials. A PAT bound to such a policy makes unattended monitoring fragile (see
    roadmap, "After v1").
    Mitigation: `New-AdoHeaders` asks Git Credential Manager first
    (`credential.azreposCredentialType=oauth` gives an Entra ID token from the user's sign-in,
    sent as Bearer) and falls back to the PAT. GCM runs with `GCM_INTERACTIVE=never` and a
    timeout unless `-AllowInteractive`, so unattended runs never hang on a sign-in window. Such
    tokens expire in about an hour: rebuild the session if a 401 appears in a long run.
    `$AdoSession.AuthSource` says which source was used.

## Content rules for generated artifacts

- Never invent business rules. Every concrete rule must trace to a source (work item text,
  attachment, revision, comment, sibling/parent). Undefined points become `[POR CONFIRMAR: ...]`
  plus an open question for the product owner.
- Rules found only in a prototype or design attachment are cited and still marked
  `[POR CONFIRMAR]` (prototypes declare their own assumptions).
- Proposed defaults: when the evaluator classified a gap as I2 (a named conventional default)
  with cost C1 or C2, the proposer writes the default in the criterion as
  `[PROPUESTO: ver supuesto N]` and lists it in "Supuestos propuestos" instead of asking. Never
  for I3 or C3, never by reclassifying the finding. QA accepts or replaces each supuesto when
  approving. Decided after an early review produced 13 questions for one User Story,
  many of them with an obvious answer: questions are reserved for real decisions, to keep the
  creator's cognitive load low.
- Acceptance criteria text must be clean enough to paste into ADO: keep justification out of the
  criterion, reference the open question instead (lesson from the first family review).
- Character rule: no em-dash, en-dash, single-character ellipsis, curly quotes or arrow
  characters (U+2013, U+2014, U+2026, U+2018, U+2019, U+201C, U+201D, U+2190-U+21FF). Use ASCII
  equivalents. Spanish accented letters and enie are allowed and expected. UTF-8 without BOM.

## Feature-level candidate clusters (step 1 of the feature-level check)

The family review cannot see what spans families (the same product-owner question asked in
several families, terms used with no definition). `src/review/cluster-feature.ps1` is the
deterministic first step: it groups open questions, supuestos and quoted terms of all families of
one Feature into candidate clusters, so the later analysis starts from candidates instead of
reading every family.

```
powershell -NoProfile -ExecutionPolicy Bypass -File <repo>\src\review\cluster-feature.ps1 -ReviewsRoot reviews/<project> -FeatureId <id> [-Families 1,2,3] [-OutDir <dir>] [-Threshold 0.15] [-MaxTermWords 4]
```

- Input: `reviews/<project>/<usId>/proposal-WI-*.md`. Without `-Families`, a family is included
  when the "Padre" row of its User Story proposal names `Feature #<id>`; with `-Families` the list
  is used as given and a foreign parent is a warning. `_archive/`, `_feature-*` and `cache/` are
  never read.
- Extracted: numbered items under "Preguntas abiertas" (wrapped lines joined), rows of "Supuestos
  propuestos" (column "Comportamiento propuesto"), and double-quoted terms of up to
  `-MaxTermWords` words inside them (quotes inside `[...]` markers ignored).
- Similarity: lowercase, accents, punctuation, `[...]` markers and `#ids` removed, Spanish and
  pipeline stopwords dropped, light stem (final "s", then final a/e/o). Questions are compared by
  their question segments only. IDF-weighted Jaccard (generic words such as filtro or grilla weigh
  little), agglomerative average linkage, merge while the average pairwise similarity is
  >= `-Threshold`. No randomness: two runs on the same input give byte-identical files.
- Threshold 0.15 (default), tuned on the first real feature (7 families, 194 entries): plain Jaccard and
  single linkage either missed paraphrased questions or chained unrelated ones; average linkage at
  0.20 lost real candidates. It is a candidate generator: recall over precision, the analyst
  discards. Weights depend on the corpus, so adding families changes the scores.
- Output: `reviews/<project>/_feature-<id>/candidates.md` and `candidates.json` (sidecar for the
  next stage). Every entry lands in exactly one cluster (cross-family, intra-family or single)
  with all its sources (family, item, kind, number, original text); a US repeating its Tasks'
  questions gives an intra-family group, never a lost source. "Shared terms" lists quoted terms
  whose wording appears in the questions or supuestos of 2+ families.
- Never writes family files; an `-OutDir` inside a family folder is refused. Exit 0 ok, 1 coverage
  invariant broken, 2 usage error.
- Limits: wording similarity, not meaning; one topic can still split into two clusters and a
  cluster can hold a weak member (the report shows min/avg/max pair similarity). Terms come only
  from quotes in questions and supuestos, not from criteria or scope text.
- Tests: `tests/review/cluster-feature.Tests.ps1` (Pester 5) on the synthetic fixture
  `tests/fixtures/feature-1000/`:
  `powershell -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -MinimumVersion 5.0; Invoke-Pester -Path tests/review"`.

## Feature analyst and analysis check (steps 2 and 3 of the feature-level check)

Decision (2026-11-25): feature-level findings go to a separate report in
`reviews/<project>/_feature-<id>/`; the validated family proposals are never modified (reopening
them would restart the family consistency loops). QA decides what goes back to a family.

| Step | Who | Input | Output |
|---|---|---|---|
| 1. Candidates | `src/review/cluster-feature.ps1` | family proposals | `candidates.md`, `candidates.json` |
| 2. Analysis | `wi-feature-analyst` (`.claude/agents/`) | candidates + family proposals and `dossier.md` (`evaluation.md` optional; never `validation.md` or `xref-report.md`) | `analysis.json`, `feature-report.md` |
| 3. Check | `src/review/check-feature-analysis.ps1` | `analysis.json` + `candidates.json` + family proposals | `analysis-check.md` |

The analyst confirms or discards every cross-family cluster with a reason, merges a topic split
across clusters into one consolidated question, looks for cross-family dependencies that wording
cannot show (a criterion of one family needs data that a Task of another family creates: it reads
criteria and scope, not only questions), and classifies findings as `dependency | overlap |
contradiction | repeated-question`, citing evidence from every family involved. Rules added on
2026-11-27 (schema version 2):
- Inputs: proposals and `dossier.md` are mandatory; `evaluation.md` is optional, only to
  understand a finding; `validation.md` and `xref-report.md` are never read (they judge the
  wording, not the product).
- A confirmed cross-family cluster whose remaining entries (after moving weak members out) come
  from one family only must be `discarded` with that reason.
- `clusters` in consolidated questions and findings may cite intra-family groups.
- Compound questions: an entry id is never split; the entry goes into the consolidated question
  and `partialEntries` describes the part that stays family-level ("Parte local pendiente" in
  the report).
- A `dependency` cites at least one `consumer` and one `producer` evidence row from different
  families. A `repeated-question` finding is not required per consolidated question; use it only
  when the repetition itself reveals something.
- An entry is `discarded` only when another family explicitly answers it (`answeredBy`); a
  probable answer becomes a consolidated question phrased as a confirmation.
`feature-report.md` is neutral professional Spanish for the QA approver: consolidated
product-owner questions (each once, with all affected items and the questions it replaces),
dependencies, overlaps, term contradictions, discarded clusters, questions kept in their family.

**`analysis.json` schema (version 2).** Full field rules in `.claude/agents/wi-feature-analyst.md`.
Example with synthetic data (equipment-maintenance domain, fixture Feature 1000):

```json
{
  "schemaVersion": 2,
  "featureId": "1000",
  "clusterReviews": [ { "cluster": "C003", "decision": "discarded", "reason": "Cada ítem tiene su propio validador." } ],
  "consolidatedQuestions": [
    { "id": "CQ-02", "question": "¿Qué roles pueden asignar solicitudes y cuáles solo consultar?",
      "clusters": ["C002"], "entries": ["F1001-WI1001-P3", "F1001-WI1002-P1", "F2001-WI2001-P1"],
      "affectedItems": ["1001", "1002", "2001"],
      "partialEntries": [ { "entry": "F2001-WI2001-P1", "localRemainder": "Quién consulta la cola en 2001." } ] }
  ],
  "notConsolidated": [ { "entry": "F3001-WI3001-P1", "status": "family-local", "reason": "Solo afecta a 3001." },
                       { "entry": "F3001-WI3002-P1", "status": "discarded", "reason": "Lo responde 1001.",
                         "answeredBy": { "family": "1001", "item": "1001", "section": "criterion", "number": 1 } } ],
  "findings": [
    { "id": "FF-04", "kind": "dependency", "title": "...", "description": "...", "clusters": [], "consolidatedQuestions": [],
      "evidence": [ { "family": "2001", "item": "2001", "section": "criterion", "number": 1, "role": "consumer" },
                    { "family": "1001", "item": "1001", "section": "criterion", "number": 1, "role": "producer" } ] }
  ]
}
```

- `clusterReviews[]`: `cluster`, `decision` (`confirmed | discarded`), `reason`.
- `schemaVersion`: `2` (the only accepted value).
- `consolidatedQuestions[]`: `id` (`CQ-NN`), `question`, `entries` (candidate entry ids, non-empty),
  `affectedItems`, optional `clusters` (cross-family or intra-family), optional `partialEntries[]`
  (`entry` in this question's `entries`, non-empty `localRemainder`).
- `notConsolidated[]`: `entry`, `status` (`family-local | discarded`), `reason`; `discarded`
  requires `answeredBy`: one evidence row (object, no `role`) from another family.
- `findings[]`: `id` (`FF-NN`), `kind`, `title`, `description`, `evidence[]`, optional `term`,
  `clusters`, `consolidatedQuestions`. Evidence row: `family`, `item`, `section`
  (`criterion | question | supuesto | story | objective | scope | dossier | evaluation | other`),
  `number` for criterion/question/supuesto, `detail` for the others, optional `quote`; optional
  `role` (`consumer | producer`), allowed only on `dependency` evidence.

**Validator.**

```
powershell -NoProfile -ExecutionPolicy Bypass -File <repo>\src\review\check-feature-analysis.ps1 -AnalysisDir reviews/<project>/_feature-<id> -ReviewsRoot reviews/<project> [-Out <report>]
```

Writes `analysis-check.md` (default in `-AnalysisDir`; a path inside a family folder is refused).
Exit 0 ok, 1 violations (an unparseable `analysis.json` is a violation, with a report), 2 usage
error (folder, `analysis.json` or `candidates.json` missing). `-ReviewsRoot` defaults to the parent
of `-AnalysisDir`. Checks:
- A1 schema: sections and types, unique well-formed ids, enums, non-empty texts, `featureId`
  equal to `candidates.json`, `schemaVersion` 2, `partialEntries` rows well-formed.
- A2 references: every family, item (in that family), entry, cluster and `CQ-` id exists; a
  question/supuesto number must be an entry of that item; a criterion number must exist in the
  item's proposal (family folder missing: warning, not verifiable).
- A3 cluster reviews: every cross-family cluster reviewed exactly once with a reason; a confirmed
  cluster is cited by a finding or consolidated question, a discarded one by none.
- A4 evidence: dependency, overlap and contradiction cite 2 or more families; a dependency has a
  `consumer` and a `producer` row from different families; `role` only on dependency evidence;
  repeated-question has 2 or more evidence rows and links a consolidated question; a `discarded`
  entry has a valid `answeredBy` row from a family other than the entry's.
- A5 affected items: a consolidated question lists every item that produced any entry it covers.
- A6 coverage: every question entry of `candidates.json` is accounted for exactly once (covered or
  `notConsolidated`); supuestos may be covered at most once but are not required (a supuesto is a
  decision already proposed, not a pending question).
- A7 character rule on `analysis.json` and `feature-report.md` (missing report: warning).
- Warning (not a violation): a `confirmed` cross-family cluster whose remaining entries span fewer
  than 2 families. Remaining entries = its member entries listed in a consolidated question that
  cites the cluster, or named by a question/supuesto evidence row of a finding that cites it.

It checks the contract, not the judgment: a wrongly confirmed cluster with well-formed evidence
passes. QA reviews `feature-report.md`.

- Tests: `tests/review/check-feature-analysis.Tests.ps1` (Pester 5). Fixtures:
  `tests/fixtures/feature-1000-analysis/candidates.json` (output of `cluster-feature.ps1` on
  `tests/fixtures/feature-1000`; a drift test regenerates and compares it) and a hand-written
  valid `analysis.json`; every invalid case is a mutation of it built in the test. Same command as
  above (`Invoke-Pester -Path tests/review`).

## Known limitations (v1)

Defects v1 ships with (roadmap step 7). They are not fixed in v1; the fixes, where planned, are in
the roadmap under "After v1". Each entry says what the QA approver checks by hand.

1. **Pending scope does not always reach Task criteria (proposer rule 9).** Rule 9 of
   `wi-proposer` (a scope the User Story leaves open makes every dependent Task criterion pending)
   is not applied reliably. Symptom: a family ends REJECTED in round 2 with a single remaining
   finding, a Task scope line that states as decided something a criterion leaves pending on an
   open question (or the reverse). A regression run and four families of one sprint failed
   with this same one-line pattern.
   Check by hand: for every open question, the scope lines ("Incluye", "Por definir") and the
   acceptance criteria of the User Story and of every Task that depend on it must agree that it
   is pending.
2. **Cross-reference gate blind spots.** `src/review/check-xrefs.ps1` only sees references that
   carry an item ID; a reference such as "en sus criterios 1 y 3" is not checked. Its "same
   subject" warnings are heuristic and can be false positives.
   Check by hand: cross-item references written without an item ID point to the right item and
   criterion. Treat a "same subject" warning as a hint, not a defect.
3. **Evaluator variability at the edges.** Core findings are stable across runs, but one or two
   medium-severity findings appear in one run and not in another.
   Check by hand: the absence of a medium finding is not proof that the issue is absent; read the
   items for the usual medium issues even when `evaluation.md` does not list them.
4. **`check-feature-analysis.ps1` exit code 1 is ambiguous.** A wrong parameter name fails in
   PowerShell parameter binding and exits 1, the same code as "violations" (usage errors detected
   by the script itself exit 2).
   Check by hand: before treating exit 1 as violations, open `analysis-check.md`; if it is missing
   or stale, the call itself was wrong.
5. **The Feature-level check is manual.** The monitor reviews families only; it never runs
   `cluster-feature.ps1`, `wi-feature-analyst` or `check-feature-analysis.ps1`.
   Check by hand: run the Feature-level check yourself once the families of a Feature are reviewed.
6. **Headless run restriction is a guardrail, not a sandbox.** The headless family review runs
   with a Claude Code tool allowlist, but the allowlist does not enforce "ADO read only": on
   Windows the run has an unrestricted PowerShell tool (pattern rules on it are not honored), so
   it can reach the network and load the ADO credentials of `config.ps1` (the reader's own
   scratch scripts work that way).
   "No ADO writes, no Teams, no email" rests on the prompt and the agent instructions. The real
   mitigation (After v1) is a read-only ADO identity for the monitor. The monitor also runs on one machine:
   it reviews nothing while that machine is off or the configured user is not logged in as the
   Scheduled Task requires.
   Check by hand: nothing per review. Know that no card means "not reviewed", not "no changes",
   when the machine was unavailable.
7. **No automatic retry of a failed family run.** A failed run is logged and reported in its card;
   the family runs again only when its content changes again.
   A card that still fails after 3 delivery attempts reaches nobody; it is only flagged
   (`cardError`) in the state file and logged in the cycle log.
   Check by hand: read every failure card and rerun that family by hand if its review is needed;
   after a Teams outage, look for `cardError` in `state/<name>/monitor-state.json`.
8. **The monitor stops when the sign-in expires, and some stops are silent.** It reads ADO with the Entra ID session
   kept by Git Credential Manager. When that session needs an interactive sign-in, the task cannot
   show it, falls back to the PAT, and a conditional access policy may reject the PAT (403,
   `VS403463`). Every cycle then aborts; a Teams alert is posted from the second one in a row (see
   "Access alert" above). No change is lost: the first cycle after signing in resumes from the last
   cursor. Still silent: the machine is off, the task is disabled, the Teams webhook itself fails, or
   the cycles abort for another reason (network, malformed config).
   Check by hand: on an alert, sign in again on the computer it names (command in the README). If no
   card arrives for a day or two, look for `Ciclo abortado` in `state/<name>/logs/cycle-<date>.log`.
9. **The monthly budget is opt-in and can be overshot.** Each full family review costs several US
   dollars and a family edited several times is reviewed several times. Without `monthlyBudgetUsd`
   nothing caps the total. With it, the check runs before each review, so the last one can exceed
   the limit by its full cost; an unknown cost is an estimate (15 USD); and the spend is counted
   from the first cycle that recorded it, per project, not per account.
   Check by hand: before adding a project, count the families that changed in the last 30 days
   with a dry run; compare `spend` in `state/<name>/monitor-state.json` with the real billing.
10. **Moving a branch under a root is not a change.** With `rootWorkItemIds`, moving a Feature under
    the Epic does not change the `ChangedDate` of its children, so they are detected only on their
    next edit. An item that was already in the area at `baselineAt` also needs a content change.
    Check by hand: after moving a branch, review its families with `-WorkItemId`.

## Reference case

`docs/examples/equipment-maintenance-1001/` is a small fictional cycle (US 1001 "Equipment
maintenance requests" and Tasks 1002-1003). The validator's answer key is
`docs/examples/equipment-maintenance-1001/EXPECTED.md`; the validator itself must never read it
(nor this section). Known defects, kept on purpose as a regression reference for the validator:

- Stale cross-reference: Task 1002 cites "criterion 3 of #1001" for empty selection (it is
  criterion 4).
- US 1001 Scope lists "leased and decommissioned equipment" as undefined while its criterion 2
  only covers leased equipment.
- Several criteria embed justification text, which is not paste-ready for ADO.
- Task 1003 has 12 criteria: it is a User Story in practice and should have been flagged by a
  size check.
- The Task 1002 "Nota para la actualizacion en ADO" asks to fill the Acceptance Criteria field,
  but that field does not exist on the Task type in this process (gotcha 5). Impossible
  instruction; the validator must flag type-inapplicable field requests.

## Legacy monitor (if one is running, do not disturb)

This project started as a copy of a single-project monitor that may still run on the same
machine as a Scheduled Task named `ADO-Monitor-<repo>-<area>` (every 30 minutes, posting to a
Teams channel). While such a task is active, do NOT register a second Scheduled Task and do NOT
run this project's monitor in polling mode against the same scope: both would post duplicate
cards. `register-scheduled-task.ps1` refuses to run while an `ADO-Monitor-*` task exists unless
`-AllowAlongsideLegacy` is passed.
