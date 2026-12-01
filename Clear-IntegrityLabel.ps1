<#
.SYNOPSIS
    Truly remove the mandatory integrity label from a file or directory tree,
    restoring the default "no label" state instead of writing an explicit Medium label.

.DESCRIPTION
    icacls /setintegritylevel, the Explorer security dialog and Set-Acl can only SET a label.
    None of them can remove one. This script calls the Win32 API directly with
    LABEL_SECURITY_INFORMATION and an EMPTY SACL, which deletes the label ACE.
    An object without a label is treated by Windows as implicit Medium + NoWriteUp,
    exactly as it was before anything touched it.

    You only point it at the root. Inherited "(I)" label ACEs are stored on every child,
    but Windows re-propagates them itself when the root changes, so one call clears the
    whole tree. Explicit labels set directly on a child are left alone.
    That propagation needs WRITE_OWNER on each child and silently skips the ones you lack
    it on; this script uses TreeSetNamedSecurityInfo so skipped objects are reported.
    Objects that could not be written but carry no label anyway are not reported.
    Rerun from an elevated PowerShell to clear the reported ones.

    Exit codes: 0 = whole tree clean; 1 = partial (labeled leftovers listed, nothing rolled back);
    2 = the root itself still has a label (typically inherited from a parent: run it on that parent);
    3 = the call failed on the root.

.NOTES
    Tested 2026-12-02 on Windows 10 22H2 (19045.6466), Windows PowerShell 5.1, non-elevated,
    against labels left by DSH Desktop 0.2.2-rc.5 (@deepseek-ai/dsh-sandbox-windows-acl 0.2.2-rc.5).

.EXAMPLE
    .\Clear-IntegrityLabel.ps1 -Path D:\code\myrepo
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Path
)

$ErrorActionPreference = 'Stop'

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class IntegrityLabel
{
    const int SE_FILE_OBJECT = 1;
    const uint LABEL_SECURITY_INFORMATION = 0x10;
    const uint TREE_SEC_INFO_SET = 1;
    const int ProgressInvokeOnError = 3;

    // An ACL with zero ACEs: revision 2, size 8, count 0.
    static readonly byte[] EmptyAcl = { 2, 0, 8, 0, 0, 0, 0, 0 };

    // StdCall, the delegate default. Verified on 32-bit PowerShell: Cdecl corrupts the heap there.
    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    delegate void ProgressFn(IntPtr name, uint status, ref int invokeSetting,
        IntPtr args, bool securitySet);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    static extern uint TreeSetNamedSecurityInfoW(string name, int type, uint info,
        IntPtr owner, IntPtr group, IntPtr dacl, byte[] sacl, uint action,
        ProgressFn progress, int progressMode, IntPtr args);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode)]
    static extern uint GetNamedSecurityInfoW(string name, int type, uint info,
        IntPtr owner, IntPtr group, IntPtr dacl, out IntPtr sacl, out IntPtr sd);

    [DllImport("kernel32.dll")]
    static extern IntPtr LocalFree(IntPtr mem);

    // Same propagation as SetNamedSecurityInfo, but reports each object it could not update.
    // When a directory fails, Windows does not descend into it.
    public static uint Clear(string path, List<string> failures)
    {
        ProgressFn cb = delegate(IntPtr name, uint status, ref int setting, IntPtr a, bool set)
        {
            if (status != 0)
                failures.Add(Marshal.PtrToStringUni(name) + "|" + status);
            setting = ProgressInvokeOnError; // keep going
        };
        uint rc = TreeSetNamedSecurityInfoW(path, SE_FILE_OBJECT, LABEL_SECURITY_INFORMATION,
            IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, EmptyAcl, TREE_SEC_INFO_SET,
            cb, ProgressInvokeOnError, IntPtr.Zero);
        GC.KeepAlive(cb);
        return rc;
    }

    // 1 = has a label ACE, 0 = no label, -1 = could not read.
    public static int HasLabel(string path)
    {
        IntPtr sacl, sd;
        if (GetNamedSecurityInfoW(path, SE_FILE_OBJECT, LABEL_SECURITY_INFORMATION,
                IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, out sacl, out sd) != 0) return -1;
        try { return (sacl != IntPtr.Zero && Marshal.ReadInt16(sacl, 4) > 0) ? 1 : 0; }
        finally { LocalFree(sd); }
    }
}
'@

$full = (Resolve-Path -LiteralPath $Path).ProviderPath
$failures = New-Object 'System.Collections.Generic.List[string]'
$rc = [IntegrityLabel]::Clear($full, $failures)
if ($rc -ne 0) {
    Write-Host "TreeSetNamedSecurityInfo failed on '$full' (Win32 error $rc). Need WRITE_OWNER: try an elevated shell." -ForegroundColor Red
    exit 3
}

# Verify by re-reading the root instead of trusting the return code.
if ([IntegrityLabel]::HasLabel($full) -ne 0) {
    Write-Host "The root still carries a label (or could not be read) after the call: $full" -ForegroundColor Red
    Write-Host "If icacls shows it as (I), it is inherited from a parent folder: run this script on the folder that holds the explicit label." -ForegroundColor Red
    exit 2
}

# Objects we could not write are only a problem if they still carry a label.
$left = @(foreach ($f in $failures) {
    $p, $err = $f.Split('|')
    if ([IntegrityLabel]::HasLabel($p) -ne 0) {
        $what = if (Test-Path -LiteralPath $p -PathType Container) { ' and everything beneath it' } else { '' }
        "$p$what  (error $err)"
    }
})

if ($left.Count -eq 0) {
    Write-Host "Label removed from: $full (and every inherited copy under it)"
} else {
    # Partial result: the root and the reachable objects are clean, the listed ones are not.
    Write-Warning "$($left.Count) object(s) kept their inherited label (usually error 5 = no WRITE_OWNER; rerun elevated):"
    $left | Select-Object -First 50 | ForEach-Object { Write-Host "  $_" }
    if ($left.Count -gt 50) { Write-Host "  ... and $($left.Count - 50) more" }
    exit 1
}
