# Local workstation history. Dot-sourcing defines helpers without reading files or showing UI.
$CnatUsageHistoryPath = Join-Path (Split-Path $PSScriptRoot -Parent) '.cnat-usage-history.jsonl'

# Windows PowerShell 5.1 uses Windows time-zone IDs. Group IANA zones with the same
# current rules under their Windows equivalents. Native IANA IDs take precedence.
$CnatUsageWindowsZones = @{
    'UTC' = 'Etc/UTC Etc/GMT Etc/GMT0 Etc/UCT Etc/Universal Etc/Zulu UTC GMT UCT Universal Zulu'
    'Hawaiian Standard Time' = 'Pacific/Honolulu Pacific/Johnston Pacific/Tahiti US/Hawaii'
    'Aleutian Standard Time' = 'America/Adak America/Atka US/Aleutian'
    'Alaskan Standard Time' = 'America/Anchorage America/Juneau America/Sitka America/Metlakatla America/Yakutat America/Nome US/Alaska'
    'Pacific Standard Time' = 'America/Los_Angeles America/Vancouver Canada/Pacific US/Pacific US/Pacific-New'
    'Pacific Standard Time (Mexico)' = 'America/Tijuana America/Santa_Isabel'
    'US Mountain Standard Time' = 'America/Phoenix America/Creston America/Dawson_Creek America/Fort_Nelson US/Arizona'
    'Mountain Standard Time' = 'America/Denver America/Edmonton America/Boise America/Shiprock America/Cambridge_Bay America/Inuvik America/Yellowknife Canada/Mountain US/Mountain Navajo'
    'Yukon Standard Time' = 'America/Whitehorse America/Dawson'
    'Mountain Standard Time (Mexico)' = 'America/Mazatlan America/Hermosillo'
    'Central Standard Time' = 'America/Chicago America/Winnipeg America/Indiana/Knox America/Indiana/Tell_City America/Knox_IN America/North_Dakota/Beulah America/North_Dakota/Center America/North_Dakota/New_Salem America/Rankin_Inlet America/Resolute America/Rainy_River Canada/Central US/Central US/Indiana-Starke'
    'Central Standard Time (Mexico)' = 'America/Mexico_City America/Chihuahua America/Merida America/Monterrey America/Bahia_Banderas'
    'Canada Central Standard Time' = 'America/Regina America/Swift_Current Canada/Saskatchewan'
    'Central America Standard Time' = 'America/Belize America/Costa_Rica America/El_Salvador America/Guatemala America/Managua America/Tegucigalpa'
    'Eastern Standard Time' = 'America/New_York America/Toronto America/Montreal America/Detroit America/Louisville America/Kentucky/Louisville America/Kentucky/Monticello America/Indiana/Indianapolis America/Indiana/Marengo America/Indiana/Petersburg America/Indiana/Vevay America/Indiana/Vincennes America/Indiana/Winamac America/Indianapolis America/Fort_Wayne America/Iqaluit America/Thunder_Bay America/Nipigon America/Pangnirtung America/Nassau US/Eastern US/East-Indiana US/Michigan Canada/Eastern'
    'SA Pacific Standard Time' = 'America/Bogota America/Lima America/Panama America/Guayaquil America/Jamaica America/Cayman'
    'US Eastern Standard Time' = 'America/Atikokan America/Coral_Harbour'
    'Eastern Standard Time (Mexico)' = 'America/Cancun'
    'Haiti Standard Time' = 'America/Port-au-Prince'
    'Cuba Standard Time' = 'America/Havana'
    'Turks And Caicos Standard Time' = 'America/Grand_Turk'
    'Atlantic Standard Time' = 'America/Halifax America/Moncton America/Glace_Bay America/Goose_Bay Atlantic/Bermuda Canada/Atlantic'
    'Newfoundland Standard Time' = 'America/St_Johns Canada/Newfoundland'
    'SA Western Standard Time' = 'America/La_Paz America/Manaus America/Puerto_Rico America/Blanc-Sablon America/Santo_Domingo America/Barbados America/Curacao'
    'Venezuela Standard Time' = 'America/Caracas'
    'Pacific SA Standard Time' = 'America/Santiago'
    'Magallanes Standard Time' = 'America/Punta_Arenas'
    'Paraguay Standard Time' = 'America/Asuncion'
    'Argentina Standard Time' = 'America/Argentina/Buenos_Aires America/Buenos_Aires America/Argentina/Cordoba America/Argentina/Mendoza America/Argentina/Salta America/Argentina/Ushuaia'
    'E. South America Standard Time' = 'America/Sao_Paulo Brazil/East'
    'SA Eastern Standard Time' = 'America/Fortaleza America/Recife America/Belem America/Cayenne America/Paramaribo'
    'Montevideo Standard Time' = 'America/Montevideo'
    'Azores Standard Time' = 'Atlantic/Azores'
    'Cape Verde Standard Time' = 'Atlantic/Cape_Verde'
    'GMT Standard Time' = 'Europe/London Europe/Dublin Europe/Belfast Europe/Lisbon Atlantic/Canary Atlantic/Madeira GB GB-Eire Eire Portugal'
    'Greenwich Standard Time' = 'Africa/Accra Africa/Abidjan Africa/Dakar Africa/Bamako Atlantic/Reykjavik Iceland'
    'Morocco Standard Time' = 'Africa/Casablanca Africa/El_Aaiun'
    'W. Central Africa Standard Time' = 'Africa/Lagos Africa/Kinshasa Africa/Algiers Africa/Tunis Africa/Douala Africa/Luanda'
    'W. Europe Standard Time' = 'Europe/Berlin Europe/Amsterdam Europe/Rome Europe/Zurich Europe/Vienna Europe/Stockholm Europe/Oslo Europe/Copenhagen Europe/Luxembourg Europe/Malta Europe/Andorra'
    'Romance Standard Time' = 'Europe/Paris Europe/Madrid Europe/Brussels Africa/Ceuta'
    'Central Europe Standard Time' = 'Europe/Budapest Europe/Prague Europe/Bratislava Europe/Ljubljana Europe/Belgrade Europe/Podgorica'
    'Central European Standard Time' = 'Europe/Warsaw Europe/Zagreb Europe/Sarajevo Europe/Skopje Poland'
    'FLE Standard Time' = 'Europe/Helsinki Europe/Tallinn Europe/Riga Europe/Vilnius Europe/Kyiv Europe/Kiev Europe/Sofia'
    'GTB Standard Time' = 'Europe/Athens Europe/Bucharest Asia/Nicosia'
    'E. Europe Standard Time' = 'Europe/Chisinau'
    'Belarus Standard Time' = 'Europe/Minsk'
    'Russian Standard Time' = 'Europe/Moscow Europe/Kirov Europe/Simferopol W-SU'
    'Turkey Standard Time' = 'Europe/Istanbul Asia/Istanbul Turkey'
    'Egypt Standard Time' = 'Africa/Cairo Egypt'
    'South Africa Standard Time' = 'Africa/Johannesburg Africa/Harare Africa/Maputo Africa/Lusaka Africa/Gaborone Africa/Windhoek'
    'E. Africa Standard Time' = 'Africa/Nairobi Africa/Addis_Ababa Africa/Kampala Africa/Dar_es_Salaam Africa/Mogadishu Indian/Antananarivo'
    'Israel Standard Time' = 'Asia/Jerusalem Asia/Tel_Aviv Israel'
    'Middle East Standard Time' = 'Asia/Beirut'
    'Jordan Standard Time' = 'Asia/Amman'
    'Syria Standard Time' = 'Asia/Damascus'
    'West Bank Standard Time' = 'Asia/Gaza Asia/Hebron'
    'Arabic Standard Time' = 'Asia/Baghdad'
    'Arab Standard Time' = 'Asia/Riyadh Asia/Qatar Asia/Bahrain Asia/Kuwait Asia/Aden'
    'Arabian Standard Time' = 'Asia/Dubai Asia/Muscat Indian/Mahe Indian/Mauritius'
    'Iran Standard Time' = 'Asia/Tehran Iran'
    'Afghanistan Standard Time' = 'Asia/Kabul'
    'Caucasus Standard Time' = 'Asia/Yerevan'
    'Azerbaijan Standard Time' = 'Asia/Baku'
    'Georgian Standard Time' = 'Asia/Tbilisi'
    'West Asia Standard Time' = 'Asia/Tashkent Asia/Samarkand Asia/Dushanbe Asia/Ashgabat Indian/Maldives Asia/Almaty Asia/Qyzylorda Asia/Aqtobe Asia/Aqtau Asia/Atyrau Asia/Oral'
    'Ekaterinburg Standard Time' = 'Asia/Yekaterinburg'
    'Pakistan Standard Time' = 'Asia/Karachi'
    'India Standard Time' = 'Asia/Kolkata Asia/Calcutta'
    'Sri Lanka Standard Time' = 'Asia/Colombo'
    'Nepal Standard Time' = 'Asia/Kathmandu Asia/Katmandu'
    'Bangladesh Standard Time' = 'Asia/Dhaka Asia/Dacca Asia/Thimphu Asia/Thimbu'
    'Central Asia Standard Time' = 'Asia/Bishkek Asia/Urumqi'
    'Myanmar Standard Time' = 'Asia/Yangon Asia/Rangoon Indian/Cocos'
    'SE Asia Standard Time' = 'Asia/Bangkok Asia/Jakarta Asia/Pontianak Asia/Ho_Chi_Minh Asia/Saigon Asia/Phnom_Penh Asia/Vientiane Indian/Christmas'
    'North Asia Standard Time' = 'Asia/Krasnoyarsk Asia/Novokuznetsk'
    'China Standard Time' = 'Asia/Shanghai Asia/Chongqing Asia/Chungking Asia/Harbin Asia/Hong_Kong Asia/Macau Asia/Macao PRC Hongkong'
    'Taipei Standard Time' = 'Asia/Taipei ROC'
    'Singapore Standard Time' = 'Asia/Singapore Asia/Kuala_Lumpur Asia/Kuching Asia/Manila Asia/Brunei Asia/Makassar Singapore'
    'W. Australia Standard Time' = 'Australia/Perth Australia/West'
    'Ulaanbaatar Standard Time' = 'Asia/Ulaanbaatar Asia/Ulan_Bator Asia/Choibalsan'
    'North Asia East Standard Time' = 'Asia/Irkutsk'
    'Tokyo Standard Time' = 'Asia/Tokyo Asia/Jayapura Asia/Dili Pacific/Palau Japan'
    'Korea Standard Time' = 'Asia/Seoul ROK'
    'North Korea Standard Time' = 'Asia/Pyongyang'
    'Yakutsk Standard Time' = 'Asia/Yakutsk Asia/Khandyga'
    'Cen. Australia Standard Time' = 'Australia/Adelaide Australia/Broken_Hill Australia/South'
    'AUS Central Standard Time' = 'Australia/Darwin Australia/North'
    'AUS Eastern Standard Time' = 'Australia/Sydney Australia/Melbourne Australia/Canberra Australia/ACT Australia/NSW Australia/Victoria'
    'E. Australia Standard Time' = 'Australia/Brisbane Australia/Lindeman Australia/Queensland'
    'Tasmania Standard Time' = 'Australia/Hobart Australia/Currie Australia/Tasmania'
    'Lord Howe Standard Time' = 'Australia/Lord_Howe Australia/LHI'
    'West Pacific Standard Time' = 'Pacific/Guam Pacific/Saipan Pacific/Port_Moresby Pacific/Chuuk'
    'Vladivostok Standard Time' = 'Asia/Vladivostok Asia/Ust-Nera'
    'Central Pacific Standard Time' = 'Pacific/Guadalcanal Pacific/Noumea Pacific/Efate Pacific/Pohnpei Pacific/Kosrae'
    'New Zealand Standard Time' = 'Pacific/Auckland Antarctica/McMurdo NZ'
    'Chatham Islands Standard Time' = 'Pacific/Chatham NZ-CHAT'
    'Fiji Standard Time' = 'Pacific/Fiji'
    'UTC+12' = 'Pacific/Tarawa Pacific/Majuro Pacific/Kwajalein Pacific/Nauru Pacific/Wake Pacific/Funafuti'
    'Tonga Standard Time' = 'Pacific/Tongatapu Pacific/Fakaofo'
    'Samoa Standard Time' = 'Pacific/Apia'
    'Line Islands Standard Time' = 'Pacific/Kiritimati Pacific/Enderbury Pacific/Kanton'
}
$CnatUsageZoneCache = @{}
$CnatUsageMaxBytes = 8 * 1024 * 1024
$CnatUsageFields = @('schema','sessionId','status','startUtc','startBeijing','startNodeLocal','nodeTimeZone',
    'endUtc','endBeijing','endNodeLocal','durationMinutes','stopReason','lateNight','lateNightReason','alertedAtStart','alertedAtStop')

function Resolve-CnatUsageTimeZone([string]$IanaId) {
    if ($IanaId -cnotmatch '^[A-Za-z][A-Za-z0-9_+.-]*(?:/[A-Za-z0-9_+.-]+)*$' -or $IanaId.Length -gt 96) {
        throw 'Invalid node IANA timezone ID.'
    }
    if ($CnatUsageZoneCache.ContainsKey($IanaId)) { return $CnatUsageZoneCache[$IanaId] }
    try { $zone = [TimeZoneInfo]::FindSystemTimeZoneById($IanaId) }
    catch [TimeZoneNotFoundException] {
        $windowsId = $null
        foreach ($entry in $CnatUsageWindowsZones.GetEnumerator()) {
            if ($IanaId -cin ($entry.Value -split ' ')) { $windowsId = $entry.Key; break }
        }
        if ($windowsId) { $zone = [TimeZoneInfo]::FindSystemTimeZoneById($windowsId) }
        elseif ($IanaId -cmatch '^Etc/GMT([+-])(1[0-4]|[1-9])$') {
            # The Etc/GMT sign is opposite the UTC offset sign.
            $hours = [int]$Matches[2]
            if ($Matches[1] -eq '+') { $hours = -$hours }
            $zone = [TimeZoneInfo]::CreateCustomTimeZone($IanaId,[TimeSpan]::FromHours($hours),$IanaId,$IanaId)
        } else { throw 'Node IANA timezone is unavailable on this host.' }
    }
    $CnatUsageZoneCache[$IanaId] = $zone
    $zone
}

function Test-CnatUsageNightHour([int]$Hour,[int]$NightStartHour,[int]$NightEndHour) {
    if ($NightStartHour -lt $NightEndHour) { return ($Hour -ge $NightStartHour -and $Hour -lt $NightEndHour) }
    $Hour -ge $NightStartHour -or $Hour -lt $NightEndHour
}

function Assert-CnatUsageWindow([int]$NightStartHour,[int]$NightEndHour) {
    if ($NightStartHour -notin (0..23) -or $NightEndHour -notin (0..23) -or $NightStartHour -eq $NightEndHour) {
        throw 'Choose distinct local start and end hours from 0 through 23.'
    }
}

function Get-CnatUsageNightReason([DateTimeOffset]$Start,[DateTimeOffset]$End,[TimeZoneInfo]$Zone,
    [int]$NightStartHour = 0,[int]$NightEndHour = 6) {
    Assert-CnatUsageWindow $NightStartHour $NightEndHour
    if ($End -lt $Start) { throw 'The end precedes the recorded start in UTC.' }
    $cursor = $Start.UtcDateTime
    $finish = $End.UtcDateTime
    if (Test-CnatUsageNightHour ([TimeZoneInfo]::ConvertTimeFromUtc($cursor,$Zone)).Hour $NightStartHour $NightEndHour) { return 'start_in_window' }
    if (Test-CnatUsageNightHour ([TimeZoneInfo]::ConvertTimeFromUtc($finish,$Zone)).Hour $NightStartHour $NightEndHour) { return 'end_in_window' }
    if ($cursor -eq $finish) { return 'outside_window' }

    # Windows zone transitions are separated by far more than six hours. Split
    # offset changes at the exact UTC transition so gaps and folds stay distinct.
    while ($cursor -lt $finish) {
        $last = if (($finish - $cursor).TotalHours -gt 6) { $cursor.AddHours(6) } else { $finish }
        $offset = $Zone.GetUtcOffset($cursor)
        $next = $last
        if ($offset -ne $Zone.GetUtcOffset($last)) {
            $lo = $cursor.Ticks
            $hi = $last.Ticks
            while ($hi - $lo -gt 1) {
                $mid = $lo + [long][Math]::Floor(($hi - $lo) / 2)
                if ($Zone.GetUtcOffset([DateTime]::new($mid,[DateTimeKind]::Utc)) -eq $offset) { $lo = $mid } else { $hi = $mid }
            }
            $last = [DateTime]::new($lo,[DateTimeKind]::Utc)
            $next = [DateTime]::new($hi,[DateTimeKind]::Utc)
        }
        $firstLocal = [TimeZoneInfo]::ConvertTimeFromUtc($cursor,$Zone)
        $lastLocal = [TimeZoneInfo]::ConvertTimeFromUtc($last,$Zone)
        if (Test-CnatUsageNightHour $firstLocal.Hour $NightStartHour $NightEndHour) { return 'overlap' }
        $opening = $firstLocal.Date.AddHours($NightStartHour)
        if ($opening -lt $firstLocal) { $opening = $opening.AddDays(1) }
        if ($opening -le $lastLocal) { return 'overlap' }
        $cursor = $next
    }
    'outside_window'
}

function Format-CnatUsageTimestamp([DateTimeOffset]$Value) {
    $Value.ToString('o',[Globalization.CultureInfo]::InvariantCulture)
}

function ConvertFrom-CnatUsageTimestamp($Value) {
    $instant = [DateTimeOffset]::MinValue
    if ($Value -isnot [string] -or -not [DateTimeOffset]::TryParseExact($Value,'o',
        [Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::None,[ref]$instant)) {
        throw 'Invalid history timestamp.'
    }
    $instant
}

function Get-CnatUsageRecordTimes([DateTimeOffset]$Instant,[TimeZoneInfo]$Zone) {
    [pscustomobject]@{
        Utc=Format-CnatUsageTimestamp $Instant.ToUniversalTime()
        Beijing=Format-CnatUsageTimestamp $Instant.ToOffset([TimeSpan]::FromHours(8))
        Node=Format-CnatUsageTimestamp ([TimeZoneInfo]::ConvertTime($Instant,$Zone))
    }
}

function Resolve-CnatUsageHistoryPath([string]$HistoryPath) {
    if ($HistoryPath -notmatch '^[A-Za-z]:[\\/][^:]*$') { throw 'History requires an absolute local filesystem path.' }
    $path = [IO.Path]::GetFullPath($HistoryPath)
    if ([IO.Path]::GetExtension($path) -ine '.jsonl') { throw 'Usage history must be a .jsonl file.' }
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($path))
    if ($drive.DriveType -eq [IO.DriveType]::Network) { throw 'History requires a local drive.' }
    $parent = [IO.DirectoryInfo]::new([IO.Path]::GetDirectoryName($path))
    for ($dir = $parent; $null -ne $dir; $dir = $dir.Parent) {
        if (-not $dir.Exists -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'The history directory must exist and cannot traverse a reparse point.'
        }
    }
    try { $attributes = [IO.File]::GetAttributes($path) }
    catch [IO.FileNotFoundException] { return $path }
    if ($attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'The history file is a reparse point.' }
    if ($attributes -band [IO.FileAttributes]::Directory) { throw 'The history path is a directory.' }
    $path
}

function ConvertFrom-CnatUsageRecord($Record) {
    $clean = [ordered]@{}
    foreach ($field in $CnatUsageFields) {
        $property = $Record.PSObject.Properties[$field]
        if ($null -eq $property) { throw 'Incomplete history record.' }
        $clean[$field] = $property.Value
    }
    if ($clean.schema -isnot [int] -or $clean.schema -ne 1 -or $clean.sessionId -isnot [string] -or
        $clean.sessionId -cnotmatch '^[a-f0-9]{32}$' -or $clean.status -cnotin 'active','closed','unclosed' -or
        $clean.nodeTimeZone -isnot [string] -or $clean.lateNight -isnot [bool] -or
        $clean.alertedAtStart -isnot [bool] -or $clean.alertedAtStop -isnot [bool]) { throw 'Invalid history record.' }
    $null = Resolve-CnatUsageTimeZone $clean.nodeTimeZone
    $start = ConvertFrom-CnatUsageTimestamp $clean.startUtc
    $beijing = ConvertFrom-CnatUsageTimestamp $clean.startBeijing
    $node = ConvertFrom-CnatUsageTimestamp $clean.startNodeLocal
    if ($start.Offset -ne [TimeSpan]::Zero -or $beijing.Offset.TotalHours -ne 8 -or $beijing -ne $start -or $node -ne $start -or
        $clean.lateNightReason -cnotin 'outside_window','start_in_window','end_in_window','overlap' -or
        $clean.lateNight -ne ($clean.lateNightReason -cne 'outside_window')) { throw 'Inconsistent history record.' }
    if ($clean.status -ceq 'closed') {
        $end = ConvertFrom-CnatUsageTimestamp $clean.endUtc
        $beijing = ConvertFrom-CnatUsageTimestamp $clean.endBeijing
        $node = ConvertFrom-CnatUsageTimestamp $clean.endNodeLocal
        $minutes = $clean.durationMinutes
        if ($end -lt $start -or $end.Offset -ne [TimeSpan]::Zero -or $beijing.Offset.TotalHours -ne 8 -or
            $beijing -ne $end -or $node -ne $end -or $clean.stopReason -cnotin 'normal','abnormal_cleanup' -or
            ($minutes -isnot [int] -and $minutes -isnot [long] -and $minutes -isnot [double] -and $minutes -isnot [decimal]) -or
            $minutes -ne [Math]::Round(($end - $start).TotalMinutes,2)) { throw 'Invalid closed history record.' }
    } elseif ($null -ne $clean.endUtc -or $null -ne $clean.endBeijing -or $null -ne $clean.endNodeLocal -or
        $null -ne $clean.durationMinutes -or $null -ne $clean.stopReason -or $clean.alertedAtStop -or
        $clean.lateNightReason -cnotin 'start_in_window','outside_window') { throw 'Invalid open history record.' }
    [pscustomobject]$clean
}

function Read-CnatUsageHistory([string]$HistoryPath = $CnatUsageHistoryPath) {
    $path = Resolve-CnatUsageHistoryPath $HistoryPath
    $records = [Collections.Generic.List[object]]::new()
    $skipped = 0
    if ([IO.File]::Exists($path)) {
        $share = [IO.FileShare]::Read -bor [IO.FileShare]::Delete
        $file = [IO.File]::Open($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,$share)
        try {
            if ($file.Length -gt $CnatUsageMaxBytes) { throw 'Usage history exceeds its 8 MiB read limit.' }
            $reader = [IO.StreamReader]::new($file)
            $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            $jsonArgs = @{ ErrorAction='Stop' }
            if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $jsonArgs.DateKind = 'String' }
            try {
                while ($null -ne ($line = $reader.ReadLine())) {
                    if (-not $line.Trim()) { continue }
                    try {
                        $record = ConvertFrom-CnatUsageRecord (ConvertFrom-Json -InputObject $line @jsonArgs)
                        if (-not $seen.Add($record.sessionId)) { throw 'Duplicate history record.' }
                        $records.Add($record)
                    } catch { $skipped++ }
                }
            } finally { $reader.Dispose() }
        } finally { $file.Dispose() }
    }
    [pscustomobject]@{ Records=$records.ToArray(); Skipped=$skipped }
}

function Write-CnatUsageHistory([string]$HistoryPath,[object[]]$Records) {
    $path = Resolve-CnatUsageHistoryPath $HistoryPath
    $lines = @(foreach ($record in $Records) { ConvertTo-Json -InputObject $record -Compress -Depth 2 })
    $text = if ($lines.Count) { ($lines -join [char]10) + [char]10 } else { '' }
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($text)
    if ($bytes.Length -gt $CnatUsageMaxBytes) { throw 'Usage history exceeds its 8 MiB write limit.' }
    $temp = Join-Path ([IO.Path]::GetDirectoryName($path)) ('.cnat-usage-' + [Guid]::NewGuid().ToString('N') + '.tmp')
    $created = $false
    try {
        $file = [IO.File]::Open($temp,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        $created = $true
        try {
            $file.Write($bytes,0,$bytes.Length)
            $file.Flush($true)
        } finally { $file.Dispose() }
        $null = Resolve-CnatUsageHistoryPath $path
        if ([IO.File]::Exists($path)) { [IO.File]::Replace($temp,$path,[NullString]::Value) }
        else { [IO.File]::Move($temp,$path) }
    } finally {
        if ($created) { [IO.File]::Delete($temp) }
    }
}

function Invoke-CnatUsageHistoryWrite([string]$HistoryPath,[scriptblock]$Action) {
    $path = Resolve-CnatUsageHistoryPath $HistoryPath
    $digest = [Security.Cryptography.SHA256]::Create()
    try { $name = [BitConverter]::ToString($digest.ComputeHash([Text.Encoding]::UTF8.GetBytes($path.ToUpperInvariant()))) }
    finally { $digest.Dispose() }
    $mutex = [Threading.Mutex]::new($false,('Global\CnatUsage-' + $name))
    $locked = $false
    try {
        try { $locked = $mutex.WaitOne(750) } catch [Threading.AbandonedMutexException] { $locked = $true }
        if (-not $locked) { throw 'Usage history is busy.' }
        & $Action $path
    } finally {
        if ($locked) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Get-CnatUsageRecordNightReason($Record,[int]$NightStartHour,[int]$NightEndHour) {
    $start = ConvertFrom-CnatUsageTimestamp $Record.startUtc
    $end = if ($Record.status -ceq 'closed') { ConvertFrom-CnatUsageTimestamp $Record.endUtc } else { $start }
    Get-CnatUsageNightReason $start $end (Resolve-CnatUsageTimeZone $Record.nodeTimeZone) $NightStartHour $NightEndHour
}

function Get-CnatRecentNightSessions([object[]]$Records,[DateTimeOffset]$AtUtc,[int]$Days,
    [int]$NightStartHour,[int]$NightEndHour) {
    $cutoff = $AtUtc.ToUniversalTime().AddDays(-$Days)
    foreach ($record in ($Records | Sort-Object startUtc -Descending)) {
        $start = ConvertFrom-CnatUsageTimestamp $record.startUtc
        if ($start -ge $cutoff -and $start -le $AtUtc -and
            (Get-CnatUsageRecordNightReason $record $NightStartHour $NightEndHour) -cne 'outside_window') {
            $record
        }
    }
}

function Get-CnatUsageDistribution {
    param(
        [object[]]$Records,
        [DateTimeOffset]$AtUtc,
        [int]$Days = 7,
        [int]$NightStartHour = 0,
        [int]$NightEndHour = 6
    )
    Assert-CnatUsageWindow $NightStartHour $NightEndHour
    $windows = foreach ($length in 0,90,30,7) {
        [pscustomobject]@{
            Days=$length
            Cutoff=if ($length) { $AtUtc.UtcDateTime.AddDays(-$length) } else { [DateTime]::MinValue }
            Total=0
            LateNight=0
            NodeHours=[int[]]::new(24)
            BeijingHours=[int[]]::new(24)
        }
    }
    $latest = $null
    $latestStart = [DateTime]::MinValue
    $alertCutoff = $AtUtc.UtcDateTime.AddDays(-$Days)
    $alertLateNight = 0
    foreach ($record in $Records) {
        $start = (ConvertFrom-CnatUsageTimestamp $record.startUtc).UtcDateTime
        if ($null -eq $latest -or $start -ge $latestStart) {
            $latest = $record
            $latestStart = $start
        }
        $nodeHour = (ConvertFrom-CnatUsageTimestamp $record.startNodeLocal).Hour
        $beijingHour = (ConvertFrom-CnatUsageTimestamp $record.startBeijing).Hour
        $late = (Get-CnatUsageRecordNightReason $record $NightStartHour $NightEndHour) -cne 'outside_window'
        $hasStarted = $start -le $AtUtc.UtcDateTime
        if ($late -and $hasStarted -and $start -ge $alertCutoff) { $alertLateNight++ }
        foreach ($window in $windows) {
            if ($window.Days -and (-not $hasStarted -or $start -lt $window.Cutoff)) { continue }
            $window.Total++
            if ($late) { $window.LateNight++ }
            $window.NodeHours[$nodeHour]++
            $window.BeijingHours[$beijingHour]++
        }
    }
    [pscustomobject]@{ Windows=$windows; Latest=$latest; AlertLateNight=$alertLateNight }
}

function Get-CnatHolidayRegion([string]$NodeTimeZone) {
    switch -Regex ($NodeTimeZone) {
        '^(US/.+|Navajo|Pacific/(Honolulu|Johnston)|America/(New_York|Chicago|Denver|Los_Angeles|Phoenix|Anchorage|Adak|Atka|Juneau|Sitka|Metlakatla|Yakutat|Nome|Detroit|Boise|Louisville|Indianapolis|Shiprock|Fort_Wayne|Knox_IN|Indiana/.+|Kentucky/.+|North_Dakota/.+))$' { return 'US' }
        '^(Europe/(London|Belfast)|GB|GB-Eire)$' { return 'UK' }
        '^(Asia/Tokyo|Japan)$' { return 'JP' }
        '^(America/(Toronto|Montreal|Vancouver|Halifax|Edmonton|Winnipeg|Moncton|Glace_Bay|Goose_Bay|St_Johns|Regina|Swift_Current|Whitehorse|Dawson|Creston|Dawson_Creek|Fort_Nelson|Cambridge_Bay|Inuvik|Iqaluit|Rankin_Inlet|Resolute|Atikokan|Blanc-Sablon|Yellowknife|Thunder_Bay|Nipigon|Pangnirtung|Rainy_River|Coral_Harbour)|Canada/.+)$' { return 'CA' }
        '^Europe/Berlin$' { return 'DE' }
        '^Europe/Paris$' { return 'FR' }
        '^Europe/Amsterdam$' { return 'NL' }
        '^(Asia/Singapore|Singapore)$' { return 'SG' }
        '^Australia/.+$' { return 'AU' }
        default { return 'Generic' }
    }
}

function Get-CnatHolidayWeekday([DateTime]$Date,[DayOfWeek]$Day,[int]$Occurrence = 1) {
    if ($Occurrence -eq -1) {
        return $Date.AddDays(-(([int]$Date.DayOfWeek - [int]$Day + 7) % 7))
    }
    $Date.AddDays((([int]$Day - [int]$Date.DayOfWeek + 7) % 7) + 7 * ($Occurrence - 1))
}

function Get-CnatLocalHolidays([int]$Year,[string]$Region) {
    $fixed = [ordered]@{
        '01-01'="New Year's Day"
        '12-24'='Christmas Eve'
        '12-25'='Christmas Day'
        '12-31'="New Year's Eve"
    }
    $floating = [ordered]@{}
    switch ($Region) {
        'US' {
            $fixed['06-19'] = 'Juneteenth'
            $fixed['07-04'] = 'Independence Day'
            $fixed['10-31'] = 'Halloween'
            $fixed['11-11'] = 'Veterans Day'
            $floating[(Get-CnatHolidayWeekday ([DateTime]::new($Year,1,1)) Monday 3)] = 'Martin Luther King Jr. Day'
            $floating[(Get-CnatHolidayWeekday ([DateTime]::new($Year,2,1)) Monday 3)] = "Presidents' Day"
            $floating[(Get-CnatHolidayWeekday ([DateTime]::new($Year,5,31)) Monday -1)] = 'Memorial Day'
            $floating[(Get-CnatHolidayWeekday ([DateTime]::new($Year,9,1)) Monday)] = 'Labor Day'
            $floating[(Get-CnatHolidayWeekday ([DateTime]::new($Year,10,1)) Monday 2)] = "Indigenous Peoples' / Columbus Day"
            $thanksgiving = Get-CnatHolidayWeekday ([DateTime]::new($Year,11,1)) Thursday 4
            $floating[$thanksgiving] = 'Thanksgiving Day'
            $floating[$thanksgiving.AddDays(1)] = 'Black Friday'
        }
        'UK' {
            $fixed['11-05'] = 'Guy Fawkes Night'
            $fixed['12-26'] = 'Boxing Day'
            $floating[(Get-CnatHolidayWeekday ([DateTime]::new($Year,5,1)) Monday)] = 'Early May Bank Holiday'
            $floating[(Get-CnatHolidayWeekday ([DateTime]::new($Year,5,31)) Monday -1)] = 'Spring Bank Holiday'
            $floating[(Get-CnatHolidayWeekday ([DateTime]::new($Year,8,31)) Monday -1)] = 'Summer Bank Holiday'
        }
        'JP' {
            $fixed['11-03'] = 'Culture Day'
            $floating[(Get-CnatHolidayWeekday ([DateTime]::new($Year,1,1)) Monday 2)] = 'Coming of Age Day'
            $floating[(Get-CnatHolidayWeekday ([DateTime]::new($Year,7,1)) Monday 3)] = 'Marine Day'
            $floating[(Get-CnatHolidayWeekday ([DateTime]::new($Year,9,1)) Monday 3)] = 'Respect for the Aged Day'
            [pscustomobject]@{ Date=[DateTime]::new($Year,4,29); EndDate=[DateTime]::new($Year,5,5); Name='Golden Week' }
        }
        'CA' {
            $fixed['07-01'] = 'Canada Day'
            $fixed['10-31'] = 'Halloween'
            $fixed['11-11'] = 'Remembrance Day'
            $fixed['12-26'] = 'Boxing Day'
            $floating[(Get-CnatHolidayWeekday ([DateTime]::new($Year,5,24)) Monday -1)] = 'Victoria Day'
            $floating[(Get-CnatHolidayWeekday ([DateTime]::new($Year,10,1)) Monday 2)] = 'Canadian Thanksgiving'
        }
        { $_ -in 'DE','FR','NL' } {
            $fixed['05-01'] = 'Labour Day'
            $fixed['12-26'] = "Boxing Day / St. Stephen's Day"
            if ($Region -eq 'DE') { $fixed['10-03'] = 'German Unity Day' }
            if ($Region -eq 'FR') { $fixed['07-14'] = 'Bastille Day' }
        }
        'SG' { $fixed['08-09'] = 'National Day' }
        'AU' {
            $fixed['01-26'] = 'Australia Day'
            $fixed['04-25'] = 'ANZAC Day'
            $fixed['12-26'] = 'Boxing Day'
        }
    }
    foreach ($entry in $fixed.GetEnumerator()) {
        $month,$day = $entry.Key.Split('-')
        $date = [DateTime]::new($Year,[int]$month,[int]$day)
        [pscustomobject]@{ Date=$date; EndDate=$date; Name=$entry.Value }
    }
    foreach ($entry in $floating.GetEnumerator()) {
        [pscustomobject]@{ Date=$entry.Key; EndDate=$entry.Key; Name=$entry.Value }
    }
}

function Get-CnatNodeCalendar {
    param(
        [string]$NodeTimeZone,
        [DateTimeOffset]$AtUtc,
        [ValidateRange(0,365)][int]$HolidayLookaheadDays = 7
    )
    $node = [TimeZoneInfo]::ConvertTime($AtUtc,(Resolve-CnatUsageTimeZone $NodeTimeZone))
    $region = Get-CnatHolidayRegion $NodeTimeZone
    $today = $node.Date
    $last = $today.AddDays([Math]::Min($HolidayLookaheadDays,([DateTime]::MaxValue.Date - $today).Days))
    $holidays = foreach ($year in ($today.Year..$last.Year)) { Get-CnatLocalHolidays $year $region }
    $todayHolidays = @($holidays | Where-Object { $_.Date -le $today -and $_.EndDate -ge $today } | Sort-Object Date,Name)
    $upcoming = @(foreach ($holiday in ($holidays | Where-Object { $_.Date -gt $today -and $_.Date -le $last } | Sort-Object Date,Name)) {
        [pscustomobject]@{ Date=$holiday.Date; Name=$holiday.Name; DaysAway=($holiday.Date-$today).Days }
    })
    [pscustomobject]@{
        Node=$node
        Beijing=$AtUtc.ToOffset([TimeSpan]::FromHours(8))
        Region=$region
        IsWeekend=$node.DayOfWeek -in 'Saturday','Sunday'
        TodayHolidays=$todayHolidays
        UpcomingHolidays=$upcoming
    }
}

function Format-CnatUsageHours([int[]]$Counts) {
    $active = @(0..23 | Where-Object { $Counts[$_] })
    if (-not $active.Count) { return '暂无记录' }
    $top = $active | Sort-Object @{Expression={ $Counts[$_] };Descending=$true}, @{Expression={ $_ }} | Select-Object -First 6
    $hours = ($top | Sort-Object | ForEach-Object { '{0:00}时×{1}' -f $_,$Counts[$_] }) -join '  '
    if ($active.Count -gt 6) { $hours += "  +$($active.Count - 6) 个时段" }
    $hours
}

function Get-CnatChineseWeekday([DayOfWeek]$Day) {
    switch ($Day) {
        'Sunday'    { '周日' }
        'Monday'    { '周一' }
        'Tuesday'   { '周二' }
        'Wednesday' { '周三' }
        'Thursday'  { '周四' }
        'Friday'    { '周五' }
        'Saturday'  { '周六' }
    }
}

function Write-CnatNightFrequencyCell([string]$Text,[int]$Count) {
    if ($env:WT_SESSION) {
        $esc = [char]27
        $rgb = if ($Count -ge 3) { '242;85;85' } elseif ($Count -eq 2) { '255;159;64' } else { '250;232;130' }
        Write-Host -NoNewline ("$esc[38;2;${rgb}m$Text$esc[0m")
    } else {
        $col = if ($Count -ge 3) { 'Red' } elseif ($Count -eq 2) { 'DarkYellow' } else { 'Yellow' }
        Write-Host -NoNewline $Text -ForegroundColor $col
    }
}

function Write-CnatNodeHistogram {
    param(
        [int[]]$NodeHours,
        [int]$Total,
        [DateTimeOffset]$NodeNow,
        [string]$NodeTimeZone,
        [int]$NightStartHour = 0,
        [int]$NightEndHour = 6
    )
    $rows = 4
    $max = 0
    foreach ($h in 0..23) { if ($NodeHours[$h] -gt $max) { $max = [int]$NodeHours[$h] } }
    $scaleMax = if ($max -gt $rows) { $max } else { $rows }
    Write-Host ("■ 节点作息竖向柱状图（全部历史 {0} 次 · {1} · 夜间 {2:00}:00-{3:00}:00）" -f $Total,$NodeTimeZone,$NightStartHour,$NightEndHour) -ForegroundColor Gray

    for ($r = $rows; $r -ge 1; $r--) {
        $yLabel = if ($max -eq 0) {
            '   '
        } elseif ($max -le $rows) {
            '{0,3}' -f $r
        } elseif ($r -eq $rows) {
            '{0,3}' -f $max
        } elseif ($r -eq 2) {
            '{0,3}' -f [int][Math]::Ceiling($max / 2.0)
        } elseif ($r -eq 1) {
            '  1'
        } else {
            '   '
        }
        Write-Host -NoNewline (" $yLabel │") -ForegroundColor DarkGray
        if ($max -eq 0 -and $r -eq 2) {
            Write-Host '                 （暂无历史记录，首次放行后自动绘制柱状分布）' -ForegroundColor DarkGray
            continue
        }
        foreach ($h in 0..23) {
            $v = [int]$NodeHours[$h]
            $barHeight = if ($v -gt 0) {
                if ($max -le $rows) { $v } else { [Math]::Max(1,[int][Math]::Round(($v / $scaleMax) * $rows)) }
            } else { 0 }
            $isNight = Test-CnatUsageNightHour $h $NightStartHour $NightEndHour
            if ($barHeight -ge $r) {
                if ($isNight) {
                    Write-CnatNightFrequencyCell ' ██' $v
                } else {
                    Write-Host -NoNewline ' ██' -ForegroundColor Cyan
                }
            } else {
                Write-Host -NoNewline '   '
            }
        }
        Write-Host ''
    }

    Write-Host -NoNewline '     └' -ForegroundColor DarkGray
    foreach ($h in 0..23) {
        $isNight = Test-CnatUsageNightHour $h $NightStartHour $NightEndHour
        if ($isNight) {
            Write-Host -NoNewline '━━━' -ForegroundColor DarkYellow
        } else {
            Write-Host -NoNewline '───' -ForegroundColor DarkGray
        }
    }
    Write-Host ''

    Write-Host -NoNewline '      '
    $nowHour = $NodeNow.Hour
    foreach ($h in 0..23) {
        $isNight = Test-CnatUsageNightHour $h $NightStartHour $NightEndHour
        $hdrCol = if ($h -eq $nowHour) {
            'White'
        } elseif ($isNight) { 'DarkYellow' } else { 'DarkGray' }
        Write-Host -NoNewline (' {0:00}' -f $h) -ForegroundColor $hdrCol
    }
    Write-Host ''

    $tag = "▲现在($($NodeNow.ToString('HH:mm')))"
    $nowCol = if (Test-CnatUsageNightHour $nowHour $NightStartHour $NightEndHour) { 'DarkYellow' } else { 'Gray' }
    if ($nowHour -le 18) {
        Write-Host ('      ' + ('   ' * $nowHour) + ' ' + $tag) -ForegroundColor $nowCol
    } else {
        $leftTag = "现在($($NodeNow.ToString('HH:mm')))▲"
        $pos = 6 + ($nowHour * 3) + 2 - 12
        if ($pos -lt 6) { $pos = 6 }
        Write-Host ((' ' * $pos) + $leftTag) -ForegroundColor $nowCol
    }
}

function Write-CnatNodeWindowBands {
    param(
        [object[]]$Windows,
        [int]$NightStartHour = 0,
        [int]$NightEndHour = 6,
        [int]$Threshold = 3
    )
    Write-Host '■ 四窗口节点分布对比（留白=0  ░░低  ▒▒中  ▓▓高  ██峰值；夜间 1淡黄 / 2橙 / 3+红）' -ForegroundColor Gray
    Write-Host -NoNewline '  窗口     总计   夜间 |' -ForegroundColor DarkGray
    foreach ($h in 0..23) {
        $isNight = Test-CnatUsageNightHour $h $NightStartHour $NightEndHour
        Write-Host -NoNewline (' {0:00}' -f $h) -ForegroundColor $(if ($isNight) { 'DarkYellow' } else { 'DarkGray' })
    }
    Write-Host ''
    foreach ($window in $Windows) {
        $labelPadded = switch ($window.Days) {
            0  { '全部    ' }
            90 { '近 90 天' }
            30 { '近 30 天' }
            7  { '近 7 天 ' }
            default { "近 $($window.Days) 天" }
        }
        $nightText = if ($window.Days -eq 7) { "$($window.LateNight)/$Threshold" } else { [string]$window.LateNight }
        $nightCol = if ($window.Days -eq 7 -and $window.LateNight -ge $Threshold) { 'Red' } elseif ($window.LateNight -gt 0) { 'DarkYellow' } else { 'DarkGray' }
        Write-Host -NoNewline ("  $labelPadded {0,4} " -f $window.Total) -ForegroundColor Gray
        Write-Host -NoNewline ('{0,6}' -f $nightText) -ForegroundColor $nightCol
        Write-Host -NoNewline ' |' -ForegroundColor DarkGray

        $counts = $window.NodeHours
        $rowMax = 0
        foreach ($h in 0..23) { if ($counts[$h] -gt $rowMax) { $rowMax = [int]$counts[$h] } }
        foreach ($h in 0..23) {
            $v = [int]$counts[$h]
            $isNight = Test-CnatUsageNightHour $h $NightStartHour $NightEndHour
            if ($v -eq 0) {
                if ($isNight) {
                    Write-Host -NoNewline ' __' -ForegroundColor DarkGray
                } else {
                    Write-Host -NoNewline '   '
                }
            } else {
                $ratio = if ($rowMax -gt 0) { $v / $rowMax } else { 1.0 }
                $glyph = if ($ratio -gt 0.85) { ' ██' } elseif ($ratio -gt 0.55) { ' ▓▓' } elseif ($ratio -gt 0.25) { ' ▒▒' } else { ' ░░' }
                if ($isNight) {
                    Write-CnatNightFrequencyCell $glyph $v
                } else {
                    $col = if ($ratio -gt 0.55) { 'Cyan' } else { 'DarkCyan' }
                    Write-Host -NoNewline $glyph -ForegroundColor $col
                }
            }
        }
        Write-Host ''
    }
}

function Write-CnatNightProgressBar {
    param(
        [int]$Count,
        [int]$Threshold,
        [int]$Days = 7,
        [int]$NightStartHour = 0,
        [int]$NightEndHour = 6
    )
    $width = 18
    $ratio = if ($Threshold -gt 0) { [Math]::Min(1.0, ($Count / [double]$Threshold)) } else { 0.0 }
    $filled = [int][Math]::Round($ratio * $width)
    if ($Count -gt 0 -and $filled -eq 0) { $filled = 1 }
    $barFill = '█' * $filled
    $barEmpty = '░' * ($width - $filled)
    $barCol = if ($Count -ge $Threshold) { 'Red' } elseif ($Count -ge [Math]::Max(1, $Threshold - 1)) { 'DarkYellow' } else { 'DarkCyan' }
    $textCol = if ($Count -ge $Threshold) { 'Red' } elseif ($Count -ge [Math]::Max(1, $Threshold - 1)) { 'DarkYellow' } else { 'Gray' }
    $statusTag = if ($Count -ge $Threshold) { '已达提醒阈值' } elseif ($Count -eq ($Threshold - 1)) { '临近阈值' } else { '节律正常' }
    Write-Host -NoNewline ("  近{0}天夜间进度 : [" -f $Days) -ForegroundColor Gray
    if ($barFill) { Write-Host -NoNewline $barFill -ForegroundColor $barCol }
    if ($barEmpty) { Write-Host -NoNewline $barEmpty -ForegroundColor DarkGray }
    Write-Host -NoNewline '] ' -ForegroundColor Gray
    Write-Host ("{0} / {1} 次  ({2} · 夜间 {3:00}:00-{4:00}:00)" -f $Count,$Threshold,$statusTag,$NightStartHour,$NightEndHour) -ForegroundColor $textCol
}

function Write-CnatUsageBriefing {
    [CmdletBinding()]
    param(
        [string]$HistoryPath = $CnatUsageHistoryPath,
        [string]$NodeTimeZone,
        [DateTimeOffset]$AtUtc = [DateTimeOffset]::UtcNow,
        [ValidateRange(1,3650)][int]$Days = 7,
        [int]$NightStartHour = 0,[int]$NightEndHour = 6,
        [ValidateRange(1,9999)][int]$Threshold = 3,
        [ValidateRange(0,365)][int]$HolidayLookaheadDays = 7,
        [switch]$EnableEarlyAlert,
        [switch]$NoNotification,
        [switch]$PassThru
    )
    $history = Read-CnatUsageHistory $HistoryPath
    $distribution = Get-CnatUsageDistribution $history.Records $AtUtc $Days $NightStartHour $NightEndHour
    if (-not $NodeTimeZone) {
        $NodeTimeZone = if ($distribution.Latest) { $distribution.Latest.nodeTimeZone } else { 'America/New_York' }
    }
    $calendar = Get-CnatNodeCalendar $NodeTimeZone $AtUtc $HolidayLookaheadDays
    $currentIsNight = Test-CnatUsageNightHour $calendar.Node.Hour $NightStartHour $NightEndHour
    $existingNight = [int]$distribution.AlertLateNight
    $projectedNight = if ($currentIsNight) { $existingNight + 1 } else { $existingNight }
    $earlyAlert = $false

    if ($EnableEarlyAlert -and (($currentIsNight -and $projectedNight -ge $Threshold) -or $existingNight -ge $Threshold)) {
        $earlyAlert = $true
        $recentNight = @(Get-CnatRecentNightSessions $history.Records $AtUtc $Days $NightStartHour $NightEndHour)
        if ($currentIsNight -and $projectedNight -ge $Threshold) {
            $alertMsg = "当前节点时间 $($calendar.Node.ToString('HH:mm')) 处于夜间 [{0:00}:00, {1:00}:00)，本次启动将达到近 $Days 天第 $projectedNight / $Threshold 次！" -f $NightStartHour,$NightEndHour
        } else {
            $alertMsg = "近 $Days 天已有 $existingNight 次节点夜间使用（阈值 $Threshold 次），请注意节点作息节律！"
        }
        Write-Host '================================================================================' -ForegroundColor Red
        Write-Host "[LATE-NIGHT 提前提醒] $alertMsg" -ForegroundColor Yellow
        foreach ($record in ($recentNight | Select-Object -First 5)) {
            Write-Host "  历史夜间: 节点 $($record.startNodeLocal.Substring(0,16).Replace('T',' ')) ($($record.nodeTimeZone))" -ForegroundColor Gray
        }
        Write-Host '================================================================================' -ForegroundColor Red
        if (-not $NoNotification) { Send-CnatUsageNotification 'C-NAT 节点夜间提前提醒' $alertMsg }
    }

    if ($history.Skipped) { Write-Warning "Ignored $($history.Skipped) invalid usage history line(s)." -WarningAction Continue }

    Write-Host '================================================================================' -ForegroundColor DarkGray
    Write-CnatNodeHistogram -NodeHours $distribution.Windows[0].NodeHours -Total $distribution.Windows[0].Total -NodeNow $calendar.Node -NodeTimeZone $NodeTimeZone -NightStartHour $NightStartHour -NightEndHour $NightEndHour
    Write-CnatNodeWindowBands -Windows $distribution.Windows -NightStartHour $NightStartHour -NightEndHour $NightEndHour -Threshold $Threshold
    if ($Days -ne 7) { Write-Host "  夜间提醒窗口 $Days 天 | $($distribution.AlertLateNight) / $Threshold" -ForegroundColor Gray }

    Write-Host '■ 当前节点状态与日历' -ForegroundColor Gray
    Write-CnatNightProgressBar -Count $existingNight -Threshold $Threshold -Days $Days -NightStartHour $NightStartHour -NightEndHour $NightEndHour
    $wk = Get-CnatChineseWeekday $calendar.Node.DayOfWeek
    $nodeDate = "{0} ({1}) " -f $calendar.Node.ToString('yyyy-MM-dd',[Globalization.CultureInfo]::InvariantCulture),$wk
    $nodeClock = $calendar.Node.ToString('HH:mm',[Globalization.CultureInfo]::InvariantCulture)
    $nodeOffset = $calendar.Node.ToString("'UTC'zzz",[Globalization.CultureInfo]::InvariantCulture)
    Write-Host -NoNewline "  当前节点时间  : $nodeDate" -ForegroundColor Gray
    Write-Host -NoNewline $nodeClock -ForegroundColor Green
    if ($currentIsNight) {
        Write-Host -NoNewline " $nodeOffset ($NodeTimeZone)  " -ForegroundColor Gray
        Write-Host '[当前处于节点夜间]' -ForegroundColor DarkYellow
    } else {
        Write-Host " $nodeOffset ($NodeTimeZone)  [白天常规时段]" -ForegroundColor Gray
    }
    if ($calendar.IsWeekend) {
        Write-Host -NoNewline '  [节点周末]    : 今天是节点当地' -ForegroundColor Gray
        Write-Host -NoNewline $wk -ForegroundColor Green
        Write-Host ' — 可结合周末生活节奏自然和 Claude 聊聊！' -ForegroundColor Gray
    } elseif ($calendar.Node.DayOfWeek -eq 'Friday') {
        Write-Host -NoNewline '  [周末预告]    : 明天就是节点当地' -ForegroundColor Gray
        Write-Host -NoNewline '周末（周六）' -ForegroundColor Green
        Write-Host ' — 可提前和 Claude 聊聊周末安排。' -ForegroundColor Gray
    }
    if ($calendar.TodayHolidays.Count) {
        Write-Host -NoNewline '  [节点节日]    : 今天是 ' -ForegroundColor Gray
        for ($i = 0; $i -lt $calendar.TodayHolidays.Count; $i++) {
            if ($i -gt 0) { Write-Host -NoNewline '、' -ForegroundColor Gray }
            Write-Host -NoNewline $calendar.TodayHolidays[$i].Name -ForegroundColor Green
        }
        Write-Host ' — 可自然和 Claude 聊聊节日相关话题！' -ForegroundColor Gray
    }
    if ($calendar.UpcomingHolidays.Count) {
        Write-Host -NoNewline "  [节日预告]    : 未来 $HolidayLookaheadDays 天：" -ForegroundColor Gray
        for ($i = 0; $i -lt $calendar.UpcomingHolidays.Count; $i++) {
            $holiday = $calendar.UpcomingHolidays[$i]
            if ($i -gt 0) { Write-Host -NoNewline '、' -ForegroundColor Gray }
            Write-Host -NoNewline ('{0:MM-dd} ' -f $holiday.Date) -ForegroundColor Gray
            Write-Host -NoNewline $holiday.Name -ForegroundColor Green
            Write-Host -NoNewline ('（{0} 天后）' -f $holiday.DaysAway) -ForegroundColor Gray
        }
        Write-Host ' — 可提前留意节日话题。' -ForegroundColor Gray
    }
    Write-Host '================================================================================' -ForegroundColor DarkGray
    if ($PassThru) {
        [pscustomobject]@{ Records=$history.Records; Skipped=$history.Skipped; EarlyAlert=$earlyAlert; Calendar=$calendar }
    }
}

function Send-CnatUsageNotification([string]$Title,[string]$Message) {
    if (-not [Environment]::UserInteractive) { return }
    try {
        [void][Windows.UI.Notifications.ToastNotificationManager,Windows.UI.Notifications,ContentType=WindowsRuntime]
        [void][Windows.UI.Notifications.ToastNotification,Windows.UI.Notifications,ContentType=WindowsRuntime]
        [void][Windows.Data.Xml.Dom.XmlDocument,Windows.Data.Xml.Dom.XmlDocument,ContentType=WindowsRuntime]
        $titleXml = [Security.SecurityElement]::Escape($Title)
        $messageXml = [Security.SecurityElement]::Escape($Message)
        $xml = [Windows.Data.Xml.Dom.XmlDocument]::new()
        $xml.LoadXml("<toast><visual><binding template='ToastGeneric'><text>$titleXml</text><text>$messageXml</text></binding></visual></toast>")
        $toast = [Windows.UI.Notifications.ToastNotification]::new($xml)
        $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show($toast)
        return
    } catch {
        $icon = $null
        try {
            Add-Type -AssemblyName System.Windows.Forms
            $icon = [Windows.Forms.NotifyIcon]::new()
            $icon.Icon = [Drawing.SystemIcons]::Warning
            $icon.Visible = $true
            $icon.ShowBalloonTip(4000,$Title,$Message,[Windows.Forms.ToolTipIcon]::Warning)
            # Keep the icon alive briefly so the Windows shell receives the balloon.
            Start-Sleep -Milliseconds 1500
        } catch { Write-Warning 'Windows could not display the C-NAT habit notification.' -WarningAction Continue }
        finally {
            if ($null -ne $icon) { try { $icon.Dispose() } catch {} }
        }
    }
}

function Write-CnatUsageReport($Result,[int]$Days,[int]$Threshold,[switch]$NoNotification) {
    if ($Result.Skipped) { Write-Warning "Ignored $($Result.Skipped) invalid usage history line(s)." -WarningAction Continue }
    $session = $Result.Session
    $count = $Result.Recent.Count
    if ($session.status -ceq 'active') {
        $nodeStart = $session.startNodeLocal.Substring(0,16).Replace('T',' ') + ' ' + $session.startNodeLocal.Substring(27)
        Write-Host "[HABITS] 节点上机 $nodeStart ($($session.nodeTimeZone)) | 近$($Days)天夜间 $count / $Threshold"
    } else {
        $nodeEnd = if ($session.endNodeLocal) { $session.endNodeLocal.Substring(0,16).Replace('T',' ') + ' ' + $session.endNodeLocal.Substring(27) } else { '-' }
        Write-Host "[HABITS] 本次在线 $($session.durationMinutes) min ($($session.stopReason)) | 节点下机 $nodeEnd | 近$($Days)天夜间 $count / $Threshold"
    }
    if ($Result.Alert) {
        $message = "近 $Days 天已有 $count 次节点夜间使用（阈值 $Threshold 次）。"
        Write-Host "[LATE-NIGHT] $message" -ForegroundColor Yellow
        foreach ($record in ($Result.Recent | Select-Object -First 5)) {
            Write-Host "  节点 $($record.startNodeLocal.Substring(0,16).Replace('T',' ')) ($($record.nodeTimeZone))" -ForegroundColor Yellow
        }
        if (-not $NoNotification) { Send-CnatUsageNotification 'C-NAT 节点夜间提醒' $message }
    }
}

function Start-CnatUsageSession {
    param(
        [Parameter(Mandatory)][string]$NodeTimeZone,
        [DateTimeOffset]$AtUtc = [DateTimeOffset]::UtcNow,
        [string]$HistoryPath = $CnatUsageHistoryPath,
        [ValidateRange(1,3650)][int]$Days = 7,
        [int]$NightStartHour = 0,[int]$NightEndHour = 6,
        [ValidateRange(1,9999)][int]$Threshold = 3,
        [switch]$AlreadyAlerted,
        [switch]$NoNotification
    )
    $zone = Resolve-CnatUsageTimeZone $NodeTimeZone
    $time = Get-CnatUsageRecordTimes $AtUtc $zone
    $reason = Get-CnatUsageNightReason $AtUtc $AtUtc $zone $NightStartHour $NightEndHour
    $result = Invoke-CnatUsageHistoryWrite $HistoryPath {
        param($path)
        $history = Read-CnatUsageHistory $path
        foreach ($stale in $history.Records) {
            if ($stale.status -ceq 'active') { $stale.status = 'unclosed' }
        }
        $session = [pscustomobject][ordered]@{
            schema=1; sessionId=[Guid]::NewGuid().ToString('N'); status='active'
            startUtc=$time.Utc; startBeijing=$time.Beijing; startNodeLocal=$time.Node; nodeTimeZone=$NodeTimeZone
            endUtc=$null; endBeijing=$null; endNodeLocal=$null; durationMinutes=$null; stopReason=$null
            lateNight=($reason -cne 'outside_window'); lateNightReason=$reason; alertedAtStart=$false; alertedAtStop=$false
        }
        $records = @($history.Records) + $session
        $recent = @(Get-CnatRecentNightSessions $records $AtUtc $Days $NightStartHour $NightEndHour)
        $shouldAlert = $session.lateNight -and $recent.Count -ge $Threshold
        $session.alertedAtStart = $shouldAlert -or ($AlreadyAlerted -and $session.lateNight)
        Write-CnatUsageHistory $path $records
        [pscustomobject]@{ Session=$session; Recent=$recent; Alert=($shouldAlert -and -not $AlreadyAlerted); Skipped=$history.Skipped }
    }
    Write-CnatUsageReport $result $Days $Threshold -NoNotification:($NoNotification -or $AlreadyAlerted)
    $result
}

function Stop-CnatUsageSession {
    param(
        [Parameter(Mandatory)][ValidateSet('normal','abnormal_cleanup')][string]$StopReason,
        [DateTimeOffset]$AtUtc = [DateTimeOffset]::UtcNow,
        [string]$HistoryPath = $CnatUsageHistoryPath,
        [ValidateRange(1,3650)][int]$Days = 7,
        [int]$NightStartHour = 0,[int]$NightEndHour = 6,
        [ValidateRange(1,9999)][int]$Threshold = 3,
        [switch]$NoNotification
    )
    Assert-CnatUsageWindow $NightStartHour $NightEndHour
    $result = Invoke-CnatUsageHistoryWrite $HistoryPath {
        param($path)
        $history = Read-CnatUsageHistory $path
        $session = $history.Records | Where-Object { $_.status -ceq 'active' } | Sort-Object startUtc -Descending | Select-Object -First 1
        if ($null -eq $session) { return }
        $start = ConvertFrom-CnatUsageTimestamp $session.startUtc
        $zone = Resolve-CnatUsageTimeZone $session.nodeTimeZone
        $reason = Get-CnatUsageNightReason $start $AtUtc $zone $NightStartHour $NightEndHour
        $startWasInWindow = (Get-CnatUsageNightReason $start $start $zone $NightStartHour $NightEndHour) -ceq 'start_in_window'
        $newOverlap = -not $session.lateNight -and -not $startWasInWindow -and $reason -cne 'outside_window'
        $time = Get-CnatUsageRecordTimes $AtUtc $zone
        $session.status = 'closed'
        $session.endUtc = $time.Utc
        $session.endBeijing = $time.Beijing
        $session.endNodeLocal = $time.Node
        $session.durationMinutes = [Math]::Round(($AtUtc - $start).TotalMinutes,2)
        $session.stopReason = $StopReason
        $session.lateNight = $reason -cne 'outside_window'
        $session.lateNightReason = $reason
        $recent = @(Get-CnatRecentNightSessions $history.Records $AtUtc $Days $NightStartHour $NightEndHour)
        $session.alertedAtStop = -not $session.alertedAtStart -and $newOverlap -and $recent.Count -ge $Threshold
        Write-CnatUsageHistory $path $history.Records
        [pscustomobject]@{ Session=$session; Recent=$recent; Alert=$session.alertedAtStop; Skipped=$history.Skipped }
    }
    if ($null -ne $result) {
        Write-CnatUsageReport $result $Days $Threshold -NoNotification:$NoNotification
        $result
    }
}
