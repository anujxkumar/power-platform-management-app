# Power Platform Management: a WPF admin tool for governance

> **Use this when:** Power Platform admins want a day-to-day **GUI** for inventory, flows with HTTP calls, and DLP impact, instead of the CoE Starter Kit apps, and want it to run from a workstation with no server components.
> **Platforms:** Windows, Windows PowerShell 5.1 (WPF), Microsoft.PowerApps.Administration.PowerShell, Az.Accounts, Az.ResourceGraph, Microsoft Graph · **Effort:** minutes to start · **Risk:** Low (read-only except one confirmed action)

Architecture modelled on [Micke-K/IntuneManagement](https://github.com/Micke-K/IntuneManagement) (MIT): a small core, XAML window and **extensions** that each register a view.

## Repository contents
| Path | What it is |
|---|---|
| [`Start-PPManagement.ps1`](Start-PPManagement.ps1) / `.cmd` | Launcher (STA, unblocks files, `-Silent` mode). `Start-PPManagement-WithConsole.cmd` shows errors |
| [`Core.psm1`](Core.psm1) | Window, sign-in, settings, logging, grid/filter/export, results window, view registry |
| [`Xaml/MainWindow.xaml`](Xaml/MainWindow.xaml) | Layout |
| [`Extensions/10-Inventory.ps1`](Extensions/10-Inventory.ps1) | All apps, flows, agents, Power Pages sites, environments (Resource Graph `PowerPlatformResources`); resolve owners / orphans; inactive; connector usage |
| [`Extensions/20-FlowsHttp.ps1`](Extensions/20-FlowsHttp.ps1) | Cloud flows with state, suspension reason, **UsesHttp**; HTTP calls + full definition; HTTP hosts and DLP allow-list draft; turn off selected flows (with confirmation) |
| [`Extensions/30-Dlp.ps1`](Extensions/30-Dlp.ps1) | DLP policies with scope and Business / Non-business / Blocked counts; impact preview with simulate-block; environment coverage |
| [`docs/app-readme-original.md`](docs/app-readme-original.md) | Original build notes (v0.1.x) |

Silent mode (`-Silent`) runs `Scripts\Run-PPGovernance.ps1` from the [governance toolkit script pack](https://github.com/kumarxanuj/power-platform-governance-toolkit/tree/main/script-pack). Copy that folder next to the app as `Scripts\` if you use it.

---

## 1. Start
1. Download the repo; right-click > Properties > **Unblock** if Windows blocks the files.
2. Double-click **Start-PPManagement.cmd** (or the *WithConsole* version to see errors).
3. **Sign in** (two prompts: Azure for Resource Graph / Dataverse tokens, then Power Platform admin). Missing modules are offered for install (current user).
4. Pick a **view**, optionally select environments (none = all), **Load view**. Select a row for details; type in the filter box to search all columns; export to CSV.

Requirements: Windows PowerShell 5.1, Power Platform Administrator role.

## 2. Views and actions
| View | Actions |
|---|---|
| Inventory | Resolve owners / find orphans · Inactive… · Connector usage summary · Counts by type and environment |
| Flows and HTTP endpoints | Scan HTTP endpoints · HTTP hosts summary + DLP allow-list draft · Export definitions (JSON) · Turn off selected flows (confirm, logged) |
| Data policies (DLP) | Impact preview… (with simulate-block) · Environment coverage · Connector classification |

Tip: run **Flows > Scan HTTP endpoints** before **DLP > Impact preview**. The admin center inventory never lists built-in HTTP, so without the scan HTTP usage is missing from the preview.

## 3. Adding a view
Create `Extensions\40-Something.ps1`:
```powershell
Register-PPMView @{
    Id = 'Something'; Order = 40; Title = 'My view'
    Load    = { param($envs) foreach ($e in $envs) { [pscustomobject]@{ Environment = $e.DisplayName; __envId = $e.EnvironmentName } } }
    Detail  = { param($row) Format-PPMJson $row }
    Actions = @( @{ Title = 'Do thing'; RequiresSelection = $true; Run = { param($selected, $envs) Show-PPMResults -Rows $selected -Title 'Result' } } )
}
```
Columns starting with `__` are hidden but kept on the row. Define helpers as `function global:Name`.

## 4. Sign-in notes (learned the hard way)
- **Browser sign-in is the default** (interactive authorization code). A Conditional Access policy that blocks *device code flow* doesn't block it.
- **No automatic fallback to device code**: a device-code session is protocol-tracked by Entra ID, so where device code is blocked even later token refreshes fail.
- The tool turns off the **WAM broker** (fails in elevated/hidden hosts) and **LoginExperienceV2** (asked "select tenant/subscription" in the hidden console and made Sign in hang) for its own process.
- **Load order**: Az.Accounts must load **before** Microsoft.PowerApps.Administration.PowerShell. Both ship `Microsoft.Identity.Client.dll`; the wrong order gives *"Method not found: …WithLogging(…)"*. Close the tool and start again if you see it.
- No admin rights needed; modules install for the current user.

## 5. Known limits (v0.1)
- Work runs on the UI thread (wait cursor during loads; no background runspaces yet).
- Write actions: only "Turn off selected flows" (confirmation + log). Everything else is read-only.
- Supervise the first run in a new tenant with the WithConsole launcher.

## 6. Settings and logs
`%APPDATA%\PPManagement\settings.json` and daily logs in the same folder.

## 7. Lessons learned
1. A GUI gets used daily; scripts get used monthly. Give admins both on the same data.
2. Make every write action explicit, confirmed and logged.
3. In locked-down tenants, sign-in design is half the work.
