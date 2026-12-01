param(
    # 再生速度（例: -Speed 10 で 10 倍速）。右クリックの「速度」でも変えられる
    [double]$Speed = 1,
    # 設定ファイル。省略すると DoraTimer.config.psd1
    [string]$Config = '',
    # 設定を読んで、展開したセッションの一覧を表示して終わる（確認用）
    [switch]$CheckConfig
)

$AssetDir = Join-Path $PSScriptRoot 'assets'
if (-not $Config) { $Config = Join-Path $PSScriptRoot 'DoraTimer.config.psd1' }

# ===== 設定ファイルがない時の設定（5 分の LT 用）=====
$DefaultConfig = @{
    Sessions = @(
        @{ Type = 'count';  Name = '導入';     Sec = 60; Bg = '#FFFFFF'; Image = '' }
        @{ Type = 'normal'; Name = 'スタート'; Sec = 30; Sound = 'start.wav'; Image = 'normal.png' }
        @{ Type = 'normal'; Name = '銅鑼';     Sec = 30; Sound = 'dora.wav'; Repeat = 7 }
        @{ Type = 'end';    Name = '終了';     Play = $false }
    )
}
# 全体の設定の既定値（設定ファイルで書かなかった項目に使う）
$GlobalDefaults = @{
    InitialSize    = 300      # 起動時のウィンドウサイズ（px）
    MinSize        = 120      # 最小サイズ（px）
    ShowTime       = $false   # 中央の時間（0:20 など）
    ShowRound      = $false   # 右下の回数（3/8 など）
    StartFlashText = 'START'  # 開始した時に中央に一瞬だけ出す文字。'' で出さない
    StartFlashSec  = 1        # その表示秒数
    EndText        = '完'     # 終了した時に右下に出す文字。'' で出さない
    RingShowSec    = 1        # 音を鳴らした後に鳴動画像を表示する秒数
    IdleBg         = '#404dc2' # 開始する前（リセット後も）の背景色。'' なら最初のセッションの Bg
}
# セッションの項目のうち、書かなければ前のセッションから引き継ぐものと、その最初の値
$InheritDefaults = [ordered]@{
    Sound     = 'dora.wav'
    Play      = $true
    Bg        = '#FFFFFF'
    Image     = ''
    RingImage = 'ring.png'
    RingBg    = '#C82828'
}
$SessionKeys = @('Type', 'Name', 'Sec', 'Repeat') + @($InheritDefaults.Keys)
$TypeNames = @{ count = 'カウント'; normal = '通常'; end = '終了' }
# =====================================================

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class DoraNative {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
}
'@
if ($CheckConfig) { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 }

# 設定の誤りを知らせて終了する（ウィンドウなしで起動するので、メッセージボックスで出す）
function Fail([string]$msg) {
    if ($CheckConfig) { Write-Host "設定エラー: $msg"; exit 1 }
    [void][System.Windows.Forms.MessageBox]::Show($msg, '銅鑼タイマー：設定エラー', 'OK', 'Error')
    exit 1
}

# ----- 設定ファイルの読み込み -----
# .psd1 をデータとして読む（中のコードは実行しない）。BOM なしの UTF-8 でも文字化けしないよう、自分で UTF-8 として読む
function Read-Config([string]$path) {
    $text = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) {
        $er = $errors[0]
        Fail ("{0}`n{1} 行目: {2}" -f $path, $er.Extent.StartLineNumber, $er.Message)
    }
    $hash = $null
    $stmts = $ast.EndBlock.Statements
    if ($stmts.Count -eq 1 -and $stmts[0] -is [System.Management.Automation.Language.PipelineAst] -and
        $stmts[0].PipelineElements.Count -eq 1) {
        $expr = $stmts[0].PipelineElements[0].Expression
        if ($expr -is [System.Management.Automation.Language.HashtableAst]) { $hash = $expr }
    }
    if (-not $hash) { Fail "$path`n全体を @{ ... } の 1 つで書いてください" }
    try { return $hash.SafeGetValue() }
    catch { Fail "$path`n値しか書けません（変数や (Get-Date) のような命令は使えません）" }
}

function Is-Number($v) { return ($v -is [int]) -or ($v -is [long]) -or ($v -is [double]) -or ($v -is [decimal]) }

# 色の指定を読む。'#RRGGBB' か 'Black' などの色名
function Parse-Color([string]$text, [string]$where) {
    try {
        $c = [System.Drawing.ColorTranslator]::FromHtml($text)
        if (-not $c.IsEmpty -and ($c.IsKnownColor -or $text.StartsWith('#'))) { return $c }
    } catch { }
    Fail "${where}: 色 '$text' が読めません（'#RRGGBB' か 'Black' などの色名で書きます）"
}

# 素材のパス。assets/ からの相対か、絶対パス
function Resolve-Asset([string]$name) {
    if (-not $name) { return $null }
    if ([System.IO.Path]::IsPathRooted($name)) { return $name }
    return Join-Path $AssetDir $name
}

# ----- 素材の読み込み（ファイルをロックしないようにメモリへ読む。同じファイルは一度だけ）-----
$ImageCache = @{}
$SoundCache = @{}
function Load-Image([string]$path) {
    if (-not $path) { return $null }
    if ($ImageCache.ContainsKey($path)) { return $ImageCache[$path] }
    $img = $null
    if (Test-Path $path) {
        try {
            $ms = New-Object System.IO.MemoryStream(,[System.IO.File]::ReadAllBytes($path))
            $img = [System.Drawing.Image]::FromStream($ms)
        } catch { $img = $null }
    }
    $ImageCache[$path] = $img
    return $img
}
function Load-Sound([string]$path) {
    if (-not $path) { return $null }
    if ($SoundCache.ContainsKey($path)) { return $SoundCache[$path] }
    $p = $null
    if (Test-Path $path) {
        try {
            $p = New-Object System.Media.SoundPlayer($path)
            $p.Load()
        } catch { $p = $null }
    }
    $SoundCache[$path] = $p
    return $p
}

function Play-Sound($player) {
    if ($player) { $player.Play() }
    else { [System.Media.SystemSounds]::Exclamation.Play() }
}

# ----- 設定を読んで、セッションを並べる -----
$cfg = if (Test-Path $Config) { Read-Config $Config } else { $DefaultConfig }
if ($cfg -isnot [hashtable]) { Fail "$Config`n全体を @{ ... } で書いてください" }

$Settings = @{}
foreach ($k in $GlobalDefaults.Keys) { $Settings[$k] = $GlobalDefaults[$k] }
foreach ($k in $cfg.Keys) {
    if ($k -eq 'Sessions') { continue }
    if (-not $GlobalDefaults.ContainsKey($k)) { Fail "知らない項目 '$k' があります" }
    $v = $cfg[$k]; $def = $GlobalDefaults[$k]
    $ok = if ($def -is [bool]) { $v -is [bool] } elseif ($def -is [string]) { $v -is [string] } else { (Is-Number $v) -and $v -ge 0 }
    if (-not $ok) {
        $kind = if ($def -is [bool]) { '$true か $false' } elseif ($def -is [string]) { "'...' の文字" } else { '0 以上の数' }
        Fail "$k は $kind で書きます"
    }
    $Settings[$k] = $v
}

$sessions = @($cfg['Sessions'] | Where-Object { $null -ne $_ })
if ($sessions.Count -eq 0) { Fail 'Sessions = @( ... ) にセッションを書いてください' }

$inherit = @{}
foreach ($k in $InheritDefaults.Keys) { $inherit[$k] = $InheritDefaults[$k] }
$Timeline = New-Object System.Collections.ArrayList
$t = 0.0
$round = 0
for ($i = 0; $i -lt $sessions.Count; $i++) {
    $s = $sessions[$i]
    $where = '{0} 番目のセッション' -f ($i + 1)
    if ($s -isnot [hashtable]) { Fail "${where}: @{ ... } で書いてください" }
    if ($Timeline.Count -gt 0 -and $Timeline[$Timeline.Count - 1].Type -eq 'end') { Fail "${where}: Type = 'end' のあとにセッションは置けません" }
    foreach ($k in $s.Keys) {
        if ($SessionKeys -notcontains $k) { Fail "${where}: 知らない項目 '$k' があります（使える項目: $($SessionKeys -join ', ')）" }
    }
    $type = [string]$s['Type']
    if (@('count', 'normal', 'end') -notcontains $type) { Fail "${where}: Type は 'count' / 'normal' / 'end' のどれかです" }
    $type = $type.ToLower()
    $where = "$where（$type）"

    $sec = 0
    if ($type -eq 'end') {
        if ($s.ContainsKey('Sec') -or $s.ContainsKey('Repeat')) { Fail "${where}: 'end' に Sec や Repeat は書けません" }
        if ($Timeline.Count -eq 0) { Fail "${where}: 'end' の前に count か normal のセッションが要ります" }
    } else {
        $sec = $s['Sec']
        if (-not (Is-Number $sec) -or $sec -le 0) { Fail "${where}: Sec（秒数）を 0 より大きい数で書いてください" }
    }
    $repeat = 1
    if ($s.ContainsKey('Repeat')) {
        $repeat = $s['Repeat']
        if (-not ($repeat -is [int]) -or $repeat -lt 1) { Fail "${where}: Repeat は 1 以上の整数で書きます" }
    }

    # 引き継ぐ項目。書いてあれば更新する
    foreach ($k in $InheritDefaults.Keys) {
        if (-not $s.ContainsKey($k)) { continue }
        $v = $s[$k]
        if ($k -eq 'Play') {
            if ($v -isnot [bool]) { Fail "${where}: Play は `$true か `$false で書きます" }
        } else {
            if ($v -isnot [string]) { Fail "${where}: $k は '...' の文字で書きます" }
            if ($k -eq 'Sound' -and $v -eq '') { Fail "${where}: 音を鳴らさない時は Sound = '' ではなく Play = `$false と書きます" }
            if (($k -eq 'Bg' -or $k -eq 'RingBg') -and $v -eq '') { Fail "${where}: $k を空にはできません" }
        }
        $inherit[$k] = $v
    }

    $name = if ($s.ContainsKey('Name') -and $s['Name']) { [string]$s['Name'] } else { $TypeNames[$type] }
    for ($r = 1; $r -le $repeat; $r++) {
        if ($type -eq 'normal') { $round++ }
        [void]$Timeline.Add([pscustomobject]@{
            Type       = $type
            Name       = if ($repeat -gt 1) { "$name $r" } else { $name }
            Sec        = [double]$sec
            Start      = $t
            Round      = if ($type -eq 'normal') { $round } else { 0 }
            Play       = $inherit.Play
            SoundFile  = $inherit.Sound
            Sound      = Load-Sound (Resolve-Asset $inherit.Sound)
            BgText     = $inherit.Bg
            Bg         = Parse-Color $inherit.Bg $where
            ImageFile  = $inherit.Image
            Image      = Load-Image (Resolve-Asset $inherit.Image)
            RingFile   = $inherit.RingImage
            RingImage  = Load-Image (Resolve-Asset $inherit.RingImage)
            RingBgText = $inherit.RingBg
            RingBg     = Parse-Color $inherit.RingBg $where
        })
        $t += $sec
    }
}
# end がなければ、音を鳴らさずに止める end を付ける
if ($Timeline[$Timeline.Count - 1].Type -ne 'end') {
    $last = $Timeline[$Timeline.Count - 1]
    $endS = $last.PSObject.Copy()
    $endS.Type = 'end'; $endS.Name = $TypeNames['end']; $endS.Sec = 0.0
    $endS.Start = $t; $endS.Round = 0; $endS.Play = $false
    [void]$Timeline.Add($endS)
}
$TotalSec   = $t
$RoundTotal = $round
$IdleBgColor = if ($Settings.IdleBg) { Parse-Color $Settings.IdleBg 'IdleBg' } else { $Timeline[0].Bg }

function Format-Time([double]$sec) {
    $n = [int][math]::Floor($sec)
    return '{0}:{1:00}' -f [math]::Floor($n / 60), ($n % 60)
}

if ($CheckConfig) {
    $src = if (Test-Path $Config) { $Config } else { '（設定ファイルなし：既定の設定）' }
    Write-Host "設定: $src"
    Write-Host ("合計 {0}、通常セッション {1} 個" -f (Format-Time $TotalSec), $RoundTotal)
    function Mark($file, $loaded) { if (-not $file) { '-' } elseif ($loaded) { $file } else { "$file(なし)" } }
    foreach ($s in $Timeline) {
        $snd = if ($s.Type -eq 'count' -or -not $s.Play) { '-' } else { Mark $s.SoundFile $s.Sound }
        $len = if ($s.Type -eq 'end') { '' } else { '{0}秒' -f $s.Sec }
        Write-Host ('{0,6}  {1,-6} {2,-12} {3,-5} 音:{4}  背景:{5}  画像:{6}  鳴動:{7}/{8}' -f
            (Format-Time $s.Start), $s.Type, $s.Name, $len, $snd, $s.BgText,
            (Mark $s.ImageFile $s.Image), (Mark $s.RingFile $s.RingImage), $s.RingBgText)
    }
    exit 0
}

[void][DoraNative]::SetProcessDPIAware()
[System.Windows.Forms.Application]::EnableVisualStyles()

# ----- 状態 -----
$state = @{
    Watch       = New-Object System.Diagnostics.Stopwatch
    Offset      = 0.0      # 途中から開始した時や速度を変えた時の基準位置（経過秒）
    Speed       = $Speed
    Started     = $false   # 開始したか（リセットで $false）
    Fired       = 0        # 入ったセッションの数（そのセッションの開始動作を済ませた数）
    RingUntil   = 0        # この時刻（TickCount, ms）まで鳴動画像を表示
    FlashUntil  = 0        # この時刻（TickCount, ms）まで開始の文字を表示
    Finished    = $false
    Dragging    = $false
    Resizing    = $false
    DragStart   = [System.Drawing.Point]::Empty
    FormStart   = [System.Drawing.Point]::Empty
    LastTopMost = 0
}

function Get-Elapsed {
    $e = $state.Offset + $state.Watch.Elapsed.TotalSeconds * $state.Speed
    if ($e -ge $TotalSec) { $e = $TotalSec }
    return $e
}

# 経過秒の時点のセッションの番号
function Get-SessionIndex([double]$e) {
    for ($i = $Timeline.Count - 1; $i -gt 0; $i--) {
        if ($Timeline[$i].Start -le $e) { return $i }
    }
    return 0
}

# 経過秒から表示する秒数と回数（n/N）を求める
function Get-Display([double]$e) {
    $i = Get-SessionIndex $e
    $s = $Timeline[$i]
    $sec = [int][math]::Floor($e - $s.Start)
    if ($i -gt 0) {
        $prev = $Timeline[$i - 1]
        # 終了した時と、通常セッションの終わりで次へ移った瞬間の 1 秒は、前のセッションの最後（30 など）を表示
        if ($s.Type -eq 'end' -or ($sec -eq 0 -and $prev.Type -eq 'normal')) {
            return @{ Sec = [int][math]::Floor($prev.Sec); Round = $prev.Round }
        }
    }
    return @{ Sec = $sec; Round = $s.Round }
}

# ----- フォーム -----
$InitialSize = [int]$Settings.InitialSize
$MinSize     = [int]$Settings.MinSize
$form = New-Object System.Windows.Forms.Form
$form.Text = '銅鑼タイマー'
$form.FormBorderStyle = 'None'
$form.StartPosition = 'Manual'
$form.ClientSize = New-Object System.Drawing.Size($InitialSize, $InitialSize)
$wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$form.Location = New-Object System.Drawing.Point(($wa.Right - $InitialSize - 40), ($wa.Top + 40))
$form.TopMost = $true
$form.ShowInTaskbar = $true
$form.KeyPreview = $true
$form.BackColor = $IdleBgColor
# ちらつき防止（DoubleBuffered は protected なのでリフレクションで設定）
$form.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'NonPublic,Instance').SetValue($form, $true, $null)

$GripSize = 18

function Toggle-Run {
    if ($state.Finished) { Reset-Timer; return }
    if ($state.Watch.IsRunning) { $state.Watch.Stop() }
    else {
        # 最初からの開始の時だけ、開始の文字を出す（一時停止からの再開では出さない）
        if (-not $state.Started) { $state.Started = $true; Show-StartFlash }
        $state.Watch.Start()
    }
    $form.Invalidate()
}
function Reset-Timer {
    $state.Watch.Reset()
    $state.Offset = 0.0
    $state.Started = $false
    $state.Fired = 0
    $state.RingUntil = 0
    $state.FlashUntil = 0
    $state.Finished = $false
    $form.Invalidate()
}
# 途中から開始する。$i 番目のセッションの開始動作（音）から始める
function Start-From([int]$i) {
    Reset-Timer
    $state.Offset = $Timeline[$i].Start
    $state.Fired = $i   # 次のタイマー処理で、このセッションに入る
    $state.Started = $true
    Show-StartFlash
    $state.Watch.Start()
    $form.Invalidate()
}
function Show-StartFlash {
    $state.FlashUntil = [Environment]::TickCount + $Settings.StartFlashSec * 1000
}
# 再生速度を変える。今の位置を基準にし直すので、位置は飛ばない
function Set-Speed([double]$v) {
    $running = $state.Watch.IsRunning
    $state.Offset = Get-Elapsed
    $state.Watch.Reset()
    $state.Speed = $v
    if ($running) { $state.Watch.Start() }
    foreach ($item in $speedMenu.DropDownItems) { $item.Checked = ([double]$item.Tag -eq $v) }
    $form.Invalidate()
}

# 画像をウィンドウ全体に、縦横比を保ったまま切り抜いて描く
function Draw-Cover($g, $img, $rect) {
    $scale = [math]::Max($rect.Width / $img.Width, $rect.Height / $img.Height)
    $w = $img.Width * $scale; $h = $img.Height * $scale
    $x = $rect.X + ($rect.Width - $w) / 2; $y = $rect.Y + ($rect.Height - $h) / 2
    $g.DrawImage($img, [single]$x, [single]$y, [single]$w, [single]$h)
}

function Draw-OutlinedText($g, [string]$text, [single]$emSize, $rect, $align, $lineAlign, [single]$outline) {
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $sf = New-Object System.Drawing.StringFormat
    $sf.Alignment = $align
    $sf.LineAlignment = $lineAlign
    $family = New-Object System.Drawing.FontFamily('Segoe UI')
    $path.AddString($text, $family, [int][System.Drawing.FontStyle]::Bold, $emSize, $rect, $sf)
    $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::Black, $outline)
    $pen.LineJoin = 'Round'
    $g.DrawPath($pen, $path)
    $g.FillPath([System.Drawing.Brushes]::White, $path)
    $pen.Dispose(); $path.Dispose(); $sf.Dispose(); $family.Dispose()
}

$form.Add_Paint({
    param($sender, $ev)
    $g = $ev.Graphics
    $g.SmoothingMode = 'AntiAlias'
    $g.InterpolationMode = 'HighQualityBicubic'
    $rect = $form.ClientRectangle
    $side = [single]$rect.Width

    $e = Get-Elapsed
    $s = $Timeline[(Get-SessionIndex $e)]
    $ringing = ([Environment]::TickCount - $state.RingUntil) -lt 0
    # 終了したあとは、リセットするまで鳴動画像を出したままにする
    $done = $state.Finished
    $idle = -not $state.Started

    # 背景。開始する前は画像を出さず、置き場所合わせ用の色にする
    $img = if ($idle) { $null } elseif ($ringing -or $done) { $s.RingImage } else { $s.Image }
    # 先に背景色で塗る（画像に透明な部分があっても、下の色が決まるように）
    $c = if ($idle) { $IdleBgColor } elseif (($ringing -or $done) -and -not $img) { $s.RingBg } else { $s.Bg }
    $g.Clear($c)
    if ($img) { Draw-Cover $g $img $rect }

    $d = Get-Display $e
    # 時間（終了したあとは出さない）
    if (-not $done) {
        $flashing = $Settings.StartFlashText -and (([Environment]::TickCount - $state.FlashUntil) -lt 0)
        if ($flashing) {
            $rf = New-Object System.Drawing.RectangleF(0, 0, $side, $side)
            Draw-OutlinedText $g $Settings.StartFlashText ($side * 0.2) $rf 'Center' 'Center' ([math]::Max(2, $side * 0.02))
        } elseif ($Settings.ShowTime) {
            $rf = New-Object System.Drawing.RectangleF(0, 0, $side, $side)
            Draw-OutlinedText $g (Format-Time $d.Sec) ($side * 0.28) $rf 'Center' 'Center' ([math]::Max(2, $side * 0.02))
        }
    }

    # 回数（n/N）。ShowRound が $false でも「一時停止」と EndText、等倍以外の速度は表示する
    $round = if ($Settings.ShowRound -and $d.Round -gt 0) { '{0}/{1}' -f $d.Round, $RoundTotal } else { '' }
    $label = $round
    if (-not $state.Watch.IsRunning -and -not $state.Finished) {
        $label = if ($idle) { '' } else { "一時停止  $round".Trim() }
    }
    if ($state.Finished) { $label = "$($Settings.EndText)  $round".Trim() }
    if ($state.Speed -ne 1) { $label = "$label  x$($state.Speed)".Trim() }
    if ($label) {
        $pad = $side * 0.05
        $rl = New-Object System.Drawing.RectangleF($pad, $pad, ($side - 2 * $pad), ($side - 2 * $pad))
        $em = if ($label.Length -gt 6) { $side * 0.06 } else { $side * 0.1 }
        Draw-OutlinedText $g $label $em $rl 'Far' 'Far' ([math]::Max(1.5, $side * 0.01))
    }

    # リサイズ用のグリップ（右下）
    $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(160, 255, 255, 255), 2)
    $r = $rect.Right; $b = $rect.Bottom
    foreach ($i in 1..3) {
        $o = $i * 5
        $g.DrawLine($pen, ($r - $o), ($b - 2), ($r - 2), ($b - $o))
    }
    $pen.Dispose()
})

# ----- マウス操作：ドラッグで移動、右下隅で正方形リサイズ -----
function In-Grip($pt) {
    return ($pt.X -ge $form.ClientSize.Width - $GripSize -and $pt.Y -ge $form.ClientSize.Height - $GripSize)
}
$form.Add_MouseDown({
    param($sender, $ev)
    if ($ev.Button -ne 'Left') { return }
    if (In-Grip $ev.Location) { $state.Resizing = $true }
    else {
        $state.Dragging = $true
        $state.DragStart = [System.Windows.Forms.Cursor]::Position
        $state.FormStart = $form.Location
    }
})
$form.Add_MouseMove({
    param($sender, $ev)
    if ($state.Resizing) {
        $n = [math]::Max($MinSize, [math]::Max($ev.X, $ev.Y))
        $form.ClientSize = New-Object System.Drawing.Size($n, $n)
        $form.Invalidate()
    } elseif ($state.Dragging) {
        $p = [System.Windows.Forms.Cursor]::Position
        $form.Location = New-Object System.Drawing.Point(
            ($state.FormStart.X + $p.X - $state.DragStart.X),
            ($state.FormStart.Y + $p.Y - $state.DragStart.Y))
    } else {
        $form.Cursor = if (In-Grip $ev.Location) { [System.Windows.Forms.Cursors]::SizeNWSE } else { [System.Windows.Forms.Cursors]::Default }
    }
})
$form.Add_MouseUp({ $state.Dragging = $false; $state.Resizing = $false })
$form.Add_MouseWheel({
    param($sender, $ev)
    $step = if ($ev.Delta -gt 0) { 20 } else { -20 }
    $n = [math]::Max($MinSize, $form.ClientSize.Width + $step)
    $form.ClientSize = New-Object System.Drawing.Size($n, $n)
    $form.Invalidate()
})
$form.Add_DoubleClick({ Toggle-Run })

# ----- キーボード -----
$form.Add_KeyDown({
    param($sender, $ev)
    switch ($ev.KeyCode) {
        'Space'  { Toggle-Run }
        'R'      { Reset-Timer }
        'Escape' { $form.Close() }
    }
})

# ----- 右クリックメニュー -----
$menu = New-Object System.Windows.Forms.ContextMenuStrip
[void]$menu.Items.Add('開始 / 一時停止 (Space)', $null, { Toggle-Run })
[void]$menu.Items.Add('リセット (R)', $null, { Reset-Timer })
# 練習用：途中から開始（end 以外のセッション）
$fromMenu = New-Object System.Windows.Forms.ToolStripMenuItem('途中から開始')
for ($i = 0; $i -lt $Timeline.Count - 1; $i++) {
    $s = $Timeline[$i]
    $item = New-Object System.Windows.Forms.ToolStripMenuItem(('{0} ({1})' -f $s.Name, (Format-Time $s.Start)))
    $item.Tag = $i
    $item.Add_Click({ param($sender, $ev) Start-From ([int]$sender.Tag) })
    [void]$fromMenu.DropDownItems.Add($item)
}
[void]$menu.Items.Add($fromMenu)
# 確認用：再生速度
$speedMenu = New-Object System.Windows.Forms.ToolStripMenuItem('速度')
$speeds = @(1, 2, 5, 10)
if ($speeds -notcontains $Speed) { $speeds = @($speeds + $Speed | Sort-Object) }
foreach ($v in $speeds) {
    $text = if ($v -eq 1) { '等倍' } else { "${v}倍速" }
    $item = New-Object System.Windows.Forms.ToolStripMenuItem($text)
    $item.Tag = [double]$v
    $item.Checked = ([double]$v -eq $Speed)
    $item.Add_Click({ param($sender, $ev) Set-Speed ([double]$sender.Tag) })
    [void]$speedMenu.DropDownItems.Add($item)
}
[void]$menu.Items.Add($speedMenu)
[void]$menu.Items.Add('-')
[void]$menu.Items.Add('終了 (Esc)', $null, { $form.Close() })
$form.ContextMenuStrip = $menu

# ----- タイマー -----
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 100
$timer.Add_Tick({
    if ($state.Started -and -not $state.Finished) {
        $e = Get-Elapsed
        $i = Get-SessionIndex $e
        if ($i + 1 -gt $state.Fired) {
            # 新しいセッションに入った。速すぎて複数進んだ時は、最後のセッションの分だけ行う
            $state.Fired = $i + 1
            $s = $Timeline[$i]
            if ($s.Type -ne 'count' -and $s.Play) { Play-Sound $s.Sound }
            # 鳴動画像は実時間で RingShowSec 秒だけ表示（倍速でも同じ長さ）
            if ($s.Type -eq 'normal' -and $s.Play) { $state.RingUntil = [Environment]::TickCount + $Settings.RingShowSec * 1000 }
            if ($s.Type -eq 'end') {
                $state.Finished = $true
                $state.Watch.Stop()
            }
        }
    }

    # PowerPoint のスライドショーに隠されないよう、2 秒ごとに最前面を指定し直す
    $now = [Environment]::TickCount
    if ([math]::Abs($now - $state.LastTopMost) -ge 2000) {
        $state.LastTopMost = $now
        # HWND_TOPMOST = -1, SWP_NOSIZE|SWP_NOMOVE|SWP_NOACTIVATE = 0x13
        [void][DoraNative]::SetWindowPos($form.Handle, [IntPtr](-1), 0, 0, 0, 0, 0x13)
    }
    $form.Invalidate()
})

$form.Add_Shown({ $timer.Start() })
$form.Add_FormClosed({ $timer.Stop(); $timer.Dispose() })

[void][System.Windows.Forms.Application]::Run($form)
