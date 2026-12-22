@set "FROST_FILE=%~f0" & powershell -NoProfile -ExecutionPolicy Bypass -Command "& ([scriptblock]::Create(([IO.File]::ReadAllText($env:FROST_FILE) -split '\n', 2)[1])) %*" && exit /b 0 || exit /b 1
# 霜序 · FROST —— 冰川冷色灯效，六种颜色轮流，每 5 秒换一种
# 双击开启，再次双击关闭并恢复开启前的灯光。第一行是 bat，只负责启动；下面都是 PowerShell。
param([string]$Action)      # 内部用。run：后台循环；resume：由 灯光-恢复 开启，原来的灯光已经备份好

# ==================== 灯效，想调整只改这一段 ====================
$Seconds = 5                            # 每隔几秒换一种颜色
$Fade    = 1                            # 换颜色时用几秒过渡，0 就是直接切换
$Frames  = (210, 233, 255, 0.30),       # 霜白      R, G, B, 亮度
           (146, 223, 255, 0.36),       # 冰川蓝
           ( 81, 205, 255, 0.44),       # 极地青
           ( 64, 154, 255, 0.39),       # 电光蓝
           ( 87, 117, 255, 0.29),       # 深靛蓝
           (163, 177, 255, 0.26)        # 月光银蓝

# 各硬件的亮度系数，乘在上面的亮度上。左边是 OpenRGB 的设备类型编号
$Levels   = @{ 0 = 0.60                 # 主板灯光
               1 = 0.75                 # 内存条
               2 = 0.85                 # 显卡灯带
               3 = 1.15                 # 水冷头
               4 = 0.65 }               # 底部氛围灯
$FanLevel = 1.00                        # 机箱风扇：主板的 ARGB / 12V 接口，以及上面没有列出的设备

# ==================== 以下不用改 ====================
$ErrorActionPreference = 'Stop'
$ServerHost = '127.0.0.1'
$ServerPort = 6742
$library = Join-Path (Split-Path $env:FROST_FILE) 'lib-openrgb.ps1'
if (-not (Test-Path -LiteralPath $library)) {
    Write-Host '找不到 lib-openrgb.ps1。请把 霜序.bat 放回原来的文件夹，想放在桌面请创建快捷方式。' -ForegroundColor Red
    Read-Host '按回车关闭窗口'
    exit 1
}
. $library

# 某一时刻的颜色（0-255，已乘亮度）。平时停住不动，每段的最后 $Fade 秒平滑过渡到下一种
function Get-FrostColor([double]$Time) {
    $step = [math]::Floor($Time / $Seconds)
    $left = ($step + 1) * $Seconds - $Time          # 离换成下一种还有几秒
    $u    = if ($left -lt $Fade) { 1 - $left / $Fade } else { 0 }
    $u    = $u * $u * (3 - 2 * $u)                  # 缓入缓出
    $now, $next = $Frames[$step % $Frames.Count], $Frames[($step + 1) % $Frames.Count]
    foreach ($c in 0..2) { $now[$c] * $now[3] * (1 - $u) + $next[$c] * $next[3] * $u }
}

# 一台设备某一时刻的颜色数据，每颗灯 4 字节（R G B 0）
function Get-FrostFrame($dev, [double]$Time) {
    $rgb    = Get-FrostColor $Time
    $colors = New-Object byte[] (4 * $dev.LedCount)
    for ($i = 0; $i -lt $colors.Length; $i++) {
        if ($i % 4 -lt 3) { $colors[$i] = [math]::Min(255, $rgb[$i % 4] * $dev.Level[$i -shr 2]) }
    }
    return , $colors
}

# 能逐颗控制的设备。Direct 是要切到的模式，Level 是每颗灯的亮度系数，Last 是上次写入的颜色
function Get-FrostDevices($conn) {
    foreach ($dev in Get-AllDevices $conn) {
        $direct = Get-DirectMode $dev
        if (-not $direct -or $dev.LedCount -eq 0 -or -not (Get-ActiveMode $dev)) { continue }

        $type  = [int]$dev.DeviceType
        $own   = if ($Levels.ContainsKey($type)) { $Levels[$type] } else { $FanLevel }
        $level = @($own) * $dev.LedCount
        if ($type -eq 0 -and $dev.HasZoneLayout) {
            foreach ($zone in $dev.Zones | Where-Object { $_.Name -match '^(ARGB|D_?LED|LED_)' }) {
                for ($i = 0; $i -lt $zone.Count; $i++) { $level[$zone.Offset + $i] = $FanLevel }
            }
        }
        $dev | Add-Member -NotePropertyMembers @{ Direct = $direct; Level = $level; Last = '' } -PassThru
    }
}

# 切到 Direct 并写入这一刻的颜色，返回是否成功。亮度开到最大，明暗只由颜色决定；单独设过模式的分区改为跟随整机
function Enter-DirectMode($conn, $dev, [double]$Time) {
    [byte[]]$raw = $dev.Raw.Clone()
    Set-I32 $raw $dev.ActiveOffset $dev.Direct.Index
    if ($dev.Direct.HasBrightness) { Set-I32 $raw $dev.Direct.BrightOffset $dev.Direct.BrightMax }
    foreach ($zone in $dev.Zones) { Set-I32 $raw $zone.ActiveOffset (-1) }
    (Get-FrostFrame $dev $Time).CopyTo($raw, $dev.ColorOffset)
    try { Set-DeviceState $conn (ConvertFrom-DeviceBlob $raw $dev.Index) $dev; return $true }
    catch { Write-Host "$($dev.Name)：$($_.Exception.Message)" -ForegroundColor Yellow; return $false }
}

# 后台循环，直到进程被关闭。OpenRGB 重启、设备增减、灯珠数改变、电脑睡眠醒来，都会重新连接并接管一次
function Start-FrostLoop {
    $lock = Open-LockFile $FrostLock 5
    if (-not $lock) { Write-Host '霜序已经在运行。'; return }

    $known = @(Read-LightSnapshot $FrostSnapshot | ForEach-Object { $_.Identity })      # 只控制备份过的设备，否则关闭时恢复不了
    $start = [DateTime]::UtcNow
    while ($true) {
        $conn = $null
        try {
            $conn    = Open-SdkConnection
            $time    = ([DateTime]::UtcNow - $start).TotalSeconds
            $devices = @(Get-FrostDevices $conn | Where-Object { $known -ccontains $_.Identity -and (Enter-DirectMode $conn $_ $time) })
            do {
                $last = $time
                $wait = 100
                foreach ($dev in $devices) {
                    $colors = Get-FrostFrame $dev $time
                    $key = [Convert]::ToBase64String($colors)
                    if ($key -cne $dev.Last) { Send-LedColors $conn $dev $colors; $dev.Last = $key; $wait = 40 }      # 过渡时走密一点
                }
                Start-Sleep -Milliseconds $wait
                $time = ([DateTime]::UtcNow - $start).TotalSeconds
            } while ($devices.Count -gt 0 -and $time - $last -lt 5 -and -not (Test-DeviceListChanged $conn))
        }
        catch { Write-Host $_.Exception.Message }
        finally { Close-SdkConnection $conn }
        Start-Sleep -Seconds 2
    }
}

# 关闭其他正在控制灯光的脚本，也就是连着本机 OpenRGB 的 PowerShell / Python / Node 进程。OpenRGB 自己的窗口不受影响
function Stop-OtherScripts {
    Get-NetTCPConnection -RemotePort $ServerPort -State Established -ErrorAction SilentlyContinue |
        Where-Object { $_.RemoteAddress -in '127.0.0.1', '::1' -and $_.OwningProcess -ne $PID } |
        ForEach-Object { Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue } |
        Where-Object { $_.ProcessName -match '^(powershell|pwsh|python[\dw.]*|node)$' } |
        Sort-Object Id -Unique | ForEach-Object {
            Stop-Process -Id $_.Id -Force
            Write-Host "已关闭另一个灯光脚本：$($_.ProcessName)（PID $($_.Id)）"
        }
}

if ($Action -eq 'run') { Start-FrostLoop; exit }

# 双击：正在运行就关闭，否则开启
$lock = $null
$conn = $null
try {
    $running = Test-FrostRunning
    $lock = Stop-Frost
    if ($running) {
        if (Test-Path -LiteralPath $FrostSnapshot) { Restore-LightSnapshot $FrostSnapshot }
        Write-Host '霜序已关闭，灯光已恢复到开启前的样子。' -ForegroundColor Cyan
    }
    else {
        Stop-OtherScripts
        Initialize-OpenRGBServer
        $resume = $Action -eq 'resume' -and (Test-Path -LiteralPath $FrostSnapshot)
        if (-not $resume -and (Test-Path -LiteralPath $FrostSnapshot)) {
            try { Restore-LightSnapshot $FrostSnapshot -Leftover }
            catch { Write-Host "上次的灯光备份没能恢复，已忽略。$($_.Exception.Message)" -ForegroundColor Yellow }
        }

        $conn    = Open-SdkConnection
        $devices = @(Get-FrostDevices $conn)
        if (-not $resume) { Save-LightSnapshot $FrostSnapshot $devices }
        $devices = @($devices | Where-Object { Enter-DirectMode $conn $_ 0 })
        if ($devices.Count -eq 0) { throw 'OpenRGB 里没有可以控制的灯。' }
        $lock.Dispose()

        Start-Process $env:FROST_FILE run -WindowStyle Hidden
        $wait = [Diagnostics.Stopwatch]::StartNew()
        while (-not (Test-FrostRunning)) {
            if ($wait.Elapsed.TotalSeconds -gt 15) { throw '后台进程没有启动。' }
            Start-Sleep -Milliseconds 200
        }
        Write-Host '霜序已开启。再次双击 霜序.bat 即可关闭。' -ForegroundColor Cyan
        foreach ($dev in $devices) { Write-Host "  $($dev.Name)，$($dev.LedCount) 颗灯" }
    }
    Start-Sleep -Seconds 3
}
catch {
    Write-Host "出错了：$($_.Exception.Message)" -ForegroundColor Red
    Read-Host '按回车关闭窗口'
    exit 1
}
finally {
    Close-SdkConnection $conn
    if ($lock) { $lock.Dispose() }
}
