# Create a throwaway, self-signed code signing certificate for Windows CI.
#
#   pwsh tests/packaging/windows_test_certificate.ps1 -OutDir dist
#
# This exercises dagda-package's signing path (signtool /sha1 from the
# certificate store, for the app, its DLLs, uninstall.exe and setup.exe)
# without any publisher credential. The certificate is self-signed,
# labelled as a test certificate, expires in two days, its private key
# cannot be exported, and it is NOT added to any trusted root store, so
# Windows reports its signatures as untrusted. A real release signs with
# the publisher's certificate (docs/packaging.md).
#
# Writes <OutDir>/test-signing.cer (public certificate only) and, when
# GITHUB_ENV is set, exports DAGDA_WINDOWS_SIGN_SHA1 for later steps.
param([Parameter(Mandatory = $true)][string]$OutDir)
$ErrorActionPreference = 'Stop'

$cert = New-SelfSignedCertificate -Type CodeSigningCert `
  -Subject 'CN=Dagda CI test signing - not a publisher identity, O=Dagda CI (untrusted test certificate)' `
  -CertStoreLocation Cert:\CurrentUser\My -KeyExportPolicy NonExportable `
  -NotAfter (Get-Date).AddDays(2)
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
Export-Certificate -Cert $cert -FilePath (Join-Path $OutDir 'test-signing.cer') | Out-Null
Write-Host "test certificate: $($cert.Thumbprint) (self-signed, untrusted, expires in 2 days)"
if ($env:GITHUB_ENV) {
  "DAGDA_WINDOWS_SIGN_SHA1=$($cert.Thumbprint)" | Out-File -FilePath $env:GITHUB_ENV -Append -Encoding utf8
}
