# Power Platform Management app (PowerShell + WPF)

A desktop admin tool for Power Platform governance that replaces day-to-day use of the CoE Starter Kit.
Architecture modelled on Micke-K/IntuneManagement (MIT).

## Start
- Double-click **Start-PPManagement.cmd** (or `Start-PPManagement-WithConsole.cmd` to see errors).
- **Sign in** (two prompts: Azure for Resource Graph / Dataverse tokens, then Power Platform admin).
- Pick a **view**, optionally select **environments** (none = all), select **Load view**.
- Silent / scheduled: `Start-PPManagement.ps1 -Silent -UsageCsv a.csv,b.csv` runs `Scripts\Run-PPGovernance.ps1`.

Requirements: Windows PowerShell 5.1, Power Platform Administrator role. Missing modules
(Microsoft.PowerApps.Administration.PowerShell, Az.Accounts, Az.ResourceGraph) are offered for install at sign-in.

## Views and actions
| View | Load | Actions |
|---|---|---|
| Inventory | Apps, flows, agents, Power Pages sites, environments (Resource Graph) | Resolve owners / find orphans · Inactive · Connector usage · Counts |
| Flows and HTTP endpoints | Cloud flows per environment, state, suspension reason, UsesHttp | Scan HTTP endpoints · HTTP hosts + DLP allow-list draft · Export definitions · Turn off selected flows (confirm) |
| Data policies (DLP) | Policies, scope, Business / Non-business / Blocked counts | Impact preview (simulate block) · Environment coverage · Connector classification |

Run **Flows > Scan HTTP endpoints** before **DLP > Impact preview**; the admin center inventory never lists built-in HTTP.

## Sign-in notes
- Browser sign-in is the default and is not blocked by a Conditional Access policy that blocks device code flow.
- Az.Accounts must load before Microsoft.PowerApps.Administration.PowerShell (both ship MSAL). If you see
  "Method not found: ...WithLogging(...)", close the tool and start it again.
- Only "Turn off selected flows" writes; everything else is read-only. Supervise the first run with the WithConsole launcher.
