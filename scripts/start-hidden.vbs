Option Explicit

Dim fso, shell, scriptDir, powershell, monitorScript, command, exitCode
Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")

scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
powershell = shell.ExpandEnvironmentStrings("%SystemRoot%") & "\System32\WindowsPowerShell\v1.0\powershell.exe"
monitorScript = scriptDir & "\monitor.ps1"

command = """" & powershell & """ -NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File """ & monitorScript & """"
exitCode = shell.Run(command, 0, True)
WScript.Quit exitCode
