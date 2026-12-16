# 롤 원격 밴픽 서버
# 핸드폰 브라우저 -> 이 서버 -> 롤 클라이언트(LCU API) 로 요청을 전달합니다.
# 실행: 관리자 PowerShell 에서  powershell -ExecutionPolicy Bypass -File .\server.ps1
param(
    [int]$Port = 8765,
    [string]$LolDir = ''   # 비워 두면 실행 중인 롤 클라이언트 위치에서 자동으로 찾음
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path

# LCU 는 자체 서명 인증서를 쓰므로 127.0.0.1 로 가는 요청만 인증서 검사를 건너뜀
Add-Type -TypeDefinition @"
using System.Net;
public static class LcuTrust {
    public static void Enable() {
        ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12;
        ServicePointManager.ServerCertificateValidationCallback = (s, c, ch, e) => {
            var r = s as HttpWebRequest;
            return e == System.Net.Security.SslPolicyErrors.None || (r != null && r.RequestUri.Host == "127.0.0.1");
        };
    }
}
"@
[LcuTrust]::Enable()

# 로딩 화면 캡처용 (게임 창만 찍음)
Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices;
public static class GameWin {
    public struct RECT { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] public static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] static extern bool BringWindowToTop(IntPtr h);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, IntPtr pid);
    [DllImport("user32.dll")] static extern bool AttachThreadInput(uint a, uint b, bool attach);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);

    // 게임 창을 맨 앞으로. Windows 는 다른 프로그램이 앞 창을 빼앗는 것을 막으므로
    // 1) 현재 맨 앞 창의 입력 스레드에 잠깐 붙어서 시도, 2) 안 되면 Alt 키를 한 번 눌렀다 떼고 다시 시도
    public static bool Focus(IntPtr h) {
        if (h == IntPtr.Zero) return false;
        if (IsIconic(h)) ShowWindow(h, 9);   // SW_RESTORE
        for (int attempt = 0; attempt < 2; attempt++) {
            if (attempt == 1) { keybd_event(0x12, 0, 0, UIntPtr.Zero); keybd_event(0x12, 0, 2, UIntPtr.Zero); }
            IntPtr fg = GetForegroundWindow();
            uint fgThread = fg == IntPtr.Zero ? 0 : GetWindowThreadProcessId(fg, IntPtr.Zero);
            uint me = GetCurrentThreadId();
            bool attached = fgThread != 0 && fgThread != me && AttachThreadInput(me, fgThread, true);
            BringWindowToTop(h);
            SetForegroundWindow(h);
            if (attached) AttachThreadInput(me, fgThread, false);
            if (GetForegroundWindow() == h) return true;
        }
        return false;
    }
}
"@
[void][GameWin]::SetProcessDPIAware()

# 접속 키 (처음 실행 때 만들어 key.txt 에 저장)
$keyFile = Join-Path $here 'key.txt'
if (-not (Test-Path $keyFile)) {
    $bytes = New-Object byte[] 16
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    ($bytes | ForEach-Object { $_.ToString('x2') }) -join '' | Set-Content -Path $keyFile -Encoding ascii -NoNewline
}
$AccessKey = (Get-Content $keyFile -Raw).Trim()

# 핸드폰에서 호출할 수 있는 LCU 경로 (이 외에는 전부 차단)
$Allowed = @(
    @{ M = 'GET';         P = '^/lol-gameflow/v1/gameflow-phase$' },
    @{ M = 'GET|POST';    P = '^/lol-matchmaking/v1/ready-check(/accept|/decline)?$' },
    @{ M = 'POST|DELETE'; P = '^/lol-lobby/v2/lobby/matchmaking/search$' },
    @{ M = 'GET';         P = '^/lol-lobby/v2/lobby$' },
    @{ M = 'PUT';         P = '^/lol-lobby/v2/lobby/members/localMember/position-preferences$' },
    @{ M = 'GET';         P = '^/lol-champ-select/v1/(session|pickable-champion-ids|bannable-champion-ids)$' },
    @{ M = 'PATCH';       P = '^/lol-champ-select/v1/session/actions/\d+$' },
    @{ M = 'POST';        P = '^/lol-champ-select/v1/session/actions/\d+/complete$' },
    @{ M = 'GET';         P = '^/lol-summoner/v1/current-summoner$' },
    @{ M = 'GET';         P = '^/lol-chat/v1/conversations$' },
    @{ M = 'GET|POST';    P = '^/lol-chat/v1/conversations/[A-Za-z0-9%._@-]+/messages$' },
    @{ M = 'GET';         P = '^/lol-gameflow/v1/session$' },
    @{ M = 'PATCH';       P = '^/lol-champ-select/v1/session/my-selection$' },
    @{ M = 'GET';         P = '^/lol-perks/v1/(pages|currentpage|styles|perks|inventory)$' },
    @{ M = 'GET';         P = '^/lol-perks/v1/recommended-pages/champion/\d+/position/[a-z]+/map/\d+$' },
    @{ M = 'POST';        P = '^/lol-perks/v1/pages$' },
    @{ M = 'PUT';         P = '^/lol-perks/v1/currentpage$' },
    @{ M = 'PUT|DELETE';  P = '^/lol-perks/v1/pages/\d+$' },
    @{ M = 'GET';         P = '^/lol-game-data/assets/v1/(champion-summary|summoner-spells)\.json$' },
    @{ M = 'GET';         P = '^/lol-game-data/assets/[A-Za-z0-9_/%.-]+\.(png|jpg)$' }
)

# 롤 설치 폴더 찾기 (PC방마다 다를 수 있음)
# 순서: -LolDir 로 지정한 폴더 → 실행 중인 롤 클라이언트(LeagueClientUx.exe)의 폴더 → 각 드라이브의 \Riot Games\League of Legends
# lockfile(클라이언트 실행 중 표시)이 있는 폴더를 우선. 못 찾으면 3초 동안은 다시 찾지 않음
$script:LolDirCache = $null; $script:LolDirMissAt = [datetime]::MinValue
function Get-LolDir {
    if ($script:LolDirCache -and (Test-Path (Join-Path $script:LolDirCache 'lockfile'))) { return $script:LolDirCache }
    if (((Get-Date) - $script:LolDirMissAt).TotalSeconds -lt 3) { return $script:LolDirCache }
    $cands = New-Object Collections.Generic.List[string]
    if ($LolDir) { $cands.Add($LolDir) }
    foreach ($p in @(Get-Process -Name 'LeagueClientUx', 'LeagueClient' -ErrorAction SilentlyContinue)) {
        try { if ($p.Path) { $cands.Add((Split-Path -Parent $p.Path)) } } catch {}
    }
    foreach ($d in [IO.DriveInfo]::GetDrives()) {
        if ($d.DriveType -eq 'Fixed') { $cands.Add((Join-Path $d.RootDirectory.FullName 'Riot Games\League of Legends')) }
    }
    foreach ($c in $cands) { if (Test-Path (Join-Path $c 'lockfile')) { $script:LolDirCache = $c; return $c } }
    $script:LolDirMissAt = Get-Date
    foreach ($c in $cands) { if (Test-Path (Join-Path $c 'LeagueClient.exe')) { $script:LolDirCache = $c; return $c } }
    return $script:LolDirCache
}

function Get-LcuAuth {
    $dir = Get-LolDir
    if (-not $dir) { return $null }
    $lock = Join-Path $dir 'lockfile'
    if (-not (Test-Path $lock)) { return $null }
    $fs = [IO.File]::Open($lock, 'Open', 'Read', 'ReadWrite')
    try { $txt = (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Close() }
    $p = $txt.Split(':')
    if ($p.Count -lt 5) { return $null }
    return @{ Port = $p[2]; Pass = $p[3] }
}

function Invoke-Lcu([string]$Method, [string]$PathAndQuery, [byte[]]$Body) {
    $auth = Get-LcuAuth
    if (-not $auth) { return @{ Status = 503; Type = 'application/json'; Bytes = [Text.Encoding]::UTF8.GetBytes('{"error":"롤 클라이언트가 실행 중이 아닙니다"}') } }
    $req = [Net.HttpWebRequest]::Create("https://127.0.0.1:$($auth.Port)$PathAndQuery")
    $req.Method = $Method
    $req.Timeout = 5000
    $req.Headers['Authorization'] = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("riot:$($auth.Pass)"))
    $req.Accept = 'application/json, image/png, */*'
    if ($Body -and $Body.Length -gt 0) {
        $req.ContentType = 'application/json'
        $req.ContentLength = $Body.Length
        $s = $req.GetRequestStream(); $s.Write($Body, 0, $Body.Length); $s.Close()
    } elseif ($Method -ne 'GET') { $req.ContentLength = 0 }
    try { $resp = $req.GetResponse() }
    catch [Net.WebException] {
        $resp = $_.Exception.Response
        if (-not $resp) { return @{ Status = 503; Type = 'application/json'; Bytes = [Text.Encoding]::UTF8.GetBytes('{"error":"롤 클라이언트에 연결할 수 없습니다"}') } }
    }
    try {
        $ms = New-Object IO.MemoryStream
        $resp.GetResponseStream().CopyTo($ms)
        return @{ Status = [int]$resp.StatusCode; Type = $resp.ContentType; Bytes = $ms.ToArray() }
    } finally { $resp.Close() }
}

function Get-LcuPhase {
    $r = Invoke-Lcu 'GET' '/lol-gameflow/v1/gameflow-phase' $null
    if ($r.Status -ne 200) { return $null }
    return ([Text.Encoding]::UTF8.GetString($r.Bytes)).Trim('"')
}

# 인게임 Live Client API
# 주의: 로딩 중에도 응답하며 gameTime 이 0.014 같은 값에 멈춰 있음 → gameTime > 0 으로 판단하면 안 됨
# 실제 시작 판단: 이벤트 목록에 "GameStart" 가 생기면 시작 (예비로 gameTime 2초 이상)
function Get-LiveJson([string]$path) {
    $req = [Net.HttpWebRequest]::Create("https://127.0.0.1:2999$path")
    $req.Timeout = 800
    $resp = $req.GetResponse()
    try { return (New-Object IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)).ReadToEnd() | ConvertFrom-Json } finally { $resp.Close() }
}
function Get-LiveGameState {
    $st = @{ time = $null; started = $false }
    try { $st.time = [double](Get-LiveJson '/liveclientdata/gamestats').gameTime } catch { return $st }
    try {
        $ev = Get-LiveJson '/liveclientdata/eventdata'
        if (@($ev.Events | Where-Object { $_.EventName -eq 'GameStart' }).Count) { $st.started = $true }
    } catch {}
    if ($st.time -ge 2) { $st.started = $true }
    return $st
}

function Get-GameProcess { Get-Process -Name 'League of Legends' -ErrorAction SilentlyContinue | Select-Object -First 1 }

function Get-LoadingInfo {
    $proc = Get-GameProcess
    $info = [ordered]@{ phase = (Get-LcuPhase); running = [bool]$proc; started = $false; gameTime = $null; myLoad = 'unknown'; window = $false; pct = $null; myTeamTop = $null }
    if ($proc) {
        $gs = Get-LiveGameState
        $info.started = $gs.started
        $info.gameTime = $gs.time
        if (-not $gs.started) {
            $info.pct = Get-LoadingPercents
            if ($script:LoadPct.teamTop -eq $null) { $script:LoadPct.teamTop = Get-MyTeamTop }
            $info.myTeamTop = $script:LoadPct.teamTop
        }
        $info.window = ([GameWin]::FindWindow('RiotWindowClass', [NullString]::Value) -ne [IntPtr]::Zero)
        # 이번 게임의 로그(r3dlog)에서 내 로딩 시작/완료 확인 (게임이 시작된 뒤엔 로그가 계속 커지므로 읽지 않음)
        if ($gs.started) { $info.myLoad = 'done'; return $info }
        $ld = Get-LolDir
        if (-not $ld) { try { $ld = Split-Path -Parent (Split-Path -Parent $proc.Path) } catch {} }   # 게임은 <롤 폴더>\Game 안에서 실행됨
        if (-not $ld) { return $info }
        $gl = Join-Path $ld 'Logs\GameLogs'
        $d = Get-ChildItem $gl -Directory -ErrorAction SilentlyContinue | Where-Object { $_.CreationTime -ge $proc.StartTime.AddSeconds(-10) } | Sort-Object CreationTime -Descending | Select-Object -First 1
        if ($d) {
            $f = Get-ChildItem $d.FullName -Filter '*_r3dlog.txt' | Select-Object -First 1
            if ($f) {
                $fs = [IO.File]::Open($f.FullName, 'Open', 'Read', 'ReadWrite')
                try { $txt = (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Close() }
                if ($txt.Contains('FLOW| Loading Ended')) { $info.myLoad = 'done' }
                elseif ($txt.Contains('FLOW| Loading Started')) { $info.myLoad = 'loading' }
                else { $info.myLoad = 'starting' }
            }
        }
    }
    return $info
}

# 게임(로딩 포함) 중이고, 게임 창이 맨 앞에 있을 때만 게임 창 영역을 캡처
# 게임은 DirectX 로 그려서 창 내용만 따로 찍을 수 없으므로(PrintWindow 는 검은 화면) 화면 복사를 쓰고,
# 대신 게임 창이 맨 앞이 아니면 찍지 않아서 다른 창(메신저, 브라우저 등)이 폰으로 가지 않게 함
# 이유는 $script:ShotWhy 에 남김: no-game / minimized / not-front
$script:ShotGate = @{ at = [datetime]::MinValue; ok = $false; started = $false }
$script:AutoFocusAt = [datetime]::MinValue

# 게임 설정(game.cfg)의 미니맵 크기/위치
# 크기: MinimapScale 2.4, 1080p 에서 테두리 포함 약 286px(화면 높이의 26.5%)로 실측.
#       다른 크기 값은 실측이 없어 화면 높이 x (0.14 + 0.052 x 크기) 로 추정하고 여유를 둠
# 위치: 기본은 오른쪽 아래, FlipMiniMap=1 이면 왼쪽 아래
function Get-MinimapSetting {
    $s = @{ scale = 2.4; flip = $false }
    try {
        $cfg = [IO.File]::ReadAllText((Join-Path (Get-LolDir) 'Config\game.cfg'))
        if ($cfg -match '(?m)^MinimapScale=([\d.]+)') { $s.scale = [double]::Parse($matches[1], [Globalization.CultureInfo]::InvariantCulture) }
        if ($cfg -match '(?m)^FlipMiniMap=1') { $s.flip = $true }
    } catch {}
    return $s
}

# 클라이언트 단계/게임 실행/게임 시작/미니맵 설정 확인은 2초에 한 번만
function Update-ShotGate {
    if (((Get-Date) - $script:ShotGate.at).TotalSeconds -lt 2) { return }
    $phase = Get-LcuPhase
    $ok = (($phase -eq 'GameStart' -or $phase -eq 'InProgress') -and [bool](Get-GameProcess))
    $script:ShotGate = @{ at = Get-Date; ok = $ok; started = ($ok -and (Get-LiveGameState).started); mm = (Get-MinimapSetting) }
}

function Get-GameBitmap([switch]$MinimapOnly) {
    $script:ShotWhy = 'no-game'
    Update-ShotGate
    if (-not $script:ShotGate.ok) { return $null }
    $h = [GameWin]::FindWindow('RiotWindowClass', [NullString]::Value)
    if ($h -eq [IntPtr]::Zero) { return $null }
    if ([GameWin]::IsIconic($h) -or [GameWin]::GetForegroundWindow() -ne $h) {
        $script:ShotWhy = if ([GameWin]::IsIconic($h)) { 'minimized' } else { 'not-front' }
        # 로딩 중(게임 시작 전)엔 자동으로 게임 창을 맨 앞으로 (5초에 한 번까지). 게임 중엔 폰 버튼으로만
        if (-not $script:ShotGate.started -and ((Get-Date) - $script:AutoFocusAt).TotalSeconds -ge 5) {
            $script:AutoFocusAt = Get-Date
            $ok = [GameWin]::Focus($h)
            Write-Host "[$(Get-Date -f HH:mm:ss)] 로딩 중 게임 창을 맨 앞으로: $(if ($ok) { '성공' } else { '실패' })" -ForegroundColor DarkCyan
        }
        return $null   # 앞으로 온 직후엔 화면이 아직 안 그려졌을 수 있으니 다음 요청부터 찍음
    }
    $r = New-Object GameWin+RECT
    [void][GameWin]::GetWindowRect($h, [ref]$r)
    $w = $r.Right - $r.Left; $hh = $r.Bottom - $r.Top
    if ($w -lt 100 -or $hh -lt 100) { return $null }
    $x = $r.Left; $y = $r.Top
    if ($MinimapOnly) {
        # 게임 창 아래 구석의 정사각형만 (여유 6%)
        $mm = $script:ShotGate.mm
        $s = [int][Math]::Min($hh * 0.5, $hh * (0.14 + 0.052 * $mm.scale) * 1.06)
        $x = if ($mm.flip) { $r.Left } else { $r.Right - $s }
        $y = $r.Bottom - $s
        $w = $s; $hh = $s
    }
    $bmp = New-Object Drawing.Bitmap $w, $hh
    $g = [Drawing.Graphics]::FromImage($bmp)
    try { $g.CopyFromScreen($x, $y, 0, 0, (New-Object Drawing.Size $w, $hh)) } finally { $g.Dispose() }
    return $bmp
}

# ---- 로딩 % 읽기 (Windows 기본 OCR) ----
# 로딩 화면에 그려진 "NN%" 글자를 읽어서 위/아래 줄 x 5칸 위치로 10명의 값을 만듦
$script:Ocr = $null
function Initialize-Ocr {
    if ($script:Ocr -ne $null) { return $script:Ocr.ok }
    $script:Ocr = @{ ok = $false }
    try {
        Add-Type -AssemblyName System.Runtime.WindowsRuntime
        $null = [Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType = WindowsRuntime]
        $null = [Windows.Graphics.Imaging.BitmapDecoder, Windows.Graphics, ContentType = WindowsRuntime]
        $script:Ocr.asTask = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object { $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' })[0]
        $script:Ocr.engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
        $script:Ocr.ok = ($script:Ocr.engine -ne $null)
    } catch { Write-Host "OCR 사용 불가: $_" -ForegroundColor DarkYellow }
    return $script:Ocr.ok
}
function Wait-WinRt($op, [Type]$t) { $task = $script:Ocr.asTask.MakeGenericMethod($t).Invoke($null, @($op)); [void]$task.Wait(-1); return $task.Result }

$script:LoadPct = @{ key = $null; vals = @($null) * 10; at = [datetime]::MinValue }
function Get-LoadingPercents {
    $proc = Get-GameProcess
    if (-not $proc) { return $null }
    $key = "$($proc.Id)"
    if ($script:LoadPct.key -ne $key) { $script:LoadPct = @{ key = $key; vals = @($null) * 10; at = [datetime]::MinValue } }
    # OCR 은 0.3초쯤 걸리므로 1초에 한 번만
    if (((Get-Date) - $script:LoadPct.at).TotalMilliseconds -lt 1000) { return $script:LoadPct.vals }
    $script:LoadPct.at = Get-Date
    if (-not (Initialize-Ocr)) { return $script:LoadPct.vals }
    $bmp = Get-GameBitmap
    if (-not $bmp) { return $script:LoadPct.vals }
    try {
        $W = $bmp.Width; $H = $bmp.Height
        $ms = New-Object IO.MemoryStream
        $bmp.Save($ms, [Drawing.Imaging.ImageFormat]::Bmp); $ms.Position = 0
        $ras = [System.IO.WindowsRuntimeStreamExtensions]::AsRandomAccessStream($ms)
        $dec = Wait-WinRt ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($ras)) ([Windows.Graphics.Imaging.BitmapDecoder])
        $sb = Wait-WinRt ($dec.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
        $res = Wait-WinRt ($script:Ocr.engine.RecognizeAsync($sb)) ([Windows.Media.Ocr.OcrResult])
        foreach ($line in $res.Lines) {
            $ws = @($line.Words)
            for ($k = 0; $k -lt $ws.Count; $k++) {
                $t = $ws[$k].Text; $v = $null
                # 한국어 OCR 은 % 를 0/0 으로 읽는 경우가 많음 (예: 23% -> 230/0)
                if ($t -match '^(\d{1,3})(%|0/0|o/o|°/o|0/o|o/0)$') { $v = [int]$matches[1] }
                elseif ($t -match '^\d{1,3}$' -and $k + 1 -lt $ws.Count -and $ws[$k + 1].Text -match '^(%|0/0|o/o)$') { $v = [int]$t }
                if ($v -eq $null -or $v -gt 100) { continue }
                $r = $ws[$k].BoundingRect
                $cx = $r.X + $r.Width / 2; $cy = $r.Y + $r.Height / 2
                $col = [Math]::Min(4, [Math]::Floor($cx / ($W / 5)))
                $row = if ($cy -lt $H / 2) { 0 } else { 1 }
                $i = $row * 5 + $col
                # 로딩은 줄어들지 않으므로 더 큰 값만 반영 (한 번 못 읽어도 이전 값 유지)
                if ($script:LoadPct.vals[$i] -eq $null -or $v -gt $script:LoadPct.vals[$i]) { $script:LoadPct.vals[$i] = $v }
            }
        }
    } catch { Write-Host "OCR 오류: $_" -ForegroundColor DarkYellow }
    finally { $bmp.Dispose() }
    return $script:LoadPct.vals
}

# 위 줄(블루 팀)에 내가 있는지: 게임 세션의 teamOne 에 내 puuid 가 있는지로 판단
function Get-MyTeamTop {
    try {
        $me = [Text.Encoding]::UTF8.GetString((Invoke-Lcu 'GET' '/lol-summoner/v1/current-summoner' $null).Bytes) | ConvertFrom-Json
        $gs = [Text.Encoding]::UTF8.GetString((Invoke-Lcu 'GET' '/lol-gameflow/v1/session' $null).Bytes) | ConvertFrom-Json
        if (@($gs.gameData.teamOne | Where-Object { $_.puuid -eq $me.puuid }).Count) { return $true }
        if (@($gs.gameData.teamTwo | Where-Object { $_.puuid -eq $me.puuid }).Count) { return $false }
    } catch {}
    return $null
}

# 게임 화면 사진 (폰 표시용, 가로 최대 960 JPEG)
# 로딩 중엔 화면 전체, 게임이 시작되면 미니맵만 (X-Shot 헤더로 어느 쪽인지 알려줌)
$script:JpegEnc = [Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' }
$script:ShotKind = 'full'
function Get-GameShot {
    Update-ShotGate
    $mini = [bool]$script:ShotGate.started
    $script:ShotKind = if ($mini) { 'minimap' } else { 'full' }
    $bmp = Get-GameBitmap -MinimapOnly:$mini
    if (-not $bmp) { return $null }
    $w = $bmp.Width; $hh = $bmp.Height
    $tw = [Math]::Min(960, $w); $th = [int]($hh * $tw / $w)
    $small = New-Object Drawing.Bitmap $tw, $th
    $g2 = [Drawing.Graphics]::FromImage($small)
    $g2.InterpolationMode = 'Bilinear'
    $g2.DrawImage($bmp, 0, 0, $tw, $th); $g2.Dispose(); $bmp.Dispose()
    $enc = $script:JpegEnc
    $ep = New-Object Drawing.Imaging.EncoderParameters 1
    $ep.Param[0] = New-Object Drawing.Imaging.EncoderParameter ([Drawing.Imaging.Encoder]::Quality), ([long]$(if ($mini) { 80 } else { 60 }))
    $ms = New-Object IO.MemoryStream
    $small.Save($ms, $enc, $ep); $small.Dispose()
    return $ms.ToArray()
}

function Send-Response($ctx, [int]$Status, [string]$Type, [byte[]]$Bytes, [hashtable]$Headers) {
    $r = $ctx.Response
    $r.StatusCode = $Status
    $r.Headers['X-Now'] = [string][DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()   # 폰 타이머 보정용 PC 시각
    if ($Type) { $r.ContentType = $Type }
    if ($Headers) { foreach ($k in $Headers.Keys) { $r.Headers[$k] = $Headers[$k] } }
    if ($Bytes) { $r.ContentLength64 = $Bytes.Length; $r.OutputStream.Write($Bytes, 0, $Bytes.Length) }
}

function Test-Key($ctx) {
    $c = $ctx.Request.Cookies['bp_key']
    return ($c -and $c.Value -eq $AccessKey)
}

$loginHtml = [Text.Encoding]::UTF8.GetBytes(@"
<!DOCTYPE html><html lang="ko"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>원격 밴픽</title><style>body{font-family:sans-serif;background:#0b0f17;color:#e6e6e6;display:grid;place-items:center;min-height:100vh;margin:0}
form{display:flex;flex-direction:column;gap:12px;width:280px}input,button{font-size:18px;padding:12px;border-radius:8px;border:1px solid #333;background:#151b27;color:#fff}
button{background:#c89b3c;color:#111;font-weight:bold;border:0}</style></head><body>
<form method="get" action="/"><h2>원격 밴픽</h2><input name="key" placeholder="접속 키" autocomplete="off"><button>접속</button></form></body></html>
"@)

$listener = New-Object Net.HttpListener
$listener.Prefixes.Add("http://+:$Port/")
$listener.Start()

# 방화벽: 핸드폰이 들어올 수 있게 포트를 엶 (같은 이름의 규칙이 이미 있으면 그대로 둠)
$fwName = if ($Port -eq 8765) { 'LoL Remote BanPick' } else { "LoL Remote BanPick ($Port)" }
try {
    if (-not (Get-NetFirewallRule -DisplayName $fwName -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName $fwName -Direction Inbound -Protocol TCP -LocalPort $Port -Action Allow | Out-Null
        Write-Host "방화벽에서 $Port 포트를 열었습니다 (규칙 이름: $fwName)" -ForegroundColor Green
    }
} catch { Write-Host "방화벽 규칙을 만들지 못했습니다: $_" -ForegroundColor DarkYellow }

# 핸드폰이 접속할 주소: 인터넷에 연결된 랜카드(기본 게이트웨이가 있는 것)의 주소를 우선, 그중 공인 IP 를 먼저
function Test-PrivateIp([string]$ip) { return $ip -match '^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)' }
$ips = @(Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } | Select-Object -ExpandProperty IPAddress)
$gwIps = @(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object { $_.IPv4DefaultGateway } | ForEach-Object { $_.IPv4Address.IPAddress })
$mainIp = @($gwIps | Sort-Object { Test-PrivateIp $_ }) + @($ips) | Select-Object -First 1

# QR 코드를 콘솔에 그림 (모듈 1칸 = 공백 2칸, 흰 배경/검은 배경). 둘레에 흰 여백 4칸
Add-Type -TypeDefinition ([IO.File]::ReadAllText((Join-Path $here 'qrcode.cs')))
function Show-Qr([string]$text) {
    $m = [QrCode]::Encode($text)
    $n = $m.GetLength(0); $q = 4
    try {   # 창이 QR 보다 작으면 키움 (안 되면 그냥 둠)
        $raw = $Host.UI.RawUI
        $needW = ($n + 2 * $q) * 2 + 4; $needH = $n + 2 * $q + 12
        $buf = $raw.BufferSize
        if ($buf.Width -lt $needW) { $buf.Width = $needW; $raw.BufferSize = $buf }
        $win = $raw.WindowSize; $max = $raw.MaxPhysicalWindowSize
        $win.Width = [Math]::Min([Math]::Max($win.Width, $needW), $max.Width)
        $win.Height = [Math]::Min([Math]::Max($win.Height, $needH), $max.Height)
        $raw.WindowSize = $win
    } catch {}
    for ($y = -$q; $y -lt $n + $q; $y++) {
        Write-Host '  ' -NoNewline
        for ($x = -$q; $x -lt $n + $q; $x++) {
            $dark = $x -ge 0 -and $y -ge 0 -and $x -lt $n -and $y -lt $n -and $m[$y, $x]
            Write-Host '  ' -NoNewline -BackgroundColor $(if ($dark) { 'Black' } else { 'White' })
        }
        Write-Host ''
    }
}

$mainUrl = "http://${mainIp}:$Port/?key=$AccessKey"
Write-Host ''
Write-Host '=== 롤 원격 밴픽 서버 실행 중 ===' -ForegroundColor Yellow
Write-Host '  핸드폰 카메라로 아래 QR 코드를 찍으면 바로 접속됩니다 (키 입력 필요 없음)' -ForegroundColor Cyan
Write-Host ''
try { Show-Qr $mainUrl } catch { Write-Host "QR 코드를 그리지 못했습니다: $_" -ForegroundColor DarkYellow }
Write-Host ''
Write-Host "  QR 이 안 되면 주소 직접 입력:  $mainUrl" -ForegroundColor Cyan
foreach ($ip in $ips | Where-Object { $_ -ne $mainIp }) { Write-Host "  (다른 주소: http://${ip}:$Port/?key=$AccessKey)" -ForegroundColor DarkCyan }
if (Test-PrivateIp $mainIp) { Write-Host '  * 사설 IP 라서 핸드폰이 같은 와이파이/네트워크에 있어야 접속됩니다.' -ForegroundColor DarkYellow }
Write-Host '  * QR 코드와 주소에는 접속 키가 들어 있으니 다른 사람에게 보여주지 마세요.' -ForegroundColor DarkYellow
Write-Host '  종료: Ctrl+C 또는 창 닫기'
Write-Host ''

try {
    while ($listener.IsListening) {
        $task = $listener.GetContextAsync()
        while (-not $task.AsyncWaitHandle.WaitOne(300)) { }
        $ctx = $task.GetAwaiter().GetResult()
        try {
            $req = $ctx.Request
            $path = $req.Url.AbsolutePath

            # ?key=... 로 접속하면 쿠키 저장 후 주소창에서 키 제거
            $qk = $req.QueryString['key']
            if ($qk) {
                if ($qk -eq $AccessKey) {
                    $ctx.Response.Headers.Add('Set-Cookie', "bp_key=$AccessKey; Path=/; Max-Age=31536000; HttpOnly; SameSite=Strict")
                    Send-Response $ctx 302 $null $null @{ Location = '/' }
                } else {
                    Write-Host "[$(Get-Date -f HH:mm:ss)] 잘못된 키 시도: $($req.RemoteEndPoint)" -ForegroundColor Red
                    Start-Sleep -Milliseconds 800
                    Send-Response $ctx 401 'text/html; charset=utf-8' $loginHtml
                }
                continue
            }

            if (-not (Test-Key $ctx)) {
                if ($path -eq '/') { Send-Response $ctx 200 'text/html; charset=utf-8' $loginHtml }
                else { Send-Response $ctx 401 'application/json' ([Text.Encoding]::UTF8.GetBytes('{"error":"unauthorized"}')) }
                continue
            }

            if ($path -eq '/' -and $req.HttpMethod -eq 'GET') {
                $html = [IO.File]::ReadAllBytes((Join-Path $here 'index.html'))
                Send-Response $ctx 200 'text/html; charset=utf-8' $html @{ 'Cache-Control' = 'no-store' }
                continue
            }

            if ($path -eq '/api/loading') {
                $json = Get-LoadingInfo | ConvertTo-Json -Compress
                Send-Response $ctx 200 'application/json; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes($json)) @{ 'Cache-Control' = 'no-store' }
                continue
            }
            # 폰 버튼: 게임 창을 맨 앞으로 (게임 실행 중일 때만)
            if ($path -eq '/api/focus-game' -and $req.HttpMethod -eq 'POST') {
                $h = [GameWin]::FindWindow('RiotWindowClass', [NullString]::Value)
                $ok = (Get-GameProcess) -and $h -ne [IntPtr]::Zero -and [GameWin]::Focus($h)
                Write-Host "[$(Get-Date -f HH:mm:ss)] 폰 요청으로 게임 창을 맨 앞으로: $(if ($ok) { '성공' } else { '실패' })" -ForegroundColor DarkCyan
                Send-Response $ctx 200 'application/json' ([Text.Encoding]::UTF8.GetBytes("{`"ok`":$(([string][bool]$ok).ToLower())}")) @{ 'Cache-Control' = 'no-store' }
                continue
            }
            if ($path -eq '/api/screen.jpg') {
                $img = Get-GameShot
                if ($img) { Send-Response $ctx 200 'image/jpeg' $img @{ 'Cache-Control' = 'no-store'; 'X-Shot' = $script:ShotKind } }
                else { Send-Response $ctx 404 'text/plain' ([Text.Encoding]::UTF8.GetBytes($script:ShotWhy)) @{ 'Cache-Control' = 'no-store' } }
                continue
            }

            if ($path.StartsWith('/lcu/')) {
                $lcuPath = $path.Substring(4)
                $ok = $false
                if ($lcuPath.Contains('..')) { Send-Response $ctx 403 'application/json' ([Text.Encoding]::UTF8.GetBytes('{"error":"forbidden"}')); continue }
                foreach ($a in $Allowed) { if ($req.HttpMethod -match "^($($a.M))$" -and $lcuPath -match $a.P) { $ok = $true; break } }
                if (-not $ok) { Send-Response $ctx 403 'application/json' ([Text.Encoding]::UTF8.GetBytes('{"error":"forbidden"}')); continue }

                $body = $null
                if ($req.HasEntityBody) { $ms = New-Object IO.MemoryStream; $req.InputStream.CopyTo($ms); $body = $ms.ToArray() }
                $res = Invoke-Lcu $req.HttpMethod $lcuPath $body
                $h = @{ 'Cache-Control' = 'no-store' }
                if ($lcuPath -like '/lol-game-data/*' -and $res.Status -eq 200) { $h['Cache-Control'] = 'public, max-age=86400' }
                if ($req.HttpMethod -ne 'GET') { Write-Host "[$(Get-Date -f HH:mm:ss)] $($req.HttpMethod) $lcuPath -> $($res.Status)" }
                Send-Response $ctx $res.Status $res.Type $res.Bytes $h
                continue
            }

            Send-Response $ctx 404 'text/plain' ([Text.Encoding]::UTF8.GetBytes('not found'))
        } catch {
            Write-Host "오류: $_" -ForegroundColor Red
            try { Send-Response $ctx 500 'text/plain' ([Text.Encoding]::UTF8.GetBytes('server error')) } catch {}
        } finally {
            try { $ctx.Response.Close() } catch {}
        }
    }
} finally {
    $listener.Stop()
    $listener.Close()
}
