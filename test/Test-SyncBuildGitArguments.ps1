# Exercise the actual wrapper definitions without touching any Git repository.
param([string]$Repo = (Get-Location).Path)
$ErrorActionPreference = 'Stop'
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $Repo 'SyncBuildPSReadLine.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
foreach ($name in 'Get-GitScalar','Get-GitLines','Invoke-Git') {
    $definition = $ast.Find({ param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
    }, $true)
    if (!$definition) { throw "Missing wrapper $name" }
    . ([scriptblock]::Create($definition.Extent.Text))
}
$RepoDir = 'test-only'
$script:received = @()
function git {
    $script:received = @($args)
    $global:LASTEXITCODE = 0
    'mock-result'
}
function Write-SyncLog { param($Message) }
function Assert-Arguments([string[]]$Expected) {
    if (($script:received -join [char]0) -cne ((@('-C', $RepoDir) + $Expected) -join [char]0)) {
        throw "Unexpected Git arguments: $($script:received -join ' | ')"
    }
}
$tree = 'tree'
$parent = 'parent'
$message = 'LOCAL: PSReadLine customizations'
$head = 'dev'
$expected = @('commit-tree', $tree, '-p', $parent, '-m', $message, '-m', "Promoted-Dev: $head")
$result = Get-GitScalar -Arguments @('commit-tree', $tree, '-p', $parent, '-m', $message, '-m', "Promoted-Dev: $head")
if ($result -cne 'mock-result') { throw 'Unexpected scalar result' }
Assert-Arguments $expected
$null = Get-GitScalar -Arguments @('rev-list', '--parents', '-n', '1', 'stable')
Assert-Arguments @('rev-list', '--parents', '-n', '1', 'stable')
$null = Get-GitLines -Arguments @('log', '-1', '--format=%s', 'stable')
Assert-Arguments @('log', '-1', '--format=%s', 'stable')
Invoke-Git -Arguments @('commit', '-m', $message)
Assert-Arguments @('commit', '-m', $message)
'Passed Git wrapper short-option argument tests (mocked Git; no repository writes).'
