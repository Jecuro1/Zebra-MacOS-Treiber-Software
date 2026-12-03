/*
 * lw_job.h – Druckauftragsformat für ZPL II, EPL2 und CPCL (ARCHITECTURE.md §8).
 *
 * Byte-identisch zu `JobEncoder` (LabelWerkImaging). Ablauf:
 *
 *   lw_job_init → lw_job_begin → lw_job_add_page (je Seite) → lw_job_finish → lw_job_free
 *
 * Seiten werden einzeln verarbeitet und sofort kodiert; der Speicherbedarf bleibt unabhängig
 * von der Seitenzahl auf eine Seite begrenzt:
 *
 *   - Vorverarbeitung je Seite (§8): (0) wirksame Drehung 90°/270° → Bitmap im Uhrzeigersinn
 *     drehen (alle Sprachen), (1) rechts abschneiden auf max_print_width – Seiten ohne Fläche
 *     (Breite oder Höhe 0) werden danach mit einer Warnung übersprungen –, (1b) stop_at_last
 *     und Endlosmaterial → Höhe = letzte schwarze Zeile + 1 + stop_offset (mindestens 1, weiße
 *     Zeilen werden bei Bedarf angehängt), (2) negative → invertieren, (3) skip_blank und leer
 *     → überspringen, (4) nur EPL/CPCL: mirror → spiegeln, (5) wirksame Drehung 180°: ZPL ^POI,
 *     EPL ZB, CPCL Bitmap drehen.
 *   - RTC (^ST): im Auftragskopf, dazu vor Etikett k (0-basiert, Sortierwiederholungen zählen
 *     mit) bei EVERY_LABEL für k > 0 bzw. bei EVERY_MINUTE, wenn seit dem letzten ^ST ≥ 60 s
 *     vergangen sind. Uhr: fixed_clock ? fixed_time (Kopf) bzw. fixed_time + k·time_step
 *     (Etikett k) : time(NULL); Ortszeit über localtime_r.
 *   - Eigene Steuerzeichen (control_printer): ^ ~ , werden in allen selbst erzeugten Befehlen
 *     in einem Durchgang durch format_prefix/control_prefix/delimiter ersetzt – nicht in
 *     Grafikdaten, der SGD-Zeile und Rohbefehlen.
 *   - Kopien: collate == false oder nur eine Seite → je Seite Menge `copies`.
 *     collate == true und > 1 Seite → gesamte Seitenfolge `copies`-mal, je Menge 1.
 *     Da die Seitenzahl erst am Ende feststeht, wird im Sortiermodus die erste Seite
 *     zurückgehalten, bis eine zweite folgt; ab dann werden alle kodierten Seiten zusätzlich in
 *     eine Zwischendatei geschrieben und am Ende `copies − 1`-mal wiederholt.
 *   - Pausieren/Schneiden alle N (nur ZPL, §8): gezählt wird über den ganzen Auftrag. Ein Etikett
 *     mit Menge q wird in Formate geteilt (lw_zpl_groups), damit der Drucker genau nach jedem
 *     N-ten Etikett des Auftrags pausiert bzw. schneidet – nicht nach dem letzten Etikett des
 *     Auftrags (Pause) bzw. immer nach dem letzten (Schnitt). Ob ein Etikett das letzte ist, steht
 *     erst beim nächsten Etikett bzw. in lw_job_finish fest: Hängt die Ausgabe davon ab, wird der
 *     Schluss des letzten Formats (^PQ … ^XZ) bis dahin zurückgehalten.
 */

#ifndef LW_JOB_H
#define LW_JOB_H

#include <stdbool.h>
#include <stdio.h>

#include "lw_bitmap.h"
#include "lw_options.h"
#include "lw_util.h"

/** Höchstmenge je Etikett (^PQ erlaubt bis 99 999 999). */
#define LW_MAX_QUANTITY 99999999

/** Standardlücke in Punkten (EPL `Q`), falls *lwDefaultGapDots fehlt. */
#define LW_DEFAULT_GAP_DOTS 24

typedef struct lw_job_config {
    /** Aufgelöste Einstellungen (werden kopiert und begrenzt; Befehlstexte werden nur
     *  referenziert und müssen bis lw_job_free gültig bleiben). */
    const lw_settings *settings;
    /** Auflösung in dpi (HWResolution); CPCL-Kopfzeile: 203 → 200, sonst dpi. */
    int resolution_dpi;
    /** Maximale Druckbreite in Punkten (≤ 0 = keine Begrenzung). */
    int max_print_width;
    /** Lücke bzw. Markenhöhe in Punkten für EPL `Q` (< 0 = LW_DEFAULT_GAP_DOTS). */
    int gap_dots;
    /** Kopien (Werte < 1 gelten als 1, > LW_MAX_QUANTITY werden begrenzt). */
    int copies;
    /** Sortieren (ganze Seitenfolge wiederholen). */
    bool collate;
    /** Uhr für ^ST: false → Systemzeit; true → fixed_time + k · time_step (Sekunden seit 1970). */
    bool fixed_clock;
    long long fixed_time;
    long long time_step;
} lw_job_config;

typedef struct lw_job_hooks {
    /** Wird nach jedem ausgegebenen Etikett aufgerufen (z. B. für "PAGE: n m"). */
    void (*label_emitted)(void *ctx, int page_number, int quantity);
    /** Öffnet eine leere Zwischendatei (lesen + schreiben). NULL → tmpfile(). */
    FILE *(*open_spool)(void *ctx);
    /** Liefert true, sobald der Auftrag abgebrochen wurde (beendet Sortierwiederholungen). */
    bool (*is_canceled)(void *ctx);
    void *ctx;
    const lw_logger *log;
    /** Wartet nach ~JA (cancel_before) `ms` Millisekunden; NULL = nicht warten. Die Ausgabe ist
     *  vorher geleert. */
    void (*wait_ms)(void *ctx, int ms);
} lw_job_hooks;

/** Kodierte Seite: CPCL braucht Höhe und Auflösung für die Kopfzeile; der Rest steckt in `body`. */
typedef struct lw_page_record {
    int page_number;
    int height;
    int resolution_dpi;
    lw_buf body;
} lw_page_record;

typedef struct lw_job {
    lw_settings s;              /* begrenzte Kopie (Befehlstexte referenziert) */
    int resolution_dpi;         /* für folgende Seiten; darf je Seite angepasst werden */
    int max_print_width;
    int gap_dots;
    int quantity;               /* begrenzte Kopienzahl */
    bool fixed_clock;
    long long fixed_time;
    long long time_step;
    long long last_st_time;     /* Zeitpunkt des letzten ^ST */
    bool collate_mode;          /* collate && quantity > 1 */
    lw_sink *out;
    lw_job_hooks hooks;

    bool begun;
    bool finished;
    bool have_pending;          /* Sortiermodus: erste Seite zurückgehalten */
    lw_page_record pending;
    lw_page_record current;
    FILE *spool;
    int spooled_pages;

    long labels_emitted;        /* ausgegebene Etiketten (für ^JUS beim ersten) */
    long long labels_printed;   /* Summe der Mengen (Pausieren/Schneiden alle N, auftragsweit) */
    bool tail_pending;          /* Formatschluss (^PQ … ^XZ) zurückgehalten, bis feststeht, ob
                                   noch ein Etikett folgt (Pausieren/Schneiden alle N) */
    int tail_quantity;
    bool tail_first;            /* zurückgehaltener Schluss gehört zum ersten Format (^JUS) */
    long pages_accepted;        /* kodierte (nicht übersprungene) Seiten */
    long pages_skipped_blank;
    long pages_skipped_empty;
} lw_job;

/** Initialisiert den Auftrag. Liefert false bei ungültiger Konfiguration. */
bool lw_job_init(lw_job *job, const lw_job_config *config, lw_sink *out, const lw_job_hooks *hooks);

/** Schreibt den Auftragskopf (ZPL: ~JA, Startbefehle, ~SD, ~TA, ~JS, ~JC, SGD media.printmode,
 *  ^MF, ^ST; EPL: ~JA, Startbefehle). ~JA steht zuerst, weil es die Daten vor sich im
 *  Eingangspuffer löscht. Nach ~JA wird die Ausgabe geleert und hooks.wait_ms aufgerufen. */
bool lw_job_begin(lw_job *job);

/**
 * Verarbeitet eine gerasterte Seite (1 = schwarz). Die Bitmap wird dabei verändert
 * (abgeschnitten, invertiert, gespiegelt, gedreht). Liefert false bei Fehlern (Ausgabe,
 * Speicher, zlib); eine Meldung wurde dann bereits ausgegeben.
 */
bool lw_job_add_page(lw_job *job, lw_bitmap *page, int page_number);

/**
 * Schließt den Auftrag ab: zurückgehaltene Seite ausgeben, Sortierwiederholungen schreiben,
 * Endbefehle anhängen, Ausgabe leeren. Mit `canceled` werden keine Wiederholungen mehr
 * geschrieben und eine zurückgehaltene Seite nur einmal ausgegeben.
 *
 * Wurde der Auftragskopf noch nicht geschrieben (kein lw_job_begin, keine Seite), gilt:
 *   - ohne Abbruch: Kopf und Endbefehle werden geschrieben (Auftrag ohne Etiketten);
 *   - mit `canceled`: es wird gar nichts geschrieben – insbesondere kein `~JC`, das sonst eine
 *     Kalibrierung mit Etikettenvorschub auslösen würde, und keine Endbefehle ohne Kopf.
 */
bool lw_job_finish(lw_job *job, bool canceled);

void lw_job_free(lw_job *job);

/* Bausteine (öffentlich für Tests) ---------------------------------------------------------- */

/** CPCL-Auflösungswert für "! 0 {res} {res} …": 203 → 200, sonst dpi (≤ 0 → 200). */
int lw_cpcl_resolution(int dpi);

/** Kodiert den Rumpf eines Etiketts (ohne Menge) für die Sprache des Auftrags. */
bool lw_job_encode_body(lw_job *job, const lw_bitmap *page, lw_buf *body);

/** Gibt ein Etikett mit Menge `quantity` aus. */
bool lw_job_emit_label(lw_job *job, const lw_page_record *record, int quantity);

/** Abschluss eines ZPL-Formats beim Pausieren/Schneiden alle N (§8). */
typedef enum lw_zpl_group_end {
    LW_GROUP_PLAIN = 0,     /* ^PQn                                   */
    LW_GROUP_PAUSE,         /* ^PQn,g,0,N – pausiert nach je g Etiketten (und am Formatende) */
    LW_GROUP_CUT,           /* ^PQn,g,0,Y – schneidet nach je g Etiketten (und am Formatende) */
    LW_GROUP_CUT_HELD,      /* ^PQn,n,0,Y + ^XB – kein Schnitt am Formatende */
    LW_GROUP_DEFERRED       /* hängt davon ab, ob danach noch ein Etikett folgt (s. o.) */
} lw_zpl_group_end;

typedef struct lw_zpl_group {
    int quantity;
    int group;              /* g in ^PQn,g,0,… */
    lw_zpl_group_end end;
} lw_zpl_group;

/**
 * Teilt ein Etikett mit Menge `quantity` (> 0), vor dem im Auftrag schon `printed` Etiketten
 * liegen, für Pausieren (`pause` = true) bzw. Schneiden alle `every` (> 0) Etiketten in höchstens
 * drei Formate (§8): bis zur nächsten Grenze, volle Gruppen, Rest. Beim Pausieren steht eine
 * letzte volle Gruppe allein (ihre Pause entfällt, falls sie den Auftrag beendet). Liefert die
 * Zahl der Formate (1…3) in `out`; nur das letzte kann LW_GROUP_DEFERRED sein.
 */
int lw_zpl_groups(long long printed, int quantity, int every, bool pause, lw_zpl_group out[3]);

#endif /* LW_JOB_H */
