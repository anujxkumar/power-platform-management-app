# Power Platform Management: a WPF admin tool for governance

> **Use this when:** Power Platform admins want a day-to-day **GUI** for inventory, flows with HTTP calls, and DLP impact, instead of the CoE Starter Kit apps, and want it to run from a workstation with no server components.
> **Platforms:** Windows, Windows PowerShell 5.1 (WPF), Microsoft.PowerApps.Administration.PowerShell, Az.Accounts, Az.ResourceGraph, Microsoft Graph · **Effort:** minutes to start · **Risk:** Low (read-only except one confirmed action)

> [!NOTE]
> **In plain words:** A simple Windows app for the everyday admin questions: who owns this flow, which flows call this web address, what breaks if we block this connector? Click, filter and export to Excel. Nothing to install on a server.
>
> **Who it helps:** Power Platform admins who prefer clicking to scripting.  
> **What you end up with:** Quick answers from your own PC. Almost everything is read-only.  
> **Real-world size:** A few minutes to start.

**At a glance**

```mermaid
flowchart LR
  ADM["Admin"] --> APP["Management app<br/>GUI"]
  APP --> INV["Inventory"]
  APP --> HTTP["Flows with<br/>HTTP calls"]
  APP --> DLP["DLP impact"]
  INV --> DV["Dataverse tables"]
  HTTP --> DV
  DLP --> DV
```

Architecture modelled on [Micke-K/IntuneManagement](https://github.com/Micke-K/IntuneManagement) (MIT): a small core, a XAML window and **extensions** that each register a view.

## Contents
- [Repository files](#repository-files)
- [1. Overview & scope](#1-overview--scope)
- [2. Review / discovery](#2-review--discovery)
- [3. Planning](#3-planning)
- [4. Deployment, step by step](#4-deployment-step-by-step)
- [5. Using the views](#5-using-the-views)
- [6. Silent (scheduled) mode](#6-silent-scheduled-mode)
- [7. Adding your own view](#7-adding-your-own-view)
- [8. Validation & testing](#8-validation--testing)
- [9. Rollback](#9-rollback)
- [10. Findings & exceptions](#10-findings--exceptions)
- [11. Lessons learned](#11-lessons-learned)
- [References](#references)

## Repository files
| Path | What it is | Used in |
|---|---|---|
| [`Start-PPManagement.cmd`](Start-PPManagement.cmd) | Double-click launcher (no console) | [Step 2](#step-2--start-the-tool) |
| [`Start-PPManagement-WithConsole.cmd`](Start-PPManagement-WithConsole.cmd) | Same, with a console window that shows errors; use it for the first run | [Step 2](#step-2--start-the-tool) |
| [`Start-PPManagement.ps1`](Start-PPManagement.ps1) | PowerShell launcher (STA, unblocks files, `-Silent` mode) | [Section 6](#6-silent-scheduled-mode) |
| [`Core.psm1`](Core.psm1) | Window, sign-in, settings, logging, grid/filter/export, results window, view registry | [Section 7](#7-adding-your-own-view) |
| [`Xaml/MainWindow.xaml`](Xaml/MainWindow.xaml) | Window layout | — |
| [`Extensions/10-Inventory.ps1`](Extensions/10-Inventory.ps1) | All apps, flows, agents, Power Pages sites, environments (Resource Graph `PowerPlatformResources`); owners / orphans; inactive; connector usage | [Section 5](#5-using-the-views) |
| [`Extensions/20-FlowsHttp.ps1`](Extensions/20-FlowsHttp.ps1) | Cloud flows with state, suspension reason, **UsesHttp**; HTTP calls + full definition; HTTP hosts and DLP allow-list draft; turn off selected flows | [Section 5](#5-using-the-views) |
| [`Extensions/30-Dlp.ps1`](Extensions/30-Dlp.ps1) | DLP policies with scope and Business / Non-business / Blocked counts; impact preview with simulate-block; environment coverage | [Section 5](#5-using-the-views) |
| [`docs/app-readme-original.md`](docs/app-readme-original.md) | Original build notes (v0.1.x) | — |

Companion repo: [power-platform-governance-toolkit](https://github.com/anujxkumar/power-platform-governance-toolkit) (module-free PowerShell reports and the script pack used by silent mode).

---

## 1. Overview & scope
A desktop tool for the daily questions an admin gets: *who owns this flow, which flows call this URL, what breaks if we block this connector?* It reads from Azure Resource Graph (`PowerPlatformResources`), the Power Platform admin APIs, Dataverse and Microsoft Graph, shows the results in filterable grids, and exports to CSV.

**In scope:** inventory, owners/orphans, inactivity, flows with HTTP calls, DLP impact preview, one write action (turn off selected flows).
**Out of scope:** changing DLP policies, deleting resources, scheduled reporting (use the [governance toolkit](https://github.com/anujxkumar/power-platform-governance-toolkit)).

## 2. Review / discovery
| Check | How | Why it matters |
|---|---|---|
| Admin role | Entra ID → the admin's roles | Needs **Power Platform Administrator** |
| Workstation | `$PSVersionTable.PSVersion` | WPF needs **Windows PowerShell 5.1** (not PowerShell 7) |
| Conditional Access | Sign-in logs for *Microsoft Azure PowerShell* and device code | The tool uses browser sign-in; device code is never used |
| Module install allowed? | `Get-PSRepository` | Modules install to the current user; no admin rights needed |

## 3. Planning
| Decision | Recommendation |
|---|---|
| Where to run | A privileged admin workstation |
| Who may use "Turn off selected flows" | Only admins who own flow remediation; every use is logged |
| Silent mode | Only if you also want the monthly script-pack reports from the same machine |

---

## 4. Deployment, step by step

### Step 1 – Download and unblock
1. Download the repo (Code → Download ZIP) and extract it, for example to `C:\Tools\PPManagement`.
2. Unblock the files:
   ```powershell
   Get-ChildItem C:\Tools\PPManagement -Recurse | Unblock-File
   ```

### Step 2 – Start the tool
1. First run: double-click [`Start-PPManagement-WithConsole.cmd`](Start-PPManagement-WithConsole.cmd) so errors are visible. Afterwards use [`Start-PPManagement.cmd`](Start-PPManagement.cmd).
2. If modules are missing, the tool offers to install them for the current user:
   ```powershell
   Install-Module Az.Accounts, Az.ResourceGraph, Microsoft.PowerApps.Administration.PowerShell -Scope CurrentUser
   ```

### Step 3 – Sign in
Select **Sign in**. You get two browser prompts:
1. **Azure** (Az.Accounts): tokens for Resource Graph and Dataverse.
2. **Power Platform admin** (PowerApps admin module).

The tool loads **Az.Accounts first**, turns off the WAM broker and *LoginExperienceV2* for its own process, and never falls back to device code (see [Findings](#10-findings--exceptions)).

### Step 4 – Load a view
1. Pick a **view** (Inventory, Flows and HTTP endpoints, Data policies).
2. Optionally select environments (none selected = all).
3. Select **Load view**. Click a row for details; type in the filter box to search every column; **Export** writes CSV.

Settings and daily logs are in `%APPDATA%\PPManagement\`.

---

## 5. Using the views
| View | Source file | Actions |
|---|---|---|
| Inventory | [`10-Inventory.ps1`](Extensions/10-Inventory.ps1) | Resolve owners / find orphans · Inactive… · Connector usage summary · Counts by type and environment |
| Flows and HTTP endpoints | [`20-FlowsHttp.ps1`](Extensions/20-FlowsHttp.ps1) | Scan HTTP endpoints · HTTP hosts summary + DLP allow-list draft · Export definitions (JSON) · **Turn off selected flows** (confirm, logged) |
| Data policies (DLP) | [`30-Dlp.ps1`](Extensions/30-Dlp.ps1) | Impact preview… (with simulate-block) · Environment coverage · Connector classification |

**Before a DLP change, do these in order:**
1. **Flows and HTTP endpoints → Scan HTTP endpoints.** The admin center inventory never lists built-in HTTP actions, so without this scan HTTP usage is missing from the preview.
2. **Flows and HTTP endpoints → HTTP hosts summary.** Export the allow-list draft.
3. **Data policies → Impact preview…**, tick *simulate block* for the connectors you plan to block.
4. Export the BLOCKED and MIXED rows and send them to the flow owners before the change.

## 6. Silent (scheduled) mode
`-Silent` skips the window and runs `Scripts\Run-PPGovernance.ps1` from the [governance toolkit script pack](https://github.com/anujxkumar/power-platform-governance-toolkit/tree/main/script-pack). Copy that folder next to the app as `Scripts\` first.
```powershell
.\Start-PPManagement.ps1 -Silent -OutputRoot D:\PPReports -TenantId <tenant-guid> `
    -UsageCsv D:\Exports\Usage_Apps.csv, D:\Exports\Usage_Flows.csv
```

## 7. Adding your own view
Create `Extensions\40-Something.ps1`; the core loads every file in `Extensions` in name order:
```powershell
Register-PPMView @{
    Id = 'Something'; Order = 40; Title = 'My view'
    Load    = { param($envs) foreach ($e in $envs) { [pscustomobject]@{ Environment = $e.DisplayName; __envId = $e.EnvironmentName } } }
    Detail  = { param($row) Format-PPMJson $row }
    Actions = @( @{ Title = 'Do thing'; RequiresSelection = $true; Run = { param($selected, $envs) Show-PPMResults -Rows $selected -Title 'Result' } } )
}
```
Columns starting with `__` are hidden but kept on the row. Define helper functions as `function global:Name`. The helpers (`Register-PPMView`, `Format-PPMJson`, `Show-PPMResults`) are in [`Core.psm1`](Core.psm1).

---

## 8. Validation & testing
| # | Test | Expected |
|---|---|---|
| 1 | Start with the console launcher and sign in | Both prompts complete; no `Method not found` error |
| 2 | Inventory view, all environments | Counts match the admin center inventory |
| 3 | Resolve owners on a known orphaned flow | Flagged as orphaned (owner disabled or deleted) |
| 4 | Scan HTTP endpoints | A known flow with an HTTP action shows `UsesHttp = True` and its host |
| 5 | DLP impact preview with simulate-block `HTTP` | That flow shows as BLOCKED |
| 6 | Turn off one test flow | Confirmation prompt; flow turned off; action written to the log |

## 9. Rollback
The tool changes nothing except flows you turn off. To undo that, turn the flow back on in Power Automate (or the admin center) and check its connections. To remove the tool, delete the folder and `%APPDATA%\PPManagement\`.

## 10. Findings & exceptions
| # | Finding | Handling |
|---|---|---|
| F1 | A Conditional Access policy blocking **device code flow** doesn't block interactive browser sign-in | Browser sign-in is the default |
| F2 | A device-code session is protocol-tracked by Entra ID, so later token refreshes fail where device code is blocked | No automatic fallback to device code |
| F3 | WAM broker fails in elevated/hidden hosts; *LoginExperienceV2* asked "select tenant/subscription" in the hidden console and made sign-in hang | Both turned off for the tool's own process |
| F4 | Az.Accounts and the PowerApps admin module both ship `Microsoft.Identity.Client.dll`; wrong load order gives *"Method not found: …WithLogging(…)"* | Az.Accounts loads first; if you see the error, close the tool and start again |
| F5 | Work runs on the UI thread (v0.1) | Wait cursor during loads; no background runspaces yet |

## 11. Lessons learned
1. A GUI gets used daily; scripts get used monthly. Give admins both on the same data.
2. Make every write action explicit, confirmed and logged.
3. In locked-down tenants, sign-in design is half the work.

---

## Symptoms and error messages this guide helps with

If you searched for one of these, you're in the right place:

- **Admin GUI for Power Platform governance (WPF + PowerShell)**: Read-only inventory app.
- **Preview the impact of a DLP policy change**: DLP impact preview.
- **List flows with HTTP calls and orphaned resources**: Reports.

## References
- [PowerShell support for Power Apps (admin module)](https://learn.microsoft.com/power-platform/admin/powerapps-powershell)
- [Power Platform inventory](https://learn.microsoft.com/power-platform/admin/power-platform-inventory)
- [Azure Resource Graph overview](https://learn.microsoft.com/azure/governance/resource-graph/overview)
- [Data policies (DLP)](https://learn.microsoft.com/power-platform/admin/wp-data-loss-prevention)
- [Connector classification in data policies](https://learn.microsoft.com/power-platform/admin/dlp-connector-classification)
- [Sign in with Azure PowerShell](https://learn.microsoft.com/powershell/azure/authenticate-interactive)
- [Block authentication flows (device code) with Conditional Access](https://learn.microsoft.com/entra/identity/conditional-access/policy-block-authentication-flows)
- [Windows Presentation Foundation overview](https://learn.microsoft.com/dotnet/desktop/wpf/overview/)
- [IntuneManagement (architecture this tool is modelled on)](https://github.com/Micke-K/IntuneManagement)
