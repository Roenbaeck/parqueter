<#
.SYNOPSIS
    End-to-end test of --max-file-size: the output is split into several complete Parquet files that together hold exactly
    the rows of the input, in order, with nothing left behind when a run fails or is repeated.

.PARAMETER Exe
    Path to parqueter.exe. If omitted, the project is built and run with the dotnet CLI (works on Linux too).
#>
[CmdletBinding()]
param([string] $Exe)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/TestHelpers.ps1"
Initialize-Runner $Exe
$work = New-WorkDirectory 'test-split'

$rowCount = 6000
$random = New-Object System.Random 12345
$text = {
    $bytes = New-Object byte[] 16
    $random.NextBytes($bytes)
    ([BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
}

$csv = Join-Path $work 'in.csv'
$builder = New-Object System.Text.StringBuilder
[void]$builder.Append("Id,Text,Amount`n")
for ($n = 1; $n -le $rowCount; $n++) { [void]$builder.Append("$n,$(& $text),$($n % 977).25`n") }
[IO.File]::WriteAllText($csv, $builder.ToString(), (New-Object Text.UTF8Encoding $false))

function Get-Parts {
    param([string] $Stem)
    @(Get-ChildItem $work -File | Where-Object { $_.Name -match "^$([regex]::Escape($Stem))_\d{4,}_of_\d{4,}\.parquet$" } | Sort-Object Name)
}

# Reads every part back with "inspect" and returns what is in it.
function Read-Parts {
    param($Parts)
    foreach ($part in $Parts) {
        $i = Invoke-Parqueter inspect $part.FullName --rows 0 --stats
        $found = [regex]::Match($i.Text, '(?m)^rows: (\d+)\s*$')
        if (-not $found.Success) { throw "cannot read $($part.Name): $($i.Text)" }
        $rows = [long]$found.Groups[1].Value
        $min = $null; $max = $null
        $stats = [regex]::Match($i.Text, '(?m)^\s+Id\s+nulls=\d+ min=(\d+) max=(\d+)')
        if ($stats.Success) { $min = [long]$stats.Groups[1].Value; $max = [long]$stats.Groups[2].Value }
        [pscustomobject]@{ Name = $part.Name; Bytes = $part.Length; Rows = $rows; Min = $min; Max = $max; Text = $i.Text }
    }
}

# --- 1. A CSV split in several files ----------------------------------------
Write-Host 'csv --max-file-size'
$max = 100KB
$r = Invoke-Parqueter csv $csv (Join-Path $work 'split.parquet') --max-file-size $max --row-group-size 250
Assert-True ($r.ExitCode -eq 0) 'csv exits with 0'
if ($r.ExitCode -ne 0) { Write-Host $r.Text }
$parts = Get-Parts 'split'
$count = $parts.Count
Assert-True ($count -ge 2) "the rows are spread over several files ($count)"
Assert-True (-not (Test-Path (Join-Path $work 'split.parquet'))) 'there is no file with the plain name'
Assert-Match $r.Text "wrote $rowCount rows to $count files" 'the report says how many rows and files'
$expected = 1..$count | ForEach-Object { 'split_{0:D4}_of_{1:D4}.parquet' -f $_, $count }
Assert-True ((($parts | ForEach-Object Name) -join ',') -eq ($expected -join ',')) 'the files are numbered 1 to n and say how many there are'
Assert-True (@(Get-ChildItem $work -File -Filter '*.tmp').Count -eq 0) 'no temporary file is left'

$read = @(Read-Parts $parts)
Assert-True ((($read | Measure-Object Rows -Sum).Sum) -eq $rowCount) 'the files hold all the rows, no more and no less'
$contiguous = $read[0].Min -eq 1 -and $read[-1].Max -eq $rowCount
for ($k = 1; $k -lt $read.Count; $k++) { if ($read[$k].Min -ne $read[$k - 1].Max + 1) { $contiguous = $false } }
Assert-True $contiguous 'the rows keep their order: every file continues where the one before ended'
$tooBig = @($read | Where-Object { $_.Bytes -gt $max })
Assert-True ($tooBig.Count -eq 0) "no file is bigger than the size ($(($read | ForEach-Object { $_.Bytes }) -join ', ') bytes of $max)"
$tooSmall = @($read | Select-Object -SkipLast 1 | Where-Object { $_.Bytes -lt $max / 2 })
Assert-True ($tooSmall.Count -eq 0) 'every file but the last is more than half of the size'
$schemas = @($read | ForEach-Object { ($_.Text -split "`n" | Where-Object { $_ -match '^\s+(Id|Text|Amount)\s+\S+\s+(required|optional)$' }) -join '|' } | Select-Object -Unique)
Assert-True ($schemas.Count -eq 1) 'every file has the same schema'
Assert-Match $read[0].Text '(?m)^\s+Id\s+int32\s+required' 'and the schema is the inferred one'

# --- 2. Repeating the run ----------------------------------------------------
Write-Host 'Repeating a run'
$before = (Get-Parts 'split' | ForEach-Object { "$($_.Name):$($_.Length)" }) -join ','
$r = Invoke-Parqueter csv $csv (Join-Path $work 'split.parquet') --max-file-size $max --row-group-size 250
Assert-True ($r.ExitCode -ne 0) 'a second run without --force is refused'
Assert-Match $r.Text '--force' 'and says what to do'
$after = (Get-Parts 'split' | ForEach-Object { "$($_.Name):$($_.Length)" }) -join ','
Assert-True ($after -eq $before) 'and leaves the files as they were'

# A file of another origin that looks a bit like a part is not a part.
$other = Join-Path $work 'split_2024.parquet'
[IO.File]::WriteAllText($other, 'not a part')
$r = Invoke-Parqueter csv $csv (Join-Path $work 'split.parquet') --max-file-size 1MB --force
Assert-True ($r.ExitCode -eq 0) 'with --force and a bigger size the run succeeds'
$parts = Get-Parts 'split'
Assert-True ($parts.Count -eq 1) 'and the new run makes one file'
Assert-True ($parts[0].Name -eq 'split_0001_of_0001.parquet') 'a single file is still numbered, so a loader can always use one pattern'
Assert-True (@(Get-ChildItem $work -File -Filter 'split_*_of_*').Count -eq 1) 'the leftover parts of the earlier run are gone'
Assert-True ((Get-Content $other -Raw) -eq 'not a part') 'a file that merely looks similar is not touched'
Assert-Match (Invoke-Parqueter inspect $parts[0].FullName --rows 0).Text "rows: $rowCount" 'all rows are in the one file'

# --- 3. The size option itself -----------------------------------------------
Write-Host 'Sizes'
foreach ($bad in 'abc', '0', '-5', '10XB') {
    $r = Invoke-Parqueter csv $csv (Join-Path $work 'size.parquet') --max-file-size $bad --force
    Assert-True ($r.ExitCode -ne 0) "--max-file-size '$bad' is refused"
}
foreach ($good in '1MB', '1.5MB', '2MiB', '1024KB', '5000000', '1GB') {
    $r = Invoke-Parqueter csv $csv (Join-Path $work 'size.parquet') --max-file-size $good --force
    Assert-True ($r.ExitCode -eq 0) "--max-file-size $good is accepted"
}
Assert-True (-not (Test-Path (Join-Path $work 'size.parquet'))) 'a refused or accepted size never makes the plain name'

# A row group bigger than the size cannot be split: one file per row group, and a warning.
$r = Invoke-Parqueter csv $csv (Join-Path $work 'tiny.parquet') --max-file-size 1KB --row-group-size 1000
Assert-True ($r.ExitCode -eq 0) 'a size smaller than a row group still works'
Assert-Match $r.Text 'warning: one row group is' 'and warns that the files are bigger than the size'
$tiny = @(Get-Parts 'tiny')
Assert-True ($tiny.Count -eq 6) 'with one file per row group (6000 rows in groups of 1000)'
Assert-True ((($tiny | ForEach-Object { (Read-Parts @($_)).Rows }) | Measure-Object -Sum).Sum -eq $rowCount) 'and all rows are there'

# --- 4. No rows ---------------------------------------------------------------
Write-Host 'No rows'
$empty = Join-Path $work 'empty.csv'
[IO.File]::WriteAllText($empty, "Id,Text`n", (New-Object Text.UTF8Encoding $false))
$schemaFile = Join-Path $work 'empty-schema.json'
'{"columns":[{"name":"Id","type":"int32","nullable":false},{"name":"Text","type":"string"}]}' | Set-Content $schemaFile -Encoding utf8
$r = Invoke-Parqueter csv $empty (Join-Path $work 'empty.parquet') --schema $schemaFile --max-file-size 1MB
Assert-True ($r.ExitCode -eq 0) 'a CSV with only a header works'
$parts = Get-Parts 'empty'
Assert-True ($parts.Count -eq 1) 'it gives one file with the schema'
Assert-Match (Invoke-Parqueter inspect $parts[0].FullName --rows 0).Text '(?s)rows: 0.*Id\s+int32\s+required' 'with no rows'

# --- 5. A failure leaves nothing -----------------------------------------------
Write-Host 'Failure half way'
$badLines = New-Object System.Collections.Generic.List[string]
$badLines.Add('Id,Text')
for ($n = 1; $n -le 5000; $n++) { $badLines.Add("$n,row$n") }
$badLines.Add('oops,row')
[IO.File]::WriteAllText((Join-Path $work 'bad.csv'), ($badLines -join "`n") + "`n", (New-Object Text.UTF8Encoding $false))
$r = Invoke-Parqueter csv (Join-Path $work 'bad.csv') (Join-Path $work 'bad.parquet') --schema $schemaFile --max-file-size 20KB --row-group-size 200
Assert-True ($r.ExitCode -ne 0) 'a value that does not fit stops the run'
Assert-Match $r.Text "line 5002, column 'Id'" 'and is reported with its line and column'
Assert-True (@(Get-ChildItem $work -File | Where-Object { $_.Name -like 'bad.parquet*' -or $_.Name -like 'bad_*' }).Count -eq 0) 'no part and no temporary file is left, although earlier parts were complete'

# --- 6. JSON Lines on stdin -----------------------------------------------------
Write-Host 'jsonl --max-file-size'
$lines = New-Object System.Collections.Generic.List[string]
$lines.Add('{"columns":[{"name":"Id","type":"int32","nullable":false},{"name":"Text","type":"string"}]}')
for ($n = 1; $n -le $rowCount; $n++) { $lines.Add("[$n,`"$(& $text)`"]") }
$r = Invoke-ParqueterWithInput $lines.ToArray() @('jsonl', '-', (Join-Path $work 'lines.parquet'), '--max-file-size', '60KB', '--row-group-size', '250')
Assert-True ($r.ExitCode -eq 0) 'jsonl exits with 0'
$read = @(Read-Parts (Get-Parts 'lines'))
Assert-True ($read.Count -ge 2) "jsonl is split too ($($read.Count) files)"
Assert-True ((($read | Measure-Object Rows -Sum).Sum) -eq $rowCount -and $read[0].Min -eq 1 -and $read[-1].Max -eq $rowCount) 'with every row exactly once and in order'

Complete-Tests
