#Requires -PSEdition Desktop
#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Offline Middleware APM setup for .NET apps on IIS (OpenTelemetry .NET auto-instrumentation).

.DESCRIPTION
    Needs no internet access. The only file to bring along is the OpenTelemetry
    Windows release archive:

        opentelemetry-dotnet-instrumentation-windows.zip
        https://github.com/open-telemetry/opentelemetry-dotnet-instrumentation/releases/download/<VERSION>/opentelemetry-dotnet-instrumentation-windows.zip

    Run with -DetectOnly first (no zip needed): it inspects the chosen App Pools
    and prints which <VERSION> to download.

    The script does what Install-OpenTelemetryCore from the OpenTelemetry
    PowerShell module does (extract, register the .NET Framework assemblies in the
    GAC, set OTEL_DOTNET_AUTO_INSTALL_DIR), so OpenTelemetry.DotNet.Auto.psm1 is
    not needed, then sets the instrumentation variables on each App Pool the same
    way as iis-full-instrumentation-naming.ps1.

.EXAMPLE
    # 1. Dry run: what would be instrumented, and which OTel version to download
    .\iis-offline-instrumentation.ps1 -DetectOnly -AppPools "MyPool"

.EXAMPLE
    # 2. Install and instrument (unattended)
    .\iis-offline-instrumentation.ps1 -ZipPath C:\otel-offline\opentelemetry-dotnet-instrumentation-windows.zip `
        -OtlpEndpoint "http://collector-host:9320" -ApiKey "<MW_API_KEY>" -AppPools "MyPool"

.EXAMPLE
    # Remove everything again
    .\iis-offline-instrumentation.ps1 -Uninstall -AppPools all
#>
param(
    # Path to opentelemetry-dotnet-instrumentation-windows.zip. Defaults to the
    # file of that name next to this script.
    [string]$ZipPath,

    # OTLP/HTTP endpoint, e.g. http://<mw-agent-or-collector>:9320 or https://<uid>.middleware.io:443
    [string]$OtlpEndpoint = $env:OTEL_EXPORTER_OTLP_ENDPOINT,

    # Middleware ingestion API key. Optional when exporting through a mw-agent.
    [string]$ApiKey = $env:OTEL_EXPORTER_OTLP_API_KEY,

    # App Pool name(s) to (un)instrument, or "all". Omit to choose interactively.
    [string[]]$AppPools,

    # Read-only: report pools, assembly bindings and which OTel version to use.
    [switch]$DetectOnly,

    # Instrument even if the zip's OTel version needs newer Microsoft.Extensions.*
    # assemblies than the applications bind. Can break the sites with HTTP 500.
    [switch]$SkipCompatibilityCheck,

    # Remove the instrumentation from the chosen App Pools and uninstall OTel.
    [switch]$Uninstall,

    # OpenTelemetry's own log level (C:\otel-logs). debug is very verbose.
    [ValidateSet("none", "error", "warn", "info", "debug")]
    [string]$LogLevel = "info",

    [string]$InstallDir = (Join-Path $env:ProgramFiles "OpenTelemetry .NET AutoInstrumentation")
)

$ErrorActionPreference = "Stop"
$nonInteractive = $AppPools -and @($AppPools).Count -gt 0
$AppCmd = "$env:SystemRoot\System32\inetsrv\appcmd.exe"
$ReleaseUrlTemplate = "https://github.com/open-telemetry/opentelemetry-dotnet-instrumentation/releases/download/{0}/opentelemetry-dotnet-instrumentation-windows.zip"
$OtelLogDir = "C:\otel-logs"

# -----------------------------------------------------------------------------
# OpenTelemetry release compatibility (kept in step with
# iis-full-instrumentation-naming.ps1). Highest Microsoft.Extensions.* /
# System.Diagnostics.DiagnosticSource version each release rewrites references
# to. An app that binds these lower than the release needs fails at startup.
# -----------------------------------------------------------------------------
$OtelReleaseBaselines = [ordered]@{
    "v1.17.0" = "10.0.0.12"
    "v1.16.0" = "10.0.0.9"
    "v1.15.0" = "10.0.0.7"
    "v1.14.1" = "10.0.0.2"
    "v1.13.0" = "10.0.0.0"
    "v1.12.0" = "9.0.0.6"
    "v1.11.0" = "9.0.0.2"
    "v1.10.0" = "9.0.0.1"
    "v1.9.0"  = "8.0.0.2"
}
$NewestOtelVersion = @($OtelReleaseBaselines.Keys)[0]
$OldestOtelVersion = @($OtelReleaseBaselines.Keys)[-1]

$TrackedAssemblies = @(
    "Microsoft.Extensions.Configuration",
    "Microsoft.Extensions.Configuration.Abstractions",
    "Microsoft.Extensions.Configuration.Binder",
    "Microsoft.Extensions.Configuration.EnvironmentVariables",
    "Microsoft.Extensions.DependencyInjection",
    "Microsoft.Extensions.DependencyInjection.Abstractions",
    "Microsoft.Extensions.Diagnostics.Abstractions",
    "Microsoft.Extensions.Logging",
    "Microsoft.Extensions.Logging.Abstractions",
    "Microsoft.Extensions.Logging.Configuration",
    "Microsoft.Extensions.Options",
    "Microsoft.Extensions.Options.ConfigurationExtensions",
    "Microsoft.Extensions.Primitives",
    "System.Diagnostics.DiagnosticSource"
)

$OtelProfilerClsid = "{918728DD-259F-4A6A-AC2B-B85E1B658318}"

# Machine-level OpenTelemetry settings left behind by earlier installs; any of
# them would apply to every .NET process on the box, not just the chosen pools.
$MachineOtelVars = @(
    "OTEL_DOTNET_AUTO_INSTRUMENTATION_ENABLED", "OTEL_DOTNET_AUTO_LOG_DIRECTORY", "OTEL_DOTNET_AUTO_LOG_LEVEL",
    "OTEL_DOTNET_AUTO_TRACES_ENABLED", "OTEL_DOTNET_AUTO_METRICS_ENABLED", "OTEL_DOTNET_AUTO_LOGS_ENABLED",
    "OTEL_DOTNET_AUTO_NETFX_RUNTIME", "OTEL_EXPORTER_OTLP_ENDPOINT", "OTEL_EXPORTER_OTLP_PROTOCOL",
    "OTEL_EXPORTER_OTLP_HEADERS"
)
# Machine-level profiler variables, keyed by the variable that names the
# profiler. A group is cleared only when it is OpenTelemetry's profiler (or no
# profiler is named), so another vendor's .NET agent keeps working.
$MachineProfilerVars = [ordered]@{
    "COR_PROFILER"     = @("COR_ENABLE_PROFILING", "COR_PROFILER", "COR_PROFILER_PATH", "COR_PROFILER_PATH_32", "COR_PROFILER_PATH_64")
    "CORECLR_PROFILER" = @("CORECLR_ENABLE_PROFILING", "CORECLR_PROFILER", "CORECLR_PROFILER_PATH", "CORECLR_PROFILER_PATH_32", "CORECLR_PROFILER_PATH_64")
}
$MachineVarsToClear = @($MachineOtelVars) + @($MachineProfilerVars.Values | ForEach-Object { $_ }) + "DOTNET_STARTUP_HOOKS"

# Pool-level variables this script owns (set on install, removed on uninstall).
$PoolVarNames = @(
    "OTEL_SERVICE_NAME", "OTEL_EXPORTER_OTLP_ENDPOINT", "OTEL_EXPORTER_OTLP_PROTOCOL", "OTEL_EXPORTER_OTLP_HEADERS",
    "OTEL_DOTNET_AUTO_INSTALL_DIR", "OTEL_DOTNET_AUTO_HOME", "OTEL_TRACES_EXPORTER", "OTEL_METRICS_EXPORTER",
    "OTEL_LOGS_EXPORTER", "OTEL_DOTNET_AUTO_TRACES_ENABLED", "OTEL_DOTNET_AUTO_METRICS_ENABLED",
    "OTEL_DOTNET_AUTO_LOGS_ENABLED", "OTEL_DOTNET_AUTO_HOST_RESOURCE_DETECTOR_ENABLED",
    "OTEL_DOTNET_AUTO_LOG_DIRECTORY", "OTEL_DOTNET_AUTO_LOG_LEVEL", "OTEL_DOTNET_AUTO_INSTRUMENTATION_ENABLED",
    "OTEL_BSP_SCHEDULE_DELAY", "OTEL_BSP_MAX_EXPORT_BATCH_SIZE"
) + $MachineVarsToClear | Sort-Object -Unique

# =============================================================================
# Helpers
# =============================================================================
function Write-Step([string]$Text) { Write-Host "`n========== $Text ==========" -ForegroundColor Yellow }

function Get-NetFxRelease {
    try {
        return [int](Get-ItemPropertyValue -LiteralPath 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -Name Release)
    } catch { return 0 }
}

# Same mapping as Register-AssembliesInGAC in OpenTelemetry.DotNet.Auto.psm1.
function Get-NetFxGacFolder([int]$Release) {
    if ($Release -ge 461808) { return "net472" }
    if ($Release -ge 461308) { return "net471" }
    if ($Release -ge 460798) { return "net47" }
    if ($Release -ge 394802) { return "net462" }
    return $null
}

# Name -> value of the App Pool's environment variables.
function Get-AppPoolEnvVars([string]$AppPoolName) {
    $vars = [ordered]@{}
    try {
        $configXml = (& $AppCmd list apppool "$AppPoolName" /config 2>$null) -join "`n"
        if (-not $configXml) { return $vars }
        $node = ([xml]$configXml).add.environmentVariables
        if (-not $node) { return $vars }
        foreach ($e in @($node.add)) { if ($e.name) { $vars[$e.name] = $e.value } }
    } catch {
        Write-Host "  Could not read environment variables of ${AppPoolName}: $($_.Exception.Message)" -ForegroundColor Yellow
    }
    return $vars
}

function Test-PoolHasOtelProfiler([string]$AppPoolName) {
    $vars = Get-AppPoolEnvVars $AppPoolName
    return ($vars["COR_PROFILER"] -eq $OtelProfilerClsid) -or ($vars["CORECLR_PROFILER"] -eq $OtelProfilerClsid)
}

function Get-AppPoolPhysicalPaths([string]$AppPoolName) {
    $paths = @()
    $appNames = & $AppCmd list app /apppool.name:"$AppPoolName" /text:app.name 2>$null
    foreach ($appName in ($appNames -split "\r?\n" | Where-Object { $_ -ne "" })) {
        $vdirs = & $AppCmd list vdir /app.name:"$appName" /text:physicalPath 2>$null
        foreach ($vdir in ($vdirs -split "\r?\n" | Where-Object { $_ -ne "" })) {
            $expanded = [Environment]::ExpandEnvironmentVariables($vdir)
            if (Test-Path $expanded) { $paths += $expanded }
        }
    }
    return @($paths | Sort-Object -Unique)
}

function Get-AppPoolInfo([string]$AppPoolName) {
    $runtime  = ((& $AppCmd list apppool /name:"$AppPoolName" /text:managedRuntimeVersion 2>$null) -join "").Trim()
    $pipeline = ((& $AppCmd list apppool /name:"$AppPoolName" /text:managedPipelineMode 2>$null) -join "").Trim()
    $bitness  = ((& $AppCmd list apppool /name:"$AppPoolName" /text:enable32BitAppOnWin64 2>$null) -join "").Trim()
    return [pscustomobject]@{ Runtime = $runtime; Pipeline = $pipeline; Is32Bit = ($bitness -eq "true") }
}

# Lowest version the app binds any tracked assembly to, or $null if unconstrained.
function Get-AppAssemblyCeiling([string]$Path) {
    $found = @()
    $webConfig = Join-Path $Path "web.config"
    if (Test-Path $webConfig) {
        try {
            $xml = [xml](Get-Content -LiteralPath $webConfig -Raw)
            $nsm = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
            $nsm.AddNamespace("asm", "urn:schemas-microsoft-com:asm.v1")
            foreach ($node in $xml.SelectNodes("//asm:dependentAssembly", $nsm)) {
                $identity = $node.SelectSingleNode("asm:assemblyIdentity", $nsm)
                $redirect = $node.SelectSingleNode("asm:bindingRedirect", $nsm)
                if (-not $identity -or -not $redirect) { continue }
                if ($TrackedAssemblies -notcontains $identity.name) { continue }
                $parsed = $null
                if ([version]::TryParse($redirect.newVersion, [ref]$parsed)) {
                    $found += [pscustomobject]@{ Name = $identity.name; Version = $parsed; Source = "web.config redirect" }
                }
            }
        } catch {
            Write-Host "    Could not parse ${webConfig}: $($_.Exception.Message)" -ForegroundColor Red
            $script:configParseFailures += $webConfig
        }
    }

    $bin = Join-Path $Path "bin"
    if (Test-Path $bin) {
        foreach ($name in $TrackedAssemblies) {
            if ($found.Name -contains $name) { continue }
            $dll = Join-Path $bin "$name.dll"
            if (-not (Test-Path $dll)) { continue }
            try {
                $found += [pscustomobject]@{
                    Name    = $name
                    Version = [System.Reflection.AssemblyName]::GetAssemblyName($dll).Version
                    Source  = "bin"
                }
            } catch {
                Write-Host "    Could not read $dll : $($_.Exception.Message)" -ForegroundColor Yellow
            }
        }
    }

    if ($found.Count -eq 0) {
        Write-Host "    No conflicting assemblies found." -ForegroundColor DarkGray
        return $null
    }
    foreach ($entry in ($found | Sort-Object Name)) {
        Write-Host ("    {0,-55} {1,-12} ({2})" -f $entry.Name, $entry.Version, $entry.Source)
    }
    return ($found | Sort-Object Version | Select-Object -First 1).Version
}

# Newest release the applications can take (compared on major version).
function Select-OtelVersion([version]$Ceiling) {
    if (-not $Ceiling) { return $NewestOtelVersion }
    foreach ($release in $OtelReleaseBaselines.Keys) {
        if (([version]$OtelReleaseBaselines[$release]).Major -le $Ceiling.Major) { return $release }
    }
    return $null
}

# Baseline for an arbitrary release: exact match, or the nearest known release
# at or below it (patch releases share their minor's baseline closely enough for
# a major-version comparison). Newer-than-known releases use the newest baseline.
function Get-ReleaseBaseline([string]$Release) {
    $v = [version]($Release.TrimStart('v'))
    foreach ($known in $OtelReleaseBaselines.Keys) {
        if ([version]($known.TrimStart('v')) -le $v) {
            return [pscustomobject]@{ Baseline = [version]$OtelReleaseBaselines[$known]; From = $known; Exact = ($known -eq $Release) }
        }
    }
    return $null
}

function Select-AppPools([string[]]$All) {
    for ($i = 0; $i -lt $All.Count; $i++) { Write-Host ("[{0}] {1}" -f $i, $All[$i]) }

    if ($nonInteractive) {
        if (@($AppPools).Count -eq 1 -and $AppPools[0].Trim().ToLower() -eq 'all') { return $All }
        $missing = @($AppPools | Where-Object { $All -notcontains $_ })
        if ($missing.Count -gt 0) {
            throw "Unknown App Pool(s): $($missing -join ', '). Available: $($All -join ', ')"
        }
        return @($AppPools)
    }

    while ($true) {
        $selection = Read-Host "Enter the number(s) of the App Pool(s) (comma-separated, or 'all')"
        if ($selection.Trim().ToLower() -eq 'all') { return $All }
        $idx = @($selection -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^[0-9]+$' } | ForEach-Object { [int]$_ })
        if ($idx.Count -gt 0 -and @($idx | Where-Object { $_ -ge 0 -and $_ -lt $All.Count }).Count -eq $idx.Count) {
            return @($idx | ForEach-Object { $All[$_] })
        }
        Write-Host "Invalid selection." -ForegroundColor Red
    }
}

function Stop-Iis {
    Write-Host "Stopping IIS..."
    & "$env:SystemRoot\System32\iisreset.exe" /stop | Out-Host
}

function Start-Iis {
    Write-Host "Starting IIS..."
    & "$env:SystemRoot\System32\iisreset.exe" /start | Out-Host
}

function Get-GacPublisher {
    [System.Reflection.Assembly]::Load("System.EnterpriseServices, Version=4.0.0.0, Culture=neutral, PublicKeyToken=b03f5f7f11d50a3a") | Out-Null
    return New-Object System.EnterpriseServices.Internal.Publish
}

function Test-NotForGac([string]$Name) {
    return @("grpc_csharp_ext.x64.dll", "grpc_csharp_ext.x86.dll") -contains $Name
}

# Mirrors Register-AssembliesInGAC from OpenTelemetry.DotNet.Auto.psm1.
function Register-OtelInGac([string]$Dir) {
    $fx = Get-NetFxGacFolder (Get-NetFxRelease)
    $publish = Get-GacPublisher
    $dlls = @(Get-ChildItem -Path (Join-Path $Dir "netfx") -Filter *.dll -File)
    $fxDir = Join-Path $Dir "netfx\$fx"
    if (Test-Path $fxDir) {
        $dlls += @(Get-ChildItem -Path $fxDir -Filter *.dll -File)
        foreach ($link in @(Get-ChildItem -Path $fxDir -Filter *.dll.link -File)) {
            $target = (Get-Content -LiteralPath $link.FullName -Raw).Trim()
            $dlls += @(Get-ChildItem -Path (Join-Path $Dir "netfx\$target\$($link.BaseName)") -File)
        }
    }
    $i = 0
    foreach ($dll in $dlls) {
        $i++
        Write-Progress -Activity "Registering OpenTelemetry assemblies in the GAC" -Status $dll.Name -PercentComplete ($i / $dlls.Count * 100)
        if (Test-NotForGac $dll.Name) { continue }
        $publish.GacInstall($dll.FullName)
    }
    Write-Progress -Activity "Registering OpenTelemetry assemblies in the GAC" -Completed
    Write-Host "  Registered $($dlls.Count) assemblies ($fx)."
}

# Mirrors Uninstall-OpenTelemetryCore's GAC cleanup.
function Unregister-OtelFromGac([string]$Dir) {
    $netfx = Join-Path $Dir "netfx"
    if (-not (Test-Path $netfx)) { return }
    $publish = Get-GacPublisher
    $dlls = @(Get-ChildItem -Path $netfx -Recurse -Filter *.dll -File)
    $i = 0
    foreach ($dll in $dlls) {
        $i++
        Write-Progress -Activity "Removing OpenTelemetry assemblies from the GAC" -Status $dll.Name -PercentComplete ($i / $dlls.Count * 100)
        if (Test-NotForGac $dll.Name) { continue }
        $publish.GacRemove($dll.FullName)
    }
    Write-Progress -Activity "Removing OpenTelemetry assemblies from the GAC" -Completed
}

function Test-OtelInGac {
    return (Test-Path "$env:SystemRoot\Microsoft.NET\assembly\GAC_MSIL\OpenTelemetry.AutoInstrumentation")
}

# Version of an extracted release: VERSION file (newer releases), else the
# managed assembly's product version (all releases).
function Get-ExtractedOtelVersion([string]$Dir) {
    $versionFile = Join-Path $Dir "VERSION"
    if (Test-Path $versionFile) {
        $first = (Get-Content -LiteralPath $versionFile | Select-Object -First 1).Trim()
        if ($first -match '^v?(\d+\.\d+\.\d+)') { return "v$($Matches[1])" }
    }
    $dll = Join-Path $Dir "netfx\OpenTelemetry.AutoInstrumentation.dll"
    if (Test-Path $dll) {
        $pv = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($dll).ProductVersion
        if ($pv -match '^v?(\d+\.\d+\.\d+)') { return "v$($Matches[1])" }
    }
    return $null
}

# Removes the named variables from an App Pool and sets new ones in a single
# configuration commit, so a pool is never left half-configured. The values do
# not pass through a command line: quotes in a pool name or API key are safe,
# and the key is not visible in the process list.
function Set-PoolVars([string]$AppPoolName, [string[]]$RemoveNames, $SetVars) {
    if (-not ("Microsoft.Web.Administration.ServerManager" -as [type])) {
        Add-Type -Path (Join-Path $env:SystemRoot "System32\inetsrv\Microsoft.Web.Administration.dll")
    }
    $sm = New-Object Microsoft.Web.Administration.ServerManager
    try {
        $poolElement = $sm.ApplicationPools[$AppPoolName]
        if (-not $poolElement) { throw "App Pool '$AppPoolName' not found." }
        $collection = $poolElement.GetCollection("environmentVariables")
        foreach ($element in @($collection | Where-Object { $RemoveNames -contains $_["name"] })) {
            Write-Host "  Unsetting $($element["name"])"
            $collection.Remove($element)
        }
        if ($SetVars) {
            foreach ($name in $SetVars.Keys) {
                $value = [string]$SetVars[$name]
                $shown = if ($name -eq "OTEL_EXPORTER_OTLP_HEADERS") { "Authorization=****" } else { $value }
                Write-Host "  Setting $name = $shown"
                $element = $collection.CreateElement("add")
                $element["name"] = $name
                $element["value"] = $value
                [void]$collection.Add($element)
            }
        }
        $sm.CommitChanges()
    } finally {
        $sm.Dispose()
    }
}

function Remove-PoolVars([string]$AppPoolName, [string[]]$Names) { Set-PoolVars $AppPoolName $Names $null }

# Clears the machine-level OpenTelemetry settings. Profiler variables are
# cleared only when they are OpenTelemetry's (see $MachineProfilerVars).
function Clear-OtelMachineVars {
    foreach ($var in $MachineOtelVars) { [Environment]::SetEnvironmentVariable($var, $null, "Machine") }
    foreach ($key in $MachineProfilerVars.Keys) {
        $clsid = [Environment]::GetEnvironmentVariable($key, "Machine")
        if (-not $clsid -or $clsid -eq $OtelProfilerClsid) {
            foreach ($var in $MachineProfilerVars[$key]) { [Environment]::SetEnvironmentVariable($var, $null, "Machine") }
        } else {
            Write-Host "Keeping the machine-wide ${key}=${clsid}: it is not the OpenTelemetry profiler." -ForegroundColor Yellow
        }
    }
    $hooks = [Environment]::GetEnvironmentVariable("DOTNET_STARTUP_HOOKS", "Machine")
    if ($hooks -match "OpenTelemetry") {
        [Environment]::SetEnvironmentVariable("DOTNET_STARTUP_HOOKS", $null, "Machine")
    } elseif ($hooks) {
        Write-Host "Keeping the machine-wide DOTNET_STARTUP_HOOKS=${hooks}: it is not OpenTelemetry's." -ForegroundColor Yellow
    }
}

# Earlier installs via Register-OpenTelemetryForIIS put variables on the IIS
# services themselves, which would instrument every pool. Report, don't touch.
function Write-IisServiceEnvWarning {
    foreach ($svc in "W3SVC", "WAS") {
        $svcEnv = (Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\$svc" -Name Environment -ErrorAction SilentlyContinue).Environment
        $hits = @($svcEnv | Where-Object { $_ -match '^(COR_|CORECLR_|OTEL_|DOTNET_STARTUP_HOOKS)' })
        if ($hits.Count -gt 0) {
            Write-Host "  $svc service has OpenTelemetry/profiler variables set (from an earlier Register-OpenTelemetryForIIS):" -ForegroundColor Yellow
            $hits | ForEach-Object { Write-Host "    $_" -ForegroundColor Yellow }
            Write-Host "  They instrument every App Pool. Remove them from HKLM\SYSTEM\CurrentControlSet\Services\$svc\Environment if that is not intended." -ForegroundColor Yellow
        }
    }
}

# =============================================================================
# Pre-flight
# =============================================================================
Write-Step "PRE-FLIGHT CHECKS"

if (-not (Test-Path $AppCmd)) { throw "IIS (appcmd.exe) not found at $AppCmd." }

$release = Get-NetFxRelease
$fxFolder = Get-NetFxGacFolder $release
if (-not $fxFolder) {
    throw ".NET Framework 4.6.2 or newer is required (registry Release=$release). Install .NET Framework 4.8 first."
}
Write-Host ".NET Framework: Release $release (GAC set: $fxFolder)" -ForegroundColor Green
Write-Host "PowerShell:     $($PSVersionTable.PSVersion)"

$allPools = @((& $AppCmd list apppool /text:name) -split "\r?\n" | Where-Object { $_ -ne "" })
if ($allPools.Count -eq 0) { throw "No IIS App Pools found." }

Write-Step "IIS APP POOLS"
$SelectedAppPools = @(Select-AppPools $allPools)
Write-Host "Selected: $($SelectedAppPools -join ', ')" -ForegroundColor Cyan

# =============================================================================
# Uninstall
# =============================================================================
if ($Uninstall) {
    Write-Step "UNINSTALLING"
    Stop-Iis
    try {
        foreach ($pool in $SelectedAppPools) {
            Write-Host "`nApp Pool: $pool" -ForegroundColor Cyan
            Remove-PoolVars $pool $PoolVarNames
        }

        $otherPools = @($allPools | Where-Object { $SelectedAppPools -notcontains $_ } |
            Where-Object { Test-PoolHasOtelProfiler $_ })
        if ($otherPools.Count -gt 0) {
            Write-Host "`nStill instrumented: $($otherPools -join ', '). Keeping OpenTelemetry installed." -ForegroundColor Yellow
        } else {
            $dir = [Environment]::GetEnvironmentVariable("OTEL_DOTNET_AUTO_INSTALL_DIR", "Machine")
            if (-not $dir) { $dir = $InstallDir }
            if (Test-Path $dir) {
                Write-Host "`nRemoving OpenTelemetry from the GAC and $dir"
                Unregister-OtelFromGac $dir
                Remove-Item -LiteralPath $dir -Recurse -Force
            }
            [Environment]::SetEnvironmentVariable("OTEL_DOTNET_AUTO_INSTALL_DIR", $null, "Machine")
            Clear-OtelMachineVars
        }
    } finally {
        Start-Iis
    }
    Write-Host "`nUninstall complete." -ForegroundColor Green
    exit 0
}

# =============================================================================
# Compatibility detection
# =============================================================================
Write-Step "CHECKING APPLICATIONS"
# Installing replaces OpenTelemetry machine-wide, so pools instrumented by an
# earlier run load the new version too. Check their applications as well.
$otherInstrumented = @($allPools | Where-Object { $SelectedAppPools -notcontains $_ } |
    Where-Object { Test-PoolHasOtelProfiler $_ })
if ($otherInstrumented.Count -gt 0) {
    Write-Host "Already instrumented, and will load the new version too: $($otherInstrumented -join ', '). Checking them as well." -ForegroundColor Cyan
}
$ceiling = $null
$pathsInspected = 0
$script:configParseFailures = @()
foreach ($pool in @($SelectedAppPools) + $otherInstrumented) {
    $info = Get-AppPoolInfo $pool
    $runtimeLabel = if ($info.Runtime) { $info.Runtime } else { "No Managed Code" }
    Write-Host ("  {0}: runtime={1}, pipeline={2}, 32-bit={3}" -f $pool, $runtimeLabel, $info.Pipeline, $info.Is32Bit)
    if ($info.Runtime -and $info.Pipeline -eq "Classic") {
        Write-Host "    Classic pipeline: incoming request spans are NOT captured (outgoing HTTP/SQL still are). Switch to Integrated for full coverage." -ForegroundColor Yellow
    }
    if (-not $info.Runtime) {
        Write-Host "    .NET (Core) pool: binding redirects do not apply; skipped." -ForegroundColor DarkGray
        continue
    }
    foreach ($path in (Get-AppPoolPhysicalPaths $pool)) {
        Write-Host "    $path"
        $pathsInspected++
        $appCeiling = Get-AppAssemblyCeiling $path
        if ($appCeiling -and (-not $ceiling -or $appCeiling -lt $ceiling)) { $ceiling = $appCeiling }
    }
}

if ($script:configParseFailures.Count -gt 0 -and -not $SkipCompatibilityCheck) {
    throw "Could not parse: $($script:configParseFailures -join ', '). Fix the file(s) or re-run with -SkipCompatibilityCheck."
}

$recommended = Select-OtelVersion $ceiling
if ($pathsInspected -eq 0) {
    Write-Host "`nNo application folders resolved, so nothing could be checked." -ForegroundColor Yellow
}
if ($ceiling) { Write-Host "`nLowest bound version of the shared assemblies: $ceiling" -ForegroundColor Cyan }

if ($recommended) {
    Write-Host "Recommended OpenTelemetry release: $recommended" -ForegroundColor Green
    Write-Host "  Download: $($ReleaseUrlTemplate -f $recommended)"
} else {
    Write-Host "No OpenTelemetry release in $OldestOtelVersion..$NewestOtelVersion is compatible (apps bind $ceiling)." -ForegroundColor Red
    Write-Host "Raise the binding redirects in web.config, or use -SkipCompatibilityCheck at your own risk." -ForegroundColor Red
}

Write-IisServiceEnvWarning

if ($DetectOnly) {
    Write-Host "`n-DetectOnly: nothing was changed." -ForegroundColor Yellow
    exit 0
}

# =============================================================================
# Validate the zip (before touching anything)
# =============================================================================
Write-Step "CHECKING THE OPENTELEMETRY ARCHIVE"
if (-not $ZipPath) { $ZipPath = Join-Path $PSScriptRoot "opentelemetry-dotnet-instrumentation-windows.zip" }
if (-not (Test-Path -LiteralPath $ZipPath -PathType Leaf)) {
    throw "Archive not found: $ZipPath. Download it on a machine with internet from $($ReleaseUrlTemplate -f $(if ($recommended) { $recommended } else { '<VERSION>' }))"
}
if (-not $OtlpEndpoint) { throw "-OtlpEndpoint is required (e.g. http://<mw-agent-host>:9320)." }

Unblock-File -LiteralPath $ZipPath
Write-Host "Archive: $ZipPath"
Write-Host "SHA256:  $((Get-FileHash -LiteralPath $ZipPath -Algorithm SHA256).Hash)"

$staging = Join-Path $env:TEMP ("otel-dotnet-auto-" + [guid]::NewGuid().ToString("N"))
try {
    Write-Host "Extracting to a staging folder..."
    Expand-Archive -LiteralPath $ZipPath -DestinationPath $staging -Force

    foreach ($required in "netfx\OpenTelemetry.AutoInstrumentation.dll",
                          "win-x64\OpenTelemetry.AutoInstrumentation.Native.dll",
                          "win-x86\OpenTelemetry.AutoInstrumentation.Native.dll") {
        if (-not (Test-Path (Join-Path $staging $required))) {
            throw "The archive is missing $required. Is it the Windows release zip (opentelemetry-dotnet-instrumentation-windows.zip)?"
        }
    }

    $zipVersion = Get-ExtractedOtelVersion $staging
    if (-not $zipVersion) { throw "Could not determine the OpenTelemetry version inside $ZipPath." }
    Write-Host "Archive contains OpenTelemetry $zipVersion" -ForegroundColor Cyan

    $baseline = Get-ReleaseBaseline $zipVersion
    if (-not $baseline) {
        if (-not $SkipCompatibilityCheck) { throw "$zipVersion is older than $OldestOtelVersion, which this script supports. Use $recommended." }
    } elseif ($ceiling -and $baseline.Baseline.Major -gt $ceiling.Major) {
        $msg = "$zipVersion needs the shared assemblies at $($baseline.Baseline), but the apps bind $ceiling. Instrumenting would break them with HTTP 500 at startup."
        if ($SkipCompatibilityCheck) {
            Write-Host "WARNING: $msg (continuing: -SkipCompatibilityCheck)" -ForegroundColor Red
        } else {
            throw "$msg Download $recommended instead: $($ReleaseUrlTemplate -f $recommended)"
        }
    } else {
        if (-not $baseline.Exact) { Write-Host "  (No exact baseline for $zipVersion; compared using $($baseline.From).)" -ForegroundColor DarkGray }
        Write-Host "Compatible with the applications checked above." -ForegroundColor Green
    }

    # =========================================================================
    # Install + configure (IIS stopped throughout, so no file is locked)
    # =========================================================================
    Write-Step "INSTALLING OPENTELEMETRY $zipVersion"
    Stop-Iis
    try {
        Clear-OtelMachineVars

        $previousDir = [Environment]::GetEnvironmentVariable("OTEL_DOTNET_AUTO_INSTALL_DIR", "Machine")
        foreach ($old in @($previousDir, $InstallDir) | Where-Object { $_ } | Sort-Object -Unique) {
            if (Test-Path $old) {
                Write-Host "Removing previous install at $old"
                Unregister-OtelFromGac $old
                Remove-Item -LiteralPath $old -Recurse -Force
            }
        }

        New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
        Copy-Item -Path (Join-Path $staging "*") -Destination $InstallDir -Recurse -Force
        [Environment]::SetEnvironmentVariable("OTEL_DOTNET_AUTO_INSTALL_DIR", $InstallDir, "Machine")
        Register-OtelInGac $InstallDir
        if (-not (Test-OtelInGac)) {
            throw "OpenTelemetry.AutoInstrumentation did not appear in the GAC. Check the Application event log."
        }
        New-Item -ItemType Directory -Force -Path $OtelLogDir | Out-Null

        $baseEnvs = [ordered]@{
            "OTEL_EXPORTER_OTLP_ENDPOINT"                     = $OtlpEndpoint
            "OTEL_EXPORTER_OTLP_PROTOCOL"                     = "http/protobuf"
            "OTEL_DOTNET_AUTO_INSTALL_DIR"                    = $InstallDir
            "OTEL_DOTNET_AUTO_HOME"                           = $InstallDir
            "OTEL_TRACES_EXPORTER"                            = "otlp"
            "OTEL_METRICS_EXPORTER"                           = "otlp"
            "OTEL_LOGS_EXPORTER"                              = "otlp"
            "OTEL_DOTNET_AUTO_TRACES_ENABLED"                 = "true"
            "OTEL_DOTNET_AUTO_METRICS_ENABLED"                = "true"
            "OTEL_DOTNET_AUTO_LOGS_ENABLED"                   = "true"
            # Let mw-agent supply host.name (NetBIOS name would not match the agent).
            "OTEL_DOTNET_AUTO_HOST_RESOURCE_DETECTOR_ENABLED" = "false"
            "COR_ENABLE_PROFILING"                            = "1"
            "COR_PROFILER"                                    = "{918728DD-259F-4A6A-AC2B-B85E1B658318}"
            "COR_PROFILER_PATH"                               = (Join-Path $InstallDir "win-x64\OpenTelemetry.AutoInstrumentation.Native.dll")
            "COR_PROFILER_PATH_32"                            = (Join-Path $InstallDir "win-x86\OpenTelemetry.AutoInstrumentation.Native.dll")
            "COR_PROFILER_PATH_64"                            = (Join-Path $InstallDir "win-x64\OpenTelemetry.AutoInstrumentation.Native.dll")
            "OTEL_DOTNET_AUTO_LOG_DIRECTORY"                  = $OtelLogDir
            "OTEL_DOTNET_AUTO_LOG_LEVEL"                      = $LogLevel
            "OTEL_DOTNET_AUTO_INSTRUMENTATION_ENABLED"        = "true"
        }
        if ($ApiKey) { $baseEnvs["OTEL_EXPORTER_OTLP_HEADERS"] = "Authorization=$ApiKey" }

        Write-Step "CONFIGURING APP POOLS"
        foreach ($pool in $SelectedAppPools) {
            Write-Host "`nApp Pool: $pool" -ForegroundColor Cyan
            $envs = [ordered]@{ "OTEL_SERVICE_NAME" = $pool }
            foreach ($k in $baseEnvs.Keys) { $envs[$k] = $baseEnvs[$k] }
            Set-PoolVars $pool $PoolVarNames $envs
        }

        # Pools instrumented by an earlier run keep their settings, but must
        # point at this install folder if it moved.
        # CORECLR_* is not set by this script, but a pool configured by hand may use it.
        $pathVars = [ordered]@{
            "OTEL_DOTNET_AUTO_INSTALL_DIR" = $baseEnvs["OTEL_DOTNET_AUTO_INSTALL_DIR"]
            "OTEL_DOTNET_AUTO_HOME"        = $baseEnvs["OTEL_DOTNET_AUTO_HOME"]
            "COR_PROFILER_PATH"            = $baseEnvs["COR_PROFILER_PATH"]
            "COR_PROFILER_PATH_32"         = $baseEnvs["COR_PROFILER_PATH_32"]
            "COR_PROFILER_PATH_64"         = $baseEnvs["COR_PROFILER_PATH_64"]
            "CORECLR_PROFILER_PATH"        = $baseEnvs["COR_PROFILER_PATH"]
            "CORECLR_PROFILER_PATH_32"     = $baseEnvs["COR_PROFILER_PATH_32"]
            "CORECLR_PROFILER_PATH_64"     = $baseEnvs["COR_PROFILER_PATH_64"]
        }
        foreach ($pool in $otherInstrumented) {
            $current = Get-AppPoolEnvVars $pool
            $updates = [ordered]@{}
            foreach ($name in $pathVars.Keys) {
                if ($current.Contains($name) -and $current[$name] -ne $pathVars[$name]) { $updates[$name] = $pathVars[$name] }
            }
            if ($updates.Count -gt 0) {
                Write-Host "`nApp Pool: $pool (already instrumented; updating paths to $InstallDir)" -ForegroundColor Cyan
                Set-PoolVars $pool @($updates.Keys) $updates
            }
        }
    } finally {
        Start-Iis
    }
} finally {
    if (Test-Path $staging) { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Step "DONE"
Write-Host "OpenTelemetry $zipVersion installed in $InstallDir and enabled for: $($SelectedAppPools -join ', ')" -ForegroundColor Green
Write-Host @"

Next:
  1. Send a few requests to each site (the pool starts on the first request).
  2. Check $OtelLogDir for errors:
       Select-String -Path $OtelLogDir\*.log -Pattern 'error|exception|failed' | Select-Object -Last 20
  3. Look for services named after the App Pools in Middleware (APM).
Rollback:
  .\iis-offline-instrumentation.ps1 -Uninstall -AppPools $(if ($nonInteractive) { ($AppPools -join ',') } else { '<pool>' })
"@
exit 0
