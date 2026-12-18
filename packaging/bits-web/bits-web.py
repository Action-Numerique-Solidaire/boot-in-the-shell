#!/usr/bin/python3 -I
"""Interface web de Boot in the Shell.

Liste les images que le serveur PXE peut proposer, permet d'en activer ou
d'en désactiver, et lance la publication (« bitsctl apply ») en suivant son
journal en direct.

Le service tourne sans privilège (utilisateur bits-web). Il lit l'état dans
les fichiers de bits-pxe-server et ne passe par sudo que pour les commandes
ci-dessous, les seules que /etc/sudoers.d/bits-web lui accorde :

    bitsctl media enable <id>
    bitsctl media disable <id>
    bitsctl media download --arriere-plan <id>     (télécharger sans publier)
    bitsctl media download --arriere-plan <id> --lien <url> [<sha256>]
                                                   (image Microsoft, lien collé)
    systemctl start --no-block bits-sync.service   (publier)
    bitsctl update --arriere-plan                  (mettre à jour les paquets BITS)

La publication passe par bits-sync.service, la même unité qu'au démarrage,
et non par un processus fils : elle tourne ainsi dans sa propre unité, et un
redémarrage du service web (mise à jour automatique, par exemple) n'interrompt
pas un téléchargement de plusieurs gigaoctets.

Écoute sur 127.0.0.1:8080 ; nginx le publie sur le port 80.

Bibliothèque standard seulement : rien à installer en plus de python3.
"""

import fcntl
import json
import os
import re
import shlex
import socket
import subprocess
import sys
import threading
import time
import urllib.request
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse, urlsplit

MEDIA_FILE = os.environ.get("BITS_MEDIA_FILE", "/etc/bits-pxe-server/media.conf")
CATALOGUE = os.environ.get("BITS_CATALOGUE", "/usr/share/bits-pxe-server/catalogue.conf")
STATE_DIR = os.environ.get("BITS_STATE_DIR", "/var/lib/bits")
LOG_DIR = os.environ.get("BITS_LOG_DIR", "/var/log/bits")
DATA_DIR = os.environ.get("BITS_DATA_DIR", "/srv/bits-data")
LOCK = os.environ.get("BITS_LOCK", "/run/bits-apply.lock")
BITSCTL = shlex.split(os.environ.get("BITS_BITSCTL", "sudo -n /usr/sbin/bitsctl"))
APPLIQUER = shlex.split(os.environ.get("BITS_APPLIQUER", "sudo -n /usr/bin/systemctl start --no-block bits-sync.service"))
SCRIPTS = os.environ.get("BITS_SCRIPTS", "/usr/share/bits-pxe-server/scripts")
STATIC_DIR = os.environ.get("BITS_WEB_STATIC", os.path.dirname(os.path.abspath(__file__)))
ADDR = os.environ.get("BITS_WEB_ADDR", "127.0.0.1")
PORT = int(os.environ.get("BITS_WEB_PORT", "8080"))

ID_RE = re.compile(r"^[a-z0-9][a-z0-9._-]*$")
# En-tête exigé sur toute requête qui modifie quelque chose. Un site tiers ne
# peut pas l'ajouter sans requête de contrôle CORS, que ce service ne valide
# jamais : une page malveillante ouverte sur le réseau ne peut donc ni activer
# une image ni lancer de publication à la place de l'utilisateur.
CSRF_HEADER = "X-BITS-Requete"

_apply_lock = threading.Lock()


# --- lecture de l'état -----------------------------------------------------------

def lire_catalogue():
    """Lignes du catalogue local, puis celles du catalogue de référence dont
    l'identifiant n'y figure pas (montrées désactivées)."""
    medias, vus = [], set()
    for chemin, local in ((MEDIA_FILE, True), (CATALOGUE, False)):
        try:
            with open(chemin, encoding="utf-8") as f:
                lignes = f.read().splitlines()
        except OSError:
            continue
        for ligne in lignes:
            if not ligne.strip() or ligne.lstrip().startswith("#"):
                continue
            champs = ligne.split("|")
            if len(champs) < 7 or not ID_RE.match(champs[1]) or champs[1] in vus:
                continue
            vus.add(champs[1])
            medias.append({
                "id": champs[1],
                "type": champs[2],
                "fichier": champs[3],
                "url": champs[4],
                "empreinte": champs[5],
                "libelle": "|".join(champs[6:]),
                "active": local and champs[0] == "yes",
                # Image Microsoft (msdl:<page>) : lien collé au téléchargement.
                "microsoft": champs[4].startswith("msdl:"),
                # Une URL à renseigner : l'image ne peut pas être activée telle quelle.
                "disponible": "REPLACE_" not in champs[4] and "REPLACE_" not in champs[5],
            })
    return medias


def lire_ids(nom):
    try:
        with open(os.path.join(STATE_DIR, nom), encoding="utf-8") as f:
            return {l.strip() for l in f if l.strip()}
    except OSError:
        return set()


def lire_texte(chemin):
    try:
        with open(chemin, encoding="utf-8") as f:
            return f.read().strip() or None
    except OSError:
        return None


def versions_publiees():
    """{id: empreinte} des médias servis, écrit par « bitsctl apply »."""
    versions = {}
    try:
        with open(os.path.join(STATE_DIR, "versions-publiees"), encoding="utf-8") as f:
            for l in f:
                champs = l.split()
                if len(champs) == 2:
                    versions[champs[0]] = champs[1]
    except OSError:
        pass
    return versions


# --- dernière version disponible ---------------------------------------------------

SHA_RE = re.compile(r"^[0-9a-f]{64}$")
LIEN_MS_RE = re.compile(r"^https://[A-Za-z0-9.-]+\.microsoft\.com/[!-~]+$")
CACHE_VERSIONS = 600          # secondes : une vérification par image toutes les 10 min au plus
_versions = {}                # id -> (instant, résultat)
_versions_lock = threading.Lock()


def empreinte_distante(media):
    """Empreinte de la version publiée en amont. Une image à nom fixe
    (Killbit, « latest ») publie un fichier d'empreinte à côté d'elle
    (sha256sums:<url>) : il change à chaque version. Une empreinte écrite dans
    le catalogue, elle, ne change qu'avec une mise à jour du paquet."""
    source = media["empreinte"]
    if source.startswith("msdl:"):
        # Tableau des empreintes de la page de Microsoft.
        r = subprocess.run(["python3", "-I", os.path.join(SCRIPTS, "empreinte-microsoft.py"),
                            media["url"][len("msdl:"):], source[len("msdl:"):]],
                           capture_output=True, text=True, timeout=60)
        if r.returncode != 0:
            raise ValueError(r.stderr.strip() or f"empreinte-microsoft.py : code {r.returncode}")
        return r.stdout.strip().lower(), True, None
    if not source.startswith("sha256sums:"):
        return source.lower(), False, None
    url = source[len("sha256sums:"):]
    # file:/// : catalogue local et tests, comme pour 40-download-media.sh.
    if not url.startswith(("https://", "file:///")):
        raise ValueError("URL d'empreinte ni https:// ni file:///")
    # Les redirections disent quelle version est servie : releases/latest/
    # de GitHub renvoie vers releases/download/<étiquette>/.
    vues = [url]

    class Suivi(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, headers, newurl):
            vues.append(newurl)
            return super().redirect_request(req, fp, code, msg, headers, newurl)

    with urllib.request.build_opener(Suivi).open(url, timeout=20) as r:
        texte = r.read(1024 * 1024).decode("utf-8", "replace")
    etiquette = None
    for u in vues:
        trouve = re.search(r"/releases/download/([^/]+)/", urlsplit(u).path)
        if trouve:
            etiquette = trouve.group(1)
            break
    # Même règle que 40-download-media.sh : on compare le nom de base, le
    # fichier de Killbit porte le chemin du runner qui l'a produit.
    nom = os.path.basename(urlsplit(media["url"]).path)
    for ligne in texte.splitlines():
        champs = ligne.split(None, 1)
        if len(champs) == 2 and os.path.basename(champs[1].strip().lstrip("*")) == nom:
            return champs[0].lower(), True, etiquette
    raise ValueError(f"{nom} absent du fichier d'empreintes")


def derniere_version(media, forcer=False):
    with _versions_lock:
        cache = _versions.get(media["id"])
        if cache and not forcer and time.time() - cache[0] < CACHE_VERSIONS:
            return cache[1]
    try:
        sha, flottante, etiquette = empreinte_distante(media)
        if not SHA_RE.match(sha):
            raise ValueError("empreinte invalide")
        resultat = {"empreinte": sha, "flottante": flottante, "etiquette": etiquette, "erreur": None}
    except (OSError, ValueError) as e:
        resultat = {"empreinte": None, "flottante": None, "etiquette": None, "erreur": str(e)}
    resultat["verifie_le"] = time.strftime("%Y-%m-%d %H:%M:%S")
    with _versions_lock:
        _versions[media["id"]] = (time.time(), resultat)
    return resultat


def taille(chemin):
    try:
        return os.path.getsize(chemin)
    except OSError:
        return None


def publication_en_cours():
    """Vrai si une publication tient le verrou de bitsctl, qu'elle ait été
    lancée d'ici ou par bits-sync.service au démarrage."""
    try:
        fd = os.open(LOCK, os.O_RDONLY)
    except OSError:
        return False
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(fd, fcntl.LOCK_UN)
        return False
    except BlockingIOError:
        return True
    finally:
        os.close(fd)


def reseau():
    """Interface et adresse servies : celles de la dernière publication si
    elle a eu lieu, sinon celles de la route par défaut."""
    interface = None
    try:
        with open(os.path.join(STATE_DIR, "dnsmasq.conf"), encoding="utf-8") as f:
            for l in f:
                if l.startswith("interface="):
                    interface = l.split("=", 1)[1].strip()
    except OSError:
        pass
    try:
        if not interface:
            routes = json.loads(subprocess.run(["ip", "-j", "-4", "route", "show", "default"],
                                               capture_output=True, text=True, timeout=5).stdout or "[]")
            interface = routes[0]["dev"] if routes else None
        if interface:
            addrs = json.loads(subprocess.run(["ip", "-j", "-4", "addr", "show", "dev", interface, "scope", "global"],
                                              capture_output=True, text=True, timeout=5).stdout or "[]")
            for a in addrs:
                for info in a.get("addr_info", []):
                    return {"interface": interface, "adresse": f"{info['local']}/{info['prefixlen']}", "ip": info["local"]}
    except (OSError, ValueError, KeyError, subprocess.SubprocessError):
        pass
    return {"interface": interface, "adresse": None, "ip": None}


def adresse_ipv4(interface):
    try:
        addrs = json.loads(subprocess.run(["ip", "-j", "-4", "addr", "show", "dev", interface, "scope", "global"],
                                          capture_output=True, text=True, timeout=5).stdout or "[]")
        for a in addrs:
            for info in a.get("addr_info", []):
                return info["local"]
    except (OSError, ValueError, KeyError, subprocess.SubprocessError):
        pass
    return None


def passerelle():
    """Mode passerelle : amont (internet) et réseau PXE servi. None en mode
    proxy. Le mode se lit dans la configuration dnsmasq de la dernière
    publication : c'est elle qui est servie."""
    try:
        with open(os.path.join(STATE_DIR, "dnsmasq.conf"), encoding="utf-8") as f:
            conf = f.read().splitlines()
    except OSError:
        return None
    if "dhcp-authoritative" not in conf:
        return None
    amont = None
    try:
        routes = json.loads(subprocess.run(["ip", "-j", "-4", "route", "show", "default"],
                                           capture_output=True, text=True, timeout=5).stdout or "[]")
        amont = routes[0]["dev"] if routes else None
    except (OSError, ValueError, KeyError, subprocess.SubprocessError):
        pass
    ssid = None
    if amont and os.path.isdir(f"/sys/class/net/{amont}/wireless"):
        try:
            sortie = subprocess.run(["iw", "dev", amont, "link"], capture_output=True, text=True, timeout=5).stdout
            m = re.search(r"^\s*SSID: (.*)$", sortie, re.M)
            ssid = m.group(1) if m else None
        except (OSError, subprocess.SubprocessError):
            pass
    try:
        with open(os.path.join(STATE_DIR, "dnsmasq.leases"), encoding="utf-8") as f:
            baux = sum(1 for l in f if l.strip())
    except OSError:
        baux = 0
    refus = lire_texte("/run/bits/dhcp-refuse")
    return {
        "amont": {"interface": amont, "ip": adresse_ipv4(amont) if amont else None,
                  "wifi": bool(amont and os.path.isdir(f"/sys/class/net/{amont}/wireless")), "ssid": ssid},
        "baux": baux,
        # Un autre serveur DHCP répond sur le réseau PXE : le DHCP de BITS est arrêté.
        "dhcp_refuse": refus,
    }


def operation_en_cours():
    """Nature de l'opération en cours, d'après le dernier journal ouvert :
    publication, ou téléchargement d'une image (et laquelle)."""
    if not publication_en_cours():
        return None
    nom = os.path.basename(os.path.realpath(os.path.join(LOG_DIR, "derniere.log")))
    m = re.match(r"telechargement-([a-z0-9][a-z0-9._-]*)-\d{8}-\d{6}\.log$", nom)
    if m:
        return {"type": "téléchargement", "id": m.group(1)}
    if nom.startswith("mise-a-jour-"):
        return {"type": "mise à jour", "id": None}
    return {"type": "publication", "id": None}


def derniere_publication():
    lien = os.path.join(LOG_DIR, "apply-latest.log")
    try:
        chemin = os.path.realpath(lien)
        with open(chemin, "rb") as f:
            f.seek(max(0, os.path.getsize(chemin) - 4096))
            fin = f.read().decode("utf-8", "replace").strip().splitlines()
    except OSError:
        return None
    derniere = fin[-1] if fin else ""
    if derniere.startswith("Publication réussie"):
        resultat = "réussie"
    elif derniere.startswith("Publié, mais"):
        resultat = "partielle"
    elif derniere.startswith("ÉCHEC"):
        resultat = "échec"
    else:
        resultat = "en cours" if publication_en_cours() else "interrompue"
    return {
        "fichier": os.path.basename(chemin),
        "date": time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(os.path.getmtime(chemin))),
        "resultat": resultat,
        "message": derniere,
    }


def etat():
    prets, ecartes = lire_ids("media-publies"), lire_ids("media-ecartes")
    publiees = versions_publiees()
    medias = []
    for m in lire_catalogue():
        chemin = os.path.join(DATA_DIR, "downloads", m["fichier"])
        if m["active"]:
            if m["id"] in prets:
                e = "publié"
            elif m["id"] in ecartes:
                e = "écarté"
            else:
                e = "à publier"
        elif m["id"] in prets:
            e = "à retirer"      # désactivé, mais encore servi jusqu'à la publication
        else:
            e = "inactif"
        medias.append({
            **{k: m[k] for k in ("id", "type", "fichier", "libelle", "active", "disponible", "microsoft")},
            "page": m["url"][len("msdl:"):] if m["microsoft"] else None,
            "langue": m["empreinte"][len("msdl:"):] if m["microsoft"] else None,
            "etat": e,
            "telecharge": taille(chemin),
            # Fichier partiel : téléchargement en cours (ou interrompu).
            "en_telechargement": taille(chemin + ".part"),
            # Empreinte de la copie téléchargée et de celle que sert le PXE :
            # différentes, une nouvelle version attend la publication.
            "version": lire_texte(chemin + ".sha256"),
            "version_publiee": publiees.get(m["id"]) if m["id"] in prets else None,
        })
    try:
        st = os.statvfs(DATA_DIR)
        libre = st.f_bavail * st.f_frsize
    except OSError:
        libre = None
    return {
        "serveur": {**reseau(), "donnees": DATA_DIR, "libre": libre, "passerelle": passerelle()},
        "publication": {
            "en_cours": publication_en_cours(),
            "operation": operation_en_cours(),
            "derniere": derniere_publication(),
        },
        "medias": medias,
    }


def journal(depuis):
    # Journal de la dernière opération, publication ou téléchargement.
    lien = os.path.join(LOG_DIR, "derniere.log")
    if not os.path.exists(lien):
        lien = os.path.join(LOG_DIR, "apply-latest.log")
    try:
        chemin = os.path.realpath(lien)
        fin = os.path.getsize(chemin)
        if depuis > fin:
            depuis = 0           # nouveau journal depuis la dernière lecture
        with open(chemin, "rb") as f:
            f.seek(depuis)
            texte = f.read(256 * 1024)
    except OSError:
        return {"fichier": None, "depuis": 0, "fin": 0, "texte": ""}
    return {
        "fichier": os.path.basename(chemin),
        "depuis": depuis,
        "fin": depuis + len(texte),
        "texte": texte.decode("utf-8", "replace"),
    }


# --- logiciel du serveur -----------------------------------------------------------
#
# Version installée des paquets BITS (dpkg) et dernière version du dépôt apt,
# lue directement dans son index Packages : apt-cache ne la connaît qu'après
# le « apt-get update » quotidien.

PAQUETS = ("bits-pxe-server", "bits-web")
SOURCES_BITS = os.environ.get("BITS_SOURCES", "/etc/apt/sources.list.d/bits.list")
DEPOT_RE = re.compile(r"^deb\s+(?:\[[^\]]*\]\s+)?(https?://\S+?)/?\s+\./\s*$")
_logiciel_lock = threading.Lock()
_logiciel = {}


def versions_installees():
    try:
        sortie = subprocess.run(["dpkg-query", "-W", "-f", "${Package} ${Version}\n", *PAQUETS],
                                capture_output=True, text=True, timeout=10).stdout
    except (OSError, subprocess.SubprocessError):
        return {}
    return dict(l.split(" ", 1) for l in sortie.splitlines() if " " in l)


def plus_recente(a, b):
    """Vrai si la version a est plus récente que b (ordre de dpkg)."""
    try:
        return subprocess.run(["dpkg", "--compare-versions", a, "gt", b], timeout=5).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return a != b


def logiciel(forcer=False):
    installees = versions_installees()
    with _logiciel_lock:
        if forcer or time.time() - _logiciel.get("instant", 0) > 900:
            depot, disponibles, erreur = None, {}, None
            try:
                with open(SOURCES_BITS, encoding="utf-8") as f:
                    depot = next((m.group(1) for m in map(DEPOT_RE.match, f) if m), None)
                if not depot:
                    raise ValueError(f"aucune ligne « deb … ./ » dans {SOURCES_BITS}")
                with urllib.request.urlopen(depot + "/Packages", timeout=15) as r:
                    texte = r.read(1 << 20).decode("utf-8", "replace")
                for bloc in texte.split("\n\n"):
                    champs = dict(l.split(": ", 1) for l in bloc.splitlines() if ": " in l)
                    nom, version = champs.get("Package"), champs.get("Version")
                    if nom in PAQUETS and version and (nom not in disponibles or plus_recente(version, disponibles[nom])):
                        disponibles[nom] = version
            except (OSError, ValueError) as e:
                erreur = f"dépôt injoignable : {e}"
            _logiciel.update(instant=time.time(), depot=depot, disponibles=disponibles, erreur=erreur,
                             verifie_le=time.strftime("%Y-%m-%d %H:%M"))
        info = dict(_logiciel)
    del info["instant"]
    info["installees"] = installees
    info["a_jour"] = None if info["erreur"] or not installees else not any(
        p in installees and plus_recente(v, installees[p]) for p, v in info["disponibles"].items())
    return info


def postes_au_travail():
    """Postes présents qui lisent une image sur le serveur (racine NFS ou
    support Windows) : une publication pourrait les interrompre."""
    with _postes_lock:
        return [{"ip": p["ip"], "nom": p.get("nom"), "image": p.get("image")}
                for p in _postes["connectes"].values()
                if p["connexions"] and time.time() - p["vu"] < 60]


# --- actions -------------------------------------------------------------------

def bitsctl(*args, timeout=60):
    r = subprocess.run([*BITSCTL, *args], capture_output=True, text=True, timeout=timeout)
    return r.returncode, (r.stdout + r.stderr).strip()


def lancer_publication():
    """Rend None si la publication est lancée, sinon le motif du refus."""
    with _apply_lock:
        if publication_en_cours():
            return "publication déjà en cours"
        r = subprocess.run(APPLIQUER, capture_output=True, text=True, timeout=30)
        if r.returncode != 0:
            return (r.stdout + r.stderr).strip() or f"échec du lancement (code {r.returncode})"
        # Le verrou n'est pris qu'au démarrage effectif de bitsctl : on l'attend
        # un instant, pour que l'état renvoyé juste après soit déjà « en cours ».
        for _ in range(20):
            if publication_en_cours():
                break
            time.sleep(0.1)
        return None


def publier_apres_telechargement(ident, delai=6 * 3600):
    """Attend la fin du téléchargement de « ident », puis publie s'il a
    réussi. Si le service redémarre entre-temps, la publication n'a pas lieu :
    l'interface signale alors la version à publier, et bits-sync la publie au
    prochain démarrage."""
    fin = time.time() + delai
    time.sleep(1)
    while publication_en_cours() and time.time() < fin:
        time.sleep(2)
    nom = os.path.basename(os.path.realpath(os.path.join(LOG_DIR, "derniere.log")))
    if not nom.startswith(f"telechargement-{ident}-"):
        return
    try:
        with open(os.path.join(LOG_DIR, nom), encoding="utf-8", errors="replace") as f:
            lignes = f.read().strip().splitlines()
    except OSError:
        return
    if lignes and lignes[-1].startswith("Téléchargement réussi"):
        refus = lancer_publication()
        if refus:
            sys.stderr.write(f"bits-web : publication après téléchargement de {ident} refusée : {refus}\n")


# --- postes du réseau PXE --------------------------------------------------------
#
# Un poste apparaît quand il prend une adresse au DHCP de BITS (mode
# passerelle) ou quand il demande un fichier de démarrage (/pxe/, les deux
# modes). Ce que le serveur sait déjà de lui suffit à suivre son état, sans
# rien installer sur le poste :
#   - journal nginx de /pxe/ : menu, image choisie, entrée Windows ;
#   - connexions TCP établies (ss) : racine NFS montée (port 2049), support
#     Windows lu sur le partage Samba (port 445) ;
#   - montages Samba (samba.log, écrit par le « root preexec » des partages) :
#     image d'un poste qui n'a rien demandé en HTTP depuis le démarrage ;
#   - table ARP du noyau : présence. Un poste dont l'entrée vieillit reçoit un
#     datagramme UDP (port 9, « discard ») : le noyau renvoie alors une
#     requête ARP, à laquelle répond même un Windows qui refuse le ping.
# Un poste muet depuis ABSENCE secondes est déconnecté : sa visite passe dans
# l'historique. Un redémarrage (installation Windows, par exemple) dure moins
# longtemps et reste dans la même visite.

POSTES_FILE = os.environ.get("BITS_POSTES_FILE", "/var/lib/bits-web/postes/postes.json")
PXE_LOG = os.environ.get("BITS_PXE_LOG", "/var/log/bits-web/pxe.log")
# Chemin écrit en dur dans les partages par 60-publish-media.sh.
SAMBA_LOG = os.path.join(os.path.dirname(POSTES_FILE), "samba.log")
ABSENCE = int(os.environ.get("BITS_POSTES_ABSENCE", "180"))
HISTORIQUE_MAX = 300
EVENEMENTS_MAX = 40
LOG_RE = re.compile(r'^(\S+) \S+ \S+ \[([^\]]+)\] "(?:GET|HEAD) (/pxe/\S*) [^"]*" (\d{3}) ')
VIVANT = {"REACHABLE", "DELAY", "PROBE", "PERMANENT", "NOARP"}

_postes_lock = threading.Lock()
_postes = {"connectes": {}, "historique": []}


def _ecrire_postes():
    try:
        os.makedirs(os.path.dirname(POSTES_FILE), exist_ok=True)
        tmp = POSTES_FILE + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(_postes, f, ensure_ascii=False)
        os.replace(tmp, POSTES_FILE)
    except OSError as e:
        sys.stderr.write(f"bits-web : {POSTES_FILE} : {e}\n")


def _charger_postes():
    try:
        with open(POSTES_FILE, encoding="utf-8") as f:
            donnees = json.load(f)
        if isinstance(donnees.get("connectes"), dict) and isinstance(donnees.get("historique"), list):
            _postes.update(donnees)
    except (OSError, ValueError, AttributeError):
        pass


def _voisins():
    """{ip: (mac, état)} de la table ARP."""
    voisins = {}
    try:
        for v in json.loads(subprocess.run(["ip", "-j", "-4", "neigh", "show"], capture_output=True,
                                           text=True, timeout=5).stdout or "[]"):
            voisins[v.get("dst")] = (v.get("lladdr"), (v.get("state") or [""])[0])
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return voisins


def _baux():
    """{mac: (ip, nom, expiration)} des baux DHCP de BITS (mode passerelle)."""
    baux = {}
    try:
        with open(os.path.join(STATE_DIR, "dnsmasq.leases"), encoding="utf-8") as f:
            for l in f:
                c = l.split()
                if len(c) >= 4:
                    baux[c[1].lower()] = (c[2], None if c[3] == "*" else c[3], c[0])
    except OSError:
        pass
    return baux


def _connexions():
    """{ip: {2049, 445}} : connexions TCP établies avec le serveur NFS ou Samba."""
    actives = {}
    try:
        sortie = subprocess.run(["ss", "-Htn", "state", "established", "( sport = :2049 or sport = :445 )"],
                                capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.SubprocessError):
        return actives
    for l in sortie.splitlines():
        c = l.split()
        if len(c) < 4:
            continue
        port = c[2].rsplit(":", 1)[-1]
        pair = c[3].rsplit(":", 1)[0].removeprefix("[::ffff:").rstrip("]")
        actives.setdefault(pair, set()).add(int(port))
    return actives


def _montages_samba():
    """{ip: id de l'image} : dernier partage pxe_<id> monté par chaque adresse.
    Le fichier appartient à root mais le répertoire à bits-web : au-delà de
    64 Kio, il est supprimé et le prochain montage le recrée."""
    montages = {}
    try:
        with open(SAMBA_LOG, encoding="utf-8", errors="replace") as f:
            for l in f:
                c = l.split()
                if len(c) == 2 and c[1].lower().startswith("pxe_"):
                    montages[c[0].removeprefix("::ffff:")] = c[1][4:].lower()
        if os.path.getsize(SAMBA_LOG) > 65536:
            os.remove(SAMBA_LOG)
    except OSError:
        pass
    return montages


class _LecteurJournal:
    """Lignes ajoutées au journal nginx de /pxe/ depuis la lecture précédente.
    Au premier passage, on part de la fin : l'historique n'est pas rejoué."""

    def __init__(self, chemin):
        self.chemin, self.inode, self.pos = chemin, None, None

    def lignes(self):
        try:
            st = os.stat(self.chemin)
        except OSError:
            self.inode = self.inode or 0    # créé plus tard : lu depuis le début
            return []
        if self.inode != st.st_ino or self.pos is None or st.st_size < self.pos:
            # Premier passage : fin du fichier ; rotation : début du nouveau.
            self.pos = st.st_size if self.inode is None else 0
            self.inode = st.st_ino
        if st.st_size == self.pos:
            return []
        with open(self.chemin, "rb") as f:
            f.seek(self.pos)
            bloc = f.read(4 * 1024 * 1024)
        fin = bloc.rfind(b"\n") + 1
        self.pos += fin
        return bloc[:fin].decode("utf-8", "replace").splitlines()


def _evenement(poste, instant, texte, etat=True):
    ev = poste["evenements"]
    if ev and ev[-1][1] == texte:
        return
    ev.append([instant, texte])
    del ev[:-EVENEMENTS_MAX]
    if etat:
        poste["etat"], poste["etat_depuis"] = texte, instant


def _evenement_http(poste, instant, chemin, libelles):
    parties = chemin.split("?", 1)[0].split("/")       # ["", "pxe", <id ou fichier>, ...]
    if len(parties) == 3 and parties[2] == "menu.ipxe":
        poste["image"] = None
        return _evenement(poste, instant, "Menu PXE")
    if len(parties) < 4 or not ID_RE.match(parties[2]):
        return
    ident, fichier = parties[2], parties[-1]
    libelle = libelles.get(ident, ident)
    if fichier in ("install.bat", "install-auto.bat", "install-auto-licence.bat"):
        poste["image"] = ident
    if fichier.startswith("install-auto"):
        return                   # suivi du fichier de réponses, qui donne l'édition
    if fichier.startswith("autounattend-") and fichier.endswith(".xml"):
        edition = {"pro": " Pro", "licence": ", édition de la licence du PC"}.get(fichier.split("-")[1], " Famille")
        poste["image"] = ident
        return _evenement(poste, instant, f"{libelle} : installation automatique{edition} (WinPE)")
    if fichier == "install.bat":
        return _evenement(poste, instant, f"{libelle} : installation guidée (WinPE)")
    if poste.get("image") != ident or poste["etat"] == "Menu PXE":
        poste["image"] = ident
        _evenement(poste, instant, f"Démarrage de {libelle}")


def _nouveau_poste(cle, mac, ip, instant):
    return {"cle": cle, "mac": mac, "ip": ip, "nom": None, "debut": instant, "vu": instant,
            "etat": "", "etat_depuis": instant, "image": None, "evenements": [], "connexions": [],
            "machine": None, "rapport": None}


def _poste_de(ip, mac, instant, mac_de_ip, baux):
    """Visite en cours du poste (créée au besoin), par MAC, sinon par adresse."""
    connectes = _postes["connectes"]
    mac = (mac or mac_de_ip.get(ip) or "").lower() or None
    cle = mac or f"ip:{ip}"
    p = connectes.get(cle)
    if p is None:
        # Une visite connue par son adresse seulement prend la MAC dès
        # qu'elle apparaît.
        p = connectes.pop(f"ip:{ip}", None) if mac else None
        if p is None:
            p = _nouveau_poste(cle, mac, ip, instant)
        p["cle"], p["mac"] = cle, mac
        connectes[cle] = p
    p["ip"], p["vu"], p["debut"] = ip, max(p["vu"], instant), min(p["debut"], instant)
    bail = baux.get(mac) if mac else None
    if bail and bail[1]:
        p["nom"] = bail[1]
    return p


def _mac_de_ip(voisins, baux):
    mac_de_ip = {ip: mac for ip, (mac, _) in voisins.items() if mac}
    for mac, (ip, _, _) in baux.items():
        mac_de_ip.setdefault(ip, mac)
    return mac_de_ip


def _adresses_locales():
    """Adresses du serveur : ses propres demandes (contrôles de la
    publication) ne sont pas celles d'un poste."""
    locales = {"127.0.0.1"}
    try:
        for a in json.loads(subprocess.run(["ip", "-j", "-4", "addr", "show"], capture_output=True,
                                           text=True, timeout=5).stdout or "[]"):
            locales.update(i["local"] for i in a.get("addr_info", []) if "local" in i)
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return locales


def _suivre_postes(lecteur, baux_vus, sondes):
    maintenant = time.time()
    voisins, baux, connexions = _voisins(), _baux(), _connexions()
    montages = _montages_samba() if any(445 in a for a in connexions.values()) else {}
    libelles = {m["id"]: m["libelle"] for m in lire_catalogue()}
    mac_de_ip = _mac_de_ip(voisins, baux)
    locales = _adresses_locales()
    connectes = _postes["connectes"]
    change = False

    def poste_de(ip, mac, instant):
        return _poste_de(ip, mac, instant, mac_de_ip, baux)

    # Bail DHCP nouveau ou renouvelé : le poste vient de demander une adresse.
    # Ceux d'avant le démarrage du service sont déjà dans baux_vus.
    for mac, (ip, _, expiration) in baux.items():
        if baux_vus.get(mac) != expiration:
            baux_vus[mac] = expiration
            p = poste_de(ip, mac, maintenant)
            # Renouvellement d'un système démarré : noté, sans changer l'état.
            _evenement(p, maintenant, f"Adresse {ip} (DHCP)", etat=not p["etat"])
            change = True
    for ligne in lecteur.lignes():
        m = LOG_RE.match(ligne)
        if not m or not m.group(4).startswith(("2", "3")) or m.group(1) in locales:
            continue
        try:
            instant = time.mktime(time.strptime(m.group(2), "%d/%b/%Y:%H:%M:%S %z"))
        except ValueError:
            instant = maintenant
        _evenement_http(poste_de(m.group(1), None, instant), instant, m.group(3), libelles)
        change = True

    # Poste déjà au travail quand le service a démarré (mise à jour pendant
    # une installation) : il n'a ni nouveau bail ni nouvelle demande, mais
    # sa connexion NFS ou Samba le fait apparaître.
    suivies = {p["ip"] for p in connectes.values()}
    for ip in connexions.keys() - suivies - locales:
        poste_de(ip, None, maintenant)
        change = True

    for cle, p in list(connectes.items()):
        ip = p["ip"]
        actives = connexions.get(ip, set())
        mac_arp, etat_arp = voisins.get(ip, (None, ""))
        if p["mac"] and mac_arp and mac_arp.lower() != p["mac"]:
            etat_arp = ""                      # l'adresse a changé de poste
        if 445 in actives and not p.get("image") and ID_RE.match(montages.get(ip, "")):
            p["image"] = montages[ip]
        libelle = libelles.get(p.get("image"), p.get("image") or "système")
        for port, ouvert, ferme in (
                (2049, f"{libelle} : démarré, racine NFS montée", f"{libelle} : racine NFS fermée"),
                (445, f"{libelle} : lecture du support d'installation", f"{libelle} : support d'installation fermé")):
            if port in actives and port not in p["connexions"]:
                p["connexions"].append(port)
                _evenement(p, maintenant, ouvert)
                change = True
            elif port not in actives and port in p["connexions"]:
                p["connexions"].remove(port)
                _evenement(p, maintenant, ferme)
                change = True
        # Une connexion ouverte ne suffit pas : celle d'un poste éteint sans
        # la fermer reste « établie » côté serveur pendant plus d'une heure.
        # Il faut aussi que le poste réponde encore à l'ARP.
        if etat_arp in VIVANT or (actives and etat_arp not in ("FAILED", "INCOMPLETE")):
            p["vu"] = maintenant
        if etat_arp in ("STALE", "") and sondes.get(ip, 0) < maintenant - 20:
            # Entrée ARP vieillie ou effacée : un datagramme force une requête ARP.
            sondes[ip] = maintenant
            try:
                with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
                    s.sendto(b"", (ip, 9))
            except OSError:
                pass
        if maintenant - p["vu"] > ABSENCE:
            p["fin"] = p["vu"]
            p["connexions"] = []
            _evenement(p, p["vu"], "Ne répond plus", etat=False)
            _postes["historique"].insert(0, connectes.pop(cle))
            del _postes["historique"][HISTORIQUE_MAX:]
            change = True
    return change


def suivi_postes():
    _charger_postes()
    lecteur, baux_vus, sondes = _LecteurJournal(PXE_LOG), {}, {}
    # Baux déjà là au démarrage du service : connus, pas nouveaux.
    baux_vus.update({mac: b[2] for mac, b in _baux().items()})
    dernier_ecrit = 0
    while True:
        try:
            with _postes_lock:
                change = _suivre_postes(lecteur, baux_vus, sondes)
                # « vu » change à chaque tour : on n'écrit qu'une fois par minute
                # si rien d'autre n'a changé.
                if change or time.time() - dernier_ecrit > 60:
                    _ecrire_postes()
                    dernier_ecrit = time.time()
        except Exception as e:      # le suivi ne doit jamais s'arrêter
            sys.stderr.write(f"bits-web : suivi des postes : {e!r}\n")
        time.sleep(5)


MACHINE_RE = re.compile(r"^[A-Za-z0-9._:-]{1,64}$")


def _texte(valeur, longueur):
    if valeur is None:
        return None
    if not isinstance(valeur, str):
        raise ValueError("texte attendu")
    valeur = " ".join(valeur.split())
    return valeur[:longueur] or None


def signaler(ip, corps):
    """État envoyé par l'outil qui tourne sur le poste (Killbit) :
    POST /api/postes/etat. Le poste est reconnu par l'adresse d'où vient la
    demande ; « machine » est l'identifiant que l'outil lui donne."""
    machine = corps.get("machine")
    if not isinstance(machine, str) or not MACHINE_RE.match(machine):
        raise ValueError("« machine » : 1 à 64 lettres, chiffres, . _ : -")
    etat = _texte(corps.get("etat"), 80)
    if not etat:
        raise ValueError("« etat » attendu")
    source = _texte(corps.get("source"), 32) or "Poste"
    message = _texte(corps.get("message"), 200)
    progression = corps.get("progression")
    if progression is not None and (isinstance(progression, bool) or not isinstance(progression, (int, float))
                                    or not 0 <= progression <= 100):
        raise ValueError("« progression » : nombre de 0 à 100")
    resultat = corps.get("resultat")
    if resultat not in (None, "succès", "échec"):
        raise ValueError("« resultat » : « succès » ou « échec »")
    maintenant = time.time()
    with _postes_lock:
        baux = _baux()
        p = _poste_de(ip, None, maintenant, _mac_de_ip(_voisins(), baux), baux)
        p["machine"] = machine
        avant = p.get("rapport") or {}
        p["rapport"] = {"source": source, "etat": etat, "message": message, "resultat": resultat,
                        "progression": None if progression is None else round(float(progression), 1),
                        "instant": maintenant}
        # Une étape par changement d'état ou de résultat, pas par progression.
        if (avant.get("etat"), avant.get("resultat")) != (etat, resultat):
            texte = f"{source} : {etat}" + (f" ({resultat})" if resultat else "")
            _evenement(p, maintenant, texte + (f" - {message}" if message and resultat else ""))
        _ecrire_postes()
    return p["cle"]


def postes():
    with _postes_lock:
        connectes = sorted(_postes["connectes"].values(), key=lambda p: p["debut"], reverse=True)
        return {"connectes": json.loads(json.dumps(connectes)),
                "historique": json.loads(json.dumps(_postes["historique"])),
                "maintenant": time.time(), "absence": ABSENCE}


# --- HTTP ------------------------------------------------------------------------

class Gestionnaire(BaseHTTPRequestHandler):
    server_version = "bits-web"

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (self.address_string(), fmt % args))

    def _json(self, code, donnees):
        corps = json.dumps(donnees, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(corps)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(corps)

    def _fichier(self, nom, type_mime):
        try:
            with open(os.path.join(STATIC_DIR, nom), "rb") as f:
                corps = f.read()
        except OSError:
            return self._json(HTTPStatus.NOT_FOUND, {"erreur": "introuvable"})
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", type_mime)
        self.send_header("Content-Length", str(len(corps)))
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()
        self.wfile.write(corps)

    def do_GET(self):
        url = urlparse(self.path)
        if url.path in ("/", "/index.html"):
            return self._fichier("index.html", "text/html; charset=utf-8")
        if url.path == "/api/etat":
            return self._json(HTTPStatus.OK, etat())
        if url.path == "/api/postes":
            return self._json(HTTPStatus.OK, postes())
        if url.path == "/api/logiciel":
            forcer = parse_qs(url.query).get("forcer", ["0"])[0] == "1"
            return self._json(HTTPStatus.OK, logiciel(forcer))
        if url.path == "/api/journal":
            try:
                depuis = max(0, int(parse_qs(url.query).get("depuis", ["0"])[0]))
            except ValueError:
                depuis = 0
            return self._json(HTTPStatus.OK, journal(depuis))
        m = re.fullmatch(r"/api/media/([a-z0-9][a-z0-9._-]*)/version", url.path)
        if m:
            media = next((x for x in lire_catalogue() if x["id"] == m.group(1)), None)
            if media is None:
                return self._json(HTTPStatus.NOT_FOUND, {"erreur": "média inconnu"})
            forcer = parse_qs(url.query).get("forcer", ["0"])[0] == "1"
            derniere = derniere_version(media, forcer)
            locale = lire_texte(os.path.join(DATA_DIR, "downloads", media["fichier"] + ".sha256"))
            return self._json(HTTPStatus.OK, {
                **derniere,
                "locale": locale,
                # None : rien de téléchargé, ou dernière version inconnue.
                "a_jour": (locale == derniere["empreinte"]) if locale and derniere["empreinte"] else None,
            })
        return self._json(HTTPStatus.NOT_FOUND, {"erreur": "introuvable"})

    def do_POST(self):
        if self.headers.get(CSRF_HEADER) != "1":
            return self._json(HTTPStatus.FORBIDDEN, {"erreur": f"en-tête {CSRF_HEADER} manquant"})
        url = urlparse(self.path)
        longueur = min(int(self.headers.get("Content-Length") or 0), 4096)
        try:
            corps = json.loads(self.rfile.read(longueur) or b"{}")
        except ValueError:
            return self._json(HTTPStatus.BAD_REQUEST, {"erreur": "JSON invalide"})

        m = re.fullmatch(r"/api/media/([a-z0-9][a-z0-9._-]*)/telecharger", url.path)
        if m:
            # Télécharger et vérifier l'image sur le serveur, sans la publier :
            # le menu PXE ne change pas.
            with _apply_lock:
                if publication_en_cours():
                    return self._json(HTTPStatus.CONFLICT, {"erreur": "une opération est déjà en cours"})
                # Image Microsoft : lien obtenu dans un navigateur, seule source
                # possible. bitsctl le contrôle à nouveau, côté root.
                lien, sha = corps.get("lien"), corps.get("empreinte") or ""
                options = []
                media = next((x for x in lire_catalogue() if x["id"] == m.group(1)), None)
                if media and media["microsoft"] and lien is None:
                    return self._json(HTTPStatus.BAD_REQUEST, {"erreur": "coller d'abord le lien de téléchargement Microsoft"})
                if lien is not None:
                    if not isinstance(lien, str) or not LIEN_MS_RE.match(lien.strip()):
                        return self._json(HTTPStatus.BAD_REQUEST, {"erreur": "lien https://….microsoft.com/… attendu"})
                    if not isinstance(sha, str) or (sha.strip() and not SHA_RE.match(sha.strip().lower())):
                        return self._json(HTTPStatus.BAD_REQUEST, {"erreur": "empreinte : 64 caractères hexadécimaux attendus"})
                    options = ["--lien", lien.strip()] + ([sha.strip().lower()] if sha.strip() else [])
                code, sortie = bitsctl("media", "download", "--arriere-plan", m.group(1), *options)
                if code != 0:
                    return self._json(HTTPStatus.BAD_REQUEST, {"erreur": sortie})
                for _ in range(20):
                    if publication_en_cours():
                        break
                    time.sleep(0.1)
            with _versions_lock:
                _versions.pop(m.group(1), None)
            # Mise à jour d'une image déjà servie : la nouvelle version est
            # publiée dès qu'elle est téléchargée et vérifiée.
            if corps.get("publier") is True:
                threading.Thread(target=publier_apres_telechargement, args=(m.group(1),), daemon=True).start()
                sortie += " Publication à la suite."
            return self._json(HTTPStatus.ACCEPTED, {"message": sortie})

        m = re.fullmatch(r"/api/media/([a-z0-9][a-z0-9._-]*)", url.path)
        if m:
            if publication_en_cours():
                return self._json(HTTPStatus.CONFLICT, {"erreur": "publication en cours"})
            if not isinstance(corps.get("active"), bool):
                return self._json(HTTPStatus.BAD_REQUEST, {"erreur": "champ « active » attendu (booléen)"})
            code, sortie = bitsctl("media", "enable" if corps["active"] else "disable", m.group(1))
            if code != 0:
                return self._json(HTTPStatus.BAD_REQUEST, {"erreur": sortie})
            return self._json(HTTPStatus.OK, {"message": sortie})

        if url.path == "/api/postes/etat":
            ip = (self.headers.get("X-Forwarded-For") or self.client_address[0]).split(",")[-1].strip()
            try:
                cle = signaler(ip, corps)
            except ValueError as e:
                return self._json(HTTPStatus.BAD_REQUEST, {"erreur": str(e)})
            return self._json(HTTPStatus.OK, {"poste": cle})

        if url.path == "/api/logiciel/mettre-a-jour":
            # Des postes en cours : il faut le confirmer (« confirme »).
            travail = postes_au_travail()
            if travail and corps.get("confirme") is not True:
                return self._json(HTTPStatus.CONFLICT, {"erreur": f"{len(travail)} poste(s) en cours", "postes": travail})
            with _apply_lock:
                if publication_en_cours():
                    return self._json(HTTPStatus.CONFLICT, {"erreur": "une opération est déjà en cours"})
                code, sortie = bitsctl("update", "--arriere-plan")
                if code != 0:
                    return self._json(HTTPStatus.BAD_REQUEST, {"erreur": sortie})
                for _ in range(30):
                    if publication_en_cours():
                        break
                    time.sleep(0.1)
            with _logiciel_lock:
                _logiciel.clear()
            return self._json(HTTPStatus.ACCEPTED, {"message": sortie})

        if url.path == "/api/appliquer":
            refus = lancer_publication()
            if refus:
                return self._json(HTTPStatus.CONFLICT, {"erreur": refus})
            return self._json(HTTPStatus.ACCEPTED, {"message": "publication lancée"})

        return self._json(HTTPStatus.NOT_FOUND, {"erreur": "introuvable"})


def main():
    serveur = ThreadingHTTPServer((ADDR, PORT), Gestionnaire)
    serveur.daemon_threads = True
    threading.Thread(target=suivi_postes, daemon=True).start()
    sys.stderr.write(f"bits-web : écoute sur {ADDR}:{PORT}\n")
    serveur.serve_forever()


if __name__ == "__main__":
    main()
