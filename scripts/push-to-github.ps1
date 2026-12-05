# Pushes R2Client to a new GitHub repository.
#
#   .\scripts\push-to-github.ps1 -Owner <你的GitHub用户名> -Repo R2Client
#
# Without -Token it relies on Git Credential Manager: the first push opens a
# browser to sign in, then credentials are cached by Windows.
#
# With -Token (a classic PAT with `repo` scope) it creates the repository via
# the API and pushes non-interactively.
param(
    [Parameter(Mandatory = $true)][string]$Owner,
    [string]$Repo = "R2Client",
    [string]$Token,
    [switch]$Private
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root

try {
    # Reuse the Windows system proxy if git has none configured. Without this
    # the push hangs even though the browser reaches GitHub fine.
    $ie = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    if ($ie.ProxyEnable -eq 1 -and $ie.ProxyServer -and -not (git config --get http.proxy)) {
        git config http.proxy "http://$($ie.ProxyServer)"
        Write-Host "已沿用系统代理 $($ie.ProxyServer)" -ForegroundColor DarkGray
    }

    if (-not (Test-Path ".git")) {
        git init -b main | Out-Null
        git config user.name "R2Client"
        git config user.email "$Owner@users.noreply.github.com"
        git add .
        git commit -m "feat: iOS R2 client with multipart, resume, and API-key auth" | Out-Null
        Write-Host "已创建本地仓库并提交" -ForegroundColor Green
    }

    $remoteUrl = "https://github.com/$Owner/$Repo.git"

    if ($Token) {
        $body = @{
            name      = $Repo
            private   = [bool]$Private
            auto_init = $false
        } | ConvertTo-Json

        try {
            Invoke-RestMethod -Uri "https://api.github.com/user/repos" `
                -Method Post `
                -Headers @{
                    Authorization  = "Bearer $Token"
                    Accept         = "application/vnd.github+json"
                    "User-Agent"   = "R2Client"
                } `
                -Body $body | Out-Null
            Write-Host "远程仓库已创建：$remoteUrl" -ForegroundColor Green
        } catch {
            $status = $_.Exception.Response.StatusCode.value__
            if ($status -eq 422) {
                Write-Host "远程仓库已存在，直接推送" -ForegroundColor Yellow
            } else {
                throw
            }
        }

        $basic = [Convert]::ToBase64String(
            [Text.Encoding]::ASCII.GetBytes("x-access-token:$Token")
        )
        git remote remove origin 2>$null
        git remote add origin $remoteUrl
        git -c http.extraheader="AUTHORIZATION: Basic $basic" push -u origin main
    } else {
        git remote remove origin 2>$null
        git remote add origin $remoteUrl
        Write-Host "正在推送，首次会弹出 GitHub 登录窗口…" -ForegroundColor Cyan
        git push -u origin main
    }

    Write-Host ""
    Write-Host "完成。工作流：https://github.com/$Owner/$Repo/actions" -ForegroundColor Green
} finally {
    Pop-Location
}
