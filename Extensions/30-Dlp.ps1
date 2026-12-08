# DLP view - data policies, connector classification, environment coverage and a "what-if" impact preview.
# The impact preview combines Inventory connectors (Resource Graph) with built-in HTTP calls found by the Flows view,
# because Inventory alone misses built-in HTTP (the cause of the earlier DLP incident).

$global:PPM.Cache['DlpClass'] = @{ 'Confidential' = 'Business'; 'General' = 'Non-business'; 'Blocked' = 'Blocked' }

function global:Get-PPMShortId([string]$Id) { if (-not $Id) { return '' }; return ($Id -split '/')[-1].ToLower() }

function global:Get-PPMDlpPolicies {
    $raw = Get-DlpPolicy
    $pols = if ($raw.PSObject.Properties['value']) { @($raw.value) } else { @($raw) }
    $global:PPM.Cache['DlpPolicies'] = $pols
    return $pols
}

function global:Get-PPMPolicyEnvIds {
    param($Policy)
    $ids = @($Policy.environments | ForEach-Object { $_.name })
    switch ($Policy.environmentType) {
        'AllEnvironments'    { return @($global:PPM.Environments | ForEach-Object { $_.EnvironmentName }) }
        'ExceptEnvironments' { return @($global:PPM.Environments | Where-Object { $ids -notcontains $_.EnvironmentName } | ForEach-Object { $_.EnvironmentName }) }
        'OnlyEnvironments'   { return $ids }
        default              { return @() }
    }
}

function global:Get-PPMPolicyMatrix {
    param($Policy)
    $cm = $global:PPM.Cache['DlpClass']
    foreach ($g in $Policy.connectorGroups) {
        foreach ($c in $g.connectors) {
            [pscustomobject]@{ ConnectorId = Get-PPMShortId $c.id; Connector = $c.name; Classification = $cm[[string]$g.classification] }
        }
    }
}

function global:Get-PPMDlpImpact {
    param($Policy, [string[]]$SimulateBlock)
    $cm = $global:PPM.Cache['DlpClass']
    $default = $cm[[string]$Policy.defaultConnectorsClassification]
    $matrix = @(Get-PPMPolicyMatrix $Policy)
    $envIds = @(Get-PPMPolicyEnvIds $Policy)
    if ($envIds.Count -eq 0) { return @() }
    $sim = @($SimulateBlock | Where-Object { $_ } | ForEach-Object { $_.Trim().ToLower() })

    # 1. connector usage from Resource Graph for the environments in scope
    $idList = ($envIds | ForEach-Object { "'" + $_ + "'" }) -join ','
    $q = @"
PowerPlatformResources
| where type in ("microsoft.powerapps/canvasapps","microsoft.powerapps/modeldrivenapps","microsoft.powerapps/apps",
                 "microsoft.powerautomate/cloudflows","microsoft.powerautomate/agentflows","microsoft.powerautomate/m365agentflows","microsoft.copilotstudio/agents")
| extend p = parse_json(properties)
| where tostring(p.environmentId) in ($idList)
| mv-expand c = p.powerPlatformConnectors
| extend connectorId = tostring(c.connectorId)
| where isnotempty(connectorId)
| project resourceId = name, type, displayName = tostring(p.displayName), environmentId = tostring(p.environmentId), connectorId
"@
    $usage = New-Object System.Collections.Generic.List[object]
    foreach ($r in (Invoke-PPMResourceGraph $q)) {
        $usage.Add([pscustomobject]@{ EnvId = $r.environmentId; ResId = $r.resourceId; ResName = $r.displayName; ResType = ($r.type -split '/')[-1]
                                      Key = (Get-PPMShortId $r.connectorId); Label = $r.connectorId })
    }
    # 2. built-in HTTP usage from the Flows view cache
    $httpLabel = @{ 'HTTP (built-in)' = 'HTTP'; 'HTTP Webhook (subscribe)' = 'HTTP Webhook'; 'HTTP Webhook (unsubscribe)' = 'HTTP Webhook'
                    'When a HTTP request is received (trigger)' = 'When a HTTP request is received'; 'HTTP with Microsoft Entra ID (connector)' = 'HTTP with Microsoft Entra ID' }
    $httpScanned = 0
    foreach ($set in $global:PPM.Cache['HttpRows'].Values) {
        foreach ($h in $set) {
            if ($envIds -notcontains $h.__envId -or -not $httpLabel.ContainsKey($h.Kind)) { continue }
            $httpScanned++
            $usage.Add([pscustomobject]@{ EnvId = $h.__envId; ResId = $h.FlowId; ResName = $h.Flow; ResType = 'cloudflows'; Key = ''; Label = $httpLabel[$h.Kind] })
        }
    }
    if ($httpScanned -eq 0) { Write-PPMLog 'No HTTP scan data for these environments - built-in HTTP usage is NOT in this preview. Run Flows > Scan HTTP endpoints first.' 'Warning' }

    # 3. evaluate each resource
    foreach ($grp in ($usage | Group-Object EnvId, ResId)) {
        $first = $grp.Group[0]; $cls = @{}
        foreach ($u in $grp.Group) {
            $hit = $null
            if ($u.Key) { $hit = $matrix | Where-Object { $_.ConnectorId -eq $u.Key } | Select-Object -First 1 }
            if (-not $hit) { $hit = $matrix | Where-Object { $_.Connector -eq $u.Label } | Select-Object -First 1 }
            $c = if ($hit) { $hit.Classification } else { $default }
            if ($sim -contains ([string]$u.Key).ToLower() -or $sim -contains ([string]$u.Label).ToLower()) { $c = 'Blocked (simulated)' }
            $cls[$u.Label] = $c
        }
        $blocked = @($cls.GetEnumerator() | Where-Object { $_.Value -like 'Blocked*' } | ForEach-Object { $_.Key })
        $biz     = @($cls.GetEnumerator() | Where-Object { $_.Value -eq 'Business' } | ForEach-Object { $_.Key })
        $non     = @($cls.GetEnumerator() | Where-Object { $_.Value -eq 'Non-business' } | ForEach-Object { $_.Key })
        $status  = if ($blocked.Count) { 'BLOCKED' } elseif ($biz.Count -and $non.Count) { 'MIXED' } else { 'OK' }
        if ($status -ne 'OK') {
            [pscustomobject]@{ Status = $status; Environment = Get-PPMEnvName $first.EnvId; Type = $first.ResType; Resource = $first.ResName
                               Blocked = ($blocked -join '; '); Business = ($biz -join '; '); NonBusiness = ($non -join '; '); ResourceId = $first.ResId }
        }
    }
}

Register-PPMView @{
    Id = 'Dlp'; Order = 30
    Title = 'Data policies (DLP)'
    Hint = 'Load view, select a policy, then use Impact preview before changing it.'
    Load = { param($envs)
        foreach ($p in (Get-PPMDlpPolicies)) {
            $m = @(Get-PPMPolicyMatrix $p)
            [pscustomobject]@{
                Policy       = $p.displayName
                Scope        = $p.environmentType
                Environments = [long]@(Get-PPMPolicyEnvIds $p).Count
                Default      = $global:PPM.Cache['DlpClass'][[string]$p.defaultConnectorsClassification]
                Business     = [long]@($m | Where-Object Classification -eq 'Business').Count
                NonBusiness  = [long]@($m | Where-Object Classification -eq 'Non-business').Count
                Blocked      = [long]@($m | Where-Object Classification -eq 'Blocked').Count
                HttpClass    = (@($m | Where-Object { $_.Connector -match '^HTTP' -or $_.Connector -eq 'When a HTTP request is received' } | ForEach-Object { "$($_.Connector)=$($_.Classification)" }) -join '; ')
                Modified     = $p.lastModifiedTime
                PolicyId     = $p.name
                __policy     = $p
            }
        }
    }
    Detail = { param($row)
        $p = $row.__policy
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine("$($p.displayName)   [$($p.environmentType)]")
        [void]$sb.AppendLine('Environments: ' + ((@(Get-PPMPolicyEnvIds $p) | ForEach-Object { Get-PPMEnvName $_ }) -join ', '))
        foreach ($g in (Get-PPMPolicyMatrix $p | Group-Object Classification)) {
            [void]$sb.AppendLine(''); [void]$sb.AppendLine(("--- {0} ({1}) ---" -f $g.Name, $g.Count))
            foreach ($c in ($g.Group | Sort-Object Connector)) { [void]$sb.AppendLine("  $($c.Connector)   [$($c.ConnectorId)]") }
        }
        $sb.ToString()
    }
    Actions = @(
        @{ Title = 'Impact preview...'; RequiresSelection = $true; ToolTip = 'Which apps/flows would be blocked or suspended - optionally simulate blocking more connectors'
           Run = { param($sel, $envs)
               $p = $sel[0].__policy
               $simTxt = Read-PPMInput ("Policy: {0}`n`nConnectors to SIMULATE as Blocked (comma separated display names or ids),`ne.g. HTTP, HTTP Webhook, shared_dropbox.`nLeave empty to evaluate the policy as it is." -f $p.displayName) 'DLP impact preview'
               $sim = @($simTxt -split ',' | Where-Object { $_.Trim() })
               $rows = @(Get-PPMDlpImpact -Policy $p -SimulateBlock $sim)
               $title = "DLP impact - {0}{1}: {2} BLOCKED, {3} MIXED" -f $p.displayName, $(if ($sim.Count) { " (simulating block: $($sim -join ', '))" } else { '' }),
                        @($rows | Where-Object Status -eq 'BLOCKED').Count, @($rows | Where-Object Status -eq 'MIXED').Count
               Show-PPMResults -Rows $rows -Title $title
           } },
        @{ Title = 'Environment coverage'
           Run = { param($sel, $envs)
               $pols = $global:PPM.Cache['DlpPolicies']; if (-not $pols) { $pols = Get-PPMDlpPolicies }
               $out = foreach ($e in $global:PPM.Environments) {
                   $ps = @($pols | Where-Object { (Get-PPMPolicyEnvIds $_) -contains $e.EnvironmentName })
                   [pscustomobject]@{ Environment = $e.DisplayName; Type = $e.Type; Managed = $e.IsManaged; Policies = [long]$ps.Count
                                      PolicyNames = (@($ps | ForEach-Object { $_.displayName }) -join '; '); Finding = $(if ($ps.Count -eq 0) { 'NO DATA POLICY' } else { '' }) }
               }
               Show-PPMResults -Rows @($out) -Title 'DLP coverage by environment'
           } },
        @{ Title = 'Connector classification (all policies)'
           Run = { param($sel, $envs)
               $pols = $global:PPM.Cache['DlpPolicies']; if (-not $pols) { $pols = Get-PPMDlpPolicies }
               $out = foreach ($p in $pols) { Get-PPMPolicyMatrix $p | Select-Object @{ n = 'Policy'; e = { $p.displayName } }, Connector, ConnectorId, Classification }
               Show-PPMResults -Rows @($out) -Title 'Connector classification'
           } }
    )
}
