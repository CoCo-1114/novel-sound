param(
    [Parameter(Mandatory)][ValidateSet('qimao')][string]$Source,
    [Parameter(Mandatory)][string]$Module,
    [Parameter(Mandatory)][string]$SigningKey,
    [Parameter(Mandatory)][string]$Output,
    [ValidatePattern('^\d{1,9}\.\d{1,9}\.\d{1,9}$')][string]$Version = '1.0.0',
    [string]$OpenSsl = 'openssl'
)

$ErrorActionPreference = 'Stop'
$Module = (Resolve-Path -LiteralPath $Module).Path
$SigningKey = (Resolve-Path -LiteralPath $SigningKey).Path
$Output = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Output)
$work = [IO.Directory]::CreateTempSubdirectory('fq-novel-zip-')
$manifest = Join-Path $work.FullName 'manifest.json'
$signature = Join-Path $work.FullName 'manifest.sig'
$public = Join-Path $work.FullName 'public.der'

try {
    & $OpenSsl pkey -in $SigningKey -pubout -outform DER -out $public
    if ($LASTEXITCODE -ne 0) { throw 'Cannot read the Ed25519 public key' }
    $key = [IO.File]::ReadAllBytes($public)
    if ($key.Length -ne 44 -or [Convert]::ToHexString($key[0..11]) -ne '302A300506032B6570032100') {
        throw 'The signing key must be Ed25519'
    }
    $publisher = [Convert]::ToBase64String($key[12..43])
    $hosts = @('api-bc.wtzw.com', 'api-cmnt.wtzw.com', 'api-ks.wtzw.com', 'cdn.wtzw.com')
    $manifestData = [ordered]@{
        manifestVersion = 1
        apiVersion = 1
        sourceId = $Source
        name = '七猫小说'
        version = $Version
        protocol = 'json-v1'
        bookstoreFeed = $false
        httpsHosts = $hosts
        publisher = $publisher
        moduleSha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $Module).Hash.ToLowerInvariant()
    }
    [IO.File]::WriteAllText($manifest, ($manifestData | ConvertTo-Json -Compress))
    & $OpenSsl pkeyutl -sign -rawin -inkey $SigningKey -in $manifest -out $signature
    if ($LASTEXITCODE -ne 0) { throw 'Cannot sign the source manifest' }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Output)) | Out-Null
    if ([IO.File]::Exists($Output)) { throw 'Choose a new ZIP output path' }
    $zip = [IO.Compression.ZipFile]::Open($Output, [IO.Compression.ZipArchiveMode]::Create)
    try {
        [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $manifest, 'manifest.json') | Out-Null
        [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $signature, 'manifest.sig') | Out-Null
        [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $Module, 'source.wasm') | Out-Null
    } finally { $zip.Dispose() }
    [pscustomobject]@{Path = $Output; Publisher = $publisher}
} finally {
    foreach ($path in @($manifest, $signature, $public)) {
        if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
    }
    $work.Delete()
}
