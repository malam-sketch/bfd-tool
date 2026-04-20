#!/usr/bin/env bash
# BFD Tool — one-shot deploy script (macOS / Linux)
# Usage:
#   1. Copy .env.example to .env and fill in real secret values.
#   2. cd to this folder, then `./deploy.sh`
#
# All secrets are read from .env (gitignored). Never paste tokens into this file.

set -euo pipefail

# ────── Load .env ──────
if [ ! -f .env ]; then
  echo "ERROR: .env not found. Copy .env.example to .env and fill in real values." >&2
  exit 1
fi
set -a
. ./.env
set +a

: "${VERCEL_TOKEN:?VERCEL_TOKEN missing in .env}"
: "${SUPABASE_ACCESS_TOKEN:?SUPABASE_ACCESS_TOKEN missing in .env}"
: "${SUPABASE_DB_PASSWORD:?SUPABASE_DB_PASSWORD missing in .env}"
: "${SUPABASE_PROJECT_REF:=zoloimrouvalyobzoeia}"
: "${VERCEL_PROJECT_NAME:=bfd-tool}"
export VERCEL_TOKEN SUPABASE_ACCESS_TOKEN

blue()  { printf "\033[36m%s\033[0m\n" "$*"; }
green() { printf "\033[32m%s\033[0m\n" "$*"; }
yellow() { printf "\033[33m%s\033[0m\n" "$*"; }

# ────── Tool install ──────
blue "→ Checking CLIs"
if ! command -v vercel >/dev/null; then npm install -g vercel; fi
if ! command -v supabase >/dev/null; then
  if command -v brew >/dev/null; then
    brew install supabase/tap/supabase
  else
    echo "Install Supabase CLI first: https://supabase.com/docs/guides/cli/getting-started"
    exit 1
  fi
fi

# ────── Supabase: wipe + push ──────
blue "→ Linking Supabase project $SUPABASE_PROJECT_REF"
supabase link --project-ref "$SUPABASE_PROJECT_REF" --password "$SUPABASE_DB_PASSWORD"

blue "→ Applying migration (wipes old BFD data)"
supabase db push --password "$SUPABASE_DB_PASSWORD" --include-all

# ────── Vercel: fresh deploy ──────
blue "→ Removing any existing $VERCEL_PROJECT_NAME Vercel project"
vercel projects rm "$VERCEL_PROJECT_NAME" --token "$VERCEL_TOKEN" --yes 2>/dev/null || true

blue "→ Creating fresh production deployment"
vercel deploy --prod --name "$VERCEL_PROJECT_NAME" --token "$VERCEL_TOKEN" --yes

green "✓ Deploy complete."
cat <<EOF

Apps Script (one-time, already done on production):
  The master sheet "BFD Tool v4.1 - Master" has apps-script/Code.gs bound to it
  (script id 10nEwNEadeouYRABXLd6-Z95DRMX9RgJXudEO7veGKR-6xH91dU_jTJGI) and a
  5-minute time-based trigger installed. If you ever re-bootstrap it:
    1. Open the sheet → Extensions → Apps Script.
    2. Paste apps-script/Code.gs into Code.gs, save.
    3. Reload the sheet and use the "BFD Sync" menu:
         Set up tabs → Install 5-min trigger.

EOF
yellow "⚠ Rotate your Vercel + Supabase tokens now that the deploy is done."
