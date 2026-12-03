#Requires -Version 5.1
<#
    Pester 5 suite for the shared filesystem safety helpers (PLAN-HARDENING.md
    section 6, subsystem B) in lib/00-core.ps1:

      * Test-UxProtectedPath       - the single path-refusal gate for
                                     destructive operands (separator-only root,
                                     drive root, UNC share root, $HOME, and
                                     '.'/'..' in any spelling);
      * Test-UxTreeSafeToRemove    - the fail-closed level-order tree
                                     inspection (reparse point, unreadable
                                     subtree) used by rm and ux uninstall;
      * Test-UxReparseGuardRequired - when that strict inspection must run
                                     (Windows PowerShell 5.1, or any host with
                                     UX_REPARSE_GUARD=1).

    Environment notes that shape the fixtures:

      * Directory links are created with New-Item -ItemType Junction on
        Windows (unprivileged, present on 5.1) and -ItemType SymbolicLink
        elsewhere. When creation fails, the affected test skips with
        'link creation needs privileges on this host' instead of passing
        silently (PLAN-HARDENING.md H0).
      * The unreadable-subdirectory case needs POSIX permissions: it skips on
        Windows and also when the chmod 000 directory is still enumerable
        (i.e. the suite runs as root).
      * lib/00-core.ps1 reassigns $global:Ux at top level, so this file saves
        the state the dot-source creates and puts that exact object back after
        every test (the same pattern as test/10-Core.Tests.ps1).
      * The 100-level-deep tree lives in the platform temp directory instead
        of $TestDrive: a 100-deep chain under the Windows Pester TestDrive
        path would exceed MAX_PATH (260).
#>

BeforeAll {
    $script:Root = Split-Path -Parent $PSScriptRoot
    if (-not $script:Root) { $script:Root = Split-Path -Parent $MyInvocation.MyCommand.Path }
    $script:CorePath = Join-Path $script:Root 'lib/00-core.ps1'
    $script:ArgsPath = Join-Path $script:Root 'lib/05-args.ps1'

    . $script:CorePath
    . $script:ArgsPath

    # The $global:Ux the dot-source just created; AfterEach puts this exact
    # object back so the other test files see the state they expect.
    $script:OriginalState = $global:Ux

    # The one environment variable these tests touch: captured once, restored
    # after every test.
    $envItem = Get-Item -Path 'Env:UX_REPARSE_GUARD' -ErrorAction SilentlyContinue
    if ($null -ne $envItem) { $script:GuardEnvBaseline = [string]$envItem.Value }
    else { $script:GuardEnvBaseline = $null }

    # Shared fixtures ($TestDrive is cleaned up with the file container).
    $script:Fx = Join-Path $TestDrive 'fsfx'
    $script:CleanTree = Join-Path $script:Fx 'clean'
    $script:CleanD1 = Join-Path $script:CleanTree 'd1'
    $script:CleanD2 = Join-Path $script:CleanD1 'd2'
    $script:CleanFile = Join-Path $script:CleanD2 'leaf.txt'
    $script:LinkTarget = Join-Path $script:Fx 'link-target'
    $script:LinkTargetFile = Join-Path $script:LinkTarget 'payload.txt'
    $script:LinkTree = Join-Path $script:Fx 'link-tree'
    $script:CycleReal = Join-Path $script:Fx 'cycle-real'
    $script:CycleTree = Join-Path $script:Fx 'cycle-tree'
    $script:LockTree = Join-Path $script:Fx 'lock-tree'
    $script:LockSub = Join-Path $script:LockTree 'locked'
    $script:PlainFile = Join-Path $script:Fx 'plain.txt'

    $null = New-Item -ItemType Directory -Path $script:CleanD2 -Force
    $null = New-Item -ItemType Directory -Path $script:LinkTarget -Force
    $null = New-Item -ItemType Directory -Path $script:LinkTree -Force
    $null = New-Item -ItemType Directory -Path $script:CycleReal -Force
    $null = New-Item -ItemType Directory -Path $script:CycleTree -Force
    $null = New-Item -ItemType Directory -Path $script:LockSub -Force
    Set-Content -LiteralPath $script:CleanFile -Value 'leaf'
    Set-Content -LiteralPath $script:LinkTargetFile -Value 'payload'
    Set-Content -LiteralPath $script:PlainFile -Value 'plain'

    # The deep tree (platform temp dir, cleaned up in AfterAll). Single-letter
    # level names keep the deepest path well under MAX_PATH on Windows.
    $script:TmpRoot = [string]$env:TEMP
    if ($script:TmpRoot -eq '') { $script:TmpRoot = '/tmp' }
    $script:DeepRoot = Join-Path $script:TmpRoot ('uxfsdeep-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $deepPath = $script:DeepRoot
    for ($i = 1; $i -le 100; $i++) {
        $deepPath = Join-Path $deepPath 'd'
        $null = New-Item -ItemType Directory -Path $deepPath -Force
    }
    $script:DeepLeaf = $deepPath

    function script:New-UxFsSafetyDirLink {
        # Creates a directory link at $LinkPath pointing at $Target.
        # Returns $true on success, $false when the host cannot create links;
        # the caller then skips with the documented reason.
        param([string]$Target, [string]$LinkPath)
        $itemType = 'SymbolicLink'
        if ($env:OS -eq 'Windows_NT') { $itemType = 'Junction' }
        try {
            $null = New-Item -ItemType $itemType -Path $LinkPath -Target $Target -Force -ErrorAction Stop
            return $true
        } catch {
            try { Remove-Item -LiteralPath $LinkPath -Force -ErrorAction SilentlyContinue } catch { }
            return $false
        }
    }

    function script:Remove-UxFsSafetyLink {
        # Removes a directory link (never -Recurse: that is the very thing the
        # helpers under test must not do to a reparse point). Empty paths are a no-op:
        # a fixture whose link creation was skipped still calls this in cleanup.
        param([string]$LinkPath)
        if ($null -eq $LinkPath -or $LinkPath -eq '') { return }
        try { Remove-Item -LiteralPath $LinkPath -Force -ErrorAction SilentlyContinue } catch { }
    }

    function script:Restore-UxFsSafetyState {
        # Pester 5 does not support a file-level AfterEach, so every Describe
        # calls this from its own AfterEach (the pattern the save/restore in
        # test/10-Core.Tests.ps1:204-228 encodes).
        $global:Ux = $script:OriginalState
        if ($null -ne $script:GuardEnvBaseline) {
            Set-Item -Path 'Env:UX_REPARSE_GUARD' -Value $script:GuardEnvBaseline -ErrorAction SilentlyContinue
        } else {
            Remove-Item -Path 'Env:UX_REPARSE_GUARD' -ErrorAction SilentlyContinue
        }
    }
}

AfterAll {
    # The deep tree lives outside $TestDrive; remove it. Also sweep any link a
    # test may have left behind when an assertion failed before its own
    # cleanup, so Pester's $TestDrive removal never sees a reparse point.
    Remove-Item -LiteralPath $script:DeepRoot -Recurse -Force -ErrorAction SilentlyContinue
    foreach ($dir in @($script:LinkTree, $script:CycleReal, $script:CycleTree)) {
        foreach ($entry in @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue)) {
            # Attribute first: Windows reports LinkType on every item, so the presence
            # test alone would treat ordinary files as links here too.
            $isLink = $false
            if (([string]$entry.Attributes) -match 'ReparsePoint') { $isLink = $true }
            if (-not $isLink) {
                try {
                    $linkType = $entry.PSObject.Properties['LinkType']
                    if ($null -ne $linkType -and $null -ne $linkType.Value -and ([string]$linkType.Value) -ne '') { $isLink = $true }
                } catch { }
            }
            if ($isLink) { Remove-Item -LiteralPath ([string]$entry.FullName) -Force -ErrorAction SilentlyContinue }
        }
    }
}

Describe 'Test-UxProtectedPath: the shared path refusal gate' {

    AfterEach {
        script:Restore-UxFsSafetyState
    }

    It 'refuses a path made only of separators (on every host)' {
        foreach ($p in @('/', '//', '\', '\\', '///')) {
            $r = Test-UxProtectedPath -Path $p
            $r.Ok | Should -BeFalse -Because ('{0} is a root path' -f $p)
            $r.Reason | Should -Be 'it is a root path'
        }
    }

    It 'refuses a drive root (on every host, per plan edge case 11)' {
        foreach ($p in @('C:', 'c:', 'C:/', 'C:\')) {
            $r = Test-UxProtectedPath -Path $p
            $r.Ok | Should -BeFalse -Because ('{0} is a drive root' -f $p)
            $r.Reason | Should -Be 'it is a drive root'
        }
    }

    It 'refuses a UNC share root but not a path below the share' {
        foreach ($p in @('\\server\share', '//server/share', '\\server\share\')) {
            $r = Test-UxProtectedPath -Path $p
            $r.Ok | Should -BeFalse -Because ('{0} is a share root' -f $p)
            $r.Reason | Should -Be 'it is a share root'
        }
        $sub = Test-UxProtectedPath -Path '\\server\share\sub'
        $sub.Ok | Should -BeTrue -Because 'only the share root itself is refused'
    }

    It 'refuses the home directory (raw and via -Item)' {
        if (-not $HOME) { Set-ItResult -Skipped -Because 'no home directory on this host' }
        $r = Test-UxProtectedPath -Path $HOME
        $r.Ok | Should -BeFalse
        $r.Reason | Should -Be 'it is the home directory'
        $r2 = Test-UxProtectedPath -Path ($HOME + '/')
        $r2.Ok | Should -BeFalse -Because 'trailing separators must not hide the home'
        $homeItem = Get-Item -LiteralPath $HOME -Force -ErrorAction Stop
        $r3 = Test-UxProtectedPath -Path $HOME -Item $homeItem
        $r3.Ok | Should -BeFalse
        $r3.Reason | Should -Be 'it is the home directory'
    }

    It 'refuses . and .. in every spelling' {
        foreach ($p in @('.', './', '..', '../', '.\', '..\')) {
            $r = Test-UxProtectedPath -Path $p
            $r.Ok | Should -BeFalse -Because ('{0} must be refused' -f $p)
            $r.Reason | Should -Be 'it is ''.'' or ''..'''
        }
    }

    It 'allows an ordinary path and returns the normalised FullName' {
        $file = $script:PlainFile
        $expected = $file -replace '\\', '/'
        $r = Test-UxProtectedPath -Path $file
        $r.Ok | Should -BeTrue
        $r.Reason | Should -Be ''
        $r.FullName | Should -Be $expected

        $r2 = Test-UxProtectedPath -Path ($file + '/')
        $r2.Ok | Should -BeTrue
        $r2.FullName | Should -Be $expected -Because 'trailing separators are stripped'

        $fi = Get-Item -LiteralPath $file -Force -ErrorAction Stop
        $r3 = Test-UxProtectedPath -Path $file -Item $fi
        $r3.Ok | Should -BeTrue
        $r3.FullName | Should -Be $expected
    }

    It 'never throws (null item, empty operand)' {
        $r = Test-UxProtectedPath -Path $script:PlainFile -Item $null
        $r.Ok | Should -BeTrue
        $r2 = Test-UxProtectedPath -Path ''
        $r2.Ok | Should -BeTrue
    }
}

Describe 'Test-UxTreeSafeToRemove: the fail-closed tree inspection' {

    AfterEach {
        script:Restore-UxFsSafetyState
    }

    It 'reports a clean tree as safe' {
        $r = Test-UxTreeSafeToRemove -Item (Get-Item -LiteralPath $script:CleanTree -Force -ErrorAction Stop)
        $r.Safe | Should -BeTrue
        $r.Reason | Should -Be ''
    }

    It 'reports a tree containing a directory link as unsafe, mentioning the reparse point' {
        $link = Join-Path $script:LinkTree 'link'
        $ok = script:New-UxFsSafetyDirLink -Target $script:LinkTarget -LinkPath $link
        if (-not $ok) { Set-ItResult -Skipped -Because 'link creation needs privileges on this host' }
        try {
            $r = Test-UxTreeSafeToRemove -Item (Get-Item -LiteralPath $script:LinkTree -Force -ErrorAction Stop)
            $r.Safe | Should -BeFalse -Because 'a directory link in the tree must fail the inspection closed'
            $r.Reason | Should -Match 'reparse point'
            # the inspection is read-only: the link target is intact
            Test-Path -LiteralPath $script:LinkTargetFile | Should -BeTrue
        }
        finally {
            script:Remove-UxFsSafetyLink -LinkPath $link
        }
    }

    It 'never descends into a link whose target also contains a link (level-order invariant)' {
        $realLink = Join-Path $script:CycleReal 'self'
        $treeLink = Join-Path $script:CycleTree 'link'
        $ok1 = script:New-UxFsSafetyDirLink -Target $script:CycleReal -LinkPath $realLink
        $ok2 = script:New-UxFsSafetyDirLink -Target $script:CycleReal -LinkPath $treeLink
        if (-not $ok1 -or -not $ok2) { Set-ItResult -Skipped -Because 'link creation needs privileges on this host' }
        try {
            $r = Test-UxTreeSafeToRemove -Item (Get-Item -LiteralPath $script:CycleTree -Force -ErrorAction Stop)
            $r.Safe | Should -BeFalse
            $r.Reason | Should -Match 'reparse point'
            $r.Reason | Should -Match ([regex]::Escape($treeLink)) -Because 'level order reports the first link encountered'
            $r.Reason | Should -Not -Match ([regex]::Escape($realLink)) -Because 'descending into the link would reach the target''s own link'
        }
        finally {
            script:Remove-UxFsSafetyLink -LinkPath $treeLink
            script:Remove-UxFsSafetyLink -LinkPath $realLink
        }
    }

    It 'refuses the link itself when it is the inspected item' {
        $link = Join-Path $script:LinkTree 'rootlink'
        $ok = script:New-UxFsSafetyDirLink -Target $script:LinkTarget -LinkPath $link
        if (-not $ok) { Set-ItResult -Skipped -Because 'link creation needs privileges on this host' }
        try {
            $r = Test-UxTreeSafeToRemove -Item (Get-Item -LiteralPath $link -Force -ErrorAction Stop)
            $r.Safe | Should -BeFalse -Because 'a top-level reparse operand is refused before enumeration'
            $r.Reason | Should -Match 'reparse point'
            Test-Path -LiteralPath $script:LinkTargetFile | Should -BeTrue -Because 'the target must stay intact'
        }
        finally {
            script:Remove-UxFsSafetyLink -LinkPath $link
        }
    }

    It 'reports an unreadable subdirectory as unsafe (cannot inspect)' {
        if ($env:OS -eq 'Windows_NT') {
            Set-ItResult -Skipped -Because 'chmod 000 is a POSIX mechanism; Windows permission refusal is covered by the CI matrix'
        }
        $null = & /bin/chmod 000 $script:LockSub
        try {
            $stillListable = $true
            try { $null = @(Get-ChildItem -LiteralPath $script:LockSub -Force -ErrorAction Stop) } catch { $stillListable = $false }
            if ($stillListable) {
                Set-ItResult -Skipped -Because 'directory still enumerable after chmod 000 (running as root)'
            }
            $r = Test-UxTreeSafeToRemove -Item (Get-Item -LiteralPath $script:LockTree -Force -ErrorAction Stop)
            $r.Safe | Should -BeFalse -Because 'an unreadable subtree must fail the inspection closed, never read as empty'
            $r.Reason | Should -Match 'cannot inspect'
            $r.Reason | Should -Match ([regex]::Escape($script:LockSub))
        }
        finally {
            $null = & /bin/chmod 755 $script:LockSub
        }
    }

    It 'treats a plain file as safe (no tree to inspect)' {
        $r = Test-UxTreeSafeToRemove -Item (Get-Item -LiteralPath $script:PlainFile -Force -ErrorAction Stop)
        $r.Safe | Should -BeTrue
        $r.Reason | Should -Be ''
    }

    It 'treats a missing item as safe (never throws)' {
        $r = Test-UxTreeSafeToRemove -Item $null
        $r.Safe | Should -BeTrue
        $r.Reason | Should -Be ''
    }

    It 'completes a 100-level-deep tree' {
        $r = Test-UxTreeSafeToRemove -Item (Get-Item -LiteralPath $script:DeepRoot -Force -ErrorAction Stop)
        $r.Safe | Should -BeTrue -Because 'the two-array level-order walk must finish a 100-level chain'
        $r.Reason | Should -Be ''
        Test-Path -LiteralPath $script:DeepLeaf | Should -BeTrue -Because 'the inspection is read-only'
    }
}

Describe 'Test-UxReparseGuardRequired: when the strict inspection runs' {

    AfterEach {
        script:Restore-UxFsSafetyState
    }

    It 'equals the documented expression (version major < 6, or UX_REPARSE_GUARD=1)' {
        $expected = $false
        if ($PSVersionTable.PSVersion.Major -lt 6) { $expected = $true }
        if ($env:UX_REPARSE_GUARD -eq '1') { $expected = $true }
        Test-UxReparseGuardRequired | Should -Be $expected
    }

    It 'is true with UX_REPARSE_GUARD=1 on any host' {
        $env:UX_REPARSE_GUARD = '1'
        Test-UxReparseGuardRequired | Should -BeTrue -Because 'the environment variable opts pwsh 7 into the strict scan'
    }
}

Describe 'Test-UxProtectedPath: dot suffixes (code-review regression)' {

    AfterEach {
        try { script:Restore-UxFsSafetyState } catch { }
    }

    It 'refuses an operand whose LAST component is . or ..' {
        # "victim/sub/.." means "victim": GNU refuses instead of deleting what the user
        # did not name. The whole-operand check alone missed this.
        $base = Join-Path $TestDrive ('dots-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $nested = Join-Path $base 'sub'
        $null = New-Item -ItemType Directory -Force -Path $nested

        foreach ($operand in @((Join-Path $base 'sub/..'), (Join-Path $base '.'), (Join-Path $nested 'sub/../..'), (Join-Path $nested '.'))) {
            $result = Test-UxProtectedPath -Path $operand
            $result.Ok | Should -BeFalse -Because ('{0} ends in a dot component' -f $operand)
            $result.Reason | Should -Match "it is" -Because 'the reason names the dot component'
        }
    }

    It 'still allows an ordinary nested path' {
        $base = Join-Path $TestDrive ('okpath-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $leaf = Join-Path $base 'leaf'
        $null = New-Item -ItemType Directory -Force -Path $leaf

        $result = Test-UxProtectedPath -Path $leaf
        $result.Ok | Should -BeTrue
    }
}
