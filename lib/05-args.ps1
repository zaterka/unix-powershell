#Requires -Version 5.1
#
# unix-powershell - lib/05-args.ps1
# ConvertFrom-UxArgv: the shared Unix-style argv tokenizer used by every wrapper.
#
# Why it exists (PLAN.md 5.1): a [CmdletBinding()] advanced function refuses unknown
# parameters ("A parameter cannot be found that matches parameter name 'rf'"), so every
# wrapper is a plain function and every unbound token - clustered flags included - arrives
# verbatim in $args. This tokenizer turns those tokens into a predictable structure.
#
#   ConvertFrom-UxArgv -Tokens $args [-ValueFlags @('n','name','type','d','t')] [-AliasMap @{ R='r' }]
#     -> @{ Flags = [ordered]@{}; Values = [ordered]@{}; Positional = @(); Problems = @() }
#
# Rules:
#   --                 ends flag parsing; the rest is positional
#   -                  a bare dash is a positional filename (Unix convention)
#   --long             Flags['long'] = $true
#   --long=value       Values['long'] = 'value'
#   --long value       Values['long'] = 'value' when 'long' is in -ValueFlags
#   -x                 Values['x'] = next token when 'x' is in -ValueFlags, else Flags['x']
#   -rf                cluster: one flag per character; a value flag must be last and
#                      consumes the next token
#   -9 / -15           an all-digit token is a flag, so `kill -9 PID` works
#   unknown flags      permissive: recorded as flags, never an error
#   -AliasMap          maps long/verbose names to their short form (--recursive -> r)
#
# It never throws: anything suspicious is appended to Problems (array of strings).
# Flags/Values are ordered so callers can report the first unknown flag deterministically.
#
# Strict-flag helpers (PLAN-HARDENING.md section 5, review finding F01). The tokenizer
# above stays permissive by contract - test/10-Core.Tests.ps1 asserts that - so the
# strictness lives here, one level up, where every wrapper checks its own allowlist
# before any mutation can happen:
#
#   Split-UxPowerShellStyleFlags -Tokens $args [-Command 'rm']
#       Pre-pass that must run BEFORE ConvertFrom-UxArgv: removes -WhatIf / --dry-run /
#       --whatif (the cluster splitter would otherwise turn -WhatIf into the flags
#       W,h,a,t,I,f - one of which is f, i.e. force) and rejects the common parameters
#       a plain-function wrapper cannot implement.
#       -> @{ Tokens; WhatIf; WhatIfExplicit; Rejected; Message }
#
#   Assert-UxFlags -Argv $parsed -Command 'rm' [-Allowed @('r','f','i')] [-ValueAllowed @('n')]
#                 [-UsageExitCode 1] [-AllowNumericFlags] [-Mutating]
#       Validates a parsed hashtable against the wrapper's allowlist, case-insensitively.
#       -> @{ Ok; ExitCode; Message }
#
#   Get-UxLastFlag -Tokens $args -Names @('f','n','i') [-AliasMap @{ force = 'f' }]
#       The last-given flag among -Names, '' when none (last-given wins, as in GNU).
#
#   Assert-UxRawFlags -Tokens $args -Command 'kill' -Allowed @('HUP','INT')
#                     [-AllowNumericFlags] [-UsageExitCode 1] [-Mutating]
#       The allowlist check for the wrappers that scan $args directly and never
#       tokenize (which, env, export, unset, kill).
#
# Like the tokenizer, they never throw: a rejection is a result object the caller turns
# into Write-Error + LASTEXITCODE (the caller pattern in PLAN-HARDENING.md section 5).
#

function ConvertFrom-UxArgv {
    param(
        [Parameter(Position = 0)] $Tokens = @(),
        $ValueFlags = @(),
        $AliasMap = @{}
    )

    $flags = [ordered]@{}
    $values = [ordered]@{}
    $positional = @()
    $problems = @()

    # Normalise the token list. A single scalar token is accepted too.
    $tokenList = @()
    if ($null -ne $Tokens) {
        $inputCount = 0
        if ($Tokens -is [array]) { $inputCount = $Tokens.Count } else { $inputCount = 1 }
        if ($inputCount -gt 0) {
            foreach ($token in @($Tokens)) {
                if ($null -eq $token) { $tokenList += '' } else { $tokenList += [string]$token }
            }
        }
    }

    # Value-flag lookup set.
    $valueFlagSet = @{}
    if ($null -ne $ValueFlags) {
        if ($ValueFlags -is [string]) {
            $valueFlagSet[[string]$ValueFlags] = $true
        } else {
            foreach ($valueFlag in @($ValueFlags)) {
                if ($null -ne $valueFlag -and [string]$valueFlag -ne '') { $valueFlagSet[[string]$valueFlag] = $true }
            }
        }
    }

    # Alias map: long/verbose -> short form. Case-insensitive hashtable on purpose.
    $aliasLookup = @{}
    if ($null -ne $AliasMap) {
        if ($AliasMap -is [hashtable]) {
            foreach ($aliasKey in @($AliasMap.Keys)) {
                if ($null -eq $aliasKey) { continue }
                $aliasLookup[[string]$aliasKey] = [string]$AliasMap[$aliasKey]
            }
        } elseif ($AliasMap -is [string]) {
            # Accept a single "long=short" pair for convenience.
            $aliasText = [string]$AliasMap
            if ($aliasText -ne '') { $aliasLookup[$aliasText] = $aliasText }
        }
    }

    $count = $tokenList.Count
    $endOfFlags = $false
    $index = 0

    while ($index -lt $count) {
        $token = [string]$tokenList[$index]

        if ($endOfFlags) {
            $positional += ,$token
            $index = $index + 1
            continue
        }

        if ($token -eq '--') {
            $endOfFlags = $true
            $index = $index + 1
            continue
        }

        if ($token -eq '-') {
            # A bare dash is a filename (stdin placeholder), never a flag.
            $positional += ,$token
            $index = $index + 1
            continue
        }

        if ($token.Length -lt 2 -or -not $token.StartsWith('-')) {
            $positional += ,$token
            $index = $index + 1
            continue
        }

        # ---- long form: --name or --name=value ----
        if ($token.StartsWith('--')) {
            $body = $token.Substring(2)
            if ($body -eq '') {
                # Treated like a bare '--' terminator (defensive: '--' was handled above).
                $endOfFlags = $true
                $index = $index + 1
                continue
            }

            $equalsAt = $body.IndexOf('=')
            $longName = $body
            $longValue = $null
            $hasInlineValue = $false
            if ($equalsAt -ge 0) {
                $longName = $body.Substring(0, $equalsAt)
                $longValue = $body.Substring($equalsAt + 1)
                $hasInlineValue = $true
            }

            if ($aliasLookup.ContainsKey($longName)) {
                $mapped = [string]$aliasLookup[$longName]
                if ($mapped -ne '') { $longName = $mapped }
            }

            if ($hasInlineValue) {
                $values[$longName] = [string]$longValue
                $index = $index + 1
                continue
            }

            if ($valueFlagSet.ContainsKey($longName)) {
                if (($index + 1) -lt $count) {
                    $values[$longName] = [string]$tokenList[$index + 1]
                    $index = $index + 2
                } else {
                    $problems += ('option --' + $longName + ' requires a value')
                    $index = $index + 1
                }
                continue
            }

            $flags[$longName] = $true
            $index = $index + 1
            continue
        }

        # ---- short form (single dash, at least two characters) ----
        $body = $token.Substring(1)

        # -9 / -15 / -123: numeric flags (kill signals).
        if ($body -match '^[0-9]+$') {
            $flags[$body] = $true
            $index = $index + 1
            continue
        }

        # A whole-token value flag: -name 3, -type d (helpful beyond strict clusters).
        if ($valueFlagSet.ContainsKey($body)) {
            if (($index + 1) -lt $count) {
                $values[$body] = [string]$tokenList[$index + 1]
                $index = $index + 2
            } else {
                $problems += ('option -' + $body + ' requires a value')
                $index = $index + 1
            }
            continue
        }

        # A whole-token alias (verbose single-dash form): -recursive -> r.
        if ($aliasLookup.ContainsKey($body)) {
            $mapped = [string]$aliasLookup[$body]
            if ($mapped -ne '') {
                if ($valueFlagSet.ContainsKey($mapped)) {
                    if (($index + 1) -lt $count) {
                        $values[$mapped] = [string]$tokenList[$index + 1]
                        $index = $index + 2
                    } else {
                        $problems += ('option -' + $body + ' requires a value')
                        $index = $index + 1
                    }
                } else {
                    $flags[$mapped] = $true
                    $index = $index + 1
                }
                continue
            }
        }

        # Cluster: -rf, -la, -rfv ...
        $chars = $body.ToCharArray()
        $charCount = $chars.Count
        $consumedNext = $false
        for ($charIndex = 0; $charIndex -lt $charCount; $charIndex++) {
            $charText = [string]$chars[$charIndex]
            $isLast = ($charIndex -eq ($charCount - 1))

            if ($valueFlagSet.ContainsKey($charText)) {
                if (-not $isLast) {
                    $problems += ('option -' + $charText + ' in cluster -' + $body + ' must be the last character')
                }
                if (($index + 1) -lt $count) {
                    $values[$charText] = [string]$tokenList[$index + 1]
                    $consumedNext = $true
                } else {
                    $problems += ('option -' + $charText + ' requires a value')
                }
                break
            }

            $flags[$charText] = $true
        }

        if ($consumedNext) {
            $index = $index + 2
        } else {
            $index = $index + 1
        }
    }

    # [ordered]@{...} is an OrderedDictionary: it preserves insertion order (so callers can
    # report the first unknown flag) but it only exposes Contains(), not ContainsKey().
    # The published contract - and every caller asking "was -r given?" - uses ContainsKey,
    # so add it as a script method. Plain wrapper code never notices the ~0.2 ms; if the host
    # refuses (ConstrainedLanguage), ordering still works and Contains() remains available.
    foreach ($map in @($flags, $values)) {
        try {
            Add-Member -InputObject $map -MemberType ScriptMethod -Name 'ContainsKey' -Force -ErrorAction Stop -Value {
                param($key)
                return $this.Contains($key)
            }
        } catch { }
    }

    return @{
        Flags      = $flags
        Values     = $values
        Positional = $positional
        Problems   = $problems
    }
}

# ============================================================================
# Strict-flag helpers (F01) - the contract is in the header comment.
# ============================================================================

function Split-UxPowerShellStyleFlags {
    param(
        [Parameter(Position = 0)] $Tokens = @(),
        [string]$Command = ''
    )

    $whatIf = $false
    $whatIfExplicit = $false
    $rejected = ''
    $message = ''
    $kept = @()

    # Normalise the token list the same way ConvertFrom-UxArgv does (scalar, null, empty).
    $tokenList = @()
    if ($null -ne $Tokens) {
        $inputCount = 0
        if ($Tokens -is [array]) { $inputCount = $Tokens.Count } else { $inputCount = 1 }
        if ($inputCount -gt 0) {
            foreach ($token in @($Tokens)) {
                if ($null -eq $token) { $tokenList += '' } else { $tokenList += [string]$token }
            }
        }
    }

    # The common parameters a plain-function wrapper cannot implement. Every one of them
    # is rejected with or without a trailing :value (-Confirm, -Confirm:$false, ...).
    $rejectedNames = @{}
    foreach ($name in @(
            'confirm', 'verbose', 'debug', 'erroraction', 'warningaction',
            'informationaction', 'outvariable', 'outbuffer', 'pipelinevariable',
            'errorvariable'
        )) {
        $rejectedNames[$name] = $true
    }

    $count = $tokenList.Count
    $endOfFlags = $false
    $index = 0
    while ($index -lt $count) {
        $token = [string]$tokenList[$index]

        # After the terminator every token is a positional operand: a file really named
        # -WhatIf stays addressable through --, exactly as the tokenizer does it.
        if ($endOfFlags) {
            $kept += ,$token
            $index = $index + 1
            continue
        }

        if ($token -eq '--') {
            $endOfFlags = $true
            $kept += ,$token
            $index = $index + 1
            continue
        }

        $lower = $token.ToLower()

        # -WhatIf / --dry-run / --whatif are consumed BEFORE the tokenizer runs, or the
        # cluster splitter would turn -WhatIf into the single-character flags W,h,a,t,I,f
        # - and f is force (the F01 bug).
        if ($lower -eq '-whatif' -or $lower -eq '--dry-run' -or $lower -eq '--whatif') {
            $whatIf = $true
            $index = $index + 1
            continue
        }

        # -WhatIf:$true / -WhatIf:$false (one token): the explicit form. Callers that
        # implement -WhatIf act on the parsed value; callers that do not reject both
        # forms - WhatIf or WhatIfExplicit tells them a -WhatIf token was present.
        if ($lower.StartsWith('-whatif:')) {
            $whatIfValue = $token.Substring(8)
            if ($whatIfValue -ieq '$true') {
                $whatIf = $true
                $whatIfExplicit = $true
                $index = $index + 1
                continue
            }
            if ($whatIfValue -ieq '$false') {
                $whatIf = $false
                $whatIfExplicit = $true
                $index = $index + 1
                continue
            }
            $rejected = $token
            if ($Command -ne '') {
                $message = ('{0}: -WhatIf only accepts the values $true and $false' -f $Command)
            }
            # Scanning stops at the first offender; Tokens keeps only the tokens seen
            # before it (the caller returns before tokenizing, so this is for clarity).
            break
        }

        # A single-dash token whose name part (before any :value) is a rejected common
        # parameter: -Confirm, -Confirm:$false, -ErrorAction:Stop, ...
        if ($token.StartsWith('-') -and -not $token.StartsWith('--')) {
            $body = $token.Substring(1)
            $colonAt = $body.IndexOf(':')
            $namePart = $body
            if ($colonAt -ge 0) { $namePart = $body.Substring(0, $colonAt) }
            if ($rejectedNames.ContainsKey($namePart.ToLower())) {
                $rejected = $token
                if ($Command -ne '') {
                    $message = ('{0}: ''{1}'' is not an advanced-function parameter here; this wrapper does not implement it, so nothing was run. Use the cmdlet directly (e.g. Remove-Item -Confirm) for that behaviour' -f $Command, $token)
                }
                # Scanning stops at the first offender; see the note above.
                break
            }
        }

        $kept += ,$token
        $index = $index + 1
    }

    return @{
        Tokens         = $kept
        WhatIf         = $whatIf
        WhatIfExplicit = $whatIfExplicit
        Rejected       = $rejected
        Message        = $message
    }
}

function Assert-UxFlags {
    param(
        [Parameter(Position = 0)] $Argv = $null,
        [Parameter(Position = 1)][string]$Command = '',
        $Allowed = @(),
        $ValueAllowed = @(),
        [int]$UsageExitCode = 1,
        [switch]$AllowNumericFlags,
        [switch]$Mutating
    )

    $ok = $true
    $exitCode = 0
    $message = ''

    # Allowlist lookups: plain hashtables are case-insensitive by default, which is
    # exactly the matching the wrappers already rely on (-R and -r are the same key).
    $allowedSet = @{}
    if ($null -ne $Allowed) {
        if ($Allowed -is [string]) {
            if ($Allowed -ne '') { $allowedSet[$Allowed] = $true }
        }
        else {
            foreach ($item in @($Allowed)) {
                if ($null -ne $item -and [string]$item -ne '') { $allowedSet[[string]$item] = $true }
            }
        }
    }
    $valueAllowedSet = @{}
    if ($null -ne $ValueAllowed) {
        if ($ValueAllowed -is [string]) {
            if ($ValueAllowed -ne '') { $valueAllowedSet[$ValueAllowed] = $true }
        }
        else {
            foreach ($item in @($ValueAllowed)) {
                if ($null -ne $item -and [string]$item -ne '') { $valueAllowedSet[[string]$item] = $true }
            }
        }
    }

    # Read the parsed structure defensively: a null Argv or missing keys still answer
    # "nothing wrong", so an empty invocation always passes.
    $problems = @()
    $flagKeys = @()
    $valueKeys = @()
    if ($null -ne $Argv -and $Argv -is [hashtable]) {
        if ($Argv.ContainsKey('Problems') -and $null -ne $Argv['Problems']) { $problems = @($Argv['Problems']) }
        if ($Argv.ContainsKey('Flags') -and $null -ne $Argv['Flags']) { $flagKeys = @($Argv['Flags'].Keys) }
        if ($Argv.ContainsKey('Values') -and $null -ne $Argv['Values']) { $valueKeys = @($Argv['Values'].Keys) }
    }

    # Rule 1: a tokenizer problem (missing value, malformed cluster) is a usage error.
    if ($problems.Count -gt 0) {
        $ok = $false
        $exitCode = $UsageExitCode
        $message = ($Command + ': ' + [string]($problems[0]))
    }

    # Rule 2: value flags, in the order the tokenizer saw them.
    if ($ok) {
        foreach ($key in $valueKeys) {
            $keyText = [string]$key
            if ($valueAllowedSet.ContainsKey($keyText)) { continue }
            $ok = $false
            $exitCode = $UsageExitCode
            $message = ('{0}: unrecognized option ''-{1}''' -f $Command, $keyText)
            break
        }
    }

    # Rule 3: flags. An all-digit key is a signal-style flag (kill -9, head -5): it is
    # accepted only when the wrapper says so with -AllowNumericFlags.
    if ($ok) {
        foreach ($key in $flagKeys) {
            $keyText = [string]$key
            if ($allowedSet.ContainsKey($keyText)) { continue }
            if ($keyText -match '^[0-9]+$' -and $AllowNumericFlags) { continue }
            $ok = $false
            $exitCode = $UsageExitCode
            $message = ('{0}: unrecognized option ''-{1}''' -f $Command, $keyText)
            break
        }
    }

    # Rule 5: a mutating wrapper says explicitly that nothing happened.
    if (-not $ok -and $Mutating) {
        $message = $message + ' (nothing was changed)'
    }

    return @{
        Ok       = $ok
        ExitCode = $exitCode
        Message  = $message
    }
}

function Get-UxLastFlag {
    param(
        [Parameter(Position = 0)] $Tokens = @(),
        [Parameter(Position = 1)] $Names = @(),
        [Parameter(Position = 2)] $AliasMap = @{}
    )

    # Name set: case-insensitive; the value is the canonical spelling from -Names, so
    # the caller always gets back one of the names it asked about.
    $nameSet = @{}
    if ($null -ne $Names) {
        if ($Names -is [string]) {
            if ($Names -ne '') { $nameSet[$Names] = $Names }
        }
        else {
            foreach ($name in @($Names)) {
                if ($null -ne $name -and [string]$name -ne '') { $nameSet[[string]$name] = [string]$name }
            }
        }
    }

    # Long/verbose -> short form, the same shape as the tokenizer's -AliasMap.
    $aliasLookup = @{}
    if ($null -ne $AliasMap -and $AliasMap -is [hashtable]) {
        foreach ($aliasKey in @($AliasMap.Keys)) {
            if ($null -eq $aliasKey) { continue }
            $aliasLookup[[string]$aliasKey] = [string]$AliasMap[$aliasKey]
        }
    }

    # Normalise the token list the same way ConvertFrom-UxArgv does (scalar, null, empty).
    $tokenList = @()
    if ($null -ne $Tokens) {
        $inputCount = 0
        if ($Tokens -is [array]) { $inputCount = $Tokens.Count } else { $inputCount = 1 }
        if ($inputCount -gt 0) {
            foreach ($token in @($Tokens)) {
                if ($null -eq $token) { $tokenList += '' } else { $tokenList += [string]$token }
            }
        }
    }

    # The parsed hashtable cannot answer "which flag came last" (an [ordered] key keeps
    # its FIRST insertion), so the raw tokens are scanned again, left to right.
    $last = ''
    $count = $tokenList.Count
    $index = 0
    while ($index -lt $count) {
        $token = [string]$tokenList[$index]
        $index = $index + 1

        if ($token -eq '--') { break }
        if ($token -eq '-') { continue }
        if ($token.Length -lt 2 -or -not $token.StartsWith('-')) { continue }

        if ($token.StartsWith('--')) {
            # Long form: --force, --no-clobber, --interactive (an inline =value is
            # ignored; the token is a flag either way); the alias map resolves the name.
            $body = $token.Substring(2)
            $equalsAt = $body.IndexOf('=')
            if ($equalsAt -ge 0) { $body = $body.Substring(0, $equalsAt) }
            $name = $body
            if ($aliasLookup.ContainsKey($name)) {
                $mapped = [string]$aliasLookup[$name]
                if ($mapped -ne '') { $name = $mapped }
            }
            if ($nameSet.ContainsKey($name)) { $last = $nameSet[$name] }
            continue
        }

        # Single-dash cluster: record every character that is a name, left to right.
        $body = $token.Substring(1)
        $matched = $false
        foreach ($charText in $body.ToCharArray()) {
            $charKey = [string]$charText
            if ($nameSet.ContainsKey($charKey)) {
                $last = $nameSet[$charKey]
                $matched = $true
            }
        }
        if (-not $matched) {
            # A multi-character name given as one whole token (an all-digit -15, or a
            # whole-token alias such as -recursive): alias-resolve, then look it up.
            $name = $body
            if ($aliasLookup.ContainsKey($name)) {
                $mapped = [string]$aliasLookup[$name]
                if ($mapped -ne '') { $name = $mapped }
            }
            if ($nameSet.ContainsKey($name)) { $last = $nameSet[$name] }
        }
    }

    return $last
}

function Assert-UxRawFlags {
    param(
        [Parameter(Position = 0)] $Tokens = @(),
        [Parameter(Position = 1)][string]$Command = '',
        $Allowed = @(),
        [int]$UsageExitCode = 1,
        [switch]$AllowNumericFlags,
        [switch]$Mutating
    )

    $ok = $true
    $exitCode = 0
    $message = ''

    # Allowlist lookup: case-insensitive, like Assert-UxFlags.
    $allowedSet = @{}
    if ($null -ne $Allowed) {
        if ($Allowed -is [string]) {
            if ($Allowed -ne '') { $allowedSet[$Allowed] = $true }
        }
        else {
            foreach ($item in @($Allowed)) {
                if ($null -ne $item -and [string]$item -ne '') { $allowedSet[[string]$item] = $true }
            }
        }
    }

    # Normalise the token list the same way ConvertFrom-UxArgv does (scalar, null, empty).
    $tokenList = @()
    if ($null -ne $Tokens) {
        $inputCount = 0
        if ($Tokens -is [array]) { $inputCount = $Tokens.Count } else { $inputCount = 1 }
        if ($inputCount -gt 0) {
            foreach ($token in @($Tokens)) {
                if ($null -eq $token) { $tokenList += '' } else { $tokenList += [string]$token }
            }
        }
    }

    # The five raw wrappers (which, env, export, unset, kill) scan $args directly and
    # never tokenize, so the raw tokens are checked here. A lone - is a filename and
    # -- ends the flags, exactly as those wrappers do today.
    $count = $tokenList.Count
    $index = 0
    while ($index -lt $count -and $ok) {
        $token = [string]$tokenList[$index]
        $index = $index + 1

        if ($token -eq '--') { break }
        if ($token -eq '-') { continue }
        if ($token.Length -lt 2 -or -not $token.StartsWith('-')) { continue }

        $name = $token
        if ($name.StartsWith('--')) { $name = $name.Substring(2) } else { $name = $name.Substring(1) }
        $equalsAt = $name.IndexOf('=')
        if ($equalsAt -ge 0) { $name = $name.Substring(0, $equalsAt) }
        if ($name -eq '') { continue }

        if ($name -match '^[0-9]+$') {
            # A signal-style flag (-9, -15): allowed only when the wrapper says so.
            if (-not $AllowNumericFlags) {
                $ok = $false
                $exitCode = $UsageExitCode
                $message = ('{0}: unrecognized option ''-{1}''' -f $Command, $name)
            }
            continue
        }

        if (-not $allowedSet.ContainsKey($name)) {
            $ok = $false
            $exitCode = $UsageExitCode
            $message = ('{0}: unrecognized option ''-{1}''' -f $Command, $name)
        }
    }

    if (-not $ok -and $Mutating) {
        $message = $message + ' (nothing was changed)'
    }

    return @{
        Ok       = $ok
        ExitCode = $exitCode
        Message  = $message
    }
}
