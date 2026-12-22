function Test-SUUsingRealSchedulerCmdlets {
    try {
        $command = Get-Command -Name 'Register-ScheduledTask' -ErrorAction SilentlyContinue
        if ($null -eq $command) { return $false }
        return ([string]$command.ModuleName -eq 'ScheduledTasks')
    }
    catch { return $false }
}

function Register-SUMonitorTask {
    param(
        [Parameter(Mandatory = $true)][string]$RuntimeRoot,
        [Parameter(Mandatory = $true)][string]$TaskName,
        [Parameter(Mandatory = $true)][object]$Config,
        [string]$UserId = "$env:USERDOMAIN\$env:USERNAME",
        [string]$PreviousRuntimeRoot
    )

    $root = [IO.Path]::GetFullPath($RuntimeRoot).TrimEnd('\')
    $vbs = Join-Path (Join-Path $root 'scripts') 'start-hidden.vbs'
    if (-not (Test-Path -LiteralPath $vbs)) {
        throw "Hidden launcher not found: $vbs"
    }
    if (Test-SUAdminModeEnabled -Config $Config) {
        if (Test-SUUsingRealSchedulerCmdlets) {
            Assert-SUAdminProtectedRuntimeForHighestTask -RuntimeRoot $root
        }
    }
    $wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
    $action = New-ScheduledTaskAction -Execute $wscript -Argument "//B //Nologo `"$vbs`""
    $logonTrigger = New-ScheduledTaskTrigger -AtLogOn -User $UserId
    $repeatMinutes = [math]::Max(1, [int]$Config.monitor.taskRepeatMinutes)
    $repeatTrigger = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(1)) `
        -RepetitionInterval (New-TimeSpan -Minutes $repeatMinutes)
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -DontStopOnIdleEnd -Priority 7 -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) `
        -MultipleInstances IgnoreNew
    $runLevel = Get-SUMonitorTaskRunLevel -Config $Config
    $description = if ($runLevel -eq 'Highest') {
        'SilentUpdate background monitor. Runs with highest privileges and no visible window.'
    }
    else {
        'SilentUpdate background monitor. Runs with limited user rights and no visible window.'
    }
    $principal = New-ScheduledTaskPrincipal -UserId $UserId -LogonType Interactive -RunLevel $runLevel

    $existing = Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue
    if ($existing -and -not (Test-SUMonitorTaskOwner -Task $existing -RuntimeRoot $root)) {
        $ownedByPrevious = $false
        if (-not [string]::IsNullOrWhiteSpace($PreviousRuntimeRoot)) {
            try { $ownedByPrevious = Test-SUMonitorTaskOwner -Task $existing -RuntimeRoot $PreviousRuntimeRoot } catch { $ownedByPrevious = $false }
        }
        if (-not $ownedByPrevious) {
            throw "Refusing to overwrite an unrelated scheduled task: $TaskName"
        }
    }
    Register-ScheduledTask -TaskName $TaskName -TaskPath '\' -Action $action `
        -Trigger @($logonTrigger, $repeatTrigger) -Settings $settings -Principal $principal `
        -Description $description `
        -Force | Out-Null

    $registered = @(Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop | Where-Object { $_.TaskPath -eq '\' })
    if ($registered.Count -ne 1) {
        throw "Scheduled task registration is not unique: $TaskName"
    }
    Write-SULog -Event 'task_registered' -Config $Config -Data @{
        task_name = $TaskName; task_path = '\'; user_id = $UserId; run_level = $runLevel; multiple_instances = 'IgnoreNew'
    }
    return (Get-SUTaskStatus -TaskName $TaskName)
}

function Get-SUTaskStatus {
    param([Parameter(Mandatory = $true)][string]$TaskName)
    $tasks = @(Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)
    $task = @($tasks | Where-Object { $_.TaskPath -eq '\' } | Select-Object -First 1)
    if ($task.Count -eq 0) {
        $task = @($tasks | Select-Object -First 1)
    }
    if ($task.Count -eq 0) {
        return [pscustomobject]@{
            Exists = $false; TaskName = $TaskName; TaskPath = $null; State = 'Absent'
            LastRunTime = $null; LastTaskResult = $null; NextRunTime = $null; NumberOfMissedRuns = $null
            LogonType = $null; RunLevel = $null; MultipleInstances = $null
        }
    }
    $selected = $task[0]
    $info = $null
    try { $info = Get-ScheduledTaskInfo -TaskName $selected.TaskName -TaskPath $selected.TaskPath -ErrorAction Stop } catch { }
    return [pscustomobject]@{
        Exists              = $true
        TaskName            = $selected.TaskName
        TaskPath            = $selected.TaskPath
        State               = [string]$selected.State
        LastRunTime         = if ($null -ne $info) { $info.LastRunTime } else { $null }
        LastTaskResult      = if ($null -ne $info) { $info.LastTaskResult } else { $null }
        NextRunTime         = if ($null -ne $info) { $info.NextRunTime } else { $null }
        NumberOfMissedRuns  = if ($null -ne $info) { $info.NumberOfMissedRuns } else { $null }
        LogonType           = [string]$selected.Principal.LogonType
        RunLevel            = [string]$selected.Principal.RunLevel
        MultipleInstances   = [string]$selected.Settings.MultipleInstances
    }
}

function Test-SUMonitorTaskOwner {
    param([object]$Task, [string]$RuntimeRoot)
    $expected = [IO.Path]::GetFullPath((Join-Path $RuntimeRoot 'scripts\start-hidden.vbs'))
    $actions = @($Task.Actions)
    return ($actions.Count -eq 1 -and [string]$actions[0].Execute -eq (Join-Path $env:SystemRoot 'System32\wscript.exe') -and
        ([string]$actions[0].Arguments).Trim() -eq "//B //Nologo `"$expected`"")
}

function Unregister-SUMonitorTask {
    param(
        [Parameter(Mandatory = $true)][string]$TaskName,
        [string]$RuntimeRoot,
        [object]$Config
    )

    $removed = 0
    $tasks = @(Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue | Where-Object { $_.TaskPath -eq '\' })
    foreach ($task in $tasks) {
        $belongs = $true
        if (-not [string]::IsNullOrWhiteSpace($RuntimeRoot)) {
            $belongs = Test-SUMonitorTaskOwner -Task $task -RuntimeRoot $RuntimeRoot
        }
        if ($belongs) {
            Unregister-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -Confirm:$false -ErrorAction Stop
            $removed++
        }
    }
    if ($removed -gt 0) {
        Write-SULog -Event 'task_unregistered' -Config $Config -Data @{ task_name = $TaskName; count = $removed }
    }
    return $removed
}
