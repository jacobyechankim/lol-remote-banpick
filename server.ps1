# 롤 원격 밴픽 서버
# 핸드폰 브라우저 -> 이 서버 -> 롤 클라이언트(LCU API) 로 요청을 전달합니다.
# 실행: 관리자 PowerShell 에서  powershell -ExecutionPolicy Bypass -File .\server.ps1
param(
    [int]$Port = 8765,
    [string]$LolDir = "C:\Riot Games\League of Legends"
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
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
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

function Get-LcuAuth {
    $lock = Join-Path $LolDir 'lockfile'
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

# 인게임 Live Client API: 게임이 실제로 시작되면 gameTime 이 나옴 (로딩 중엔 응답 없음)
function Get-LiveGameTime {
    try {
        $req = [Net.HttpWebRequest]::Create('https://127.0.0.1:2999/liveclientdata/gamestats')
        $req.Timeout = 800
        $resp = $req.GetResponse()
        try { $j = (New-Object IO.StreamReader($resp.GetResponseStream())).ReadToEnd() | ConvertFrom-Json } finally { $resp.Close() }
        return [double]$j.gameTime
    } catch { return $null }
}

function Get-GameProcess { Get-Process -Name 'League of Legends' -ErrorAction SilentlyContinue | Select-Object -First 1 }

function Get-LoadingInfo {
    $proc = Get-GameProcess
    $info = [ordered]@{ phase = (Get-LcuPhase); running = [bool]$proc; gameTime = $null; myLoad = 'unknown'; window = $false; pct = $null; myTeamTop = $null }
    if ($proc) {
        $info.gameTime = Get-LiveGameTime
        if ($info.gameTime -eq $null -or $info.gameTime -le 0) {
            $info.pct = Get-LoadingPercents
            if ($script:LoadPct.teamTop -eq $null) { $script:LoadPct.teamTop = Get-MyTeamTop }
            $info.myTeamTop = $script:LoadPct.teamTop
        }
        $info.window = ([GameWin]::FindWindow('RiotWindowClass', $null) -ne [IntPtr]::Zero)
        # 이번 게임의 로그(r3dlog)에서 내 로딩 시작/완료 확인
        $gl = Join-Path $LolDir 'Logs\GameLogs'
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

# 로딩 중(게임 시작 전)이고 게임 창이 떠 있을 때만, 게임 창 영역만 캡처
function Get-GameBitmap {
    $phase = Get-LcuPhase
    if ($phase -ne 'GameStart' -and $phase -ne 'InProgress') { return $null }
    if (-not (Get-GameProcess)) { return $null }
    $t = Get-LiveGameTime
    if ($t -ne $null -and $t -gt 0) { return $null }   # 게임이 시작됐으면 더 이상 화면을 찍지 않음
    $h = [GameWin]::FindWindow('RiotWindowClass', $null)
    if ($h -eq [IntPtr]::Zero -or [GameWin]::IsIconic($h)) { return $null }
    $r = New-Object GameWin+RECT
    [void][GameWin]::GetWindowRect($h, [ref]$r)
    $w = $r.Right - $r.Left; $hh = $r.Bottom - $r.Top
    if ($w -lt 100 -or $hh -lt 100) { return $null }
    $bmp = New-Object Drawing.Bitmap $w, $hh
    $g = [Drawing.Graphics]::FromImage($bmp)
    try { $g.CopyFromScreen($r.Left, $r.Top, 0, 0, (New-Object Drawing.Size $w, $hh)) } finally { $g.Dispose() }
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

# 로딩 화면 사진 (폰 표시용, 가로 최대 1280 JPEG)
function Get-LoadingShot {
    $bmp = Get-GameBitmap
    if (-not $bmp) { return $null }
    $w = $bmp.Width; $hh = $bmp.Height
    $tw = [Math]::Min(1280, $w); $th = [int]($hh * $tw / $w)
    $small = New-Object Drawing.Bitmap $tw, $th
    $g2 = [Drawing.Graphics]::FromImage($small)
    $g2.InterpolationMode = 'HighQualityBilinear'
    $g2.DrawImage($bmp, 0, 0, $tw, $th); $g2.Dispose(); $bmp.Dispose()
    $enc = [Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' }
    $ep = New-Object Drawing.Imaging.EncoderParameters 1
    $ep.Param[0] = New-Object Drawing.Imaging.EncoderParameter ([Drawing.Imaging.Encoder]::Quality), ([long]70)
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

$ips = Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } | Select-Object -ExpandProperty IPAddress
Write-Host ''
Write-Host '=== 롤 원격 밴픽 서버 실행 중 ===' -ForegroundColor Yellow
foreach ($ip in $ips) { Write-Host "  핸드폰에서 열기:  http://${ip}:$Port/?key=$AccessKey" -ForegroundColor Cyan }
Write-Host '  종료: Ctrl+C'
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
            if ($path -eq '/api/loading.jpg') {
                $img = Get-LoadingShot
                if ($img) { Send-Response $ctx 200 'image/jpeg' $img @{ 'Cache-Control' = 'no-store' } }
                else { Send-Response $ctx 404 'text/plain' ([Text.Encoding]::UTF8.GetBytes('no loading screen')) }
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
