#!/usr/bin/env bash
set -Eeuo pipefail
source "$(dirname "$0")/lib/common.sh"
require_root
load_config
require_data_dir

download_dir="$PXE_DATA_MOUNT/downloads"
menu_file="$PXE_HTTP_ROOT/menu.ipxe"
exports_file=/etc/exports.d/bits.exports
dnsmasq_file="$PXE_STATE_DIR/dnsmasq.conf"
samba_file=/etc/samba/bits-shares.conf
# Compte samba des installations Windows (voir l'étape 5).
SAMBA_USER=bits-install
# Nom des PC installés par l'entrée automatique : <préfixe>-<numéro de série>.
WINDOWS_PREFIXE_NOM="${PXE_WINDOWS_PREFIXE_NOM:-ANS}"

# install.bat de WinPE (fins de ligne CRLF : cmd lit mal les étiquettes d'un
# fichier LF). windows_bat auto : installation automatique ; windows_bat
# licence : la même, seulement si le firmware porte une licence Windows
# (licence-bios.exe), sinon rien n'est effacé.
windows_bat() {
  local setup='Z:\setup.exe' p
  {
    echo '@echo off'
    # Pilotes réseau (voir preparer_pilotes) : déposés par wimboot dans
    # System32, copiés dans X:\bits-pilotes (le dossier que le fichier de
    # réponses donne au programme d'installation), chargés avant wpeinit.
    # copy et non move : drvload ne lit pas un fichier déplacé de ceux de
    # wimboot (erreur 0x8007001e, labo du 15/12).
    echo 'md X:\bits-pilotes 2>nul'
    for p in "${pilotes[@]}"; do
      echo "copy /y %SYSTEMROOT%\\System32\\${p##*/} X:\\bits-pilotes\\ >nul"
    done
    echo 'for %%f in (X:\bits-pilotes\*.inf) do drvload %%f >nul 2>&1'
    echo 'echo BITS : initialisation du reseau...'
    echo 'wpeinit'
    echo 'wpeutil WaitForNetwork >nul'
    if [[ "$1" == licence ]]; then
      echo 'licence-bios.exe || goto sans_licence'
    fi
    if [[ "$1" == auto || "$1" == licence ]]; then
      # Nom du PC dans le fichier de réponses (nom-pc.c) ; sans lui, le
      # marqueur resterait dans ComputerName et l'installation échouerait.
      echo 'nom-pc.exe || goto sans_nom'
      echo 'echo BITS : installation automatique, le disque 0 va etre efface.'
      for c in TPM SecureBoot CPU RAM Storage; do
        echo "reg add HKLM\\SYSTEM\\Setup\\LabConfig /v Bypass${c}Check /t REG_DWORD /d 1 /f >nul"
      done
      # sources\setup.exe, programme classique de WinPE : celui de la racine
      # (nouveau programme de 24H2) part en mise à niveau (MOUPG), veut écrire
      # Z:\$WINDOWS.~BT sur le partage en lecture seule, ignore LabConfig, et
      # échoue (« Échec de l'installation de Windows », Dell réel, 4/12).
      setup='Z:\sources\setup.exe /unattend:%SYSTEMROOT%\System32\autounattend.xml'
    fi
    # Le réseau de WinPE peut mettre plus d'une minute à passer (Latitude 5590 :
    # adresse obtenue, partage injoignable pendant 30 s, joignable ensuite à la
    # main) : 2 minutes d'essais, puis une touche pour recommencer.
    cat <<EOF
set essai=0
:montage
set /a essai+=1
net use Z: \\\\$PXE_IP\\pxe_$id /user:$SAMBA_USER $SAMBA_USER >nul 2>&1 && goto setup
if %essai% GEQ 40 goto echec
if %essai%==1 echo BITS : attente du partage \\\\$PXE_IP\\pxe_$id (2 min au plus)...
ping -n 4 127.0.0.1 >nul
goto montage
:setup
$setup
goto fin
:echec
echo.
echo ECHEC : partage \\\\$PXE_IP\\pxe_$id injoignable depuis 2 min.
ipconfig
net use Z: \\\\$PXE_IP\\pxe_$id /user:$SAMBA_USER $SAMBA_USER && goto setup
echo.
echo Une touche pour reessayer 2 min ; Ctrl+C pour garder l'invite de commandes.
pause >nul
set essai=0
goto montage
:fin
EOF
    if [[ "$1" == auto || "$1" == licence ]]; then
      cat <<'EOF'
goto :eof
:sans_nom
echo.
echo Installation automatique annulee : rien n'a ete efface.
EOF
    fi
    if [[ "$1" == licence ]]; then
      cat <<'EOF'
goto :eof
:sans_licence
echo.
echo Installation automatique annulee : rien n'a ete efface.
echo Sans licence dans le BIOS, choisir dans le menu PXE l'installation
echo automatique Famille ou Pro, ou l'installation guidee.
EOF
    fi
  } | sed 's/$/\r/'
}
backup_root=/var/backups/bits
backup_dir="$backup_root/$(date '+%Y%m%d-%H%M%S')"

[[ -s "$PXE_TFTP_ROOT/undionly.kpxe" && -s "$PXE_TFTP_ROOT/snponly.efi" ]] \
  || die "Chargeurs iPXE absents de $PXE_TFTP_ROOT (étape 50)."

# --- sauvegarde des configurations écrites ici ---------------------------------
# On n'en garde que les dix dernières : la publication tourne à chaque
# démarrage et à chaque action de l'interface web.
install -d -m 0700 "$backup_dir"
for existing in "$menu_file" "$exports_file" "$dnsmasq_file" "$samba_file" /etc/fstab; do
  [[ -e "$existing" ]] && cp -a "$existing" "$backup_dir/"
done
find "$backup_root" -mindepth 1 -maxdepth 1 -type d | sort | head -n -10 | xargs -r rm -rf

install -d -m 0755 "$PXE_HTTP_ROOT" "$PXE_TFTP_ROOT" "$PXE_NFS_MOUNT_ROOT" "$PXE_STATE_DIR" /etc/exports.d

# Noms de fichiers des versions précédentes du prototype : retirés pour qu'une
# ancienne configuration ne reste pas active à côté de la nouvelle.
rm -f /etc/dnsmasq.d/generic-pxe.conf /etc/exports.d/generic-pxe.exports

mapfile -t READY < <(ready_media)
declare -A ready_ids=()
for line in "${READY[@]}"; do
  IFS='|' read -r _ id _ <<<"$line"
  safe_id "$id"
  ready_ids[$id]=1
done

# --- 1. exports NFS : uniquement les médias prêts -------------------------------
# Écrits et appliqués AVANT de démonter quoi que ce soit : un répertoire encore
# exporté ne se démonte pas proprement.
{
  for line in "${READY[@]}"; do
    IFS='|' read -r _ id type _ <<<"$line"
    case "$type" in
      casper-iso|debian-live-iso)
        # exportfs refuse un répertoire qui n'existe pas encore : on le crée
        # ici, le montage vient à l'étape 3. mkdir et non « install -d -m » :
        # à une republication, l'image y est déjà montée en lecture seule et
        # le chmod d'install échouerait.
        mkdir -p "$PXE_NFS_MOUNT_ROOT/$id"
        printf '%s %s(ro,sync,no_subtree_check)\n' "$PXE_NFS_MOUNT_ROOT/$id" "$PXE_SUBNET_CIDR" ;;
      clonezilla-zip)
        install -d -o nobody -g nogroup -m 0775 "$PXE_DATA_MOUNT/clonezilla-images"
        printf '%s %s(rw,sync,no_subtree_check,all_squash,anonuid=65534,anongid=65534)\n' \
          "$PXE_DATA_MOUNT/clonezilla-images" "$PXE_SUBNET_CIDR" ;;
    esac
  done
} | sort -u > "$exports_file"
exportfs -ra

# --- 2. retrait des médias qui ne sont plus publiés ------------------------------
# Désactivé dans l'interface, ou écarté parce que son téléchargement a échoué :
# démonté, et ses fichiers HTTP retirés. Les téléchargements, eux, sont gardés.
while read -r mnt; do
  id="${mnt#"$PXE_NFS_MOUNT_ROOT"/}"
  [[ -n "${ready_ids[$id]:-}" ]] && continue
  log "Retrait de $id"
  umount "$mnt" 2>/dev/null || umount -l "$mnt"
  rmdir "$mnt" 2>/dev/null || true
done < <(findmnt -rn -o TARGET | awk -v r="$PXE_NFS_MOUNT_ROOT/" 'index($0, r) == 1 && substr($0, length(r) + 1) !~ /\//')

for entry in "$PXE_HTTP_ROOT"/*; do
  [[ -d "$entry" ]] || continue
  id="$(basename "$entry")"
  [[ "$id" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || continue
  [[ -n "${ready_ids[$id]:-}" ]] && continue
  rm -rf "$entry"
done

# --- 3. publication des médias prêts ---------------------------------------------
fstab_lines=()
windows_enabled=no

# Monte l'image téléchargée elle-même sous la racine NFS. Plus de copie dans un
# répertoire iso/ : chaque image occupait deux fois sa taille. Si le fichier a
# changé depuis le montage (nouvelle version téléchargée), on remonte.
mount_iso() {
  local src="$1" mnt="$2" dev back
  mkdir -p "$mnt"
  if mountpoint -q "$mnt"; then
    dev="$(findmnt -no SOURCE "$mnt")"
    back="$(losetup -nO BACK-FILE "$dev" 2>/dev/null | sed 's/[[:space:]]*$//' || true)"
    if [[ "$back" != "$src" ]]; then
      log "Nouvelle version de $(basename "$src") : remontage"
      umount "$mnt" 2>/dev/null || umount -l "$mnt"
    fi
  fi
  mountpoint -q "$mnt" || mount -o loop,ro "$src" "$mnt"
  fstab_lines+=("$src $mnt iso9660 loop,ro,nofail 0 0")
}

# Le noyau et l'initrd ne sont réextraits que si l'image a changé : la
# publication tourne à chaque démarrage, et recopier ~100 Mo par image à
# chaque fois n'apporte rien.
up_to_date() { [[ "$(cat "$1/.source-sha256" 2>/dev/null)" == "$2" ]]; }

# Pilotes réseau de WinPE. boot.wim n'a pas celui des cartes Intel I219
# récentes (ThinkPad à processeur Intel de 11e génération, PCI 8086:15FC,
# 15/12) : WinPE démarre sans carte réseau et n'atteint pas le partage.
# Windows 11 le reçoit par Windows Update ; install.wim ne l'a pas non plus.
# Le paquet Intel (gigabit et 2,5 Gbit/s, dossiers W11) est téléchargé
# une fois, contrôlé par son empreinte, et vidé dans $pilotes_dir/intel.
# Un autre pilote s'ajoute dans un sous-dossier de $pilotes_dir (fichiers
# .inf, .sys, .cat… à plat). Chaque fichier est servi à wimboot, qui le
# dépose dans System32 : les noms doivent être uniques, et wimboot n'accepte
# que 63 fichiers en tout. Sans accès à Intel, la publication continue
# sans ce pilote.
PILOTES_INTEL_URL="${PILOTES_INTEL_URL:-https://downloadmirror.intel.com/931390/Wired_driver_31.3_x64.zip}"
PILOTES_INTEL_SHA256="${PILOTES_INTEL_SHA256:-a37d947825012859eb30a8a2d9f5f9fd5e5fa3b1dbe2df75272af8aae44b8ccb}"
pilotes_dir="$PXE_DATA_MOUNT/windows-pilotes"
pilotes=()
pilotes_prets=no
preparer_pilotes() {
  [[ "$pilotes_prets" == yes ]] && return 0
  pilotes_prets=yes
  local zip="$download_dir/${PILOTES_INTEL_URL##*/}" p
  install -d -m 0755 "$pilotes_dir"
  if ! up_to_date "$pilotes_dir/intel" "$PILOTES_INTEL_SHA256"; then
    if [[ ! -f "$zip" ]] || ! printf '%s  %s\n' "$PILOTES_INTEL_SHA256" "$zip" | sha256sum -c --status -; then
      curl -fsSL -o "$zip.tmp" "$PILOTES_INTEL_URL" && mv -f "$zip.tmp" "$zip" || rm -f "$zip.tmp"
    fi
    if [[ -f "$zip" ]] && printf '%s  %s\n' "$PILOTES_INTEL_SHA256" "$zip" | sha256sum -c --status -; then
      rm -rf "${pilotes_dir:?}/intel"
      install -d -m 0755 "$pilotes_dir/intel"
      # Chemins à barres obliques inverses dans l'archive : unzip les
      # convertit mais sort en erreur.
      python3 -I - "$zip" "$pilotes_dir/intel" <<'PYFIN'
import os, sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
for i in z.infolist():
    n = i.filename.replace("\\", "/")
    if n.startswith(("PRO1000/Winx64/W11/", "PRO2500/Winx64/W11/")) and not n.endswith(("/", ".txt")):
        with open(os.path.join(sys.argv[2], os.path.basename(n)), "wb") as f:
            f.write(z.read(i))
PYFIN
      printf '%s' "$PILOTES_INTEL_SHA256" > "$pilotes_dir/intel/.source-sha256"
    else
      echo "ATTENTION : pilotes Intel non obtenus ($PILOTES_INTEL_URL) : WinPE sans pilote réseau Intel I219 récent." >&2
    fi
  fi
  mapfile -t pilotes < <(cd "$pilotes_dir" && find . -mindepth 2 -maxdepth 2 -type f ! -name '.*' | sed 's#^\./##' | sort)
  p="$(printf '%s\n' "${pilotes[@]##*/}" | sort | uniq -di | head -1)"
  [[ -z "$p" ]] || die "Pilotes Windows : $p présent dans deux dossiers de $pilotes_dir."
  (( ${#pilotes[@]} <= 50 )) || die "Pilotes Windows : ${#pilotes[@]} fichiers dans $pilotes_dir, 50 au plus (limite de wimboot)."
}
initrd_pilotes() {
  local p
  for p in "${pilotes[@]}"; do
    echo "initrd --name ${p##*/} http://$PXE_IP/pxe/$1/pilotes/$p ${p##*/}"
  done
}

# Logiciels des installations automatiques, servis en HTTP d'après liste.txt :
#   - Windows : paquets MSI de $logiciels_dir, installés au passage
#     specialize (windows-autounattend.sh) ;
#   - Ubiquity (Zorin) : paquets .deb de $logiciels_linux_dir, installés par
#     ubiquity-fin.sh.
# Firefox et OnlyOffice : dernière version des éditeurs, retéléchargée
# quand le fichier a plus de 7 jours (rien n'est transféré s'il n'a pas
# changé). Un autre paquet déposé à la main dans le dossier est installé
# aussi. Sans accès aux éditeurs, la publication continue avec les paquets
# déjà là.
PXE_WINDOWS_LOGICIELS="${PXE_WINDOWS_LOGICIELS-firefox onlyoffice}"
PXE_LINUX_LOGICIELS="${PXE_LINUX_LOGICIELS-onlyoffice}"
# shellcheck disable=SC2034  # lu par preparer_logiciels (local -n)
declare -A LOGICIEL_URL=(
  [firefox]='https://download.mozilla.org/?product=firefox-msi-latest-ssl&os=win64&lang=fr'
  [onlyoffice]='https://download.onlyoffice.com/install/desktop/editors/windows/distrib/onlyoffice/DesktopEditors_x64.msi'
)
# Firefox est déjà dans Zorin.
# shellcheck disable=SC2034  # lu par preparer_logiciels (local -n)
declare -A LOGICIEL_DEB_URL=(
  [onlyoffice]='https://download.onlyoffice.com/install/desktop/editors/linux/onlyoffice-desktopeditors_amd64.deb'
)
logiciels_dir="$PXE_DATA_MOUNT/windows-logiciels"
logiciels_linux_dir="$PXE_DATA_MOUNT/linux-logiciels"
declare -A logiciels_prets=()
# En-tête des fichiers composés OLE, celui de tout .msi ; archive ar d'un .deb.
est_msi() { [[ "$(head -c 8 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')" == d0cf11e0a1b11ae1 ]]; }
est_deb() { [[ "$(head -c 8 "$1" 2>/dev/null)" == '!<arch>' ]]; }
# preparer_logiciels <msi|deb> : dossier à jour et sa liste.txt.
preparer_logiciels() {
  local ext="$1" dir choix tableau l f depuis
  [[ -n "${logiciels_prets[$ext]:-}" ]] && return 0
  logiciels_prets[$ext]=1
  if [[ "$ext" == msi ]]; then tableau=LOGICIEL_URL; dir="$logiciels_dir"; choix="$PXE_WINDOWS_LOGICIELS"
  else tableau=LOGICIEL_DEB_URL; dir="$logiciels_linux_dir"; choix="$PXE_LINUX_LOGICIELS"; fi
  local -n urls="$tableau"
  install -d -m 0755 "$dir"
  for l in "${!urls[@]}"; do
    f="$dir/$l.$ext"
    if [[ " $choix " != *" $l "* ]]; then
      rm -f "$f"
      continue
    fi
    [[ -n "$(find "$f" -mtime -7 2>/dev/null)" ]] && continue
    rm -f "$f.tmp"
    depuis=(); [[ -f "$f" ]] && depuis=(-z "$f")
    if ! curl -fsSL --connect-timeout 15 "${depuis[@]}" -o "$f.tmp" "${urls[$l]}"; then
      echo "ATTENTION : $l non téléchargé (${urls[$l]})." >&2
    elif [[ ! -s "$f.tmp" && -f "$f" ]]; then
      touch "$f"   # inchangé chez l'éditeur (304)
    elif "est_$ext" "$f.tmp"; then
      mv -f "$f.tmp" "$f"
    else
      echo "ATTENTION : $l : le fichier reçu n'est pas un paquet .$ext." >&2
    fi
    rm -f "$f.tmp"
  done
  for l in $choix; do
    [[ -n "${urls[$l]:-}" ]] || echo "ATTENTION : « $l » inconnu pour .$ext (${!urls[*]})." >&2
  done
  (cd "$dir" && find . -maxdepth 1 -type f -name "*.$ext" -printf '%f\n' | sort) > "$dir/liste.txt"
}

declare -A ubiquity_ids=()
for line in "${READY[@]}"; do
  IFS='|' read -r _ id type filename _ _ label <<<"$line"
  src="$download_dir/$filename"
  [[ -f "$src" ]] || die "Média absent : $src"
  sha="$(cat "$src.sha256" 2>/dev/null || sha256sum "$src" | cut -d' ' -f1)"
  http_dir="$PXE_HTTP_ROOT/$id"
  log "Publication : $label"

  case "$type" in
    casper-iso)
      mount_iso "$src" "$PXE_NFS_MOUNT_ROOT/$id"
      if ! up_to_date "$http_dir" "$sha"; then
        mnt="$PXE_NFS_MOUNT_ROOT/$id"
        vmlinuz="$(find "$mnt" -maxdepth 3 -type f -name 'vmlinuz*' | head -n1)"
        initrd="$(find "$mnt" -maxdepth 3 -type f \( -name initrd -o -name 'initrd.*' \) | head -n1)"
        [[ -n "$vmlinuz" && -n "$initrd" ]] || die "Noyau ou initrd introuvable dans $filename"
        install -d -m 0755 "$http_dir"
        install -m 0644 "$vmlinuz" "$http_dir/vmlinuz"
        install -m 0644 "$initrd" "$http_dir/initrd"
        printf '%s' "$sha" > "$http_dir/.source-sha256"
      fi
      # Installateur Ubiquity (Zorin OS 18) : entrée d'installation
      # automatique en plus du système live (ubiquity-preseed.sh).
      if grep -qE '^ubiquity[[:space:]]' "$PXE_NFS_MOUNT_ROOT/$id/casper/filesystem.manifest" 2>/dev/null; then
        ubiquity_ids[$id]=1
        preparer_logiciels deb
        ln -sfn "$logiciels_linux_dir" "$http_dir/logiciels"
        "$(dirname "$0")/ubiquity-preseed.sh" "http://$PXE_IP/pxe/$id" "$WINDOWS_PREFIXE_NOM" > "$http_dir/preseed-auto.cfg.tmp"
        mv -f "$http_dir/preseed-auto.cfg.tmp" "$http_dir/preseed-auto.cfg"
        install -m 0644 "$(dirname "$0")/ubiquity-fin.sh" "$http_dir/ubiquity-fin.sh"
      fi
      ;;
    debian-live-iso)
      # Image Debian live (live-boot) : noyau et initrd sous /live, démarrage
      # en « boot=live ». C'est le format de l'ISO killbit d'ANS ; servie par
      # la branche casper, elle ne trouvait jamais son système de fichiers.
      mount_iso "$src" "$PXE_NFS_MOUNT_ROOT/$id"
      if ! up_to_date "$http_dir" "$sha"; then
        mnt="$PXE_NFS_MOUNT_ROOT/$id"
        vmlinuz="$(find "$mnt/live" -maxdepth 1 -type f -name 'vmlinuz*' | head -n1)"
        initrd="$(find "$mnt/live" -maxdepth 1 -type f -name 'initrd*' | head -n1)"
        [[ -n "$vmlinuz" && -n "$initrd" ]] || die "Noyau ou initrd introuvable sous /live dans $filename"
        install -d -m 0755 "$http_dir"
        install -m 0644 "$vmlinuz" "$http_dir/vmlinuz"
        install -m 0644 "$initrd" "$http_dir/initrd.img"
        printf '%s' "$sha" > "$http_dir/.source-sha256"
      fi
      ;;
    clonezilla-zip)
      media_dir="$PXE_DATA_MOUNT/clonezilla/$id"
      if ! up_to_date "$media_dir" "$sha"; then
        install -d -m 0755 "$media_dir"
        unzip -j -o "$src" live/vmlinuz live/initrd.img live/filesystem.squashfs -d "$media_dir"
        printf '%s' "$sha" > "$media_dir/.source-sha256"
      fi
      ln -sfn "$media_dir" "$http_dir"
      ;;
    windows-iso)
      windows_enabled=yes
      require_command rsync
      media_dir="$PXE_DATA_MOUNT/windows/$id"
      install -d -m 0755 "$media_dir" "$http_dir"
      if ! up_to_date "$media_dir" "$sha"; then
        mount_tmp="$(mktemp -d)"
        mount -o loop,ro "$src" "$mount_tmp"
        rsync -aH --delete --exclude=.source-sha256 "$mount_tmp/" "$media_dir/"
        umount "$mount_tmp"; rmdir "$mount_tmp"
        printf '%s' "$sha" > "$media_dir/.source-sha256"
      fi
      ln -sfn "$media_dir" "$http_dir/media"
      wimboot="$http_dir/wimboot"
      if [[ ! -f "$wimboot" ]]; then curl -fL "$WIMBOOT_URL" -o "$wimboot"; fi
      printf '%s  %s\n' "$WIMBOOT_SHA256" "$wimboot" | sha256sum -c -
      # wimboot dépose ces fichiers dans X:\Windows\System32 (pas à la racine
      # de X:). Quand le programme lancé par winpeshl.ini se termine, WinPE
      # redémarre : « cmd /k » garde une invite si install.bat échoue.
      # Fins de ligne CRLF : cmd lit mal les étiquettes (goto) d'un fichier LF.
      sed 's/$/\r/' > "$http_dir/winpeshl.ini" <<'EOF'
[LaunchApps]
"%SYSTEMROOT%\System32\cmd.exe", "/k %SYSTEMROOT%\System32\install.bat"
EOF
      # install.bat lance l'installation guidée ; install-auto.bat, servi sous
      # le même nom par l'entrée automatique du menu, lève les contrôles de
      # matériel (TPM, Secure Boot, processeur, mémoire) et passe le fichier
      # de réponses (windows-autounattend.sh, une variante UEFI et une BIOS
      # par édition : Famille dans autounattend-<plateforme>.xml, Pro dans
      # autounattend-pro-<plateforme>.xml).
      preparer_pilotes
      ln -sfn "$pilotes_dir" "$http_dir/pilotes"
      preparer_logiciels msi
      ln -sfn "$logiciels_dir" "$http_dir/logiciels"
      windows_bat "" > "$http_dir/install.bat"
      windows_bat auto > "$http_dir/install-auto.bat"
      windows_bat licence > "$http_dir/install-auto-licence.bat"
      # Compilés par packaging/build-deb.sh depuis windows/*.c.
      for prog in licence-bios nom-pc; do
        exe="$(dirname "$0")/../windows/$prog.exe"
        [[ -s "$exe" ]] || die "$exe absent : il est construit avec le paquet (packaging/build-deb.sh)."
        install -m 0644 "$exe" "$http_dir/$prog.exe"
      done
      logiciels_url="http://$PXE_IP/pxe/$id/logiciels"
      for plateforme in efi pcbios; do
        "$(dirname "$0")/windows-autounattend.sh" "$plateforme" "$WINDOWS_PREFIXE_NOM" famille "$logiciels_url" \
          > "$http_dir/autounattend-$plateforme.xml"
        "$(dirname "$0")/windows-autounattend.sh" "$plateforme" "$WINDOWS_PREFIXE_NOM" pro "$logiciels_url" \
          > "$http_dir/autounattend-pro-$plateforme.xml"
        "$(dirname "$0")/windows-autounattend.sh" "$plateforme" "$WINDOWS_PREFIXE_NOM" licence "$logiciels_url" \
          > "$http_dir/autounattend-licence-$plateforme.xml"
      done
      ;;
  esac
done

# --- 4. fstab : remplacer nos lignes, garder toutes les autres -------------------
# Nos lignes sont celles dont le point de montage est sous la racine NFS de
# BITS. Écrit à côté puis renommé : un fstab tronqué empêche le démarrage.
awk -v r="$PXE_NFS_MOUNT_ROOT/" '!($0 !~ /^[[:space:]]*#/ && index($2, r) == 1)' /etc/fstab > /etc/fstab.bits-tmp
for l in "${fstab_lines[@]}"; do printf '%s\n' "$l"; done >> /etc/fstab.bits-tmp
chmod --reference=/etc/fstab /etc/fstab.bits-tmp
mv -f /etc/fstab.bits-tmp /etc/fstab
systemctl daemon-reload

# --- 5. samba : seulement si une image Windows est servie -------------------------
# Sans image Windows, samba n'est en général pas installé et /etc/samba
# n'existe pas : on ne touche à rien, on retire seulement nos partages.
if [[ "$windows_enabled" == yes ]]; then
  # Compte dédié plutôt qu'invité : Windows 11 (24H2 et après) refuse les
  # connexions SMB invitées et exige la signature, impossible sans compte.
  # Son mot de passe n'a rien de secret (il est servi en HTTP dans
  # install.bat) : il n'ouvre que les supports d'installation, en lecture
  # seule, et seulement depuis le réseau PXE.
  id "$SAMBA_USER" >/dev/null 2>&1 \
    || useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$SAMBA_USER"
  printf '%s\n%s\n' "$SAMBA_USER" "$SAMBA_USER" | smbpasswd -s -a "$SAMBA_USER" >/dev/null
  # root preexec : chaque montage ajoute « <ip> <partage> » au fichier que lit
  # bits-web (onglet Postes), pour nommer l'image d'un poste qui n'a rien
  # demandé en HTTP depuis le démarrage du service. Sans bits-web, le
  # répertoire manque et la ligne est perdue, sans effet sur le montage.
  : > "$samba_file"
  for line in "${READY[@]}"; do
    IFS='|' read -r _ id type _ <<<"$line"
    [[ "$type" == windows-iso ]] || continue
    cat >> "$samba_file" <<EOF
[pxe_$id]
path = $PXE_DATA_MOUNT/windows/$id
read only = yes
guest ok = no
valid users = $SAMBA_USER
browseable = yes
hosts allow = $PXE_SUBNET_CIDR
root preexec = /bin/sh -c 'echo %I %S >> /var/lib/bits-web/postes/samba.log' 2>/dev/null
EOF
  done
  grep -Fq "include = $samba_file" /etc/samba/smb.conf || \
    printf '\ninclude = %s\n' "$samba_file" >> /etc/samba/smb.conf
elif [[ -e "$samba_file" ]]; then
  : > "$samba_file"
fi

# --- 6. dnsmasq --------------------------------------------------------------------
# Écrit dans /var/lib/bits et lu par bits-dnsmasq.service, pas par le service
# dnsmasq du système.
#
# Mode proxy : ProxyDHCP et TFTP, sans DNS. Le DHCP du réseau reste celui de
# la box ; BITS n'ajoute que les informations de démarrage.
#
# Mode passerelle : DHCP complet, DNS et TFTP sur l'interface du réseau PXE
# seule. Le DNS relaie vers les serveurs de l'amont (resolv.conf) et n'écoute
# que sur ce réseau : rien ne change côté Wi-Fi. Pas de pxe-service : en DHCP
# complet, dhcp-boot suffit, y compris pour un client déjà iPXE.
boot_commun() {
  cat <<EOF
enable-tftp
tftp-root=$PXE_TFTP_ROOT
dhcp-userclass=set:ipxe,iPXE
dhcp-match=set:ipxe,175
dhcp-match=set:efi64,option:client-arch,7
dhcp-match=set:efi64,option:client-arch,9
dhcp-boot=tag:ipxe,http://$PXE_IP/pxe/menu.ipxe
dhcp-boot=tag:!ipxe,tag:efi64,snponly.efi,,$PXE_IP
dhcp-boot=tag:!ipxe,tag:!efi64,undionly.kpxe,,$PXE_IP
EOF
}

if [[ "$PXE_MODE" == passerelle ]]; then
  {
    cat <<EOF
# Écrit par bits-pxe-server (60-publish-media.sh, mode passerelle) : toute
# modification à la main est perdue à la prochaine publication.
interface=$PXE_INTERFACE
bind-interfaces
domain-needed
bogus-priv
no-hosts
dhcp-authoritative
dhcp-range=$PXE_DHCP_DEBUT,$PXE_DHCP_FIN,$PXE_NETMASK,12h
dhcp-option=option:router,$PXE_IP
dhcp-option=option:dns-server,$PXE_IP
dhcp-leasefile=$PXE_STATE_DIR/dnsmasq.leases
EOF
    # Heure servie par chrony au réseau PXE (bits-passerelle.sh).
    if [[ -d /etc/chrony/conf.d ]]; then echo "dhcp-option=option:ntp-server,$PXE_IP"; fi
    boot_commun
    echo "log-dhcp"
  } > "$dnsmasq_file"
else
network_address="${PXE_SUBNET_CIDR%/*}"
{
cat <<EOF
# Écrit par bits-pxe-server (60-publish-media.sh, mode proxy) : toute
# modification à la main est perdue à la prochaine publication.
port=0
interface=$PXE_INTERFACE
bind-interfaces
dhcp-range=$network_address,proxy
EOF
boot_commun
cat <<EOF
pxe-service=tag:!ipxe,BC_EFI,"iPXE UEFI",snponly.efi,$PXE_IP
pxe-service=tag:!ipxe,X86-64_EFI,"iPXE UEFI x64",snponly.efi,$PXE_IP
pxe-service=tag:!ipxe,x86PC,"iPXE BIOS",undionly.kpxe,$PXE_IP
# Client déjà iPXE : ROM de la carte réseau, ou chargeur ci-dessus qui refait
# sa requête DHCP. En ProxyDHCP c'est pxe-service qui délivre le fichier, pas
# dhcp-boot : sans ces trois lignes, un tel client s'arrêtait sur « Nothing to
# boot ». On lui sert le menu par TFTP ; iPXE l'exécute parce qu'il commence par
# « #!ipxe ». Lui servir undionly.kpxe aurait créé une boucle.
pxe-service=tag:ipxe,x86PC,"Boot in the Shell",menu.ipxe,$PXE_IP
pxe-service=tag:ipxe,X86-64_EFI,"Boot in the Shell",menu.ipxe,$PXE_IP
pxe-service=tag:ipxe,BC_EFI,"Boot in the Shell",menu.ipxe,$PXE_IP
log-dhcp
EOF
} > "$dnsmasq_file"
fi

# --- 7. menu iPXE ----------------------------------------------------------------
# Aucune entrée par défaut et aucun délai : « choose » attend un choix. Un
# poste démarré sur le réseau par erreur ne lance jamais une installation ni un
# effacement de lui-même.
#
# La console d'iPXE n'affiche que l'ASCII : chaque lettre accentuée, codée en
# UTF-8 sur deux octets, sortait en deux caractères parasites. Le menu entier
# est translittéré (é → e, « → ", œ → oe).
en_ascii() {
  python3 -I -c '
import sys, unicodedata
# Guillemets français : espace intérieure retirée avec eux.
texte = sys.stdin.read()
for avant, apres in (("\u00ab ", "\""), ("\u00ab\u00a0", "\""), (" \u00bb", "\""), ("\u00a0\u00bb", "\"")):
    texte = texte.replace(avant, apres)
remplace = {"\u00ab": "\"", "\u00bb": "\"", "\u2018": "\x27", "\u2019": "\x27",
            "\u201c": "\"", "\u201d": "\"", "\u2013": "-", "\u2014": "-", "\u2026": "...",
            "\u0153": "oe", "\u0152": "OE", "\u00e6": "ae", "\u00c6": "AE",
            "\u00a0": " ", "\u202f": " "}
texte = "".join(remplace.get(c, c) for c in texte)
texte = unicodedata.normalize("NFKD", texte)
sys.stdout.write("".join(c for c in texte if ord(c) < 128))
'
}
{
  cat <<EOF
#!ipxe
dhcp
:menu
menu Boot in the Shell - $PXE_IP
EOF
  if [[ ${#READY[@]} -eq 0 ]]; then
    echo "item --gap -- (aucune image publiée : les choisir dans http://$PXE_IP/)"
  fi
  # Trois sections, dans l'ordre de l'atelier : diagnostic et effacement
  # (Killbit), installation (Windows automatique, puis les installations
  # automatiques Ubiquity comme Zorin), outils complémentaires (systèmes live,
  # Windows guidé, Windows Famille et Pro forcés pour les essais, Clonezilla…). En atelier, l'édition
  # de Windows est celle de la licence du PC (entrée -auto-licence).
  diagnostic=() installation=() installation_linux=() outils=()
  for line in "${READY[@]}"; do
    IFS='|' read -r _ id type _ _ _ label <<<"$line"
    if [[ "$type" == windows-iso ]]; then
      installation+=("item $id-auto-licence $label automatique, édition de la licence du PC - EFFACE LE DISQUE")
      outils+=("item $id $label (guidée)")
      outils+=("item $id-auto $label automatique Famille - EFFACE LE DISQUE")
      outils+=("item $id-auto-pro $label automatique Pro - EFFACE LE DISQUE")
    elif [[ "$id" == killbit* ]]; then
      diagnostic+=("item $id $label")
    else
      [[ -z "${ubiquity_ids[$id]:-}" ]] || installation_linux+=("item $id-auto $label - installation automatique - EFFACE LE DISQUE")
      outils+=("item $id $label")
    fi
  done
  installation+=(${installation_linux[@]+"${installation_linux[@]}"})
  section() {
    local titre="$1"; shift
    [[ $# -gt 0 ]] || return 0
    echo "item --gap -- ---------------- $titre ----------------"
    printf '%s\n' "$@"
  }
  section "Diagnostic et effacement" ${diagnostic[@]+"${diagnostic[@]}"}
  section "Installation" ${installation[@]+"${installation[@]}"}
  section "Outils complémentaires" ${outils[@]+"${outils[@]}"}
  cat <<'EOF'
item --gap -- ----------------------------------------------------
item local Démarrer sur le disque local
item shell Console iPXE
item reboot Redémarrer
choose target && goto ${target}
EOF

  for line in "${READY[@]}"; do
    IFS='|' read -r _ id type _ <<<"$line"
    case "$type" in
      casper-iso)
        cat <<EOF
:$id
kernel http://$PXE_IP/pxe/$id/vmlinuz initrd=initrd boot=casper netboot=nfs nfsroot=$PXE_IP:$PXE_NFS_MOUNT_ROOT/$id ip=dhcp ---
initrd http://$PXE_IP/pxe/$id/initrd
boot || goto failed
EOF
        # automatic-ubiquity : Ubiquity se lance seul avec le preseed que
        # casper télécharge (url=) ; noprompt : pas de « retirez le support »
        # avant le redémarrage.
        [[ -z "${ubiquity_ids[$id]:-}" ]] || cat <<EOF
:$id-auto
kernel http://$PXE_IP/pxe/$id/vmlinuz initrd=initrd boot=casper netboot=nfs nfsroot=$PXE_IP:$PXE_NFS_MOUNT_ROOT/$id ip=dhcp automatic-ubiquity noprompt url=http://$PXE_IP/pxe/$id/preseed-auto.cfg locale=fr_FR.UTF-8 keyboard-configuration/layoutcode=fr ---
initrd http://$PXE_IP/pxe/$id/initrd
boot || goto failed
EOF
        ;;
      debian-live-iso)
        # bits_serveur : adresse où l'outil du poste (Killbit) envoie son état,
        # POST /api/postes/etat (bits-web, onglet « Postes »).
        cat <<EOF
:$id
kernel http://$PXE_IP/pxe/$id/vmlinuz initrd=initrd.img boot=live components netboot=nfs nfsroot=$PXE_IP:$PXE_NFS_MOUNT_ROOT/$id ip=dhcp bits_serveur=http://$PXE_IP
initrd http://$PXE_IP/pxe/$id/initrd.img
boot || goto failed
EOF
        ;;
      clonezilla-zip)
        cat <<EOF
:$id
kernel http://$PXE_IP/pxe/$id/vmlinuz initrd=initrd.img boot=live config components locales=fr_FR.UTF-8 keyboard-layouts=fr ocs_prerun="mount -t nfs -o vers=3 $PXE_IP:$PXE_DATA_MOUNT/clonezilla-images /home/partimag" ocs_live_run=ocs-live-general ocs_live_batch=no fetch=http://$PXE_IP/pxe/$id/filesystem.squashfs
initrd http://$PXE_IP/pxe/$id/initrd.img
boot || goto failed
EOF
        ;;
      windows-iso)
        # --name : nom du fichier que wimboot dépose dans System32. Le mot
        # placé après l'adresse n'est qu'un argument ; sans --name, le nom
        # est celui de l'adresse, et install-auto-licence.bat n'arrivait pas
        # en install.bat (« install.bat n'est pas reconnu », 13/12).
        # Les pilotes réseau suivent (preparer_pilotes).
        cat <<EOF
:$id
kernel http://$PXE_IP/pxe/$id/wimboot quiet
initrd --name BCD http://$PXE_IP/pxe/$id/media/boot/bcd BCD
initrd --name boot.sdi http://$PXE_IP/pxe/$id/media/boot/boot.sdi boot.sdi
initrd --name boot.wim http://$PXE_IP/pxe/$id/media/sources/boot.wim boot.wim
initrd --name winpeshl.ini http://$PXE_IP/pxe/$id/winpeshl.ini winpeshl.ini
initrd --name install.bat http://$PXE_IP/pxe/$id/install.bat install.bat
$(initrd_pilotes "$id")
boot || goto failed
:$id-auto
kernel http://$PXE_IP/pxe/$id/wimboot quiet
initrd --name BCD http://$PXE_IP/pxe/$id/media/boot/bcd BCD
initrd --name boot.sdi http://$PXE_IP/pxe/$id/media/boot/boot.sdi boot.sdi
initrd --name boot.wim http://$PXE_IP/pxe/$id/media/sources/boot.wim boot.wim
initrd --name winpeshl.ini http://$PXE_IP/pxe/$id/winpeshl.ini winpeshl.ini
initrd --name install.bat http://$PXE_IP/pxe/$id/install-auto.bat install.bat
initrd --name nom-pc.exe http://$PXE_IP/pxe/$id/nom-pc.exe nom-pc.exe
initrd --name autounattend.xml http://$PXE_IP/pxe/$id/autounattend-\${platform}.xml autounattend.xml
$(initrd_pilotes "$id")
boot || goto failed
:$id-auto-pro
kernel http://$PXE_IP/pxe/$id/wimboot quiet
initrd --name BCD http://$PXE_IP/pxe/$id/media/boot/bcd BCD
initrd --name boot.sdi http://$PXE_IP/pxe/$id/media/boot/boot.sdi boot.sdi
initrd --name boot.wim http://$PXE_IP/pxe/$id/media/sources/boot.wim boot.wim
initrd --name winpeshl.ini http://$PXE_IP/pxe/$id/winpeshl.ini winpeshl.ini
initrd --name install.bat http://$PXE_IP/pxe/$id/install-auto.bat install.bat
initrd --name nom-pc.exe http://$PXE_IP/pxe/$id/nom-pc.exe nom-pc.exe
initrd --name autounattend.xml http://$PXE_IP/pxe/$id/autounattend-pro-\${platform}.xml autounattend.xml
$(initrd_pilotes "$id")
boot || goto failed
:$id-auto-licence
kernel http://$PXE_IP/pxe/$id/wimboot quiet
initrd --name BCD http://$PXE_IP/pxe/$id/media/boot/bcd BCD
initrd --name boot.sdi http://$PXE_IP/pxe/$id/media/boot/boot.sdi boot.sdi
initrd --name boot.wim http://$PXE_IP/pxe/$id/media/sources/boot.wim boot.wim
initrd --name winpeshl.ini http://$PXE_IP/pxe/$id/winpeshl.ini winpeshl.ini
initrd --name install.bat http://$PXE_IP/pxe/$id/install-auto-licence.bat install.bat
initrd --name licence-bios.exe http://$PXE_IP/pxe/$id/licence-bios.exe licence-bios.exe
initrd --name nom-pc.exe http://$PXE_IP/pxe/$id/nom-pc.exe nom-pc.exe
initrd --name autounattend.xml http://$PXE_IP/pxe/$id/autounattend-licence-\${platform}.xml autounattend.xml
$(initrd_pilotes "$id")
boot || goto failed
EOF
        ;;
    esac
  done

  cat <<'EOF'
:local
# Rendre la main au firmware, qui passe au périphérique d'amorçage suivant.
exit
:shell
shell
goto menu
:failed
echo Échec du démarrage
prompt Appuyer sur une touche pour revenir au menu
goto menu
:reboot
reboot
EOF
} | en_ascii > "$menu_file.tmp"
chmod 0644 "$menu_file.tmp"
mv -f "$menu_file.tmp" "$menu_file"

# Le menu est servi en HTTP pour les clients qui chaînent une URL, et en TFTP
# pour ceux dont la ROM iPXE reçoit un simple nom de fichier par ProxyDHCP.
install -m 0644 "$menu_file" "$PXE_TFTP_ROOT/menu.ipxe"

exportfs -ra
dnsmasq --test --conf-file="$dnsmasq_file"
nginx -t
[[ "$windows_enabled" == no ]] || testparm -s >/dev/null
echo "Publié : ${#READY[@]} média(s). Sauvegarde des configurations précédentes : $backup_dir"
