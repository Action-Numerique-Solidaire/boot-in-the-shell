/*
 * licence-bios.exe : installation automatique avec la licence du firmware.
 *
 * Lancé par install-auto-licence.bat dans WinPE, avant l'installation
 * automatique « édition de la licence ». Lit la table ACPI MSDM (clé OEM
 * posée par le fabricant depuis Windows 8) par GetSystemFirmwareTable :
 * WinPE ne l'expose ni dans le registre (HKLM\HARDWARE\ACPI : DSDT, FACS,
 * FADT, RSDT seulement) ni par PowerShell, absent de l'image d'installation.
 *
 * La clé remplace le marqueur MARQUEUR dans %SYSTEMROOT%\System32\
 * autounattend.xml (déposé par wimboot, en mémoire). Le programme
 * d'installation en déduit l'édition et l'image à installer. Essayé en
 * machine virtuelle (13/12) : sans clé dans le fichier, ou avec une clé vide,
 * il refuse (« ne peut pas lire le paramètre <ProductKey> », puis « plusieurs
 * images sont sélectionnées ») ; il ne lit la table lui-même que pour trier
 * l'écran de choix de l'édition.
 *
 * Code de sortie : 0 clé trouvée et écrite ; 1 aucune clé valide dans le
 * firmware ; 2 fichier de réponses illisible ou sans marqueur. Affiche
 * seulement les 5 derniers caractères de la clé.
 *
 * Construit par packaging/build-deb.sh :
 *   x86_64-w64-mingw32-gcc -Os -s -nostdlib -e entree -o licence-bios.exe licence-bios.c -lkernel32
 */
#include <windows.h>

/* Même valeur dans windows-autounattend.sh (édition « licence »). */
static const char MARQUEUR[] = "BITSB-IOSLI-CENCE-AREMP-LACER";

static void ecrire(const char *texte)
{
    DWORD n = 0, l = 0;
    while (texte[l]) l++;
    WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), texte, l, &n, NULL);
}

/* Clé de 29 caractères : 5 groupes de 5 lettres ou chiffres séparés par « - ». */
static int cle_valide(const char *c, DWORD l)
{
    if (l != 29) return 0;
    for (DWORD i = 0; i < 29; i++) {
        char x = c[i];
        if (i % 6 == 5) { if (x != '-') return 0; }
        else if (!((x >= 'A' && x <= 'Z') || (x >= '0' && x <= '9'))) return 0;
    }
    return 1;
}

/* Remplace MARQUEUR par la clé dans le fichier de réponses ; 0 si réussi. */
static int ecrire_cle(const char *cle)
{
    static BYTE contenu[1 << 16];
    char chemin[MAX_PATH];
    UINT l = GetSystemDirectoryA(chemin, MAX_PATH - 20);
    if (l == 0 || l >= MAX_PATH - 20) return 1;
    const char *nom = "\\autounattend.xml";
    for (int i = 0; nom[i]; i++) chemin[l++] = nom[i];
    chemin[l] = 0;

    HANDLE f = CreateFileA(chemin, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL);
    if (f == INVALID_HANDLE_VALUE) return 1;
    DWORD taille = 0, n = 0;
    int ok = 1;
    if (ReadFile(f, contenu, sizeof contenu, &taille, NULL) && taille < sizeof contenu) {
        for (DWORD i = 0; i + 29 <= taille; i++) {
            DWORD j = 0;
            while (j < 29 && contenu[i + j] == (BYTE)MARQUEUR[j]) j++;
            if (j == 29) {
                SetFilePointer(f, i, NULL, FILE_BEGIN);
                ok = !(WriteFile(f, cle, 29, &n, NULL) && n == 29);
                break;
            }
        }
    }
    CloseHandle(f);
    return ok;
}

void entree(void)
{
    /* En-tête ACPI (36 octets), puis Version, Réservé, Type de données,
     * Réservé, Longueur des données (5 × 4 octets), puis la clé (29 octets). */
    static BYTE table[512];
    const DWORD fournisseur = 0x41435049;  /* 'ACPI' */
    const DWORD signature = 0x4D44534D;    /* « MSDM » tel qu'écrit en mémoire */
    UINT taille = GetSystemFirmwareTable(fournisseur, signature, table, sizeof table);
    if (taille >= 56 && taille <= sizeof table) {
        DWORD longueur = *(DWORD *)(table + 52);
        const char *cle = (const char *)table + 56;
        if (longueur <= taille - 56 && cle_valide(cle, longueur)) {
            char fin[] = "BITS : licence Windows du BIOS presente (cle *****-...-XXXXX).\r\n";
            /* « XXXXX).\r\n » et le zéro final : 10 octets avant la fin. */
            for (int i = 0; i < 5; i++) fin[sizeof fin - 10 + i] = cle[24 + i];
            ecrire(fin);
            if (ecrire_cle(cle) != 0) {
                ecrire("BITS : ECHEC, cle non ecrite dans le fichier de reponses.\r\n");
                ExitProcess(2);
            }
            ExitProcess(0);
        }
    }
    ecrire("BITS : aucune licence Windows dans le BIOS de ce poste.\r\n");
    ExitProcess(1);
}
