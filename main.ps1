param (
    [ValidateSet("sqlclient", "sqlpackage", "sqlengine", "localdb")]
    [string[]]$Install,
    [string]$SaPassword,
    [string]$ShowLog,
    [string]$Collation = "SQL_Latin1_General_CP1_CI_AS",
    [ValidateSet("2022", "2019", "2017")]
    [string]$Version = "2019",
    [string]$Path = 'C:\temp',
    [ValidateSet("true", "false")]
    [string]$RetrySqlEngineOnCleanRunner = "false"
)

if ("sqlengine" -in $Install) {
    Write-Output "Installing SQL Engine"
    if ($ismacos) {
        Write-Output "mac detected, installing docker then downloading a docker container"
        $Env:HOMEBREW_NO_AUTO_UPDATE = 1
        brew install docker
        colima start --runtime docker
        docker run -e "ACCEPT_EULA=Y" -e "SA_PASSWORD=$SaPassword" -e "MSSQL_COLLATION=$Collation" --name sql -p 1433:1433 --memory="2g" -d "mcr.microsoft.com/mssql/server:$Version-latest"
        Write-Output "Docker finished running"
        Start-Sleep 5
        if ($ShowLog -eq 'true') {
            docker ps -a
            docker logs -t sql
        }

        Write-Output "sql engine installed at localhost"
    }

    if ($islinux) {
        Write-Output "linux detected, downloading the docker container"
        docker run -e "ACCEPT_EULA=Y" -e "SA_PASSWORD=$SaPassword" -e "MSSQL_COLLATION=$Collation" --name sql -p 1433:1433 -d "mcr.microsoft.com/mssql/server:$Version-latest"
        Write-Output "Waiting for docker to start"
        Start-Sleep -Seconds 10

        if ($ShowLog -eq 'true') {
            docker ps -a
            docker logs -t sql
        }
        Write-Output "docker container running - sql server accessible at localhost"
    }

    if ($iswindows) {

        function Get-SqlPhysicalSectorSize([string]$Location) {
            $volume = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($Location))
            if (-not $volume) {
                throw "Cannot determine the volume for SQL Server data path '$Location'."
            }
            $sectorInfo = @(& fsutil fsinfo sectorinfo $volume.TrimEnd('\') 2>&1)
            if ($LASTEXITCODE -ne 0) {
                throw "Cannot read disk sector information for '$volume': $($sectorInfo -join ' ')"
            }
            $sizes = @()
            foreach ($field in @('PhysicalBytesPerSectorForAtomicity', 'PhysicalBytesPerSectorForPerformance')) {
                $match = [regex]::Match(($sectorInfo -join "`n"), "(?im)^\s*$field\s*:\s*(\d+)\s*$")
                if (-not $match.Success) {
                    throw "Cannot determine $field for '$volume' from fsutil output."
                }
                $sizes += [int]$match.Groups[1].Value
            }
            return ($sizes | Measure-Object -Maximum).Maximum
        }

        function New-CompatibleSqlDataDirectory {
            if (-not $env:RUNNER_TEMP -or -not (Test-Path -LiteralPath $env:RUNNER_TEMP -PathType Container)) {
                throw "SQL Server requires a compatible data volume, but RUNNER_TEMP is not an existing directory."
            }
            $sectorSize = Get-SqlPhysicalSectorSize $env:RUNNER_TEMP
            if ($sectorSize -notin @(512, 4096)) {
                throw "SQL Server requires 512-byte or 4096-byte sectors; the runner temporary volume reports $sectorSize bytes. Use a compatible runner volume."
            }
            $directory = Join-Path $env:RUNNER_TEMP "mssqlsuite-data-$([guid]::NewGuid().ToString('N'))"
            New-Item -ItemType Directory -Path $directory -ErrorAction Stop | Out-Null
            Write-Warning "Using compatible SQL Server data directory '$directory' ($sectorSize-byte physical sectors)."
            return $directory
        }

        $defaultSectorSize = Get-SqlPhysicalSectorSize $env:ProgramFiles
        $dataDirectory = $null
        if ($defaultSectorSize -notin @(512, 4096)) {
            Write-Warning "The default SQL Server data volume reports $defaultSectorSize-byte physical sectors."
        }

        . $PSScriptRoot\download.ps1 -Path $Path -Version $Version
        Push-Location $path

        switch ($Version) {
            "2017" {
                $installOptions = ""
                $versionMajor = 14
            }
            "2019" {
                $installOptions = "/USESQLRECOMMENDEDMEMORYLIMITS"
                $versionMajor = 15
            }
            "2022" {
                $installOptions = "/USESQLRECOMMENDEDMEMORYLIMITS"
                $versionMajor = 16
            }
        }

        $extraction = Start-Process -Wait -PassThru -FilePath ./sqlsetup.exe -ArgumentList /qs, /x:setup
        if ($extraction.ExitCode -ne 0) {
            throw "SQL Server installer extraction failed with exit code $($extraction.ExitCode)."
        }

        $filestreamShareName = "MSSQLSERVER"
        if (Get-SmbShare -Name $filestreamShareName -ErrorAction SilentlyContinue) {
            $filestreamShareName = "MSSQLSERVER_$([guid]::NewGuid().ToString('N').Substring(0, 8))"
            Write-Output "FILESTREAM share MSSQLSERVER already exists; using $filestreamShareName"
        }

        $instancePath = Join-Path $env:ProgramFiles "Microsoft SQL Server\MSSQL$versionMajor.MSSQLSERVER"
        $instanceNamesPath = 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL'
        function Get-DefaultSqlInstanceId {
            if (Test-Path -LiteralPath $instanceNamesPath) {
                (Get-ItemProperty -LiteralPath $instanceNamesPath -ErrorAction Stop).PSObject.Properties['MSSQLSERVER'].Value
            }
        }
        function Get-DefaultSqlService {
            Get-Service -ErrorAction Stop | Where-Object Name -eq 'MSSQLSERVER'
        }

        if ($RetrySqlEngineOnCleanRunner -eq 'true') {
            if ((Get-DefaultSqlService) -or (Get-DefaultSqlInstanceId) -or (Test-Path -LiteralPath $instancePath)) {
                throw "Cannot enable SQL Engine cleanup: the default instance or its data directory already exists."
            }
            if (Get-SmbShare -ErrorAction Stop | Where-Object Name -eq $filestreamShareName) {
                throw "Cannot enable SQL Engine cleanup: FILESTREAM share $filestreamShareName already exists."
            }
        }

        if ($defaultSectorSize -notin @(512, 4096)) {
            $dataDirectory = New-CompatibleSqlDataDirectory
        }

        for ($attempt = 1; $attempt -le 2; $attempt++) {
            $setupStartTime = Get-Date
            $dataDirectoryOption = @()
            if ($dataDirectory) {
                $dataDirectoryOption = @("/INSTANCEDIR=$dataDirectory", "/INSTALLSQLDATADIR=$dataDirectory")
            }
            .\setup\setup.exe /q /ACTION=Install /INSTANCENAME=MSSQLSERVER /ASSYSADMINACCOUNTS='BUILTIN\ADMINISTRATORS' /FEATURES='SQLENGINE,FULLTEXT' /FILESTREAMLEVEL=3 /UPDATEENABLED=0 "/FILESTREAMSHARENAME=$filestreamShareName" /SQLSVCACCOUNT='NT SERVICE\MSSQLSERVER' /SQLSYSADMINACCOUNTS='BUILTIN\ADMINISTRATORS' /TCPENABLED=1 /NPENABLED=0 /IACCEPTSQLSERVERLICENSETERMS /SQLCOLLATION=$Collation $installOptions @dataDirectoryOption
            $setupExitCode = $LASTEXITCODE
            if ($setupExitCode -in @(0, 3010)) {
                break
            }

            $setupLogPath = Join-Path $env:ProgramFiles "Microsoft SQL Server\$($versionMajor * 10)\Setup Bootstrap\Log"
            $engineLogPath = Join-Path $env:ProgramFiles "Microsoft SQL Server\MSSQL$versionMajor.MSSQLSERVER\MSSQL\Log\ERRORLOG"
            $alternateEngineLogPath = if ($dataDirectory) { Join-Path $dataDirectory "MSSQL$versionMajor.MSSQLSERVER\MSSQL\Log\ERRORLOG" }
            $sectorFailure = $false
            try {
                $logs = @()
                if (Test-Path -LiteralPath $setupLogPath) {
                    $logs += Get-ChildItem -LiteralPath $setupLogPath -Filter 'Summary*.txt' -File -ErrorAction Stop |
                        Where-Object LastWriteTime -ge $setupStartTime
                    $logs += Get-ChildItem -LiteralPath $setupLogPath -Filter 'Detail.txt' -File -Recurse -ErrorAction Stop |
                        Where-Object LastWriteTime -ge $setupStartTime
                }
                foreach ($logPath in @($engineLogPath, $alternateEngineLogPath)) {
                    if ($logPath -and (Test-Path -LiteralPath $logPath)) {
                        $engineLog = Get-Item -LiteralPath $logPath -ErrorAction Stop
                        if ($engineLog.LastWriteTime -ge $setupStartTime) {
                            $logs += $engineLog
                            if (Select-String -LiteralPath $logPath -Pattern 'Error: 5178|Error: 5179|misaligned log IOs' -Quiet -ErrorAction Stop) {
                                $sectorFailure = $true
                            }
                        }
                    }
                }
                if ($logs.Count -eq 0) {
                    Write-Warning "No SQL Server setup or engine logs from this attempt were found."
                }
                foreach ($log in $logs) {
                    Write-Output "Last 200 lines of $($log.FullName):"
                    Get-Content -LiteralPath $log.FullName -Tail 200 -ErrorAction Stop
                }
            } catch {
                Write-Warning "Could not read SQL Server diagnostic logs: $($_.Exception.Message)"
            }

            if ($RetrySqlEngineOnCleanRunner -ne 'true' -or $attempt -eq 2) {
                throw "SQL Server setup failed with exit code $setupExitCode. Retry on a fresh runner after investigating the diagnostic logs."
            }

            Write-Warning "SQL Server setup failed with exit code $setupExitCode. Removing the failed installation before one retry."
            $instanceId = Get-DefaultSqlInstanceId
            if ($instanceId -and $instanceId -ne "MSSQL$versionMajor.MSSQLSERVER") {
                throw "Cannot clean up SQL Server: the default instance belongs to $instanceId."
            }
            if ($instanceId -or (Get-DefaultSqlService)) {
                .\setup\setup.exe /q /ACTION=Uninstall /FEATURES=SQLENGINE,FULLTEXT /INSTANCENAME=MSSQLSERVER /IACCEPTSQLSERVERLICENSETERMS
                $uninstallExitCode = $LASTEXITCODE
                if ($uninstallExitCode -ne 0) {
                    throw "SQL Server uninstall failed with exit code $uninstallExitCode. No files or shares were removed."
                }
                if ((Get-DefaultSqlService) -or (Get-DefaultSqlInstanceId)) {
                    throw "SQL Server uninstall did not remove the default instance. No files or shares were removed."
                }
            }
            if (Test-Path -LiteralPath $instancePath) {
                $instanceDirectory = Get-Item -LiteralPath $instancePath -Force -ErrorAction Stop
                if ($instanceDirectory.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                    throw "Cannot clean up SQL Server: $instancePath is a reparse point."
                }
                Remove-Item -LiteralPath $instancePath -Recurse -Force -ErrorAction Stop
            }
            if (Get-SmbShare -ErrorAction Stop | Where-Object Name -eq $filestreamShareName) {
                Remove-SmbShare -Name $filestreamShareName -Force -ErrorAction Stop
            }
            if ($dataDirectory) {
                if (Test-Path -LiteralPath $dataDirectory) {
                    $directory = Get-Item -LiteralPath $dataDirectory -Force -ErrorAction Stop
                    if ($directory.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                        throw "Cannot clean up SQL Server: $dataDirectory is a reparse point."
                    }
                    Remove-Item -LiteralPath $dataDirectory -Recurse -Force -ErrorAction Stop
                }
                New-Item -ItemType Directory -Path $dataDirectory -ErrorAction Stop | Out-Null
            } elseif ($sectorFailure) {
                $dataDirectory = New-CompatibleSqlDataDirectory
            }
        }

        Set-ItemProperty -path "HKLM:\Software\Microsoft\Microsoft SQL Server\MSSQL$versionMajor.MSSQLSERVER\MSSQLSERVER\" -Name LoginMode -Value 2
        Restart-Service MSSQLSERVER
        $escapedSaPassword = $SaPassword.Replace("'", "''")
        sqlcmd -S localhost -b -q "ALTER LOGIN [sa] WITH PASSWORD=N'$escapedSaPassword'"
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to set the SQL Server sa password (sqlcmd exit code $LASTEXITCODE)."
        }
        sqlcmd -S localhost -b -q "ALTER LOGIN [sa] ENABLE"
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to enable the SQL Server sa login (sqlcmd exit code $LASTEXITCODE)."
        }
        Pop-Location

        Write-Output "sql server $Version installed at localhost and accessible with both windows and sql auth"
    }
}

if ("sqlclient" -in $Install) {
    if ($ismacos) {
        Write-Output "Installing sqlclient tools"
        brew tap microsoft/mssql-release https://github.com/Microsoft/homebrew-mssql-release
        #$null = brew update
        $log = brew install microsoft/mssql-release/msodbcsql17 microsoft/mssql-release/mssql-tools

        if ($ShowLog -eq 'true') {
            $log
        }
    }

    Write-Output "sqlclient tools are installed"
}

if ("sqlpackage" -in $Install) {
    Write-Output "installing sqlpackage"

    if ($ismacos) {
        curl "https://aka.ms/sqlpackage-macos" -4 -sL -o '/tmp/sqlpackage.zip'
        $log = unzip /tmp/sqlpackage.zip -d $HOME/sqlpackage
        chmod +x $HOME/sqlpackage/sqlpackage
        sudo ln -sf $HOME/sqlpackage/sqlpackage /usr/local/bin
        if ($ShowLog -eq 'true') {
            $log
            sqlpackage /version
        }
    }

    if ($islinux) {
        curl "https://aka.ms/sqlpackage-linux" -4 -sL -o '/tmp/sqlpackage.zip'
        $log = unzip /tmp/sqlpackage.zip -d $HOME/sqlpackage
        chmod +x $HOME/sqlpackage/sqlpackage
        sudo ln -sf $HOME/sqlpackage/sqlpackage /usr/local/bin
        if ($ShowLog -eq 'true') {
            $log
            sqlpackage /version
        }
    }

    if ($iswindows) {
        $log = choco install sqlpackage
        if ($ShowLog -eq 'true') {
            $log
            sqlpackage /version
        }
    }

    Write-Output "sqlpackage installed"
}

if ("localdb" -in $Install) {
    if ($iswindows) {
        if ($Version -eq "2022") {
            Write-Output "LocalDB for SQL Server 2022 not available yet."
        } else {
            Write-Host "Downloading SqlLocalDB"
            $ProgressPreference = "SilentlyContinue"
            switch ($Version) {
                "2017" { $uriMSI = "https://download.microsoft.com/download/E/F/2/EF23C21D-7860-4F05-88CE-39AA114B014B/SqlLocalDB.msi" }
                "2019" { $uriMSI = "https://download.microsoft.com/download/7/c/1/7c14e92e-bdcb-4f89-b7cf-93543e7112d1/SqlLocalDB.msi" }
            }
            Invoke-WebRequest -Uri $uriMSI -OutFile SqlLocalDB.msi
            Write-Host "Installing"
            Start-Process -FilePath "SqlLocalDB.msi" -Wait -ArgumentList "/qn", "/norestart", "/l*v SqlLocalDBInstall.log", "IACCEPTSQLLOCALDBLICENSETERMS=YES";
            Write-Host "Checking"
            sqlcmd -S "(localdb)\MSSQLLocalDB" -Q "SELECT @@VERSION;"
            sqlcmd -S "(localdb)\MSSQLLocalDB" -Q "ALTER LOGIN [sa] WITH PASSWORD=N'$SaPassword'"
            sqlcmd -S "(localdb)\MSSQLLocalDB" -Q "ALTER LOGIN [sa] ENABLE"

            Write-Host "SqlLocalDB $Version installed and accessible at (localdb)\MSSQLLocalDB"
        }
    } else {
        Write-Output "localdb cannot be isntalled on mac or linux"
    }
}