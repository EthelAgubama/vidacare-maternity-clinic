# VidaCare: move existing midwife-department visits out of vidacare-patient-records
# into vidacare-midwife-visits, so clinicians cannot read them.
#
# Run from the terraform folder, AFTER 'terraform apply' has created the new table.
#   .\move-midwife-visits.ps1 -Mode Show      (default: read only, lists what would move)
#   .\move-midwife-visits.ps1 -Mode Copy      (copies; originals stay where they are)
#   .\move-midwife-visits.ps1 -Mode Verify    (checks every copy is in the new table)
#   .\move-midwife-visits.ps1 -Mode Cleanup   (deletes originals, only after a clean Verify and a typed confirmation)
param([ValidateSet('Show', 'Copy', 'Verify', 'Cleanup')][string]$Mode = 'Show')

$env:AWS_PROFILE = 'vidacare-prod'
$region = 'us-east-1'
$src = 'vidacare-patient-records'
$dst = 'vidacare-midwife-visits'
$services = 'antenatal', 'postnatal', 'family-planning', 'child-welfare', 'labour-delivery'

$tmp = Join-Path $env:TEMP 'vidacare-mv'
New-Item -ItemType Directory -Force $tmp | Out-Null
$tmpUrl = $tmp -replace '\\', '/'
$utf8 = New-Object System.Text.UTF8Encoding $false

function Write-Json($path, $obj) {
    [System.IO.File]::WriteAllText($path, ($obj | ConvertTo-Json -Depth 20 -Compress), $utf8)
}

# 1. Find every visit row in the patient records table
[System.IO.File]::WriteAllText("$tmp\vals.json", '{":v":{"S":"visit#"}}', $utf8)
Write-Host 'Reading visits from the patient records table...'
$raw = aws dynamodb scan --table-name $src --region $region --filter-expression 'begins_with(record_type, :v)' --expression-attribute-values "file://$tmpUrl/vals.json" --output json
if ($LASTEXITCODE -ne 0) { Write-Host 'Could not read the table. Check: $env:AWS_PROFILE and that you are in the VidaCare account.' -ForegroundColor Red; exit 1 }
$all = @(($raw -join "`n" | ConvertFrom-Json).Items)
$mine = @($all | Where-Object { $services -contains $_.service.S })

Write-Host ''
Write-Host ("Visit rows in total: {0}" -f $all.Count)
Write-Host ("Midwife-department visits to move: {0}" -f $mine.Count) -ForegroundColor Yellow
$mine | Group-Object { $_.service.S } | ForEach-Object { Write-Host ("   {0,-18} {1}" -f $_.Name, $_.Count) }
Write-Host ("OPD and other visits that stay: {0}" -f ($all.Count - $mine.Count))

if ($Mode -eq 'Show') { Write-Host ''; Write-Host 'Read only. Nothing was changed. Next: -Mode Copy'; exit 0 }

function Key-File($it, $name) {
    $p = "$tmp\$name.json"
    Write-Json $p ([ordered]@{ patient_id = $it.patient_id; record_type = $it.record_type })
    return "file://$tmpUrl/$name.json"
}

# 2. Copy: put each row in the new table (safe to run again; a row already there is skipped)
if ($Mode -eq 'Copy') {
    $backup = Join-Path ([Environment]::GetFolderPath('MyDocuments')) ("vidacare-midwife-visits-backup-{0}.json" -f (Get-Date -Format 'yyyyMMdd-HHmm'))
    [System.IO.File]::WriteAllText($backup, ($mine | ConvertTo-Json -Depth 20), $utf8)
    Write-Host "Backup of these rows saved to: $backup"
    $copied = 0; $already = 0; $failed = 0
    foreach ($it in $mine) {
        $p = "$tmp\item.json"
        Write-Json $p $it
        $out = aws dynamodb put-item --table-name $dst --region $region --item "file://$tmpUrl/item.json" --condition-expression 'attribute_not_exists(record_type)' 2>&1
        if ($LASTEXITCODE -eq 0) { $copied++ }
        elseif ("$out" -match 'ConditionalCheckFailed') { $already++ }
        else { $failed++; Write-Host ("FAILED: {0} {1}: {2}" -f $it.patient_id.S, $it.record_type.S, $out) -ForegroundColor Red }
    }
    Write-Host ("Copied {0}, already there {1}, failed {2}" -f $copied, $already, $failed)
    if ($failed -gt 0) { exit 1 }
    Write-Host 'Next: -Mode Verify'
    exit 0
}

# 3. Verify (also runs before Cleanup)
$missing = 0
foreach ($it in $mine) {
    $kf = Key-File $it 'key'
    $got = aws dynamodb get-item --table-name $dst --region $region --key $kf --output json 2>&1
    $row = $null
    if ($LASTEXITCODE -eq 0) { $row = ($got -join "`n" | ConvertFrom-Json).Item }
    if (-not $row -or $row.visit_id.S -ne $it.visit_id.S -or $row.entered_at.S -ne $it.entered_at.S) {
        $missing++; Write-Host ("MISSING or different in the new table: {0} {1}" -f $it.patient_id.S, $it.record_type.S) -ForegroundColor Red
    }
}
if ($missing -gt 0) { Write-Host ("{0} row(s) are not safely copied. Nothing deleted. Run -Mode Copy again." -f $missing) -ForegroundColor Red; exit 1 }
Write-Host ("Verified: all {0} midwife visits are in {1}." -f $mine.Count, $dst) -ForegroundColor Green
if ($Mode -eq 'Verify') { Write-Host 'Next, after you have checked the portal: -Mode Cleanup'; exit 0 }

# 4. Cleanup: remove the originals so clinicians can no longer read them
Write-Host ''
Write-Host ("This will DELETE {0} midwife visit rows from {1}. The copies in {2} stay." -f $mine.Count, $src, $dst) -ForegroundColor Yellow
$yes = Read-Host 'Type DELETE to continue'
if ($yes -ne 'DELETE') { Write-Host 'Cancelled. Nothing deleted.'; exit 0 }
$deleted = 0
foreach ($it in $mine) {
    $kf = Key-File $it 'key'
    aws dynamodb delete-item --table-name $src --region $region --key $kf | Out-Null
    if ($LASTEXITCODE -eq 0) { $deleted++ } else { Write-Host ("Could not delete {0} {1}" -f $it.patient_id.S, $it.record_type.S) -ForegroundColor Red }
}
Write-Host ("Deleted {0} of {1}." -f $deleted, $mine.Count)
