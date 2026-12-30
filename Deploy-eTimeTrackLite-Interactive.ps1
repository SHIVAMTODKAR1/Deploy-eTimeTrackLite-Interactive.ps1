#Requires -RunAsAdministrator
<#
===============================================================================
  eTimeTrackLiteWeb Universal Interactive Deployment Script
  Supports: Any Windows Server | Any Domain | Any SQL Instance & Credentials
  Deploys : /iclock (Admin & Biometric Push) + /ESS (Employee Self Service)
            + Bare-IP Redirect to /ESS/ + Optional Custom Domain + Scheduler
  Run In  : 64-bit Windows PowerShell (Run as Administrator)
===============================================================================

QUICK START INSTRUCTIONS:
  1. Right-click Windows PowerShell (64-bit) -> Run as Administrator.
  2. Run:
       Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
       & ".\Deploy-eTimeTrackLite-Interactive.ps1"
  3. Follow the on-screen prompts (press Enter to accept any [Default] value).
  4. Review the configuration summary and type Y to begin deployment.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# =============================================================================
# SECTION 1: LOGGING & UI HELPERS
# =============================================================================
$LogDir = "C:\Scripts\Logs"
if (-not (Test-Path $LogDir)) {
    New-Item -Path $LogDir -ItemType Directory -Force | Out-Null
}
$LogFile = Join-Path $LogDir ("eTimeTrackDeploy_" + (Get-Date -Format "yyyyMMdd_HHmmss") + ".log")
$TranscriptStarted = $false
try {
    Start-Transcript -Path $LogFile -Force | Out-Null
    $TranscriptStarted = $true
} catch {
    Write-Warning "Could not start transcript logging at '$LogFile': $($_.Exception.Message)"
}

function Write-Banner {
    Clear-Host
    Write-Host "=====================================================================" -ForegroundColor Cyan
    Write-Host "  eTimeTrackLiteWeb - Universal Interactive Server Deployment" -ForegroundColor White
    Write-Host "  Host: $env:COMPUTERNAME | PowerShell: $($PSVersionTable.PSVersion) ($(if ([Environment]::Is64BitProcess) { '64-bit' } else { '32-bit' }))" -ForegroundColor DarkCyan
    Write-Host "=====================================================================" -ForegroundColor Cyan
    Write-Host "Instructions:" -ForegroundColor Yellow
    Write-Host "  - Press [Enter] on any prompt to accept the [Default] value." -ForegroundColor Gray
    Write-Host "  - Nothing is modified until you confirm the final summary." -ForegroundColor Gray
    Write-Host "  - Full log saved to: $LogFile" -ForegroundColor Gray
    Write-Host "---------------------------------------------------------------------`n" -ForegroundColor DarkGray
}

function Write-Step {
    param([string]$Message)
    Write-Host "`n=== $Message ===" -ForegroundColor Cyan
}

function Read-Default {
    param(
        [Parameter(Mandatory)][string]$Prompt,
        [string]$Default = ""
    )
    if ([string]::IsNullOrWhiteSpace($Default)) {
        $val = Read-Host $Prompt
    } else {
        $val = Read-Host "$Prompt [$Default]"
    }
    if ([string]::IsNullOrWhiteSpace($val)) { return $Default }
    return $val.Trim()
}

function Read-YesNo {
    param(
        [Parameter(Mandatory)][string]$Prompt,
        [bool]$Default = $true
    )
    $hint = if ($Default) { "Y/n" } else { "y/N" }
    while ($true) {
        $ans = Read-Host "$Prompt ($hint)"
        if ([string]::IsNullOrWhiteSpace($ans)) { return $Default }
        switch -Regex ($ans.Trim()) {
            '^(y|yes)$' { return $true }
            '^(n|no)$'  { return $false }
            default     { Write-Host "  Please enter Y or N." -ForegroundColor Yellow }
        }
    }
}

function Read-PortNumber {
    param(
        [Parameter(Mandatory)][string]$Prompt,
        [int]$Default
    )
    while ($true) {
        $raw = Read-Default -Prompt $Prompt -Default "$Default"
        $num = 0
        if ([int]::TryParse($raw, [ref]$num) -and $num -ge 1 -and $num -le 65535) {
            return $num
        }
        Write-Host "  Please enter a valid TCP port number (1 - 65535)." -ForegroundColor Yellow
    }
}

function Read-PlainPassword {
    param([Parameter(Mandatory)][string]$Prompt)
    $sec = Read-Host $Prompt -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

# =============================================================================
# SECTION 2: CORE SYSTEM HELPERS
# =============================================================================
function Get-AppCmdPath {
    if (-not [Environment]::Is64BitProcess -and (Test-Path "$env:SystemRoot\Sysnative\inetsrv\appcmd.exe")) {
        return "$env:SystemRoot\Sysnative\inetsrv\appcmd.exe"
    }
    return "$env:SystemRoot\System32\inetsrv\appcmd.exe"
}

function Invoke-AppCmd {
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$IgnoreError
    )
    $appCmd = Get-AppCmdPath
    if (-not (Test-Path $appCmd)) {
        throw "appcmd.exe not found at '$appCmd'. Verify IIS is installed."
    }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $output = & $appCmd @Arguments 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev

    if ($code -ne 0 -and -not $IgnoreError) {
        throw "appcmd failed (exit $code) for [$($Arguments -join ' ')]: $($output -join ' ')"
    }
    return [PSCustomObject]@{
        ExitCode = $code
        Output   = ($output -join "`n")
    }
}

function Ensure-FirewallRule {
    param(
        [Parameter(Mandatory)][string]$DisplayName,
        [Parameter(Mandatory)][int]$Port,
        [string[]]$Profile = @("Any")
    )
    $existing = Get-NetFirewallRule -DisplayName $DisplayName -ErrorAction SilentlyContinue
    if (-not $existing) {
        New-NetFirewallRule -DisplayName $DisplayName `
            -Direction Inbound `
            -Protocol TCP `
            -LocalPort $Port `
            -Profile $Profile `
            -Action Allow | Out-Null
        Write-Host "[OK] Created firewall rule '$DisplayName' (TCP $Port, Profile: $($Profile -join ','))." -ForegroundColor Green
    } else {
        Enable-NetFirewallRule -DisplayName $DisplayName | Out-Null
        Write-Host "[OK] Verified existing firewall rule '$DisplayName' (TCP $Port)." -ForegroundColor Green
    }
}

function Ensure-AppPool {
    param([Parameter(Mandatory)][string]$PoolName)

    $check = Invoke-AppCmd -Arguments @("list", "apppool", "/name:$PoolName") -IgnoreError
    if ($check.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($check.Output)) {
        Invoke-AppCmd -Arguments @("add", "apppool", "/name:$PoolName", "/managedRuntimeVersion:v4.0", "/managedPipelineMode:Classic") | Out-Null
    }

    Invoke-AppCmd -Arguments @(
        "set", "apppool", "/apppool.name:$PoolName",
        "/managedRuntimeVersion:v4.0",
        "/managedPipelineMode:Classic",
        "/enable32BitAppOnWin64:true",
        "/processModel.identityType:ApplicationPoolIdentity",
        "/processModel.idleTimeout:00:00:00",
        "/startMode:AlwaysRunning",
        "/autoStart:true"
    ) | Out-Null
    Write-Host "[OK] Configured App Pool '$PoolName' (v4.0 / Classic / 32-bit / AlwaysRunning)." -ForegroundColor Green
}

function Update-AppWebConfig {
    param(
        [Parameter(Mandatory)][string]$TargetDir,
        [Parameter(Mandatory)][string]$OleConnStr,
        [Parameter(Mandatory)][string]$SqlConnStr,
        [Parameter(Mandatory)][string]$AppLabel
    )

    $webConfigPath = Join-Path $TargetDir "Web.config"
    if (-not (Test-Path $webConfigPath)) {
        Write-Warning "[$AppLabel] Web.config not found at $webConfigPath."
        return
    }

    $backupPath = "$webConfigPath.bak_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
    Copy-Item -Path $webConfigPath -Destination $backupPath -Force
    Write-Host "[OK] [$AppLabel] Backed up Web.config -> $backupPath" -ForegroundColor Green

    $xml = New-Object System.Xml.XmlDocument
    $xml.PreserveWhitespace = $true
    $xml.Load($webConfigPath)

    $updated = 0

    $connNodes = $xml.SelectNodes("/configuration/connectionStrings/add")
    if ($connNodes) {
        foreach ($node in $connNodes) {
            $nameVal = $node.GetAttribute("name")
            $csVal   = $node.GetAttribute("connectionString")
            if ($csVal -match '(?i)(Data Source|Server|Provider)\s*=' -and $nameVal -ne "LocalSqlServer") {
                if ($csVal -match '(?i)Provider\s*=') {
                    $node.SetAttribute("connectionString", $OleConnStr)
                } else {
                    $node.SetAttribute("connectionString", $SqlConnStr)
                }
                $updated++
                Write-Host "  -> [$AppLabel] Updated <connectionStrings> [$nameVal]" -ForegroundColor Yellow
            }
        }
    }

    $appNodes = $xml.SelectNodes("/configuration/appSettings/add")
    if ($appNodes) {
        foreach ($node in $appNodes) {
            $keyVal = $node.GetAttribute("key")
            $valStr = $node.GetAttribute("value")
            if ($valStr -match '(?i)(Data Source|Server|Provider)\s*=') {
                if ($valStr -match '(?i)Provider\s*=') {
                    $node.SetAttribute("value", $OleConnStr)
                } else {
                    $node.SetAttribute("value", $SqlConnStr)
                }
                $updated++
                Write-Host "  -> [$AppLabel] Updated <appSettings> [$keyVal]" -ForegroundColor Yellow
            }
        }
    }

    if ($updated -gt 0) {
        $xml.Save($webConfigPath)
        Write-Host "[OK] [$AppLabel] Saved $updated connection string(s) in Web.config." -ForegroundColor Green
    } else {
        Write-Warning "[$AppLabel] No plaintext SQL connection string found (build may encrypt DB settings or use a web setup page)."
        $dbPages = Get-ChildItem -Path $TargetDir -Filter "*dbsetting*.aspx" -Recurse -ErrorAction SilentlyContinue
        foreach ($p in $dbPages) {
            $rel = $p.FullName.Substring($TargetDir.Length).TrimStart('\') -replace '\\', '/'
            Write-Host "  -> Detected DB settings page: $rel" -ForegroundColor Yellow
        }
    }
}

function Find-SourceFolders {
    param([Parameter(Mandatory)][string]$RootPath)

    $iclockCandidates = @(
        (Join-Path $RootPath "eTimeTrackLiteWeb\eTimeTrackLiteWeb\iclock"),
        (Join-Path $RootPath "eTimeTrackLiteWeb\iclock"),
        (Join-Path $RootPath "iclock")
    )
    $srcIclock = $iclockCandidates | Where-Object { Test-Path (Join-Path $_ "Web.config") } | Select-Object -First 1
    if (-not $srcIclock) {
        $found = Get-ChildItem -Path $RootPath -Directory -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ieq "iclock" -and (Test-Path (Join-Path $_.FullName "Web.config")) } |
            Select-Object -First 1
        if ($found) { $srcIclock = $found.FullName }
    }

    $essCandidates = @(
        (Join-Path $RootPath "eTimeTrackLiteWeb\eTimeTrackLiteWeb\Employee Self Service"),
        (Join-Path $RootPath "eTimeTrackLiteWeb\Employee Self Service"),
        (Join-Path $RootPath "Employee Self Service"),
        (Join-Path $RootPath "ESS")
    )
    $srcEss = $essCandidates | Where-Object { Test-Path (Join-Path $_ "Web.config") } | Select-Object -First 1
    if (-not $srcEss) {
        $essDir = Get-ChildItem -Path $RootPath -Directory -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^(Employee\s*Self\s*Service|ESS)$' } |
            Select-Object -First 1
        if ($essDir) {
            $srcEss = $essDir.FullName
            if (-not (Test-Path (Join-Path $srcEss "Web.config"))) {
                $nested = Get-ChildItem -Path $srcEss -Filter "Web.config" -Recurse -Depth 2 -ErrorAction SilentlyContinue |
                    Select-Object -First 1
                if ($nested) { $srcEss = $nested.DirectoryName }
            }
        }
    }

    $dbDirCandidates = @(
        (Join-Path $RootPath "eTimeTrackLiteWeb\DbFiles\Ms SQL Server 2005"),
        (Join-Path $RootPath "DbFiles\Ms SQL Server 2005")
    )
    $srcDb = $dbDirCandidates | Where-Object { Test-Path (Join-Path $_ "etimetracklite1_Data.mdf") } | Select-Object -First 1
    if (-not $srcDb) {
        $foundMdf = Get-ChildItem -Path $RootPath -File -Recurse -Filter "etimetracklite1_Data.mdf" -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($foundMdf) { $srcDb = $foundMdf.DirectoryName }
    }

    return [PSCustomObject]@{
        Iclock = $srcIclock
        Ess    = $srcEss
        DbDir  = $srcDb
    }
}

function Get-LocalSqlInstances {
    $regPath = "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL"
    $list = @()
    if (Test-Path $regPath) {
        $props = (Get-ItemProperty -Path $regPath).PSObject.Properties |
            Where-Object { $_.Name -notmatch '^PS(Path|ParentPath|ChildName|Drive|Provider)$' }
        foreach ($p in $props) {
            $list += [PSCustomObject]@{
                InstanceName = $p.Name
                InstanceId   = $p.Value
                ServiceName  = if ($p.Name -eq "MSSQLSERVER") { "MSSQLSERVER" } else { "MSSQL`$$($p.Name)" }
            }
        }
    }
    return $list
}

# =============================================================================
# SECTION 3: INTERACTIVE CONFIGURATION WIZARD
# =============================================================================
try {
    Write-Banner

    # --- Step A: Source Files ---
    Write-Host "[1/5] Application Source Files" -ForegroundColor Cyan
    $defaultSource = Join-Path $env:USERPROFILE "Downloads\eTimeTrackLiteWeb"
    $SourceRoot = ""
    $Sources = $null

    while ($true) {
        $SourceRoot = Read-Default -Prompt "  Path to extracted eTimeTrackLiteWeb folder" -Default $defaultSource
        if (-not (Test-Path $SourceRoot)) {
            Write-Host "  [!] Folder '$SourceRoot' does not exist. Please check the path." -ForegroundColor Red
            continue
        }
        $Sources = Find-SourceFolders -RootPath $SourceRoot
        if (-not $Sources.Iclock) {
            Write-Host "  [!] Could not find an 'iclock' folder with Web.config under '$SourceRoot'." -ForegroundColor Red
            continue
        }
        if (-not $Sources.Ess) {
            Write-Host "  [!] Could not find an 'Employee Self Service' or 'ESS' folder with Web.config under '$SourceRoot'." -ForegroundColor Red
            continue
        }
        Write-Host "  [OK] iclock : $($Sources.Iclock)" -ForegroundColor Green
        Write-Host "  [OK] ESS    : $($Sources.Ess)" -ForegroundColor Green
        if ($Sources.DbDir) {
            Write-Host "  [OK] DbFiles: $($Sources.DbDir)" -ForegroundColor Green
        } else {
            Write-Host "  [i]  DbFiles: Not found (assumes database is already attached in SQL Server)." -ForegroundColor DarkYellow
        }
        break
    }

    # --- Step B: SQL Server & Credentials ---
    Write-Host "`n[2/5] SQL Server Connection & Database" -ForegroundColor Cyan
    $IsLocalSql = Read-YesNo -Prompt "  Is SQL Server installed locally on this server ($env:COMPUTERNAME)?" -Default $true

    $SqlInstanceName = ""
    $SqlInstanceId   = ""
    $SqlServiceName  = ""
    $SqlHost         = "127.0.0.1"
    $AutoAttachDb    = $false

    if ($IsLocalSql) {
        $detected = @(Get-LocalSqlInstances)
        if ($detected.Count -eq 0) {
            throw "No local SQL Server instances found in registry. Install SQL Server first or choose remote SQL Server."
        } elseif ($detected.Count -eq 1) {
            $SqlInstanceName = $detected[0].InstanceName
            $SqlInstanceId   = $detected[0].InstanceId
            $SqlServiceName  = $detected[0].ServiceName
            Write-Host "  [OK] Auto-detected local SQL instance: $SqlInstanceName ($SqlInstanceId)" -ForegroundColor Green
        } else {
            Write-Host "  Detected local SQL Server instances:" -ForegroundColor Yellow
            for ($i = 0; $i -lt $detected.Count; $i++) {
                Write-Host "    [$($i + 1)] $($detected[$i].InstanceName) ($($detected[$i].InstanceId))" -ForegroundColor White
            }
            while ($true) {
                $pick = Read-Default -Prompt "  Select SQL instance number" -Default "1"
                $idx = 0
                if ([int]::TryParse($pick, [ref]$idx) -and $idx -ge 1 -and $idx -le $detected.Count) {
                    $SqlInstanceName = $detected[$idx - 1].InstanceName
                    $SqlInstanceId   = $detected[$idx - 1].InstanceId
                    $SqlServiceName  = $detected[$idx - 1].ServiceName
                    break
                }
                Write-Host "  Please enter a number between 1 and $($detected.Count)." -ForegroundColor Yellow
            }
        }
        $SqlHost = "127.0.0.1"
        if ($Sources.DbDir) {
            $AutoAttachDb = Read-YesNo -Prompt "  Auto-copy MDF/LDF & attach database if missing in SQL Server?" -Default $true
        }
    } else {
        $SqlHost = Read-Default -Prompt "  Enter remote SQL Server IP or Hostname" -Default ""
        while ([string]::IsNullOrWhiteSpace($SqlHost)) {
            $SqlHost = Read-Host "  SQL Server IP/Hostname cannot be empty. Enter SQL Server IP or Hostname"
        }
    }

    $SqlPort      = Read-PortNumber -Prompt "  SQL Server TCP Port" -Default 1433
    $DatabaseName = Read-Default    -Prompt "  Database Name" -Default "etimetracklite1"
    $SqlUser      = Read-Default    -Prompt "  SQL Login Username (must have db_owner; e.g. sa or etimetrack_app)" -Default "sa"
    $SqlPassword  = Read-PlainPassword -Prompt "  Enter SQL Password for '$SqlUser'"
    while ([string]::IsNullOrWhiteSpace($SqlPassword)) {
        Write-Host "  Password cannot be empty." -ForegroundColor Yellow
        $SqlPassword = Read-PlainPassword -Prompt "  Enter SQL Password for '$SqlUser'"
    }

    # --- Step C: IIS Web Paths, Ports & Bare-IP ESS Access ---
    Write-Host "`n[3/5] IIS Paths, Ports & Easy Bare-IP User Access" -ForegroundColor Cyan
    $WebRootBase   = Read-Default    -Prompt "  Base IIS wwwroot directory" -Default "C:\inetpub\wwwroot"
    $MainSiteName  = Read-Default    -Prompt "  Main IIS Website Name" -Default "eTimeTrackLiteWeb"
    $MainPort      = Read-PortNumber -Prompt "  Primary Biometric Push / Admin Port" -Default 81

    $BindPort80ForIpAccess = Read-YesNo -Prompt "  Enable bare-IP Port 80 auto-redirect to /ESS/ (http://SERVER_IP -> /ESS/, admin swaps to /iclock/)?" -Default $true
    $IpPort = 80
    if ($BindPort80ForIpAccess) {
        $IpPort = Read-PortNumber -Prompt "  Bare-IP HTTP Port (typically 80)" -Default 80
    }

    $RootFolder   = Join-Path $WebRootBase "eTimeTrackRoot"
    $IclockTarget = Join-Path $WebRootBase "iclock"
    $EssTarget    = Join-Path $WebRootBase "ESS"
    $IclockPool   = "eTimeTrackLitePool"
    $EssPool      = "eTimeTrackESSPool"

    # --- Step D: Custom Domain Binding (Optional) ---
    Write-Host "`n[4/5] Custom Domain Binding (Optional)" -ForegroundColor Cyan
    $ConfigureDomainSite = Read-YesNo -Prompt "  Configure a custom domain name (host-header binding)?" -Default $true
    $DomainHost     = ""
    $DomainPort     = 80
    $DomainSiteName = "eTimeTrackESS_Domain"
    $DomainTargetMode = "ESS"   # "ESS" = domain root serves ESS directly; "Redirect" = domain root redirects to /ESS/ and also exposes /iclock/

    if ($ConfigureDomainSite) {
        while ([string]::IsNullOrWhiteSpace($DomainHost)) {
            $DomainHost = Read-Default -Prompt "  Enter domain name (e.g. essl.company.com)" -Default ""
            if ([string]::IsNullOrWhiteSpace($DomainHost)) {
                $ConfigureDomainSite = $false
                Write-Host "  [i] Blank domain entered; skipping custom domain binding." -ForegroundColor DarkYellow
                break
            }
            $DomainHost = $DomainHost -replace '^https?://', '' -replace '/.*$', ''
        }
        if ($ConfigureDomainSite) {
            $DomainPort = Read-PortNumber -Prompt "  HTTP Port for '$DomainHost'" -Default 80
            Write-Host "  How should http://$DomainHost behave?" -ForegroundColor Yellow
            Write-Host "    [1] Open ESS directly at http://$DomainHost/ (Recommended for employees)" -ForegroundColor White
            Write-Host "    [2] Redirect http://$DomainHost/ -> /ESS/ AND allow http://$DomainHost/iclock/" -ForegroundColor White
            $modePick = Read-Default -Prompt "  Select domain mode (1 or 2)" -Default "1"
            if ($modePick -eq "2") {
                $DomainTargetMode = "Redirect"
            } else {
                $DomainTargetMode = "ESS"
            }
        }
    }

    # --- Step E: Firewall Settings ---
    Write-Host "`n[5/5] Windows Firewall Rules" -ForegroundColor Cyan
    $OpenSqlPortForLan = $false
    if ($IsLocalSql) {
        $OpenSqlPortForLan = Read-YesNo -Prompt "  Allow inbound SQL TCP $SqlPort on Domain/Private LAN? (Choose N if only local IIS connects)" -Default $false
    }

    # --- Configuration Review & Confirmation ---
    Write-Host "`n=====================================================================" -ForegroundColor Cyan
    Write-Host "  DEPLOYMENT SUMMARY - REVIEW BEFORE PROCEEDING" -ForegroundColor White
    Write-Host "=====================================================================" -ForegroundColor Cyan
    Write-Host ("  SQL Target         : {0},{1} | DB: {2} | User: {3}" -f $SqlHost, $SqlPort, $DatabaseName, $SqlUser)
    if ($IsLocalSql) {
        Write-Host ("  Local SQL Instance : {0} (Service: {1}) | Auto-Attach: {2}" -f $SqlInstanceName, $SqlServiceName, $AutoAttachDb)
    }
    Write-Host ("  Source iclock      : {0}" -f $Sources.Iclock)
    Write-Host ("  Source ESS         : {0}" -f $Sources.Ess)
    if ($Sources.DbDir) { Write-Host ("  Source DbFiles     : {0}" -f $Sources.DbDir) }
    Write-Host ("  Target Folders     : {0} | {1} | {2}" -f $RootFolder, $IclockTarget, $EssTarget)
    Write-Host ("  Main IIS Site      : {0} (Port {1}{2})" -f $MainSiteName, $MainPort, $(if ($BindPort80ForIpAccess) { " + Port $IpPort bare-IP -> /ESS/" } else { "" }))
    if ($ConfigureDomainSite) {
        Write-Host ("  Custom Domain      : http://{0}:{1}/ (Mode: {2})" -f $DomainHost, $DomainPort, $DomainTargetMode)
    } else {
        Write-Host "  Custom Domain      : Disabled"
    }
    Write-Host ("  SQL LAN Firewall   : {0}" -f $(if ($OpenSqlPortForLan) { "Open TCP $SqlPort (Domain/Private)" } else { "Closed (Loopback only)" }))
    Write-Host "=====================================================================" -ForegroundColor Cyan

    if (-not (Read-YesNo -Prompt "`nProceed with deployment now?" -Default $true)) {
        Write-Host "Deployment cancelled by user. No changes were made." -ForegroundColor Yellow
        exit 0
    }

    # =========================================================================
    # SECTION 4: EXECUTION PHASES (1/12 - 12/12)
    # =========================================================================

    # --- Phase 1: Pre-Flight Services & Port Conflict Check ---
    Write-Step "1/12 Pre-Flight Service & Port Validation"

    if ($IsLocalSql) {
        $sqlSvc = Get-Service -Name $SqlServiceName -ErrorAction SilentlyContinue
        if (-not $sqlSvc) {
            throw "SQL Server service '$SqlServiceName' was not found."
        }
        if ($sqlSvc.Status -ne "Running") {
            Write-Host "Starting SQL Server service '$SqlServiceName'..." -ForegroundColor Yellow
            Start-Service -Name $SqlServiceName
        }
        Write-Host "[OK] SQL Server service '$SqlServiceName' is Running." -ForegroundColor Green

        if ($SqlInstanceName -ne "MSSQLSERVER") {
            $browserSvc = Get-Service -Name "SQLBrowser" -ErrorAction SilentlyContinue
            if ($browserSvc -and $browserSvc.Status -ne "Running") {
                Set-Service -Name "SQLBrowser" -StartupType Automatic
                Start-Service -Name "SQLBrowser"
                Write-Host "[OK] Started SQLBrowser for named instance '$SqlInstanceName'." -ForegroundColor Green
            }
        }
    }

    $fwSvc = Get-Service -Name "MpsSvc" -ErrorAction SilentlyContinue
    if (-not $fwSvc -or $fwSvc.Status -ne "Running") {
        Write-Warning "Windows Firewall service (MpsSvc) is not running. Firewall rule creation may fail."
    }

    $portsToCheck = @($MainPort)
    if ($BindPort80ForIpAccess) { $portsToCheck += $IpPort }
    if ($ConfigureDomainSite)   { $portsToCheck += $DomainPort }
    foreach ($p in ($portsToCheck | Select-Object -Unique)) {
        $portListeners = Get-NetTCPConnection -LocalPort $p -State Listen -ErrorAction SilentlyContinue
        foreach ($listener in $portListeners) {
            $proc = Get-Process -Id $listener.OwningProcess -ErrorAction SilentlyContinue
            if ($proc -and $proc.ProcessName -notin @("System", "Idle")) {
                throw "Port $p is held by non-IIS process '$($proc.ProcessName)' (PID $($proc.Id)). Stop it or select another port."
            }
        }
    }
    Write-Host "[OK] No non-IIS port conflicts detected." -ForegroundColor Green

    # --- Phase 2: Local SQL Protocols (TCP/IP + Named Pipes + Mixed Mode Check) ---
    Write-Step "2/12 Configuring SQL Server Network Protocols"

    if ($IsLocalSql) {
        $mssqlReg   = "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\$SqlInstanceId\MSSQLServer"
        $netLibBase = "$mssqlReg\SuperSocketNetLib"
        $sqlRestartNeeded = $false

        # Check Mixed Mode (LoginMode: 1 = Windows Only, 2 = Mixed Mode)
        $loginMode = (Get-ItemProperty -Path $mssqlReg -Name "LoginMode" -ErrorAction SilentlyContinue).LoginMode
        if ($loginMode -ne 2) {
            Write-Host "[!] SQL Server is currently in Windows-Only Authentication mode (LoginMode=$loginMode)." -ForegroundColor Yellow
            if (Read-YesNo -Prompt "    Enable SQL Server & Windows Authentication (Mixed Mode) automatically?" -Default $true) {
                Set-ItemProperty -Path $mssqlReg -Name "LoginMode" -Value 2
                $sqlRestartNeeded = $true
                Write-Host "[OK] Enabled Mixed Mode in registry (takes effect after SQL restart)." -ForegroundColor Green
            }
        }

        $tcpKey   = Get-ItemProperty -Path "$netLibBase\Tcp"
        $ipAllKey = Get-ItemProperty -Path "$netLibBase\Tcp\IPAll"
        $npKey    = Get-ItemProperty -Path "$netLibBase\Np"

        if ($tcpKey.Enabled -ne 1 -or $tcpKey.ListenOnAllIPs -ne 1) {
            Set-ItemProperty -Path "$netLibBase\Tcp" -Name "Enabled"        -Value 1
            Set-ItemProperty -Path "$netLibBase\Tcp" -Name "ListenOnAllIPs" -Value 1
            $sqlRestartNeeded = $true
        }
        if ($ipAllKey.TcpDynamicPorts -ne "" -or $ipAllKey.TcpPort -ne "$SqlPort") {
            Set-ItemProperty -Path "$netLibBase\Tcp\IPAll" -Name "TcpDynamicPorts" -Value ""
            Set-ItemProperty -Path "$netLibBase\Tcp\IPAll" -Name "TcpPort"         -Value "$SqlPort"
            $sqlRestartNeeded = $true
        }
        if ($npKey.Enabled -ne 1) {
            Set-ItemProperty -Path "$netLibBase\Np" -Name "Enabled" -Value 1
            $sqlRestartNeeded = $true
        }

        if ($sqlRestartNeeded) {
            Write-Host "SQL settings updated. Restarting '$SqlServiceName'..." -ForegroundColor Yellow
            Restart-Service -Name $SqlServiceName -Force
            Start-Sleep -Seconds 3
        } else {
            Write-Host "[OK] SQL Server Mixed Mode, TCP/IP (port $SqlPort), and Named Pipes are already enabled." -ForegroundColor Green
        }
    } else {
        Write-Host "[INFO] Remote SQL Server selected ($SqlHost). Skipping local registry protocol setup." -ForegroundColor DarkGray
    }

    $tcpCheck = Test-NetConnection -ComputerName $SqlHost -Port $SqlPort -WarningAction SilentlyContinue
    if (-not $tcpCheck.TcpTestSucceeded) {
        throw "Cannot reach SQL Server at ${SqlHost}:${SqlPort}. Verify SQL TCP/IP settings and firewall."
    }
    Write-Host "[OK] Verified SQL Server reachable on ${SqlHost}:${SqlPort}." -ForegroundColor Green

    # --- Phase 3: Check or Auto-Attach Database ---
    Write-Step "3/12 Checking '$DatabaseName' Attachment State in SQL Server"

    $DataSource = "$SqlHost,$SqlPort"

    if ($IsLocalSql) {
        $masterConn = $null
        try {
            $mSb = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
            $mSb["Data Source"]     = $DataSource
            $mSb["Initial Catalog"] = "master"
            $mSb["User ID"]         = $SqlUser
            $mSb["Password"]        = $SqlPassword
            $mSb["Connect Timeout"] = 10
            $masterConn = New-Object System.Data.SqlClient.SqlConnection($mSb.ConnectionString)
            $masterConn.Open()
        } catch {
            # Fallback to Windows Integrated Auth for initial DB check/attach
            $wSb = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
            $wSb["Data Source"]         = $DataSource
            $wSb["Initial Catalog"]     = "master"
            $wSb["Integrated Security"] = $true
            $wSb["Connect Timeout"]     = 10
            $masterConn = New-Object System.Data.SqlClient.SqlConnection($wSb.ConnectionString)
            $masterConn.Open()
        }

        try {
            $checkCmd = $masterConn.CreateCommand()
            $checkCmd.CommandText = "SELECT DB_ID(@db)"
            $checkCmd.Parameters.AddWithValue("@db", $DatabaseName) | Out-Null
            $dbId = $checkCmd.ExecuteScalar()

            if ($dbId -and $dbId -ne [DBNull]::Value) {
                Write-Host "[OK] Database '$DatabaseName' is already attached (DB_ID=$dbId)." -ForegroundColor Green
            } elseif ($AutoAttachDb -and $Sources.DbDir) {
                Write-Host "Database '$DatabaseName' not found. Staging MDF/LDF from '$($Sources.DbDir)'..." -ForegroundColor Yellow

                $pathCmd = $masterConn.CreateCommand()
                $pathCmd.CommandText = "SELECT CAST(SERVERPROPERTY('InstanceDefaultDataPath') AS NVARCHAR(512)), CAST(SERVERPROPERTY('InstanceDefaultLogPath') AS NVARCHAR(512))"
                $reader = $pathCmd.ExecuteReader()
                $null = $reader.Read()
                $sqlDataDir = $reader.GetString(0).TrimEnd('\')
                $sqlLogDir  = $reader.GetString(1).TrimEnd('\')
                $reader.Close()

                $srcMdf = Get-ChildItem -Path $Sources.DbDir -Filter "etimetracklite1_Data.mdf" | Select-Object -First 1
                $srcLdf = Get-ChildItem -Path $Sources.DbDir -Filter "etimetracklite1_Log.ldf"  | Select-Object -First 1
                if (-not $srcMdf -or -not $srcLdf) {
                    throw "Missing etimetracklite1_Data.MDF or etimetracklite1_Log.LDF in '$($Sources.DbDir)'."
                }

                $dstMdf = Join-Path $sqlDataDir $srcMdf.Name
                $dstLdf = Join-Path $sqlLogDir  $srcLdf.Name

                if (-not (Test-Path $dstMdf)) { Copy-Item -Path $srcMdf.FullName -Destination $dstMdf -Force }
                if (-not (Test-Path $dstLdf)) { Copy-Item -Path $srcLdf.FullName -Destination $dstLdf -Force }

                $sqlAccount = "NT Service\$SqlServiceName"
                & icacls $dstMdf /grant "${sqlAccount}:(F)" /Q | Out-Null
                & icacls $dstLdf /grant "${sqlAccount}:(F)" /Q | Out-Null

                $escMdf = $dstMdf -replace "'", "''"
                $escLdf = $dstLdf -replace "'", "''"
                $attachCmd = $masterConn.CreateCommand()
                $attachCmd.CommandText = "CREATE DATABASE [$DatabaseName] ON (FILENAME = N'$escMdf'), (FILENAME = N'$escLdf') FOR ATTACH;"
                $attachCmd.ExecuteNonQuery() | Out-Null
                Write-Host "[OK] Attached '$DatabaseName' cleanly from $dstMdf." -ForegroundColor Green
            } else {
                throw "Database '$DatabaseName' is not attached in SQL Server. Attach it in SSMS and re-run."
            }
        } finally {
            if ($masterConn -and $masterConn.State -eq 'Open') { $masterConn.Close() }
        }
    } else {
        Write-Host "[INFO] Remote SQL Server: assuming '$DatabaseName' is already attached on $SqlHost." -ForegroundColor DarkGray
    }

    # --- Phase 4: Verify SqlClient & OLE DB Connectivity (With Interactive Retry) ---
    Write-Step "4/12 Verifying SQL Login, Database Access & OLE DB Provider"

    $SqlConnStr   = ""
    $WorkingOleDb = $null

    while ($true) {
        $sb = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
        $sb["Data Source"]           = $DataSource
        $sb["Initial Catalog"]       = $DatabaseName
        $sb["User ID"]               = $SqlUser
        $sb["Password"]              = $SqlPassword
        $sb["Persist Security Info"] = $true
        $sb["Connect Timeout"]       = 10
        $SqlConnStr = $sb.ConnectionString

        $sqlOk = $false
        try {
            $sqlConn = New-Object System.Data.SqlClient.SqlConnection($SqlConnStr)
            $sqlConn.Open()
            $sqlConn.Close()
            Write-Host "[OK] SqlClient connected to '$DatabaseName' as '$SqlUser'." -ForegroundColor Green
            $sqlOk = $true
        } catch {
            Write-Host "[FAIL] SqlClient connection error: $($_.Exception.Message)" -ForegroundColor Red
            Write-Host "  Verify that Mixed Mode is enabled, '$SqlUser' is Enabled with db_owner on '$DatabaseName', and password is correct." -ForegroundColor Yellow
            if (Read-YesNo -Prompt "  Re-enter SQL credentials and retry?" -Default $true) {
                $SqlUser     = Read-Default -Prompt "  SQL Login Username" -Default $SqlUser
                $SqlPassword = Read-PlainPassword -Prompt "  SQL Password for '$SqlUser'"
                continue
            } else {
                throw "Aborted due to SQL Server authentication failure."
            }
        }

        if ($sqlOk) {
            $oleCandidates = @(
                @{
                    Name = "SQLOLEDB"
                    Conn = "Provider=SQLOLEDB;Data Source=$DataSource;Initial Catalog=$DatabaseName;User ID=$SqlUser;Password=$SqlPassword;Persist Security Info=True;"
                },
                @{
                    Name = "MSOLEDBSQL (v18)"
                    Conn = "Provider=MSOLEDBSQL;Data Source=$DataSource;Initial Catalog=$DatabaseName;User ID=$SqlUser;Password=$SqlPassword;Persist Security Info=True;"
                },
                @{
                    Name = "MSOLEDBSQL19 (v19)"
                    Conn = "Provider=MSOLEDBSQL19;Data Source=$DataSource;Initial Catalog=$DatabaseName;User ID=$SqlUser;Password=$SqlPassword;Persist Security Info=True;Use Encryption for Data=Optional;Trust Server Certificate=True;"
                }
            )
            foreach ($c in $oleCandidates) {
                try {
                    $ole = New-Object System.Data.OleDb.OleDbConnection($c.Conn)
                    $ole.Open()
                    $ole.Close()
                    Write-Host "[OK] OLE DB provider '$($c.Name)' connected successfully." -ForegroundColor Green
                    $WorkingOleDb = $c.Conn
                    break
                } catch {
                    Write-Host "  [SKIP] $($c.Name): $($_.Exception.Message)" -ForegroundColor DarkYellow
                }
            }

            if ($WorkingOleDb) { break }
            throw "SqlClient connected, but no OLE DB provider (SQLOLEDB/MSOLEDBSQL) could connect. Verify OLE DB driver or avoid ';' and '""' in password."
        }
    }

    # --- Phase 5: Install/Verify IIS & ASP.NET 4.x Features ---
    Write-Step "5/12 Installing/Verifying IIS & ASP.NET 4.x Windows Features"

    $requiredFeatures = @(
        "Web-Server",
        "Web-Asp-Net45",
        "Web-Net-Ext45",
        "Web-ISAPI-Ext",
        "Web-ISAPI-Filter",
        "Web-Default-Doc",
        "Web-Mgmt-Console"
    )

    if (Get-Command Install-WindowsFeature -ErrorAction SilentlyContinue) {
        $missing = @(Get-WindowsFeature -Name $requiredFeatures | Where-Object { -not $_.Installed } | Select-Object -ExpandProperty Name)
        if ($missing.Count -gt 0) {
            Write-Host "Installing missing IIS features: $($missing -join ', ')..." -ForegroundColor Yellow
            Install-WindowsFeature -Name $missing | Out-Null
        }
        Write-Host "[OK] All required IIS and ASP.NET 4.x features are installed." -ForegroundColor Green
    } else {
        Write-Warning "Install-WindowsFeature cmdlet not available (non-Server OS). Ensure IIS + ASP.NET 4.x are enabled manually."
    }

    foreach ($svcName in @("WAS", "W3SVC")) {
        Set-Service -Name $svcName -StartupType Automatic
        $s = Get-Service -Name $svcName
        if ($s.Status -ne "Running") { Start-Service -Name $svcName }
    }
    Write-Host "[OK] WAS and W3SVC services are Running (Automatic)." -ForegroundColor Green

    # --- Phase 6: Stage Folders, Redirect Page & Copy Application Files ---
    Write-Step "6/12 Copying /iclock, /ESS & Creating Root Redirect to /ESS/"

    foreach ($pool in @($IclockPool, $EssPool)) {
        Invoke-AppCmd -Arguments @("stop", "apppool", "/apppool.name:$pool") -IgnoreError | Out-Null
    }
    Start-Sleep -Seconds 2

    foreach ($dir in @($RootFolder, $IclockTarget, $EssTarget)) {
        if (-not (Test-Path $dir)) {
            New-Item -Path $dir -ItemType Directory -Force | Out-Null
        }
    }

    $RedirectHtml = @'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta http-equiv="refresh" content="0; url=/ESS/">
  <title>Redirecting to Employee Self Service...</title>
  <script>window.location.replace("/ESS/");</script>
</head>
<body>
  <p>Redirecting to <a href="/ESS/">Employee Self Service</a>...</p>
</body>
</html>
'@
    Set-Content -Path (Join-Path $RootFolder "index.html") -Value $RedirectHtml -Encoding UTF8
    Write-Host "[OK] Created root redirect page -> $RootFolder\index.html (redirects to /ESS/)" -ForegroundColor Green

    Copy-Item -Path "$($Sources.Iclock)\*" -Destination $IclockTarget -Recurse -Force
    Write-Host "[OK] Copied iclock files -> $IclockTarget" -ForegroundColor Green

    Copy-Item -Path "$($Sources.Ess)\*" -Destination $EssTarget -Recurse -Force
    Write-Host "[OK] Copied ESS files    -> $EssTarget" -ForegroundColor Green

    # --- Phase 7: Configure App Pools & NTFS Permissions ---
    Write-Step "7/12 Configuring IIS Application Pools & NTFS Permissions"

    Ensure-AppPool -PoolName $IclockPool
    Ensure-AppPool -PoolName $EssPool

    & icacls $IclockTarget /grant "IIS_IUSRS:(OI)(CI)F" /grant "IUSR:(OI)(CI)F" /grant "IIS AppPool\${IclockPool}:(OI)(CI)F" /T /Q | Out-Null
    & icacls $EssTarget    /grant "IIS_IUSRS:(OI)(CI)F" /grant "IUSR:(OI)(CI)F" /grant "IIS AppPool\${EssPool}:(OI)(CI)F"    /T /Q | Out-Null
    & icacls $RootFolder   /grant "IIS_IUSRS:(OI)(CI)RX" /grant "IUSR:(OI)(CI)RX" /T /Q | Out-Null
    Write-Host "[OK] Applied NTFS permissions on iclock, ESS, and root folders." -ForegroundColor Green

    # --- Phase 8: Configure IIS Websites, Bindings & Sub-Applications ---
    Write-Step "8/12 Configuring IIS Websites, Bindings & Sub-Applications"

    if ($BindPort80ForIpAccess) {
        $defCheck = Invoke-AppCmd -Arguments @("list", "site", "Default Web Site") -IgnoreError
        if ($defCheck.ExitCode -eq 0 -and $defCheck.Output -match "http/\*:${IpPort}:(,|\))") {
            Invoke-AppCmd -Arguments @("stop", "site", "Default Web Site") -IgnoreError | Out-Null
            Invoke-AppCmd -Arguments @("set", "site", "Default Web Site", "/serverAutoStart:false") -IgnoreError | Out-Null
            Write-Host "[OK] Stopped 'Default Web Site' to free wildcard Port $IpPort for bare-IP ESS access." -ForegroundColor Yellow
        }
    }

    $bindingList = @("http/*:${MainPort}:")
    if ($BindPort80ForIpAccess -and $IpPort -ne $MainPort) {
        $bindingList += "http/*:${IpPort}:"
    }
    if ($ConfigureDomainSite -and $DomainTargetMode -eq "Redirect") {
        $bindingList += "http/*:${DomainPort}:${DomainHost}"
    }
    $MainBindings = ($bindingList | Select-Object -Unique) -join ","

    $siteCheck = Invoke-AppCmd -Arguments @("list", "site", "/name:$MainSiteName") -IgnoreError
    if ($siteCheck.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($siteCheck.Output)) {
        Invoke-AppCmd -Arguments @("delete", "site", $MainSiteName) | Out-Null
    }
    Invoke-AppCmd -Arguments @(
        "add", "site",
        "/name:$MainSiteName",
        "/bindings:$MainBindings",
        "/physicalPath:$RootFolder"
    ) | Out-Null
    Invoke-AppCmd -Arguments @("set", "site", $MainSiteName, "/serverAutoStart:true") | Out-Null
    Invoke-AppCmd -Arguments @("set", "config", "$MainSiteName/", "/section:defaultDocument", "/enabled:true") | Out-Null

    Invoke-AppCmd -Arguments @(
        "add", "app",
        "/site.name:$MainSiteName",
        "/path:/iclock",
        "/physicalPath:$IclockTarget",
        "/applicationPool:$IclockPool"
    ) | Out-Null

    Invoke-AppCmd -Arguments @(
        "add", "app",
        "/site.name:$MainSiteName",
        "/path:/ESS",
        "/physicalPath:$EssTarget",
        "/applicationPool:$EssPool"
    ) | Out-Null

    Write-Host "[OK] Configured '$MainSiteName' ($MainBindings) with /ESS and /iclock." -ForegroundColor Green

    if ($ConfigureDomainSite -and $DomainTargetMode -eq "ESS") {
        $domCheck = Invoke-AppCmd -Arguments @("list", "site", "/name:$DomainSiteName") -IgnoreError
        if ($domCheck.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($domCheck.Output)) {
            Invoke-AppCmd -Arguments @("delete", "site", $DomainSiteName) | Out-Null
        }
        Invoke-AppCmd -Arguments @(
            "add", "site",
            "/name:$DomainSiteName",
            "/bindings:http/*:${DomainPort}:${DomainHost}",
            "/physicalPath:$EssTarget"
        ) | Out-Null
        Invoke-AppCmd -Arguments @("set", "app", "$DomainSiteName/", "/applicationPool:$EssPool") | Out-Null
        Invoke-AppCmd -Arguments @("set", "site", $DomainSiteName, "/serverAutoStart:true") | Out-Null
        Write-Host "[OK] Configured dedicated domain site '$DomainSiteName' (http://${DomainHost}:${DomainPort}/ -> ESS)." -ForegroundColor Green
    }

    # --- Phase 9: Update Web.config Files ---
    Write-Step "9/12 Updating Web.config for /iclock and /ESS"

    Update-AppWebConfig -TargetDir $IclockTarget -OleConnStr $WorkingOleDb -SqlConnStr $SqlConnStr -AppLabel "iclock"
    Update-AppWebConfig -TargetDir $EssTarget    -OleConnStr $WorkingOleDb -SqlConnStr $SqlConnStr -AppLabel "ESS"

    # --- Phase 10: Configure Windows Firewall ---
    Write-Step "10/12 Configuring Windows Firewall Inbound Rules"

    Ensure-FirewallRule -DisplayName "eTimeTrackLiteWeb HTTP Port $MainPort" -Port $MainPort -Profile @("Any")

    if ($BindPort80ForIpAccess -and $IpPort -ne $MainPort) {
        Ensure-FirewallRule -DisplayName "eTimeTrackLiteWeb HTTP Port $IpPort" -Port $IpPort -Profile @("Any")
    }

    if ($ConfigureDomainSite -and $DomainPort -ne $MainPort -and (-not $BindPort80ForIpAccess -or $DomainPort -ne $IpPort)) {
        Ensure-FirewallRule -DisplayName "eTimeTrackESS HTTP Port $DomainPort" -Port $DomainPort -Profile @("Any")
    }

    if ($OpenSqlPortForLan) {
        Ensure-FirewallRule -DisplayName "SQL Server TCP $SqlPort (LAN)" -Port $SqlPort -Profile @("Domain", "Private")
    } else {
        Write-Host "[INFO] Skipped inbound TCP $SqlPort firewall rule (loopback only)." -ForegroundColor DarkGray
    }

    # --- Phase 11: Harden eTimeTrackWebScheduler Service ---
    Write-Step "11/12 Hardening eTimeTrackWebScheduler Windows Service"

    $schedServices = @(Get-Service | Where-Object {
        $_.Name -match 'eTimeTrack|WebScheduler|eSSL' -or $_.DisplayName -match 'eTimeTrack|WebScheduler'
    })

    if ($schedServices.Count -gt 0) {
        foreach ($svc in $schedServices) {
            Set-Service -Name $svc.Name -StartupType Automatic
            if ($svc.Status -ne "Running") { Start-Service -Name $svc.Name }
            & sc.exe failure $svc.Name reset= 86400 actions= restart/60000/restart/60000/restart/60000 | Out-Null
            Write-Host "[OK] Hardened service '$($svc.Name)' (Automatic + 60s failure auto-restart)." -ForegroundColor Green
        }
    } else {
        Write-Warning "No eTimeTrackWebScheduler service detected yet. Install it if needed, then re-run to apply auto-recovery."
    }

    # --- Phase 12: Start Sites & Run Live HTTP Verification ---
    Write-Step "12/12 Starting IIS Sites & Running End-to-End Verification"

    foreach ($pool in @($IclockPool, $EssPool)) {
        Invoke-AppCmd -Arguments @("start", "apppool", "/apppool.name:$pool") -IgnoreError | Out-Null
        Invoke-AppCmd -Arguments @("recycle", "apppool", "/apppool.name:$pool") -IgnoreError | Out-Null
    }
    Invoke-AppCmd -Arguments @("start", "site", $MainSiteName) -IgnoreError | Out-Null
    if ($ConfigureDomainSite -and $DomainTargetMode -eq "ESS") {
        Invoke-AppCmd -Arguments @("start", "site", $DomainSiteName) -IgnoreError | Out-Null
    }

    Start-Sleep -Seconds 3

    Write-Host "`n--- Registered IIS Applications ---" -ForegroundColor Cyan
    (Invoke-AppCmd -Arguments @("list", "app", "/site.name:$MainSiteName")).Output | Write-Host

    Write-Host "`n--- Live Endpoint Checks (Proxy Bypassed) ---" -ForegroundColor Cyan
    $endpoints = @(
        "http://127.0.0.1:$MainPort/",
        "http://127.0.0.1:$MainPort/ESS/",
        "http://127.0.0.1:$MainPort/iclock/",
        "http://127.0.0.1:$MainPort/iclock/cdata.aspx"
    )
    if ($BindPort80ForIpAccess -and $IpPort -ne $MainPort) {
        $endpoints = @(
            "http://127.0.0.1:$IpPort/",
            "http://127.0.0.1:$IpPort/ESS/",
            "http://127.0.0.1:$IpPort/iclock/"
        ) + $endpoints
    }
    foreach ($url in $endpoints) {
        $statusLine = (& curl.exe -sS -I --max-time 15 --noproxy "*" $url 2>&1 | Select-Object -First 1)
        Write-Host "  $url  -->  $statusLine" -ForegroundColor Green
    }

    if ($ConfigureDomainSite) {
        $domStatus = (& curl.exe -sS -I --max-time 15 --noproxy "*" -H "Host: $DomainHost" "http://127.0.0.1:$DomainPort/" 2>&1 | Select-Object -First 1)
        Write-Host "  http://${DomainHost}:${DomainPort}/  -->  $domStatus" -ForegroundColor Green
    }

    Write-Host "`n--- Shareable LAN URLs ---" -ForegroundColor Cyan
    $lanIps = Get-NetIPAddress -AddressFamily IPv4 | Where-Object {
        $_.IPAddress -notlike "127.*" -and $_.IPAddress -notlike "169.254.*" -and $_.PrefixOrigin -ne "WellKnown"
    }
    foreach ($ip in $lanIps) {
        if ($BindPort80ForIpAccess) {
            $portSuffix = if ($IpPort -eq 80) { "" } else { ":$IpPort" }
            Write-Host "  [$($ip.InterfaceAlias)] Employee ESS (Bare IP) : http://$($ip.IPAddress)$portSuffix/  (redirects to /ESS/)" -ForegroundColor Green
            Write-Host "  [$($ip.InterfaceAlias)] Admin Portal           : http://$($ip.IPAddress)$portSuffix/iclock/" -ForegroundColor Yellow
        } else {
            Write-Host "  [$($ip.InterfaceAlias)] Employee ESS           : http://$($ip.IPAddress):$MainPort/  (redirects to /ESS/)" -ForegroundColor Green
        }
        Write-Host "  [$($ip.InterfaceAlias)] Biometric Push / Admin : http://$($ip.IPAddress):$MainPort/iclock/" -ForegroundColor Yellow
    }

    if ($ConfigureDomainSite) {
        $dSuffix = if ($DomainPort -eq 80) { "" } else { ":$DomainPort" }
        Write-Host "  [Domain] Employee ESS : http://${DomainHost}${dSuffix}/  (ensure DNS A-record points to server IP)" -ForegroundColor Green
    }

    $recentErrors = @(Get-ChildItem -Path (Join-Path $IclockTarget "ErrorFiles") -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 3)
    if ($recentErrors.Count -gt 0) {
        Write-Host "`n--- Recent Files in iclock\ErrorFiles ---" -ForegroundColor DarkYellow
        $recentErrors | Select-Object Name, LastWriteTime, Length | Format-Table -AutoSize
    }

    Write-Host "`nDeployment Complete! Log saved to: $LogFile" -ForegroundColor Green
    Write-Host "Default admin login on /iclock/ is typically essl / essl." -ForegroundColor Cyan

} finally {
    if ($TranscriptStarted) {
        try { Stop-Transcript | Out-Null } catch {}
    }
}
