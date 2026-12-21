#Requires -Version 5.1
<#
.SYNOPSIS
    Envoie le site QuAtro de Local vers l’environnement de test InfinityFree.

.DESCRIPTION
    Sans option   : envoie le thème et le plugin QuAtro, après une modification du code.
    -Complet      : envoie tout le site (WordPress, thème, plugin, médias et base de données).
                    À utiliser la première fois, puis chaque fois que des contenus ont changé
                    en local : le contenu du site de test est alors remplacé par celui de Local.
    -Reconfigurer : redemande les informations de l’hébergement.
    -SansEnvoi    : prépare le paquet dans un dossier temporaire sans rien envoyer.
    -SansNavigateur : envoie sans ouvrir le navigateur ; affiche seulement l’adresse d’installation.
    -ToutRenvoyer : avec -Complet, renvoie tous les fichiers, même ceux déjà envoyés.

    Envoi complet incrémental : le script retient les fichiers déjà envoyés
    (%APPDATA%\QuatroDeploy\envoyes.json) et n’envoie ensuite que les nouveaux ou les
    modifiés. La base de données est toujours renvoyée en entier.

    Les informations de l’hébergement sont enregistrées dans %APPDATA%\QuatroDeploy,
    hors du dépôt. Le mot de passe y est chiffré pour ce compte Windows (DPAPI).

    InfinityFree refuse les fichiers de plus de 10 Mo, et les fichiers PHP, JS ou HTML de
    plus de 1 Mo : le site est envoyé en morceaux de 8 Mo, réassemblés sur le serveur par
    une page d’installation à usage unique que le script ouvre dans le navigateur.
    Les gros envois sont découpés en lots de 64 Mo, installés l’un après l’autre par cette page.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File migration\deploy-test.ps1 -Complet
#>
[CmdletBinding()]
param(
    [switch]$Complet,
    [switch]$Reconfigurer,
    [switch]$SansEnvoi,
    [switch]$SansNavigateur,
    [switch]$ToutRenvoyer,
    [string]$ConfigFile = (Join-Path $env:APPDATA 'QuatroDeploy\config.json')
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$OutputEncoding = New-Object System.Text.UTF8Encoding $false
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$PublicDir   = Split-Path -Parent $PSScriptRoot
$SiteRootDir = Split-Path -Parent (Split-Path -Parent $PublicDir)
$Mode        = if ($Complet) { 'complet' } else { 'code' }
$PartSize    = 8MB
$LotSize     = 64MB          # Données par lot : chaque lot s’installe en une requête courte.
$SentFile    = Join-Path (Split-Path $ConfigFile) 'envoyes.json'
$ScriptLimit = 1000KB        # InfinityFree : 1 Mo maximum pour les fichiers PHP, JS et HTML.
$FileLimit   = 10MB - 64KB   # InfinityFree : 10 Mo maximum pour les autres fichiers.
$Utf8NoBom   = New-Object System.Text.UTF8Encoding $false
$Curl        = Join-Path $env:SystemRoot 'System32\curl.exe'
$script:UseTls = $true

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host "> $Text" -ForegroundColor Cyan
}

function Stop-Deploy([string]$Text) {
    throw [System.Exception]::new($Text)
}

function New-RandomString([int]$Length, [string]$Alphabet) {
    $bytes = New-Object byte[] $Length
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return -join ($bytes | ForEach-Object { $Alphabet[$_ % $Alphabet.Length] })
}

function Get-Sha256Hex([string]$Text) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))
    } finally {
        $sha.Dispose()
    }
    return -join ($hash | ForEach-Object { $_.ToString('x2') })
}

function ConvertTo-PhpString([string]$Value) {
    return "'" + ($Value -replace '\\', '\\' -replace "'", "\'") + "'"
}

# ----------------------------------------------------------------------------
# Configuration de l’hébergement
# ----------------------------------------------------------------------------

function Read-Value([string]$Prompt, [string]$Default = '') {
    $suffix = if ($Default) { " [$Default]" } else { '' }
    $value = (Read-Host "$Prompt$suffix").Trim()
    if (-not $value) { $value = $Default }
    if (-not $value) { Stop-Deploy "Valeur obligatoire : $Prompt" }
    return $value
}

function Get-DeployConfig {
    if (-not $Reconfigurer -and (Test-Path $ConfigFile)) {
        return Get-Content $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
    }

    Write-Host "Informations de l’hébergement de test, à recopier depuis le panneau InfinityFree" -ForegroundColor Cyan
    Write-Host '(rubriques « FTP details » et « MySQL Databases ») :'
    $siteUrl = (Read-Value 'Adresse du site de test, ex. http://quatro-test.free.nf').TrimEnd('/')
    if ($siteUrl -notmatch '^https?://[^/\s]+$') {
        Stop-Deploy "L’adresse doit commencer par http:// ou https:// et ne contenir que le nom de domaine."
    }
    $ftpUser = Read-Value 'Utilisateur FTP (FTP Username), ex. if0_12345678'
    $config = [pscustomobject]@{
        SiteUrl  = $siteUrl
        FtpHost  = Read-Value 'Serveur FTP (FTP Hostname)' 'ftpupload.net'
        FtpUser  = $ftpUser
        WebRoot  = 'htdocs'
        DbHost   = Read-Value 'Serveur MySQL (MySQL Hostname), ex. sql123.infinityfree.com'
        DbName   = Read-Value 'Nom de la base (MySQL DB Name), ex. if0_12345678_quatro'
        DbUser   = Read-Value 'Utilisateur MySQL (MySQL Username)' $ftpUser
        Password = ''
    }
    $secure = Read-Host "Mot de passe de l’hébergement (le même pour FTP et MySQL)" -AsSecureString
    if ($secure.Length -eq 0) { Stop-Deploy 'Le mot de passe est obligatoire.' }
    $config.Password = ConvertFrom-SecureString $secure

    New-Item -ItemType Directory -Force -Path (Split-Path $ConfigFile) | Out-Null
    [System.IO.File]::WriteAllText($ConfigFile, ($config | ConvertTo-Json), $Utf8NoBom)
    Write-Host "Informations enregistrées dans $ConfigFile (mot de passe chiffré)."
    return $config
}

function Get-PlainPassword($Config) {
    $secure = ConvertTo-SecureString $Config.Password
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

# ----------------------------------------------------------------------------
# Outils de Local (PHP, WP-CLI, MySQL) pour exporter la base
# ----------------------------------------------------------------------------

function Get-LocalTools {
    $sitesFile = Join-Path $env:APPDATA 'Local\sites.json'
    if (-not (Test-Path $sitesFile)) { Stop-Deploy 'Local (localwp.com) est introuvable sur cet ordinateur.' }

    $sites = Get-Content $sitesFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $target = (Resolve-Path $SiteRootDir).Path.TrimEnd('\')

    foreach ($entry in $sites.PSObject.Properties) {
        $site = $entry.Value
        $path = (($site.path -replace '^~', $HOME) -replace '/', '\').TrimEnd('\')
        if ($path -ine $target) { continue }

        $database = $null
        foreach ($name in @('mysql', 'mariadb')) {
            if ($site.services.PSObject.Properties[$name]) { $database = $site.services.$name }
        }
        $phpDir = Get-ChildItem (Join-Path $env:APPDATA 'Local\lightning-services') -Directory -Filter ('php-' + $site.services.php.version + '*') |
            Select-Object -First 1
        $wpCli = @(
            (Join-Path $env:LOCALAPPDATA 'Programs\Local\resources\extraResources\bin\wp-cli\wp-cli.phar'),
            (Join-Path $env:ProgramFiles 'Local\resources\extraResources\bin\wp-cli\wp-cli.phar')
        ) | Where-Object { Test-Path $_ } | Select-Object -First 1

        if (-not $database -or -not $phpDir -or -not $wpCli) {
            Stop-Deploy 'PHP, MySQL ou WP-CLI de Local sont introuvables.'
        }
        return [pscustomobject]@{
            Php   = Join-Path $phpDir.FullName 'bin\win64\php.exe'
            Ini   = Join-Path $env:APPDATA ('Local\run\' + $entry.Name + '\conf\php\php.ini')
            Port  = [int](@($database.ports.MYSQL)[0])
            WpCli = $wpCli
        }
    }
    Stop-Deploy "Aucun site Local ne correspond au dossier $target."
}

function Test-LocalDatabase([int]$Port) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        return $client.ConnectAsync('127.0.0.1', $Port).Wait(1500) -and $client.Connected
    } catch {
        return $false
    } finally {
        $client.Dispose()
    }
}

function Invoke-Wp($Tools, [string[]]$Arguments) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $Tools.Php -c $Tools.Ini -d display_startup_errors=0 -d display_errors=0 `
            -d "mysqli.default_port=$($Tools.Port)" -d mysqli.default_host=127.0.0.1 `
            $Tools.WpCli "--path=$PublicDir" @Arguments 2>$null
        if ($LASTEXITCODE -ne 0) { Stop-Deploy ('WP-CLI a échoué : wp ' + ($Arguments -join ' ')) }
        return $output
    } finally {
        $ErrorActionPreference = $previous
    }
}

# ----------------------------------------------------------------------------
# Préparation du paquet
# ----------------------------------------------------------------------------

function Get-PackageFiles {
    $folders = @('wp-content\themes\quatro', 'wp-content\plugins\quatro-core')
    $files = New-Object System.Collections.Generic.List[System.IO.FileInfo]

    if ($Mode -eq 'complet') {
        $folders += @('wp-admin', 'wp-includes', 'wp-content\uploads', 'wp-content\languages')
        # Fichiers racine de WordPress, sans la configuration locale ni les outils de Local.
        Get-ChildItem $PublicDir -File -Filter '*.php' |
            Where-Object { ($_.Name -eq 'index.php' -or $_.Name -eq 'xmlrpc.php' -or $_.Name -like 'wp-*.php') -and
                           $_.Name -notin @('wp-config.php', 'wp-config-sample.php') } |
            ForEach-Object { $files.Add($_) }
        foreach ($index in @('wp-content\index.php', 'wp-content\themes\index.php', 'wp-content\plugins\index.php')) {
            $path = Join-Path $PublicDir $index
            if (Test-Path $path) { $files.Add((Get-Item $path)) }
        }
    }

    foreach ($folder in $folders) {
        $path = Join-Path $PublicDir $folder
        if (Test-Path -LiteralPath $path) {
            Get-ChildItem -LiteralPath $path -Recurse -File -Force | ForEach-Object { $files.Add($_) }
        }
    }

    $kept = New-Object System.Collections.Generic.List[object]
    $skipped = New-Object System.Collections.Generic.List[string]
    foreach ($file in $files) {
        $entry = $file.FullName.Substring($PublicDir.Length).TrimStart('\') -replace '\\', '/'
        $extension = $file.Extension.ToLowerInvariant()

        if ($extension -eq '.map') { continue }
        # WordPress charge les versions minifiées : les sources non minifiées sont inutiles.
        if ($extension -eq '.js' -and $file.Name -notlike '*.min.js' -and $entry -match '^wp-(admin|includes)/' -and
            (Test-Path -LiteralPath ($file.FullName.Substring(0, $file.FullName.Length - 3) + '.min.js'))) { continue }

        $limit = if ($extension -in @('.php', '.js', '.html', '.htm')) { $ScriptLimit } else { $FileLimit }
        if ($file.Length -gt $limit) {
            $skipped.Add($entry)
            continue
        }
        $kept.Add([pscustomobject]@{ Source = $file.FullName; Entry = $entry })
    }

    return [pscustomobject]@{ Files = $kept; Skipped = $skipped }
}

function New-WpConfig($Config, [string]$Password) {
    $localConfig = Get-Content (Join-Path $PublicDir 'wp-config.php') -Raw
    $prefix = if ($localConfig -match "\`$table_prefix\s*=\s*'([A-Za-z0-9_]+)'") { $Matches[1] } else { 'wp_' }
    $alphabet = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#%&()*+,-./:;<=>?@[]^_{|}~'

    $lines = @(
        '<?php',
        '/**',
        " * Configuration de l’environnement de test QuAtro.",
        ' * Générée par migration/deploy-test.ps1 à chaque envoi complet : ne pas la modifier sur le serveur.',
        ' */',
        '',
        "define('DB_NAME', $(ConvertTo-PhpString $Config.DbName));",
        "define('DB_USER', $(ConvertTo-PhpString $Config.DbUser));",
        "define('DB_PASSWORD', $(ConvertTo-PhpString $Password));",
        "define('DB_HOST', $(ConvertTo-PhpString $Config.DbHost));",
        "define('DB_CHARSET', 'utf8mb4');",
        "define('DB_COLLATE', '');",
        ''
    )
    foreach ($name in @('AUTH_KEY', 'SECURE_AUTH_KEY', 'LOGGED_IN_KEY', 'NONCE_KEY', 'AUTH_SALT', 'SECURE_AUTH_SALT', 'LOGGED_IN_SALT', 'NONCE_SALT')) {
        $lines += "define('$name', '$(New-RandomString 64 $alphabet)');"
    }
    $lines += @(
        '',
        "`$table_prefix = '$prefix';",
        '',
        "define('WP_ENVIRONMENT_TYPE', 'staging');",
        "define('WP_DEBUG', false);",
        "define('DISALLOW_FILE_EDIT', true);",
        '',
        "if (!defined('ABSPATH')) {",
        "    define('ABSPATH', __DIR__ . '/');",
        '}',
        '',
        "require_once ABSPATH . 'wp-settings.php';",
        ''
    )
    return $lines -join "`n"
}

$HtaccessContent = @'
# BEGIN WordPress
<IfModule mod_rewrite.c>
RewriteEngine On
RewriteRule .* - [E=HTTP_AUTHORIZATION:%{HTTP:Authorization}]
RewriteBase /
RewriteRule ^index\.php$ - [L]
RewriteCond %{REQUEST_FILENAME} !-f
RewriteCond %{REQUEST_FILENAME} !-d
RewriteRule . /index.php [L]
</IfModule>
# END WordPress
'@

# Formats déjà compressés : inutile de les recompresser.
$StoredExtensions = @('.jpg', '.jpeg', '.png', '.gif', '.webp', '.avif', '.woff', '.woff2', '.zip', '.gz', '.pdf', '.mp4', '.mp3')

function New-Lots([string]$StageDir, $Items) {
    # Regroupe les fichiers en lots d’environ $LotSize, une archive par lot.
    $groups = New-Object System.Collections.Generic.List[object]
    $current = New-Object System.Collections.Generic.List[object]
    $size = 0
    foreach ($item in $Items) {
        $length = (Get-Item -LiteralPath $item.Source).Length
        if ($current.Count -gt 0 -and $size + $length -gt $LotSize) {
            $groups.Add($current)
            $current = New-Object System.Collections.Generic.List[object]
            $size = 0
        }
        $current.Add($item)
        $size += $length
    }
    if ($current.Count -gt 0) { $groups.Add($current) }

    $lots = New-Object System.Collections.Generic.List[object]
    foreach ($group in $groups) {
        $number = $lots.Count + 1
        $zipFile = Join-Path $StageDir ('lot{0:D2}.zip' -f $number)
        $archive = [System.IO.Compression.ZipFile]::Open($zipFile, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($item in $group) {
                $level = if ([System.IO.Path]::GetExtension($item.Entry).ToLowerInvariant() -in $StoredExtensions) {
                    [System.IO.Compression.CompressionLevel]::NoCompression
                } else {
                    [System.IO.Compression.CompressionLevel]::Optimal
                }
                [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $item.Source, $item.Entry, $level)
            }
        } finally {
            $archive.Dispose()
        }
        $parts = @(Split-Package $zipFile (Join-Path $StageDir 'envoi') ('lot{0:D2}' -f $number))
        $lots.Add([pscustomobject]@{
            Number = $number
            Files  = $group.Count
            Size   = (Get-Item $zipFile).Length
            Sha256 = (Get-FileHash $zipFile -Algorithm SHA256).Hash.ToLowerInvariant()
            Parts  = $parts
        })
        Remove-Item $zipFile -Force
    }
    return $lots
}

function Split-Package([string]$ZipFile, [string]$OutDir, [string]$Prefix) {
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
    $parts = New-Object System.Collections.Generic.List[string]
    $buffer = New-Object byte[] 1MB
    $source = [System.IO.File]::OpenRead($ZipFile)
    try {
        while ($source.Position -lt $source.Length) {
            $partPath = Join-Path $OutDir ('{0}.part{1:D3}' -f $Prefix, ($parts.Count + 1))
            $target = [System.IO.File]::Create($partPath)
            try {
                $written = 0
                while ($written -lt $PartSize) {
                    $read = $source.Read($buffer, 0, [Math]::Min($buffer.Length, $PartSize - $written))
                    if ($read -le 0) { break }
                    $target.Write($buffer, 0, $read)
                    $written += $read
                }
            } finally {
                $target.Dispose()
            }
            $parts.Add($partPath)
        }
    } finally {
        $source.Dispose()
    }
    return $parts
}

# ----------------------------------------------------------------------------
# Fichiers déjà envoyés (envoi complet incrémental)
# ----------------------------------------------------------------------------

function Get-FileSignature([string]$Path) {
    $info = Get-Item -LiteralPath $Path
    return '{0}:{1}' -f $info.Length, $info.LastWriteTimeUtc.Ticks
}

function New-PathTable {
    # Sensible à la casse, comme le serveur Linux : « Bichat.jpg » et « BiChat.jpg » sont deux fichiers.
    return New-Object System.Collections.Hashtable ([System.StringComparer]::Ordinal)
}

function Read-SentFiles([string]$SiteUrl) {
    $sent = New-PathTable
    if (Test-Path $SentFile) {
        $data = Get-Content $SentFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($data.SiteUrl -eq $SiteUrl -and $data.Files) {
            foreach ($property in $data.Files.PSObject.Properties) { $sent[$property.Name] = [string]$property.Value }
        }
    }
    return $sent
}

function Save-SentFiles([string]$SiteUrl, [hashtable]$Sent) {
    $files = [ordered]@{}
    foreach ($name in ($Sent.Keys | Sort-Object)) { $files[$name] = $Sent[$name] }
    $data = [ordered]@{ SiteUrl = $SiteUrl; Updated = (Get-Date).ToString('s'); Files = $files }
    New-Item -ItemType Directory -Force -Path (Split-Path $SentFile) | Out-Null
    [System.IO.File]::WriteAllText($SentFile, ($data | ConvertTo-Json -Depth 3), $Utf8NoBom)
}

# ----------------------------------------------------------------------------
# Envoi FTP
# ----------------------------------------------------------------------------

function Send-File($Config, [string]$CurlConfigFile, [string]$LocalPath, [string]$RemotePath) {
    $url = 'ftp://' + $Config.FtpHost + '/' + $RemotePath
    $attempt = 0

    while ($true) {
        $attempt++
        $arguments = @('-sS', '--fail', '--ftp-create-dirs', '--connect-timeout', '30', '--retry', '2', '-K', $CurlConfigFile, '-T', $LocalPath, $url)
        # TLS 1.2 : avec TLS 1.3, le curl de Windows (Schannel) ferme mal la connexion de données
        # et le serveur d’InfinityFree refuse les fichiers de quelques dizaines de Ko (« 451 Transfer aborted »).
        if ($script:UseTls) { $arguments = @('--ssl-reqd', '--tls-max', '1.2') + $arguments }

        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $messages = & $Curl @arguments 2>&1
            $code = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $previous
        }

        if ($code -eq 0) { return }
        # Serveur sans FTP chiffré utilisable : on repasse en FTP simple, comme FileZilla le propose.
        if ($script:UseTls -and $code -in @(35, 58, 59, 60, 64, 66, 77, 80, 83, 90, 91)) {
            Write-Host '  FTP chiffré indisponible, envoi en FTP simple.' -ForegroundColor DarkYellow
            $script:UseTls = $false
            continue
        }
        if ($code -eq 67) { Stop-Deploy 'Identifiant ou mot de passe FTP refusé. Relance avec -Reconfigurer.' }
        # Erreurs passagères du serveur FTP (transfert interrompu, « 451 », connexion coupée) : on réessaie.
        if ($code -in @(7, 18, 25, 28, 52, 55, 56) -and $attempt -lt 5) {
            $wait = 15 * $attempt
            Write-Host ("  Envoi interrompu par le serveur (curl, code {0}), nouvel essai dans {1} s…" -f $code, $wait) -ForegroundColor DarkYellow
            Start-Sleep -Seconds $wait
            continue
        }
        Stop-Deploy ("Envoi de $RemotePath impossible (curl, code $code) : " + (($messages | Out-String).Trim()))
    }
}

# ----------------------------------------------------------------------------
# Déroulé
# ----------------------------------------------------------------------------

$stage = Join-Path $env:TEMP ('quatro-deploy-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))

try {
    $config = Get-DeployConfig
    $password = Get-PlainPassword $config
    New-Item -ItemType Directory -Force -Path $stage | Out-Null
    $generated = @()

    if ($Mode -eq 'complet') {
        Write-Step 'Export de la base de données locale'
        $tools = Get-LocalTools
        if (-not (Test-LocalDatabase $tools.Port)) {
            Stop-Deploy 'La base du site local ne répond pas : démarre le site « quatroarchitecture » dans Local, puis relance.'
        }
        $localUrl = (Invoke-Wp $tools @('option', 'get', 'siteurl') | Select-Object -Last 1).Trim()
        $sqlFile = Join-Path $stage 'database.sql'
        Invoke-Wp $tools @('search-replace', $localUrl, $config.SiteUrl, '--all-tables-with-prefix', "--export=$sqlFile") | Out-Null
        Write-Host "  Adresses remplacées : $localUrl -> $($config.SiteUrl)"

        $wpConfigFile = Join-Path $stage 'wp-config.php'
        [System.IO.File]::WriteAllText($wpConfigFile, (New-WpConfig $config $password), $Utf8NoBom)
        $htaccessFile = Join-Path $stage '.htaccess'
        [System.IO.File]::WriteAllText($htaccessFile, ($HtaccessContent -replace "`r`n", "`n"), $Utf8NoBom)

        $generated = @(
            [pscustomobject]@{ Source = $wpConfigFile; Entry = 'wp-config.php' },
            [pscustomobject]@{ Source = $htaccessFile; Entry = '.htaccess' },
            [pscustomobject]@{ Source = $sqlFile; Entry = 'quatro-deploy/database.sql' }
        )
    }

    Write-Step ($(if ($Mode -eq 'complet') { 'Préparation du site complet' } else { 'Préparation du thème et du plugin' }))
    $package = Get-PackageFiles
    foreach ($entry in $package.Skipped) {
        Write-Host "  Ignoré (trop lourd pour InfinityFree) : $entry" -ForegroundColor DarkYellow
    }

    # Envoi complet : seuls les fichiers nouveaux ou modifiés depuis le dernier envoi partent.
    $sent = New-PathTable
    $newlySent = New-PathTable
    $items = New-Object System.Collections.Generic.List[object]
    if ($Mode -eq 'complet' -and -not $ToutRenvoyer) { $sent = Read-SentFiles $config.SiteUrl }
    $unchanged = 0
    foreach ($item in $package.Files) {
        $signature = Get-FileSignature $item.Source
        if ($sent.ContainsKey($item.Entry) -and $sent[$item.Entry] -eq $signature) {
            $unchanged++
            continue
        }
        $items.Add($item)
        $newlySent[$item.Entry] = $signature
    }
    if ($unchanged -gt 0) { Write-Host "  $unchanged fichiers inchangés depuis le dernier envoi : ils ne sont pas renvoyés." }
    foreach ($item in $generated) { $items.Add($item) }

    $lots = @(New-Lots $stage $items)
    $parts = @($lots | ForEach-Object { $_.Parts })
    $totalSize = ($lots | Measure-Object -Property Size -Sum).Sum
    Write-Host ('  {0} fichiers à envoyer, {1:N1} Mo, {2} lot(s), {3} morceau(x)' -f $items.Count, ($totalSize / 1MB), $lots.Count, $parts.Count)

    $key = New-RandomString 40 'abcdefghijklmnopqrstuvwxyz0123456789'
    $installer = Get-Content (Join-Path $PSScriptRoot 'quatro-install.php.tpl') -Raw -Encoding UTF8
    $installer = $installer.Replace('{{KEY_HASH}}', (Get-Sha256Hex $key)).Replace('{{MODE}}', $Mode)
    $lotsPhp = '[' + (($lots | ForEach-Object { "[{0}, '{1}']" -f $_.Parts.Count, $_.Sha256 }) -join ', ') + ']'
    $installer = $installer.Replace('{{LOTS}}', $lotsPhp)
    $installerFile = Join-Path $stage 'envoi\quatro-install.php'
    [System.IO.File]::WriteAllText($installerFile, $installer, $Utf8NoBom)
    $installUrl = $config.SiteUrl + '/quatro-install.php?key=' + $key

    if ($SansEnvoi) {
        Write-Step "Paquet prêt, rien n’a été envoyé : $stage\envoi"
        Write-Host "  Adresse d’installation correspondante : $installUrl"
        return
    }

    Write-Step "Envoi vers $($config.FtpHost)"
    # Identifiants FTP passés à curl par un fichier du dossier temporaire (supprimé à la fin),
    # jamais sur la ligne de commande. Écrit sans BOM, que curl ne sait pas lire.
    $curlConfigFile = Join-Path $stage 'curl.conf'
    $credentials = ($config.FtpUser + ':' + $password) -replace '\\', '\\' -replace '"', '\"'
    [System.IO.File]::WriteAllText($curlConfigFile, "user = `"$credentials`"`n", $Utf8NoBom)

    $index = 0
    foreach ($part in $parts) {
        $index++
        Write-Host ('  Morceau {0}/{1}' -f $index, $parts.Count)
        Send-File $config $curlConfigFile $part ($config.WebRoot + '/quatro-deploy/' + (Split-Path $part -Leaf))
    }
    Write-Host "  Page d’installation"
    Send-File $config $curlConfigFile $installerFile ($config.WebRoot + '/quatro-install.php')

    if ($Mode -eq 'complet') {
        # Mémorisé dès la fin de l’envoi. Si l’installation échoue ensuite, relancer avec -ToutRenvoyer.
        foreach ($name in $newlySent.Keys) { $sent[$name] = $newlySent[$name] }
        # Seuls les fichiers encore présents en local sont retenus (un fichier renommé ne laisse
        # pas d’entrée orpheline, qui pourrait ne différer de la nouvelle que par la casse).
        $kept = New-PathTable
        foreach ($item in $package.Files) {
            if ($sent.ContainsKey($item.Entry)) { $kept[$item.Entry] = $sent[$item.Entry] }
        }
        Save-SentFiles $config.SiteUrl $kept
    }

    Write-Step 'Installation sur le serveur'
    if ($SansNavigateur) {
        Write-Host "  Ouvre cette adresse dans un navigateur (valable 2 heures) pour terminer l’installation."
        Write-Host "  S’il y a plusieurs lots, la page les enchaîne seule jusqu’à « Mise à jour terminée » :"
        Write-Host "  $installUrl"
        return
    }
    Write-Host "  Une page s’ouvre dans ton navigateur : elle termine l’installation."
    Write-Host "  Attends le message « Mise à jour terminée ». Si elle ne s’ouvre pas, ouvre cette adresse (valable 2 heures) :"
    Write-Host "  $installUrl"
    Start-Process $installUrl
} catch {
    Write-Host ''
    Write-Host $_.Exception.Message -ForegroundColor Red
    Write-Verbose $_.ScriptStackTrace
    exit 1
} finally {
    $password = $null
    # Le paquet contient le mot de passe de la base (wp-config.php) : il ne reste pas sur le disque.
    if (-not $SansEnvoi -and (Test-Path $stage)) {
        Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
    }
}
