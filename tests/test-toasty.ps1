# test-toasty.ps1 - Toasty test runner
# Usage: .\tests\test-toasty.ps1 [-ExePath .\build\Release\toasty.exe]

param(
    [string]$ExePath = ".\build\Release\toasty.exe"
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $ExePath)) {
    Write-Error "toasty.exe not found at '$ExePath'. Build first."
    exit 1
}

$ExePath = (Resolve-Path $ExePath).Path

# Test framework
$script:passed = 0
$script:failed = 0
$script:errors = @()

function Assert-ExitCode {
    param([string]$Name, [int]$Expected, [int]$Actual)
    if ($Expected -ne $Actual) {
        $script:failed++
        $script:errors += "FAIL: $Name (expected exit code $Expected, got $Actual)"
        Write-Host "  FAIL: $Name (exit code $Actual != $Expected)" -ForegroundColor Red
        return $false
    }
    return $true
}

function Assert-OutputContains {
    param([string]$Name, [string]$Output, [string]$Expected)
    if ($Output -notmatch [regex]::Escape($Expected)) {
        $script:failed++
        $script:errors += "FAIL: $Name (output missing '$Expected')"
        Write-Host "  FAIL: $Name (missing '$Expected')" -ForegroundColor Red
        return $false
    }
    return $true
}

function Assert-OutputNotContains {
    param([string]$Name, [string]$Output, [string]$Expected)
    if ($Output -match [regex]::Escape($Expected)) {
        $script:failed++
        $script:errors += "FAIL: $Name (output should NOT contain '$Expected')"
        Write-Host "  FAIL: $Name (unexpected '$Expected')" -ForegroundColor Red
        return $false
    }
    return $true
}

function Assert-Condition {
    param([string]$Name, [bool]$Condition, [string]$Message)
    if (-not $Condition) {
        $script:failed++
        $script:errors += "FAIL: $Name ($Message)"
        Write-Host "  FAIL: $Name ($Message)" -ForegroundColor Red
        return $false
    }
    return $true
}

function Pass {
    param([string]$Name)
    $script:passed++
    Write-Host "  PASS: $Name" -ForegroundColor Green
}

function Run-Toasty {
    param(
        [string[]]$Arguments,
        [hashtable]$Env = @{},
        [string]$WorkingDirectory = ""
    )
    
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ExePath
    $psi.Arguments = ($Arguments | ForEach-Object { 
        if ($_ -match '\s') { "`"$_`"" } else { $_ }
    }) -join ' '
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true

    # Keep tests away from the developer's own Claude Code config
    $psi.EnvironmentVariables.Remove("CLAUDE_CONFIG_DIR")

    foreach ($key in $Env.Keys) {
        $psi.EnvironmentVariables[$key] = $Env[$key]
    }
    
    if ($WorkingDirectory) {
        $psi.WorkingDirectory = $WorkingDirectory
    }

    $proc = [System.Diagnostics.Process]::Start($psi)
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit(10000) # 10s timeout
    
    return @{
        ExitCode = $proc.ExitCode
        Stdout   = $stdout
        Stderr   = $stderr
        Output   = $stdout + $stderr
    }
}

# ============================================================
# Test Suite: Dry-run side effects
# ============================================================
Write-Host "`nDry-run Side Effect Tests" -ForegroundColor Cyan
Write-Host ("=" * 40)

function Get-ToastyUserState {
    $state = [ordered]@{}
    foreach ($path in @("HKCU:\Software\Classes\toasty", "HKCU:\Software\Toasty")) {
        if (Test-Path $path) {
            foreach ($key in @((Get-Item $path)) + @(Get-ChildItem $path -Recurse)) {
                $values = [ordered]@{}
                foreach ($name in ($key.GetValueNames() | Sort-Object)) {
                    $values[$name] = $key.GetValue($name)
                }
                $state[$key.Name] = $values
            }
        }
    }
    $shortcut = Join-Path ([Environment]::GetFolderPath("Programs", "DoNotVerify")) "Toasty.lnk"
    if (Test-Path $shortcut) {
        $state["shortcut"] = [Convert]::ToBase64String([IO.File]::ReadAllBytes($shortcut))
        $state["shortcutWriteTime"] = (Get-Item $shortcut).LastWriteTimeUtc.Ticks
    }
    return ($state | ConvertTo-Json -Compress -Depth 10)
}

$tempDir = Join-Path $env:TEMP ("toasty-test-" + [Guid]::NewGuid().ToString("N"))
try {
    New-Item -ItemType Directory -Path $tempDir | Out-Null
    $dryRunEnv = @{ USERPROFILE = $tempDir; TEMP = $tempDir; TMP = $tempDir }
    $cases = @(
        @{ Name = "message"; Args = @("Preview", "--app", "claude", "--dry-run"); Expected = "[dry-run] Toast XML:" },
        @{ Name = "register"; Args = @("--register", "--dry-run"); Expected = "[dry-run] Would register" },
        @{ Name = "focus"; Args = @("--focus", "--dry-run"); Expected = "[dry-run] Would focus" },
        @{ Name = "install"; Args = @("--install", "claude", "--dry-run"); Expected = "[dry-run] Install targets:" },
        @{ Name = "uninstall"; Args = @("--uninstall", "--dry-run"); Expected = "[dry-run] Would check and remove hooks" }
    )
    foreach ($case in $cases) {
        $before = Get-ToastyUserState
        $r = Run-Toasty -Arguments $case.Args -Env $dryRunEnv -WorkingDirectory $tempDir
        $after = Get-ToastyUserState
        if ((Assert-ExitCode "$($case.Name) dry-run exits 0" 0 $r.ExitCode) -and
            (Assert-OutputContains "$($case.Name) dry-run preview" $r.Stdout $case.Expected) -and
            (Assert-Condition "$($case.Name) dry-run user state" ($before -ceq $after) "registry or shortcut changed") -and
            (Assert-Condition "$($case.Name) dry-run files" (@(Get-ChildItem $tempDir -Force).Count -eq 0) "preview wrote files")) {
            Pass "$($case.Name) dry-run leaves user state unchanged"
        }
    }
}
finally {
    if (Test-Path $tempDir) {
        Remove-Item -Path $tempDir -Recurse -Force
    }
}

# ============================================================
# Test Suite: Arguments
# ============================================================
Write-Host "`nArgument Parsing Tests" -ForegroundColor Cyan
Write-Host ("=" * 40)

# --version
$r = Run-Toasty @("--version")
if ((Assert-ExitCode "--version exits 0" 0 $r.ExitCode) -and
    (Assert-OutputContains "--version output" $r.Stdout "toasty v")) {
    Pass "--version"
}

# -v (short form)
$r = Run-Toasty @("-v")
if ((Assert-ExitCode "-v exits 0" 0 $r.ExitCode) -and
    (Assert-OutputContains "-v output" $r.Stdout "toasty v")) {
    Pass "-v short form"
}

# --help
$r = Run-Toasty @("--help")
if ((Assert-ExitCode "--help exits 0" 0 $r.ExitCode) -and
    (Assert-OutputContains "--help has usage" $r.Stdout "Usage:") -and
    (Assert-OutputContains "--help has --dry-run" $r.Stdout "--dry-run")) {
    Pass "--help"
}

# -h (short form)
$r = Run-Toasty @("-h")
if ((Assert-ExitCode "-h exits 0" 0 $r.ExitCode) -and
    (Assert-OutputContains "-h has usage" $r.Stdout "Usage:")) {
    Pass "-h short form"
}

# No args shows usage (exit 0)
$r = Run-Toasty @()
if (Assert-ExitCode "no args exits 0" 0 $r.ExitCode) {
    Pass "no args shows usage"
}

# Missing message with options
$r = Run-Toasty @("--app", "claude", "--dry-run")
if (Assert-ExitCode "no message exits 1" 1 $r.ExitCode) {
    Pass "missing message error"
}

# Bad --app preset
$r = Run-Toasty @("test", "--app", "nonexistent", "--dry-run")
if ((Assert-ExitCode "bad app exits 1" 1 $r.ExitCode) -and
    (Assert-OutputContains "bad app error" $r.Output "Unknown app preset")) {
    Pass "bad --app preset"
}

# --title without argument
$r = Run-Toasty @("test", "--title")
if (Assert-ExitCode "--title no arg exits 1" 1 $r.ExitCode) {
    Pass "--title missing argument"
}

# ============================================================
# Test Suite: Presets (via --dry-run)
# ============================================================
Write-Host "`nPreset Tests" -ForegroundColor Cyan
Write-Host ("=" * 40)

$presets = @(
    @{ Name = "claude";  ExpectedTitle = "Claude" },
    @{ Name = "copilot"; ExpectedTitle = "GitHub Copilot" },
    @{ Name = "gemini";  ExpectedTitle = "Gemini" },
    @{ Name = "codex";   ExpectedTitle = "Codex" },
    @{ Name = "cursor";  ExpectedTitle = "Cursor" }
)

foreach ($preset in $presets) {
    $r = Run-Toasty @("Test message", "--app", $preset.Name, "--dry-run")
    if ((Assert-ExitCode "$($preset.Name) preset exits 0" 0 $r.ExitCode) -and
        (Assert-OutputContains "$($preset.Name) has title" $r.Stdout "[dry-run] Title: $($preset.ExpectedTitle)") -and
        (Assert-OutputContains "$($preset.Name) has message" $r.Stdout "[dry-run] Message: Test message") -and
        (Assert-OutputContains "$($preset.Name) has XML" $r.Stdout "Toast XML:") -and
        (Assert-OutputContains "$($preset.Name) has icon" $r.Stdout "[dry-run] Icon:")) {
        Pass "--app $($preset.Name)"
    }
}

# Custom title overrides preset
$r = Run-Toasty @("Test", "--app", "claude", "-t", "My Title", "--dry-run")
if ((Assert-ExitCode "custom title exits 0" 0 $r.ExitCode) -and
    (Assert-OutputContains "custom title" $r.Stdout "[dry-run] Title: My Title")) {
    Pass "custom title overrides preset"
}

# ============================================================
# Test Suite: Toast XML Validation
# ============================================================
Write-Host "`nToast XML Tests" -ForegroundColor Cyan
Write-Host ("=" * 40)

# Basic XML structure
$r = Run-Toasty @("Hello World", "--dry-run")
$xml = $r.Stdout
if ((Assert-OutputContains "has toast element" $xml "activationType=`"protocol`"") -and
    (Assert-OutputContains "has protocol launch" $xml "launch=`"toasty://focus`"") -and
    (Assert-OutputContains "has message text" $xml "<text>Hello World</text>") -and
    (Assert-OutputContains "has binding" $xml "template=`"ToastGeneric`"")) {
    Pass "toast XML structure"
}

# XML escaping
$r = Run-Toasty @("A & B <test>", "--dry-run")
if ((Assert-ExitCode "xml escape exits 0" 0 $r.ExitCode) -and
    (Assert-OutputContains "ampersand escaped" $r.Stdout "&amp;") -and
    (Assert-OutputContains "lt escaped" $r.Stdout "&lt;")) {
    Pass "XML special char escaping"
}

# Icon included in XML
$r = Run-Toasty @("test", "--app", "claude", "--dry-run")
if (Assert-OutputContains "icon in XML" $r.Stdout "appLogoOverride") {
    Pass "icon included in toast XML"
}

# ============================================================
# Test Suite: Install --dry-run
# ============================================================
Write-Host "`nInstall Tests" -ForegroundColor Cyan
Write-Host ("=" * 40)

# Install claude
$r = Run-Toasty @("--install", "claude", "--dry-run")
if ((Assert-ExitCode "install claude exits 0" 0 $r.ExitCode) -and
    (Assert-OutputContains "install claude target" $r.Stdout "Install targets: claude") -and
    (Assert-OutputContains "install claude path" $r.Stdout "settings.json") -and
    (Assert-OutputContains "install claude hook" $r.Stdout "Hook type: Stop") -and
    (Assert-OutputContains "install claude timeout" $r.Stdout "Hook timeout: 5 seconds")) {
    Pass "install claude --dry-run"
}

# Install claude config cases
$tempDir = Join-Path $env:TEMP ("toasty-test-" + [Guid]::NewGuid().ToString("N"))
try {
    New-Item -ItemType Directory -Path (Join-Path $tempDir ".claude") -Force | Out-Null
    $configPath = Join-Path $tempDir ".claude\settings.json"

    function Get-StopHooks {
        $settings = Get-Content -Raw $configPath | ConvertFrom-Json
        return @($settings.hooks.Stop | ForEach-Object { $_.hooks })
    }

    # Fresh install writes the timeout in seconds
    $r = Run-Toasty -Arguments @("--install", "claude") -Env @{ USERPROFILE = $tempDir }
    $toastyHooks = @(Get-StopHooks | Where-Object { $_.command -like "*toasty*" })
    if ((Assert-ExitCode "install claude fresh exits 0" 0 $r.ExitCode) -and
        (Assert-Condition "install claude fresh one hook" ($toastyHooks.Count -eq 1) "expected one toasty Stop hook") -and
        (Assert-Condition "install claude fresh timeout" ($toastyHooks[0].timeout -eq 5) "timeout should be 5 seconds, got $($toastyHooks[0].timeout)")) {
        Pass "install claude writes timeout in seconds"
    }

    # Re-install fixes toasty's 5000 timeout and leaves other hooks alone, including
    # one in the same group whose command contains "toasty" but is not toasty.exe
    [System.IO.File]::WriteAllText($configPath, @"
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"C:/tools/toasty.exe \"Task complete\" -t \"Claude Code\"","timeout":5000},{"type":"command","command":"C:/tools/my-toasty-logger.exe","timeout":5000}]},{"hooks":[{"type":"command","command":"other-tool.exe","timeout":5000}]}]}}
"@, [System.Text.UTF8Encoding]::new($false))
    $r = Run-Toasty -Arguments @("--install", "claude") -Env @{ USERPROFILE = $tempDir }
    $stopHooks = Get-StopHooks
    $toastyHooks = @($stopHooks | Where-Object { $_.command -like "C:/tools/toasty.exe *" })
    $loggerHooks = @($stopHooks | Where-Object { $_.command -eq "C:/tools/my-toasty-logger.exe" })
    $otherHooks = @($stopHooks | Where-Object { $_.command -eq "other-tool.exe" })
    if ((Assert-ExitCode "install claude fix exits 0" 0 $r.ExitCode) -and
        (Assert-Condition "install claude fix no duplicate" ($toastyHooks.Count -eq 1) "expected one toasty Stop hook, got $($toastyHooks.Count)") -and
        (Assert-Condition "install claude fix timeout" ($toastyHooks[0].timeout -eq 5) "5000 should become 5, got $($toastyHooks[0].timeout)") -and
        (Assert-Condition "install claude fix toasty-named hook" ($loggerHooks.Count -eq 1 -and $loggerHooks[0].timeout -eq 5000) "my-toasty-logger.exe should keep its timeout, got $($loggerHooks.timeout)") -and
        (Assert-Condition "install claude fix other hook" ($otherHooks.Count -eq 1 -and $otherHooks[0].timeout -eq 5000) "non-toasty hook should keep its timeout")) {
        Pass "install claude fixes a 5000 timeout on toasty's hook only"
    }

    foreach ($exeName in @("toasty-x64.exe", "toasty-arm64.exe")) {
        [System.IO.File]::WriteAllText($configPath, @"
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"C:/tools/$exeName \"Task complete\" -t \"Claude Code\"","timeout":5000},{"type":"command","command":"C:/custom/$exeName \"Task complete\" -t \"Claude Code\"","timeout":30},{"type":"command","command":"C:/tools/not-$exeName \"Task complete\" -t \"Claude Code\"","timeout":5000},{"type":"command","command":"C:/tools/$exeName \"Other task\" -t \"Claude Code\"","timeout":5000}]}]}}
"@, [System.Text.UTF8Encoding]::new($false))
        $r = Run-Toasty -Arguments @("--install", "claude") -Env @{ USERPROFILE = $tempDir }
        $stopHooks = @(Get-StopHooks)
        $releasedHooks = @($stopHooks | Where-Object { $_.command -eq "C:/tools/$exeName `"Task complete`" -t `"Claude Code`"" })
        $customHooks = @($stopHooks | Where-Object { $_.command -eq "C:/custom/$exeName `"Task complete`" -t `"Claude Code`"" })
        $lookalikeHooks = @($stopHooks | Where-Object { $_.command -eq "C:/tools/not-$exeName `"Task complete`" -t `"Claude Code`"" })
        $otherHooks = @($stopHooks | Where-Object { $_.command -eq "C:/tools/$exeName `"Other task`" -t `"Claude Code`"" })
        if ((Assert-ExitCode "install claude $exeName exits 0" 0 $r.ExitCode) -and
            (Assert-Condition "install claude $exeName no duplicate" ($stopHooks.Count -eq 4 -and $releasedHooks.Count -eq 1) "expected the existing hooks without duplicates") -and
            (Assert-Condition "install claude $exeName timeout" ($releasedHooks[0].timeout -eq 5) "5000 should become 5, got $($releasedHooks[0].timeout)") -and
            (Assert-Condition "install claude $exeName custom timeout" ($customHooks.Count -eq 1 -and $customHooks[0].timeout -eq 30) "custom timeout should stay at 30") -and
            (Assert-Condition "install claude $exeName lookalike" ($lookalikeHooks.Count -eq 1 -and $lookalikeHooks[0].timeout -eq 5000) "lookalike executable should keep its timeout") -and
            (Assert-Condition "install claude $exeName other arguments" ($otherHooks.Count -eq 1 -and $otherHooks[0].timeout -eq 5000) "other arguments should keep their timeout")) {
            Pass "install claude migrates $exeName without changing unrelated hooks"
        }
    }

    # Re-install keeps a timeout the user chose
    [System.IO.File]::WriteAllText($configPath, @"
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"C:/tools/toasty.exe \"Task complete\" -t \"Claude Code\"","timeout":30}]}]}}
"@, [System.Text.UTF8Encoding]::new($false))
    $before = Get-Content -Raw $configPath
    $r = Run-Toasty -Arguments @("--install", "claude") -Env @{ USERPROFILE = $tempDir }
    $after = Get-Content -Raw $configPath
    if ((Assert-ExitCode "install claude keep exits 0" 0 $r.ExitCode) -and
        (Assert-Condition "install claude keep unchanged" ($before -eq $after) "settings.json should be unchanged")) {
        Pass "install claude keeps a user-chosen timeout"
    }
}
finally {
    if (Test-Path $tempDir) {
        Remove-Item -Path $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Install gemini
$r = Run-Toasty @("--install", "gemini", "--dry-run")
if ((Assert-ExitCode "install gemini exits 0" 0 $r.ExitCode) -and
    (Assert-OutputContains "install gemini target" $r.Stdout "Install targets: gemini") -and
    (Assert-OutputContains "install gemini hook" $r.Stdout "Hook type: AfterAgent")) {
    Pass "install gemini --dry-run"
}

# Install copilot
$r = Run-Toasty @("--install", "copilot", "--dry-run")
if ((Assert-ExitCode "install copilot exits 0" 0 $r.ExitCode) -and
    (Assert-OutputContains "install copilot target" $r.Stdout "Install targets: copilot") -and
    (Assert-OutputContains "install copilot hook" $r.Stdout "Hook type: sessionEnd") -and
    (Assert-OutputContains "install copilot path" $r.Stdout "toasty.json")) {
    Pass "install copilot --dry-run"
}

# Install codex
$r = Run-Toasty @("--install", "codex", "--dry-run")
if ((Assert-ExitCode "install codex exits 0" 0 $r.ExitCode) -and
    (Assert-OutputContains "install codex target" $r.Stdout "Install targets: codex") -and
    (Assert-OutputContains "install codex path" $r.Stdout "config.toml") -and
    (Assert-OutputContains "install codex hook" $r.Stdout "Hook type: notify")) {
    Pass "install codex --dry-run"
}

# Install codex config mutation regression cases
$tempDir = Join-Path $env:TEMP ("toasty-test-" + [Guid]::NewGuid().ToString("N"))
try {
    New-Item -ItemType Directory -Path (Join-Path $tempDir ".codex") -Force | Out-Null
    $configPath = Join-Path $tempDir ".codex\config.toml"

    function Get-NotifyCount {
        param([string]$Config)
        return ([regex]::Matches($Config, "^\s*notify\s*=", [System.Text.RegularExpressions.RegexOptions]::Multiline)).Count
    }

    function Get-TomlTableIndex {
        param([string]$Config, [string]$TableName)
        $match = [regex]::Match($Config, "^\s*\[$([regex]::Escape($TableName))\]\s*(?:#.*)?$", [System.Text.RegularExpressions.RegexOptions]::Multiline)
        if ($match.Success) { return $match.Index }
        return -1
    }

    function Invoke-CodexInstallCase {
        param(
            [string]$Name,
            [string]$InitialConfig,
            [bool]$UseBom = $false,
            [scriptblock]$Validate
        )

        if ($UseBom) {
            $payload = [System.Text.Encoding]::UTF8.GetBytes($InitialConfig)
            [System.IO.File]::WriteAllBytes($configPath, ([byte[]](0xEF, 0xBB, 0xBF) + $payload))
        } else {
            [System.IO.File]::WriteAllText($configPath, $InitialConfig, [System.Text.UTF8Encoding]::new($false))
        }

        $r = Run-Toasty -Arguments @("--install", "codex") -Env @{ USERPROFILE = $tempDir }
        $config = Get-Content -Raw $configPath
        $bytes = [System.IO.File]::ReadAllBytes($configPath)

        if ((Assert-ExitCode "$Name exits 0" 0 $r.ExitCode) -and (& $Validate $config $bytes)) {
            Pass $Name
        }
    }

    Invoke-CodexInstallCase -Name "install codex writes top-level notify before [windows]" -InitialConfig @"
[windows]
sandbox = "unelevated"
"@ -Validate {
        param($config, $bytes)
        $notifyIndex = $config.IndexOf("notify = [")
        $windowsIndex = $config.IndexOf("[windows]")
        return (Assert-Condition "codex has notify before [windows]" ($notifyIndex -ge 0 -and $windowsIndex -ge 0 -and $notifyIndex -lt $windowsIndex) "notify should be before [windows]")
    }

    Invoke-CodexInstallCase -Name "install codex preserves UTF-8 BOM and top-level notify order" -InitialConfig @"
[windows]
sandbox = "unelevated"
"@ -UseBom $true -Validate {
        param($config, $bytes)
        $notifyIndex = $config.IndexOf("notify = [")
        $windowsIndex = $config.IndexOf("[windows]")
        return (Assert-Condition "codex preserves BOM" ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) "UTF-8 BOM should be preserved") -and
               (Assert-Condition "codex BOM notify order" ($notifyIndex -ge 0 -and $windowsIndex -ge 0 -and $notifyIndex -lt $windowsIndex) "notify should be before first table")
    }

    Invoke-CodexInstallCase -Name "install codex ignores comments that mention [section]" -InitialConfig @"
# comment mentioning [windows] should not count as table

[windows]
sandbox = "unelevated"
"@ -Validate {
        param($config, $bytes)
        $commentIndex = $config.IndexOf("# comment mentioning [windows]")
        $notifyIndex = $config.IndexOf("notify = [")
        $windowsIndex = Get-TomlTableIndex $config "windows"
        return (Assert-Condition "codex keeps leading comment first" ($commentIndex -ge 0 -and $notifyIndex -gt $commentIndex) "notify should not be inserted before leading comment text") -and
               (Assert-Condition "codex inserts before first real table" ($notifyIndex -lt $windowsIndex) "notify should be before [windows] table")
    }

    Invoke-CodexInstallCase -Name "install codex keeps existing top-level keys and inserts notify before table" -InitialConfig @"
theme = "dark"
model = "o3"

[windows]
sandbox = "unelevated"
"@ -Validate {
        param($config, $bytes)
        $modelIndex = $config.IndexOf('model = "o3"')
        $notifyIndex = $config.IndexOf("notify = [")
        $windowsIndex = $config.IndexOf("[windows]")
        return (Assert-Condition "codex keeps top-level keys" ($modelIndex -ge 0) "existing top-level keys should be preserved") -and
               (Assert-Condition "codex inserts notify after existing top keys" ($notifyIndex -gt $modelIndex) "notify should follow existing top-level keys") -and
               (Assert-Condition "codex inserts notify before table when keys exist" ($notifyIndex -lt $windowsIndex) "notify should be before [windows]")
    }

    Invoke-CodexInstallCase -Name "install codex replaces existing top-level notify" -InitialConfig @"
notify = ["C:\\old\\notify.exe", "Old title"]

[windows]
sandbox = "unelevated"
"@ -Validate {
        param($config, $bytes)
        return (Assert-Condition "codex has single notify after replace" ((Get-NotifyCount $config) -eq 1) "notify should be replaced, not duplicated") -and
               (Assert-Condition "codex notify uses codex title" ($config.Contains('"Codex finished"')) "notify should be updated to Codex finished")
    }

    Invoke-CodexInstallCase -Name "install codex removes old nested toasty notify and writes top-level notify" -InitialConfig @"
[windows]
notify = ["C:\\tools\\toasty.exe", "Codex finished", "-t", "Codex"]
sandbox = "unelevated"
"@ -Validate {
        param($config, $bytes)
        $notifyIndex = $config.IndexOf("notify = [")
        $windowsIndex = $config.IndexOf("[windows]")
        $windowsSectionContent = if ($windowsIndex -ge 0) { $config.Substring($windowsIndex) } else { "" }
        return (Assert-Condition "codex nested notify removed" ((Get-NotifyCount $config) -eq 1) "old nested toasty notify should be removed") -and
               (Assert-Condition "codex nested notify moved top-level" ($notifyIndex -ge 0 -and $windowsIndex -ge 0 -and $notifyIndex -lt $windowsIndex) "notify should be top-level before [windows]") -and
               (Assert-Condition "codex no notify remains in windows section" (-not ($windowsSectionContent -match "(?m)^\s*notify\s*=")) "windows section should not contain notify")
    }

    [System.IO.File]::WriteAllText($configPath, @"
[windows]
sandbox = "unelevated"
"@, [System.Text.UTF8Encoding]::new($false))
    $firstRun = Run-Toasty -Arguments @("--install", "codex") -Env @{ USERPROFILE = $tempDir }
    $firstConfig = Get-Content -Raw $configPath
    $secondRun = Run-Toasty -Arguments @("--install", "codex") -Env @{ USERPROFILE = $tempDir }
    $secondConfig = Get-Content -Raw $configPath

    if ((Assert-ExitCode "install codex idempotent first run exits 0" 0 $firstRun.ExitCode) -and
        (Assert-ExitCode "install codex idempotent second run exits 0" 0 $secondRun.ExitCode) -and
        (Assert-Condition "install codex idempotent no duplicate notify" ((Get-NotifyCount $secondConfig) -eq 1) "re-run should not duplicate notify") -and
        (Assert-Condition "install codex idempotent stable config" ($firstConfig -eq $secondConfig) "re-run should leave config unchanged")) {
        Pass "install codex is idempotent with no duplicate notify"
    }
}
finally {
    if (Test-Path $tempDir) {
        Remove-Item -Path $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Install all (no agent specified)
$r = Run-Toasty @("--install", "--dry-run")
if ((Assert-ExitCode "install all exits 0" 0 $r.ExitCode) -and
    (Assert-OutputContains "install all claude" $r.Stdout "claude") -and
    (Assert-OutputContains "install all gemini" $r.Stdout "gemini") -and
    (Assert-OutputContains "install all copilot" $r.Stdout "copilot") -and
    (Assert-OutputContains "install all codex" $r.Stdout "codex")) {
    Pass "install all --dry-run"
}

# Uninstall keeps other hooks that share a group with toasty's
$tempDir = Join-Path $env:TEMP ("toasty-test-" + [Guid]::NewGuid().ToString("N"))
try {
    New-Item -ItemType Directory -Path (Join-Path $tempDir ".claude") -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $tempDir ".gemini") -Force | Out-Null
    $claudePath = Join-Path $tempDir ".claude\settings.json"
    $geminiPath = Join-Path $tempDir ".gemini\settings.json"

    function ConvertTo-CompactJson {
        param([string]$Json)
        return ($Json | ConvertFrom-Json | ConvertTo-Json -Compress -Depth 10)
    }

    [System.IO.File]::WriteAllText($claudePath, @"
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"C:/tools/toasty.exe \"Task complete\" -t \"Claude Code\""},{"type":"command","command":"my-logger.exe stop"}]},{"hooks":[{"type":"command","command":"C:/tools/toasty.exe \"Claude finished\""}]},{"hooks":[{"type":"command","command":"separate-group.exe"}]}]}}
"@, [System.Text.UTF8Encoding]::new($false))
    [System.IO.File]::WriteAllText($geminiPath, @"
{"hooks":{"AfterAgent":[{"matcher":"*","hooks":[{"type":"command","name":"toasty-notification","command":"C:/tools/toasty.exe \"Gemini finished\" -t \"Gemini\""},{"type":"command","name":"my-gemini-hook","command":"my-gemini-hook.exe"}]}]}}
"@, [System.Text.UTF8Encoding]::new($false))

    # Run from the temp dir: --uninstall also checks .github\hooks\toasty.json in the working directory
    $r = Run-Toasty -Arguments @("--uninstall") -Env @{ USERPROFILE = $tempDir } -WorkingDirectory $tempDir
    $claudeConfig = Get-Content -Raw $claudePath
    $geminiConfig = Get-Content -Raw $geminiPath
    $claudeExpected = '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"my-logger.exe stop"}]},{"hooks":[{"type":"command","command":"separate-group.exe"}]}]}}'
    $geminiExpected = '{"hooks":{"AfterAgent":[{"matcher":"*","hooks":[{"type":"command","name":"my-gemini-hook","command":"my-gemini-hook.exe"}]}]}}'

    if ((Assert-ExitCode "uninstall shared group exits 0" 0 $r.ExitCode) -and
        (Assert-Condition "uninstall claude keeps other hooks" ((ConvertTo-CompactJson $claudeConfig) -eq (ConvertTo-CompactJson $claudeExpected)) "got $claudeConfig") -and
        (Assert-Condition "uninstall gemini keeps other hooks" ((ConvertTo-CompactJson $geminiConfig) -eq (ConvertTo-CompactJson $geminiExpected)) "got $geminiConfig")) {
        Pass "uninstall keeps other hooks that share a group with toasty's"
    }
}
finally {
    if (Test-Path $tempDir) {
        Remove-Item -Path $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Uninstall
$r = Run-Toasty @("--uninstall", "--dry-run")
if ((Assert-ExitCode "uninstall exits 0" 0 $r.ExitCode) -and
    (Assert-OutputContains "uninstall claude" $r.Stdout "Claude:") -and
    (Assert-OutputContains "uninstall gemini" $r.Stdout "Gemini:") -and
    (Assert-OutputContains "uninstall copilot" $r.Stdout "Copilot:") -and
    (Assert-OutputContains "uninstall codex" $r.Stdout "Codex:")) {
    Pass "uninstall --dry-run"
}

# CLAUDE_CONFIG_DIR
$tempDir = Join-Path $env:TEMP ("toasty-test-" + [Guid]::NewGuid().ToString("N"))
try {
    $claudeDir = Join-Path $tempDir "claude-alt"
    New-Item -ItemType Directory -Path $claudeDir -Force | Out-Null
    $claudeEnv = @{ USERPROFILE = $tempDir; CLAUDE_CONFIG_DIR = $claudeDir }

    $r = Run-Toasty -Arguments @("--install", "claude", "--dry-run") -Env $claudeEnv
    if ((Assert-ExitCode "claude config dir dry-run exits 0" 0 $r.ExitCode) -and
        (Assert-OutputContains "claude config dir dry-run path" $r.Stdout "$claudeDir\settings.json")) {
        Pass "install claude --dry-run uses CLAUDE_CONFIG_DIR"
    }

    $r = Run-Toasty -Arguments @("--install", "claude") -Env $claudeEnv
    $status = Run-Toasty -Arguments @("--status") -Env $claudeEnv
    if ((Assert-ExitCode "claude config dir install exits 0" 0 $r.ExitCode) -and
        (Assert-Condition "claude config dir settings written" (Test-Path (Join-Path $claudeDir "settings.json")) "settings.json should be in CLAUDE_CONFIG_DIR") -and
        (Assert-Condition "claude config dir default untouched" (-not (Test-Path (Join-Path $tempDir ".claude"))) "~/.claude should not be created") -and
        (Assert-Condition "claude config dir status" ($status.Stdout -match "Installed hooks:\s+\[x\] Claude Code") "--status should report the hook as installed")) {
        Pass "install claude and --status use CLAUDE_CONFIG_DIR"
    }
}
finally {
    if (Test-Path $tempDir) {
        Remove-Item -Path $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ============================================================
# Test Suite: ntfy Configuration
# ============================================================
Write-Host "`nntfy Tests" -ForegroundColor Cyan
Write-Host ("=" * 40)

# ntfy not configured
$r = Run-Toasty @("test", "--dry-run")
if ((Assert-ExitCode "ntfy unconfigured exits 0" 0 $r.ExitCode) -and
    (Assert-OutputContains "ntfy not configured" $r.Stdout "ntfy: not configured")) {
    Pass "ntfy not configured"
}

# ntfy configured with topic
$r = Run-Toasty -Arguments @("test", "--dry-run") -Env @{ TOASTY_NTFY_TOPIC = "my-topic" }
if ((Assert-ExitCode "ntfy configured exits 0" 0 $r.ExitCode) -and
    (Assert-OutputContains "ntfy shows topic" $r.Stdout "ntfy.sh/my-topic")) {
    Pass "ntfy with topic"
}

# ntfy with custom server
$r = Run-Toasty -Arguments @("test", "--dry-run") -Env @{ TOASTY_NTFY_TOPIC = "my-topic"; TOASTY_NTFY_SERVER = "notify.example.com" }
if ((Assert-ExitCode "ntfy custom server exits 0" 0 $r.ExitCode) -and
    (Assert-OutputContains "ntfy custom server" $r.Stdout "notify.example.com/my-topic")) {
    Pass "ntfy with custom server"
}

# ============================================================
# Summary
# ============================================================
Write-Host "`n$("=" * 40)" -ForegroundColor Cyan
$total = $script:passed + $script:failed
Write-Host "Results: $($script:passed)/$total passed" -ForegroundColor $(if ($script:failed -eq 0) { "Green" } else { "Red" })

if ($script:failed -gt 0) {
    Write-Host "`nFailures:" -ForegroundColor Red
    foreach ($err in $script:errors) {
        Write-Host "  $err" -ForegroundColor Red
    }
    exit 1
}

exit 0
