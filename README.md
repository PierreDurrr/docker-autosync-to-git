# 🐳 Docker Auto-Sync to GitHub (PRA)

Ce projet met en place une sauvegarde automatisée, sécurisée et intelligente des configurations Docker (`docker-compose.yml`, `.env`, fichiers `.md`, `.txt`, configurations ciblées et `config.xml` des apps *arr) **ainsi que de certaines configurations de l'hôte** (`/etc/docker/daemon.json`, `/etc/fstab` filtré) depuis un serveur de production vers un dépôt GitHub privé (`https://github.com/PierreDurrr/Compose`). Un chiffrement **optionnel** des secrets (`sops` + `age`) et un scan de fuite **optionnel** par contenu (`gitleaks`) peuvent être activés avant l'envoi sur GitHub.

---

## 🎯 1. Objectifs et Cahier des charges

* **Ciblage strict :** Sauvegarder uniquement les fichiers de configuration texte (Infrastructure as Code) et exclure toutes les données lourdes, dynamiques ou sensibles (bases de données SQLite, logs, caches) générées par les conteneurs.
* **Non-intrusif (Lecture seule) :** Ne jamais arrêter ni perturber les conteneurs en production dans `/docker_data2` pendant la sauvegarde.
* **Validation humaine :** Créer automatiquement des **Pull Requests** sur une branche dédiée (`auto-sync`) plutôt que de pousser directement sur `master`, afin de garder un contrôle visuel avant fusion.
* **Silencieux :** Ne déclencher de commit, de Pull Request et de notification **que** s'il y a eu une véritable modification.
* **Résilience absolue (Fail-Safe) :** En cas de coupure internet ou d'erreur GitHub, le script s'arrête proprement, **alerte**, et s'auto-répare lors de l'exécution suivante.

---

## 🏗️ 2. Architecture et Choix Techniques

### Arborescence sur le serveur hôte
```text
/
├── docker_data2/                  # 🔴 PRODUCTION (Source de vérité - Lecture seule pour le script)
│   ├── .env
│   ├── _test/                     # Ignoré (commence par _)
│   └── yamtrack/
│       ├── docker-compose.yml
│       └── config/                # Ignoré par défaut (contient db.sqlite3, etc.)
│
├── docker_data2-git-sync/         # 🟡 DOSSIER TAMPON (Dépôt Git local cloné)
│   │                              #    ⚠️ Réservé à l'AUTOMATISATION : ne jamais y éditer
│   │                              #    manuellement (voir Règle n°1). L'édition se fait
│   │                              #    dans UN AUTRE clone (Étape 3.5).
│   ├── .git/
│   ├── 0_template/                # 🟢 Dossier protégé : exclu de rsync --delete, de git clean,
│   │                              #    et des PR automatiques (pathspec '!0_template') — mais ses
│   │                              #    fichiers SUIVIS restent revertés par git reset --hard et
│   │                              #    toute modification NON COMMISE y est détruite au run suivant.
│   ├── docker_data2/              # Cible de la synchronisation rsync
│   └── host_config/               # 🟣 Configurations de l'hôte (daemon.json, fstab filtré)
│                                   #    — créée par le script, jamais touchée par rsync ;
│                                   #    chiffrée par sops quand SOPS_ENCRYPT=true
│
└── docker_data2-script/           # 🔵 SCRIPTS D'EXÉCUTION
    ├── sync-compose.sh            # Script principal
    ├── rsync-rules.txt            # Règles de filtrage rsync (inclusions/exclusions)
    ├── .sops-hashdb               # (si SOPS_ENCRYPT=true) empreintes + blobs + types (chmod 600)
    ├── .last-alert                # (si ALERT_WEBHOOK) anti-spam du webhook
    └── README.md                  # Documentation
```

### Pourquoi ces choix d'architecture ?
1. **`rsync` en amont plutôt qu'un simple `.gitignore` :** Filtrer avec `rsync` évite de copier des gigaoctets de bases SQLite dans le dossier tampon (économie d'écriture disque et de RAM) et évite les conflits de sous-modules si un conteneur possède lui-même un dossier `.git/config`.
2. **Exécution sur l'hôte (Bare-Metal) vs Conteneur Docker :** 
   * *Indépendance :* Si le démon Docker tombe en panne, le script de sauvegarde sur l'hôte continue de fonctionner.
   * *Permissions :* Évite les conflits de droits Linux (`UID/GID`) sur les volumes montés et les fichiers `.env` en `chmod 600`.
   * *Sécurité :* Les tokens GitHub restent confinés dans l'environnement `root` de l'hôte, sans avoir à les injecter dans un conteneur.
3. **`systemd` (Timer + Service) vs `cron` :** `systemd` garantit un environnement d'exécution propre (`HOME=/root`), centralise les journaux dans `journalctl`, empêche les exécutions fantômes et rattrape les sauvegardes manquées si le serveur était éteint (`Persistent=true`).

---

## 🔑 3. Prérequis et Connexion à Git / GitHub

Toutes les opérations sont réalisées en tant que `root` sur l'hôte.

### Étape 3.1 : Installation des paquets requis (`git`, `rsync`, `curl`, `gh`)
```bash
apt update && apt install -y git rsync curl gpg

# Installation officielle de GitHub CLI (gh) sur Debian/Ubuntu
mkdir -p -m 755 /etc/apt/keyrings
curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg | tee /etc/apt/keyrings/githubcli-archive-keyring.gpg > /dev/null
chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" | tee /etc/apt/sources.list.d/github-cli.list > /dev/null
apt update && apt install -y gh
```

### Étape 3.2 : Configuration de l'identité Git (sur l'hôte)
Indispensable pour que le script puisse créer des commits :
```bash
git config --global user.name "PierreDurrr"
git config --global user.email "ton-email@domaine.com"
```

### Étape 3.3 : Authentification GitHub CLI (`gh`) et liaison avec Git
Lancer l'assistant d'authentification :
```bash
gh auth login
```
Paramètres à sélectionner dans l'assistant :
1. **Where do you use GitHub?** `GitHub.com`
2. **Preferred protocol for Git operations?** `HTTPS`
3. **Authenticate Git with your GitHub credentials?** `Yes`
4. **How would you like to authenticate?** 
   * Soit via `Login with a web browser` (copier le code à 8 caractères sur `https://github.com/login/device`).
   * Soit via `Paste an authentication token` (Personal Access Token).
     * *Note Token (Classic) :* Cocher les scopes `repo` et `workflow`.
     * *Note Token (Fine-grained) :* Donner l'accès au dépôt `Compose` avec les permissions **Contents** (`Read and write`), **Pull requests** (`Read and write`) et **Metadata** (`Read-only`).

Forcer la liaison des identifiants `gh` avec `git` et vérifier le statut :
```bash
gh auth setup-git
gh auth status
```

### Étape 3.4 : Clonage du dépôt dans le dossier tampon
```bash
git clone https://github.com/PierreDurrr/Compose.git /docker_data2-git-sync
mkdir -p /docker_data2-git-sync/docker_data2
```

### Étape 3.5 : Cloner le dépôt d'ÉDITION (distinct du tampon)
```bash
git clone https://github.com/PierreDurrr/Compose.git ~/compose-edit
```
Ce second clone est là où l'on édite `0_template/` et tout autre contenu du dépôt (par PR vers `master`). Voir Règle n°1 pour le pourquoi — le tampon est un automate, pas un espace de travail.

---

## 🚀 4. Le Fichier de Règles et le Script de Synchronisation

Créer le dossier des scripts :
```bash
mkdir -p /docker_data2-script
```

### Étape 4.1 : Créer le fichier de règles (`rsync-rules.txt`)
```bash
nano /docker_data2-script/rsync-rules.txt
```

Contenu de `/docker_data2-script/rsync-rules.txt` — même structure que ci-dessous ; consultez le fichier réel sur l'hôte (le dépôt peut avoir évolué : dernier ajout `+ /*/config/config.xml` en Section 3) :

```text
# =========================================================================
# NOTICE
# =========================================================================
# Filtre rsync (syntaxe "merge") : sauvegarde les fichiers de configuration
# des apps /docker_data2, SANS leurs données volumineuses (bases de données,
# caches, médias). Les bases sont gérées séparément par db-inventory.sh +
# db-dump.sh (dumps cohérents vers /var/backups/db-staging).
# Lecture de haut en bas : la 1ère règle qui correspond gagne — les
# exclusions fines précèdent donc toujours les inclusions larges.
# Le "- *" final est le filet : tout ce qui n'est pas explicitement
# inclus au-dessus est exclu.
# =========================================================================
# LEXIQUE RAPIDE DE SYNTAXE
# -------------------------------------------------------------------------
# +  : INCLURE (attention à bien mettre un espace après le +)
# -  : EXCLURE (attention à bien mettre un espace après le -)
# P  : PROTÉGER sur la destination (empêche la suppression d'un élément)
#
# /*/  : N'explore QUE le premier niveau de sous-dossiers (bloque la profondeur).
# /*** : Cible un dossier ET tout son contenu, de manière récursive.
# *    : Remplace n'importe quel texte (sauf un slash /).
# =========================================================================
# (Sections 1 à 5 : voir le fichier /docker_data2-script/rsync-rules.txt
# de l'hôte — copie source de vérité. Le README ne le duplique plus pour
# éviter une nouvelle divergence doc/code.)
```

### Étape 4.2 : Créer le script principal (`sync-compose.sh`)
```bash
nano /docker_data2-script/sync-compose.sh
```

Le script n'est pas dupliqué dans ce README : **le fichier de l'hôte est la source de vérité** (les re-copies du README ont déjà divergé une fois). Structure du script, pour orientation (version 4.1) :

1. **Configuration** : `SRC`, `REPO`, branches, `LOCK_FILE`, `RULES`, `ABORT_ON_LOCAL_COMMITS`, `NET_TIMEOUT`.
2. **Options hôte** : `BACKUP_DAEMON_JSON`, `BACKUP_FSTAB` (voir Étape 4.3).
3. **Options chiffrement** : `SOPS_ENCRYPT`, `SOPS_AGE_PUBKEY`, `SOPS_STATE`, `SOPS_EXTRA_FILES` (voir Étape 4.4) + **validation stricte des booléens** posée APRÈS le trap d'alerte (une faute de frappe alerte).
4. **Scan de fuite par contenu** : `GITLEAKS` (voir Étape 4.5).
5. **Alertes** : `ALERT_WEBHOOK`, `ALERT_COOLDOWN`, `HEALTHCHECKS_URL`.
6. **Arguments en liste blanche stricte** (`-n`/`--dry-run`, `-i`, `-v`, `--delete-excluded`, `--itemize-changes`, `--stats`, `--progress`, `-h`/`--help` qui affiche l'usage du script) : tout autre argument est **refusé** (code 2) — un `--include` serait inopérant (placé après le `--exclude='*'` interne) et un argument inconnu peut casser la synchro.
7. **trap EXIT + TERM/INT/HUP** : purge des temporaires, alerte webhook anti-spam, ping healthchecks (succès ou `/fail`) — sans les traps TERM/INT/HUP, un `TimeoutStartSec` de systemd tuerait bash sans exécuter le trap EXIT.
8. **Environnement réseau** : `GIT_TERMINAL_PROMPT=0`, `GH_PROMPT_DISABLED=1`, `timeout $NET_TIMEOUT` sur fetch/push/gh : un run bloqué ne tient plus le verrou indéfiniment.
9. **Verrou `flock`** : exécution unique (un run écourté par le verrou ne pingue ni n'alerte).
10. **Git (uniquement hors dry-run)** : garde `ABORT_ON_LOCAL_COMMITS` (le run **avorte** si des commits locaux non poussés existent hors synchro auto — au lieu de les écraser via `checkout -B`), `git reset --hard`, `git clean -fd -e 0_template`, `git fetch`, puis détection de la PR via **`gh pr list --head auto-sync --state open`** (réponse non numérique ou erreur gh = échec du run, jamais « pas de PR » en silence).
11. **rsync** de `/docker_data2` → tampon avec `--filter="merge $RULES"`, `--delete`, `--exclude='*'` ; le **code 24** (fichiers disparus pendant le transfert, normal sur un dossier vivant) est toléré avec un avertissement.
12. **Neutralisation volatile** (`sed`) : `lastScan` (Seerr), `localtime`/`lastupdated`/`buttonevent` (diyHue), puis `chmod 600` du `.env` racine du tampon.
13. **Configurations hôte** : `daemon.json` (copie pure), `fstab` (filtré, comparaison par checksum) — voir Étape 4.3.
14. **Chiffrement sops (si activé, hors dry-run)** — voir Étape 4.4.
15. **Sortie dry-run** : message de fin, exit 0. (Le dry-run ne crée que le dossier cible s'il manque, vide — rsync exige une destination existante pour simuler.)
16. **Commit + push + PR** : `git add -A -- . ':!0_template'` (les brouillons de `0_template/` ne partent jamais dans une PR automatique) ; **scan gitleaks de la zone de staging** si `GITLEAKS=true` (tout signalement dé-stage tout et avorte le run) ; mise à jour de la branche si PR ouverte, sinon `push --force-with-lease` + `gh pr create` (Emplacement du Module A de notification).

Verrouiller les permissions et rendre le script exécutable :
```bash
chmod 700 /docker_data2-script/sync-compose.sh
chmod 600 /docker_data2-script/rsync-rules.txt
```

### Étape 4.3 : Sauvegarde des configurations de l'hôte (intégrée au script)

En plus du contenu de `/docker_data2`, le script synchronise **deux fichiers de configuration de l'hôte lui-même** vers `host_config/` à la racine du dépôt tampon. Ces fonctions se pilotent par deux variables en tête du script :

```bash
BACKUP_DAEMON_JSON=true
BACKUP_FSTAB=true
```

**1. `/etc/docker/daemon.json` → `host_config/daemon.json`**
Copie pure via `rsync -a` (la date de modification fait foi pour détecter les changements). Si le fichier n'existe pas sur l'hôte ou si l'option est désactivée, la copie dans le dépôt est supprimée — le dépôt reflète toujours l'état réel de l'hôte.

**2. `/etc/fstab` → `host_config/fstab` (filtré)**
Le fstab est copié **après filtrage** : le script supprime tout de la ligne 1 jusqu'à la ligne `swap.img` (`sed '0,/swap\.img/d'` — le `0,/re/` teste aussi la ligne 1 : si le swap EST la première ligne, on ne coupe que jusqu'à lui, pas jusqu'au swap suivant) et ne conserve que la suite — seuls les montages de disques de données (ce qui vient après le swap) sont sauvegardés. Trois précautions importantes :
* **Comparaison par checksum (`rsync -c`) :** le fichier passe par un fichier temporaire créé à chaque exécution (date neuve) ; sans `-c`, rsync verrait une différence à chaque run et générerait un commit par heure. Le forçage par empreinte garantit qu'un commit fstab n'arrive que si le *contenu* a réellement changé.
* **Garde-fou anti-fstab-vide (absence de swap) :** si aucune ligne `swap.img` n'existe dans le fstab (autre nom de swap, swap supprimé…), le filtre sed produirait un fichier vide sauvegardé sans erreur. Dans ce cas le script sauvegarde le fstab **complet**.
* **Garde-fou anti-fstab-vide (swap en dernière ligne, ou suivi de commentaires) :** cas Ubuntu standard sans montage ajouté — le filtrage « après le swap » ne laisse que des commentaires/lignes vides. Même réponse : si aucune ligne *utile* ne subsiste, le fstab **complet** est sauvegardé.

⚠️ Si votre swap ne s'appelle pas `/swap.img`, adaptez le filtre dans le script (`grep -q 'swap\.img'` et `sed '0,/swap\.img/d'`).

**Sécurité de ces fichiers :** `daemon.json` peut contenir des identifiants de registre/proxy, et un fstab peut contenir un `password=` en ligne ou un chemin `credentials=` — c'est pourquoi ces fichiers sont **inclus dans le chiffrement sops** quand `SOPS_ENCRYPT=true` (et scannés par gitleaks quand `GITLEAKS=true`). Ils ne partent en clair que si les deux options sont désactivées (repo privé requis).

**Contrepartie assumée :** chiffrés (format binary pour le fstab), ces fichiers deviennent **opaques dans la diff de PR** — on ne peut plus relire visuellement ce qui a changé ; seul `sops -d` (clé privée du coffre) les rend lisibles. Arbitrage retenu : la sécurité d'un chiffrement intégral plutôt qu'un filtrage ligne par ligne (`password=`/`credentials=`), qui serait aussi fragile que la détection par nom (un mot-clé mal orthographié partirait en clair avec la tranquillité d'esprit en prime). Le fstab change rarement ; en cas de sinistre, c'est `sops -d` qui compte, pas la diff de PR.

**Restauration :** ces fichiers ne sont pas réinjectés automatiquement — en cas de sinistre, récupérer `host_config/daemon.json` et `host_config/fstab` depuis le dépôt (déchiffrés au besoin via `sops -d --input-type binary --output-type binary`) et les replacer manuellement dans `/etc/` après vérification du contenu.

### Étape 4.4 : Chiffrement des secrets (OPTIONNEL — sops + age)

Par défaut (`SOPS_ENCRYPT=false`), les `.env` et fichiers de clés partent **en clair** sur GitHub : acceptable uniquement tant que le dépôt reste privé et que le PAT ne fuit pas. Pour les chiffrer à la volée avant commit :

**1. Installer `sops` et `age`**

* **`age`** est disponible dans les dépôts officiels : `apt install age` fonctionne tel quel sur **Debian 12+ (Bookworm)** et **Ubuntu 22.04+** — le paquet fournit à la fois `age` et `age-keygen` :
  ```bash
  apt install -y age
  age --version && age-keygen --help | head -n 1
  ```
  (Sur Debian 11 Bullseye : `apt install age/bullseye-backports` après avoir activé les backports, ou télécharger le binaire depuis le repo GitHub `FiloSottile/age`.)

* **`sops`** n'est pas dans les dépôts apt. Les assets des releases GitHub sont **versionnés** (format `sops-vX.Y.Z.linux.amd64`, pas d'URL « latest » directe) : le plus simple est soit le paquet `.deb` publié à chaque release, soit la résolution du dernier tag via l'API GitHub :
  ```bash
  # Option A : paquet .deb de la dernière release (nom exact affiché par la commande)
  SOPS_DEB=$(curl -fsSL https://api.github.com/repos/getsops/sops/releases/latest \
    | grep -oP '"browser_download_url": "\K[^"]+_amd64\.deb' | head -n1)
  curl -fsSL -o /tmp/sops.deb "$SOPS_DEB" && apt install -y /tmp/sops.deb && rm -f /tmp/sops.deb

  # Option B : binaire nu
  SOPS_VER=$(curl -fsSL https://api.github.com/repos/getsops/sops/releases/latest | grep -oP '"tag_name": "v\K[^"]+')
  curl -fsSL -o /usr/local/bin/sops \
    "https://github.com/getsops/sops/releases/download/v${SOPS_VER}/sops-v${SOPS_VER}.linux.amd64"
  chmod 755 /usr/local/bin/sops
  ```
  (Dernière version vérifiée à la date du README : v3.13.3.)

**Le backend `age` est embarqué dans sops** : à l'exécution, seul le binaire `sops` est requis. `age-keygen` ne sert qu'une fois, à la génération de la paire de clés.

**2. Générer la clé age et la préserver :**
```bash
mkdir -p /root/.config/sops/age
age-keygen -o /root/.config/sops/age/keys.txt    # chmod 600 auto
# Noter la ligne "Public key: age1..." affichée
```
⚠️ **Le script n'a besoin que de la clé publique** (`SOPS_AGE_PUBKEY`). La clé privée n'a **pas besoin de rester sur l'hôte** : gardez-la uniquement dans le coffre hors ligne (gestionnaire de secrets, imprimé…) — sans elle, les `.env` chiffrés du dépôt sont perdus définitivement en cas de sinistre serveur. Le déchiffrement lors d'une restauration se fait avec cette copie hors ligne.

**Multi-destinataires (recommandé) :** `SOPS_AGE_PUBKEY` accepte plusieurs clés publiques séparées par des virgules (`age1cléprincipale,age1clédesecours`). Ajoutez une **clé de secours** (gardée séparément, ex. chez un proche / autre coffre) : sans elle, perdre la clé hors ligne = perdre tous les secrets chiffrés. Une rotation de clé (retrait d'une ancienne) ne rechiffre pas l'historique : les vieux chiffrés restent lisibles avec l'ancienne clé — c'est une raison de plus pour renouveler les secrets eux-mêmes.

**3. Configurer dans le script :**
```bash
SOPS_ENCRYPT=true
SOPS_AGE_PUBKEY="age1..."   # la clé publique affichée par age-keygen (une clé SECRÈTE AGE-SECRET-KEY-… est refusée par validation)
```
**Couverture des fichiers chiffrés :**
* `.env`, **`.env.*`** (`.env.local`, `.env.production`…), `*.env` (stack.env…) et `*.env.*` — détectés automatiquement à **toute profondeur** dans le tampon.
* Les fichiers de clés listés dans `SOPS_EXTRA_FILES` (`keys.json` de NPM, `secret_key` d'Ownfoil) — ajouter un chemin si une future app expose un autre fichier de secrets.
* **`host_config/daemon.json` et `host_config/fstab`** (identifiants de registre/proxy, credentials de montage).

⚠️ **Limite connue : la détection se fait par nom, jamais par contenu.** D'autres fichiers copiés par `rsync-rules.txt` peuvent contenir des secrets sans porter un nom de fichier de secret : `seerr/config/settings.json` (clés API), les configs diyHue, les `config.xml` des apps *arr (clé API locale). Si vous activez `SOPS_ENCRYPT`, passez `rsync-rules.txt` en revue et ajoutez à `SOPS_EXTRA_FILES` tout fichier copié contenant un secret — ou activez le scan par contenu (Étape 4.5), qui attrape ces fichiers même sans les lister.

**4. Comportement obtenu :**
* **Types de fichiers gérés explicitement** : l'extension `json`/`yaml`/`ini` prime (un `.env.json` est du JSON) ; les motifs `.env*`/`*.env*` sont chiffrés en `dotenv` ; tout le reste en `binary` (cas de `secret_key`, sans extension).
* Seules les **valeurs** sont chiffrées (`DB_PASS=ENC[AES256_GCM,...]`), les noms de variables restent lisibles → diffs de PR toujours exploitables (« quelle variable a changé », jamais sa valeur).
* **Repli binaire sans fuite :** si sops ne sait pas lire un fichier dans son format (valeur `.env` multiligne, JSON invalide…), le script ne pousse pas le fichier en clair et n'avorte pas non plus toute la synchro : il chiffre le fichier **en entier** (type binary) avec un avertissement dans les logs. Le type effectif est consigné dans `.sops-hashdb` (4ᵉ colonne).
* **Anti-commit-bruit à preuve de blob :** sops produit un chiffré différent à chaque exécution (nonce aléatoire) ; le script compare donc l'empreinte SHA-256 (plaintext **+ clé publique age**) et le blob Git du chiffré enregistrés dans `/docker_data2-script/.sops-hashdb` (hors dépôt, chmod 600). La version chiffrée de HEAD n'est restaurée dans le tampon **que si HEAD contient exactement le blob que nous avons produit** — ainsi, après une PR fermée sans merge ou un push raté (master encore en clair), le script **rechiffre** au lieu de restaurer le clair par erreur. *(Correction 4.1 : la lecture de cet état était décalée d'une colonne — rechiffrement complet à chaque run, une PR par heure ; le bug ne se manifeste qu'en run réel, pas en dry-run.)*
* **Rotation de clé détectée :** la clé publique fait partie de l'empreinte — changer `SOPS_AGE_PUBKEY` déclenche le re-chiffrement de tous les secrets au lieu de restaurer indéfiniment un chiffré associé à l'ancienne clé.
* **Garde-fou final avant `git add` :** chaque fichier secret du tampon doit contenir `ENC[AES256_GCM` — sinon le run avorte. Défense en profondeur contre un état corrompu ou une restauration ratée (ce n'est **pas** un contrôle de couverture : il ne voit que les fichiers que la collecte a désignés — la couverture par contenu est le rôle de gitleaks, Étape 4.5).
* **Fail loud :** si `sops` échoue définitivement (binaire absent, clé invalide, repli binaire impossible), le run **avorte** plutôt que de pousser un secret en clair.
* En dry-run, le chiffrement ne s'exécute jamais (rien n'est écrit, tampon intact).

**5. Restauration d'un secret** (avec la clé privée du coffre hors ligne) :
```bash
cd /docker_data2-git-sync   # ou tout clone du dépôt, après une restauration de sinistre

# .env chiffré en dotenv (cas standard) :
git show master:docker_data2/monapp/.env | sops -d > /docker_data2/monapp/.env

# Fichier sans extension chiffré en binary (ex. secret_key, fstab) :
git show master:docker_data2/ownfoil/config/secret_key \
  | sops -d --input-type binary --output-type binary > /docker_data2/ownfoil/config/secret_key

# ⚠️ Fichier REPLIÉ en binary (avertissement « repli sur le chiffrement binaire »
# dans les logs) : un .env dans ce cas DOIT être déchiffré en binary, sinon
# sops parserait le chiffré comme du dotenv et échouerait :
git show master:docker_data2/monapp/.env \
  | sops -d --input-type binary --output-type binary > /docker_data2/monapp/.env
# Le type effectif de chaque fichier est consigné dans /docker_data2-script/.sops-hashdb (4e colonne).
# NB : passer les DEUX flags — selon la version de sops, le flag d'entrée seul ne suffit pas toujours.
```
⚠️ **Faire un vrai test de restauration avec la clé hors ligne avant de compter dessus**, y compris pour un fichier replié en binary — c'est le cas qui ne se découvre qu'au sinistre.

**6. ⚠️ Tests avant activation :**
* **Round-trip dotenv** : le parseur dotenv de sops peut rejeter des valeurs multilignes ou des lignes `export VAR=...` — depuis le repli binaire, cela n'avorte plus la synchro, mais vérifiez quand même chaque `.env` réel pour connaître à l'avance lesquels seront concernés (et que la restauration binary fonctionne) :
  ```bash
  cp /docker_data2/monapp/.env /tmp/test.env
  sops -e --age "age1..." --input-type dotenv --output-type dotenv /tmp/test.env > /tmp/test.enc
  sops -d /tmp/test.enc | diff -u /tmp/test.env - && echo "OK round-trip dotenv"
  # Si le round-trip échoue, simuler le repli du script :
  sops -e --age "age1..." --input-type binary --output-type binary /tmp/test.env > /tmp/test.enc
  sops -d --input-type binary --output-type binary /tmp/test.enc | diff -u /tmp/test.env - && echo "OK round-trip binary"
  ```
* **Test de restauration** avec la clé privée du coffre (cf. point 5), sur au moins un `.env`, le `secret_key` et un fichier binary.
* **Premier run réel à observer** (après activation) : il doit produire **une seule** PR de chiffrement initial ; le run suivant ne doit rien proposer. Si une PR réapparaît au deuxième passage, c'est le symptôme d'un défaut de l'anti-bruit (cf. correction 4.1) — ne pas laisser tourner.

**7. ⚠️ Secrets déjà poussés en clair : activer sops ne nettoie PAS l'historique.** Les `.env` déjà commités restent dans l'historique de `master`, des commits de PR et des refs `refs/pull/*` de GitHub. **Tout secret déjà poussé doit être considéré comme compromis et renouvelé** (rotation des mots de passe/API keys concernés), indépendamment de l'activation du chiffrement. À noter : l'anti-bruit par blob est robuste aux merges squash/rebase (le blob ne dépend que du contenu), et perdre `.sops-hashdb` est sans danger — cela provoque un unique re-chiffrement, donc un commit bruyant.

### Étape 4.5 : Scan de fuite par contenu (OPTIONNEL — gitleaks)

`SOPS_ENCRYPT` détecte les secrets **par nom de fichier**. Gitleaks, lui, scanne **par contenu** : il reconnaît des centaines de formats de secrets par leur forme (clés AWS `AKIA…`, tokens GitHub `ghp_…`, clés privées, URLs avec mot de passe intégré…). C'est le seul mécanisme du pipeline qui réponde à la question *« y a-t-il un secret dans ce que je m'apprête à pousser, indépendamment de son nom de fichier ? »* — il attrape le `settings.json` de seerr, le `config.xml` d'une app *arr ou la config diyHue sans que personne ait pensé à les lister.

**1. Installer gitleaks** (binaire Go, pas dans les dépôts Debian — assets versionnés `gitleaks_<version>_linux_x64.tar.gz` sur les releases GitHub) :
```bash
GL_VER=$(curl -fsSL https://api.github.com/repos/gitleaks/gitleaks/releases/latest | grep -oP '"tag_name": "v\K[^"]+')
curl -fsSL -o /tmp/gitleaks.tgz \
  "https://github.com/gitleaks/gitleaks/releases/download/v${GL_VER}/gitleaks_${GL_VER}_linux_x64.tar.gz"
tar -xzf /tmp/gitleaks.tgz -C /tmp gitleaks && mv /tmp/gitleaks /usr/local/bin/ && rm -f /tmp/gitleaks.tgz
gitleaks version
```

**2. Activer dans le script :**
```bash
GITLEAKS=true
```
Comportement : après `git add`, juste avant le commit, gitleaks scanne **la zone de staging** (donc le tampon **après** le chiffrement sops : les fichiers chiffrés n'y figurent qu'en `ENC[AES256_GCM`). Le script sonde les deux générations de CLI (`protect --staged` avant v8.19, `git --pre-commit --staged` ensuite). Tout signalement — ou toute erreur de scan — dé-stage tout (`git reset`) et **avorte le run** : rien n'est jamais poussé. Le détail des détections va dans les logs `journalctl`, jamais dans le webhook.

**3. Régler les faux positifs AVANT de compter dessus.** Votre tampon contient des chaînes qui *ressemblent* à des secrets (hashs de mots de passe app dans les configs *arr, clés API de services locaux, chaînes base64 de certificats NPM). Au premier run, gitleaks remontera probablement des fichiers légitimes. Faites d'abord un scan à blanc, hors script :
```bash
cd /docker_data2-git-sync
# Simuler l'ajout (le scan agit sur la zone de staging, sans rien pousser) :
git add -A -- . ':!0_template'
gitleaks protect --staged --redact -v      # ou, selon la version : gitleaks git --pre-commit --staged --redact -v
git reset -q                                # dé-stage tout, rien n'est commité
```
Puis exclure les faux positifs dans un fichier `.gitleaks.toml` à la racine du dépôt (donc commité, partagé entre les clones) :
```toml
title = "Exclusions gitleaks pour le tampon Compose"

[[rules]]
# Exemple : clé API locale d'une app *arr — sensible seulement si l'app est exposée
id = "generic-api-key"
[rules.allowlist]
paths = ['''docker_data2/(radarr|sonarr|prowlarr)/config/config\.xml''']

[extend]
# Base de règles par défaut, à ajuster selon les besoins
useDefault = true
```
Rejouez le scan à blanc jusqu'à ce qu'il soit propre, **puis seulement** activez `GITLEAKS=true` dans le script.

**4. Limites honnêtes de gitleaks :**
* Faux négatifs : un mot de passe aléatoire posé sans structure reconnaissable (`DB_PASS=xK7$mQ`) n'est pas détecté — gitleaks reconnaît des *formats*, pas des intentions. Il complète la détection par nom, il ne la remplace pas conceptuellement : gardez la relecture de `rsync-rules.txt` (Règle n°2).
* Fichiers binaires : git traite certains fichiers comme binaires (certificats, images) ; gitleaks ne les scanne pas toujours — les secrets y seraient invisibles au scan.
* `GITLEAKS=false` (par défaut) : aucune couverture par contenu, la détection par nom reste seule — statut à connaître avant de décider que « c'est couvert ».

---

## ⏱️ 5. Automatisation avec Systemd (Service & Timer)

### Étape 5.1 : Créer le Service
Fichier `/etc/systemd/system/sync-compose.service` :
```ini
[Unit]
Description=Synchronisation de /docker_data2 vers GitHub (PR)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=root
Environment=HOME=/root
# Filet de sécurité : le script pose déjà ses propres timeouts (NET_TIMEOUT)
# sur chaque appel réseau, mais un oneshot sans TimeoutStartSec n'a AUCUNE
# limite par défaut — un run bloqué tiendrait le verrou flock indéfiniment.
TimeoutStartSec=15min
ExecStart=/docker_data2-script/sync-compose.sh
```
*(Au SIGTERM du timeout, les traps TERM du script purgent les temporaires, envoient le ping `/fail` et l'alerte webhook avant de sortir en 143.)*

### Étape 5.2 : Créer le Timer (Planification)
Fichier `/etc/systemd/system/sync-compose.timer` :
```ini
[Unit]
Description=Timer de synchronisation de /docker_data2

[Timer]
OnCalendar=hourly
Persistent=true
RandomizedDelaySec=120

[Install]
WantedBy=timers.target
```
*Fonctionnement :* Déclenchement toutes les heures piles avec un délai aléatoire de 0 à 120 secondes (`RandomizedDelaySec=120`) pour lisser la charge CPU. Si l'on souhaite passer à une exécution quotidienne à 03h00 du matin, remplacer `OnCalendar=hourly` par `OnCalendar=*-*-* 03:00:00`.

### Étape 5.3 : Activer et démarrer le Timer
```bash
systemctl daemon-reload
systemctl enable --now sync-compose.timer
```

---

## 💻 6. Utilisation Quotidienne, Alias et Gestion des Logs

### Arguments du script (liste blanche stricte)
```bash
/docker_data2-script/sync-compose.sh -h          # aide du script
/docker_data2-script/sync-compose.sh -ni         # simulation détaillée
/docker_data2-script/sync-compose.sh --delete-excluded   # purger un fichier nouvellement exclu
```
Autorisés : `-n`/`--dry-run`, `-i`, `-v`/`--verbose`, `--delete-excluded`, `--itemize-changes`, `--stats`, `--progress`, `-h`/`--help`. **Tout autre argument est refusé** (code 2) : un `--include` serait inopérant (placé après le `--exclude='*'` interne) et un argument inconnu peut casser la synchro. Le filtrage se configure dans `rsync-rules.txt`, pas en ligne de commande.

### Alias de synchronisation manuelle (`dcsync`)
Ajouté dans `/root/.bashrc` pour déclencher une synchronisation immédiate après modification d'un fichier et afficher les 15 dernières lignes de logs :
```bash
echo "alias dcsync='systemctl start sync-compose.service && journalctl -u sync-compose.service -n 15 --no-pager'" >> /root/.bashrc
echo "alias dcsync-test='/docker_data2-script/sync-compose.sh -ni'" >> /root/.bashrc
source /root/.bashrc
```

### Commandes utiles de suivi et de maintenance
* **Lancer une synchronisation manuelle :** `dcsync`
* **Simuler sans rien toucher :** `dcsync-test`
* **Voir la date/heure exacte de la prochaine exécution :** `systemctl list-timers sync-compose.timer`
* **Consulter les logs complets :** `journalctl -u sync-compose.service -n 30 --no-pager`
* **Effacer l'historique des logs (repartir à zéro après une erreur) :**
  ```bash
  journalctl --rotate
  journalctl --vacuum-time=1s
  ```

### ⚠️ Alertes d'échec (fortement recommandé — healthchecks en pratique indispensable)
Le script est **fail loud** (avorte plutôt que fuir un secret), et il alerte : `ALERT_WEBHOOK` (webhook Discord, avec anti-spam `ALERT_COOLDOWN` 6 h) sur tout exit ≠ 0, et ping `/fail` healthchecks immédiat sur échec. Mais **aucun webhook ne détecte un timer mort, une machine éteinte ou un run bloqué qui tient le verrou** (les runs suivants sortent alors silencieusement) : seule l'**absence de ping de succès** sur healthchecks le révèle. Le renseignement de `HEALTHCHECKS_URL` est donc, en pratique, **indispensable** :
1. Créer un check sur [healthchecks.io](https://healthchecks.io) (gratuit) avec une période de 1 h et une fenêtre de grâce adaptée ;
2. Renseigner l'URL dans le script : `HEALTHCHECKS_URL="https://hc-ping.com/<uuid>"`.
Chaque run réussi pingue ; chaque échec pingue `/fail` immédiatement ; l'absence de ping alerte. C'est le seul capteur qui couvre *tous* les modes de panne.

---

## 🛡️ 7. Règles de Gestion et Sauvegarde de Fichiers de Config

### Règle n°1 : Le dépôt tampon est réservé à l'automatisation — éditez ailleurs
Le serveur `/docker_data2` est le **maître absolu** de son contenu ; le dépôt GitHub est le maître du reste (`0_template/` ; `host_config/` est reconstruit). Trois couches de protection coexistent dans le tampon :
* **Contenu de `docker_data2/` :** rsync unidirectionnel. Tout ajout manuel sur GitHub dans `docker_data2/` sera constaté absent du serveur et proposé pour suppression à la prochaine PR.
* **Brouillons de `0_template/` :** protégés de `rsync --delete` (rsync ne cible que `docker_data2/`), de `git clean` (`-e 0_template`) et des PR automatiques (pathspec `':!0_template'` sur status/add — un brouillon non suivi ne part plus jamais dans une PR).
* **Travail commis dans le tampon :** le run **avorte** (`ABORT_ON_LOCAL_COMMITS=true`) s'il détecte des commits locaux non poussés hors synchro auto (`chore(sync):`), au lieu de les écraser via `checkout -B` — le message d'erreur les liste.

**Mais aucune de ces couches ne fait du tampon un endroit sûr pour ÉDITER :** un fichier *suivi* modifié sans commit est détruit par `git reset --hard` en début de run ; un commit local non poussé disparaît de l'arbre de travail au run suivant (récupérable seulement via reflog) ; le guard `ABORT_ON_LOCAL_COMMITS` bloque certes le run, mais bloque aussi **toutes les sauvegardes** tant que la situation n'est pas réglée. La règle opérationnelle est donc simple : **édition dans un clone séparé (`~/compose-edit`, Étape 3.5), jamais dans `/docker_data2-git-sync`** — le tampon vit sa vie d'automate, et on pousse ses éditions par PR vers `master` depuis l'autre clone.

### Règle n°2 : Comment sauvegarder les fichiers de configuration d'un nouveau conteneur ?

Toutes les inclusions et exclusions se gèrent dans `/docker_data2-script/rsync-rules.txt` (sans toucher au script `sync-compose.sh`) :

1. **Cas automatique (Pattern standard) :**
   Grâce à la section 3 de `rsync-rules.txt` (`+ /*/config/`), si un conteneur stocke sa configuration sous le nom `config.yml`, `config.yaml`, `config.json`, `config.toml`, `config.ini`, `config.cfg`, `config.xml` ou `configuration.yaml` directement dans son sous-dossier `config/`, **il est sauvegardé automatiquement** sans rien modifier.
2. **Cas spécifique (Inclusion chirurgicale) :**
   Si le fichier porte un nom particulier ou se trouve dans un sous-dossier différent, l'ajouter dans la **Section 4** de `rsync-rules.txt` (toujours **avant** le `- *` final).
   * *Exemple pour inclure un fichier précis :*
     ```text
     + /mon_conteneur/config/settings.json
     ```
   * *Exemple pour inclure tout un dossier `config/` sauf ses bases de données et logs (placer les `-` **avant** le `+`) :*
     ```text
     - /mon_conteneur/config/*.db*
     - /mon_conteneur/config/*.log*
     + /mon_conteneur/config/***
     ```
   * *Apps *arr (Sonarr, Radarr, Prowlarr…) :* leur configuration fonctionnelle vit en base de données (gérée par `db-dump.sh` → staging → restic) ; le petit `config.xml` (bind, port, clé API locale) est couvert automatiquement par le pattern `config.xml` de la Section 3.
   * *Secrets du nouveau fichier :* la détection sops est **par nom, pas par contenu**. Si le fichier contient des secrets sans porter un nom de type `.env`/`*.env`, l'ajouter à `SOPS_EXTRA_FILES` dans le script — ou activer `GITLEAKS=true` (Étape 4.5) pour un filet par contenu.
   * *Décommissionnement d'une app :* retirer ses règles ET purger le résidu du tampon (rsync ne supprime jamais un fichier non couvert par les règles) :
     ```bash
     /docker_data2-script/sync-compose.sh -ni --delete-excluded   # simuler, RELIRE la liste, puis relancer sans -n
     ```
3. **Purger du dépôt Git un fichier nouvellement exclu :**
   Si un fichier était déjà sauvegardé sur Git et que l'on vient d'ajouter une règle `- ` pour l'exclure, même purge ponctuelle que ci-dessus (`--delete-excluded`).
   ⚠️ `--delete-excluded` purge **tout** fichier du tampon non couvert par les règles : relisez la liste simulée avant de confirmer (ne doit contenir que les résidus voulus).

### Règle n°3 : Neutralisation des données volatiles (`sed`)
Certains conteneurs modifient leurs fichiers de configuration en permanence avec des horodatages ou des états matériels (ex: `lastScan` dans **Seerr**, ou `localtime`, `lastupdated` et `buttonevent` dans **diyHue**).
Pour éviter de déclencher une Pull Request toutes les heures, le script `sync-compose.sh` neutralise ces valeurs à la volée via `sed` directement dans le dossier tampon `/docker_data2-git-sync` (sans jamais toucher aux fichiers de production dans `/docker_data2`) juste avant la vérification `git status`.

---

## 🧩 8. Modules Complémentaires (Prêts à intégrer)

### Module A : Notifications (Discord / Telegram / Home Assistant)
À insérer dans `sync-compose.sh`, juste après `echo "Nouvelle Pull Request créée avec succès."` (ou juste avant le `else` du bloc de commit si l'on veut aussi être notifié des mises à jour d'une PR déjà ouverte) :

```bash
    # --- OPTION 1 : DISCORD ---
    # Message volontairement court et sans nom de fichier : rien à échapper
    # (pas de jq nécessaire), pas de dépassement des limites d'API (2000
    # caractères Discord, 4096 Telegram). '|| true' empêche set -e de tuer
    # le script ; le détail est dans la PR.
    DISCORD_WEBHOOK="https://discord.com/api/webhooks/XXX/YYY"
    PAYLOAD=$(printf '{"content": "🐳 **Nouvelle PR de sauvegarde** (%s) — fichiers modifiés : voir la PR."}' "$TIMESTAMP")
    curl -s -H "Content-Type: application/json" -d "$PAYLOAD" "$DISCORD_WEBHOOK" >/dev/null || true

    # --- OPTION 2 : TELEGRAM ---
    TG_TOKEN="TON_TOKEN_BOT"
    TG_CHAT_ID="TON_CHAT_ID"
    TG_MSG="🐳 Nouvelle PR de sauvegarde ($TIMESTAMP) — voir la PR pour les fichiers modifiés."
    curl -s -G -d chat_id="$TG_CHAT_ID" --data-urlencode text="$TG_MSG" "https://api.telegram.org/bot$TG_TOKEN/sendMessage" >/dev/null || true
```

#### Comment obtenir les identifiants Discord ou Telegram :
* **Discord :** Paramètres du serveur $\rightarrow$ *Intégrations* $\rightarrow$ *Webhooks* $\rightarrow$ *Nouveau Webhook* $\rightarrow$ Choisir le salon $\rightarrow$ *Copier l'URL du Webhook*.
* **Telegram :**
  1. Contacter **@BotFather** sur Telegram, envoyer `/newbot`, choisir un nom et récupérer le `TG_TOKEN`.
  2. Envoyer un premier message au bot, puis contacter **@userinfobot** (ou visiter `https://api.telegram.org/bot<TON_TOKEN>/getUpdates`) pour récupérer son `TG_CHAT_ID`.

### Module B : Mode Simulation (`--dry-run` / `-ni`) — Déjà intégré au script
Le script détecte les arguments de simulation et les transmet à rsync. En mode simulation, **le dépôt tampon n'est jamais muté** : pas de `git reset`/`clean`/`fetch`/`checkout` (déplacés dans le bloc non-dry — `git reset --hard` y effacerait des modifications locales), pas de commit/push, pas de `sed`, pas de chiffrement. La seule écriture possible est la création du dossier `docker_data2/` **vide** s'il n'existe pas encore (tout premier run) — rsync exige une destination pour simuler. Deux limites à connaître : la simulation tourne sur la branche courante du tampon (pas celle qui serait choisie hors dry-run), et les fichiers déjà chiffrés y apparaissent toujours comme modifiés. *En dry-run, les messages `cannot delete non-empty directory` signalent des résidus dans le tampon que `--delete` seul ne purgera jamais (fichiers non couverts par les règles, protégés de la suppression) — voir Règle n°2, point 3.*

1. **Tester une synchronisation à blanc (affiche les fichiers qui seraient copiés/modifiés) :**
   ```bash
   dcsync-test    # ou /docker_data2-script/sync-compose.sh -ni
   ```
2. **Tester à blanc l'effet d'une nouvelle règle d'exclusion :**
   ```bash
   /docker_data2-script/sync-compose.sh -ni --delete-excluded
   ```
3. **Tester gitleaks à blanc avant d'activer GITLEAKS=true** (Étape 4.5, point 3).

### Module C : Pre-flight Check (Vérification de santé des conteneurs avant sync)
Optionnel — à placer après le verrou `flock` si l'on veut interdire la sauvegarde lorsque Docker ou un conteneur est en erreur :
```bash
if ! docker info >/dev/null 2>&1; then
  echo "Erreur : Le moteur Docker ne répond pas. Abandon." >&2
  exit 1
fi
if [ -n "$(docker ps -q -f status=restarting)" ] || [ -n "$(docker ps -q -f health=unhealthy)" ]; then
  echo "Erreur : Au moins un conteneur est instable (restarting/unhealthy). Abandon." >&2
  exit 1
fi
```

---

## 🛠️ 9. État d'avancement et To-Do List

* ✅ Installation et authentification Git / GitHub CLI (`gh`) sur l'hôte.
* ✅ Clonage du dépôt tampon `/docker_data2-git-sync` (`PierreDurrr/Compose`) + clone d'édition séparé.
* ✅ Création et sécurisation du script `/docker_data2-script/sync-compose.sh`.
* ✅ Externalisation du filtrage dans `/docker_data2-script/rsync-rules.txt` avec inclusions chirurgicales par conteneur.
* ✅ Neutralisation à la volée des métadonnées volatiles (`seerr`, `diyhue`) via `sed`.
* ✅ Intégration native du mode simulation (`-n`, `-ni`, `--dry-run`) avec liste blanche d'arguments stricte.
* ✅ Mise en place et validation du service et du timer `systemd` (exécution horaire, `TimeoutStartSec=15min`).
* ✅ Création de l'alias manuel `dcsync` / `dcsync-test` et purge des journaux de test.
* ✅ Sauvegarde des configurations de l'hôte (`daemon.json`, `fstab` filtré par checksum) — documentée en Étape 4.3, avec les gardes anti-fstab-vide (swap absent, swap en dernière ligne ou suivi de commentaires).
* ✅ Corrections de robustesse : préservation de `0_template/` (rsync, git clean **et** pathspec de PR), garde `ABORT_ON_LOCAL_COMMITS`, `mktemp` + `trap EXIT/TERM/INT/HUP`, dry-run non-mutant, tolérance rsync 24, `NET_TIMEOUT` + prompts interactifs désactivés.
* ✅ Chiffrement optionnel des secrets (sops + age, `SOPS_ENCRYPT`) : `.env`/`.env.*`/`*.env`/`*.env.*` toute profondeur + `SOPS_EXTRA_FILES` + `host_config/`, types forcés (json/yaml/ini > dotenv > binary), **repli binaire sans fuite** (type consigné dans `.sops-hashdb`), anti-commit-bruit à preuve de blob (corrigé 4.1 : lecture décalée d'une colonne), rotation de clé détectée, multi-destinataires, garde-fou final `ENC[AES256_GCM`, validation stricte des booléens et de la clé publique, fail loud.
* ✅ Scan de fuite par contenu optionnel (gitleaks, `GITLEAKS`) : staging scanné après chiffrement, les deux générations de CLI sondées, dé-stage + abort sur signalement, faux positifs à régler via `.gitleaks.toml` (Étape 4.5).
* ✅ Alertes d'échec intégrées : `ALERT_WEBHOOK` (anti-spam 6 h), ping succès + `/fail` healthchecks, traps signal.
* ⏳ **Renouveler les secrets déjà poussés en clair** (historique Git + refs/pull/* : activer sops ne les efface pas) — priorité n°1.
* ⏳ **`HEALTHCHECKS_URL` à renseigner** (créer le check sur healthchecks.io, période 1 h) — en pratique indispensable : seul capteur couvrant timer mort / machine éteinte / run bloqué tenant le verrou.
* ⏳ Activer `SOPS_ENCRYPT=true` (après round-trip dotenv + test de restauration avec la clé hors ligne, y compris un fichier replié en binary — et observer le premier run réel : une seule PR, puis plus rien).
* ⏳ Scan à blanc gitleaks + réglage `.gitleaks.toml` (Étape 4.5), puis `GITLEAKS=true`.
* ⏳ Relecture de `rsync-rules.txt` au moment de l'activation sops : repérer les fichiers copiés contenant des secrets sans nom de type `.env` (settings.json de seerr, configs diyHue, config.xml *arr…) — et/ou compter sur gitleaks comme filet.
* ⏳ Trancher le sort des résidus de tampon (`selenium`, `importarr`, `huntarr`, `rustatie/config` vus en dry-run) : règle à ajouter si les apps existent toujours, purge `--delete-excluded` sinon (Règle n°2, point 3).
* ⏳ Test de restauration complet (clé hors ligne, `.env` + `secret_key` + un replié binary + `host_config/fstab`).
* ⏳ (Au choix) Activation du webhook de **notification** de succès (Module A) — distinct du webhook d'**alerte** déjà câblé dans le script.
