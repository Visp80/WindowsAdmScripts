# 1. Перевіряємо, звідки саме запущений процес Chrome і чи не передано йому нестандартний шлях профілю
$chromeProc = Get-CimInstance Win32_Process -Filter "Name = 'chrome.exe'" | Select-Object -First 1
$customDataDir = $null

if ($chromeProc -and $chromeProc.CommandLine -match '--user-data-dir="([^"]+)"') {
    $customDataDir = $matches[1]
} elseif ($chromeProc -and $chromeProc.CommandLine -match '--user-data-dir=([^\s]+)') {
    $customDataDir = $matches[1]
}

$BasePath = if ($customDataDir -and (Test-Path $customDataDir)) { $customDataDir } else { "$env:LOCALAPPDATA\Google\Chrome\User Data" }
Write-Host "Шлях до даних Chrome: $BasePath" -ForegroundColor Cyan

if (-not (Test-Path $BasePath)) {
    Write-Warning "Папку не знайдено! Можливо, у вас встановлено інший браузер на базі Chromium (Edge, Brave, Opera, Vivaldi) або Chrome запущено від імені іншого користувача."
    break
}

# 2. Шукаємо профілі за наявністю Preferences АБО Secure Preferences
$Profiles = Get-ChildItem -Path $BasePath -Directory | Where-Object { 
    (Test-Path "$($_.FullName)\Preferences") -or (Test-Path "$($_.FullName)\Secure Preferences") 
}

Write-Host "Знайдено профілів: $($Profiles.Name -join ', ')" -ForegroundColor Cyan

$results = foreach ($Profile in $Profiles) {
    # Об'єднуємо дані з обох файлів налаштувань
    $allSettings = @{}
    foreach ($fileName in @("Preferences", "Secure Preferences")) {
        $filePath = "$($Profile.FullName)\$fileName"
        if (Test-Path $filePath) {
            $json = Get-Content -Path $filePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($json.extensions.settings) {
                foreach ($prop in $json.extensions.settings.PSObject.Properties) {
                    $allSettings[$prop.Name] = $prop.Value
                }
            }
        }
    }

    foreach ($id in $allSettings.Keys) {
        $ext = $allSettings[$id]
        
        # Ігноруємо вбудовані системні компоненти Google (location 5 і 10)
        if ($ext.location -eq 5 -or $ext.location -eq 10) { continue }

        # Визначаємо шлях: стандартна папка Extensions АБО довільна папка (для розпакованих розширень)
        $extPath = "$($Profile.FullName)\Extensions\$id"
        $manifestPath = $null
        $version = "-"

        if (Test-Path $extPath) {
            $verDir = Get-ChildItem -Path $extPath -Directory | Sort-Object Name -Descending | Select-Object -First 1
            if ($verDir) {
                $manifestPath = "$($verDir.FullName)\manifest.json"
                $version = $verDir.Name
            }
        } elseif ($ext.path -and (Test-Path $ext.path)) {
            $extPath = $ext.path
            $manifestPath = "$extPath\manifest.json"
        }

        # Читаємо назву з manifest.json або з самого JSON-файлу налаштувань
        $name = if ($ext.manifest.name) { $ext.manifest.name } else { $id }
        if ($ext.manifest.version) { $version = $ext.manifest.version }

        if ($manifestPath -and (Test-Path $manifestPath)) {
            $manifest = Get-Content -Path $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($manifest.name) { $name = $manifest.name }
            if ($manifest.version) { $version = $manifest.version }

            # Розшифровуємо локалізовану назву (__MSG_...__)
            if ($name -match "^__MSG_(.+)__$") {
                $msgKey = $matches[1]
                $baseManifestDir = Split-Path $manifestPath -Parent
                $locale = if ($manifest.default_locale) { $manifest.default_locale } else { "en" }
                $msgFile = "$baseManifestDir\_locales\$locale\messages.json"
                if (-not (Test-Path $msgFile)) { $msgFile = "$baseManifestDir\_locales\en\messages.json" }

                if (Test-Path $msgFile) {
                    $msgs = Get-Content -Path $msgFile -Raw -Encoding UTF8 | ConvertFrom-Json
                    $foundKey = $msgs.PSObject.Properties | Where-Object { $_.Name -ieq $msgKey } | Select-Object -First 1
                    if ($foundKey) { $name = $foundKey.Value.message }
                }
            }
        }

        # Визначаємо дату встановлення
        $rawTime = if ($ext.first_install_time) { $ext.first_install_time } elseif ($ext.install_time) { $ext.install_time } else { $null }
        
        if ($rawTime) {
            $installDate = [DateTime]::FromFileTimeUtc([int64]$rawTime * 10).ToLocalTime()
        } elseif (Test-Path $extPath) {
            $installDate = (Get-Item $extPath).CreationTime
        } else {
            $installDate = [DateTime]::MinValue
        }

        [PSCustomObject]@{
            Профіль           = $Profile.Name
            Назва             = $name
            Версія            = $version
            Дата_встановлення = if ($installDate -ne [DateTime]::MinValue) { $installDate.ToString("dd.MM.yyyy HH:mm:ss") } else { "Невідомо" }
            SortDate          = $installDate
            ID                = $id
        }
    }
}

if ($results) {
    $results | Sort-Object SortDate | Select-Object Профіль, Назва, Версія, Дата_встановлення, ID | Format-Table -AutoSize
} else {
    Write-Host "Розширень усе ще не знайдено. Перевірте шлях у першому рядку виводу вище." -ForegroundColor Yellow
}
