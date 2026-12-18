#!/usr/bin/env bash
# ubiquity-preseed.sh et ubiquity-fin.sh : installation automatique de Zorin
# OS. Vérifie le preseed (syntaxe debconf, langue, disque effacé, compte,
# commande de fin vers le serveur), le refus d'arguments invalides, et le nom
# du PC posé par ubiquity-fin.sh sur un système installé simulé (numéro de
# série normal, long, générique, absent). Ne remplace pas une installation réelle.
#
# Usage : tests/ubiquity-preseed.sh            (~1 s)
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GEN="$SCRIPT_DIR/../03 - prototype-generic/scripts/ubiquity-preseed.sh"
FIN="$SCRIPT_DIR/../03 - prototype-generic/scripts/ubiquity-fin.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail() { echo "ÉCHEC : $*" >&2; exit 1; }

URL=http://192.168.42.1/pxe/zorin
"$GEN" "$URL" ANS > "$T/preseed.cfg"
if command -v debconf-set-selections >/dev/null; then
  debconf-set-selections -c "$T/preseed.cfg" || fail "syntaxe debconf"
fi
attendu=(
  "d-i debian-installer/locale string fr_FR.UTF-8"
  "d-i keyboard-configuration/xkb-keymap select fr"
  "d-i time/zone string Europe/Paris"
  "d-i partman-auto/method string regular"
  "d-i partman/confirm_nooverwrite boolean true"
  "d-i passwd/username string utilisateur"
  "d-i passwd/auto-login boolean true"
  "ubiquity ubiquity/reboot boolean true"
  "ubiquity ubiquity/success_command string wget -q -O /tmp/ubiquity-fin.sh $URL/ubiquity-fin.sh && sh /tmp/ubiquity-fin.sh $URL ANS"
)
for ligne in "${attendu[@]}"; do
  grep -qxF "$ligne" "$T/preseed.cfg" || fail "ligne absente : $ligne"
done
# Commande de choix du disque : du sh valide (exécutée par l'initramfs).
sed -n 's/^d-i preseed\/early_command string //p' "$T/preseed.cfg" > "$T/early.sh"
[[ -s "$T/early.sh" ]] || fail "preseed/early_command absente"
sh -n "$T/early.sh" || fail "preseed/early_command : syntaxe"
sh -n "$FIN" || fail "ubiquity-fin.sh : syntaxe"

for args in "" "ftp://x" "$URL ANS-TROP-LONG" "$URL;reboot"; do
  # shellcheck disable=SC2086  # découpage voulu
  if "$GEN" $args >/dev/null 2>&1; then fail "argument accepté : « $args »"; fi
done

# Nom du PC : même règle que nom-pc.c (15 caractères, tronqué par la gauche).
nom() {
  rm -rf "$T/cible" "$T/dmi"; mkdir -p "$T/cible/etc" "$T/cible/var/log" "$T/dmi"
  printf 'zorin-pc\n' > "$T/cible/etc/hostname"
  printf '127.0.0.1\tlocalhost\n127.0.1.1\tzorin-pc\n' > "$T/cible/etc/hosts"
  [[ -z "$1" ]] || printf '%s\n' "$1" > "$T/dmi/product_serial"
  # Pas de serveur : les logiciels et passwd échouent, sans arrêter le script.
  BITS_CIBLE="$T/cible" BITS_DMI="$T/dmi" PATH="$T/faux:$PATH" sh "$FIN" http://127.0.0.1:9/x ANS || fail "code de sortie"
  cat "$T/cible/etc/hostname"
}
mkdir -p "$T/faux"; printf '#!/bin/sh\nexit 1\n' > "$T/faux/chroot"; cp "$T/faux/chroot" "$T/faux/wget"; chmod +x "$T/faux/"*
[[ "$(nom 'PF2 ABC-12')" == ANS-PF2ABC12 ]] || fail "série simple"
[[ "$(nom 'abcdefghijkl1234')" == ANS-FGHIJKL1234 ]] || fail "série longue : $(nom 'abcdefghijkl1234')"
[[ "$(nom 'To Be Filled By O.E.M.')" == zorin-pc ]] || fail "série générique"
[[ "$(nom '0000000')" == zorin-pc ]] || fail "série nulle"
[[ "$(nom '')" == zorin-pc ]] || fail "série absente"
nom 'D3N41F1' >/dev/null
grep -qx $'127.0.1.1\tANS-D3N41F1' "$T/cible/etc/hosts" || fail "/etc/hosts"
grep -q "ATTENTION" "$T/cible/var/log/bits-installation.log" || fail "journal"
echo "OK : preseed Ubiquity et nom du PC"
