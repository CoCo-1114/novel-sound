param(
    [Parameter(Mandatory)][ValidateSet('qimao', 'qqbrowser', 'copymanga', 'hongguo', 'jmcomic')][string]$Source,
    [Parameter(Mandatory)][string]$Module,
    [Parameter(Mandatory)][string]$SigningKey,
    [Parameter(Mandatory)][string]$Output,
    [ValidatePattern('^\d{1,9}\.\d{1,9}\.\d{1,9}$')][string]$Version = '1.0.0',
    [string]$OpenSsl = 'openssl'
)

$sourceConfigs = @{
    qimao = @{
        name = '七猫小说'
        hosts = @('api-bc.wtzw.com', 'api-cmnt.wtzw.com', 'api-ks.wtzw.com', 'cdn.wtzw.com')
    }
    qqbrowser = @{
        name = 'QQ浏览器'
        hosts = @(
            'novel.html5.qq.com',
            'trpcpb.imtt.qq.com',
            'so.html5.qq.com',
            'openmobile.qq.com',
            'ssl.ptlogin2.qq.com',
            'xui.ptlogin2.qq.com',
            'connect.qq.com',
            'qbnovel.qq.com',
            'ccstatic-1252317822.file.myqcloud.com',
            'qb-head.image.myqcloud.com',
            'vfiles.gtimg.cn',
            'q4.qlogo.cn',
            'thirdqq.qlogo.cn'
        )
    }
    copymanga = @{
        name = '拷贝漫画'
        hosts = @(
            'api.manga2026.xyz',
            's0.mangafunb.fun',
            'sa.mangafunb.fun',
            'sb.mangafunb.fun',
            'sc.mangafunb.fun',
            'sd.mangafunb.fun',
            'se.mangafunb.fun',
            'sf.mangafunb.fun',
            'sg.mangafunb.fun',
            'sh.mangafunb.fun',
            'si.mangafunb.fun',
            'sj.mangafunb.fun',
            'sk.mangafunb.fun',
            'sl.mangafunb.fun',
            'sm.mangafunb.fun',
            'sn.mangafunb.fun',
            'so.mangafunb.fun',
            'sp.mangafunb.fun',
            'sq.mangafunb.fun',
            'sr.mangafunb.fun',
            'ss.mangafunb.fun',
            'st.mangafunb.fun',
            'su.mangafunb.fun',
            'sv.mangafunb.fun',
            'sw.mangafunb.fun',
            'sx.mangafunb.fun',
            'sy.mangafunb.fun',
            'sz.mangafunb.fun'
        )
    }
    jmcomic = @{
        name = '🎨禁漫天堂'
        hosts = @(
            'www.cdnhjk.net',
            'www.cdngwc.cc',
            'www.cdngwc.net',
            'www.cdngwc.club',
            'cdn-msp.jmapiproxy1.cc',
            'cdn-msp.jmapiproxy3.cc',
            'cdn-msp.jmapinodeudzn.net',
            'cdn-msp.jmdanjonproxy.xyz',
            'cdn-msp2.jmapiproxy1.cc',
            'cdn-msp2.jmapiproxy3.cc',
            'cdn-msp2.jmapinodeudzn.net',
            'cdn-msp3.jmapinodeudzn.net',
            'cdn-msp3.jmapiproxy1.cc',
            'cdn-msp3.jmapiproxy3.cc',
            'tencent.jmdanjonproxy.xyz'
        )
    }
    hongguo = @{
        name = '红果短剧'
        hosts = @(
            'hongguoduanju.com',
            'log5-applog-lf.fqnovel.com',
            'api5-normal-sinfonlinea.fqnovel.com',
            'api5-normal-sinfonlineb.fqnovel.com',
            'api5-normal-sinfonlinec.fqnovel.com',
            'api5-normal-hl.fqnovel.com',
            'api5-normal-lf.fqnovel.com',
            'api3-normal-sinfonlinea.fqnovel.com',
            'api3-normal-sinfonlineb.fqnovel.com',
            'reading.snssdk.com',
            'novel.snssdk.com',
            'vas-lf-x.snssdk.com',
            'vas-hl-x.snssdk.com',
            'vas-lf.snssdk.com',
            'vas-hl.snssdk.com',
            'p3-novel.byteimg.com',
            'p6-novel.byteimg.com',
            'p9-novel.byteimg.com',
            'p11-novel-seo.byteimg.com',
            'p26-novel.byteimg.com',
            'p3-sign.douyinpic.com',
            'p6-sign.douyinpic.com',
            'p9-sign.douyinpic.com',
            'p11-sign.douyinpic.com',
            'p26-sign.douyinpic.com',
            'p3-passport.byteimg.com',
            'p6-passport.byteimg.com',
            'lf-fe.fqnovelstatic.com',
            'lf3-reading.fqnovelstatic.com',
            'p3-reading-sign.fqnovelpic.com',
            'p6-reading-sign.fqnovelpic.com'
        )
    }
}
$sourceConfig = $sourceConfigs[$Source]

$ErrorActionPreference = 'Stop'
$Module = (Resolve-Path -LiteralPath $Module).Path
$SigningKey = (Resolve-Path -LiteralPath $SigningKey).Path
$Output = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Output)
$work = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ('fq-novel-zip-' + [Guid]::NewGuid().ToString('N')))
$manifest = Join-Path $work.FullName 'manifest.json'
$signature = Join-Path $work.FullName 'manifest.sig'
$public = Join-Path $work.FullName 'public.der'

try {
    & $OpenSsl pkey -in $SigningKey -pubout -outform DER -out $public
    if ($LASTEXITCODE -ne 0) { throw 'Cannot read the Ed25519 public key' }
    $key = [IO.File]::ReadAllBytes($public)
    if ($key.Length -ne 44 -or ([BitConverter]::ToString($key[0..11]) -replace '-', '') -ne '302A300506032B6570032100') {
        throw 'The signing key must be Ed25519'
    }
    $publisher = [Convert]::ToBase64String($key[12..43])
    $hosts = $sourceConfig.hosts
    $manifestData = [ordered]@{
        manifestVersion = 1
        apiVersion = 1
        sourceId = $Source
        name = $sourceConfig.name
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
    Add-Type -AssemblyName System.IO.Compression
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
