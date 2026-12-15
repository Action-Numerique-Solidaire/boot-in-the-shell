#!/usr/bin/env bash
# windows-autounattend.sh : fichier de réponses de l'installation automatique
# de Windows 11. Vérifie, pour l'UEFI et le BIOS : XML bien formé, langue,
# édition (Famille par défaut, Pro sur demande), partition d'installation,
# compte local, dossier des pilotes réseau, commandes de moins de 260 caractères (limite de
# RunSynchronous), script de nommage présent, étape des logiciels selon
# l'url donnée ; et le refus d'arguments invalides. Ne remplace pas une installation réelle.
#
# Usage : tests/windows-autounattend.sh            (~1 s, python3 seulement)
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GEN="$SCRIPT_DIR/../03 - prototype-generic/scripts/windows-autounattend.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail() { echo "ÉCHEC : $*" >&2; exit 1; }

for plateforme in efi pcbios; do
  "$GEN" "$plateforme" ANS > "$T/$plateforme.xml"
  python3 -I - "$T/$plateforme.xml" "$plateforme" <<'EOF' || fail "$plateforme : contenu"
import sys, xml.etree.ElementTree as ET
U = "{urn:schemas-microsoft-com:unattend}"
racine = ET.parse(sys.argv[1]).getroot()
plateforme = sys.argv[2]
def tout(nom): return [e.text or "" for e in racine.iter(U + nom)]
assert set(tout("UILanguage")) == {"fr-FR"}, tout("UILanguage")
assert set(tout("InputLocale")) == {"040c:0000040c"}
assert tout("TimeZone") == ["Romance Standard Time"]
assert "Windows 11 Home" in tout("Value"), "édition"
assert tout("WillWipeDisk") == ["true"]
types = tout("Type")
attendu = {"efi": (["EFI", "MSR", "Primary"], "3"), "pcbios": (["Primary", "Primary"], "2")}[plateforme]
assert types == attendu[0], types
installe = racine.find(f".//{U}InstallTo/{U}PartitionID").text
assert installe == attendu[1], installe
assert tout("Name") == ["Utilisateur"] and tout("Group") == ["Administrators"]
assert tout("HideOnlineAccountScreens") == ["true"]
for chemin in tout("Path"):
    assert len(chemin) < 260, f"commande de {len(chemin)} caractères : {chemin[:60]}…"
nommage = racine.find("{urn:bits-pxe-server:autounattend}BITS/{urn:bits-pxe-server:autounattend}Nommage").text
assert "'ANS-'" in nommage and "Length - 11" in nommage, nommage
# * : nom aléatoire tiré à l'installation, que le script remplace ; sans
# ComputerName, l'OOBE tire le sien après le script.
assert tout("ComputerName") == ["*"], tout("ComputerName")
# Pilotes réseau : le dossier où install.bat (60-publish-media.sh) les copie.
pilotes = racine.find(f".//{U}DriverPaths/{U}PathAndCredentials/{U}Path")
assert pilotes is not None and pilotes.text == "X:\\bits-pilotes", "DriverPaths"
# Sans url des logiciels : pas d'étape.
assert not any("BITS.Logiciels" in c for c in tout("Path")), "étape des logiciels sans url"
EOF
  "$GEN" "$plateforme" ANS licence http://192.168.42.1/pxe/windows11/logiciels > "$T/$plateforme-logiciels.xml"
  python3 -I - "$T/$plateforme-logiciels.xml" <<'EOF' || fail "$plateforme : logiciels"
import sys, xml.etree.ElementTree as ET
U = "{urn:schemas-microsoft-com:unattend}"
B = "{urn:bits-pxe-server:autounattend}"
racine = ET.parse(sys.argv[1]).getroot()
etapes = [c.find(U + "Path").text for c in racine.iter(U + "RunSynchronousCommand")]
assert len(etapes) == 3 and "BITS.Logiciels" in etapes[2], etapes
assert all(len(c) < 260 for c in etapes)
script = racine.find(f"{B}BITS/{B}Logiciels").text
assert "$u = 'http://192.168.42.1/pxe/windows11/logiciels'" in script, script
assert "liste.txt" in script and "/qn" in script, script
EOF
  "$GEN" "$plateforme" ANS pro > "$T/$plateforme-pro.xml"
  python3 -I - "$T/$plateforme-pro.xml" <<'EOF' || fail "$plateforme : édition Pro"
import sys, xml.etree.ElementTree as ET
U = "{urn:schemas-microsoft-com:unattend}"
racine = ET.parse(sys.argv[1]).getroot()
valeurs = [e.text for e in racine.iter(U + "Value")]
cles = [e.text for e in racine.iter(U + "Key")]
assert "Windows 11 Pro" in valeurs and "Windows 11 Home" not in valeurs, valeurs
assert "VK7JG-NPHTM-C97JM-9MPGT-3V66T" in cles, cles
EOF
  # Édition de la licence : pas d'image nommée, la clé est le marqueur que
  # licence-bios.exe remplace (même valeur dans le programme).
  "$GEN" "$plateforme" ANS licence > "$T/$plateforme-licence.xml"
  marqueur=$(sed -n 's/^static const char MARQUEUR\[\] = "\(.*\)";$/\1/p' "$SCRIPT_DIR/../03 - prototype-generic/windows/licence-bios.c")
  python3 -I - "$T/$plateforme-licence.xml" "$marqueur" <<'EOF' || fail "$plateforme : édition de la licence"
import sys, xml.etree.ElementTree as ET
U = "{urn:schemas-microsoft-com:unattend}"
racine = ET.parse(sys.argv[1]).getroot()
assert len(sys.argv[2]) == 29, sys.argv[2]
assert racine.find(f".//{U}InstallFrom") is None, "image nommée"
assert racine.find(f".//{U}OSImage/{U}WillShowUI").text == "Never"
assert [e.text for e in racine.iter(U + "Key") if e.text and e.text.count("-") == 4] == [sys.argv[2]]
EOF
done
echo "OK : fichiers de réponses UEFI et BIOS, Famille, Pro et édition de la licence"

for args in "" "uefi" "efi ANS-1" "efi TROPLONG" "efi ANS entreprise" "efi ANS pro ftp://x" "efi ANS pro http://x';y"; do
  # shellcheck disable=SC2086
  if "$GEN" $args > /dev/null 2>&1; then fail "arguments acceptés : « $args »"; fi
done
echo "OK : arguments invalides refusés"
