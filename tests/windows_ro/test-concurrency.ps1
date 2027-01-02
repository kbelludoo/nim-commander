$p=$PSScriptRoot; $exe=Join-Path $p 'commander-ro.exe'; $old=$env:LOCALAPPDATA
$env:LOCALAPPDATA=Join-Path $p 'fixture'; $root=Join-Path $env:LOCALAPPDATA 'NimCommander\workspace'
$f=[IO.File]::Open((Join-Path $root 'ok.txt'),[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
try {
 $lines=@('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}','{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"read_file","arguments":{"path":"ok.txt"}}}')
 $r=@($lines | & $exe | ForEach-Object {ConvertFrom-Json $_})
 if($LASTEXITCODE -ne 0 -or -not $r[1].result.isError -or $r[1].result.content[0].text -notmatch 'busy'){throw 'exclusive writer test failed'}
 'PASS concurrent exclusive writer denied'
}finally{$f.Dispose();$env:LOCALAPPDATA=$old}
