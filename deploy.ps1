#requires -Version 5
# BFD Tool - Windows deploy script
# Usage:
#   1. Copy .env.example to .env and fill in real secret values.
#   2. Double-click RUN-ME.bat (or run: .\deploy.ps1)
#
# All secrets are read from .env (gitignored). Never paste tokens into this file.

$ErrorActionPreference = 'Continue'
$ProgressPreference      = 'SilentlyContinue'

# --- Load .env ---
$envFile = Join-Path $PSScriptRoot '.env'
if (-not (Test-Path $envFile)) {
    Write-Host 'ERROR: .env not found. Copy .env.example to .env and fill in real values.' -ForegroundColor Red
    exit 1
}
Get-Content $envFile | ForEach-Object {
    if ($_ -match '^\s*#') { return }
    if ($_ -match '^\s*$')  { return }
    if ($_ -match '^\s*([^=\s]+)\s*=\s*(.*)\s*$') {
        $name = $matches[1]
        $value = $matches[2].Trim('"').Trim("'")
        Set-Item -Path ("Env:" + $name) -Value $value
    }
}

foreach ($k in 'VERCEL_TOKEN','SUPABASE_ACCESS_TOKEN','SUPABASE_DB_PASSWORD') {
    if (-not (Get-Item -Path ("Env:" + $k) -ErrorAction SilentlyContinue).Value) {
        Write-Host "ERROR: $k missing in .env" -ForegroundColor Red
        exit 1
    }
}
if (-not $env:SUPABASE_PROJECT_REF) { $env:SUPABASE_PROJECT_REF = 'zoloimrouvalyobzoeia' }
if (-not $env:VERCEL_PROJECT_NAME)  { $env:VERCEL_PROJECT_NAME  = 'bfd-tool' }
$SUPABASE_PROJECT_REF = $env:SUPABASE_PROJECT_REF
$VERCEL_PROJECT_NAME  = $env:VERCEL_PROJECT_NAME

# --- Node.js check ---
if (-not (Get-Command node -ErrorAction SilentlyContinue)) {
    Write-Host ''
    Write-Host '==========================================================' -ForegroundColor Red
    Write-Host ' Node.js is not installed on this computer.' -ForegroundColor Red
    Write-Host ''
    Write-Host ' 1. Open your browser and go to:  https://nodejs.org/' -ForegroundColor Yellow
    Write-Host ' 2. Click the big green LTS download button.' -ForegroundColor Yellow
    Write-Host ' 3. Run the downloaded .msi installer.' -ForegroundColor Yellow
    Write-Host '    Click Next, Next, Install, Finish.' -ForegroundColor Yellow
    Write-Host ' 4. CLOSE this window, then double-click RUN-ME.bat again.' -ForegroundColor Yellow
    Write-Host '==========================================================' -ForegroundColor Red
    Write-Host ''
    Read-Host 'Press Enter to exit'
    exit 1
}

Write-Host ''
Write-Host '========================================' -ForegroundColor Cyan
Write-Host ' BFD Tool v4.1 - Deploying now' -ForegroundColor Cyan
Write-Host '========================================' -ForegroundColor Cyan

Push-Location $PSScriptRoot
try {
    if (-not (Test-Path 'package.json')) {
        '{ "name": "bfd-tool-deploy", "private": true, "version": "4.1.0" }' | Set-Content -Encoding ASCII 'package.json'
    }

    Write-Host ''
    Write-Host '[1 of 5] Installing Vercel + Supabase CLIs locally (first run takes about 1 minute)...' -ForegroundColor Cyan
    npm install --no-fund --no-audit vercel@latest supabase@latest
    if ($LASTEXITCODE -ne 0) { throw 'npm install failed.' }

    $binDir   = Join-Path $PSScriptRoot 'node_modules\.bin'
    $vercel   = Join-Path $binDir 'vercel.cmd'
    $supabase = Join-Path $binDir 'supabase.cmd'
    if (-not (Test-Path $vercel))   { throw 'vercel CLI did not install. Check npm output above.' }
    if (-not (Test-Path $supabase)) { throw 'supabase CLI did not install. Check npm output above.' }

    Write-Host ''
    Write-Host "[2 of 5] Linking Supabase project $SUPABASE_PROJECT_REF..." -ForegroundColor Cyan
    & $supabase link --project-ref $SUPABASE_PROJECT_REF --password "$env:SUPABASE_DB_PASSWORD"
    if ($LASTEXITCODE -ne 0) { throw 'supabase link failed.' }

    Write-Host ''
    Write-Host '[3 of 5] Repairing remote migration history, then applying migration...' -ForegroundColor Cyan
    $staleVersions = @('20260417002800','20260417005900','20260417013000','20260417014800','20260417023000')
    foreach ($v in $staleVersions) {
        Write-Host ('    Reverting stale migration ' + $v + ' ...') -ForegroundColor DarkGray
        & $supabase migration repair --status reverted $v --password "$env:SUPABASE_DB_PASSWORD" 2>&1 | Out-Null
    }
    Write-Host '    Running db push...' -ForegroundColor DarkGray
    'Y' | & $supabase db push --password "$env:SUPABASE_DB_PASSWORD" --include-all
    if ($LASTEXITCODE -ne 0) { throw 'supabase db push failed.' }

    Write-Host ''
    Write-Host "[4 of 5] Removing old $VERCEL_PROJECT_NAME Vercel project (if any)..." -ForegroundColor Cyan
    & $vercel projects rm $VERCEL_PROJECT_NAME --token $env:VERCEL_TOKEN --yes 2>$null
    # ignore errors - the project may not exist yet

    Write-Host ''
    Write-Host '[5 of 5] Creating fresh production deployment on Vercel...' -ForegroundColor Cyan
    & $vercel deploy --prod --name $VERCEL_PROJECT_NAME --token $env:VERCEL_TOKEN --yes
    if ($LASTEXITCODE -ne 0) { throw 'vercel deploy failed.' }
}
finally {
    Pop-Location
}

Write-Host ''
Write-Host '========================================' -ForegroundColor Green
Write-Host ' Deploy complete!' -ForegroundColor Green
Write-Host '========================================' -ForegroundColor Green
Write-Host ''
Write-Host 'What to do next:' -ForegroundColor White
Write-Host '  1. Copy the Vercel production URL printed above.'
Write-Host '  2. Open it in your browser and sign in with your firstclub.co.in email.'
Write-Host ''
Write-Host 'Apps Script is already bound to the master sheet on production.'
Write-Host 'If you ever need to re-bootstrap it: open the master sheet,'
Write-Host 'Extensions > Apps Script, paste apps-script\Code.gs into Code.gs, save.'
Write-Host 'Reload the sheet and use the "BFD Sync" menu:'
Write-Host '  Set up tabs  >  Install 5-min trigger.'
Write-Host ''
Write-Host 'Security: rotate your Vercel + Supabase tokens now that this ran.' -ForegroundColor Yellow
Write-Host ''
Read-Host 'Press Enter to close this window'
