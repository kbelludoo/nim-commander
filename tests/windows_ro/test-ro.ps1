$ErrorActionPreference='Stop'
$exe=Join-Path $PSScriptRoot 'commander-ro.exe'
$original=$env:LOCALAPPDATA
$env:LOCALAPPDATA=Join-Path $PSScriptRoot 'fixture'
$root=Join-Path $env:LOCALAPPDATA 'NimCommander\workspace'
$outside=Join-Path $PSScriptRoot 'outside'
New-Item -ItemType Directory -Path $root,$outside | Out-Null
[IO.File]::WriteAllText((Join-Path $root 'ok.txt'),'alpha')
[IO.File]::WriteAllBytes((Join-Path $root 'limit.txt'),(New-Object byte[] 262145))
[IO.File]::WriteAllText((Join-Path $outside 'foreign.txt'),'foreign')
New-Item -ItemType Junction -Path (Join-Path $root 'junction') -Target $outside | Out-Null
New-Item -ItemType HardLink -Path (Join-Path $root 'hard.txt') -Target (Join-Path $outside 'foreign.txt') | Out-Null
New-Item -ItemType Directory -Path (Join-Path $root 'many') | Out-Null
foreach($i in 1..220){[IO.File]::WriteAllText((Join-Path $root "many\file$i.txt"),'other')}
function Invoke-Trial($tools){
  $lines=@('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}','{"jsonrpc":"2.0","method":"notifications/initialized"}','{"jsonrpc":"2.0","id":2,"method":"tools/list"}')
  foreach($item in $tools){
    $lines+=(@{jsonrpc="2.0";id=$lines.Count;method="tools/call";params=@{name=$item[0];arguments=$item[1]}}|ConvertTo-Json -Depth 6 -Compress)
  }
  $r=@($lines | & $exe | ForEach-Object {ConvertFrom-Json $_})
  if($LASTEXITCODE -ne 0 -or $r.Count -ne ($tools.Count+2)){throw "protocol failed"}
  if($r[1].result.tools.Count -ne 5 -or ($r[1].result.tools.name -contains 'run_task')){throw 'tool surface failed'}
  foreach($i in 0..($tools.Count-1)){
    $v=$r[$i+2].result; $s=$v.content[0].text
    if($null -eq $v -or $v.isError -ne $tools[$i][2] -or $s -notmatch $tools[$i][3]){throw "FAIL $i $($tools[$i][0]) $s"}
    if($tools[$i].Count -gt 4 -and $s -match $tools[$i][4]){throw "FAIL unexpected $($tools[$i][0])"}
    "PASS $($tools[$i][0]) $i"
  }
}
try {
  Invoke-Trial @(
    @('host_stats',@{},$false,'uptimeMs'),
    @('read_file',@{path='ok.txt'},$false,'alpha'),
    @('read_file',@{path='..\outside\foreign.txt'},$true,'Invalid'),
    @('read_file',@{path='C:\test.txt'},$true,'Invalid'),
    @('read_file',@{path='con.txt'},$true,'Invalid'),
    @('read_file',@{path='junction\foreign.txt'},$true,'reparse'),
    @('list_directory',@{path='junction'},$true,'reparse'),
    @('read_file',@{path='hard.txt'},$true,'Hardlinks'),
    @('read_file',@{path='limit.txt'},$true,'too large'),
    @('list_directory',@{path='.'},$false,'ok.txt','junction|hard.txt'),
    @('list_directory',@{path='many'},$false,'"visited":200,"truncated":true'),
    @('search',@{path='many';query='absent'},$false,'"visited":16,"truncated":true'),
    @('search',@{path='.';query='alpha'},$false,'ok.txt','junction|hard.txt'),
    @('create_file',@{path='new.txt';content='no'},$true,'Read-only'),
    @('run_task',@{name='nim'},$true,'Read-only'),
    @('list_tasks',@{},$false,'^\[\]$')
  )
  if(Test-Path (Join-Path $root 'new.txt')){throw "unexpected write"}
  "PASS no write"
}finally{$env:LOCALAPPDATA=$original}
