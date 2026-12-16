<#
.SYNOPSIS
  Lists clean and unclean reboots with down time, up time and downtime.
.EXAMPLE
  .\Get-UnexpectedShutdown.ps1 -ComputerName SRV01 -Days 90 | Format-Table -AutoSize
.NOTES
  Remote servers require PowerShell remoting (WinRM).
#>
[CmdletBinding()]
param(
    [string[]]$ComputerName = $env:COMPUTERNAME,
    [int]$Days = 30
)

# Runs on the target server, so dates and time zone are read correctly
$query = {
    param($Days)
    $filter = @{ LogName = 'System'; Id = 41, 1074, 6005, 6006, 6008; StartTime = (Get-Date).AddDays(-$Days) }
    try   { $events = Get-WinEvent -FilterHashtable $filter -ErrorAction Stop }
    catch {
        if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') { return }
        throw
    }

    $power = $events | Where-Object { $_.Id -eq 41 -and $_.ProviderName -eq 'Microsoft-Windows-Kernel-Power' }
    $dirty = $events | Where-Object { $_.Id -eq 6008 -and $_.ProviderName -eq 'EventLog' } |
             Sort-Object TimeCreated

    # Clean: 6006 (event log stopped) paired with the next 6005 (event log started)
    $log    = $events | Where-Object ProviderName -eq 'EventLog' | Sort-Object TimeCreated
    $reason = $events | Where-Object { $_.Id -eq 1074 -and $_.ProviderName -in 'User32', 'USER32' } |
              Sort-Object TimeCreated

    foreach ($stop in $log | Where-Object Id -eq 6006) {
        $start = $log | Where-Object { $_.Id -eq 6005 -and $_.TimeCreated -gt $stop.TimeCreated } |
                 Select-Object -First 1
        if (-not $start) { continue }

        # Who or what asked for the shutdown, logged shortly before it
        $r = $reason | Where-Object {
                 $_.TimeCreated -le $stop.TimeCreated -and
                 $_.TimeCreated -ge $stop.TimeCreated.AddMinutes(-15)
             } | Select-Object -Last 1
        $cause = if ($r) { '{0} by {1}: {2}' -f $r.Properties[4].Value, $r.Properties[6].Value, $r.Properties[2].Value }
                 else { 'No initiator recorded' }
        $down = $start.TimeCreated - $stop.TimeCreated

        [pscustomobject]@{
            Computer = $env:COMPUTERNAME
            Type     = 'Clean'
            DownAt   = $stop.TimeCreated
            UpAt     = $start.TimeCreated
            Downtime = '{0}d {1:00}h {2:00}m {3:00}s' -f $down.Days, $down.Hours, $down.Minutes, $down.Seconds
            Minutes  = [math]::Round($down.TotalMinutes, 1)
            Cause    = $cause
        }
    }

    foreach ($e in $dirty) {
        # 6008 stores the crash time and date as text, with hidden direction marks
        $text = ('{0} {1}' -f $e.Properties[1].Value, $e.Properties[0].Value) -replace '[\u200E\u200F]'
        $crash = $null
        $down  = $null
        try {
            $crash = [datetime]::Parse($text)
            $down  = $e.TimeCreated - $crash
        }
        catch { Write-Warning "Could not read crash time '$text'" }

        # Match the Kernel-Power 41 event from the same boot
        $k = $power | Where-Object { [math]::Abs(($_.TimeCreated - $e.TimeCreated).TotalMinutes) -le 5 } |
             Select-Object -First 1
        $cause = 'Unknown'
        if ($k) {
            $data = ([xml]$k.ToXml()).Event.EventData.Data
            $code = [int64]($data | Where-Object Name -eq 'BugcheckCode').'#text'
            $cause = if ($code) { 'Bugcheck 0x{0:X}' -f $code } else { 'Power loss / reset / hang' }
        }

        [pscustomobject]@{
            Computer = $env:COMPUTERNAME
            Type     = 'Unclean'
            DownAt   = $crash
            UpAt     = $e.TimeCreated
            Downtime = if ($null -ne $down) { '{0}d {1:00}h {2:00}m {3:00}s' -f $down.Days, $down.Hours, $down.Minutes, $down.Seconds }
            Minutes  = if ($null -ne $down) { [math]::Round($down.TotalMinutes, 1) }
            Cause    = $cause
        }
    }
}

foreach ($computer in $ComputerName) {
    try {
        $rows = if ($computer -in $env:COMPUTERNAME, 'localhost', '.') {
            & $query $Days
        } else {
            Invoke-Command -ComputerName $computer -ScriptBlock $query -ArgumentList $Days -ErrorAction Stop
        }
        if ($rows) { $rows | Sort-Object UpAt | Select-Object Computer, Type, DownAt, UpAt, Downtime, Minutes, Cause }
        else { Write-Host "${computer}: no reboots found in the last $Days days." -ForegroundColor Green }
    }
    catch { Write-Warning "${computer}: $($_.Exception.Message)" }
}
