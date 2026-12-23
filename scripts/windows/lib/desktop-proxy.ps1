# Loaded only when the current user has selected a supported local proxy.
# Read an existing loopback proxy. Never start a service or change system settings.
function Get-DesktopHttpsProxy {
    param([Parameter(Mandatory=$true)][ValidateSet('FlyClash','Diodos')][string]$Provider)
    foreach ($key in @('HTTPS_PROXY','HTTP_PROXY','ALL_PROXY','NO_PROXY','NODE_USE_ENV_PROXY')) {
        if (-not [string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($key, 'Process'))) { return }
    }
    $settings = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction Stop
    if ($settings.ProxyEnable -ne 1 -or $settings.AutoConfigURL -or
        [string]$settings.ProxyServer -notmatch '\A127\.0\.0\.1:([1-9][0-9]{0,4})\z') { return }
    $port = [int]$Matches[1]
    if ($port -gt 65535) { return }

    $bypass = @('localhost','.localhost','127.0.0.1','[::1]','::1','127.0.0.0-127.255.255.255','169.254.0.0-169.254.255.255')
    foreach ($rule in ([string]$settings.ProxyOverride).Split(';')) {
        $rule = $rule.Trim()
        if ($rule -in @('','<local>','localhost','127.*','127.0.0.1','[::1]','::1')) { continue }
        if ($rule -eq '10.*') { $bypass += '10.0.0.0-10.255.255.255'; continue }
        if ($rule -eq '192.168.*') { $bypass += '192.168.0.0-192.168.255.255'; continue }
        if ($rule -match '^172\.(1[6-9]|2[0-9]|3[01])\.\*$') {
            $bypass += ('172.{0}.0.0-172.{0}.255.255' -f $Matches[1])
            continue
        }
        # An unrecognized exclusion must not be silently dropped.
        return
    }

    $listener = @(Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort $port -State Listen -ErrorAction Stop)
    if ($listener.Count -ne 1 -or $listener[0].OwningProcess -le 0) { return }
    $owner = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId=$($listener[0].OwningProcess)" -ErrorAction Stop
    if ($owner.Name -notmatch '^\.service-runtime-mihomo-[0-9a-f]+\.exe$' -or $owner.SessionId -ne 0) { return }
    $serviceName = if ($Provider -eq 'FlyClash') { 'FlyClashHelperService' } else { 'DiodosHelperService' }
    $helper = Get-CimInstance -ClassName Win32_Service -Filter "Name='$serviceName'" -ErrorAction Stop
    if ($helper.Name -ne $serviceName -or $helper.State -ne 'Running' -or
        $helper.ProcessId -le 0 -or $owner.ParentProcessId -ne $helper.ProcessId) { return }
    return [pscustomobject]@{ Https = "http://127.0.0.1:$port"; Bypass = $bypass -join ',' }
}

# The activation broker does not accept a custom environment block. Resolve
# the package-scoped official alias, never an executable from PATH. Fail
# closed to the original activation method if any verification fails.
function Get-HeiGeVerifiedChatGptAlias {
    param([Parameter(Mandatory=$true)]$Package)
    if ($Package.PackageFamilyName -ne 'OpenAI.Codex_2p2nqsd0c76g0' -or
        [string]$Package.Status -ne 'Ok' -or [string]$Package.SignatureKind -ne 'Store' -or
        $Package.IsDevelopmentMode) { return }
    $family = [string]$Package.PackageFamilyName
    $manifest = Get-AppxPackageManifest -Package $Package.PackageFullName -ErrorAction Stop
    $aliasNode = $manifest.SelectSingleNode("//*[local-name()='Application' and @Id='App']//*[local-name()='ExecutionAlias' and @Alias='chatgpt-desktop.exe']")
    if (-not $aliasNode) { return }
    $localData = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    $aliasRoot = Join-Path $localData "Microsoft\WindowsApps\$family"
    $aliasFile = Join-Path $aliasRoot 'chatgpt-desktop.exe'
    $image = Join-Path $Package.InstallLocation 'app\ChatGPT.exe'
    if (-not (Test-Path -LiteralPath $image -PathType Leaf) -or
        ((Get-Item -LiteralPath $aliasRoot -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        -not ((Get-Item -LiteralPath $aliasFile -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) { return }

    # Only accept the AppExecLink reparse point for the installed App.
    $inspect = Join-Path ([Environment]::SystemDirectory) 'fsutil.exe'
    $lines = @(& $inspect reparsepoint query $aliasFile 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not ($lines -match '0x8000001b\b')) { return }
    $bytes = [Collections.Generic.List[byte]]::new()
    foreach ($line in $lines) {
        if ($line -notmatch '^[a-f0-9]{4}:\s') { continue }
        $hex = $line.Substring(5,[Math]::Min(50,$line.Length - 5))
        foreach ($pair in [regex]::Matches($hex,'(?<!\S)[a-fA-F0-9]{2}(?=\s|$)')) {
            $bytes.Add([Convert]::ToByte($pair.Value,16))
        }
    }
    if ($bytes.Count -lt 12 -or ($bytes.Count % 2) -ne 0) { return }
    $parts = [Text.Encoding]::Unicode.GetString($bytes.ToArray(),4,$bytes.Count - 4).Split([char]0)
    if ($parts.Count -lt 4 -or $parts[0] -ne $family -or $parts[1] -ne "$family!App" -or
        $parts[2] -ne $image -or $parts[3] -ne '0') { return }
    return $aliasFile
}

function New-HeiGeChatGptStartInfo {
    param(
        [Parameter(Mandatory=$true)]$Package,
        [Parameter(Mandatory=$true)][string]$LaunchArguments,
        [Parameter(Mandatory=$true)][ValidateSet('FlyClash','Diodos')][string]$Provider
    )
    $proxy = Get-DesktopHttpsProxy -Provider $Provider
    if ($null -eq $proxy) { return }
    $appAlias = Get-HeiGeVerifiedChatGptAlias -Package $Package
    if (-not $appAlias) { return }
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.UseShellExecute = $false
    $psi.FileName = $appAlias
    $psi.WorkingDirectory = Join-Path $Package.InstallLocation 'app'
    $psi.Arguments = $LaunchArguments
    # This environment belongs only to the new process and its children.
    $psi.EnvironmentVariables['HTTPS_PROXY'] = $proxy.Https
    $psi.EnvironmentVariables['NO_PROXY'] = $proxy.Bypass
    $psi.EnvironmentVariables['NODE_USE_ENV_PROXY'] = '1'
    return $psi
}
