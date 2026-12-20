# Fetch AION2 exchange prices (aion2.exchange) for crafted weapons, crafted accessories and
# crafting materials on every Elyos server, compare the home server against the other Asia
# servers, the Asia early-access servers and the global (NA/EU/LA) servers, and write
# data/items.json and data/crafts.json for the site. Prints a short summary only.
#
# Runs hourly. The other servers are fetched only every 6 hours (or with -Full); between
# those runs their medians are carried over from the previous data/items.json, so an hourly
# run asks the exchange for the home server only. If the exchange has no new snapshot since
# the previous data, nothing is written.
param([int]$HomeServer = 11506, [switch]$Full)

$ErrorActionPreference = 'Stop'
$base = 'https://aion2.exchange/api'
$outDir = Join-Path $PSScriptRoot 'data'
New-Item -ItemType Directory -Force $outDir | Out-Null
$matNames = (Get-Content -Raw -Encoding UTF8 (Join-Path $PSScriptRoot 'names_ja.json') | ConvertFrom-Json).materials
function Get-Api([string]$path) {
    for ($i = 1; $i -le 4; $i++) {
        try { return Invoke-RestMethod "$base/$path" -TimeoutSec 60 }
        catch {
            # A "not found" style answer will not change on a retry (429 = too many requests will).
            $code = [int]$_.Exception.Response.StatusCode
            if ($i -eq 4 -or ($code -ge 400 -and $code -lt 500 -and $code -ne 429)) { throw "API failed ($path): $($_.Exception.Message)" }
            Start-Sleep -Seconds (5 * $i)
        }
    }
}

function Set-Output([string]$name, [string]$value) {
    if ($env:GITHUB_OUTPUT) { Add-Content -Path $env:GITHUB_OUTPUT -Value "$name=$value" }
}

# Dates come back as strings (PowerShell 5) or DateTime (PowerShell 7).
function ConvertTo-Utc($v) {
    if ($null -eq $v -or $v -eq '') { return $null }
    if ($v -is [datetime]) { return $v.ToUniversalTime() }
    return [datetimeoffset]::Parse([string]$v).UtcDateTime
}

function Get-Median($values) {
    $a = @($values | Where-Object { $null -ne $_ } | Sort-Object)
    if ($a.Count -eq 0) { return $null }
    $m = [math]::Floor($a.Count / 2)
    if ($a.Count % 2) { return [double]$a[$m] }
    return ([double]$a[$m - 1] + [double]$a[$m]) / 2
}

function Get-Pct($now, $ref) {
    if ($null -eq $now -or $null -eq $ref -or $ref -le 0) { return $null }
    return [math]::Round(($now / $ref - 1) * 100, 1)
}

function Round-Price($v) { if ($null -eq $v) { return $null }; return [long][math]::Round($v) }

# 7-day price history (4h buckets) as {t, p} points, per item key.
function Get-Sparks([int]$server, [string[]]$keys) {
    $res = @{}
    for ($i = 0; $i -lt $keys.Count; $i += 40) {
        $batch = $keys[$i..([math]::Min($i + 39, $keys.Count - 1))]
        $r = Get-Api "sparklines?server=$server&keys=$($batch -join ',')&window=7d"
        foreach ($sl in $r.sparklines) {
            $res[[string]$sl.item_key] = @($sl.points | Where-Object { $_.price } | ForEach-Object { [pscustomobject]@{ t = ConvertTo-Utc $_.ts; p = [double]$_.price } })
        }
    }
    return $res
}

# Price about $hours ago from a history (nearest point within 8 hours), else $null.
function Get-PriceAgo($pts, [int]$hours) {
    if (-not $pts) { return $null }
    $target = (Get-Date).ToUniversalTime().AddHours(-$hours)
    $best = $pts | Sort-Object { [math]::Abs(($_.t - $target).TotalHours) } | Select-Object -First 1
    if ([math]::Abs(($best.t - $target).TotalHours) -gt 8) { return $null }
    return $best.p
}

# --- Japanese names for crafted equipment ------------------------------------------------
$tiers = @(
    @{ en = "Splendent True Dragon Lord "; ja = '光る真龍王の'; rank = 8 },
    @{ en = "True Dragon Lord ";           ja = '真龍王の';     rank = 7 },
    @{ en = "Artisan's Splendent ";        ja = '達人の光る';   rank = 6 },
    @{ en = "Artisan's ";                  ja = '達人の';       rank = 5 },
    @{ en = "Expert's Splendent ";         ja = '職人の光る';   rank = 4 },
    @{ en = "Expert's ";                   ja = '職人の';       rank = 3 },
    @{ en = "Splendent ";                  ja = '光る';         rank = 2 }
)
$stuff = @{ Orichalcum = 'オリハルコンの'; Ruby = 'ルビーの'; Sapphire = 'サファイアの'; Diamond = 'ダイヤモンドの'; Yggdrasil = 'ユグドラシルの'; Truth = '真実の' }
$parts = @{ Longsword = 'ロングソード'; Guard = 'ガーダー'; Ring = 'リング'; Necklace = 'ネックレス'; Earrings = 'イヤリング'
            Greatsword = 'グレートソード'; Dagger = 'ダガー'; Bow = 'ボウ'; Orb = 'オーブ'; Spellbook = 'マジックブック'; Staff = 'ワンド'; Mace = 'メイス' }
# Checked against the Japanese client names on questlog.gg and GameWith (2026-10-21).
$confirmed = @($stuff.Keys) + @($parts.Keys)

function Convert-EquipName([string]$en) {
    $rest = $en; $prefix = ''; $rank = 1
    foreach ($t in $tiers) { if ($rest.StartsWith($t.en)) { $prefix = $t.ja; $rank = $t.rank; $rest = $rest.Substring($t.en.Length); break } }
    $words = $rest -split ' '
    $part = $words[-1]; $mat = if ($words.Count -gt 1) { $words[0] } else { '' }
    $tentative = ($part -notin $confirmed) -or ($mat -and $mat -notin $confirmed)
    $ja = $prefix + $(if ($mat) { $stuff[$mat] } else { '' }) + $parts[$part]
    if (-not $parts[$part]) { $ja = $en; $tentative = $false }
    if ($tentative) { $ja += '(仮)' }
    return @{ ja = $ja; rank = $rank; part = $(if ($parts[$part]) { $parts[$part] } else { $part }) }
}

function Get-MaterialGroup([string]$en) {
    switch -Regex ($en) {
        'Wrathful|Fearsome'    { return '怒り' }
        'Odyle'                { return 'オード' }
        'Orichalcum'           { return 'オリハルコン' }
        'Gemstone|Decoration|Powder' { if ($en -notmatch 'Spiritstone') { return '宝石' } }
        'Log|Yggdrasil'        { return '木材' }
        'Balaur'               { return '龍族の素材' }
        'Refining|Spiritstone|Magic Crystal' { return '精錬石など' }
        'Leather|Meat|Fruit'   { return '革・食材' }
        default                { return '採集(薬草など)' }
    }
}

# Rarity: equipment from its tier name; materials from the grade word in the name. The rules give
# the same grade as the game data on questlog.gg for all 85 materials listed on 2026-12-20.
function Get-Rarity([string]$en, [int]$rank) {
    if ($rank -ge 6) { return '唯一' }   # Artisan's Splendent and True Dragon Lord
    if ($rank -ge 5) { return '伝承' }
    if ($rank -ge 3) { return '希少' }
    if ($rank -ge 1) { return '一般' }
    switch -Regex ($en) {
        '^Maddened |^Rampaging '      { return '英雄' }
        'Robust Balaur'               { return '唯一' }
        "(Thick|Hard|Durable) Balaur|^Balaur's Essence" { return '伝承' }
        '^Soft Balaur|^Fresh '        { return '希少' }
        '^Radiant |Wrathful|Ultimate' { return '唯一' }
        "^Pure |^Artisan's"           { return '伝承' }
        "^Fine |^Expert's"            { return '希少' }
        default                       { return '一般' }
    }
}

# Items the user crafts (longsword, guard, ring, necklace) and the materials they need.
function Test-Mine([string]$sec, [string]$en) {
    if ($sec -eq 'weapons') { return $en -match 'Longsword|Guard' }
    if ($sec -eq 'accessories') { return $en -match ' Ring$|Necklace' }
    return $en -match 'Wrathful|Fearsome|Odyle|Orichalcum|Ruby|Sapphire|Refining Stone|Balaur Horn|Balaur Scale'
}

# --- Servers -----------------------------------------------------------------------------
$servers = @((Get-Api 'servers').servers | Where-Object { $_.faction -eq 'Elyos' -and $_.has_data })
function Get-Group($s) {
    if ($s.server_id -eq $HomeServer) { return 'home' }
    if ($s.region -eq 'AS') { if (($s.server_id % 100) -le 3) { return 'early' } return 'asia' }
    return 'global'
}
$groupCount = @{ asia = 0; early = 0; global = 0 }
foreach ($s in $servers) { $g = Get-Group $s; if ($g -ne 'home') { $groupCount[$g]++ } }

# --- Previous data: decide full or home-only, and skip when nothing is new ----------------
$prevData = $null
$prevFile = Join-Path $outDir 'items.json'
if (Test-Path $prevFile) { try { $prevData = Get-Content -Raw -Encoding UTF8 $prevFile | ConvertFrom-Json } catch { $prevData = $null } }
$othersAt = if ($prevData -and $prevData.meta) { ConvertTo-Utc $prevData.meta.others_at } else { $null }
$now = (Get-Date).ToUniversalTime()
# When some servers failed in the last full run, try them again after an hour instead of six.
$othersWait = if ($prevData -and $prevData.meta.others_partial) { 60 } else { 350 }
$doFull = $Full -or -not $othersAt -or ($now - $othersAt).TotalMinutes -ge $othersWait

if (-not $doFull) {
    $probe = Get-Api "items?section=materials&server=$HomeServer&offset=0&limit=1"
    $latest = ConvertTo-Utc $probe.items[0].captured_at
    $prevAt = ConvertTo-Utc $prevData.meta.captured_at
    if ($latest -and $prevAt -and $latest -le $prevAt) {
        "no new snapshot (latest $($latest.ToString('o'))); nothing written"
        Set-Output 'changed' 'false'
        return
    }
}
# The home server goes first, so an API outage shows up on the first calls instead of after
# every other server has used up its retries.
$homeOnly = @($servers | Where-Object { $_.server_id -eq $HomeServer })
$fetchServers = if ($doFull) { $homeOnly + @($servers | Where-Object { $_.server_id -ne $HomeServer }) } else { $homeOnly }

$sections = 'weapons', 'accessories', 'materials'
function Test-Wanted([string]$sec, $it) {
    switch ($sec) {
        # Up to the legendary tier only the Splendent (光る) result feeds the next step, so the
        # plain base / Expert's / Artisan's items (ranks 1, 3, 5) are left out.
        'weapons'     { return $it.name -match 'Orichalcum|Yggdrasil|Truth|True Dragon Lord' -and (Convert-EquipName $it.name).rank -notin 1, 3, 5 }
        'accessories' { return $it.name -match 'Diamond|Ruby|Sapphire|True Dragon Lord' -and (Convert-EquipName $it.name).rank -notin 1, 3, 5 }
        'materials'   { return $it.category.id -in 53, 54 }
    }
}

# --- Collect prices ----------------------------------------------------------------------
$obs = @{}
$skipped = @()
$failStreak = 0
$capturedAt = $null
foreach ($s in $fetchServers) {
    $g = Get-Group $s
    foreach ($sec in $sections) {
        # Another server failing only drops it from the comparison; the home server must load.
        # Several failures in a row mean the API is down: each one costs minutes of retries, and a
        # run that hits the job timeout also holds up the next runs, so stop and keep the site as is.
        try { $r = Get-Api "items?section=$sec&server=$($s.server_id)&offset=0&limit=500&window=7d"; $failStreak = 0 }
        catch {
            if ($g -eq 'home') { throw }
            $skipped += "$($s.server_id)/$sec"; $failStreak++
            if ($failStreak -ge 3) { throw "API failed $failStreak times in a row; stopping and keeping the previous data" }
            continue
        }
        foreach ($it in $r.items) {
            if (-not (Test-Wanted $sec $it)) { continue }
            $k = [string]$it.item_key
            if (-not $obs.ContainsKey($k)) {
                $obs[$k] = @{ sec = $sec; en = $it.name; home = $null
                              asia = @(); early = @(); global = @(); chEarly = @(); chAsia = @(); chGlobal = @()
                              c3Asia = @(); c3Early = @(); byServer = @{} }
            }
            $o = $obs[$k]
            if ($g -eq 'home') { $o.home = $it; if (-not $capturedAt) { $capturedAt = $it.captured_at }; continue }
            if ($it.listed -and $it.price) {
                $o[$g] += [double]$it.price
                if ($g -in 'asia', 'early') { $o.byServer[[int]$s.server_id] = [double]$it.price }
                if ($null -ne $it.change_pct) {
                    $chKey = @{ asia = 'chAsia'; early = 'chEarly'; global = 'chGlobal' }[$g]
                    $o[$chKey] += [double]$it.change_pct
                }
            }
        }
    }
}

# Home-only run: carry the other servers' medians over from the previous data.
if (-not $doFull) {
    $secCode = @{ '製作武器' = 'weapons'; '製作装飾品' = 'accessories'; '素材' = 'materials' }
    foreach ($pr in $prevData.rows) {
        $k = [string]$pr.key
        if ($pr.section -ne '素材' -and [int]$pr.tier -in 1, 3, 5) { continue }
        if (-not $obs.ContainsKey($k)) {
            $obs[$k] = @{ sec = $secCode[$pr.section]; en = $pr.name_en; home = $null
                          asia = @(); early = @(); global = @(); chEarly = @(); chAsia = @(); chGlobal = @() }
        }
        $o = $obs[$k]
        if ($null -ne $pr.asia_med) { $o.asia = @([double]$pr.asia_med) }
        if ($null -ne $pr.early_med) { $o.early = @([double]$pr.early_med) }
        if ($null -ne $pr.global_med) { $o.global = @([double]$pr.global_med) }
        if ($null -ne $pr.early_ch7) { $o.chEarly = @([double]$pr.early_ch7) }
        if ($null -ne $pr.global_ch7) { $o.chGlobal = @([double]$pr.global_ch7) }
        if ($null -ne $pr.asia_ch3) { $o.c3Asia = @([double]$pr.asia_ch3) }
        if ($null -ne $pr.early_ch3) { $o.c3Early = @([double]$pr.early_ch3) }
        $o.n = @{ asia = [int]$pr.asia_n; early = [int]$pr.early_n; global = [int]$pr.global_n }
    }
    $groupCount = @{ asia = [int]$prevData.meta.asia_servers; early = [int]$prevData.meta.early_servers; global = [int]$prevData.meta.global_servers }
}

# Full run: 3-day change on each other Asia server (early-access ones included).
if ($doFull) {
    foreach ($s in @($servers | Where-Object { (Get-Group $_) -in 'asia', 'early' })) {
        $sid = [int]$s.server_id; $g = Get-Group $s
        $keys = @($obs.Keys | Where-Object { $obs[$_].byServer.ContainsKey($sid) })
        if (-not $keys) { continue }
        try { $sp = Get-Sparks $sid $keys } catch { $skipped += "$sid/sparklines"; continue }
        foreach ($k in $keys) {
            $c3 = Get-Pct $obs[$k].byServer[$sid] (Get-PriceAgo $sp[$k] 72)
            if ($null -ne $c3) { if ($g -eq 'asia') { $obs[$k].c3Asia += $c3 } else { $obs[$k].c3Early += $c3 } }
        }
    }
}

# 24h change on the home server
$ch24 = @{}
foreach ($sec in $sections) {
    $r = Get-Api "items?section=$sec&server=$HomeServer&offset=0&limit=500&window=24h"
    foreach ($it in $r.items) { $ch24[[string]$it.item_key] = $it.change_pct }
}

# 7-day history on the home server (4h buckets)
$homeKeys = @($obs.Keys | Where-Object { $obs[$_].home -and $obs[$_].home.listed })
$spark = Get-Sparks $HomeServer $homeKeys
$since3d = (Get-Date).ToUniversalTime().AddHours(-72)

# --- Build rows --------------------------------------------------------------------------
$rows = foreach ($k in $obs.Keys) {
    $o = $obs[$k]; $h = $o.home
    $price = if ($h -and $h.listed -and $h.price) { [double]$h.price } else { $null }
    if (-not $price -and $o.asia.Count + $o.early.Count + $o.global.Count -eq 0) { continue }

    if ($o.sec -eq 'materials') {
        $ja = if ($matNames.$($o.en)) { $matNames.$($o.en) } else { $o.en }
        $kind = Get-MaterialGroup $o.en; $rank = 0
    } else {
        $n = Convert-EquipName $o.en; $ja = $n.ja; $kind = $n.part; $rank = $n.rank
    }

    $pts = $spark[$k]
    $hist = @($pts | ForEach-Object { $_.p })
    $wkMed = Get-Median $hist
    $wkLow = if ($hist) { ($hist | Measure-Object -Minimum).Minimum } else { $null }
    $asiaMed = Get-Median $o.asia; $earlyMed = Get-Median $o.early; $globalMed = Get-Median $o.global
    $earlyCh = Get-Median $o.chEarly
    $ch3 = Get-Pct $price (Get-PriceAgo $pts 72)
    $asiaCh3 = Get-Median $o.c3Asia; $earlyCh3 = Get-Median $o.c3Early
    $ch7 = if ($h -and $null -ne $h.change_pct) { [math]::Round($h.change_pct, 1) } else { $null }
    $listings = if ($h) { [int]$h.listings } else { 0 }

    $vsWk = Get-Pct $price $wkMed; $vsAsia = Get-Pct $price $asiaMed
    $vsEarly = Get-Pct $price $earlyMed; $vsGlobal = Get-Pct $price $globalMed

    # A 3-day move counts only when it is at least 10 points beyond the other Asia servers'
    # move (a market-wide move is not a bargain). Cheap/dear also needs no opposite signal.
    # Without the other servers' move there is no way to tell, so neither signal is raised.
    $rel = if ($null -ne $ch3 -and $null -ne $asiaCh3) { $ch3 - $asiaCh3 } else { $null }
    $dropSig = $null -ne $rel -and $ch3 -le -15 -and $rel -le -10
    $jumpSig = $null -ne $rel -and $ch3 -ge 20 -and $rel -ge 10
    $asLowSig = $null -ne $vsAsia -and $vsAsia -le -20; $asHighSig = $null -ne $vsAsia -and $vsAsia -ge 25
    $cheap = ($dropSig -or $asLowSig) -and -not ($jumpSig -or $asHighSig)
    $dear  = ($jumpSig -or $asHighSig) -and -not ($dropSig -or $asLowSig)
    # Likely to rise/fall: a 3-day move of 10% or more tends to reverse (same finding as the
    # outlook below). Until 2026-11-04 this followed the early-access servers, which the
    # forecast log showed moving the opposite way.
    $rise  = $null -ne $ch3 -and $ch3 -le -10
    $fall  = $null -ne $ch3 -and $ch3 -ge 10

    # With one or two listings a single seller sets the price, so no call is made.
    $thin = $listings -lt 3
    $verdict = if (-not $price) { '出品なし' }
               elseif ($thin) { '様子見' }
               elseif ($cheap -and -not $fall) { '買い時' }
               elseif ($dear -and -not $rise) { '売り時' }
               elseif ($rise) { '上がりそう' }
               elseif ($fall) { '下がりそう' }
               else { '様子見' }

    $why = @()
    $sign = { param($v) $(if ($v -gt 0) { '+' } else { '' }) + [math]::Round($v) + '%' }
    if ($dropSig -or $jumpSig) { $why += ('3日で{0}(他サーバーは{1})' -f (& $sign $ch3), $(if ($null -ne $asiaCh3) { & $sign $asiaCh3 } else { '不明' })) }
    if ($null -ne $vsAsia -and [math]::Abs($vsAsia) -ge 20) { $why += ('他サーバーより{0}%{1}' -f [math]::Round([math]::Abs($vsAsia)), $(if ($vsAsia -lt 0) { '安い' } else { '高い' })) }
    if (($rise -or $fall) -and -not ($dropSig -or $jumpSig)) { $why += ('3日で{0}(戻りやすい)' -f (& $sign $ch3)) }
    if ($price -and $thin) { $why += '出品が少なく参考程度' }

    # Outlook for the next few days: Ariel's own 3-day move tends to reverse. Checked on
    # 2026-11-04 against 1,124 logged pairs: own 3-day move correlated -0.46 with the next
    # 3 days, the gap to other servers -0.35, and the early-server and Asia-wide moves -0.17
    # (the old weights used those two with a plus sign and hit 27%; this rule hit 59% on the
    # later half). Capped at +-30 so one extreme listing cannot decide it alone.
    $cap = { param($v) [math]::Max(-30, [math]::Min(30, $v)) }
    $terms = @()
    if ($null -ne $ch3) { $terms += , @((& $cap (-0.6 * $ch3)), ('3日で{0}(戻りやすい)' -f (& $sign $ch3))) }
    $score = 0.0; foreach ($tm in $terms) { $score += $tm[0] }
    # Small moves get no outlook: "flat" was right only 19% of the time (2026-12-20), so it was dropped.
    $fcShort = if (-not $price -or -not $terms -or $thin) { '' } elseif ($score -ge 4) { '上がる' } elseif ($score -le -4) { '下がる' } else { '' }
    $fcShortWhy = (@($terms | Where-Object { [math]::Abs($_[0]) -ge 3 } | Sort-Object { -[math]::Abs($_[0]) } | ForEach-Object { $_[1] })) -join ' / '

    [pscustomobject][ordered]@{
        key = $k; name = $ja; name_en = $o.en
        section = @{ weapons = '製作武器'; accessories = '製作装飾品'; materials = '素材' }[$o.sec]
        kind = $kind; tier = $rank; rarity = Get-Rarity $o.en $rank; mine = $(if (Test-Mine $o.sec $o.en) { '○' } else { '' })
        price = Round-Price $price; listings = $listings
        ch24 = $(if ($null -ne $ch24[$k]) { [math]::Round($ch24[$k], 1) } else { $null }); ch7 = $ch7
        ch3 = $ch3
        asia_ch3 = $(if ($null -ne $asiaCh3) { [math]::Round($asiaCh3, 1) } else { $null })
        early_ch3 = $(if ($null -ne $earlyCh3) { [math]::Round($earlyCh3, 1) } else { $null })
        wk_med = Round-Price $wkMed; wk_low = Round-Price $wkLow
        asia_med = Round-Price $asiaMed; early_med = Round-Price $earlyMed; global_med = Round-Price $globalMed
        asia_n = $(if ($o.n) { $o.n.asia } else { $o.asia.Count })
        early_n = $(if ($o.n) { $o.n.early } else { $o.early.Count })
        global_n = $(if ($o.n) { $o.n.global } else { $o.global.Count })
        early_ch7 = $(if ($null -ne $earlyCh) { [math]::Round($earlyCh, 1) } else { $null })
        global_ch7 = $(if ($o.chGlobal.Count) { [math]::Round((Get-Median $o.chGlobal), 1) } else { $null })
        vs_wk = $vsWk; vs_asia = $vsAsia; vs_early = $vsEarly; vs_global = $vsGlobal
        verdict = $verdict; reason = ($why -join ' / ')
        fc_short = $fcShort; fc_score = [math]::Round($score, 1); fc_short_why = $fcShortWhy
        spark = $(if ($pts) { ($pts | Where-Object { $_.t -ge $since3d } | ForEach-Object { [long]$_.p }) -join ',' } else { '' })
        captured_at = $capturedAt
    }
}
$rows = @($rows | Sort-Object { $_.section }, { $_.kind }, { $_.tier }, { $_.name })

# --- Forecast log: check the short-term outlook 3 days later -----------------------------
# Each full run (every 6 hours) adds every item's price, score and four inputs
# (early-access 3-day move, gap to the other Asia servers, Asia-wide 3-day move, Ariel's own
# 3-day move; only the last one is in the score now, the others are kept to re-check); 9 days are
# kept. Each entry is then compared with the entry about 72 hours later: "up" is right when
# the price rose 3% or more, "down" when it fell 3% or more. Items without an outlook are logged
# too: the share of all items that rose / fell is the baseline the outlook has to beat.
$logFile = Join-Path $outDir 'forecast_log.json'
$log = @()
if (Test-Path $logFile) { try { $log = @((Get-Content -Raw -Encoding UTF8 $logFile | ConvertFrom-Json).entries) } catch { $log = @() } }
$capUtc = ConvertTo-Utc $capturedAt
# An empty answer (maintenance, API trouble) must not overwrite the data or wipe the forecast log.
if (-not $capUtc -or @($rows).Count -eq 0) { throw "empty data from the API (captured_at: $capturedAt, rows: $(@($rows).Count)); nothing written" }
$lastLog = if ($log) { ConvertTo-Utc $log[-1].at } else { $null }
if ($doFull -and (-not $lastLog -or ($capUtc - $lastLog).TotalMinutes -ge 300)) {
    $snap = [ordered]@{}
    foreach ($r in $rows) { if ($r.price -and $null -ne $r.ch3 -and $r.listings -ge 3) { $snap[[string]$r.key] = @($r.price, $r.fc_score, $r.early_ch3, $r.vs_asia, $r.asia_ch3, $r.ch3) } }
    $log += [pscustomobject]@{ at = $capUtc.ToString('o'); p = [pscustomobject]$snap }
}
$log = @($log | Where-Object { $capUtc -and ($capUtc - (ConvertTo-Utc $_.at)).TotalDays -le 9 })

$check = [ordered]@{ up_n = 0; up_hit = 0; down_n = 0; down_hit = 0; all_n = 0; all_up = 0; all_down = 0; pairs = 0 }
foreach ($e in $log) {
    $t0 = ConvertTo-Utc $e.at
    $later = $log | Where-Object { $h = ((ConvertTo-Utc $_.at) - $t0).TotalHours; $h -ge 66 -and $h -le 78 } |
        Sort-Object { [math]::Abs(((ConvertTo-Utc $_.at) - $t0).TotalHours - 72) } | Select-Object -First 1
    if (-not $later) { continue }
    $check.pairs++
    foreach ($pr in $e.p.PSObject.Properties) {
        $then = $pr.Value; $now3 = $later.p.($pr.Name)
        if (-not $now3 -or -not $then[0]) { continue }
        $move = ($now3[0] - $then[0]) / $then[0] * 100
        # Entries with 6 values use the 2026-11-04 rule (threshold 4); older ones were made with 8.
        $th = if ($then.Count -gt 5) { 4 } else { 8 }
        $check.all_n++
        if ($move -ge 3) { $check.all_up++ } elseif ($move -le -3) { $check.all_down++ }
        if ($then[1] -ge $th) { $check.up_n++; if ($move -ge 3) { $check.up_hit++ } }
        elseif ($then[1] -le -$th) { $check.down_n++; if ($move -le -3) { $check.down_hit++ } }
    }
}

# --- Craft or buy (home server) ----------------------------------------------------------
# The Splendent (光る) result comes 1 time in 4 (combo 25%), so each step is made 4 times and
# its Splendent result feeds the next step: step i of n is made 4^(n-i+1) times.
# Success rate and the sale of the 3 plain results are left out, as the user asked.
$homePrice = @{}
foreach ($k in $obs.Keys) { $h = $obs[$k].home; if ($h -and $h.listed -and $h.price) { $homePrice[$k] = [double]$h.price } }

$prevCraftsFile = Join-Path $outDir 'crafts.json'
$prevCrafts = if (Test-Path $prevCraftsFile) { try { @((Get-Content -Raw -Encoding UTF8 $prevCraftsFile | ConvertFrom-Json).rows) } catch { @() } } else { @() }
$c = Get-Api "crafts?server=$HomeServer"
$crafts = foreach ($t in $c.targets) {
    if ($t.category -notin 'Weapon', 'Accessory') { continue }
    $n = Convert-EquipName $t.name
    # A failed recipe lookup keeps the previous result for that item instead of stopping the run.
    try { $detail = Get-Api "crafts/$($t.target_key)?server=$HomeServer" }
    catch {
        $skipped += "craft/$($t.target_key)"
        $old = $prevCrafts | Where-Object { $_.key -eq [string]$t.target_key } | Select-Object -First 1
        if ($old) { $old }
        continue
    }
    $steps = @($detail.steps | Sort-Object step_no)
    $last = $steps.Count

    $stepRows = foreach ($s in $steps) {
        $times = [math]::Pow(4, $last - $s.step_no + 1)
        $missing = $false
        $mats = foreach ($m in $s.materials) {
            $unit = if ($m.unit_price) { [double]$m.unit_price } elseif ($m.listing_price) { [double]$m.listing_price } else { $missing = $true; $null }
            $mja = if ($matNames.$($m.name)) { $matNames.$($m.name) } else { $m.name }
            [pscustomobject][ordered]@{
                name = $mja; rarity = Get-Rarity $m.name 0; qty = [int]($m.per_attempt * $times)
                unit = Round-Price $unit; subtotal = $(if ($null -ne $unit) { Round-Price ($unit * $m.per_attempt * $times) } else { $null })
            }
        }
        $rn = Convert-EquipName $s.result_name
        [pscustomobject][ordered]@{
            step = [int]$s.step_no; result = $rn.ja; result_key = [string]$s.result_key; rarity = Get-Rarity $s.result_name $rn.rank
            times = [int]$times; missing = $missing
            cost = Round-Price (($mats | Where-Object { $null -ne $_.subtotal } | Measure-Object subtotal -Sum).Sum)
            mats = @($mats)
        }
    }

    # Routes: make everything, or buy the Splendent result of an earlier step and make the rest.
    $routes = @()
    for ($from = 1; $from -le $last; $from++) {
        $part = @($stepRows | Where-Object { $_.step -ge $from })
        if ($part | Where-Object { $_.missing }) { continue }
        $sum = ($part | Measure-Object cost -Sum).Sum
        if ($from -eq 1) { $routes += [pscustomobject][ordered]@{ label = '全部作る'; from = 1; cost = Round-Price $sum; buy_item = $null; buy_qty = 0; buy_unit = $null } ; continue }
        $prev = $stepRows | Where-Object { $_.step -eq $from - 1 }
        $p = $homePrice[$prev.result_key]
        if (-not $p) { continue }
        $qty = ($stepRows | Where-Object { $_.step -eq $from }).times
        $routes += [pscustomobject][ordered]@{ label = "$($prev.result)を買って作る"; from = $from; cost = Round-Price ($sum + $p * $qty); buy_item = $prev.result; buy_qty = [int]$qty; buy_unit = Round-Price $p }
    }
    $best = $routes | Sort-Object cost | Select-Object -First 1
    $mkt = if ($t.market_price -gt 0) { [double]$t.market_price } else { $null }
    $gap = if ($best) { Get-Pct $mkt $best.cost } else { $null }
    $v = if (-not $best) { '買う' } elseif (-not $mkt) { '作るしかない' } elseif ($gap -ge 5) { '作る' } elseif ($gap -le -5) { '買う' } else { 'ほぼ同じ' }
    [pscustomobject][ordered]@{
        key = [string]$t.target_key; name = $n.ja; name_en = $t.name; rarity = Get-Rarity $t.name $n.rank
        section = $(if ($t.category -eq 'Weapon') { '製作武器' } else { '製作装飾品' })
        mine = $(if ($t.name -match 'Longsword|Guard| Ring$|Necklace') { '○' } else { '' })
        price = Round-Price $mkt; listings = [int]$t.listings
        best = $(if ($best) { $best.label } else { $null }); cost = $(if ($best) { $best.cost } else { $null })
        gap = $gap; verdict = $v; routes = @($routes); steps = @($stepRows); captured_at = $c.captured_at
    }
}
$crafts = @($crafts | Sort-Object { $_.section }, { -[double]$(if ($null -ne $_.gap) { $_.gap } else { 999 }) })

# --- Write -------------------------------------------------------------------------------
$utf8 = New-Object System.Text.UTF8Encoding($false)
$meta = [ordered]@{
    captured_at = $capturedAt; home = $HomeServer
    others_at = $(if ($doFull) { $now.ToString('o') } else { (ConvertTo-Utc $prevData.meta.others_at).ToString('o') })
    others_partial = $(if ($doFull) { @($skipped | Where-Object { $_ -notlike 'craft/*' }).Count -gt 0 } else { [bool]$prevData.meta.others_partial })
    asia_servers = $groupCount.asia; early_servers = $groupCount.early; global_servers = $groupCount.global
    forecast_check = $check
}
[IO.File]::WriteAllText((Join-Path $outDir 'items.json'), (@{ meta = $meta; rows = $rows } | ConvertTo-Json -Depth 5 -Compress), $utf8)
[IO.File]::WriteAllText($logFile, (@{ entries = $log } | ConvertTo-Json -Depth 6 -Compress), $utf8)
[IO.File]::WriteAllText((Join-Path $outDir 'crafts.json'), (@{ rows = $crafts } | ConvertTo-Json -Depth 10 -Compress), $utf8)

# --- Short summary (keep it small: this is what Claude reads) -----------------------------
Set-Output 'changed' 'true'
"mode: $(if ($doFull) { 'full' } else { 'home only' })  skipped: $($skipped.Count) $($skipped -join ',')"
"captured_at: $capturedAt  servers: asia=$($groupCount.asia) early=$($groupCount.early) global=$($groupCount.global)  rows=$($rows.Count) crafts=$($crafts.Count)"
foreach ($sec in '製作武器', '製作装飾品', '素材') {
    $s = @($rows | Where-Object { $_.section -eq $sec })
    "[$sec] " + (($s | Group-Object verdict | ForEach-Object { "$($_.Name) $($_.Count)" }) -join ', ')
    $s | Where-Object { $_.verdict -in '買い時', '売り時', '上がりそう', '下がりそう' -and $_.mine } |
        Sort-Object { $_.verdict } | Select-Object -First 8 |
        ForEach-Object { "  {0} {1}: {2:N0} ({3})" -f $_.verdict, $_.name, $_.price, $_.reason }
}
"[作るか買うか(自分の物)] " + (($crafts | Where-Object { $_.mine } | ForEach-Object { "$($_.name)=$($_.verdict)" }) -join ', ')
