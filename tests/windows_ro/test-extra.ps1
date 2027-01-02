$ErrorActionPreference='Stop'
$base=$PSScriptRoot
$exe=Join-Path $base 'commander-ro.exe'
$orig=$env:LOCALAPPDATA
try {
  $env:LOCALAPPDATA=Join-Path $base 'fixture'
  $root=Join-Path $env:LOCALAPPDATA 'NimCommander\workspace'
  [IO.File]::WriteAllText((Join-Path $root 'exact.txt'),('x'*262144))
  $req=@('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}','{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"read_file","arguments":{"path":"exact.txt"}}}')
  $res=@($req | & $exe | ForEach-Object {ConvertFrom-Json $_})
  if($LASTEXITCODE -ne 0 -or $res[1].result.isError -or ($res[1].result.content[0].text|ConvertFrom-Json).Length -ne 262144){throw 'exact cap failed'}
  'PASS exact 256 KiB'
  $alias=Join-Path $base 'root-alias'
  New-Item -ItemType Junction -Path $alias -Target $env:LOCALAPPDATA | Out-Null
  $env:LOCALAPPDATA=$alias
  $ErrorActionPreference='Continue'
  $res=@('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' | & $exe 2>$null)
  if($LASTEXITCODE -eq 0 -or $res.Count -ne 0){throw 'root ancestor junction accepted'}
  'PASS root ancestor junction startup rejected'
  $env:LOCALAPPDATA=Join-Path $base 'fixture'
  $res=@('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' | & $exe write 2>$null)
  if($LASTEXITCODE -eq 0 -or $res.Count -ne 0){throw 'write mode accepted'}
  'PASS write flag startup rejected'
}finally{$env:LOCALAPPDATA=$orig}
