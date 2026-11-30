param()
$ErrorActionPreference = 'Stop'

$here    = Split-Path -Parent $MyInvocation.MyCommand.Definition
$root    = Split-Path -Parent $here
$certDir = Join-Path $root 'cert'
if (-not (Test-Path $certDir)) { New-Item -ItemType Directory -Path $certDir -Force | Out-Null }

$pwdPlain = 'RRGuard2026'
$secure   = ConvertTo-SecureString -String $pwdPlain -AsPlainText -Force

Write-Host '正在生成代码签名测试证书 ...'
$cert = New-SelfSignedCertificate `
    -Type CodeSigningCert `
    -Subject 'CN=RRGuard Test Signing' `
    -KeyUsage DigitalSignature `
    -KeyExportPolicy Exportable `
    -CertStoreLocation 'Cert:\LocalMachine\My' `
    -NotAfter (Get-Date).AddYears(10) `
    -HashAlgorithm SHA256

Export-PfxCertificate -Cert $cert -FilePath (Join-Path $certDir 'sign.pfx') -Password $secure | Out-Null
Export-Certificate  -Cert $cert -FilePath (Join-Path $certDir 'sign.cer') | Out-Null
Set-Content -Path (Join-Path $certDir 'pwd.txt') -Value $pwdPlain -NoNewline -Encoding ASCII

Write-Host ''
Write-Host '完成。生成的文件：'
Write-Host ('  ' + (Join-Path $certDir 'sign.pfx') + '   （签名私钥，勿外传）')
Write-Host ('  ' + (Join-Path $certDir 'sign.cer') + '   （公钥证书，随驱动一起分发）')
Write-Host ('  ' + (Join-Path $certDir 'pwd.txt') + '   （pfx 密码：' + $pwdPlain + '）')
Write-Host ''
Write-Host '下一步：直接运行 build\编译_Win10_11.cmd 或 编译_Win7.cmd，会自动用该证书签名。'
