# Keeps the Windows clock right on networks where the built-in time service
# gets no answers. That service always asks from UDP port 123, and on the home
# LAN replies to this laptop's port 123 never arrive; a request from any other
# port is answered. This script asks from an ordinary port instead.
#
#   time-sync.ps1            sync once
#   time-sync.ps1 -Install   copy itself to ProgramData and schedule it
#                            (at startup and every 6 hours, as SYSTEM)
param([switch]$Install)

$dir = 'C:\ProgramData\10top'
$log = Join-Path $dir 'time-sync.log'

if ($Install) {
    New-Item -ItemType Directory -Force $dir | Out-Null
    Copy-Item $PSCommandPath (Join-Path $dir 'time-sync.ps1') -Force
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$dir\time-sync.ps1`""
    $startup = New-ScheduledTaskTrigger -AtStartup
    $startup.Delay = 'PT1M'
    $repeat = New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Hours 6)
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 2)
    Register-ScheduledTask -TaskName '10top time sync' -Action $action -Trigger $startup, $repeat `
        -Settings $settings -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
    'installed scheduled task "10top time sync"'
    return
}

function Get-ClockOffset([string]$server) {
    $request = New-Object byte[] 48
    $request[0] = 0x1B   # SNTP version 3, client mode
    $udp = New-Object System.Net.Sockets.UdpClient
    try {
        $udp.Client.ReceiveTimeout = 4000
        $udp.Connect($server, 123)
        $sent = [DateTime]::UtcNow
        [void]$udp.Send($request, 48)
        $from = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
        $reply = $udp.Receive([ref]$from)
        $received = [DateTime]::UtcNow
    } finally { $udp.Close() }
    # Stratum 0 is a refusal, not a time.
    if ($reply.Length -lt 48 -or $reply[1] -eq 0) { throw "unusable reply from $server" }
    # Bytes 40-47: the server's send time, seconds and fraction since 1900.
    $seconds = [BitConverter]::ToUInt32($reply[43..40], 0)
    $fraction = [BitConverter]::ToUInt32($reply[47..44], 0)
    $serverTime = (New-Object DateTime 1900, 1, 1, 0, 0, 0, ([DateTimeKind]::Utc)).AddSeconds($seconds + $fraction / 4294967296.0)
    # The reply took about half the round trip to arrive.
    ($serverTime - $received).TotalSeconds + ($received - $sent).TotalSeconds / 2
}

New-Item -ItemType Directory -Force $dir | Out-Null
$result = 'no time server answered'
foreach ($server in 'time.windows.com', 'time.cloudflare.com', 'pool.ntp.org') {
    try {
        $offset = Get-ClockOffset $server
        if ([math]::Abs($offset) -gt 0.5) {
            Set-Date -Date (Get-Date).AddSeconds($offset) | Out-Null
            $result = '{0}: clock was off by {1:N3} s, corrected' -f $server, $offset
        } else {
            $result = '{0}: clock within {1:N3} s, left alone' -f $server, $offset
        }
        break
    } catch { $result = "${server}: $($_.Exception.Message)" }
}
$line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $result
# Keep the log short: the last 200 runs.
@(Get-Content $log -ErrorAction SilentlyContinue | Select-Object -Last 199) + $line | Set-Content $log
$line
