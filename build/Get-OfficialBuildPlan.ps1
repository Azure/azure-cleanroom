[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Import-Module powershell-yaml
$Root = Split-Path $PSScriptRoot -Parent
$Workflow = Get-Content "$Root/.github/workflows/official_build.yml" -Raw | ConvertFrom-Yaml
$Groups = $Workflow.on.workflow_call.inputs.'build-type'.default.Split(',').Trim()
$Outputs = [ordered]@{}

function Add-BuildOutput {
    param([hashtable]$Output)

    $Name = $Output.name
    if ($Outputs.Contains($Name)) {
        if (($Outputs[$Name] | ConvertTo-Json -Compress) -ne ($Output | ConvertTo-Json -Compress)) {
            throw "Conflicting official build definitions for $Name."
        }
        return
    }

    $Outputs[$Name] = $Output
}

function Add-ActionOutputs {
    param([string]$ActionPath)

    $Action = Get-Content "$Root/$ActionPath/action.yml" -Raw | ConvertFrom-Yaml
    switch (Split-Path $ActionPath -Leaf) {
        'build-cgs-js-app' {
            Add-BuildOutput @{ name = 'cgs-js-app'; kind = 'cgs'; path = ''; dockerfile = '' }
            return
        }
        'build-cgs-constitution' {
            Add-BuildOutput @{ name = 'cgs-constitution'; kind = 'constitution'; path = '';
                dockerfile = '' }
            return
        }
        'build-azcli' {
            Add-BuildOutput @{ name = 'cleanroom-cli'; kind = 'cli'; path = ''; dockerfile = '' }
            return
        }
    }

    foreach ($Step in $Action.runs.steps) {
        switch ($Step.uses) {
            './.github/actions/build-container-and-artefacts' {
                if ($Step.with.'build-args') {
                    throw "Build arguments need explicit support for $($Step.with.name)."
                }
                $Context = $Step.with.context.Replace('${{ github.workspace }}', '.')
                Add-BuildOutput @{ name = $Step.with.name; kind = 'container'; path = $Context;
                    dockerfile = $Step.with.dockerfile }
            }
            './.github/actions/build-helm-chart-and-artefacts' {
                $ChartPath = $Step.with.path.Replace('${{ github.workspace }}', '.')
                Add-BuildOutput @{ name = "$($Step.with.name)-helm"; kind = 'helm';
                    path = $ChartPath; dockerfile = '' }
            }
            default {
                throw "Unsupported official build step in ${ActionPath}: $($Step | ConvertTo-Json)."
            }
        }
    }
}

foreach ($Step in $Workflow.jobs.build.steps) {
    if ($Step.uses -notlike './.github/actions/build-*') {
        continue
    }
    if ($Step.if) {
        $Match = [regex]::Match($Step.if, "contains\(inputs\.build-type, '([^']+)'\)")
        if (-not $Match.Success) {
            throw "Unsupported official build condition: $($Step.if)"
        }
        if ($Match.Groups[1].Value -notin $Groups) {
            continue
        }
    }
    Add-ActionOutputs $Step.uses
}

if ($Outputs.Count -eq 0) {
    throw 'The official build plan contains no outputs.'
}

# Map each output to the repository path the official release publishes it under
# (<registry>/<env>/azurecleanroom/<path>, mcr.microsoft.com/azurecleanroom/<path>), read from
# the release actions so the handoff keeps the same layout. Every output must map exactly once.
$ReleasePaths = @{}
function Add-ReleasePath {
    param([string]$Name, [string]$Path)
    if ($ReleasePaths.Contains($Name) -and $ReleasePaths[$Name] -ne $Path) {
        throw "Conflicting release paths for ${Name}: $($ReleasePaths[$Name]) and $Path."
    }
    $ReleasePaths[$Name] = $Path
}
foreach ($Action in Get-ChildItem "$Root/.github/actions" -Directory -Filter 'release-*') {
    $Definition = Get-Content "$($Action.FullName)/action.yml" -Raw | ConvertFrom-Yaml
    foreach ($Step in $Definition.runs.steps) {
        if ($Step.uses -in './.github/actions/release-container', './.github/actions/release-helm-chart') {
            Add-ReleasePath $Step.with.'artefact-name' $Step.with.name
        }
        elseif ($Step.run -match 'oras push [^\r\n]*?/azurecleanroom/([a-z0-9/._-]+):') {
            $Path = $Matches[1]
            $Name = @{ 'cgs-js-app' = 'cgs-js-app'; 'cgs-constitution' = 'cgs-constitution';
                'cli/cleanroom-whl' = 'cleanroom-cli' }[$Path]
            if ($Name) { Add-ReleasePath $Name $Path }
        }
    }
}
foreach ($Output in $Outputs.Values) {
    $Path = $ReleasePaths[$Output.name]
    if (-not $Path -or $Path -notmatch '^[a-z0-9]+([._/-][a-z0-9]+)*$') {
        throw "No valid official release path for output $($Output.name)."
    }
    $Output.release_path = $Path
}

@{ include = @($Outputs.Values) } | ConvertTo-Json -Depth 10 -Compress
