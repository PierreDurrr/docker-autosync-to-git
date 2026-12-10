#!/usr/bin/env bash
set -euo pipefail

# --- VERSION CORRIGÉE (RÉVISION 5) ---
# Historique des changements :
#   - FIX : `git clean -fd` effaçait silencieusement les brouillons non commités
#     de 0_template/ (désormais exclu via -e).
#   - FIX : filtre fstab — garde-fou si swap.img absent ou en dernière ligne.
#   - FIX : /tmp/sync_fstab_temp → mktemp.
#   - NEW : chiffrement OPTIONNEL des secrets (sops + age) via SOPS_ENCRYPT,
#     avec anti-bruit (empreinte plaintext+clé + blob Git + type effectif dans
#     SOPS_STATE) et repli binaire si sops ne sait pas parser le format.
#   - NEW : scan de fuite par contenu optionnel (GITLEAKS=true) avant commit.
#   - FIX (rev 5) :
#     * Décalage de colonne corrigé à la lecture de SOPS_STATE (`read -r oldh
#       oldblob oldkind` au lieu de `read -r _ ...`) — l'anti-bruit fonctionnait
#       à vide et aurait rechiffré tous les secrets à chaque run.
#     * Aide de restauration des replis binaires corrigée (`sops -d
#       --input-type binary --output-type binary`).
#     * `git hash-object --path="$rel" --stdin < "$TMP_ENC"` pour compatibilité
#       toutes versions de Git.
#     * Validation stricte des 5 booléens de conf + vérification de `curl` si
#       ALERT_WEBHOOK ou HEALTHCHECKS_URL est défini.

# --- CONFIGURATION ---
SRC="/docker_data2"
REPO="/docker_data2-git-sync"
TARGET_SUBDIR="docker_data2"   # Dossier cible dans le dépôt Git
BASE_BRANCH="master"           # Branche principale (main ou master)
SYNC_BRANCH="auto-sync"        # Branche dédiée aux Pull Requests automatiques
LOCK_FILE="/run/sync-compose.lock"

# IMPORTANT : Chemin vers le fichier de règles externe
RULES="/docker_data2-script/rsync-rules.txt"

# --- OPTIONS DE SAUVEGARDE HÔTE (ACTIVABLES / DÉSACTIVABLES) ---
BACKUP_DAEMON_JSON=true
BACKUP_FSTAB=true

# --- PROTECTION DU DÉPÔT TAMPON ---
# true : si le tampon contient des commits locaux non poussés (hors commits
# « chore(sync): » de l'automatisation), le run AVORTE avec une alerte au lieu
# de les écraser via `git checkout -B`.
ABORT_ON_LOCAL_COMMITS=true

# --- RÉSEAU ---
# Durée maximale (secondes) de chaque appel git fetch / git push / gh.
NET_TIMEOUT=300

# --- CHIFFREMENT DES SECRETS (OPTIONNEL : sops + age) ---
# false : .env / clés / host_config poussés en clair (repo privé obligatoire)
# true  : chiffrement sops avant commit. Prérequis : binaire sops (backend age
#         embarqué), clé publique age dans SOPS_AGE_PUBKEY (clé privée hors ligne).
SOPS_ENCRYPT=false
SOPS_AGE_PUBKEY=""
# Empreinte SHA-256 (plaintext + clé publique) + blob Git du chiffré + TYPE de
# chiffrement effectif (dotenv/json/yaml/ini/binary), hors dépôt Git (mode 600).
# Un fichier replié en binary se déchiffre avec :
#   sops -d --input-type binary --output-type binary <fichier>
SOPS_STATE="/docker_data2-script/.sops-hashdb"
# Fichiers de secrets supplémentaires (relatifs à TARGET_SUBDIR).
# Les .env, .env.* et *.env* (toute profondeur) sont détectés automatiquement.
SOPS_EXTRA_FILES=(
  "nginxproxymanager/config/keys.json"
  "ownfoil/config/secret_key"
)

# --- SCAN DE FUITE PAR CONTENU (OPTIONNEL : gitleaks) ---
# false : détection par nom uniquement
# true  : scan de la zone de staging après sops et avant commit ; tout
#         signalement (ou erreur) dé-stage tout et avorte le run.
GITLEAKS=false

# --- ALERTES D'ÉCHEC (OPTIONNEL, FORTEMENT RECOMMANDÉ) ---
ALERT_WEBHOOK=""
ALERT_COOLDOWN=21600
ALERT_STATE="/docker_data2-script/.last-alert"
HEALTHCHECKS_URL=""

# --- ARGUMENTS (liste blanche stricte) ---
usage() {
  cat <<'EOF'
sync-compose.sh — Synchronisation /docker_data2 → GitHub (Pull Requests)

Usage :
  sync-compose.sh [options]

Options autorisées (transmises à rsync) :
  -n, --dry-run        Simulation : rien n'est commité/poussé, dépôt tampon intact
  -ni                  Simulation avec liste détaillée des fichiers
  -i                   Affichage itemize (rsync)
  -v, --verbose        Sortie rsync détaillée
  --delete-excluded    Purge du tampon les fichiers nouvellement exclus
  --itemize-changes    Liste des changements (rsync)
  --stats              Statistiques de transfert (rsync)
  --progress           Progression (rsync)
  -h, --help           Cette aide

Toute autre option est REFUSÉE (code 2). Configurez le filtrage dans rsync-rules.txt.
EOF
}

DRY=0
HELP=0
RSYNC_ARGS=()
for a in "$@"; do
  if [[ "$a" == "-h" || "$a" == "--help" ]]; then
    HELP=1
  elif [[ "$a" == "--dry-run" ]]; then
    DRY=1
    RSYNC_ARGS+=("$a")
  elif [[ "$a" =~ ^-[niv]+$ ]]; then
    [[ "$a" == *n* ]] && DRY=1
    RSYNC_ARGS+=("$a")
  elif [[ "$a" == "--delete-excluded" || "$a" == "--itemize-changes" ||
          "$a" == "--stats" || "$a" == "--progress" || "$a" == "--verbose" ]]; then
    RSYNC_ARGS+=("$a")
  else
    echo "Erreur : argument non autorisé : '$a'" >&2
    echo "Autorisés : -n/--dry-run, -i, -v, --verbose, --delete-excluded, --itemize-changes, --stats, --progress (-h/--help pour l'aide)" >&2
    exit 2
  fi
done
if [ $HELP -eq 1 ]; then usage; exit 0; fi

LOCK_BUSY=0   # run écourté par le verrou : ni alerte, ni ping de succès

# --- SORTIE : PURGE DES TEMPORAIRES + ALERTE / PING ---
finish() {
  local rc=$?
  if [ -n "${TMP_FSTAB:-}" ]; then rm -f -- "$TMP_FSTAB" 2>/dev/null || true; fi
  if [ -n "${TMP_ENC:-}" ]; then rm -f -- "$TMP_ENC" 2>/dev/null || true; fi
  if [ -n "${TMP_GL:-}" ]; then rm -f -- "$TMP_GL" 2>/dev/null || true; fi
  if [ -n "${SOPS_STATE:-}" ]; then rm -f -- "$SOPS_STATE.tmp" 2>/dev/null || true; fi

  if [ "${DRY:-1}" -eq 0 ] && [ "${LOCK_BUSY:-0}" -eq 0 ]; then
    if [ "$rc" -eq 0 ]; then
      if [ -n "${ALERT_STATE:-}" ]; then rm -f -- "$ALERT_STATE" 2>/dev/null || true; fi
      if [ -n "${HEALTHCHECKS_URL:-}" ]; then
        curl -fsS --max-time 10 "$HEALTHCHECKS_URL" >/dev/null || true
      fi
    else
      if [ -n "${HEALTHCHECKS_URL:-}" ]; then
        curl -fsS --max-time 10 "${HEALTHCHECKS_URL%/}/fail" >/dev/null || true
      fi
      if [ -n "${ALERT_WEBHOOK:-}" ]; then
        local send=1 now last
        if [ -f "${ALERT_STATE:-/nonexistent}" ]; then
          now=$(date +%s); last=$(stat -c %Y "$ALERT_STATE" 2>/dev/null || echo 0)
          if [ $((now - last)) -lt "${ALERT_COOLDOWN:-0}" ]; then send=0; fi
        fi
        if [ "$send" -eq 1 ]; then
          if curl -fsS --max-time 10 -H 'Content-Type: application/json' \
            -d "$(printf '{"content": "❌ sync-compose : échec (code %s) sur %s à %s"}' "$rc" "$(hostname)" "$(date '+%F %T')")" \
            "$ALERT_WEBHOOK" >/dev/null; then
            touch "$ALERT_STATE" 2>/dev/null || true
          fi
        fi
      fi
    fi
  fi
  return 0
}
trap finish EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
trap 'exit 129' HUP

# Validation stricte des booléens (APRÈS le trap : une coquille alerte)
for var in SOPS_ENCRYPT GITLEAKS ABORT_ON_LOCAL_COMMITS BACKUP_DAEMON_JSON BACKUP_FSTAB; do
  case "${!var}" in
    true|false) ;;
    *) echo "Erreur : $var doit valoir true ou false (reçu : '${!var}')" >&2; exit 1 ;;
  esac
done

export GIT_TERMINAL_PROMPT=0 GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1

# --- OUTILS REQUIS ---
for cmd in git rsync flock timeout; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "Erreur : commande requise absente : $cmd" >&2; exit 1; }
done
if [ $DRY -eq 0 ]; then
  command -v gh >/dev/null 2>&1 || { echo "Erreur : commande requise absente : gh" >&2; exit 1; }
  if [ -n "${ALERT_WEBHOOK:-}" ] || [ -n "${HEALTHCHECKS_URL:-}" ]; then
    command -v curl >/dev/null 2>&1 || { echo "Erreur : ALERT_WEBHOOK/HEALTHCHECKS_URL défini mais binaire manquant : curl" >&2; exit 1; }
  fi
fi
if [ "$GITLEAKS" = true ]; then
  command -v gitleaks >/dev/null 2>&1 || { echo "Erreur : GITLEAKS=true mais binaire manquant : gitleaks" >&2; exit 1; }
fi

# --- VERROU D'EXÉCUTION UNIQUE ---
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  echo "Une synchronisation est déjà en cours. Abandon."
  LOCK_BUSY=1
  exit 0
fi

# --- VÉRIFICATIONS PRÉALABLES ---
if [ ! -d "$SRC" ]; then
  echo "Erreur : Le dossier source $SRC est introuvable." >&2
  exit 1
fi

if [ ! -d "$REPO/.git" ]; then
  echo "Erreur : Le dépôt Git $REPO n'est pas initialisé." >&2
  exit 1
fi

grep -q '^+ ' "$RULES" 2>/dev/null || { echo "Règles absentes ou invalides : $RULES" >&2; exit 1; }

cd "$REPO"

# --- GESTION INTELLIGENTE DE LA BRANCHE DE PR ---
if [ $DRY -eq 0 ]; then
  if [ "$ABORT_ON_LOCAL_COMMITS" = true ]; then
    LOCAL_ONLY=$(git log --branches --not --remotes --format='%h %s' 2>/dev/null \
      | grep -v ' chore(sync):' || true)
    if [ -n "$LOCAL_ONLY" ]; then
      echo "Erreur : commits locaux non poussés dans $REPO (hors synchro auto) — run avorté pour ne pas les écraser :" >&2
      printf '  %s\n' "$LOCAL_ONLY" >&2
      echo "Poussez-les (ou éditez dans un autre clone), ou mettez ABORT_ON_LOCAL_COMMITS=false." >&2
      exit 1
    fi
  fi

  git reset --hard -q
  git clean -fd -q -e 0_template
  timeout "$NET_TIMEOUT" git fetch origin --prune

  OPEN_COUNT=$(timeout "$NET_TIMEOUT" gh pr list --head "$SYNC_BRANCH" --state open --json number -q 'length')
  case "$OPEN_COUNT" in
    ''|*[!0-9]*)
      echo "Erreur : réponse inattendue de gh pr list ('$OPEN_COUNT') — run avorté." >&2
      exit 1 ;;
  esac
  PR_STATE=NONE
  if [ "$OPEN_COUNT" -gt 0 ]; then PR_STATE=OPEN; fi

  if [ "$PR_STATE" = "OPEN" ]; then
    echo "PR déjà ouverte sur $SYNC_BRANCH : mise à jour de la branche existante."
    git checkout -B "$SYNC_BRANCH" "origin/$SYNC_BRANCH"
  else
    echo "Aucune PR ouverte : préparation d'une nouvelle branche depuis $BASE_BRANCH."
    git checkout -B "$SYNC_BRANCH" "origin/$BASE_BRANCH"
  fi

  mkdir -p "$REPO/$TARGET_SUBDIR"
else
  if [ ! -d "$REPO/$TARGET_SUBDIR" ]; then
    echo "Simulation : création de $TARGET_SUBDIR/ (vide), nécessaire à la simulation — aucun contenu écrit."
    mkdir -p "$REPO/$TARGET_SUBDIR"
  fi
fi

# --- SYNCHRONISATION LECTURE SEULE DEPUIS /docker_data2 ---
RSYNC_RC=0
rsync -a --delete --prune-empty-dirs \
  --filter="merge $RULES" \
  --exclude='*' \
  ${RSYNC_ARGS[@]+"${RSYNC_ARGS[@]}"} \
  "$SRC/" "$REPO/$TARGET_SUBDIR/" || RSYNC_RC=$?
case "$RSYNC_RC" in
  0) ;;
  24) echo "Avertissement : des fichiers ont disparu pendant la copie (rsync 24) — toléré." >&2 ;;
  *)  echo "Erreur : rsync a échoué (code $RSYNC_RC)." >&2; exit "$RSYNC_RC" ;;
esac

# --- NETTOYAGE DES DONNÉES VOLATILES ---
SEERR_SETTINGS="$REPO/$TARGET_SUBDIR/seerr/config/settings.json"
if [[ $DRY -eq 0 && -f "$SEERR_SETTINGS" ]]; then
  sed -i -E 's/"lastScan": *[0-9]+/"lastScan": 0/g' "$SEERR_SETTINGS"
fi

DIYHUE_DIR="$REPO/$TARGET_SUBDIR/diyhue/config"
if [[ $DRY -eq 0 && -d "$DIYHUE_DIR" ]]; then
  find "$DIYHUE_DIR" -maxdepth 1 -name "*.yaml" -exec sed -i -E \
    -e "s/(localtime: ')[0-9T:-]+(')/\11970-01-01T00:00:00\2/g" \
    -e "s/(lastupdated: ')[0-9T:.-]+Z(')/\11970-01-01T00:00:00.000Z\2/g" \
    -e "s/(buttonevent: )[0-9]+/\10/g" {} +
fi

if [[ $DRY -eq 0 && -f "$REPO/$TARGET_SUBDIR/.env" ]]; then
  chmod 600 "$REPO/$TARGET_SUBDIR/.env"
fi

# --- SYNCHRONISATION DES CONFIGURATIONS HÔTE (DAEMON & FSTAB FILTRÉ) ---
HOST_CONFIG_DIR="$REPO/host_config"
if [ $DRY -eq 0 ]; then mkdir -p "$HOST_CONFIG_DIR"; fi
HOST_DRY_NODIR=0
if [ $DRY -eq 1 ] && [ ! -d "$HOST_CONFIG_DIR" ]; then HOST_DRY_NODIR=1; fi

# 1. Gestion de daemon.json
RSYNC_DAEMON_OPTS="-a"
if [ $DRY -eq 1 ]; then RSYNC_DAEMON_OPTS="-a -ni"; fi

if [ "$BACKUP_DAEMON_JSON" = true ] && [ -f "/etc/docker/daemon.json" ]; then
  if [ $HOST_DRY_NODIR -eq 1 ]; then
    echo ">f+++++++++ host_config/daemon.json (nouveau dossier host_config/)"
  else
    rsync $RSYNC_DAEMON_OPTS "/etc/docker/daemon.json" "$HOST_CONFIG_DIR/daemon.json"
  fi
else
  if [ $DRY -eq 0 ]; then rm -f "$HOST_CONFIG_DIR/daemon.json"; fi
fi

# 2. Gestion de fstab
if [ "$BACKUP_FSTAB" = true ] && [ -f "/etc/fstab" ]; then
  TMP_FSTAB=$(mktemp)

  if grep -q 'swap\.img' /etc/fstab; then
    sed '0,/swap\.img/d' /etc/fstab > "$TMP_FSTAB"
    grep -qvE '^[[:space:]]*(#|$)' "$TMP_FSTAB" || cp /etc/fstab "$TMP_FSTAB"
  else
    cp /etc/fstab "$TMP_FSTAB"
  fi

  RSYNC_FSTAB_OPTS="-a -c"
  if [ $DRY -eq 1 ]; then RSYNC_FSTAB_OPTS="-a -c -ni"; fi

  if [ $HOST_DRY_NODIR -eq 1 ]; then
    echo ">f+++++++++ host_config/fstab (nouveau dossier host_config/)"
  else
    rsync $RSYNC_FSTAB_OPTS "$TMP_FSTAB" "$HOST_CONFIG_DIR/fstab"
  fi
  rm -f "$TMP_FSTAB"
  TMP_FSTAB=""
else
  if [ $DRY -eq 0 ]; then rm -f "$HOST_CONFIG_DIR/fstab"; fi
fi

if [ $DRY -eq 0 ]; then find "$HOST_CONFIG_DIR" -type d -empty -delete 2>/dev/null || true; fi

# --- CHIFFREMENT DES SECRETS (sops/age, optionnel) ---
if [ $DRY -eq 0 ] && [ "$SOPS_ENCRYPT" = true ]; then
  command -v sops >/dev/null 2>&1 || {
    echo "Erreur : SOPS_ENCRYPT=true mais binaire manquant : sops" >&2
    exit 1
  }
  [[ "$SOPS_AGE_PUBKEY" =~ ^age1[a-z0-9]+(,age1[a-z0-9]+)*$ ]] || {
    echo "Erreur : SOPS_AGE_PUBKEY invalide ou vide (attendu : age1…, jamais AGE-SECRET-KEY-…)." >&2
    exit 1
  }
  ( umask 077; touch "$SOPS_STATE" )
  chmod 600 "$SOPS_STATE"

  sops_encrypt() {
    sops -e --age "$SOPS_AGE_PUBKEY" --input-type "$1" --output-type "$1" "$2"
  }

  abort_encrypt() {
    rm -f -- "${TMP_ENC:-}" "$SOPS_STATE.tmp" 2>/dev/null || true
    echo "Erreur : chiffrement sops impossible pour $1 — run avorté." >&2
    exit 1
  }

  update_state() {
    local tmp="$SOPS_STATE.tmp"
    if ( umask 077; K="$1" awk -F'\t' '$1!=ENVIRON["K"]' "$SOPS_STATE" > "$tmp" ); then
      mv "$tmp" "$SOPS_STATE"
    else
      rm -f -- "$tmp"
      echo "Erreur : écriture de $SOPS_STATE impossible — run avorté." >&2
      exit 1
    fi
    printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "$SOPS_STATE"
    chmod 600 "$SOPS_STATE"
  }

  found=$(cd "$REPO/$TARGET_SUBDIR" && find . -type f \
    \( -name '.env' -o -name '.env.*' -o -name '*.env' -o -name '*.env.*' \) \
    -printf "$TARGET_SUBDIR/%P\n")

  SECRET_FILES=()
  while IFS= read -r p; do
    if [ -n "$p" ]; then SECRET_FILES+=("$p"); fi
  done < <(
    {
      printf '%s\n' "$found"
      for extra in ${SOPS_EXTRA_FILES[@]+"${SOPS_EXTRA_FILES[@]}"}; do
        if [ -f "$REPO/$TARGET_SUBDIR/$extra" ]; then printf '%s/%s\n' "$TARGET_SUBDIR" "$extra"; fi
      done
      for h in host_config/daemon.json host_config/fstab; do
        if [ -f "$REPO/$h" ]; then printf '%s\n' "$h"; fi
      done
    } | sort -u
  )

  for rel in ${SECRET_FILES[@]+"${SECRET_FILES[@]}"}; do
    f="$REPO/$rel"
    newh=$( { cat "$f"; printf '\0%s' "$SOPS_AGE_PUBKEY"; } | sha256sum | awk '{print $1}')
    oldh=""; oldblob=""; oldkind=""
    IFS=$'\t' read -r oldh oldblob oldkind < <(
      K="$rel" awk -F'\t' '$1==ENVIRON["K"]{print $2"\t"$3"\t"$4; exit}' "$SOPS_STATE" 2>/dev/null
    ) || true
    headblob=$(git rev-parse --verify -q "HEAD:$rel" || true)

    if [ -n "$headblob" ] && [ "$oldh" = "$newh" ] && [ "$oldblob" = "$headblob" ]; then
      git show "HEAD:$rel" > "$f"
      chmod 600 "$f"
    else
      case "${rel##*/}" in
        *.json)                    kind=json ;;
        *.yaml|*.yml)              kind=yaml ;;
        *.ini)                     kind=ini ;;
        .env|.env.*|*.env|*.env.*) kind=dotenv ;;
        *)                         kind=binary ;;
      esac

      TMP_ENC=$(mktemp)
      if ! sops_encrypt "$kind" "$f" > "$TMP_ENC"; then
        if [ "$kind" = binary ]; then abort_encrypt "$rel"; fi
        echo "Avertissement : $rel illisible comme $kind par sops — repli sur le chiffrement binaire. Restauration : sops -d --input-type binary --output-type binary." >&2
        kind=binary
        if ! sops_encrypt binary "$f" > "$TMP_ENC"; then abort_encrypt "$rel"; fi
      fi
      newblob=$(git hash-object --path="$rel" --stdin < "$TMP_ENC")
      mv "$TMP_ENC" "$f"
      TMP_ENC=""
      chmod 600 "$f"
      update_state "$rel" "$newh" "$newblob" "$kind"
    fi
  done

  for rel in ${SECRET_FILES[@]+"${SECRET_FILES[@]}"}; do
    grep -q 'ENC\[AES256_GCM' "$REPO/$rel" || {
      echo "Secret NON chiffré : $rel — run avorté." >&2
      exit 1
    }
  done
fi

# --- ARRÊT ICI SI DRY-RUN ---
if [ $DRY -eq 1 ]; then
  echo "✅ Simulation (dry-run) terminée. Aucune commande Git exécutée."
  exit 0
fi

# --- COMMIT, PUSH ET CRÉATION DE LA PULL REQUEST ---
if [ -n "$(git status --porcelain -- . ':!0_template')" ]; then
  TIMESTAMP=$(date '+%d/%m/%Y à %H:%M')
  CHANGED_FILES=$(git status --short -- . ':!0_template')

  git add -A -- . ':!0_template'

  # --- SCAN DE FUITE PAR CONTENU (gitleaks, optionnel) ---
  if [ "$GITLEAKS" = true ]; then
    TMP_GL=$(mktemp)
    if gitleaks protect --help >/dev/null 2>&1; then
      GL_RC=0
      gitleaks protect --staged --redact >"$TMP_GL" 2>&1 || GL_RC=$?
    else
      GL_RC=0
      gitleaks git --pre-commit --staged --redact --verbose >"$TMP_GL" 2>&1 || GL_RC=$?
    fi
    if [ "$GL_RC" -ne 0 ]; then
      cat "$TMP_GL" >&2
      rm -f -- "$TMP_GL"
      TMP_GL=""
      git reset -q
      echo "Erreur : gitleaks signale une fuite potentielle (ou une erreur de scan) dans la zone de staging — run avorté, rien n'est commité." >&2
      exit 1
    fi
    rm -f -- "$TMP_GL"
    TMP_GL=""
  fi

  git commit -m "chore(sync): mise à jour depuis /docker_data2 ($TIMESTAMP)"

  if [ "$PR_STATE" = "OPEN" ]; then
    timeout "$NET_TIMEOUT" git push origin "$SYNC_BRANCH"
    echo "Branche $SYNC_BRANCH mise à jour sur la PR existante."
  else
    timeout "$NET_TIMEOUT" git push --force-with-lease -u origin "$SYNC_BRANCH"
    timeout "$NET_TIMEOUT" gh pr create \
      --base "$BASE_BRANCH" \
      --head "$SYNC_BRANCH" \
      --title "Sync /docker_data2 du $TIMESTAMP" \
      --body "$(printf "Modifications détectées dans \`/docker_data2\` :\n\n\`\`\`text\n%s\n\`\`\`" "$CHANGED_FILES")"
    echo "Nouvelle Pull Request créée avec succès."
  fi

  # ==========================================
  # NOTIFICATION DISCORD OU TELEGRAM (Optionnel)
  # ==========================================

  # --- OPTION 1 : DISCORD ---
  # DISCORD_WEBHOOK="https://discord.com/api/webhooks/XXX/YYY"
  # PAYLOAD=$(printf '{"content": "🐳 **Nouvelle PR de sauvegarde** (%s) — fichiers modifiés : voir la PR."}' "$TIMESTAMP")
  # curl -s -H "Content-Type: application/json" -d "$PAYLOAD" "$DISCORD_WEBHOOK" >/dev/null || true

  # --- OPTION 2 : TELEGRAM ---
  # TG_TOKEN="TON_TOKEN_BOT"
  # TG_CHAT_ID="TON_ID"
  # TG_MSG="🐳 Nouvelle PR de sauvegarde ($TIMESTAMP) — voir la PR pour les fichiers modifiés."
  # curl -s -G -d chat_id="$TG_CHAT_ID" --data-urlencode text="$TG_MSG" "https://api.telegram.org/bot$TG_TOKEN/sendMessage" >/dev/null || true

else
  echo "Aucun changement détecté par rapport au dépôt."
fi
