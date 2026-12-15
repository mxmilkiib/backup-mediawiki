#!/bin/bash

# modified from http://serom.no-ip.org/index.php/Backup_du_SeRoM_Wiki
# cc: by, sa

# Exit codes:
#   2 - Wiki web dir does not exist
#   3 - Backup failure (credential parse, mysqldump, undersized dump/archive)
#   4 - Insufficient disk space

LOG=/var/log/wikibackup.log
BKP_DIR="/home/wikibackup/mediawiki"
WIKI_WEB_DIR="/var/www/wiki.thingsandstuff.org"
MIN_FREE_MB=2048
KEEP_DAYS=7
MIN_KEEP=3
MONTHLY_KEEP=12         # earliest archive of each month is kept for this many months
MIN_FINAL_BYTES=10485760  # 10 MiB — reject final archive below this
SHRINK_THRESHOLD=0.5      # skip pruning any archive under 50% of the average size (corruption guard)

log() { echo "$(date -Iseconds) $*" | tee -a "$LOG" >&2; }

log "Backup started"

# Ensure backup directories exist
mkdir -p "$BKP_DIR/archivedwiki"

# Ensure wiki directory exists
if [ ! -d "$WIKI_WEB_DIR" ]; then
    log "ERROR: $WIKI_WEB_DIR does not exist, nothing to backup"
    exit 2
fi

# Check available disk space
FREE_MB=$(df -m "$BKP_DIR" | awk 'NR==2 {print $4}')
if [ "$FREE_MB" -lt "$MIN_FREE_MB" ]; then
    log "ERROR: Only ${FREE_MB}MB free on backup partition, need ${MIN_FREE_MB}MB"
    exit 4
fi
log "Disk space OK: ${FREE_MB}MB free"

# Parse DB credentials from LocalSettings.php
DB_NAME=$(grep "wgDBname"     "$WIKI_WEB_DIR/LocalSettings.php" | cut -d\" -f2)
DB_LOGIN=$(grep "wgDBuser"    "$WIKI_WEB_DIR/LocalSettings.php" | cut -d\" -f2)
DB_PASS=$(grep "^\$wgDBpassword" "$WIKI_WEB_DIR/LocalSettings.php" | cut -d\" -f2)

if [ -z "$DB_NAME" ] || [ -z "$DB_LOGIN" ]; then
    log "ERROR: Could not parse DB credentials from LocalSettings.php"
    exit 3
fi

# Date-stamped rotation
STAMP=$(date +%Y%m%d_%H%M)

# Prune old archives — but only if we have enough to still keep MIN_KEEP after,
# and only if existing backups aren't suspiciously small (protects against
# a DB failure replacing good backups with tiny ones over multiple days).
# The earliest archive of each month is exempt for MONTHLY_KEEP months as a
# long-term snapshot, so a prolonged silent failure cannot rotate all good
# backups out of existence.
prune_archives() {
    local dir="$1" keep_days="$2" min_keep="$3" monthly_keep="$4"
    local all=()
    while IFS= read -r f; do all+=("$f"); done < <(
        find "$dir" -maxdepth 1 -name "mediawiki-backup*.tar" -printf '%T@ %p\n' 2>/dev/null \
        | sort -rn | awk '{print $2}'
    )
    local total=${#all[@]}
    if [ "$total" -le "$min_keep" ]; then
        log "Only $total archives, keeping all (min_keep=$min_keep)"
        return
    fi
    # Compute average size of existing backups for shrink detection
    local avg_bytes=0 n=0
    for f in "${all[@]}"; do
        local sz; sz=$(stat -c%s "$f" 2>/dev/null || echo 0)
        avg_bytes=$((avg_bytes + sz)); n=$((n + 1))
    done
    [ "$n" -gt 0 ] && avg_bytes=$((avg_bytes / n))

    # Earmark earliest archive of each month as the monthly snapshot
    local -A month_first=()
    local f
    while IFS= read -r f; do
        local ym=${f##*-}; ym=${ym:0:6}
        [ -z "${month_first[$ym]+x}" ] && month_first[$ym]="$f"
    done < <(printf '%s\n' "${all[@]}" | sort)
    local monthly_days=$((monthly_keep * 31))

    local pruned=0 kept_monthly=0
    for f in "${all[@]:$min_keep}"; do
        local age_days; age_days=$(( ( $(date +%s) - $(stat -c%Y "$f" 2>/dev/null || echo 0) ) / 86400 ))
        if [ "$age_days" -ge "$keep_days" ]; then
            # Monthly snapshot: earliest of its month, retained monthly_keep months
            local ym=${f##*-}; ym=${ym:0:6}
            if [ "$age_days" -lt "$monthly_days" ] && [ "${month_first[$ym]}" = "$f" ]; then
                kept_monthly=$((kept_monthly + 1)); continue
            fi
            # Shrink guard: if this backup is < SHRINK_THRESHOLD of avg, skip pruning
            # (a tiny backup means the DB may have been wiped — keep older good ones)
            local sz; sz=$(stat -c%s "$f" 2>/dev/null || echo 0)
            if [ "$avg_bytes" -gt 0 ] && [ "$sz" -lt $((avg_bytes * 50 / 100)) ]; then
                log "WARNING: $f is ${sz}B, avg is ${avg_bytes}B — skipping prune (possible DB failure)"
                continue
            fi
            rm -f "$f"; pruned=$((pruned + 1))
        fi
    done
    log "Pruned $pruned archive(s) older than ${keep_days} days (kept $total, min_keep=$min_keep, monthly_snapshots=$kept_monthly)"
}

prune_archives "$BKP_DIR/archivedwiki" "$KEEP_DAYS" "$MIN_KEEP" "$MONTHLY_KEEP"

# SQL dump — use pipefail so mysqldump failure propagates through the pipe to zstd
log "Starting SQL dump"
set -o pipefail
nice -n 19 mysqldump --single-transaction -u "$DB_LOGIN" --password="$DB_PASS" "$DB_NAME" -c \
    2>> "$LOG" | zstd -q -19 -T0 > "$BKP_DIR/mediawiki-sql-backup.zst"
DUMP_RET=$?
set +o pipefail

if [ $DUMP_RET -ne 0 ]; then
    log "ERROR: mysqldump/zstd pipeline failed (exit $DUMP_RET)"
    rm -f "$BKP_DIR/mediawiki-sql-backup.zst"
    exit 3
fi

SQL_SIZE=$(du -sh "$BKP_DIR/mediawiki-sql-backup.zst" | cut -f1)
log "SQL dump complete: $SQL_SIZE compressed"

# Sanity check — reject suspiciously small dumps (under 10KB compressed)
SQL_BYTES=$(stat -c%s "$BKP_DIR/mediawiki-sql-backup.zst")
if [ "$SQL_BYTES" -lt 10240 ]; then
    log "ERROR: SQL dump is only ${SQL_BYTES} bytes — likely empty/corrupt, aborting"
    rm -f "$BKP_DIR/mediawiki-sql-backup.zst"
    exit 3
fi

# Tar site files (best-effort — wikibackup may lack read access to some paths)
log "Compressing site files"
nice -n 19 tar -I 'zstd -q -19 -T0' -chf "$BKP_DIR/mediawiki-php-backup.zst" "$WIKI_WEB_DIR/" 2>> "$LOG" || \
    log "WARNING: site file tar exited non-zero (partial backup)"

# Pack both .zst payloads into final uncompressed .tar container
log "Archiving into mediawiki-backup.tar"
nice -n 19 tar -c --remove-files -f "$BKP_DIR/mediawiki-backup.tar" \
    "$BKP_DIR/mediawiki-sql-backup.zst" "$BKP_DIR/mediawiki-php-backup.zst" 2>> "$LOG"

# Final size sanity check — protects against a partial/wiped backup
# replacing good archives in the synced folder
FINAL_BYTES=$(stat -c%s "$BKP_DIR/mediawiki-backup.tar" 2>/dev/null || echo 0)
if [ "$FINAL_BYTES" -lt "$MIN_FINAL_BYTES" ]; then
    log "ERROR: Final archive is only ${FINAL_BYTES} bytes (min ${MIN_FINAL_BYTES}) — aborting, keeping existing backups"
    rm -f "$BKP_DIR/mediawiki-backup.tar"
    exit 3
fi

# Move to syncthing-watched folder
mv "$BKP_DIR/mediawiki-backup.tar" "$BKP_DIR/archivedwiki/mediawiki-backup-${STAMP}.zst.tar"

FINAL_SIZE=$(du -sh "$BKP_DIR/archivedwiki/mediawiki-backup-${STAMP}.zst.tar" | cut -f1)
log "Backup complete: archivedwiki/mediawiki-backup-${STAMP}.zst.tar ($FINAL_SIZE)"
exit 0
