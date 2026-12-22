# DocuSeal Deployment Guide (`sign.withreflex.app`)

This directory contains the deployment configuration, backup/restore scripts, and operations documentation for running DocuSeal from `reflex-agi/docuseal` on Azure VM `vm-docuseal` (`rg-docuseal`, Central India).

## Architecture

- **App:** Built from this fork's `master` branch (`ghcr.io/reflex-agi/docuseal:<commit-sha>`), running on Docker Compose in `/opt/docuseal`.
- **Database & Files:** Default SQLite database and uploads in `/opt/docuseal/docuseal` (mounted to `/data/docuseal`). Also stores `docuseal.env` (contains `SECRET_KEY_BASE` — **never overwrite or delete this file**).
- **HTTPS:** Caddy (`caddy:2.10.2-alpine`) terminates TLS for `sign.withreflex.app` with automatic Let's Encrypt certificates stored in `/opt/docuseal/caddy/data` and redirects HTTP (80) to HTTPS (443).
- **Network:** Port 3000 is internal to the Docker network and never exposed externally.
- **Email:** Google Workspace SMTP (`smtp.gmail.com:587`, STARTTLS) configured in `/opt/docuseal/smtp.env` (`chmod 600`, kept only on the VM).
- **Backups:** Encrypted with `age` (`/etc/docuseal-backup.agekey`) and uploaded via the VM's managed identity to private Azure Blob Storage (`stdocusealbak719fb8/docuseal-backups` in `southindia`, soft delete + 30-day retention).

## Deploying a Change

Push any commit to `master` on `reflex-agi/docuseal`:

```bash
git push origin master
```

GitHub Actions (`.github/workflows/deploy.yml`) will automatically:
1. Validate `deploy/*.sh` and `deploy/docker-compose.yml`.
2. Build the `linux/amd64` Docker image and push `ghcr.io/reflex-agi/docuseal:<sha>`.
3. Authenticate to Azure via OIDC (scoped to `reflex-agi/docuseal:master` and `vm-docuseal` only).
4. Run `/opt/docuseal/scripts/deploy.sh` via `az vm run-command`:
   - Takes a pre-deploy SQLite online backup + uploads + `docuseal.env`.
   - Applies any updated `deploy/docker-compose.yml` or `deploy/Caddyfile`.
   - Pulls the exact SHA image, restarts containers, and runs a local health check on `/up`.
   - Automatically rolls back (previous image, Compose/Caddyfile, and pre-deploy backup if database migrations ran) if the health check fails.

## Manual Start / Stop (on the VM)

```bash
cd /opt/docuseal
docker compose ps
docker compose logs -f app
docker compose restart app
docker compose down    # stops containers; preserves ./docuseal and ./caddy
docker compose up -d
```

## Rolling Back Manually

To roll back to a previous known-good commit SHA:

```bash
# Option A: Revert in git (recommended — keeps git and production in sync)
git revert <bad-commit-sha>
git push origin master

# Option B: Immediate rollback on the VM
sudo /opt/docuseal/scripts/deploy.sh ghcr.io/reflex-agi/docuseal:<good-commit-sha>
```

If database migrations ran and you also need to restore the pre-deploy database state, see **Restoring a Backup** below.

## Pulling Upstream Releases (Manual)

Do not auto-merge upstream. To update to a newer upstream release tag (e.g. `3.5.0`):

```bash
git fetch upstream --tags
git checkout master
git pull origin master
# Review upstream changes first
git log HEAD..upstream/master --oneline
# Merge a specific release tag (e.g. 3.5.0)
git merge 3.5.0
# Resolve any conflicts (keep deploy/ and .github/workflows/deploy.yml intact)
git push origin master
```

A pre-deploy backup is automatically taken before the new version starts.

## Backups & Decryption Key

- **Schedule:** Daily via systemd timer (`docuseal-backup.timer`) and before every deployment.
- **Logs:** `/var/log/docuseal/backup.log` and `journalctl -u docuseal-backup.service`.
- **Off-VM Key Backup:** Copy `/etc/docuseal-backup.agekey` into your password manager right away (without it, encrypted backups cannot be decrypted):
  ```bash
  ssh -i ~/.ssh/docuseal_azure azureuser@20.198.68.142 'sudo cat /etc/docuseal-backup.agekey'
  ```
  Store the output in a secure password manager / offline vault and clear your terminal scrollback.

## Restoring a Backup

1. **Test a backup in a temporary non-public container (`127.0.0.1:3999`):**
   ```bash
   sudo /opt/docuseal/scripts/restore.sh --test <blob-name.tar.gz.age>
   ```
   This downloads, decrypts, runs `PRAGMA integrity_check;`, boots a temporary container on `127.0.0.1:3999`, verifies `/up`, and removes the temporary container.

2. **Restore in place (replaces `/opt/docuseal/docuseal`):**
   ```bash
   sudo /opt/docuseal/scripts/restore.sh --in-place <blob-name.tar.gz.age>
   ```
   The previous data folder is preserved at `/opt/docuseal/docuseal.prev-restore` until you delete it.

## License Notice (AGPL-3.0 + Additional Terms)

DocuSeal is licensed under **GNU AGPL-3.0** with `LICENSE_ADDITIONAL_TERMS` (Section 7(b)):
- You must retain the original DocuSeal attribution in interactive user interfaces.
- Because AGPL-3.0 applies to network interaction, if you modify DocuSeal and run it for users over a network, you must make the corresponding source code of your modified version available under AGPL-3.0 (keeping `reflex-agi/docuseal` public satisfies this for changes pushed there).
