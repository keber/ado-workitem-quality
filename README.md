# ado-workitem-quality

Quality reviewer for Azure DevOps User Stories and Tasks. It reads a work item family (User
Story plus its Tasks) completely, evaluates it against an explicit rubric and deterministic
checks, writes a justified rewrite proposal per item in Spanish, and validates the proposals
with an independent judge. Proposals are drafts for QA approval: nothing is written back to ADO.

Project memory (decisions, gotchas, content rules, reference case): [docs/context.md](docs/context.md).
Long-term plan: [docs/roadmap.md](docs/roadmap.md).
Orchestrator instructions for Claude Code: [CLAUDE.md](CLAUDE.md).

## Status

Version 1 is complete. A family review can be requested by hand in a Claude Code session, or run on
its own: the monitor in `src/monitor/` watches one or more ADO projects from Scheduled Tasks,
reviews each family whose content changed and posts one Teams card per family. Proposals stay on
the local machine as drafts for QA approval; nothing is written to ADO and no email is sent.
Read "Monitor (v1)" and "Known limitations (v1)" in [docs/context.md](docs/context.md) before
running it: every review costs money and the headless run is not sandboxed.

## Layout

| Path | Content |
|---|---|
| `CLAUDE.md` | Orchestrator instructions for Claude Code |
| `.claude/agents/` | Subagents: `wi-reader`, `wi-evaluator`, `wi-proposer`, `wi-validator` |
| `rubric/rubric.md` | Semantic rubric (Spanish, editable by QA) |
| `projects/example/` | Public template of a project instance: `config.json`, `local.example.json` |
| `projects/<name>/` | Your own instances (gitignored, see "Instance configuration") |
| `src/lib/ado-powershell/` | Vendored ADO REST library (PowerShell) |
| `src/monitor/` | Poller, setup, Scheduled Task registration, Teams webhook test |
| `src/review/check-xrefs.ps1` | Deterministic cross-reference gate run after every proposer pass |
| `src/review/write-po-questions.ps1` | Writes the open questions of a reviewed family for the product owner (the monitor does it by itself) |
| `docs/examples/equipment-maintenance-1001/` | Fictional cycle with known defects, used as validator fixture |
| `reviews/<project>/<us-id>/` | Review output (dossier, evaluation, proposals, validation); gitignored |
| `config.example.ps1` | Template for the gitignored `config.ps1` |

## Prerequisites

- Windows with Windows PowerShell 5.1 (`powershell.exe`; `pwsh` is not used).
- Claude Code CLI (`claude`) with an authenticated session.
- ADO access: Git Credential Manager signed in to `dev.azure.com` (preferred: an Entra ID token
  that passes the organization's conditional access policy), and/or a Personal Access Token with
  Work Items (Read) scope as fallback.
- Teams Workflows webhook URL (only for the monitor).

## Instance configuration (gitignored)

Everything that identifies a real organization lives outside version control. The repository
ignores `projects/*` except `projects/example/`, plus `reviews/`, `config.ps1`, `state/`,
`*.local.*` and the session handoff file `AGENT-NEXT-STEPS.md`. To set up your own instance:

1. Copy `config.example.ps1` to `config.ps1` at the repo root and fill in `ADO_ORG`,
   `ADO_PROJECT`, `ADO_PAT` (and `TEAMS_WEBHOOK_URL` for the monitor). Never commit it.
2. Copy the template folder: `projects/example/` to `projects/<name>/` (`<name>`: lowercase
   letters, digits, dashes) and edit `projects/<name>/config.json`:

   ```json
   {
     "areaPath": "<project>\\<area>",
     "workItemTypes": ["User Story", "Task"],
     "initialLookbackDays": 7
   }
   ```

   `src/monitor/setup.ps1 -Project <name>` can write it interactively (it keeps the keys it does
   not ask about), but it also offers to run the poller and register a Scheduled Task: answer "n"
   to both unless you want that.

   Three more keys are optional. A key that is present but malformed aborts the cycle:
   - `"rootWorkItemIds": [1001]`: only descendants, at any depth, of these work items (Epics or
     Features) are detected. For products that share an ADO project and area. Not in the
     template, because every ID must exist in your organization or the cycle aborts.
   - `"monthlyBudgetUsd": 100`: no review starts once the reviews of the UTC month cost this much;
     one Teams notice is posted and the waiting families are reviewed next month or when the
     value is raised. The last review can overshoot it. Without the key there is no limit. The
     template sets it to 100: adjust it to your project.
   - `"teamsWebhookEnvVar": "TEAMS_WEBHOOK_URL_CONTOSO"`: the project posts to its own Teams channel.
     The value is the name of a variable set in `config.ps1`, never the URL; it must be
     `TEAMS_WEBHOOK_URL`, or `TEAMS_WEBHOOK_URL_` followed only by uppercase letters, digits or
     underscores. If that variable is not set the cycle
     aborts; it never falls back to `TEAMS_WEBHOOK_URL`, which is used only without the key. Not in
     the template for the same reason. Check it from the repo root, in one
     PowerShell session (posts a real message): `. ./config.ps1`, then
     `./src/monitor/test-teams-webhook.ps1 -Project <name>`.
3. Optional, project context: copy `projects/<name>/local.example.json` to
   `projects/<name>/local.json` and set `contextManifest` to the absolute path of
   `<project repo>/.ado-quality/context.json`. The manifest format and its safety rules are in
   [docs/context-manifest.md](docs/context-manifest.md). Without it, reviews run and declare
   `Contexto: no provisto`.
4. Optional, private notes for Claude Code: a `CLAUDE.local.md` at the repo root is loaded in
   addition to `CLAUDE.md` and is gitignored.

## Reviewing a family

Open Claude Code at the repo root and ask, for example:

> Review the family of work item 1001 in project demo.

The orchestrator (`CLAUDE.md`) runs reader, evaluator, proposer and validator, with at most one
correction round, and leaves the output in `reviews/demo/<us-id>/`. Passing a Task ID reviews the
whole family of its parent User Story.

## Monitor warning

The monitor scripts post real cards to Teams and register a Scheduled Task. If an older monitor
(`ADO-Monitor-*` Scheduled Task) already covers the same scope, do not run this one against it:
both would post duplicate cards. `register-scheduled-task.ps1` refuses to run while an
`ADO-Monitor-*` task exists unless `-AllowAlongsideLegacy` is passed.

## When the ADO sign-in expires

The monitor cannot show a sign-in window. When ADO rejects its access in two consecutive cycles
it posts a Teams alert that names the computer, and repeats it every 24 hours while the problem
lasts. Network failures do not trigger the alert.
Sign in again on that computer, with the Windows user that runs the monitor, from the repo root:

```powershell
. ./src/lib/ado-powershell/scripts/ado-base.ps1; Get-AdoGcmToken -Org '<org>' -AllowInteractive -TimeoutSec 300 | Out-Null
```

If the monitor uses a PAT, renew `ADO_PAT` in `config.ps1` instead. No change is lost: the next cycle
with access resumes from the last one.

## License

MIT, see [LICENSE](LICENSE).
