# Inventory view - tenant inventory from Azure Resource Graph (same source as PPAC > Manage > Inventory).
# Note: built-in actions (HTTP, Control, Data operations) are not connectors and never appear in the Connectors column.

function global:Get-PPMInventoryRows {
    param($Envs, [string]$TypeFilter)
    $envFilter = ''
    if ($Envs.Count -gt 0 -and $Envs.Count -lt $global:PPM.Environments.Count) {
        $ids = ($Envs | ForEach-Object { "'" + $_.EnvironmentName + "'" }) -join ','
        $envFilter = "| where tostring(properties.environmentId) in ($ids) or type =~ 'microsoft.powerplatform/environments' and name in ($ids)"
    }
    $typeClause = if ($TypeFilter) { "| where type =~ '$TypeFilter'" } else { "| where type !~ 'microsoft.powerplatformconnector/connectors'" }
    $q = @"
PowerPlatformResources
$typeClause
$envFilter
| extend p = parse_json(properties)
| project resourceId = name, type, displayName = tostring(p.displayName), subType = tostring(p.subType),
          environmentId = tostring(p.environmentId), ownerId = tostring(p.ownerId), createdBy = tostring(p.createdBy),
          createdAt = todatetime(p.createdAt), lastModifiedAt = todatetime(p.lastModifiedAt),
          isQuarantined = tobool(p.isQuarantined), trigger = tostring(p.trigger),
          connectors = tostring(p.powerPlatformConnectors), raw = tostring(properties)
"@
    $data = Invoke-PPMResourceGraph $q
    $now = Get-Date
    foreach ($r in $data) {
        $conn = ''
        if ($r.connectors) { try { $conn = ((($r.connectors | ConvertFrom-Json) | ForEach-Object { $_.connectorId }) -join '; ') } catch { } }
        $mod = $null; if ($r.lastModifiedAt) { $mod = [datetime]$r.lastModifiedAt }
        [pscustomobject]@{
            Type          = ($r.type -split '/')[-1]
            Name          = $r.displayName
            Environment   = Get-PPMEnvName $r.environmentId
            Owner         = if ($r.ownerId) { $r.ownerId } else { $r.createdBy }
            Created       = if ($r.createdAt) { [datetime]$r.createdAt } else { $null }
            Modified      = $mod
            DaysSinceMod  = if ($mod) { [long]($now - $mod).TotalDays } else { $null }
            Quarantined   = [bool]$r.isQuarantined
            Trigger       = $r.trigger
            Connectors    = $conn
            ResourceId    = $r.resourceId
            __type        = $r.type
            __envId       = $r.environmentId
            __raw         = $r.raw
        }
    }
}

function global:Resolve-PPMOwners {
    # Adds OwnerUPN / OwnerStatus via Microsoft Graph (User.Read.All). Marks Deleted/Disabled owners = orphans.
    param([object[]]$Rows)
    if (-not (Get-Module -ListAvailable Microsoft.Graph.Users)) { throw 'Install module Microsoft.Graph.Users first (Install-Module Microsoft.Graph.Users -Scope CurrentUser).' }
    Import-Module Microsoft.Graph.Users -ErrorAction Stop
    if (-not (Get-MgContext)) { Connect-MgGraph -Scopes 'User.Read.All' -NoWelcome | Out-Null }
    if (-not $global:PPM.Cache['Owners']) { $global:PPM.Cache['Owners'] = @{} }
    $cache = $global:PPM.Cache['Owners']
    $ids = @($Rows | ForEach-Object { $_.Owner } | Where-Object { $_ -match '^[0-9a-fA-F-]{36}$' -and -not $cache.ContainsKey($_) } | Sort-Object -Unique)
    $n = 0
    foreach ($id in $ids) {
        $n++; if ($n % 20 -eq 0) { Set-PPMStatus "Resolving owners $n / $($ids.Count)..." }
        try {
            $u = Get-MgUser -UserId $id -Property 'userPrincipalName,accountEnabled' -ErrorAction Stop
            $cache[$id] = @{ UPN = $u.UserPrincipalName; Status = if ($u.AccountEnabled) { 'Active' } else { 'Disabled' } }
        } catch { $cache[$id] = @{ UPN = ''; Status = 'Deleted/NotFound' } }
    }
    foreach ($r in $Rows) {
        $c = $cache[$r.Owner]
        $r | Add-Member -NotePropertyName OwnerUPN -NotePropertyValue $(if ($c) { $c.UPN } else { '' }) -Force
        $r | Add-Member -NotePropertyName OwnerStatus -NotePropertyValue $(if ($c) { $c.Status } else { '' }) -Force
    }
}

Register-PPMView @{
    Id = 'Inventory'; Order = 10
    Title = 'Inventory - apps, flows, agents, sites'
    Hint = 'Pick environments (or none for all) and click Load view.'
    Load = { param($envs) Get-PPMInventoryRows -Envs $envs }
    Detail = { param($row)
        $o = $null; try { $o = $row.__raw | ConvertFrom-Json } catch { }
        "{0}`r`n{1}`r`nEnvironment: {2}`r`nResource ID: {3}`r`n`r`n--- properties ---`r`n{4}" -f $row.Name, $row.__type, $row.Environment, $row.ResourceId, (Format-PPMJson $o)
    }
    Actions = @(
        @{ Title = 'Resolve owners / find orphans'; ToolTip = 'Looks up each owner in Entra ID (Microsoft Graph User.Read.All)'
           Run = { param($sel, $envs)
               $rows = Get-PPMVisibleRows
               Resolve-PPMOwners $rows
               Show-PPMRows -Rows $global:PPM.Rows -Title $global:PPM.CurrentView.Title
               $orph = @($rows | Where-Object { $_.OwnerStatus -and $_.OwnerStatus -ne 'Active' })
               Write-PPMLog ("{0} resources with a disabled or deleted owner" -f $orph.Count) 'Warning'
               if ($orph.Count) { Show-PPMResults -Rows $orph -Title 'Orphaned resources (owner disabled or deleted)' }
           } },
        @{ Title = 'Inactive...'; ToolTip = 'Resources not modified for N days'
           Run = { param($sel, $envs)
               $d = Read-PPMInput 'Not modified for how many days?' 'Inactive resources' ([string]$global:PPM.Settings.InactiveDays)
               if (-not $d) { return }
               $rows = @(Get-PPMVisibleRows | Where-Object { $_.Type -ne 'environments' -and $_.DaysSinceMod -ge [int]$d } | Sort-Object DaysSinceMod -Descending)
               $out = foreach ($r in $rows) {
                   $r | Select-Object Type, Name, Environment, Owner, Modified, DaysSinceMod, ResourceId,
                       @{ n = 'ProposedAction'; e = { if ($_.DaysSinceMod -ge 180) { 'Delete candidate (after owner sign-off)' } elseif ($_.DaysSinceMod -ge 120) { 'Quarantine / turn off' } else { 'Notify owner' } } }
               }
               Show-PPMResults -Rows @($out) -Title "Not modified for $d+ days (confirm against PPAC Usage before acting)"
           } },
        @{ Title = 'Connector usage summary'
           Run = { param($sel, $envs)
               $rows = Get-PPMVisibleRows
               $map = @{}
               foreach ($r in $rows) { foreach ($c in ($r.Connectors -split '; ' | Where-Object { $_ })) { if (-not $map[$c]) { $map[$c] = 0 }; $map[$c]++ } }
               $out = $map.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Connector = $_.Key; Resources = [long]$_.Value } } | Sort-Object Resources -Descending
               Show-PPMResults -Rows @($out) -Title 'Connector usage (built-in HTTP not included - use Flows view)'
           } },
        @{ Title = 'Counts by type and environment'
           Run = { param($sel, $envs)
               $out = Get-PPMVisibleRows | Group-Object Type, Environment | ForEach-Object {
                   [pscustomobject]@{ Type = $_.Group[0].Type; Environment = $_.Group[0].Environment; Count = [long]$_.Count } } | Sort-Object Type, Count -Descending
               Show-PPMResults -Rows @($out) -Title 'Counts by type and environment'
           } }
    )
}
