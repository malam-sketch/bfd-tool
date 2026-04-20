# Publish this folder to GitHub (one-time setup)

This folder is ready to become a git repo. `.env` is already in `.gitignore`, so
your tokens and DB password will never be committed.

## 1. Create the empty repo on GitHub

1. Go to <https://github.com/new> (sign in as your personal account).
2. **Repository name:** `bfd-tool`
3. **Visibility:** **Private** (strongly recommended).
4. Do **not** tick "Add a README" or "Add .gitignore" — this folder already has those.
5. Click **Create repository**.

GitHub will now show a page with commands like "…or push an existing repository
from the command line". Leave that page open — you'll use the URL from it.

## 2. Open a terminal in this folder

- **Windows:** right-click inside this folder in File Explorer → **Open in Terminal**
  (or `Open Git Bash here`).
- **macOS:** right-click in Finder → **New Terminal at Folder**.

Verify you're in the right place by typing `pwd` (mac) or `cd` (Windows) — you
should see this folder's path.

## 3. Initialize the repo and push (copy-paste block)

Replace `<your-username>` with your GitHub username.

```bash
git init -b main
git add -A
git status                # sanity check — confirm `.env` is NOT listed
git commit -m "Initial commit: BFD Tool v4.5"
git remote add origin https://github.com/<your-username>/bfd-tool.git
git push -u origin main
```

When `git push` prompts for credentials:
- **Username:** your GitHub username.
- **Password:** a GitHub **Personal Access Token** (not your real password).
  Create one at <https://github.com/settings/tokens/new> with the `repo` scope.

On macOS / most Linux setups the credential helper caches this so you only enter
it once.

## 4. Sanity checks after the push

Go to `https://github.com/<your-username>/bfd-tool` and confirm:

- The repo is marked **Private** (lock icon next to the name).
- `.env` is **not** present in the file list.
- `.env.example` **is** present.
- `deploy.sh` and `deploy.ps1` show `Load .env` logic, not plaintext tokens.

If any of these fail, stop and ping me before pushing more changes.

## 5. What `.env` holds (already on your machine, never pushed)

Your local `.env` file contains three secrets used by the deploy scripts:

- `VERCEL_TOKEN` — your Vercel personal access token.
- `SUPABASE_ACCESS_TOKEN` — your Supabase personal access token.
- `SUPABASE_DB_PASSWORD` — the DB password for project `zoloimrouvalyobzoeia`.

**It's worth rotating all three** now that this code is leaving your laptop:
`.env` stays local, but a clean rotation is good hygiene. Update `.env` after
rotating.

## 6. Future contributors

Anyone cloning this repo runs:

```bash
cp .env.example .env
# …fill in their own tokens…
./deploy.sh          # or .\deploy.ps1 on Windows
```

They never receive your tokens from the repo itself — they get their own.
