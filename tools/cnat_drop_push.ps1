# Explorer passes the dropped paths as positional arguments.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'cnat_launch_common.ps1')
. (Join-Path $PSScriptRoot 'cnat_cli_common.ps1')
$failed = $false
try {
    if (-not $args.Count) {
        Write-Host '请将一个或多个文件拖到此快捷方式。'
    } else {
        $workPass = Get-CnatWorkPassword
        foreach ($file in $args) {
            $alias = 'drop-' + [Guid]::NewGuid().ToString('N').Substring(0, 12)
            try {
                $result = Invoke-CnatNative $CnatWindowsPs @(
                    '-NoProfile','-ExecutionPolicy','Bypass','-InputFormat','None','-File',
                    (Join-Path $PSScriptRoot 'cnat.ps1'),'file','add',$alias,$file,'--push-only'
                ) 300 @{ CNAT_WORK_PASS=$workPass }
                if ($result.Code -ne 0) { throw 'File push failed.' }
                Write-Host "已脱敏并推送到 /tmp/cnat-inbox/$alias"
            } catch {
                $failed = $true
                Write-Host '文件推送失败或被审查拦截。' -ForegroundColor Yellow
            }
        }
    }
} catch {
    $failed = $true
    Write-Host '无法启动文件推送。' -ForegroundColor Yellow
} finally {
    $null = Read-Host '按 Enter 关闭'
}
if ($failed) { exit 1 }
exit 0
