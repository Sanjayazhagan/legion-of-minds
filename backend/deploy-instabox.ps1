param(
    # The SSH user name from the InstaBox dashboard (Machines > your machine >
    # SSH). It is the machine's only password, so it is asked for when not
    # given and never saved. Or set $env:INSTABOX_SSH_USER for the session.
    [string]$SshUser = $env:INSTABOX_SSH_USER,
    [string]$SshHost = "ssh.instabox.sh",
    [int]$SshPort = 2222,
    # A ready-made Linux bag-server binary to upload instead of building on
    # the box (for example one from the server build on GitHub).
    [string]$Binary = ""
)

$ErrorActionPreference = "Stop"

# Test server on an InstaBox machine (free plan: pauses after 30 idle
# minutes, and a request to its URL wakes it). Uploads the server source (or
# -Binary) and backend\deploy\instabox.sh, which installs Postgres, builds,
# runs the server as a systemd service and publishes port 8080 as a public
# HTTPS URL, where nginx serves the launch page (site/) and passes /v1, /admin
# and /health to the server. Sign-in keys from backend\deploy.env go along.
$Backend = $PSScriptRoot
$Root = Split-Path -Parent $Backend
$Archive = Join-Path $Backend "instabox-src.tar.gz"
$DeployEnv = Join-Path $Backend "deploy.env"

if (-not $SshUser) {
    $sec = Read-Host "InstaBox SSH user name (the ibssh_... token)" -AsSecureString
    $SshUser = [Runtime.InteropServices.Marshal]::PtrToStringAuto(
        [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
}
if ($SshUser -notmatch '^[A-Za-z0-9_]+$') {
    Write-Host "That doesn't look like an InstaBox SSH user name (letters, digits, _)." -ForegroundColor Red
    exit 1
}
$Target = "${SshUser}@${SshHost}"
$SshOpts = @("-o", "StrictHostKeyChecking=accept-new", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=8")

Write-Host ""
Write-Host "  Legion of Minds server deploy to InstaBox" -ForegroundColor Cyan
Write-Host ""

if ($Binary) {
    if (-not (Test-Path $Binary)) { Write-Host "Binary not found: $Binary" -ForegroundColor Red; exit 1 }
    $Upload = $Binary
    $Remote = "/tmp/bag-server"
} else {
    Write-Host "[1/3] Packing the server source..." -ForegroundColor Yellow
    if (Test-Path $Archive) { Remove-Item -Force $Archive }
    tar -czf $Archive -C $Root `
        --exclude "backend/target" --exclude "backend/videos" --exclude "backend/screens" `
        --exclude "backend/deploy.env" --exclude "backend/*.tar.gz" `
        --exclude "backend/.env" --exclude "*.token" `
        --exclude "game/crates/godcore/target" `
        backend game/Cargo.toml game/Cargo.lock game/crates/godcore
    if ($LASTEXITCODE -ne 0) { Write-Host "Packing failed (tar exit $LASTEXITCODE)." -ForegroundColor Red; exit 1 }
    $Upload = $Archive
    $Remote = "/tmp/legion-src.tar.gz"
}

Write-Host "[2/3] Uploading..." -ForegroundColor Yellow
scp -P $SshPort @SshOpts $Upload (Join-Path $Backend "deploy\instabox.sh") "${Target}:/tmp/"
if ($LASTEXITCODE -ne 0) { Write-Host "Upload failed (scp exit $LASTEXITCODE)." -ForegroundColor Red; exit 1 }
if ($Binary) {
    $name = Split-Path -Leaf $Binary
    if ($name -ne "bag-server") { ssh -p $SshPort @SshOpts $Target "mv -f /tmp/$name /tmp/bag-server" }
}
# The launch page (site/), served by nginx on the same URL.
$SiteDir = Join-Path $Root "site"
$SiteArchive = Join-Path $Backend "instabox-site.tar.gz"
if (Test-Path (Join-Path $SiteDir "index.html")) {
    if (Test-Path $SiteArchive) { Remove-Item -Force $SiteArchive }
    tar -czf $SiteArchive -C $Root site
    if ($LASTEXITCODE -eq 0) {
        scp -P $SshPort @SshOpts $SiteArchive "${Target}:/tmp/legion-site.tar.gz"
        if ($LASTEXITCODE -ne 0) { Write-Host "Launch page upload failed; the server still deploys." -ForegroundColor Yellow }
    }
    Remove-Item -Force $SiteArchive -ErrorAction SilentlyContinue
}
$KeysArg = ""
if (Test-Path $DeployEnv) {
    scp -P $SshPort @SshOpts $DeployEnv "${Target}:/tmp/legion-keys.env"
    if ($LASTEXITCODE -eq 0) { $KeysArg = "/tmp/legion-keys.env" }
}

Write-Host "[3/3] Setting up and restarting on the box..." -ForegroundColor Yellow
ssh -p $SshPort @SshOpts $Target "bash /tmp/instabox.sh $Remote $KeysArg; s=`$?; rm -f $Remote /tmp/instabox.sh; exit `$s"
$code = $LASTEXITCODE
if (Test-Path $Archive) { Remove-Item -Force $Archive }
if ($code -ne 0) { Write-Host "Setup on the box failed (exit $code). The old server, if any, keeps running." -ForegroundColor Red; exit 1 }
Write-Host ""
Write-Host "Done. Give friends the PUBLIC_URL above (BAG_SERVER), admin page at <PUBLIC_URL>/admin." -ForegroundColor Green
