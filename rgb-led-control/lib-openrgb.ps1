#Requires -Version 5.1
<#
    lib-openrgb.ps1
    OpenRGB SDK（协议 v6）公共函数库，由 rgb-led.ps1 和 霜序.bat 点源引用。

    用法：
        . "$PSScriptRoot\lib-openrgb.ps1"

    依赖调用方提供（可选）：$ServerHost / $ServerPort，未定义时用默认值。
#>

#region ---------- 常量 ----------
$OrgbSdkVersion   = 6
$OrgbAckTimeoutMs = 3000

if (-not (Test-Path variable:ServerHost)) { $ServerHost = '127.0.0.1' }
if (-not (Test-Path variable:ServerPort)) { $ServerPort = 6742 }
#endregion

#region ---------- 本地二进制小工具 ----------
function Get-U32([byte[]]$b, [int]$p) { [BitConverter]::ToUInt32($b, $p) }
function Set-I32([byte[]]$b, [int]$p, [int]$v) { [BitConverter]::GetBytes($v).CopyTo($b, $p) }
#endregion

#region ---------- 确保 OpenRGB 服务在线 ----------
function Test-ServerPort {
    param([int]$TimeoutMs = 400)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($ServerHost, $ServerPort, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { return $false }
        $client.EndConnect($iar)
        return $true
    }
    catch { return $false }
    finally { $client.Close() }
}

function Wait-ServerPort {
    param([int]$Seconds = 30)
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        if (Test-ServerPort 500) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

function Initialize-OpenRGBServer {
    if (Test-ServerPort) { return }

    Write-Host "  [..]   OpenRGB SDK 服务未在监听，尝试启动…" -ForegroundColor Gray

    $svc = Get-Service -Name 'OpenRGB' -ErrorAction SilentlyContinue
    if ($svc) {
        if ($svc.Status -ne 'Running') {
            try { Start-Service -Name 'OpenRGB' -ErrorAction Stop }
            catch {
                throw @"
OpenRGB 服务（Windows 服务名: OpenRGB）没有运行，当前权限不足，无法启动它。
请用管理员身份打开 PowerShell 执行一次：
    Start-Service OpenRGB
（或把该服务的启动类型设为自动：Set-Service OpenRGB -StartupType Automatic）
"@
            }
        }
        if (Wait-ServerPort 30) { return }
        throw "OpenRGB 服务已启动，但端口 $ServerPort 仍无法连接。请检查服务配置里的 SDK Server 是否启用。"
    }

    $exe = @(
        'C:\Program Files\OpenRGB\OpenRGB.exe',
        'C:\Program Files (x86)\OpenRGB\OpenRGB.exe',
        (Join-Path $env:LOCALAPPDATA 'Programs\OpenRGB\OpenRGB.exe')
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1

    if (-not $exe) { throw "没有找到 OpenRGB（服务和程序都没有）。请先安装 OpenRGB 并启用其 SDK Server。" }

    Start-Process -FilePath $exe -ArgumentList '--server', '--startminimized', '--noautoconnect' | Out-Null
    if (Wait-ServerPort 30) { return }
    throw "OpenRGB 启动后端口 $ServerPort 仍不可用（设备检测可能需要管理员权限）。"
}
#endregion

#region ---------- 连接与收发 ----------
function Open-SdkConnection {
    $tcp = New-Object System.Net.Sockets.TcpClient
    $tcp.Connect($ServerHost, $ServerPort)
    $tcp.NoDelay = $true
    $stream = $tcp.GetStream()
    $stream.ReadTimeout = 1500
    $conn = [pscustomobject]@{ Tcp = $tcp; Stream = $stream; ListChanged = $false }

    # 声明协议版本（必须，否则服务器按最老格式发数据且不发 ACK）
    Send-Packet $conn 0 40 ([BitConverter]::GetBytes([uint32]$OrgbSdkVersion))
    $deadline = (Get-Date).AddSeconds(3)
    while ((Get-Date) -lt $deadline) {
        $pkt = Read-Packet $conn 400
        if ($null -eq $pkt) { break }
        if ($pkt.Id -eq 40) { break }
    }
    return $conn
}

function Close-SdkConnection($conn) {
    if ($conn -and $conn.Tcp) { try { $conn.Tcp.Close() } catch { } }
}

function Send-Packet($conn, [int]$DevId, [int]$PktId, [byte[]]$Data) {
    if ($null -eq $Data) { $Data = [byte[]]@() }
    $ms = New-Object System.IO.MemoryStream
    $bw = New-Object System.IO.BinaryWriter($ms)
    $bw.Write([byte[]]@(0x4F, 0x52, 0x47, 0x42))     # "ORGB"
    $bw.Write([uint32]$DevId)
    $bw.Write([uint32]$PktId)
    $bw.Write([uint32]$Data.Length)
    if ($Data.Length -gt 0) { $bw.Write($Data) }
    $bw.Flush()
    $bytes = $ms.ToArray()
    $conn.Stream.Write($bytes, 0, $bytes.Length)
    $conn.Stream.Flush()
}

function Read-Exact($conn, [int]$Count) {
    $buf = New-Object byte[] $Count
    $got = 0
    while ($got -lt $Count) {
        $n = $conn.Stream.Read($buf, $got, $Count - $got)
        if ($n -le 0) { throw 'OpenRGB 服务断开了连接。' }
        $got += $n
    }
    return , $buf
}

function Read-Packet($conn, [int]$TimeoutMs) {
    $conn.Stream.ReadTimeout = $TimeoutMs
    try { $header = Read-Exact $conn 16 }
    catch [System.IO.IOException] {
        if ($_.Exception.InnerException.ErrorCode -ne 10060) { throw }     # 10060 是读超时，其他都是连接断了
        return $null
    }

    if ($header[0] -ne 0x4F -or $header[1] -ne 0x52 -or $header[2] -ne 0x47 -or $header[3] -ne 0x42) {
        throw '收到非 OpenRGB SDK 数据，连接可能已错位。'
    }
    $dev  = Get-U32 $header 4
    $id   = Get-U32 $header 8
    $size = Get-U32 $header 12
    $data = if ($size -gt 0) { Read-Exact $conn $size } else { [byte[]]@() }
    # 100：设备列表变了。1150：某台设备有更新，第二个数是原因，3 表示改了分区的灯珠数
    if ($id -eq 100 -or ($id -eq 1150 -and (Get-U32 $data 4) -eq 3)) { $conn.ListChanged = $true }
    return [pscustomobject]@{ Dev = $dev; Id = $id; Data = $data }
}

# 重扫、热插拔后原来的设备 ID 会失效，改灯珠数后颜色数量会对不上，都要重新读取设备。先收完积压的通知再判断
function Test-DeviceListChanged($conn) {
    while ($conn.Stream.DataAvailable) { [void](Read-Packet $conn 200) }
    return $conn.ListChanged
}

function Wait-Ack($conn, [int]$DevId, [int]$PktId, [int]$TimeoutMs = $OrgbAckTimeoutMs) {
    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    while ((Get-Date) -lt $deadline) {
        $pkt = Read-Packet $conn 500
        if ($null -eq $pkt) { continue }
        if ($pkt.Id -eq 10 -and $pkt.Dev -eq $DevId -and $pkt.Data.Length -ge 8) {
            if ((Get-U32 $pkt.Data 0) -eq $PktId) { return (Get-U32 $pkt.Data 4) }
        }
    }
    return -1
}

function Get-AckMessage([int]$Status) {
    switch ($Status) {
        0       { 'OK' }
        -1      { '未收到 ACK（超时）' }
        1       { '服务器报告一般错误' }
        2       { '服务器不支持该操作' }
        3       { '服务器拒绝（非本地客户端）' }
        4       { '设备 ID 无效' }
        5       { '数据格式无效' }
        default { "未知状态 $Status" }
    }
}
#endregion

#region ---------- 读取 / 解析设备 ----------
# v6 用服务器分配的唯一 ID 寻址设备。重扫或热插拔后 ID 会变，不能用序号代替
function Get-DeviceIds($conn) {
    Send-Packet $conn 0 0 $null
    $deadline = (Get-Date).AddSeconds(4)
    while ((Get-Date) -lt $deadline) {
        $pkt = Read-Packet $conn 800
        if ($null -eq $pkt -or $pkt.Id -ne 0) { continue }
        $count = Get-U32 $pkt.Data 0
        if ($pkt.Data.Length -ne (4 + 4 * $count)) { throw '需要支持 OpenRGB SDK v6 的服务器。' }
        for ($i = 0; $i -lt $count; $i++) { Get-U32 $pkt.Data (4 + 4 * $i) }
        return
    }
    throw 'OpenRGB 没有返回设备列表。'
}

function Get-DeviceBlob($conn, [int]$DevId) {
    for ($try = 0; $try -lt 3; $try++) {
        Send-Packet $conn $DevId 1 $null
        $deadline = (Get-Date).AddSeconds(4)
        while ((Get-Date) -lt $deadline) {
            $pkt = Read-Packet $conn 900
            if ($null -eq $pkt -or $pkt.Dev -ne $DevId) { continue }
            if ($pkt.Id -eq 1) { return , $pkt.Data }
            # 正常情况下数据先于 ACK 到达；只有 ACK 说明这个 ID 已经不在了
            if ($pkt.Id -eq 10 -and (Get-U32 $pkt.Data 0) -eq 1) { throw "设备 $DevId 已不存在。" }
        }
    }
    throw "读取设备 $DevId 的数据失败。"
}

function Read-BlobString($reader) {
    $count = $reader.ReadUInt16()
    $bytes = $reader.ReadBytes($count)
    if ($bytes.Length -ne $count) { throw 'OpenRGB 字符串数据不完整。' }
    [Text.Encoding]::UTF8.GetString($bytes).TrimEnd([char]0)
}

# 整机和分区的模式列表格式相同。Start..End 是模式在原始数据里的字节区间，改模式时整段发回
function Read-BlobModes($reader, [int]$Count) {
    $stream = $reader.BaseStream
    for ($index = 0; $index -lt $Count; $index++) {
        $start  = [int]$stream.Position
        $name   = Read-BlobString $reader
        $fields = [int]$stream.Position
        # flags speed_min speed_max bright_min bright_max colors_min colors_max speed brightness direction color_mode
        $value  = @(for ($i = 0; $i -lt 11; $i++) { $reader.ReadUInt32() })
        $colorCount = $reader.ReadUInt16()
        $stream.Position += 4 * $colorCount

        [pscustomobject]@{
            Index         = $index
            Name          = $name
            Start         = $start
            End           = [int]$stream.Position
            Flags         = $value[0]
            BrightMin     = $value[3]
            BrightMax     = $value[4]
            Brightness    = $value[8]
            BrightOffset  = $fields + 32
            HasBrightness = (($value[0] -band 0x10) -ne 0 -and $value[4] -gt $value[3])
            UsesLedColors = (($value[0] -band 0x20) -ne 0 -and $value[10] -eq 1)      # 颜色来自逐颗灯珠，而不是模式自带或随机
        }
    }
}

# 解析 v6 设备数据。带 Offset 的字段是它在原始数据里的位置，便于改几个字节后整体发回
function ConvertFrom-DeviceBlob([byte[]]$Blob, [int]$Id) {
    $stream = [IO.MemoryStream]::new($Blob)
    $reader = [IO.BinaryReader]::new($stream)
    try {
        $stream.Position = 4       # data_size
        $deviceType = $reader.ReadUInt32()
        # 名字 厂商 描述 固件 序列号 位置
        $strings  = @(for ($i = 0; $i -lt 6; $i++) { Read-BlobString $reader })
        $identity = [Convert]::ToBase64String($Blob, 4, ($stream.Position - 4))

        $modeCount    = $reader.ReadUInt16()
        $activeOffset = [int]$stream.Position
        $active       = $reader.ReadUInt32()
        $modes        = @(Read-BlobModes $reader $modeCount)

        $zoneCount = $reader.ReadUInt16()
        $offset = 0
        $zones = @(for ($index = 0; $index -lt $zoneCount; $index++) {
            $name = Read-BlobString $reader
            $stream.Position += 12   # 类型、最少和最多灯珠数
            $count = $reader.ReadUInt32()
            $matrixSize = $reader.ReadUInt16()
            $stream.Position += $matrixSize
            $segmentCount = $reader.ReadUInt16()
            for ($segment = 0; $segment -lt $segmentCount; $segment++) {
                $null = Read-BlobString $reader
                $stream.Position += 12
                $segmentMatrixSize = $reader.ReadUInt16()
                $stream.Position += $segmentMatrixSize + 4
            }
            $flags = $reader.ReadUInt32()
            if (($flags -band 1) -and $count -gt 1) { $count = 1 }      # 只支持整体特效的分区只占一个颜色
            $zoneActiveOffset = [int]$stream.Position
            $zoneActive    = $reader.ReadInt32()                        # -1 表示跟随整机模式
            $zoneModeCount = $reader.ReadUInt16()
            $zoneModes     = @(Read-BlobModes $reader $zoneModeCount)
            $displayName   = Read-BlobString $reader
            $label = if ($displayName) { $displayName } else { $name }
            [pscustomobject]@{
                Index = $index; Name = $name; Label = $label          # Name 是接口原名，Label 是用户在 OpenRGB 里起的名字
                Count = $count; Offset = $offset
                Active = $zoneActive; ActiveOffset = $zoneActiveOffset; Modes = $zoneModes
            }
            $offset += $count
        })

        $ledCount = $reader.ReadUInt16()
        for ($i = 0; $i -lt $ledCount; $i++) { $null = Read-BlobString $reader }
        $colorCount  = $reader.ReadUInt16()
        $colorOffset = [int]$stream.Position
        $colors      = $reader.ReadBytes(4 * $colorCount)
        if ($colors.Length -ne 4 * $colorCount) { throw "设备 $($strings[0]) 的颜色数据不完整。" }
    }
    finally { $reader.Dispose() }

    $kind = if ($deviceType -eq 2 -or $strings[0] -match 'GeForce|Radeon|RTX|GTX|NVIDIA|Intel.*Arc') { 'gpu' }
            elseif ($deviceType -eq 0) { 'mb' }
            else { 'other' }

    return [pscustomobject]@{
        Index         = $Id
        Name          = $strings[0]
        Vendor        = $strings[1]
        Version       = $strings[3]
        Location      = $strings[5]
        Identity      = $identity          # 设备自身的描述，OpenRGB 重启或重扫后仍不变
        Kind          = $kind
        DeviceType    = $deviceType
        Active        = $active
        ActiveOffset  = $activeOffset
        Modes         = $modes
        Zones         = $zones
        HasZoneLayout = ($offset -eq $colorCount)
        LedCount      = [int]$colorCount
        Colors        = $colors            # 每颗灯 4 字节：R G B 0
        ColorOffset   = $colorOffset
        Raw           = $Blob
    }
}

function Get-ActiveMode($device) {
    $device.Modes | Where-Object { $_.Index -eq $device.Active } | Select-Object -First 1
}

# 逐颗设色的 Direct 模式，霜序靠它控制灯珠。设备没有时返回空
function Get-DirectMode($device) {
    $device.Modes | Where-Object { $_.Name -eq 'Direct' -and $_.UsesLedColors } | Select-Object -First 1
}

function Get-AllDevices($conn) {
    $conn.ListChanged = $false
    foreach ($id in @(Get-DeviceIds $conn)) { ConvertFrom-DeviceBlob (Get-DeviceBlob $conn $id) $id }
}
#endregion

#region ---------- 写入 ----------
function Send-DeviceCommand($conn, $device, [int]$PktId, [byte[]]$Payload) {
    Send-Packet $conn $device.Index $PktId $Payload
    $status = Wait-Ack $conn $device.Index $PktId
    if ($status -ne 0) { throw "OpenRGB 没有执行指令 ${PktId}：$(Get-AckMessage $status)" }
}

# 把 $device.Raw 里的模式发给服务器。给出 ZoneIndex 时只改这个分区，$mode 为空表示让分区跟随整机
function Send-ModeUpdate($conn, $device, $mode, [int]$ZoneIndex = -1) {
    $ms = New-Object System.IO.MemoryStream
    $bw = New-Object System.IO.BinaryWriter($ms)
    $bw.Write([uint32]0)                    # data size，写完再填
    if ($ZoneIndex -ge 0) { $bw.Write([int32]$ZoneIndex) }
    if ($mode) {
        $bw.Write([int32]$mode.Index)
        $bw.Write($device.Raw, $mode.Start, $mode.End - $mode.Start)
    }
    else { $bw.Write([int32](-1)) }
    $bw.Flush()

    $payload = $ms.ToArray()
    Set-I32 $payload 0 $payload.Length
    $pktId = if ($ZoneIndex -ge 0) { 1103 } else { 1101 }
    Send-DeviceCommand $conn $device $pktId $payload
}

# 写所有灯珠的颜色，$Colors 每颗灯 4 字节（R G B 0）
function Send-LedColors($conn, $device, [byte[]]$Colors) {
    $payload = New-Object byte[] (6 + $Colors.Length)
    Set-I32 $payload 0 $payload.Length
    [BitConverter]::GetBytes([uint16]($Colors.Length / 4)).CopyTo($payload, 4)
    $Colors.CopyTo($payload, 6)
    Send-DeviceCommand $conn $device 1050 $payload
}

# 模式和分区的名字，用来确认备份和设备对得上
function Get-LayoutKey($device) {
    $names = @($device.Modes) + @($device.Zones) | ForEach-Object { $_.Name }
    $names -join '|'
}

# 让 $current 变成 $target 的样子。$target 来自备份，或在当前数据上改出来
function Set-DeviceState($conn, $target, $current) {
    if ((Get-LayoutKey $target) -cne (Get-LayoutKey $current)) { throw '分区或模式列表已变更' }
    $target.Index = $current.Index
    if ($target.LedCount -ne $current.LedCount) {
        # 备份之后改过灯珠数：颜色按分区对应过去，多出来的灯珠不亮
        $colors = New-Object byte[] (4 * $current.LedCount)
        foreach ($zone in $current.Zones) {
            $old = $target.Zones[$zone.Index]
            [Array]::Copy($target.Colors, 4 * $old.Offset, $colors, 4 * $zone.Offset, 4 * [math]::Min($old.Count, $zone.Count))
        }
        $target.Colors   = $colors
        $target.LedCount = $current.LedCount
    }

    # 其他模式的亮度也可能被我们改过（Direct 会被开到最亮），先还原它们
    foreach ($mode in $target.Modes) {
        if ($mode.Index -ne $target.Active -and $mode.Brightness -ne $current.Modes[$mode.Index].Brightness) {
            Send-ModeUpdate $conn $target $mode
        }
    }

    $active = $target.Modes[$target.Active]
    $colorsChanged = [Convert]::ToBase64String($target.Colors) -cne [Convert]::ToBase64String($current.Colors)
    if ($active.UsesLedColors) {
        # 必须先切模式再写颜色：华硕显卡把颜色存进当前模式的寄存器，反过来会写错地方
        Send-ModeUpdate $conn $target $active
        if ($target.LedCount -gt 0) { Send-LedColors $conn $target $target.Colors }
    }
    else {
        # 内置特效则最后切模式，免得写颜色打断特效
        if ($colorsChanged) { Send-LedColors $conn $target $target.Colors }
        Send-ModeUpdate $conn $target $active
    }

    foreach ($zone in $target.Zones) {
        if ($zone.Active -ge 0) { Send-ModeUpdate $conn $target $zone.Modes[$zone.Active] $zone.Index }
        elseif ($current.Zones[$zone.Index].Active -ge 0) { Send-ModeUpdate $conn $target $null $zone.Index }
    }
}
#endregion

#region ---------- 灯光备份 / 恢复 ----------
function Save-LightSnapshot([string]$Path, $devices) {
    $records = @($devices | ForEach-Object { @{ Id = $_.Index; Blob = [Convert]::ToBase64String($_.Raw) } })
    @{ Devices = $records } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath "$Path.tmp" -Encoding UTF8
    Move-Item -LiteralPath "$Path.tmp" -Destination $Path -Force
}

function Read-LightSnapshot([string]$Path) {
    $snapshot = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($record in $snapshot.Devices) { ConvertFrom-DeviceBlob ([Convert]::FromBase64String($record.Blob)) $record.Id }
}

# 全部恢复成功才删除备份。-Leftover 表示备份是上次没有正常关闭（例如直接关机）留下的：
# 这时已经不在 Direct 模式的设备，说明灯光后来换过，以现在的为准
function Restore-LightSnapshot([string]$Path, [switch]$Leftover) {
    Initialize-OpenRGBServer
    $conn = Open-SdkConnection
    try {
        $devices  = @(Get-AllDevices $conn)
        $failures = @(foreach ($saved in @(Read-LightSnapshot $Path)) {
            try {
                $live = @($devices | Where-Object { $_.Identity -ceq $saved.Identity })
                if ($live.Count -ne 1) { throw '设备离线' }
                if ($Leftover -and (Get-ActiveMode $live[0]).Name -ne 'Direct') { continue }
                Set-DeviceState $conn $saved $live[0]
            }
            catch { "$($saved.Name)：$($_.Exception.Message)" }
        })
    }
    finally { Close-SdkConnection $conn }

    if ($failures.Count -gt 0) { throw "灯光没有全部恢复。$($failures -join '；')" }
    Remove-Item -LiteralPath $Path
}
#endregion

#region ---------- 霜序的运行状态 ----------
$FrostDir      = Join-Path $env:LOCALAPPDATA 'RGBLedSwitch'
$FrostLock     = Join-Path $FrostDir 'frost.lock'               # 由运行中的霜序独占，内容是它的 PID
$FrostSnapshot = Join-Path $FrostDir 'frost.snapshot.json'      # 霜序开启前的灯光
[void][IO.Directory]::CreateDirectory($FrostDir)

# 独占打开锁文件，被别的进程占用时返回空。进程结束（包括被强制结束）后系统会自动释放锁
function Open-LockFile([string]$Path, [double]$WaitSeconds = 0) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        try {
            $lock = [IO.File]::Open($Path, 'OpenOrCreate', 'ReadWrite', 'Read')
            $id = [Text.Encoding]::ASCII.GetBytes("$PID")
            $lock.SetLength(0)
            $lock.Write($id, 0, $id.Length)
            $lock.Flush()
            return $lock
        }
        catch [IO.IOException] {
            if (($_.Exception.HResult -band 0xffff) -notin 32, 33) { throw }
        }
        if ($watch.Elapsed.TotalSeconds -ge $WaitSeconds) { return }
        Start-Sleep -Milliseconds 100
    }
}

function Test-FrostRunning {
    $lock = Open-LockFile $FrostLock
    if (-not $lock) { return $true }
    $lock.Dispose()
    return $false
}

# 关闭后台的霜序并返回它的锁。持有期间霜序不会启动，用完要 Dispose
function Stop-Frost {
    $lock = Open-LockFile $FrostLock
    if (-not $lock) {
        $stream = [IO.File]::Open($FrostLock, 'Open', 'Read', 'ReadWrite')
        try { $id = [int][IO.StreamReader]::new($stream).ReadToEnd() } finally { $stream.Dispose() }
        Stop-Process -Id $id -Force -ErrorAction SilentlyContinue
        $lock = Open-LockFile $FrostLock 5
        if (-not $lock) { throw '霜序没有退出，请稍后再试。' }
    }
    return $lock
}
#endregion
