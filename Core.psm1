# Core.psm1 - UI shell, sign-in, settings, logging and grid helpers for Power Platform Management.
# Extensions (Extensions\*.ps1) register views with Register-PPMView. All shared state lives in $global:PPM.

#region State, settings, logging
function Initialize-PPMState {
    param([string]$Root)
    $dataDir = Join-Path $env:APPDATA 'PPManagement'
    $logDir  = Join-Path $dataDir 'Logs'
    foreach ($d in $dataDir, $logDir) { if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null } }
    $global:PPM = @{
        Root        = $Root
        DataDir     = $dataDir
        LogFile     = Join-Path $logDir ("PPManagement_{0}.log" -f (Get-Date -Format 'yyyyMMdd'))
        SettingsFile= Join-Path $dataDir 'settings.json'
        Settings    = $null
        UI          = @{}
        Views       = New-Object System.Collections.Generic.List[object]
        CurrentView = $null
        Rows        = @()          # original objects for the current grid
        Table       = $null        # DataTable bound to the grid
        Environments= @()
        EnvMap      = @{}
        SignedIn    = $false
        Cache       = @{}          # extensions keep their own caches here
    }
    $global:PPM.Settings = Get-PPMSettings
}

function Get-PPMSettings {
    $defaults = [ordered]@{ TenantId = ''; SignInMethod = 'Auto'; InactiveDays = 90; ExportFolder = [Environment]::GetFolderPath('MyDocuments'); MaxDetailJsonDepth = 30 }
    if (Test-Path $global:PPM.SettingsFile) {
        try {
            $s = Get-Content $global:PPM.SettingsFile -Raw | ConvertFrom-Json
            foreach ($k in @($defaults.Keys)) { if ($s.PSObject.Properties[$k]) { $defaults[$k] = $s.$k } }
        } catch { }
    }
    return [pscustomobject]$defaults
}

function Save-PPMSettings {
    $global:PPM.Settings | ConvertTo-Json | Set-Content -Path $global:PPM.SettingsFile -Encoding UTF8
}

function Write-PPMLog {
    param([string]$Message, [ValidateSet('Info','Warning','Error')][string]$Level = 'Info')
    $line = "{0} [{1}] {2}" -f (Get-Date -Format 'HH:mm:ss'), $Level.ToUpper(), $Message
    try { Add-Content -Path $global:PPM.LogFile -Value $line -Encoding UTF8 } catch { }
    $box = $global:PPM.UI['TxtLog']
    if ($box) { $box.AppendText($line + [Environment]::NewLine); $box.ScrollToEnd() }
    else { Write-Host $line }
}
#endregion

#region UI helpers
function Invoke-PPMPump {
    # Lets WPF repaint while long work runs on the UI thread.
    try {
        [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([Action]{ }, [System.Windows.Threading.DispatcherPriority]::Background)
    } catch { }
}

function Set-PPMStatus {
    param([string]$Text)
    if ($global:PPM.UI['TxtStatus']) { $global:PPM.UI['TxtStatus'].Text = $Text }
    Invoke-PPMPump
}

function Set-PPMBusy {
    param([bool]$Busy, [string]$Text = '')
    $w = $global:PPM.UI['Window']
    if ($w) { $w.Cursor = if ($Busy) { [System.Windows.Input.Cursors]::Wait } else { $null } }
    foreach ($n in 'BtnRefresh','BtnSignIn','ActionPanel','LstViews') { if ($global:PPM.UI[$n]) { $global:PPM.UI[$n].IsEnabled = -not $Busy } }
    if ($Text) { Set-PPMStatus $Text } elseif (-not $Busy) { Set-PPMStatus 'Ready' }
}

function Invoke-PPMSafe {
    # Runs a UI handler body; logs and shows errors instead of crashing the window.
    param([scriptblock]$Script, [string]$BusyText)
    try {
        if ($BusyText) { Set-PPMBusy $true $BusyText }
        & $Script
    } catch {
        Write-PPMLog ($_.Exception.Message) 'Error'
        [System.Windows.MessageBox]::Show($_.Exception.Message, 'Power Platform Management', 'OK', 'Error') | Out-Null
    } finally {
        if ($BusyText) { Set-PPMBusy $false }
    }
}

function Confirm-PPM {
    param([string]$Message, [string]$Title = 'Confirm')
    return ([System.Windows.MessageBox]::Show($Message, $Title, 'YesNo', 'Question') -eq 'Yes')
}

function Read-PPMInput {
    param([string]$Prompt, [string]$Title = 'Input', [string]$Default = '')
    Add-Type -AssemblyName Microsoft.VisualBasic
    return [Microsoft.VisualBasic.Interaction]::InputBox($Prompt, $Title, $Default)
}

function Initialize-PPMWindow {
    param([string]$XamlPath)
    [xml]$xaml = Get-Content -Path $XamlPath -Raw
    $reader = New-Object System.Xml.XmlNodeReader $xaml
    $window = [Windows.Markup.XamlReader]::Load($reader)
    $global:PPM.UI['Window'] = $window
    $xaml.SelectNodes("//*[@*[local-name()='Name']]") | ForEach-Object {
        $name = $_.Attributes | Where-Object { $_.LocalName -eq 'Name' } | Select-Object -First 1 -ExpandProperty Value
        if ($name) { $global:PPM.UI[$name] = $window.FindName($name) }
    }
    # Hide internal columns (prefix __) when the grid auto-generates columns
    $global:PPM.UI['GridMain'].Add_AutoGeneratingColumn({
        param($s, $e)
        if ($e.PropertyName -like '__*') { $e.Cancel = $true }
    })
    return $window
}
#endregion

#region Data helpers
function Get-PPMProp {
    param($Object, [string]$Path)
    $cur = $Object
    foreach ($seg in $Path.Split('.')) {
        if ($null -eq $cur) { return $null }
        if ($cur -is [System.Collections.IDictionary]) { $cur = $cur[$seg] }
        else { $p = $cur.PSObject.Properties[$seg]; if ($null -eq $p) { return $null }; $cur = $p.Value }
    }
    return $cur
}

function ConvertTo-PPMDataTable {
    param([object[]]$Rows)
    $dt = New-Object System.Data.DataTable
    [void]$dt.Columns.Add('__idx', [int])
    if (-not $Rows -or $Rows.Count -eq 0) { return ,$dt }
    $cols = New-Object System.Collections.Generic.List[string]
    foreach ($r in $Rows) { foreach ($p in $r.PSObject.Properties) { if (-not $cols.Contains($p.Name)) { $cols.Add($p.Name) } } }
    foreach ($c in $cols) {
        $sample = ($Rows | Where-Object { $null -ne $_.$c } | Select-Object -First 1).$c
        $type = [string]
        if ($sample -is [int] -or $sample -is [long]) { $type = [long] }
        elseif ($sample -is [datetime]) { $type = [datetime] }
        elseif ($sample -is [bool]) { $type = [bool] }
        [void]$dt.Columns.Add($c, $type)
    }
    for ($i = 0; $i -lt $Rows.Count; $i++) {
        $dr = $dt.NewRow(); $dr['__idx'] = $i
        foreach ($c in $cols) {
            $v = $Rows[$i].$c
            if ($null -eq $v) { continue }
            try {
                if ($dt.Columns[$c].DataType -eq [string]) {
                    if ($v -is [string]) { $dr[$c] = $v }
                    elseif ($v -is [System.Collections.IEnumerable]) { $dr[$c] = (@($v) -join '; ') }
                    else { $dr[$c] = [string]$v }
                } else { $dr[$c] = $v }
            } catch { $dr[$c] = [DBNull]::Value }
        }
        $dt.Rows.Add($dr)
    }
    return ,$dt
}

function Show-PPMRows {
    param([object[]]$Rows, [string]$Title)
    $global:PPM.Rows  = @($Rows)
    $global:PPM.Table = ConvertTo-PPMDataTable $global:PPM.Rows
    $grid = $global:PPM.UI['GridMain']
    $grid.ItemsSource = $null
    $grid.ItemsSource = $global:PPM.Table.DefaultView
    if ($Title) { $global:PPM.UI['TxtViewTitle'].Text = $Title }
    Update-PPMFilter
    $hasRows = $global:PPM.Rows.Count -gt 0
    $global:PPM.UI['BtnExportCsv'].IsEnabled = $hasRows
    $global:PPM.UI['BtnExportJson'].IsEnabled = $hasRows
}

function Update-PPMFilter {
    $dt = $global:PPM.Table
    if (-not $dt) { return }
    $text = $global:PPM.UI['TxtFilter'].Text
    if ([string]::IsNullOrWhiteSpace($text)) { $dt.DefaultView.RowFilter = '' }
    else {
        $safe = $text -replace "'", "''" -replace '([\[\]\*%])', '[$1]'
        $parts = foreach ($c in $dt.Columns) {
            if ($c.ColumnName -like '__*') { continue }
            "CONVERT([{0}], 'System.String') LIKE '%{1}%'" -f $c.ColumnName, $safe
        }
        try { $dt.DefaultView.RowFilter = ($parts -join ' OR ') } catch { $dt.DefaultView.RowFilter = '' }
    }
    $global:PPM.UI['TxtCount'].Text = "{0} of {1} rows" -f $dt.DefaultView.Count, $dt.Rows.Count
}

function Get-PPMSelectedRows {
    $out = @()
    foreach ($item in @($global:PPM.UI['GridMain'].SelectedItems)) {
        $idx = $item.Row['__idx']
        if ($null -ne $idx -and $idx -isnot [DBNull]) { $out += $global:PPM.Rows[[int]$idx] }
    }
    return ,$out
}

function Get-PPMVisibleRows {
    $dt = $global:PPM.Table
    if (-not $dt) { return ,@() }
    $out = foreach ($rv in $dt.DefaultView) { $global:PPM.Rows[[int]$rv.Row['__idx']] }
    return ,@($out)
}

function Get-PPMSelectedEnvironments {
    # Selected environments, or all when nothing is selected.
    $sel = @($global:PPM.UI['LstEnvironments'].SelectedItems)
    if ($sel.Count -eq 0) { return ,@($global:PPM.Environments) }
    return ,$sel
}

function Format-PPMJson {
    param($Object)
    if ($null -eq $Object) { return '' }
    try { return ($Object | ConvertTo-Json -Depth $global:PPM.Settings.MaxDetailJsonDepth) } catch { return ($Object | Out-String) }
}

function Export-PPMRows {
    param([object[]]$Rows, [ValidateSet('csv','json')][string]$Format, [string]$Name = 'export')
    Add-Type -AssemblyName PresentationFramework
    $dlg = New-Object Microsoft.Win32.SaveFileDialog
    $dlg.InitialDirectory = $global:PPM.Settings.ExportFolder
    $dlg.FileName = "{0}_{1}.{2}" -f ($Name -replace '[^\w\-]', '_'), (Get-Date -Format 'yyyyMMdd_HHmm'), $Format
    $dlg.Filter = if ($Format -eq 'csv') { 'CSV (*.csv)|*.csv' } else { 'JSON (*.json)|*.json' }
    if (-not $dlg.ShowDialog()) { return }
    if ($Format -eq 'csv') { $Rows | Export-Csv -Path $dlg.FileName -NoTypeInformation -Encoding UTF8 }
    else { $Rows | ConvertTo-Json -Depth 20 | Set-Content -Path $dlg.FileName -Encoding UTF8 }
    $global:PPM.Settings.ExportFolder = Split-Path $dlg.FileName -Parent
    Save-PPMSettings
    Write-PPMLog ("Exported {0} rows to {1}" -f @($Rows).Count, $dlg.FileName)
}

function Select-PPMFolder {
    param([string]$Description = 'Select a folder')
    Add-Type -AssemblyName System.Windows.Forms
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = $Description
    $dlg.SelectedPath = $global:PPM.Settings.ExportFolder
    if ($dlg.ShowDialog() -eq 'OK') { return $dlg.SelectedPath }
    return $null
}

function Show-PPMResults {
    # Secondary window: grid + filter + export, used by actions that produce a report.
    param([object[]]$Rows, [string]$Title = 'Results')
    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Height="600" Width="1100" WindowStartupLocation="CenterOwner" FontFamily="Segoe UI" FontSize="12">
  <DockPanel Margin="8">
    <DockPanel DockPanel.Dock="Top" Margin="0,0,0,6">
      <Button x:Name="BtnCsv" DockPanel.Dock="Right" Content="Export CSV" Padding="10,4" Margin="6,0,0,0"/>
      <TextBlock x:Name="TxtCount" DockPanel.Dock="Right" VerticalAlignment="Center" Margin="6,0"/>
      <TextBox x:Name="TxtFilter" Padding="4,3"/>
    </DockPanel>
    <DataGrid x:Name="Grid" AutoGenerateColumns="True" IsReadOnly="True" AlternatingRowBackground="#F0F4F8" HeadersVisibility="Column"/>
  </DockPanel>
</Window>
'@
    $w = [Windows.Markup.XamlReader]::Parse($xaml)
    $w.Title = $Title
    try { $w.Owner = $global:PPM.UI['Window'] } catch { }
    $dt = ConvertTo-PPMDataTable @($Rows)
    $grid = $w.FindName('Grid'); $flt = $w.FindName('TxtFilter'); $cnt = $w.FindName('TxtCount')
    $grid.Add_AutoGeneratingColumn({ param($s, $e) if ($e.PropertyName -like '__*') { $e.Cancel = $true } })
    $grid.ItemsSource = $dt.DefaultView
    $cnt.Text = "{0} rows" -f $dt.Rows.Count
    $state = @{ Table = $dt; Rows = @($Rows); Title = $Title; Count = $cnt; Filter = $flt }
    $w.Tag = $state
    $flt.Add_TextChanged({
        param($s, $e)
        $st = [System.Windows.Window]::GetWindow($s).Tag
        $t = $s.Text -replace "'", "''" -replace '([\[\]\*%])', '[$1]'
        if (-not $t) { $st.Table.DefaultView.RowFilter = '' }
        else {
            $parts = foreach ($c in $st.Table.Columns) { if ($c.ColumnName -notlike '__*') { "CONVERT([{0}], 'System.String') LIKE '%{1}%'" -f $c.ColumnName, $t } }
            try { $st.Table.DefaultView.RowFilter = ($parts -join ' OR ') } catch { }
        }
        $st.Count.Text = "{0} of {1} rows" -f $st.Table.DefaultView.Count, $st.Table.Rows.Count
    })
    $w.FindName('BtnCsv').Add_Click({
        param($s, $e)
        $st = [System.Windows.Window]::GetWindow($s).Tag
        Invoke-PPMSafe { Export-PPMRows -Rows $st.Rows -Format csv -Name $st.Title }
    })
    $w.Show()
    Write-PPMLog ("{0}: {1} rows" -f $Title, @($Rows).Count)
}
#endregion

#region Sign-in and environments
function Test-PPMModules {
    $need = 'Microsoft.PowerApps.Administration.PowerShell', 'Az.Accounts', 'Az.ResourceGraph'
    $missing = @($need | Where-Object { -not (Get-Module -ListAvailable -Name $_) })
    if ($missing.Count) {
        $msg = "Missing modules:`n  " + ($missing -join "`n  ") + "`n`nInstall them now for the current user?"
        if (Confirm-PPM $msg 'Prerequisites') {
            foreach ($m in $missing) { Write-PPMLog "Installing $m..."; Invoke-PPMPump; Install-Module $m -Scope CurrentUser -AllowClobber -Force }
        } else { throw 'Required modules are missing.' }
    }
}

function Connect-PPMAzDeviceCode {
    # Device-code sign-in in a background runspace so the GUI stays responsive and can SHOW the code
    # (with the hidden-console launcher, the code Az prints would otherwise be invisible).
    param([string]$TenantId)
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($tid)
        Import-Module Az.Accounts -ErrorAction Stop
        $p = @{ UseDeviceAuthentication = $true; ErrorAction = 'Stop' }
        if ($tid) { $p.TenantId = $tid }
        Connect-AzAccount @p
    }).AddArgument($TenantId)
    $handle = $ps.BeginInvoke()
    $shown = $false
    $deadline = (Get-Date).AddMinutes(15)
    while (-not $handle.IsCompleted) {
        Invoke-PPMPump
        Start-Sleep -Milliseconds 250
        if (-not $shown) {
            $msgs = @($ps.Streams.Warning | ForEach-Object { $_.Message }) + @($ps.Streams.Information | ForEach-Object { [string]$_.MessageData })
            $txt = $msgs | Where-Object { $_ -match 'devicelogin|enter the code' } | Select-Object -First 1
            if ($txt) {
                $shown = $true
                $code = ([regex]::Match($txt, 'code\s+([A-Z0-9\-]{6,12})')).Groups[1].Value
                Write-PPMLog $txt 'Warning'
                if ($code) { try { [System.Windows.Clipboard]::SetText($code) } catch { } }
                try { Start-Process 'https://microsoft.com/devicelogin' } catch { }
                [System.Windows.MessageBox]::Show(("Azure device sign-in`n`n1. Open https://microsoft.com/devicelogin (a browser tab was opened if possible)`n2. Enter code:  {0}   (already copied to clipboard)`n3. Sign in with your admin account`n`nClick OK - the tool continues automatically once sign-in completes." -f $code),
                    'Sign in - device code', 'OK', 'Information') | Out-Null
            }
        }
        if ((Get-Date) -gt $deadline) { $ps.Stop(); throw 'Device code sign-in timed out (15 minutes).' }
    }
    $res = $ps.EndInvoke($handle)
    if ($ps.Streams.Error.Count) { $err = $ps.Streams.Error[0].Exception; $ps.Dispose(); throw $err }
    $ps.Dispose()
    # Az contexts are process-wide; if this runspace doesn't see it yet, adopt the one returned.
    $ctx = Get-AzContext
    if (-not $ctx -and $res) { $r = @($res)[0]; if ($r.Context) { $ctx = Set-AzContext -Context $r.Context } }
    if (-not $ctx) { throw 'Device code sign-in finished but no Azure context is available. Try Settings > Sign-in method = DeviceCode with the WithConsole launcher.' }
    return $ctx
}

function Connect-PPMAz {
    # Method: Auto (browser, then device code), Browser, DeviceCode
    param([string]$TenantId, [string]$Method = 'Auto')
    # WAM (Windows broker) is the Az.Accounts default since 2024 and fails in elevated / hidden / STA hosts.
    try { Update-AzConfig -EnableLoginByWam $false -Scope Process -WarningAction SilentlyContinue | Out-Null } catch { }

    $existing = Get-AzContext -ErrorAction SilentlyContinue
    if ($existing -and $existing.Account -and (-not $TenantId -or $existing.Tenant.Id -eq $TenantId)) {
        Write-PPMLog "Reusing Azure context for $($existing.Account.Id)"
        return $existing
    }
    if ($Method -ne 'DeviceCode') {
        try {
            $p = @{ ErrorAction = 'Stop' }
            if ($TenantId) { $p.TenantId = $TenantId }
            return (Connect-AzAccount @p).Context
        } catch {
            if ($Method -eq 'Browser') { throw }
            Write-PPMLog "Browser sign-in failed ($($_.Exception.Message)) - switching to device code." 'Warning'
        }
    }
    return Connect-PPMAzDeviceCode -TenantId $TenantId
}

function Get-PPMLoadedMsal {
    [AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { $_.GetName().Name -eq 'Microsoft.Identity.Client' } |
        ForEach-Object { [pscustomobject]@{ Version = $_.GetName().Version; Location = $_.Location } }
}

function Connect-PPM {
    Test-PPMModules
    # ORDER MATTERS: only one Microsoft.Identity.Client (MSAL) DLL can load per PowerShell process.
    # Az.Accounts needs a newer MSAL than Microsoft.PowerApps.Administration.PowerShell ships, so Az must load first;
    # loading the Power Apps module first causes "Method not found: ...WithLogging(...)" in Connect-AzAccount.
    $msal = @(Get-PPMLoadedMsal)
    if ($msal.Count -and $msal[0].Location -match 'PowerApps' -and -not (Get-Module Az.Accounts)) {
        throw ("An older MSAL DLL was already loaded by the Power Apps module ({0}).`nClose this window and start the tool again (new PowerShell process), then click Sign in first." -f $msal[0].Version)
    }
    Import-Module Az.Accounts -ErrorAction Stop
    $tid = $global:PPM.Settings.TenantId

    Set-PPMStatus 'Signing in to Azure (Resource Graph, Dataverse tokens)...'
    $ctx = Connect-PPMAz -TenantId $tid -Method $global:PPM.Settings.SignInMethod
    $acct = $ctx.Account.Id
    if (-not $tid) { $tid = $ctx.Tenant.Id }
    $m = @(Get-PPMLoadedMsal | Select-Object -First 1)
    if ($m.Count) { Write-PPMLog ("MSAL loaded: {0} from {1}" -f $m[0].Version, $m[0].Location) }

    Import-Module Microsoft.PowerApps.Administration.PowerShell -ErrorAction Stop
    Set-PPMStatus 'Signing in to Power Platform admin...'
    $ppParams = @{ Endpoint = 'prod' }
    if ($tid) { $ppParams.TenantID = $tid }
    Add-PowerAppsAccount @ppParams | Out-Null

    $global:PPM.SignedIn = $true
    $global:PPM.UI['TxtTenant'].Text = "$acct  |  tenant $tid"
    Write-PPMLog "Signed in as $acct (tenant $tid)"
    Import-PPMEnvironments
}

function Import-PPMEnvironments {
    Set-PPMStatus 'Loading environments...'
    $list = foreach ($e in @(Get-AdminPowerAppEnvironment)) {
        $type = Get-PPMProp $e 'Internal.properties.environmentSku'
        $managed = (Get-PPMProp $e 'Internal.properties.governanceConfiguration.protectionLevel') -eq 'Standard'
        [pscustomobject]@{
            EnvironmentName = $e.EnvironmentName
            DisplayName     = $e.DisplayName
            Type            = $type
            IsDefault       = $e.IsDefault
            IsManaged       = $managed
            DataverseUrl    = Get-PPMProp $e 'Internal.properties.linkedEnvironmentMetadata.instanceUrl'
            Location        = $e.Location
            Label           = ("{0}  ({1}{2})" -f $e.DisplayName, $type, $(if ($managed) { ', managed' } else { '' }))
        }
    }
    $global:PPM.Environments = @($list | Sort-Object @{ e = { -not $_.IsDefault } }, DisplayName)
    $global:PPM.EnvMap = @{}
    foreach ($e in $global:PPM.Environments) { $global:PPM.EnvMap[$e.EnvironmentName] = $e.DisplayName }
    $global:PPM.UI['LstEnvironments'].ItemsSource = $global:PPM.Environments
    Write-PPMLog ("{0} environments loaded" -f $global:PPM.Environments.Count)
}

function Get-PPMEnvName {
    param([string]$Id)
    if ($Id -and $global:PPM.EnvMap.ContainsKey($Id)) { return $global:PPM.EnvMap[$Id] }
    return $Id
}

function Get-PPMAccessToken {
    param([Parameter(Mandatory)][string]$ResourceUrl)
    $t = Get-AzAccessToken -ResourceUrl $ResourceUrl -ErrorAction Stop
    if ($t.Token -is [System.Security.SecureString]) {
        $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($t.Token)
        try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b) }
    }
    return $t.Token
}

function Invoke-PPMResourceGraph {
    # Tenant-scope Azure Resource Graph query with paging (PowerPlatformResources table).
    param([string]$Query)
    Import-Module Az.ResourceGraph -ErrorAction Stop
    $all = New-Object System.Collections.Generic.List[object]
    $skip = $null
    do {
        $p = @{ Query = $Query; First = 1000; UseTenantScope = $true }
        if ($skip) { $p.SkipToken = $skip }
        $res = Search-AzGraph @p
        $data = if ($res.PSObject.Properties['Data']) { $res.Data } else { $res }
        foreach ($r in $data) { $all.Add($r) }
        $skip = if ($res.PSObject.Properties['SkipToken']) { $res.SkipToken } else { $null }
        Set-PPMStatus ("Resource Graph: {0} rows..." -f $all.Count)
    } while ($skip)
    return ,$all.ToArray()
}
#endregion

#region View registry
function Register-PPMView {
    # View = @{ Id; Title; Order; Load = { param($envs) rows }; Detail = { param($row) text }; Actions = @(@{ Title; Run = { param($selected, $envs) } }) }
    param([Parameter(Mandatory)][hashtable]$View)
    if (-not $View.Order) { $View.Order = 100 }
    $global:PPM.Views.Add([pscustomobject]$View)
}

function Select-PPMView {
    param($View)
    $global:PPM.CurrentView = $View
    $global:PPM.UI['TxtViewTitle'].Text = $View.Title
    $global:PPM.UI['TxtDetail'].Text = ''
    Show-PPMRows -Rows @() -Title $View.Title
    $panel = $global:PPM.UI['ActionPanel']
    $panel.Children.Clear()
    foreach ($a in @($View.Actions)) {
        if (-not $a) { continue }
        $b = New-Object System.Windows.Controls.Button
        $b.Content = $a.Title
        $b.Tag = $a
        $b.Margin = '0,0,6,4'
        if ($a.ToolTip) { $b.ToolTip = $a.ToolTip }
        $b.Add_Click({ param($s, $e) Invoke-PPMAction $s.Tag })
        [void]$panel.Children.Add($b)
    }
    $global:PPM.UI['BtnRefresh'].IsEnabled = $global:PPM.SignedIn
    if ($View.Hint) { Set-PPMStatus $View.Hint }
}

function Invoke-PPMLoadView {
    $v = $global:PPM.CurrentView
    if (-not $v) { return }
    if (-not $global:PPM.SignedIn) { throw 'Sign in first.' }
    $envs = Get-PPMSelectedEnvironments
    Write-PPMLog ("Loading '{0}' for {1} environment(s)" -f $v.Title, $envs.Count)
    $rows = & $v.Load $envs
    Show-PPMRows -Rows @($rows) -Title $v.Title
    Write-PPMLog ("'{0}': {1} rows" -f $v.Title, @($rows).Count)
}

function Invoke-PPMAction {
    param($Action)
    Invoke-PPMSafe -BusyText ("Running: {0}..." -f $Action.Title) -Script {
        if (-not $global:PPM.SignedIn) { throw 'Sign in first.' }
        $sel = Get-PPMSelectedRows
        if ($Action.RequiresSelection -and $sel.Count -eq 0) { throw 'Select one or more rows first.' }
        & $Action.Run $sel (Get-PPMSelectedEnvironments)
    }
}
#endregion

Export-ModuleMember -Function *
