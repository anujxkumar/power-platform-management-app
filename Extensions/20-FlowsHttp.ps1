# Flows and HTTP view - cloud flows per environment, full definition JSON in the detail pane,
# and an HTTP endpoint scan that finds built-in HTTP / HTTP Webhook / HTTP trigger / HTTP with Entra ID calls.
# Built-in HTTP is NOT listed in PPAC Inventory connectors but IS governed by DLP - this view closes that gap.

if (-not $global:PPM.Cache['FlowDefs']) { $global:PPM.Cache['FlowDefs'] = @{} }
if (-not $global:PPM.Cache['HttpRows']) { $global:PPM.Cache['HttpRows'] = @{} }   # key: envId|flowId -> rows

function global:Get-PPMUriInfo {
    param([string]$Uri)
    $info = @{ Host = ''; UriKind = 'Static'; EnvVars = '' }
    if ([string]::IsNullOrWhiteSpace($Uri)) { $info.UriKind = 'Empty'; return $info }
    if ($Uri -match '@\{|^@|parameters\(|variables\(|body\(|outputs\(|triggerBody\(') { $info.UriKind = 'Dynamic' }
    $vars = [regex]::Matches($Uri, "parameters\('([^']+)'\)") | ForEach-Object { $_.Groups[1].Value }
    $info.EnvVars = (@($vars) | Sort-Object -Unique) -join '; '
    $m = [regex]::Match($Uri, '^(?<s>https?)://(?<h>[^/\?@\{\}''"]+)', 'IgnoreCase')
    if ($m.Success) { $info.Host = ($m.Groups['s'].Value + '://' + $m.Groups['h'].Value).ToLower() }
    elseif ($info.UriKind -eq 'Dynamic') { $info.Host = '(dynamic)' }
    return $info
}

function global:Find-PPMHttpNodes {
    # Recursive walk of a flow definition; appends hashtables to $Bag.
    param($Node, [string]$Path, [System.Collections.Generic.List[object]]$Bag)
    if ($null -eq $Node) { return }
    if ($Node -is [System.Collections.IEnumerable] -and $Node -isnot [string] -and $Node -isnot [System.Management.Automation.PSCustomObject]) {
        foreach ($i in $Node) { Find-PPMHttpNodes $i $Path $Bag }; return
    }
    if ($Node -isnot [System.Management.Automation.PSCustomObject]) { return }
    foreach ($p in $Node.PSObject.Properties) {
        $v = $p.Value
        if ($v -is [System.Management.Automation.PSCustomObject] -and $v.PSObject.Properties['type']) {
            $t = [string]$v.type; $in = $v.inputs
            $here = if ($Path) { "$Path/$($p.Name)" } else { $p.Name }
            $add = { param($kind, $dir, $method, $uri, $auth) $Bag.Add(@{ Action = $p.Name; Path = $here; Kind = $kind; Direction = $dir; Method = $method; Uri = $uri; Auth = $auth }) }
            switch -Regex ($t) {
                '^Http$'        { & $add 'HTTP (built-in)' 'Outbound' ([string]$in.method) ([string]$in.uri) ([string](Get-PPMProp $in 'authentication.type')) }
                '^HttpWebhook$' {
                    & $add 'HTTP Webhook (subscribe)' 'Outbound' ([string](Get-PPMProp $in 'subscribe.method')) ([string](Get-PPMProp $in 'subscribe.uri')) ([string](Get-PPMProp $in 'subscribe.authentication.type'))
                    $un = [string](Get-PPMProp $in 'unsubscribe.uri')
                    if ($un) { & $add 'HTTP Webhook (unsubscribe)' 'Outbound' ([string](Get-PPMProp $in 'unsubscribe.method')) $un '' }
                }
                '^Request$' {
                    $a = [string]$in.triggerAuthenticationType; if (-not $a) { $a = 'Anyone (no auth setting found - verify)' }
                    & $add 'When a HTTP request is received (trigger)' 'Inbound' ([string]$in.method) '(generated callback URL)' $a
                }
                '^(OpenApiConnection|ApiConnection|OpenApiConnectionWebhook)$' {
                    $api = [string](Get-PPMProp $in 'host.apiId') + ' ' + [string](Get-PPMProp $in 'host.connectionName') + ' ' + [string](Get-PPMProp $in 'host.connection.name')
                    if ($api -match 'webcontents') {
                        $url = ''; $method = ''
                        if ($in.parameters) {
                            $up = $in.parameters.PSObject.Properties | Where-Object { $_.Name -match 'url' } | Select-Object -First 1
                            $mp = $in.parameters.PSObject.Properties | Where-Object { $_.Name -match 'method' } | Select-Object -First 1
                            if ($up) { $url = [string]$up.Value }; if ($mp) { $method = [string]$mp.Value }
                        }
                        & $add 'HTTP with Microsoft Entra ID (connector)' 'Outbound' $method $url 'Entra ID (connection)'
                    }
                }
            }
            Find-PPMHttpNodes $v $here $Bag
        } else {
            Find-PPMHttpNodes $v $Path $Bag
        }
    }
}

function global:Get-PPMFlowDefinition {
    param([string]$EnvId, [string]$FlowId)
    $key = "$EnvId|$FlowId"
    if ($global:PPM.Cache['FlowDefs'].ContainsKey($key)) { return $global:PPM.Cache['FlowDefs'][$key] }
    $full = Get-AdminFlow -EnvironmentName $EnvId -FlowName $FlowId
    $def = Get-PPMProp $full 'Internal.properties.definition'
    if ($null -eq $def) {
        # Fallback: Dataverse workflow.clientdata (solution-aware flows; needs System Administrator in the env)
        $wid = Get-PPMProp $full 'Internal.properties.workflowEntityId'
        $env = $global:PPM.Environments | Where-Object { $_.EnvironmentName -eq $EnvId } | Select-Object -First 1
        if ($wid -and $env.DataverseUrl) {
            try {
                $base = $env.DataverseUrl.TrimEnd('/')
                $tok = Get-PPMAccessToken -ResourceUrl $base
                $w = Invoke-RestMethod -Uri "$base/api/data/v9.2/workflows($wid)?`$select=clientdata" -Headers @{ Authorization = "Bearer $tok"; Accept = 'application/json' }
                $def = Get-PPMProp ($w.clientdata | ConvertFrom-Json) 'properties.definition'
            } catch { Write-PPMLog "Dataverse fallback failed for $FlowId : $($_.Exception.Message)" 'Warning' }
        }
    }
    $global:PPM.Cache['FlowDefs'][$key] = $def
    return $def
}

function global:Get-PPMFlowHttpRows {
    param($FlowRow)
    $key = "$($FlowRow.__envId)|$($FlowRow.FlowId)"
    if ($global:PPM.Cache['HttpRows'].ContainsKey($key)) { return $global:PPM.Cache['HttpRows'][$key] }
    $def = Get-PPMFlowDefinition $FlowRow.__envId $FlowRow.FlowId
    $bag = New-Object System.Collections.Generic.List[object]
    if ($def) { Find-PPMHttpNodes $def.triggers 'triggers' $bag; Find-PPMHttpNodes $def.actions 'actions' $bag }
    $rows = foreach ($h in $bag) {
        $u = Get-PPMUriInfo $h.Uri
        if ($h.Direction -eq 'Inbound') { $u.UriKind = 'Callback'; $u.Host = '' }
        [pscustomobject]@{
            Environment = $FlowRow.Environment; Flow = $FlowRow.Name; Enabled = $FlowRow.Enabled
            Kind = $h.Kind; Direction = $h.Direction; Method = $h.Method; Host = $u.Host; UriKind = $u.UriKind
            Uri = $h.Uri; EnvVars = $u.EnvVars; Auth = $h.Auth; ActionPath = $h.Path
            FlowId = $FlowRow.FlowId; __envId = $FlowRow.__envId
        }
    }
    if ($null -eq $def) {
        $rows = @([pscustomobject]@{ Environment = $FlowRow.Environment; Flow = $FlowRow.Name; Enabled = $FlowRow.Enabled; Kind = 'UNKNOWN - definition not returned'
                                     Direction = ''; Method = ''; Host = ''; UriKind = ''; Uri = ''; EnvVars = ''; Auth = ''; ActionPath = ''; FlowId = $FlowRow.FlowId; __envId = $FlowRow.__envId })
    }
    $global:PPM.Cache['HttpRows'][$key] = @($rows)
    return @($rows)
}

function global:Get-PPMFlowRows {
    param($Envs)
    $i = 0
    foreach ($e in $Envs) {
        $i++; Set-PPMStatus ("Flows: {0} ({1}/{2})..." -f $e.DisplayName, $i, $Envs.Count)
        try { $flows = @(Get-AdminFlow -EnvironmentName $e.EnvironmentName) } catch { Write-PPMLog "$($e.DisplayName): $($_.Exception.Message)" 'Warning'; continue }
        foreach ($f in $flows) {
            $ds = Get-PPMProp $f 'Internal.properties.definitionSummary'
            $types = @(); if ($ds -and $ds.actions) { $types = @($ds.actions | ForEach-Object { $_.type } | Sort-Object -Unique) }
            $trig  = @(); if ($ds -and $ds.triggers) { $trig = @($ds.triggers | ForEach-Object { $_.type } | Sort-Object -Unique) }
            $dsTxt = if ($ds) { $ds | ConvertTo-Json -Depth 8 -Compress } else { '' }
            [pscustomobject]@{
                Environment = $e.DisplayName
                Name        = $f.DisplayName
                Enabled     = [bool]$f.Enabled
                State       = Get-PPMProp $f 'Internal.properties.state'
                Suspension  = Get-PPMProp $f 'Internal.properties.flowSuspensionReason'
                Trigger     = ($trig -join '; ')
                UsesHttp    = [bool]($dsTxt -match '"type":"(Http|HttpWebhook|Request)"' -or $dsTxt -match 'webcontents')
                Solution    = [bool](Get-PPMProp $f 'Internal.properties.workflowEntityId')
                Created     = $f.CreatedTime
                Modified    = $f.LastModifiedTime
                Creator     = Get-PPMProp $f 'CreatedBy.userId'
                ActionTypes = ($types -join '; ')
                FlowId      = $f.FlowName
                __envId     = $e.EnvironmentName
            }
        }
    }
}

Register-PPMView @{
    Id = 'Flows'; Order = 20
    Title = 'Flows and HTTP endpoints'
    Hint = 'Select environments, Load view, then select a flow to see its definition and HTTP calls.'
    Load = { param($envs)
        if ($envs.Count -eq $global:PPM.Environments.Count -and $envs.Count -gt 3) {
            if (-not (Confirm-PPM ("No environment selected - load flows from all {0} environments? This can take a while." -f $envs.Count))) { return @() }
        }
        Get-PPMFlowRows -Envs $envs
    }
    Detail = { param($row)
        Set-PPMStatus "Loading definition for $($row.Name)..."
        $http = Get-PPMFlowHttpRows $row
        $def  = Get-PPMFlowDefinition $row.__envId $row.FlowId
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine($row.Name)
        [void]$sb.AppendLine("Environment: $($row.Environment)   Enabled: $($row.Enabled)   State: $($row.State)")
        [void]$sb.AppendLine("Flow ID: $($row.FlowId)")
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine(("--- HTTP calls ({0}) ---" -f @($http | Where-Object { $_.Direction }).Count))
        foreach ($h in $http) { [void]$sb.AppendLine(("[{0}] {1} {2} {3}`r`n      path: {4}  auth: {5}" -f $h.Direction, $h.Kind, $h.Method, $h.Uri, $h.ActionPath, $h.Auth)) }
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('--- definition ---')
        [void]$sb.AppendLine((Format-PPMJson $def))
        Set-PPMStatus 'Ready'
        $sb.ToString()
    }
    Actions = @(
        @{ Title = 'Scan HTTP endpoints'; ToolTip = 'Selected flows, or every visible flow that uses HTTP when nothing is selected'
           Run = { param($sel, $envs)
               $targets = if ($sel.Count) { $sel } else { @(Get-PPMVisibleRows | Where-Object { $_.UsesHttp }) }
               if ($targets.Count -eq 0) { throw 'No flows with HTTP in the current list. Select flows to scan them anyway.' }
               $all = New-Object System.Collections.Generic.List[object]; $n = 0
               foreach ($f in $targets) {
                   $n++; Set-PPMStatus ("Scanning {0}/{1}: {2}" -f $n, $targets.Count, $f.Name)
                   try { foreach ($r in (Get-PPMFlowHttpRows $f)) { $all.Add($r) } } catch { Write-PPMLog "$($f.Name): $($_.Exception.Message)" 'Warning' }
               }
               Show-PPMResults -Rows $all.ToArray() -Title ("HTTP endpoints - {0} flows scanned" -f $targets.Count)
               $anon = @($all | Where-Object { $_.Direction -eq 'Inbound' -and $_.Auth -match 'Anyone' })
               if ($anon.Count) { Write-PPMLog ("{0} HTTP request triggers accept anonymous calls" -f $anon.Count) 'Warning' }
           } },
        @{ Title = 'HTTP hosts summary + DLP allow-list draft'
           Run = { param($sel, $envs)
               $rows = @($global:PPM.Cache['HttpRows'].Values | ForEach-Object { $_ } | Where-Object { $_.Direction -eq 'Outbound' })
               if ($rows.Count -eq 0) { throw 'Run "Scan HTTP endpoints" first.' }
               $byHost = $rows | Group-Object Host | ForEach-Object {
                   [pscustomobject]@{ Host = $_.Name; Flows = [long]@($_.Group | Select-Object -ExpandProperty FlowId -Unique).Count; Calls = [long]$_.Count
                                      DynamicCalls = [long]@($_.Group | Where-Object { $_.UriKind -eq 'Dynamic' }).Count
                                      Environments = (@($_.Group | Select-Object -ExpandProperty Environment -Unique) -join '; ') } } | Sort-Object Flows -Descending
               Show-PPMResults -Rows @($byHost) -Title 'HTTP hosts (outbound)'
               $n = 1; $lines = @('# DRAFT endpoint filtering rules - DLP policy > HTTP > Configure connector > Connector endpoints', '# Order  Behavior  Endpoint')
               foreach ($h in ($byHost | Where-Object { $_.Host -and $_.Host -notmatch '^\(' })) { $lines += ('{0,-6} Allow     {1}/*' -f $n, $h.Host); $n++ }
               $lines += ('{0,-6} Deny      *' -f $n)
               $global:PPM.UI['TxtDetail'].Text = ($lines -join "`r`n") + "`r`n`r`n# Dynamic URLs (expressions / environment variables) are not evaluated by endpoint filtering - review them manually."
           } },
        @{ Title = 'Export definitions (JSON)'; RequiresSelection = $true
           Run = { param($sel, $envs)
               $folder = Select-PPMFolder 'Folder for flow definition JSON files'
               if (-not $folder) { return }
               foreach ($f in $sel) {
                   $def = Get-PPMFlowDefinition $f.__envId $f.FlowId
                   $name = ("{0}_{1}_{2}.json" -f $f.Environment, $f.Name, $f.FlowId) -replace '[\\/:*?"<>|]', '_'
                   $def | ConvertTo-Json -Depth 100 | Set-Content -Path (Join-Path $folder $name) -Encoding UTF8
               }
               Write-PPMLog ("Saved {0} definitions to {1}" -f $sel.Count, $folder)
           } },
        @{ Title = 'Turn off selected flows'; RequiresSelection = $true; ToolTip = 'Disable-AdminFlow - asks for confirmation'
           Run = { param($sel, $envs)
               $list = ($sel | Select-Object -First 15 | ForEach-Object { " - $($_.Name) ($($_.Environment))" }) -join "`n"
               if (-not (Confirm-PPM ("Turn OFF {0} flow(s)?`n{1}" -f $sel.Count, $list) 'Turn off flows')) { return }
               foreach ($f in $sel) {
                   try { Disable-AdminFlow -EnvironmentName $f.__envId -FlowName $f.FlowId | Out-Null; $f.Enabled = $false; Write-PPMLog "Turned off: $($f.Name) [$($f.FlowId)] in $($f.Environment)" 'Warning' }
                   catch { Write-PPMLog "Failed to turn off $($f.Name): $($_.Exception.Message)" 'Error' }
               }
               Show-PPMRows -Rows $global:PPM.Rows -Title $global:PPM.CurrentView.Title
           } }
    )
}
