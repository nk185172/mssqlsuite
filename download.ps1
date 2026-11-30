param (
    [string]$path = 'C:\temp\sql',
    [string]$version = "2019"
)

function Invoke-DownloadWithRetry {
    <#
    .SYNOPSIS
        Downloads a file from a given URL with retry functionality.

    .DESCRIPTION
        The Invoke-DownloadWithRetry function downloads a file from the specified URL
        to the specified path. It includes retry functionality in case the download fails.

    .PARAMETER Url
        The URL of the file to download.

    .PARAMETER Path
        The path where the downloaded file will be saved. If not provided, a temporary path
        will be used.

    .EXAMPLE
        Invoke-DownloadWithRetry -Url "https://example.com/file.zip" -Path "C:\Downloads\file.zip"
        Downloads the file from the specified URL and saves it to the specified path.

    .EXAMPLE
        Invoke-DownloadWithRetry -Url "https://example.com/file.zip"
        Downloads the file from the specified URL and saves it to a temporary path.

    .OUTPUTS
        The path where the downloaded file is saved.
    #>

    Param
    (
        [Parameter(Mandatory)]
        [string] $Url,
        [Alias("Destination")]
        [string] $Path
    )

    if (-not $Path) {
        $invalidChars = [IO.Path]::GetInvalidFileNameChars() -join ''
        $re = "[{0}]" -f [RegEx]::Escape($invalidChars)
        $fileName = [IO.Path]::GetFileName($Url) -replace $re

        if ([String]::IsNullOrEmpty($fileName)) {
            $fileName = [System.IO.Path]::GetRandomFileName()
        }
        $Path = Join-Path -Path "${env:TEMP_DIR}" -ChildPath $fileName
    }

    Write-Host "Downloading package from $Url to $Path..."

    $interval = 30
    $downloadStartTime = Get-Date
    $temporaryPath = "$Path.$([guid]::NewGuid().ToString('N')).partial"
    try {
        for ($attempt = 1; $attempt -le 20; $attempt++) {
            try {
                $attemptStartTime = Get-Date
                (New-Object System.Net.WebClient).DownloadFile($Url, $temporaryPath)
                Move-Item -LiteralPath $temporaryPath -Destination $Path -Force -ErrorAction Stop
                $attemptSeconds = [math]::Round(($(Get-Date) - $attemptStartTime).TotalSeconds, 2)
                Write-Host "Package downloaded in $attemptSeconds seconds"
                return $Path
            } catch {
                $attemptSeconds = [math]::Round(($(Get-Date) - $attemptStartTime).TotalSeconds, 2)
                Write-Warning "Package download failed in $attemptSeconds seconds"
                Write-Warning $_.Exception.Message

                $downloadException = $_.Exception
                while ($downloadException -and $downloadException -isnot [System.Net.WebException]) {
                    $downloadException = $downloadException.InnerException
                }
                if ($downloadException.Response.StatusCode -eq [System.Net.HttpStatusCode]::NotFound -or $attempt -eq 20) {
                    $totalSeconds = [math]::Round(($(Get-Date) - $downloadStartTime).TotalSeconds, 2)
                    throw "Package download failed after $attempt attempt(s) and $totalSeconds seconds: $($_.Exception.Message)"
                }
            }

            Write-Warning "Waiting $interval seconds before retrying (retries left: $(20 - $attempt))..."
            Start-Sleep -Seconds $interval
        }
    } finally {
        if (Test-Path -LiteralPath $temporaryPath) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop
        }
    }
}

function DownloadWindowsSql($path, $version) {
    Write-Output "downloading windows sql server"

    if (-not (Test-Path $path)) {
        mkdir $path
    }

    $ProgressPreference = 'Continue'

    switch ($version) {
        "2017" {
            $exeUri = "https://download.microsoft.com/download/E/F/2/EF23C21D-7860-4F05-88CE-39AA114B014B/SQLServer2017-DEV-x64-ENU.exe"
            $boxUri = "https://download.microsoft.com/download/E/F/2/EF23C21D-7860-4F05-88CE-39AA114B014B/SQLServer2017-DEV-x64-ENU.box"
        }
        "2019" {
            $exeUri = "https://download.microsoft.com/download/7/c/1/7c14e92e-bdcb-4f89-b7cf-93543e7112d1/SQLServer2019-DEV-x64-ENU.exe"
            $boxUri = "https://download.microsoft.com/download/7/c/1/7c14e92e-bdcb-4f89-b7cf-93543e7112d1/SQLServer2019-DEV-x64-ENU.box"
        }
        "2022" {
            $exeUri = "https://download.microsoft.com/download/3/8/d/38de7036-2433-4207-8eae-06e247e17b25/SQLServer2022-DEV-x64-ENU.exe"
            $boxUri = "https://download.microsoft.com/download/3/8/d/38de7036-2433-4207-8eae-06e247e17b25/SQLServer2022-DEV-x64-ENU.box"
        }
    }

    if (!(Test-Path("$path\sqlsetup.exe"))) {
        Write-Host "`ndownloading $path\sqlsetup.exe"
        Invoke-DownloadWithRetry -Url $exeUri -Path "$path\sqlsetup.exe"
    } else {
        Write-Host "downloading sqlsetup.exe was skipped"
    }

    if (!(Test-Path("$path\sqlsetup.box"))) {
        Write-Host "`ndownloading $path\sqlsetup.box"
        Invoke-DownloadWithRetry -Url $boxUri -Path "$path\sqlsetup.box"
    } else {
        Write-Host "downloading sqlsetup.box was skipped"
    }

    Write-Output "downloading complete"
}

try {
    DownloadWindowsSql $path $version
} catch {
    Write-Error "Error: $($_.Exception.Message)" -ErrorAction Stop
}