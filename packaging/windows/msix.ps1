# 尔雅 MSIX 打包：产出 dist/Erya_<版本>_<修订>_win-x64.msix（微软商店上传用）
#
# 用法（仓库根目录，仅 Windows）：
#   pwsh packaging/windows/msix.ps1 -IdentityName <Name> -Publisher "<Publisher DN>" [-Revision 1]
#   pwsh packaging/windows/msix.ps1 ... -Aot            # Native AOT 包（体积最小，推荐商店版）
#   pwsh packaging/windows/msix.ps1 ... -SingleFile     # 便携版单文件形态
#   pwsh packaging/windows/msix.ps1 ... -CertificateThumbprint <SHA1>   # 本机测试签名
#
# -IdentityName / -Publisher：Partner Center「产品管理 → 产品标识」里的 Package/Identity
#   两个字符串，必须逐字符一致（Publisher 形如 CN=xxxxxxxx-xxxx-…）。商店会用它自己的
#   证书重签，正式上传不需要自己签名。
# -Revision：清单版本是四段（0.1.0.<Revision>），前三段取 Erya.csproj 的 <Version>；
#   每次提交（包括认证失败后重交）都必须比上一次大。
# 本机安装测试需要签名；测试证书（自签，商店上传不需要）：
#   $c = New-SelfSignedCertificate -Type CodeSigningCert -Subject "CN=Erya Test" -CertStoreLocation Cert:\CurrentUser\My
#   Export-Certificate -Cert $c -FilePath erya-test.cer
#   # 部署服务只认「本机」存储，导入需要管理员权限；只放进当前用户存储会报 0x800B0109
#   Import-Certificate -FilePath erya-test.cer -CertStoreLocation Cert:\LocalMachine\TrustedPeople
#   # 随后 -Publisher "CN=Erya Test" -CertificateThumbprint $c.Thumbprint
#   Add-AppxPackage dist\Erya_<版本>_<修订>_win-x64.msix
# 依赖 Windows SDK 的 makeappx / makepri / signtool（默认取已安装的最高版本）。

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$IdentityName,

    [Parameter(Mandatory = $true)]
    [string]$Publisher,

    [string]$PublisherDisplayName = 'Erya',

    [switch]$Aot,

    [switch]$SingleFile,

    [ValidateSet('Debug', 'Release')]
    [string]$Configuration = 'Release',

    # 默认读 src/Erya/Erya.csproj 的 <Version>
    [string]$Version,

    [int]$Revision = 0,

    # CurrentUser\My 里代码签名证书的 SHA1 指纹；省略则产出未签名的包
    [string]$CertificateThumbprint,

    [string]$DistDir
)

$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$Project = Join-Path $RepoRoot 'src/Erya/Erya.csproj'
$IconSource = Join-Path $RepoRoot 'packaging/parcel/app-icon.png'
if (-not $DistDir) { $DistDir = Join-Path $RepoRoot 'dist' }

if ($env:OS -ne 'Windows_NT') { throw 'MSIX 只能在 Windows 上打包（需要 Windows SDK 的 makeappx / makepri / signtool）。' }
if ($Aot -and $SingleFile) { throw '-Aot 与 -SingleFile 互斥。' }

if (-not $Version) {
    $csproj = Get-Content -LiteralPath $Project -Raw
    if ($csproj -match '<Version>\s*([^<]+?)\s*</Version>') { $Version = $Matches[1] }
    if (-not $Version) { throw '无法从 src/Erya/Erya.csproj 读取 <Version>，请用 -Version 显式指定。' }
}
# 清单版本四段；csproj 本身写了四段时以它为准
$baseVersion = $Version
if (($Version -split '\.').Count -eq 3) { $Version = "$Version.$Revision" }

# ---- 1. 发布产物：复用 publish.ps1，保证与便携 zip 完全同源 ----
$publishDir = Join-Path $RepoRoot ('artifacts/publish/win_x64' + $(if ($Aot) { '_aot' } else { '' }))
& (Join-Path $RepoRoot 'packaging/publish.ps1') -Rid win-x64 -Aot:$Aot -SingleFile:$SingleFile -Configuration $Configuration -Version $baseVersion
if (-not (Test-Path -LiteralPath (Join-Path $publishDir 'Erya.exe'))) { throw "发布产物里没有 Erya.exe：$publishDir" }

# ---- 2. Windows SDK 工具 ----
$sdkBin = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits/10/bin'
if (-not (Test-Path -LiteralPath $sdkBin)) { throw "未找到 Windows SDK：$sdkBin" }
$sdkVersion = Get-ChildItem -LiteralPath $sdkBin -Directory |
    Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'x64/makeappx.exe') } |
    Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
$tools = Join-Path $sdkVersion.FullName 'x64'
$makeappx = Join-Path $tools 'makeappx.exe'
$makepri = Join-Path $tools 'makepri.exe'
$signtool = Join-Path $tools 'signtool.exe'

# ---- 3. staging：产物 + 磁贴资产 + 清单 ----
$staging = Join-Path $RepoRoot ('artifacts/msix/win_x64' + $(if ($Aot) { '_aot' } else { '' }))
if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
New-Item -ItemType Directory -Force -Path (Join-Path $staging 'Assets') | Out-Null
Copy-Item -Path (Join-Path $publishDir '*') -Destination $staging -Recurse

# 磁贴资产从 1024px 图标派生，不另外维护一套位图
Add-Type -AssemblyName System.Drawing
function New-TileAsset {
    param([string]$Name, [int[]]$Sizes)
    $source = [System.Drawing.Image]::FromFile($IconSource)
    try {
        foreach ($scale in 100, 200, 400) {
            $size = $Sizes[0] * $scale / 100
            $bmp = New-Object System.Drawing.Bitmap $size, $size
            try {
                $g = [System.Drawing.Graphics]::FromImage($bmp)
                try {
                    $g.CompositingMode = [System.Drawing.Drawing2D.CompositingMode]::SourceCopy
                    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
                    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::Half
                    $g.DrawImage($source, (New-Object System.Drawing.Rectangle 0, 0, $size, $size))
                } finally { $g.Dispose() }
                $bmp.Save((Join-Path $staging ('Assets/{0}.scale-{1}.png' -f $Name, $scale)), [System.Drawing.Imaging.ImageFormat]::Png)
            } finally { $bmp.Dispose() }
        }
    } finally { $source.Dispose() }
}
New-TileAsset 'Square44x44Logo' 44
New-TileAsset 'Square150x150Logo' 150
New-TileAsset 'StoreLogo' 50

# VC 运行库依赖：扫原生二进制的导入表字符串，确实用到才声明框架包
$needsVcLibs = Get-ChildItem -LiteralPath $staging -Recurse -Include *.dll, *.exe | Where-Object {
    $bytes = [System.IO.File]::ReadAllBytes($_.FullName)
    $text = [System.Text.Encoding]::GetEncoding(28591).GetString($bytes)
    $text -match '(?i)VCRUNTIME140(?:_\d)?\.dll|MSVCP140\w*\.dll|concrt140\.dll'
}
$vcLibs = if ($needsVcLibs) {
    '    <PackageDependency Name="Microsoft.VCLibs.140.00" MinVersion="14.0.33519.0" Publisher="CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US" />'
} else { '' }

$manifest = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'AppxManifest.xml') -Raw -Encoding UTF8
$manifest = $manifest.Replace('__IDENTITY_NAME__', $IdentityName).
    Replace('__PUBLISHER__', $Publisher).
    Replace('__PUBLISHER_DISPLAY_NAME__', $PublisherDisplayName).
    Replace('__VERSION__', $Version).
    Replace('__VCLIBS_DEPENDENCY__', $vcLibs)
[System.IO.File]::WriteAllText((Join-Path $staging 'AppxManifest.xml'), $manifest, (New-Object System.Text.UTF8Encoding $false))

# ---- 4. resources.pri（按 scale 限定符解析磁贴位图）+ 打包 ----
Write-Host '==> makepri'
$priConfig = Join-Path $RepoRoot 'artifacts/msix/priconfig.xml'
# /dq 只接受单个默认限定符；磁贴位图只带 scale 限定符，语言只影响默认资源的选择
& $makepri createconfig /pr $staging /cf $priConfig /dq 'zh-Hans' /o | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'makepri createconfig 失败。' }
# /of 必须显式给：不带时 makepri 把 resources*.pri 写到当前目录而不是包根
& $makepri new /pr $staging /cf $priConfig /of (Join-Path $staging 'resources.pri') /o | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'makepri new 失败。' }

$msixPath = Join-Path $DistDir ('Erya_{0}_win-x64.msix' -f $Version)
New-Item -ItemType Directory -Force -Path $DistDir | Out-Null
if (Test-Path -LiteralPath $msixPath) { Remove-Item -LiteralPath $msixPath -Force }
Write-Host '==> makeappx pack'
& $makeappx pack /d $staging /p $msixPath /o | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'makeappx 失败。' }
if ($CertificateThumbprint) {
    Write-Host '==> signtool sign'
    & $signtool sign /fd SHA256 /sha1 $CertificateThumbprint $msixPath | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'signtool 失败。' }
}

$sizeMb = [math]::Round((Get-Item -LiteralPath $msixPath).Length / 1MB, 1)
Write-Host ('==> {0}（{1} MB，{2}）' -f $msixPath, $sizeMb, $(if ($CertificateThumbprint) { '已签名' } else { '未签名' }))
Write-Host ('VC 运行库依赖：{0}' -f $(if ($needsVcLibs) { '已声明' } else { '无' }))
