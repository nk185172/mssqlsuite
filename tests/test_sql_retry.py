import os
import pathlib
import subprocess
import tempfile


ROOT = pathlib.Path(__file__).resolve().parents[1]
CSC = r"C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe"

SOURCE = r"""
using System;
using System.IO;
class Stub {
    static int Main(string[] args) {
        string state = Environment.GetEnvironmentVariable("TEST_STATE");
        string mode = Environment.GetEnvironmentVariable("TEST_MODE");
        string actions = Path.Combine(state, "actions.txt");
        if (Array.IndexOf(args, "/ACTION=Uninstall") >= 0) {
            File.AppendAllText(actions, "uninstall\n");
            if (mode == "uninstallfail" || mode == "bad-default-uninstallfail") return 7;
            if (mode != "uninstall-incomplete") File.Delete(Path.Combine(state, "service"));
            return 0;
        }
        bool retry = File.Exists(actions);
        File.AppendAllText(actions, "install\n");
        string root = Environment.GetEnvironmentVariable("TEST_PROGRAMFILES");
        string dataRoot = Path.Combine(root, "Microsoft SQL Server");
        string instanceRoot = dataRoot;
        foreach (string arg in args) {
            if (arg.StartsWith("/INSTALLSQLDATADIR=", StringComparison.OrdinalIgnoreCase)) {
                dataRoot = arg.Substring("/INSTALLSQLDATADIR=".Length);
                File.WriteAllText(Path.Combine(state, retry ? "retry-data-root" : "first-data-root"), dataRoot);
            }
            if (arg.StartsWith("/INSTANCEDIR=", StringComparison.OrdinalIgnoreCase)) {
                instanceRoot = arg.Substring("/INSTANCEDIR=".Length);
                File.WriteAllText(Path.Combine(state, retry ? "retry-instance-root" : "first-instance-root"), instanceRoot);
            }
        }
        if (instanceRoot != dataRoot) return 11;
        string instance = Path.Combine(dataRoot, "MSSQL15.MSSQLSERVER");
        if (retry && (Directory.Exists(instance) || File.Exists(Path.Combine(state, "share"))))
            return 9;
        if (retry && mode != "retryfail" && mode != "bad-default-retryfail") return 0;
        Directory.CreateDirectory(instance);
        File.WriteAllText(Path.Combine(instance, "master.mdf"), "test only");
        if (mode != "no-service") File.WriteAllText(Path.Combine(state, "service"), "test only");
        File.WriteAllText(Path.Combine(state, "share"), "test only");
        string logs = Path.Combine(root, @"Microsoft SQL Server\150\Setup Bootstrap\Log");
        Directory.CreateDirectory(logs);
        File.WriteAllText(Path.Combine(logs, "Summary.txt"), "fixture summary");
        if (mode == "sector-failure" && !retry) {
            string engineLog = Path.Combine(instance, @"MSSQL\Log");
            Directory.CreateDirectory(engineLog);
            File.WriteAllText(Path.Combine(engineLog, "ERRORLOG"), "Error: 5178, Severity: 16");
        }
        if (mode == "bad-default-retryfail") {
            string engineLog = Path.Combine(instance, @"MSSQL\Log");
            Directory.CreateDirectory(engineLog);
            File.WriteAllText(Path.Combine(engineLog, "ERRORLOG"), retry ? "second engine failure" : "first engine failure");
        }
        if (mode == "startup-handle") return -2061893607;
        if (mode == "recovery-handle") return -2061893606;
        return 25;
    }
}
"""

SCRIPT = r"""
$ErrorActionPreference = 'Stop'
$env:ProgramFiles = $env:TEST_PROGRAMFILES
$env:RUNNER_TEMP = $env:TEST_RUNNER_TEMP
$global:sectorCalls = 0
function fsutil {
    $global:sectorCalls++
    if ($args[2] -match '\\$') { throw 'fsutil volume argument has a trailing backslash' }
    if ($env:TEST_MODE -eq 'sector-query-fail') {
        $global:LASTEXITCODE = 1
        return 'fixture fsutil error'
    }
    if ($env:TEST_MODE -eq 'sector-unparseable') {
        $global:LASTEXITCODE = 0
        return 'unexpected fsutil output'
    }
    $size = if ($env:TEST_MODE -eq 'bad-both' -or ($env:TEST_MODE -like 'bad-default*' -and $global:sectorCalls -eq 1) -or ($env:TEST_MODE -eq 'missing-temp' -and $global:sectorCalls -eq 1)) { 8192 } else { 4096 }
    $global:LASTEXITCODE = 0
    "PhysicalBytesPerSectorForAtomicity : $size"
    "PhysicalBytesPerSectorForPerformance : $size"
}
function Start-Process {
    [pscustomobject]@{ ExitCode = if ($env:TEST_MODE -eq 'extractionfail') { 8 } else { 0 } }
}
function Test-Path {
    [CmdletBinding()]
    param([Parameter(Position=0)][string]$LiteralPath, [string]$PathType)
    if ($LiteralPath -like 'HKLM:*') { return $env:TEST_MODE -eq 'preexisting-registry' }
    Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath
}
function Get-ItemProperty {
    [CmdletBinding()] param([string]$LiteralPath)
    [pscustomobject]@{ MSSQLSERVER = 'MSSQL15.MSSQLSERVER' }
}
function Get-Service {
    [CmdletBinding()] param()
    if (Microsoft.PowerShell.Management\Test-Path "$env:TEST_STATE\service") {
        [pscustomobject]@{ Name = 'MSSQLSERVER' }
    }
}
function Get-SmbShare {
    [CmdletBinding()] param([string]$Name)
    if (Microsoft.PowerShell.Management\Test-Path "$env:TEST_STATE\share") {
        [pscustomobject]@{ Name = 'MSSQLSERVER' }
    }
}
function Remove-SmbShare {
    [CmdletBinding()] param([string]$Name, [switch]$Force)
    if ($Name -ne 'MSSQLSERVER') { throw 'Unexpected share' }
    Microsoft.PowerShell.Management\Remove-Item "$env:TEST_STATE\share"
}
function Set-ItemProperty { }
function Restart-Service { }
function sqlcmd {
    $statement = $args | Where-Object { $_ -like 'ALTER LOGIN*' }
    Add-Content -LiteralPath "$env:TEST_STATE\sqlcmd.txt" -Value ($args -join ' ')
    if (($env:TEST_MODE -eq 'passwordfail' -and $statement -like '*WITH PASSWORD*') -or
        ($env:TEST_MODE -eq 'enablefail' -and $statement -like '*ENABLE*')) {
        $global:LASTEXITCODE = 4
    } else {
        $global:LASTEXITCODE = 0
    }
}
try {
    & $env:TEST_MAIN -Install sqlengine -SaPassword "fixture'password" -ShowLog false -Version 2019 -Path $env:TEST_WORK -RetrySqlEngineOnCleanRunner $env:TEST_RETRY
    exit 0
} catch {
    Write-Output $_.Exception.Message
    exit 42
}
"""

DOWNLOAD_SCRIPT = r"""
$ErrorActionPreference = 'Stop'
class NotFoundResponse : System.Net.WebResponse {
    [System.Net.HttpStatusCode]$StatusCode = [System.Net.HttpStatusCode]::NotFound
}
function Start-Sleep { }
function New-Object {
    param([string]$TypeName)
    if ($TypeName -ne 'System.Net.WebClient') { throw "Unexpected type $TypeName" }
    $client = [pscustomobject]@{}
    $client | Add-Member -MemberType ScriptMethod -Name DownloadFile -Value {
        param($url, $destination)
        $countFile = "$env:TEST_STATE\download-count"
        $count = if (Test-Path -LiteralPath $countFile) { [int](Get-Content -LiteralPath $countFile) } else { 0 }
        $count++
        Set-Content -LiteralPath $countFile -Value $count
        [System.IO.File]::WriteAllText($destination, 'partial')
        if ($env:TEST_MODE -eq 'notfound') {
            throw [System.Net.WebException]::new('not found', $null, [System.Net.WebExceptionStatus]::ProtocolError, [NotFoundResponse]::new())
        }
        if ($env:TEST_MODE -eq 'alwaysfail' -or $count -lt 3) { throw 'simulated download failure' }
        [System.IO.File]::WriteAllText($destination, 'complete')
    }
    return $client
}
try {
    . $env:TEST_DOWNLOAD -Path $env:TEST_WORK -Version 2019
    Invoke-DownloadWithRetry -Url 'https://example.invalid/fixture' -Path $env:TEST_DESTINATION
    exit 0
} catch {
    Write-Output $_.Exception.Message
    exit 42
}
"""


def main():
    with tempfile.TemporaryDirectory(prefix="sql-retry-test-") as temp:
        base = pathlib.Path(temp)
        source = base / "stub.cs"
        stub = base / "stub.exe"
        source.write_text(SOURCE, encoding="utf-8")
        subprocess.run([CSC, "/nologo", "/out:" + str(stub), str(source)], check=True)
        for mode, retry, expected in [
            ("normal", "true", ["install", "uninstall", "install"]),
            ("startup-handle", "true", ["install", "uninstall", "install"]),
            ("recovery-handle", "true", ["install", "uninstall", "install"]),
            ("bad-default", "true", ["install", "uninstall", "install"]),
            ("bad-default-uninstallfail", "true", ["install", "uninstall"]),
            ("bad-default-retryfail", "true", ["install", "uninstall", "install"]),
            ("bad-default-preexisting", "true", []),
            ("bad-both", "true", []),
            ("missing-temp", "true", []),
            ("sector-query-fail", "true", []),
            ("sector-unparseable", "true", []),
            ("sector-failure", "true", ["install", "uninstall", "install"]),
            ("no-service", "true", ["install", "install"]),
            ("normal", "false", ["install"]),
            ("uninstallfail", "true", ["install", "uninstall"]),
            ("uninstall-incomplete", "true", ["install", "uninstall"]),
            ("retryfail", "true", ["install", "uninstall", "install"]),
            ("extractionfail", "true", []),
            ("passwordfail", "true", ["install", "uninstall", "install"]),
            ("enablefail", "true", ["install", "uninstall", "install"]),
            ("preexisting", "true", []),
            ("preexisting-dir", "true", []),
            ("preexisting-registry", "true", []),
        ]:
            case = base / (mode + "-" + retry)
            work, state, programfiles = case / "work", case / "state", case / "programfiles"
            runner_temp = case / "runner temp"
            (work / "setup").mkdir(parents=True)
            state.mkdir()
            programfiles.mkdir()
            runner_temp.mkdir()
            (runner_temp / "unrelated").write_text("leave intact")
            (work / "sqlsetup.exe").touch()
            (work / "sqlsetup.box").touch()
            (work / "setup" / "setup.exe").write_bytes(stub.read_bytes())
            instance = programfiles / r"Microsoft SQL Server\MSSQL15.MSSQLSERVER"
            if mode in ("preexisting", "bad-default-preexisting"):
                (state / "service").write_text("preexisting")
            if mode == "preexisting-dir":
                instance.mkdir(parents=True)
                (instance / "master.mdf").write_text("preexisting")
            env = os.environ.copy()
            env.update(TEST_STATE=str(state), TEST_MODE=mode, TEST_RETRY=retry,
                       TEST_WORK=str(work), TEST_MAIN=str(ROOT / "main.ps1"),
                       TEST_PROGRAMFILES=str(programfiles), TEST_RUNNER_TEMP="" if mode == "missing-temp" else str(runner_temp))
            result = subprocess.run(["pwsh", "-NoProfile", "-Command", SCRIPT],
                                    env=env, text=True, capture_output=True, timeout=30)
            output = result.stdout + result.stderr
            actions_file = state / "actions.txt"
            actions = actions_file.read_text().splitlines() if actions_file.exists() else []
            assert actions == expected, (mode, retry, actions, output)
            succeeded = retry == "true" and mode in ("normal", "startup-handle", "recovery-handle", "no-service", "bad-default", "sector-failure")
            assert result.returncode == (0 if succeeded else 42), (mode, output)
            if not mode.startswith("preexisting") and mode not in ("bad-default-preexisting", "extractionfail", "bad-both", "missing-temp", "sector-query-fail", "sector-unparseable"):
                assert "fixture summary" in output, (mode, output)
            if mode in ("uninstallfail", "uninstall-incomplete"):
                assert "No files or shares were removed" in output, output
                assert (state / "share").exists()
                assert (instance / "master.mdf").exists()
            if mode in ("startup-handle", "recovery-handle"):
                code = "-2061893607" if mode == "startup-handle" else "-2061893606"
                assert f"SQL Server setup failed with exit code {code}" in output, output
            if mode.startswith("preexisting") or mode == "bad-default-preexisting":
                assert "already exists" in output, output
            assert (runner_temp / "unrelated").read_text() == "leave intact"
            if mode == "bad-default-preexisting":
                assert (state / "service").exists()
                assert not list(runner_temp.glob("mssqlsuite-data-*"))
            if mode == "bad-default-uninstallfail":
                data_root = pathlib.Path((state / "first-data-root").read_text())
                assert (data_root / "MSSQL15.MSSQLSERVER" / "master.mdf").exists()
                assert (state / "share").exists()
            if mode == "bad-default-retryfail":
                assert "first engine failure" in output and "second engine failure" in output, output
            if mode == "preexisting":
                assert (state / "service").exists()
            if mode == "preexisting-dir":
                assert (instance / "master.mdf").read_text() == "preexisting"
            if mode == "retryfail":
                assert output.count("fixture summary") == 2, output
            if mode == "extractionfail":
                assert "installer extraction failed with exit code 8" in output, output
            if mode == "bad-both":
                assert "runner temporary volume reports 8192 bytes" in output, output
            if mode == "missing-temp":
                assert "RUNNER_TEMP is not an existing directory" in output, output
            if mode == "sector-query-fail":
                assert "fixture fsutil error" in output, output
            if mode == "sector-unparseable":
                assert "Cannot determine PhysicalBytesPerSectorForAtomicity" in output, output
            if mode in ("bad-default", "sector-failure"):
                assert (state / "retry-data-root").exists(), output
                assert (state / "first-data-root").exists() == (mode == "bad-default"), output
                assert (state / "retry-data-root").read_text().startswith(str(runner_temp)), output
                assert (state / "retry-instance-root").read_text() == (state / "retry-data-root").read_text()
                if mode == "bad-default":
                    assert (state / "first-instance-root").read_text() == (state / "first-data-root").read_text()
            if mode == "normal":
                assert not (state / "first-data-root").exists()
            if mode in ("passwordfail", "enablefail"):
                assert "Failed to " + ("set the SQL Server sa password" if mode == "passwordfail" else "enable the SQL Server sa login") in output, output
                statements = (state / "sqlcmd.txt").read_text()
                assert "fixture''password" in statements, statements
                assert all(" -b " in statement for statement in statements.splitlines()), statements
                assert ("ENABLE" in statements) == (mode == "enablefail"), statements
            print(f"PASS {mode}, retry={retry}: {actions}")

        for mode, expected_count in [("transient", 3), ("alwaysfail", 20), ("notfound", 1)]:
            case = base / ("download-" + mode)
            work, state = case / "work", case / "state"
            work.mkdir(parents=True)
            state.mkdir()
            (work / "sqlsetup.exe").touch()
            (work / "sqlsetup.box").touch()
            destination = case / "package"
            destination.write_text("original")
            env = os.environ.copy()
            env.update(TEST_STATE=str(state), TEST_MODE=mode, TEST_WORK=str(work),
                       TEST_DOWNLOAD=str(ROOT / "download.ps1"), TEST_DESTINATION=str(destination))
            result = subprocess.run(["pwsh", "-NoProfile", "-Command", DOWNLOAD_SCRIPT],
                                    env=env, text=True, capture_output=True, timeout=30)
            output = result.stdout + result.stderr
            assert result.returncode == (0 if mode == "transient" else 42), output
            assert int((state / "download-count").read_text()) == expected_count, output
            assert destination.read_text() == ("complete" if mode == "transient" else "original"), output
            assert not list(case.glob("package.*.partial")), output
            if mode != "transient":
                assert f"Package download failed after {expected_count} attempt(s)" in output, output
            print(f"PASS download {mode}: {expected_count} attempts")


if __name__ == "__main__":
    main()
