# tools/ps-case-check.ps1 <files>: PowerShell variable names ignore case, so $Make and $make are one variable. Fails
# when a script spells one variable two ways (that overwrote the SMBIOS model and the GUI's script path once).
param([string[]]$Files)
$bad = 0
foreach ($f in $Files) {
    $e = $null; $ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $f), [ref]$null, [ref]$e)
    $names = $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.VariableExpressionAst] }, $true) |
             Where-Object { $_.VariablePath.DriveName -ne 'env' } |
             ForEach-Object { ($_.VariablePath.UserPath -replace '^(script|global|local|private):', '') } |
             Where-Object { $_ -and $_ -notmatch '^(_|args|true|false|null|PSScriptRoot|PSItem|Matches|LASTEXITCODE|input|this|env)$' }
    $names | Group-Object { $_.ToLowerInvariant() } | ForEach-Object {
        $spell = @($_.Group | Sort-Object -Unique -CaseSensitive)
        $distinct = @($spell | Group-Object -CaseSensitive -NoElement | ForEach-Object Name)
        if ($distinct.Count -gt 1) { Write-Host "$f : one variable, several spellings: $($distinct -join ', ')"; $script:bad++ }
    }
}
exit $bad
