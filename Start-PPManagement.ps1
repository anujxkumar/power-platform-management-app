<#
.SYNOPSIS
  Power Platform Management - WPF admin tool for Power Platform governance (CoE Starter Kit replacement).

.DESCRIPTION
  GUI:    .\Start-PPManagement.ps1            (or double-click Start-PPManagement.cmd)
  Silent: .\Start-PPManagement.ps1 -Silent [-OutputRoot <folder>] [-UsageCsv a.csv,b.csv]
          runs the monthly script pack (Scripts\Run-PPGovernance.ps1) without the window.

  Architecture (same idea as Micke-K/IntuneManagement):
    Core.psm1            window, sign-in, settings, logging, grid/filter/export helpers, view registry
    Xaml\MainWindow.xaml layout
    Extensions\*.ps1     each file registers one view with Register-PPMView (load, detail, actions)
    Scripts\             the command-line governance pack used by -Silent
  Settings and logs: %APPDATA%\PPManagement
#>
[CmdletBinding()]
param(
    [switch]$Silent,
    [string]$OutputRoot,
    [string[]]$UsageCsv,
    [string]$TenantId
)

$root = $PSScriptRoot
Get-ChildItem -Path $root -Recurse -Include *.ps1, *.psm1, *.psd1 -ErrorAction SilentlyContinue | Unblock-File -ErrorAction SilentlyContinue

if ($Silent) {
    $runner = Join-Path $root 'Scripts\Run-PPGovernance.ps1'
    $p = @{}
    if ($OutputRoot) { $p.OutputRoot = $OutputRoot }
    if ($UsageCsv)   { $p.UsageCsv = $UsageCsv }
    if ($TenantId)   { $p.TenantId = $TenantId }
    & $runner @p
    return
}

if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    Write-Warning 'WPF needs an STA thread - restarting PowerShell with -STA...'
    $exe = (Get-Process -Id $PID).Path
    Start-Process -FilePath $exe -ArgumentList @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    return
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms, Microsoft.VisualBasic
Import-Module (Join-Path $root 'Core.psm1') -Force -DisableNameChecking

Initialize-PPMState -Root $root
if ($TenantId) { $global:PPM.Settings.TenantId = $TenantId }
$window = Initialize-PPMWindow -XamlPath (Join-Path $root 'Xaml\MainWindow.xaml')
$ui = $global:PPM.UI

# ---- load extensions (dot-sourced so they can register views) ----
foreach ($ext in (Get-ChildItem -Path (Join-Path $root 'Extensions') -Filter *.ps1 | Sort-Object Name)) {
    try { . $ext.FullName; Write-PPMLog "Loaded extension $($ext.Name)" }
    catch { Write-PPMLog "Extension $($ext.Name) failed: $($_.Exception.Message)" 'Error' }
}
$ui.LstViews.ItemsSource = @($global:PPM.Views | Sort-Object Order)

# ---- event wiring ----
$ui.BtnSignIn.Add_Click({
    Invoke-PPMSafe -BusyText 'Signing in...' -Script {
        Connect-PPM
        $ui.BtnSignIn.Content = 'Re-sign in'
        if (-not $ui.LstViews.SelectedItem) { $ui.LstViews.SelectedIndex = 0 }
        $ui.BtnRefresh.IsEnabled = $true
    }
})

$ui.LstViews.Add_SelectionChanged({
    $v = $ui.LstViews.SelectedItem
    if ($v) { Invoke-PPMSafe -Script { Select-PPMView $v } }
})

$ui.BtnRefresh.Add_Click({ Invoke-PPMSafe -BusyText 'Loading...' -Script { Invoke-PPMLoadView } })

$ui.BtnEnvAll.Add_Click({ $ui.LstEnvironments.SelectAll() })
$ui.BtnEnvNone.Add_Click({ $ui.LstEnvironments.UnselectAll() })

$ui.TxtFilter.Add_TextChanged({ Update-PPMFilter })

$ui.GridMain.Add_SelectionChanged({
    $v = $global:PPM.CurrentView
    $sel = Get-PPMSelectedRows
    if ($v -and $v.Detail -and $sel.Count -eq 1) {
        Invoke-PPMSafe -Script {
            $global:PPM.UI['Window'].Cursor = [System.Windows.Input.Cursors]::Wait
            try { $ui.TxtDetail.Text = [string](& $v.Detail $sel[0]) } finally { $global:PPM.UI['Window'].Cursor = $null }
        }
    } elseif ($sel.Count -gt 1) {
        $ui.TxtDetail.Text = "{0} rows selected" -f $sel.Count
    }
})

$ui.BtnExportCsv.Add_Click({  Invoke-PPMSafe -Script { Export-PPMRows -Rows (Get-PPMVisibleRows | Select-Object * -ExcludeProperty __*) -Format csv  -Name $global:PPM.CurrentView.Id } })
$ui.BtnExportJson.Add_Click({ Invoke-PPMSafe -Script { Export-PPMRows -Rows (Get-PPMVisibleRows | Select-Object * -ExcludeProperty __*) -Format json -Name $global:PPM.CurrentView.Id } })

$ui.BtnSettings.Add_Click({
    Invoke-PPMSafe -Script {
        $s = $global:PPM.Settings
        $t = Read-PPMInput "Tenant ID (leave empty to use the account's home tenant):" 'Settings' $s.TenantId
        if ($null -ne $t) { $s.TenantId = $t.Trim() }
        $m = Read-PPMInput 'Azure sign-in method: Auto (browser, then device code), Browser, or DeviceCode' 'Settings' $s.SignInMethod
        if ($m -match '^(Auto|Browser|DeviceCode)$') { $s.SignInMethod = (Get-Culture).TextInfo.ToTitleCase($m.ToLower()) -replace 'Devicecode', 'DeviceCode' }
        $d = Read-PPMInput 'Default "inactive" threshold in days:' 'Settings' ([string]$s.InactiveDays)
        if ($d -match '^\d+$') { $s.InactiveDays = [int]$d }
        Save-PPMSettings
        Write-PPMLog "Settings saved to $($global:PPM.SettingsFile)"
    }
})

Write-PPMLog "Power Platform Management started. Log: $($global:PPM.LogFile)"
Set-PPMStatus 'Click Sign in to start.'
[void]$window.ShowDialog()
