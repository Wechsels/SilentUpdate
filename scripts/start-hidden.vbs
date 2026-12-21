Option Explicit

Dim fso, shell, scriptDir, powershell, monitorScript, command, exitCode, markerPath
Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")

scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
markerPath = fso.BuildPath(fso.GetParentFolderName(scriptDir), "monitor.suspended")
If fso.FileExists(markerPath) Then
    If IsSuspendedValid(markerPath) Then WScript.Quit 0
End If
powershell = shell.ExpandEnvironmentStrings("%SystemRoot%") & "\System32\WindowsPowerShell\v1.0\powershell.exe"
monitorScript = scriptDir & "\monitor.ps1"

command = """" & powershell & """ -NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File """ & monitorScript & """"
exitCode = shell.Run(command, 0, True)
WScript.Quit exitCode

' Marker format is shared with Monitor.ps1:
'   format=1 / suspendedAtUtc=<iso> / expiresAtUtc=<iso|never> / maxHours=<n>
' Legacy zero-byte or timestamp-only markers use their file mtime plus the default 168h.
' An expired marker is not deleted here; monitor.ps1 re-checks authoritatively, expires it,
' logs the recovery, and starts monitoring. On any read error we launch monitor.ps1.
Function IsSuspendedValid(path)
    On Error Resume Next
    Dim f, marker, line, maxHours, value, ageSeconds
    IsSuspendedValid = False
    Set f = fso.GetFile(path)
    If Err.Number <> 0 Then
        Err.Clear
        IsSuspendedValid = False
        Exit Function
    End If
    maxHours = 168
    Set marker = fso.OpenTextFile(path, 1, False)
    If Err.Number = 0 Then
        Do While Not marker.AtEndOfStream
            line = Trim(marker.ReadLine)
            If Left(line, 9) = "maxHours=" Then
                value = Mid(line, 10)
                If IsNumeric(value) Then maxHours = CDbl(value)
            End If
        Loop
        marker.Close
    End If
    Err.Clear
    If maxHours <= 0 Then
        IsSuspendedValid = True
        Exit Function
    End If
    ageSeconds = DateDiff("s", f.DateLastModified, Now)
    If ageSeconds < 0 Then ageSeconds = 0
    If ageSeconds < maxHours * 3600 Then IsSuspendedValid = True
    If Err.Number <> 0 Then
        Err.Clear
        IsSuspendedValid = True
    End If
    On Error GoTo 0
End Function
