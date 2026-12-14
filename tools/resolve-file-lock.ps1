param([Parameter(Mandatory = $true)][string]$TargetPath)

$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class LimeFileLocks {
    [StructLayout(LayoutKind.Sequential)] public struct UniqueProcess {
        public int Id;
        public System.Runtime.InteropServices.ComTypes.FILETIME StartTime;
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] public struct ProcessInfo {
        public UniqueProcess Process;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string AppName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string ServiceName;
        public uint ApplicationType, AppStatus, SessionId;
        [MarshalAs(UnmanagedType.Bool)] public bool Restartable;
    }
    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)] public static extern int RmStartSession(out uint session, int flags, System.Text.StringBuilder key);
    [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)] public static extern int RmRegisterResources(uint session, uint count, string[] files, uint apps, IntPtr processes, uint services, IntPtr names);
    [DllImport("rstrtmgr.dll")] public static extern int RmGetList(uint session, out uint needed, ref uint count, [In, Out] ProcessInfo[] processes, ref uint reasons);
    [DllImport("rstrtmgr.dll")] public static extern int RmEndSession(uint session);
}
'@

$session = 0
if ([LimeFileLocks]::RmStartSession([ref]$session, 0, (New-Object System.Text.StringBuilder 33)) -ne 0) { exit 1 }
try {
    $path = [IO.Path]::GetFullPath($TargetPath)
    if ([LimeFileLocks]::RmRegisterResources($session, 1, [string[]]@($path), 0, [IntPtr]::Zero, 0, [IntPtr]::Zero) -ne 0) { exit 1 }
    $needed = 0; $count = 0; $reasons = 0
    $result = [LimeFileLocks]::RmGetList($session, [ref]$needed, [ref]$count, $null, [ref]$reasons)
    if ($result -eq 234 -and $needed -gt 0) {
        $count = $needed
        $owners = New-Object 'LimeFileLocks+ProcessInfo[]' $count
        $result = [LimeFileLocks]::RmGetList($session, [ref]$needed, [ref]$count, $owners, [ref]$reasons)
    }
    if ($result -ne 0 -or $count -eq 0) {
        Write-Host "No se pudo identificar un proceso activo que bloquee: $path"
        exit 1
    }
    if ([Console]::IsInputRedirected -or -not [Environment]::UserInteractive) {
        Write-Host "Archivo en uso: $path. Se necesita una consola interactiva para cerrar los procesos."
        exit 1
    }
    $active = @()
    foreach ($owner in $owners) {
        $proc = Get-Process -Id $owner.Process.Id -ErrorAction SilentlyContinue
        if ($null -eq $proc -or $proc.HasExited -or $proc.Id -eq $PID) { continue }
        $expected = ([long]$owner.Process.StartTime.dwHighDateTime -shl 32) -bor ([long]$owner.Process.StartTime.dwLowDateTime -band 0xffffffffL)
        if ($proc.StartTime.ToUniversalTime().ToFileTimeUtc() -ne $expected) { continue }
        $active += [pscustomobject]@{ Id = $proc.Id; Name = $proc.ProcessName; StartTime = $expected }
    }
    if ($active.Count -eq 0) {
        Write-Host "El archivo sigue bloqueado, pero sus procesos ya terminaron: $path"
        exit 1
    }
    Write-Host "No se puede copiar el archivo porque esta en uso: $path"
    $active | ForEach-Object { Write-Host ("  {0} (PID {1})" -f $_.Name, $_.Id) }
    $answer = Read-Host 'Cerrar estos procesos y reintentar? [s/N]'
    if ($answer -notmatch '^(s|si|sí|y|yes)$') { Write-Host 'Build cancelado.'; exit 1 }
    foreach ($proc in $active) {
        $current = Get-Process -Id $proc.Id -ErrorAction SilentlyContinue
        if ($null -ne $current -and -not $current.HasExited -and $current.StartTime.ToUniversalTime().ToFileTimeUtc() -eq $proc.StartTime) {
            Stop-Process -Id $current.Id -Force -ErrorAction Stop
            $current.WaitForExit(5000) | Out-Null
        }
    }
    exit 0
} finally {
    [LimeFileLocks]::RmEndSession($session) | Out-Null
}
