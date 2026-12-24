#Requires -Version 5.1
# PC TuneUp の自動テスト。Windows でも Linux/macOS の pwsh でも実行できる部分だけを検証する。
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\Invoke-Tests.ps1
param()
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$script:Pass = 0; $script:Fail = 0

function Assert {
    param([bool]$Condition, [string]$Name)
    if ($Condition) { $script:Pass++; Write-Host "  ok   $Name" -ForegroundColor Green }
    else { $script:Fail++; Write-Host "  FAIL $Name" -ForegroundColor Red }
}

# ---- 1. 構文 ---------------------------------------------------------
Write-Host '[構文チェック]'
$files = @(Get-ChildItem -LiteralPath $root -Recurse -Filter '*.ps1' | Where-Object { $_.FullName -notmatch 'node_modules' })
foreach ($f in $files) {
    $tokens = $null; $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errors) | Out-Null
    Assert ($errors.Count -eq 0) "$($f.Name) を解析できる"
    foreach ($e in $errors) { Write-Host "       $($e.Extent.StartLineNumber): $($e.Message)" -ForegroundColor Red }
    $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
    Assert ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) "$($f.Name) は UTF-8 BOM 付き (Windows PowerShell 5.1 で日本語が化けない)"
}
$xaml = Join-Path $root 'gui\MainWindow.xaml'
try { [xml](Get-Content -LiteralPath $xaml -Raw -Encoding UTF8) | Out-Null; Assert $true 'MainWindow.xaml は整形式 XML' } catch { Assert $false "MainWindow.xaml: $($_.Exception.Message)" }

# ---- 2. 読み込みと登録 -------------------------------------------------
Write-Host '[チェック項目の登録]'
. (Join-Path $root 'lib\Core.ps1')
Import-Checks
$checks = @($Global:PCTuneUp.Checks.Values)
Assert ($checks.Count -ge 35) "チェック項目が 35 件以上ある ($($checks.Count) 件)"
$ids = $checks | ForEach-Object { $_.Id }
Assert (($ids | Sort-Object -Unique).Count -eq $ids.Count) 'ID が一意'
$badGroup = @($checks | Where-Object { -not $Global:PCTuneUp.Groups.Contains($_.Group) })
Assert ($badGroup.Count -eq 0) 'すべてのグループが定義済み'
$badScan = @($checks | Where-Object { $_.Scan -isnot [scriptblock] })
Assert ($badScan.Count -eq 0) 'Scan はすべて scriptblock'
$badFix = @($checks | Where-Object { $_.Fix -and $_.Fix -isnot [scriptblock] })
Assert ($badFix.Count -eq 0) 'Fix は scriptblock か未定義'
$noAction = @($checks | Where-Object { -not $_.Fix -and -not $_.Action -and $_.Id -ne 'system.smart' })
Assert ($noAction.Count -eq 0) "system.smart 以外は Fix か Action を持つ ($($noAction.Id -join ', '))"
$idPrefix = @($checks | Where-Object { -not $_.Id.StartsWith($_.Group + '.') })
Assert ($idPrefix.Count -eq 0) 'ID はグループ名で始まる'
foreach ($g in $Global:PCTuneUp.Groups.Keys) {
    Assert ((@(Get-Checks -Group $g -IncludeLong)).Count -gt 0) "グループ '$g' に項目がある"
}
Assert ((@(Get-Checks)).Count -lt $checks.Count) 'Get-Checks は既定で Long を除外する'
Assert ((Get-Check 'junk.user-temp').FixLabel -eq '削除') 'New-JunkCheck の FixLabel'
foreach ($fn in 'Get-RunKeyPaths', 'Get-StartupItems', 'Get-BrowserCacheTargets', 'Get-DefenderStatus', 'Get-BitLockerLockedDrives') {
    Assert ([bool](Get-Command $fn -ErrorAction SilentlyContinue)) "ヘルパー関数 $fn が Import-Checks 後も見える"
}

# ---- 2b. 変数名の大文字小文字違い ------------------------------------
#  PowerShell の変数名は大文字小文字を区別しない。同じ関数の中で $G と $g を
#  別物のつもりで使うと、後の代入が前を黙って壊す (実際に GUI が起動不能になった)。
Write-Host '[変数名の衝突]'
$autoVars = @(
    '_', 'psitem', 'true', 'false', 'null', 'args', 'input', 'this', 'error', 'matches',
    'pwd', 'host', 'home', 'pid', 'psscriptroot', 'pscommandpath', 'myinvocation',
    'lastexitcode', 'psversiontable', 'ofs', 'foreach', 'switch', 'stacktrace', 'psboundparameters'
)
foreach ($f in $files) {
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errors)
    $funcs = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
    $collisions = @()
    foreach ($fn in $funcs) {
        $names = @($fn.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] }, $true) |
            ForEach-Object { $_.VariablePath.UserPath } |
            Where-Object { $_ -notmatch ':' -and $_.ToLowerInvariant() -notin $autoVars })
        foreach ($bucket in ($names | Group-Object { $_.ToLowerInvariant() })) {
            # -CaseSensitive が無いと Sort-Object -Unique が $G と $g を同一視してしまう
            $spellings = @($bucket.Group | Sort-Object -Unique -CaseSensitive)
            if ($spellings.Count -gt 1) { $collisions += "$($f.Name) / $($fn.Name): " + ($spellings -join ' vs ') }
        }
    }
    $collisions = @($collisions | Sort-Object -Unique)
    Assert ($collisions.Count -eq 0) "$($f.Name) に大文字小文字だけ違う変数がない"
    foreach ($c in $collisions) { Write-Host "       $c" -ForegroundColor Red }
}

# ---- 3. ヘルパー -----------------------------------------------------
Write-Host '[ヘルパー関数]'
Assert ((Format-Bytes 0) -eq '0 B') 'Format-Bytes 0'
Assert ((Format-Bytes 1536) -eq '2 KB') 'Format-Bytes KB'
Assert ((Format-Bytes 1.5MB) -eq '1.5 MB') 'Format-Bytes MB'
Assert ((Format-Bytes 3GB) -eq '3.00 GB') 'Format-Bytes GB'
Assert ((Get-ExecutablePath '"C:\Program Files\Foo\foo.exe" /silent') -eq 'C:\Program Files\Foo\foo.exe') 'Get-ExecutablePath: 引用符付き'
Assert ((Get-ExecutablePath 'C:\Foo\bar.exe -x -y') -eq 'C:\Foo\bar.exe') 'Get-ExecutablePath: 引数付き'
Assert ((Get-ExecutablePath 'C:\Foo Bar\baz.exe /q') -eq 'C:\Foo Bar\baz.exe') 'Get-ExecutablePath: 引用符なしスペース入り'
Assert ((Get-ExecutablePath 'C:\Foo\bar.EXE') -eq 'C:\Foo\bar.EXE') 'Get-ExecutablePath: 引数なし'
Assert ((Get-ExecutablePath '\??\C:\Windows\drv\x.sys') -eq 'C:\Windows\drv\x.sys') 'Get-ExecutablePath: \??\ 形式'
Assert ($null -eq (Get-ExecutablePath 'definitely-not-a-command-xyz.exe /a')) 'Get-ExecutablePath: PATH に無い名前は $null'
Assert ($null -eq (Get-ExecutablePath '')) 'Get-ExecutablePath: 空文字は $null'
Assert ((ConvertTo-RegExePath 'HKLM:\SOFTWARE\Foo') -eq 'HKEY_LOCAL_MACHINE\SOFTWARE\Foo') 'ConvertTo-RegExePath HKLM'
Assert ((ConvertTo-RegExePath 'Microsoft.PowerShell.Core\Registry::HKEY_CURRENT_USER\Software\Bar') -eq 'HKEY_CURRENT_USER\Software\Bar') 'ConvertTo-RegExePath provider path'
Assert ((Test-IsRootedPath 'C:\x') -and -not (Test-IsRootedPath 'foo.exe')) 'Test-IsRootedPath'
$sr = New-ScanResult -Status issue -Count 3 -Summary 's'
Assert ($sr.Status -eq 'issue' -and $sr.Count -eq 3 -and $sr.Items.Count -eq 0) 'New-ScanResult'
$sel = Select-ResultObject -Output @('stray text', $null, (New-ScanResult -Status ok -Summary 'a'), (New-ScanResult -Status issue -Summary 'b')) -Property Status
Assert ($sel.Summary -eq 'b') 'Select-ResultObject は最後の結果を返す'

# BitLocker でロック中のドライブの判定は、判定できない環境でも例外を出さず空配列を返す (ディスク検査を止めない)
$lockedDrives = @(Get-BitLockerLockedDrives)
Assert ($lockedDrives -is [array]) 'Get-BitLockerLockedDrives は配列を返す'
Assert (@($lockedDrives | Where-Object { $_ -notmatch '^[A-Z]$' }).Count -eq 0) 'Get-BitLockerLockedDrives はドライブ文字だけを返す'
Assert (@($lockedDrives | Where-Object { $_ -is [array] }).Count -eq 0) 'Get-BitLockerLockedDrives は入れ子の配列を返さない (-in で判定できる)'

# ---- 4. ファイル削除ロジック -------------------------------------------
Write-Host '[不要ファイルの列挙と削除]'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('pctuneup-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path (Join-Path $tmp 'sub\deep') -Force | Out-Null
$old = Join-Path $tmp 'old.log'; $new = Join-Path $tmp 'new.log'; $keep = Join-Path $tmp 'keep.txt'; $deep = Join-Path $tmp 'sub\deep\x.log'
foreach ($p in $old, $new, $keep, $deep) { [System.IO.File]::WriteAllText($p, ('x' * 2048)) }
foreach ($p in $old, $keep, $deep) { (Get-Item -LiteralPath $p).LastWriteTime = (Get-Date).AddDays(-10); (Get-Item -LiteralPath $p).CreationTime = (Get-Date).AddDays(-10) }
$all = Get-JunkFiles -Paths @($tmp)
Assert ($all.Count -eq 4) "Get-JunkFiles: 全件 ($($all.Count))"
$oldOnly = Get-JunkFiles -Paths @($tmp) -OlderThanDays 3
Assert ($oldOnly.Count -eq 3) "Get-JunkFiles: -OlderThanDays ($($oldOnly.Count))"
$logs = Get-JunkFiles -Paths @($tmp) -OlderThanDays 3 -Include '*.log'
Assert ($logs.Count -eq 2) "Get-JunkFiles: -Include ($($logs.Count))"
$excl = Get-JunkFiles -Paths @($tmp) -Include '*.log' -Exclude 'new.log'
Assert ($excl.Count -eq 2) "Get-JunkFiles: -Exclude ($($excl.Count))"
$top = Get-JunkFiles -Paths @($tmp) -NoRecurse
Assert ($top.Count -eq 3) "Get-JunkFiles: -NoRecurse ($($top.Count))"
$dup = Get-JunkFiles -Paths @($tmp, $tmp)
Assert ($dup.Count -eq 4) 'Get-JunkFiles: 重複パスをまとめる'
$single = Get-JunkFiles -Paths @($old)
Assert ($single.Count -eq 1) 'Get-JunkFiles: ファイルパスを直接指定できる'
$none = Get-JunkFiles -Paths @((Join-Path $tmp 'missing'), '', $null)
Assert ($none.Count -eq 0) 'Get-JunkFiles: 存在しないパスは無視'
$r = New-JunkScanResult -Files $logs
Assert ($r.Status -eq 'info' -and $r.Count -eq 2 -and $r.Bytes -eq 4096) 'New-JunkScanResult: 少量は info'
$Global:PCTuneUp.JunkIssueBytes = 4096
$r = New-JunkScanResult -Files $logs
Assert ($r.Status -eq 'issue') 'New-JunkScanResult: しきい値以上は issue'
$Global:PCTuneUp.JunkIssueBytes = 10MB
$del = Remove-JunkFiles -Files $logs -Roots @($tmp)
Assert ($del.Deleted -eq 2 -and $del.FreedBytes -eq 4096) 'Remove-JunkFiles: 削除数と解放量'
Assert (-not (Test-Path -LiteralPath $deep) -and (Test-Path -LiteralPath $keep) -and (Test-Path -LiteralPath $new)) 'Remove-JunkFiles: 対象だけ削除'
Assert (-not (Test-Path -LiteralPath (Join-Path $tmp 'sub'))) 'Remove-JunkFiles: 空になったフォルダーを削除'
Assert (Test-Path -LiteralPath $tmp) 'Remove-JunkFiles: ルート自体は残す'

# フォルダーの中に別の場所へのリンクがあっても、リンク先のファイルを数えたり消したりしない
$precious = Join-Path $tmp 'precious'; $linkRoot = Join-Path $tmp 'linkroot'
New-Item -ItemType Directory -Path (Join-Path $precious 'emptydir'), $linkRoot -Force | Out-Null
[System.IO.File]::WriteAllText((Join-Path $precious 'document.txt'), 'important')
[System.IO.File]::WriteAllText((Join-Path $linkRoot 'junk.txt'), 'junk')
$linkPath = Join-Path $linkRoot 'link'
$linkType = $(if ($Global:PCTuneUp.IsWindows) { 'Junction' } else { 'SymbolicLink' })
New-Item -ItemType $linkType -Path $linkPath -Target $precious | Out-Null
Assert (Test-Path -LiteralPath (Join-Path $linkPath 'document.txt')) "リンク ($linkType) を用意できた"
$linkFiles = Get-JunkFiles -Paths @($linkRoot)
Assert ($linkFiles.Count -eq 1 -and $linkFiles[0].Name -eq 'junk.txt') "Get-JunkFiles: リンク先のファイルは数えない ($($linkFiles.Count) 件)"
Remove-JunkFiles -Files $linkFiles -Roots @($linkRoot) | Out-Null
Assert (Test-Path -LiteralPath (Join-Path $precious 'document.txt')) 'Remove-JunkFiles: リンク先のファイルは残る'
Assert (Test-Path -LiteralPath (Join-Path $precious 'emptydir')) 'Remove-JunkFiles: リンク先の空フォルダーも残る'
$viaLink = Get-JunkFiles -Paths @($linkPath)
Assert ($viaLink.Count -eq 1) 'Get-JunkFiles: 指定したフォルダー自体がリンクなら中を見る'

# ---- 4b. 「無くなった」の判定 -----------------------------------------
Write-Host '[無くなったパスの判定]'
$letters = @([char[]](68..90) | Where-Object { -not (Test-Path -LiteralPath "${_}:\" -ErrorAction SilentlyContinue) })
$unused = $letters[$letters.Count - 1]
Assert (Test-PathGone (Join-Path $tmp 'no-such-file.exe')) '見えているドライブに無いファイルは「無くなった」'
Assert (-not (Test-PathGone $keep)) '存在するファイルは「無くなった」ではない'
Assert (-not (Test-PathGone "${unused}:\App\app.exe")) "接続していないドライブ (${unused}:) のファイルは「無くなった」と断言しない"
Assert (-not (Test-PathGone '\\no-such-server\share\app.exe')) 'ネットワーク上のファイルは「無くなった」と断言しない'
Assert (-not (Test-PathGone 'app.exe') -and -not (Test-PathGone '') -and -not (Test-PathGone $null)) '場所を特定できないものは「無くなった」と断言しない'
$regSrc = Get-Content -LiteralPath (Join-Path $root 'lib\Checks.Registry.ps1') -Raw -Encoding UTF8
Assert ($regSrc -notmatch 'Test-Path -LiteralPath \$(exe|path|h\.Server\.Path)\b') 'レジストリの点検は実体の有無を Test-PathGone で判定している'

# ---- 5. New-JunkCheck の closure ------------------------------------
Write-Host '[New-JunkCheck / Invoke-CheckScan / Invoke-CheckFix]'
$testDir = Join-Path $tmp 'closure'
New-Item -ItemType Directory -Path $testDir -Force | Out-Null
1..3 | ForEach-Object { [System.IO.File]::WriteAllText((Join-Path $testDir "f$_.tmp"), ('y' * 1000)) }
$before = 0; $after = 0
$Global:PCTuneUp.TestDir = $testDir
New-JunkCheck -Id 'junk.__test' -Name 'テスト' -Description 'テスト用' -Paths { @($Global:PCTuneUp.TestDir) } -Include '*.tmp' `
    -BeforeFix { $Global:PCTuneUp.TestBefore = 1 } -AfterFix { $Global:PCTuneUp.TestAfter = 1 }
Assert ((@(Get-ChildItem -LiteralPath $testDir -File)).Count -eq 3) "closure: 下準備で 3 ファイル作れている ($testDir)"
$sr = Invoke-CheckScan -Id 'junk.__test'
Assert ($sr.Id -eq 'junk.__test') "closure: Scan の Id ($($sr.Id))"
Assert ($sr.Count -eq 3) "closure: Scan の件数 ($($sr.Count) / 概要 '$($sr.Summary)')"
Assert ($sr.Bytes -eq 3000) "closure: Scan のバイト数 ($($sr.Bytes))"
Assert ($sr.Status -eq 'info') "closure: Scan の状態 ($($sr.Status))"
$fr = Invoke-CheckFix -Id 'junk.__test' -ScanResult $sr
Assert ($fr.Success) "closure: Fix が成功する ($($fr.Message))"
Assert ($fr.FreedBytes -eq 3000) "closure: Fix の解放量 ($($fr.FreedBytes))"
Assert ($Global:PCTuneUp.TestBefore -eq 1 -and $Global:PCTuneUp.TestAfter -eq 1) 'closure: BeforeFix / AfterFix が呼ばれる'
Assert ((@(Get-ChildItem -LiteralPath $testDir -File)).Count -eq 0) 'closure: ファイルが消えている'
Register-Check @{ Id = 'system.__err'; Group = 'system'; Name = 'e'; Description = 'e'; Scan = { throw 'boom' } }
$er = Invoke-CheckScan -Id 'system.__err'
Assert ($er.Status -eq 'error' -and $er.Summary -match 'boom') 'Invoke-CheckScan は例外を error 結果にする'
Register-Check @{ Id = 'system.__nofix'; Group = 'system'; Name = 'n'; Description = 'n'; Scan = { New-ScanResult -Status ok } }
$nf = Invoke-CheckFix -Id 'system.__nofix'
Assert (-not $nf.Success) 'Fix の無い項目の Invoke-CheckFix は失敗を返す'
Register-Check @{ Id = 'system.__act'; Group = 'system'; Name = 'a'; Description = 'a'; Scan = { New-ScanResult -Status ok }; Action = { New-FixResult -Success $true -Message 'acted' -FreedBytes 5 }; ActionInWorker = $true; ActionLabel = 'やる' }
$ar = Invoke-CheckAction -Id 'system.__act'
Assert ($ar.Success -and $ar.Message -eq 'acted' -and $ar.Id -eq 'system.__act') 'Invoke-CheckAction は Action の結果を返す'
Assert ((Get-Check 'system.__act').ActionInWorker) 'ActionInWorker が登録される'
Register-Check @{ Id = 'system.__act2'; Group = 'system'; Name = 'a'; Description = 'a'; Scan = { New-ScanResult -Status ok }; Action = { 'stray output' } }
$ar2 = Invoke-CheckAction -Id 'system.__act2'
Assert ($ar2.Success -and $ar2.Message -match '開く') 'Action が結果を返さなくても成功扱いになる'
Assert (-not (Invoke-CheckAction -Id 'system.__nofix').Success) 'Action の無い項目は失敗を返す'
Assert ([bool](Get-Check 'browser.cache').FixConfirm) 'browser.cache は修復前に確認文を出す'

Write-Host '[自動修復の対象 / 古い点検結果]'
$issueResult = New-ScanResult -Status issue -Count 1
Assert (Test-AutoFixable -Check (Get-Check 'junk.user-temp') -Result $issueResult) '低リスクの問題は自動修復の対象'
Assert (-not (Test-AutoFixable -Check (Get-Check 'junk.user-temp') -Result (New-ScanResult -Status info))) '問題でなければ対象外'
Assert (-not (Test-AutoFixable -Check (Get-Check 'junk.user-temp') -Result $null)) '未点検なら対象外'
foreach ($lid in 'update.pending', 'defender.quickscan', 'system.component-health', 'system.sfc') {
    Assert (-not (Test-AutoFixable -Check (Get-Check $lid) -Result $issueResult)) "$lid は時間がかかるので自動修復しない"
}
Assert (-not (Test-AutoFixable -Check (Get-Check 'registry.path') -Result $issueResult)) '中リスクは自動修復しない'
Assert ((Get-Content -LiteralPath (Join-Path $root 'PCTuneUp.ps1') -Raw -Encoding UTF8) -match 'Test-AutoFixable') 'CLI の -Auto が共通の判定を使う'
Assert ((Get-Content -LiteralPath (Join-Path $root 'gui\Gui.ps1') -Raw -Encoding UTF8) -match 'Test-AutoFixable') 'GUI の既定の選択が共通の判定を使う'
Assert ((Get-Check 'browser.cache').Fix.ToString() -match 'Unattended') '無人実行ではブラウザーを閉じない'

$Global:PCTuneUp.TestScans = 0; $Global:PCTuneUp.TestFixes = 0; $Global:PCTuneUp.TestStatus = 'issue'
Register-Check @{ Id = 'system.__stale'; Group = 'system'; Name = 's'; Description = 's'
    Scan = { $Global:PCTuneUp.TestScans++; New-ScanResult -Status $Global:PCTuneUp.TestStatus }
    Fix = { param($ScanResult) $Global:PCTuneUp.TestFixes++; New-FixResult -Success $true -Message 'fixed' } }
$recent = New-ScanResult -Status issue
Invoke-CheckFix -Id 'system.__stale' -ScanResult $recent | Out-Null
Assert ($Global:PCTuneUp.TestScans -eq 0 -and $Global:PCTuneUp.TestFixes -eq 1) '点検した直後なら、そのまま修復する'
$recent.Time = (Get-Date).AddMinutes(-60)
Invoke-CheckFix -Id 'system.__stale' -ScanResult $recent | Out-Null
Assert ($Global:PCTuneUp.TestScans -eq 1 -and $Global:PCTuneUp.TestFixes -eq 2) '点検結果が古ければ、点検し直してから修復する'
$Global:PCTuneUp.TestStatus = 'ok'
$resolved = Invoke-CheckFix -Id 'system.__stale' -ScanResult $recent
Assert ($resolved.Success -and $Global:PCTuneUp.TestFixes -eq 2) "既に解消していたら何も変更しない ($($resolved.Message))"
$Global:PCTuneUp.TestStatus = 'error'
$rescanFailed = Invoke-CheckFix -Id 'system.__stale' -ScanResult $recent
Assert (-not $rescanFailed.Success -and $Global:PCTuneUp.TestFixes -eq 2) '点検し直せなければ修復しない'

Write-Host '[時間のかかる修復]'
foreach ($lid in 'system.component-health', 'system.sfc', 'system.disk-errors', 'junk.component-store', 'junk.windows-old', 'defender.quickscan', 'update.pending') {
    $lc = Get-Check $lid
    Assert ($lc.LongFix) "$lid は LongFix"
    Assert ([bool]$lc.FixConfirm) "$lid は所要時間を確認画面に出す"
}
Assert (-not (Get-Check 'junk.user-temp').LongFix) '一時ファイルの削除は LongFix ではない'

Write-Host '[所要時間が読めない検査 / 巨大ログの読み取り]'
Assert ((Get-Check 'system.disk-errors').Manual) 'ディスク検査は Manual (一括点検に含めない)'
Assert ((Get-Check 'junk.component-store').Manual) 'コンポーネントストアの解析も Manual'
Assert (-not (Get-Check 'system.sfc').Long) 'SFC の点検はログを読むだけなので通常点検に含める'
Assert (-not (Get-Check 'defender.quickscan').Long) 'Defender スキャンの点検は状態を読むだけ'

# 外部コマンドのタイムアウト (応答が返らないコマンドで点検全体が止まらないこと)
$hostExe = (Get-Process -Id $PID).Path
$okRun = Invoke-Exe -File $hostExe -Arguments '-NoProfile', '-Command', 'Write-Output hello' -Quiet -TimeoutSeconds 60
Assert (-not $okRun.TimedOut -and $okRun.ExitCode -eq 0) '正常終了したコマンドは TimedOut にならない'
Assert (($okRun.Lines -join '') -match 'hello') '標準出力を受け取れる'
$t0 = Get-Date
$slowRun = Invoke-Exe -File $hostExe -Arguments '-NoProfile', '-Command', 'Start-Sleep -Seconds 120' -Quiet -TimeoutSeconds 3
$waited = ((Get-Date) - $t0).TotalSeconds
Assert ($slowRun.TimedOut) '戻らないコマンドはタイムアウトする'
Assert ($slowRun.ExitCode -eq -1) 'タイムアウトは ExitCode -1'
Assert ($waited -lt 30) "指定秒数付近で打ち切る ($([int]$waited) 秒)"
$quoted = Invoke-Exe -File $hostExe -Arguments '-NoProfile', '-Command', 'Write-Output "a b"' -Quiet -TimeoutSeconds 60
Assert (($quoted.Lines -join '') -match 'a b') '空白を含む引数を正しく渡す'
Assert (@(Get-Checks -IncludeLong | Where-Object { $_.Id -eq 'system.disk-errors' }).Count -eq 0) '詳細スキャンでも Manual は含めない'
Assert (@(Get-Checks -IncludeLong -IncludeManual | Where-Object { $_.Id -eq 'system.disk-errors' }).Count -eq 1) '-IncludeManual なら一覧に出る'
Assert ((@(Get-Checks -IncludeLong -IncludeManual)).Count -gt (@(Get-Checks -IncludeLong)).Count) '行の表示件数は一括点検より多い'

# 巨大ログの末尾読み取り
$logTmp = Join-Path ([System.IO.Path]::GetTempPath()) ('pctuneup-log-' + [guid]::NewGuid().ToString('N') + '.log')
$sw = New-Object System.IO.StreamWriter($logTmp, $false, (New-Object System.Text.UTF8Encoding $false))
for ($i = 1; $i -le 20000; $i++) { $sw.WriteLine("line $i " + ('x' * 200)) }
$sw.Close()
$small = @(Get-FileTailLines -Path $logTmp -MaxBytes 4MB)
Assert ($small.Count -ge 19000) "ファイル全体が読める ($($small.Count))"
Assert ($small[$small.Count - 2] -match '^line 20000 ') '末尾の行が含まれる'
$clipped = @(Get-FileTailLines -Path $logTmp -MaxBytes 10KB)
Assert ($clipped.Count -lt 200) "上限を超えた分は読まない ($($clipped.Count))"
Assert ($clipped[$clipped.Count - 2] -match '^line 20000 ') '切り詰めても末尾の行は含まれる'
Assert ($clipped[0] -match '^line \d+ ') '切れた先頭行は捨てられる'
# 書き込み中のファイルでも開ける
$open = [System.IO.File]::Open($logTmp, 'Open', 'Write', 'ReadWrite')
try { Assert ((@(Get-FileTailLines -Path $logTmp -MaxBytes 10KB)).Count -gt 0) '書き込み中のログも読める' } finally { $open.Dispose() }
Remove-Item -LiteralPath $logTmp -Force -ErrorAction SilentlyContinue
# Gui.ps1: ウィンドウを閉じるときに UI スレッドを止めない (Stop() は使わない)
$guiSrc = Get-Content -LiteralPath (Join-Path $root 'gui\Gui.ps1') -Raw -Encoding UTF8
$closing = [regex]::Match($guiSrc, 'Add_Closing\(\{.*?\}\)', 'Singleline').Value
Assert ($closing -match 'BeginStop') 'Closing は BeginStop を使う'
Assert ($closing -notmatch '\$G\.PS\.Stop\(\)') 'Closing は同期 Stop() を使わない'
Assert ($guiSrc -match "Kind = 'begin'") 'ワーカーは項目の開始を通知する'
Assert ($guiSrc -match 'Format-Elapsed') '経過時間を表示する'
Assert ($guiSrc -match 'Streams\.Progress') '進捗ストリームから割合を読む'
Assert ($guiSrc -match 'Progress\.IsIndeterminate = \$false') '割合が分かるときは進捗バーを実測表示にする'

# 修復件数とカード赤バッジの一致 (Get-FixQueuedCount) を検証する
. (Join-Path $root 'gui\Gui.ps1')
$Global:PCTuneUpGui.Results = @{
    'a.low'   = (New-ScanResult -Status issue)       # 自動修復・低リスク → 修復対象
    'a.med'   = (New-ScanResult -Status issue)       # 自動修復・中リスク・未選択 → 要確認
    'a.man'   = (New-ScanResult -Status issue)       # 修復手段なし → 要確認
    'a.rec'   = (New-ScanResult -Status recommend)   # 推奨・未選択 → どちらでもない
}
$Global:PCTuneUpGui.Selected = @{ 'a.low' = $true; 'a.med' = $false; 'a.man' = $false; 'a.rec' = $false }
# Test-Fixable はチェック定義を Get-Check で引くのでダミーを登録
Register-Check @{ Id = 'a.low'; Group = 'junk'; Name='l'; Description='l'; Scan={New-ScanResult}; Fix={param($r) New-FixResult}; Risk='low' }
Register-Check @{ Id = 'a.med'; Group = 'junk'; Name='m'; Description='m'; Scan={New-ScanResult}; Fix={param($r) New-FixResult}; Risk='medium' }
Register-Check @{ Id = 'a.man'; Group = 'junk'; Name='n'; Description='n'; Scan={New-ScanResult}; Action={} }
Register-Check @{ Id = 'a.rec'; Group = 'junk'; Name='r'; Description='r'; Scan={New-ScanResult}; Fix={param($r) New-FixResult}; Risk='low' }
$queued = Get-FixQueuedCount
$att = Get-AttentionCount
Assert ($queued -eq 1) "修復対象は選択済みの自動修復項目だけ ($queued)"
Assert ($att -eq 2) "要確認は未選択の問題 (中リスク + 手動) ($att)"
# a.rec にチェックを付けると修復件数が増える (要確認は変わらない)
$Global:PCTuneUpGui.Selected['a.rec'] = $true
Assert ((Get-FixQueuedCount) -eq 2) 'チェックを増やすと修復件数が増える'
Assert ((Get-AttentionCount) -eq 2) '推奨項目のチェックは要確認件数に影響しない'

# 並べ替え: 修復対象 → 要確認 → エラー → 推奨 → 確認 → 未点検 → 問題なし
$Global:PCTuneUpGui.Results['a.err'] = (New-ScanResult -Status error)
$Global:PCTuneUpGui.Results['a.ok']  = (New-ScanResult -Status ok)
$Global:PCTuneUpGui.Results['a.info'] = (New-ScanResult -Status info)
Register-Check @{ Id = 'a.err';  Group = 'junk'; Name='e'; Description='e'; Scan={New-ScanResult}; Action={} }
Register-Check @{ Id = 'a.ok';   Group = 'junk'; Name='o'; Description='o'; Scan={New-ScanResult}; Fix={param($r) New-FixResult} }
Register-Check @{ Id = 'a.info'; Group = 'junk'; Name='i'; Description='i'; Scan={New-ScanResult}; Action={} }
Register-Check @{ Id = 'a.new';  Group = 'junk'; Name='w'; Description='w'; Scan={New-ScanResult}; Action={} }
$Global:PCTuneUpGui.Selected['a.rec'] = $false
Assert ((Get-CheckRank -Check (Get-Check 'a.low')) -eq 0) '修復対象のランクは 0'
Assert ((Get-CheckRank -Check (Get-Check 'a.med')) -eq 1) '未チェックの問題のランクは 1'
Assert ((Get-CheckRank -Check (Get-Check 'a.man')) -eq 1) '自動修復できない問題のランクは 1'
Assert ((Get-CheckRank -Check (Get-Check 'a.err')) -eq 2) 'エラーのランクは 2'
Assert ((Get-CheckRank -Check (Get-Check 'a.rec')) -eq 3) '推奨のランクは 3'
Assert ((Get-CheckRank -Check (Get-Check 'a.info')) -eq 4) '確認のランクは 4'
Assert ((Get-CheckRank -Check (Get-Check 'a.new')) -eq 5) '未点検のランクは 5'
Assert ((Get-CheckRank -Check (Get-Check 'a.ok')) -eq 6) '問題なしのランクは 6'
$mixed = @('a.ok', 'a.man', 'a.low', 'a.rec', 'a.err') | ForEach-Object { Get-Check $_ }
$sortedIds = @(Sort-ByRank -Items $mixed -RankOf { param($c) Get-CheckRank -Check $c } | ForEach-Object { $_.Id })
Assert (($sortedIds -join ',') -eq 'a.low,a.man,a.err,a.rec,a.ok') "重要度順に並ぶ ($($sortedIds -join ','))"
$tie = @('a.man', 'a.med') | ForEach-Object { Get-Check $_ }
$tieIds = @(Sort-ByRank -Items $tie -RankOf { param($c) Get-CheckRank -Check $c } | ForEach-Object { $_.Id })
Assert (($tieIds -join ',') -eq 'a.man,a.med') '同じ重要度なら元の順序を保つ'

Write-Host '[レジストリ チェック]'
foreach ($rid in 'registry.shell-extensions', 'registry.file-assoc', 'registry.path', 'registry.winlogon') {
    Assert ($Global:PCTuneUp.Checks.Contains($rid)) "$rid が登録されている"
}
Assert ((Get-Check 'registry.path').Risk -eq 'medium') 'PATH の整理は中リスク'
Assert ([bool](Get-Check 'registry.path').FixConfirm) 'PATH の整理は確認文を出す'
Assert ((Get-Check 'registry.winlogon').Risk -eq 'medium') 'Winlogon の復元は中リスク'
Assert (-not (Get-Check 'registry.file-assoc').Fix) '関連付けは自動修復しない (検出のみ)'
Assert ([bool](Get-Check 'registry.file-assoc').Action) '関連付けは設定画面を開く操作を持つ'
Assert ((Get-Check 'registry.shell-extensions').RequiresAdmin) 'シェル拡張の削除は管理者権限が必要'
Assert ((ConvertTo-RegExePath 'Registry::HKEY_CLASSES_ROOT\CLSID\{x}') -eq 'HKEY_CLASSES_ROOT\CLSID\{x}') 'ConvertTo-RegExePath: Registry:: 形式'

# PATH の判定 (実在するフォルダーと、しないフォルダーを混ぜる)
$pathTmp = Join-Path ([System.IO.Path]::GetTempPath()) ('pctuneup-path-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $pathTmp -Force | Out-Null
$missingDir = Join-Path $pathTmp 'nope'
$raw = "$pathTmp;$missingDir;;  $pathTmp  "
$st = @(Get-PathEntryStatus -RawPath $raw)
Assert ($st.Count -eq 3) "空の項目は無視する ($($st.Count))"
Assert ($st[0].Exists -and -not $st[1].Exists -and $st[2].Exists) '存在するフォルダーだけ Exists になる'
Assert ($st[2].Raw -eq $pathTmp) '前後の空白は取り除かれる'
$env:PCTUNEUP_TESTDIR = $pathTmp
$expandSt = @(Get-PathEntryStatus -RawPath '%PCTUNEUP_TESTDIR%')
Assert ($expandSt[0].Exists -and $expandSt[0].Raw -eq '%PCTUNEUP_TESTDIR%') '環境変数は展開して判定し、元の表記を保つ'
Assert ((@(Get-PathEntryStatus -RawPath '') ).Count -eq 0) '空の PATH は 0 件'
Assert ($st[1].Gone -and -not $st[0].Gone) '無くなったフォルダーだけ Gone になる'
$away = @(Get-PathEntryStatus -RawPath "${unused}:\Tools")
Assert (-not $away[0].Exists -and -not $away[0].Gone) '接続していないドライブのフォルダーは Gone にしない'
# 点検の後に PATH へ追加された項目を消さない
$laterDir = Join-Path $pathTmp 'installed-later'
New-Item -ItemType Directory -Path $laterDir -Force | Out-Null
$cleaned = Get-CleanPathValue -RawPath "$pathTmp;$missingDir;%PCTUNEUP_TESTDIR%;$laterDir;${unused}:\Tools" -Remove @($missingDir)
Assert ($cleaned -eq "$pathTmp;%PCTUNEUP_TESTDIR%;$laterDir;${unused}:\Tools") "PATH からは挙がった項目だけを除く ($cleaned)"
Assert ((Get-CleanPathValue -RawPath "$pathTmp;$laterDir" -Remove @($laterDir)) -eq "$pathTmp;$laterDir") '点検の後に復活したフォルダーは残す'
Remove-Item -LiteralPath $pathTmp -Recurse -Force -ErrorAction SilentlyContinue
try { Register-Check @{ Id = 'junk.__test'; Group = 'junk'; Name = 'd'; Description = 'd'; Scan = { } }; Assert $false 'ID 重複は例外' } catch { Assert $true 'ID 重複は例外' }
try { Register-Check @{ Id = 'x.y'; Group = 'nope'; Name = 'd'; Description = 'd'; Scan = { } }; Assert $false '不明グループは例外' } catch { Assert $true '不明グループは例外' }

# ---- 6. レポート ------------------------------------------------------
Write-Host '[レポート]'
$results = @{ 'junk.__test' = $sr; 'system.__err' = $er }
$reportPath = Join-Path $tmp 'report.json'
$p = Export-Report -Results $results -FixResults @{ 'junk.__test' = $fr } -Path $reportPath
$json = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json
Assert ($json.Tool -eq 'PC TuneUp' -and $json.Checks.Count -eq 2) 'Export-Report: JSON に 2 件'
Assert ($json.Summary.Errors -eq 1) "Export-Report: エラー件数 ($($json.Summary.Errors))"
Assert ($json.Summary.JunkBytes -eq 3000) "Export-Report: 不要ファイルの合計サイズ ($($json.Summary.JunkBytes))"
$reportedFix = $json.Checks | Where-Object { $_.Id -eq 'junk.__test' }
Assert ($reportedFix.Fix.Success -eq $true) "Export-Report: 修復結果を含む (Fix=$($reportedFix.Fix | ConvertTo-Json -Compress))"

# ---- 6b. 色の定義 -----------------------------------------------------
Write-Host '[色の定義]'
. (Join-Path $root 'gui\Gui.ps1')
$colors = $Global:PCTuneUpGui.Colors
Assert ($colors.Count -ge 10) "配色が定義されている ($($colors.Count) 色)"
foreach ($key in $colors.Keys) {
    Assert ([bool]([string]$colors[$key] -match '^#([0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$')) "色 '$key' が #RRGGBB 形式 ($($colors[$key]))"
}
# New-Brush と同じ手順で ARGB に分解できることを確かめる (WPF 無しでも検証できる部分)
foreach ($hex in @('#6B7280', '#1F2937', '#FFFFFF')) {
    $h = 'FF' + $hex.Substring(1)
    $bytes = for ($i = 0; $i -lt 8; $i += 2) { [Convert]::ToByte($h.Substring($i, 2), 16) }
    Assert ($bytes.Count -eq 4) "$hex を 4 バイトに分解できる"
}
Assert (-not ('#12345' -match '^#([0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$')) '不正な色を検出できる'

# ---- アイコン ---------------------------------------------------------
Write-Host '[アイコン]'
$iconFile = Join-Path $root 'pc_maintenance_icon.ico'
Assert (Test-Path -LiteralPath $iconFile) 'アイコン pc_maintenance_icon.ico がある'
if (Test-Path -LiteralPath $iconFile) {
    $ib = [System.IO.File]::ReadAllBytes($iconFile)
    # ICO ヘッダー: reserved=0, type=1 (icon), count>=1
    Assert ($ib.Length -gt 100 -and $ib[0] -eq 0 -and $ib[1] -eq 0 -and $ib[2] -eq 1 -and $ib[3] -eq 0) 'ICO ヘッダーが壊れていない (改行変換されていない)'
    Assert ($Global:PCTuneUp.IconPath -and (Test-Path -LiteralPath $Global:PCTuneUp.IconPath)) 'Core が IconPath を解決する'
}
$gaText = Get-Content -LiteralPath (Join-Path $root '.gitattributes') -Raw
Assert ($gaText -match '\*\.ico\s+binary') '.gitattributes が .ico をバイナリ扱いにしている'
$entryText = Get-Content -LiteralPath (Join-Path $root 'PCTuneUp.ps1') -Raw -Encoding UTF8
Assert ($entryText -match 'CreateShortcut') '-CreateShortcut がある'

# ---- 7. GUI ワーカースクリプトの構文 ----------------------------------
Write-Host '[GUI]'
$guiText = Get-Content -LiteralPath (Join-Path $root 'gui\Gui.ps1') -Raw -Encoding UTF8
$m = [regex]::Match($guiText, "WorkerScript = @'\r?\n(.*?)\r?\n'@", 'Singleline')
Assert $m.Success 'WorkerScript が定義されている'
$tokens = $null; $errors = $null
[System.Management.Automation.Language.Parser]::ParseInput($m.Groups[1].Value, [ref]$tokens, [ref]$errors) | Out-Null
Assert ($errors.Count -eq 0) 'WorkerScript を解析できる'

# GUI と同じ手順でワーカー ランスペースを起動し、結果がキュー経由で返ることを確かめる
$logQ = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
$resQ = New-Object 'System.Collections.Concurrent.ConcurrentQueue[psobject]'
$rs = [runspacefactory]::CreateRunspace(); $rs.Open()
$ps = [powershell]::Create(); $ps.Runspace = $rs
[void]$ps.AddScript($Global:PCTuneUpGui.WorkerScript)
[void]$ps.AddParameter('LibRoot', $Global:PCTuneUp.LibRoot)
[void]$ps.AddParameter('LogQueue', $logQ)
[void]$ps.AddParameter('ResultQueue', $resQ)
[void]$ps.AddParameter('Mode', 'scan')
[void]$ps.AddParameter('Ids', @('junk.user-temp', 'junk.wer'))
[void]$ps.AddParameter('ScanResults', @{})
$handle = $ps.BeginInvoke()
$deadline = (Get-Date).AddSeconds(60)
while (-not $handle.IsCompleted -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 100 }
Assert $handle.IsCompleted 'ワーカーが 60 秒以内に完了する'
try { $ps.EndInvoke($handle) | Out-Null } catch { Write-Host "       EndInvoke: $($_.Exception.Message)" -ForegroundColor Red }
$workerErrors = @($ps.Streams.Error)
Assert ($workerErrors.Count -eq 0) "ワーカーがエラーを出さない ($($workerErrors.Count) 件)"
foreach ($werr in $workerErrors) { Write-Host "       $werr" -ForegroundColor Red }
$got = @(); $tmpItem = $null
while ($resQ.TryDequeue([ref]$tmpItem)) { $got += $tmpItem }
Assert (@($got | Where-Object { $_.Kind -eq 'scan' -and $_.Id -eq 'junk.user-temp' }).Count -eq 1) 'junk.user-temp の結果がキューに届く'
Assert (@($got | Where-Object { $_.Kind -eq 'scan' -and $_.Id -eq 'junk.wer' }).Count -eq 1) 'junk.wer の結果がキューに届く'
Assert (($got | Select-Object -Last 1).Kind -eq 'done') '最後に done が届く'
Assert (@($got | Where-Object { $_.Kind -eq 'begin' }).Count -eq 2) '各項目の開始が通知される'
Assert ((@($got | Where-Object { $_.Id -eq 'junk.user-temp' })[0]).Kind -eq 'begin') '開始通知は結果より先に届く'
$scanItem = $got | Where-Object { $_.Kind -eq 'scan' -and $_.Id -eq 'junk.user-temp' } | Select-Object -First 1
Assert ($scanItem.Result.Status -in 'ok', 'info', 'issue') "結果に Status がある ($($scanItem.Result.Status))"
$logLines = @(); $tmpLine = $null
while ($logQ.TryDequeue([ref]$tmpLine)) { $logLines += $tmpLine }
Assert (@($logLines | Where-Object { $_ -match 'スキャン' }).Count -ge 2) "ログがキュー経由で届く ($($logLines.Count) 行)"
$ps.Dispose(); $rs.Close(); $rs.Dispose()
$xamlDoc = [xml](Get-Content -LiteralPath $xaml -Raw -Encoding UTF8)
$names = @($xamlDoc.SelectNodes('//*[@Name]') | ForEach-Object { $_.Name })
foreach ($n in 'ScanButton', 'FixButton', 'CancelButton', 'GroupsPanel', 'LogBox', 'StatusText', 'CatTuneupBadgeText', 'CatSecurityGlyph') {
    Assert ($names -contains $n) "XAML に $n がある"
}
foreach ($n in $names) {
    $used = ($guiText -match [regex]::Escape("`$ui.$n") -or $guiText -match [regex]::Escape(".UI.$n") -or $guiText -match [regex]::Escape("'$n'") -or $n -match '^Cat')
    Assert $used "XAML の $n が Gui.ps1 で使われている"
}


# ---- ごみ箱 -----------------------------------------------------------
# 点検が数える範囲と、修復が空にする範囲が一致していること。
# ずれていると「修復しても警告が消えない」状態になる。
Write-Host '[ごみ箱]'
$binC = Join-Path (Join-Path $tmp 'driveC') '$Recycle.Bin'
$binD = Join-Path (Join-Path $tmp 'driveD') '$Recycle.Bin'
$sidSelf = 'S-1-5-21-1-1001'; $sidOther = 'S-1-5-21-1-1002'; $sidGone = 'S-1-5-21-1-1099'; $sidForeign = 'S-1-5-21-7-1001'
function New-BinFile { param($Bin, $Sid, $Name, $Size)
    $d = Join-Path $Bin $Sid
    $full = Join-Path $d $Name
    New-Item -ItemType Directory -Path (Split-Path -Parent $full) -Force | Out-Null
    [System.IO.File]::WriteAllText($full, ('x' * $Size))
}
New-BinFile $binC $sidSelf    '$RAAAAAA.txt' 3000
New-BinFile $binC $sidSelf    '$IAAAAAA.txt' 100
New-BinFile $binC $sidSelf    (Join-Path '$RBBBBBB' 'inner.dat') 5000
New-BinFile $binC $sidSelf    'desktop.ini' 50
New-BinFile $binC $sidOther   '$RCCCCCC.txt' 7000
New-BinFile $binC $sidGone    '$RDDDDDD.txt' 11000
New-BinFile $binD $sidSelf    '$REEEEEE.txt' 13000
New-BinFile $binD $sidForeign '$RFFFFFF.txt' 17000
$binArgs = @{ BinPaths = @($binC, $binD); SystemBinPath = $binC; CurrentSid = $sidSelf; KnownSids = @($sidSelf, $sidOther, 'S-1-5-18') }

$st = Get-RecycleBinState @binArgs
$owners = @{}; foreach ($grp in $st.Groups) { $owners[(Split-Path -Leaf (Split-Path -Parent (Split-Path -Parent $grp.Path))) + '/' + $grp.Sid] = $grp.Owner }
Assert ($owners["driveC/$sidSelf"] -eq 'self' -and $owners["driveD/$sidSelf"] -eq 'self') '自分の SID は全ドライブで self'
Assert ($owners["driveC/$sidOther"] -eq 'other') 'プロファイルがある別アカウントは other (消さない)'
Assert ($owners["driveC/$sidGone"] -eq 'orphan') 'システム ドライブの存在しないアカウントは orphan (消す)'
Assert ($owners["driveD/$sidForeign"] -eq 'other') '別ドライブの見知らぬ SID は other (別の PC のものかもしれないので消さない)'
$fixBytes = ($st.Fixable | Measure-Object -Property Bytes -Sum).Sum
Assert ($st.FixableFiles.Count -eq 5 -and $fixBytes -eq 32100) "空にする対象は self と orphan だけ ($($st.FixableFiles.Count) 件 / $fixBytes バイト)"
Assert (@($st.FixableFiles | Where-Object { $_.Name -eq 'desktop.ini' }).Count -eq 0) 'desktop.ini は数えない'
Assert ((Get-RecycleBinOwnerName 'S-1-5-21-0-0-0-9999') -eq 'S-1-5-21-0-0-0-9999') '名前に直せない SID はそのまま返す'

# アカウント一覧を読めなかったときは、誰も orphan 扱いにしない (他人の分を消さないため)
$noList = @{} + $binArgs; $noList.KnownSids = @()
$stNoList = Get-RecycleBinState @noList
Assert (@($stNoList.Groups | Where-Object { $_.Owner -eq 'orphan' }).Count -eq 0) 'アカウント一覧が空なら orphan と判定しない'

$fr = Clear-RecycleBinState -StateArgs $binArgs -SkipShell
Assert ($fr.Success -and $fr.FreedBytes -eq 32100) "修復は成功し、実際に減った量を報告する ($($fr.FreedBytes) バイト / $($fr.Message))"
$st2 = Get-RecycleBinState @binArgs
Assert ($st2.FixableFiles.Count -eq 0) '修復後に点検し直すと対象は 0 件 (警告が消える)'
Assert (Test-Path -LiteralPath (Join-Path (Join-Path $binC $sidOther) '$RCCCCCC.txt')) '別アカウントのごみ箱は残っている'
Assert (Test-Path -LiteralPath (Join-Path (Join-Path $binD $sidForeign) '$RFFFFFF.txt')) '別ドライブの見知らぬ SID のごみ箱は残っている'
Assert (Test-Path -LiteralPath (Join-Path (Join-Path $binC $sidSelf) 'desktop.ini')) 'desktop.ini は残っている'
Assert (-not (Test-Path -LiteralPath (Join-Path (Join-Path $binC $sidSelf) '$RBBBBBB'))) '削除したフォルダーの抜け殻も消えている'
Assert (@($st2.Others).Count -eq 2) "対象外の分は件数として引き続き報告される ($(@($st2.Others).Count) 件)"
$fr2 = Clear-RecycleBinState -StateArgs $binArgs -SkipShell
Assert ($fr2.Success -and $fr2.FreedBytes -eq 0) '空の状態でもう一度実行しても「0 解放」と正直に報告する'
$binCheck = Get-Check 'junk.recycle-bin'
Assert ($binCheck.Fix.ToString() -match 'Clear-RecycleBinState' -and $binCheck.Scan.ToString() -match 'Get-RecycleBinState') 'ごみ箱の点検と修復が同じ判定を使っている'

# ---- 更新の確認 -------------------------------------------------------
# ネットワークには一切出ない。純粋な判定ロジックだけを見る。
Write-Host '[更新の確認]'
foreach ($fn in 'Get-UpdateChannel', 'Compare-AppVersion', 'Test-UpdateAvailable', 'Save-Update', 'Start-UpdateInstall', 'ConvertFrom-ChecksumFile', 'Test-FileChecksum') {
    Assert ([bool](Get-Command $fn -ErrorAction SilentlyContinue)) "Core.ps1 の読み込みで $fn が使える"
}
Assert ((Compare-AppVersion -A '1.0.0' -B '1.1.0') -eq -1) '1.0.0 は 1.1.0 より古い'
Assert ((Compare-AppVersion -A '1.1.0' -B '1.0.0') -eq 1)  '1.1.0 は 1.0.0 より新しい'
Assert ((Compare-AppVersion -A '1.1.0' -B '1.1.0') -eq 0)  '同じバージョンは 0'
Assert ((Compare-AppVersion -A '1.2.0' -B 'v1.10.0') -eq -1) 'v 付きと数値の大小を正しく比べる (1.2 < 1.10)'
Assert ((Compare-AppVersion -A 'abc' -B '1.0.0') -eq 0) '読めないバージョンは 0 (更新を勧めない)'

$chanPath = Join-Path $tmp 'update-channel.json'
Assert ($null -eq (Get-UpdateChannel -Path $chanPath)) 'update-channel.json が無ければ $null (開発クローンでは確認しない)'
'{ "Repo": "owner/repo", "Version": "1.1.0", "Kind": "setup" }' | Set-Content -LiteralPath $chanPath -Encoding UTF8
$chan = Get-UpdateChannel -Path $chanPath
Assert ($chan.Repo -eq 'owner/repo' -and $chan.Kind -eq 'setup') "update-channel.json を読める (Repo=$($chan.Repo) Kind=$($chan.Kind))"
'{ "Kind": "setup" }' | Set-Content -LiteralPath $chanPath -Encoding UTF8
Assert ($null -eq (Get-UpdateChannel -Path $chanPath)) 'Repo が無い update-channel.json は無視する'
'これは JSON ではない' | Set-Content -LiteralPath $chanPath -Encoding UTF8
Assert ($null -eq (Get-UpdateChannel -Path $chanPath)) '壊れた update-channel.json でも例外にしない'

Assert ($null -eq (Get-UpdateChannel)) 'このリポジトリ自体は配布版ではない'
$noChan = Test-UpdateAvailable
Assert (-not $noChan.Available -and [bool]$noChan.Error) "配布版でなければ通信せず Error を返す ($($noChan.Error))"

$sums = @(
    'd2a84f4b8b650937ec8f73cd8be2c74add5a911ba64df27458ed8229da804a26  PCTuneUp-1.1.0-setup.exe'
    '0000000000000000000000000000000000000000000000000000000000000000 *PCTuneUp-1.1.0-portable.zip'
    '# コメント行'
)
Assert ((ConvertFrom-ChecksumFile -Lines $sums -FileName 'PCTuneUp-1.1.0-setup.exe') -eq 'd2a84f4b8b650937ec8f73cd8be2c74add5a911ba64df27458ed8229da804a26') 'SHA256SUMS の行からハッシュを取り出せる'
Assert ((ConvertFrom-ChecksumFile -Lines $sums -FileName 'PCTuneUp-1.1.0-portable.zip') -eq '0000000000000000000000000000000000000000000000000000000000000000') 'バイナリ印 (*) 付きの行も読める'
Assert ($null -eq (ConvertFrom-ChecksumFile -Lines $sums -FileName 'ない.exe')) '載っていないファイル名は $null'

$hashTarget = Join-Path $tmp 'hash-target.bin'
Set-Content -LiteralPath $hashTarget -Value 'PC TuneUp' -NoNewline -Encoding UTF8
$realHash = (Get-FileHash -LiteralPath $hashTarget -Algorithm SHA256).Hash
Assert (Test-FileChecksum -Path $hashTarget -Expected $realHash.ToLowerInvariant()) 'チェックサムが一致すれば $true (大文字小文字は問わない)'
Assert (-not (Test-FileChecksum -Path $hashTarget -Expected ('0' * 64))) 'チェックサムが違えば $false'

$emptyRelease = [pscustomobject]@{ Tag = 'v9.9.9'; Assets = @() }
$threw = $false
try { Save-Update -Release $emptyRelease | Out-Null } catch { $threw = $true }
Assert $threw '該当ファイルが無いリリースは通信せず例外にする'

# 電子署名と照合。通信と署名の読み取りだけを差し替えて、判定の流れをそのまま通す
Assert (-not $chan.Signed) 'Signed の無い update-channel.json は署名なしの版として扱う'
'{ "Repo": "owner/repo", "Version": "1.2.0", "Kind": "setup", "Signed": true }' | Set-Content -LiteralPath $chanPath -Encoding UTF8
$signedChan = Get-UpdateChannel -Path $chanPath
Assert ($signedChan.Signed -eq $true) 'Signed を読める'

$script:SigState = 'Valid'; $script:SigRequired = $true; $script:SumLines = 'good'
function Get-AuthenticodeSignature { param([string]$LiteralPath) [pscustomobject]@{ Status = $script:SigState; SignerCertificate = [pscustomobject]@{ Subject = 'CN=Test Publisher' } } }
function Test-SignatureRequired { $script:SigRequired }
function Save-WebFile { param($Url, $Path, $TimeoutSec)
    if ($Url -match 'SHA256SUMS') {
        if ($script:SumLines -eq 'missing') { throw '404' }
        $h = $(if ($script:SumLines -eq 'good') { (Get-FileHash -LiteralPath (Join-Path (Get-UpdateDir) 'PCTuneUp-9.9.9-setup.exe') -Algorithm SHA256).Hash } else { '0' * 64 })
        "$h  PCTuneUp-9.9.9-setup.exe" | Set-Content -LiteralPath $Path -Encoding UTF8
    } else { [System.IO.File]::WriteAllText($Path, 'setup') }
    (Get-Item -LiteralPath $Path).Length
}
function Try-SaveUpdate { try { Save-Update -Release $fakeRelease } catch { 'NG: ' + $_.Exception.Message } }
$fakeRelease = [pscustomobject]@{ Tag = 'v9.9.9'; Version = '9.9.9'; Url = 'u'; Assets = @(
    [pscustomobject]@{ Name = 'PCTuneUp-9.9.9-setup.exe'; Url = 'https://example.invalid/setup'; Size = 5 }
    [pscustomobject]@{ Name = 'SHA256SUMS.txt'; Url = 'https://example.invalid/SHA256SUMS'; Size = 1 }) }
$setupFile = Join-Path (Get-UpdateDir) 'PCTuneUp-9.9.9-setup.exe'
$oldSetup = Join-Path (Get-UpdateDir) 'PCTuneUp-1.0.0-setup.exe'
[System.IO.File]::WriteAllText($oldSetup, 'old')

Assert ((Try-SaveUpdate) -eq $setupFile) '署名とチェックサムが正しければ保存先を返す'
Assert (-not (Test-Path -LiteralPath $oldSetup)) '以前のインストーラーは片付ける'
$script:SigState = 'NotSigned'
$got1 = Try-SaveUpdate
Assert ($got1 -match '電子署名がありません' -and -not (Test-Path -LiteralPath $setupFile)) "署名付きの版は、署名の無い更新を拒否して消す ($got1)"
$script:SigRequired = $false
Assert ((Try-SaveUpdate) -eq $setupFile) '署名なしの版 (手元のビルドなど) なら、署名の無い更新も受け付ける'
foreach ($bad in 'HashMismatch', 'NotTrusted', 'UnknownError') {
    $script:SigState = $bad
    $got2 = Try-SaveUpdate
    Assert ($got2 -match '署名が無効' -and -not (Test-Path -LiteralPath $setupFile)) "無効な署名 ($bad) は、どの版でも拒否する"
}
$script:SigState = 'Valid'; $script:SumLines = 'missing'
Assert ((Try-SaveUpdate) -match '照合できない' -and -not (Test-Path -LiteralPath $setupFile)) 'SHA256SUMS.txt を取得できなければ続行しない'
$script:SumLines = 'wrong'
Assert ((Try-SaveUpdate) -match '一致しません' -and -not (Test-Path -LiteralPath $setupFile)) 'チェックサムが違えば続行しない'
$script:SumLines = 'good'; $script:SigRequired = $true
$ready = Try-SaveUpdate
$script:SigState = 'HashMismatch'
$blocked = $false
try { Start-UpdateInstall -SetupPath $ready | Out-Null } catch { $blocked = $true }
Assert $blocked 'ダウンロード後に差し替えられたインストーラーは起動しない'
Remove-Item -LiteralPath $setupFile -Force -ErrorAction SilentlyContinue

# ファイルが添付される前のリリースを案内しない
function Get-LatestRelease { param($Repo, $TimeoutSec) $script:LatestRelease }
$script:LatestRelease = $fakeRelease
$offer = Test-UpdateAvailable -Channel $signedChan
Assert ($offer.Checked -and $offer.Available) '新しい版にインストーラーがあれば案内する'
$script:LatestRelease = [pscustomobject]@{ Tag = 'v9.9.9'; Version = '9.9.9'; Url = 'u'; Assets = @() }
$offer = Test-UpdateAvailable -Channel $signedChan
Assert ($offer.Checked -and -not $offer.Available) 'インストーラーが未添付のリリースは案内しない'

$updateNames = @('UpdateBar', 'UpdateText', 'UpdateButton', 'UpdateNotesButton', 'UpdateCloseButton', 'UpdateGlyph')
foreach ($n in $updateNames) { Assert ($names -contains $n) "XAML に $n がある" }
Assert ($guiText -match 'Test-UpdateAvailable') 'GUI のワーカーが Test-UpdateAvailable を呼ぶ'
Assert ($guiText -match 'Start-UpdateJob -Mode check') 'GUI 起動時に更新を確認する'
Assert ($guiText -match 'Get-UpdateChannel') '配布版かどうかを見てから確認する'
$mainText = Get-Content -LiteralPath (Join-Path $root 'PCTuneUp.ps1') -Raw -Encoding UTF8
foreach ($sw in '-CheckUpdate', '-Update', '-NoUpdateCheck') {
    Assert ($mainText -match [regex]::Escape('$' + $sw.TrimStart('-'))) "PCTuneUp.ps1 に $sw がある"
}

Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
Write-Host ''
Write-Host ("合格 {0} / 不合格 {1}" -f $script:Pass, $script:Fail) -ForegroundColor $(if ($script:Fail) { 'Red' } else { 'Green' })
# 終了コードは必ず明示する。途中で呼んだネイティブコマンドの $LASTEXITCODE が
# そのままスクリプトの終了コードとして使われてしまうため。
if ($script:Fail) { exit 1 }
exit 0
