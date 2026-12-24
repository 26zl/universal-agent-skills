$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) "uas-test-$PID-$(Get-Random)"
$env:UAS_HOME = Join-Path $TempRoot "home"
$env:UAS_STATE_HOME = Join-Path $TempRoot "state"

function Assert-True([bool]$Value, [string]$Message) {
    if (-not $Value) { throw "Test failure: $Message" }
}

try {
    New-Item -ItemType Directory -Path $env:UAS_HOME -Force | Out-Null
    & (Join-Path $Root "install.ps1") -Mode copy -Agents codex,claude,opencode
    Assert-True (Test-Path (Join-Path $env:UAS_HOME ".agents/skills/coding-style/SKILL.md")) "Codex copy missing"
    Assert-True (Test-Path (Join-Path $env:UAS_HOME ".agents/skills/surgical-implementation/SKILL.md")) "Surgical implementation copy missing"
    Assert-True (Test-Path (Join-Path $env:UAS_HOME ".claude/skills/coding-style/SKILL.md")) "Claude copy missing"
    Assert-True (Test-Path (Join-Path $env:UAS_HOME ".config/opencode/skills/coding-style/SKILL.md")) "OpenCode copy missing"
    Assert-True (-not (Test-Path (Join-Path $env:UAS_HOME ".agents/skills/security-audit"))) "Generated skill installed without -AllSkills"

    & (Join-Path $Root "install.ps1") -Mode copy -Agents codex -AllSkills
    Assert-True (Test-Path (Join-Path $env:UAS_HOME ".agents/skills/security-audit/SKILL.md")) "-AllSkills did not install a generated skill"
    & (Join-Path $Root "install.ps1") -Uninstall -Agents codex -Skill security-audit
    Assert-True (-not (Test-Path (Join-Path $env:UAS_HOME ".agents/skills/security-audit"))) "Generated skill uninstall failed"

    & (Join-Path $Root "install.ps1") -Mode copy -Agents codex,claude,opencode
    $statePath = Join-Path $env:UAS_STATE_HOME "installed.json"
    $stateBefore = Get-Content -LiteralPath $statePath -Raw
    $dryUninstallOutput = @(& (Join-Path $Root "install.ps1") -DryRun -Uninstall `
        -Agents codex,claude,opencode)
    Assert-True ((Get-Content -LiteralPath $statePath -Raw) -eq $stateBefore) "Dry-run uninstall changed installer state"
    Assert-True (Test-Path (Join-Path $env:UAS_HOME ".agents/skills/coding-style")) "Dry-run uninstall removed a target"
    Assert-True (-not (($dryUninstallOutput -join "`n") -match "(?m)^removed \[")) "Dry-run uninstall reported completed removal"
    & (Join-Path $Root "install.ps1") -Uninstall -Agents codex,claude,opencode
    Assert-True (-not (Test-Path (Join-Path $env:UAS_HOME ".agents/skills/coding-style"))) "Codex uninstall failed"
    Assert-True (-not (Test-Path (Join-Path $env:UAS_HOME ".agents/skills/surgical-implementation"))) "Surgical implementation uninstall failed"

    & (Join-Path $Root "install.ps1") -Mode copy -Agents copilot -Skill simplify-code
    Assert-True (Test-Path (Join-Path $env:UAS_HOME ".agents/skills/simplify-code/SKILL.md")) "Copilot alias copy missing"
    & (Join-Path $Root "install.ps1") -Uninstall -Agents copilot -Skill simplify-code
    Assert-True (-not (Test-Path (Join-Path $env:UAS_HOME ".agents/skills/simplify-code"))) "Copilot alias uninstall failed"

    $conflictTarget = Join-Path $env:UAS_HOME ".agents/skills/coding-style"
    & (Join-Path $Root "install.ps1") -Mode copy -Agents codex -Skill coding-style
    $marker = Join-Path $conflictTarget ".uas-managed"
    @("managed-by=universal-agent-skills", "source=$(Join-Path $TempRoot 'foreign-source')") |
        Set-Content -LiteralPath $marker -Encoding UTF8
    & (Join-Path $Root "install.ps1") -Uninstall -Agents codex -Skill coding-style 3>$null
    Assert-True (Test-Path (Join-Path $conflictTarget "SKILL.md")) "Uninstall removed a copy owned by another source"
    @("managed-by=universal-agent-skills", "source=$(Join-Path $Root 'skills/coding-style')") |
        Set-Content -LiteralPath $marker -Encoding UTF8
    & (Join-Path $Root "install.ps1") -Uninstall -Agents codex -Skill coding-style

    New-Item -ItemType Directory -Path $conflictTarget -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $conflictTarget "owner.txt") -Value "unmanaged"
    $conflictRejected = $false
    try {
        & (Join-Path $Root "install.ps1") -Mode copy -Agents codex -Skill coding-style
    } catch {
        $conflictRejected = $true
    }
    Assert-True $conflictRejected "Unmanaged conflict should fail without -Force"
    & (Join-Path $Root "install.ps1") -Mode copy -Agents codex -Skill coding-style -Force
    $backups = @(Get-ChildItem -LiteralPath (Join-Path $env:UAS_HOME ".agents/skills") -Filter "coding-style.uas-backup-*")
    Assert-True ($backups.Count -ge 1) "Backup missing after -Force"
    & (Join-Path $Root "install.ps1") -Uninstall -Agents codex -Skill coding-style
    Assert-True (-not (Test-Path $conflictTarget)) "Forced install uninstall failed"

    & (Join-Path $Root "install.ps1") -Mode copy -Agents codex -Skill coding-style
    Set-Item -Path Function:Copy-Item -Value { throw "simulated copy failure" }
    $refreshFailed = $false
    try {
        & (Join-Path $Root "install.ps1") -Mode copy -Agents codex -Skill coding-style
    } catch {
        $refreshFailed = $true
    } finally {
        Remove-Item Function:Copy-Item
    }
    Assert-True $refreshFailed "Copy refresh should fail when staging fails"
    Assert-True (Test-Path (Join-Path $conflictTarget "SKILL.md")) "Failed copy refresh removed the working installation"
    $staging = @(Get-ChildItem -LiteralPath (Split-Path -Parent $conflictTarget) -Filter ".coding-style.uas-tmp.*" -Force)
    Assert-True ($staging.Count -eq 0) "Failed copy refresh left a staging directory"

    Set-Item -Path Function:Move-Item -Value {
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][string]$LiteralPath,
            [Parameter(Mandatory)][string]$Destination,
            [switch]$Force
        )
        if ($LiteralPath -like "*.uas-tmp.*") {
            throw "simulated activation failure"
        }
        Microsoft.PowerShell.Management\Move-Item @PSBoundParameters
    }
    $activationFailed = $false
    try {
        & (Join-Path $Root "install.ps1") -Mode copy -Agents codex -Skill coding-style
    } catch {
        $activationFailed = $true
    } finally {
        Remove-Item Function:Move-Item
    }
    Assert-True $activationFailed "Copy refresh should fail when activation fails"
    Assert-True (Test-Path (Join-Path $conflictTarget "SKILL.md")) "Activation failure removed the managed target"
    $rollbackPaths = @(Get-ChildItem -LiteralPath (Split-Path -Parent $conflictTarget) `
        -Filter ".coding-style.uas-old.*" -Force)
    Assert-True ($rollbackPaths.Count -eq 0) "Activation failure left a rollback directory"

    Remove-Item -LiteralPath $conflictTarget -Recurse -Force
    New-Item -ItemType Directory -Path $conflictTarget -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $conflictTarget "owner.txt") -Value "unmanaged"
    Set-Item -Path Function:Move-Item -Value {
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)][string]$LiteralPath,
            [Parameter(Mandatory)][string]$Destination,
            [switch]$Force
        )
        if ($LiteralPath -like "*.uas-tmp.*") {
            throw "simulated activation failure"
        }
        Microsoft.PowerShell.Management\Move-Item @PSBoundParameters
    }
    $forcedActivationFailed = $false
    try {
        & (Join-Path $Root "install.ps1") -Mode copy -Agents codex -Skill coding-style -Force
    } catch {
        $forcedActivationFailed = $true
    } finally {
        Remove-Item Function:Move-Item
    }
    Assert-True $forcedActivationFailed "Forced copy should fail when activation fails"
    Assert-True (Test-Path (Join-Path $conflictTarget "owner.txt")) "Activation failure did not restore unmanaged target"

    Remove-Item -LiteralPath $conflictTarget -Recurse -Force
    New-Item -ItemType Directory -Path $conflictTarget -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $conflictTarget "notes.txt") -Value "user-content"
    & (Join-Path $Root "install.ps1") -Uninstall -Agents codex -Skill coding-style 3>$null
    Assert-True (Test-Path (Join-Path $conflictTarget "notes.txt")) "Uninstall removed an unmanaged replacement"
    Remove-Item -LiteralPath $conflictTarget -Recurse -Force

    if (-not $IsWindows) {
        & (Join-Path $Root "install.ps1") -Mode link -Agents claude -Skill coding-style
        $linkItem = Get-Item -LiteralPath (Join-Path $env:UAS_HOME ".claude/skills/coding-style") -Force
        Assert-True ([bool]$linkItem.LinkType) "Expected a symbolic link"
        & (Join-Path $Root "install.ps1") -Uninstall -Agents claude -Skill coding-style
        Assert-True (-not (Test-Path (Join-Path $env:UAS_HOME ".claude/skills/coding-style"))) "Link uninstall failed"
    }

    $pluginCache = Join-Path $env:UAS_HOME ".claude/plugins/cache/universal-agent-skills"
    New-Item -ItemType Directory -Path $pluginCache -Force | Out-Null
    $duplicateWarnings = @()
    & (Join-Path $Root "install.ps1") -Mode copy -Agents codex -Skill coding-style -WarningVariable duplicateWarnings 3>$null
    Assert-True ([bool]($duplicateWarnings -match "native plugin also installed")) "Native plugin duplicate was not reported"
    New-Item -ItemType File -Path (Join-Path $pluginCache ".orphaned_at") -Force | Out-Null
    $orphanedWarnings = @()
    & (Join-Path $Root "install.ps1") -Mode copy -Agents codex -Skill coding-style -WarningVariable orphanedWarnings 3>$null
    Assert-True (-not ($orphanedWarnings -match "native plugin also installed")) "Orphaned plugin cache was reported as a duplicate"
    Remove-Item -LiteralPath (Join-Path $pluginCache ".orphaned_at") -Force
    $replacedVersion = Join-Path $pluginCache "universal-agent-skills/1.0.0"
    $liveVersion = Join-Path $pluginCache "universal-agent-skills/1.1.0"
    New-Item -ItemType Directory -Path $replacedVersion, $liveVersion -Force | Out-Null
    New-Item -ItemType File -Path (Join-Path $replacedVersion ".orphaned_at") -Force | Out-Null
    $updatedWarnings = @()
    & (Join-Path $Root "install.ps1") -Mode copy -Agents codex -Skill coding-style -WarningVariable updatedWarnings 3>$null
    Assert-True ([bool]($updatedWarnings -match "native plugin also installed")) "Live plugin version beside an orphaned one was not reported"
    New-Item -ItemType File -Path (Join-Path $liveVersion ".orphaned_at") -Force | Out-Null
    $uninstalledWarnings = @()
    & (Join-Path $Root "install.ps1") -Mode copy -Agents codex -Skill coding-style -WarningVariable uninstalledWarnings 3>$null
    Assert-True (-not ($uninstalledWarnings -match "native plugin also installed")) "Plugin cache holding only orphaned versions was reported as a duplicate"
    Remove-Item -LiteralPath (Join-Path $env:UAS_HOME ".claude/plugins") -Recurse -Force
    & (Join-Path $Root "install.ps1") -Uninstall -Agents codex -Skill coding-style

    $project = Join-Path $TempRoot "project"
    New-Item -ItemType Directory -Path $project -Force | Out-Null
    & (Join-Path $Root "install.ps1") -Mode copy -Scope project -ProjectDir $project -Agents claude
    Assert-True (Test-Path (Join-Path $project ".claude/skills/verify-changes/SKILL.md")) "Project copy missing"
    & (Join-Path $Root "install.ps1") -Uninstall -Scope project -ProjectDir $project -Agents claude
    Assert-True (-not (Test-Path (Join-Path $project ".claude/skills/verify-changes"))) "Project uninstall failed"

    $otherProject = Join-Path $TempRoot "other-project"
    $nestedProject = Join-Path $project "nested"
    foreach ($projectDir in @($project, $otherProject, $nestedProject)) {
        New-Item -ItemType Directory -Path $projectDir -Force | Out-Null
        & (Join-Path $Root "install.ps1") -Mode copy -Scope project -ProjectDir $projectDir -Agents claude -Skill verify-changes
    }
    $projectWarnings = @()
    & (Join-Path $Root "install.ps1") -Uninstall -Scope project -ProjectDir $project -Agents claude -WarningVariable projectWarnings 3>$null
    Assert-True (-not (Test-Path (Join-Path $project ".claude/skills/verify-changes"))) "Project uninstall failed beside other projects"
    Assert-True (Test-Path (Join-Path $otherProject ".claude/skills/verify-changes/SKILL.md")) "Project uninstall removed another project's installation"
    Assert-True (-not ($projectWarnings -match "other-project")) "Project uninstall warned about another project's record"
    Assert-True ([bool]($projectWarnings -match "nested")) "Project uninstall did not report a record below its own directory"
    & (Join-Path $Root "install.ps1") -Uninstall -Scope project -ProjectDir $otherProject -Agents claude
    & (Join-Path $Root "install.ps1") -Uninstall -Scope project -ProjectDir $nestedProject -Agents claude
    Assert-True (-not (Test-Path (Join-Path $otherProject ".claude/skills/verify-changes"))) "Second project uninstall failed"
    Assert-True (-not (Test-Path (Join-Path $nestedProject ".claude/skills/verify-changes"))) "Nested project uninstall failed"

    $missingProject = Join-Path $TempRoot "missing-project"
    $missingProjectRejected = $false
    try {
        & (Join-Path $Root "install.ps1") -DryRun -Mode copy -Scope project -ProjectDir $missingProject -Agents claude
    } catch {
        $missingProjectRejected = $true
    }
    Assert-True $missingProjectRejected "PowerShell accepted a missing project directory"

    $dryHome = Join-Path $TempRoot "dry-home"
    $env:UAS_HOME = $dryHome
    & (Join-Path $Root "install.ps1") -DryRun -Agents all
    Assert-True (-not (Test-Path $dryHome)) "Dry-run wrote to disk"
    & (Join-Path $Root "install.ps1") -WhatIf -Agents all
    Assert-True (-not (Test-Path $dryHome)) "-WhatIf wrote to disk"

    $manifest = Get-Content -LiteralPath (Join-Path $Root ".claude-plugin/plugin.json") -Raw | ConvertFrom-Json
    $expectedVersion = "universal-agent-skills $($manifest.version)"
    Assert-True ((& (Join-Path $Root "install.ps1") -Version) -eq $expectedVersion) "install.ps1 -Version does not report the manifest version"
    Assert-True ((& (Join-Path $Root "bootstrap.ps1") -Version) -eq $expectedVersion) "bootstrap.ps1 -Version does not report the checkout version"

    $bootstrapHome = Join-Path $TempRoot "bootstrap-home"
    $env:UAS_HOME = $bootstrapHome
    & (Join-Path $Root "bootstrap.ps1") -DryRun -Agents all
    Assert-True (-not (Test-Path $bootstrapHome)) "Bootstrap dry-run wrote to disk"
    $unsafeRefRejected = $false
    try {
        & (Join-Path $Root "bootstrap.ps1") -DryRun -Repo "https://github.com/example/repository.git" -Ref "-unsafe"
    } catch {
        $unsafeRefRejected = $true
    }
    Assert-True $unsafeRefRejected "Bootstrap accepted an option-like Git ref"
    $credentialUrlRejected = $false
    try {
        & (Join-Path $Root "bootstrap.ps1") -DryRun `
            -Repo "https://user:dummy@example.com/repository.git"
    } catch {
        $credentialUrlRejected = $true
    }
    Assert-True $credentialUrlRejected "Bootstrap accepted credentials in an HTTPS repository URL"
    $malformedCredentialUrlRejected = $false
    try {
        & (Join-Path $Root "bootstrap.ps1") -DryRun `
            -Repo "https://user:dummy@/repository.git"
    } catch {
        $malformedCredentialUrlRejected = $true
    }
    Assert-True $malformedCredentialUrlRejected "Bootstrap accepted malformed HTTPS userinfo"

    $dryCheckout = Join-Path $TempRoot "dry-checkout"
    $drySentinel = Join-Path $TempRoot "dry-checkout-executed"
    New-Item -ItemType Directory -Path $dryCheckout | Out-Null
    Set-Content -LiteralPath (Join-Path $dryCheckout "install.ps1") -Value @'
Set-Content -LiteralPath $env:UAS_DRY_RUN_SENTINEL -Value "executed"
'@
    $env:UAS_DRY_RUN_SENTINEL = $drySentinel
    & (Join-Path $Root "bootstrap.ps1") -DryRun `
        -Repo "https://github.com/example/repository.git" -InstallDir $dryCheckout
    Assert-True (-not (Test-Path $drySentinel)) "Remote dry-run executed an existing checkout"
    Remove-Item Env:UAS_DRY_RUN_SENTINEL

    if ($IsWindows) {
        $fakeClaude = Join-Path $TempRoot "fake-claude.cmd"
        Set-Content -LiteralPath $fakeClaude -Value "@echo off`r`necho []`r`n"
    } else {
        $fakeClaude = Join-Path $TempRoot "fake-claude"
        Set-Content -LiteralPath $fakeClaude -Value "#!/bin/sh`nprintf '%s\n' '[]'`n"
        & chmod +x $fakeClaude
    }
    $env:UAS_CLAUDE_COMMAND = $fakeClaude
    if ($IsWindows) {
        $fakeCodex = Join-Path $TempRoot "fake-codex.cmd"
        $fakeCodexContent = @'
@echo off
if "%*"=="plugin marketplace list --json" echo {"marketplaces":[]}
if "%*"=="plugin list --available --json" echo {"installed":[],"available":[]}
if "%*"=="mcp list --json" echo []
'@
        Set-Content -LiteralPath $fakeCodex -Value $fakeCodexContent
        $fakeText = Join-Path $TempRoot "fake-text.cmd"
        Set-Content -LiteralPath $fakeText -Value @'
@echo off
if "%*"=="mcp list --json" echo {"mcpServers":{}}
'@
    } else {
        $fakeCodex = Join-Path $TempRoot "fake-codex"
        $fakeCodexContent = @'
#!/bin/sh
case "$*" in
  "plugin marketplace list --json") printf '%s\n' '{"marketplaces":[]}' ;;
  "plugin list --available --json") printf '%s\n' '{"installed":[],"available":[]}' ;;
  "mcp list --json") printf '%s\n' '[]' ;;
esac
'@
        Set-Content -LiteralPath $fakeCodex -Value $fakeCodexContent
        & chmod +x $fakeCodex
        $fakeText = Join-Path $TempRoot "fake-text"
        Set-Content -LiteralPath $fakeText -Value @'
#!/bin/sh
case "$*" in
  "mcp list --json") printf '%s\n' '{"mcpServers":{}}' ;;
esac
'@
        & chmod +x $fakeText
    }
    $env:UAS_CODEX_COMMAND = $fakeCodex
    $env:UAS_COPILOT_COMMAND = $fakeText
    $env:UAS_OPENCODE_COMMAND = $fakeText
    $env:UAS_CODE_COMMAND = $fakeText
    $stackOutput = @(& (Join-Path $Root "bootstrap.ps1") -DryRun -Agents all -WithAgentStack)
    Assert-True (($stackOutput -join "`n") -match "audit complete; no changes were made") "Bootstrap did not run the agent stack audit"
    Assert-True (-not (Test-Path $bootstrapHome)) "Agent stack dry-run wrote to the test home"

    $raceHome = Join-Path $TempRoot "race-home"
    $env:UAS_HOME = $raceHome
    $env:UAS_STATE_HOME = Join-Path $TempRoot "race-state"
    $shell = (Get-Process -Id $PID).Path
    $runs = 1..4 | ForEach-Object {
        Start-Process -FilePath $shell -PassThru -NoNewWindow -ArgumentList @(
            "-NoProfile", "-File", (Join-Path $Root "install.ps1"), "-Mode", "copy",
            "-Agents", "codex,claude,opencode", "-AllSkills")
    }
    $runs | Wait-Process
    $raceState = @(Get-Content -LiteralPath (Join-Path $env:UAS_STATE_HOME "installed.json") -Raw | ConvertFrom-Json)
    $skillCount = @(Get-ChildItem -LiteralPath (Join-Path $Root "skills") -Directory).Count
    Assert-True ($raceState.Count -eq 3 * $skillCount) "Concurrent installs lost state records"
    $env:UAS_HOME = Join-Path $TempRoot "home"
    $env:UAS_STATE_HOME = Join-Path $TempRoot "state"

    Write-Output "PowerShell installer tests passed."
} finally {
    Remove-Item Env:UAS_CLAUDE_COMMAND -ErrorAction SilentlyContinue
    Remove-Item Env:UAS_CODEX_COMMAND -ErrorAction SilentlyContinue
    Remove-Item Env:UAS_COPILOT_COMMAND -ErrorAction SilentlyContinue
    Remove-Item Env:UAS_OPENCODE_COMMAND -ErrorAction SilentlyContinue
    Remove-Item Env:UAS_CODE_COMMAND -ErrorAction SilentlyContinue
    Remove-Item Env:UAS_HOME -ErrorAction SilentlyContinue
    Remove-Item Env:UAS_STATE_HOME -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $TempRoot) { Remove-Item -LiteralPath $TempRoot -Recurse -Force }
}
