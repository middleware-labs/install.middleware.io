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

    Covers both kinds of IIS application, and pools that mix them:
      - ASP.NET on .NET Framework: COR_* profiler variables on the App Pool.
      - ASP.NET Core / .NET 6+ (in-process and out-of-process hosting):
        CORECLR_* profiler variables and DOTNET_STARTUP_HOOKS on the App Pool.
    The kind of each application is read from its folder (web.config, the
    *.runtimeconfig.json of an ASP.NET Core app), not from the App Pool's .NET CLR
    version, which is often left at v4.0 for ASP.NET Core apps. Folders with no
    .NET code (static sites) are reported: use Real User Monitoring for those.

    The script does what Install-OpenTelemetryCore from the OpenTelemetry
    PowerShell module does (extract, register the .NET Framework assemblies in the
    GAC, set OTEL_DOTNET_AUTO_INSTALL_DIR), so OpenTelemetry.DotNet.Auto.psm1 is
    not needed, then sets the instrumentation variables on each App Pool the same
    way as iis-full-instrumentation-naming.ps1.

    Runs on Windows PowerShell 4.0 and later (Windows Server 2012 R2 and later).

.EXAMPLE
    # 1. Dry run: what would be instrumented, and which OTel version to download
    .\iis-offline-instrumentation.ps1 -DetectOnly -AppPools "MyPool"

.EXAMPLE
    # 2. Install and instrument (unattended)
    .\iis-offline-instrumentation.ps1 -ZipPath C:\otel-offline\opentelemetry-dotnet-instrumentation-windows.zip `
        -OtlpEndpoint "http://collector-host:9320" -ApiKey "<MW_API_KEY>" -AppPools "MyPool"

.EXAMPLE
    # Several pools: comma-separated in one string, or as a list
    .\iis-offline-instrumentation.ps1 -OtlpEndpoint "http://localhost:9320" -AppPools "PoolA,PoolB"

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

    # App Pool name(s) to (un)instrument: "PoolA,PoolB", "PoolA","PoolB", or "all".
    # Omit to choose interactively.
    [string[]]$AppPools,

    # Read-only: report pools, the kind and .NET version of each application,
    # assembly bindings, and which OTel version to use.
    [switch]$DetectOnly,

    # Instrument even if the zip's OTel version needs newer Microsoft.Extensions.*
    # assemblies than the applications bind (can break the sites with HTTP 500),
    # or does not support an ASP.NET Core app's .NET version (no traces from it).
    [switch]$SkipCompatibilityCheck,

    # Remove the instrumentation from the chosen App Pools and uninstall OTel.
    [switch]$Uninstall,

    # OpenTelemetry's own log level (C:\otel-logs). debug is very verbose.
    [ValidateSet("none", "error", "warn", "info", "debug")]
    [string]$LogLevel = "info",

    [string]$InstallDir = (Join-Path $env:ProgramFiles "OpenTelemetry .NET AutoInstrumentation")
)

$ErrorActionPreference = "Stop"
# #Requires -PSEdition is not understood by PowerShell 4.0, so check here.
if ($PSVersionTable.PSEdition -eq "Core") {
    throw "Run this script in Windows PowerShell (powershell.exe), not PowerShell 7 (pwsh.exe): it needs the .NET Framework GAC APIs."
}
# "PoolA,PoolB" (one string) and "PoolA","PoolB" (a list) both mean two pools.
$AppPools = @($AppPools | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$nonInteractive = $AppPools.Count -gt 0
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
    "v1.20.0" = "11.0.0.0"
    "v1.19.1" = "10.0.0.14"
    "v1.19.0" = "10.0.0.14"
    "v1.18.0" = "10.0.0.14"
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

# .NET (Core) major versions each release instruments, read from the release
# archives (net\netX.0, store\x64\netX.0, AdditionalDeps). An ASP.NET Core app
# whose runtime is not listed is not instrumented: the profiler attaches but no
# traces are produced. v1.20.0 dropped .NET 8 and 9; v1.10.0 dropped .NET 6 and 7.
$OtelReleaseNetCore = @{
    "v1.20.0" = @(10, 11)
    "v1.19.1" = @(8, 9, 10)
    "v1.19.0" = @(8, 9, 10)
    "v1.18.0" = @(8, 9, 10)
    "v1.17.0" = @(8, 9, 10)
    "v1.16.0" = @(8, 9, 10)
    "v1.15.0" = @(8, 9, 10)
    "v1.14.1" = @(8, 9, 10)
    "v1.13.0" = @(8, 9, 10)
    "v1.12.0" = @(8, 9)
    "v1.11.0" = @(8, 9)
    "v1.10.0" = @(8, 9)
    "v1.9.0"  = @(6, 7, 8)
}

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
    "OTEL_BSP_SCHEDULE_DELAY", "OTEL_BSP_MAX_EXPORT_BATCH_SIZE",
    # ASP.NET Core with releases before v1.15.0, whose archives ship these folders.
    "DOTNET_ADDITIONAL_DEPS", "DOTNET_SHARED_STORE"
) + $MachineVarsToClear | Sort-Object -Unique

# =============================================================================
# Helpers
# =============================================================================
function Write-Step([string]$Text) { Write-Host "`n========== $Text ==========" -ForegroundColor Yellow }

function Get-NetFxRelease {
    try {
        # Get-ItemPropertyValue needs PowerShell 5.
        return [int](Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -Name Release).Release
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

# Major version of a .NET (Core) target: net8.0 -> 8, netcoreapp3.1 -> 3.
function Get-NetCoreMajor([string]$Tfm) {
    if ($Tfm -match '^net(coreapp)?(\d+)\.\d+$') { return [int]$Matches[2] }
    return $null
}

# What an application folder runs:
#   NetCore - ASP.NET Core: web.config hands requests to the ASP.NET Core Module,
#             or the folder holds a *.runtimeconfig.json. Tfm/Major from that file.
#   NetFx   - ASP.NET on .NET Framework: bin folder, Global.asax, App_Code,
#             .aspx/.asmx/.svc/.ashx/.cshtml pages, or <system.web> in web.config.
#   None    - no .NET code found: a static site (e.g. an Angular or React build).
function Get-AppKind([string]$Path) {
    $result = [pscustomobject]@{ Kind = "None"; Tfm = $null; Major = $null; Hosting = $null; SelfContained = $false }
    $xml = $null
    $webConfig = Join-Path $Path "web.config"
    if (Test-Path -LiteralPath $webConfig) {
        try { $xml = [xml](Get-Content -LiteralPath $webConfig -Raw) } catch { }   # reported by Get-AppAssemblyCeiling
    }
    $ancm = $null
    if ($xml) { $ancm = $xml.SelectSingleNode("//system.webServer/aspNetCore") }

    $runtimeConfig = $null
    if ($ancm) {
        # processPath is "dotnet" with the app's dll in arguments, or the app's own .exe.
        $entry = $null
        if ($ancm.GetAttribute("arguments") -match '([^\\/"\s]+)\.dll') { $entry = $Matches[1] }
        elseif ($ancm.GetAttribute("processPath") -match '([^\\/"]+)\.exe$') { $entry = $Matches[1] }
        if ($entry -and $entry -ne "dotnet") {
            $candidate = Join-Path $Path "$entry.runtimeconfig.json"
            if (Test-Path -LiteralPath $candidate) { $runtimeConfig = $candidate }
        }
    }
    if (-not $runtimeConfig) {
        $found = @(Get-ChildItem -LiteralPath $Path -Filter *.runtimeconfig.json -ErrorAction SilentlyContinue |
            Where-Object { -not $_.PSIsContainer })
        if ($found.Count -gt 0) { $runtimeConfig = $found[0].FullName }
    }

    if ($ancm -or $runtimeConfig) {
        $result.Kind = "NetCore"
        if ($ancm) {
            $hosting = $ancm.GetAttribute("hostingModel")
            # The ASP.NET Core Module's default is out-of-process.
            $result.Hosting = if ($hosting) { $hosting.ToLower() } else { "outofprocess" }
        }
        if ($runtimeConfig) {
            try {
                $options = (Get-Content -LiteralPath $runtimeConfig -Raw | ConvertFrom-Json).runtimeOptions
                $result.Tfm = $options.tfm
                if ($options.includedFrameworks) { $result.SelfContained = $true }
                $core = @(@($options.framework) + @($options.frameworks) + @($options.includedFrameworks) |
                    Where-Object { $_ -and $_.name -eq "Microsoft.NETCore.App" })
                if (-not $result.Tfm -and $core.Count -gt 0) {
                    $v = [version]($core[0].version -replace '-.*$', '')
                    $result.Tfm = if ($v.Major -ge 5) { "net$($v.Major).0" } else { "netcoreapp$($v.Major).$($v.Minor)" }
                }
            } catch {
                Write-Host "    Could not read ${runtimeConfig}: $($_.Exception.Message)" -ForegroundColor Yellow
            }
        }
        $result.Major = Get-NetCoreMajor $result.Tfm
        return $result
    }

    $hasNetFx = (Test-Path -LiteralPath (Join-Path $Path "bin")) -or
                (Test-Path -LiteralPath (Join-Path $Path "App_Code")) -or
                (Test-Path -LiteralPath (Join-Path $Path "Global.asax"))
    if (-not $hasNetFx) {
        $pages = @(Get-ChildItem -Path (Join-Path $Path "*") -Include *.aspx, *.asmx, *.svc, *.ashx, *.cshtml, *.vbhtml -ErrorAction SilentlyContinue)
        $hasNetFx = $pages.Count -gt 0
    }
    if (-not $hasNetFx -and $xml) {
        $hasNetFx = [bool]$xml.SelectSingleNode("/configuration/system.web/compilation | /configuration/system.web/httpRuntime")
    }
    if ($hasNetFx) { $result.Kind = "NetFx" }
    return $result
}

# .NET (Core) major versions an extracted release instruments.
function Get-ArchiveNetCoreMajors([string]$Dir) {
    $majors = @()
    foreach ($folder in @((Join-Path $Dir "net"), (Join-Path $Dir "store\x64"))) {
        foreach ($sub in @(Get-ChildItem -LiteralPath $folder -ErrorAction SilentlyContinue | Where-Object { $_.PSIsContainer })) {
            $m = Get-NetCoreMajor $sub.Name
            if ($m) { $majors += $m }
        }
    }
    foreach ($sub in @(Get-ChildItem -LiteralPath (Join-Path $Dir "AdditionalDeps\shared\Microsoft.NETCore.App") -ErrorAction SilentlyContinue)) {
        if ($sub.Name -match '^(\d+)\.') { $majors += [int]$Matches[1] }
    }
    return @($majors | Sort-Object -Unique)
}

# Newest release that every application can take: no higher Microsoft.Extensions.*
# major than the .NET Framework apps bind, and support for every ASP.NET Core
# app's runtime.
function Select-OtelVersion([version]$Ceiling, [int[]]$NetCoreMajors) {
    $NetCoreMajors = @($NetCoreMajors | Where-Object { $_ })
    foreach ($release in $OtelReleaseBaselines.Keys) {
        if ($Ceiling -and ([version]$OtelReleaseBaselines[$release]).Major -gt $Ceiling.Major) { continue }
        $unsupported = @($NetCoreMajors | Where-Object { $OtelReleaseNetCore[$release] -notcontains $_ })
        if ($unsupported.Count -eq 0) { return $release }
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
            # A release newer than the table may need a higher major version
            # (v1.20.0 moved from 10.x to 11.x), so its requirement is unknown.
            $newer = $v -gt [version]($NewestOtelVersion.TrimStart('v'))
            return [pscustomobject]@{ Baseline = [version]$OtelReleaseBaselines[$known]; From = $known; Exact = ($known -eq $Release); Newer = $newer }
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
if ($fxFolder) {
    Write-Host ".NET Framework: Release $release (GAC set: $fxFolder)" -ForegroundColor Green
} else {
    # Only .NET Framework apps need it; checked once the applications are known.
    Write-Host ".NET Framework: Release $release, older than 4.6.2 (needed for .NET Framework apps only)" -ForegroundColor Yellow
}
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
$netCoreMajors = @()
# Pool -> which kinds of application it hosts; decides the variables it gets.
$PoolKinds = @{}
$script:configParseFailures = @()
foreach ($pool in @($SelectedAppPools) + $otherInstrumented) {
    $info = Get-AppPoolInfo $pool
    # Unsupported: ASP.NET Core apps on .NET older than 6, which are left alone.
    $kinds = [pscustomobject]@{ NetFx = $false; NetCore = $false; Unsupported = $false; Paths = 0 }
    $PoolKinds[$pool] = $kinds
    $runtimeLabel = if ($info.Runtime) { $info.Runtime } else { "No Managed Code" }
    Write-Host ("  {0}: runtime={1}, pipeline={2}, 32-bit={3}" -f $pool, $runtimeLabel, $info.Pipeline, $info.Is32Bit)
    foreach ($path in (Get-AppPoolPhysicalPaths $pool)) {
        $pathsInspected++
        $kinds.Paths++
        $app = Get-AppKind $path
        if ($app.Kind -eq "NetCore") {
            $target = if ($app.Tfm) { $app.Tfm } else { "target unknown" }
            $hosting = if ($app.Hosting) { ", $($app.Hosting)" } else { "" }
            Write-Host "    $path  [ASP.NET Core, $target$hosting]"
            if (-not $app.Major) {
                $kinds.NetCore = $true
                Write-Host "      No *.runtimeconfig.json found, so its .NET version is unknown. Make sure the release you install supports it." -ForegroundColor Yellow
            } elseif ($app.Major -lt 6) {
                # Left out of the release choice, so it does not block the other
                # apps; its pool gets no ASP.NET Core variables (the startup hook
                # is built for .NET 6+ and could stop the app from starting).
                $kinds.Unsupported = $true
                Write-Host "      $($app.Tfm) is not supported by the OpenTelemetry releases this script installs (.NET 6 or newer). It will not be instrumented." -ForegroundColor Red
            } else {
                $kinds.NetCore = $true
                $netCoreMajors += $app.Major
            }
        } elseif ($app.Kind -eq "NetFx") {
            $kinds.NetFx = $true
            Write-Host "    $path  [ASP.NET, .NET Framework]"
            if (-not $info.Runtime) {
                Write-Host "      The pool is set to No Managed Code, so .NET Framework code does not run in it." -ForegroundColor Yellow
            }
            $appCeiling = Get-AppAssemblyCeiling $path
            if ($appCeiling -and (-not $ceiling -or $appCeiling -lt $ceiling)) { $ceiling = $appCeiling }
        } else {
            Write-Host "    $path  [no .NET code found]"
        }
    }
    if ($info.Runtime -and $info.Pipeline -eq "Classic" -and $kinds.NetFx) {
        Write-Host "    Classic pipeline: incoming request spans are NOT captured (outgoing HTTP/SQL still are). Switch to Integrated for full coverage." -ForegroundColor Yellow
    }
    if ($kinds.NetCore -and -not $kinds.NetFx -and $info.Runtime) {
        Write-Host "    The pool loads .NET Framework ($($info.Runtime)) but hosts ASP.NET Core only: No Managed Code is the usual setting. Instrumentation works either way." -ForegroundColor DarkGray
    }
    if ($kinds.Unsupported -and $kinds.NetCore) {
        Write-Host "    The pool also hosts supported ASP.NET Core apps, so the whole pool gets the ASP.NET Core variables: the unsupported app gets them too, in w3wp if it is in-process or in its own process if it is out-of-process. Move that app to its own App Pool." -ForegroundColor Yellow
    }
    if ($kinds.Paths -gt 0 -and -not $kinds.NetCore -and -not $kinds.NetFx -and -not $kinds.Unsupported) {
        Write-Host "    No .NET application found: a static site has no server code to trace. For a browser app (Angular, React, ...), use Middleware Real User Monitoring." -ForegroundColor Yellow
    }
}

if ($script:configParseFailures.Count -gt 0 -and -not $SkipCompatibilityCheck) {
    throw "Could not parse: $($script:configParseFailures -join ', '). Fix the file(s) or re-run with -SkipCompatibilityCheck."
}

$hasNetFxApps = @($PoolKinds.Values | Where-Object { $_.NetFx }).Count -gt 0
$hasNetCoreApps = @($PoolKinds.Values | Where-Object { $_.NetCore }).Count -gt 0
$netCoreMajors = @($netCoreMajors | Sort-Object -Unique)
$recommended = Select-OtelVersion $ceiling $netCoreMajors
if ($pathsInspected -eq 0) {
    Write-Host "`nNo application folders resolved, so nothing could be checked." -ForegroundColor Yellow
}
if ($ceiling) { Write-Host "`nLowest bound version of the shared assemblies (.NET Framework apps): $ceiling" -ForegroundColor Cyan }
if ($netCoreMajors.Count -gt 0) {
    Write-Host "ASP.NET Core runtimes: $(($netCoreMajors | ForEach-Object { ".NET $_" }) -join ', ')" -ForegroundColor Cyan
}

if ($recommended) {
    Write-Host "Recommended OpenTelemetry release: $recommended" -ForegroundColor Green
    Write-Host "  Download: $($ReleaseUrlTemplate -f $recommended)"
} else {
    $reasons = @()
    if ($ceiling) { $reasons += ".NET Framework apps bind the shared assemblies at $ceiling" }
    if ($netCoreMajors.Count -gt 0) { $reasons += "ASP.NET Core apps run on $(($netCoreMajors | ForEach-Object { ".NET $_" }) -join ', ')" }
    Write-Host "No OpenTelemetry release in $OldestOtelVersion..$NewestOtelVersion fits every application ($($reasons -join '; '))." -ForegroundColor Red
    Write-Host "One release serves the whole server. Instrument these pools separately on servers that need different releases, raise the binding redirects in web.config, or use -SkipCompatibilityCheck at your own risk." -ForegroundColor Red
}

if ($hasNetFxApps -and -not $fxFolder) {
    $msg = ".NET Framework 4.6.2 or newer is required for the .NET Framework apps (registry Release=$release). Install .NET Framework 4.8 first."
    if ($DetectOnly) { Write-Host $msg -ForegroundColor Red } else { throw $msg }
}

# Pools that get variables. One hosting only ASP.NET Core apps on .NET older
# than 6 is skipped; if that leaves none, stop before IIS is touched.
$poolsToConfigure = @($SelectedAppPools | Where-Object {
    $k = $PoolKinds[$_]; -not ($k.Unsupported -and -not $k.NetCore -and -not $k.NetFx) })
$skippedPools = @($SelectedAppPools | Where-Object { $poolsToConfigure -notcontains $_ })
if ($skippedPools.Count -gt 0) {
    Write-Host "Not instrumented (only ASP.NET Core apps on .NET older than 6): $($skippedPools -join ', ')" -ForegroundColor Yellow
}
if ($poolsToConfigure.Count -eq 0) {
    $msg = "None of the selected App Pools can be instrumented: they host only ASP.NET Core apps on .NET older than 6."
    if ($DetectOnly) { Write-Host $msg -ForegroundColor Red } else { throw $msg }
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
    # Expand-Archive needs PowerShell 5; ZipFile works from .NET Framework 4.5.
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::ExtractToDirectory($ZipPath, $staging)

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
    $useHint = if ($recommended) { " Use $recommended ($($ReleaseUrlTemplate -f $recommended))." } else { " No release fits every application: see the check above." }
    if (-not $baseline) {
        if (-not $SkipCompatibilityCheck) { throw "$zipVersion is older than $OldestOtelVersion, which this script supports.$useHint" }
    } elseif ($baseline.Newer -and $hasNetFxApps -and -not $SkipCompatibilityCheck) {
        # Only .NET Framework apps depend on the assembly baseline; for ASP.NET
        # Core apps the archive check below decides.
        throw "$zipVersion is newer than $NewestOtelVersion, the newest release this script knows the assembly requirements of.$useHint Or re-run with -SkipCompatibilityCheck."
    } elseif ($ceiling -and $baseline.Baseline.Major -gt $ceiling.Major) {
        $msg = "$zipVersion needs the shared assemblies at $($baseline.Baseline), but the apps bind $ceiling. Instrumenting would break them with HTTP 500 at startup."
        if ($SkipCompatibilityCheck) {
            Write-Host "WARNING: $msg (continuing: -SkipCompatibilityCheck)" -ForegroundColor Red
        } else {
            throw "$msg$useHint"
        }
    } else {
        if (-not $baseline.Exact) { Write-Host "  (No exact baseline for $zipVersion; compared using $($baseline.From).)" -ForegroundColor DarkGray }
        if ($hasNetFxApps) { Write-Host "Compatible with the .NET Framework applications checked above." -ForegroundColor Green }
    }

    # ASP.NET Core apps: the release must ship their runtime (net\net8.0, ...).
    # Read from the archive itself, so it holds for releases newer than the table.
    if ($hasNetCoreApps) {
        $archiveMajors = @(Get-ArchiveNetCoreMajors $staging)
        $missing = @($netCoreMajors | Where-Object { $archiveMajors -notcontains $_ })
        if (-not (Test-Path (Join-Path $staging "net\OpenTelemetry.AutoInstrumentation.StartupHook.dll"))) {
            throw "The archive has no net\OpenTelemetry.AutoInstrumentation.StartupHook.dll, which ASP.NET Core apps need."
        }
        if ($missing.Count -gt 0) {
            $msg = "$zipVersion instruments $(($archiveMajors | ForEach-Object { ".NET $_" }) -join ', ') only, but ASP.NET Core apps here run on $(($missing | ForEach-Object { ".NET $_" }) -join ', '). Those apps would send no traces."
            if ($SkipCompatibilityCheck) {
                Write-Host "WARNING: $msg (continuing: -SkipCompatibilityCheck)" -ForegroundColor Red
            } else {
                throw "$msg$useHint"
            }
        } else {
            Write-Host "Supports the ASP.NET Core runtimes checked above ($(($archiveMajors | ForEach-Object { ".NET $_" }) -join ', '))." -ForegroundColor Green
        }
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
        if ($fxFolder) {
            Register-OtelInGac $InstallDir
            if (-not (Test-OtelInGac)) {
                throw "OpenTelemetry.AutoInstrumentation did not appear in the GAC. Check the Application event log."
            }
        } else {
            Write-Host "Skipping the GAC: .NET Framework 4.6.2+ is not installed, and only ASP.NET Core apps are instrumented." -ForegroundColor Yellow
        }
        New-Item -ItemType Directory -Force -Path $OtelLogDir | Out-Null

        $nativeX64 = Join-Path $InstallDir "win-x64\OpenTelemetry.AutoInstrumentation.Native.dll"
        $nativeX86 = Join-Path $InstallDir "win-x86\OpenTelemetry.AutoInstrumentation.Native.dll"

        # .NET Framework apps: the CLR reads COR_*.
        $netFxEnvs = [ordered]@{
            "COR_ENABLE_PROFILING" = "1"
            "COR_PROFILER"         = $OtelProfilerClsid
            "COR_PROFILER_PATH"    = $nativeX64
            "COR_PROFILER_PATH_32" = $nativeX86
            "COR_PROFILER_PATH_64" = $nativeX64
        }
        # ASP.NET Core apps: CoreCLR reads CORECLR_* and DOTNET_STARTUP_HOOKS, and
        # ignores COR_*. In-process apps run in w3wp, which gets the pool's
        # variables; out-of-process apps (dotnet.exe / the app's .exe) inherit them.
        $netCoreEnvs = [ordered]@{
            "CORECLR_ENABLE_PROFILING" = "1"
            "CORECLR_PROFILER"         = $OtelProfilerClsid
            "CORECLR_PROFILER_PATH_32" = $nativeX86
            "CORECLR_PROFILER_PATH_64" = $nativeX64
            "DOTNET_STARTUP_HOOKS"     = (Join-Path $InstallDir "net\OpenTelemetry.AutoInstrumentation.StartupHook.dll")
        }
        # Releases before v1.15.0 resolve their dependencies through these folders.
        $additionalDeps = Join-Path $InstallDir "AdditionalDeps"
        $sharedStore = Join-Path $InstallDir "store"
        if ((Test-Path $additionalDeps) -and (Test-Path $sharedStore)) {
            $netCoreEnvs["DOTNET_ADDITIONAL_DEPS"] = $additionalDeps
            $netCoreEnvs["DOTNET_SHARED_STORE"] = $sharedStore
        }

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
            "OTEL_DOTNET_AUTO_LOG_DIRECTORY"                  = $OtelLogDir
            "OTEL_DOTNET_AUTO_LOG_LEVEL"                      = $LogLevel
            "OTEL_DOTNET_AUTO_INSTRUMENTATION_ENABLED"        = "true"
        }
        if ($ApiKey) { $baseEnvs["OTEL_EXPORTER_OTLP_HEADERS"] = "Authorization=$ApiKey" }

        Write-Step "CONFIGURING APP POOLS"
        $configuredPools = @()
        foreach ($pool in $poolsToConfigure) {
            $kinds = $PoolKinds[$pool]
            # A pool whose apps could not be classified gets the .NET Framework
            # variables, as before; ASP.NET Core apps get theirs in addition.
            $useNetFx = $kinds.NetFx -or -not $kinds.NetCore
            $labels = @()
            if ($useNetFx) { $labels += ".NET Framework" }
            if ($kinds.NetCore) { $labels += "ASP.NET Core" }
            Write-Host "`nApp Pool: $pool ($($labels -join ' + '))" -ForegroundColor Cyan
            $envs = [ordered]@{ "OTEL_SERVICE_NAME" = $pool }
            foreach ($k in $baseEnvs.Keys) { $envs[$k] = $baseEnvs[$k] }
            if ($useNetFx) { foreach ($k in $netFxEnvs.Keys) { $envs[$k] = $netFxEnvs[$k] } }
            if ($kinds.NetCore) { foreach ($k in $netCoreEnvs.Keys) { $envs[$k] = $netCoreEnvs[$k] } }
            Set-PoolVars $pool $PoolVarNames $envs
            $configuredPools += $pool
        }

        # Pools instrumented by an earlier run keep their settings, but must
        # point at this install folder if it moved, and drop the ASP.NET Core
        # dependency folders when the new release has none.
        $pathVars = [ordered]@{
            "OTEL_DOTNET_AUTO_INSTALL_DIR" = $InstallDir
            "OTEL_DOTNET_AUTO_HOME"        = $InstallDir
            "COR_PROFILER_PATH"            = $nativeX64
            "COR_PROFILER_PATH_32"         = $nativeX86
            "COR_PROFILER_PATH_64"         = $nativeX64
            "CORECLR_PROFILER_PATH"        = $nativeX64
            "CORECLR_PROFILER_PATH_32"     = $nativeX86
            "CORECLR_PROFILER_PATH_64"     = $nativeX64
            "DOTNET_STARTUP_HOOKS"         = $netCoreEnvs["DOTNET_STARTUP_HOOKS"]
            "DOTNET_ADDITIONAL_DEPS"       = $netCoreEnvs["DOTNET_ADDITIONAL_DEPS"]
            "DOTNET_SHARED_STORE"          = $netCoreEnvs["DOTNET_SHARED_STORE"]
        }
        foreach ($pool in $otherInstrumented) {
            $current = Get-AppPoolEnvVars $pool
            $updates = [ordered]@{}
            $removals = @()
            foreach ($name in $pathVars.Keys) {
                if (-not $current.Contains($name)) { continue }
                if (-not $pathVars[$name]) { $removals += $name }
                elseif ($current[$name] -ne $pathVars[$name]) { $updates[$name] = $pathVars[$name] }
            }
            # An ASP.NET Core pool moving to a release before v1.15.0 needs the
            # dependency folders too.
            if ($current["CORECLR_PROFILER"] -eq $OtelProfilerClsid) {
                foreach ($name in "DOTNET_ADDITIONAL_DEPS", "DOTNET_SHARED_STORE") {
                    if ($pathVars[$name] -and -not $current.Contains($name)) { $updates[$name] = $pathVars[$name] }
                }
            }
            if ($updates.Count -gt 0 -or $removals.Count -gt 0) {
                Write-Host "`nApp Pool: $pool (already instrumented; updating paths to $InstallDir)" -ForegroundColor Cyan
                Set-PoolVars $pool (@($updates.Keys) + $removals) $updates
            }
            if ($PoolKinds[$pool].NetCore -and -not $current.Contains("CORECLR_PROFILER")) {
                Write-Host "  $pool hosts ASP.NET Core apps but has no CORECLR_* variables. Re-run with -AppPools `"$pool`" to instrument them." -ForegroundColor Yellow
            }
        }
    } finally {
        Start-Iis
    }
} finally {
    if (Test-Path $staging) { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Step "DONE"
Write-Host "OpenTelemetry $zipVersion installed in $InstallDir and enabled for: $($configuredPools -join ', ')" -ForegroundColor Green
Write-Host @"

Next:
  1. Send a few requests to each site (the pool starts on the first request).
  2. Check $OtelLogDir. A working app writes a *-Managed-*.log next to its
     *-Native.log; ASP.NET Core apps also write a *-StartupHook-*.log. Errors:
       Select-String -Path $OtelLogDir\*.log -Pattern 'error|exception|failed' | Select-Object -Last 20
  3. Look for services named after the App Pools in Middleware (APM).
Rollback:
  .\iis-offline-instrumentation.ps1 -Uninstall -AppPools "$(if ($nonInteractive) { ($AppPools -join ',') } else { '<pool>' })"
"@
exit 0
