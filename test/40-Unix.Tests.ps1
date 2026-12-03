#Requires -Version 5.1
<#
    Pester 5 suite for the Unix command layer (lib/30-unix.ps1 - 19 defined,
    12 active by default; the activation gate, PLAN-HARDENING section 20,
    leaves ls cd mkdir rm mv find kill inert until opted in).

    Why the wrapper design is the thing under test:

      Every wrapper is a PLAIN function with an optional param() block for a few
      [switch] names, and it tokenises whatever is left in $args with
      ConvertFrom-UxArgv (lib/05-args.ps1). That is the only way "-rf", "-la",
      "-9" and "-5" can work: a [CmdletBinding()] function rejects an unknown
      parameter name at binding time, before the function body runs. So the
      clustered-flag cases below are the highest-value tests in this file, and
      the last Describe asserts CmdletBinding is false for all 19 wrappers (the
      guard against "fixing" a wrapper by adding [CmdletBinding()]).

      Strict flags (PLAN-HARDENING section 5, review finding F01): every wrapper
      runs the pre-pass Split-UxPowerShellStyleFlags BEFORE tokenizing, then its
      own allowlist (Assert-UxFlags, or Assert-UxRawFlags for the five raw
      wrappers which/env/export/unset/kill), and returns before any mutation on
      a problem. rm and mv consume -WhatIf; the other 17 reject it explicitly.
      The strict-flag Describes below assert the usage exit code per wrapper,
      the message that names the option, and - for the mutating wrappers - a
      byte-identical surviving fixture.

    Environment notes that shape the assertions:

      * The suite runs on Linux (Docker, amd64) and on Windows PowerShell 5.1.
        Nothing here depends on a shell alias being absent: the strict-flag
        tests resolve the wrapper through Get-Command -CommandType Function
        (script:Get-UxUnixTestFunction) and invoke THAT, so a stock Windows
        alias (ls, rm, mv, mkdir) or a Linux application can never win
        resolution.
      * All fixtures live under $TestDrive; the repository checkout is mounted
        read-only, so nothing is written outside the test drive.
      * Windows-specific behaviour is chosen from env:OS (the IsWindows
        automatic variable does not exist on 5.1) rather than assumed, so the
        same file runs on both targets: the HOME vs USERPROFILE variable name,
        C:\ vs / as the drive root, and the child process used by kill -9.
      * kill -9 is the only test that waits on a process, because a terminated
        process needs a moment to disappear. Everything else is deterministic
        without sleeps, including touch, which uses an explicit timestamp.
      * lib/00-core.ps1 is dot-sourced as well (it defines Test-UxInteractive,
        Test-UxReparseGuardRequired, Test-UxProtectedPath and
        Test-UxTreeSafeToRemove, which rm and mv now call and the tests Mock),
        and it reassigns $global:Ux at top level, so BeforeAll saves the state
        that was there and every Describe's AfterEach puts that exact object
        back (the pattern from test/10-Core.Tests.ps1).
      * Directory links are created with New-Item -ItemType Junction on Windows
        (unprivileged, present on 5.1) and -ItemType SymbolicLink elsewhere;
        when creation fails the affected test skips with 'link creation needs
        privileges on this host' instead of passing silently (H0).
      * The chmod 000 cases need POSIX permissions: they skip on Windows and
        when the chmod 000 directory is still enumerable (running as root).
#>

BeforeAll {
    $script:Root = Split-Path -Parent $PSScriptRoot
    if (-not $script:Root) { $script:Root = Split-Path -Parent $MyInvocation.MyCommand.Path }

    # lib/00-core.ps1 reassigns $global:Ux at top level: save what is there
    # (the state the previous test file left) and put that exact object back
    # after every test. The dot-source also makes Test-UxInteractive and
    # Test-UxReparseGuardRequired resolvable commands, which the Mocks need.
    $script:OriginalUxState = $global:Ux

    $guardEnvItem = Get-Item -Path 'Env:UX_REPARSE_GUARD' -ErrorAction SilentlyContinue
    if ($null -ne $guardEnvItem) { $script:GuardEnvBaseline = [string]$guardEnvItem.Value }
    else { $script:GuardEnvBaseline = $null }

    . (Join-Path -Path $script:Root -ChildPath 'lib/00-core.ps1')
    . (Join-Path -Path $script:Root -ChildPath 'lib/05-args.ps1')
    . (Join-Path -Path $script:Root -ChildPath 'lib/30-unix.ps1')

    $script:Fx = Join-Path $TestDrive 'fx'
    $script:Sub = Join-Path $script:Fx 'sub'
    $script:Deeper = Join-Path $script:Sub 'deeper'
    $script:Tree = Join-Path $script:Fx 'tree'
    $script:Leaf = Join-Path $script:Tree 'leaf'

    New-Item -ItemType Directory -Path $script:Fx -Force | Out-Null
    New-Item -ItemType Directory -Path $script:Deeper -Force | Out-Null
    New-Item -ItemType Directory -Path $script:Leaf -Force | Out-Null

    Set-Content -LiteralPath (Join-Path $script:Fx 'a.txt') -Value @('alpha', 'Beta', 'gamma')
    Set-Content -LiteralPath (Join-Path $script:Fx '.hidden.txt') -Value @('hidden')
    # A leading dot is only the Unix convention; Windows needs the Hidden attribute for
    # the same file to be excluded from a plain listing (ls -a maps to Get-ChildItem -Force).
    if ($env:OS -eq 'Windows_NT') {
        try { (Get-Item -LiteralPath (Join-Path $script:Fx '.hidden.txt') -Force).Attributes = 'Hidden' } catch { }
    }
    Set-Content -LiteralPath (Join-Path $script:Fx '[brackets].txt') -Value @('one', 'two', 'three')
    Set-Content -LiteralPath (Join-Path $script:Fx '-weird.txt') -Value @('weird content')
    Set-Content -LiteralPath (Join-Path $script:Fx 'regex.txt') -Value @('aab', 'zzz')
    Set-Content -LiteralPath (Join-Path $script:Sub 'deep.txt') -Value @('betamax', 'delta')
    Set-Content -LiteralPath (Join-Path $script:Deeper 'inner.txt') -Value @('delta')
    Set-Content -LiteralPath (Join-Path $script:Leaf 'f.txt') -Value @('leaf-content')

    $numbers = @()
    for ($line = 1; $line -le 10; $line++) { $numbers += ('line' + $line) }
    Set-Content -LiteralPath (Join-Path $script:Fx 'nums.txt') -Value $numbers

    function script:Get-UxUnixTestText {
        param($Items)
        $parts = @()
        foreach ($item in @($Items)) {
            if ($null -eq $item) { continue }
            $parts += [string]$item
        }
        return ($parts -join "`n")
    }

    function script:Test-UxUnixTestBindingError {
        param([string]$Text)
        # A [CmdletBinding()] wrapper fails with "A parameter cannot be found that
        # matches parameter name 'rf'". A plain wrapper never does.
        if ($Text -match 'cannot be found that matches parameter name') { return $true }
        if ($Text -match 'ParameterBindingException') { return $true }
        return $false
    }

    function script:Get-UxUnixTestLeaf {
        param($Items)
        $leaves = @()
        foreach ($item in @($Items)) {
            if ($null -eq $item) { continue }
            $leaves += [string](Split-Path -Leaf ([string]$item))
        }
        return $leaves
    }

    function script:Get-UxUnixTestFunction {
        # The wrapper FUNCTION, not any alias or application that shares the
        # name: a stock Windows session aliases ls/rm/mv/mkdir, and the alias
        # would otherwise win resolution over the wrapper.
        param([string]$Name)
        return (Get-Command -Name $Name -CommandType Function -ErrorAction SilentlyContinue)
    }

    function script:New-UxUnixDirLink {
        # Creates a directory or file link at $LinkPath pointing at $Target.
        # Junction on Windows for directory targets (unprivileged, present on
        # 5.1), SymbolicLink elsewhere. Returns $true on success, $false when
        # the host cannot create the link; the caller then skips (H0).
        param([string]$Target, [string]$LinkPath)
        $targetIsDir = $false
        try {
            $targetItem = Get-Item -LiteralPath $Target -Force -ErrorAction Stop
            $targetIsDir = $targetItem.PSIsContainer
        } catch {
            $targetIsDir = $false
        }
        $itemType = 'SymbolicLink'
        if ($env:OS -eq 'Windows_NT' -and $targetIsDir) { $itemType = 'Junction' }
        try {
            $null = New-Item -ItemType $itemType -Path $LinkPath -Target $Target -Force -ErrorAction Stop
            return $true
        } catch {
            try { Remove-Item -LiteralPath $LinkPath -Force -ErrorAction SilentlyContinue } catch { }
            return $false
        }
    }

    function script:Remove-UxUnixLink {
        # Removes a link (never -Recurse: that is the very thing the code under
        # test must not do to a reparse point). An empty path is a no-op, so cleanup
        # still works when a fixture could not create its link.
        param([string]$LinkPath)
        if ($null -eq $LinkPath -or $LinkPath -eq '') { return }
        try { Remove-Item -LiteralPath $LinkPath -Force -ErrorAction SilentlyContinue } catch { }
    }

    function script:Restore-UxUnixState {
        # Pester 5 has no file-level AfterEach, so every Describe calls this
        # from its own AfterEach. Puts back the $global:Ux the dot-source
        # replaced, and restores the one environment variable these tests
        # touch (the pattern from test/10-Core.Tests.ps1).
        $global:Ux = $script:OriginalUxState
        if ($null -ne $script:GuardEnvBaseline) {
            Set-Item -Path 'Env:UX_REPARSE_GUARD' -Value $script:GuardEnvBaseline -ErrorAction SilentlyContinue
        } else {
            Remove-Item -Path 'Env:UX_REPARSE_GUARD' -ErrorAction SilentlyContinue
        }
    }

    function script:Test-UxUnixTestStillListable {
        # True when the directory can still be listed (i.e. the suite runs as
        # root, where chmod 000 does not block the owner either).
        param([string]$Path)
        try { $null = @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop); return $true } catch { return $false }
    }
}

AfterAll {
    # Environment variable the export/unset round-trip may leave behind if an
    # assertion failed before unset ran.
    Remove-Item -LiteralPath 'Env:UX_TEST_ROUNDTRIP' -ErrorAction SilentlyContinue
}

Describe 'Clustered flags: the cases a [CmdletBinding()] wrapper cannot support' {
    AfterEach { script:Restore-UxUnixState }

    It 'rm -rf removes a non-empty directory tree' {
        $target = Join-Path $TestDrive 'rmrf-tree'
        New-Item -ItemType Directory -Path (Join-Path $target 'nested') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $target 'nested/payload.txt') -Value 'payload'

        $captured = @(& (script:Get-UxUnixTestFunction 'rm') -rf $target 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        script:Test-UxUnixTestBindingError -Text $text | Should -BeFalse -Because 'a plain function passes the -rf cluster to the tokeniser instead of failing parameter binding'
        $text | Should -Be '' -Because 'a successful rm -rf is silent, like unix rm'
        Test-Path -LiteralPath $target | Should -BeFalse
        $LASTEXITCODE | Should -Be 0
    }

    It 'ls -la lists hidden items and still returns objects' {
        $items = @(& (script:Get-UxUnixTestFunction 'ls') -la $script:Fx)
        $names = @($items | ForEach-Object { [string]$_.Name })

        $names -contains '.hidden.txt' | Should -BeTrue -Because '-a (the cluster tail of -la) maps to Get-ChildItem -Force'
        $names -contains 'a.txt' | Should -BeTrue
        foreach ($item in $items) {
            $typeName = [string]$item.GetType().Name
            (($typeName -eq 'FileInfo') -or ($typeName -eq 'DirectoryInfo')) | Should -BeTrue -Because 'ls -l is a no-op that keeps passing real items through'
        }

        $captured = @(& (script:Get-UxUnixTestFunction 'ls') -la $script:Fx 2>&1)
        script:Test-UxUnixTestBindingError -Text (script:Get-UxUnixTestText -Items $captured) | Should -BeFalse
        $LASTEXITCODE | Should -Be 0
    }

    It 'kill -9 terminates a process by PID' {
        # A child process to signal: /bin/sleep where it exists (fast), otherwise the
        # current host's own executable, so this also runs on Windows PowerShell 5.1
        # (the Windows target) instead of being skipped there.
        $childPath = ''
        $childArgs = @()
        if (Test-Path -LiteralPath '/bin/sleep') {
            $childPath = '/bin/sleep'
            $childArgs = @('300')
        } else {
            try { $childPath = [string](Get-Process -Id $PID).Path } catch { $childPath = '' }
            $childArgs = @('-NoProfile', '-Command', 'Start-Sleep -Seconds 300')
        }
        $childPath | Should -Not -BeNullOrEmpty -Because 'the kill test needs an executable it can start and then terminate'

        $child = Start-Process -FilePath $childPath -ArgumentList $childArgs -PassThru
        try {
            # Inherent to the behaviour: the child must exist as a running process
            # before the signal can be observed to work.
            Start-Sleep -Milliseconds 200

            $captured = @(& (script:Get-UxUnixTestFunction 'kill') -9 $child.Id 2>&1)
            $text = script:Get-UxUnixTestText -Items $captured

            script:Test-UxUnixTestBindingError -Text $text | Should -BeFalse -Because '-9 is a numeric flag, not a parameter name'
            $LASTEXITCODE | Should -Be 0

            # And the process must actually be gone; polling needs a bounded wait.
            $gone = $false
            for ($attempt = 0; $attempt -lt 20; $attempt++) {
                $alive = Get-Process -Id $child.Id -ErrorAction SilentlyContinue
                if ($null -eq $alive) { $gone = $true; break }
                Start-Sleep -Milliseconds 100
            }
            $gone | Should -BeTrue -Because 'kill -9 maps to Stop-Process -Force'
        } finally {
            # Never leave a stray sleep process behind if an assertion failed early.
            if ($null -ne $child) {
                Get-Process -Id $child.Id -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
            }
        }
    }




    It 'head -5 prints the first five lines (numeric cluster flag)' {
        $captured = @(& head -5 (Join-Path $script:Fx 'nums.txt') 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        script:Test-UxUnixTestBindingError -Text $text | Should -BeFalse
        @($captured).Count | Should -Be 5
        [string]$captured[0] | Should -Be 'line1'
        [string]$captured[4] | Should -Be 'line5' -Because 'the short GNU form -5 means -n 5'
        $LASTEXITCODE | Should -Be 0
    }
}

Describe 'ls: object output' {
    AfterEach { script:Restore-UxUnixState }

    It 'returns FileInfo/DirectoryInfo objects, never strings' {
        $items = @(& (script:Get-UxUnixTestFunction 'ls') $script:Fx)

        $items.Count | Should -BeGreaterThan 0
        foreach ($item in $items) {
            $typeName = [string]$item.GetType().Name
            (($typeName -eq 'FileInfo') -or ($typeName -eq 'DirectoryInfo')) | Should -BeTrue -Because 'ls must stay pipeline-friendly'
        }
        $LASTEXITCODE | Should -Be 0
    }

    It 'ls -1 returns names as strings' {
        $names = @(& (script:Get-UxUnixTestFunction 'ls') -1 $script:Fx)

        $names.Count | Should -BeGreaterThan 0
        foreach ($name in $names) {
            [string]$name.GetType().Name | Should -Be 'String'
        }
        $names -contains 'a.txt' | Should -BeTrue
    }

    It 'ls -a includes dotfiles and plain ls does not' {
        $withHidden = @(& (script:Get-UxUnixTestFunction 'ls') -a $script:Fx | ForEach-Object { [string]$_.Name })
        $withoutHidden = @(& (script:Get-UxUnixTestFunction 'ls') $script:Fx | ForEach-Object { [string]$_.Name })

        $withHidden -contains '.hidden.txt' | Should -BeTrue
        $withoutHidden -contains '.hidden.txt' | Should -BeFalse
    }

    It 'ls -R recurses into subdirectories' {
        $names = @(& (script:Get-UxUnixTestFunction 'ls') -R $script:Fx | ForEach-Object { [string]$_.Name })

        $names -contains 'deep.txt' | Should -BeTrue
        $names -contains 'inner.txt' | Should -BeTrue -Because '-R has to recurse more than one level'
    }

    It 'ls -d returns the directory item itself' {
        $items = @(& (script:Get-UxUnixTestFunction 'ls') -d $script:Fx)

        $items.Count | Should -Be 1
        $items[0].PSIsContainer | Should -BeTrue
        [string]$items[0].FullName | Should -Be ([string](Get-Item -LiteralPath $script:Fx).FullName)
    }

    It 'ls -l | Select-Object -First 3 still yields pipeline objects' {
        $three = @(& (script:Get-UxUnixTestFunction 'ls') -l $script:Fx | Select-Object -First 3)

        $three.Count | Should -Be 3
        foreach ($item in $three) {
            $typeName = [string]$item.GetType().Name
            (($typeName -eq 'FileInfo') -or ($typeName -eq 'DirectoryInfo')) | Should -BeTrue -Because 'a wrapper that emitted formatted text would break the pipeline here'
        }
    }

    It 'll and la forward their arguments to ls' {
        $longNames = @(& (script:Get-UxUnixTestFunction 'll') $script:Fx | ForEach-Object { [string]$_.Name })
        $allNames = @(& (script:Get-UxUnixTestFunction 'la') $script:Fx | ForEach-Object { [string]$_.Name })

        $longNames -contains '.hidden.txt' | Should -BeFalse -Because 'll is ls -l, and -l alone does not show dotfiles'
        $allNames -contains '.hidden.txt' | Should -BeTrue -Because 'la is ls -la, so the forwarded -a must survive the extra hop'
    }

    It 'reports a missing path as an error with a non-zero last exit code' {
        $captured = @(& (script:Get-UxUnixTestFunction 'ls') (Join-Path $script:Fx 'does-not-exist') 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Match 'cannot access'
        $LASTEXITCODE | Should -Be 1
    }
}

Describe 'cat: concatenation, numbering and literal paths' {
    AfterEach { script:Restore-UxUnixState }

    It 'reads a file whose name contains [brackets] (proves -LiteralPath)' {
        $lines = @(& head -n 5 (Join-Path $script:Fx '[brackets].txt'))

        @($lines).Count | Should -Be 3
        [string]$lines[0] | Should -Be 'one'
        $LASTEXITCODE | Should -Be 0
    }

    It 'reports a missing file and sets a non-zero last exit code' {
        $captured = @(& head -n 5 (Join-Path $script:Fx 'nope.txt') 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Match 'No such file'
        $LASTEXITCODE | Should -Be 1
    }
}

Describe 'head and tail' {
    AfterEach { script:Restore-UxUnixState }

    It 'head -n 2 reads a file' {
        $lines = @(& head -n 2 (Join-Path $script:Fx 'nums.txt'))

        @($lines).Count | Should -Be 2
        [string]$lines[0] | Should -Be 'line1'
        [string]$lines[1] | Should -Be 'line2'
    }

    It 'head -n 2 works on pipeline input' {
        $lines = @(Get-Content -LiteralPath (Join-Path $script:Fx 'nums.txt') | head -n 2)

        @($lines).Count | Should -Be 2
        [string]$lines[0] | Should -Be 'line1'
        [string]$lines[1] | Should -Be 'line2'
    }

    It 'tail -n 1 returns the last line of a file' {
        $lines = @(& tail -n 1 (Join-Path $script:Fx 'nums.txt'))

        @($lines).Count | Should -Be 1
        [string]$lines[0] | Should -Be 'line10'
    }

    It 'tail -n 2 works on pipeline input' {
        $lines = @(Get-Content -LiteralPath (Join-Path $script:Fx 'nums.txt') | tail -n 2)

        @($lines).Count | Should -Be 2
        [string]$lines[0] | Should -Be 'line9'
        [string]$lines[1] | Should -Be 'line10'
    }
}

Describe 'wc: counts' {
    AfterEach { script:Restore-UxUnixState }

    It 'wc -l counts lines in a file' {
        $out = @(& wc -l (Join-Path $script:Fx 'nums.txt'))

        [string]$out[0] | Should -Match '^\s*10\s'
        [string]$out[0] | Should -Match 'nums\.txt'
        $LASTEXITCODE | Should -Be 0
    }

    It 'wc -w counts words in a file' {
        $out = @(& wc -w (Join-Path $script:Fx 'nums.txt'))

        [string]$out[0] | Should -Match '^\s*10\s'
    }

    It 'wc -c reports the real byte length of a file' {
        $path = Join-Path $script:Fx 'a.txt'
        $length = (Get-Item -LiteralPath $path).Length
        $out = @(& wc -c $path)

        [string]$out[0] | Should -Match ('^\s*' + $length + '\s') -Because '-c must be the byte count from Length, not a character guess'
    }

    It 'piped input counts characters for -c (documented divergence) and lines for -l' {
        $path = Join-Path $script:Fx 'nums.txt'
        $content = @(Get-Content -LiteralPath $path)
        $expectedChars = 0
        foreach ($line in $content) { $expectedChars = $expectedChars + ([string]$line).Length }

        $bytes = @(Get-Content -LiteralPath $path | wc -c)
        $lines = @(Get-Content -LiteralPath $path | wc -l)

        ([string]$bytes[0]).Trim() | Should -Be ([string]$expectedChars) -Because 'text on the pipeline has already lost its byte representation'
        ([string]$lines[0]).Trim() | Should -Be ([string]$content.Count)
    }
}

Describe 'grep: unix matching semantics' {
    AfterEach { script:Restore-UxUnixState }

    It 'is case-sensitive by default' {
        $out = @(& grep 'beta' (Join-Path $script:Fx 'a.txt'))

        @($out).Count | Should -Be 0 -Because 'the file has "Beta"; a lowercase pattern must not match it'
        $LASTEXITCODE | Should -Be 1
    }

    It '-i ignores case' {
        $out = @(& grep -i 'beta' (Join-Path $script:Fx 'a.txt'))
        $text = script:Get-UxUnixTestText -Items $out

        $text | Should -Match 'Beta'
        $LASTEXITCODE | Should -Be 0
    }

    It '-v inverts the match' {
        $out = @(& grep -v 'Beta' (Join-Path $script:Fx 'a.txt'))
        $text = script:Get-UxUnixTestText -Items $out

        $text | Should -Match 'alpha'
        $text | Should -Match 'gamma'
        $text | Should -Not -Match 'Beta'
        $LASTEXITCODE | Should -Be 0
    }

    It '-n prefixes line numbers' {
        $out = @(& grep -n 'gamma' (Join-Path $script:Fx 'a.txt'))
        $text = script:Get-UxUnixTestText -Items $out

        $text | Should -Match 'a\.txt:3: gamma'
    }

    It '-r recurses a directory' {
        $out = @(& grep -r 'delta' $script:Fx)
        $text = script:Get-UxUnixTestText -Items $out

        $text | Should -Match 'deep\.txt'
        $text | Should -Match 'inner\.txt'
        $LASTEXITCODE | Should -Be 0
    }

    It '-c counts matching lines' {
        $out = @(& grep -c 'delta' (Join-Path $script:Sub 'deep.txt'))

        ([string]$out[0]).Trim() | Should -Be '1'
    }

    It '-q sets the exit code and prints nothing' {
        $noMatch = @(& grep -q 'zzz-nothing-here' (Join-Path $script:Fx 'a.txt'))
        @($noMatch).Count | Should -Be 0
        $LASTEXITCODE | Should -Be 1

        $match = @(& grep -q 'alpha' (Join-Path $script:Fx 'a.txt'))
        @($match).Count | Should -Be 0
        $LASTEXITCODE | Should -Be 0
    }

    It 'is literal by default and -E switches to .NET regex' {
        $path = Join-Path $script:Fx 'regex.txt'

        $literal = @(& grep 'a+b' $path)
        @($literal).Count | Should -Be 0 -Because 'the default is a literal string search, so "a+b" must not match "aab"'
        $LASTEXITCODE | Should -Be 1

        $regex = @(& grep -E 'a+b' $path)
        $text = script:Get-UxUnixTestText -Items $regex
        $text | Should -Match 'aab' -Because '-E turns the pattern into a .NET regex'
        $LASTEXITCODE | Should -Be 0
    }
}

Describe 'find: name and type filters' {
    AfterEach { script:Restore-UxUnixState }

    It 'find NAME -name *.txt returns matches at the top level and nested' {
        $out = @(& find $script:Fx -name '*.txt')
        $leaves = script:Get-UxUnixTestLeaf -Items $out

        $leaves -contains 'a.txt' | Should -BeTrue -Because 'a top-level match must not be lost (the -Include-without-Recurse bug)'
        $leaves -contains 'deep.txt' | Should -BeTrue -Because 'a nested match must be found too'
        $leaves -contains 'inner.txt' | Should -BeTrue
        $LASTEXITCODE | Should -Be 0
    }

    It 'find -type d returns only directories, and prints full paths' {
        $out = @(& find $script:Fx -type d)

        @($out).Count | Should -BeGreaterThan 0
        foreach ($entry in $out) {
            Test-Path -LiteralPath ([string]$entry) -PathType Container | Should -BeTrue -Because '-type d must not return files'
            ([string]$entry).StartsWith($script:Fx) | Should -BeTrue -Because 'find prints full paths, not relative names'
        }
        $LASTEXITCODE | Should -Be 0
    }

    It 'sets the exit code to 1 when nothing matches' {
        $out = @(& find $script:Fx -name 'no-such-name-*.txt')

        @($out).Count | Should -Be 0
        $LASTEXITCODE | Should -Be 1
    }

    It 'reports a missing starting path with exit code 2' {
        $captured = @(& find (Join-Path $TestDrive 'no-such-dir') -name '*.txt' 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Match 'No such file or directory'
        $LASTEXITCODE | Should -Be 2
    }
}

Describe 'mkdir: -p and the plain form' {
    AfterEach { script:Restore-UxUnixState }

    It 'mkdir -p creates nested parents' {
        $target = Join-Path $TestDrive 'mkp/a/b/c'

        $captured = @(& (script:Get-UxUnixTestFunction 'mkdir') -p $target 2>&1)
        script:Test-UxUnixTestBindingError -Text (script:Get-UxUnixTestText -Items $captured) | Should -BeFalse

        Test-Path -LiteralPath $target -PathType Container | Should -BeTrue
        $LASTEXITCODE | Should -Be 0
    }

    It 'mkdir -p does not error when the directory already exists' {
        $target = Join-Path $TestDrive 'mkp-again/a/b'
        & (script:Get-UxUnixTestFunction 'mkdir') -p $target
        $captured = @(& (script:Get-UxUnixTestFunction 'mkdir') -p $target 2>&1)

        @($captured).Count | Should -Be 0 -Because '-p is idempotent, like mkdir -p'
        $LASTEXITCODE | Should -Be 0
    }

    It 'mkdir without -p treats an existing directory as an error' {
        $target = Join-Path $TestDrive 'mkplain'
        & (script:Get-UxUnixTestFunction 'mkdir') $target
        $captured = @(& (script:Get-UxUnixTestFunction 'mkdir') $target 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Match 'File exists'
        $LASTEXITCODE | Should -Be 1
    }

    It 'mkdir without -p refuses to invent a missing parent' {
        $captured = @(& (script:Get-UxUnixTestFunction 'mkdir') (Join-Path $TestDrive 'noparent/child') 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Match 'No such file or directory'
        $LASTEXITCODE | Should -Be 1
    }
}

Describe 'touch: create and timestamp' {
    AfterEach { script:Restore-UxUnixState }

    It 'creates a missing file' {
        $target = Join-Path $TestDrive 'touched-new.txt'
        Remove-Item -LiteralPath $target -ErrorAction SilentlyContinue

        & touch $target

        Test-Path -LiteralPath $target -PathType Leaf | Should -BeTrue
        $LASTEXITCODE | Should -Be 0
    }

    It 'updates the timestamp of an existing file (explicit old value, no sleeping)' {
        $target = Join-Path $TestDrive 'touched-old.txt'
        Set-Content -LiteralPath $target -Value 'x'
        $old = Get-Date '2001-02-03T04:05:06'
        (Get-Item -LiteralPath $target).LastWriteTime = $old
        $before = (Get-Item -LiteralPath $target).LastWriteTime

        & touch $target

        $after = (Get-Item -LiteralPath $target).LastWriteTime
        $after | Should -BeGreaterThan $before -Because 'touch bumps LastWriteTime to now'
        $after.Year | Should -BeGreaterThan 2001
        $LASTEXITCODE | Should -Be 0
    }
}

Describe 'cp, mv and rm' {
    AfterEach { script:Restore-UxUnixState }

    It 'mv -f overwrites an existing target' {
        $source = Join-Path $TestDrive 'mv-source.txt'
        $target = Join-Path $TestDrive 'mv-target.txt'
        Set-Content -LiteralPath $source -Value 'new'
        Set-Content -LiteralPath $target -Value 'old'

        $captured = @(& (script:Get-UxUnixTestFunction 'mv') -f $source $target 2>&1)
        script:Test-UxUnixTestBindingError -Text (script:Get-UxUnixTestText -Items $captured) | Should -BeFalse

        (Get-Content -LiteralPath $target) | Should -Be 'new' -Because '-f removes the destination first, which 5.1 Move-Item -Force refuses to do'
        Test-Path -LiteralPath $source | Should -BeFalse
        $LASTEXITCODE | Should -Be 0
    }

    It 'mv without -f refuses to overwrite (documented divergence from GNU mv)' {
        $source = Join-Path $TestDrive 'mv-source2.txt'
        $target = Join-Path $TestDrive 'mv-target2.txt'
        Set-Content -LiteralPath $source -Value 'new'
        Set-Content -LiteralPath $target -Value 'old'

        $captured = @(& (script:Get-UxUnixTestFunction 'mv') $source $target 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Match 'destination exists'
        (Get-Content -LiteralPath $target) | Should -Be 'old'
        $LASTEXITCODE | Should -Be 1
    }

    It 'rm -r removes a tree' {
        $target = Join-Path $TestDrive 'rm-r-tree'
        New-Item -ItemType Directory -Path (Join-Path $target 'inner') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $target 'inner/f.txt') -Value 'x'

        $captured = @(& (script:Get-UxUnixTestFunction 'rm') -r $target 2>&1)
        script:Test-UxUnixTestBindingError -Text (script:Get-UxUnixTestText -Items $captured) | Should -BeFalse

        Test-Path -LiteralPath $target | Should -BeFalse
        $LASTEXITCODE | Should -Be 0
    }

    It 'rm refuses a directory without -r instead of prompting' {
        $target = Join-Path $TestDrive 'rm-plain-dir'
        New-Item -ItemType Directory -Path $target -Force | Out-Null

        $captured = @(& (script:Get-UxUnixTestFunction 'rm') $target 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Match 'Is a directory'
        Test-Path -LiteralPath $target | Should -BeTrue
        $LASTEXITCODE | Should -Be 1
    }
}

Describe 'rm: safety refusals' {
    AfterEach { script:Restore-UxUnixState }

    It 'refuses a drive or share root' {
        $root = '/'
        if ($env:OS -eq 'Windows_NT') { $root = 'C:\' }

        $captured = @(& (script:Get-UxUnixTestFunction 'rm') -r $root 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Match 'refusing to remove'
        $LASTEXITCODE | Should -Be 1
        Test-Path -LiteralPath $root | Should -BeTrue
    }

    It 'refuses the home directory' {
        $homeDirectory = [string]$HOME
        if ($homeDirectory -eq '') { $homeDirectory = [string]$env:USERPROFILE }
        $homeDirectory | Should -Not -BeNullOrEmpty -Because 'the refusal can only be tested where a home directory is known'

        $captured = @(& (script:Get-UxUnixTestFunction 'rm') -r $homeDirectory 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Match 'home directory'
        $LASTEXITCODE | Should -Be 1
        Test-Path -LiteralPath $homeDirectory | Should -BeTrue -Because 'the refusal must happen before Remove-Item runs'
    }

    It 'refuses . and .. in every spelling, and deletes nothing (B1)' {
        $dotdir = Join-Path $TestDrive 'rm-dotdir'
        New-Item -ItemType Directory -Path (Join-Path $dotdir 'inner') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $dotdir 'inner/keep.txt') -Value 'keep'

        Push-Location $dotdir
        try {
            foreach ($operand in @('.', './', '..', '../')) {
                $captured = @(& (script:Get-UxUnixTestFunction 'rm') -rf $operand 2>&1)
                $text = script:Get-UxUnixTestText -Items $captured

                $text | Should -Match 'refusing to remove' -Because ('{0} is refused by the shared gate' -f $operand)
                $text | Should -Match "it is '\.' or '\.\.'" -Because ("the gate names the '.'/'..' refusal for {0}" -f $operand)
                $LASTEXITCODE | Should -Be 1
            }
        } finally {
            Pop-Location
        }

        Test-Path -LiteralPath (Join-Path $dotdir 'inner/keep.txt') | Should -BeTrue -Because 'nothing was deleted, so the tree must be fully intact'
        $LASTEXITCODE | Should -Be 1
    }
}

Describe 'which, env, export, unset, ps and unzip' {
    AfterEach { script:Restore-UxUnixState }

    It 'which resolves a cmdlet' {
        $out = @(& which Get-ChildItem)
        $text = script:Get-UxUnixTestText -Items $out

        $text | Should -Match 'cmdlet'
        $LASTEXITCODE | Should -Be 0
    }

    It 'which resolves a function' {
        # A dedicated name: `ls` is an alias on Windows and an Application on Linux, so
        # the resolution order under test would differ per host.
        if (-not (Test-Path -LiteralPath 'Function:\zzuxwhichprobe')) {
            Set-Item -Path 'Function:\zzuxwhichprobe' -Value { 'probe' } -ErrorAction SilentlyContinue
        }
        $out = @(& (script:Get-UxUnixTestFunction 'which') zzuxwhichprobe)

        [string]$out[0] | Should -Be 'zzuxwhichprobe: function'
        $LASTEXITCODE | Should -Be 0
    }

    It 'which reports an unknown name with a non-zero exit code' {
        $captured = @(& which 'ux-no-such-command-xyz' 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Match 'no ux-no-such-command-xyz in'
        $LASTEXITCODE | Should -Be 1
    }

    It 'env prints NAME=VALUE lines' {
        $out = @(& env)

        $out.Count | Should -BeGreaterThan 0
        $labelled = @($out | Where-Object { [string]$_ -match '^[^=]+=' })
        $labelled.Count | Should -Be $out.Count -Because 'every env line is NAME=VALUE'
    }

    It 'env filters by name' {
        $name = 'HOME'
        if ($env:OS -eq 'Windows_NT') { $name = 'USERPROFILE' }

        $out = @(& env $name)

        @($out).Count | Should -Be 1
        [string]$out[0] | Should -Match ('^' + $name + '=')
    }

    It 'export then unset round-trips an environment variable' {
        & export 'UX_TEST_ROUNDTRIP=hello world'

        $env:UX_TEST_ROUNDTRIP | Should -Be 'hello world' -Because 'everything after the first = is the value'
        [string](@(& env UX_TEST_ROUNDTRIP)[0]) | Should -Be 'UX_TEST_ROUNDTRIP=hello world'
        $LASTEXITCODE | Should -Be 0

        & unset UX_TEST_ROUNDTRIP

        Test-Path -LiteralPath Env:UX_TEST_ROUNDTRIP | Should -BeFalse
        $LASTEXITCODE | Should -Be 0
    }

    It 'unzip -d extracts an archive into the named directory' {
        $source = Join-Path $TestDrive 'zip-src'
        New-Item -ItemType Directory -Path $source -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $source 'inside.txt') -Value 'zipped'
        $archive = Join-Path $TestDrive 'archive.zip'
        Compress-Archive -Path (Join-Path $source 'inside.txt') -DestinationPath $archive -Force

        $destination = Join-Path $TestDrive 'unzipped'
        $captured = @(& unzip -d $destination $archive 2>&1)
        script:Test-UxUnixTestBindingError -Text (script:Get-UxUnixTestText -Items $captured) | Should -BeFalse

        $LASTEXITCODE | Should -Be 0
        (Get-Content -LiteralPath (Join-Path $destination 'inside.txt')) | Should -Be 'zipped'
    }
}

Describe 'Object passthrough discipline' {
    AfterEach { script:Restore-UxUnixState }

    It 'ls and ps emit domain objects, never Format-* wrappers' {
        $items = @(& (script:Get-UxUnixTestFunction 'ls') $script:Fx)
        $items += @(& ps)

        $items.Count | Should -BeGreaterThan 0
        foreach ($item in $items) {
            $typeName = [string]$item.GetType().Name
            $typeName | Should -Not -Match '^Format' -Because 'formatting at the wrapper level would break Select-Object and Where-Object'
            $typeName | Should -Not -Be 'PSObject'
        }
    }
}

Describe 'rm: strict flags, -i and -WhatIf (F01)' {
    AfterEach { script:Restore-UxUnixState }

    # The realistic default for this container host (no terminal attached);
    # the interactive tests below override it per test.
    Mock Test-UxInteractive { $false }

    It 'rejects unknown flags without mutating (usage error, fixture byte-identical)' {
        foreach ($tokenSet in @(@('-Z'), @('-rfz'), @('-d'))) {
            $fixture = Join-Path $TestDrive 'rm-strict-fixture.txt'
            Set-Content -LiteralPath $fixture -Value 'must survive'
            $hashBefore = (Get-FileHash -LiteralPath $fixture).Hash

            $captured = @(& (script:Get-UxUnixTestFunction 'rm') @tokenSet $fixture 2>&1)
            $text = script:Get-UxUnixTestText -Items $captured

            $text | Should -Match "rm: unrecognized option '-" -Because ('combination rejected: {0}' -f ($tokenSet -join ' '))
            $text | Should -Match 'nothing was changed'
            $LASTEXITCODE | Should -Be 1
            Test-Path -LiteralPath $fixture | Should -BeTrue -Because 'a rejected rm must not touch its operand'
            (Get-FileHash -LiteralPath $fixture).Hash | Should -Be $hashBefore -Because 'the operand must survive byte-identical'
        }
    }

    It 'rejects common parameters with the pre-pass message, mutating nothing' {
        foreach ($token in @('-Confirm', '-Verbose', '-ErrorAction', '-WhatIf:maybe')) {
            $fixture = Join-Path $TestDrive 'rm-strict-param.txt'
            Set-Content -LiteralPath $fixture -Value 'must survive'
            $hashBefore = (Get-FileHash -LiteralPath $fixture).Hash

            $captured = @(& (script:Get-UxUnixTestFunction 'rm') $token $fixture 2>&1)
            $text = script:Get-UxUnixTestText -Items $captured

            $text | Should -Match "rm:" -Because ('{0} is rejected before any mutation' -f $token)
            if ($token -eq '-WhatIf:maybe') {
                $text | Should -Match 'only accepts the values' -Because 'a bogus -WhatIf value is a usage error'
            } else {
                $text | Should -Match 'not an advanced-function parameter here'
            }
            $LASTEXITCODE | Should -Be 1
            Test-Path -LiteralPath $fixture | Should -BeTrue
            (Get-FileHash -LiteralPath $fixture).Hash | Should -Be $hashBefore
        }
    }

    It 'rm -i in a non-interactive host refuses, the file survives, exit 1' {
        # Forced: on Windows a console-attached host reports "interactive" (documented
        # divergence 12), so the condition has to be mocked rather than inherited.
        Mock Test-UxInteractive { $false }
        $fixture = Join-Path $TestDrive 'rm-i-noint.txt'
        Set-Content -LiteralPath $fixture -Value 'keep me'

        $captured = @(& (script:Get-UxUnixTestFunction 'rm') -i $fixture 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Be 'rm: -i needs an interactive host; nothing was removed'
        $LASTEXITCODE | Should -Be 1
        Test-Path -LiteralPath $fixture | Should -BeTrue -Because 'the refusal must happen before any delete'
        (Get-Content -LiteralPath $fixture) | Should -Be 'keep me'
    }

    It 'rm -i interactive with an n answer keeps the file, exit 0' {
        Mock Test-UxInteractive { $true }
        Mock Read-Host { 'n' }
        $fixture = Join-Path $TestDrive 'rm-i-n.txt'
        Set-Content -LiteralPath $fixture -Value 'keep me'

        $captured = @(& (script:Get-UxUnixTestFunction 'rm') -i $fixture 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Be '' -Because 'a skipped operand is silent, like GNU rm -i answered n'
        $LASTEXITCODE | Should -Be 0
        Test-Path -LiteralPath $fixture | Should -BeTrue
        (Get-Content -LiteralPath $fixture) | Should -Be 'keep me'
        Should -Invoke Read-Host -Times 1 -Exactly -Because '-i prompts once per operand'
    }

    It 'rm -i interactive with a y answer deletes the file' {
        Mock Test-UxInteractive { $true }
        Mock Read-Host { 'y' }
        $fixture = Join-Path $TestDrive 'rm-i-y.txt'
        Set-Content -LiteralPath $fixture -Value 'delete me'

        $captured = @(& (script:Get-UxUnixTestFunction 'rm') -i $fixture 2>&1)

        Test-Path -LiteralPath $fixture | Should -BeFalse
        $LASTEXITCODE | Should -Be 0
        Should -Invoke Read-Host -Times 1 -Exactly
    }

    It 'rm -f -i prompts (last-given i) and an n answer keeps the file' {
        Mock Test-UxInteractive { $true }
        Mock Read-Host { 'n' }
        $fixture = Join-Path $TestDrive 'rm-lastgiven-1.txt'
        Set-Content -LiteralPath $fixture -Value 'one'

        $captured = @(& (script:Get-UxUnixTestFunction 'rm') -f -i $fixture 2>&1)

        Test-Path -LiteralPath $fixture | Should -BeTrue -Because '-i was given last, so the prompt (answered n) wins over -f'
        $LASTEXITCODE | Should -Be 0
        Should -Invoke Read-Host -Times 1 -Exactly
    }

    It 'rm -i -f does not prompt (last-given f) and deletes' {
        Mock Test-UxInteractive { $true }
        Mock Read-Host { 'n' }
        $fixture = Join-Path $TestDrive 'rm-lastgiven-2.txt'
        Set-Content -LiteralPath $fixture -Value 'two'

        $captured = @(& (script:Get-UxUnixTestFunction 'rm') -i -f $fixture 2>&1)

        Test-Path -LiteralPath $fixture | Should -BeFalse -Because '-f was given last, so it wins over -i'
        $LASTEXITCODE | Should -Be 0
        Should -Invoke Read-Host -Times 0 -Exactly
    }

    It 'rm -WhatIf prints would remove, leaves the file and tree intact, exit 0' {
        $fixture = Join-Path $TestDrive 'rm-whatif.txt'
        Set-Content -LiteralPath $fixture -Value 'keep me'

        $stdout = @(& (script:Get-UxUnixTestFunction 'rm') -WhatIf $fixture)
        ($stdout -join "`n") | Should -Match 'rm: would remove' -Because '-WhatIf reports on the success stream'
        $LASTEXITCODE | Should -Be 0
        Test-Path -LiteralPath $fixture | Should -BeTrue
        (Get-Content -LiteralPath $fixture) | Should -Be 'keep me'

        $tree = Join-Path $TestDrive 'rm-whatif-tree'
        New-Item -ItemType Directory -Path (Join-Path $tree 'inner') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $tree 'inner/f.txt') -Value 'x'
        $stdout = @(& (script:Get-UxUnixTestFunction 'rm') -r -WhatIf $tree)
        ($stdout -join "`n") | Should -Match 'rm: would remove'
        $LASTEXITCODE | Should -Be 0
        Test-Path -LiteralPath (Join-Path $tree 'inner/f.txt') | Should -BeTrue -Because 'the whole tree must survive the dry run'
    }

    It 'rm -WhatIf:$false deletes and -WhatIf:$true does not' {
        $fixture1 = Join-Path $TestDrive 'rm-whatif-false.txt'
        Set-Content -LiteralPath $fixture1 -Value 'a'
        $fixture2 = Join-Path $TestDrive 'rm-whatif-true.txt'
        Set-Content -LiteralPath $fixture2 -Value 'b'

        # Quoted on purpose: PowerShell's parser splits an unquoted
        # "-WhatIf:$false" into "-WhatIf:" + "False" before the wrapper sees
        # it, so only the single-token (quoted) form reaches the pre-pass.
        $captured = @(& (script:Get-UxUnixTestFunction 'rm') '-WhatIf:$false' $fixture1 2>&1)
        Test-Path -LiteralPath $fixture1 | Should -BeFalse -Because '-WhatIf:$false is an explicit real run'
        $LASTEXITCODE | Should -Be 0

        $captured = @(& (script:Get-UxUnixTestFunction 'rm') '-WhatIf:$true' $fixture2 2>&1)
        Test-Path -LiteralPath $fixture2 | Should -BeTrue -Because '-WhatIf:$true is a dry run'
        $LASTEXITCODE | Should -Be 0
    }

    It 'rm -i with -WhatIf: the dry run wins, no prompt' {
        Mock Test-UxInteractive { $true }
        Mock Read-Host { 'y' }
        $fixture = Join-Path $TestDrive 'rm-whatif-i.txt'
        Set-Content -LiteralPath $fixture -Value 'keep me'

        $stdout = @(& (script:Get-UxUnixTestFunction 'rm') -i -WhatIf $fixture)
        ($stdout -join "`n") | Should -Match 'rm: would remove'
        Test-Path -LiteralPath $fixture | Should -BeTrue
        $LASTEXITCODE | Should -Be 0
        Should -Invoke Read-Host -Times 0 -Exactly
    }

    It 'rm -WhatIf on a missing operand reports No such file, exit 1' {
        $captured = @(& (script:Get-UxUnixTestFunction 'rm') -WhatIf (Join-Path $TestDrive 'rm-whatif-missing.txt') 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Match 'No such file or directory'
        $LASTEXITCODE | Should -Be 1
    }
}

Describe 'rm: reparse guard (F03)' {
    AfterEach { script:Restore-UxUnixState }

    It 'refuses a tree containing a directory link when the guard is forced on (mock)' {
        Mock Test-UxReparseGuardRequired { $true }

        $targetDir = Join-Path $TestDrive 'rm-guard-target'
        New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $targetDir 'precious.txt') -Value 'precious'
        $tree = Join-Path $TestDrive 'rm-guard-tree'
        New-Item -ItemType Directory -Path (Join-Path $tree 'inner') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $tree 'inner/f.txt') -Value 'x'
        $link = Join-Path $tree 'link'
        $ok = script:New-UxUnixDirLink -Target $targetDir -LinkPath $link
        if (-not $ok) { Set-ItResult -Skipped -Because 'link creation needs privileges on this host' }
        try {
            $captured = @(& (script:Get-UxUnixTestFunction 'rm') -rf $tree 2>&1)
            $text = script:Get-UxUnixTestText -Items $captured

            $text | Should -Match 'refusing to remove'
            $text | Should -Match 'reparse point'
            $LASTEXITCODE | Should -Be 1
            Test-Path -LiteralPath (Join-Path $targetDir 'precious.txt') | Should -BeTrue -Because 'the link target must be intact'
            Test-Path -LiteralPath (Join-Path $tree 'inner/f.txt') | Should -BeTrue -Because 'nothing was deleted'
        } finally {
            script:Remove-UxUnixLink -LinkPath $link
        }
    }

    It 'refuses a tree containing a directory link with UX_REPARSE_GUARD=1 (no mock)' {
        $env:UX_REPARSE_GUARD = '1'

        $targetDir = Join-Path $TestDrive 'rm-guard-env-target'
        New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $targetDir 'precious.txt') -Value 'precious'
        $tree = Join-Path $TestDrive 'rm-guard-env-tree'
        New-Item -ItemType Directory -Path (Join-Path $tree 'inner') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $tree 'inner/f.txt') -Value 'x'
        $link = Join-Path $tree 'link'
        $ok = script:New-UxUnixDirLink -Target $targetDir -LinkPath $link
        if (-not $ok) { Set-ItResult -Skipped -Because 'link creation needs privileges on this host' }
        try {
            $captured = @(& (script:Get-UxUnixTestFunction 'rm') -rf $tree 2>&1)
            $text = script:Get-UxUnixTestText -Items $captured

            $text | Should -Match 'refusing to remove'
            $text | Should -Match 'reparse point'
            $LASTEXITCODE | Should -Be 1
            Test-Path -LiteralPath (Join-Path $targetDir 'precious.txt') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $tree 'inner/f.txt') | Should -BeTrue
        } finally {
            script:Remove-UxUnixLink -LinkPath $link
        }
    }

    It 'deletes a tree containing a directory link when the guard is off (pwsh 7 only)' {
        if ($PSVersionTable.PSVersion.Major -lt 6) {
            Set-ItResult -Skipped -Because 'the guard is on by default on Windows PowerShell 5.1; the pwsh 7 measurement covers this case'
        }
        Mock Test-UxReparseGuardRequired { $false }

        $targetDir = Join-Path $TestDrive 'rm-guard-off-target'
        New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $targetDir 'precious.txt') -Value 'precious'
        $tree = Join-Path $TestDrive 'rm-guard-off-tree'
        New-Item -ItemType Directory -Path (Join-Path $tree 'inner') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $tree 'inner/f.txt') -Value 'x'
        $link = Join-Path $tree 'link'
        $ok = script:New-UxUnixDirLink -Target $targetDir -LinkPath $link
        if (-not $ok) { Set-ItResult -Skipped -Because 'link creation needs privileges on this host' }
        try {
            $captured = @(& (script:Get-UxUnixTestFunction 'rm') -rf $tree 2>&1)

            Test-Path -LiteralPath $tree | Should -BeFalse -Because 'with the guard off, pwsh 7 Remove-Item -Recurse does not follow the link'
            $LASTEXITCODE | Should -Be 0
            Test-Path -LiteralPath (Join-Path $targetDir 'precious.txt') | Should -BeTrue -Because 'the link target is outside the tree and must survive'
        } finally {
            script:Remove-UxUnixLink -LinkPath $link
        }
    }

    It 'refuses an unreadable subtree with the guard forced on (cannot inspect)' {
        if ($env:OS -eq 'Windows_NT') {
            Set-ItResult -Skipped -Because 'chmod 000 is a POSIX mechanism; the fail-closed code path is host independent; POSIX is used as the probe here, and no ACL-based probe exists on Windows'
        }
        Mock Test-UxReparseGuardRequired { $true }

        $tree = Join-Path $TestDrive 'rm-locked-tree'
        $locked = Join-Path $tree 'locked'
        New-Item -ItemType Directory -Path $locked -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $locked 'f.txt') -Value 'x'
        Set-Content -LiteralPath (Join-Path $tree 'open.txt') -Value 'x'
        $null = & /bin/chmod 000 $locked
        try {
            if (script:Test-UxUnixTestStillListable -Path $locked) {
                Set-ItResult -Skipped -Because 'directory still enumerable after chmod 000 (running as root)'
            }
            $captured = @(& (script:Get-UxUnixTestFunction 'rm') -rf $tree 2>&1)
            $text = script:Get-UxUnixTestText -Items $captured

            $text | Should -Match 'refusing to remove'
            $text | Should -Match 'cannot inspect' -Because 'an unreadable subtree fails closed instead of being read as empty'
            $LASTEXITCODE | Should -Be 1
            Test-Path -LiteralPath (Join-Path $tree 'open.txt') | Should -BeTrue -Because 'nothing was deleted'
        } finally {
            $null = & /bin/chmod 755 $locked
        }
    }
}

Describe 'mv: strict flags and the destination table (F02)' {
    AfterEach { script:Restore-UxUnixState }

    Mock Test-UxInteractive { $false }

    It 'F02 regression: mv -f dir over a non-empty dir refuses, both trees intact' {
        $src = Join-Path $TestDrive 'f02-src'
        New-Item -ItemType Directory -Path $src -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $src 'new.txt') -Value 'new'
        $dest = Join-Path $TestDrive 'f02-dest'
        New-Item -ItemType Directory -Path (Join-Path $dest 'f02-src') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $dest 'f02-src/important-data.json') -Value '{"keep":true}'

        $captured = @(& (script:Get-UxUnixTestFunction 'mv') -f $src $dest 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Match 'cannot move'
        $text | Should -Match 'Directory not empty'
        $LASTEXITCODE | Should -Be 1
        Test-Path -LiteralPath (Join-Path $dest 'f02-src/important-data.json') | Should -BeTrue -Because 'the pre-existing destination tree must survive (F02)'
        Test-Path -LiteralPath (Join-Path $src 'new.txt') | Should -BeTrue -Because 'the source must survive too'
    }

    It 'dir over an EMPTY dir succeeds without -f (GNU parity)' {
        $src = Join-Path $TestDrive 'mv-empty-src'
        New-Item -ItemType Directory -Path $src -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $src 'a.txt') -Value 'a'
        $dest = Join-Path $TestDrive 'mv-empty-dest'
        New-Item -ItemType Directory -Path (Join-Path $dest 'mv-empty-src') -Force | Out-Null

        $captured = @(& (script:Get-UxUnixTestFunction 'mv') $src $dest 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Be '' -Because 'a successful mv is silent'
        $LASTEXITCODE | Should -Be 0
        Test-Path -LiteralPath (Join-Path $dest 'mv-empty-src/a.txt') | Should -BeTrue
        Test-Path -LiteralPath $src | Should -BeFalse
    }

    It 'dir over an EMPTY dir also succeeds with -f' {
        $src = Join-Path $TestDrive 'mv-emptyf-src'
        New-Item -ItemType Directory -Path $src -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $src 'a.txt') -Value 'a'
        $dest = Join-Path $TestDrive 'mv-emptyf-dest'
        New-Item -ItemType Directory -Path (Join-Path $dest 'mv-emptyf-src') -Force | Out-Null

        $captured = @(& (script:Get-UxUnixTestFunction 'mv') -f $src $dest 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Be ''
        $LASTEXITCODE | Should -Be 0
        Test-Path -LiteralPath (Join-Path $dest 'mv-emptyf-src/a.txt') | Should -BeTrue
        Test-Path -LiteralPath $src | Should -BeFalse
    }

    It 'dir over a file refuses, both intact' {
        $src = Join-Path $TestDrive 'mv-d2f-src'
        New-Item -ItemType Directory -Path $src -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $src 'a.txt') -Value 'a'
        $destFile = Join-Path $TestDrive 'mv-d2f-target.txt'
        Set-Content -LiteralPath $destFile -Value 'file'

        $captured = @(& (script:Get-UxUnixTestFunction 'mv') -f $src $destFile 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Match 'cannot overwrite non-directory'
        $LASTEXITCODE | Should -Be 1
        Test-Path -LiteralPath (Join-Path $src 'a.txt') | Should -BeTrue
        (Get-Content -LiteralPath $destFile) | Should -Be 'file'
    }

    It 'file over a dir refuses, both intact' {
        $srcFile = Join-Path $TestDrive 'mv-f2d-src.txt'
        Set-Content -LiteralPath $srcFile -Value 'file'
        $dest = Join-Path $TestDrive 'mv-f2d-dest'
        New-Item -ItemType Directory -Path (Join-Path $dest 'mv-f2d-src.txt') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $dest 'mv-f2d-src.txt/inner.txt') -Value 'inner'

        $captured = @(& (script:Get-UxUnixTestFunction 'mv') -f $srcFile $dest 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Match 'cannot overwrite directory'
        $LASTEXITCODE | Should -Be 1
        Test-Path -LiteralPath $srcFile | Should -BeTrue
        (Get-Content -LiteralPath (Join-Path $dest 'mv-f2d-src.txt/inner.txt')) | Should -Be 'inner'
    }

    It 'file over file: -f overwrites, plain refuses, -n refuses' {
        $src1 = Join-Path $TestDrive 'mv-f2f-1.txt'
        Set-Content -LiteralPath $src1 -Value 'new'
        $dst1 = Join-Path $TestDrive 'mv-f2f-1-dest.txt'
        Set-Content -LiteralPath $dst1 -Value 'old'
        $null = @(& (script:Get-UxUnixTestFunction 'mv') -f $src1 $dst1 2>&1)
        $LASTEXITCODE | Should -Be 0
        (Get-Content -LiteralPath $dst1) | Should -Be 'new' -Because '-f overwrites'
        Test-Path -LiteralPath $src1 | Should -BeFalse

        $src2 = Join-Path $TestDrive 'mv-f2f-2.txt'
        Set-Content -LiteralPath $src2 -Value 'new'
        $dst2 = Join-Path $TestDrive 'mv-f2f-2-dest.txt'
        Set-Content -LiteralPath $dst2 -Value 'old'
        $captured = @(& (script:Get-UxUnixTestFunction 'mv') $src2 $dst2 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured
        $text | Should -Match 'destination exists' -Because 'the documented divergence from GNU stays'
        $LASTEXITCODE | Should -Be 1
        (Get-Content -LiteralPath $dst2) | Should -Be 'old'
        Test-Path -LiteralPath $src2 | Should -BeTrue

        $src3 = Join-Path $TestDrive 'mv-f2f-3.txt'
        Set-Content -LiteralPath $src3 -Value 'new'
        $dst3 = Join-Path $TestDrive 'mv-f2f-3-dest.txt'
        Set-Content -LiteralPath $dst3 -Value 'old'
        $captured = @(& (script:Get-UxUnixTestFunction 'mv') -n $src3 $dst3 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured
        $text | Should -Match 'destination exists' -Because '-n (no-clobber) refuses'
        $LASTEXITCODE | Should -Be 1
        (Get-Content -LiteralPath $dst3) | Should -Be 'old'
        Test-Path -LiteralPath $src3 | Should -BeTrue
    }

    It 'mv -f -n does not overwrite but mv -n -f does (last-given wins)' {
        $src1 = Join-Path $TestDrive 'mv-lastgiven-1.txt'
        Set-Content -LiteralPath $src1 -Value 'new'
        $dst1 = Join-Path $TestDrive 'mv-lastgiven-1-dest.txt'
        Set-Content -LiteralPath $dst1 -Value 'old'
        $captured = @(& (script:Get-UxUnixTestFunction 'mv') -f -n $src1 $dst1 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured
        $text | Should -Match 'destination exists' -Because '-n was given last'
        $LASTEXITCODE | Should -Be 1
        (Get-Content -LiteralPath $dst1) | Should -Be 'old'
        Test-Path -LiteralPath $src1 | Should -BeTrue

        $src2 = Join-Path $TestDrive 'mv-lastgiven-2.txt'
        Set-Content -LiteralPath $src2 -Value 'new'
        $dst2 = Join-Path $TestDrive 'mv-lastgiven-2-dest.txt'
        Set-Content -LiteralPath $dst2 -Value 'old'
        $captured = @(& (script:Get-UxUnixTestFunction 'mv') -n -f $src2 $dst2 2>&1)
        $LASTEXITCODE | Should -Be 0
        (Get-Content -LiteralPath $dst2) | Should -Be 'new' -Because '-f was given last'
        Test-Path -LiteralPath $src2 | Should -BeFalse
    }

    It 'rejects an unknown flag without moving (usage error, fixture byte-identical)' {
        $fixture = Join-Path $TestDrive 'mv-strict-fixture.txt'
        Set-Content -LiteralPath $fixture -Value 'must survive'
        $hashBefore = (Get-FileHash -LiteralPath $fixture).Hash

        $captured = @(& (script:Get-UxUnixTestFunction 'mv') -Z $fixture 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Match "mv: unrecognized option '-Z'"
        $text | Should -Match 'nothing was changed'
        $LASTEXITCODE | Should -Be 1
        Test-Path -LiteralPath $fixture | Should -BeTrue
        (Get-FileHash -LiteralPath $fixture).Hash | Should -Be $hashBefore
    }

    It 'mv -i in a non-interactive host refuses, nothing moved, exit 1' {
        Mock Test-UxInteractive { $false }
        $src = Join-Path $TestDrive 'mv-i-noint.txt'
        Set-Content -LiteralPath $src -Value 'new'
        $dst = Join-Path $TestDrive 'mv-i-noint-dest.txt'
        Set-Content -LiteralPath $dst -Value 'old'

        $captured = @(& (script:Get-UxUnixTestFunction 'mv') -i $src $dst 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Be 'mv: -i needs an interactive host; nothing was moved'
        $LASTEXITCODE | Should -Be 1
        Test-Path -LiteralPath $src | Should -BeTrue
        (Get-Content -LiteralPath $dst) | Should -Be 'old'
    }

    It 'mv -i answered n leaves the destination intact, exit 0' {
        Mock Test-UxInteractive { $true }
        Mock Read-Host { 'n' }
        $src = Join-Path $TestDrive 'mv-i-n.txt'
        Set-Content -LiteralPath $src -Value 'new'
        $dst = Join-Path $TestDrive 'mv-i-n-dest.txt'
        Set-Content -LiteralPath $dst -Value 'old'

        $captured = @(& (script:Get-UxUnixTestFunction 'mv') -i $src $dst 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Be '' -Because 'a skipped source is silent, exit 0'
        $LASTEXITCODE | Should -Be 0
        (Get-Content -LiteralPath $dst) | Should -Be 'old'
        Test-Path -LiteralPath $src | Should -BeTrue
        Should -Invoke Read-Host -Times 1 -Exactly
    }

    It 'mv -i answered y overwrites the destination' {
        Mock Test-UxInteractive { $true }
        Mock Read-Host { 'y' }
        $src = Join-Path $TestDrive 'mv-i-y.txt'
        Set-Content -LiteralPath $src -Value 'new'
        $dst = Join-Path $TestDrive 'mv-i-y-dest.txt'
        Set-Content -LiteralPath $dst -Value 'old'

        $captured = @(& (script:Get-UxUnixTestFunction 'mv') -i $src $dst 2>&1)

        (Get-Content -LiteralPath $dst) | Should -Be 'new'
        Test-Path -LiteralPath $src | Should -BeFalse
        $LASTEXITCODE | Should -Be 0
        Should -Invoke Read-Host -Times 1 -Exactly
    }

    It 'mv -WhatIf prints would move and touches nothing' {
        # Fresh destination: the would-move line.
        $src = Join-Path $TestDrive 'mv-whatif.txt'
        Set-Content -LiteralPath $src -Value 'new'
        $dst = Join-Path $TestDrive 'mv-whatif-dest.txt'

        $stdout = @(& (script:Get-UxUnixTestFunction 'mv') -WhatIf $src $dst)
        ($stdout -join "`n") | Should -Match 'mv: would move' -Because 'the dry run reports on the success stream'
        $LASTEXITCODE | Should -Be 0
        Test-Path -LiteralPath $src | Should -BeTrue
        Test-Path -LiteralPath $dst | Should -BeFalse -Because 'a dry run never creates the destination'

        # Simulated overwrite (-f): would-move again, destination untouched.
        $src2 = Join-Path $TestDrive 'mv-whatif-2.txt'
        Set-Content -LiteralPath $src2 -Value 'new'
        $dst2 = Join-Path $TestDrive 'mv-whatif-2-dest.txt'
        Set-Content -LiteralPath $dst2 -Value 'old'
        $stdout = @(& (script:Get-UxUnixTestFunction 'mv') -WhatIf -f $src2 $dst2)
        ($stdout -join "`n") | Should -Match 'mv: would move'
        $LASTEXITCODE | Should -Be 0
        (Get-Content -LiteralPath $dst2) | Should -Be 'old'
        Test-Path -LiteralPath $src2 | Should -BeTrue

        # The refusals still run under -WhatIf: dir over a non-empty dir.
        $dsrc = Join-Path $TestDrive 'mv-whatif-dsrc'
        New-Item -ItemType Directory -Path $dsrc -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $dsrc 'a.txt') -Value 'a'
        $ddst = Join-Path $TestDrive 'mv-whatif-ddst'
        New-Item -ItemType Directory -Path (Join-Path $ddst 'mv-whatif-dsrc') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $ddst 'mv-whatif-dsrc/keep.txt') -Value 'keep'

        $captured = @(& (script:Get-UxUnixTestFunction 'mv') -WhatIf $dsrc $ddst 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured
        $text | Should -Match 'Directory not empty'
        $LASTEXITCODE | Should -Be 1
        Test-Path -LiteralPath (Join-Path $ddst 'mv-whatif-dsrc/keep.txt') | Should -BeTrue
    }

    It 'refuses a reparse-point destination (the link is never overwritten)' {
        $realFile = Join-Path $TestDrive 'mv-reparse-real.txt'
        Set-Content -LiteralPath $realFile -Value 'real'
        $linkDst = Join-Path $TestDrive 'mv-reparse-link'
        $ok = script:New-UxUnixDirLink -Target $realFile -LinkPath $linkDst
        if (-not $ok) { Set-ItResult -Skipped -Because 'link creation needs privileges on this host' }
        try {
            $src = Join-Path $TestDrive 'mv-reparse-src.txt'
            Set-Content -LiteralPath $src -Value 'src'

            $captured = @(& (script:Get-UxUnixTestFunction 'mv') -f $src $linkDst 2>&1)
            $text = script:Get-UxUnixTestText -Items $captured

            $text | Should -Match 'refusing to overwrite'
            $text | Should -Match 'it is a reparse point'
            $LASTEXITCODE | Should -Be 1
            Test-Path -LiteralPath $src | Should -BeTrue -Because 'the source must survive the refusal'
            (Get-Content -LiteralPath $realFile) | Should -Be 'real'
            Test-Path -LiteralPath $linkDst | Should -BeTrue -Because 'the link itself must not be deleted either'
        } finally {
            script:Remove-UxUnixLink -LinkPath $linkDst
        }
    }

    It 'detects a dangling-symlink destination through Get-Item, not Test-Path' {
        $dangling = Join-Path $TestDrive 'mv-dangling'
        $ok = script:New-UxUnixDirLink -Target (Join-Path $TestDrive 'no-such-target-xyz') -LinkPath $dangling
        if (-not $ok) { Set-ItResult -Skipped -Because 'link creation needs privileges on this host' }
        try {
            $src = Join-Path $TestDrive 'mv-dangling-src.txt'
            Set-Content -LiteralPath $src -Value 'src'

            $captured = @(& (script:Get-UxUnixTestFunction 'mv') -f $src $dangling 2>&1)
            $text = script:Get-UxUnixTestText -Items $captured

            $text | Should -Match 'it is a reparse point' -Because 'Get-Item -Force sees the dangling link; Test-Path alone would not'
            $LASTEXITCODE | Should -Be 1
            Test-Path -LiteralPath $src | Should -BeTrue
        } finally {
            script:Remove-UxUnixLink -LinkPath $dangling
        }
    }

    It 'keeps the same-file refusal and the multi-source rules' {
        $file = Join-Path $TestDrive 'mv-same.txt'
        Set-Content -LiteralPath $file -Value 'same'

        $captured = @(& (script:Get-UxUnixTestFunction 'mv') $file $file 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured
        $text | Should -Match 'are the same file'
        $LASTEXITCODE | Should -Be 1
        (Get-Content -LiteralPath $file) | Should -Be 'same'

        $m1 = Join-Path $TestDrive 'mv-multi-1.txt'
        Set-Content -LiteralPath $m1 -Value 'one'
        $m2 = Join-Path $TestDrive 'mv-multi-2.txt'
        Set-Content -LiteralPath $m2 -Value 'two'
        $mdir = Join-Path $TestDrive 'mv-multi-dest'
        New-Item -ItemType Directory -Path $mdir -Force | Out-Null

        $captured = @(& (script:Get-UxUnixTestFunction 'mv') $m1 $m2 $mdir 2>&1)
        $LASTEXITCODE | Should -Be 0
        Test-Path -LiteralPath (Join-Path $mdir 'mv-multi-1.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $mdir 'mv-multi-2.txt') | Should -BeTrue
        Test-Path -LiteralPath $m1 | Should -BeFalse
        Test-Path -LiteralPath $m2 | Should -BeFalse

        $m3 = Join-Path $TestDrive 'mv-multi-3.txt'
        Set-Content -LiteralPath $m3 -Value 'three'
        $m4 = Join-Path $TestDrive 'mv-multi-4.txt'
        Set-Content -LiteralPath $m4 -Value 'four'
        $mfile = Join-Path $TestDrive 'mv-multi-target.txt'
        Set-Content -LiteralPath $mfile -Value 'target'

        $captured = @(& (script:Get-UxUnixTestFunction 'mv') $m3 $m4 $mfile 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured
        $text | Should -Match 'is not a directory'
        $LASTEXITCODE | Should -Be 1
        Test-Path -LiteralPath $m3 | Should -BeTrue -Because 'nothing was moved'
        Test-Path -LiteralPath $m4 | Should -BeTrue
    }
}

Describe 'strict flags: the 19-wrapper table (F01)' {
    AfterEach { script:Restore-UxUnixState }

    It '<Name> rejects an unknown flag with the measured usage exit code' -ForEach @(
        @{ Name = 'ls'; ExitCode = 2 }
        @{ Name = 'll'; ExitCode = 2 }
        @{ Name = 'la'; ExitCode = 2 }
        @{ Name = 'cd'; ExitCode = 1 }
        @{ Name = 'touch'; ExitCode = 1 }
        @{ Name = 'mkdir'; ExitCode = 1 }
        @{ Name = 'rm'; ExitCode = 1 }
        @{ Name = 'mv'; ExitCode = 1 }
        @{ Name = 'grep'; ExitCode = 2 }
        @{ Name = 'find'; ExitCode = 1 }
        @{ Name = 'head'; ExitCode = 1 }
        @{ Name = 'tail'; ExitCode = 1 }
        @{ Name = 'wc'; ExitCode = 1 }
        @{ Name = 'which'; ExitCode = 1 }
        @{ Name = 'env'; ExitCode = 1 }
        @{ Name = 'export'; ExitCode = 1 }
        @{ Name = 'unset'; ExitCode = 1 }
        @{ Name = 'kill'; ExitCode = 1 }
        @{ Name = 'unzip'; ExitCode = 1 }
    ) {
        # The five mutating wrappers (rm, mv, mkdir, touch, unzip) must leave
        # their operand byte-identical on a rejection.
        $mutating = @('rm', 'mv', 'mkdir', 'touch', 'unzip')
        $tokens = @('-Z')
        $fixture = $null
        if ($mutating -contains $Name) {
            $fixture = Join-Path $TestDrive ('strictfx-' + $Name)
            Set-Content -LiteralPath $fixture -Value ('strict-fixture-' + $Name)
            $tokens = @('-Z', $fixture)
        }
        $hashBefore = $null
        if ($null -ne $fixture) { $hashBefore = (Get-FileHash -LiteralPath $fixture).Hash }

        $fn = script:Get-UxUnixTestFunction -Name $Name
        $fn | Should -Not -BeNullOrEmpty -Because ('{0} must be defined as a plain function by lib/30-unix.ps1' -f $Name)
        $captured = @(& $fn @tokens 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Match ("{0}: unrecognized option '-Z'" -f [regex]::Escape($Name))
        $LASTEXITCODE | Should -Be $ExitCode

        if ($null -ne $fixture) {
            Test-Path -LiteralPath $fixture | Should -BeTrue -Because ('a rejected {0} must not touch its operand' -f $Name)
            (Get-FileHash -LiteralPath $fixture).Hash | Should -Be $hashBefore -Because 'the operand must survive byte-identical'
        }
        if ($mutating -contains $Name) {
            $text | Should -Match 'nothing was changed'
        }
    }

    It '<0> rejects -WhatIf: not implemented for this command' -ForEach @(
        'ls', 'll', 'la', 'cd', 'touch', 'mkdir', 'grep', 'find', 'head', 'tail',
        'wc', 'which', 'env', 'export', 'unset', 'kill', 'unzip'
    ) {
        $mutating = @('rm', 'mv', 'mkdir', 'touch', 'unzip')
        $name = [string]$_
        $tokens = @('-WhatIf')
        $fixture = $null
        if ($mutating -contains $name) {
            $fixture = Join-Path $TestDrive ('strictwh-' + $name)
            Set-Content -LiteralPath $fixture -Value ('strict-whatif-' + $name)
            $tokens = @('-WhatIf', $fixture)
        }
        $hashBefore = $null
        if ($null -ne $fixture) { $hashBefore = (Get-FileHash -LiteralPath $fixture).Hash }

        $fn = script:Get-UxUnixTestFunction -Name $name
        $fn | Should -Not -BeNullOrEmpty
        $captured = @(& $fn @tokens 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Be ("{0}: -WhatIf is not implemented for this command" -f $name)
        # A rejected option is a usage error, so it uses the wrapper's own usage exit
        # code: 2 for ls/ll/la/grep (measured GNU), 1 for the rest.
        $expectedExit = 1
        if (@('ls', 'll', 'la', 'grep') -contains $name) { $expectedExit = 2 }
        $LASTEXITCODE | Should -Be $expectedExit

        if ($null -ne $fixture) {
            Test-Path -LiteralPath $fixture | Should -BeTrue -Because 'a rejected -WhatIf must not touch the operand'
            (Get-FileHash -LiteralPath $fixture).Hash | Should -Be $hashBefore
        }
    }

    It 'kill -Z 123 is rejected before anything is touched' {
        $captured = @(& (script:Get-UxUnixTestFunction 'kill') -Z 123 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Match "kill: unrecognized option '-Z'"
        $LASTEXITCODE | Should -Be 1
    }

    It 'kill accepts numeric and named signals (with or without the SIG prefix)' {
        # A nonexistent PID proves the flag was ACCEPTED: the error comes from
        # the process lookup, not from the flag allowlist.
        foreach ($flag in @('-9', '-15', '-TERM', '-SIGTERM', '-KILL')) {
            $captured = @(& (script:Get-UxUnixTestFunction 'kill') $flag 4194304 2>&1)
            $text = script:Get-UxUnixTestText -Items $captured

            $text | Should -Not -Match 'unrecognized option' -Because ('{0} must be an accepted signal flag' -f $flag)
            $text | Should -Match 'No such process' -Because ('{0} was accepted and the (missing) PID was looked up' -f $flag)
            $LASTEXITCODE | Should -Be 1
        }
    }

    It 'grep -r reports an unreadable subtree, keeps partial results, exits 2 (F03 class)' {
        if ($env:OS -eq 'Windows_NT') {
            Set-ItResult -Skipped -Because 'chmod 000 is a POSIX mechanism; the fail-closed code path is host independent; POSIX is used as the probe here, and no ACL-based probe exists on Windows'
        }
        $tree = Join-Path $TestDrive 'grep-locked'
        $locked = Join-Path $tree 'locked'
        New-Item -ItemType Directory -Path $locked -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $locked 'secret.txt') -Value 'the needle'
        Set-Content -LiteralPath (Join-Path $tree 'open.txt') -Value 'the needle here'
        $null = & /bin/chmod 000 $locked
        try {
            if (script:Test-UxUnixTestStillListable -Path $locked) {
                Set-ItResult -Skipped -Because 'directory still enumerable after chmod 000 (running as root)'
            }
            $captured = @(& (script:Get-UxUnixTestFunction 'grep') -r 'the needle' $tree 2>&1)
            $text = script:Get-UxUnixTestText -Items $captured

            $text | Should -Match 'open\.txt.*the needle here' -Because 'the reachable files still produce results'
            $text | Should -Match 'grep:' -Because 'the unreadable subtree is reported instead of vanishing'
            $text | Should -Not -Match 'secret\.txt' -Because 'the locked file is unreachable'
            $LASTEXITCODE | Should -Be 2
        } finally {
            $null = & /bin/chmod 755 $locked
        }
    }

    It 'find reports an unreadable subtree, keeps partial results, exits 2 (F03 class)' {
        if ($env:OS -eq 'Windows_NT') {
            Set-ItResult -Skipped -Because 'chmod 000 is a POSIX mechanism; the fail-closed code path is host independent; POSIX is used as the probe here, and no ACL-based probe exists on Windows'
        }
        $tree = Join-Path $TestDrive 'find-locked'
        $locked = Join-Path $tree 'locked'
        New-Item -ItemType Directory -Path $locked -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $locked 'secret.txt') -Value 'x'
        Set-Content -LiteralPath (Join-Path $tree 'open.txt') -Value 'x'
        $null = & /bin/chmod 000 $locked
        try {
            if (script:Test-UxUnixTestStillListable -Path $locked) {
                Set-ItResult -Skipped -Because 'directory still enumerable after chmod 000 (running as root)'
            }
            $captured = @(& (script:Get-UxUnixTestFunction 'find') $tree 2>&1)
            $text = script:Get-UxUnixTestText -Items $captured

            $text | Should -Match 'open\.txt' -Because 'the reachable entries are still printed'
            $text | Should -Match 'find:' -Because 'the unreadable subtree is reported instead of vanishing'
            $LASTEXITCODE | Should -Be 2
        } finally {
            $null = & /bin/chmod 755 $locked
        }
    }

    It 'every documented flag still parses (smoke)' {
        $lsFn = script:Get-UxUnixTestFunction -Name 'ls'
        $grepFn = script:Get-UxUnixTestFunction -Name 'grep'
        $headFn = script:Get-UxUnixTestFunction -Name 'head'
        $tailFn = script:Get-UxUnixTestFunction -Name 'tail'
        $findFn = script:Get-UxUnixTestFunction -Name 'find'
        $wcFn = script:Get-UxUnixTestFunction -Name 'wc'
        $unzipFn = script:Get-UxUnixTestFunction -Name 'unzip'

        @(& $lsFn -la $script:Fx).Count | Should -BeGreaterThan 0
        $LASTEXITCODE | Should -Be 0 -Because 'ls -la'

        $captured = @(& $grepFn -in 'Alpha' (Join-Path $script:Fx 'a.txt') 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured
        $text | Should -Match '1: alpha' -Because 'grep -in matches case-insensitively with line numbers'
        $LASTEXITCODE | Should -Be 0 -Because 'grep -in'

        @(& $headFn -3 (Join-Path $script:Fx 'nums.txt')).Count | Should -Be 3 -Because 'head -3'
        @(& $headFn -n5 (Join-Path $script:Fx 'nums.txt')).Count | Should -Be 5 -Because 'head -n5'

        @(& $tailFn -n 2 (Join-Path $script:Fx 'nums.txt')).Count | Should -Be 2 -Because 'tail -n 2'

        @(& $findFn $script:Fx -name 'a.txt').Count | Should -Be 1 -Because 'find -name'
        $LASTEXITCODE | Should -Be 0

        @(& $wcFn -l (Join-Path $script:Fx 'nums.txt')).Count | Should -Be 1 -Because 'wc -l'

        # unzip -od DEST (measured R26: the cluster tokenizes as flag o + value d=DEST)
        $zipSrc = Join-Path $TestDrive 'smoke-zip-src'
        New-Item -ItemType Directory -Path $zipSrc -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $zipSrc 'inside.txt') -Value 'zipped'
        $archive = Join-Path $TestDrive 'smoke-archive.zip'
        Compress-Archive -Path (Join-Path $zipSrc 'inside.txt') -DestinationPath $archive -Force
        $unzipDest = Join-Path $TestDrive 'smoke-unzip-dest'
        $captured = @(& $unzipFn -od $unzipDest $archive 2>&1)
        $LASTEXITCODE | Should -Be 0 -Because 'unzip -od DEST'
        (Get-Content -LiteralPath (Join-Path $unzipDest 'inside.txt')) | Should -Be 'zipped'
    }
}

Describe 'Every wrapper is a plain (non-advanced) function' {
    AfterEach { script:Restore-UxUnixState }

    It '<Name> has CmdletBinding = false' -ForEach @(
        @{ Name = 'ls' }
        @{ Name = 'll' }
        @{ Name = 'la' }
        @{ Name = 'cd' }
        @{ Name = 'touch' }
        @{ Name = 'mkdir' }
        @{ Name = 'rm' }
        @{ Name = 'mv' }
        @{ Name = 'grep' }
        @{ Name = 'find' }
        @{ Name = 'head' }
        @{ Name = 'tail' }
        @{ Name = 'wc' }
        @{ Name = 'which' }
        @{ Name = 'env' }
        @{ Name = 'export' }
        @{ Name = 'unset' }
        @{ Name = 'kill' }
        @{ Name = 'unzip' }
    ) {
        # -CommandType Function on purpose: on a stock host cd is still an alias for
        # Set-Location, and the alias would otherwise hide the wrapper.
        $command = Get-Command -Name $Name -CommandType Function -ErrorAction SilentlyContinue

        $command | Should -Not -BeNullOrEmpty -Because 'all 19 wrappers must be defined by lib/30-unix.ps1'
        [string]$command.CommandType | Should -Be 'Function'
        $command.CmdletBinding | Should -BeFalse -Because 'adding [CmdletBinding()] turns -rf, -la, -9 and -5 into parameter-binding errors'
    }

    It 'Invoke-UxLs (the internal listing body behind ls/ll/la) is a plain function' {
        $command = Get-Command -Name 'Invoke-UxLs' -CommandType Function -ErrorAction SilentlyContinue

        $command | Should -Not -BeNullOrEmpty -Because 'll and la keep working through the shared body when the ls wrapper is gated'
        $command.CmdletBinding | Should -BeFalse
    }
}

Describe 'Code-review regressions: destructive paths (F01-F03 follow-up)' {

    It 'mv -f refuses to move a file onto its own directory spelling instead of deleting it' {
        # Regression: the same-file test compared the operand text with the resolved
        # FullName, so "a.txt" vs "./a.txt" missed, the file-over-file branch removed
        # the destination (which was the source) and the move then failed - the file was
        # gone. GNU refuses both spellings up front.
        $dir = Join-Path $TestDrive ('samefile-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $null = New-Item -ItemType Directory -Force -Path $dir
        $file = Join-Path $dir 'a.txt'
        Set-Content -LiteralPath $file -Value 'payload'
        $hashBefore = (Get-FileHash -LiteralPath $file).Hash

        Push-Location $dir
        try {
            $mv = script:Get-UxUnixTestFunction 'mv'
            $captured = @(& $mv -f 'a.txt' '.' 2>&1)
            $text = script:Get-UxUnixTestText -Items $captured
        }
        finally {
            Pop-Location
        }

        $text | Should -Match 'are the same file'
        $LASTEXITCODE | Should -Be 1
        Test-Path -LiteralPath $file | Should -BeTrue -Because 'the source must never be deleted by its own move'
        (Get-FileHash -LiteralPath $file).Hash | Should -Be $hashBefore
    }

    It 'mv -f refuses ./a.txt as a destination for a.txt' {
        $dir = Join-Path $TestDrive ('samefile2-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $null = New-Item -ItemType Directory -Force -Path $dir
        $file = Join-Path $dir 'a.txt'
        Set-Content -LiteralPath $file -Value 'payload'

        Push-Location $dir
        try {
            $mv = script:Get-UxUnixTestFunction 'mv'
            $captured = @(& $mv -f 'a.txt' './a.txt' 2>&1)
            $text = script:Get-UxUnixTestText -Items $captured
        }
        finally {
            Pop-Location
        }

        $text | Should -Match 'are the same file'
        Test-Path -LiteralPath $file | Should -BeTrue
        (Get-Content -LiteralPath $file -Raw).Trim() | Should -Be 'payload'
    }

    It 'mv -n never replaces an existing destination, including an empty directory' {
        # GNU -n means "never clobber". The empty-directory branch used to ignore it.
        $base = Join-Path $TestDrive ('noclobber-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $source = Join-Path $base 'src'
        $target = Join-Path $base 'dst'
        $null = New-Item -ItemType Directory -Force -Path $source
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $target 'src')
        Set-Content -LiteralPath (Join-Path $source 'marker.txt') -Value 'source-marker'

        $mv = script:Get-UxUnixTestFunction 'mv'
        $captured = @(& $mv -n $source $target 2>&1)
        $text = script:Get-UxUnixTestText -Items $captured

        $text | Should -Match 'destination exists'
        $LASTEXITCODE | Should -Be 1
        Test-Path -LiteralPath (Join-Path $target 'src') | Should -BeTrue -Because 'the empty destination directory must survive -n'
        Test-Path -LiteralPath (Join-Path $target 'src/marker.txt') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $source 'marker.txt') | Should -BeTrue
    }

    It 'rm refuses an operand whose last component is . or ..' {
        # GNU: "refusing to remove '.' or '..' directory" - because victim/sub/.. means
        # victim, and the user did not write victim.
        $base = Join-Path $TestDrive ('dotsuffix-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $victim = Join-Path $base 'victim'
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $victim 'sub')
        Set-Content -LiteralPath (Join-Path $victim 'keep.txt') -Value 'keep'

        $rm = script:Get-UxUnixTestFunction 'rm'
        foreach ($operand in @((Join-Path $victim 'sub/..'), (Join-Path $victim '.'), (Join-Path $victim 'sub/.'))) {
            $captured = @(& $rm -rf $operand 2>&1)
            $text = script:Get-UxUnixTestText -Items $captured
            $text | Should -Match "refusing to remove" -Because ('{0} has a dot last component' -f $operand)
            $LASTEXITCODE | Should -Be 1
        }

        Test-Path -LiteralPath (Join-Path $victim 'keep.txt') | Should -BeTrue -Because 'nothing may be removed through a dot suffix'
    }
}
