#requires -Version 5.1
<#
.SYNOPSIS
    GUI utility for securely wiping and formatting multiple physical disks.

.DESCRIPTION
    MassWipe is intended for technician bench use when sanitizing client hard
    drives before reuse, recycling, or disposal. It lists physical disks,
    protects existing/system disks by default, supports USB-attached drives,
    and requires two destructive-action confirmations before wiping.

    Run PowerShell as Administrator:
        powershell.exe -ExecutionPolicy Bypass -File .\MassWipe-GUI.ps1

    Wipe methods:
      - Quick format only: clears/recreates partitions and quick-formats.
      - Full format: clears/recreates partitions and runs a full format.
      - Secure zero pass: overwrites the whole physical disk with zeroes.
      - DoD 5220.22-M 3 pass: zero, 0xFF, random.
      - DoD 5220.22-M 7 pass: legacy seven-pass overwrite pattern.

    Clone mode:
      - Select one source disk and one or more destination disks.
      - Copies the source disk byte-for-byte to each destination disk.
      - Destination disks must be at least as large as the source and are
        destructive targets.

    Notes:
      - Overwrite wiping is appropriate for conventional HDDs.
      - SSD/NVMe drives should preferably be sanitized with manufacturer secure
        erase, ATA Secure Erase, NVMe Format/Sanitize, or crypto erase.
      - Existing disks are protected through a ProgramData baseline file.
#>

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$Script:AppName = 'MassWipe Secure Disk Formatter'
$Script:ProgramDataPath = Join-Path $env:ProgramData 'MassWipe'
$Script:BaselinePath = Join-Path $Script:ProgramDataPath 'protected-disks.json'
$Script:LogPath = Join-Path $Script:ProgramDataPath 'MassWipe.log'
$Script:SettingsPath = Join-Path $Script:ProgramDataPath 'settings.json'
$Script:ProjectsPath = Join-Path $Script:ProgramDataPath 'Projects'
$Script:CertificatesPath = Join-Path $Script:ProgramDataPath 'Certificates'
$Script:DiagnosticsPath = Join-Path $Script:ProgramDataPath 'Diagnostics'
$Script:RefreshTimer = $null
$Script:BulkOptionText = 'Use bulk option'

function Enable-ControlDoubleBuffering {
    param([Windows.Forms.Control]$Control)

    if (-not $Control) { return }

    try {
        $property = $Control.GetType().GetProperty('DoubleBuffered', [Reflection.BindingFlags]'Instance,NonPublic')
        if ($property) {
            $property.SetValue($Control, $true, $null)
        }
    } catch {
        # Double buffering is an optional paint optimization; ignore controls that block it.
    }
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Log {
    param([string]$Message)

    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message

    try {
        if (-not (Test-Path -LiteralPath $Script:ProgramDataPath)) {
            New-Item -Path $Script:ProgramDataPath -ItemType Directory -Force | Out-Null
        }

        Add-Content -Path $Script:LogPath -Value $line -Encoding UTF8
    } catch {
        $fallbackLog = Join-Path $env:TEMP 'MassWipe.log'
        try {
            Add-Content -Path $fallbackLog -Value $line -Encoding UTF8
            $Script:LogPath = $fallbackLog
        } catch {
            # Logging must never stop the wipe workflow or the GUI.
        }
    }
}

function Ensure-AppFolders {
    foreach ($path in @($Script:ProgramDataPath, $Script:ProjectsPath, $Script:CertificatesPath, $Script:DiagnosticsPath)) {
        if (-not (Test-Path -LiteralPath $path)) {
            New-Item -Path $path -ItemType Directory -Force | Out-Null
        }
    }
}

function ConvertTo-SafeFileName {
    param([string]$Text)

    $safe = [regex]::Replace([string]$Text, '[\\/:*?"<>|]+', '-')
    $safe = [regex]::Replace($safe, '\s+', ' ').Trim()
    if ([string]::IsNullOrWhiteSpace($safe)) {
        return 'MassWipe-Project'
    }
    return $safe
}

function ConvertTo-HtmlText {
    param([object]$Value)

    if ($null -eq $Value) { return '' }
    return [System.Net.WebUtility]::HtmlEncode([string]$Value)
}

function Get-ModelOverrideChoices {
    return @(
        'Unknown'
        'Unknown HDD'
        'Unknown SSD'
        'Unknown NVMe'
        'Western Digital'
        'Seagate'
        'Toshiba'
        'Hitachi/HGST'
        'Samsung'
        'Crucial'
        'Kingston'
        'SanDisk'
        'Intel'
        'Micron'
        'SK hynix'
        'SABRENT'
    )
}

function Get-MediaTypeChoices {
    return @(
        'Unknown'
        'HDD'
        'SSD'
        'NVMe'
        'USB Flash'
        'SD Card'
        'Unspecified'
    )
}

function Get-WipeMethodChoices {
    return @(
        'Secure zero pass'
        'DoD 5220.22-M 3 pass'
        'DoD 5220.22-M 7 pass'
        'Full format'
        'Quick format only'
    )
}

function Get-FileSystemChoices {
    return @(
        'NTFS'
        'exFAT'
    )
}

function Get-PerDriveFormatAfterChoices {
    return @(
        $Script:BulkOptionText
        'Yes'
        'No'
    )
}

function Resolve-PerDriveChoice {
    param(
        [string]$Value,
        [string]$BulkValue,
        [string[]]$AllowedValues
    )

    if ([string]::IsNullOrWhiteSpace($Value) -or $Value -eq $Script:BulkOptionText) {
        return $BulkValue
    }

    if ($AllowedValues -contains $Value) {
        return $Value
    }

    return $BulkValue
}

function Resolve-PerDriveFormatAfter {
    param(
        [string]$Value,
        [bool]$BulkValue
    )

    switch ($Value) {
        'Yes' { return $true }
        'No' { return $false }
        default { return $BulkValue }
    }
}

function Get-ResolvedWipeOptionsForRow {
    param(
        [object]$Row,
        [string]$BulkMethod,
        [string]$BulkFileSystem,
        [string]$BulkVolumeLabel,
        [bool]$BulkFormatAfterWipe
    )

    $volumeLabel = $BulkVolumeLabel
    $perDriveVolumeLabel = [string](Get-ObjectPropertyValue -InputObject $Row -Name 'PerDriveVolumeLabel' -Default '')
    if (-not [string]::IsNullOrWhiteSpace($perDriveVolumeLabel)) {
        $volumeLabel = $perDriveVolumeLabel
    }

    return [pscustomobject]@{
        Method = Resolve-PerDriveChoice -Value ([string](Get-ObjectPropertyValue -InputObject $Row -Name 'PerDriveMethod' -Default $Script:BulkOptionText)) -BulkValue $BulkMethod -AllowedValues (Get-WipeMethodChoices)
        FileSystem = Resolve-PerDriveChoice -Value ([string](Get-ObjectPropertyValue -InputObject $Row -Name 'PerDriveFileSystem' -Default $Script:BulkOptionText)) -BulkValue $BulkFileSystem -AllowedValues (Get-FileSystemChoices)
        VolumeLabel = $volumeLabel
        FormatAfterWipe = Resolve-PerDriveFormatAfter -Value ([string](Get-ObjectPropertyValue -InputObject $Row -Name 'PerDriveFormatAfterWipe' -Default $Script:BulkOptionText)) -BulkValue $BulkFormatAfterWipe
    }
}

function Get-CertificateMediaText {
    param([string]$MediaType)

    if ([string]::IsNullOrWhiteSpace($MediaType)) { return 'Unknown' }
    switch -Regex ($MediaType) {
        '^Unspecified$' { return 'Unknown' }
        '^Unspecified media$' { return 'Unknown' }
        '^Fixed hard disk media$' { return 'HDD/SSD' }
        default { return $MediaType }
    }
}

function Get-CertificateMethodText {
    param([string]$Method)

    switch ($Method) {
        'Quick format only' { return 'Quick format' }
        'Secure zero pass' { return 'Zero pass' }
        'DoD 5220.22-M 3 pass' { return 'DoD 3-pass' }
        'DoD 5220.22-M 7 pass' { return 'DoD 7-pass' }
        'Disk clone' { return 'Disk clone' }
        default { return $Method }
    }
}

function Get-RegexGroupValue {
    param(
        [string]$Text,
        [string]$Pattern,
        [string]$GroupName
    )

    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $match = [regex]::Match($Text, $Pattern)
    if (-not $match.Success) { return '' }
    return $match.Groups[$GroupName].Value
}

function Load-AppSettings {
    Ensure-AppFolders
    $defaults = [pscustomobject]@{
        CompanyName = 'Your Company'
        TechnicianName = $env:USERNAME
        CompanyAddress = ''
        CompanyPhone = ''
        CompanyEmail = ''
        LogoPath = ''
        CertificateOutputFolder = $Script:CertificatesPath
        CertificateStatement = 'The listed storage devices were sanitized using the method shown for each device. Drive identity is recorded from information exposed by Windows and attached storage hardware.'
    }

    if (-not (Test-Path -LiteralPath $Script:SettingsPath)) {
        Save-AppSettings -Settings $defaults
        return $defaults
    }

    try {
        $loaded = Get-Content -Path $Script:SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($property in $defaults.PSObject.Properties.Name) {
            if ($null -eq $loaded.PSObject.Properties[$property]) {
                $loaded | Add-Member -NotePropertyName $property -NotePropertyValue $defaults.$property
            }
        }
        return $loaded
    } catch {
        Write-Log "Failed to load settings: $($_.Exception.Message)"
        return $defaults
    }
}

function Save-AppSettings {
    param([object]$Settings)

    Ensure-AppFolders
    $Settings | ConvertTo-Json -Depth 6 | Set-Content -Path $Script:SettingsPath -Encoding UTF8
}

function New-WipeProject {
    param(
        [string]$ClientName,
        [string]$JobReference,
        [string]$Notes
    )

    Ensure-AppFolders
    $projectId = (Get-Date -Format 'yyyyMMdd-HHmmss')
    $safeClient = ConvertTo-SafeFileName -Text $ClientName
    $path = Join-Path $Script:ProjectsPath ("$projectId-$safeClient.json")
    $project = [pscustomobject]@{
        ProjectId = $projectId
        ClientName = $ClientName
        JobReference = $JobReference
        Notes = $Notes
        StartedAt = (Get-Date).ToString('o')
        ClosedAt = ''
        Status = 'Open'
        ProjectPath = $path
        Drives = @()
    }
    Save-WipeProject -Project $project
    return $project
}

function Save-WipeProject {
    param([object]$Project)

    Ensure-AppFolders
    if ([string]::IsNullOrWhiteSpace($Project.ProjectPath)) {
        $safeClient = ConvertTo-SafeFileName -Text $Project.ClientName
        $Project.ProjectPath = Join-Path $Script:ProjectsPath ("$($Project.ProjectId)-$safeClient.json")
    }
    $Project | ConvertTo-Json -Depth 8 | Set-Content -Path $Project.ProjectPath -Encoding UTF8
}

function Load-WipeProject {
    param([string]$Path)

    $project = Get-Content -Path $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $project.PSObject.Properties['ProjectPath']) {
        $project | Add-Member -NotePropertyName 'ProjectPath' -NotePropertyValue $Path
    } else {
        $project.ProjectPath = $Path
    }
    if ($null -eq $project.PSObject.Properties['Status'] -or [string]::IsNullOrWhiteSpace($project.Status)) {
        $project | Add-Member -NotePropertyName 'Status' -NotePropertyValue 'Open' -Force
    }
    if ($null -eq $project.PSObject.Properties['Drives']) {
        $project | Add-Member -NotePropertyName 'Drives' -NotePropertyValue @() -Force
    }
    return $project
}

function Get-WipeProjects {
    Ensure-AppFolders
    $projects = New-Object System.Collections.Generic.List[object]
    foreach ($file in (Get-ChildItem -LiteralPath $Script:ProjectsPath -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)) {
        try {
            $project = Load-WipeProject -Path $file.FullName
            $projects.Add([pscustomobject]@{
                ProjectId = [string]$project.ProjectId
                ClientName = [string]$project.ClientName
                JobReference = [string]$project.JobReference
                Status = [string]$project.Status
                Drives = @($project.Drives).Count
                Started = [string]$project.StartedAt
                Closed = [string]$project.ClosedAt
                ProjectPath = [string]$project.ProjectPath
                LastWriteTime = $file.LastWriteTime
            })
        } catch {
            Write-Log "Failed to load project $($file.FullName): $($_.Exception.Message)"
        }
    }
    return $projects
}

function Format-ProjectDate {
    param([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { return '' }
    try {
        return ([datetime]$Value).ToString('yyyy-MM-dd HH:mm')
    } catch {
        return $Value
    }
}

function Set-ProjectStatus {
    param(
        [object]$Project,
        [string]$Status
    )

    $Project.Status = $Status
    if ($Status -eq 'Closed' -and [string]::IsNullOrWhiteSpace($Project.ClosedAt)) {
        $Project.ClosedAt = (Get-Date).ToString('o')
    }
    if ($Status -eq 'Open') {
        $Project.ClosedAt = ''
    }
    Save-WipeProject -Project $Project
}

function Get-LogoDataUri {
    param([string]$LogoPath)

    if ([string]::IsNullOrWhiteSpace($LogoPath) -or -not (Test-Path -LiteralPath $LogoPath)) {
        return ''
    }

    $extension = [System.IO.Path]::GetExtension($LogoPath).ToLowerInvariant()
    $mime = switch ($extension) {
        '.jpg' { 'image/jpeg' }
        '.jpeg' { 'image/jpeg' }
        '.png' { 'image/png' }
        '.gif' { 'image/gif' }
        default { 'application/octet-stream' }
    }

    $bytes = [System.IO.File]::ReadAllBytes($LogoPath)
    return "data:$mime;base64,$([Convert]::ToBase64String($bytes))"
}

function Add-DriveRecordToProject {
    param(
        [object]$Project,
        [object]$DiskRow,
        [string]$Method,
        [string]$FileSystem,
        [string]$VolumeLabel,
        [string]$Result
    )

    if (-not $Project -or $Project.Status -ne 'Open') {
        return
    }

    $record = [pscustomobject]@{
        CompletedAt = (Get-Date).ToString('o')
        Result = $Result
        Method = $Method
        FileSystem = $FileSystem
        VolumeLabel = $VolumeLabel
        DiskNumberAtTime = $DiskRow.Number
        DisplayName = $DiskRow.FriendlyName
        ReportedModel = $DiskRow.ReportedModel
        PhysicalDiskName = $DiskRow.PhysicalDiskName
        Win32Model = $DiskRow.Win32Model
        SerialNumber = $DiskRow.SerialNumber
        Win32SerialNumber = $DiskRow.Win32SerialNumber
        PhysicalSerialNumber = $DiskRow.PhysicalSerialNumber
        UniqueId = $DiskRow.UniqueId
        BusType = $DiskRow.BusType
        InterfaceType = $DiskRow.InterfaceType
        MediaType = $DiskRow.MediaType
        PartitionStyleBefore = $DiskRow.PartitionStyle
        SizeBytes = $DiskRow.SizeBytes
        Size = $DiskRow.Size
        VolumesBefore = $DiskRow.Volumes
        IdentitySource = $DiskRow.IdentitySource
        BridgeWarning = $DiskRow.BridgeWarning
    }

    $existing = @($Project.Drives)
    $Project.Drives = @($existing + $record)
    Save-WipeProject -Project $Project
}

function Format-NullableValue {
    param(
        [object]$Value,
        [string]$Suffix = ''
    )

    if ($null -eq $Value) { return 'Not reported' }
    $text = ([string]$Value).Trim()
    if ([string]::IsNullOrWhiteSpace($text)) { return 'Not reported' }
    if (-not [string]::IsNullOrWhiteSpace($Suffix)) { return "$text$Suffix" }
    return $text
}

function Format-HealthBytes {
    param([object]$Bytes)

    if ($null -eq $Bytes) { return 'Not reported' }
    try {
        $value = [UInt64]$Bytes
        if ($value -eq 0) { return '0 bytes' }
        return Get-DiskSizeText -Bytes $value
    } catch {
        return 'Not reported'
    }
}

function Format-HealthHours {
    param([object]$Hours)

    if ($null -eq $Hours) { return 'Not reported' }
    try {
        $value = [double]$Hours
        if ($value -lt 0) { return 'Not reported' }
        $days = $value / 24
        if ($days -ge 1) {
            return ('{0:N0} hr ({1:N1} days)' -f $value, $days)
        }
        return ('{0:N0} hr' -f $value)
    } catch {
        return 'Not reported'
    }
}

function Get-NumericPropertyValue {
    param(
        [object]$InputObject,
        [string]$Name
    )

    $value = Get-ObjectPropertyValue -InputObject $InputObject -Name $Name -Default $null
    if ($null -eq $value -or [string]::IsNullOrWhiteSpace([string]$value)) { return $null }
    try { return [double]$value } catch { return $null }
}

function Get-NormalizedHardwareId {
    param([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) { return '' }
    return ([regex]::Replace($Value.ToUpperInvariant(), '[^A-Z0-9]', ''))
}

function Find-SmartctlPath {
    $candidates = @(
        'smartctl.exe'
        (Join-Path $PSScriptRoot 'smartctl.exe')
        (Join-Path $PSScriptRoot 'smartmontools\bin\smartctl.exe')
        'C:\Program Files\smartmontools\bin\smartctl.exe'
        'C:\Program Files (x86)\smartmontools\bin\smartctl.exe'
    )

    foreach ($candidate in $candidates) {
        try {
            $command = Get-Command $candidate -ErrorAction SilentlyContinue
            if ($command) { return $command.Source }
        } catch {
            # Keep searching other common locations.
        }
    }

    return ''
}

function Install-Smartmontools {
    param([scriptblock]$StatusCallback = $null)

    $existingPath = Find-SmartctlPath
    if (-not [string]::IsNullOrWhiteSpace($existingPath)) {
        return $existingPath
    }

    if ($StatusCallback) {
        $StatusCallback.Invoke('smartctl.exe was not found. Attempting to install smartmontools...')
    }
    Write-Log 'smartctl.exe was not found. Attempting smartmontools installation.'

    $installAttempts = New-Object System.Collections.Generic.List[string]
    $winget = Get-Command 'winget.exe' -ErrorAction SilentlyContinue
    if ($winget) {
        try {
            if ($StatusCallback) {
                $StatusCallback.Invoke('Installing smartmontools with winget. This may take a minute...')
            }
            $arguments = @(
                'install'
                '--id'
                'smartmontools.smartmontools'
                '--exact'
                '--silent'
                '--accept-package-agreements'
                '--accept-source-agreements'
                '--disable-interactivity'
            )
            $process = Start-Process -FilePath $winget.Source -ArgumentList $arguments -Wait -PassThru -WindowStyle Hidden
            $installAttempts.Add("winget exit code $($process.ExitCode)")
            Write-Log "smartmontools winget install exit code: $($process.ExitCode)"
            $installedPath = Find-SmartctlPath
            if (-not [string]::IsNullOrWhiteSpace($installedPath)) {
                Write-Log "smartctl.exe found after winget install: $installedPath"
                return $installedPath
            }
        } catch {
            $installAttempts.Add("winget failed: $($_.Exception.Message)")
            Write-Log "WARN: smartmontools winget install failed: $($_.Exception.Message)"
        }
    } else {
        $installAttempts.Add('winget.exe not found')
    }

    $choco = Get-Command 'choco.exe' -ErrorAction SilentlyContinue
    if ($choco) {
        try {
            if ($StatusCallback) {
                $StatusCallback.Invoke('Installing smartmontools with Chocolatey. This may take a minute...')
            }
            $arguments = @('install', 'smartmontools', '-y', '--no-progress')
            $process = Start-Process -FilePath $choco.Source -ArgumentList $arguments -Wait -PassThru -WindowStyle Hidden
            $installAttempts.Add("Chocolatey exit code $($process.ExitCode)")
            Write-Log "smartmontools Chocolatey install exit code: $($process.ExitCode)"
            $installedPath = Find-SmartctlPath
            if (-not [string]::IsNullOrWhiteSpace($installedPath)) {
                Write-Log "smartctl.exe found after Chocolatey install: $installedPath"
                return $installedPath
            }
        } catch {
            $installAttempts.Add("Chocolatey failed: $($_.Exception.Message)")
            Write-Log "WARN: smartmontools Chocolatey install failed: $($_.Exception.Message)"
        }
    } else {
        $installAttempts.Add('choco.exe not found')
    }

    $message = "smartmontools could not be installed automatically. Attempts: $($installAttempts -join '; '). Install it with winget using: winget install --id smartmontools.smartmontools --exact --silent --accept-package-agreements --accept-source-agreements"
    Write-Log "WARN: $message"
    throw $message
}

function Get-SmartctlReports {
    $smartctlPath = Find-SmartctlPath
    if ([string]::IsNullOrWhiteSpace($smartctlPath)) {
        Write-Log 'WARN: smartctl.exe was not found. Disk health report will use Windows counters only.'
        return @()
    }

    $devices = @()
    try {
        $scanJson = & $smartctlPath -j --scan-open 2>$null
        if ($LASTEXITCODE -gt 1 -or [string]::IsNullOrWhiteSpace(($scanJson -join [Environment]::NewLine))) {
            Write-Log "WARN: smartctl scan failed with exit code $LASTEXITCODE."
            return @()
        }
        $scan = ($scanJson -join [Environment]::NewLine) | ConvertFrom-Json
        $devices = @($scan.devices)
    } catch {
        Write-Log "WARN: smartctl scan failed: $($_.Exception.Message)"
        return @()
    }

    $reports = New-Object System.Collections.Generic.List[object]
    foreach ($device in $devices) {
        $name = [string](Get-ObjectPropertyValue -InputObject $device -Name 'name' -Default '')
        $type = [string](Get-ObjectPropertyValue -InputObject $device -Name 'type' -Default '')
        if ([string]::IsNullOrWhiteSpace($name)) { continue }

        try {
            $args = @('-a', '-j', $name)
            if (-not [string]::IsNullOrWhiteSpace($type)) {
                $args += @('-d', $type)
            }
            $jsonLines = & $smartctlPath @args 2>$null
            if ([string]::IsNullOrWhiteSpace(($jsonLines -join [Environment]::NewLine))) { continue }
            $report = ($jsonLines -join [Environment]::NewLine) | ConvertFrom-Json
            $report | Add-Member -NotePropertyName 'SmartctlDeviceName' -NotePropertyValue $name -Force
            $report | Add-Member -NotePropertyName 'SmartctlDeviceType' -NotePropertyValue $type -Force
            [void]$reports.Add($report)
        } catch {
            Write-Log "WARN: smartctl details failed for ${name}: $($_.Exception.Message)"
        }
    }

    return $reports.ToArray()
}

function Find-SmartctlReportForRow {
    param(
        [object[]]$Reports,
        [object]$Row
    )

    $rowSerials = @(
        [string](Get-ObjectPropertyValue -InputObject $Row -Name 'SerialNumber' -Default '')
        [string](Get-ObjectPropertyValue -InputObject $Row -Name 'Win32SerialNumber' -Default '')
        [string](Get-ObjectPropertyValue -InputObject $Row -Name 'PhysicalSerialNumber' -Default '')
    ) | ForEach-Object { Get-NormalizedHardwareId -Value $_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }

    foreach ($report in @($Reports)) {
        $reportSerial = Get-NormalizedHardwareId -Value ([string](Get-ObjectPropertyValue -InputObject $report -Name 'serial_number' -Default ''))
        if ([string]::IsNullOrWhiteSpace($reportSerial)) { continue }
        foreach ($rowSerial in $rowSerials) {
            if ($rowSerial -eq $reportSerial -or $rowSerial.Contains($reportSerial) -or $reportSerial.Contains($rowSerial)) {
                return $report
            }
        }
    }

    $rowModel = Get-NormalizedHardwareId -Value ([string](Get-ObjectPropertyValue -InputObject $Row -Name 'ReportedModel' -Default (Get-ObjectPropertyValue -InputObject $Row -Name 'FriendlyName' -Default '')))
    $rowSize = [UInt64](Get-ObjectPropertyValue -InputObject $Row -Name 'SizeBytes' -Default 0)
    foreach ($report in @($Reports)) {
        $reportModel = Get-NormalizedHardwareId -Value ([string](Get-ObjectPropertyValue -InputObject $report -Name 'model_name' -Default (Get-ObjectPropertyValue -InputObject $report -Name 'model_family' -Default '')))
        $userCapacity = Get-ObjectPropertyValue -InputObject $report -Name 'user_capacity' -Default $null
        $reportSize = [UInt64](Get-ObjectPropertyValue -InputObject $userCapacity -Name 'bytes' -Default 0)
        $modelMatches = -not [string]::IsNullOrWhiteSpace($rowModel) -and -not [string]::IsNullOrWhiteSpace($reportModel) -and ($rowModel.Contains($reportModel) -or $reportModel.Contains($rowModel))
        $sizeMatches = $rowSize -gt 0 -and $reportSize -gt 0 -and [Math]::Abs([double]$rowSize - [double]$reportSize) -lt 64MB
        if ($modelMatches -and $sizeMatches) { return $report }
    }

    return $null
}

function Get-SmartAttribute {
    param(
        [object]$SmartctlReport,
        [int[]]$Ids = @(),
        [string[]]$Names = @()
    )

    $attributeTable = Get-ObjectPropertyValue -InputObject (Get-ObjectPropertyValue -InputObject $SmartctlReport -Name 'ata_smart_attributes' -Default $null) -Name 'table' -Default @()
    foreach ($attribute in @($attributeTable)) {
        $id = [int](Get-ObjectPropertyValue -InputObject $attribute -Name 'id' -Default -1)
        $name = [string](Get-ObjectPropertyValue -InputObject $attribute -Name 'name' -Default '')
        if (($Ids -contains $id) -or ($Names | Where-Object { $name -like $_ })) {
            return $attribute
        }
    }

    return $null
}

function Get-SmartAttributeRawValue {
    param([object]$Attribute)

    if ($null -eq $Attribute) { return $null }
    $raw = Get-ObjectPropertyValue -InputObject $Attribute -Name 'raw' -Default $null
    $value = Get-ObjectPropertyValue -InputObject $raw -Name 'value' -Default $null
    if ($null -eq $value) { return $null }
    try { return [UInt64]$value } catch { return $null }
}

function Format-NvmeDataUnits {
    param([object]$DataUnits)

    if ($null -eq $DataUnits -or [string]::IsNullOrWhiteSpace([string]$DataUnits)) { return 'Not reported' }
    try {
        $units = [double]$DataUnits
        if ($units -lt 0) { return 'Not reported' }
        $bytes = [UInt64]($units * 512000)
        return Get-DiskSizeText -Bytes $bytes
    } catch {
        return 'Not reported'
    }
}

function Get-SmartctlHealthValues {
    param([object]$SmartctlReport)

    if ($null -eq $SmartctlReport) { return $null }

    $status = Get-ObjectPropertyValue -InputObject $SmartctlReport -Name 'smart_status' -Default $null
    $passed = Get-ObjectPropertyValue -InputObject $status -Name 'passed' -Default $null
    $smartText = 'Not reported'
    if ($null -ne $passed) {
        $smartText = if ([bool]$passed) { 'SMART passed' } else { 'SMART FAILED' }
    }

    $nvmeLog = Get-ObjectPropertyValue -InputObject $SmartctlReport -Name 'nvme_smart_health_information_log' -Default $null
    if ($nvmeLog) {
        $percentageUsed = Get-NumericPropertyValue -InputObject $nvmeLog -Name 'percentage_used'
        $estimatedHealth = 'Not reported'
        if ($null -ne $percentageUsed) {
            $estimatedHealth = ('{0:N0}% remaining ({1:N0}% used)' -f ([Math]::Max(0, 100 - $percentageUsed)), $percentageUsed)
        }

        return [pscustomobject]@{
            EstimatedHealth = $estimatedHealth
            SmartPrediction = $smartText
            Temperature = Format-NullableValue -Value (Get-ObjectPropertyValue -InputObject $nvmeLog -Name 'temperature' -Default (Get-ObjectPropertyValue -InputObject (Get-ObjectPropertyValue -InputObject $SmartctlReport -Name 'temperature' -Default $null) -Name 'current' -Default $null)) -Suffix ' C'
            PowerOnHours = Format-HealthHours -Hours (Get-ObjectPropertyValue -InputObject $nvmeLog -Name 'power_on_hours' -Default (Get-ObjectPropertyValue -InputObject (Get-ObjectPropertyValue -InputObject $SmartctlReport -Name 'power_on_time' -Default $null) -Name 'hours' -Default $null))
            PowerCycleCount = Format-NullableValue -Value (Get-ObjectPropertyValue -InputObject $nvmeLog -Name 'power_cycles' -Default $null)
            TotalBytesRead = Format-NvmeDataUnits -DataUnits (Get-ObjectPropertyValue -InputObject $nvmeLog -Name 'data_units_read' -Default $null)
            TotalBytesWritten = Format-NvmeDataUnits -DataUnits (Get-ObjectPropertyValue -InputObject $nvmeLog -Name 'data_units_written' -Default $null)
            ReadErrorsTotal = Format-NullableValue -Value (Get-ObjectPropertyValue -InputObject $nvmeLog -Name 'media_errors' -Default $null)
            WriteErrorsTotal = Format-NullableValue -Value (Get-ObjectPropertyValue -InputObject $nvmeLog -Name 'media_errors' -Default $null)
            ReadErrorsUncorrected = Format-NullableValue -Value (Get-ObjectPropertyValue -InputObject $nvmeLog -Name 'num_err_log_entries' -Default $null)
            WriteErrorsUncorrected = Format-NullableValue -Value (Get-ObjectPropertyValue -InputObject $nvmeLog -Name 'num_err_log_entries' -Default $null)
            StartStopCycleCount = 'Not applicable'
            LoadUnloadCycleCount = 'Not applicable'
            Source = "smartctl $([string](Get-ObjectPropertyValue -InputObject $SmartctlReport -Name 'SmartctlDeviceName' -Default ''))"
        }
    }

    $temp = Get-ObjectPropertyValue -InputObject (Get-ObjectPropertyValue -InputObject $SmartctlReport -Name 'temperature' -Default $null) -Name 'current' -Default $null
    $powerHours = Get-ObjectPropertyValue -InputObject (Get-ObjectPropertyValue -InputObject $SmartctlReport -Name 'power_on_time' -Default $null) -Name 'hours' -Default $null
    $wearAttribute = Get-SmartAttribute -SmartctlReport $SmartctlReport -Ids @(177, 202, 231, 233) -Names @('*Wear*', '*Life*', '*Media_Wearout*')
    $wearHealth = 'Not reported'
    if ($wearAttribute) {
        $normalized = Get-ObjectPropertyValue -InputObject $wearAttribute -Name 'value' -Default $null
        if ($null -ne $normalized -and -not [string]::IsNullOrWhiteSpace([string]$normalized)) {
            $wearHealth = ('{0}% remaining (SMART normalized)' -f $normalized)
        }
    }

    $lbasWritten = Get-SmartAttributeRawValue -Attribute (Get-SmartAttribute -SmartctlReport $SmartctlReport -Ids @(241) -Names @('*Total_LBAs_Written*', '*Host_Writes*'))
    $lbasRead = Get-SmartAttributeRawValue -Attribute (Get-SmartAttribute -SmartctlReport $SmartctlReport -Ids @(242) -Names @('*Total_LBAs_Read*', '*Host_Reads*'))

    return [pscustomobject]@{
        EstimatedHealth = $wearHealth
        SmartPrediction = $smartText
        Temperature = Format-NullableValue -Value $temp -Suffix ' C'
        PowerOnHours = Format-HealthHours -Hours $powerHours
        PowerCycleCount = Format-NullableValue -Value (Get-SmartAttributeRawValue -Attribute (Get-SmartAttribute -SmartctlReport $SmartctlReport -Ids @(12) -Names @('*Power_Cycle*')))
        TotalBytesRead = if ($null -ne $lbasRead) { Format-HealthBytes -Bytes ([UInt64]($lbasRead * 512)) } else { 'Not reported' }
        TotalBytesWritten = if ($null -ne $lbasWritten) { Format-HealthBytes -Bytes ([UInt64]($lbasWritten * 512)) } else { 'Not reported' }
        ReadErrorsTotal = Format-NullableValue -Value (Get-SmartAttributeRawValue -Attribute (Get-SmartAttribute -SmartctlReport $SmartctlReport -Ids @(1, 195) -Names @('*Read_Error*', '*ECC_Error*')))
        WriteErrorsTotal = Format-NullableValue -Value (Get-SmartAttributeRawValue -Attribute (Get-SmartAttribute -SmartctlReport $SmartctlReport -Ids @(181, 182) -Names @('*Program_Fail*', '*Erase_Fail*', '*Write_Error*')))
        ReadErrorsUncorrected = Format-NullableValue -Value (Get-SmartAttributeRawValue -Attribute (Get-SmartAttribute -SmartctlReport $SmartctlReport -Ids @(187, 198) -Names @('*Uncorrect*', '*Offline_Uncorrectable*')))
        WriteErrorsUncorrected = Format-NullableValue -Value (Get-SmartAttributeRawValue -Attribute (Get-SmartAttribute -SmartctlReport $SmartctlReport -Ids @(187, 198) -Names @('*Uncorrect*', '*Offline_Uncorrectable*')))
        StartStopCycleCount = Format-NullableValue -Value (Get-SmartAttributeRawValue -Attribute (Get-SmartAttribute -SmartctlReport $SmartctlReport -Ids @(4) -Names @('*Start_Stop*')))
        LoadUnloadCycleCount = Format-NullableValue -Value (Get-SmartAttributeRawValue -Attribute (Get-SmartAttribute -SmartctlReport $SmartctlReport -Ids @(193) -Names @('*Load_Cycle*', '*Load_Unload*')))
        Source = "smartctl $([string](Get-ObjectPropertyValue -InputObject $SmartctlReport -Name 'SmartctlDeviceName' -Default ''))"
    }
}

function Select-HealthReportValue {
    param(
        [object]$Preferred,
        [object]$Fallback
    )

    $preferredText = [string]$Preferred
    if (-not [string]::IsNullOrWhiteSpace($preferredText) -and $preferredText -ne 'Not reported') {
        return $Preferred
    }
    return $Fallback
}

function Get-SmartFailurePredictionMap {
    $map = @{}
    try {
        foreach ($item in Get-CimInstance -Namespace root\wmi -ClassName MSStorageDriver_FailurePredictStatus -ErrorAction SilentlyContinue) {
            $instanceName = [string](Get-ObjectPropertyValue -InputObject $item -Name 'InstanceName' -Default '')
            $normalized = Get-NormalizedHardwareId -Value $instanceName
            if ([string]::IsNullOrWhiteSpace($normalized)) { continue }
            $map[$normalized] = [pscustomobject]@{
                PredictFailure = [bool](Get-ObjectPropertyValue -InputObject $item -Name 'PredictFailure' -Default $false)
                Reason = Get-ObjectPropertyValue -InputObject $item -Name 'Reason' -Default ''
            }
        }
    } catch {
        Write-Log "WARN: SMART failure prediction query failed: $($_.Exception.Message)"
    }
    return $map
}

function Find-SmartFailurePrediction {
    param(
        [hashtable]$Map,
        [string]$PnpDeviceId
    )

    $normalizedPnp = Get-NormalizedHardwareId -Value $PnpDeviceId
    if ([string]::IsNullOrWhiteSpace($normalizedPnp)) { return $null }

    foreach ($key in $Map.Keys) {
        if ($key.Contains($normalizedPnp) -or $normalizedPnp.Contains($key)) {
            return $Map[$key]
        }
    }

    return $null
}

function Get-DiskHealthReportRows {
    param([object[]]$Rows)

    $physicalDisks = @()
    try {
        $physicalDisks = @(Get-PhysicalDisk -ErrorAction SilentlyContinue)
    } catch {
        Write-Log "WARN: Get-PhysicalDisk health inventory failed: $($_.Exception.Message)"
    }

    $reliabilityByDeviceId = @{}
    foreach ($physical in $physicalDisks) {
        $deviceId = [string](Get-ObjectPropertyValue -InputObject $physical -Name 'DeviceId' -Default '')
        if ([string]::IsNullOrWhiteSpace($deviceId)) { continue }

        try {
            $counter = $physical | Get-StorageReliabilityCounter -ErrorAction Stop
            $reliabilityByDeviceId[$deviceId] = $counter
        } catch {
            Write-Log "WARN: Storage reliability counters unavailable for PhysicalDisk DeviceId=${deviceId}: $($_.Exception.Message)"
        }
    }

    $smartPredictMap = Get-SmartFailurePredictionMap
    $smartctlReports = @(Get-SmartctlReports)
    $reportRows = New-Object System.Collections.Generic.List[object]

    foreach ($row in @($Rows)) {
        $physicalDeviceId = [string](Get-ObjectPropertyValue -InputObject $row -Name 'PhysicalDeviceId' -Default '')
        $counter = $null
        if (-not [string]::IsNullOrWhiteSpace($physicalDeviceId) -and $reliabilityByDeviceId.ContainsKey($physicalDeviceId)) {
            $counter = $reliabilityByDeviceId[$physicalDeviceId]
        }

        $wear = Get-ObjectPropertyValue -InputObject $counter -Name 'Wear' -Default $null
        $estimatedHealth = 'Not reported'
        if ($null -ne $wear -and -not [string]::IsNullOrWhiteSpace([string]$wear)) {
            try {
                $wearPercent = [double]$wear
                if ($wearPercent -gt 0 -and $wearPercent -le 100) {
                    $estimatedHealth = ('{0:N0}% remaining ({1:N0}% wear)' -f ([Math]::Max(0, 100 - $wearPercent)), $wearPercent)
                } elseif ($wearPercent -eq 0) {
                    $estimatedHealth = 'Not reported'
                } else {
                    $estimatedHealth = "Wear reported: $wear"
                }
            } catch {
                $estimatedHealth = "Wear reported: $wear"
            }
        }

        $prediction = Find-SmartFailurePrediction -Map $smartPredictMap -PnpDeviceId ([string](Get-ObjectPropertyValue -InputObject $row -Name 'PNPDeviceID' -Default ''))
        $predictiveStatus = 'Not reported'
        if ($prediction) {
            $predictiveStatus = if ($prediction.PredictFailure) { 'Predicted failure' } else { 'No predicted failure' }
            if (-not [string]::IsNullOrWhiteSpace([string]$prediction.Reason)) {
                $predictiveStatus = "$predictiveStatus (reason $($prediction.Reason))"
            }
        }

        $smartctlReport = Find-SmartctlReportForRow -Reports $smartctlReports -Row $row
        $smartctlValues = Get-SmartctlHealthValues -SmartctlReport $smartctlReport
        $notes = New-Object System.Collections.Generic.List[string]
        $bridgeWarning = [string](Get-ObjectPropertyValue -InputObject $row -Name 'BridgeWarning' -Default '')
        if (-not [string]::IsNullOrWhiteSpace($bridgeWarning)) { $notes.Add($bridgeWarning) }
        if ($smartctlValues) {
            $sourceText = [string](Get-ObjectPropertyValue -InputObject $smartctlValues -Name 'Source' -Default '')
            if (-not [string]::IsNullOrWhiteSpace($sourceText)) { $notes.Add($sourceText) }
        } elseif ($smartctlReports.Count -eq 0) {
            $notes.Add('Install smartmontools/smartctl for NVMe host reads/writes and vendor SMART detail.')
        } else {
            $notes.Add('No matching smartctl device found.')
        }

        $reportRows.Add([pscustomobject]@{
            DiskNumber = Get-ObjectPropertyValue -InputObject $row -Name 'Number' -Default ''
            Model = if (-not [string]::IsNullOrWhiteSpace([string](Get-ObjectPropertyValue -InputObject $row -Name 'ReportedModel' -Default ''))) { Get-ObjectPropertyValue -InputObject $row -Name 'ReportedModel' -Default '' } else { Get-ObjectPropertyValue -InputObject $row -Name 'FriendlyName' -Default '' }
            SerialNumber = Get-ObjectPropertyValue -InputObject $row -Name 'SerialNumber' -Default ''
            Size = Get-ObjectPropertyValue -InputObject $row -Name 'Size' -Default ''
            BusType = Get-ObjectPropertyValue -InputObject $row -Name 'BusType' -Default ''
            MediaType = Get-CertificateMediaText -MediaType ([string](Get-ObjectPropertyValue -InputObject $row -Name 'MediaType' -Default ''))
            Volumes = Get-ObjectPropertyValue -InputObject $row -Name 'Volumes' -Default ''
            DiskHealthStatus = Format-NullableValue -Value (Get-ObjectPropertyValue -InputObject $row -Name 'DiskHealthStatus' -Default $null)
            PhysicalHealthStatus = Format-NullableValue -Value (Get-ObjectPropertyValue -InputObject $row -Name 'PhysicalHealthStatus' -Default $null)
            OperationalStatus = Format-NullableValue -Value (Get-ObjectPropertyValue -InputObject $row -Name 'PhysicalOperationalStatus' -Default (Get-ObjectPropertyValue -InputObject $row -Name 'DiskOperationalStatus' -Default $null))
            EstimatedHealth = Select-HealthReportValue -Preferred (Get-ObjectPropertyValue -InputObject $smartctlValues -Name 'EstimatedHealth' -Default $null) -Fallback $estimatedHealth
            SmartPrediction = Select-HealthReportValue -Preferred (Get-ObjectPropertyValue -InputObject $smartctlValues -Name 'SmartPrediction' -Default $null) -Fallback $predictiveStatus
            Temperature = Select-HealthReportValue -Preferred (Get-ObjectPropertyValue -InputObject $smartctlValues -Name 'Temperature' -Default $null) -Fallback (Format-NullableValue -Value (Get-ObjectPropertyValue -InputObject $counter -Name 'Temperature' -Default $null) -Suffix ' C')
            TemperatureMax = Format-NullableValue -Value (Get-ObjectPropertyValue -InputObject $counter -Name 'TemperatureMax' -Default $null) -Suffix ' C'
            PowerOnHours = Select-HealthReportValue -Preferred (Get-ObjectPropertyValue -InputObject $smartctlValues -Name 'PowerOnHours' -Default $null) -Fallback (Format-HealthHours -Hours (Get-ObjectPropertyValue -InputObject $counter -Name 'PowerOnHours' -Default $null))
            PowerCycleCount = Select-HealthReportValue -Preferred (Get-ObjectPropertyValue -InputObject $smartctlValues -Name 'PowerCycleCount' -Default $null) -Fallback (Format-NullableValue -Value (Get-ObjectPropertyValue -InputObject $counter -Name 'PowerCycleCount' -Default $null))
            TotalBytesRead = Select-HealthReportValue -Preferred (Get-ObjectPropertyValue -InputObject $smartctlValues -Name 'TotalBytesRead' -Default $null) -Fallback 'Not reported'
            TotalBytesWritten = Select-HealthReportValue -Preferred (Get-ObjectPropertyValue -InputObject $smartctlValues -Name 'TotalBytesWritten' -Default $null) -Fallback 'Not reported'
            ReadErrorsTotal = Select-HealthReportValue -Preferred (Get-ObjectPropertyValue -InputObject $smartctlValues -Name 'ReadErrorsTotal' -Default $null) -Fallback (Format-NullableValue -Value (Get-ObjectPropertyValue -InputObject $counter -Name 'ReadErrorsTotal' -Default $null))
            WriteErrorsTotal = Select-HealthReportValue -Preferred (Get-ObjectPropertyValue -InputObject $smartctlValues -Name 'WriteErrorsTotal' -Default $null) -Fallback (Format-NullableValue -Value (Get-ObjectPropertyValue -InputObject $counter -Name 'WriteErrorsTotal' -Default $null))
            ReadErrorsUncorrected = Select-HealthReportValue -Preferred (Get-ObjectPropertyValue -InputObject $smartctlValues -Name 'ReadErrorsUncorrected' -Default $null) -Fallback (Format-NullableValue -Value (Get-ObjectPropertyValue -InputObject $counter -Name 'ReadErrorsUncorrected' -Default $null))
            WriteErrorsUncorrected = Select-HealthReportValue -Preferred (Get-ObjectPropertyValue -InputObject $smartctlValues -Name 'WriteErrorsUncorrected' -Default $null) -Fallback (Format-NullableValue -Value (Get-ObjectPropertyValue -InputObject $counter -Name 'WriteErrorsUncorrected' -Default $null))
            StartStopCycleCount = Select-HealthReportValue -Preferred (Get-ObjectPropertyValue -InputObject $smartctlValues -Name 'StartStopCycleCount' -Default $null) -Fallback (Format-NullableValue -Value (Get-ObjectPropertyValue -InputObject $counter -Name 'StartStopCycleCount' -Default $null))
            LoadUnloadCycleCount = Select-HealthReportValue -Preferred (Get-ObjectPropertyValue -InputObject $smartctlValues -Name 'LoadUnloadCycleCount' -Default $null) -Fallback (Format-NullableValue -Value (Get-ObjectPropertyValue -InputObject $counter -Name 'LoadUnloadCycleCount' -Default $null))
            ReliabilityAvailable = [bool]($null -ne $counter -or $null -ne $smartctlValues)
            BridgeWarning = ($notes -join ' ')
        })
    }

    return $reportRows
}

function Export-DiskHealthReport {
    param(
        [object[]]$Rows,
        [object]$Settings
    )

    Ensure-AppFolders
    $reportRows = @(Get-DiskHealthReportRows -Rows $Rows)
    $logoUri = Get-LogoDataUri -LogoPath ([string](Get-ObjectPropertyValue -InputObject $Settings -Name 'LogoPath' -Default ''))
    $logoHtml = ''
    if (-not [string]::IsNullOrWhiteSpace($logoUri)) {
        $logoHtml = "<img class='logo' src='$logoUri' alt='Company logo'>"
    }
    $rowsHtml = New-Object System.Text.StringBuilder
    $printSummaryRowsHtml = New-Object System.Text.StringBuilder
    $printCardsHtml = New-Object System.Text.StringBuilder
    $counter = 0
    foreach ($drive in $reportRows) {
        $counter++
        $reliabilityClass = if ($drive.ReliabilityAvailable) { '' } else { ' class="muted-row"' }
        [void]$rowsHtml.AppendLine("<tr$reliabilityClass>")
        [void]$rowsHtml.AppendLine("<td>$counter</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.DiskNumber)</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.Model)</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.SerialNumber)</td>")
        [void]$rowsHtml.AppendLine("<td class='nowrap'>$(ConvertTo-HtmlText $drive.Size)</td>")
        [void]$rowsHtml.AppendLine("<td class='nowrap'>$(ConvertTo-HtmlText $drive.BusType)</td>")
        [void]$rowsHtml.AppendLine("<td class='nowrap'>$(ConvertTo-HtmlText $drive.MediaType)</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.DiskHealthStatus)</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.PhysicalHealthStatus)</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.OperationalStatus)</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.EstimatedHealth)</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.SmartPrediction)</td>")
        [void]$rowsHtml.AppendLine("<td class='nowrap'>$(ConvertTo-HtmlText $drive.Temperature)</td>")
        [void]$rowsHtml.AppendLine("<td class='nowrap'>$(ConvertTo-HtmlText $drive.PowerOnHours)</td>")
        [void]$rowsHtml.AppendLine("<td class='nowrap'>$(ConvertTo-HtmlText $drive.TotalBytesWritten)</td>")
        [void]$rowsHtml.AppendLine("<td class='nowrap'>$(ConvertTo-HtmlText $drive.TotalBytesRead)</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.ReadErrorsTotal)</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.WriteErrorsTotal)</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.ReadErrorsUncorrected)</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.WriteErrorsUncorrected)</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.PowerCycleCount)</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.StartStopCycleCount)</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.LoadUnloadCycleCount)</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.BridgeWarning)</td>")
        [void]$rowsHtml.AppendLine('</tr>')

        [void]$printSummaryRowsHtml.AppendLine('<tr>')
        [void]$printSummaryRowsHtml.AppendLine("<td>$counter</td>")
        [void]$printSummaryRowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.DiskNumber)</td>")
        [void]$printSummaryRowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.Model)</td>")
        [void]$printSummaryRowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.SerialNumber)</td>")
        [void]$printSummaryRowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.Size)</td>")
        [void]$printSummaryRowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.EstimatedHealth)</td>")
        [void]$printSummaryRowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.TotalBytesWritten)</td>")
        [void]$printSummaryRowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.TotalBytesRead)</td>")
        [void]$printSummaryRowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.PowerOnHours)</td>")
        [void]$printSummaryRowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.Temperature)</td>")
        [void]$printSummaryRowsHtml.AppendLine('</tr>')

        [void]$printCardsHtml.AppendLine('<section class="drive-card">')
        [void]$printCardsHtml.AppendLine("<h2>Disk $(ConvertTo-HtmlText $drive.DiskNumber): $(ConvertTo-HtmlText $drive.Model)</h2>")
        [void]$printCardsHtml.AppendLine('<table class="drive-details"><tbody>')
        [void]$printCardsHtml.AppendLine('<tr>')
        [void]$printCardsHtml.AppendLine("<th>Serial</th><td>$(ConvertTo-HtmlText $drive.SerialNumber)</td>")
        [void]$printCardsHtml.AppendLine("<th>Size</th><td>$(ConvertTo-HtmlText $drive.Size)</td>")
        [void]$printCardsHtml.AppendLine("<th>Bus / media</th><td>$(ConvertTo-HtmlText "$($drive.BusType) / $($drive.MediaType)")</td>")
        [void]$printCardsHtml.AppendLine('</tr>')
        [void]$printCardsHtml.AppendLine('<tr>')
        [void]$printCardsHtml.AppendLine("<th>Health</th><td>$(ConvertTo-HtmlText $drive.EstimatedHealth)</td>")
        [void]$printCardsHtml.AppendLine("<th>SMART</th><td>$(ConvertTo-HtmlText $drive.SmartPrediction)</td>")
        [void]$printCardsHtml.AppendLine("<th>Operational</th><td>$(ConvertTo-HtmlText $drive.OperationalStatus)</td>")
        [void]$printCardsHtml.AppendLine('</tr>')
        [void]$printCardsHtml.AppendLine('<tr>')
        [void]$printCardsHtml.AppendLine("<th>Writes</th><td>$(ConvertTo-HtmlText $drive.TotalBytesWritten)</td>")
        [void]$printCardsHtml.AppendLine("<th>Reads</th><td>$(ConvertTo-HtmlText $drive.TotalBytesRead)</td>")
        [void]$printCardsHtml.AppendLine("<th>Power-on</th><td>$(ConvertTo-HtmlText $drive.PowerOnHours)</td>")
        [void]$printCardsHtml.AppendLine('</tr>')
        [void]$printCardsHtml.AppendLine('<tr>')
        [void]$printCardsHtml.AppendLine("<th>Temperature</th><td>$(ConvertTo-HtmlText $drive.Temperature)</td>")
        [void]$printCardsHtml.AppendLine("<th>Power cycles</th><td>$(ConvertTo-HtmlText $drive.PowerCycleCount)</td>")
        [void]$printCardsHtml.AppendLine("<th>Volumes</th><td>$(ConvertTo-HtmlText $drive.Volumes)</td>")
        [void]$printCardsHtml.AppendLine('</tr>')
        [void]$printCardsHtml.AppendLine('<tr>')
        [void]$printCardsHtml.AppendLine("<th>Errors</th><td colspan='5'>Read: $(ConvertTo-HtmlText $drive.ReadErrorsTotal) | Write: $(ConvertTo-HtmlText $drive.WriteErrorsTotal) | Uncorrected read: $(ConvertTo-HtmlText $drive.ReadErrorsUncorrected) | Uncorrected write: $(ConvertTo-HtmlText $drive.WriteErrorsUncorrected)</td>")
        [void]$printCardsHtml.AppendLine('</tr>')
        [void]$printCardsHtml.AppendLine("<tr><th>Notes</th><td colspan='5'>$(ConvertTo-HtmlText $drive.BridgeWarning)</td></tr>")
        [void]$printCardsHtml.AppendLine('</tbody></table>')
        [void]$printCardsHtml.AppendLine('</section>')
    }

    $reportName = ConvertTo-SafeFileName -Text ("MassWipe-Disk-Health-Report-$(Get-Date -Format 'yyyyMMdd-HHmmss')")
    $reportPath = Join-Path $Script:DiagnosticsPath "$reportName.html"
    $html = @"
<!doctype html>
<html>
<head>
<meta charset="utf-8">
<title>MassWipe Disk Health Diagnostic Report</title>
<style>
body { font-family: Segoe UI, Arial, sans-serif; color: #1f2933; margin: 24px; font-size: 12px; }
.header { display: flex; justify-content: space-between; align-items: flex-start; gap: 20px; border-bottom: 2px solid #cbd2d9; padding-bottom: 10px; }
.logo { max-height: 72px; max-width: 220px; object-fit: contain; }
h1 { margin: 0 0 6px 0; font-size: 24px; letter-spacing: 0; }
.muted { color: #52606d; }
.summary { display: grid; grid-template-columns: 150px 1fr 150px 1fr; gap: 6px 16px; margin: 16px 0; }
.label { font-weight: 700; }
.table-wrap { overflow-x: auto; border: 1px solid #cbd2d9; }
table { border-collapse: collapse; width: 100%; min-width: 2300px; table-layout: auto; font-size: 10px; }
th, td { border: 1px solid #cbd2d9; padding: 4px; vertical-align: top; overflow-wrap: anywhere; }
th { background: #f1f5f8; text-align: left; }
.nowrap { white-space: nowrap; overflow-wrap: normal; }
.muted-row { color: #64748b; background: #f8fafc; }
.note { margin-top: 14px; line-height: 1.45; color: #3e4c59; }
.print-layout { display: none; }
.print-summary { margin-top: 12px; }
.print-summary table { min-width: 0; table-layout: fixed; font-size: 8.5px; }
.drive-card { border: 1px solid #cbd2d9; margin-top: 10px; padding: 8px; page-break-inside: avoid; break-inside: avoid; }
.drive-card h2 { margin: 0 0 6px 0; font-size: 13px; }
.drive-details { min-width: 0; table-layout: fixed; width: 100%; font-size: 9px; }
.drive-details th { width: 11%; background: #f8fafc; font-weight: 700; }
.drive-details td { width: 22%; }
.metric-label { font-weight: 700; color: #323f4b; }
@media print {
  @page { size: letter landscape; margin: 0.35in; }
  body { margin: 0; font-size: 9px; color: #111827; }
  .header { padding-bottom: 6px; gap: 12px; }
  .logo { max-height: 46px; max-width: 150px; }
  h1 { font-size: 18px; margin-bottom: 3px; }
  .summary { grid-template-columns: 85px 1fr 85px 1fr; gap: 3px 10px; margin: 8px 0; }
  .table-wrap { display: none; }
  .print-layout { display: block; }
  .print-summary table { width: 100%; }
  .print-summary th, .print-summary td { padding: 3px; }
  .drive-card { padding: 5px; margin-top: 7px; }
  .drive-card h2 { font-size: 11px; margin-bottom: 4px; }
  .drive-details { table-layout: fixed; width: 100%; font-size: 8px; }
  .drive-details th, .drive-details td { padding: 2px 3px; overflow-wrap: break-word; }
  .drive-details th { width: 10%; }
  .drive-details td { width: 23%; }
  .note { font-size: 8px; margin-top: 8px; }
}
</style>
</head>
<body>
<div class="header">
<div>
<h1>MassWipe Disk Health Diagnostic Report</h1>
<div class="muted">Generated $(ConvertTo-HtmlText (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))</div>
</div>
$logoHtml
</div>
<div class="summary">
  <div class="label">Computer</div><div>$(ConvertTo-HtmlText $env:COMPUTERNAME)</div>
  <div class="label">Technician</div><div>$(ConvertTo-HtmlText $Settings.TechnicianName)</div>
  <div class="label">Company</div><div>$(ConvertTo-HtmlText $Settings.CompanyName)</div>
  <div class="label">Drives scanned</div><div>$($reportRows.Count)</div>
</div>
<div class="table-wrap">
<table>
<thead>
<tr>
<th>#</th><th>Disk</th><th>Model</th><th>Serial</th><th>Size</th><th>Bus</th><th>Media</th><th>Disk health</th><th>Physical health</th><th>Operational</th><th>SSD/NVMe estimated health</th><th>SMART prediction</th><th>Temp</th><th>Power-on</th><th>Total host writes</th><th>Total host reads</th><th>Read errors</th><th>Write errors</th><th>Uncorrected read</th><th>Uncorrected write</th><th>Power cycles</th><th>Start/stop</th><th>Load/unload</th><th>Notes</th>
</tr>
</thead>
<tbody>
$($rowsHtml.ToString())
</tbody>
</table>
</div>
<div class="print-layout">
<div class="print-summary">
<table>
<thead>
<tr><th>#</th><th>Disk</th><th>Model</th><th>Serial</th><th>Size</th><th>Health</th><th>Writes</th><th>Reads</th><th>Power-on</th><th>Temp</th></tr>
</thead>
<tbody>
$($printSummaryRowsHtml.ToString())
</tbody>
</table>
</div>
$($printCardsHtml.ToString())
</div>
<div class="note">
MassWipe uses smartctl when available for NVMe/SATA SMART details such as percentage used, data units read/written, and vendor SMART attributes. Windows storage counters are used as a fallback. HDDs commonly expose health status, SMART failure prediction, power-on hours, temperature, and error counters rather than a standardized health percentage. USB bridges and docks may hide some SMART or NVMe counters.
</div>
</body>
</html>
"@

    $html | Set-Content -Path $reportPath -Encoding UTF8
    Write-Log "Disk health diagnostic report exported to $reportPath"
    return $reportPath
}

function Export-WipeCertificate {
    param(
        [object]$Project,
        [object]$Settings
    )

    if (-not $Project) {
        throw 'No active project is open.'
    }

    Ensure-AppFolders
    $outputFolder = [string]$Settings.CertificateOutputFolder
    if ([string]::IsNullOrWhiteSpace($outputFolder)) {
        $outputFolder = $Script:CertificatesPath
    }
    if (-not (Test-Path -LiteralPath $outputFolder)) {
        New-Item -Path $outputFolder -ItemType Directory -Force | Out-Null
    }

    if ([string]::IsNullOrWhiteSpace($Project.ClosedAt)) {
        $Project.ClosedAt = (Get-Date).ToString('o')
    }
    $Project.Status = 'Closed'
    Save-WipeProject -Project $Project

    $logoUri = Get-LogoDataUri -LogoPath ([string]$Settings.LogoPath)
    $logoHtml = ''
    if (-not [string]::IsNullOrWhiteSpace($logoUri)) {
        $logoHtml = "<img class='logo' src='$logoUri' alt='Company logo'>"
    }

    $rowsHtml = New-Object System.Text.StringBuilder
    $counter = 0
    $legendCodes = New-Object System.Collections.Generic.HashSet[string]
    foreach ($drive in @($Project.Drives)) {
        $counter++
        $model = if (-not [string]::IsNullOrWhiteSpace($drive.ReportedModel)) { $drive.ReportedModel } else { $drive.DisplayName }
        $completedText = ''
        if (-not [string]::IsNullOrWhiteSpace($drive.CompletedAt)) {
            try { $completedText = ([datetime]$drive.CompletedAt).ToString('yyyy-MM-dd HH:mm') } catch { $completedText = [string]$drive.CompletedAt }
        }
        $idCode = [string]$drive.IdentitySource
        if ([string]::IsNullOrWhiteSpace($idCode)) { $idCode = 'GD' }
        switch -Regex ($idCode) {
            'Get-PhysicalDisk' { $idCode = 'PD'; break }
            'Win32_DiskDrive' { $idCode = 'WMI'; break }
            default { $idCode = 'GD'; break }
        }
        if (-not [string]::IsNullOrWhiteSpace($drive.BridgeWarning)) {
            $idCode = "$idCode+USB"
        }
        [void]$legendCodes.Add($idCode)

        [void]$rowsHtml.AppendLine('<tr>')
        [void]$rowsHtml.AppendLine("<td>$counter</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $model)</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.SerialNumber)</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $drive.Size)</td>")
        [void]$rowsHtml.AppendLine("<td class='nowrap'>$(ConvertTo-HtmlText $drive.BusType)</td>")
        [void]$rowsHtml.AppendLine("<td class='nowrap'>$(ConvertTo-HtmlText (Get-CertificateMediaText -MediaType ([string]$drive.MediaType)))</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText (Get-CertificateMethodText -Method ([string]$drive.Method)))</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $completedText)</td>")
        [void]$rowsHtml.AppendLine("<td>$(ConvertTo-HtmlText $idCode)</td>")
        [void]$rowsHtml.AppendLine('</tr>')
    }

    $legendHtml = New-Object System.Text.StringBuilder
    [void]$legendHtml.AppendLine('<div class="legend"><strong>Identity legend:</strong> GD = Windows Get-Disk; PD = Windows PhysicalDisk; WMI = Win32_DiskDrive; +USB = USB bridge/dock may be reporting enclosure identity instead of bare-drive model.</div>')

    $projectName = ConvertTo-SafeFileName -Text ("$($Project.ProjectId)-$($Project.ClientName)-Certificate")
    $certPath = Join-Path $outputFolder "$projectName.html"
    $html = @"
<!doctype html>
<html>
<head>
<meta charset="utf-8">
<title>Certificate of Data Destruction</title>
<style>
body { font-family: Segoe UI, Arial, sans-serif; color: #1f2933; margin: 30px; font-size: 13px; }
.header { display: flex; justify-content: space-between; align-items: flex-start; border-bottom: 3px solid #1f2933; padding-bottom: 18px; }
.logo { max-height: 82px; max-width: 240px; object-fit: contain; }
h1 { margin: 0; font-size: 28px; letter-spacing: 0; }
h2 { margin-top: 22px; font-size: 17px; border-bottom: 1px solid #ccd3da; padding-bottom: 5px; }
.muted { color: #52606d; }
.grid { display: grid; grid-template-columns: 130px 1fr 130px 1fr; gap: 6px 16px; margin-top: 18px; }
.label { font-weight: 700; color: #323f4b; }
table { border-collapse: collapse; width: 100%; margin-top: 10px; font-size: 10.2px; table-layout: fixed; }
th, td { border: 1px solid #cbd2d9; padding: 5px; vertical-align: top; overflow-wrap: anywhere; }
th { background: #f1f5f8; text-align: left; }
.nowrap { white-space: nowrap; overflow-wrap: normal; }
.statement { line-height: 1.45; }
.legend { margin-top: 8px; font-size: 11px; color: #3e4c59; }
.signature { display: grid; grid-template-columns: 1fr 1fr; gap: 48px; margin-top: 56px; }
.sigline { border-top: 1px solid #1f2933; padding-top: 8px; }
@media print { body { margin: 22mm; } button { display: none; } }
</style>
</head>
<body>
<div class="header">
  <div>
    <h1>Certificate of Data Destruction</h1>
    <div class="muted">Certificate generated $(ConvertTo-HtmlText (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))</div>
  </div>
  <div>$logoHtml</div>
</div>

<div class="grid">
  <div class="label">Company</div><div>$(ConvertTo-HtmlText $Settings.CompanyName)</div>
  <div class="label">Technician</div><div>$(ConvertTo-HtmlText $Settings.TechnicianName)</div>
  <div class="label">Client</div><div>$(ConvertTo-HtmlText $Project.ClientName)</div>
  <div class="label">Job reference</div><div>$(ConvertTo-HtmlText $Project.JobReference)</div>
  <div class="label">Started</div><div>$(ConvertTo-HtmlText ([datetime]$Project.StartedAt).ToString('yyyy-MM-dd HH:mm'))</div>
  <div class="label">Closed</div><div>$(ConvertTo-HtmlText ([datetime]$Project.ClosedAt).ToString('yyyy-MM-dd HH:mm'))</div>
</div>

<h2>Certification Statement</h2>
<p class="statement">$(ConvertTo-HtmlText $Settings.CertificateStatement)</p>
<p class="statement">Total drives recorded: <strong>$(@($Project.Drives).Count)</strong></p>

<h2>Sanitized Drive Inventory</h2>
<table>
<thead>
<tr><th style="width:4%">#</th><th style="width:14%">Model</th><th style="width:18%">Serial</th><th style="width:9%">Size</th><th style="width:7%">Bus</th><th class="nowrap" style="width:10%">Media</th><th style="width:15%">Method</th><th style="width:15%">Completed</th><th style="width:8%">ID</th></tr>
</thead>
<tbody>
$($rowsHtml.ToString())
</tbody>
</table>
$($legendHtml.ToString())

<h2>Project Notes</h2>
<p class="statement">$(ConvertTo-HtmlText $Project.Notes)</p>

<div class="signature">
  <div class="sigline">Technician signature</div>
  <div class="sigline">Client/recipient signature</div>
</div>
</body>
</html>
"@

    $html | Set-Content -Path $certPath -Encoding UTF8
    return $certPath
}

function Show-SettingsDialog {
    param([object]$Settings)

    $dialog = New-Object Windows.Forms.Form
    $dialog.Text = 'MassWipe Settings'
    $dialog.StartPosition = 'CenterParent'
    $dialog.Size = New-Object Drawing.Size(660, 430)
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.MaximizeBox = $false
    $dialog.MinimizeBox = $false

    $fields = @(
        @{ Label = 'Company name'; Name = 'CompanyName'; Y = 20 }
        @{ Label = 'Technician'; Name = 'TechnicianName'; Y = 58 }
        @{ Label = 'Address'; Name = 'CompanyAddress'; Y = 96 }
        @{ Label = 'Phone'; Name = 'CompanyPhone'; Y = 134 }
        @{ Label = 'Email'; Name = 'CompanyEmail'; Y = 172 }
        @{ Label = 'Logo path'; Name = 'LogoPath'; Y = 210 }
        @{ Label = 'Certificate folder'; Name = 'CertificateOutputFolder'; Y = 248 }
    )

    $textBoxes = @{}
    foreach ($field in $fields) {
        $label = New-Object Windows.Forms.Label
        $label.Text = [string]$field['Label']
        $label.Location = New-Object Drawing.Point(16, [int]$field['Y'])
        $label.Size = New-Object Drawing.Size(130, 24)
        $dialog.Controls.Add($label)

        $box = New-Object Windows.Forms.TextBox
        $box.Location = New-Object Drawing.Point(155, [int]$field['Y'])
        $box.Size = New-Object Drawing.Size(430, 24)
        $fieldName = [string]$field['Name']
        $box.Text = [string]$Settings.$fieldName
        $dialog.Controls.Add($box)
        $textBoxes[$fieldName] = $box
    }

    $browseLogo = New-Object Windows.Forms.Button
    $browseLogo.Text = '...'
    $browseLogo.Location = New-Object Drawing.Point(592, 208)
    $browseLogo.Size = New-Object Drawing.Size(35, 27)
    $dialog.Controls.Add($browseLogo)
    $browseLogo.Add_Click({
        $picker = New-Object Windows.Forms.OpenFileDialog
        $picker.Filter = 'Image files (*.png;*.jpg;*.jpeg;*.gif)|*.png;*.jpg;*.jpeg;*.gif|All files (*.*)|*.*'
        if ($picker.ShowDialog() -eq [Windows.Forms.DialogResult]::OK) {
            $textBoxes['LogoPath'].Text = $picker.FileName
        }
    })

    $browseFolder = New-Object Windows.Forms.Button
    $browseFolder.Text = '...'
    $browseFolder.Location = New-Object Drawing.Point(592, 246)
    $browseFolder.Size = New-Object Drawing.Size(35, 27)
    $dialog.Controls.Add($browseFolder)
    $browseFolder.Add_Click({
        $picker = New-Object Windows.Forms.FolderBrowserDialog
        if ($picker.ShowDialog() -eq [Windows.Forms.DialogResult]::OK) {
            $textBoxes['CertificateOutputFolder'].Text = $picker.SelectedPath
        }
    })

    $statementLabel = New-Object Windows.Forms.Label
    $statementLabel.Text = 'Certificate statement'
    $statementLabel.Location = New-Object Drawing.Point(16, 286)
    $statementLabel.Size = New-Object Drawing.Size(130, 24)
    $dialog.Controls.Add($statementLabel)

    $statementBox = New-Object Windows.Forms.TextBox
    $statementBox.Location = New-Object Drawing.Point(155, 286)
    $statementBox.Size = New-Object Drawing.Size(430, 55)
    $statementBox.Multiline = $true
    $statementBox.ScrollBars = 'Vertical'
    $statementBox.Text = [string]$Settings.CertificateStatement
    $dialog.Controls.Add($statementBox)

    $ok = New-Object Windows.Forms.Button
    $ok.Text = 'Save'
    $ok.Location = New-Object Drawing.Point(450, 355)
    $ok.Size = New-Object Drawing.Size(85, 30)
    $ok.DialogResult = [Windows.Forms.DialogResult]::OK
    $dialog.Controls.Add($ok)
    $dialog.AcceptButton = $ok

    $cancel = New-Object Windows.Forms.Button
    $cancel.Text = 'Cancel'
    $cancel.Location = New-Object Drawing.Point(542, 355)
    $cancel.Size = New-Object Drawing.Size(85, 30)
    $cancel.DialogResult = [Windows.Forms.DialogResult]::Cancel
    $dialog.Controls.Add($cancel)
    $dialog.CancelButton = $cancel

    $result = $dialog.ShowDialog()
    if ($result -eq [Windows.Forms.DialogResult]::OK) {
        foreach ($name in $textBoxes.Keys) {
            $Settings.$name = $textBoxes[$name].Text
        }
        $Settings.CertificateStatement = $statementBox.Text
        Save-AppSettings -Settings $Settings
    }
    $dialog.Dispose()
    return $Settings
}

function Show-NewProjectDialog {
    $dialog = New-Object Windows.Forms.Form
    $dialog.Text = 'New Sanitization Project'
    $dialog.StartPosition = 'CenterParent'
    $dialog.Size = New-Object Drawing.Size(560, 320)
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.MaximizeBox = $false
    $dialog.MinimizeBox = $false

    $clientLabel = New-Object Windows.Forms.Label
    $clientLabel.Text = 'Client name'
    $clientLabel.Location = New-Object Drawing.Point(16, 20)
    $clientLabel.Size = New-Object Drawing.Size(110, 24)
    $dialog.Controls.Add($clientLabel)

    $clientBox = New-Object Windows.Forms.TextBox
    $clientBox.Location = New-Object Drawing.Point(135, 18)
    $clientBox.Size = New-Object Drawing.Size(380, 24)
    $dialog.Controls.Add($clientBox)

    $jobLabel = New-Object Windows.Forms.Label
    $jobLabel.Text = 'Job reference'
    $jobLabel.Location = New-Object Drawing.Point(16, 58)
    $jobLabel.Size = New-Object Drawing.Size(110, 24)
    $dialog.Controls.Add($jobLabel)

    $jobBox = New-Object Windows.Forms.TextBox
    $jobBox.Location = New-Object Drawing.Point(135, 56)
    $jobBox.Size = New-Object Drawing.Size(380, 24)
    $dialog.Controls.Add($jobBox)

    $notesLabel = New-Object Windows.Forms.Label
    $notesLabel.Text = 'Notes'
    $notesLabel.Location = New-Object Drawing.Point(16, 96)
    $notesLabel.Size = New-Object Drawing.Size(110, 24)
    $dialog.Controls.Add($notesLabel)

    $notesBox = New-Object Windows.Forms.TextBox
    $notesBox.Location = New-Object Drawing.Point(135, 94)
    $notesBox.Size = New-Object Drawing.Size(380, 100)
    $notesBox.Multiline = $true
    $notesBox.ScrollBars = 'Vertical'
    $dialog.Controls.Add($notesBox)

    $ok = New-Object Windows.Forms.Button
    $ok.Text = 'Create'
    $ok.Location = New-Object Drawing.Point(340, 220)
    $ok.Size = New-Object Drawing.Size(85, 30)
    $ok.DialogResult = [Windows.Forms.DialogResult]::OK
    $dialog.Controls.Add($ok)
    $dialog.AcceptButton = $ok

    $cancel = New-Object Windows.Forms.Button
    $cancel.Text = 'Cancel'
    $cancel.Location = New-Object Drawing.Point(430, 220)
    $cancel.Size = New-Object Drawing.Size(85, 30)
    $cancel.DialogResult = [Windows.Forms.DialogResult]::Cancel
    $dialog.Controls.Add($cancel)
    $dialog.CancelButton = $cancel

    $result = $dialog.ShowDialog()
    $project = $null
    if ($result -eq [Windows.Forms.DialogResult]::OK) {
        if ([string]::IsNullOrWhiteSpace($clientBox.Text)) {
            [Windows.Forms.MessageBox]::Show('Client name is required.', $Script:AppName, 'OK', 'Warning') | Out-Null
        } else {
            $project = New-WipeProject -ClientName $clientBox.Text -JobReference $jobBox.Text -Notes $notesBox.Text
        }
    }
    $dialog.Dispose()
    return $project
}

function Show-ProjectManagementDialog {
    param(
        [object]$CurrentProject,
        [object]$Settings
    )

    $dialog = New-Object Windows.Forms.Form
    $dialog.Text = 'MassWipe Project Management'
    $dialog.StartPosition = 'CenterParent'
    $dialog.Size = New-Object Drawing.Size(980, 560)
    $dialog.MinimumSize = New-Object Drawing.Size(900, 500)

    $grid = New-Object Windows.Forms.DataGridView
    $grid.Location = New-Object Drawing.Point(14, 14)
    $grid.Size = New-Object Drawing.Size(680, 450)
    $grid.Anchor = 'Top,Left,Bottom,Right'
    $grid.AllowUserToAddRows = $false
    $grid.AllowUserToDeleteRows = $false
    $grid.ReadOnly = $true
    $grid.MultiSelect = $false
    $grid.SelectionMode = 'FullRowSelect'
    $grid.RowHeadersVisible = $false
    $grid.AutoGenerateColumns = $false
    $grid.AutoSizeColumnsMode = 'Fill'
    $dialog.Controls.Add($grid)

    $projectColumns = @(
        @{ Name = 'ClientName'; Header = 'Client'; Width = 150 }
        @{ Name = 'JobReference'; Header = 'Job'; Width = 110 }
        @{ Name = 'Status'; Header = 'Status'; Width = 70 }
        @{ Name = 'Drives'; Header = 'Drives'; Width = 55 }
        @{ Name = 'StartedDisplay'; Header = 'Started'; Width = 115 }
        @{ Name = 'ClosedDisplay'; Header = 'Closed'; Width = 115 }
        @{ Name = 'ProjectPath'; Header = 'Saved file'; Width = 250 }
    )
    foreach ($col in $projectColumns) {
        $column = New-Object Windows.Forms.DataGridViewTextBoxColumn
        $column.DataPropertyName = [string]$col['Name']
        $column.Name = [string]$col['Name']
        $column.HeaderText = [string]$col['Header']
        $column.FillWeight = [float]$col['Width']
        $grid.Columns.Add($column) | Out-Null
    }

    $details = New-Object Windows.Forms.TextBox
    $details.Location = New-Object Drawing.Point(710, 14)
    $details.Size = New-Object Drawing.Size(240, 162)
    $details.Anchor = 'Top,Right'
    $details.Multiline = $true
    $details.ReadOnly = $true
    $details.ScrollBars = 'Vertical'
    $dialog.Controls.Add($details)

    $newButton = New-Object Windows.Forms.Button
    $newButton.Text = 'New project'
    $newButton.Location = New-Object Drawing.Point(710, 195)
    $newButton.Size = New-Object Drawing.Size(115, 32)
    $newButton.Anchor = 'Top,Right'
    $dialog.Controls.Add($newButton)

    $selectButton = New-Object Windows.Forms.Button
    $selectButton.Text = 'Set active'
    $selectButton.Location = New-Object Drawing.Point(835, 195)
    $selectButton.Size = New-Object Drawing.Size(115, 32)
    $selectButton.Anchor = 'Top,Right'
    $dialog.Controls.Add($selectButton)

    $reopenButton = New-Object Windows.Forms.Button
    $reopenButton.Text = 'Reopen'
    $reopenButton.Location = New-Object Drawing.Point(710, 237)
    $reopenButton.Size = New-Object Drawing.Size(115, 32)
    $reopenButton.Anchor = 'Top,Right'
    $dialog.Controls.Add($reopenButton)

    $closeButton = New-Object Windows.Forms.Button
    $closeButton.Text = 'Close project'
    $closeButton.Location = New-Object Drawing.Point(835, 237)
    $closeButton.Size = New-Object Drawing.Size(115, 32)
    $closeButton.Anchor = 'Top,Right'
    $dialog.Controls.Add($closeButton)

    $certificateButton = New-Object Windows.Forms.Button
    $certificateButton.Text = 'Generate certificate'
    $certificateButton.Location = New-Object Drawing.Point(710, 279)
    $certificateButton.Size = New-Object Drawing.Size(240, 32)
    $certificateButton.Anchor = 'Top,Right'
    $dialog.Controls.Add($certificateButton)

    $openFolderButton = New-Object Windows.Forms.Button
    $openFolderButton.Text = 'Open saved folder'
    $openFolderButton.Location = New-Object Drawing.Point(710, 321)
    $openFolderButton.Size = New-Object Drawing.Size(240, 32)
    $openFolderButton.Anchor = 'Top,Right'
    $dialog.Controls.Add($openFolderButton)

    $openFileButton = New-Object Windows.Forms.Button
    $openFileButton.Text = 'Open project JSON'
    $openFileButton.Location = New-Object Drawing.Point(710, 363)
    $openFileButton.Size = New-Object Drawing.Size(240, 32)
    $openFileButton.Anchor = 'Top,Right'
    $dialog.Controls.Add($openFileButton)

    $refreshButton = New-Object Windows.Forms.Button
    $refreshButton.Text = 'Refresh'
    $refreshButton.Location = New-Object Drawing.Point(710, 405)
    $refreshButton.Size = New-Object Drawing.Size(115, 32)
    $refreshButton.Anchor = 'Top,Right'
    $dialog.Controls.Add($refreshButton)

    $doneButton = New-Object Windows.Forms.Button
    $doneButton.Text = 'Done'
    $doneButton.Location = New-Object Drawing.Point(835, 405)
    $doneButton.Size = New-Object Drawing.Size(115, 32)
    $doneButton.Anchor = 'Top,Right'
    $doneButton.DialogResult = [Windows.Forms.DialogResult]::OK
    $dialog.Controls.Add($doneButton)
    $dialog.AcceptButton = $doneButton

    $source = New-Object Windows.Forms.BindingSource
    $selectedProject = @{ Value = $CurrentProject }

    $loadRows = {
        $rows = New-Object System.Collections.ArrayList
        foreach ($project in Get-WipeProjects) {
            $row = [pscustomobject]@{
                ClientName = $project.ClientName
                JobReference = $project.JobReference
                Status = $project.Status
                Drives = $project.Drives
                StartedDisplay = Format-ProjectDate -Value $project.Started
                ClosedDisplay = Format-ProjectDate -Value $project.Closed
                ProjectPath = $project.ProjectPath
            }
            [void]$rows.Add($row)
        }
        $source.DataSource = $rows
        $grid.DataSource = $source
        $source.ResetBindings($false)
    }

    $getSelectedProjectPath = {
        if ($grid.SelectedRows.Count -eq 0) { return '' }
        $row = $grid.SelectedRows[0].DataBoundItem
        if (-not $row) { return '' }
        return [string]$row.ProjectPath
    }

    $getSelectedProject = {
        $path = & $getSelectedProjectPath
        if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path)) { return $null }
        return Load-WipeProject -Path $path
    }

    $updateDetails = {
        $project = & $getSelectedProject
        if (-not $project) {
            $details.Text = 'Select a project to view details.'
            return
        }

        $activeMarker = ''
        if ($selectedProject.Value -and $selectedProject.Value.ProjectPath -eq $project.ProjectPath) {
            $activeMarker = 'ACTIVE WORKING PROJECT'
        }

        $details.Text = @(
            $activeMarker
            "Client: $($project.ClientName)"
            "Job: $($project.JobReference)"
            "Status: $($project.Status)"
            "Drives: $(@($project.Drives).Count)"
            "Started: $(Format-ProjectDate -Value ([string]$project.StartedAt))"
            "Closed: $(Format-ProjectDate -Value ([string]$project.ClosedAt))"
            ''
            "Saved:"
            "$($project.ProjectPath)"
        ) -join [Environment]::NewLine
    }

    $grid.Add_SelectionChanged({ & $updateDetails })

    $newButton.Add_Click({
        $project = Show-NewProjectDialog
        if ($project) {
            $selectedProject.Value = $project
            & $loadRows
            & $updateDetails
        }
    })

    $selectButton.Add_Click({
        $project = & $getSelectedProject
        if (-not $project) { return }
        if ($project.Status -ne 'Open') {
            [Windows.Forms.MessageBox]::Show('Closed projects must be reopened before they can be set active.', $Script:AppName, 'OK', 'Information') | Out-Null
            return
        }
        $selectedProject.Value = $project
        & $updateDetails
    })

    $reopenButton.Add_Click({
        $project = & $getSelectedProject
        if (-not $project) { return }
        Set-ProjectStatus -Project $project -Status 'Open'
        $selectedProject.Value = $project
        & $loadRows
        & $updateDetails
    })

    $closeButton.Add_Click({
        $project = & $getSelectedProject
        if (-not $project) { return }
        Set-ProjectStatus -Project $project -Status 'Closed'
        if ($selectedProject.Value -and $selectedProject.Value.ProjectPath -eq $project.ProjectPath) {
            $selectedProject.Value = $project
        }
        & $loadRows
        & $updateDetails
    })

    $certificateButton.Add_Click({
        $project = & $getSelectedProject
        if (-not $project) { return }
        try {
            $certPath = Export-WipeCertificate -Project $project -Settings $Settings
            [Windows.Forms.MessageBox]::Show("Certificate generated:`r`n$certPath", $Script:AppName, 'OK', 'Information') | Out-Null
            Invoke-Item -LiteralPath $certPath
            $selectedProject.Value = Load-WipeProject -Path $project.ProjectPath
            & $loadRows
            & $updateDetails
        } catch {
            [Windows.Forms.MessageBox]::Show($_.Exception.Message, $Script:AppName, 'OK', 'Error') | Out-Null
        }
    })

    $openFolderButton.Add_Click({
        $project = & $getSelectedProject
        if (-not $project) {
            Invoke-Item -LiteralPath $Script:ProjectsPath
            return
        }
        Invoke-Item -LiteralPath (Split-Path -Path $project.ProjectPath -Parent)
    })

    $openFileButton.Add_Click({
        $project = & $getSelectedProject
        if ($project -and (Test-Path -LiteralPath $project.ProjectPath)) {
            Invoke-Item -LiteralPath $project.ProjectPath
        }
    })

    $refreshButton.Add_Click({
        & $loadRows
        & $updateDetails
    })

    & $loadRows
    & $updateDetails
    [void]$dialog.ShowDialog()
    $dialog.Dispose()
    return $selectedProject.Value
}

function Get-DiskHealthDetailText {
    param([object]$Drive)

    if (-not $Drive) {
        return 'Select a disk to view health details.'
    }

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("Disk $($Drive.DiskNumber): $($Drive.Model)")
    $lines.Add("Serial: $($Drive.SerialNumber)")
    $lines.Add("Size: $($Drive.Size)    Bus: $($Drive.BusType)    Media: $($Drive.MediaType)    Volumes: $($Drive.Volumes)")
    $lines.Add('')
    $lines.Add("Disk health: $($Drive.DiskHealthStatus)")
    $lines.Add("Physical health: $($Drive.PhysicalHealthStatus)")
    $lines.Add("Operational: $($Drive.OperationalStatus)")
    $lines.Add("SSD/NVMe estimated health: $($Drive.EstimatedHealth)")
    $lines.Add("SMART prediction: $($Drive.SmartPrediction)")
    $lines.Add("Temperature: $($Drive.Temperature)")
    $lines.Add("Max temperature: $($Drive.TemperatureMax)")
    $lines.Add("Power-on: $($Drive.PowerOnHours)")
    $lines.Add("Power cycles: $($Drive.PowerCycleCount)")
    $lines.Add('')
    $lines.Add("Total host writes: $($Drive.TotalBytesWritten)")
    $lines.Add("Total host reads: $($Drive.TotalBytesRead)")
    $lines.Add("Read errors: $($Drive.ReadErrorsTotal)")
    $lines.Add("Write errors: $($Drive.WriteErrorsTotal)")
    $lines.Add("Uncorrected read: $($Drive.ReadErrorsUncorrected)")
    $lines.Add("Uncorrected write: $($Drive.WriteErrorsUncorrected)")
    $lines.Add("Start/stop count: $($Drive.StartStopCycleCount)")
    $lines.Add("Load/unload count: $($Drive.LoadUnloadCycleCount)")
    $lines.Add('')
    $lines.Add("Notes: $($Drive.BridgeWarning)")

    return ($lines -join [Environment]::NewLine)
}

function Show-DiskHealthConsole {
    param(
        [object[]]$Rows,
        [object]$Settings
    )

    $rawRows = @($Rows | Where-Object { $_ })
    if ($rawRows.Count -eq 0) {
        [Windows.Forms.MessageBox]::Show('No disks are currently listed. Refresh disks first.', $Script:AppName, 'OK', 'Information') | Out-Null
        return
    }

    $dialog = New-Object Windows.Forms.Form
    $dialog.Text = 'Disk health diagnostics'
    $dialog.StartPosition = 'CenterParent'
    $dialog.Size = New-Object Drawing.Size(1180, 760)
    $dialog.MinimumSize = New-Object Drawing.Size(980, 620)

    $title = New-Object Windows.Forms.Label
    $title.Text = 'Disk health diagnostics'
    $title.Font = New-Object Drawing.Font('Segoe UI', 14, [Drawing.FontStyle]::Bold)
    $title.Location = New-Object Drawing.Point(16, 14)
    $title.Size = New-Object Drawing.Size(440, 28)
    $dialog.Controls.Add($title)

    $subtitle = New-Object Windows.Forms.Label
    $subtitle.Text = 'Check disks to include in the report. Select a row to view detailed health information below.'
    $subtitle.Location = New-Object Drawing.Point(18, 46)
    $subtitle.Size = New-Object Drawing.Size(1040, 22)
    $dialog.Controls.Add($subtitle)

    $healthGrid = New-Object Windows.Forms.DataGridView
    $healthGrid.Location = New-Object Drawing.Point(18, 78)
    $healthGrid.Size = New-Object Drawing.Size(1125, 300)
    $healthGrid.Anchor = 'Top,Left,Right'
    $healthGrid.AllowUserToAddRows = $false
    $healthGrid.AllowUserToDeleteRows = $false
    $healthGrid.MultiSelect = $false
    $healthGrid.SelectionMode = 'FullRowSelect'
    $healthGrid.AutoGenerateColumns = $false
    $healthGrid.RowHeadersVisible = $false
    $healthGrid.AutoSizeColumnsMode = 'Fill'
    $healthGrid.Font = New-Object Drawing.Font('Segoe UI', 9)
    Enable-ControlDoubleBuffering -Control $healthGrid
    $dialog.Controls.Add($healthGrid)

    $healthColumns = @(
        @{ Name = 'Include'; Header = 'Report'; Width = 50; Type = 'CheckBox' }
        @{ Name = 'DiskNumber'; Header = 'Disk #'; Width = 55 }
        @{ Name = 'Model'; Header = 'Model'; Width = 210 }
        @{ Name = 'SerialNumber'; Header = 'Serial'; Width = 140 }
        @{ Name = 'Size'; Header = 'Size'; Width = 80 }
        @{ Name = 'BusType'; Header = 'Bus'; Width = 65 }
        @{ Name = 'MediaType'; Header = 'Media'; Width = 70 }
        @{ Name = 'EstimatedHealth'; Header = 'Estimated health'; Width = 130 }
        @{ Name = 'SmartPrediction'; Header = 'SMART'; Width = 120 }
        @{ Name = 'Temperature'; Header = 'Temp'; Width = 70 }
        @{ Name = 'PowerOnHours'; Header = 'Power-on'; Width = 120 }
    )

    foreach ($col in $healthColumns) {
        if ($col.ContainsKey('Type') -and [string]$col['Type'] -eq 'CheckBox') {
            $column = New-Object Windows.Forms.DataGridViewCheckBoxColumn
        } else {
            $column = New-Object Windows.Forms.DataGridViewTextBoxColumn
            $column.ReadOnly = $true
        }
        $column.DataPropertyName = [string]$col['Name']
        $column.Name = [string]$col['Name']
        $column.HeaderText = [string]$col['Header']
        $column.FillWeight = [float]$col['Width']
        $healthGrid.Columns.Add($column) | Out-Null
    }

    $detailBox = New-Object Windows.Forms.TextBox
    $detailBox.Location = New-Object Drawing.Point(18, 392)
    $detailBox.Size = New-Object Drawing.Size(1125, 235)
    $detailBox.Anchor = 'Top,Bottom,Left,Right'
    $detailBox.Multiline = $true
    $detailBox.ScrollBars = 'Vertical'
    $detailBox.ReadOnly = $true
    $detailBox.Font = New-Object Drawing.Font('Consolas', 9)
    $detailBox.Text = 'Reading disk health details...'
    $dialog.Controls.Add($detailBox)

    $statusLabel = New-Object Windows.Forms.Label
    $statusLabel.Text = 'Loading health details...'
    $statusLabel.Location = New-Object Drawing.Point(18, 642)
    $statusLabel.Size = New-Object Drawing.Size(640, 24)
    $statusLabel.Anchor = 'Left,Bottom'
    $dialog.Controls.Add($statusLabel)

    $selectAllButton = New-Object Windows.Forms.Button
    $selectAllButton.Text = 'Select all'
    $selectAllButton.Location = New-Object Drawing.Point(682, 638)
    $selectAllButton.Size = New-Object Drawing.Size(90, 32)
    $selectAllButton.Anchor = 'Right,Bottom'
    $dialog.Controls.Add($selectAllButton)

    $clearButton = New-Object Windows.Forms.Button
    $clearButton.Text = 'Clear'
    $clearButton.Location = New-Object Drawing.Point(780, 638)
    $clearButton.Size = New-Object Drawing.Size(80, 32)
    $clearButton.Anchor = 'Right,Bottom'
    $dialog.Controls.Add($clearButton)

    $generateButton = New-Object Windows.Forms.Button
    $generateButton.Text = 'Generate report'
    $generateButton.Font = New-Object Drawing.Font('Segoe UI', 9, [Drawing.FontStyle]::Bold)
    $generateButton.Location = New-Object Drawing.Point(868, 638)
    $generateButton.Size = New-Object Drawing.Size(140, 32)
    $generateButton.Anchor = 'Right,Bottom'
    $generateButton.Enabled = $false
    $dialog.Controls.Add($generateButton)

    $closeButton = New-Object Windows.Forms.Button
    $closeButton.Text = 'Close'
    $closeButton.Location = New-Object Drawing.Point(1018, 638)
    $closeButton.Size = New-Object Drawing.Size(90, 32)
    $closeButton.Anchor = 'Right,Bottom'
    $closeButton.DialogResult = [Windows.Forms.DialogResult]::Cancel
    $dialog.Controls.Add($closeButton)
    $dialog.CancelButton = $closeButton

    $rawByDiskNumber = @{}
    foreach ($row in $rawRows) {
        $rawByDiskNumber[[string](Get-ObjectPropertyValue -InputObject $row -Name 'Number' -Default '')] = $row
    }

    $reportRows = @(Get-DiskHealthReportRows -Rows $rawRows)
    $viewRows = New-Object System.Collections.Generic.List[object]
    foreach ($drive in $reportRows) {
        $viewRows.Add([pscustomobject]@{
            Include = $true
            DiskNumber = $drive.DiskNumber
            Model = $drive.Model
            SerialNumber = $drive.SerialNumber
            Size = $drive.Size
            BusType = $drive.BusType
            MediaType = $drive.MediaType
            EstimatedHealth = $drive.EstimatedHealth
            SmartPrediction = $drive.SmartPrediction
            Temperature = $drive.Temperature
            PowerOnHours = $drive.PowerOnHours
            Detail = $drive
        })
    }

    $binding = New-Object Windows.Forms.BindingSource
    $binding.DataSource = New-DiskRowArrayList -Rows $viewRows.ToArray()
    $healthGrid.DataSource = $binding
    $generateButton.Enabled = ($viewRows.Count -gt 0)
    $statusLabel.Text = "Loaded health details for $($viewRows.Count) disk(s)."
    if ($viewRows.Count -gt 0) {
        $detailBox.Text = Get-DiskHealthDetailText -Drive $viewRows[0].Detail
    } else {
        $detailBox.Text = 'No health details were returned.'
    }

    $healthGrid.add_SelectionChanged({
        if ($healthGrid.SelectedRows.Count -eq 0) { return }
        $row = $healthGrid.SelectedRows[0].DataBoundItem
        if ($row) {
            $detailBox.Text = Get-DiskHealthDetailText -Drive $row.Detail
        }
    })

    $healthGrid.add_CurrentCellDirtyStateChanged({
        param($sender, $eventArgs)
        if ($sender.IsCurrentCellDirty) {
            $sender.CommitEdit([Windows.Forms.DataGridViewDataErrorContexts]::Commit) | Out-Null
        }
    })

    $healthGrid.add_DataError({
        param($sender, $eventArgs)
        $eventArgs.ThrowException = $false
    })

    $selectAllButton.Add_Click({
        foreach ($row in @($binding.DataSource)) { $row.Include = $true }
        $binding.ResetBindings($false)
    })

    $clearButton.Add_Click({
        foreach ($row in @($binding.DataSource)) { $row.Include = $false }
        $binding.ResetBindings($false)
    })

    $generateButton.Add_Click({
        $healthGrid.EndEdit()
        $selectedViewRows = @($binding.DataSource | Where-Object { $_.Include })
        if ($selectedViewRows.Count -eq 0) {
            [Windows.Forms.MessageBox]::Show('Check one or more disks to include in the report.', 'Disk health diagnostics', 'OK', 'Information') | Out-Null
            return
        }

        $selectedRawRows = @($selectedViewRows | ForEach-Object {
            $key = [string]$_.DiskNumber
            if ($rawByDiskNumber.ContainsKey($key)) { $rawByDiskNumber[$key] }
        } | Where-Object { $_ })

        try {
            $statusLabel.Text = 'Generating report...'
            [Windows.Forms.Application]::DoEvents()
            $reportPath = Export-DiskHealthReport -Rows $selectedRawRows -Settings $Settings
            $statusLabel.Text = "Report saved: $reportPath"
            $openReport = [Windows.Forms.MessageBox]::Show(
                "Disk health diagnostic report generated:`r`n$reportPath$([Environment]::NewLine)$([Environment]::NewLine)Open the report now?",
                'Disk health diagnostics',
                [Windows.Forms.MessageBoxButtons]::YesNo,
                [Windows.Forms.MessageBoxIcon]::Information
            )
            if ($openReport -eq [Windows.Forms.DialogResult]::Yes) {
                Invoke-Item -LiteralPath $reportPath
            }
        } catch {
            $statusLabel.Text = 'Report generation failed.'
            [Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Disk health diagnostics', 'OK', 'Error') | Out-Null
        }
    })

    [void]$dialog.ShowDialog()
}

function Get-DiskIdentity {
    param([Microsoft.Management.Infrastructure.CimInstance]$Disk)

    $number = Get-ObjectPropertyValue -InputObject $Disk -Name 'Number' -Default ''
    $serial = Get-ObjectPropertyValue -InputObject $Disk -Name 'SerialNumber' -Default ''
    $uniqueId = Get-ObjectPropertyValue -InputObject $Disk -Name 'UniqueId' -Default ''
    $location = Get-ObjectPropertyValue -InputObject $Disk -Name 'Location' -Default ''
    $friendlyName = Get-ObjectPropertyValue -InputObject $Disk -Name 'FriendlyName' -Default ''

    $parts = @(
        "Number=$number"
        "Serial=$serial"
        "UniqueId=$uniqueId"
        "Location=$location"
        "FriendlyName=$friendlyName"
    )
    return ($parts -join '|')
}

function Get-ObjectPropertyValue {
    param(
        [object]$InputObject,
        [string]$Name,
        [object]$Default = $null
    )

    if ($null -eq $InputObject) {
        return $Default
    }

    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $Default
    }

    if ($null -eq $property.Value) {
        return $Default
    }

    return $property.Value
}

function New-DiskRowArrayList {
    param([object[]]$Rows)

    $list = New-Object System.Collections.ArrayList
    foreach ($row in @($Rows)) {
        if ($null -ne $row) {
            [void]$list.Add($row)
        }
    }
    return ,$list
}

function Get-DiskSizeText {
    param([UInt64]$Bytes)

    if ($Bytes -ge 1TB) { return ('{0:N2} TB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} MB' -f ($Bytes / 1MB)) }
    return ('{0:N0} bytes' -f $Bytes)
}

function Get-DiskUsedSpaceText {
    param(
        [UInt64]$UsedBytes,
        [UInt64]$TotalBytes
    )

    if ($UsedBytes -eq 0 -and $TotalBytes -eq 0) {
        return 'Not mounted'
    }

    if ($TotalBytes -eq 0) {
        return Get-DiskSizeText -Bytes $UsedBytes
    }

    $percent = ([double]$UsedBytes * 100.0) / [double]$TotalBytes
    return ('{0} ({1:N1}%)' -f (Get-DiskSizeText -Bytes $UsedBytes), $percent)
}

function Get-CurrentDiskInventory {
    $win32ByIndex = @{}
    try {
        foreach ($drive in Get-CimInstance Win32_DiskDrive -ErrorAction SilentlyContinue) {
            $win32ByIndex[[int]$drive.Index] = $drive
        }
    } catch {
        Write-Log "WARN: Win32_DiskDrive inventory failed: $($_.Exception.Message)"
    }

    $physicalDisks = @()
    try {
        $physicalDisks = @(Get-PhysicalDisk -ErrorAction SilentlyContinue)
    } catch {
        Write-Log "WARN: Get-PhysicalDisk inventory failed: $($_.Exception.Message)"
    }

    $volumesByDisk = @{}
    $usedBytesByDisk = @{}
    $volumeBytesByDisk = @{}
    try {
        foreach ($disk in Get-Disk) {
            $letters = New-Object System.Collections.Generic.List[string]
            [UInt64]$usedBytes = 0
            [UInt64]$volumeBytes = 0
            try {
                $partitions = Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue
                foreach ($partition in $partitions) {
                    if ($partition.DriveLetter) {
                        $letters.Add(('{0}:' -f $partition.DriveLetter))
                        try {
                            $volume = Get-Volume -DriveLetter $partition.DriveLetter -ErrorAction SilentlyContinue
                            if ($volume) {
                                [UInt64]$size = [UInt64](Get-ObjectPropertyValue -InputObject $volume -Name 'Size' -Default 0)
                                [UInt64]$remaining = [UInt64](Get-ObjectPropertyValue -InputObject $volume -Name 'SizeRemaining' -Default 0)
                                if ($size -gt 0) {
                                    $volumeBytes += $size
                                    if ($remaining -le $size) {
                                        $usedBytes += ($size - $remaining)
                                    }
                                }
                            }
                        } catch {
                            # Used-space display is informational only.
                        }
                    }
                }
            } catch {
                # Some disks may not expose partitions cleanly. Keep inventory usable.
            }
            $volumesByDisk[[int]$disk.Number] = (($letters | Sort-Object -Unique) -join ', ')
            $usedBytesByDisk[[int]$disk.Number] = $usedBytes
            $volumeBytesByDisk[[int]$disk.Number] = $volumeBytes
        }
    } catch {
        throw "Unable to read local disks. Run PowerShell as Administrator. $($_.Exception.Message)"
    }

    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($disk in (Get-Disk | Sort-Object Number)) {
        $diskNumber = [int](Get-ObjectPropertyValue -InputObject $disk -Name 'Number' -Default -1)
        $friendlyName = [string](Get-ObjectPropertyValue -InputObject $disk -Name 'FriendlyName' -Default '')
        $serialNumber = [string](Get-ObjectPropertyValue -InputObject $disk -Name 'SerialNumber' -Default '')
        $busType = [string](Get-ObjectPropertyValue -InputObject $disk -Name 'BusType' -Default 'Unknown')
        $mediaType = [string](Get-ObjectPropertyValue -InputObject $disk -Name 'MediaType' -Default 'Unknown')
        $partitionStyle = [string](Get-ObjectPropertyValue -InputObject $disk -Name 'PartitionStyle' -Default 'Unknown')
        $sizeBytes = [UInt64](Get-ObjectPropertyValue -InputObject $disk -Name 'Size' -Default 0)
        $diskHealthStatus = [string](Get-ObjectPropertyValue -InputObject $disk -Name 'HealthStatus' -Default '')
        $diskOperationalStatus = [string]((@(Get-ObjectPropertyValue -InputObject $disk -Name 'OperationalStatus' -Default @()) | ForEach-Object { [string]$_ }) -join ', ')
        $isSystem = [bool](Get-ObjectPropertyValue -InputObject $disk -Name 'IsSystem' -Default $false)
        $isBoot = [bool](Get-ObjectPropertyValue -InputObject $disk -Name 'IsBoot' -Default $false)
        $isClustered = [bool](Get-ObjectPropertyValue -InputObject $disk -Name 'IsClustered' -Default $false)
        $isReadOnly = [bool](Get-ObjectPropertyValue -InputObject $disk -Name 'IsReadOnly' -Default $false)
        $isOffline = [bool](Get-ObjectPropertyValue -InputObject $disk -Name 'IsOffline' -Default $false)
        $uniqueId = [string](Get-ObjectPropertyValue -InputObject $disk -Name 'UniqueId' -Default '')

        $win32 = $null
        if ($win32ByIndex.ContainsKey($diskNumber)) {
            $win32 = $win32ByIndex[$diskNumber]
        }
        $win32Model = [string](Get-ObjectPropertyValue -InputObject $win32 -Name 'Model' -Default '')
        $win32Serial = ([string](Get-ObjectPropertyValue -InputObject $win32 -Name 'SerialNumber' -Default '')).Trim()
        $interfaceType = [string](Get-ObjectPropertyValue -InputObject $win32 -Name 'InterfaceType' -Default '')
        $pnpDeviceId = [string](Get-ObjectPropertyValue -InputObject $win32 -Name 'PNPDeviceID' -Default '')

        $physicalMatch = $null
        foreach ($physical in $physicalDisks) {
            $physicalSerial = ([string](Get-ObjectPropertyValue -InputObject $physical -Name 'SerialNumber' -Default '')).Trim()
            $physicalSize = [UInt64](Get-ObjectPropertyValue -InputObject $physical -Name 'Size' -Default 0)
            $serialMatches = (-not [string]::IsNullOrWhiteSpace($serialNumber) -and $physicalSerial -eq $serialNumber) -or (-not [string]::IsNullOrWhiteSpace($win32Serial) -and $physicalSerial -eq $win32Serial)
            $sizeMatches = ($physicalSize -gt 0 -and [Math]::Abs([double]$physicalSize - [double]$sizeBytes) -lt 64MB)
            if ($serialMatches -or ($sizeMatches -and [string](Get-ObjectPropertyValue -InputObject $physical -Name 'BusType' -Default '') -eq $busType)) {
                $physicalMatch = $physical
                break
            }
        }

        $physicalName = [string](Get-ObjectPropertyValue -InputObject $physicalMatch -Name 'FriendlyName' -Default '')
        $physicalDeviceId = [string](Get-ObjectPropertyValue -InputObject $physicalMatch -Name 'DeviceId' -Default '')
        $physicalHealthStatus = [string](Get-ObjectPropertyValue -InputObject $physicalMatch -Name 'HealthStatus' -Default '')
        $physicalOperationalStatus = [string]((@(Get-ObjectPropertyValue -InputObject $physicalMatch -Name 'OperationalStatus' -Default @()) | ForEach-Object { [string]$_ }) -join ', ')
        $physicalSerialNumber = ([string](Get-ObjectPropertyValue -InputObject $physicalMatch -Name 'SerialNumber' -Default '')).Trim()
        $physicalMediaType = [string](Get-ObjectPropertyValue -InputObject $physicalMatch -Name 'MediaType' -Default '')
        if ($mediaType -eq 'Unknown' -and -not [string]::IsNullOrWhiteSpace($physicalMediaType)) {
            $mediaType = $physicalMediaType
        }

        $reportedModel = $friendlyName
        $identitySource = 'Get-Disk'
        if (-not [string]::IsNullOrWhiteSpace($physicalName) -and $physicalName -ne $friendlyName) {
            $reportedModel = $physicalName
            $identitySource = 'Get-PhysicalDisk'
        } elseif (-not [string]::IsNullOrWhiteSpace($win32Model) -and $win32Model -ne $friendlyName) {
            $reportedModel = $win32Model
            $identitySource = 'Win32_DiskDrive'
        }

        $bridgeWarning = ''
        if ($busType -eq 'USB' -or $interfaceType -eq 'USB' -or $pnpDeviceId -match 'USBSTOR') {
            $bridgeWords = 'SABRENT|ASMT|JMicron|JMS|Generic|USB|External|Adapter|Bridge|Dock|Enclosure|Mass Storage'
            if ($reportedModel -match $bridgeWords -or $friendlyName -match $bridgeWords -or $win32Model -match $bridgeWords) {
                $bridgeWarning = 'USB bridge/dock may be reporting its own model instead of the bare drive model.'
            }
        }

        $isCritical = [bool]($isSystem -or $isBoot -or $isClustered)
        $isUsb = ($busType -eq 'USB')
        $isRemovableLike = ($busType -in @('USB', 'SD', 'MMC', 'File Backed Virtual'))
        $identity = Get-DiskIdentity -Disk $disk

        $rows.Add([pscustomobject]@{
            Selected = $false
            CloneSource = $false
            CloneTarget = $false
            PerDriveMethod = $Script:BulkOptionText
            PerDriveFileSystem = $Script:BulkOptionText
            PerDriveVolumeLabel = ''
            PerDriveFormatAfterWipe = $Script:BulkOptionText
            Number = $diskNumber
            FriendlyName = $friendlyName
            ReportedModel = $reportedModel
            PhysicalDiskName = $physicalName
            Win32Model = $win32Model
            SerialNumber = $serialNumber
            Win32SerialNumber = $win32Serial
            PhysicalSerialNumber = $physicalSerialNumber
            UniqueId = $uniqueId
            BusType = $busType
            InterfaceType = $interfaceType
            MediaType = $mediaType
            PartitionStyle = $partitionStyle
            SizeBytes = $sizeBytes
            Size = Get-DiskSizeText -Bytes $sizeBytes
            Volumes = [string]$volumesByDisk[$diskNumber]
            UsedSpaceBytes = [UInt64]$usedBytesByDisk[$diskNumber]
            VolumeBytes = [UInt64]$volumeBytesByDisk[$diskNumber]
            UsedSpace = Get-DiskUsedSpaceText -UsedBytes ([UInt64]$usedBytesByDisk[$diskNumber]) -TotalBytes ([UInt64]$volumeBytesByDisk[$diskNumber])
            DiskHealthStatus = $diskHealthStatus
            DiskOperationalStatus = $diskOperationalStatus
            PhysicalDeviceId = $physicalDeviceId
            PhysicalHealthStatus = $physicalHealthStatus
            PhysicalOperationalStatus = $physicalOperationalStatus
            IsSystem = $isSystem
            IsBoot = $isBoot
            IsReadOnly = $isReadOnly
            IsOffline = $isOffline
            IsUsb = [bool]$isUsb
            IsRemovableLike = [bool]$isRemovableLike
            IsCritical = [bool]$isCritical
            Identity = [string]$identity
            IdentitySource = $identitySource
            BridgeWarning = $bridgeWarning
            PNPDeviceID = $pnpDeviceId
            Unlocked = $false
            LockReason = ''
        })
    }
    return $rows
}

function Load-ProtectedBaseline {
    if (-not (Test-Path -LiteralPath $Script:BaselinePath)) {
        return $null
    }

    try {
        $raw = Get-Content -Path $Script:BaselinePath -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json)
    } catch {
        Write-Log "Failed to read baseline: $($_.Exception.Message)"
        return $null
    }
}

function Save-ProtectedBaseline {
    param([object[]]$Rows)

    if (-not (Test-Path -LiteralPath $Script:ProgramDataPath)) {
        New-Item -Path $Script:ProgramDataPath -ItemType Directory -Force | Out-Null
    }

    $baseline = [pscustomobject]@{
        CreatedAt = (Get-Date).ToString('o')
        ComputerName = $env:COMPUTERNAME
        ProtectedDisks = @($Rows | ForEach-Object {
            [pscustomobject]@{
                Number = $_.Number
                FriendlyName = $_.FriendlyName
                SerialNumber = $_.SerialNumber
                BusType = $_.BusType
                SizeBytes = $_.SizeBytes
                Identity = $_.Identity
            }
        })
    }

    $baseline | ConvertTo-Json -Depth 5 | Set-Content -Path $Script:BaselinePath -Encoding UTF8
    Write-Log "Protected disk baseline saved to $Script:BaselinePath"
}

function Apply-LockState {
    param(
        [object[]]$Rows,
        [object]$Baseline
    )

    $protectedIdentities = @{}
    if ($Baseline -and $Baseline.ProtectedDisks) {
        foreach ($protected in @($Baseline.ProtectedDisks)) {
            if ($protected.Identity) {
                $protectedIdentities[[string]$protected.Identity] = $true
            }
        }
    }

    foreach ($row in $Rows) {
        $reasons = New-Object System.Collections.Generic.List[string]
        if ($row.IsSystem) { $reasons.Add('SYSTEM') }
        if ($row.IsBoot) { $reasons.Add('BOOT') }
        if ($row.IsReadOnly) { $reasons.Add('READONLY') }
        if ($row.IsCritical) { $reasons.Add('IN USE') }
        if ($protectedIdentities.ContainsKey($row.Identity)) { $reasons.Add('BASELINE') }
        if ($row.MediaType -match 'SSD|SCM') { $reasons.Add('SSD WARNING') }

        $row.LockReason = (($reasons | Sort-Object -Unique) -join ', ')
        $row.Unlocked = $false
    }
}

function Show-ConfirmTextDialog {
    param(
        [string]$Title,
        [string]$Message,
        [string]$RequiredText
    )

    $dialog = New-Object Windows.Forms.Form
    $dialog.Text = $Title
    $dialog.StartPosition = 'CenterParent'
    $dialog.Size = New-Object Drawing.Size(560, 235)
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.MaximizeBox = $false
    $dialog.MinimizeBox = $false
    $dialog.TopMost = $true

    $label = New-Object Windows.Forms.Label
    $label.Location = New-Object Drawing.Point(15, 15)
    $label.Size = New-Object Drawing.Size(510, 85)
    $label.Text = $Message
    $dialog.Controls.Add($label)

    $textBox = New-Object Windows.Forms.TextBox
    $textBox.Location = New-Object Drawing.Point(18, 110)
    $textBox.Size = New-Object Drawing.Size(505, 25)
    $dialog.Controls.Add($textBox)

    $ok = New-Object Windows.Forms.Button
    $ok.Text = 'Approve'
    $ok.Location = New-Object Drawing.Point(347, 150)
    $ok.Size = New-Object Drawing.Size(85, 30)
    $ok.DialogResult = [Windows.Forms.DialogResult]::OK
    $dialog.AcceptButton = $ok
    $dialog.Controls.Add($ok)

    $cancel = New-Object Windows.Forms.Button
    $cancel.Text = 'Cancel'
    $cancel.Location = New-Object Drawing.Point(438, 150)
    $cancel.Size = New-Object Drawing.Size(85, 30)
    $cancel.DialogResult = [Windows.Forms.DialogResult]::Cancel
    $dialog.CancelButton = $cancel
    $dialog.Controls.Add($cancel)

    $result = $dialog.ShowDialog()
    $typed = $textBox.Text
    $dialog.Dispose()

    return ($result -eq [Windows.Forms.DialogResult]::OK -and $typed -ceq $RequiredText)
}

function Get-WipePasses {
    param([string]$Method)

    switch ($Method) {
        'Secure zero pass' {
            return @([pscustomobject]@{ Name = 'Zero pass'; Type = 'Byte'; Value = 0 })
        }
        'DoD 5220.22-M 3 pass' {
            return @(
                [pscustomobject]@{ Name = 'Pass 1 zeroes'; Type = 'Byte'; Value = 0 }
                [pscustomobject]@{ Name = 'Pass 2 ones'; Type = 'Byte'; Value = 255 }
                [pscustomobject]@{ Name = 'Pass 3 random'; Type = 'Random'; Value = 0 }
            )
        }
        'DoD 5220.22-M 7 pass' {
            return @(
                [pscustomobject]@{ Name = 'Pass 1 zeroes'; Type = 'Byte'; Value = 0 }
                [pscustomobject]@{ Name = 'Pass 2 ones'; Type = 'Byte'; Value = 255 }
                [pscustomobject]@{ Name = 'Pass 3 zeroes'; Type = 'Byte'; Value = 0 }
                [pscustomobject]@{ Name = 'Pass 4 ones'; Type = 'Byte'; Value = 255 }
                [pscustomobject]@{ Name = 'Pass 5 random'; Type = 'Random'; Value = 0 }
                [pscustomobject]@{ Name = 'Pass 6 zeroes'; Type = 'Byte'; Value = 0 }
                [pscustomobject]@{ Name = 'Pass 7 random'; Type = 'Random'; Value = 0 }
            )
        }
        default {
            return @()
        }
    }
}

function Get-WipeMethodPassCount {
    param([string]$Method)

    switch ($Method) {
        'Secure zero pass' { return 1 }
        'DoD 5220.22-M 3 pass' { return 3 }
        'DoD 5220.22-M 7 pass' { return 7 }
        'Full format' { return 1 }
        default { return 0 }
    }
}

function Get-WipeMethodSummary {
    param([string]$Method)

    switch ($Method) {
        'Secure zero pass' {
            return 'Writes zeroes across the full physical disk, then optionally creates one fresh partition. Good practical baseline for HDD reuse/recycling.'
        }
        'DoD 5220.22-M 3 pass' {
            return 'Legacy multi-pass overwrite: zeroes, ones, then cryptographic random data. Takes about 3x as long as a single pass.'
        }
        'DoD 5220.22-M 7 pass' {
            return 'Legacy seven-pass overwrite. Very slow on large drives and usually unnecessary for modern HDD sanitization policies unless specifically required.'
        }
        'Full format' {
            return 'Clears partitioning, creates one GPT partition, and runs Windows full format. Slower than quick format; not the same as a physical multi-pass wipe.'
        }
        'Quick format only' {
            return 'Fast partition recreate and quick format only. This is not secure sanitization and should not be used when client data must be unrecoverable.'
        }
        default {
            return 'Select a wipe method to see details.'
        }
    }
}

function Format-DurationEstimate {
    param([double]$Seconds)

    if ($Seconds -lt 60) {
        return ('{0:N0} sec' -f [Math]::Max(1, $Seconds))
    }

    $minutes = $Seconds / 60
    if ($minutes -lt 90) {
        return ('{0:N0} min' -f $minutes)
    }

    $hours = $minutes / 60
    if ($hours -lt 48) {
        return ('{0:N1} hr' -f $hours)
    }

    return ('{0:N1} days' -f ($hours / 24))
}

function Format-Throughput {
    param([double]$BytesPerSecond)

    if ($BytesPerSecond -ge 1GB) {
        return ('{0:N2} GB/s' -f ($BytesPerSecond / 1GB))
    }

    if ($BytesPerSecond -ge 1MB) {
        return ('{0:N1} MB/s' -f ($BytesPerSecond / 1MB))
    }

    if ($BytesPerSecond -ge 1KB) {
        return ('{0:N1} KB/s' -f ($BytesPerSecond / 1KB))
    }

    return ('{0:N0} B/s' -f $BytesPerSecond)
}

function Format-FixedWidthText {
    param(
        [string]$Text,
        [int]$Width
    )

    if ($null -eq $Text) { $Text = '' }
    $normalized = [regex]::Replace([string]$Text, '\s+', ' ').Trim()
    if ($normalized.Length -gt $Width) {
        return $normalized.Substring(0, [Math]::Max(0, $Width - 1)) + '~'
    }
    return $normalized.PadRight($Width)
}

function Format-ProgressGridText {
    param(
        [string[]]$Items,
        [int]$Columns = 3,
        [int]$ColumnWidth = 36
    )

    $itemsList = @($Items | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($itemsList.Count -eq 0) { return '' }
    if ($itemsList.Count -le 3) {
        return ($itemsList -join [Environment]::NewLine)
    }

    $lines = New-Object System.Collections.Generic.List[string]
    for ($index = 0; $index -lt $itemsList.Count; $index += $Columns) {
        $cells = New-Object System.Collections.Generic.List[string]
        for ($column = 0; $column -lt $Columns; $column++) {
            $itemIndex = $index + $column
            if ($itemIndex -lt $itemsList.Count) {
                $cells.Add((Format-FixedWidthText -Text $itemsList[$itemIndex] -Width $ColumnWidth))
            }
        }
        $lines.Add(($cells -join '  ').TrimEnd())
    }

    return ($lines -join [Environment]::NewLine)
}

function Get-WipeEstimateText {
    param(
        [string]$Method,
        [object[]]$SelectedRows,
        [bool]$FormatAfterWipe
    )

    $summary = Get-WipeMethodSummary -Method $Method
    $selectedCount = @($SelectedRows).Count
    if ($selectedCount -eq 0) {
        return "$summary`r`nSelect one or more drives to show an estimated run time."
    }

    [UInt64]$totalBytes = 0
    foreach ($row in $SelectedRows) {
        $totalBytes += [UInt64]$row.SizeBytes
    }

    $totalSize = Get-DiskSizeText -Bytes $totalBytes
    $passCount = Get-WipeMethodPassCount -Method $Method

    if ($Method -eq 'Quick format only') {
        return "$summary`r`nSelected: $selectedCount drive(s), $totalSize. Estimated time: usually a few minutes per drive."
    }

    $extraFormatText = ''
    if ($FormatAfterWipe -and $Method -notin @('Full format', 'Quick format only')) {
        $extraFormatText = ' plus a short partition/create quick-format step'
    }

    $lowBytesPerSecond = 60MB
    $highBytesPerSecond = 180MB

    $slowSeconds = (($totalBytes * [UInt64]$passCount) / $lowBytesPerSecond)
    $fastSeconds = (($totalBytes * [UInt64]$passCount) / $highBytesPerSecond)

    $fastText = Format-DurationEstimate -Seconds $fastSeconds
    $slowText = Format-DurationEstimate -Seconds $slowSeconds

    return "$summary`r`nSelected: $selectedCount drive(s), $totalSize, $passCount pass(es)$extraFormatText. Rough estimate: $fastText to $slowText at about 60-180 MB/s sequential throughput."
}

function Get-CloneEstimateText {
    param(
        [object[]]$SourceRows,
        [object[]]$DestinationRows,
        [string]$CloneMode = 'Full disk byte-for-byte'
    )

    $sourceCount = @($SourceRows).Count
    $destinationCount = @($DestinationRows).Count
    if ($sourceCount -eq 0 -and $destinationCount -eq 0) {
        return 'Clone mode: select one Source row and one or more Destination rows to copy the source disk byte-for-byte. Destination disks must be at least as large as the source.'
    }

    if ($sourceCount -ne 1) {
        return "Clone mode: select exactly one source disk. Current source selections: $sourceCount. Destination selections: $destinationCount."
    }

    $source = @($SourceRows)[0]
    if ($destinationCount -eq 0) {
        return "Clone mode: source is disk $($source.Number), $($source.Size). Select one or more destination disks."
    }

    [UInt64]$requiredBytes = [UInt64]$source.SizeBytes
    $sizeText = $source.Size
    if ($CloneMode -in @('Used-space data copy', 'Windows bootable smart clone')) {
        $usedBytes = [UInt64](Get-ObjectPropertyValue -InputObject $source -Name 'UsedSpaceBytes' -Default 0)
        if ($usedBytes -gt 0) {
            $requiredBytes = [UInt64][Math]::Max([double]1GB, [double]$usedBytes * 1.05)
            $sizeText = [string](Get-ObjectPropertyValue -InputObject $source -Name 'UsedSpace' -Default (Get-DiskSizeText -Bytes $usedBytes))
        }
    }

    $tooSmall = @($DestinationRows | Where-Object { [UInt64]$_.SizeBytes -lt $requiredBytes })
    $sizeWarning = ''
    if ($tooSmall.Count -gt 0) {
        $sizeWarning = "`r`nWarning: $($tooSmall.Count) destination disk(s) are smaller than the required copy size."
    }

    $lowBytesPerSecond = 60MB
    $highBytesPerSecond = 180MB
    $fastText = Format-DurationEstimate -Seconds ([double]$requiredBytes / $highBytesPerSecond)
    $slowText = Format-DurationEstimate -Seconds ([double]$requiredBytes / $lowBytesPerSecond)

    if ($CloneMode -eq 'Used-space data copy') {
        return "Clone mode: used-space data copy from disk $($source.Number), about $sizeText, to $destinationCount destination disk(s). Rough estimate: $fastText to $slowText. This is a file-level data copy, not a bootable/exact clone.$sizeWarning"
    }

    if ($CloneMode -eq 'Windows bootable smart clone') {
        return "Clone mode: Windows bootable smart clone from disk $($source.Number), about $sizeText, to $destinationCount destination disk(s). Rough estimate: $fastText to $slowText. Recreates a basic GPT/UEFI Windows boot layout, copies the Windows volume, and rebuilds boot files.$sizeWarning"
    }

    return "Clone mode: full disk clone from disk $($source.Number), $($source.Size), to $destinationCount destination disk(s). Rough estimate: $fastText to $slowText, depending on the slowest attached drive/dock.$sizeWarning"
}

function Show-CloneManagementDialog {
    param([object[]]$Rows)

    $rowList = @($Rows | Where-Object { $_ })
    foreach ($row in $rowList) {
        $row.CloneSource = $false
        $row.CloneTarget = $false
    }

    $dialog = New-Object Windows.Forms.Form
    $dialog.Text = 'Clone drive'
    $dialog.StartPosition = 'CenterParent'
    $dialog.Size = New-Object Drawing.Size(1120, 650)
    $dialog.MinimumSize = New-Object Drawing.Size(980, 560)

    $title = New-Object Windows.Forms.Label
    $title.Text = 'Clone drive management'
    $title.Font = New-Object Drawing.Font('Segoe UI', 14, [Drawing.FontStyle]::Bold)
    $title.Location = New-Object Drawing.Point(16, 14)
    $title.Size = New-Object Drawing.Size(420, 28)
    $dialog.Controls.Add($title)

    $helpText = New-Object Windows.Forms.Label
    $helpText.Text = 'Choose one source disk and one or more destination disks, then choose exact full-disk clone or faster used-space data copy.'
    $helpText.Location = New-Object Drawing.Point(18, 46)
    $helpText.Size = New-Object Drawing.Size(1020, 24)
    $dialog.Controls.Add($helpText)

    $cloneGrid = New-Object Windows.Forms.DataGridView
    $cloneGrid.Location = New-Object Drawing.Point(18, 78)
    $cloneGrid.Size = New-Object Drawing.Size(1060, 350)
    $cloneGrid.Anchor = 'Top,Left,Right,Bottom'
    $cloneGrid.AllowUserToAddRows = $false
    $cloneGrid.AllowUserToDeleteRows = $false
    $cloneGrid.MultiSelect = $true
    $cloneGrid.SelectionMode = 'FullRowSelect'
    $cloneGrid.AutoGenerateColumns = $false
    $cloneGrid.RowHeadersVisible = $false
    $cloneGrid.AutoSizeColumnsMode = 'Fill'
    $cloneGrid.Font = New-Object Drawing.Font('Segoe UI', 9)
    Enable-ControlDoubleBuffering -Control $cloneGrid
    $dialog.Controls.Add($cloneGrid)

    $cloneColumns = @(
        @{ Name = 'CloneSource'; Header = 'Source'; Width = 60; Type = 'CheckBox'; ToolTip = 'Select exactly one disk to copy from.' }
        @{ Name = 'CloneTarget'; Header = 'Destination'; Width = 85; Type = 'CheckBox'; ToolTip = 'Select one or more disks to overwrite.' }
        @{ Name = 'Number'; Header = 'Disk #'; Width = 55 }
        @{ Name = 'ReportedModel'; Header = 'Reported model'; Width = 210 }
        @{ Name = 'Size'; Header = 'Disk size'; Width = 95 }
        @{ Name = 'UsedSpace'; Header = 'Used space'; Width = 110 }
        @{ Name = 'BusType'; Header = 'Bus'; Width = 70 }
        @{ Name = 'Volumes'; Header = 'Volumes'; Width = 95 }
        @{ Name = 'SerialNumber'; Header = 'Serial'; Width = 155 }
        @{ Name = 'LockReason'; Header = 'Lock / Warning'; Width = 170 }
    )

    foreach ($col in $cloneColumns) {
        if ($col.ContainsKey('Type') -and [string]$col['Type'] -eq 'CheckBox') {
            $column = New-Object Windows.Forms.DataGridViewCheckBoxColumn
        } else {
            $column = New-Object Windows.Forms.DataGridViewTextBoxColumn
        }
        $column.DataPropertyName = [string]$col['Name']
        $column.Name = [string]$col['Name']
        $column.HeaderText = [string]$col['Header']
        $column.FillWeight = [float]$col['Width']
        if ($col.ContainsKey('ToolTip')) {
            $column.ToolTipText = [string]$col['ToolTip']
        }
        $cloneGrid.Columns.Add($column) | Out-Null
    }

    $cloneSource = New-Object Windows.Forms.BindingSource
    $cloneSource.DataSource = New-DiskRowArrayList -Rows $rowList
    $cloneGrid.DataSource = $cloneSource

    $optionsPanel = New-Object Windows.Forms.GroupBox
    $optionsPanel.Text = 'Clone options'
    $optionsPanel.Location = New-Object Drawing.Point(18, 438)
    $optionsPanel.Size = New-Object Drawing.Size(520, 145)
    $optionsPanel.Anchor = 'Left,Bottom'
    $dialog.Controls.Add($optionsPanel)

    $fullDiskOption = New-Object Windows.Forms.RadioButton
    $fullDiskOption.Text = 'Full disk byte-for-byte clone'
    $fullDiskOption.Location = New-Object Drawing.Point(16, 25)
    $fullDiskOption.Size = New-Object Drawing.Size(360, 24)
    $fullDiskOption.Checked = $true
    $optionsPanel.Controls.Add($fullDiskOption)

    $usedSpaceOption = New-Object Windows.Forms.RadioButton
    $usedSpaceOption.Text = 'Used-space data copy'
    $usedSpaceOption.Location = New-Object Drawing.Point(16, 52)
    $usedSpaceOption.Size = New-Object Drawing.Size(360, 24)
    $optionsPanel.Controls.Add($usedSpaceOption)

    $bootableOption = New-Object Windows.Forms.RadioButton
    $bootableOption.Text = 'Windows bootable smart clone'
    $bootableOption.Location = New-Object Drawing.Point(16, 79)
    $bootableOption.Size = New-Object Drawing.Size(360, 24)
    $optionsPanel.Controls.Add($bootableOption)

    $offlineOption = New-Object Windows.Forms.CheckBox
    $offlineOption.Text = 'Leave destination disks offline after clone/copy'
    $offlineOption.Location = New-Object Drawing.Point(16, 106)
    $offlineOption.Size = New-Object Drawing.Size(360, 24)
    $offlineOption.Checked = $true
    $offlineOption.Enabled = $false
    $optionsPanel.Controls.Add($offlineOption)

    $summary = New-Object Windows.Forms.Label
    $summary.Text = Get-CloneEstimateText -SourceRows @() -DestinationRows @()
    $summary.Location = New-Object Drawing.Point(560, 442)
    $summary.Size = New-Object Drawing.Size(520, 116)
    $summary.Anchor = 'Left,Right,Bottom'
    $dialog.Controls.Add($summary)

    $startButton = New-Object Windows.Forms.Button
    $startButton.Text = 'Start clone'
    $startButton.Font = New-Object Drawing.Font('Segoe UI', 9, [Drawing.FontStyle]::Bold)
    $startButton.BackColor = [Drawing.Color]::DarkSlateBlue
    $startButton.ForeColor = [Drawing.Color]::White
    $startButton.Location = New-Object Drawing.Point(812, 568)
    $startButton.Size = New-Object Drawing.Size(130, 36)
    $startButton.Anchor = 'Right,Bottom'
    $dialog.Controls.Add($startButton)

    $cancelButton = New-Object Windows.Forms.Button
    $cancelButton.Text = 'Cancel'
    $cancelButton.Location = New-Object Drawing.Point(952, 568)
    $cancelButton.Size = New-Object Drawing.Size(90, 36)
    $cancelButton.Anchor = 'Right,Bottom'
    $cancelButton.DialogResult = [Windows.Forms.DialogResult]::Cancel
    $dialog.Controls.Add($cancelButton)
    $dialog.CancelButton = $cancelButton

    $selectionResult = @{ Value = $null }

    $updateSummary = {
        $sourceRows = @($cloneSource.DataSource | Where-Object { $_.CloneSource })
        $targetRows = @($cloneSource.DataSource | Where-Object { $_.CloneTarget })
        $cloneMode = if ($usedSpaceOption.Checked) { 'Used-space data copy' } elseif ($bootableOption.Checked) { 'Windows bootable smart clone' } else { 'Full disk byte-for-byte' }
        $summary.Text = Get-CloneEstimateText -SourceRows $sourceRows -DestinationRows $targetRows -CloneMode $cloneMode
    }

    $fullDiskOption.Add_CheckedChanged({ & $updateSummary })
    $usedSpaceOption.Add_CheckedChanged({ & $updateSummary })
    $bootableOption.Add_CheckedChanged({ & $updateSummary })

    $cloneGrid.add_CellFormatting({
        param($sender, $eventArgs)

        if ($eventArgs.RowIndex -lt 0) { return }
        if ($eventArgs.ColumnIndex -gt 0) { return }
        $row = $sender.Rows[$eventArgs.RowIndex].DataBoundItem
        if (-not $row) { return }

        if ($row.IsSystem -or $row.IsBoot) {
            $sender.Rows[$eventArgs.RowIndex].DefaultCellStyle.BackColor = [Drawing.Color]::MistyRose
        } elseif ($row.LockReason -match 'BASELINE') {
            $sender.Rows[$eventArgs.RowIndex].DefaultCellStyle.BackColor = [Drawing.Color]::LemonChiffon
        } elseif ($row.IsUsb) {
            $sender.Rows[$eventArgs.RowIndex].DefaultCellStyle.BackColor = [Drawing.Color]::Honeydew
        } else {
            $sender.Rows[$eventArgs.RowIndex].DefaultCellStyle.BackColor = [Drawing.Color]::White
        }
    })

    $cloneGrid.add_CellValueChanged({
        param($sender, $eventArgs)

        if ($eventArgs.RowIndex -lt 0 -or $eventArgs.ColumnIndex -lt 0) { return }
        $columnName = $sender.Columns[$eventArgs.ColumnIndex].Name
        $row = $sender.Rows[$eventArgs.RowIndex].DataBoundItem
        if (-not $row) { return }

        if ($columnName -eq 'CloneSource') {
            if ($row.CloneSource) {
                foreach ($otherRow in @($cloneSource.DataSource)) {
                    if ([int]$otherRow.Number -ne [int]$row.Number) {
                        $otherRow.CloneSource = $false
                    }
                }
                $row.CloneTarget = $false
                $cloneSource.ResetBindings($false)
            }
        } elseif ($columnName -eq 'CloneTarget') {
            if ($row.CloneTarget) {
                $row.CloneSource = $false
                $cloneSource.ResetBindings($false)
            }
        }

        & $updateSummary
    })

    $cloneGrid.add_CurrentCellDirtyStateChanged({
        param($sender, $eventArgs)
        if ($sender.IsCurrentCellDirty) {
            $sender.CommitEdit([Windows.Forms.DataGridViewDataErrorContexts]::Commit) | Out-Null
        }
    })

    $cloneGrid.add_DataError({
        param($sender, $eventArgs)
        $eventArgs.ThrowException = $false
    })

    $startButton.Add_Click({
        $cloneGrid.EndEdit()
        $sourceRows = @($cloneSource.DataSource | Where-Object { $_.CloneSource })
        $targetRows = @($cloneSource.DataSource | Where-Object { $_.CloneTarget })

        if ($sourceRows.Count -ne 1) {
            [Windows.Forms.MessageBox]::Show('Select exactly one clone source disk.', 'Clone drive', 'OK', 'Information') | Out-Null
            return
        }

        if ($targetRows.Count -eq 0) {
            [Windows.Forms.MessageBox]::Show('Select one or more clone destination disks.', 'Clone drive', 'OK', 'Information') | Out-Null
            return
        }

        $selectionResult.Value = [pscustomobject]@{
            SourceRow = $sourceRows[0]
            DestinationRows = @($targetRows)
            CloneMode = if ($usedSpaceOption.Checked) { 'Used-space data copy' } elseif ($bootableOption.Checked) { 'Windows bootable smart clone' } else { 'Full disk byte-for-byte' }
        }
        $dialog.DialogResult = [Windows.Forms.DialogResult]::OK
        $dialog.Close()
    })

    [void]$dialog.ShowDialog()
    return $selectionResult.Value
}

function Assert-NotCanceled {
    param([hashtable]$CancellationToken)

    if ($CancellationToken -and $CancellationToken.ContainsKey('CancelRequested') -and $CancellationToken.CancelRequested) {
        throw 'Operation canceled by user. The current disk may be partially wiped or partially formatted.'
    }

    if ($CancellationToken -and $CancellationToken.ContainsKey('CancelPath')) {
        $cancelPath = [string]$CancellationToken.CancelPath
        if (-not [string]::IsNullOrWhiteSpace($cancelPath) -and (Test-Path -LiteralPath $cancelPath)) {
            throw 'Operation canceled by user. The current disk may be partially wiped or partially formatted.'
        }
    }
}

function Update-StorageView {
    try {
        Update-HostStorageCache -ErrorAction SilentlyContinue
    } catch {
        # Older Windows builds may not expose this reliably. A short sleep still helps.
    }
    Start-Sleep -Milliseconds 500
}

function Test-IsTransientDiskWriteException {
    param([System.Exception]$Exception)

    if (-not $Exception) { return $false }

    $message = [string]$Exception.Message
    if ($message -match 'semaphore timeout|timeout period has expired|device is not ready|I/O device error|request could not be performed') {
        return $true
    }

    $hresult = $Exception.HResult
    return ($hresult -in @(
        -2147024775 # 0x80070079 ERROR_SEM_TIMEOUT
        -2147023779 # 0x8007045D ERROR_IO_DEVICE
        -2147024875 # 0x80070015 ERROR_NOT_READY
    ))
}

function Open-PhysicalDiskWriteStream {
    param(
        [string]$DiskPath,
        [UInt64]$OffsetBytes = 0
    )

    $stream = [System.IO.File]::Open($DiskPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
    if ($OffsetBytes -gt 0) {
        [void]$stream.Seek([Int64]$OffsetBytes, [System.IO.SeekOrigin]::Begin)
    }
    return $stream
}

function Invoke-DiskHardwareRescan {
    param([scriptblock]$StatusCallback = $null)

    if ($StatusCallback) {
        $StatusCallback.Invoke('Scanning Plug and Play hardware for newly attached disks...')
    }
    Write-Log 'Starting disk hardware refresh: pnputil scan and storage cache refresh.'

    $pnputil = Get-Command 'pnputil.exe' -ErrorAction SilentlyContinue
    if ($pnputil) {
        try {
            $process = Start-Process -FilePath $pnputil.Source -ArgumentList @('/scan-devices') -Wait -PassThru -WindowStyle Hidden
            Write-Log "pnputil /scan-devices exit code: $($process.ExitCode)"
        } catch {
            Write-Log "WARN: pnputil /scan-devices failed: $($_.Exception.Message)"
        }
    } else {
        Write-Log 'WARN: pnputil.exe was not found; skipping Plug and Play scan.'
    }

    if ($StatusCallback) {
        $StatusCallback.Invoke('Refreshing Windows storage cache...')
    }
    try {
        Update-HostStorageCache -ErrorAction SilentlyContinue
    } catch {
        Write-Log "WARN: Update-HostStorageCache failed during refresh: $($_.Exception.Message)"
    }

    try {
        Update-StorageProviderCache -DiscoveryLevel Full -ErrorAction SilentlyContinue
    } catch {
        Write-Log "WARN: Update-StorageProviderCache failed during refresh: $($_.Exception.Message)"
    }

    Start-Sleep -Seconds 2
    try {
        Update-HostStorageCache -ErrorAction SilentlyContinue
    } catch {
        # Best-effort second pass after PnP settles.
    }
}

function Wait-ForDiskPartitionStyle {
    param(
        [int]$DiskNumber,
        [string[]]$ExpectedStyles,
        [int]$TimeoutSeconds = 30,
        [scriptblock]$ProgressCallback,
        [hashtable]$CancellationToken,
        [string]$WaitingMessage = 'Waiting for Windows storage state to refresh.'
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        Assert-NotCanceled -CancellationToken $CancellationToken
        Update-StorageView
        $disk = Get-Disk -Number $DiskNumber -ErrorAction Stop
        $style = [string](Get-ObjectPropertyValue -InputObject $disk -Name 'PartitionStyle' -Default 'Unknown')

        if ($ExpectedStyles -contains $style) {
            return $disk
        }

        if ($ProgressCallback) {
            $ProgressCallback.Invoke("Disk $DiskNumber - waiting", 25, "$WaitingMessage Current partition style: $style. Last check: $(Get-Date -Format 'HH:mm:ss').")
        }
    } while ((Get-Date) -lt $deadline)

    throw "Timed out waiting for disk $DiskNumber partition style to become $($ExpectedStyles -join '/')."
}

function Get-DiskPartitionStyleText {
    param([int]$DiskNumber)

    try {
        $disk = Get-Disk -Number $DiskNumber -ErrorAction Stop
        return [string](Get-ObjectPropertyValue -InputObject $disk -Name 'PartitionStyle' -Default 'Unknown')
    } catch {
        return 'Unknown'
    }
}

function Invoke-PhysicalDiskOverwrite {
    param(
        [int]$DiskNumber,
        [UInt64]$DiskSizeBytes,
        [object[]]$Passes,
        [scriptblock]$ProgressCallback,
        [hashtable]$CancellationToken
    )

    $diskPath = "\\.\PhysicalDrive$DiskNumber"
    $bufferSize = 4MB
    $minimumRetryBufferSize = 512KB
    $maxWriteRetries = 8
    $random = [System.Security.Cryptography.RandomNumberGenerator]::Create()

    $disk = Get-Disk -Number $DiskNumber
    if ($disk.IsBoot -or $disk.IsSystem) {
        throw "Disk $DiskNumber is a boot/system disk and cannot be wiped."
    }

    Set-Disk -Number $DiskNumber -IsReadOnly $false -ErrorAction Stop
    Set-Disk -Number $DiskNumber -IsOffline $true -ErrorAction Stop

    try {
        $passCount = @($Passes).Count
        $passIndex = 0
        foreach ($pass in $Passes) {
            $passIndex++
            Assert-NotCanceled -CancellationToken $CancellationToken
            $ProgressCallback.Invoke("Disk $DiskNumber - $($pass.Name)", (($passIndex - 1) * 100.0 / [Math]::Max(1, $passCount)), "Pass $passIndex of $passCount starting. Disk size: $(Get-DiskSizeText -Bytes $DiskSizeBytes).")
            $stream = Open-PhysicalDiskWriteStream -DiskPath $diskPath
            try {
                $buffer = New-Object byte[] $bufferSize
                if ($pass.Type -eq 'Byte') {
                    for ($i = 0; $i -lt $buffer.Length; $i++) {
                        $buffer[$i] = [byte]$pass.Value
                    }
                }

                [UInt64]$written = 0
                $passStart = Get-Date
                $currentBufferSize = $bufferSize
                while ($written -lt $DiskSizeBytes) {
                    Assert-NotCanceled -CancellationToken $CancellationToken
                    $remaining = $DiskSizeBytes - $written
                    $writeLength = [int][Math]::Min([UInt64]$currentBufferSize, $remaining)

                    if ($pass.Type -eq 'Random') {
                        $random.GetBytes($buffer)
                    }

                    $writeSucceeded = $false
                    $writeAttempt = 0
                    while (-not $writeSucceeded) {
                        Assert-NotCanceled -CancellationToken $CancellationToken
                        try {
                            $stream.Write($buffer, 0, $writeLength)
                            $writeSucceeded = $true
                        } catch {
                            $writeAttempt++
                            $exception = $_.Exception
                            if (-not (Test-IsTransientDiskWriteException -Exception $exception) -or $writeAttempt -gt $maxWriteRetries) {
                                throw "Disk $DiskNumber write failed at $(Get-DiskSizeText -Bytes $written) after $writeAttempt attempt(s): $($exception.Message)"
                            }

                            $currentBufferSize = [int][Math]::Max($minimumRetryBufferSize, [int]($currentBufferSize / 2))
                            $writeLength = [int][Math]::Min([UInt64]$currentBufferSize, $remaining)
                            $delaySeconds = [Math]::Min(30, 2 * $writeAttempt)
                            Write-Log "WARN: Disk $DiskNumber transient write failure at $(Get-DiskSizeText -Bytes $written). Attempt $writeAttempt/$maxWriteRetries. Retrying in ${delaySeconds}s with chunk $(Get-DiskSizeText -Bytes ([UInt64]$currentBufferSize)). Error: $($exception.Message)"
                            $ProgressCallback.Invoke(
                                "Disk $DiskNumber - retrying write",
                                [Math]::Min(99.9, (((($passIndex - 1) * [double]$DiskSizeBytes) + [double]$written) * 100.0 / ([double]$DiskSizeBytes * [Math]::Max(1, $passCount)))),
                                "Transient disk write timeout at $(Get-DiskSizeText -Bytes $written). Retrying attempt $writeAttempt of $maxWriteRetries in ${delaySeconds}s with smaller chunks. If this repeats, try fewer parallel wipes or a different dock/cable/controller."
                            )
                            Start-Sleep -Seconds $delaySeconds
                            try {
                                if ($stream) { $stream.Dispose() }
                            } catch {
                            }
                            $stream = Open-PhysicalDiskWriteStream -DiskPath $diskPath -OffsetBytes $written
                        }
                    }
                    $written += [UInt64]$writeLength

                    if ($DiskSizeBytes -gt 0) {
                        $passPercent = [Math]::Min(100.0, (($written * 100.0) / $DiskSizeBytes))
                        $overallPercent = [Math]::Min(100.0, (((($passIndex - 1) * [double]$DiskSizeBytes) + [double]$written) * 100.0 / ([double]$DiskSizeBytes * [Math]::Max(1, $passCount))))
                        $elapsedSeconds = [Math]::Max(0.1, ((Get-Date) - $passStart).TotalSeconds)
                        $bytesPerSecond = [double]$written / $elapsedSeconds
                        $remainingSeconds = 0
                        if ($bytesPerSecond -gt 0) {
                            $remainingSeconds = ([double]($DiskSizeBytes - $written) / $bytesPerSecond)
                        }

                        $detail = 'Pass {0}/{1} | Pass progress {2:N2}% | Overall {3:N2}% | {4} of {5} | {6} | ETA {7} | Last update {8}' -f `
                            $passIndex,
                            $passCount,
                            $passPercent,
                            $overallPercent,
                            (Get-DiskSizeText -Bytes $written),
                            (Get-DiskSizeText -Bytes $DiskSizeBytes),
                            (Format-Throughput -BytesPerSecond $bytesPerSecond),
                            (Format-DurationEstimate -Seconds $remainingSeconds),
                            (Get-Date -Format 'HH:mm:ss')
                        $ProgressCallback.Invoke("Disk $DiskNumber - $($pass.Name)", $overallPercent, $detail)
                    }
                    Assert-NotCanceled -CancellationToken $CancellationToken
                }
                $stream.Flush()
            } finally {
                $stream.Dispose()
            }
        }
    } finally {
        if ($random) {
            $random.Dispose()
        }
        Set-Disk -Number $DiskNumber -IsOffline $false -ErrorAction SilentlyContinue
    }
}

function Invoke-PhysicalDiskClone {
    param(
        [object]$SourceRow,
        [object[]]$DestinationRows,
        [scriptblock]$ProgressCallback,
        [hashtable]$CancellationToken
    )

    $sourceDiskNumber = [int]$SourceRow.Number
    [UInt64]$sourceSizeBytes = [UInt64]$SourceRow.SizeBytes
    $destinationRowsList = @($DestinationRows)
    if ($destinationRowsList.Count -eq 0) {
        throw 'Select at least one clone destination disk.'
    }

    $sourceDisk = Get-Disk -Number $sourceDiskNumber -ErrorAction Stop
    if ($sourceDisk.IsBoot -or $sourceDisk.IsSystem) {
        throw "Disk $sourceDiskNumber is a boot/system disk and cannot be used as a clone source."
    }

    foreach ($destinationRow in $destinationRowsList) {
        $destinationDiskNumber = [int]$destinationRow.Number
        if ($destinationDiskNumber -eq $sourceDiskNumber) {
            throw 'The clone source disk cannot also be a destination disk.'
        }

        $destinationDisk = Get-Disk -Number $destinationDiskNumber -ErrorAction Stop
        if ($destinationDisk.IsBoot -or $destinationDisk.IsSystem) {
            throw "Disk $destinationDiskNumber is a boot/system disk and cannot be overwritten."
        }

        [UInt64]$destinationSizeBytes = [UInt64](Get-ObjectPropertyValue -InputObject $destinationDisk -Name 'Size' -Default 0)
        if ($destinationSizeBytes -lt $sourceSizeBytes) {
            throw "Disk $destinationDiskNumber is smaller than source disk $sourceDiskNumber. Destination: $(Get-DiskSizeText -Bytes $destinationSizeBytes); source: $(Get-DiskSizeText -Bytes $sourceSizeBytes)."
        }
    }

    $sourcePath = "\\.\PhysicalDrive$sourceDiskNumber"
    $destinationStreams = New-Object System.Collections.Generic.List[object]
    $bufferSize = 4MB
    $sourceWasOffline = [bool](Get-ObjectPropertyValue -InputObject $sourceDisk -Name 'IsOffline' -Default $false)
    $sourceStream = $null

    try {
        Assert-NotCanceled -CancellationToken $CancellationToken
        Set-Disk -Number $sourceDiskNumber -IsOffline $true -ErrorAction Stop

        foreach ($destinationRow in $destinationRowsList) {
            $destinationDiskNumber = [int]$destinationRow.Number
            Assert-NotCanceled -CancellationToken $CancellationToken
            Set-Disk -Number $destinationDiskNumber -IsReadOnly $false -ErrorAction Stop
            Set-Disk -Number $destinationDiskNumber -IsOffline $true -ErrorAction Stop
            $destinationPath = "\\.\PhysicalDrive$destinationDiskNumber"
            $stream = [System.IO.File]::Open($destinationPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
            $destinationStreams.Add([pscustomobject]@{
                DiskNumber = $destinationDiskNumber
                Stream = $stream
            })
        }

        $sourceStream = [System.IO.File]::Open($sourcePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $buffer = New-Object byte[] $bufferSize
            [UInt64]$copied = 0
            $startedAt = Get-Date
            $destinationText = (($destinationRowsList | ForEach-Object { "D$($_.Number)" }) -join ', ')
            $ProgressCallback.Invoke("Clone D$sourceDiskNumber to $destinationText", 0, "Starting byte-for-byte clone from disk $sourceDiskNumber to $destinationText. Source size: $(Get-DiskSizeText -Bytes $sourceSizeBytes).")

            while ($copied -lt $sourceSizeBytes) {
                Assert-NotCanceled -CancellationToken $CancellationToken
                $remaining = $sourceSizeBytes - $copied
                $readLength = [int][Math]::Min([UInt64]$bufferSize, $remaining)
                $bytesRead = $sourceStream.Read($buffer, 0, $readLength)
                if ($bytesRead -le 0) {
                    throw "Unexpected end of source disk $sourceDiskNumber after copying $(Get-DiskSizeText -Bytes $copied)."
                }

                foreach ($destinationInfo in $destinationStreams) {
                    $destinationInfo.Stream.Write($buffer, 0, $bytesRead)
                }

                $copied += [UInt64]$bytesRead
                if ($sourceSizeBytes -gt 0) {
                    $percent = [Math]::Min(100.0, (($copied * 100.0) / $sourceSizeBytes))
                    $elapsedSeconds = [Math]::Max(0.1, ((Get-Date) - $startedAt).TotalSeconds)
                    $bytesPerSecond = [double]$copied / $elapsedSeconds
                    $remainingSeconds = 0
                    if ($bytesPerSecond -gt 0) {
                        $remainingSeconds = ([double]($sourceSizeBytes - $copied) / $bytesPerSecond)
                    }

                    $detail = 'Clone progress {0:N2}% | {1} of {2} | {3} | ETA {4} | Last update {5}' -f `
                        $percent,
                        (Get-DiskSizeText -Bytes $copied),
                        (Get-DiskSizeText -Bytes $sourceSizeBytes),
                        (Format-Throughput -BytesPerSecond $bytesPerSecond),
                        (Format-DurationEstimate -Seconds $remainingSeconds),
                        (Get-Date -Format 'HH:mm:ss')
                    $ProgressCallback.Invoke("Cloning disk $sourceDiskNumber", $percent, $detail)
                }
            }

            foreach ($destinationInfo in $destinationStreams) {
                $destinationInfo.Stream.Flush()
            }

            $ProgressCallback.Invoke("Clone complete", 100, "Copied $(Get-DiskSizeText -Bytes $sourceSizeBytes) from disk $sourceDiskNumber to $destinationText. Destination disks remain offline to avoid duplicate-signature conflicts.")
        } finally {
            if ($sourceStream) {
                $sourceStream.Dispose()
            }
        }
    } finally {
        foreach ($destinationInfo in $destinationStreams) {
            try { $destinationInfo.Stream.Dispose() } catch { }
        }

        if (-not $sourceWasOffline) {
            Set-Disk -Number $sourceDiskNumber -IsOffline $false -ErrorAction SilentlyContinue
        }
    }
}

function Get-CloneSourceVolumes {
    param([int]$DiskNumber)

    $volumes = New-Object System.Collections.Generic.List[object]
    $partitions = @(Get-Partition -DiskNumber $DiskNumber -ErrorAction Stop | Where-Object { $_.DriveLetter })
    foreach ($partition in $partitions) {
        $driveLetter = [string]$partition.DriveLetter
        if ([string]::IsNullOrWhiteSpace($driveLetter)) { continue }

        $volume = Get-Volume -DriveLetter $driveLetter -ErrorAction SilentlyContinue
        [UInt64]$size = [UInt64](Get-ObjectPropertyValue -InputObject $volume -Name 'Size' -Default 0)
        [UInt64]$remaining = [UInt64](Get-ObjectPropertyValue -InputObject $volume -Name 'SizeRemaining' -Default 0)
        [UInt64]$used = 0
        if ($size -gt 0 -and $remaining -le $size) {
            $used = $size - $remaining
        }

        $volumes.Add([pscustomobject]@{
            DriveLetter = $driveLetter
            SourcePath = "${driveLetter}:\"
            Label = [string](Get-ObjectPropertyValue -InputObject $volume -Name 'FileSystemLabel' -Default '')
            FileSystem = [string](Get-ObjectPropertyValue -InputObject $volume -Name 'FileSystem' -Default '')
            SizeBytes = $size
            UsedBytes = $used
        })
    }

    return $volumes
}

function Invoke-RobocopyDataCopy {
    param(
        [string]$SourcePath,
        [string]$DestinationPath
    )

    if (-not (Test-Path -LiteralPath $DestinationPath)) {
        New-Item -Path $DestinationPath -ItemType Directory -Force | Out-Null
    }

    $logPath = Join-Path $env:TEMP ("MassWipe-robocopy-{0}.log" -f ([guid]::NewGuid().ToString('N')))
    $arguments = @(
        $SourcePath
        $DestinationPath
        '/E'
        '/COPY:DAT'
        '/DCOPY:DAT'
        '/XJ'
        '/R:1'
        '/W:1'
        '/MT:16'
        '/NP'
        "/LOG:$logPath"
    )

    try {
        & robocopy.exe @arguments | Out-Null
        $exitCode = $LASTEXITCODE
        if ($exitCode -gt 7) {
            $tail = ''
            if (Test-Path -LiteralPath $logPath) {
                $tail = ((Get-Content -Path $logPath -Tail 25 -ErrorAction SilentlyContinue) -join [Environment]::NewLine)
            }
            throw "Robocopy failed with exit code $exitCode copying $SourcePath to $DestinationPath.$([Environment]::NewLine)$tail"
        }
    } finally {
        Remove-Item -LiteralPath $logPath -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-RobocopyWindowsCopy {
    param(
        [string]$SourcePath,
        [string]$DestinationPath
    )

    if (-not (Test-Path -LiteralPath $DestinationPath)) {
        New-Item -Path $DestinationPath -ItemType Directory -Force | Out-Null
    }

    $logPath = Join-Path $env:TEMP ("MassWipe-robocopy-windows-{0}.log" -f ([guid]::NewGuid().ToString('N')))
    $arguments = @(
        $SourcePath
        $DestinationPath
        '/E'
        '/B'
        '/COPYALL'
        '/DCOPY:DAT'
        '/XJ'
        '/R:1'
        '/W:1'
        '/MT:16'
        '/NP'
        '/XF'
        'pagefile.sys'
        'hiberfil.sys'
        'swapfile.sys'
        '/XD'
        'System Volume Information'
        '$RECYCLE.BIN'
        "/LOG:$logPath"
    )

    try {
        & robocopy.exe @arguments | Out-Null
        $exitCode = $LASTEXITCODE
        if ($exitCode -gt 7) {
            $tail = ''
            if (Test-Path -LiteralPath $logPath) {
                $tail = ((Get-Content -Path $logPath -Tail 25 -ErrorAction SilentlyContinue) -join [Environment]::NewLine)
            }
            throw "Robocopy Windows copy failed with exit code $exitCode copying $SourcePath to $DestinationPath.$([Environment]::NewLine)$tail"
        }
    } finally {
        Remove-Item -LiteralPath $logPath -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-UsedSpaceDiskClone {
    param(
        [object]$SourceRow,
        [object[]]$DestinationRows,
        [scriptblock]$ProgressCallback,
        [hashtable]$CancellationToken
    )

    $sourceDiskNumber = [int]$SourceRow.Number
    $destinationRowsList = @($DestinationRows)
    if ($destinationRowsList.Count -eq 0) {
        throw 'Select at least one clone destination disk.'
    }

    $sourceDisk = Get-Disk -Number $sourceDiskNumber -ErrorAction Stop
    if ($sourceDisk.IsBoot -or $sourceDisk.IsSystem) {
        throw "Disk $sourceDiskNumber is a boot/system disk and cannot be used as a used-space copy source."
    }

    $sourceVolumes = @(Get-CloneSourceVolumes -DiskNumber $sourceDiskNumber)
    if ($sourceVolumes.Count -eq 0) {
        throw "Disk $sourceDiskNumber does not have any mounted drive-letter volumes to copy. Use full disk byte-for-byte clone instead."
    }

    [UInt64]$totalUsedBytes = 0
    foreach ($sourceVolume in $sourceVolumes) {
        $totalUsedBytes += [UInt64]$sourceVolume.UsedBytes
    }

    $requiredBytes = [Math]::Max([double]1GB, [double]$totalUsedBytes * 1.05)
    foreach ($destinationRow in $destinationRowsList) {
        $destinationDiskNumber = [int]$destinationRow.Number
        if ($destinationDiskNumber -eq $sourceDiskNumber) {
            throw 'The clone source disk cannot also be a destination disk.'
        }

        $destinationDisk = Get-Disk -Number $destinationDiskNumber -ErrorAction Stop
        if ($destinationDisk.IsBoot -or $destinationDisk.IsSystem) {
            throw "Disk $destinationDiskNumber is a boot/system disk and cannot be overwritten."
        }

        [UInt64]$destinationSizeBytes = [UInt64](Get-ObjectPropertyValue -InputObject $destinationDisk -Name 'Size' -Default 0)
        if ([double]$destinationSizeBytes -lt $requiredBytes) {
            throw "Disk $destinationDiskNumber is too small for the used-space data copy. Destination: $(Get-DiskSizeText -Bytes $destinationSizeBytes); used source data: $(Get-DiskSizeText -Bytes $totalUsedBytes)."
        }
    }

    $destinationText = (($destinationRowsList | ForEach-Object { "D$($_.Number)" }) -join ', ')
    $ProgressCallback.Invoke("Copy data D$sourceDiskNumber to $destinationText", 0, "Starting used-space data copy from disk $sourceDiskNumber to $destinationText. Source used data: $(Get-DiskSizeText -Bytes $totalUsedBytes).")

    foreach ($destinationRow in $destinationRowsList) {
        Assert-NotCanceled -CancellationToken $CancellationToken
        $destinationDiskNumber = [int]$destinationRow.Number
        $ProgressCallback.Invoke("Preparing destination disk $destinationDiskNumber", 5, "Clearing and formatting destination disk $destinationDiskNumber for used-space data copy.")

        try {
            Set-Disk -Number $destinationDiskNumber -IsReadOnly $false -ErrorAction Stop
            Set-Disk -Number $destinationDiskNumber -IsOffline $false -ErrorAction Stop
            Clear-Disk -Number $destinationDiskNumber -RemoveData -RemoveOEM -Confirm:$false -ErrorAction Stop
            Update-StorageView
            Initialize-Disk -Number $destinationDiskNumber -PartitionStyle GPT -ErrorAction Stop
            Update-StorageView
            $partition = New-Partition -DiskNumber $destinationDiskNumber -UseMaximumSize -AssignDriveLetter -ErrorAction Stop
            $volume = Format-Volume -Partition $partition -FileSystem NTFS -NewFileSystemLabel 'CLONED' -Confirm:$false -Force -ErrorAction Stop
            $destinationDrive = [string](Get-ObjectPropertyValue -InputObject $volume -Name 'DriveLetter' -Default '')
            if ([string]::IsNullOrWhiteSpace($destinationDrive)) {
                $partition = Get-Partition -DiskNumber $destinationDiskNumber -ErrorAction Stop | Where-Object { $_.DriveLetter } | Select-Object -First 1
                $destinationDrive = [string](Get-ObjectPropertyValue -InputObject $partition -Name 'DriveLetter' -Default '')
            }
            if ([string]::IsNullOrWhiteSpace($destinationDrive)) {
                throw "Destination disk $destinationDiskNumber did not receive a drive letter."
            }

            $destinationRoot = "${destinationDrive}:\"
            [UInt64]$copiedUsedBytes = 0
            $volumeIndex = 0
            foreach ($sourceVolume in $sourceVolumes) {
                Assert-NotCanceled -CancellationToken $CancellationToken
                $volumeIndex++
                $sourcePath = [string]$sourceVolume.SourcePath
                $targetPath = $destinationRoot
                if ($sourceVolumes.Count -gt 1) {
                    $targetPath = Join-Path $destinationRoot ("SourceVolume-{0}" -f $sourceVolume.DriveLetter)
                }

                $percent = 10.0
                if ($totalUsedBytes -gt 0) {
                    $percent = 10.0 + ([Math]::Min(80.0, ([double]$copiedUsedBytes * 80.0 / [double]$totalUsedBytes))
                    )
                }
                $ProgressCallback.Invoke("Copying disk $sourceDiskNumber data", $percent, "Copying $sourcePath to disk $destinationDiskNumber ($targetPath). Volume $volumeIndex of $($sourceVolumes.Count).")
                Invoke-RobocopyDataCopy -SourcePath $sourcePath -DestinationPath $targetPath
                $copiedUsedBytes += [UInt64]$sourceVolume.UsedBytes
            }

            $ProgressCallback.Invoke("Used-space copy complete", 100, "Copied mounted source volume data from disk $sourceDiskNumber to destination disk $destinationDiskNumber. Destination disk remains offline.")
        } finally {
            Set-Disk -Number $destinationDiskNumber -IsOffline $true -ErrorAction SilentlyContinue
        }
    }
}

function Get-WindowsCloneSourceVolume {
    param([int]$DiskNumber)

    $sourceVolumes = @(Get-CloneSourceVolumes -DiskNumber $DiskNumber)
    foreach ($sourceVolume in $sourceVolumes) {
        $windowsHive = Join-Path ([string]$sourceVolume.SourcePath) 'Windows\System32\Config\SYSTEM'
        try {
            if (Test-Path -LiteralPath $windowsHive -ErrorAction Stop) {
                return $sourceVolume
            }
        } catch {
            # The running OS hive can deny access. Attached client Windows volumes usually allow this probe.
        }
    }

    return $null
}

function Invoke-BcdBootRepair {
    param(
        [string]$WindowsPath,
        [string]$SystemPath
    )

    $bcdboot = Get-Command 'bcdboot.exe' -ErrorAction SilentlyContinue
    if (-not $bcdboot) {
        throw 'bcdboot.exe was not found. Windows bootable smart clone requires bcdboot.'
    }

    & $bcdboot.Source $WindowsPath /s $SystemPath /f UEFI | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "bcdboot failed with exit code $LASTEXITCODE while rebuilding boot files for $WindowsPath."
    }
}

function Invoke-WindowsBootableSmartClone {
    param(
        [object]$SourceRow,
        [object[]]$DestinationRows,
        [scriptblock]$ProgressCallback,
        [hashtable]$CancellationToken
    )

    $sourceDiskNumber = [int]$SourceRow.Number
    $destinationRowsList = @($DestinationRows)
    if ($destinationRowsList.Count -eq 0) {
        throw 'Select at least one clone destination disk.'
    }

    $sourceDisk = Get-Disk -Number $sourceDiskNumber -ErrorAction Stop
    if ($sourceDisk.IsBoot -or $sourceDisk.IsSystem) {
        throw "Disk $sourceDiskNumber is the running boot/system disk. Windows bootable smart clone only supports attached offline/client Windows disks."
    }

    $partitionStyle = [string](Get-ObjectPropertyValue -InputObject $sourceDisk -Name 'PartitionStyle' -Default '')
    if ($partitionStyle -ne 'GPT') {
        throw "Windows bootable smart clone currently supports GPT/UEFI Windows source disks only. Source disk $sourceDiskNumber reports partition style $partitionStyle."
    }

    $sourceWindowsVolume = Get-WindowsCloneSourceVolume -DiskNumber $sourceDiskNumber
    if (-not $sourceWindowsVolume) {
        throw "Disk $sourceDiskNumber does not have a mounted Windows volume with Windows\System32\Config\SYSTEM. Assign a drive letter to the Windows partition or use full disk byte-for-byte clone."
    }

    [UInt64]$sourceUsedBytes = [UInt64](Get-ObjectPropertyValue -InputObject $sourceWindowsVolume -Name 'UsedBytes' -Default 0)
    [UInt64]$requiredBytes = [UInt64][Math]::Max([double]20GB, [double]$sourceUsedBytes * 1.10)
    foreach ($destinationRow in $destinationRowsList) {
        $destinationDiskNumber = [int]$destinationRow.Number
        if ($destinationDiskNumber -eq $sourceDiskNumber) {
            throw 'The clone source disk cannot also be a destination disk.'
        }

        $destinationDisk = Get-Disk -Number $destinationDiskNumber -ErrorAction Stop
        if ($destinationDisk.IsBoot -or $destinationDisk.IsSystem) {
            throw "Disk $destinationDiskNumber is a boot/system disk and cannot be overwritten."
        }

        [UInt64]$destinationSizeBytes = [UInt64](Get-ObjectPropertyValue -InputObject $destinationDisk -Name 'Size' -Default 0)
        if ($destinationSizeBytes -lt $requiredBytes) {
            throw "Disk $destinationDiskNumber is too small for Windows bootable smart clone. Destination: $(Get-DiskSizeText -Bytes $destinationSizeBytes); estimated required: $(Get-DiskSizeText -Bytes $requiredBytes)."
        }
    }

    $sourcePath = [string]$sourceWindowsVolume.SourcePath
    $destinationText = (($destinationRowsList | ForEach-Object { "D$($_.Number)" }) -join ', ')
    $ProgressCallback.Invoke("Smart clone D$sourceDiskNumber to $destinationText", 0, "Starting Windows bootable smart clone from $sourcePath to $destinationText. This recreates a basic GPT/UEFI boot layout.")

    foreach ($destinationRow in $destinationRowsList) {
        Assert-NotCanceled -CancellationToken $CancellationToken
        $destinationDiskNumber = [int]$destinationRow.Number
        $efiDrive = ''
        $windowsDrive = ''

        try {
            $ProgressCallback.Invoke("Preparing destination disk $destinationDiskNumber", 5, "Clearing destination disk $destinationDiskNumber and creating EFI/MSR/Windows partitions.")
            Set-Disk -Number $destinationDiskNumber -IsReadOnly $false -ErrorAction Stop
            Set-Disk -Number $destinationDiskNumber -IsOffline $false -ErrorAction Stop
            Clear-Disk -Number $destinationDiskNumber -RemoveData -RemoveOEM -Confirm:$false -ErrorAction Stop
            Update-StorageView
            Initialize-Disk -Number $destinationDiskNumber -PartitionStyle GPT -ErrorAction Stop
            Update-StorageView

            $efiPartition = New-Partition -DiskNumber $destinationDiskNumber -Size 260MB -GptType '{C12A7328-F81F-11D2-BA4B-00A0C93EC93B}' -AssignDriveLetter -ErrorAction Stop
            $efiVolume = Format-Volume -Partition $efiPartition -FileSystem FAT32 -NewFileSystemLabel 'SYSTEM' -Confirm:$false -Force -ErrorAction Stop
            $efiDrive = [string](Get-ObjectPropertyValue -InputObject $efiVolume -Name 'DriveLetter' -Default '')
            if ([string]::IsNullOrWhiteSpace($efiDrive)) {
                $efiPartition = Get-Partition -DiskNumber $destinationDiskNumber -ErrorAction Stop | Where-Object { $_.GptType -eq '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' -or $_.GptType -eq '{C12A7328-F81F-11D2-BA4B-00A0C93EC93B}' } | Select-Object -First 1
                $efiDrive = [string](Get-ObjectPropertyValue -InputObject $efiPartition -Name 'DriveLetter' -Default '')
            }
            if ([string]::IsNullOrWhiteSpace($efiDrive)) {
                throw "Destination disk $destinationDiskNumber EFI partition did not receive a drive letter."
            }

            [void](New-Partition -DiskNumber $destinationDiskNumber -Size 16MB -GptType '{E3C9E316-0B5C-4DB8-817D-F92DF00215AE}' -ErrorAction Stop)
            $windowsPartition = New-Partition -DiskNumber $destinationDiskNumber -UseMaximumSize -AssignDriveLetter -ErrorAction Stop
            $windowsVolume = Format-Volume -Partition $windowsPartition -FileSystem NTFS -NewFileSystemLabel 'Windows' -Confirm:$false -Force -ErrorAction Stop
            $windowsDrive = [string](Get-ObjectPropertyValue -InputObject $windowsVolume -Name 'DriveLetter' -Default '')
            if ([string]::IsNullOrWhiteSpace($windowsDrive)) {
                $windowsPartition = Get-Partition -DiskNumber $destinationDiskNumber -ErrorAction Stop | Where-Object { $_.DriveLetter -and $_.Type -ne 'System' } | Select-Object -Last 1
                $windowsDrive = [string](Get-ObjectPropertyValue -InputObject $windowsPartition -Name 'DriveLetter' -Default '')
            }
            if ([string]::IsNullOrWhiteSpace($windowsDrive)) {
                throw "Destination disk $destinationDiskNumber Windows partition did not receive a drive letter."
            }

            $destinationWindowsPath = "${windowsDrive}:\"
            $ProgressCallback.Invoke("Copying Windows volume", 25, "Copying Windows files from $sourcePath to $destinationWindowsPath on disk $destinationDiskNumber.")
            Invoke-RobocopyWindowsCopy -SourcePath $sourcePath -DestinationPath $destinationWindowsPath

            Assert-NotCanceled -CancellationToken $CancellationToken
            $ProgressCallback.Invoke("Rebuilding boot files", 90, "Running bcdboot for destination disk $destinationDiskNumber.")
            Invoke-BcdBootRepair -WindowsPath "${windowsDrive}:\Windows" -SystemPath "${efiDrive}:"

            $ProgressCallback.Invoke("Smart clone complete", 100, "Windows bootable smart clone completed for destination disk $destinationDiskNumber. Destination disk remains offline.")
        } finally {
            Set-Disk -Number $destinationDiskNumber -IsOffline $true -ErrorAction SilentlyContinue
        }
    }
}

function Initialize-And-FormatDisk {
    param(
        [int]$DiskNumber,
        [string]$FileSystem,
        [string]$VolumeLabel,
        [bool]$FullFormat,
        [scriptblock]$ProgressCallback,
        [hashtable]$CancellationToken
    )

    Assert-NotCanceled -CancellationToken $CancellationToken
    $ProgressCallback.Invoke("Disk $DiskNumber - clearing partition table", 0, 'Clearing existing partition metadata.')
    Set-Disk -Number $DiskNumber -IsOffline $false -ErrorAction Stop
    Set-Disk -Number $DiskNumber -IsReadOnly $false -ErrorAction Stop

    $styleBeforeClear = Get-DiskPartitionStyleText -DiskNumber $DiskNumber
    if ($styleBeforeClear -eq 'RAW') {
        Write-Log "Disk $DiskNumber is already RAW before Clear-Disk; skipping clear step."
        $ProgressCallback.Invoke("Disk $DiskNumber - clearing partition table", 10, 'Disk already reports RAW/uninitialized. Continuing to GPT initialization.')
    } else {
        try {
            Clear-Disk -Number $DiskNumber -RemoveData -RemoveOEM -Confirm:$false -ErrorAction Stop
        } catch {
            $styleAfterClearError = Get-DiskPartitionStyleText -DiskNumber $DiskNumber
            if ($styleAfterClearError -eq 'RAW' -or $_.Exception.Message -like '*not been initialized*') {
                Write-Log "WARN: Clear-Disk reported an initialized-state error for disk $DiskNumber, but current style is $styleAfterClearError. Continuing to initialization. Error: $($_.Exception.Message)"
                $ProgressCallback.Invoke("Disk $DiskNumber - clearing partition table", 10, "Disk is already uninitialized or clear completed partially. Continuing. Current style: $styleAfterClearError.")
            } else {
                throw
            }
        }
    }
    Update-StorageView

    Assert-NotCanceled -CancellationToken $CancellationToken
    $ProgressCallback.Invoke("Disk $DiskNumber - initializing GPT", 20, 'Waiting for cleared disk state, then creating a fresh GPT layout.')
    try {
        [void](Wait-ForDiskPartitionStyle -DiskNumber $DiskNumber -ExpectedStyles @('RAW') -TimeoutSeconds 30 -ProgressCallback $ProgressCallback -CancellationToken $CancellationToken -WaitingMessage 'Waiting for the disk to report as RAW after clearing.')
    } catch {
        Write-Log "WARN: Disk $DiskNumber did not report RAW after clear before initialization: $($_.Exception.Message)"
    }

    Assert-NotCanceled -CancellationToken $CancellationToken
    try {
        Initialize-Disk -Number $DiskNumber -PartitionStyle GPT -ErrorAction Stop
    } catch {
        $currentDisk = Get-Disk -Number $DiskNumber -ErrorAction Stop
        $currentStyle = [string](Get-ObjectPropertyValue -InputObject $currentDisk -Name 'PartitionStyle' -Default 'Unknown')
        if ($currentStyle -ne 'GPT') {
            throw
        }
        Write-Log "Disk $DiskNumber already reported GPT after initialize retry path."
    }
    Update-StorageView
    [void](Wait-ForDiskPartitionStyle -DiskNumber $DiskNumber -ExpectedStyles @('GPT') -TimeoutSeconds 30 -ProgressCallback $ProgressCallback -CancellationToken $CancellationToken -WaitingMessage 'Waiting for the disk to report as GPT after initialization.')

    Assert-NotCanceled -CancellationToken $CancellationToken
    $ProgressCallback.Invoke("Disk $DiskNumber - creating partition", 35, 'Creating one partition using the full available disk.')
    $partition = $null
    $lastPartitionError = $null
    for ($attempt = 1; $attempt -le 5 -and -not $partition; $attempt++) {
        Assert-NotCanceled -CancellationToken $CancellationToken
        try {
            Update-StorageView
            $partition = New-Partition -DiskNumber $DiskNumber -UseMaximumSize -AssignDriveLetter -ErrorAction Stop
        } catch {
            $lastPartitionError = $_
            Write-Log "WARN: New-Partition failed for disk $DiskNumber on attempt ${attempt}: $($_.Exception.Message)"
            if ($attempt -lt 5) {
                $ProgressCallback.Invoke("Disk $DiskNumber - creating partition", 35, "Windows has not accepted the new disk layout yet. Retrying partition create ($attempt/5).")
                Start-Sleep -Seconds 2
            }
        }
    }

    if (-not $partition) {
        throw $lastPartitionError
    }

    $formatParams = @{
        Partition = $partition
        FileSystem = $FileSystem
        NewFileSystemLabel = $VolumeLabel
        Confirm = $false
        Force = $true
        ErrorAction = 'Stop'
    }

    if ($FullFormat) {
        $ProgressCallback.Invoke("Disk $DiskNumber - full format", 45, 'Windows full format is running. This stage may not report fine-grained progress.')
        $formatParams['Full'] = $true
    } else {
        $ProgressCallback.Invoke("Disk $DiskNumber - quick format", 75, 'Quick format is running.')
    }

    Assert-NotCanceled -CancellationToken $CancellationToken
    Format-Volume @formatParams | Out-Null
    Assert-NotCanceled -CancellationToken $CancellationToken
    $ProgressCallback.Invoke("Disk $DiskNumber - complete", 100, 'Disk formatting stage completed.')
}

function Invoke-WipePlan {
    param(
        [object[]]$SelectedRows,
        [string]$Method,
        [string]$FileSystem,
        [string]$VolumeLabel,
        [bool]$FormatAfterWipe,
        [scriptblock]$StatusCallback,
        [hashtable]$CancellationToken,
        [scriptblock]$CompletedCallback = $null
    )

    Write-Log "Starting wipe plan. Method=$Method; Disks=$(@($SelectedRows.Number) -join ', ')"
    $passPlan = @(Get-WipePasses -Method $Method)

    foreach ($row in $SelectedRows) {
        Assert-NotCanceled -CancellationToken $CancellationToken
        $diskNumber = [int]$row.Number
        $StatusCallback.Invoke("Starting disk $diskNumber", 0, "Preparing disk $diskNumber.")

        if ($row.IsSystem -or $row.IsBoot) {
            throw "Disk $diskNumber is a system/boot disk. Refusing to continue."
        }

        if ($Method -eq 'Quick format only') {
            Initialize-And-FormatDisk -DiskNumber $diskNumber -FileSystem $FileSystem -VolumeLabel $VolumeLabel -FullFormat:$false -ProgressCallback $StatusCallback -CancellationToken $CancellationToken
        } elseif ($Method -eq 'Full format') {
            Initialize-And-FormatDisk -DiskNumber $diskNumber -FileSystem $FileSystem -VolumeLabel $VolumeLabel -FullFormat:$true -ProgressCallback $StatusCallback -CancellationToken $CancellationToken
        } else {
            Invoke-PhysicalDiskOverwrite -DiskNumber $diskNumber -DiskSizeBytes ([UInt64]$row.SizeBytes) -Passes $passPlan -ProgressCallback $StatusCallback -CancellationToken $CancellationToken
            if ($FormatAfterWipe) {
                Assert-NotCanceled -CancellationToken $CancellationToken
                Initialize-And-FormatDisk -DiskNumber $diskNumber -FileSystem $FileSystem -VolumeLabel $VolumeLabel -FullFormat:$false -ProgressCallback $StatusCallback -CancellationToken $CancellationToken
            }
        }

        Write-Log "Completed disk $diskNumber with method $Method"
        if ($CompletedCallback) {
            $CompletedCallback.Invoke($row, $Method, $FileSystem, $VolumeLabel)
        }
    }
}

function Invoke-WipePlanParallel {
    param(
        [object[]]$SelectedRows,
        [string]$Method,
        [string]$FileSystem,
        [string]$VolumeLabel,
        [bool]$FormatAfterWipe,
        [scriptblock]$StatusCallback,
        [hashtable]$CancellationToken,
        [scriptblock]$CompletedCallback = $null
    )

    $scriptPath = $PSCommandPath
    if ([string]::IsNullOrWhiteSpace($scriptPath)) {
        $scriptPath = $MyInvocation.MyCommand.Path
    }

    Write-Log "Starting parallel wipe plan. Method=$Method; Disks=$(@($SelectedRows.Number) -join ', ')"
    $jobs = New-Object System.Collections.Generic.List[object]
    $percentByDisk = @{}
    $detailByDisk = @{}
    $rowByDisk = @{}
    $cancelPaths = New-Object System.Collections.Generic.List[string]

    foreach ($row in $SelectedRows) {
        $diskNumber = [int]$row.Number
        $rowByDisk[$diskNumber] = $row
        $percentByDisk[$diskNumber] = 0.0
        $detailByDisk[$diskNumber] = ''
        $cancelPath = Join-Path $env:TEMP ("MassWipe-cancel-{0}-{1}.flag" -f $PID, $diskNumber)
        if (Test-Path -LiteralPath $cancelPath) {
            Remove-Item -LiteralPath $cancelPath -Force -ErrorAction SilentlyContinue
        }
        $cancelPaths.Add($cancelPath)

        $rowJson = $row | ConvertTo-Json -Depth 8 -Compress
        $job = Start-Job -Name "MassWipe-Disk-$diskNumber" -ScriptBlock {
            param($WorkerScriptPath, $RowJson, $WorkerMethod, $WorkerFileSystem, $WorkerVolumeLabel, $WorkerFormatAfterWipe, $WorkerCancelPath)

            $env:MASSWIPE_LIBRARY_ONLY = '1'
            . $WorkerScriptPath
            $workerRow = $RowJson | ConvertFrom-Json
            $workerDiskNumber = [int]$workerRow.Number
            $workerToken = @{ CancelRequested = $false; CancelPath = $WorkerCancelPath }

            try {
                Invoke-WipePlan -SelectedRows @($workerRow) -Method $WorkerMethod -FileSystem $WorkerFileSystem -VolumeLabel $WorkerVolumeLabel -FormatAfterWipe ([bool]$WorkerFormatAfterWipe) -CancellationToken $workerToken -StatusCallback {
                    param([string]$Message, [double]$Percent, [string]$Detail)
                    [pscustomobject]@{
                        Type = 'Progress'
                        DiskNumber = $workerDiskNumber
                        Message = $Message
                        Percent = $Percent
                        Detail = $Detail
                        Timestamp = (Get-Date).ToString('o')
                    }
                } -CompletedCallback {
                    param($CompletedRow, $CompletedMethod, $CompletedFileSystem, $CompletedVolumeLabel)
                    [pscustomobject]@{
                        Type = 'Completed'
                        DiskNumber = $workerDiskNumber
                        Method = $CompletedMethod
                        FileSystem = $CompletedFileSystem
                        VolumeLabel = $CompletedVolumeLabel
                        Timestamp = (Get-Date).ToString('o')
                    }
                }

                [pscustomobject]@{
                    Type = 'JobComplete'
                    DiskNumber = $workerDiskNumber
                    Timestamp = (Get-Date).ToString('o')
                }
            } catch {
                [pscustomobject]@{
                    Type = 'Error'
                    DiskNumber = $workerDiskNumber
                    Error = $_.Exception.Message
                    Timestamp = (Get-Date).ToString('o')
                }
                exit 1
            }
        } -ArgumentList $scriptPath, $rowJson, $Method, $FileSystem, $VolumeLabel, $FormatAfterWipe, $cancelPath

        $jobs.Add([pscustomobject]@{
            DiskNumber = $diskNumber
            Job = $job
            CancelPath = $cancelPath
        })
    }

    $CancellationToken.CancelPaths = @($cancelPaths)
    $completedDisks = New-Object System.Collections.Generic.HashSet[int]
    $errorMessages = New-Object System.Collections.Generic.List[string]

    try {
        while ($true) {
            if ($CancellationToken.CancelRequested) {
                foreach ($cancelPath in $cancelPaths) {
                    if (-not (Test-Path -LiteralPath $cancelPath)) {
                        New-Item -Path $cancelPath -ItemType File -Force | Out-Null
                    }
                }
            }

            foreach ($jobInfo in $jobs.ToArray()) {
                $records = @(Receive-Job -Job $jobInfo.Job -ErrorAction SilentlyContinue)
                foreach ($record in $records) {
                    if (-not $record -or -not $record.PSObject.Properties['Type']) { continue }

                    $diskNumber = [int]$record.DiskNumber
                    if ($record.Type -eq 'Progress') {
                        $percentByDisk[$diskNumber] = [double]$record.Percent
                        $detailByDisk[$diskNumber] = [string]$record.Detail
                    } elseif ($record.Type -eq 'Completed') {
                        $percentByDisk[$diskNumber] = 100.0
                        $detailByDisk[$diskNumber] = 'Completed'
                        [void]$completedDisks.Add($diskNumber)
                        if ($CompletedCallback -and $rowByDisk.ContainsKey($diskNumber)) {
                            $CompletedCallback.Invoke($rowByDisk[$diskNumber], [string]$record.Method, [string]$record.FileSystem, [string]$record.VolumeLabel)
                        }
                    } elseif ($record.Type -eq 'Error') {
                        $errorMessages.Add("Disk ${diskNumber}: $($record.Error)")
                    }
                }
            }

            $totalPercent = 0.0
            foreach ($value in $percentByDisk.Values) {
                $totalPercent += [double]$value
            }
            $overallPercent = 0.0
            if ($percentByDisk.Count -gt 0) {
                $overallPercent = $totalPercent / $percentByDisk.Count
            }

            $detailParts = New-Object System.Collections.Generic.List[string]
            foreach ($diskNumber in ($percentByDisk.Keys | Sort-Object)) {
                $latestDetail = [string]$detailByDisk[$diskNumber]
                $passText = Get-RegexGroupValue -Text $latestDetail -Pattern 'Pass (?<pass>\d+/\d+)' -GroupName 'pass'
                $etaText = Get-RegexGroupValue -Text $latestDetail -Pattern 'ETA (?<eta>[^|]+)' -GroupName 'eta'
                $speedText = Get-RegexGroupValue -Text $latestDetail -Pattern '\| (?<speed>[0-9.,]+ [KMG]?B/s) \|' -GroupName 'speed'
                if ([string]::IsNullOrWhiteSpace($passText)) { $passText = '-' }
                if ([string]::IsNullOrWhiteSpace($etaText)) { $etaText = 'calculating' }
                if ([string]::IsNullOrWhiteSpace($speedText)) { $speedText = '' }

                $line = "Disk {0}: {1:N2}% | pass {2} | ETA {3}" -f $diskNumber, [double]$percentByDisk[$diskNumber], $passText, $etaText.Trim()
                if (-not [string]::IsNullOrWhiteSpace($speedText)) {
                    $line = "$line | $speedText"
                }
                $detailParts.Add($line)
            }
            $StatusCallback.Invoke(("Parallel wipe running - overall {0:N2}%" -f $overallPercent), $overallPercent, (($detailParts -join [Environment]::NewLine) + [Environment]::NewLine + "Last update $(Get-Date -Format 'HH:mm:ss')"))

            $running = @($jobs.ToArray() | Where-Object { $_.Job.State -in @('NotStarted', 'Running') })
            if ($running.Count -eq 0) { break }

            [Windows.Forms.Application]::DoEvents()
            Start-Sleep -Milliseconds 500
        }

        foreach ($jobInfo in $jobs.ToArray()) {
            $records = @(Receive-Job -Job $jobInfo.Job -ErrorAction SilentlyContinue)
            foreach ($record in $records) {
                if (-not $record -or -not $record.PSObject.Properties['Type']) { continue }
                $diskNumber = [int]$record.DiskNumber
                if ($record.Type -eq 'Completed') {
                    if (-not $completedDisks.Contains($diskNumber)) {
                        [void]$completedDisks.Add($diskNumber)
                        if ($CompletedCallback -and $rowByDisk.ContainsKey($diskNumber)) {
                            $CompletedCallback.Invoke($rowByDisk[$diskNumber], [string]$record.Method, [string]$record.FileSystem, [string]$record.VolumeLabel)
                        }
                    }
                } elseif ($record.Type -eq 'Error') {
                    $errorMessages.Add("Disk ${diskNumber}: $($record.Error)")
                }
            }
        }

        if ($CancellationToken.CancelRequested) {
            throw 'Operation canceled by user. One or more disks may be partially wiped or partially formatted.'
        }

        if ($errorMessages.Count -gt 0) {
            throw ($errorMessages -join [Environment]::NewLine)
        }
    } finally {
        foreach ($jobInfo in $jobs.ToArray()) {
            Remove-Job -Job $jobInfo.Job -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $jobInfo.CancelPath -Force -ErrorAction SilentlyContinue
        }
        if ($CancellationToken.ContainsKey('CancelPaths')) {
            $CancellationToken.Remove('CancelPaths')
        }
    }
}

function Start-MassWipeGui {
    if (-not (Test-IsAdministrator)) {
        [Windows.Forms.MessageBox]::Show(
            'This utility must be run from an elevated PowerShell session. Right-click PowerShell and choose Run as administrator.',
            $Script:AppName,
            [Windows.Forms.MessageBoxButtons]::OK,
            [Windows.Forms.MessageBoxIcon]::Error
        ) | Out-Null
        return
    }

    if (-not (Test-Path -LiteralPath $Script:ProgramDataPath)) {
        New-Item -Path $Script:ProgramDataPath -ItemType Directory -Force | Out-Null
    }

    $rows = @()

    $Script:CurrentSettings = Load-AppSettings
    $Script:ActiveProject = $null

    $form = New-Object Windows.Forms.Form
    $form.Text = $Script:AppName
    $form.StartPosition = 'CenterScreen'
    $form.Size = New-Object Drawing.Size(1180, 840)
    $form.MinimumSize = New-Object Drawing.Size(1000, 760)

    $title = New-Object Windows.Forms.Label
    $title.Text = 'Secure bulk disk wipe and format'
    $title.Font = New-Object Drawing.Font('Segoe UI', 16, [Drawing.FontStyle]::Bold)
    $title.Location = New-Object Drawing.Point(16, 12)
    $title.Size = New-Object Drawing.Size(620, 32)
    $form.Controls.Add($title)

    $subtitle = New-Object Windows.Forms.Label
    $subtitle.Text = 'Select non-system client drives, use bulk wipe options or per-row overrides, then use the guarded format button. Existing baseline disks are locked by default.'
    $subtitle.Font = New-Object Drawing.Font('Segoe UI', 9)
    $subtitle.Location = New-Object Drawing.Point(18, 47)
    $subtitle.Size = New-Object Drawing.Size(1000, 22)
    $form.Controls.Add($subtitle)

    $settingsButton = New-Object Windows.Forms.Button
    $settingsButton.Text = 'Settings'
    $settingsButton.Location = New-Object Drawing.Point(808, 12)
    $settingsButton.Size = New-Object Drawing.Size(90, 30)
    $settingsButton.Anchor = 'Top,Right'
    $form.Controls.Add($settingsButton)

    $projectManagerButton = New-Object Windows.Forms.Button
    $projectManagerButton.Text = 'Project management'
    $projectManagerButton.Location = New-Object Drawing.Point(906, 12)
    $projectManagerButton.Size = New-Object Drawing.Size(200, 30)
    $projectManagerButton.Anchor = 'Top,Right'
    $form.Controls.Add($projectManagerButton)

    $projectLabel = New-Object Windows.Forms.Label
    $projectLabel.Text = 'No active project. Completed wipes will not be added to a certificate until a project is created.'
    $projectLabel.Location = New-Object Drawing.Point(760, 47)
    $projectLabel.Size = New-Object Drawing.Size(380, 28)
    $projectLabel.Anchor = 'Top,Right'
    $form.Controls.Add($projectLabel)

    $grid = New-Object Windows.Forms.DataGridView
    $grid.Location = New-Object Drawing.Point(18, 78)
    $grid.Size = New-Object Drawing.Size(1125, 330)
    $grid.Anchor = 'Top,Left,Right,Bottom'
    $grid.AllowUserToAddRows = $false
    $grid.AllowUserToDeleteRows = $false
    $grid.MultiSelect = $true
    $grid.SelectionMode = 'FullRowSelect'
    $grid.AutoGenerateColumns = $false
    $grid.RowHeadersVisible = $false
    $grid.AutoSizeColumnsMode = 'Fill'
    $grid.Font = New-Object Drawing.Font('Segoe UI', 9)
    Enable-ControlDoubleBuffering -Control $grid
    $form.Controls.Add($grid)

    $columns = @(
        @{ Name = 'Selected'; Header = 'Wipe'; Width = 45; Type = 'CheckBox' }
        @{ Name = 'PerDriveMethod'; Header = 'Method override'; Width = 145; Type = 'WipeMethodCombo' }
        @{ Name = 'PerDriveFileSystem'; Header = 'FS override'; Width = 95; Type = 'FileSystemCombo' }
        @{ Name = 'PerDriveVolumeLabel'; Header = 'Label override'; Width = 100 }
        @{ Name = 'PerDriveFormatAfterWipe'; Header = 'Post-format'; Width = 95; Type = 'FormatAfterCombo' }
        @{ Name = 'Number'; Header = 'Disk #'; Width = 55 }
        @{ Name = 'ReportedModel'; Header = 'Reported model'; Width = 210; Type = 'ModelCombo' }
        @{ Name = 'Size'; Header = 'Size'; Width = 85 }
        @{ Name = 'BusType'; Header = 'Bus'; Width = 70 }
        @{ Name = 'MediaType'; Header = 'Media'; Width = 75; Type = 'MediaCombo' }
        @{ Name = 'PartitionStyle'; Header = 'Partition'; Width = 80 }
        @{ Name = 'Volumes'; Header = 'Volumes'; Width = 100 }
        @{ Name = 'SerialNumber'; Header = 'Serial'; Width = 160 }
        @{ Name = 'IdentitySource'; Header = 'ID Source'; Width = 90 }
        @{ Name = 'LockReason'; Header = 'Lock / Warning'; Width = 170 }
    )

    foreach ($col in $columns) {
        $columnType = ''
        if ($col.ContainsKey('Type')) {
            $columnType = [string]$col['Type']
        }

        if ($columnType -eq 'CheckBox') {
            $column = New-Object Windows.Forms.DataGridViewCheckBoxColumn
        } elseif ($columnType -eq 'ModelCombo') {
            $column = New-Object Windows.Forms.DataGridViewComboBoxColumn
            $modelChoices = New-Object System.Collections.Generic.List[string]
            foreach ($choice in Get-ModelOverrideChoices) {
                if (-not $modelChoices.Contains($choice)) { $modelChoices.Add($choice) }
            }
            foreach ($row in $rows) {
                if (-not [string]::IsNullOrWhiteSpace($row.ReportedModel) -and -not $modelChoices.Contains([string]$row.ReportedModel)) {
                    $modelChoices.Add([string]$row.ReportedModel)
                }
            }
            foreach ($choice in $modelChoices) { [void]$column.Items.Add($choice) }
            $column.DisplayStyle = [Windows.Forms.DataGridViewComboBoxDisplayStyle]::DropDownButton
        } elseif ($columnType -eq 'MediaCombo') {
            $column = New-Object Windows.Forms.DataGridViewComboBoxColumn
            foreach ($choice in Get-MediaTypeChoices) { [void]$column.Items.Add($choice) }
            $column.DisplayStyle = [Windows.Forms.DataGridViewComboBoxDisplayStyle]::DropDownButton
        } elseif ($columnType -eq 'WipeMethodCombo') {
            $column = New-Object Windows.Forms.DataGridViewComboBoxColumn
            [void]$column.Items.Add($Script:BulkOptionText)
            foreach ($choice in Get-WipeMethodChoices) { [void]$column.Items.Add($choice) }
            $column.DisplayStyle = [Windows.Forms.DataGridViewComboBoxDisplayStyle]::DropDownButton
        } elseif ($columnType -eq 'FileSystemCombo') {
            $column = New-Object Windows.Forms.DataGridViewComboBoxColumn
            [void]$column.Items.Add($Script:BulkOptionText)
            foreach ($choice in Get-FileSystemChoices) { [void]$column.Items.Add($choice) }
            $column.DisplayStyle = [Windows.Forms.DataGridViewComboBoxDisplayStyle]::DropDownButton
        } elseif ($columnType -eq 'FormatAfterCombo') {
            $column = New-Object Windows.Forms.DataGridViewComboBoxColumn
            foreach ($choice in Get-PerDriveFormatAfterChoices) { [void]$column.Items.Add($choice) }
            $column.DisplayStyle = [Windows.Forms.DataGridViewComboBoxDisplayStyle]::DropDownButton
        } else {
            $column = New-Object Windows.Forms.DataGridViewTextBoxColumn
        }
        $column.DataPropertyName = [string]$col['Name']
        $column.Name = [string]$col['Name']
        $column.HeaderText = [string]$col['Header']
        $column.FillWeight = [float]$col['Width']
        if ($col.ContainsKey('ToolTip')) {
            $column.ToolTipText = [string]$col['ToolTip']
        }
        $grid.Columns.Add($column) | Out-Null
    }

    $source = New-Object System.Windows.Forms.BindingSource
    $source.DataSource = New-DiskRowArrayList -Rows $rows
    $grid.DataSource = $source

    $refreshComboChoices = {
        $modelColumn = $grid.Columns['ReportedModel']
        if ($modelColumn -and $modelColumn -is [Windows.Forms.DataGridViewComboBoxColumn]) {
            foreach ($choice in Get-ModelOverrideChoices) {
                if (-not $modelColumn.Items.Contains($choice)) { [void]$modelColumn.Items.Add($choice) }
            }
            foreach ($row in @($source.DataSource)) {
                if (-not [string]::IsNullOrWhiteSpace($row.ReportedModel) -and -not $modelColumn.Items.Contains([string]$row.ReportedModel)) {
                    [void]$modelColumn.Items.Add([string]$row.ReportedModel)
                }
            }
        }

        $mediaColumn = $grid.Columns['MediaType']
        if ($mediaColumn -and $mediaColumn -is [Windows.Forms.DataGridViewComboBoxColumn]) {
            foreach ($choice in Get-MediaTypeChoices) {
                if (-not $mediaColumn.Items.Contains($choice)) { [void]$mediaColumn.Items.Add($choice) }
            }
        }
    }

    $optionsPanel = New-Object Windows.Forms.GroupBox
    $optionsPanel.Text = 'Wipe and format options'
    $optionsPanel.Location = New-Object Drawing.Point(18, 420)
    $optionsPanel.Size = New-Object Drawing.Size(560, 330)
    $optionsPanel.Anchor = 'Left,Bottom'
    Enable-ControlDoubleBuffering -Control $optionsPanel
    $form.Controls.Add($optionsPanel)

    $methodLabel = New-Object Windows.Forms.Label
    $methodLabel.Text = 'Method'
    $methodLabel.Location = New-Object Drawing.Point(16, 28)
    $methodLabel.Size = New-Object Drawing.Size(80, 22)
    $optionsPanel.Controls.Add($methodLabel)

    $methodBox = New-Object Windows.Forms.ComboBox
    $methodBox.DropDownStyle = 'DropDownList'
    $methodBox.Location = New-Object Drawing.Point(115, 25)
    $methodBox.Size = New-Object Drawing.Size(250, 25)
    foreach ($choice in Get-WipeMethodChoices) { [void]$methodBox.Items.Add($choice) }
    $methodBox.SelectedIndex = 0
    $optionsPanel.Controls.Add($methodBox)

    $fsLabel = New-Object Windows.Forms.Label
    $fsLabel.Text = 'File system'
    $fsLabel.Location = New-Object Drawing.Point(16, 65)
    $fsLabel.Size = New-Object Drawing.Size(80, 22)
    $optionsPanel.Controls.Add($fsLabel)

    $fsBox = New-Object Windows.Forms.ComboBox
    $fsBox.DropDownStyle = 'DropDownList'
    $fsBox.Location = New-Object Drawing.Point(115, 62)
    $fsBox.Size = New-Object Drawing.Size(120, 25)
    foreach ($choice in Get-FileSystemChoices) { [void]$fsBox.Items.Add($choice) }
    $fsBox.SelectedIndex = 0
    $optionsPanel.Controls.Add($fsBox)

    $labelLabel = New-Object Windows.Forms.Label
    $labelLabel.Text = 'Volume label'
    $labelLabel.Location = New-Object Drawing.Point(260, 65)
    $labelLabel.Size = New-Object Drawing.Size(90, 22)
    $optionsPanel.Controls.Add($labelLabel)

    $labelBox = New-Object Windows.Forms.TextBox
    $labelBox.Location = New-Object Drawing.Point(355, 62)
    $labelBox.Size = New-Object Drawing.Size(170, 25)
    $labelBox.Text = 'WIPED'
    $optionsPanel.Controls.Add($labelBox)

    $formatAfter = New-Object Windows.Forms.CheckBox
    $formatAfter.Text = 'Create one new partition and quick-format after overwrite'
    $formatAfter.Location = New-Object Drawing.Point(18, 102)
    $formatAfter.Size = New-Object Drawing.Size(360, 25)
    $formatAfter.Checked = $true
    $optionsPanel.Controls.Add($formatAfter)

    $applyBulkButton = New-Object Windows.Forms.Button
    $applyBulkButton.Text = 'Apply bulk to checked'
    $applyBulkButton.Location = New-Object Drawing.Point(385, 100)
    $applyBulkButton.Size = New-Object Drawing.Size(140, 27)
    $optionsPanel.Controls.Add($applyBulkButton)

    $parallelMode = New-Object Windows.Forms.CheckBox
    $parallelMode.Text = 'Process selected drives at the same time'
    $parallelMode.Location = New-Object Drawing.Point(18, 126)
    $parallelMode.Size = New-Object Drawing.Size(360, 25)
    $parallelMode.Checked = $true
    $optionsPanel.Controls.Add($parallelMode)

    $clearOverridesButton = New-Object Windows.Forms.Button
    $clearOverridesButton.Text = 'Clear checked overrides'
    $clearOverridesButton.Location = New-Object Drawing.Point(385, 136)
    $clearOverridesButton.Size = New-Object Drawing.Size(140, 27)
    $optionsPanel.Controls.Add($clearOverridesButton)

    $ssdWarning = New-Object Windows.Forms.Label
    $ssdWarning.Text = 'SSD/NVMe: use manufacturer secure erase when available. Overwrite passes are for HDD sanitization.'
    $ssdWarning.ForeColor = [Drawing.Color]::DarkRed
    $ssdWarning.Location = New-Object Drawing.Point(18, 176)
    $ssdWarning.Size = New-Object Drawing.Size(510, 28)
    $optionsPanel.Controls.Add($ssdWarning)

    $methodDetails = New-Object Windows.Forms.Label
    $methodDetails.Text = ''
    $methodDetails.Font = New-Object Drawing.Font('Segoe UI', 9)
    $methodDetails.ForeColor = [Drawing.Color]::FromArgb(45, 45, 45)
    $methodDetails.Location = New-Object Drawing.Point(18, 214)
    $methodDetails.Size = New-Object Drawing.Size(520, 125)
    $optionsPanel.Controls.Add($methodDetails)

    $actionsPanel = New-Object Windows.Forms.GroupBox
    $actionsPanel.Text = 'Actions'
    $actionsPanel.Location = New-Object Drawing.Point(595, 420)
    $actionsPanel.Size = New-Object Drawing.Size(548, 330)
    $actionsPanel.Anchor = 'Right,Bottom'
    Enable-ControlDoubleBuffering -Control $actionsPanel
    $form.Controls.Add($actionsPanel)

    $refreshButton = New-Object Windows.Forms.Button
    $refreshButton.Text = 'Refresh disks'
    $refreshButton.Location = New-Object Drawing.Point(18, 28)
    $refreshButton.Size = New-Object Drawing.Size(110, 34)
    $actionsPanel.Controls.Add($refreshButton)

    $unlockButton = New-Object Windows.Forms.Button
    $unlockButton.Text = 'Unlock selected'
    $unlockButton.Location = New-Object Drawing.Point(138, 28)
    $unlockButton.Size = New-Object Drawing.Size(125, 34)
    $actionsPanel.Controls.Add($unlockButton)

    $baselineButton = New-Object Windows.Forms.Button
    $baselineButton.Text = 'Reset protected baseline'
    $baselineButton.Location = New-Object Drawing.Point(273, 28)
    $baselineButton.Size = New-Object Drawing.Size(165, 34)
    $actionsPanel.Controls.Add($baselineButton)

    $diagnosticReportButton = New-Object Windows.Forms.Button
    $diagnosticReportButton.Text = 'Disk health report'
    $diagnosticReportButton.Location = New-Object Drawing.Point(18, 70)
    $diagnosticReportButton.Size = New-Object Drawing.Size(165, 34)
    $actionsPanel.Controls.Add($diagnosticReportButton)

    $wipeButton = New-Object Windows.Forms.Button
    $wipeButton.Text = 'Format / wipe selected drives'
    $wipeButton.Font = New-Object Drawing.Font('Segoe UI', 9, [Drawing.FontStyle]::Bold)
    $wipeButton.BackColor = [Drawing.Color]::Firebrick
    $wipeButton.ForeColor = [Drawing.Color]::White
    $wipeButton.Location = New-Object Drawing.Point(18, 112)
    $wipeButton.Size = New-Object Drawing.Size(220, 42)
    $actionsPanel.Controls.Add($wipeButton)

    $cloneButton = New-Object Windows.Forms.Button
    $cloneButton.Text = 'Clone drive'
    $cloneButton.Font = New-Object Drawing.Font('Segoe UI', 9, [Drawing.FontStyle]::Bold)
    $cloneButton.BackColor = [Drawing.Color]::DarkSlateBlue
    $cloneButton.ForeColor = [Drawing.Color]::White
    $cloneButton.Location = New-Object Drawing.Point(248, 112)
    $cloneButton.Size = New-Object Drawing.Size(185, 42)
    $actionsPanel.Controls.Add($cloneButton)

    $cancelButton = New-Object Windows.Forms.Button
    $cancelButton.Text = 'Cancel current job'
    $cancelButton.Font = New-Object Drawing.Font('Segoe UI', 9, [Drawing.FontStyle]::Bold)
    $cancelButton.BackColor = [Drawing.Color]::DimGray
    $cancelButton.ForeColor = [Drawing.Color]::White
    $cancelButton.Location = New-Object Drawing.Point(443, 112)
    $cancelButton.Size = New-Object Drawing.Size(130, 42)
    $cancelButton.Enabled = $false
    $actionsPanel.Controls.Add($cancelButton)

    $progress = New-Object Windows.Forms.ProgressBar
    $progress.Location = New-Object Drawing.Point(400, 168)
    $progress.Size = New-Object Drawing.Size(120, 24)
    $progress.Minimum = 0
    $progress.Maximum = 10000
    $actionsPanel.Controls.Add($progress)

    $status = New-Object Windows.Forms.Label
    $status.Text = 'Ready.'
    $status.Location = New-Object Drawing.Point(18, 172)
    $status.Size = New-Object Drawing.Size(510, 24)
    $actionsPanel.Controls.Add($status)

    $progressDetails = New-Object Windows.Forms.Label
    $progressDetails.Text = 'Detailed progress will appear here while a wipe is running.'
    $progressDetails.Font = New-Object Drawing.Font('Consolas', 9)
    $progressDetails.Location = New-Object Drawing.Point(18, 200)
    $progressDetails.Size = New-Object Drawing.Size(510, 145)
    $actionsPanel.Controls.Add($progressDetails)

    $resizeLowerLayout = {
        $outerMargin = 18
        $panelGap = 18
        $bottomMargin = 18
        $gridGap = 20
        $clientWidth = [Math]::Max(1000, $form.ClientSize.Width)
        $clientHeight = [Math]::Max(700, $form.ClientSize.Height)
        $desiredBottomHeight = [Math]::Min(390, [Math]::Max(330, [int]($clientHeight * 0.32)))
        $availableBottomHeight = [Math]::Max(280, $clientHeight - 420 - $bottomMargin)
        $bottomHeight = [Math]::Min($desiredBottomHeight, $availableBottomHeight)
        $bottomTop = $clientHeight - $bottomHeight - $bottomMargin
        if ($bottomTop -lt 420) { $bottomTop = 420 }

        $gridHeight = [Math]::Max(260, $bottomTop - $grid.Top - $gridGap)
        $grid.SetBounds($outerMargin, $grid.Top, $clientWidth - ($outerMargin * 2), $gridHeight)

        $usableWidth = $clientWidth - ($outerMargin * 2) - $panelGap
        $optionsWidth = [int][Math]::Floor($usableWidth / 2)
        $actionsLeft = $outerMargin + $optionsWidth + $panelGap
        $actionsWidth = $clientWidth - $actionsLeft - $outerMargin
        $optionsPanel.SetBounds($outerMargin, $bottomTop, $optionsWidth, $bottomHeight)
        $actionsPanel.SetBounds($actionsLeft, $bottomTop, $actionsWidth, $bottomHeight)

        $optionClientWidth = [Math]::Max(520, $optionsPanel.ClientSize.Width)
        $optionRightMargin = 18
        $optionButtonWidth = 170
        $optionButtonLeft = $optionClientWidth - $optionRightMargin - $optionButtonWidth
        $leftControlWidth = [Math]::Max(330, $optionButtonLeft - 36)
        $methodBox.SetBounds(115, 25, [Math]::Min(420, $leftControlWidth - 115), 25)
        $fsBox.SetBounds(115, 62, 120, 25)
        $labelLabel.SetBounds(260, 65, 90, 22)
        $labelBox.SetBounds(355, 62, [Math]::Max(170, [Math]::Min(270, $optionButtonLeft - 373)), 25)
        $formatAfter.SetBounds(18, 102, $leftControlWidth, 25)
        $parallelMode.SetBounds(18, 132, $leftControlWidth, 25)
        $applyBulkButton.SetBounds($optionButtonLeft, 100, $optionButtonWidth, 29)
        $clearOverridesButton.SetBounds($optionButtonLeft, 136, $optionButtonWidth, 29)
        $ssdWarning.SetBounds(18, 176, $optionClientWidth - 36, 34)
        $methodDetails.SetBounds(18, 218, $optionClientWidth - 36, [Math]::Max(90, $bottomHeight - 245))

        $actionClientWidth = [Math]::Max(520, $actionsPanel.ClientSize.Width)
        $topButtonGap = 12
        $topButtonWidth = [int][Math]::Floor(($actionClientWidth - 36 - $topButtonGap) / 2)
        $refreshButton.SetBounds(18, 28, $topButtonWidth, 36)
        $unlockButton.SetBounds(18 + $topButtonWidth + $topButtonGap, 28, $topButtonWidth, 36)
        $baselineButton.SetBounds(18, 72, $topButtonWidth, 36)
        $diagnosticReportButton.SetBounds(18 + $topButtonWidth + $topButtonGap, 72, $topButtonWidth, 36)

        $buttonGap = 12
        $wipeWidth = [Math]::Max(175, [Math]::Min(240, [int]($actionClientWidth * 0.32)))
        $cloneWidth = [Math]::Max(165, [Math]::Min(230, [int]($actionClientWidth * 0.30)))
        $cancelWidth = [Math]::Max(130, $actionClientWidth - 36 - $wipeWidth - $cloneWidth - ($buttonGap * 2))
        $cloneLeft = 18 + $wipeWidth + $buttonGap
        $cancelLeft = $cloneLeft + $cloneWidth + $buttonGap
        $wipeButton.SetBounds(18, 124, $wipeWidth, 46)
        $cloneButton.SetBounds($cloneLeft, 124, $cloneWidth, 46)
        $cancelButton.SetBounds($cancelLeft, 124, $cancelWidth, 46)
        $progress.SetBounds(18, 182, $actionClientWidth - 36, 24)
        $status.SetBounds(18, 214, $actionClientWidth - 36, 24)
        $progressDetails.SetBounds(18, 242, $actionClientWidth - 36, [Math]::Max(65, $bottomHeight - 268))
    }

    $updateMethodDetails = {
        $selectedRows = @($source.DataSource | Where-Object { $_.Selected })
        $detailsText = Get-WipeEstimateText -Method ([string]$methodBox.SelectedItem) -SelectedRows $selectedRows -FormatAfterWipe ([bool]$formatAfter.Checked)
        $overrideCount = @($selectedRows | Where-Object {
            ([string](Get-ObjectPropertyValue -InputObject $_ -Name 'PerDriveMethod' -Default $Script:BulkOptionText) -ne $Script:BulkOptionText) -or
            ([string](Get-ObjectPropertyValue -InputObject $_ -Name 'PerDriveFileSystem' -Default $Script:BulkOptionText) -ne $Script:BulkOptionText) -or
            (-not [string]::IsNullOrWhiteSpace([string](Get-ObjectPropertyValue -InputObject $_ -Name 'PerDriveVolumeLabel' -Default ''))) -or
            ([string](Get-ObjectPropertyValue -InputObject $_ -Name 'PerDriveFormatAfterWipe' -Default $Script:BulkOptionText) -ne $Script:BulkOptionText)
        }).Count
        if ($overrideCount -gt 0) {
            $detailsText = "$detailsText`r`n$overrideCount checked drive(s) have row-level overrides. The confirmation dialog shows the actual per-drive plan."
        }
        $methodDetails.Text = $detailsText
    }

    $cancellationToken = @{ CancelRequested = $false }

    $updateProjectLabel = {
        if ($Script:ActiveProject -and $Script:ActiveProject.Status -eq 'Open') {
            $projectLabel.Text = "Project: $($Script:ActiveProject.ClientName) | Job: $($Script:ActiveProject.JobReference) | Drives recorded: $(@($Script:ActiveProject.Drives).Count)"
        } else {
            $projectLabel.Text = 'No active project. Completed wipes will not be added to a certificate until a project is created.'
        }
    }

    $setWipeControlsEnabled = {
        param([bool]$Enabled)

        $wipeButton.Enabled = $Enabled
        $cloneButton.Enabled = $Enabled
        $refreshButton.Enabled = ($Enabled -and -not $refreshState.Active)
        $unlockButton.Enabled = $Enabled
        $baselineButton.Enabled = ($Enabled -and -not $refreshState.Active)
        $diagnosticReportButton.Enabled = ($Enabled -and -not $refreshState.Active)
        $settingsButton.Enabled = $Enabled
        $projectManagerButton.Enabled = $Enabled
        $applyBulkButton.Enabled = $Enabled
        $clearOverridesButton.Enabled = $Enabled
        $cancelButton.Enabled = -not $Enabled
    }

    $wipeState = @{
        Active = $false
        Mode = 'Wipe'
        Parallel = $true
        Queue = New-Object System.Collections.ArrayList
        Jobs = New-Object System.Collections.ArrayList
        PercentByDisk = @{}
        DetailByDisk = @{}
        RowByDisk = @{}
        CompletedDisks = New-Object System.Collections.Generic.HashSet[int]
        Errors = New-Object System.Collections.Generic.List[string]
        CancelPaths = New-Object System.Collections.Generic.List[string]
        Method = ''
        FileSystem = ''
        VolumeLabel = ''
        FormatAfterWipe = $false
    }

    $refreshState = @{
        Active = $false
        Job = $null
        HadResult = $false
    }

    $setRefreshControlsEnabled = {
        param([bool]$Enabled)

        $refreshButton.Enabled = $Enabled
        $baselineButton.Enabled = $Enabled
        $diagnosticReportButton.Enabled = $Enabled
        $wipeButton.Enabled = ($Enabled -and -not $wipeState.Active)
        $cloneButton.Enabled = ($Enabled -and -not $wipeState.Active)
    }

    $completeDiskRefresh = {
        param(
            [string]$FinalStatus,
            [string]$FinalDetails
        )

        if ($refreshState.Job) {
            Receive-Job -Job $refreshState.Job -ErrorAction SilentlyContinue | Out-Null
            Remove-Job -Job $refreshState.Job -Force -ErrorAction SilentlyContinue
        }

        $refreshState.Active = $false
        $refreshState.Job = $null
        $refreshState.HadResult = $false
        $progress.Style = [Windows.Forms.ProgressBarStyle]::Continuous
        if (-not $wipeState.Active) {
            $progress.Value = 0
        }
        & $setRefreshControlsEnabled $true
        if (-not [string]::IsNullOrWhiteSpace($FinalStatus)) {
            $status.Text = $FinalStatus
        }
        if (-not [string]::IsNullOrWhiteSpace($FinalDetails)) {
            $progressDetails.Text = $FinalDetails
        }
        & $updateMethodDetails
    }

    $startDiskRefresh = {
        param(
            [bool]$HardwareRescan = $true,
            [string]$Reason = 'Refreshing disks'
        )

        if ($refreshState.Active) {
            $status.Text = 'Disk refresh is already running.'
            return
        }

        $grid.EndEdit()
        $refreshState.Active = $true
        $refreshState.HadResult = $false
        & $setRefreshControlsEnabled $false
        $status.Text = "$Reason..."
        $progressDetails.Text = if ($HardwareRescan) {
            'Scanning Plug and Play and Windows storage state in the background.'
        } else {
            'Reading Windows disk inventory in the background.'
        }
        $progress.Style = [Windows.Forms.ProgressBarStyle]::Marquee
        $progress.MarqueeAnimationSpeed = 25

        $scriptPath = $PSCommandPath
        if ([string]::IsNullOrWhiteSpace($scriptPath)) {
            $scriptPath = $MyInvocation.MyCommand.Path
        }

        try {
            $refreshState.Job = Start-Job -Name 'MassWipe-DiskRefresh' -ScriptBlock {
                param($WorkerScriptPath, $WorkerHardwareRescan)

                $env:MASSWIPE_LIBRARY_ONLY = '1'
                . $WorkerScriptPath

                try {
                    if ($WorkerHardwareRescan) {
                        Invoke-DiskHardwareRescan -StatusCallback {
                            param([string]$Message)
                            [pscustomobject]@{
                                Type = 'Status'
                                Message = $Message
                                Timestamp = (Get-Date).ToString('o')
                            }
                        }
                    } else {
                        [pscustomobject]@{
                            Type = 'Status'
                            Message = 'Reading Windows disk inventory...'
                            Timestamp = (Get-Date).ToString('o')
                        }
                    }

                    $newRows = @(Get-CurrentDiskInventory)
                    $newBaseline = Load-ProtectedBaseline
                    if (-not $newBaseline) {
                        Save-ProtectedBaseline -Rows $newRows
                        $newBaseline = Load-ProtectedBaseline
                    }
                    Apply-LockState -Rows $newRows -Baseline $newBaseline

                    [pscustomobject]@{
                        Type = 'Result'
                        RowsJson = ($newRows | ConvertTo-Json -Depth 8 -Compress)
                        Count = $newRows.Count
                        Timestamp = (Get-Date).ToString('o')
                    }
                } catch {
                    [pscustomobject]@{
                        Type = 'Error'
                        Message = $_.Exception.Message
                        Timestamp = (Get-Date).ToString('o')
                    }
                }
            } -ArgumentList $scriptPath, $HardwareRescan
        } catch {
            & $completeDiskRefresh 'Disk refresh failed.' $_.Exception.Message
            [Windows.Forms.MessageBox]::Show($_.Exception.Message, $Script:AppName, 'OK', 'Error') | Out-Null
        }
    }

    $Script:RefreshTimer = New-Object Windows.Forms.Timer
    $Script:RefreshTimer.Interval = 250
    $Script:RefreshTimer.Add_Tick({
        if (-not $refreshState.Active -or -not $refreshState.Job) { return }

        $records = @(Receive-Job -Job $refreshState.Job -ErrorAction SilentlyContinue)
        foreach ($record in $records) {
            if (-not $record -or -not $record.PSObject.Properties['Type']) { continue }

            if ($record.Type -eq 'Status') {
                $status.Text = 'Refreshing disks...'
                $progressDetails.Text = [string]$record.Message
            } elseif ($record.Type -eq 'Result') {
                $newRows = @()
                if (-not [string]::IsNullOrWhiteSpace([string]$record.RowsJson)) {
                    $convertedRows = ([string]$record.RowsJson) | ConvertFrom-Json
                    $newRows = if ($convertedRows -is [System.Array]) { @($convertedRows) } else { @($convertedRows) }
                }

                $grid.SuspendLayout()
                try {
                    $source.DataSource = New-DiskRowArrayList -Rows $newRows
                    & $refreshComboChoices
                    $source.ResetBindings($false)
                } finally {
                    $grid.ResumeLayout()
                }

                $refreshState.HadResult = $true
                & $completeDiskRefresh "Disk list refreshed. Found $($record.Count) disk(s)." "Disk list refreshed at $(Get-Date -Format 'HH:mm:ss')."
                return
            } elseif ($record.Type -eq 'Error') {
                & $completeDiskRefresh 'Disk refresh failed.' ([string]$record.Message)
                [Windows.Forms.MessageBox]::Show([string]$record.Message, $Script:AppName, 'OK', 'Error') | Out-Null
                return
            }
        }

        if ($refreshState.Job.State -in @('Completed', 'Failed', 'Stopped') -and -not $refreshState.HadResult) {
            $message = if ($refreshState.Job.State -eq 'Completed') { 'Disk refresh completed without returning a disk list.' } else { "Disk refresh job $($refreshState.Job.State)." }
            & $completeDiskRefresh 'Disk refresh failed.' $message
        }
    })

    $startWipeWorkerJob = {
        param([object]$Row)

        $scriptPath = $PSCommandPath
        if ([string]::IsNullOrWhiteSpace($scriptPath)) {
            $scriptPath = $MyInvocation.MyCommand.Path
        }

        $diskNumber = [int]$Row.Number
        $rowOptions = Get-ResolvedWipeOptionsForRow -Row $Row -BulkMethod $wipeState.Method -BulkFileSystem $wipeState.FileSystem -BulkVolumeLabel $wipeState.VolumeLabel -BulkFormatAfterWipe ([bool]$wipeState.FormatAfterWipe)
        $cancelPath = Join-Path $env:TEMP ("MassWipe-cancel-{0}-{1}.flag" -f $PID, $diskNumber)
        if (Test-Path -LiteralPath $cancelPath) {
            Remove-Item -LiteralPath $cancelPath -Force -ErrorAction SilentlyContinue
        }

        $rowJson = $Row | ConvertTo-Json -Depth 8 -Compress
        $job = Start-Job -Name "MassWipe-Disk-$diskNumber" -ScriptBlock {
            param($WorkerScriptPath, $RowJson, $WorkerMethod, $WorkerFileSystem, $WorkerVolumeLabel, $WorkerFormatAfterWipe, $WorkerCancelPath)

            $env:MASSWIPE_LIBRARY_ONLY = '1'
            . $WorkerScriptPath
            $workerRow = $RowJson | ConvertFrom-Json
            $workerDiskNumber = [int]$workerRow.Number
            $workerToken = @{ CancelRequested = $false; CancelPath = $WorkerCancelPath }

            try {
                Invoke-WipePlan -SelectedRows @($workerRow) -Method $WorkerMethod -FileSystem $WorkerFileSystem -VolumeLabel $WorkerVolumeLabel -FormatAfterWipe ([bool]$WorkerFormatAfterWipe) -CancellationToken $workerToken -StatusCallback {
                    param([string]$Message, [double]$Percent, [string]$Detail)
                    [pscustomobject]@{
                        Type = 'Progress'
                        DiskNumber = $workerDiskNumber
                        Message = $Message
                        Percent = $Percent
                        Detail = $Detail
                        Timestamp = (Get-Date).ToString('o')
                    }
                } -CompletedCallback {
                    param($CompletedRow, $CompletedMethod, $CompletedFileSystem, $CompletedVolumeLabel)
                    [pscustomobject]@{
                        Type = 'Completed'
                        DiskNumber = $workerDiskNumber
                        Method = $CompletedMethod
                        FileSystem = $CompletedFileSystem
                        VolumeLabel = $CompletedVolumeLabel
                        Timestamp = (Get-Date).ToString('o')
                    }
                }

                [pscustomobject]@{
                    Type = 'JobComplete'
                    DiskNumber = $workerDiskNumber
                    Timestamp = (Get-Date).ToString('o')
                }
            } catch {
                [pscustomobject]@{
                    Type = 'Error'
                    DiskNumber = $workerDiskNumber
                    Error = $_.Exception.Message
                    Timestamp = (Get-Date).ToString('o')
                }
                exit 1
            }
        } -ArgumentList $scriptPath, $rowJson, $rowOptions.Method, $rowOptions.FileSystem, $rowOptions.VolumeLabel, $rowOptions.FormatAfterWipe, $cancelPath

        [void]$wipeState.CancelPaths.Add($cancelPath)
        [void]$wipeState.Jobs.Add([pscustomobject]@{
            DiskNumber = $diskNumber
            Job = $job
            CancelPath = $cancelPath
        })
    }

    $startCloneWorkerJob = {
        param(
            [object]$SourceRow,
            [object[]]$DestinationRows,
            [string]$CloneMode
        )

        $scriptPath = $PSCommandPath
        if ([string]::IsNullOrWhiteSpace($scriptPath)) {
            $scriptPath = $MyInvocation.MyCommand.Path
        }

        $sourceDiskNumber = [int]$SourceRow.Number
        $destinationRowsList = @($DestinationRows)
        $destinationNumbers = @($destinationRowsList | ForEach-Object { [int]$_.Number })
        $cancelPath = Join-Path $env:TEMP ("MassWipe-cancel-{0}-clone.flag" -f $PID)
        if (Test-Path -LiteralPath $cancelPath) {
            Remove-Item -LiteralPath $cancelPath -Force -ErrorAction SilentlyContinue
        }

        $sourceJson = $SourceRow | ConvertTo-Json -Depth 8 -Compress
        $destinationsJson = $destinationRowsList | ConvertTo-Json -Depth 8 -Compress
        $job = Start-Job -Name "MassWipe-Clone-$sourceDiskNumber" -ScriptBlock {
            param($WorkerScriptPath, $SourceJson, $DestinationsJson, $DestinationNumbers, $WorkerCloneMode, $WorkerCancelPath)

            $env:MASSWIPE_LIBRARY_ONLY = '1'
            . $WorkerScriptPath
            $workerSourceRow = $SourceJson | ConvertFrom-Json
            $convertedDestinations = $DestinationsJson | ConvertFrom-Json
            $workerDestinationRows = if ($convertedDestinations -is [System.Array]) { @($convertedDestinations) } else { @($convertedDestinations) }
            $workerToken = @{ CancelRequested = $false; CancelPath = $WorkerCancelPath }

            try {
                $progressCallback = {
                    param([string]$Message, [double]$Percent, [string]$Detail)
                    foreach ($destinationNumber in @($DestinationNumbers)) {
                        [pscustomobject]@{
                            Type = 'Progress'
                            DiskNumber = [int]$destinationNumber
                            Message = $Message
                            Percent = $Percent
                            Detail = $Detail
                            Timestamp = (Get-Date).ToString('o')
                        }
                    }
                }

                if ($WorkerCloneMode -eq 'Windows bootable smart clone') {
                    Invoke-WindowsBootableSmartClone -SourceRow $workerSourceRow -DestinationRows $workerDestinationRows -CancellationToken $workerToken -ProgressCallback $progressCallback
                } elseif ($WorkerCloneMode -eq 'Used-space data copy') {
                    Invoke-UsedSpaceDiskClone -SourceRow $workerSourceRow -DestinationRows $workerDestinationRows -CancellationToken $workerToken -ProgressCallback $progressCallback
                } else {
                    Invoke-PhysicalDiskClone -SourceRow $workerSourceRow -DestinationRows $workerDestinationRows -CancellationToken $workerToken -ProgressCallback $progressCallback
                }

                foreach ($destinationNumber in @($DestinationNumbers)) {
                    [pscustomobject]@{
                        Type = 'CloneCompleted'
                        DiskNumber = [int]$destinationNumber
                        Method = $WorkerCloneMode
                        Timestamp = (Get-Date).ToString('o')
                    }
                }

                [pscustomobject]@{
                    Type = 'JobComplete'
                    DiskNumber = [int]$workerSourceRow.Number
                    Timestamp = (Get-Date).ToString('o')
                }
            } catch {
                [pscustomobject]@{
                    Type = 'Error'
                    DiskNumber = [int]$workerSourceRow.Number
                    Error = $_.Exception.Message
                    Timestamp = (Get-Date).ToString('o')
                }
                exit 1
            }
        } -ArgumentList $scriptPath, $sourceJson, $destinationsJson, $destinationNumbers, $CloneMode, $cancelPath

        [void]$wipeState.CancelPaths.Add($cancelPath)
        [void]$wipeState.Jobs.Add([pscustomobject]@{
            DiskNumber = $sourceDiskNumber
            Job = $job
            CancelPath = $cancelPath
        })
    }

    $startQueuedWipeJobs = {
        if (-not $wipeState.Active) { return }

        $runningCount = @($wipeState.Jobs | Where-Object { $_.Job.State -in @('NotStarted', 'Running') }).Count
        if (-not $wipeState.Parallel -and $runningCount -gt 0) { return }

        while ($wipeState.Queue.Count -gt 0) {
            $row = $wipeState.Queue[0]
            $wipeState.Queue.RemoveAt(0)
            & $startWipeWorkerJob $row
            if (-not $wipeState.Parallel) { break }
        }
    }

    $processWipeRecords = {
        foreach ($jobInfo in @($wipeState.Jobs)) {
            $records = @(Receive-Job -Job $jobInfo.Job -ErrorAction SilentlyContinue)
            foreach ($record in $records) {
                if (-not $record -or -not $record.PSObject.Properties['Type']) { continue }

                $diskNumber = [int]$record.DiskNumber
                if ($record.Type -eq 'Progress') {
                    $wipeState.PercentByDisk[$diskNumber] = [double]$record.Percent
                    $wipeState.DetailByDisk[$diskNumber] = [string]$record.Detail
                } elseif ($record.Type -eq 'Completed') {
                    $wipeState.PercentByDisk[$diskNumber] = 100.0
                    $wipeState.DetailByDisk[$diskNumber] = 'Completed'
                    if (-not $wipeState.CompletedDisks.Contains($diskNumber)) {
                        [void]$wipeState.CompletedDisks.Add($diskNumber)
                        if ($wipeState.RowByDisk.ContainsKey($diskNumber)) {
                            Add-DriveRecordToProject -Project $Script:ActiveProject -DiskRow $wipeState.RowByDisk[$diskNumber] -Method ([string]$record.Method) -FileSystem ([string]$record.FileSystem) -VolumeLabel ([string]$record.VolumeLabel) -Result 'Completed'
                            & $updateProjectLabel
                        }
                    }
                } elseif ($record.Type -eq 'CloneCompleted') {
                    $wipeState.PercentByDisk[$diskNumber] = 100.0
                    $wipeState.DetailByDisk[$diskNumber] = 'Clone completed'
                    if (-not $wipeState.CompletedDisks.Contains($diskNumber)) {
                        [void]$wipeState.CompletedDisks.Add($diskNumber)
                    }
                } elseif ($record.Type -eq 'Error') {
                    $message = "Disk ${diskNumber}: $($record.Error)"
                    if (-not $wipeState.Errors.Contains($message)) {
                        $wipeState.Errors.Add($message)
                    }
                }
            }
        }
    }

    $updateWipeProgressDisplay = {
        if ($wipeState.PercentByDisk.Count -eq 0) { return }

        $totalPercent = 0.0
        foreach ($value in $wipeState.PercentByDisk.Values) {
            $totalPercent += [double]$value
        }
        $overallPercent = $totalPercent / [Math]::Max(1, $wipeState.PercentByDisk.Count)
        if ($wipeState.Mode -eq 'Clone') {
            $status.Text = ("Clone running - overall {0:N2}%" -f $overallPercent)
        } else {
            $status.Text = if ($wipeState.Parallel) { ("Parallel wipe running - overall {0:N2}%" -f $overallPercent) } else { ("Wipe running - overall {0:N2}%" -f $overallPercent) }
        }
        $progress.Value = [int][Math]::Max(0, [Math]::Min(10000, [Math]::Round($overallPercent * 100)))

        $detailParts = New-Object System.Collections.Generic.List[string]
        foreach ($diskNumber in ($wipeState.PercentByDisk.Keys | Sort-Object)) {
            $latestDetail = [string]$wipeState.DetailByDisk[$diskNumber]
            $passText = Get-RegexGroupValue -Text $latestDetail -Pattern 'Pass (?<pass>\d+/\d+)' -GroupName 'pass'
            $etaText = Get-RegexGroupValue -Text $latestDetail -Pattern 'ETA (?<eta>[^|]+)' -GroupName 'eta'
            $speedText = Get-RegexGroupValue -Text $latestDetail -Pattern '\| (?<speed>[0-9.,]+ [KMG]?B/s) \|' -GroupName 'speed'
            if ($latestDetail -eq 'Completed' -or $latestDetail -eq 'Clone completed') {
                $detailParts.Add(("D{0}: complete" -f $diskNumber))
                continue
            }
            if ([string]::IsNullOrWhiteSpace($passText)) { $passText = '-' }
            if ([string]::IsNullOrWhiteSpace($etaText)) { $etaText = 'calculating' }
            $line = "D{0}: {1:N1}% P{2} ETA {3}" -f $diskNumber, [double]$wipeState.PercentByDisk[$diskNumber], $passText, $etaText.Trim()
            if (-not [string]::IsNullOrWhiteSpace($speedText)) {
                $line = "$line $speedText"
            }
            $detailParts.Add($line)
        }
        $progressDetails.Text = ((Format-ProgressGridText -Items @($detailParts) -Columns 3 -ColumnWidth 36) + [Environment]::NewLine + "Updated $(Get-Date -Format 'HH:mm:ss')")
    }

    $finishWipeRun = {
        param([string]$Outcome)

        $Script:WipeTimer.Stop()
        foreach ($jobInfo in @($wipeState.Jobs)) {
            Receive-Job -Job $jobInfo.Job -ErrorAction SilentlyContinue | Out-Null
            Remove-Job -Job $jobInfo.Job -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $jobInfo.CancelPath -Force -ErrorAction SilentlyContinue
        }

        $wipeState.Active = $false
        $wipeState.Jobs.Clear()
        $wipeState.Queue.Clear()
        $wipeState.CancelPaths.Clear()
        $cancellationToken.Remove('CancelPaths')
        & $setWipeControlsEnabled $true

        $operationName = if ($wipeState.Mode -eq 'Clone') { 'Clone' } else { 'Wipe' }
        $partialText = if ($wipeState.Mode -eq 'Clone') { 'One or more destination disks may be partially cloned.' } else { 'The selected disk may need to be wiped again before reuse.' }

        if ($Outcome -eq 'Canceled') {
            Write-Log 'CANCELED: Operation canceled by user.'
            $status.Text = "$operationName canceled. Review log: $Script:LogPath"
            $progressDetails.Text = "Canceled before completion. $partialText"
            [Windows.Forms.MessageBox]::Show("Operation canceled by user. $partialText", $Script:AppName, 'OK', 'Warning') | Out-Null
        } elseif ($wipeState.Errors.Count -gt 0) {
            $errorText = ($wipeState.Errors -join [Environment]::NewLine)
            Write-Log "ERROR: $errorText"
            $status.Text = "$operationName failed. Review log: $Script:LogPath"
            $progressDetails.Text = $errorText
            [Windows.Forms.MessageBox]::Show($errorText, $Script:AppName, 'OK', 'Error') | Out-Null
        } elseif ($wipeState.Mode -eq 'Clone') {
            $status.Text = 'Disk clone operation completed.'
            $progressDetails.Text = 'Clone completed. Destination disks remain offline to avoid duplicate-signature conflicts. Refreshing disk list...'
            [Windows.Forms.MessageBox]::Show('Disk clone operation completed. Destination disks remain offline to avoid duplicate-signature conflicts. Review the log for details.', $Script:AppName, 'OK', 'Information') | Out-Null
            & $refreshData
        } else {
            $status.Text = 'Selected disk wipe operation completed.'
            $progressDetails.Text = 'Completed. Refreshing disk list...'
            [Windows.Forms.MessageBox]::Show('Selected disk wipe operation completed. Review the log for details.', $Script:AppName, 'OK', 'Information') | Out-Null
            & $refreshData
        }
    }

    $Script:WipeTimer = New-Object Windows.Forms.Timer
    $Script:WipeTimer.Interval = 750
    $Script:WipeTimer.Add_Tick({
        if (-not $wipeState.Active) { return }

        if ($cancellationToken.CancelRequested) {
            foreach ($cancelPath in @($wipeState.CancelPaths)) {
                if (-not [string]::IsNullOrWhiteSpace($cancelPath) -and -not (Test-Path -LiteralPath $cancelPath)) {
                    New-Item -Path $cancelPath -ItemType File -Force | Out-Null
                }
            }
        }

        & $startQueuedWipeJobs
        & $processWipeRecords
        & $updateWipeProgressDisplay

        $running = @($wipeState.Jobs | Where-Object { $_.Job.State -in @('NotStarted', 'Running') })
        if ($wipeState.Queue.Count -eq 0 -and $running.Count -eq 0) {
            & $processWipeRecords
            if ($cancellationToken.CancelRequested) {
                & $finishWipeRun 'Canceled'
            } else {
                & $finishWipeRun 'Completed'
            }
        }
    })

    $refreshData = {
        & $startDiskRefresh $true 'Scanning for hardware changes'
    }

    $grid.add_CellFormatting({
        param($sender, $eventArgs)

        if ($eventArgs.RowIndex -lt 0) { return }
        if ($eventArgs.ColumnIndex -gt 0) { return }
        $row = $sender.Rows[$eventArgs.RowIndex].DataBoundItem
        if (-not $row) { return }

        if ($row.IsSystem -or $row.IsBoot) {
            $sender.Rows[$eventArgs.RowIndex].DefaultCellStyle.BackColor = [Drawing.Color]::MistyRose
        } elseif ($row.LockReason -match 'BASELINE') {
            $sender.Rows[$eventArgs.RowIndex].DefaultCellStyle.BackColor = [Drawing.Color]::LemonChiffon
        } elseif ($row.IsUsb) {
            $sender.Rows[$eventArgs.RowIndex].DefaultCellStyle.BackColor = [Drawing.Color]::Honeydew
        } else {
            $sender.Rows[$eventArgs.RowIndex].DefaultCellStyle.BackColor = [Drawing.Color]::White
        }
    })

    $grid.add_CellValueChanged({
        param($sender, $eventArgs)

        if ($eventArgs.RowIndex -lt 0 -or $eventArgs.ColumnIndex -lt 0) { return }
        $columnName = $sender.Columns[$eventArgs.ColumnIndex].Name
        $row = $sender.Rows[$eventArgs.RowIndex].DataBoundItem
        if (-not $row) { return }

        if ($columnName -eq 'Selected' -and $row.Selected -and ($row.LockReason -and -not $row.Unlocked)) {
            $row.Selected = $false
            $source.ResetBindings($false)
            [Windows.Forms.MessageBox]::Show(
                "Disk $($row.Number) is locked: $($row.LockReason). Use Unlock selected first if this is truly the client drive you intend to sanitize.",
                $Script:AppName,
                [Windows.Forms.MessageBoxButtons]::OK,
                [Windows.Forms.MessageBoxIcon]::Warning
            ) | Out-Null
        }

        & $updateMethodDetails
    })

    $grid.add_CurrentCellDirtyStateChanged({
        param($sender, $eventArgs)
        if ($sender.IsCurrentCellDirty) {
            $sender.CommitEdit([Windows.Forms.DataGridViewDataErrorContexts]::Commit) | Out-Null
        }
    })

    $grid.add_DataError({
        param($sender, $eventArgs)
        $eventArgs.ThrowException = $false
    })

    $refreshButton.Add_Click($refreshData)

    $settingsButton.Add_Click({
        $Script:CurrentSettings = Show-SettingsDialog -Settings $Script:CurrentSettings
        $status.Text = 'Settings saved.'
    })

    $projectManagerButton.Add_Click({
        $selectedProject = Show-ProjectManagementDialog -CurrentProject $Script:ActiveProject -Settings $Script:CurrentSettings
        if ($selectedProject) {
            $Script:ActiveProject = $selectedProject
            if ($Script:ActiveProject.Status -eq 'Open') {
                $status.Text = 'Active project selected. Successful wipes will be added to this project.'
            } else {
                $status.Text = 'Selected project is closed. Reopen it before adding more drives.'
            }
        }
        & $updateProjectLabel
    })

    $methodBox.Add_SelectedIndexChanged({
        & $updateMethodDetails
    })

    $formatAfter.Add_CheckedChanged({
        & $updateMethodDetails
    })

    $applyBulkButton.Add_Click({
        $grid.EndEdit()
        $checkedRows = @($source.DataSource | Where-Object { $_.Selected })
        if ($checkedRows.Count -eq 0) {
            [Windows.Forms.MessageBox]::Show('Check one or more disk rows first.', $Script:AppName, 'OK', 'Information') | Out-Null
            return
        }

        foreach ($row in $checkedRows) {
            $row.PerDriveMethod = [string]$methodBox.SelectedItem
            $row.PerDriveFileSystem = [string]$fsBox.SelectedItem
            $row.PerDriveVolumeLabel = $labelBox.Text
            $row.PerDriveFormatAfterWipe = if ($formatAfter.Checked) { 'Yes' } else { 'No' }
        }

        $source.ResetBindings($false)
        $status.Text = 'Bulk options applied to checked disk rows.'
        & $updateMethodDetails
    })

    $clearOverridesButton.Add_Click({
        $grid.EndEdit()
        $checkedRows = @($source.DataSource | Where-Object { $_.Selected })
        if ($checkedRows.Count -eq 0) {
            [Windows.Forms.MessageBox]::Show('Check one or more disk rows first.', $Script:AppName, 'OK', 'Information') | Out-Null
            return
        }

        foreach ($row in $checkedRows) {
            $row.PerDriveMethod = $Script:BulkOptionText
            $row.PerDriveFileSystem = $Script:BulkOptionText
            $row.PerDriveVolumeLabel = ''
            $row.PerDriveFormatAfterWipe = $Script:BulkOptionText
        }

        $source.ResetBindings($false)
        $status.Text = 'Checked disk rows now use the bulk options panel.'
        & $updateMethodDetails
    })

    $cancelButton.Add_Click({
        $cancellationToken.CancelRequested = $true
        foreach ($cancelPath in @($wipeState.CancelPaths)) {
            if (-not [string]::IsNullOrWhiteSpace($cancelPath) -and -not (Test-Path -LiteralPath $cancelPath)) {
                New-Item -Path $cancelPath -ItemType File -Force | Out-Null
            }
        }
        $cancelButton.Enabled = $false
        $status.Text = 'Cancel requested. Waiting for the current disk operation to stop safely...'
        $progressDetails.Text = if ($wipeState.Mode -eq 'Clone') {
            'Cancel requested. Disk clone stops at the next copy chunk boundary; destination disks may contain a partial clone.'
        } else {
            'Cancel requested. Overwrite passes stop at the next chunk boundary; format cmdlets stop when Windows returns control.'
        }
        Write-Log 'Cancel requested by user.'
    })

    $unlockButton.Add_Click({
        $selectedGridRows = @($grid.SelectedRows | ForEach-Object { $_.DataBoundItem } | Where-Object { $_ })
        if ($selectedGridRows.Count -eq 0) {
            [Windows.Forms.MessageBox]::Show('Select one or more locked disk rows first.', $Script:AppName, 'OK', 'Information') | Out-Null
            return
        }

        $names = ($selectedGridRows | ForEach-Object { "Disk $($_.Number) $($_.FriendlyName) $($_.Size)" }) -join [Environment]::NewLine
        $ok = Show-ConfirmTextDialog -Title 'Unlock protected disk selection' -RequiredText 'UNLOCK' -Message "Unlocking allows these disks to be selected for wiping:$([Environment]::NewLine)$names$([Environment]::NewLine)$([Environment]::NewLine)Type UNLOCK to continue."
        if (-not $ok) { return }

        foreach ($row in $selectedGridRows) {
            if ($row.IsSystem -or $row.IsBoot) {
                [Windows.Forms.MessageBox]::Show("Disk $($row.Number) is a system/boot disk and cannot be unlocked.", $Script:AppName, 'OK', 'Error') | Out-Null
            } else {
                $row.Unlocked = $true
                if ($row.LockReason -eq '') {
                    $row.LockReason = 'UNLOCKED'
                } else {
                    $row.LockReason = "$($row.LockReason), UNLOCKED"
                }
            }
        }
        $source.ResetBindings($false)
        $status.Text = 'Selected non-system disks unlocked for this session.'
        & $updateMethodDetails
    })

    $baselineButton.Add_Click({
        $ok = Show-ConfirmTextDialog -Title 'Reset protected baseline' -RequiredText 'BASELINE' -Message "This will replace the protected-disk baseline with the disks currently attached to this computer. Use this when setting up the bench machine, not while client wipe drives are attached.$([Environment]::NewLine)$([Environment]::NewLine)Type BASELINE to continue."
        if (-not $ok) { return }

        $current = @(Get-CurrentDiskInventory)
        Save-ProtectedBaseline -Rows $current
        $status.Text = 'Protected baseline reset. Refreshing disk list.'
        & $refreshData
    })

    $diagnosticReportButton.Add_Click({
        $grid.EndEdit()
        try {
            $diagnosticRows = @($source.DataSource)
            if ($diagnosticRows.Count -eq 0) {
                [Windows.Forms.MessageBox]::Show('No disks are currently listed. Refresh disks first.', $Script:AppName, 'OK', 'Information') | Out-Null
                return
            }

            $status.Text = 'Opening disk health diagnostics...'
            $progressDetails.Text = 'Reading Windows storage health and reliability counters. Some USB bridges may not expose SMART or NVMe details.'
            [Windows.Forms.Application]::DoEvents()
            if ([string]::IsNullOrWhiteSpace((Find-SmartctlPath))) {
                $progressDetails.Text = 'smartctl.exe is not installed. Installing smartmontools automatically, then the report will continue.'
                [Windows.Forms.Application]::DoEvents()
                [void](Install-Smartmontools -StatusCallback {
                    param([string]$Message)
                    $status.Text = 'Preparing disk health diagnostics...'
                    $progressDetails.Text = $Message
                    [Windows.Forms.Application]::DoEvents()
                })
            }
            Show-DiskHealthConsole -Rows $diagnosticRows -Settings $Script:CurrentSettings
            $status.Text = 'Disk health diagnostics closed.'
            $progressDetails.Text = 'Use Disk health report to reopen diagnostics or generate another selected-drive report.'
        } catch {
            $status.Text = 'Disk health diagnostic report failed.'
            $progressDetails.Text = $_.Exception.Message
            [Windows.Forms.MessageBox]::Show($_.Exception.Message, $Script:AppName, 'OK', 'Error') | Out-Null
        }
    })

    $cloneButton.Add_Click({
        $grid.EndEdit()
        $cloneSelection = Show-CloneManagementDialog -Rows @($source.DataSource)
        if (-not $cloneSelection) {
            return
        }

        $sourceRow = $cloneSelection.SourceRow
        $sourceRows = @($sourceRow)
        $destinationRows = @($cloneSelection.DestinationRows)
        $cloneMode = [string](Get-ObjectPropertyValue -InputObject $cloneSelection -Name 'CloneMode' -Default 'Full disk byte-for-byte')
        $sourceDiskNumber = [int]$sourceRow.Number
        $sourceSizeBytes = [UInt64]$sourceRow.SizeBytes
        [UInt64]$requiredCloneBytes = $sourceSizeBytes
        $requiredSizeText = $sourceRow.Size
        if ($cloneMode -in @('Used-space data copy', 'Windows bootable smart clone')) {
            $requiredCloneBytes = [UInt64](Get-ObjectPropertyValue -InputObject $sourceRow -Name 'UsedSpaceBytes' -Default 0)
            $requiredSizeText = [string](Get-ObjectPropertyValue -InputObject $sourceRow -Name 'UsedSpace' -Default (Get-DiskSizeText -Bytes $requiredCloneBytes))
            if ($requiredCloneBytes -eq 0) {
                [Windows.Forms.MessageBox]::Show("The selected source disk does not show any mounted used space. $cloneMode requires a source volume with a drive letter. Use full disk byte-for-byte clone instead.", $Script:AppName, 'OK', 'Information') | Out-Null
                return
            }
            $requiredCloneBytes = [UInt64][Math]::Max([double]1GB, [double]$requiredCloneBytes * 1.05)
        }
        $sameDiskTargets = @($destinationRows | Where-Object { [int]$_.Number -eq $sourceDiskNumber })
        if ($sameDiskTargets.Count -gt 0) {
            [Windows.Forms.MessageBox]::Show('The clone source disk cannot also be a destination disk.', $Script:AppName, 'OK', 'Error') | Out-Null
            return
        }

        $blockedSource = @($sourceRows | Where-Object { ($_.IsSystem -or $_.IsBoot) -or ($_.LockReason -and -not $_.Unlocked) })
        $blockedTargets = @($destinationRows | Where-Object { ($_.IsSystem -or $_.IsBoot) -or ($_.LockReason -and -not $_.Unlocked) })
        if ($blockedSource.Count -gt 0 -or $blockedTargets.Count -gt 0) {
            [Windows.Forms.MessageBox]::Show('The clone source and all clone targets must be non-system disks and unlocked before cloning.', $Script:AppName, 'OK', 'Error') | Out-Null
            return
        }

        $tooSmall = @($destinationRows | Where-Object { [UInt64]$_.SizeBytes -lt $requiredCloneBytes })
        if ($tooSmall.Count -gt 0) {
            $tooSmallText = ($tooSmall | ForEach-Object { "Disk $($_.Number) | $($_.FriendlyName) | $($_.Size)" }) -join [Environment]::NewLine
            [Windows.Forms.MessageBox]::Show("One or more clone target disks are smaller than the required clone size ($requiredSizeText):$([Environment]::NewLine)$tooSmallText", $Script:AppName, 'OK', 'Error') | Out-Null
            return
        }

        $destinationSummary = ($destinationRows | ForEach-Object {
            "Disk $($_.Number) | $($_.FriendlyName) | $($_.Size) | $($_.BusType) | $($_.SerialNumber)"
        }) -join [Environment]::NewLine
        $operationDescription = if ($cloneMode -eq 'Used-space data copy') {
            "This will erase the selected destination disk(s), create a fresh NTFS data volume, and copy files from the mounted source volume(s). This is faster, but it is not a bootable/exact disk clone and does not preserve partition layout."
        } elseif ($cloneMode -eq 'Windows bootable smart clone') {
            "This will erase the selected destination disk(s), recreate a basic GPT/UEFI Windows boot layout, copy the mounted Windows volume, and rebuild boot files with bcdboot. This is faster than a full sector clone, but it only supports attached Windows GPT/UEFI source disks with a mounted Windows partition."
        } else {
            'This will overwrite the selected destination disk(s) with a byte-for-byte copy of the full source disk, including unused space.'
        }
        $warning = "$operationDescription$([Environment]::NewLine)$([Environment]::NewLine)Mode: $cloneMode$([Environment]::NewLine)$([Environment]::NewLine)Source:$([Environment]::NewLine)Disk $($sourceRow.Number) | $($sourceRow.FriendlyName) | $($sourceRow.Size) | used $($sourceRow.UsedSpace) | $($sourceRow.BusType) | $($sourceRow.SerialNumber)$([Environment]::NewLine)$([Environment]::NewLine)Destinations that will be destroyed:$([Environment]::NewLine)$destinationSummary$([Environment]::NewLine)$([Environment]::NewLine)Destination disks are left offline afterward to avoid duplicate-signature conflicts. There is no undo."

        $first = [Windows.Forms.MessageBox]::Show($warning, 'Confirm destructive disk clone', [Windows.Forms.MessageBoxButtons]::YesNo, [Windows.Forms.MessageBoxIcon]::Warning)
        if ($first -ne [Windows.Forms.DialogResult]::Yes) { return }

        $typed = Show-ConfirmTextDialog -Title 'Final clone confirmation required' -RequiredText 'CLONE' -Message "Final confirmation for destructive disk clone.$([Environment]::NewLine)$([Environment]::NewLine)Type CLONE exactly to overwrite the destination drives."
        if (-not $typed) { return }

        & $setWipeControlsEnabled $false
        $cancellationToken.CancelRequested = $false
        $progress.Value = 0
        $status.Text = 'Starting disk clone operation...'
        $progressDetails.Text = 'Starting clone...'

        $wipeState.Active = $true
        $wipeState.Mode = 'Clone'
        $wipeState.Parallel = $false
        $wipeState.Queue.Clear()
        $wipeState.Jobs.Clear()
        $wipeState.PercentByDisk.Clear()
        $wipeState.DetailByDisk.Clear()
        $wipeState.RowByDisk.Clear()
        $wipeState.CompletedDisks.Clear()
        $wipeState.Errors.Clear()
        $wipeState.CancelPaths.Clear()
        $wipeState.Method = $cloneMode
        $wipeState.FileSystem = ''
        $wipeState.VolumeLabel = ''
        $wipeState.FormatAfterWipe = $false

        foreach ($row in $destinationRows) {
            $diskNumber = [int]$row.Number
            $wipeState.RowByDisk[$diskNumber] = $row
            $wipeState.PercentByDisk[$diskNumber] = 0.0
            $wipeState.DetailByDisk[$diskNumber] = 'Queued clone target'
        }

        Write-Log "Starting disk clone. Mode=$cloneMode; Source=$sourceDiskNumber; Destinations=$(@($destinationRows.Number) -join ', '); RequiredSize=$requiredSizeText; SourceSize=$(Get-DiskSizeText -Bytes $sourceSizeBytes)"
        & $startCloneWorkerJob $sourceRow $destinationRows $cloneMode
        & $updateWipeProgressDisplay
        $Script:WipeTimer.Start()
    })

    $wipeButton.Add_Click({
        $grid.EndEdit()
        $selected = @($source.DataSource | Where-Object { $_.Selected })
        if ($selected.Count -eq 0) {
            [Windows.Forms.MessageBox]::Show('Select at least one disk to wipe.', $Script:AppName, 'OK', 'Information') | Out-Null
            return
        }

        $blocked = @($selected | Where-Object { ($_.IsSystem -or $_.IsBoot) -or ($_.LockReason -and -not $_.Unlocked) })
        if ($blocked.Count -gt 0) {
            [Windows.Forms.MessageBox]::Show("One or more selected disks are still locked or are system disks. Refusing to continue.", $Script:AppName, 'OK', 'Error') | Out-Null
            return
        }

        if (-not $Script:ActiveProject -or $Script:ActiveProject.Status -ne 'Open') {
            $createProject = [Windows.Forms.MessageBox]::Show(
                "No active project is open. Successful wipes will not be added to a certificate unless an active project exists.$([Environment]::NewLine)$([Environment]::NewLine)Would you like to create and activate a project before continuing?",
                'Create project before wiping?',
                [Windows.Forms.MessageBoxButtons]::YesNo,
                [Windows.Forms.MessageBoxIcon]::Question
            )

            if ($createProject -eq [Windows.Forms.DialogResult]::Yes) {
                $newProject = Show-NewProjectDialog
                if (-not $newProject) {
                    $status.Text = 'Wipe not started. Project creation was canceled.'
                    $progressDetails.Text = 'Create and activate a project, or start the wipe again and choose No to continue without project tracking.'
                    return
                }

                $Script:ActiveProject = $newProject
                & $updateProjectLabel
                $status.Text = 'Project created and activated. Continuing wipe confirmation.'
            }
        }

        $method = [string]$methodBox.SelectedItem
        $bulkFileSystem = [string]$fsBox.SelectedItem
        $bulkVolumeLabel = $labelBox.Text
        $bulkFormatAfterWipe = [bool]$formatAfter.Checked
        $diskSummary = ($selected | ForEach-Object {
            $options = Get-ResolvedWipeOptionsForRow -Row $_ -BulkMethod $method -BulkFileSystem $bulkFileSystem -BulkVolumeLabel $bulkVolumeLabel -BulkFormatAfterWipe $bulkFormatAfterWipe
            $postFormatText = if ($options.FormatAfterWipe) { 'post-format yes' } else { 'post-format no' }
            "Disk $($_.Number) | $($_.FriendlyName) | $($_.Size) | $($_.BusType) | $($_.SerialNumber) | $($options.Method), $($options.FileSystem), label '$($options.VolumeLabel)', $postFormatText"
        }) -join [Environment]::NewLine
        $warning = "This will permanently destroy data on:$([Environment]::NewLine)$diskSummary$([Environment]::NewLine)$([Environment]::NewLine)Rows set to '$Script:BulkOptionText' use the bulk options panel. There is no undo."

        $first = [Windows.Forms.MessageBox]::Show($warning, 'Confirm destructive wipe', [Windows.Forms.MessageBoxButtons]::YesNo, [Windows.Forms.MessageBoxIcon]::Warning)
        if ($first -ne [Windows.Forms.DialogResult]::Yes) { return }

        $typed = Show-ConfirmTextDialog -Title 'Final confirmation required' -RequiredText 'FORMAT' -Message "Final confirmation for destructive disk wipe.$([Environment]::NewLine)$([Environment]::NewLine)Type FORMAT exactly to start wiping the selected drives."
        if (-not $typed) { return }

        & $setWipeControlsEnabled $false
        $cancellationToken.CancelRequested = $false
        $progress.Value = 0
        $status.Text = 'Starting wipe operation...'
        $progressDetails.Text = 'Starting...'

        $wipeState.Active = $true
        $wipeState.Mode = 'Wipe'
        $wipeState.Parallel = [bool]($parallelMode.Checked -and $selected.Count -gt 1)
        $wipeState.Queue.Clear()
        $wipeState.Jobs.Clear()
        $wipeState.PercentByDisk.Clear()
        $wipeState.DetailByDisk.Clear()
        $wipeState.RowByDisk.Clear()
        $wipeState.CompletedDisks.Clear()
        $wipeState.Errors.Clear()
        $wipeState.CancelPaths.Clear()
        $wipeState.Method = $method
        $wipeState.FileSystem = $bulkFileSystem
        $wipeState.VolumeLabel = $bulkVolumeLabel
        $wipeState.FormatAfterWipe = $bulkFormatAfterWipe

        foreach ($row in $selected) {
            $diskNumber = [int]$row.Number
            [void]$wipeState.Queue.Add($row)
            $wipeState.RowByDisk[$diskNumber] = $row
            $wipeState.PercentByDisk[$diskNumber] = 0.0
            $wipeState.DetailByDisk[$diskNumber] = 'Queued'
        }

        $resolvedPlanText = ($selected | ForEach-Object {
            $options = Get-ResolvedWipeOptionsForRow -Row $_ -BulkMethod $method -BulkFileSystem $bulkFileSystem -BulkVolumeLabel $bulkVolumeLabel -BulkFormatAfterWipe $bulkFormatAfterWipe
            "Disk $($_.Number): Method=$($options.Method); FileSystem=$($options.FileSystem); Label=$($options.VolumeLabel); FormatAfterWipe=$($options.FormatAfterWipe)"
        }) -join ' | '
        Write-Log "Starting async wipe plan. Parallel=$($wipeState.Parallel); $resolvedPlanText"
        & $startQueuedWipeJobs
        & $updateWipeProgressDisplay
        $Script:WipeTimer.Start()
    })

    & $resizeLowerLayout
    & $refreshComboChoices
    & $updateMethodDetails
    $Script:RefreshTimer.Start()

    $form.Add_Resize({
        & $resizeLowerLayout
    })

    $form.Add_FormClosing({
        param($sender, $eventArgs)
        if ($wipeState.Active) {
            $eventArgs.Cancel = $true
            if (-not $cancellationToken.CancelRequested) {
                $cancelButton.PerformClick()
            }
            [Windows.Forms.MessageBox]::Show('A disk operation is still running. Cancel has been requested; wait for cleanup to finish before closing MassWipe.', $Script:AppName, 'OK', 'Warning') | Out-Null
        }

        if (-not $eventArgs.Cancel -and $refreshState.Active) {
            if ($refreshState.Job) {
                Stop-Job -Job $refreshState.Job -ErrorAction SilentlyContinue
                Remove-Job -Job $refreshState.Job -Force -ErrorAction SilentlyContinue
            }
            $refreshState.Active = $false
        }

        if (-not $eventArgs.Cancel -and $Script:RefreshTimer) {
            $Script:RefreshTimer.Stop()
        }
    })

    $form.Add_Shown({
        & $resizeLowerLayout
        & $startDiskRefresh $false 'Loading disk list'
        $form.Activate()
    })
    [void]$form.ShowDialog()
}

if ($env:MASSWIPE_LIBRARY_ONLY -ne '1') {
    Start-MassWipeGui
}
