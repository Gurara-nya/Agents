[CmdletBinding()]
param(
    [string] $Package,
    [ValidateRange(1, 65535)][int] $Port,
    [ValidateSet('On', 'Off')][string] $StartAtLogon,
    [string] $RelayServer,
    [ValidateRange(1, 65535)][int] $RelayPort,
    [string] $RelayKey,
    [string] $RelayName,
    [string] $RelayFingerprint,
    [switch] $Quiet,
    [string] $LogPath
)

$ErrorActionPreference = 'Stop'
try {
    if (-not $Package) {
        $packages = @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter 'agents-host-*-windows-x64.msi' -File)
        if ($packages.Count -ne 1) {
            throw '请把脚本和一个后端 MSI 放在同一文件夹，或用 -Package 指定安装包。'
        }
        $Package = $packages[0].FullName
    }
    $packageFile = Get-Item -LiteralPath $Package
    if ($packageFile.PSIsContainer -or $packageFile.Extension -ne '.msi') { throw '请选择 .msi 安装包。' }
    $checksumFile = $packageFile.FullName + '.sha256'
    if (Test-Path -LiteralPath $checksumFile) {
        $expected = ((Get-Content -Raw -LiteralPath $checksumFile).Trim() -split '\s+')[0]
        if ($expected -notmatch '^[0-9a-fA-F]{64}$' -or
            (Get-FileHash -Algorithm SHA256 -LiteralPath $packageFile.FullName).Hash -ne $expected) {
            throw '安装包 SHA-256 校验失败。请重新获取同一版本的 MSI 和校验文件。'
        }
    }
    if (-not $LogPath) {
        $LogPath = Join-Path ([IO.Path]::GetTempPath()) ('AgentsHost-install-' + [guid]::NewGuid().ToString('N') + '.log')
    }
    $LogPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($LogPath)
    $arguments = @('/i', ('"' + $packageFile.FullName + '"'), '/norestart', '/L*v', ('"' + $LogPath + '"'))
    if ($PSBoundParameters.ContainsKey('Port')) { $arguments += "HOSTPORT=$Port" }
    if ($StartAtLogon) { $arguments += ('AUTOSTART=' + [int]($StartAtLogon -eq 'On')) }
    # 转发服务器（多台电脑共用）：和服务器上 agents_relay.py info 显示的一致。
    foreach ($item in @(@('RELAYSERVER', $RelayServer), @('RELAYKEY', $RelayKey), @('RELAYNAME', $RelayName), @('RELAYFP', $RelayFingerprint))) {
        if ($item[1]) {
            if ($item[1] -match '"') { throw "$($item[0]) 里不能有双引号。" }
            $arguments += ($item[0] + '="' + $item[1] + '"')
        }
    }
    if ($PSBoundParameters.ContainsKey('RelayPort')) { $arguments += "RELAYPORT=$RelayPort" }
    if ($RelayServer -and -not $RelayKey) { throw '填写了 -RelayServer 时也要填写 -RelayKey。' }
    $options = @{FilePath = (Join-Path $env:SystemRoot 'System32\msiexec.exe'); PassThru = $true}
    if ($Quiet) {
        $arguments += '/qn'
        $options.WindowStyle = 'Hidden'
    }
    Write-Host "Windows Installer 日志  $LogPath"
    $process = Start-Process @options -ArgumentList $arguments
    $process.WaitForExit()
    $code = $process.ExitCode
    switch ($code) {
        0    { Write-Host '安装完成。可从开始菜单启动 AgentsHost 或打开环境诊断。' }
        1602 { Write-Host '已取消安装。' }
        3010 { Write-Host '安装完成。请重启 Windows 以完成文件替换。' }
        default { Write-Warning "安装失败（$code）。请查看上述日志。" }
    }
    exit $code
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
