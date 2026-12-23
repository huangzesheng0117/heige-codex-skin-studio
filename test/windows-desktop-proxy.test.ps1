param([Parameter(Mandatory=$true)][string]$Scratch)
$ErrorActionPreference = 'Stop'
$env:APPDATA = Join-Path $Scratch 'AppData'
$windows = Join-Path $PSScriptRoot '..\scripts\windows'
$setMode = Join-Path $windows 'set-desktop-proxy.ps1'
. (Join-Path $windows 'lib\common.ps1')
. (Join-Path $windows 'lib\desktop-proxy.ps1')
$script:passed = 0
function Check([bool]$ok, [string]$label) {
    if (-not $ok) { throw "Check failed: $label" }
    $script:passed++
}

# No real app, registry, network, or service operations in this fixture.
$keys = @('HTTPS_PROXY','HTTP_PROXY','ALL_PROXY','NO_PROXY','NODE_USE_ENV_PROXY')
$unset = [System.Management.Automation.Language.NullString]::Value
foreach ($key in $keys) { [Environment]::SetEnvironmentVariable($key,$unset,'Process') }
$script:settings = @{ProxyEnable=1;ProxyServer='127.0.0.1:17342';ProxyOverride='localhost;127.*;10.*;172.17.*;192.168.*;<local>'}
$script:listener = @{OwningProcess=41}
$script:owner = @{Name='.service-runtime-mihomo-ace7.exe';ParentProcessId=42;SessionId=0}
$script:helper = @{Name='FlyClashHelperService';State='Running';ProcessId=42}
function Get-ItemProperty { return $script:settings }
function Get-NetTCPConnection {
    param($LocalAddress,$LocalPort,$State)
    if ($LocalAddress -ne '127.0.0.1' -or $LocalPort -ne 17342 -or $State -ne 'Listen') { throw 'Wrong listener query' }
    return $script:listener
}
function Get-CimInstance {
    param($ClassName,$Filter)
    if ($ClassName -eq 'Win32_Process' -and $Filter -eq 'ProcessId=41') { return $script:owner }
    if ($ClassName -eq 'Win32_Service' -and $Filter -eq "Name='$($script:helper.Name)'") { return $script:helper }
}
function Get-AppxPackageManifest { return [xml]'<Package />' }
$package = @{PackageFamilyName='OpenAI.Codex_2p2nqsd0c76g0';SignatureKind='Store';Status='Ok';InstallLocation=$Scratch}
$launch = '--remote-debugging-address=127.0.0.1 --remote-debugging-port=9341'
Check ($null -eq (New-HeiGeChatGptStartInfo $package $launch FlyClash)) 'no alias in manifest'
$package.SignatureKind = 'Developer'
Check ($null -eq (Get-HeiGeVerifiedChatGptAlias $package)) 'non-store package'
$package.SignatureKind = 'Store'
function Get-HeiGeVerifiedChatGptAlias { return 'C:\fixture\chatgpt-desktop.exe' }
$info = New-HeiGeChatGptStartInfo $package $launch FlyClash
Check ($info.EnvironmentVariables['HTTPS_PROXY'] -eq 'http://127.0.0.1:17342') 'detected system port'
Check ($info.EnvironmentVariables['NODE_USE_ENV_PROXY'] -eq '1') 'child opt-in'
Check ($info.EnvironmentVariables['NO_PROXY'] -match '127\.0\.0\.1') 'local CDP bypass'
Check ($info.EnvironmentVariables['NO_PROXY'] -match '172\.17\.0\.0-172\.17\.255\.255') 'private range'
Check (-not $info.EnvironmentVariables.ContainsKey('HTTP_PROXY')) 'no extra HTTP override'
Check ($info.Arguments -eq $launch -and -not $info.UseShellExecute) 'original launch arguments'
foreach ($key in $keys) {
    Check (-not [Environment]::GetEnvironmentVariable($key,'Process')) "unchanged parent $key"
    [Environment]::SetEnvironmentVariable($key,'existing','Process')
    Check ($null -eq (Get-DesktopHttpsProxy FlyClash)) "preserve $key"
    [Environment]::SetEnvironmentVariable($key,$unset,'Process')
}
Check ($null -eq (Get-DesktopHttpsProxy Diodos)) 'wrong service'
$helper.Name = 'DiodosHelperService'
Check ($null -ne (Get-DesktopHttpsProxy Diodos)) 'selected second provider'
Check ($null -eq (Get-DesktopHttpsProxy FlyClash)) 'no implicit switch'
$helper.State = 'Stopped'
Check ($null -eq (Get-DesktopHttpsProxy Diodos)) 'stopped helper'
$helper.State = 'Running'
$owner.ParentProcessId = 43
Check ($null -eq (Get-DesktopHttpsProxy Diodos)) 'unrelated listener'
$owner.ParentProcessId = 42
$owner.Name = 'other.exe'
Check ($null -eq (Get-DesktopHttpsProxy Diodos)) 'wrong executable'
$owner.Name = '.service-runtime-mihomo-ace7.exe'
$settings.AutoConfigURL = 'invalid.pac'
Check ($null -eq (Get-DesktopHttpsProxy Diodos)) 'PAC'
$settings.AutoConfigURL = ''
$settings.ProxyEnable = 0
Check ($null -eq (Get-DesktopHttpsProxy Diodos)) 'proxy off'
$settings.ProxyEnable = 1
foreach ($invalid in @('192.0.2.1:1234','127.0.0.1:0','127.0.0.1:65536','127.0.0.1:12;https=other:123')) {
    $settings.ProxyServer = $invalid
    Check ($null -eq (Get-DesktopHttpsProxy Diodos)) "unsupported server $invalid"
}
$settings.ProxyServer = '127.0.0.1:17342'
$settings.ProxyOverride = 'example.invalid'
Check ($null -eq (Get-DesktopHttpsProxy Diodos)) 'unsupported exclusion'

# Substitute both launch calls, including the normal Windows activation broker.
Add-Type -TypeDefinition @'
namespace HeiGeCodexSkin {
    public static class AppActivator {
        public static int Calls;
        public static void Activate(string app, string args) { Calls++; }
    }
}
'@
$script:attempts = 0
$script:outcome = 'skip'
function Start-DesktopWithProxy {
    param($Package,$LaunchArguments,$Provider)
    $script:attempts++
    $script:selected = $Provider
    if ($script:outcome -eq 'throw') { throw 'alias unavailable' }
    if ($script:outcome -eq 'success') {
        $mock = [pscustomobject]@{Id=55}
        $mock | Add-Member ScriptMethod Dispose {}
        return $mock
    }
}
Check ((& $setMode) -match 'disabled') 'default off'
Check (-not (Test-Path -LiteralPath $env:APPDATA)) 'status has no side effects'
$null = Start-PackagedCodex $package 9341
Check ($attempts -eq 0 -and [HeiGeCodexSkin.AppActivator]::Calls -eq 1) 'disabled skips detection'
$null = & $setMode -Mode FlyClash
Check ((Get-DesktopProxyProvider) -eq 'FlyClash') 'opt in'
$null = & $setMode -Mode Diodos
Check ((Get-DesktopProxyProvider) -eq 'Diodos') 'atomic preference switch'
$null = Start-PackagedCodex $package 9341
Check ($selected -eq 'Diodos' -and [HeiGeCodexSkin.AppActivator]::Calls -eq 2) 'ordinary fallback'
$script:outcome = 'throw'
$null = Start-PackagedCodex $package 9341
Check ([HeiGeCodexSkin.AppActivator]::Calls -eq 3) 'failure falls back once'
$script:outcome = 'success'
$null = Start-PackagedCodex $package 9341
Check ($attempts -eq 3 -and [HeiGeCodexSkin.AppActivator]::Calls -eq 3) 'no duplicate launch'
[IO.File]::WriteAllText((Get-DesktopProxyPreferencePath),'unknown')
Check ($null -eq (Get-DesktopProxyProvider)) 'invalid preference fails closed'
$null = & $setMode -Mode Disable
Check (-not (Test-Path -LiteralPath (Get-DesktopProxyPreferencePath))) 'disable removes preference'
@{passed=$script:passed} | ConvertTo-Json -Compress
