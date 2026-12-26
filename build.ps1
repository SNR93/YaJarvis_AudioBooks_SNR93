$ErrorActionPreference = 'Stop'
$pluginRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$moduleNames = @(
    'src\00_shared.lua',
    'src\10_http.lua',
    'src\20_aknigi.lua',
    'src\25_aknigame.lua',
    'src\30_knigavuhe.lua',
    'src\40_playback.lua',
    'src\50_plugin.lua'
)
$encoding = [Text.UTF8Encoding]::new($false)
$parts = @('-- Generated from src modules by build.ps1.')
foreach ($moduleName in $moduleNames) {
    $modulePath = Join-Path $pluginRoot $moduleName
    if (-not (Test-Path -LiteralPath $modulePath -PathType Leaf)) {
        throw "Missing plugin module: $moduleName"
    }
    $parts += [IO.File]::ReadAllText($modulePath, $encoding)
}
$bundle = [string]::Join("`r`n", $parts) + "`r`n"
[IO.File]::WriteAllText((Join-Path $pluginRoot 'main.lua'), $bundle, $encoding)
Write-Output "Built main.lua from $($moduleNames.Count) modules."
