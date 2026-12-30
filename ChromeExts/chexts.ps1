# Для читання папок інших користувачів потрібні права адміністратора
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
$isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $isAdmin) {
    $scriptPath = $MyInvocation.MyCommand.Path
    if ($scriptPath) {
        Write-Warning "Для пошуку профілів усіх користувачів потрібні права адміністратора. Запитую підвищення прав..."
        $psi = [Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = (Get-Process -Id $PID).Path
        $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$scriptPath`""
        $psi.Verb = "runas"
        $psi.UseShellExecute = $true
        [Diagnostics.Process]::Start($psi) | Out-Null
    }
    return
}

# 1. Знаходимо папки даних Chrome усіх користувачів системи
$BasePaths = [System.Collections.Generic.List[string]]::new()

try {
    $userProfiles = Get-CimInstance -ClassName Win32_UserProfile -Filter "Special = False" -ErrorAction Stop
    foreach ($userProfile in $userProfiles) {
        if ($userProfile.LocalPath) {
            $chromeUserData = Join-Path $userProfile.LocalPath "AppData\Local\Google\Chrome\User Data"
            try {
                if (Test-Path $chromeUserData -ErrorAction Stop) { $BasePaths.Add($chromeUserData) }
            } catch {
                Write-Warning "Немає доступу до папки Chrome користувача: $chromeUserData"
            }
        }
    }
} catch {
    Write-Warning "Не вдалося отримати список профілів ОС: $($_.Exception.Message)"
}

# Додатково перевіряємо папки C:\Users для користувачів, яких CIM не показав
foreach ($userDirectory in Get-ChildItem "C:\Users" -Directory -ErrorAction SilentlyContinue) {
    $chromeUserData = Join-Path $userDirectory.FullName "AppData\Local\Google\Chrome\User Data"
    try {
        if (Test-Path $chromeUserData -ErrorAction Stop) { $BasePaths.Add($chromeUserData) }
    } catch {
        Write-Warning "Немає доступу до папки Chrome користувача: $chromeUserData"
    }
}

# Знаходимо також нестандартні папки даних із усіх запущених процесів Chrome
try {
    $chromeProcesses = Get-CimInstance -ClassName Win32_Process -Filter "Name = 'chrome.exe'" -ErrorAction Stop
    foreach ($chromeProc in $chromeProcesses) {
        $customDataDir = $null
        if ($chromeProc.CommandLine -match '--user-data-dir="([^"]+)"') {
            $customDataDir = $matches[1]
        } elseif ($chromeProc.CommandLine -match '--user-data-dir=([^\s]+)') {
            $customDataDir = $matches[1]
        }
        try {
            if ($customDataDir -and (Test-Path $customDataDir -ErrorAction Stop)) { $BasePaths.Add($customDataDir) }
        } catch {
            Write-Warning "Немає доступу до кастомної папки Chrome: $customDataDir"
        }
    }
} catch {
    Write-Warning "Не вдалося перевірити процеси Chrome: $($_.Exception.Message)"
}

$BasePaths = @($BasePaths | Select-Object -Unique)
Write-Host "Знайдено папок даних Chrome: $($BasePaths.Count)" -ForegroundColor Cyan
foreach ($basePath in $BasePaths) { Write-Host "  $basePath" }

if ($BasePaths.Count -eq 0) {
    Write-Warning "Папки Chrome не знайдено ні для одного користувача. Перевірте права доступу або запуск Chrome."
    return
}

# 2. Шукаємо профілі за наявністю Preferences АБО Secure Preferences
$Profiles = foreach ($basePath in $BasePaths) {
    $userName = $null
    if ($basePath -match '^(.+\\Users\\[^\\]+)\\AppData\\Local\\Google\\Chrome\\User Data$') {
        $userName = Split-Path $matches[1] -Leaf
    }

    Get-ChildItem -Path $basePath -Directory -ErrorAction SilentlyContinue | Where-Object {
        (Test-Path "$($_.FullName)\Preferences") -or (Test-Path "$($_.FullName)\Secure Preferences")
    } | ForEach-Object {
        [PSCustomObject]@{
            Name = $_.Name
            FullName = $_.FullName
            User = if ($userName) { $userName } else { "Кастомний шлях" }
        }
    }
}

Write-Host "Знайдено профілів: $((@($Profiles | ForEach-Object { "$($_.User)\\$($_.Name)" })) -join ', ')" -ForegroundColor Cyan

$results = foreach ($Profile in $Profiles) {
    # Об'єднуємо дані з обох файлів налаштувань
    $allSettings = @{}
    foreach ($fileName in @("Preferences", "Secure Preferences")) {
        $filePath = "$($Profile.FullName)\$fileName"
        if (Test-Path $filePath) {
            try {
                $json = Get-Content -Path $filePath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
                if ($json.extensions.settings) {
                    foreach ($prop in $json.extensions.settings.PSObject.Properties) {
                        $allSettings[$prop.Name] = $prop.Value
                    }
                }
            } catch {
                Write-Warning "Не вдалося прочитати $filePath`: $($_.Exception.Message)"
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
            try {
                $manifest = Get-Content -Path $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            } catch {
                Write-Warning "Не вдалося прочитати $manifestPath`: $($_.Exception.Message)"
                $manifest = $null
            }
            if ($manifest -and $manifest.name) { $name = $manifest.name }
            if ($manifest -and $manifest.version) { $version = $manifest.version }

            # Розшифровуємо локалізовану назву (__MSG_...__)
            if ($manifest -and $name -match "^__MSG_(.+)__$") {
                $msgKey = $matches[1]
                $baseManifestDir = Split-Path $manifestPath -Parent
                $locale = if ($manifest.default_locale) { $manifest.default_locale } else { "en" }
                $msgFile = "$baseManifestDir\_locales\$locale\messages.json"
                if (-not (Test-Path $msgFile)) { $msgFile = "$baseManifestDir\_locales\en\messages.json" }

                if (Test-Path $msgFile) {
                    try {
                        $msgs = Get-Content -Path $msgFile -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
                        $foundKey = $msgs.PSObject.Properties | Where-Object { $_.Name -ieq $msgKey } | Select-Object -First 1
                        if ($foundKey) { $name = $foundKey.Value.message }
                    } catch {
                        Write-Warning "Не вдалося прочитати $msgFile`: $($_.Exception.Message)"
                    }
                }
            }
        }

        # Визначаємо дату встановлення
        $rawTime = if ($ext.first_install_time) { $ext.first_install_time } elseif ($ext.install_time) { $ext.install_time } else { $null }
        
        if ($rawTime) {
            try {
                $fileTime = [int64]$rawTime * 10
                $installDate = [DateTime]::FromFileTimeUtc($fileTime).ToLocalTime()
            } catch {
                Write-Warning "Некоректний timestamp для розширення $id у профілі $($Profile.Name)"
                $installDate = [DateTime]::MinValue
            }
        } elseif (Test-Path $extPath) {
            $installDate = (Get-Item $extPath).CreationTime
        } else {
            $installDate = [DateTime]::MinValue
        }

        [PSCustomObject]@{
            Користувач        = $Profile.User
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
    $results | Sort-Object Користувач, Профіль, SortDate | Select-Object Користувач, Профіль, Назва, Версія, Дата_встановлення, ID | Format-Table -AutoSize
} else {
    Write-Host "Розширень усе ще не знайдено. Перевірте шлях у першому рядку виводу вище." -ForegroundColor Yellow
}
