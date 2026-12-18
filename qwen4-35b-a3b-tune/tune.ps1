# Qwen4-35B-A3B 一键调参（llama.cpp Vulkan 版，Windows）
# 在你自己的电脑上，按 3 个场景分别试出“专家放内存几层”（-ncmoe）最合适：
# 显存不溢出的前提下，尽量多放到显卡上。最后生成 3 个启动脚本和一份结果。
#
# 用法：双击“一键调参.bat”，按提示把 llama-server.exe 和模型文件拖进窗口。想改上下文大小，改下面“场景”里的 Ctx。
# 只在 AMD RX 6600 XT 8G + 64G 内存上验证过，别的配置欢迎反馈。

param(
    [string]$LlamaDir = '',   # llama-server.exe 所在文件夹，留空就提示拖进来
    [string]$Model = '',      # 模型文件（分片的填 -00001-of- 那个），留空就提示拖进来
    [string]$Device = '',     # 例如 Vulkan1，留空就列出来让你选
    [string]$Pick = '',       # 例如 "1 3"，留空就提示选择；用这个参数时上下文用默认值
    [int]$ServePort = 0,      # 启动脚本用的端口，留空就提示输入
    [int]$Batch = 0           # 读入批量 -ub，留空就提示输入（默认 4096）
)

$ErrorActionPreference = 'Stop'
# 双击 .bat 运行时，结果放在脚本旁边；用一行命令在线运行时，放到桌面的 Qwen4-tune 文件夹
if ($MyInvocation.MyCommand.Path) { $Here = Split-Path -Parent $MyInvocation.MyCommand.Path }
else { $Here = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Qwen4-tune'; New-Item -ItemType Directory -Force $Here | Out-Null }
$Port = 18089
$OverflowGB = 0.15            # 共享 GPU 内存比基线多出这么多，就算溢出
$SlowRatio = 0.8              # 读入比“专家全放内存”还慢两成以上，也算溢出（溢出后读入会断崖式变慢）

# ---------------- 场景（可以改 Ctx） ----------------
$Scenarios = @(
    @{ Key = 'chat';  Name = '日常聊天';   Ctx = 16384; BigBatch = $true;  PromptTok = 4500; Extra = @() },
    @{ Key = 'long';  Name = '读长文';     Ctx = 36864; BigBatch = $true;  PromptTok = 4500; Extra = @() },
    @{ Key = 'agent'; Name = '接编程助手'; Ctx = 65536; BigBatch = $true;  PromptTok = 4500; Extra = @('--reasoning-budget', '0') }
)

function Say($msg, $color = 'Gray') { Write-Host $msg -ForegroundColor $color }

# ---------------- 1. 问 llama.cpp 和模型在哪（不在你的电脑上搜索） ----------------
function Ask-Path($prompt) {
    while ($true) {
        $p = Read-Host $prompt
        $p = $p.Trim().Trim('"').Trim("'").Trim()
        if ($p -and (Test-Path -LiteralPath $p)) { return (Resolve-Path -LiteralPath $p).Path }
        Say "  找不到：$p，请重新输入（可以直接把文件拖进这个窗口，再按回车）" 'Yellow'
    }
}

function Get-LlamaDir {
    if ($LlamaDir) { $p = $LlamaDir } else { $p = Ask-Path '1) 把 llama-server.exe 拖进这个窗口，按回车' }
    if ((Get-Item -LiteralPath $p).PSIsContainer) { $d = $p } else { $d = Split-Path -Parent $p }
    if (-not (Test-Path -LiteralPath (Join-Path $d 'llama-server.exe'))) { throw "这个位置没有 llama-server.exe：$d" }
    return $d
}

function Get-ModelPath {
    if ($Model) { $p = $Model } else { $p = Ask-Path '2) 把模型文件拖进这个窗口，按回车（分了好几个文件的，拖 -00001-of- 那个）' }
    if ((Get-Item -LiteralPath $p).PSIsContainer -or $p -notmatch '\.gguf$') { throw "请拖模型的 .gguf 文件：$p" }
    return $p
}

# ---------------- 2. 选显卡 ----------------
function Get-Devices($exe) {
    $out = & $exe --list-devices 2>&1 | Out-String
    $list = @()
    foreach ($m in [regex]::Matches($out, '(?m)^\s*(Vulkan\d+):\s*(.+?)\s*\((\d+) MiB,\s*(\d+) MiB free\)')) {
        $list += [pscustomobject]@{ Id = $m.Groups[1].Value; Name = $m.Groups[2].Value; TotalMB = [int]$m.Groups[3].Value; FreeMB = [int]$m.Groups[4].Value }
    }
    return $list
}

function Pick-Device($list) {
    if ($Device) { $d = $list | Where-Object Id -eq $Device; if ($d) { return $d }; throw "没有这个设备：$Device" }
    Say '找到这些显卡：'
    for ($k = 0; $k -lt $list.Count; $k++) {
        $x = $list[$k]
        Say ("  [{0}] {1}  {2}（{3}G，空闲 {4}G）" -f ($k + 1), $x.Id, $x.Name, [math]::Round($x.TotalMB / 1024, 1), [math]::Round($x.FreeMB / 1024, 1))
    }
    Say '  提示：核显（Intel UHD、Radeon Graphics 这类）显示的容量其实是借用内存，一般选独立显卡。' 'DarkGray'
    while ($true) {
        $n = Read-Host "3) 选用哪张显卡？输入序号 1-$($list.Count)，按回车"
        $v = 0
        if ([int]::TryParse($n.Trim(), [ref]$v) -and $v -ge 1 -and $v -le $list.Count) { return $list[$v - 1] }
        Say '  序号不对，请重新输入。' 'Yellow'
    }
}

# ---------------- 3. 读某个进程在独显上的显存占用 ----------------
# 用 WMI 的 GPU 进程内存计数器（类名不随系统语言变化）
function Get-GpuMem($procId) {
    $rows = Get-CimInstance Win32_PerfFormattedData_GPUPerformanceCounters_GPUProcessMemory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like "pid_$($procId)_*" }
    if (-not $rows) { return $null }
    # 同一进程可能在多个适配器上有记录，取专用显存最多的那个（就是它在用的显卡）
    $top = $rows | Sort-Object { [double]$_.DedicatedUsage } -Descending | Select-Object -First 1
    return [pscustomobject]@{ DedGB = [double]$top.DedicatedUsage / 1GB; ShrGB = [double]$top.SharedUsage / 1GB }
}

# ---------------- 4. 跑一次：启动服务器 → 发一段提示词 → 看溢出和速度 ----------------
$PromptCache = @{}
function Make-Prompt($tok) {
    if ($PromptCache.ContainsKey($tok)) { return $PromptCache[$tok] }
    $para = "The quick brown fox jumps over the lazy dog while the engineer measures memory bandwidth, cache size and latency. " +
            "Large language models split each layer into many experts, and a router picks a few of them for every token. "
    $n = [math]::Ceiling($tok / 45)
    $s = ($para * $n) + "`nSummarize the text above in one sentence."
    $PromptCache[$tok] = $s
    return $s
}

# 读入批量：-b 和 -ub 设成一样；MTP 草稿的批量单独压回 512，不然它也跟着用大批量、多占显存
$script:UB = 4096
function Batch-Args {
    $r = @('-b', "$script:UB", '-ub', "$script:UB")
    if ($script:UB -gt 512) { $r += @('--spec-draft-n-ubatch', '512') }
    return $r
}

function Test-Config($sc, [int]$ncmoe) {
    $a = @('-m', "`"$script:ModelPath`"", '-dev', $script:Dev.Id, '-ngl', '99', '-ncmoe', "$ncmoe",
              '-c', "$($sc.Ctx)", '-fit', 'off', '-np', '1', '--host', '127.0.0.1', '--port', "$Port",
              '--spec-type', 'draft-mtp', '--spec-draft-n-max', '2', '--cache-ram', '0', '--no-webui')
    if ($sc.BigBatch) { $a += (Batch-Args) }
    $a += $sc.Extra
    $stamp = Get-Date -Format 'HHmmss'
    $log = Join-Path $script:LogDir "$($sc.Key)_ncmoe$($ncmoe)_$stamp.log"
    $outLog = "$log.out"
    $r = [ordered]@{ ncmoe = $ncmoe; ok = $false; reason = ''; pp = 0.0; tg = 0.0; dedGB = 0.0; shrGB = 0.0; log = $log }

    $p = Start-Process -FilePath $script:ServerExe -ArgumentList $a -WorkingDirectory $script:LlamaPath `
        -RedirectStandardError $log -RedirectStandardOutput $outLog -WindowStyle Hidden -PassThru
    try {
        # 等加载完成
        $t0 = Get-Date; $ready = $false
        while (((Get-Date) - $t0).TotalSeconds -lt 900) {
            if ($p.HasExited) { break }
            Status ("  -ncmoe {0,-3} 加载模型中… {1} 秒" -f $ncmoe, [int]((Get-Date) - $t0).TotalSeconds)
            try { $h = Invoke-WebRequest "http://127.0.0.1:$Port/health" -UseBasicParsing -TimeoutSec 3; if ($h.StatusCode -eq 200) { $ready = $true; break } } catch {}
            Start-Sleep -Seconds 2
        }
        if (-not $ready) {
            $r.reason = if ($p.HasExited) { '启动失败（多半是显存或内存不够）' } else { '加载超时' }
            return [pscustomobject]$r
        }
        Start-Sleep -Seconds 2
        $m1 = Get-GpuMem $p.Id

        # 发一段提示词，跑一次读入 + 生成
        $body = @{ prompt = (Make-Prompt $sc.PromptTok); n_predict = 128; temperature = 0; cache_prompt = $false } | ConvertTo-Json
        $bytes = [Text.Encoding]::UTF8.GetBytes($body)
        $peak = $m1
        $job = Start-Job -ScriptBlock {
            param($port, $bytes)
            Invoke-RestMethod "http://127.0.0.1:$port/completion" -Method Post -Body $bytes -ContentType 'application/json; charset=utf-8' -TimeoutSec 1800
        } -ArgumentList $Port, $bytes
        $t1 = Get-Date
        while ($job.State -eq 'Running') {
            Start-Sleep -Seconds 1
            $m = Get-GpuMem $p.Id
            if ($m -and (-not $peak -or $m.ShrGB -gt $peak.ShrGB)) { $peak = $m }
            $sh = if ($m) { "，显存 {0:N2}G，共享 {1:N2}G" -f $m.DedGB, $m.ShrGB } else { '' }
            Status ("  -ncmoe {0,-3} 测速中（读 {1} token、写 128 token）… {2} 秒{3}" -f $ncmoe, $sc.PromptTok, [int]((Get-Date) - $t1).TotalSeconds, $sh)
        }
        $res = Receive-Job $job -ErrorAction SilentlyContinue; Remove-Job $job -Force
        if (-not $res -or -not $res.timings) { $r.reason = '请求失败'; return [pscustomobject]$r }

        $r.pp = [math]::Round([double]$res.timings.prompt_per_second, 1)
        $r.tg = [math]::Round([double]$res.timings.predicted_per_second, 1)
        if ($peak) { $r.dedGB = [math]::Round($peak.DedGB, 2); $r.shrGB = [math]::Round($peak.ShrGB, 2) }
        $base = [math]::Max(0, $script:BaseShrGB)
        $over = if ($peak) { $peak.ShrGB - $base } else { 0 }
        if ($over -gt $OverflowGB) {
            $r.reason = "显存溢出 $([math]::Round($over, 2))G"
        } elseif ($script:RefPP -gt 0 -and $r.pp -lt $script:RefPP * $SlowRatio) {
            $r.reason = "读入断崖（比专家全放内存还慢），多半溢出了"
        } else { $r.ok = $true }
        return [pscustomobject]$r
    } finally {
        if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; $p.WaitForExit(15000) | Out-Null }
        Start-Sleep -Seconds 2
    }
}

# 同一行刷新的进度提示
$script:StatusLen = 0
function Status($msg) {
    $pad = [math]::Max(0, $script:StatusLen - $msg.Length)
    Write-Host ("`r" + $msg + (' ' * $pad)) -NoNewline -ForegroundColor DarkGray
    $script:StatusLen = $msg.Length
}
function Clear-Status {
    if ($script:StatusLen -gt 0) { Write-Host ("`r" + (' ' * ($script:StatusLen * 2)) + "`r") -NoNewline; $script:StatusLen = 0 }
}

function Show($sc, $r) {
    Clear-Status
    $tag = if ($r.ok) { '可用' } else { "不行：$($r.reason)" }
    $col = if ($r.ok) { 'Green' } else { 'Yellow' }
    Say ("  -ncmoe {0,-3} 读入 {1,6} t/s  生成 {2,5} t/s  显存 {3,5}G  共享 {4,5}G  {5}" -f $r.ncmoe, $r.pp, $r.tg, $r.dedGB, $r.shrGB, $tag) $col
}

# ================= 开始 =================
Say '=== Qwen4-35B-A3B 一键调参 ===' 'Cyan'
Say '结果仅供参考，不是完整调优：只找出不溢出的专家层数，配一套能稳定跑的参数；线程、KV 量化、MTP 草稿长度等都没调。' 'DarkGray'
Say '注意：测的时候开着哪些软件，要和你平时用模型时一样。' 'Yellow'
Say '  平时开着浏览器用，就开着浏览器测；测的时候关掉、用的时候又打开，显存会被占走，照样会溢出变慢。' 'Yellow'
Say '  想多放几层到显卡、跑得更快，就测和用的时候都把浏览器、游戏、录屏、其他 AI 软件关掉。' 'Yellow'
Say ''

if (Get-Process llama-server -ErrorAction SilentlyContinue) {
    Say '检测到已经有 llama-server 在运行，请先关掉它（或者关掉别的调参窗口），再重新运行。' 'Red'
    return   # 不用 exit：在线运行时 exit 会把整个 PowerShell 窗口关掉
}
$LlamaPath = Get-LlamaDir
$ServerExe = Join-Path $LlamaPath 'llama-server.exe'
$ModelPath = Get-ModelPath
$devs = Get-Devices $ServerExe
if (-not $devs) { throw '没找到 Vulkan 设备。请确认下载的是 llama.cpp 的 Vulkan 版，并装好显卡驱动。' }
$Dev = Pick-Device $devs
$cpu = (Get-CimInstance Win32_Processor | Select-Object -First 1).Name.Trim()
$ramGB = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB)
$leaf = Split-Path $ModelPath -Leaf
if ($leaf -match '^(.*)-00001-of-(\d{5})\.gguf$') {
    $parts = 1..([int]$Matches[2]) | ForEach-Object { Join-Path (Split-Path $ModelPath) ('{0}-{1:d5}-of-{2}.gguf' -f $Matches[1], $_, $Matches[2]) }
} else { $parts = @($ModelPath) }
$modelGB = [math]::Round((($parts | Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { (Get-Item -LiteralPath $_).Length } | Measure-Object -Sum).Sum) / 1GB, 1)
$usedMB = $Dev.TotalMB - $Dev.FreeMB

$LogDir = Join-Path $Here ("logs\" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Force $LogDir | Out-Null

Say "llama.cpp：$LlamaPath"
Say "模型：$ModelPath（$modelGB G）"
Say "显卡：$($Dev.Id) $($Dev.Name)，$([math]::Round($Dev.TotalMB/1024,1))G，开始前已被占用 $([math]::Round($usedMB/1024,1))G"
Say "CPU：$cpu"
Say "内存：$ramGB G"
if ($ramGB + $Dev.TotalMB / 1024 -lt $modelGB + 4) { Say '提醒：内存加显存比模型小太多，可能跑不起来，或者非常慢。' 'Yellow' }
if ($usedMB -gt 1024) { Say '提醒：开始前显卡已被别的程序占用超过 1G。生成的启动脚本只适合在同样的情况下用；这些程序平时不开的话，关掉再测能多放几层。' 'Yellow' }
Say ''

# ---------------- 选场景、上下文 ----------------
Say '要调哪些场景？'
for ($k = 0; $k -lt $Scenarios.Count; $k++) {
    $x = $Scenarios[$k]
    Say ("  [{0}] {1}（默认上下文 {2}）" -f ($k + 1), $x.Name, $x.Ctx)
}
$Selected = @()
if ($Pick) { $Selected = @(($Pick -split '[\s,]+' | Where-Object { $_ } | ForEach-Object { $Scenarios[[int]$_ - 1] })) }
while ($Selected.Count -eq 0) {
    $in = Read-Host '4) 输入序号，多个用空格或逗号隔开，例如 1 3；直接回车 = 全部'
    if (-not $in.Trim()) { $Selected = @($Scenarios); break }
    $ok = $true; $pick = @()
    foreach ($t in ($in -split '[\s,，]+' | Where-Object { $_ })) {
        $v = 0
        if ([int]::TryParse($t, [ref]$v) -and $v -ge 1 -and $v -le $Scenarios.Count) { if ($pick -notcontains ($v - 1)) { $pick += ($v - 1) } } else { $ok = $false }
    }
    if ($ok -and $pick.Count) { $Selected = @($pick | Sort-Object | ForEach-Object { $Scenarios[$_] }) } else { Say '  序号不对，请重新输入。' 'Yellow' }
}
foreach ($sc in $Selected) {
    if ($Pick) { break }
    while ($true) {
        $in = Read-Host ("5) {0}的上下文，直接回车用 {1}；想改就输入数字（如 32768 或 32k）" -f $sc.Name, $sc.Ctx)
        $t = $in.Trim().ToLower()
        if (-not $t) { break }
        $mult = 1; if ($t.EndsWith('k')) { $mult = 1024; $t = $t.TrimEnd('k') }
        $v = 0
        if ([int]::TryParse($t, [ref]$v) -and $v * $mult -ge 2048) { $sc.Ctx = $v * $mult; break }
        Say '  请输入不小于 2048 的数字。' 'Yellow'
    }
}
# 上下文从小到大测：小的找出的层数可以当大的起点
$Selected = @($Selected | Sort-Object { $_.Ctx })
Say ''

function Port-InUse([int]$pt) {
    try { return [bool](Get-NetTCPConnection -LocalPort $pt -State Listen -ErrorAction Stop) } catch { return $false }
}
if ($ServePort -le 0) {
    while ($true) {
        $in = Read-Host '6) 启动脚本用哪个端口？直接回车用 8080（llama.cpp 默认端口）'
        $t = $in.Trim()
        if (-not $t) { $ServePort = 8080 } else { $v = 0; if ([int]::TryParse($t, [ref]$v) -and $v -ge 1024 -and $v -le 65535) { $ServePort = $v } else { Say '  请输入 1024 到 65535 之间的数字。' 'Yellow'; continue } }
        if (Port-InUse $ServePort) { Say "  提醒：$ServePort 端口现在已经有程序在用，启动时可能会失败。换一个，或者确认那个程序启动前会关掉。" 'Yellow' }
        break
    }
}
Say ''

if ($Batch -gt 0) { $script:UB = $Batch } else {
    while ($true) {
        $in = Read-Host '7) 读入批量（-ub），直接回车用 4096；想改就输入数字（如 2048、8192）'
        $t = $in.Trim()
        if (-not $t) { $script:UB = 4096; break }
        $v = 0
        if ([int]::TryParse($t, [ref]$v) -and $v -ge 64 -and $v -le 32768) { $script:UB = $v; break }
        Say '  请输入 64 到 32768 之间的数字。' 'Yellow'
    }
}
Say ''

# 每个场景先跑一次“专家全放内存”：确认能跑，同时量出基线
# （没溢出时进程本身也会用一点共享内存；全放内存时的读入速度用来判断后面有没有断崖）
$script:BaseShrGB = -1.0
$script:RefPP = 0
$nLayer = 0

# 二分查找：每个场景找“不溢出的最小 -ncmoe”
$results = @{}
$lo0 = 0; $prevBig = $false
foreach ($sc in $Selected) {
    Say "[$($sc.Name)] 上下文 $($sc.Ctx)，读入批量 $script:UB" 'Cyan'
    $tried = @{}
    if ($prevBig -and -not $sc.BigBatch) { $lo0 = 0 }   # 上一个开了大批量、这个没开，就不能拿上一个当起点
    $lo = [math]::Max(0, $lo0 - 1); $hi = $nLayer
    $best = $null
    # 先确认上界（专家全放内存）能跑；第一次还不知道总层数，用 99 代替
    $script:RefPP = 0
    $hiArg = if ($nLayer -gt 0) { $nLayer } else { 99 }
    $r = Test-Config $sc $hiArg
    if ($script:BaseShrGB -lt 0 -and $r.pp) { $script:BaseShrGB = $r.shrGB }
    if ($nLayer -le 0) {
        $mm = Select-String -Path $r.log -Pattern 'n_layer\s*=\s*(\d+)' | Select-Object -First 1
        $nLayer = if ($mm) { [int]$mm.Matches[0].Groups[1].Value } else { 40 }
        $hi = $nLayer
    }
    $r.ncmoe = $hi
    $tried[$hi] = $r; Show $sc $r
    $script:RefPP = $r.pp
    if (-not $r.ok) {
        Say "  这个场景在你的电脑上跑不了（专家全放内存也不行）：$($r.reason)" 'Red'
        Say ('  常见原因：内存不够、上下文开太大、模型文件不完整、显卡驱动太旧。日志：' + $r.log) 'Red'
        $results[$sc.Key] = $null; Say ''; continue
    }
    $best = $r
    while ($hi - $lo -gt 1) {
        $mid = [int][math]::Floor(($lo + $hi) / 2)
        $r = Test-Config $sc $mid; $tried[$mid] = $r; Show $sc $r
        if ($r.ok) { $hi = $mid; $best = $r } else { $lo = $mid }
    }
    if ($lo -eq 0 -and -not $tried.ContainsKey(0)) {
        $r = Test-Config $sc 0; Show $sc $r
        if ($r.ok) { $best = $r }
    }
    $results[$sc.Key] = $best
    $lo0 = $best.ncmoe; $prevBig = $sc.BigBatch
    Say ("  → 用 -ncmoe {0}" -f $best.ncmoe) 'Green'
    Say ''
}

# ---------------- 5. 生成启动脚本和结果 ----------------
# 文件在本工具文件夹里面的，启动脚本里写成相对路径（%~dp0），整个文件夹挪走也能用
function Bat-Path($full) {
    $h = $Here.TrimEnd('\') + '\'
    if ($full.StartsWith($h, [StringComparison]::OrdinalIgnoreCase)) { return '%~dp0' + $full.Substring($h.Length) }
    return $full
}
$lines = @()
foreach ($sc in $Selected) {
    $b = $results[$sc.Key]
    if (-not $b) { continue }
    $cmd = "`"$(Bat-Path $ServerExe)`" -m `"$(Bat-Path $ModelPath)`" -dev $($Dev.Id) -ngl 99 -ncmoe $($b.ncmoe) -c $($sc.Ctx) -fit off -np 1 --host 127.0.0.1 --port $ServePort --spec-type draft-mtp --spec-draft-n-max 2"
    if ($sc.BigBatch) { $cmd += ' ' + ((Batch-Args) -join ' ') }
    if ($sc.Extra) { $cmd += ' ' + ($sc.Extra -join ' ') }
    $bat = @('@echo off', 'chcp 65001 >nul', "rem $($sc.Key): ctx $($sc.Ctx), ncmoe $($b.ncmoe)", "rem open http://127.0.0.1:$ServePort in your browser after server is listening", $(if ($sc.Key -eq 'agent') { 'echo Coding agent setup: see the txt guide in this folder.' } else { 'rem' }), $cmd, 'pause')
    $batPath = Join-Path $Here "启动-$($sc.Name).bat"
    [IO.File]::WriteAllLines($batPath, $bat, (New-Object Text.UTF8Encoding($false)))
    if ($sc.Key -eq 'agent') {
        # 编程助手的上下文上限要比服务器小一点：助手自己估的 token 数和模型实际的对不上，留点余量，不然会撞上限报错
        $agentCtx = [int]([math]::Round($sc.Ctx * 0.855 / 1000) * 1000)
        $guide = @(
            "接编程助手：配置方法",
            "",
            "第 1 步：双击 启动-接编程助手.bat，等窗口里出现 server is listening，窗口别关。",
            "第 2 步：按你用的助手，照下面配置。服务器上下文是 $($sc.Ctx)，助手的上限设成 $agentCtx，留出余量。",
            "",
            "【Claude Code】新开一个 PowerShell 窗口，进到你的项目文件夹，整段粘贴运行：",
            "",
            "`$env:CLAUDE_CONFIG_DIR = `"`$HOME\.claude-local`"     # 单独一套配置，不影响你平时用的 Claude Code",
            "`$env:ANTHROPIC_BASE_URL = `"http://127.0.0.1:$ServePort`"",
            "`$env:ANTHROPIC_AUTH_TOKEN = `"local`"",
            "`$env:ANTHROPIC_MODEL = `"qwen`"",
            "`$env:ANTHROPIC_DEFAULT_HAIKU_MODEL = `"qwen`"",
            "`$env:ANTHROPIC_DEFAULT_SONNET_MODEL = `"qwen`"",
            "`$env:ANTHROPIC_DEFAULT_OPUS_MODEL = `"qwen`"",
            "`$env:CLAUDE_CODE_SUBAGENT_MODEL = `"qwen`"",
            "`$env:CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = `"1`"",
            "`$env:CLAUDE_CODE_MAX_CONTEXT_TOKENS = `"$agentCtx`"",
            "`$env:CLAUDE_CODE_MAX_OUTPUT_TOKENS = `"8192`"",
            "Remove-Item Env:ANTHROPIC_API_KEY -ErrorAction SilentlyContinue",
            "claude",
            "",
            "【pi】先新建文件夹 %USERPROFILE%\.pi-local，把下面这段存成里面的 models.json：",
            "",
            "{",
            "  `"providers`": {",
            "    `"local`": {",
            "      `"baseUrl`": `"http://127.0.0.1:$ServePort/v1`",",
            "      `"api`": `"openai-completions`",",
            "      `"apiKey`": `"local`",",
            "      `"models`": [ { `"id`": `"qwen`", `"contextWindow`": $agentCtx, `"maxTokens`": 8192, `"reasoning`": false } ]",
            "    }",
            "  }",
            "}",
            "",
            "然后新开一个 PowerShell 窗口，进到你的项目文件夹，运行（单独一套配置，不影响你平时用的 pi）：",
            "`$env:PI_CODING_AGENT_DIR = `"`$HOME\.pi-local`"",
            "pi --model local/qwen",
            "",
            "【其他支持 OpenAI 接口的助手】",
            "接口地址：http://127.0.0.1:$ServePort/v1　API Key：随便填（例如 local）　模型名：随便填（例如 qwen）　上下文上限：$agentCtx",
            "",
            "说明：这套配置关掉了思考模式（--reasoning-budget 0），开思考写代码在 8G 卡上太慢。"
        )
        [IO.File]::WriteAllLines((Join-Path $Here '编程助手配置.txt'), $guide, (New-Object Text.UTF8Encoding($true)))
    }
    $lines += ("{0}（上下文 {1}）：-ncmoe {2}，读入 {3} t/s，生成 {4} t/s" -f $sc.Name, $sc.Ctx, $b.ncmoe, $b.pp, $b.tg)
}

$summary = @(
    "显卡：$($Dev.Name) $([math]::Round($Dev.TotalMB/1024))G（开始前已占用 $([math]::Round($usedMB/1024,1))G）",
    "内存：$ramGB G　CPU：$cpu",
    "模型：$(Split-Path $ModelPath -Leaf)"
) + $lines + @('（Qwen4-35B-A3B 一键调参，llama.cpp Vulkan，生成速度开着 MTP；结果仅供参考，不是完整调优）')

$resultPath = Join-Path $Here '结果.txt'
[IO.File]::WriteAllLines($resultPath, $summary, (New-Object Text.UTF8Encoding($true)))

Say '=== 完成 ===' 'Cyan'
$summary | ForEach-Object { Say $_ 'White' }
Say ''
Say ("启动脚本已生成在：" + $Here + "（双击 启动-xxx.bat，等出现 server is listening 后，浏览器打开 http://127.0.0.1:" + $ServePort + "）")
Say "结果存在：$resultPath"
Say '接编程助手时，把助手的上下文上限设得比服务器小一点（例如 64K 的服务器设 56000），留出余量。'
Say "详细日志：$LogDir"
