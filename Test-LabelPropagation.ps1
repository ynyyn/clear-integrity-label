<#
.SYNOPSIS
    Reproduce how a mandatory label set on (or removed from) a directory reaches its children,
    with and without WRITE_OWNER on those children. Non-elevated PowerShell, scratch directory only.
    The root DACL is pinned (inheritance removed) so the outcome does not depend on the parent folder.

.DESCRIPTION
    For each case it builds a fresh tree (root, an existing file, an existing subdirectory
    with a file), grants the current user Full Control on the root (inheritable or not),
    sets an inheritable Low label on the ROOT ONLY, creates one new file, then removes the
    label from the ROOT ONLY. After each step it prints the label of every object.

    Expected (Windows 10/11):
      noninherit : existing children never get the label; the new file inherits it at
                   creation and keeps it after the root is cleared.
      inherit    : Windows propagates both the set and the clear to every child.

.NOTES
    Tested 2026-12-02 on Windows 10 22H2 (19045.6466), Windows PowerShell 5.1, non-elevated.
    Independent of DSH: it sets and clears its own labels in a scratch directory.

.EXAMPLE
    .\Test-LabelPropagation.ps1
#>
param([string]$Base = (Join-Path ([IO.Path]::GetTempPath()) ("label-test-" + [guid]::NewGuid().ToString('N'))))

$ErrorActionPreference = 'Stop'
Add-Type -Namespace LabelTest -Name Api -MemberDefinition @'
[DllImport("advapi32.dll", CharSet=CharSet.Unicode)]
public static extern uint SetNamedSecurityInfoW(string name, int type, uint info,
    IntPtr owner, IntPtr group, IntPtr dacl, byte[] sacl);
'@

# ACL header (rev 2, size 28, 1 ACE) + SYSTEM_MANDATORY_LABEL_ACE (type 0x11, OI|CI, size 20,
# mask NO_WRITE_UP) + SID S-1-16-4096 (Low).
$lowLabel = [byte[]](2,0,28,0,1,0,0,0, 0x11,3,20,0, 1,0,0,0, 1,1,0,0,0,0,0,16, 0,16,0,0)
$noLabel  = [byte[]](2,0,8,0,0,0,0,0)

function Set-RootLabel([string]$p, [byte[]]$acl) {
    # Plain SetNamedSecurityInfo on the root only; 0x10 = LABEL_SECURITY_INFORMATION.
    $rc = [LabelTest.Api]::SetNamedSecurityInfoW($p, 1, 0x10, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero, $acl)
    if ($rc -ne 0) { throw "SetNamedSecurityInfoW returned $rc" }
}
function Show-Labels([string]$root) {
    foreach ($rel in '.', 'old.txt', 'olddir', 'olddir\deep.txt', 'new.txt') {
        $p = Join-Path $root $rel
        if (-not (Test-Path -LiteralPath $p)) { continue }
        $m = (icacls $p | Select-String 'S-1-16-4096:\S*|Low Mandatory Level:\S*').Matches
        '    {0,-16} {1}' -f $rel, $(if ($m) { $m[0].Value } else { '(no label)' })
    }
}

foreach ($case in 'noninherit', 'inherit') {
    $root = Join-Path $Base $case
    New-Item -ItemType Directory -Path (Join-Path $root 'olddir') -Force | Out-Null
    'x' | Set-Content (Join-Path $root 'old.txt')
    'x' | Set-Content (Join-Path $root 'olddir\deep.txt')
    # Pin the root DACL so the result does not depend on where $Base lives (under the user
    # profile you usually inherit Full Control, i.e. WRITE_OWNER, on everything already).
    # Mirrors a typical non-profile drive: Administrators/SYSTEM Full, Authenticated Users Modify.
    $grant = if ($case -eq 'inherit') { "${env:USERNAME}:(OI)(CI)F" } else { "${env:USERNAME}:F" }
    icacls $root /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' '*S-1-5-11:(OI)(CI)M' $grant | Out-Null
    foreach ($child in 'old.txt', 'olddir', 'olddir\deep.txt') { icacls (Join-Path $root $child) /reset | Out-Null }

    "== $case  (root grant: $grant)"
    '  after setting the label on the root, then creating new.txt:'
    Set-RootLabel $root $lowLabel
    'x' | Set-Content (Join-Path $root 'new.txt')
    Show-Labels $root
    '  after removing the label from the root:'
    Set-RootLabel $root $noLabel
    Show-Labels $root
}

Remove-Item -LiteralPath $Base -Recurse -Force
