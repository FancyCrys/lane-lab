# Lane Lab Bridge: lets your phone accept League matches and play champion select.
# Runs on your Windows PC next to the League client. Keep this window open while you play.
# It only talks to the League client on this PC (Riot's local client API) and to your phone on your Wi-Fi.
# -Hidden: started in the background by 'Start with Windows (hidden).bat'.
param([switch]$Hidden)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$cfgPath = Join-Path $here 'bridge-config.json'

function New-Rand([int]$n) { -join (1..$n | ForEach-Object { 'abcdefghjkmnpqrstuvwxyz23456789'[(Get-Random -Maximum 31)] }) }

if (Test-Path $cfgPath) {
  $cfg = Get-Content $cfgPath -Raw | ConvertFrom-Json
} else {
  $cfg = [pscustomobject]@{ port = 8710; token = (New-Rand 16); autoAccept = $false; notify = $false; ntfyTopic = ('lanelab-' + (New-Rand 10)); lockfile = 'C:\Riot Games\League of Legends\lockfile' }
}
foreach ($name in 'autoAccept','notify') { if ($null -eq $cfg.$name) { $cfg | Add-Member -NotePropertyName $name -NotePropertyValue $false -Force } }
# Your Lane Lab website, where the phone gets recommended runes, spells and builds from.
if (-not $cfg.siteUrl) { $cfg | Add-Member -NotePropertyName siteUrl -NotePropertyValue 'https://fancycrys.github.io/lane-lab/' -Force }
function Save-Cfg { $cfg | ConvertTo-Json | Set-Content -Path $cfgPath -Encoding UTF8 }
Save-Cfg

# The League client uses a self-signed certificate on 127.0.0.1. Trust it there only.
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$isPs7 = $PSVersionTable.PSVersion.Major -ge 6
# Windows PowerShell 5.1 otherwise writes some lists as {"value":[...],"Count":n}, which the client rejects.
if (-not $isPs7) { Remove-TypeData System.Array -ErrorAction SilentlyContinue }
if (-not $isPs7) {
  Add-Type -TypeDefinition @"
using System.Net;
using System.Security.Cryptography.X509Certificates;
public class LaneLabCertPolicy : ICertificatePolicy {
  public bool CheckValidationResult(ServicePoint sp, X509Certificate cert, WebRequest req, int problem) {
    if (req != null && req.RequestUri.Host == "127.0.0.1") return true;
    return problem == 0;
  }
}
"@
  [Net.ServicePointManager]::CertificatePolicy = New-Object LaneLabCertPolicy
}

$script:lcu = $null
$script:lastFind = [DateTime]::MinValue

function Find-Lcu {
  $port = $null; $tok = $null
  try {
    $p = Get-CimInstance Win32_Process -Filter "Name='LeagueClientUx.exe'" | Select-Object -First 1
    if ($p -and $p.CommandLine) {
      $port = [regex]::Match($p.CommandLine, '--app-port=(\d+)').Groups[1].Value
      $tok = [regex]::Match($p.CommandLine, '--remoting-auth-token=([^"\s]+)').Groups[1].Value
    }
  } catch {}
  if ((-not $port -or -not $tok) -and $cfg.lockfile -and (Test-Path $cfg.lockfile)) {
    try {
      $fs = [IO.File]::Open($cfg.lockfile, 'Open', 'Read', 'ReadWrite')
      $sr = New-Object IO.StreamReader($fs)
      $parts = $sr.ReadToEnd().Split(':')
      $sr.Close()
      if ($parts.Count -ge 4) { $port = $parts[2]; $tok = $parts[3] }
    } catch {}
  }
  if (-not $port -or -not $tok) { return $null }
  $b64 = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("riot:$tok"))
  return @{ base = "https://127.0.0.1:$port"; auth = "Basic $b64" }
}

$script:lcuOk = $false
function Invoke-Lcu([string]$method, [string]$path, [string]$body = '') {
  $script:lcuOk = $false
  if (-not $script:lcu) {
    if (((Get-Date) - $script:lastFind).TotalSeconds -lt 3) { return $null }
    $script:lastFind = Get-Date
    $script:lcu = Find-Lcu
    if (-not $script:lcu) { return $null }
    Write-Host "League client found." -ForegroundColor Green
  }
  $req = @{
    Uri = $script:lcu.base + $path; Method = $method; TimeoutSec = 3; UseBasicParsing = $true
    Headers = @{ Authorization = $script:lcu.auth; Accept = 'application/json' }
  }
  if ($isPs7) { $req.SkipCertificateCheck = $true }
  if ($body) { $req.Body = [Text.Encoding]::UTF8.GetBytes($body); $req.ContentType = 'application/json' }
  elseif ($method -eq 'POST' -or $method -eq 'PUT' -or $method -eq 'PATCH') { $req.Body = '{}'; $req.ContentType = 'application/json' }
  try {
    $r = Invoke-RestMethod @req
    $script:lcuOk = $true
    return $r
  } catch {
    $resp = $_.Exception.Response
    if (-not $resp) { $script:lcu = $null; Write-Host "League client closed." -ForegroundColor DarkGray }
    return $null
  }
}

function To-Int($v) { $n = 0; if ([int]::TryParse([string]$v, [ref]$n)) { return $n } return 0 }

# Your next champ select action: the one running now, or else the next one coming (for hovering early).
function Get-MyAction($s) {
  $me = [int]$s.localPlayerCellId
  $next = $null
  # While declaring intent (before bans), what you hover is your pick, not your ban.
  $planning = [string]$s.timer.phase -eq 'PLANNING'
  foreach ($grp in @($s.actions)) { foreach ($a in @($grp)) {
    if ($null -eq $a -or [int]$a.actorCellId -ne $me -or $a.completed) { continue }
    if ($planning -and $a.type -ne 'pick') { continue }
    if ($a.isInProgress) { return $a }
    if (-not $next) { $next = $a }
  } }
  return $next
}

function Get-ChampSelect {
  $s = Invoke-Lcu 'GET' '/lol-champ-select/v1/session'
  if (-not $s) { return $null }
  $me = [int]$s.localPlayerCellId
  $mine = @(); $theirs = @(); $hover = @()
  foreach ($grp in @($s.actions)) { foreach ($a in @($grp)) {
    if ($null -eq $a -or $a.type -ne 'ban' -or [int]$a.championId -le 0) { continue }
    if ($a.completed) { if ($a.isAllyAction) { $mine += [int]$a.championId } else { $theirs += [int]$a.championId } }
    elseif ($a.isAllyAction -and $a.isInProgress) { $hover += [int]$a.championId }  # teammates hovering a ban
  } }
  # Ranked reveals enemy bans only when the ban phase ends; the client lists them here.
  foreach ($id in @($s.bans.myTeamBans)) { if ([int]$id -gt 0 -and $mine -notcontains [int]$id) { $mine += [int]$id } }
  foreach ($id in @($s.bans.theirTeamBans)) { if ([int]$id -gt 0 -and $theirs -notcontains [int]$id) { $theirs += [int]$id } }
  $act = Get-MyAction $s
  $action = $null; $choices = @()
  if ($act) {
    $action = [ordered]@{ id = [int]$act.id; type = [string]$act.type; now = [bool]$act.isInProgress; champ = [int]$act.championId }
    $ids = if ($act.type -eq 'ban') { Invoke-Lcu 'GET' '/lol-champ-select/v1/bannable-champion-ids' } else { Invoke-Lcu 'GET' '/lol-champ-select/v1/pickable-champion-ids' }
    $choices = @(@($ids) | Where-Object { $null -ne $_ } | ForEach-Object { [int]$_ })
  }
  return [ordered]@{
    me = $me
    phase = [string]$s.timer.phase
    left = [double]$s.timer.adjustedTimeLeftInPhase
    action = $action
    choices = $choices
    myTeam = @(foreach ($p in @($s.myTeam)) { if ($null -ne $p) { [ordered]@{ cell = [int]$p.cellId; champ = [int]$p.championId; intent = [int]$p.championPickIntent; pos = [string]$p.assignedPosition; s1 = [int]$p.spell1Id; s2 = [int]$p.spell2Id } } })
    theirTeam = @(foreach ($p in @($s.theirTeam)) { if ($null -ne $p) { [ordered]@{ cell = [int]$p.cellId; champ = [int]$p.championId; pos = [string]$p.assignedPosition } } })
    bans = [ordered]@{ mine = $mine; theirs = $theirs; hover = $hover }
    swaps = @(Get-Swaps $s)
  }
}

# Lane swaps, pick order swaps and champion trades offered in this champ select.
$script:swapKinds = [ordered]@{ lane = 'positionSwaps'; order = 'pickOrderSwaps'; trade = 'trades' }
$script:swapPaths = @{ lane = 'position-swaps'; order = 'swaps'; trade = 'trades' }
function Get-Swaps($s) {
  foreach ($kind in $script:swapKinds.Keys) {
    foreach ($w in @($s.($script:swapKinds[$kind]))) {
      if ($null -eq $w -or $null -eq $w.id) { continue }
      [ordered]@{ kind = $kind; id = [int]$w.id; cell = [int]$w.cellId; state = [string]$w.state }
    }
  }
}
function Send-Swap($q) {
  $kind = [string]$q['kind']; $do = [string]$q['do']; $id = To-Int $q['id']
  if (-not $script:swapPaths.ContainsKey($kind) -or @('request','accept','decline','cancel') -notcontains $do) { return 'Unknown swap.' }
  Invoke-Lcu 'POST' "/lol-champ-select/v1/session/$($script:swapPaths[$kind])/$id/$do" | Out-Null
  if (-not $script:lcuOk) { return 'The client refused that swap. It may have expired.' }
  $what = @{ lane = 'Lane swap'; order = 'Pick order swap'; trade = 'Champion trade' }[$kind]
  return @{ request = "$what requested."; accept = "$what accepted."; decline = "$what declined."; cancel = "$what cancelled." }[$do]
}

function Set-Champion([int]$champ, [bool]$lock) {
  $s = Invoke-Lcu 'GET' '/lol-champ-select/v1/session'
  if (-not $s) { return 'Not in champion select.' }
  $act = Get-MyAction $s
  if (-not $act) { return 'Nothing left for you to pick or ban.' }
  Invoke-Lcu 'PATCH' "/lol-champ-select/v1/session/actions/$($act.id)" ('{"championId":' + $champ + '}') | Out-Null
  if (-not $script:lcuOk) { return 'The client refused that champion. It may be taken or banned.' }
  if (-not $lock) { return '' }
  if (-not $act.isInProgress) { return 'Not your turn yet. Your champion is hovered.' }
  Invoke-Lcu 'POST' "/lol-champ-select/v1/session/actions/$($act.id)/complete" | Out-Null
  if (-not $script:lcuOk) { return 'Could not lock in. Try again.' }
  return $(if ($act.type -eq 'ban') { 'Banned.' } else { 'Locked in!' })
}

function Set-Runes($q) {
  $perks = @(([string]$q['perks']).Split(',') | ForEach-Object { To-Int $_ } | Where-Object { $_ -gt 0 })
  if ($perks.Count -ne 9) { return 'That rune page looks incomplete.' }
  $name = ([string]$q['name']); if (-not $name) { $name = 'Lane Lab' }
  if ($name.Length -gt 40) { $name = $name.Substring(0, 40) }
  $body = [ordered]@{ name = $name; primaryStyleId = (To-Int $q['p']); subStyleId = (To-Int $q['s']); selectedPerkIds = $perks; current = $true } | ConvertTo-Json -Compress
  foreach ($pg in @(Invoke-Lcu 'GET' '/lol-perks/v1/pages')) {
    if ($null -ne $pg -and $pg.isDeletable -and ([string]$pg.name).StartsWith('Lane Lab')) { Invoke-Lcu 'DELETE' "/lol-perks/v1/pages/$($pg.id)" | Out-Null }
  }
  Invoke-Lcu 'POST' '/lol-perks/v1/pages' $body | Out-Null
  if (-not $script:lcuOk) {
    # Rune page slots full: replace the page you have selected, as Blitz does.
    $cur = Invoke-Lcu 'GET' '/lol-perks/v1/currentpage'
    if ($cur -and $cur.isDeletable) {
      Invoke-Lcu 'DELETE' "/lol-perks/v1/pages/$($cur.id)" | Out-Null
      Invoke-Lcu 'POST' '/lol-perks/v1/pages' $body | Out-Null
    }
  }
  return $(if ($script:lcuOk) { 'Runes set.' } else { 'Could not save the rune page. Select an editable page in the client and try again.' })
}

function Set-Spells($q) {
  $a = To-Int $q['s1']; $b = To-Int $q['s2']
  if (-not $a -or -not $b) { return 'Pick two spells.' }
  Invoke-Lcu 'PATCH' '/lol-champ-select/v1/session/my-selection' ('{"spell1Id":' + $a + ',"spell2Id":' + $b + '}') | Out-Null
  return $(if ($script:lcuOk) { 'Spells set.' } else { 'Could not set spells.' })
}

function Set-ItemSet($q) {
  try { $new = ([string]$q['set']) | ConvertFrom-Json } catch { return 'That item set looks broken.' }
  $sum = Invoke-Lcu 'GET' '/lol-summoner/v1/current-summoner'
  if (-not $sum) { return 'Could not read your account.' }
  $sid = $sum.summonerId
  $data = Invoke-Lcu 'GET' "/lol-item-sets/v1/item-sets/$sid/sets"
  if (-not $data) { return 'Could not read your item sets.' }
  $keep = @(@($data.itemSets) | Where-Object { $null -ne $_ -and -not ([string]$_.title).StartsWith('Lane Lab') })
  $data.itemSets = @($keep + $new)
  Invoke-Lcu 'PUT' "/lol-item-sets/v1/item-sets/$sid/sets" ($data | ConvertTo-Json -Depth 12 -Compress) | Out-Null
  return $(if ($script:lcuOk) { 'Item set added. Open the shop in game to see it.' } else { 'Could not save the item set.' })
}

function Get-State {
  $phase = Invoke-Lcu 'GET' '/lol-gameflow/v1/gameflow-phase'
  $ready = $null; $queue = $null
  if ($phase -eq 'ReadyCheck') {
    $rc = Invoke-Lcu 'GET' '/lol-matchmaking/v1/ready-check'
    if ($rc) { $ready = [ordered]@{ response = [string]$rc.playerResponse; timer = [double]$rc.timer } }
  }
  if ($phase -eq 'Matchmaking') {
    $q = Invoke-Lcu 'GET' '/lol-matchmaking/v1/search'
    if ($q) { $queue = [ordered]@{ time = [double]$q.timeInQueue; est = [double]$q.estimatedQueueTime } }
  }
  $cs = $null
  if ($phase -eq 'ChampSelect') { $cs = Get-ChampSelect }
  return [ordered]@{
    connected = [bool]$script:lcu; phase = [string]$phase; ready = $ready; queue = $queue; cs = $cs
    auto = [bool]$cfg.autoAccept; notify = [bool]$cfg.notify; ntfyTopic = $cfg.ntfyTopic; site = [string]$cfg.siteUrl; msg = ''
  }
}

function Send-Ntfy {
  try {
    $h = @{ Title = 'Match found!'; Priority = 'urgent'; Tags = 'crossed_swords'; Click = $script:phoneUrl }
    Invoke-RestMethod -Uri ("https://ntfy.sh/" + $cfg.ntfyTopic) -Method Post -Body 'Your League queue popped. Tap to accept.' -Headers $h -TimeoutSec 4 -UseBasicParsing | Out-Null
  } catch { Write-Host "Could not send the phone notification." -ForegroundColor Yellow }
}

$script:handledPop = $false
function Watch-Queue {
  if (-not $cfg.autoAccept -and -not $cfg.notify) { return }
  $phase = Invoke-Lcu 'GET' '/lol-gameflow/v1/gameflow-phase'
  if ($phase -ne 'ReadyCheck') { $script:handledPop = $false; return }
  if ($script:handledPop) { return }
  $rc = Invoke-Lcu 'GET' '/lol-matchmaking/v1/ready-check'
  if (-not $rc -or $rc.playerResponse -ne 'None') { return }
  $script:handledPop = $true
  if ($cfg.autoAccept) {
    Invoke-Lcu 'POST' '/lol-matchmaking/v1/ready-check/accept' | Out-Null
    Write-Host ("{0:HH:mm:ss}  Match found, auto-accepted." -f (Get-Date)) -ForegroundColor Cyan
  } else {
    Write-Host ("{0:HH:mm:ss}  Match found, notification sent." -f (Get-Date)) -ForegroundColor Cyan
    Send-Ntfy
  }
}

$PAGE = @'
<!DOCTYPE html>
<!-- LANE-LAB-BRIDGE-PAGE: the bridge serves the newest copy of this file from your Lane Lab site -->
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>Lane Lab</title>
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
<meta name="apple-mobile-web-app-title" content="Lane Lab">
<meta name="theme-color" content="#091428">
<link rel="apple-touch-icon" href="/icon.png">
<style>
:root{--bg:#010a13;--panel:#091428;--panel2:#0f2036;--line:#1e2d40;--gold:#c8aa6e;--gold2:#f0e6d2;--ink:#e8eef5;--mute:#8a9bb0;--good:#0ac8b9;--bad:#e84057}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
html,body{margin:0;background:var(--bg);color:var(--ink);font:16px/1.45 -apple-system,system-ui,sans-serif}
body{padding:calc(env(safe-area-inset-top,0px) + 16px) 16px calc(env(safe-area-inset-bottom,0px) + 76px);min-height:100vh;max-width:560px;margin:0 auto}
#play[hidden]{display:none}#play{display:flex;flex-direction:column;gap:14px;min-height:calc(100vh - 110px)}
.tabs{position:fixed;left:0;right:0;bottom:0;display:grid;grid-template-columns:1fr 1fr;background:#010a13f2;border-top:1px solid var(--line);padding-bottom:env(safe-area-inset-bottom,0px);z-index:6}
.tabs button{background:none;border:0;border-radius:0;min-height:58px;color:var(--mute);font-size:17px;font-weight:600}
.tabs button[aria-current=page]{color:var(--gold2);box-shadow:inset 0 2px 0 var(--gold)}
#statsView{position:fixed;top:0;left:0;right:0;bottom:calc(58px + env(safe-area-inset-bottom,0px));z-index:4;background:var(--bg)}
#statsView[hidden]{display:none}#statsView iframe{width:100%;height:100%;border:0;display:block}
.swin{background:linear-gradient(180deg,#3a2a0f,#1f1608);border:1px solid var(--gold);border-radius:14px;padding:12px;margin:0 0 12px;text-align:center}
.swin b{display:block;color:var(--gold2);font-size:17px;margin-bottom:10px}.swin div{display:flex;gap:10px;justify-content:center}
.swin button{flex:1;max-width:160px;min-height:50px;font-size:18px}.swin .yes{background:linear-gradient(180deg,#0ac8b9,#067a73);color:#fff;border-color:var(--gold)}
.sb{display:flex;gap:5px;flex-wrap:wrap;margin-top:3px}.sb button{min-height:28px;padding:0 8px;font-size:12px;border-radius:8px;color:var(--gold2)}
.sb button.sent{color:var(--mute);border-style:dashed}
.recs{background:linear-gradient(180deg,#14304f,#0f2036);border:1px solid var(--gold);border-radius:14px;padding:10px 12px;margin-bottom:12px}
.tagl{font:700 12px -apple-system,system-ui;color:var(--gold);letter-spacing:.06em;text-transform:uppercase}
.cp .gm{font-size:10px;color:var(--mute);font-weight:400}.bans .hv{filter:none;opacity:.5;outline:1px dashed var(--gold)}
.rrow{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:8px;margin-top:8px}.rrow .cp img{width:64px;height:64px}.rrow .cp{font-size:13px;color:var(--ink)}
h1{margin:0;font-size:26px;color:var(--gold2);letter-spacing:.01em}
.top{display:flex;justify-content:space-between;align-items:center;gap:10px}
.dot{font-size:13px;color:var(--mute);display:flex;align-items:center;gap:6px}.dot i{width:9px;height:9px;border-radius:50%;background:var(--bad)}.dot.on i{background:var(--good)}
.stage{flex:1;min-height:340px;border:1px solid var(--line);border-radius:20px;background:radial-gradient(120% 80% at 50% 0%,#14304f,#091428 60%);display:flex;flex-direction:column;align-items:center;justify-content:center;gap:16px;padding:24px;text-align:center}
.stage.pop{border-color:var(--gold);box-shadow:0 0 40px #c8aa6e44 inset}
.phase{font-size:15px;color:var(--mute)}
.big{font-size:44px;font-weight:700;color:var(--gold2);line-height:1.05}
.sub{color:var(--mute);font-size:15px}
.ring{width:210px;height:210px;border-radius:50%;border:3px solid var(--gold);display:grid;place-items:center;background:#06101e;box-shadow:0 0 0 8px #091428,0 0 40px #c8aa6e55}
button{font:700 20px -apple-system,system-ui,sans-serif;border-radius:14px;min-height:56px;padding:0 24px;border:1px solid var(--line);background:var(--panel2);color:var(--gold2);cursor:pointer}
button:focus-visible{outline:2px solid var(--gold);outline-offset:3px}
button:disabled{opacity:.45}
.accept{width:190px;height:190px;border-radius:50%;font-size:30px;background:linear-gradient(180deg,#0ac8b9,#067a73);color:#fff;border:3px solid var(--gold)}
.decline{background:none;color:var(--bad);border-color:#e8405766;min-height:48px;font-size:17px}
.ok{color:var(--good)}.ring .big{font-size:34px}
.opts{background:var(--panel);border:1px solid var(--line);border-radius:16px;padding:4px 14px}
.opt{display:flex;justify-content:space-between;align-items:center;gap:12px;padding:12px 0;border-top:1px solid var(--line)}.opt:first-child{border-top:0}
.opt small{display:block;color:var(--mute);font-size:13px}
.sw{position:relative;width:56px;height:34px;flex:none;border-radius:17px;background:var(--line);border:0;padding:0;min-height:0}
.sw::after{content:"";position:absolute;top:3px;left:3px;width:28px;height:28px;border-radius:50%;background:#fff;transition:left .15s}
.sw[aria-checked=true]{background:var(--good)}.sw[aria-checked=true]::after{left:25px}
.err{color:var(--bad);font-size:14px;text-align:center;min-height:20px}
code{color:var(--gold2)}
.stage.cs{display:block;text-align:left;min-height:0;padding:14px;background:var(--panel)}
.cshead{display:flex;justify-content:space-between;align-items:center;gap:10px;margin-bottom:12px}
.cshead b{font-size:19px;color:var(--gold2)}.cshead b.turn{color:var(--good)}
.cshead .t{font:700 26px -apple-system,system-ui;color:var(--gold2);font-variant-numeric:tabular-nums}
.teams{display:grid;grid-template-columns:1fr 1fr;gap:10px}
.tm{display:flex;flex-direction:column;gap:6px}
.pl{display:flex;align-items:center;gap:8px;min-height:44px;font-size:13px;color:var(--mute)}
.pl.en{flex-direction:row-reverse;text-align:right}
.pl img,.pl .ph{width:40px;height:40px;border-radius:50%;border:2px solid var(--line);background:#06101e;flex:none}
.pl.me img,.pl.me .ph{border-color:var(--gold)}.pl.en img{border-color:#e8405788}
.pl img.hov{opacity:.45}.pl b{display:block;color:var(--ink);font-size:14px;font-weight:600}
.pl.me b{color:var(--gold2)}
.bans{display:flex;justify-content:space-between;gap:8px;margin-top:10px;font-size:12px;color:var(--mute)}
.bans span{display:flex;gap:3px;align-items:center;flex-wrap:wrap}
.bans img{width:24px;height:24px;border-radius:4px;filter:grayscale(1);opacity:.75}
.box{border-top:1px solid var(--line);margin-top:14px;padding-top:12px}
.box h3{margin:0 0 8px;font-size:15px;color:var(--gold)}
.srch{width:100%;font:16px -apple-system,system-ui;background:var(--panel2);color:var(--ink);border:1px solid var(--line);border-radius:12px;min-height:44px;padding:0 12px;margin:4px 0 10px}
.cg{display:grid;grid-template-columns:repeat(auto-fill,minmax(62px,1fr));gap:8px;max-height:46vh;overflow:auto;padding:2px}
.cp{background:none;border:0;min-height:0;padding:0;font:500 11px -apple-system,system-ui;color:var(--mute);display:flex;flex-direction:column;align-items:center;gap:3px;border-radius:12px}
.cp img{width:56px;height:56px;border-radius:12px;border:2px solid transparent}
.cp[aria-pressed=true] img{border-color:var(--gold);box-shadow:0 0 14px #c8aa6e88}
.cp[aria-pressed=true]{color:var(--gold2)}.cp .w{font-weight:700}.cp .w.good{color:var(--good)}.cp .w.bad{color:var(--bad)}
.lock{width:100%;margin-top:12px;background:linear-gradient(180deg,#0ac8b9,#067a73);color:#fff;border-color:var(--gold)}
.lock.ban{background:linear-gradient(180deg,#e84057,#8c1d2f)}
.set{display:flex;align-items:center;gap:10px;padding:10px 0;border-top:1px solid var(--line)}.set:first-of-type{border-top:0}
.set .ic{display:flex;gap:3px;align-items:center;flex-wrap:wrap;flex:1;min-width:0}
.set .ic img{width:30px;height:30px;border-radius:7px;background:#06101e}.set .ic img.big{width:38px;height:38px;border-radius:50%}
.set .ic small{display:block;width:100%;color:var(--mute);font-size:12px}
.set button{font-size:15px;min-height:44px;padding:0 14px;flex:none}
.wrline{font-size:14px;color:var(--mute);margin-bottom:6px}.wrline b{font-size:17px}
.good{color:var(--good)}.bad{color:var(--bad)}
.toast{position:fixed;left:50%;bottom:calc(env(safe-area-inset-bottom,0px) + 74px);transform:translateX(-50%);background:var(--panel2);border:1px solid var(--gold);color:var(--gold2);padding:10px 16px;border-radius:12px;font-size:15px;opacity:0;pointer-events:none;transition:opacity .2s;max-width:90vw;text-align:center;z-index:5}
.toast.on{opacity:1}.toast{z-index:7}
@media (prefers-reduced-motion:no-preference){.stage.pop .accept{animation:pulse 1s ease-in-out infinite}@keyframes pulse{50%{transform:scale(1.05)}}}
</style>
</head>
<body>
<div id="play">
<div class="top"><h1>Lane Lab</h1><div class="dot" id="dot"><i></i><span id="conn">Connecting…</span></div></div>
<div class="stage" id="stage"></div>
<div class="err" id="err"></div>
<div class="toast" id="toast" role="status" aria-live="polite"></div>
<div class="opts">
  <div class="opt"><div>Auto-accept<small>Your PC accepts every match by itself</small></div><button class="sw" id="auto" role="switch" aria-checked="false" aria-label="Auto-accept"></button></div>
  <div class="opt"><div>Auto runes and spells<small>When you lock in, the recommended runes and spells are set for you</small></div><button class="sw" id="autoset" role="switch" aria-checked="true" aria-label="Auto runes and spells"></button></div>
  <div class="opt"><div>Sound on this phone<small>Plays a chime when a match is found or it's your turn, while this page is open</small></div><button class="sw" id="sound" role="switch" aria-checked="false" aria-label="Sound"></button></div>
  <div class="opt"><div>Phone notification<small id="ntfyTxt">Alerts you through the free ntfy app, even when your phone is locked</small></div><button class="sw" id="notify" role="switch" aria-checked="false" aria-label="Phone notification"></button></div>
</div>
</div>
<div id="statsView" hidden><iframe id="statsFrame" title="Lane Lab stats"></iframe></div>
<nav class="tabs"><button id="tPlay" aria-current="page">Play</button><button id="tStats">Stats</button></nav>
<script>
{
const K = new URLSearchParams(location.search).get('k') || '';
const $ = id => document.getElementById(id);
const esc = s => String(s).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const mmss = s => { s = Math.max(0, Math.round(s || 0)); return Math.floor(s/60) + ':' + String(s%60).padStart(2,'0'); };
let S = null, busy = false, lastPhase = '', ctx = null;
let soundOn = false; try { soundOn = localStorage.getItem('llq_sound') === '1'; } catch {}
let autoSet = true; try { autoSet = localStorage.getItem('llq_autoset') !== '0'; } catch {}
let autoDone = 0, mctx = { role: '', me: 0, en: 0 };

async function api(path, method = 'GET', extra = ''){
  const r = await fetch(`${path}?k=${encodeURIComponent(K)}${extra}`, { method, cache:'no-store' });
  if (r.status === 403) throw new Error('This link is missing its key. Open the full link shown in the bridge window on your PC.');
  if (!r.ok) throw new Error('PC bridge error ' + r.status);
  return r.json();
}
function chime(){
  if (!soundOn || !ctx) return;
  const t = ctx.currentTime;
  [660, 880, 1320].forEach((f, i) => { const o = ctx.createOscillator(), g = ctx.createGain(); o.frequency.value = f; o.connect(g); g.connect(ctx.destination);
    g.gain.setValueAtTime(0.0001, t + i*.18); g.gain.exponentialRampToValueAtTime(.4, t + i*.18 + .02); g.gain.exponentialRampToValueAtTime(.0001, t + i*.18 + .35); o.start(t + i*.18); o.stop(t + i*.18 + .4); });
}
let lastHtml = '';
function setStage(html, pop){
  const st = $('stage'); st.classList.toggle('pop', !!pop); st.classList.remove('cs');
  if (html !== lastHtml) { st.innerHTML = html; lastHtml = html; }
}
function draw(){
  $('dot').classList.toggle('on', !!(S && S.connected));
  $('conn').textContent = !S ? 'PC not reachable' : S.connected ? 'League connected' : 'League closed';
  $('auto').setAttribute('aria-checked', !!(S && S.auto));
  $('sound').setAttribute('aria-checked', soundOn);
  $('autoset').setAttribute('aria-checked', autoSet);
  $('notify').setAttribute('aria-checked', !!(S && S.notify));
  if (S && S.ntfyTopic) $('ntfyTxt').innerHTML = `In the ntfy app, subscribe to <code>${esc(S.ntfyTopic)}</code>`;
  if (!S) { setStage(`<div class="big">Can't reach your PC</div><div class="sub">Make sure the bridge window is open on your PC and your phone is on the same Wi-Fi.</div>`); return; }
  if (!S.connected) { setStage(`<div class="big">League isn't open</div><div class="sub">Start the League client on your PC. This page connects by itself.</div>`); return; }
  const p = S.phase || 'None';
  if (S.site) loadData(S.site);
  if (p === 'ChampSelect' && S.cs) { drawCS(S.cs); return; }
  if ($('stage').classList.contains('cs')) { csKey = ''; csGridKey = ''; wasTurn = false; autoDone = 0; mctx = { role: '', me: 0, en: 0 }; }
  if (p === 'ReadyCheck') {
    const left = Math.max(0, 12 - (S.ready && S.ready.timer || 0));
    const resp = S.ready && S.ready.response;
    if (resp === 'Accepted') { setStage(`<div class="ring"><div><div class="big ok">Accepted</div><div class="sub">waiting for the others</div></div></div>`); return; }
    if (resp === 'Declined') { setStage(`<div class="big">Declined</div>`); return; }
    setStage(`<div class="phase">Match found · <span id="left"></span></div><button class="accept" data-a="accept">ACCEPT</button><button class="decline" data-a="decline">Decline</button>`, true);
    $('left').textContent = Math.ceil(left) + 's';
    return;
  }
  if (p === 'Matchmaking') {
    const q = S.queue || {};
    setStage(`<div class="phase">In queue</div><div class="ring"><div><div class="big" id="qt"></div><div class="sub">estimated <span id="qe"></span></div></div></div><button data-a="cancel">Leave queue</button>`);
    $('qt').textContent = mmss(q.time); $('qe').textContent = mmss(q.est);
    return;
  }
  const label = { None:'Home screen', Lobby:'In lobby', ChampSelect:'Champion select', GameStart:'Loading in', InProgress:'In game', WaitingForStats:'Game over', PreEndOfGame:'Game over', EndOfGame:'Game over', Reconnect:'Reconnect needed' }[p] || p;
  setStage(`<div class="phase">${esc(label)}</div>` + (p === 'Lobby'
    ? `<div class="big">Ready to queue</div><button data-a="queue">Find match</button>`
    : p === 'None' ? `<div class="big">Not in a lobby</div><div class="sub">Create a lobby on your PC, then you can queue from here.</div>`
    : `<div class="big">${esc(label)}</div>`));
}
// ---------- Champion select ----------
const DD = 'https://ddragon.leagueoflegends.com';
const POS = { top:'TOP', jungle:'JUNGLE', middle:'MIDDLE', bottom:'BOTTOM', utility:'UTILITY' };
const POSN = { TOP:'Top', JUNGLE:'Jungle', MIDDLE:'Mid', BOTTOM:'Bot', UTILITY:'Support' };
let CH = {}, SP = {}, PK = {}, IT = {}, DATA = null, TOTAL = 0, ddLoading = null, statsFrom = '';
const arr = x => Array.isArray(x) ? x : x == null ? [] : [x];
const score = v => (v[1] + 10) / (v[0] + 20);
const pct = v => (100 * v[1] / v[0]).toFixed(1) + '%';
const tone = v => { const p = 100 * v[1] / v[0]; return p >= 51.5 ? 'good' : p <= 48.5 ? 'bad' : ''; };
const tonep = p => p >= 0.515 ? 'good' : p <= 0.485 ? 'bad' : '';
const pctp = p => (100 * p).toFixed(1) + '%';
// Small samples lie. A matchup's estimate starts from what the two champions' overall strength predicts
// and moves toward the matchup's own result as games pile up (40 games = halfway).
const KM = 40, KC = 100;
function strength(id, role){ const s = DATA && DATA[id] && DATA[id][role]; return s ? (s.w + KC * 0.5) / (s.g + KC) : 0.5; }
// Only real picks for a lane get recommended: at least 0.5% pick rate there, and at least 10% of
// the champion's games played in that lane (so mid Annie one-tricks don't make Annie a "top" pick).
function eligible(id, role){
  const r = DATA && DATA[id], s = r && r[role]; if (!s || !TOTAL) return false;
  const all = Object.values(r).reduce((n, x) => n + x.g, 0);
  return s.g / TOTAL >= 0.005 && s.g / all >= 0.10;
}
// How champion c does against the rest of the enemy team (not the lane opponent): change vs its usual winrate.
function teamDelta(c, role, enemies){
  const s = DATA && DATA[c] && DATA[c][role]; if (!s || !s.team) return { d: 0, g: 0, n: 0 };
  const base = strength(c, role); let d = 0, g = 0, n = 0;
  for (const e of enemies) { const v = s.team[e]; if (!v) continue; d += (v[1] + 60 * base) / (v[0] + 60) - base; g += v[0]; n++; }
  return { d, g, n };
}
function matchup(a, b, role){
  const s = DATA && DATA[a] && DATA[a][role], v = (s && s.vs && s.vs[b]) || [0, 0];
  const p0 = Math.min(0.62, Math.max(0.38, 0.5 + (strength(a, role) - 0.5) - (strength(b, role) - 0.5)));
  return { p: (v[1] + KM * p0) / (v[0] + KM), g: v[0] };
}
function ranked(obj, base){ // same rule as the Lane Lab app: popular enough, then best winrate
  const all = Object.entries(obj || {}); const minG = Math.max(8, 0.08 * (base || 0));
  return all.filter(([,v]) => v[0] >= minG).sort((a,b) => score(b[1]) - score(a[1])).concat(all.filter(([,v]) => v[0] < minG).sort((a,b) => b[1][0] - a[1][0]));
}
async function getJ(u){ const r = await fetch(u); if (!r.ok) throw new Error(r.status); return r.json(); }
function loadData(site){
  if (!ddLoading) ddLoading = (async () => {
    try {
      const v = (await getJ(DD + '/api/versions.json'))[0];
      const [c, s, r, it] = await Promise.all(['champion','summoner','runesReforged','item'].map(n => getJ(`${DD}/cdn/${v}/data/en_US/${n}.json`)));
      for (const x of Object.values(c.data)) CH[x.key] = { name: x.name, img: `${DD}/cdn/${v}/img/champion/${x.image.full}` };
      for (const x of Object.values(s.data)) SP[x.key] = { name: x.name, img: `${DD}/cdn/${v}/img/spell/${x.image.full}` };
      for (const t of r) { PK[t.id] = { name: t.name, img: `${DD}/cdn/img/${t.icon}` }; for (const sl of t.slots) for (const p of sl.runes) PK[p.id] = { name: p.name, img: `${DD}/cdn/img/${p.icon}` }; }
      for (const [id, x] of Object.entries(it.data)) IT[id] = { name: x.name, img: `${DD}/cdn/${v}/img/item/${x.image.full}` };
    } catch {}
    csKey = ''; draw();
  })();
  if (site && site !== statsFrom) {
    statsFrom = site;
    getJ(site.replace(/\/?$/, '/') + 'data/stats.json?t=' + Date.now()).then(st => {
      const ps = Object.keys(st.patches).sort((a,b) => { const [a1,a2]=a.split('.').map(Number),[b1,b2]=b.split('.').map(Number); return b1-a1||b2-a2; });
      const use = ps.length > 1 && st.patches[ps[0]].games < 1500 ? ps.slice(0,2) : ps.slice(0,1);
      DATA = {}; TOTAL = use.reduce((n, p) => n + st.patches[p].games, 0);
      for (const p of use) for (const [cid, roles] of Object.entries(st.patches[p].champs)) for (const [role, s] of Object.entries(roles)) {
        const t = ((DATA[cid] ||= {})[role] ||= { g:0, w:0, bg:0 });
        t.g += s.g; t.w += s.w; t.bg += s.bg || 0;
        for (const k of ['runes','spells','vs','team','start','core','boots','items']) for (const [x, v] of Object.entries(s[k] || {})) { const e = ((t[k] ||= {})[x] ||= [0,0]); e[0] += v[0]; e[1] += v[1]; }
      }
      csKey = ''; draw();
    }).catch(() => { DATA = null; });
  }
}
const img = (src, cls='', alt='') => src ? `<img class="${cls}" src="${src}" alt="${esc(alt)}">` : `<span class="ph"></span>`;
function mainRole(cid){ const r = DATA && DATA[cid]; if (!r) return null; let best = null; for (const [k, s] of Object.entries(r)) if (!best || s.g > r[best].g) best = k; return best; }

let csKey = '', csGridKey = '', sel = null, query = '', wasTurn = false, incKey = '', lastActId = null;
function myRole(cs){
  const me = arr(cs.myTeam).find(p => p.cell === cs.me);
  const r = me && POS[me.pos];
  if (r) { try { localStorage.setItem('llq_role', r); } catch {} return r; }
  try { return localStorage.getItem('llq_role') || 'MIDDLE'; } catch { return 'MIDDLE'; }
}
function laner(cs, role){ // enemy champion that usually plays your lane
  for (const p of arr(cs.theirTeam)) { if (p.champ && (POS[p.pos] === role || (!p.pos && mainRole(p.champ) === role))) return p.champ; }
  return 0;
}
function drawCS(cs){
  const st = $('stage');
  if (!st.classList.contains('cs')) { st.classList.add('cs'); st.classList.remove('pop'); lastHtml = '__cs__';
    st.innerHTML = `<div class="cshead"><b id="csPh"></b><span class="t" id="csT"></span></div><div id="csSw"></div><div class="teams"><div class="tm" id="csMine"></div><div class="tm" id="csTheirs"></div></div><div class="bans" id="csBans"></div><div id="csAct"></div><div id="csSet"></div>`;
    sel = null; query = ''; csGridKey = ''; }
  const role = myRole(cs), act = cs.action, opp = laner(cs, role);
  const me = arr(cs.myTeam).find(p => p.cell === cs.me) || {};
  const turn = !!(act && act.now);
  if (turn && !wasTurn) chime();
  wasTurn = turn;
  $('csPh').className = turn ? 'turn' : '';
  $('csPh').textContent = cs.phase === 'PLANNING' ? 'Declare your champion' : cs.phase === 'FINALIZATION' ? 'Final seconds: set runes' : cs.phase === 'GAME_STARTING' ? 'Game starting' : turn ? (act.type === 'ban' ? 'Your turn to ban!' : 'Your turn to pick!') : 'Waiting for others';
  $('csT').textContent = Math.max(0, Math.ceil((cs.left || 0) / 1000));
  const row = (p, en) => { const id = p.champ || p.intent || 0, c = CH[id];
    return `<div class="pl${en ? ' en' : ''}${p.cell === cs.me && !en ? ' me' : ''}">${img(c && c.img, p.champ ? '' : 'hov', c ? c.name : '')}<div><b>${p.cell === cs.me && !en ? 'You' : c ? esc(c.name) : '—'}</b>${esc(POSN[POS[p.pos]] || '')}${!en && p.champ && c && p.cell === cs.me ? ' · ' + esc(c.name) : ''}</div></div>`; };
  // swaps: an incoming request gets a big banner, teammates get small request buttons
  const sw = arr(cs.swaps), byCell = c => arr(cs.myTeam).find(p => p.cell === c) || {};
  const KIND = { lane: 'swap lanes', order: 'swap pick order', trade: 'trade champions' };
  const inc = sw.find(w => w.state === 'RECEIVED');
  if (inc && incKey !== inc.kind + inc.id) chime();
  incKey = inc ? inc.kind + inc.id : '';
  setIf('csSw', inc ? (() => { const p = byCell(inc.cell), c = CH[p.champ || p.intent];
    const what = inc.kind === 'lane' ? `swap lanes: you get ${POSN[POS[p.pos]] || 'their lane'}` : inc.kind === 'trade' ? `trade: you get ${c ? c.name : 'their champion'}` : 'swap pick order';
    return `<div class="swin"><b>${esc(c ? c.name : POSN[POS[p.pos]] || 'A teammate')} wants to ${esc(what)}</b><div><button class="yes" data-sw="${inc.kind}" data-id="${inc.id}" data-do="accept">Accept</button><button data-sw="${inc.kind}" data-id="${inc.id}" data-do="decline">Decline</button></div></div>`; })() : '');
  const swBtns = cell => sw.filter(w => w.cell === cell && (w.state === 'AVAILABLE' || w.state === 'SENT')).map(w => w.state === 'SENT'
    ? `<button class="sent" data-sw="${w.kind}" data-id="${w.id}" data-do="cancel" aria-label="Cancel your swap request">Asked ✕</button>`
    : `<button data-sw="${w.kind}" data-id="${w.id}" data-do="request" aria-label="${w.kind === 'lane' ? 'Ask to swap lanes' : w.kind === 'order' ? 'Ask to swap pick order' : 'Ask to trade champions'}">⇄ ${w.kind === 'lane' ? 'Lane' : w.kind === 'order' ? 'Order' : 'Trade'}</button>`).join('');
  const mineRows = arr(cs.myTeam).map(p => { const r = row(p, false), b = p.cell !== cs.me ? swBtns(p.cell) : ''; return b ? r.replace(/<\/div><\/div>$/, `<div class="sb">${b}</div></div></div>`) : r; });
  setIf('csMine', mineRows.join(''));
  setIf('csTheirs', arr(cs.theirTeam).map(p => row(p, true)).join(''));
  const bi = ids => arr(ids).map(id => CH[id] ? `<img src="${CH[id].img}" alt="${esc(CH[id].name)}">` : '').join('');
  const B = cs.bans || {}, hv = arr(B.hover).map(id => CH[id] ? `<img class="hv" src="${CH[id].img}" alt="${esc(CH[id].name)} (hovered)">` : '').join('');
  setIf('csBans', (arr(B.mine).length || arr(B.theirs).length || hv) ? `<span>Your bans ${bi(B.mine)}${hv}</span><span>${arr(B.theirs).length ? bi(B.theirs) + ' Their bans' : cs.phase === 'BAN_PICK' && !arr(B.theirs).length ? 'Their bans show after the ban phase' : ''}</span>` : (cs.phase === 'BAN_PICK' ? '<span>No bans yet</span>' : ''));
  // choose / lock
  if (act && arr(cs.choices).length) {
    const choices = arr(cs.choices).filter(id => CH[id]);
    if (act.id !== lastActId) { sel = null; lastActId = act.id; } // new turn (ban -> pick): start fresh
    if (sel && !choices.includes(sel)) sel = null;
    const isBan = act.type === 'ban';
    const gk = [act.type, act.now, choices.join(','), query, sel, role, opp, !!DATA, Object.keys(CH).length, arr(cs.theirTeam).map(p => p.champ).join(','), me.intent, me.champ].join('|');
    if (gk !== csGridKey) { csGridKey = gk;
      if (!$('csGrid')) $('csAct').innerHTML = `<div class="box"><div id="csRec"></div><h3 id="csH"></h3><input class="srch" id="csQ" type="search" placeholder="Search champions" autocomplete="off"><div class="cg" id="csGrid"></div><button class="lock" id="csLock"></button></div>`, $('csQ').value = query;
      const myPick = me.champ || me.intent || 0, myName = CH[myPick] ? CH[myPick].name : '';
      const enemies = arr(cs.theirTeam).map(p => p.champ).filter(x => x && x !== opp);
      // Each champion's expected winrate in this situation (null = not enough data).
      const ev = id => {
        if (!DATA || !DATA[id] || !DATA[id][role] || !eligible(id, role)) return null;
        const s = DATA[id][role];
        if (isBan && myPick && DATA[myPick] && DATA[myPick][role] && id !== myPick) { const m = matchup(myPick, id, role); if (m.g >= 5) return { p: 1 - m.p, g: m.g, note: 'beats ' + myName, threat: 1 }; }
        if (!isBan) { // lane matchup + the rest of their team
          const m = opp ? matchup(id, opp, role) : null, lane = m && m.g >= 3;
          const td = teamDelta(id, role, enemies);
          if (!lane && s.g < 20) return null;
          const p = Math.min(0.75, Math.max(0.25, (lane ? m.p : strength(id, role)) + td.d));
          const sign = x => (x >= 0 ? '+' : '') + (100 * x).toFixed(1) + '%';
          return { p, g: lane ? m.g : s.g, note: lane ? 'vs ' + (CH[opp] ? CH[opp].name : '') + (td.n ? ' · team ' + sign(td.d) : '') : td.n ? 'team ' + sign(td.d) : 'in ' + POSN[role] };
        }
        return s.g >= 20 ? { p: strength(id, role), g: s.g, note: 'in ' + POSN[role] } : null;
      };
      const key = id => { const x = ev(id); return x ? (x.threat ? 1 : 0) + x.p : -1; };
      let list = choices.filter(id => CH[id].name.toLowerCase().includes(query.toLowerCase()));
      list.sort((a,b) => key(b) - key(a) || CH[a].name.localeCompare(CH[b].name));
      const top = choices.filter(id => ev(id)).sort((a,b) => key(b) - key(a)).slice(0, 3);
      $('csRec').innerHTML = top.length ? `<div class="recs"><div class="tagl">${isBan ? (myName ? 'Suggested bans for ' + esc(myName) : 'Suggested bans') : 'Recommended for you'}</div><div class="rrow">${top.map(id => { const x = ev(id); return `<button class="cp" data-c="${id}" aria-pressed="${id === sel}">${img(CH[id].img, '', '')}${esc(CH[id].name)}<span class="w ${isBan ? (x.threat ? 'bad' : '') : tonep(x.p)}">${pctp(x.p)} ${esc(x.note)}</span><span class="gm">${x.g} games${x.g < 30 ? ' · few' : ''}</span></button>`; }).join('')}</div></div>` : (DATA ? '' : '<div class="sub">Loading Lane Lab data…</div>');
      $('csH').textContent = isBan ? (myName ? `All champions, biggest threats to ${myName} first` : `All champions, strongest ${POSN[role]} first`) : opp && CH[opp] ? `All champions, best into ${CH[opp].name}${arr(cs.theirTeam).filter(p => p.champ && p.champ !== opp).length ? ' and their team' : ''} first` : `All champions, strongest ${POSN[role]} first`;
      $('csGrid').innerHTML = list.map(id => { const x = ev(id); return `<button class="cp" data-c="${id}" aria-pressed="${id === sel}">${img(CH[id].img, '', '')}${esc(CH[id].name)}${x ? `<span class="w ${isBan ? '' : tonep(x.p)}">${pctp(x.p)}</span>` : ''}</button>`; }).join('') || '<div class="sub">No champions match.</div>';
      const L = $('csLock'); L.classList.toggle('ban', isBan);
      L.textContent = sel ? (act.now ? (isBan ? 'Ban ' : 'Lock in ') + CH[sel].name : 'Hovering ' + CH[sel].name + ' · wait for your turn') : (isBan ? 'Choose a champion to ban' : 'Choose your champion');
      L.disabled = !sel || !act.now;
    }
  } else if ($('csGrid') || $('csAct').innerHTML) { $('csAct').innerHTML = ''; csGridKey = ''; }
  // runes, spells, build for your champion
  const champ = me.champ || (act && act.type === 'pick' ? sel : 0) || me.intent || 0;
  const s = champ && DATA && DATA[champ] && DATA[champ][role];
  const foes = arr(cs.theirTeam).map(p => p.champ).filter(x => x && x !== opp);
  const sk = [champ, role, opp, !!s, Object.keys(PK).length, me.s1, me.s2, foes.join(',')].join('|');
  if (sk !== csKey) { csKey = sk; $('csSet').innerHTML = champ && CH[champ] ? setupHtml(champ, role, opp, s, me, foes) : ''; }
  mctx = { role, me: champ || 0, en: opp || 0 };
  if (autoSet && me.champ && autoDone !== me.champ && REC.champ == me.champ && (REC.runes || REC.spells)) { autoDone = me.champ; setTimeout(doAuto, 0); }
}
async function doAuto(){
  const done = [];
  if (REC.runes) { await act('/api/runes', `&p=${REC.runes.p}&s=${REC.runes.s}&perks=${REC.runes.perks}&name=${encodeURIComponent('Lane Lab ' + REC.name)}`, true); if (S && S.msg === 'Runes set.') done.push('runes'); }
  if (REC.spells) { await act('/api/spells', `&s1=${REC.spells[0]}&s2=${REC.spells[1]}`, true); if (S && S.msg === 'Spells set.') done.push('spells'); }
  toast(done.length ? `Recommended ${done.join(' and ')} set for ${REC.name}` : 'Could not set runes automatically. Tap Set runes.');
}
function setIf(id, html){ const e = $(id); if (e && e.__h !== html) { e.innerHTML = html; e.__h = html; } }
let REC = {};
function setupHtml(champ, role, opp, s, me, foes){
  const name = CH[champ].name;
  if (!s) return `<div class="box"><h3>${esc(name)} ${esc(POSN[role])}</h3><div class="sub">${DATA ? 'No Lane Lab data for this champion in this lane yet.' : 'Loading Lane Lab data…'}</div></div>`;
  let h = `<div class="box"><h3>${esc(name)} ${esc(POSN[role])}</h3>`;
  const m = opp ? matchup(champ, opp, role) : null;
  h += `<div class="wrline">${m && m.g >= 3 ? `vs ${esc(CH[opp]?.name || '')}: <b class="${tonep(m.p)}">${pctp(m.p)}</b> expected · ${m.g} games${m.g < 30 ? ' (few, so partly estimated)' : ''}` : `Winrate: <b class="${tone([s.g,s.w])}">${pct([s.g,s.w])}</b> over ${s.g} games`}</div>`;
  const td = teamDelta(champ, role, foes || []);
  if (td.n) h += `<div class="wrline">Against the rest of their team: <b class="${td.d >= 0.005 ? 'good' : td.d <= -0.005 ? 'bad' : ''}">${td.d >= 0 ? '+' : ''}${(100 * td.d).toFixed(1)}%</b> <span style="font-size:12px">(${td.n} champion${td.n > 1 ? 's' : ''}, ${td.g} games)</span></div>`;
  REC = { champ, name, role };
  const rp = ranked(s.runes, s.g)[0];
  if (rp) { const [ps, pri, ss, sub, sh] = rp[0].split('-'); const p = pri.split('.');
    REC.runes = { p: ps, s: ss, perks: [...p, ...sub.split('.'), ...sh.split('.')].join(',') };
    h += `<div class="set"><div class="ic">${img(PK[p[0]]?.img, 'big', PK[p[0]]?.name)}${p.slice(1).concat(sub.split('.')).map(x => img(PK[x]?.img, '', PK[x]?.name)).join('')}<small><span class="tagl">Recommended runes</span> ${esc(PK[p[0]]?.name || '')} · ${pct(rp[1])} · ${Math.round(100*rp[1][0]/s.g)}% pick</small></div><button data-cs="runes">Set runes</button></div>`; }
  const sp = ranked(s.spells, s.g)[0];
  if (sp) { let [a, b] = sp[0].split('.').map(Number);
    if (a === 4 || b === 4) { const other = a === 4 ? b : a; [a, b] = me.s2 === 4 ? [other, 4] : [4, other]; } // keep Flash on the key you use
    else if (me.s2 === a || me.s1 === b) [a, b] = [b, a];
    REC.spells = [a, b];
    h += `<div class="set"><div class="ic">${img(SP[a]?.img, '', SP[a]?.name)}${img(SP[b]?.img, '', SP[b]?.name)}<small><span class="tagl">Recommended spells</span> ${esc((SP[a]?.name || '') + ' + ' + (SP[b]?.name || ''))} · ${pct(sp[1])}</small></div><button data-cs="spells">Set spells</button></div>`; }
  if (s.bg) { const b = s.bg, core = ranked(s.core, b)[0], start = ranked(s.start, b)[0], boots = ranked(s.boots, b)[0];
    const late = ranked(s.items, b).map(e => e[0]).filter(x => !(core ? core[0].split('.') : []).includes(x)).slice(0, 6);
    if (core) { REC.build = { core: core[0].split('.'), start: start ? start[0].split('.') : [], boots: boots ? [boots[0]] : [], late, wr: pct(core[1]) };
      h += `<div class="set"><div class="ic">${(start ? start[0].split('.') : []).filter((x,i,a) => a.indexOf(x) === i).map(x => img(IT[x]?.img, '', IT[x]?.name)).join('')}<span class="sub" style="margin:0 4px">›</span>${core[0].split('.').concat(boots ? [boots[0]] : []).map(x => img(IT[x]?.img, '', IT[x]?.name)).join('')}<small><span class="tagl">Recommended build</span> ${pct(core[1])} · adds a shop page</small></div><button data-cs="itemset">Set build</button></div>`; }
  }
  return h + '</div>';
}
function itemSet(){
  const B = REC.build, block = (type, ids) => { const c = new Map(); ids.forEach(x => c.set(String(x), (c.get(String(x)) || 0) + 1)); return { type, items: [...c].map(([id, count]) => ({ id, count })) }; }; // Map keeps buy order
  const blocks = [block('Starting items', B.start), block('Boots', B.boots), block(`Core build (${B.wr} winrate)`, B.core), block('Later items', B.late)].filter(x => x.items.length);
  return { title: `Lane Lab ${REC.name} ${POSN[REC.role]}`.slice(0, 60), associatedChampions: [Number(REC.champ)], associatedMaps: [11], blocks, map: 'any', mode: 'any', preferredItemSlots: [], sortrank: 0, startedFrom: 'blank', type: 'custom', uid: 'lanelab-' + REC.champ + '-' + Date.now() };
}
function toast(msg){ if (!msg) return; const t = $('toast'); t.textContent = msg; t.classList.add('on'); clearTimeout(toast.h); toast.h = setTimeout(() => t.classList.remove('on'), 2600); }
$('stage').addEventListener('input', e => { if (e.target.id === 'csQ') { query = e.target.value; draw(); } });
$('stage').addEventListener('click', e => {
  const c = e.target.closest('.cp'); if (c) { sel = Number(c.dataset.c); csGridKey = ''; draw(); act('/api/hover', '&champ=' + sel); return; }
  if (e.target.id === 'csLock' && sel) { e.target.disabled = true; act('/api/lock', '&champ=' + sel); return; }
  const w = e.target.closest('button[data-sw]');
  if (w) { w.disabled = true; act('/api/swap', `&kind=${w.dataset.sw}&id=${w.dataset.id}&do=${w.dataset.do}`); return; }
  const b = e.target.closest('button[data-cs]'); if (!b) return;
  const k = b.dataset.cs;
  if (k === 'runes' && REC.runes) act('/api/runes', `&p=${REC.runes.p}&s=${REC.runes.s}&perks=${REC.runes.perks}&name=${encodeURIComponent('Lane Lab ' + REC.name)}`);
  if (k === 'spells' && REC.spells) act('/api/spells', `&s1=${REC.spells[0]}&s2=${REC.spells[1]}`);
  if (k === 'itemset' && REC.build) act('/api/itemset', '&set=' + encodeURIComponent(JSON.stringify(itemSet())));
});

async function poll(){
  if (document.hidden || busy) return;
  try { S = await api('/api/state'); $('err').textContent = ''; }
  catch (e) { S = null; if (e.message.includes('key')) $('err').textContent = e.message; }
  if (S && S.phase === 'ReadyCheck' && lastPhase !== 'ReadyCheck' && !(S.ready && S.ready.response === 'Accepted')) chime();
  lastPhase = S ? S.phase : '';
  draw();
}
async function act(path, extra, quiet){
  busy = true; $('err').textContent = '';
  try { S = await api(path, 'POST', extra || ''); if (!S.cs) lastHtml = ''; csGridKey = ''; csKey = ''; draw(); if (S.msg && !quiet) toast(S.msg); }
  catch (e) { $('err').textContent = e.message; lastHtml = ''; draw(); }
  busy = false;
}
$('stage').addEventListener('click', e => { const b = e.target.closest('button[data-a]'); if (b) { b.disabled = true; act('/api/' + b.dataset.a); } });
$('auto').onclick = () => act('/api/auto', '&on=' + (S && S.auto ? 0 : 1));
$('notify').onclick = () => act('/api/notify', '&on=' + (S && S.notify ? 0 : 1));
$('autoset').onclick = () => { autoSet = !autoSet; try { localStorage.setItem('llq_autoset', autoSet ? '1' : '0'); } catch {} draw(); };
// Stats tab: the full Lane Lab site, opened on your current matchup
function siteUrl(){ let s = S && S.site; try { if (s) localStorage.setItem('llq_site', s); else s = localStorage.getItem('llq_site'); } catch {} return s || ''; }
function showTab(stats){
  $('statsView').hidden = !stats; $('play').hidden = stats;
  if (stats) { $('tPlay').removeAttribute('aria-current'); $('tStats').setAttribute('aria-current', 'page'); } else { $('tStats').removeAttribute('aria-current'); $('tPlay').setAttribute('aria-current', 'page'); }
  if (!stats) return;
  const s = siteUrl();
  if (!s) { $('statsFrame').srcdoc = '<p style="font:16px system-ui;color:#8a9bb0;padding:20px">Open this page once while the bridge is running so it learns your Lane Lab address.</p>'; return; }
  const q = new URLSearchParams({ embed: '1' });
  if (mctx.role) q.set('role', mctx.role); if (mctx.me) q.set('me', mctx.me); if (mctx.en) q.set('en', mctx.en);
  const url = s.replace(/\/?$/, '/') + '?' + q;
  if ($('statsFrame').dataset.u !== url) { $('statsFrame').removeAttribute('srcdoc'); $('statsFrame').src = url; $('statsFrame').dataset.u = url; }
}
$('tPlay').onclick = () => showTab(false);
$('tStats').onclick = () => showTab(true);
$('sound').onclick = () => {
  soundOn = !soundOn; try { localStorage.setItem('llq_sound', soundOn ? '1' : '0'); } catch {}
  if (soundOn) { try { ctx = ctx || new (window.AudioContext || window.webkitAudioContext)(); ctx.resume(); chime(); } catch {} }
  draw();
};
document.addEventListener('click', () => { if (soundOn && !ctx) { try { ctx = new (window.AudioContext || window.webkitAudioContext)(); } catch {} } }, { once:true });
document.addEventListener('visibilitychange', poll);
draw(); poll(); setInterval(poll, 1000);
}
</script>
</body>
</html>
'@
$ICON = [Convert]::FromBase64String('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')

# The phone page updates itself: the newest version is loaded from your Lane Lab site
# (checked at most every 10 minutes). If the site can't be reached, the copy above is used.
$script:pageCache = $null; $script:pageAt = [datetime]::MinValue
function Get-Page {
  if ($cfg.siteUrl -and ((Get-Date) - $script:pageAt).TotalMinutes -ge 10) {
    $script:pageAt = Get-Date
    try {
      $u = ([string]$cfg.siteUrl).TrimEnd('/') + '/bridge/page.html?t=' + [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
      $r = Invoke-WebRequest -UseBasicParsing -TimeoutSec 5 -Uri $u
      $text = [Text.Encoding]::UTF8.GetString($r.RawContentStream.ToArray())
      if ($text.Contains('LANE-LAB-BRIDGE-PAGE')) { $script:pageCache = $text }
    } catch { }
  }
  if ($script:pageCache) { return $script:pageCache }
  return $PAGE
}

function Write-Http($stream, [string]$status, [string]$type, [byte[]]$body) {
  $head = "HTTP/1.1 $status`r`nContent-Type: $type`r`nContent-Length: $($body.Length)`r`nCache-Control: no-store`r`nConnection: close`r`n`r`n"
  $hb = [Text.Encoding]::ASCII.GetBytes($head)
  $stream.Write($hb, 0, $hb.Length)
  if ($body.Length) { $stream.Write($body, 0, $body.Length) }
  $stream.Flush()
}
function Write-Json($stream, $obj) {
  Write-Http $stream '200 OK' 'application/json; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes(($obj | ConvertTo-Json -Depth 8 -Compress)))
}

function Handle-Client($client) {
  try {
    $client.ReceiveTimeout = 1500
    $stream = $client.GetStream()
    $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::ASCII)
    $line = $reader.ReadLine()
    if ([string]::IsNullOrEmpty($line)) { return }
    while ($true) { $h = $reader.ReadLine(); if ([string]::IsNullOrEmpty($h)) { break } }
    $bits = $line.Split(' ')
    if ($bits.Count -lt 2) { return }
    $method = $bits[0]; $target = $bits[1]
    $path = $target.Split('?')[0]
    $q = @{}
    if ($target.Contains('?')) {
      foreach ($kv in $target.Substring($target.IndexOf('?') + 1).Split('&')) {
        $p = $kv.Split('=', 2)
        if ($p.Count -eq 2) { $q[$p[0]] = [Uri]::UnescapeDataString($p[1]) }
      }
    }
    if ($path -eq '/icon.png') { Write-Http $stream '200 OK' 'image/png' $ICON; return }
    if ($path -eq '/favicon.ico') { Write-Http $stream '404 Not Found' 'text/plain' ([byte[]]@()); return }
    if ($q['k'] -ne $cfg.token) {
      Write-Http $stream '403 Forbidden' 'text/plain; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes('Wrong link. Open the full link shown in the Lane Lab Bridge window on your PC.'))
      return
    }
    if ($path -eq '/') { Write-Http $stream '200 OK' 'text/html; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes((Get-Page))); return }
    $msg = ''
    if ($method -eq 'POST') {
      switch ($path) {
        '/api/hover'   { $msg = Set-Champion (To-Int $q['champ']) $false }
        '/api/lock'    { $msg = Set-Champion (To-Int $q['champ']) $true; Write-Host ("{0:HH:mm:ss}  {1}" -f (Get-Date), $msg) -ForegroundColor Cyan }
        '/api/swap'    { $msg = Send-Swap $q; Write-Host ("{0:HH:mm:ss}  {1}" -f (Get-Date), $msg) -ForegroundColor Cyan }
        '/api/runes'   { $msg = Set-Runes $q; Write-Host ("{0:HH:mm:ss}  {1}" -f (Get-Date), $msg) -ForegroundColor Cyan }
        '/api/spells'  { $msg = Set-Spells $q; Write-Host ("{0:HH:mm:ss}  {1}" -f (Get-Date), $msg) -ForegroundColor Cyan }
        '/api/itemset' { $msg = Set-ItemSet $q; Write-Host ("{0:HH:mm:ss}  {1}" -f (Get-Date), $msg) -ForegroundColor Cyan }
        '/api/accept'  { Invoke-Lcu 'POST' '/lol-matchmaking/v1/ready-check/accept' | Out-Null; Write-Host ("{0:HH:mm:ss}  Accepted from phone." -f (Get-Date)) -ForegroundColor Cyan }
        '/api/decline' { Invoke-Lcu 'POST' '/lol-matchmaking/v1/ready-check/decline' | Out-Null; Write-Host ("{0:HH:mm:ss}  Declined from phone." -f (Get-Date)) }
        '/api/queue'   { Invoke-Lcu 'POST' '/lol-lobby/v2/lobby/matchmaking/search' | Out-Null; Write-Host ("{0:HH:mm:ss}  Queue started from phone." -f (Get-Date)) }
        '/api/cancel'  { Invoke-Lcu 'DELETE' '/lol-lobby/v2/lobby/matchmaking/search' | Out-Null; Write-Host ("{0:HH:mm:ss}  Left queue from phone." -f (Get-Date)) }
        '/api/auto'    { $cfg.autoAccept = ($q['on'] -eq '1'); Save-Cfg; Write-Host ("Auto-accept " + $(if ($cfg.autoAccept) { 'ON' } else { 'OFF' })) }
        '/api/notify'  { $cfg.notify = ($q['on'] -eq '1'); Save-Cfg; Write-Host ("Phone notifications " + $(if ($cfg.notify) { 'ON' } else { 'OFF' })) }
      }
      Start-Sleep -Milliseconds 250
    }
    if ($path.StartsWith('/api/')) { $st = Get-State; $st.msg = [string]$msg; Write-Json $stream $st; return }
    Write-Http $stream '404 Not Found' 'text/plain' ([Text.Encoding]::ASCII.GetBytes('Not found'))
  } catch {
  } finally {
    $client.Close()
  }
}

# Work out the address your phone should open.
$ip = $null
try {
  $nic = Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway -and $_.NetAdapter.Status -eq 'Up' } | Select-Object -First 1
  if ($nic) { $ip = @($nic.IPv4Address)[0].IPAddress }
} catch {}
if (-not $ip) {
  $ip = ([Net.Dns]::GetHostAddresses([Net.Dns]::GetHostName()) | Where-Object { $_.AddressFamily -eq 'InterNetwork' -and -not $_.ToString().StartsWith('127.') -and -not $_.ToString().StartsWith('169.254') } | Select-Object -First 1).ToString()
}
$script:phoneUrl = "http://${ip}:$($cfg.port)/?k=$($cfg.token)"

try {
  $listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Any, [int]$cfg.port)
  $listener.Start()
} catch {
  Write-Host "Port $($cfg.port) is busy: the bridge is probably already running (maybe hidden, if you turned on Start with Windows). Your phone link already works." -ForegroundColor Yellow
  if (-not $Hidden) { Read-Host 'Press Enter to close' }
  exit 1
}

$Host.UI.RawUI.WindowTitle = 'Lane Lab Bridge'
Write-Host ''
Write-Host '  LANE LAB BRIDGE is running. Keep this window open while you play.' -ForegroundColor Yellow
Write-Host ''
Write-Host '  On your iPhone (same Wi-Fi), open this link in Safari:'
Write-Host ''
Write-Host "     $script:phoneUrl" -ForegroundColor Green
Write-Host ''
Write-Host '  Then tap Share > Add to Home Screen. Keep the link private: it works like a password.'
Write-Host "  If Windows asks about the firewall, tick 'Private networks' and click Allow."
Write-Host ''
if (-not (Find-Lcu)) { Write-Host '  Waiting for the League client to open...' -ForegroundColor DarkGray }

$lastTick = [DateTime]::MinValue
while ($true) {
  if ($listener.Pending()) { Handle-Client ($listener.AcceptTcpClient()) }
  else { Start-Sleep -Milliseconds 100 }
  if (((Get-Date) - $lastTick).TotalMilliseconds -ge 1000) { $lastTick = Get-Date; Watch-Queue }
}
