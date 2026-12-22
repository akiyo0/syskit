#Requires -Version 5.1
<#
.SYNOPSIS
    关闭 / 恢复显卡和主板的 LED 灯光（通过 OpenRGB 本地 SDK 服务）。

.DESCRIPTION
    直接和本机的 OpenRGB SDK 服务 (127.0.0.1:6742) 通信，不依赖 GUI 窗口：
      * 有 "Off" 模式的设备（例如华硕显卡）：熄灭时切到 Off，恢复时切回原模式。
      * 逐颗设色的模式（Direct 等）：按百分比缩放颜色，熄灭就是写全黑。
      * 其余支持亮度的模式：直接写亮度。
    调暗或熄灭前会记下设备的完整灯光（模式 / 颜色 / 分区模式），on 时按它恢复。
    每次写入都会检查 OpenRGB 返回的 ACK，并回读设备数据核对；有设备没做到时退出码为 1。
    如果霜序正在运行，off 和 on 都会先关闭它。

.PARAMETER Action
    off     关闭灯光（亮度 0%）
    on      恢复灯光（亮度 100%）
    frost   恢复灯光并开启霜序，已经开着就不动它。双击 灯光-恢复.cmd 就是执行它
    list    列出设备、当前模式和亮度范围（默认）

.PARAMETER Target
    all     OpenRGB 识别到的所有设备（默认）
    gpu     只处理显卡
    mb      只处理主板

.PARAMETER Percent
    覆盖默认亮度百分比：off 默认 0，on 默认 100。
    大于 0 时不会熄灭设备；当前模式无法调光的设备（例如显卡的内置特效）保持原样。

.EXAMPLE
    .\rgb-led.ps1 off

.EXAMPLE
    .\rgb-led.ps1 on -Target gpu

.EXAMPLE
    .\rgb-led.ps1 frost

.EXAMPLE
    .\rgb-led.ps1 list
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('off', 'on', 'frost', 'list')]
    [string]$Action = 'list',

    [ValidateSet('all', 'gpu', 'mb')]
    [string]$Target = 'all',

    [ValidateRange(0, 100)]
    [int]$Percent = -1,

    [string]$ServerHost = '127.0.0.1',
    [int]$ServerPort = 6742
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'lib-openrgb.ps1')

$STATE_DIR  = Join-Path $env:LOCALAPPDATA 'RGBLedSwitch'
$STATE_FILE = Join-Path $STATE_DIR 'state.json'

#region ---------- 控制台输出 ----------
function Write-Ok      ([string]$m) { Write-Host "  [OK]   $m" -ForegroundColor Green }
function Write-Warn    ([string]$m) { Write-Host "  [警告] $m" -ForegroundColor Yellow }
function Write-Fail    ([string]$m) { Write-Host "  [失败] $m" -ForegroundColor Red }
function Write-Title   ([string]$m) { Write-Host ""; Write-Host $m -ForegroundColor Cyan }
#endregion

#region ---------- 模式 / 亮度 ----------
function Get-BrightnessPercent($mode) {
    if (-not $mode.HasBrightness) { return 0 }
    return [int][math]::Round(100.0 * ($mode.Brightness - $mode.BrightMin) / ($mode.BrightMax - $mode.BrightMin))
}

function ConvertTo-AbsoluteBrightness($mode, [int]$PercentValue) {
    return [int]($mode.BrightMin + [math]::Round(($mode.BrightMax - $mode.BrightMin) * ($PercentValue / 100.0)))
}

function Find-OffMode($device) {
    $device.Modes | Where-Object { $_.Name -match '^(Off|Disabled|None|关闭)$' } | Select-Object -First 1
}

function Test-IsOffMode($mode) {
    $mode -and ($mode.Name -match '^(Off|Disabled|None|关闭)$')
}

# 以 $base 的灯光为 100%，算出调到指定百分比后设备应有的样子；Limits 是没法调光的模式名
function Get-DimmedDevice($base, [int]$PercentValue) {
    [byte[]]$raw = $base.Raw.Clone()
    $inUse   = @(Get-ActiveMode $base)
    $limits  = @()

    if ($PercentValue -eq 0) {
        # 单独设过模式的分区不受整机模式影响，先让它们跟随整机
        foreach ($zone in $base.Zones) { Set-I32 $raw $zone.ActiveOffset (-1) }
        $offMode = Find-OffMode $base
        if ($offMode) {
            Set-I32 $raw $base.ActiveOffset $offMode.Index
            $inUse = @()
        }
    }
    else {
        $inUse += @($base.Zones | Where-Object { $_.Active -ge 0 } | ForEach-Object { $_.Modes[$_.Active] })
    }

    $scaleColors = $false
    foreach ($mode in $inUse) {
        if ($mode.UsesLedColors) {
            # 只缩放颜色，亮度值保持最大：技嘉主板的灯带分区在 Direct 模式下不理会亮度值
            $scaleColors = $true
            if ($mode.HasBrightness) { Set-I32 $raw $mode.BrightOffset $mode.BrightMax }
        }
        elseif ($mode.HasBrightness) {
            Set-I32 $raw $mode.BrightOffset (ConvertTo-AbsoluteBrightness $mode $PercentValue)
        }
        elseif ($PercentValue -lt 100) { $limits += $mode.Name }
    }
    if ($scaleColors) {
        for ($i = 0; $i -lt $base.Colors.Length; $i++) {
            $raw[$base.ColorOffset + $i] = [byte][math]::Round($base.Colors[$i] * $PercentValue / 100.0)
        }
    }

    return [pscustomobject]@{ Device = (ConvertFrom-DeviceBlob $raw $base.Index); Limits = $limits }
}

# 本来就不亮：Off 模式，或者逐颗颜色全黑
function Test-IsDark($device) {
    if (@($device.Zones | Where-Object { $_.Active -ge 0 }).Count -gt 0) { return $false }
    $mode = Get-ActiveMode $device
    if (Test-IsOffMode $mode) { return $true }
    return ($mode.UsesLedColors -and @($device.Colors | Where-Object { $_ -ne 0 }).Count -eq 0)
}
#endregion

#region ---------- 状态记忆 ----------
function Get-StateProp($obj, [string]$name) {
    if ($null -eq $obj) { return $null }
    if ($obj -is [hashtable]) { if ($obj.ContainsKey($name)) { return $obj[$name] } return $null }
    $prop = $obj.PSObject.Properties[$name]
    if ($prop) { return $prop.Value }
    return $null
}

function Read-State {
    if (-not (Test-Path $STATE_FILE)) { return @{} }
    try {
        $raw = Get-Content $STATE_FILE -Raw -Encoding UTF8 | ConvertFrom-Json
        $map = @{}
        if ($raw -and $raw.devices) {
            foreach ($prop in $raw.devices.PSObject.Properties) { $map[$prop.Name] = $prop.Value }
        }
        return $map
    }
    catch { return @{} }
}

function Write-State([hashtable]$Map) {
    if (-not (Test-Path $STATE_DIR)) { New-Item -ItemType Directory -Path $STATE_DIR -Force | Out-Null }
    $devices = [ordered]@{}
    foreach ($key in $Map.Keys) { $devices[$key] = $Map[$key] }
    $doc = [ordered]@{ updatedAt = (Get-Date).ToString('s'); devices = $devices }
    $doc | ConvertTo-Json -Depth 6 | Set-Content -Path $STATE_FILE -Encoding UTF8
}

# 同名设备（例如两条同型号内存）靠位置区分
function Get-StateKey($device, $all) {
    if (@($all | Where-Object { $_.Name -eq $device.Name }).Count -eq 1) { return $device.Name }
    return "$($device.Name) @ $($device.Location)"
}

# 看得见的灯光设置。用来判断设备是否还停在我们上次调完的样子；熄灭时其余设置看不见，不计入
function Get-LightSignature($device) {
    $mode = Get-ActiveMode $device
    $own  = @($device.Zones | Where-Object { $_.Active -ge 0 })
    if ((Test-IsOffMode $mode) -and $own.Count -eq 0) { return 'off' }

    $inUse = @($mode) + @($own | ForEach-Object { $_.Modes[$_.Active] })
    $parts = @($own | ForEach-Object { $_.Index }) +
             @($inUse | ForEach-Object { [Convert]::ToBase64String($device.Raw, $_.Start, $_.End - $_.Start) })
    if (@($inUse | Where-Object { $_.UsesLedColors }).Count -gt 0) { $parts += [Convert]::ToBase64String($device.Colors) }
    return ($parts -join ' ')
}

# 调光以哪份灯光为 100%：设备还停在我们调完的样子（或处于 Off）就用当时记下的，否则用户改过灯，以现在的为准
function Get-BaseDevice($device, $saved) {
    $isOff  = Test-IsOffMode (Get-ActiveMode $device)
    $before = Get-StateProp $saved 'before'
    $mode   = Get-StateProp $saved 'mode'
    if ($before) {
        $base = ConvertFrom-DeviceBlob ([Convert]::FromBase64String($before)) $device.Index
        $ours = $isOff -or @(Get-StateProp $saved 'after') -ccontains (Get-LightSignature $device)
        if ($ours -and (Get-LayoutKey $base) -ceq (Get-LayoutKey $device)) { return $base }
    }
    elseif ($isOff -and $null -ne $mode -and [int]$mode -lt $device.Modes.Count) {
        # 旧版 state.json 只记了原模式的序号
        [byte[]]$raw = $device.Raw.Clone()
        Set-I32 $raw $device.ActiveOffset ([int]$mode)
        return (ConvertFrom-DeviceBlob $raw $device.Index)
    }
    return $device
}
#endregion

#region ---------- 显示 / 操作 ----------
function Show-Devices($devices) {
    foreach ($dev in $devices) {
        $mode = Get-ActiveMode $dev
        $kindText = switch ($dev.Kind) { 'gpu' { '显卡  ' } 'mb' { '主板  ' } default { '其他  ' } }
        Write-Title "$kindText$($dev.Name)"
        Write-Host ("        厂商: {0}   固件: {1}   灯珠: {2}" -f $dev.Vendor, $dev.Version, $dev.LedCount) -ForegroundColor DarkGray
        if (-not $mode) { Write-Host '        当前: 模式未知' }
        elseif ($mode.HasBrightness) {
            Write-Host ("        当前: 模式 [{0}]  亮度 {1}%  (硬件范围 {2}..{3})" -f `
                $mode.Name, (Get-BrightnessPercent $mode), $mode.BrightMin, $mode.BrightMax)
        }
        else { Write-Host ("        当前: 模式 [{0}]，该模式没有亮度设置" -f $mode.Name) }
        foreach ($zone in $dev.Zones) {
            if ($zone.Active -ge 0) { Write-Host ("        分区 [{0}] 单独使用模式 [{1}]" -f $zone.Label, $zone.Modes[$zone.Active].Name) }
        }
        $names = ($dev.Modes | ForEach-Object { $_.Name }) -join ' / '
        Write-Host ("        可用模式: {0}" -f $names) -ForegroundColor DarkGray
    }
}

# 把设备调到指定百分比（0 = 熄灭，100 = 恢复），返回没有做到的设备数
function Set-LightLevel($conn, $all, $devices, [int]$PercentValue, [hashtable]$state) {
    $failed = 0
    $sent   = @()

    foreach ($dev in $devices) {
        Write-Title $dev.Name
        $mode = Get-ActiveMode $dev
        if (-not $mode) { Write-Fail '读不到当前模式，无法处理。'; $failed++; continue }

        $key      = Get-StateKey $dev $all
        $base     = Get-BaseDevice $dev $state[$key]
        $baseMode = Get-ActiveMode $base
        if ($PercentValue -gt 0 -and (Test-IsDark $base)) {
            Write-Fail "无法恢复：设备现在是灭的（模式 [$($baseMode.Name)]），也没有可回退的历史记录。"
            Write-Warn '请在 OpenRGB / RGB Fusion 里重新设置一次灯光。以后用 off 熄灭会记住原来的灯光。'
            $failed++
            continue
        }

        $result = Get-DimmedDevice $base $PercentValue
        $want   = $result.Device
        if ($result.Limits.Count -gt 0) {
            $names = $result.Limits -join '、'
            if ($PercentValue -eq 0) {
                Write-Fail "模式 [$names] 没有亮度，设备也没有 Off 模式，无法熄灭。"
                $failed++
                continue
            }
            Write-Warn "模式 [$names] 不支持调光，保持原来的亮度。"
            if ((Get-LightSignature $want) -ceq (Get-LightSignature $dev)) { continue }
        }

        if ($PercentValue -lt 100 -and -not (Test-IsDark $base)) {
            # 先记下再改灯，中途出错也能恢复。after 同时记改之前的样子，以防停在改之前
            $state[$key] = [pscustomobject]@{
                modeName = $baseMode.Name; changedAt = (Get-Date).ToString('s')
                before   = [Convert]::ToBase64String($base.Raw)
                after    = @((Get-LightSignature $dev), (Get-LightSignature $want))
            }
            Write-State $state
        }
        try { Set-DeviceState $conn $want $dev }
        catch { Write-Fail "设置失败：$($_.Exception.Message)"; $failed++; continue }

        if ($PercentValue -eq 0) { Write-Ok "已熄灭（原模式 [$($baseMode.Name)]）" }
        elseif ($result.Limits.Count -gt 0) { Write-Ok "已设为模式 [$($baseMode.Name)]" }
        else { Write-Ok "模式 [$($baseMode.Name)] 亮度 -> $PercentValue%" }
        $sent += [pscustomobject]@{ Key = $key; Device = $want }
    }

    if ($sent.Count -eq 0) { return $failed }

    Write-Title '回读校验'
    Start-Sleep -Milliseconds 300
    $fresh = @(Get-AllDevices $conn)
    foreach ($item in $sent) {
        $now = $fresh | Where-Object { $_.Index -eq $item.Device.Index } | Select-Object -First 1
        if ($now -and (Get-LightSignature $now) -ceq (Get-LightSignature $item.Device)) {
            Write-Ok "$($item.Device.Name): 模式 [$((Get-ActiveMode $now).Name)]，与预期一致"
            if ($PercentValue -eq 100 -and $state.ContainsKey($item.Key)) {
                $state.Remove($item.Key)
                Write-State $state
            }
        }
        else {
            Write-Warn "$($item.Device.Name): 回读与预期不一致，可能有其他灯光软件（例如 RGB Fusion）正在改灯"
            $failed++
        }
    }
    return $failed
}
#endregion

# ---------------- 入口 ----------------
if ($Action -eq 'frost' -and (Test-FrostRunning)) {
    Write-Ok '霜序已经开着。'
    exit 0
}

try { Initialize-OpenRGBServer }
catch {
    Write-Host ""
    Write-Fail $_.Exception.Message
    exit 1
}

$conn = $null
$lock = $null
try {
    if ($Action -ne 'list') {
        # 霜序会不停地改灯，先关掉它，再恢复它开启前的灯光
        $running = Test-FrostRunning
        $lock = Stop-Frost
        if ($running) { Write-Ok '霜序已关闭' }
        if (Test-Path -LiteralPath $FrostSnapshot) {
            try { Restore-LightSnapshot $FrostSnapshot -Leftover:(-not $running) }
            catch { Write-Warn "没能恢复霜序开启前的灯光：$($_.Exception.Message)" }
        }
    }

    $conn  = Open-SdkConnection
    $all   = @(Get-AllDevices $conn)
    $state = Read-State

    if ($Action -eq 'frost') {
        # 霜序能控制的设备先不点亮，只把关灯前的灯光交给霜序保管，关闭霜序时再恢复。这样直接亮起霜序，不会先闪一下旧灯光
        $base = @($all | Where-Object { Get-DirectMode $_ } | ForEach-Object { Get-BaseDevice $_ $state[(Get-StateKey $_ $all)] })
        Save-LightSnapshot $FrostSnapshot $base
        $selected = @($all | Where-Object { -not (Get-DirectMode $_) })
    }
    else {
        $selected = @(switch ($Target) {
            'gpu'   { $all | Where-Object { $_.Kind -eq 'gpu' } }
            'mb'    { $all | Where-Object { $_.Kind -eq 'mb' } }
            default { $all }
        })
        if ($selected.Count -eq 0) {
            Write-Fail "没有匹配到设备（Target=$Target）。检测到的设备：$(($all | ForEach-Object { $_.Name }) -join '; ')"
            exit 1
        }
    }

    if ($Action -eq 'list') { Show-Devices $selected }
    else {
        $pct    = if ($Percent -ge 0) { $Percent } elseif ($Action -eq 'off') { 0 } else { 100 }
        $failed = Set-LightLevel $conn $all $selected $pct $state
        if ($failed -gt 0 -and $Action -ne 'frost') { exit 1 }
    }
    Write-Host ""
}
catch {
    Write-Host ""
    Write-Fail $_.Exception.Message
    exit 1
}
finally {
    Close-SdkConnection $conn
    if ($lock) { $lock.Dispose() }
}

# 到这里已经断开连接、放开了锁，由霜序点亮其余设备
if ($Action -eq 'frost') {
    & (Join-Path $PSScriptRoot '霜序.bat') resume
    exit $LASTEXITCODE
}
