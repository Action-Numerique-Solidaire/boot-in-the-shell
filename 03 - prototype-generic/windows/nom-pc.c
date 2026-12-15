/*
 * nom-pc.exe : nom du PC d'après le numéro de série du firmware.
 *
 * Lancé par les install.bat automatiques dans WinPE, avant le programme
 * d'installation. Le fichier de réponses (windows-autounattend.sh) porte
 * <ComputerName><préfixe>-%BITS_SERIE%</ComputerName> ; le marqueur est
 * remplacé par le numéro de série de la table SMBIOS (type 1, celui de
 * Win32_BIOS.SerialNumber : numéro Lenovo, Service Tag Dell…), lettres et
 * chiffres seulement, en majuscules, tronqué par la gauche pour que le nom
 * tienne en 15 caractères. Numéro absent ou générique (« To Be Filled By
 * O.E.M. », « Default string », 0000…) : ComputerName vaut *, Windows tire
 * un nom aléatoire.
 *
 * Le nom est écrit dans le fichier de réponses, et non posé dans le registre
 * au passage specialize : sans ComputerName explicite, le premier démarrage
 * (OOBE) tire son propre nom après specialize et remplace le nôtre
 * (DESKTOP-…, puis UTILISA-… avec ComputerName à *, postes réels du 15/12).
 *
 * Code de sortie : 0 fichier écrit (nom ou *) ; 2 fichier de réponses
 * illisible, sans marqueur, ou non écrit.
 *
 * Construit par packaging/build-deb.sh :
 *   x86_64-w64-mingw32-gcc -Os -s -nostdlib -e entree -o nom-pc.exe nom-pc.c -lkernel32
 */
#include <windows.h>

/* Même valeur dans windows-autounattend.sh. */
static const char MARQUEUR[] = "%BITS_SERIE%";
static const char BALISE[] = "<ComputerName>";

static void ecrire(const char *texte)
{
    DWORD n = 0, l = 0;
    while (texte[l]) l++;
    WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), texte, l, &n, NULL);
}

static int commence_par(const char *s, const char *p)
{
    while (*p) if (*s++ != *p++) return 0;
    return 1;
}

/* Numéro de série nettoyé dans serie (33 octets), sa longueur ; 0 si
 * inutilisable. */
static int lire_serie(char *serie)
{
    static BYTE smbios[1 << 16];
    const DWORD fournisseur = 0x52534D42;  /* 'RSMB' */
    UINT taille = GetSystemFirmwareTable(fournisseur, 0, smbios, sizeof smbios);
    if (taille < 8 || taille > sizeof smbios) return 0;
    /* RawSMBIOSData : 4 octets de version, longueur (4 octets), structures. */
    DWORD longueur = *(DWORD *)(smbios + 4);
    BYTE *p = smbios + 8, *fin = smbios + 8 + longueur;
    if (fin > smbios + taille) fin = smbios + taille;
    while (p + 4 <= fin) {
        BYTE type = p[0], lg = p[1];
        if (lg < 4 || p + lg > fin) return 0;
        /* Chaînes après la partie formatée, terminées par deux zéros. */
        BYTE *chaines = p + lg, *q = chaines;
        while (q + 1 < fin && (q[0] || q[1])) q++;
        if (type == 1 && lg >= 8 && p[7]) {
            const char *s = (const char *)chaines;
            for (BYTE k = 1; k < p[7] && (BYTE *)s < q; k++) while (*s++) ;
            if ((BYTE *)s >= q + 1) return 0;
            int n = 0;
            for (; *s && n < 32; s++) {
                char c = *s;
                if (c >= 'a' && c <= 'z') c -= 32;
                if ((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')) serie[n++] = c;
            }
            serie[n] = 0;
            if (n < 3) return 0;
            static const char *generiques[] = {
                "1234567890", "DEFAULT", "TOBEFILLED", "SYSTEMSERIAL", "NONE",
                "NOTAPPLICABLE", "NOTSPECIFIED", "CHASSISSERIAL", "OEM", 0
            };
            for (int g = 0; generiques[g]; g++) if (commence_par(serie, generiques[g])) return 0;
            for (int i = 0; i < n; i++) if (serie[i] != '0') return n;
            return 0;
        }
        if (type == 127) return 0;
        p = q + 2;
    }
    return 0;
}

void entree(void)
{
    static BYTE contenu[1 << 16], resultat[(1 << 16) + 64];
    char chemin[MAX_PATH], serie[33];
    UINT l = GetSystemDirectoryA(chemin, MAX_PATH - 20);
    if (l == 0 || l >= MAX_PATH - 20) ExitProcess(2);
    const char *nom = "\\autounattend.xml";
    for (int i = 0; nom[i]; i++) chemin[l++] = nom[i];
    chemin[l] = 0;

    HANDLE f = CreateFileA(chemin, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, 0, NULL);
    DWORD taille = 0, n = 0;
    if (f == INVALID_HANDLE_VALUE || !ReadFile(f, contenu, sizeof contenu, &taille, NULL) || taille >= sizeof contenu) {
        ecrire("BITS : ECHEC, fichier de reponses illisible.\r\n");
        ExitProcess(2);
    }
    contenu[taille] = 0;

    /* <ComputerName>préfixe-%BITS_SERIE%</ComputerName> */
    BYTE *debut = 0, *marque = 0;
    for (BYTE *p = contenu; *p; p++) {
        if (commence_par((char *)p, BALISE)) debut = p + sizeof BALISE - 1;
        if (debut && commence_par((char *)p, MARQUEUR)) { marque = p; break; }
    }
    if (!marque || marque - debut > 7) {
        ecrire("BITS : ECHEC, pas de marqueur de nom dans le fichier de reponses.\r\n");
        ExitProcess(2);
    }

    DWORD r = 0;
    for (BYTE *p = contenu; p < debut; p++) resultat[r++] = *p;
    int ls = lire_serie(serie);
    if (ls) {
        int prefixe = (int)(marque - debut);
        const char *s = serie + (ls > 15 - prefixe ? ls - (15 - prefixe) : 0);
        char message[64] = "BITS : nom du PC ";
        int m = 17;
        for (BYTE *p = debut; p < marque; p++) message[m++] = resultat[r++] = *p;
        while (*s) message[m++] = resultat[r++] = *s++;
        message[m++] = '.'; message[m++] = '\r'; message[m++] = '\n'; message[m] = 0;
        ecrire(message);
    } else {
        resultat[r++] = '*';
        ecrire("BITS : pas de numero de serie utilisable, nom tire par Windows.\r\n");
    }
    for (BYTE *p = marque + sizeof MARQUEUR - 1; p < contenu + taille; p++) resultat[r++] = *p;

    SetFilePointer(f, 0, NULL, FILE_BEGIN);
    int ok = WriteFile(f, resultat, r, &n, NULL) && n == r && SetEndOfFile(f);
    CloseHandle(f);
    if (!ok) {
        ecrire("BITS : ECHEC, nom non ecrit dans le fichier de reponses.\r\n");
        ExitProcess(2);
    }
    ExitProcess(0);
}
