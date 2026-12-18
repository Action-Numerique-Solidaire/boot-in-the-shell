#!/usr/bin/env bash
# Fichier de réponses (preseed) de l'installation automatique d'une image
# Ubiquity (Zorin OS 18, et toute image casper dont l'installateur est
# Ubiquity), écrit sur la sortie standard.
#
#   ubiquity-preseed.sh <url HTTP de l'image> [<préfixe du nom des PC>]
#
# url : dossier HTTP de l'image sur le serveur (http://<ip>/pxe/<id>), où
# 60-publish-media.sh dépose ubiquity-fin.sh et le lien logiciels/.
#
# Le poste démarre le système live en « automatic-ubiquity » avec
# url=<url>/preseed-auto.cfg : casper (casper-bottom/24preseed) télécharge ce
# fichier, et Ubiquity s'en sert sans poser de question :
#   - français, clavier AZERTY, fuseau horaire de Paris ;
#   - efface le premier disque interne (ni amovible, ni USB) et l'installe
#     entier, en GPT (UEFI) ou MBR (BIOS) selon le démarrage du poste ;
#   - pilotes tiers (« use_nonfree ») ; pas de mises à jour pendant
#     l'installation : le système installé les fait seul (unattended-upgrades) ;
#   - compte « utilisateur », administrateur, connexion automatique, sans mot
#     de passe ;
#   - puis ubiquity-fin.sh : nom du PC <préfixe>-<numéro de série>, logiciels
#     (.deb) du dossier logiciels/ (OnlyOffice), journal dans
#     /var/log/bits-installation.log du système installé ; redémarrage.
set -Eeuo pipefail

url="${1:-}"
prefixe="${2:-ANS}"
[[ "$url" =~ ^http://[A-Za-z0-9.:/_-]+$ ]] || { echo "usage : $0 <http://…> [<préfixe>]" >&2; exit 2; }
[[ "$prefixe" =~ ^[A-Za-z0-9]{1,6}$ ]] || { echo "préfixe : 1 à 6 lettres ou chiffres" >&2; exit 2; }

# preseed/early_command : lancé par casper dans l'initramfs, avant le
# démarrage du système live. Choisit le disque : le premier de /sys/block qui
# n'est ni amovible, ni sur USB, ni un périphérique virtuel. Aucun trouvé : la
# question n'est pas préremplie et Ubiquity la pose.
disque='for d in /sys/block/*; do n=${d##*/}; case $n in loop*|ram*|zram*|sr*|fd*|nbd*|dm-*|md*|*boot*|*rpmb) continue;; esac; [ "$(cat $d/removable)" = 0 ] || continue; case "$(readlink -f $d)" in */usb*) continue;; esac; casper-preseed /root partman-auto/disk /dev/$n; break; done'

cat <<EOF
# Installation automatique BITS (ubiquity-preseed.sh). EFFACE LE DISQUE.
d-i debian-installer/locale string fr_FR.UTF-8
d-i debian-installer/language string fr
d-i debian-installer/country string FR
d-i localechooser/supported-locales multiselect fr_FR.UTF-8
d-i keyboard-configuration/layoutcode string fr
d-i keyboard-configuration/xkb-keymap select fr
d-i keyboard-configuration/variantcode string latin9
d-i console-setup/ask_detect boolean false
d-i time/zone string Europe/Paris
d-i clock-setup/utc boolean true
d-i clock-setup/ntp boolean true

d-i preseed/early_command string $disque
d-i partman-auto/method string regular
d-i partman-auto/choose_recipe select atomic
d-i partman-lvm/device_remove_lvm boolean true
d-i partman-md/device_remove_md boolean true
d-i partman-lvm/confirm boolean true
d-i partman-lvm/confirm_nooverwrite boolean true
d-i partman-partitioning/confirm_write_new_label boolean true
d-i partman/choose_partition select finish
d-i partman/confirm boolean true
d-i partman/confirm_nooverwrite boolean true
d-i partman-efi/non_efi_system boolean true
d-i grub-installer/only_debian boolean true
d-i grub-installer/with_other_os boolean true
d-i grub-installer/bootdev string default

# Mot de passe provisoire : Ubiquity n'accepte pas de mot de passe vide ;
# ubiquity-fin.sh le retire (passwd -d).
d-i passwd/user-fullname string Utilisateur
d-i passwd/username string utilisateur
d-i passwd/user-password password utilisateur
d-i passwd/user-password-again password utilisateur
d-i user-setup/allow-password-weak boolean true
d-i user-setup/encrypt-home boolean false
d-i passwd/auto-login boolean true

ubiquity ubiquity/use_nonfree boolean true
ubiquity ubiquity/download_updates boolean false
ubiquity ubiquity/minimal_install boolean false
ubiquity ubiquity/success_command string wget -q -O /tmp/ubiquity-fin.sh $url/ubiquity-fin.sh && sh /tmp/ubiquity-fin.sh $url $prefixe
ubiquity ubiquity/reboot boolean true
EOF
