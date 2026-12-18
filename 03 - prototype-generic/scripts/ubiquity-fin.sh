#!/bin/sh
# Fin de l'installation automatique Ubiquity (ubiquity-preseed.sh) : lancé
# par ubiquity/success_command dans le système live, le système installé
# monté sur /target. Téléchargé du serveur à chaque installation.
#
#   ubiquity-fin.sh <url HTTP de l'image> <préfixe du nom des PC>
#
# Ne fait jamais échouer l'installation : chaque étape manquée est notée dans
# /var/log/bits-installation.log du système installé, et le poste redémarre.
url="$1"
prefixe="$2"
# Remplacés par tests/ubiquity-preseed.sh seulement.
T="${BITS_CIBLE:-/target}"
dmi="${BITS_DMI:-/sys/class/dmi/id}"
exec >>"$T/var/log/bits-installation.log" 2>&1
echo "== $(date '+%F %T') fin d'installation BITS ($url)"

# --- Nom du PC : <préfixe>-<numéro de série>, même règle que nom-pc.c ----------
# Lettres et chiffres, en majuscules, tronqué par la gauche pour tenir en 15
# caractères ; numéro absent ou générique : le nom posé par Ubiquity reste.
serie=$(tr -dc 'A-Za-z0-9' <"$dmi/product_serial" 2>/dev/null | tr 'a-z' 'A-Z')
case "$serie" in
  ''|?|??|1234567890*|DEFAULT*|TOBEFILLED*|SYSTEMSERIAL*|NONE*|NOTAPPLICABLE*|NOTSPECIFIED*|CHASSISSERIAL*|OEM*) serie= ;;
esac
[ -n "$(printf '%s' "$serie" | tr -d 0)" ] || serie=
if [ -n "$serie" ]; then
  garde=$((15 - ${#prefixe} - 1))
  [ ${#serie} -le $garde ] || serie=$(printf '%s' "$serie" | tail -c "$garde")
  nom="$prefixe-$serie"
  ancien=$(cat "$T/etc/hostname")
  echo "$nom" >"$T/etc/hostname"
  sed -i "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1\t$nom/" "$T/etc/hosts"
  grep -q '^127\.0\.1\.1' "$T/etc/hosts" || printf '127.0.1.1\t%s\n' "$nom" >>"$T/etc/hosts"
  echo "nom du PC : $nom (au lieu de $ancien)"
else
  echo "nom du PC : pas de numéro de série utilisable, $(cat "$T/etc/hostname") gardé"
fi

# --- Compte sans mot de passe ---------------------------------------------------
# Ubuntu accepte un mot de passe vide (pam_unix nullok) : sudo s'ouvre avec
# Entrée, comme le compte Utilisateur de Windows.
chroot "$T" passwd -d utilisateur && echo "mot de passe de utilisateur retiré"

# --- Logiciels : les .deb de liste.txt -----------------------------------------
# apt dans le système installé, pour leurs dépendances (dépôts Ubuntu et
# Zorin, par la passerelle du serveur). Le DNS du live (systemd-resolved,
# 127.0.0.53) sert aussi dans le chroot : même pile réseau.
liste=$(wget -q -O - "$url/logiciels/liste.txt") || echo "ATTENTION : $url/logiciels/liste.txt injoignable, aucun logiciel"
if [ -n "$liste" ]; then
  for m in dev proc sys; do mount --bind /$m "$T/$m"; done
  mkdir -p "$T/run/systemd/resolve"
  mount --bind /run/systemd/resolve "$T/run/systemd/resolve"
  mkdir -p "$T/tmp/bits-logiciels"
  chroot "$T" apt-get update -q
  for p in $liste; do
    if wget -q -O "$T/tmp/bits-logiciels/$p" "$url/logiciels/$p" &&
       chroot "$T" env DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends "/tmp/bits-logiciels/$p"; then
      echo "$p : installé"
    else
      echo "ATTENTION : $p non installé"
    fi
  done
  rm -rf "$T/tmp/bits-logiciels"
  umount "$T/run/systemd/resolve" "$T/sys" "$T/proc" "$T/dev"
fi
echo "== $(date '+%F %T') fin"
exit 0
