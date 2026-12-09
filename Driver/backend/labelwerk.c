/*
 * labelwerk.c – CUPS-Backend „labelwerk“ für Zebra-Netzwerkdrucker (ARCHITECTURE.md §10
 * „Backend labelwerk“).
 *
 * Geräte-URI: labelwerk://host[:port][?mode=stream][&reprint=N][&lookahead=0] (Port ohne Angabe 9100,
 * IPv6 in [ ]).
 *
 * Anders als das CUPS-Backend `socket`, für das ein Auftrag erledigt ist, sobald die Daten beim
 * Drucker sind, schickt dieses Backend einen ZPL-Auftrag Etikett für Etikett:
 *
 *   1. Verbinden (TCP), ~HS abfragen (antwortet der Drucker nicht: wie `socket` am Stück senden).
 *   2. Auftragskopf (alles vor dem ersten ^XA) senden. Beginnt er mit ~JA („Aufträge vor dem
 *      Drucken abbrechen“), folgt nach der ~JA-Zeile die Pause lwCancelDelay wie im Filter – ~JA
 *      löscht die Daten vor sich im Empfangspuffer.
 *   3. Vor dem ersten druckenden Format, sobald der Drucker bereit ist: ^XA^JZY^XZ (der Drucker
 *      druckt das Etikett, bei dem ein Fehler auftrat, danach erneut) und der Neustart-Merker
 *      R:LWJOB.GRF (~DG, 1 Byte im RAM, verschwindet beim Aus- und Einschalten); ^HW prüft einmal,
 *      ob der Drucker ihn meldet.
 *   4. Je druckendes Format ^XA…^XZ mit Vorauslauf (LWB_LOOKAHEAD = 2): Das erste geht hinaus, wenn
 *      der Drucker leer und bereit ist; jedes weitere, sobald ~HS meldet, dass das vorige druckt und
 *      nichts im Empfangspuffer wartet (Formate im Puffer 0, Restetiketten > 0, kein Fehler, keine
 *      Pause). So liegen höchstens zwei druckende Formate im Drucker – eines druckt, eines wartet –,
 *      und der Puffer ist zwischen den Etiketten nie leer: Der Drucker druckt durch und schiebt im
 *      Abreißmodus nur am Auftragsende an die Abreißkante (mit „Rückzug: Standard“ also ein Rückzug
 *      je Auftrag statt je Etikett, wie mit dem Windows-Treiber). Fertige Formate zählt
 *      lwb_flights_apply aus ~HS. Rohdaten und nicht druckende Formate zwischen zwei druckenden gehen
 *      mit dem folgenden hinaus. Der Auftrag bleibt in der macOS-Warteschlange, bis das letzte
 *      Etikett gedruckt ist. Das erste Etikett geht los, sobald es vom Filter vollständig da ist;
 *      während des Wartens liest das Backend weiter (Gesamtzahl „Etikett 3 von 50“, sobald das
 *      Auftragsende gelesen ist). URI-Option lookahead=0: wie früher immer nur ein Format im Drucker;
 *      ebenso für den Rest des Auftrags, wenn der Drucker zwei wartend gesendete Formate nie im Puffer
 *      zeigte, bevor er überhaupt eines dort zeigte (check_waiting_counted; hat er einmal ein wartendes
 *      Format im Puffer gezeigt, während ein anderes druckte – waiting_counted –, nie). Ob das ältere von
 *      zwei Formaten fertig ist, entscheidet nur ein direkter Beleg (ein größerer Rest bzw. das jüngere im
 *      Puffer gesehen und jetzt mit seiner vollen Menge als Rest, mindestens queued_rest); sonst bleibt
 *      offen, welches der beiden druckt (lwb_flights_open_pair): kein drittes
 *      Format, Nachdruck (Punkt 9) und Neustart (Punkt 6) rechnen mit beidem. Eine verspätete ~HS-Antwort
 *      bzw. ein Drucker, der ein empfangenes Format erst nach einer Weile verbucht, kostet so höchstens
 *      einen Vorschub, nie Etiketten.
 *   5. Papier leer, Farbband leer (nur Thermotransfer), Druckkopf offen, Pause: CUPS erfährt es
 *      über „STATE: +media-empty-error“ usw. und eine deutsche INFO-Meldung; das Backend fragt alle
 *      2 s nach und setzt fort, sobald der Fehler behoben ist (der Drucker wiederholt das
 *      unterbrochene Etikett wegen ^JZY selbst). Bleibt der Drucker nach einem solchen Fehler
 *      angehalten (viele Modelle nach dem Einlegen), setzt ~PS ihn fort; eine Pause ohne
 *      vorherigen Fehler bleibt dem Benutzer überlassen.
 *   6. Verbindungsabbruch: neu verbinden (1 s, 2 s, 4 s … höchstens 30 s, unbegrenzt oft). Ob der
 *      Drucker dabei neu gestartet wurde, entscheidet sein Zustand, nicht eine Vermutung: Daten im
 *      Puffer → behalten; Antwort nur mit den gespeicherten Steuerzeichen → neu gestartet; sonst
 *      (sobald er bereit ist) der Neustart-Merker per ^HW. Behalten: nichts erneut senden – was er
 *      inzwischen gedruckt hat, zählt. Neu gestartet: Auftragskopf, ^JZY, Merker, dann das Format, das
 *      druckte, mit den zuletzt gemeldeten Restetiketten und das wartende ganz (auch ohne vorherigen
 *      Fehler; was davon schon gedruckt war, zählt). War zuletzt offen, ob noch das ältere oder schon
 *      das jüngere druckte: nur, was in beiden Fällen fehlt (Rest des jüngeren), dazu eine WARNING mit
 *      seiner Menge – nie doppelt. Zeigt beim Behalten keine Antwort, dass das zuletzt
 *      vollständig gesendete Format ankam (es kann mit der Verbindung verloren sein): WARNING wie unten.
 *      Meldet der Drucker den Merker nicht: nichts automatisch wiederholen, WARNING mit der Zahl
 *      der möglicherweise fehlenden Etiketten. Beim Senden abgebrochen: ein Teilformat verwirft
 *      ~JX, dann geht das Format erneut hinaus; liegt es vollständig im Drucker, nicht.
 *   7. Downloads (~DG, ~DY …) und Binärdaten: ab dort am Stück, ohne ~HS dazwischen.
 *   8. Abbrechen (SIGTERM): ~JA leert den Druckerpuffer, dann Ende.
 *   9. Nachdruck nach Etiketten- bzw. Farbbandende (Auftragsoption lwReprintAfterError=N – so kommt
 *      der Warteschlangen-Standard lwReprintAfterError-default=N an, den App und lwctl setzen –,
 *      ersatzweise URI-Option reprint=N; ohne bzw. mit ungültiger Angabe 1, 0 = keiner, höchstens 99):
 *      Meldet der Drucker „Papier leer“ oder
 *      „Farbband leer“ (auch ein Fehler, der von selbst verschwindet, etwa ein Klebestreifen),
 *      merkt sich das Backend die letzten N vor dem Fehler fertig gedruckten Etiketten – das
 *      unterbrochene wiederholt der Drucker wegen ^JZY ohnehin. Ist offen, welches Format druckte,
 *      nur die Etiketten, die in beiden Fällen dazugehören (lwb_reprint_certain), mit WARNING. Das
 *      Format, das beim Fehler schon im
 *      Puffer wartet (Vorauslauf), bleibt dort und druckt nach dem Beheben – es wird nicht erneut
 *      gesendet. Danach (sobald alle Etiketten bis zum Fehler fertig sind und wieder Platz ist)
 *      sendet das Backend die N Etiketten erneut (ihre Formate, ^PQ = Anzahl, in ursprünglicher
 *      Reihenfolge) und erst danach weitere Formate des Auftrags; ebenso, wenn die Rolle genau mit dem
 *      letzten Etikett endet. Nie nach einem Abbruch, nie nach „Druckkopf offen“ oder einer Pause allein, nur
 *      einmal je Fehler. Fortlaufende Felder (^SN/^SF) drucken dabei denselben Wert erneut.
 *  10. Druckjournal (lwb_journal.h): Auftrag und Beschreibung nach /Users/Shared/LabelWerk/Journal
 *      (LW_JOURNAL_DIR), für „Nachdrucken“ in der App; Fehler dabei beenden den Auftrag nie.
 *
 * Am Stück gesendet (EPL/CPCL, lwResumeOnError=False, ?mode=stream, Drucker ohne ~HS, Rest nach
 * einem Download) gilt wie bei `socket`: Bricht die Verbindung ab, nachdem Auftragsdaten gesendet
 * wurden, endet der Auftrag mit einem Fehler statt alles erneut (doppelt) zu senden.
 *
 * Rechte: root:wheel 0755 – CUPS startet Backends, die für „andere“ ausführbar sind, als
 * unprivilegierter Benutzer (lp/_lp); 0700 hieße Ausführung als root, die dieses Backend nicht
 * braucht (nur TCP zum Drucker).
 *
 * Umgebung nur für Tests: LW_BACKEND_POLL_MS, LW_BACKEND_LOOKAHEAD_POLL_MS (Abfrage, solange Formate im
 * Drucker sind; ohne Angabe 100 ms bzw. LW_BACKEND_POLL_MS, falls kleiner), LW_BACKEND_IDLE_CONFIRM_MS
 * (Abstand der zwei „leer“-Antworten für ein nie begonnenes Format, ohne Angabe 200 ms),
 * LW_BACKEND_ERROR_POLL_MS, LW_BACKEND_REPLY_TIMEOUT_MS,
 * LW_BACKEND_STALL_MS, LW_BACKEND_RECONNECT_MS, LW_BACKEND_RECONNECT_MAX_MS,
 * LW_BACKEND_RECONNECT_LIMIT, LW_BACKEND_CONNECT_TIMEOUT_MS, LW_BACKEND_CANCEL_DELAY_MS (Pause nach
 * ~JX bzw. dem ~JA beim Abbruch), LW_BACKEND_SNDBUF (Sendepuffer des Sockets in Byte). LW_JOURNAL_DIR
 * (Ordner des Druckjournals; leer = kein Journal) gilt auch außerhalb von Tests – ohne Angabe unter
 * macOS /Users/Shared/LabelWerk/Journal, sonst kein Journal.
 *
 * Copyright (c) LabelWerk-Projekt. Zebra ist eine Marke der Zebra Technologies Corp.
 */

#if !defined(__APPLE__) && !defined(_DEFAULT_SOURCE)
#  define _DEFAULT_SOURCE 1
#endif

#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#include "lw_cups.h"
#include "lw_options.h"
#include "lw_util.h"
#include "lwb_core.h"
#include "lwb_journal.h"

/* CUPS-Exitcodes (cups/backend.h), hier fest, damit der Kern ohne Backend-Header auskommt. */
enum {
    BACKEND_OK = 0,
    BACKEND_FAILED = 1,
    BACKEND_RETRY = 6
};

/* Höchstmenge der Eingabe, die im Speicher vorausgelesen wird (Gesamtzahl der Etiketten). */
#define READ_AHEAD_LIMIT (64u * 1024u * 1024u)
/* Auftragskopf, der nach einem Neustart des Druckers erneut gesendet wird (höchstens). */
#define PROLOGUE_LIMIT (256u * 1024u)

static volatile sig_atomic_t g_cancel = 0;

static void on_sigterm(int sig)
{
    (void)sig;
    g_cancel = 1;
}

/* ------------------------------------------------------------------------------------------ */
/* Meldungen an CUPS                                                                          */
/* ------------------------------------------------------------------------------------------ */

static void message(const char *prefix, const char *fmt, ...) LW_PRINTF(2, 3);

static void message(const char *prefix, const char *fmt, ...)
{
    char text[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(text, sizeof(text), fmt, ap);
    va_end(ap);
    for (char *p = text; *p != '\0'; p++) {
        if (*p == '\n' || *p == '\r')
            *p = ' ';
    }
    fprintf(stderr, "%s: %s\n", prefix, text);
    fflush(stderr);
}

/* ------------------------------------------------------------------------------------------ */
/* Zeit                                                                                       */
/* ------------------------------------------------------------------------------------------ */

static long long now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* Wartet `ms` Millisekunden; endet früher bei einem Abbruch. */
static void sleep_ms(long ms)
{
    long long until = now_ms() + ms;
    while (!g_cancel) {
        long long left = until - now_ms();
        if (left <= 0)
            break;
        struct timespec ts = { (time_t)(left / 1000), (long)(left % 1000) * 1000000L };
        nanosleep(&ts, NULL);
    }
}

static long env_ms(const char *name, long fallback, long minimum)
{
    const char *text = getenv(name);
    if (text == NULL || text[0] == '\0')
        return fallback;
    char *end = NULL;
    long v = strtol(text, &end, 10);
    if (end == text || *end != '\0' || v < minimum)
        return fallback;
    return v;
}

/* ------------------------------------------------------------------------------------------ */
/* Eingabe                                                                                    */
/* ------------------------------------------------------------------------------------------ */

typedef struct input {
    int fd;
    lw_buf data;
    size_t pos;
    bool eof;
    bool failed;      /* Lesefehler beim Vorauslesen (pump_input) */
} input;

/* Eingabe des Auftrags; pump_input liest während des Wartens auf den Drucker weiter. */
static input *g_input = NULL;

/* Liest weitere Daten (blockierend). 0 = gelesen bzw. Ende, -1 = Fehler, -2 = Abbruch. */
static int read_more(input *in)
{
    if (in->pos > 0 && in->pos >= in->data.len / 2) {
        memmove(in->data.data, in->data.data + in->pos, in->data.len - in->pos);
        in->data.len -= in->pos;
        in->pos = 0;
    }
    uint8_t chunk[65536];
    for (;;) {
        if (g_cancel)
            return -2;
        ssize_t got = read(in->fd, chunk, sizeof(chunk));
        if (got < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (got == 0) {
            in->eof = true;
            return 0;
        }
        lw_buf_append(&in->data, chunk, (size_t)got);
        return in->data.failed ? -1 : 0;
    }
}

/*
 * Liest, was der Filter schon geliefert hat, ohne zu warten (höchstens READ_AHEAD_LIMIT im
 * Speicher). So kennt das Backend früh das Auftragsende (Gesamtzahl der Etiketten), und der Filter
 * rendert weiter, während der Drucker druckt. Darf Daten im Puffer verschieben: Aufrufer halten
 * keine Zeiger in den Eingabepuffer über diesen Aufruf hinweg.
 */
static void pump_input(void)
{
    input *in = g_input;
    if (in == NULL)
        return;
    while (!in->eof && !in->failed && !g_cancel && in->data.len - in->pos < READ_AHEAD_LIMIT) {
        struct pollfd pfd = { in->fd, POLLIN, 0 };
        if (poll(&pfd, 1, 0) <= 0 || (pfd.revents & (POLLIN | POLLHUP | POLLERR)) == 0)
            return;
        if (read_more(in) == -1)
            in->failed = true;
    }
}

/* ------------------------------------------------------------------------------------------ */
/* Auftrag                                                                                    */
/* ------------------------------------------------------------------------------------------ */

typedef struct timing {
    long poll;            /* Abfrage beim Warten auf einen leeren Drucker */
    long lookahead_poll;  /* Abfrage, solange Formate im Drucker sind (Vorauslauf: nächstes rechtzeitig) */
    long error_poll;      /* Abfrage im Fehlerzustand (2 s) */
    long idle_confirm;    /* „leer“ so lange bestätigt, bis ein nie begonnenes Format als fertig gilt */
    long reply_timeout;   /* Wartezeit auf eine ~HS- bzw. ^HW-Antwort */
    long stall;           /* so lange ohne Antwort → Verbindung gilt als verloren */
    long reconnect;       /* erste Wartezeit vor einem neuen Verbindungsversuch */
    long reconnect_max;
    long reconnect_limit; /* 0 = unbegrenzt */
    long connect_timeout;
    long cancel_delay;    /* Wartezeit nach ~JX vor dem erneuten Senden */
    long ja_delay;        /* Wartezeit nach ~JA am Auftragsanfang (lwCancelDelay) */
} timing;

/*
 * Neustart-Merker: eine 1-Byte-Grafik im RAM-Laufwerk R:, das der Drucker beim Ausschalten bzw.
 * Neustart verliert. Fehlt sie nach einem Verbindungsabbruch, hat der Drucker seinen Puffer verloren.
 */
#define MARKER_NAME "R:LWJOB.GRF"

/* Gemerkte Formate für den Nachdruck: höchstens so viele Byte (älteste fallen zuerst weg). */
#define HISTORY_BYTE_LIMIT (32u * 1024u * 1024u)
/* Wartende Nachdrucke (je Fehler einer). */
#define REPRINT_QUEUE 4

/* Fertig gedruckte Etiketten eines Formats (für den Nachdruck). */
typedef struct history_entry {
    lw_buf data;
    lwb_prefixes start;
    lwb_prefixes after;
    lwb_label_run run;      /* Etiketten run.first … run.first+run.count−1 des Auftrags */
} history_entry;

/* Art des Fehlers, nach dem nachgedruckt wird. */
enum { REPRINT_MEDIA = 0, REPRINT_RIBBON = 1 };

/* Nachdruck nach einem Fehler: die `count` Etiketten vor Etikett `anchor` (0-basiert, exklusiv). */
typedef struct reprint_request {
    long anchor;
    long count;
    int kind;
} reprint_request;

/*
 * Druckendes Format im Drucker (bzw. nach einem Neustart erneut zu senden). `data` ist das Format wie im
 * Auftrag; gesendet wird es mit `pq` (rewrite) – Nachdruck ohne Pause, nach einem Neustart der Rest bis
 * zur nächsten Pause-/Schnittgrenze –, sonst unverändert.
 */
typedef struct flight {
    lw_buf data;
    lwb_prefixes start;            /* Steuerzeichen am Formatanfang */
    lwb_prefixes after;            /* am Formatende */
    lwb_pq pq;
    bool rewrite;
    bool reprint;                  /* Nachdruck (zählt getrennt) */
    bool written;                  /* vollständig an den Drucker übergeben */
    bool behind;                   /* gesendet, während ein anderes druckendes Format im Drucker war */
    lwb_flight_state st;           /* Menge, Rest, begonnen … (lwb_flights_apply) */
} flight;

typedef struct job {
    char host[512];
    int port;
    int fd;
    bool paced;
    timing t;
    lw_buf rx;

    lwb_prefixes start_prefixes;   /* Steuerzeichen am Auftragsanfang */
    /* Steuerzeichen, die der Drucker gerade hat (für ~HS, ~JA): immer die am Ende der zuletzt
     * vollständig gesendeten Daten. */
    lwb_prefixes prefixes;

    lw_buf prologue;               /* Rohdaten vor dem ersten Format (für einen Neustart) */
    lwb_prefixes prologue_prefixes;/* Steuerzeichen am Ende des Auftragskopfs */
    bool prologue_closed;

    /* ^JZY und Neustart-Merker gesendet (vor dem ersten druckenden Format). */
    bool session_armed;
    bool marker_checked;
    bool marker_ok;                /* der Drucker meldet den Merker per ^HW */

    /* Nächstes Format (Kopie aus der Eingabe, solange auf den Drucker gewartet wird). */
    lw_buf next;

    /* Druckende Formate im Drucker (Vorauslauf, höchstens LWB_LOOKAHEAD; ältestes zuerst): gesendet,
     * aber noch nicht vollständig gedruckt. flights[0] druckt, flights[1] wartet im Empfangspuffer. */
    flight flights[LWB_LOOKAHEAD];
    size_t flight_count;
    /* Nach einem Neustart des Druckers erneut zu senden (in dieser Reihenfolge, vor allem anderen). */
    flight *resend;
    size_t resend_count;
    size_t resend_capacity;
    /* Rohdaten und nicht druckende Formate nach dem ersten druckenden Format: gehen zusammen mit dem
     * nächsten druckenden Format hinaus (bzw. am Auftragsende), damit sie nicht zwischen den Formaten
     * im Drucker liegen und „Formate im Puffer“ verfälschen. */
    lw_buf held;
    lwb_prefixes held_start;
    lwb_prefixes held_after;
    /* In `held` liegt ein nicht druckendes Format (^XA…^XZ, z. B. ^ST): Es kann selbst unter „Formate im
     * Puffer“ zählen – das nächste druckende Format belegt dann nicht, dass der Drucker wartende zählt
     * (with_settings). Zeilenenden oder ~-Befehle allein zählen nicht (wie containsOtherFormats der App). */
    bool held_formats;
    bool printing_sent;           /* ein druckendes Format ist gesendet */
    bool lookahead;               /* Vorauslauf (URI-Option lookahead=0 schaltet ihn ab) */
    /* Belegt (lwb_flights_update): Der Drucker zählt ein Format, das hinter einem druckenden wartet,
     * unter „Formate im Puffer“. Gilt für den ganzen Auftrag (auch über Neustarts); dient nur dazu, den
     * Vorauslauf nicht abzuschalten (check_waiting_counted), entscheidet aber kein offenes Paar. */
    bool waiting_counted;
    /* Solange das nicht belegt ist: wartend gesendete Formate, die begonnen bzw. fertig waren, ohne je im
     * Puffer gesehen worden zu sein (check_waiting_counted). */
    int unseen_waiting;
    /* Die zuletzt für die Formate im Drucker ausgewertete ~HS-Antwort (wait_for_slot): Nach einem Neustart
     * zeigt sie, ob offen blieb, welches von zwei Formaten druckte (flights_to_resend). */
    lwb_host_status applied_status;
    bool applied_valid;
    long logged_buffer;           /* zuletzt protokollierte ~HS-Felder (DEBUG), −1 = noch keine */
    long logged_remaining;

    long labels_done;
    long labels_total;            /* 0 = unbekannt */
    long labels_uncertain;        /* nach Verbindungsabbruch nicht prüfbar */
    /* Etiketten von Formaten, die nur über „zweimal leer“ (idle_confirm) als fertig zählen – nie als
     * druckend gesehen –, solange danach kein Format beginnen gesehen wurde (der Drucker druckt in
     * Reihenfolge: beginnt ein späteres, sind sie gedruckt). Ein Neustart bis dahin: nicht prüfbar. */
    long labels_unverified;
    long reported_label;
    unsigned reported_reasons;
    bool reported_connecting;
    bool anything_sent;
    bool data_sent;               /* Auftragsdaten (nicht nur Abfragen) gesendet */
    bool fault_seen;      /* Papier/Farbband/Kopf seit dem letzten fehlerfreien Stand */
    bool resume_sent;     /* ~PS nach diesem Fehler schon gesendet */
    bool cancelled;       /* Auftrag abgebrochen (finish_cancelled) */

    /* Nachdruck nach Etiketten- bzw. Farbbandende. */
    long reprint_setting;            /* 0 … LWB_REPRINT_MAX */
    history_entry *history;          /* fertige Formate, aufsteigend */
    size_t history_count;
    size_t history_capacity;
    size_t history_bytes;
    bool reprint_episode;            /* Papier/Farbband leer seit dem letzten fehlerfreien Stand */
    int reprint_deferred;            /* Stand dieses Fehlers noch nicht gemerkt: REPRINT_* + 1, 0 = nichts */
    int reprint_waited;              /* seither ausgewertete Antworten (handle_reasons) */
    reprint_request pending[REPRINT_QUEUE];
    size_t pending_count;
    bool reprint_active;             /* ein Nachdruck läuft (Formate in `slices`) */
    reprint_request current;
    lwb_reprint_slice slices[LWB_REPRINT_MAX];
    /* Erstes Etikett (run.first) des gemerkten Formats je Scheibe: Während ein Nachdruck läuft, können
     * weitere Formate fertig werden und ältere Einträge wegfallen – Indizes verschieben sich. */
    long slice_first[LWB_REPRINT_MAX];
    size_t slice_count;
    size_t slice_next;
    long reprint_total;              /* Etiketten des laufenden Nachdrucks */
    long reprint_progress;           /* davon fertig */
    long reported_reprint;
    lwb_prefixes reprint_return;     /* Steuerzeichen nach dem Nachdruck */
    long reprints_done;              /* nachgedruckte Etiketten des Auftrags */
} job;

/* ------------------------------------------------------------------------------------------ */
/* Statusmeldungen                                                                            */
/* ------------------------------------------------------------------------------------------ */

static const struct {
    unsigned reason;
    const char *keyword;
    const char *text;
} REASONS[] = {
    { LWB_REASON_MEDIA_EMPTY, "media-empty-error",
      "Kein Papier – neue Etikettenrolle einlegen. Der Druck geht danach automatisch weiter." },
    { LWB_REASON_RIBBON_EMPTY, "marker-supply-empty-error",
      "Farbband leer – neues Farbband einlegen. Der Druck geht danach automatisch weiter." },
    { LWB_REASON_COVER_OPEN, "cover-open-error",
      "Druckkopf offen – Druckkopf schließen. Der Druck geht danach automatisch weiter." },
    /* Nicht „paused“: cupsd hielte damit die ganze Warteschlange an (cupsdSetPrinterReasons). */
    { LWB_REASON_PAUSED, "other-warning",
      "Drucker pausiert – zum Fortsetzen die Pause-Taste am Drucker drücken. Der Druck geht danach "
      "automatisch weiter." },
};
#define REASON_COUNT (sizeof(REASONS) / sizeof(REASONS[0]))

static const char *reprint_cause(int kind)
{
    return kind == REPRINT_RIBBON ? "Farbbandende" : "Etikettenende";
}

static void report_progress(job *j, bool force)
{
    /* Maßgeblich ist das Format, das gerade druckt (bzw. als nächstes druckt): das älteste im Drucker. */
    const flight *head = j->flight_count > 0 ? &j->flights[0] : NULL;
    if (head != NULL && head->reprint) {
        /* „Nachdruck 1 von 2 (Etikettenende)“ – getrennt von „Etikett n von N“ gezählt. */
        long current = j->reprint_progress + lwb_flight_printed(&head->st) + 1;
        if (current > j->reprint_total)
            current = j->reprint_total;
        if (!force && current == j->reported_reprint)
            return;
        j->reported_reprint = current;
        if (j->reported_reasons == 0)
            message("INFO", "Nachdruck %ld von %ld (%s)", current, j->reprint_total, reprint_cause(j->current.kind));
        return;
    }
    long current = j->labels_done + (head != NULL ? lwb_flight_printed(&head->st) : 0) + 1;
    if (j->labels_total > 0 && current > j->labels_total)
        current = j->labels_total;
    if (!force && current == j->reported_label)
        return;
    j->reported_label = current;
    if (j->reported_reasons != 0)
        return;   /* Fehlermeldung bleibt stehen */
    if (j->labels_total > 0)
        message("INFO", "Etikett %ld von %ld", current, j->labels_total);
    else
        message("INFO", "Etikett %ld", current);
}

static void report_reasons(job *j, unsigned reasons)
{
    if (reasons == j->reported_reasons)
        return;
    for (size_t k = 0; k < REASON_COUNT; k++) {
        bool now = (reasons & REASONS[k].reason) != 0;
        bool before = (j->reported_reasons & REASONS[k].reason) != 0;
        if (now && !before)
            message("STATE", "+%s", REASONS[k].keyword);
        else if (!now && before)
            message("STATE", "-%s", REASONS[k].keyword);
    }
    j->reported_reasons = reasons;
    for (size_t k = 0; k < REASON_COUNT; k++) {
        if (reasons & REASONS[k].reason) {
            message("INFO", "%s", REASONS[k].text);
            return;
        }
    }
    message("DEBUG", "Fehler am Drucker behoben – Druck wird fortgesetzt.");
    report_progress(j, true);
}

static void report_connecting(job *j, bool connecting)
{
    if (connecting == j->reported_connecting)
        return;
    j->reported_connecting = connecting;
    message("STATE", "%s", connecting ? "+connecting-to-device" : "-connecting-to-device");
}

static void clear_states(job *j)
{
    report_connecting(j, false);
    if (j->reported_reasons != 0) {
        for (size_t k = 0; k < REASON_COUNT; k++) {
            if (j->reported_reasons & REASONS[k].reason)
                message("STATE", "-%s", REASONS[k].keyword);
        }
        j->reported_reasons = 0;
    }
}

/* ------------------------------------------------------------------------------------------ */
/* Netzwerk                                                                                   */
/* ------------------------------------------------------------------------------------------ */

static void close_connection(job *j)
{
    if (j->fd >= 0)
        close(j->fd);
    j->fd = -1;
    lw_buf_reset(&j->rx);
}

/* Verbindet mit dem Drucker (alle Adressen des Hosts). 0 = verbunden, -1 = Fehler, -2 = Abbruch. */
static int open_connection(job *j)
{
    char service[16];
    snprintf(service, sizeof(service), "%d", j->port);
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *list = NULL;
    int gai = getaddrinfo(j->host, service, &hints, &list);
    if (gai != 0) {
        message("DEBUG", "Adresse von %s nicht auflösbar: %s", j->host, gai_strerror(gai));
        return -1;
    }
    int result = -1;
    for (struct addrinfo *ai = list; ai != NULL && result == -1; ai = ai->ai_next) {
        int fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0)
            continue;
        int flags = fcntl(fd, F_GETFL, 0);
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
        int rc = connect(fd, ai->ai_addr, ai->ai_addrlen);
        if (rc != 0 && errno == EINPROGRESS) {
            long long deadline = now_ms() + j->t.connect_timeout;
            for (;;) {
                if (g_cancel) {
                    close(fd);
                    freeaddrinfo(list);
                    return -2;
                }
                long long left = deadline - now_ms();
                if (left <= 0)
                    break;
                struct pollfd pfd = { fd, POLLOUT, 0 };
                int n = poll(&pfd, 1, (int)(left > 250 ? 250 : left));
                if (n > 0) {
                    int error = 0;
                    socklen_t size = sizeof(error);
                    getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size);
                    rc = error == 0 ? 0 : -1;
                    break;
                }
            }
        }
        if (rc == 0) {
            int one = 1;
            setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
            int sndbuf = (int)env_ms("LW_BACKEND_SNDBUF", 0, 0);
            if (sndbuf > 0)
                setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof(sndbuf));
#ifdef SO_NOSIGPIPE
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
            j->fd = fd;
            result = 0;
        } else {
            close(fd);
        }
    }
    freeaddrinfo(list);
    return result;
}

/*
 * Sendet alles. 0 = gesendet, -1 = Verbindungsfehler, -2 = Abbruch. `allow_cancel` = false für ~JA.
 * `written` (optional) erhält die Zahl der Bytes, die tatsächlich an das System übergeben wurden.
 */
static int send_all(job *j, const void *data, size_t len, bool allow_cancel, size_t *written)
{
    const uint8_t *p = data;
    size_t total = 0;
    long long last_progress = now_ms();
    long stall = j->t.stall > 300000 ? j->t.stall : 300000;
    int rc = 0;
    while (len > 0) {
        if (allow_cancel && g_cancel) {
            rc = -2;
            break;
        }
        if (j->fd < 0) {
            rc = -1;
            break;
        }
        struct pollfd pfd = { j->fd, POLLOUT, 0 };
        int n = poll(&pfd, 1, 250);
        if (n < 0 && errno != EINTR) {
            rc = -1;
            break;
        }
        if (n <= 0) {
            if (now_ms() - last_progress > stall) {
                rc = -1;
                break;
            }
            continue;
        }
        if (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) {
            rc = -1;
            break;
        }
        ssize_t sent = send(j->fd, p, len, 0);
        if (sent < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)
                continue;
            rc = -1;
            break;
        }
        p += sent;
        len -= (size_t)sent;
        total += (size_t)sent;
        last_progress = now_ms();
        j->anything_sent = true;
    }
    if (written != NULL)
        *written = total;
    return rc;
}

static int send_text(job *j, const char *text, bool allow_cancel)
{
    return send_all(j, text, strlen(text), allow_cancel, NULL);
}

/* Auftragsdaten senden (zählt für „Auftragsdaten gesendet“). */
static int send_data(job *j, const uint8_t *data, size_t len, size_t *written)
{
    size_t local = 0;
    int rc = send_all(j, data, len, true, &local);
    if (local > 0)
        j->data_sent = true;
    if (written != NULL)
        *written = local;
    return rc;
}

/* Liest verfügbare Daten in j->rx. 1 = Daten, 0 = keine (Zeitablauf), -1 = Verbindung beendet. */
static int receive(job *j, long timeout)
{
    struct pollfd pfd = { j->fd, POLLIN, 0 };
    int n = poll(&pfd, 1, (int)timeout);
    if (n < 0)
        return errno == EINTR ? 0 : -1;
    if (n == 0)
        return 0;
    uint8_t chunk[4096];
    ssize_t got = recv(j->fd, chunk, sizeof(chunk), 0);
    if (got < 0)
        return (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) ? 0 : -1;
    if (got == 0)
        return -1;
    lw_buf_append(&j->rx, chunk, (size_t)got);
    return 1;
}

static void consume_rx(job *j, size_t count)
{
    if (count >= j->rx.len) {
        lw_buf_reset(&j->rx);
        return;
    }
    memmove(j->rx.data, j->rx.data + count, j->rx.len - count);
    j->rx.len -= count;
}

/* Ältere, noch nicht gelesene Antworten verwerfen. */
static void drain_rx(job *j)
{
    while (receive(j, 0) > 0) {
    }
    lw_buf_reset(&j->rx);
}

/* ~HS abfragen. 1 = Antwort, 0 = keine Antwort, -1 = Verbindungsfehler, -2 = Abbruch. */
static int query_status(job *j, lwb_host_status *status)
{
    drain_rx(j);
    char query[4] = { (char)j->prefixes.control, 'H', 'S', '\0' };
    int rc = send_text(j, query, true);
    if (rc != 0)
        return rc;
    long long deadline = now_ms() + j->t.reply_timeout;
    for (;;) {
        size_t consumed = 0;
        if (lwb_parse_host_status(j->rx.data, j->rx.len, status, &consumed)) {
            consume_rx(j, consumed);
            return 1;
        }
        consume_rx(j, consumed);
        if (g_cancel)
            return -2;
        long long left = deadline - now_ms();
        if (left <= 0)
            return 0;
        int got = receive(j, left > 250 ? 250 : left);
        if (got < 0)
            return -1;
    }
}

/*
 * ~HS mit anderen Steuerzeichen, wenn der Drucker auf die aktuellen nicht antwortet: Nach einem
 * Neustart hat er wieder seine gespeicherten (die des Auftragsanfangs bzw. ~ ^ ,), auch wenn der
 * Auftrag sie per ~CC/^CC/~CT gewechselt hatte. Antwortet er so, steht `*reset` auf true und
 * j->prefixes auf den Zeichen, mit denen er geantwortet hat. Rückgabe wie query_status.
 */
static int query_status_any_prefix(job *j, lwb_host_status *status, bool *reset)
{
    int q = query_status(j, status);
    if (q != 0)
        return q;
    lwb_prefixes current = j->prefixes;
    lwb_prefixes candidates[2] = { j->start_prefixes, lwb_prefixes_standard() };
    for (int k = 0; k < 2; k++) {
        if (candidates[k].control == current.control || (k == 1 && candidates[1].control == candidates[0].control))
            continue;
        j->prefixes = candidates[k];
        q = query_status(j, status);
        if (q == 1) {
            *reset = true;
            message("DEBUG", "Drucker antwortet mit Steuerzeichen „%c“ statt „%c“ – er wurde neu gestartet.",
                    (char)candidates[k].control, (char)current.control);
            return 1;
        }
        if (q != 0) {
            j->prefixes = current;
            return q;
        }
    }
    j->prefixes = current;
    return 0;
}

/* ------------------------------------------------------------------------------------------ */
/* Druckerbefehle des Backends                                                                */
/* ------------------------------------------------------------------------------------------ */

/* ^XA^JZY^XZ mit den aktuellen Steuerzeichen. */
static int send_reprint_setting(job *j)
{
    char text[16];
    snprintf(text, sizeof(text), "%cXA%cJZY%cXZ\n", j->prefixes.format, j->prefixes.format, j->prefixes.format);
    return send_text(j, text, true);
}

/* Neustart-Merker speichern: ~DGR:LWJOB.GRF,1,1,00 (1 Byte, verschwindet beim Neustart). */
static int store_marker(job *j)
{
    char text[64];
    char d = (char)j->prefixes.delimiter;
    snprintf(text, sizeof(text), "%cDG%s%c1%c1%c00\n", (char)j->prefixes.control, MARKER_NAME, d, d, d);
    return send_text(j, text, true);
}

/* Merker am Auftragsende löschen (ohne Fehlerbehandlung). */
static void delete_marker(job *j)
{
    char text[64];
    char f = (char)j->prefixes.format;
    snprintf(text, sizeof(text), "%cXA%cID%s%cXZ\n", f, f, MARKER_NAME, f);
    (void)send_text(j, text, true);
}

/*
 * Merker per ^HW abfragen. Der Drucker bearbeitet ^HW als Format – nur fragen, wenn er bereit ist
 * (kein Fehler, keine Pause). 1 = vorhanden, 0 = fehlt, 2 = keine Antwort, -1 = Verbindungsfehler,
 * -2 = Abbruch.
 */
static int check_marker(job *j)
{
    drain_rx(j);
    char query[64];
    char f = (char)j->prefixes.format;
    snprintf(query, sizeof(query), "%cXA%cHW%s%cXZ\n", f, f, MARKER_NAME, f);
    int rc = send_text(j, query, true);
    if (rc != 0)
        return rc;
    long long deadline = now_ms() + j->t.reply_timeout;
    for (;;) {
        size_t consumed = 0;
        int found = lwb_parse_directory(j->rx.data, j->rx.len, MARKER_NAME, &consumed);
        consume_rx(j, consumed);
        if (found >= 0)
            return found;
        if (g_cancel)
            return -2;
        long long left = deadline - now_ms();
        if (left <= 0)
            return 2;
        int got = receive(j, left > 250 ? 250 : left);
        if (got < 0)
            return -1;
    }
}

/* Steuerzeichen des Druckers von j->prefixes auf `to` umstellen (~CC, ~CD, ~CT). */
static int switch_prefixes(job *j, lwb_prefixes to)
{
    lwb_prefixes from = j->prefixes;
    char text[16];
    size_t n = 0;
    if (from.format != to.format)
        n += (size_t)snprintf(text + n, sizeof(text) - n, "%cCC%c", (char)from.control, (char)to.format);
    if (from.delimiter != to.delimiter)
        n += (size_t)snprintf(text + n, sizeof(text) - n, "%cCD%c", (char)from.control, (char)to.delimiter);
    if (from.control != to.control)
        n += (size_t)snprintf(text + n, sizeof(text) - n, "%cCT%c", (char)from.control, (char)to.control);
    if (n == 0)
        return 0;
    int rc = send_text(j, text, true);
    if (rc == 0)
        j->prefixes = to;
    return rc;
}

/*
 * Rohdaten senden; beginnen sie mit ~JA (Filteroption „Aufträge vor dem Drucken abbrechen“),
 * zuerst nur die ~JA-Zeile, dann lwCancelDelay warten (~JA löscht die Daten vor sich im
 * Empfangspuffer; ohne Pause träfe es auch die folgenden Befehle), dann den Rest.
 */
static int send_raw_split(job *j, const uint8_t *data, size_t len)
{
    size_t i = 0;
    while (i < len && (data[i] == ' ' || data[i] == '\t' || data[i] == '\r' || data[i] == '\n'))
        i++;
    if (i + 3 <= len && data[i] == j->prefixes.control && (data[i + 1] == 'J' || data[i + 1] == 'j') &&
        (data[i + 2] == 'A' || data[i + 2] == 'a')) {
        size_t end = i + 3;
        if (end < len && data[end] == '\r')
            end++;
        if (end < len && data[end] == '\n')
            end++;
        int rc = send_data(j, data, end, NULL);
        if (rc != 0)
            return rc;
        message("DEBUG", "~JA gesendet – %ld ms Pause vor den weiteren Befehlen.", j->t.ja_delay);
        sleep_ms(j->t.ja_delay);
        if (g_cancel)
            return -2;
        data += end;
        len -= end;
    }
    return len > 0 ? send_data(j, data, len, NULL) : 0;
}

/* ------------------------------------------------------------------------------------------ */
/* Verbindungsaufbau und Wiederaufnahme                                                       */
/* ------------------------------------------------------------------------------------------ */

/*
 * Verbindet (erneut), bis der Drucker antwortet. Im getakteten Modus muss er auch ~HS
 * beantworten (`status` erhält die Antwort; mit `any_prefix` auch mit anderen Steuerzeichen, siehe
 * query_status_any_prefix). 0 = verbunden, -2 = Abbruch, -3 = Versuche erschöpft.
 */
static int connect_with_retry(job *j, lwb_host_status *status, bool *answered, bool any_prefix, bool *reset)
{
    long delay = j->t.reconnect;
    long attempts = 0;
    *answered = false;
    for (;;) {
        if (g_cancel)
            return -2;
        message("DEBUG", "Verbinde mit %s:%d …", j->host, j->port);
        int rc = open_connection(j);
        if (rc == -2)
            return -2;
        if (rc == 0) {
            if (!j->paced) {
                report_connecting(j, false);
                return 0;
            }
            int q = any_prefix ? query_status_any_prefix(j, status, reset) : query_status(j, status);
            if (q == -2)
                return -2;
            if (q == 1) {
                *answered = true;
                report_connecting(j, false);
                return 0;
            }
            if (q == 0) {
                /* Verbunden, aber keine Antwort: Entscheidung beim Aufrufer. */
                report_connecting(j, false);
                return 0;
            }
            close_connection(j);
        }
        attempts++;
        if (j->t.reconnect_limit > 0 && attempts >= j->t.reconnect_limit)
            return -3;
        report_connecting(j, true);
        long seconds = (delay + 999) / 1000;
        message("INFO", "Drucker %s:%d nicht erreichbar – neuer Versuch in %ld s.", j->host, j->port, seconds);
        sleep_ms(delay);
        delay = delay * 2 > j->t.reconnect_max ? j->t.reconnect_max : delay * 2;
    }
}

/* ------------------------------------------------------------------------------------------ */
/* Nachdruck: fertige Formate merken, Fehler vormerken                                        */
/* ------------------------------------------------------------------------------------------ */

static void history_drop_front(job *j)
{
    if (j->history_count == 0)
        return;
    j->history_bytes -= j->history[0].data.len;
    lw_buf_free(&j->history[0].data);
    memmove(j->history, j->history + 1, (j->history_count - 1) * sizeof(*j->history));
    j->history_count--;
}

/*
 * Merkt ein Format, von dem die Etiketten first … first+count−1 fertig gedruckt sind. Behalten wird
 * nur, was ein Nachdruck brauchen kann: die Formate der letzten reprint_setting Etiketten (höchstens
 * HISTORY_BYTE_LIMIT Byte).
 */
static void history_push(job *j, const lw_buf *format, lwb_prefixes start, lwb_prefixes after, long first,
                         long count)
{
    if (j->reprint_setting <= 0 || count <= 0)
        return;
    if (j->history_count == j->history_capacity) {
        size_t grown = j->history_capacity == 0 ? 16 : j->history_capacity * 2;
        history_entry *list = realloc(j->history, grown * sizeof(*list));
        if (list == NULL)
            return;
        j->history = list;
        j->history_capacity = grown;
    }
    history_entry *e = &j->history[j->history_count];
    lw_buf_init(&e->data);
    lw_buf_append(&e->data, format->data, format->len);
    if (e->data.failed) {
        lw_buf_free(&e->data);
        return;
    }
    e->start = start;
    e->after = after;
    e->run.first = first;
    e->run.count = count;
    j->history_count++;
    j->history_bytes += e->data.len;
    /* Ältere Formate, deren Etiketten außerhalb der letzten reprint_setting liegen und die kein
     * vorgemerkter oder laufender Nachdruck braucht, verwerfen. */
    long keep_from = first + count - j->reprint_setting;
    for (size_t k = 0; k < j->pending_count; k++) {
        if (j->pending[k].anchor - j->pending[k].count < keep_from)
            keep_from = j->pending[k].anchor - j->pending[k].count;
    }
    if (j->reprint_active && j->current.anchor - j->current.count < keep_from)
        keep_from = j->current.anchor - j->current.count;
    while (j->history_count > 1) {
        const history_entry *front = &j->history[0];
        bool unneeded = front->run.first + front->run.count <= keep_from;
        if (!unneeded && j->history_bytes <= HISTORY_BYTE_LIMIT)
            break;
        history_drop_front(j);
    }
}

static void history_free(job *j)
{
    while (j->history_count > 0)
        history_drop_front(j);
    free(j->history);
    j->history = NULL;
    j->history_capacity = 0;
}

static size_t flight_states(const job *j, lwb_flight_state *states);

/*
 * Papier bzw. Farbband leer (einmal je Fehler, sobald der Stand feststeht – handle_reasons): die letzten
 * reprint_setting vor dem Fehler fertig gedruckten Etiketten zum Nachdruck vormerken. Fertig = Etiketten
 * der erledigten Formate plus die schon gedruckten des Formats, das gerade druckt (lwb_flights_update hat
 * den Status schon ausgewertet; das unterbrochene Etikett zählt nicht, es wiederholt der Drucker wegen
 * ^JZY; ein Format, das noch im Puffer wartet, zählt nicht). Nachgedruckte Etiketten zählen nicht mit.
 * Bleibt offen, ob noch das ältere von zwei Formaten druckt oder schon das jüngere (lwb_flights_open_pair:
 * ohne direkten Beleg sieht ein Drucker, der das jüngere noch nicht zählt bzw. schon vorbereitet, genauso
 * aus wie eine verspätete Antwort), nur die Etiketten nachdrucken, die in beiden Fällen zu den letzten
 * gehören (lwb_reprint_certain) – nie ein falsches – und warnen.
 */
static void note_reprint(job *j, int kind, const lwb_host_status *status)
{
    if (j->reprint_setting <= 0)
        return;
    const char *cause = kind == REPRINT_RIBBON ? "Farbband leer" : "Papier leer";
    long completed = j->labels_done;
    for (size_t k = 0; k < j->flight_count; k++) {
        if (!j->flights[k].reprint)
            completed += lwb_flight_printed(&j->flights[k].st);
    }
    long high = completed;
    lwb_flight_state states[LWB_LOOKAHEAD];
    size_t n = flight_states(j, states);
    if (lwb_flights_open_pair(states, n, status)) {
        /* Druckt noch das ältere, gehört der Rest ihm; druckt schon das jüngere, ist das ältere fertig und
         * der Rest gehört dem jüngeren. */
        long rem = status->labels_remaining;
        completed = j->labels_done;
        if (!j->flights[0].reprint)
            completed += states[0].quantity - (rem < states[0].quantity ? rem : states[0].quantity);
        high = j->labels_done + (j->flights[0].reprint ? 0 : states[0].quantity) +
               (j->flights[1].reprint ? 0 : states[1].quantity - rem);
    }
    long count = lwb_reprint_certain(completed, high, j->reprint_setting);
    if (high > completed) {
        message("WARNING", "%s – offen, ob %ld weitere(s) Etikett(en) schon fertig war(en) (der Drucker zeigte "
                           "nicht, welches Format druckte): Nachgedruckt werden nur die sicher zuletzt fertigen "
                           "%ld statt %ld; bitte prüfen.",
                cause, high - completed, count, j->reprint_setting);
    }
    if (count <= 0) {
        message("DEBUG", "%s – noch kein Etikett sicher fertig, kein Nachdruck.", cause);
        return;
    }
    for (size_t k = 0; k < j->pending_count; k++) {
        if (j->pending[k].anchor == completed)
            return;   /* derselbe Stand ist schon vorgemerkt */
    }
    if (j->pending_count > 0) {
        /* Überlappt oder berührt den zuletzt vorgemerkten Bereich (zwei Fehler im selben ^PQ-Format):
         * zusammenfassen, damit kein Etikett doppelt nachgedruckt wird (wie die App: Menge statt Liste). */
        reprint_request *last = &j->pending[j->pending_count - 1];
        long last_first = last->anchor - last->count;
        if (completed - count <= last->anchor && completed > last->anchor) {
            long first = last_first < completed - count ? last_first : completed - count;
            last->anchor = completed;
            last->count = completed - first;
            message("DEBUG", "%s nach %ld Etikett(en) – Nachdruck auf die letzten %ld erweitert.", cause,
                    completed, last->count);
            return;
        }
    }
    if (j->pending_count == REPRINT_QUEUE) {
        message("DEBUG", "Zu viele Fehler hintereinander – ältester Nachdruck entfällt.");
        memmove(j->pending, j->pending + 1, (REPRINT_QUEUE - 1) * sizeof(*j->pending));
        j->pending_count--;
    }
    j->pending[j->pending_count].anchor = completed;
    j->pending[j->pending_count].count = count;
    j->pending[j->pending_count].kind = kind;
    j->pending_count++;
    message("DEBUG", "%s nach %ld Etikett(en) – nach dem Beheben werden die letzten %ld nachgedruckt.", cause,
            completed, count);
}

/*
 * Statusgründe melden; nach einem behobenen Fehler einen angehaltenen Drucker fortsetzen (~PS).
 * Liefert die Gründe; -2 bei Abbruch (in *reasons unverändert).
 */
static int handle_reasons(job *j, const lwb_host_status *status, unsigned *reasons_out)
{
    unsigned reasons = lwb_status_reasons(status);
    report_reasons(j, reasons);
    bool empty = (reasons & (LWB_REASON_MEDIA_EMPTY | LWB_REASON_RIBBON_EMPTY)) != 0;
    if (empty && !j->reprint_episode) {
        /* Nur Papier/Farbband leer (auch ein Fehler, der von selbst verschwindet) – nicht Kopf offen
         * oder Pause allein; einmal je Fehler (bis der Drucker wieder fehlerfrei meldet). */
        j->reprint_episode = true;
        j->reprint_deferred = ((reasons & LWB_REASON_MEDIA_EMPTY) ? REPRINT_MEDIA : REPRINT_RIBBON) + 1;
        j->reprint_waited = 0;
    }
    if (j->reprint_deferred != 0) {
        /* Den Stand erst merken, wenn er feststeht – der Drucker steht, weitere Abfragen ändern nichts mehr
         * am Druck, nur am Wissen: Ein nie als druckend gesehenes Format bestätigen sie nach idle_confirm
         * (die Rolle endete genau nach ihm); ein offenes Paar (lwb_flights_open_pair) klärt die nächste
         * Antwort, wenn das jüngere gerade erst gesendet war (`fresh`: der Drucker zählt es evtl. erst dann;
         * wartet es, zeigt der stehende Drucker es im Puffer). Ist der Fehler vorher weg, mit dem, was
         * jetzt bekannt ist. */
        lwb_flight_state states[LWB_LOOKAHEAD];
        size_t n = flight_states(j, states);
        bool settling = lwb_flights_settling(j->flight_count, status) ||
                        (lwb_flights_open_pair(states, n, status) && j->reprint_waited == 0);
        if (!empty || !settling) {
            int kind = j->reprint_deferred - 1;
            j->reprint_deferred = 0;
            note_reprint(j, kind, status);
        } else {
            j->reprint_waited++;
        }
    }
    if (reasons == 0)
        j->reprint_episode = false;
    if (reasons & (LWB_REASON_MEDIA_EMPTY | LWB_REASON_RIBBON_EMPTY | LWB_REASON_COVER_OPEN)) {
        j->fault_seen = true;
    } else if (reasons == LWB_REASON_PAUSED && j->fault_seen && !j->resume_sent) {
        /* Viele Modelle bleiben nach dem Einlegen angehalten: nach einem Fehler dieses Auftrags
         * selbst fortsetzen (~PS) – eine Pause ohne vorherigen Fehler hat der Benutzer gewollt. */
        char resume[4] = { (char)j->prefixes.control, 'P', 'S', '\0' };
        message("DEBUG", "Fehler behoben, Drucker angehalten – ~PS setzt den Druck fort.");
        if (send_text(j, resume, true) == -2)
            return -2;
        j->resume_sent = true;
    } else if (reasons == 0) {
        j->fault_seen = false;
        j->resume_sent = false;
    }
    if (status->under_temperature || status->over_temperature)
        message("DEBUG", "Druckkopftemperatur außerhalb des Betriebsbereichs.");
    *reasons_out = reasons;
    return 0;
}

/* ------------------------------------------------------------------------------------------ */
/* Formate im Drucker (Vorauslauf)                                                            */
/* ------------------------------------------------------------------------------------------ */

/*
 * Vorauslauf (ARCHITECTURE.md §10 „Vorauslauf“): Das Backend hat bis zu LWB_LOOKAHEAD (2) druckende
 * Formate im Drucker – eines druckt, eines wartet im Empfangspuffer. Das nächste geht hinaus, sobald
 * ~HS „Formate im Puffer = 0, Restetiketten > 0“ meldet (das vorige hat begonnen, nichts wartet). So
 * ist der Puffer zwischen zwei Etiketten eines Auftrags nie leer, und der Drucker druckt durch wie mit
 * dem Windows-Treiber: im Abreißmodus Vorschub an die Abreißkante und Rückzug nur einmal je Auftrag statt
 * je Etikett. Mehr als ein wartendes Format gibt es nie: Was bei einem Fehler schon im Drucker liegt,
 * bleibt dort und druckt nach dem Beheben (nichts davon wird erneut gesendet); ein Nachdruck folgt
 * danach.
 */

static void flight_free(flight *f)
{
    lw_buf_free(&f->data);
}

/* Entfernt das älteste Format im Drucker (ohne es zu zählen). */
static void flight_pop(job *j)
{
    if (j->flight_count == 0)
        return;
    flight_free(&j->flights[0]);
    memmove(j->flights, j->flights + 1, (j->flight_count - 1) * sizeof(*j->flights));
    j->flight_count--;
}

/* Das älteste Format ist fertig gedruckt: zählen, für Nachdrucke merken, entfernen. */
static void flight_complete(job *j)
{
    flight *f = &j->flights[0];
    long quantity = f->st.quantity;
    if (f->reprint) {
        j->reprint_progress += quantity;
        j->reprints_done += quantity;
    } else {
        history_push(j, &f->data, f->start, f->after, j->labels_done, quantity);
        j->labels_done += quantity;
    }
    flight_pop(j);
    /* Auch ein Format, das zwischen zwei Abfragen ganz gedruckt wurde, erscheint im Fortschritt. */
    report_progress(j, false);
}

static size_t flight_states(const job *j, lwb_flight_state *states)
{
    for (size_t k = 0; k < j->flight_count; k++)
        states[k] = j->flights[k].st;
    return j->flight_count;
}

/* Hängt eine Kopie von `f` mit ^PQ `pq` an die Liste der erneut zu sendenden Formate an. */
static void resend_push(job *j, const flight *f, const lwb_pq *pq, bool rewrite)
{
    if (j->resend_count == j->resend_capacity) {
        size_t grown = j->resend_capacity == 0 ? 4 : j->resend_capacity * 2;
        flight *list = realloc(j->resend, grown * sizeof(*list));
        if (list == NULL) {
            message("ERROR", "Zu wenig Speicher, um Etiketten nach dem Neustart erneut zu senden.");
            return;
        }
        j->resend = list;
        j->resend_capacity = grown;
    }
    flight *r = &j->resend[j->resend_count];
    memset(r, 0, sizeof(*r));
    lw_buf_init(&r->data);
    lw_buf_append(&r->data, f->data.data, f->data.len);
    if (r->data.failed) {
        lw_buf_free(&r->data);
        message("ERROR", "Zu wenig Speicher, um Etiketten nach dem Neustart erneut zu senden.");
        return;
    }
    r->start = f->start;
    r->after = f->after;
    r->pq = *pq;
    r->rewrite = rewrite;
    r->reprint = f->reprint;
    r->st.quantity = pq->quantity;
    j->resend_count++;
}

/* Entfernt das vorderste erneut zu sendende Format; `keep_data` = seine Daten gehören jetzt einem
 * Format im Drucker. */
static void resend_drop_front(job *j, bool keep_data)
{
    if (j->resend_count == 0)
        return;
    if (!keep_data)
        flight_free(&j->resend[0]);
    memmove(j->resend, j->resend + 1, (j->resend_count - 1) * sizeof(*j->resend));
    j->resend_count--;
}

static void resend_free(job *j)
{
    while (j->resend_count > 0)
        resend_drop_front(j, false);
    free(j->resend);
    j->resend = NULL;
    j->resend_capacity = 0;
}

/*
 * Der Drucker wurde neu gestartet (Puffer weg): Was von den Formaten im Drucker zuletzt als gedruckt
 * gemeldet war, zählt; der Rest jedes Formats (das gerade druckende ab den zuletzt gemeldeten
 * Restetiketten, das wartende bzw. ein nicht vollständig gesendetes ganz) kommt – in derselben
 * Reihenfolge und vor noch nicht gesendete Wiederholungen – auf die Liste der erneut zu sendenden,
 * so geteilt, dass Pausen bzw. Schnitte (^PQq,p,0,N/Y) an ihrer Stelle im Auftrag bleiben
 * (lwb_pq_for_resend). Liefert die Zahl der erneut zu sendenden Etiketten.
 *
 * Blieb zuletzt offen, welches von zwei Formaten druckte (lwb_flights_open_pair, das jüngere nicht gerade
 * erst gesendet – kein direkter Beleg, dass es begonnen hat): Druckte schon das jüngere, ist
 * das ältere fertig, es erneut zu senden druckte es doppelt; druckte noch das ältere, fehlen sein Rest und
 * die Etiketten des jüngeren. Erneut gesendet wird nur, was in beiden Fällen fehlt (vom jüngeren so viele,
 * wie der Rest meldete), der Rest ist nicht prüfbar: WARNING „nachzählen“ (labels_uncertain).
 */
static long flights_to_resend(job *j)
{
    long forced[LWB_LOOKAHEAD] = { -1, -1 };
    lwb_flight_state states[LWB_LOOKAHEAD];
    size_t n = flight_states(j, states);
    if (j->applied_valid && n == 2 && j->flights[1].written && !states[1].fresh &&
        lwb_flights_open_pair(states, n, &j->applied_status)) {
        forced[0] = 0;
        forced[1] = j->applied_status.labels_remaining;
        message("WARNING", "Drucker wurde neu gestartet – offen, ob er noch das vorletzte oder schon das letzte "
                           "gesendete Format druckte. Erneut gesendet wird nur, was in beiden Fällen fehlt; "
                           "möglicherweise fehlen bis zu %ld Etikett(en), bitte nachzählen.",
                states[1].quantity);
        j->labels_uncertain += states[1].quantity;
    }
    flight *older = j->resend;
    size_t older_count = j->resend_count;
    j->resend = NULL;
    j->resend_count = 0;
    j->resend_capacity = 0;
    long total = 0;
    for (size_t k = 0; k < j->flight_count; k++) {
        flight *f = &j->flights[k];
        long quantity = f->st.quantity;
        long remaining = f->st.started && f->st.remaining > 0 ? f->st.remaining : quantity;
        if (k < LWB_LOOKAHEAD && forced[k] >= 0)
            remaining = forced[k];
        if (remaining > quantity)
            remaining = quantity;
        long printed = quantity - remaining;
        if (printed > 0) {
            if (f->reprint) {
                j->reprint_progress += printed;
                j->reprints_done += printed;
            } else {
                history_push(j, &f->data, f->start, f->after, j->labels_done, printed);
                j->labels_done += printed;
            }
        }
        lwb_pq pieces[2];
        size_t piece_count = remaining > 0 ? lwb_pq_for_resend(&f->pq, remaining, pieces) : 0;
        for (size_t p = 0; p < piece_count; p++)
            resend_push(j, f, &pieces[p], f->rewrite || printed > 0 || piece_count > 1);
        total += remaining;
    }
    while (j->flight_count > 0)
        flight_pop(j);
    for (size_t k = 0; k < older_count; k++) {
        if (j->resend_count == j->resend_capacity) {
            size_t grown = j->resend_capacity == 0 ? 4 : j->resend_capacity * 2;
            flight *list = realloc(j->resend, grown * sizeof(*list));
            if (list == NULL) {
                flight_free(&older[k]);
                continue;
            }
            j->resend = list;
            j->resend_capacity = grown;
        }
        j->resend[j->resend_count++] = older[k];
        total += older[k].st.quantity;
    }
    free(older);
    return total;
}

/* Sendet ein Format (mit f->pq, falls umgeschrieben). */
static int send_flight(job *j, flight *f)
{
    lw_buf data;
    lw_buf_init(&data);
    const lw_buf *source = &f->data;
    if (f->rewrite && lwb_format_with_pq(f->data.data, f->data.len, f->start, &f->pq, &data))
        source = &data;
    int rc = send_data(j, source->data, source->len, NULL);
    lw_buf_free(&data);
    if (rc == 0) {
        f->written = true;
        f->st.fresh = true;
        j->prefixes = f->after;
    }
    return rc;
}

/* Ergebnis der Neustart-Prüfung nach einem Wiederverbinden. */
enum {
    PRINTER_KEPT = 0,      /* Drucker hat seinen Puffer behalten */
    PRINTER_RESTARTED = 1, /* Drucker wurde neu gestartet: Puffer und Einstellungen weg */
    PRINTER_UNKNOWN = 2    /* nicht prüfbar (Drucker meldet den Merker nicht) */
};

/*
 * Wurde der Drucker während der Unterbrechung neu gestartet? Entscheidet nach dem Druckerzustand,
 * nicht nach Vermutungen: Daten im Puffer bzw. ein Teilformat → behalten; Antwort nur mit den
 * gespeicherten Steuerzeichen → neu gestartet; sonst der Neustart-Merker im RAM (^HW). Weil der
 * Drucker ^HW als Format erst bearbeitet, wenn er bereit ist, wird bei Papier leer usw. zuerst
 * gewartet (mit STATE-Meldungen wie beim Drucken). -1 = Verbindungsfehler, -2 = Abbruch.
 */
static int restart_verdict(job *j, lwb_host_status *status, bool prefixes_reset, bool had_partial)
{
    if (prefixes_reset)
        return PRINTER_RESTARTED;
    if (had_partial)
        return PRINTER_KEPT;
    long long last_answer = now_ms();
    for (;;) {
        if (status->formats_in_buffer > 0 || status->labels_remaining > 0)
            return PRINTER_KEPT;
        if (!j->marker_ok)
            return PRINTER_UNKNOWN;
        unsigned reasons = 0;
        if (handle_reasons(j, status, &reasons) == -2)
            return -2;
        if (reasons == 0) {
            int m = check_marker(j);
            if (m < 0)
                return m;
            if (m == 2) {
                message("DEBUG", "Keine Antwort auf ^HW nach dem Wiederverbinden.");
                return PRINTER_UNKNOWN;
            }
            return m == 1 ? PRINTER_KEPT : PRINTER_RESTARTED;
        }
        sleep_ms(j->t.error_poll);
        int q = query_status(j, status);
        if (q == -2)
            return -2;
        if (q == 1) {
            last_answer = now_ms();
            continue;
        }
        if (q == 0 && now_ms() - last_answer < j->t.stall)
            continue;
        return -1;
    }
}

/*
 * Nach einem Neustart des Druckers: Auftragskopf (mit den Steuerzeichen des Auftragsanfangs),
 * danach ^JZY und Neustart-Merker erneut senden; zuletzt die Steuerzeichen `target` einstellen.
 */
static int resend_session(job *j, lwb_prefixes target)
{
    int rc = switch_prefixes(j, j->start_prefixes);
    if (rc != 0)
        return rc;
    if (j->prologue.len > 0) {
        rc = send_raw_split(j, j->prologue.data, j->prologue.len);
        if (rc != 0)
            return rc;
        j->prefixes = j->prologue_prefixes;
    }
    rc = switch_prefixes(j, target);
    if (rc != 0)
        return rc;
    if (j->session_armed) {
        rc = send_reprint_setting(j);
        if (rc == 0)
            rc = store_marker(j);
    }
    return rc;
}

/*
 * Nach dem Wiederverbinden je nach Neustart-Prüfung fortsetzen (`status`: erste Antwort nach dem
 * Verbinden, `had_partial`: ein Teilformat wurde per ~JX verworfen). 0 = weiter, -1/-2 wie send_all.
 */
static int resume_after_reconnect(job *j, int verdict, const lwb_host_status *status, bool had_partial,
                                  lwb_prefixes expected)
{
    if (verdict == PRINTER_RESTARTED) {
        if (j->labels_unverified > 0) {
            /* Ein Format, das der Drucker länger als idle_confirm vorbereitete, sah wie fertig aus – ob
             * es vor dem Neustart gedruckt wurde, lässt sich nicht prüfen (erneut senden könnte doppelt
             * drucken). */
            message("WARNING", "Drucker wurde neu gestartet – %ld zuvor als gedruckt gezählte(s) Etikett(en) "
                               "nie druckend gesehen; möglicherweise fehlen sie, bitte nachzählen.",
                    j->labels_unverified);
            j->labels_uncertain += j->labels_unverified;
            j->labels_unverified = 0;
        }
        if (j->flight_count > 0) {
            long total = flights_to_resend(j);
            message("INFO", "Drucker wurde neu gestartet – %ld Etikett(en) werden erneut gesendet.", total);
        } else if (j->resend_count > 0 || j->session_armed || j->prologue.len > 0) {
            message("INFO", "Drucker wurde neu gestartet – Auftragseinstellungen werden erneut gesendet.");
        } else {
            return 0;
        }
        /* Kopf, ^JZY und Merker erneut; die Formate selbst sendet ready_for_next (Vorauslauf). */
        return resend_session(j, j->resend_count > 0 ? j->resend[0].start : expected);
    }
    /* Behalten bzw. nicht prüfbar: Was im Drucker liegt, druckt er selbst – nichts erneut senden. */
    flight *tail = j->flight_count > 0 && !j->flights[j->flight_count - 1].written
                       ? &j->flights[j->flight_count - 1] : NULL;
    size_t written_count = j->flight_count - (tail != NULL ? 1 : 0);
    /* Über einen Verbindungsabbruch hinweg nicht prüfen, ob der Drucker wartende Formate zählt. */
    for (size_t k = 0; k < j->flight_count; k++)
        j->flights[k].behind = false;
    if (verdict == PRINTER_KEPT && written_count > 0) {
        /* Das jüngste vollständig übergebene Format, für das noch keine Antwort sein Ankommen zeigte (nie
         * im Puffer gesehen, nie begonnen): Seine Bytes können mit der Verbindung verloren gegangen sein.
         * Angekommen ist es nur, wenn die erste Antwort es zeigt – im Puffer, allein im Drucker mit
         * Restetiketten bzw. hinter einem druckenden mit mehr Restetiketten als jenes. Sonst nicht raten
         * (erneut senden könnte doppelt drucken): WARNING wie „nicht prüfbar“. */
        flight *last = &j->flights[written_count - 1];
        if (!last->st.queued && !last->st.started) {
            bool shown = status->formats_in_buffer > 0 ||
                         (written_count == 1 ? status->labels_remaining > 0
                                             : status->labels_remaining > j->flights[0].st.remaining);
            if (status->formats_in_buffer > 0) {
                last->st.queued = true;
                last->st.queued_rest = status->labels_remaining;
            }
            if (!shown) {
                last->st.unconfirmed = true;
                message("WARNING", "Verbindung zum Drucker unterbrochen – ob das zuletzt gesendete Format "
                                   "ankam, lässt sich nicht prüfen. Möglicherweise fehlen bis zu %ld "
                                   "Etikett(en); bitte nachzählen.", last->st.quantity);
                j->labels_uncertain += last->st.quantity;
            }
        }
    }
    if (verdict == PRINTER_UNKNOWN && written_count > 0) {
        /* Nicht raten: erneut senden könnte doppelt drucken, nicht senden Etiketten auslassen. */
        long missing = 0;
        for (size_t k = 0; k < written_count; k++) {
            const lwb_flight_state *st = &j->flights[k].st;
            missing += st->started && st->remaining > 0 ? st->remaining : st->quantity;
        }
        message("WARNING", "Verbindung zum Drucker unterbrochen – ob er neu gestartet wurde, lässt sich "
                           "nicht prüfen. Möglicherweise fehlen bis zu %ld Etikett(en); bitte nachzählen.",
                missing);
        j->labels_uncertain += missing;
    }
    if (tail == NULL)
        return 0;
    /* Beim Senden des jüngsten Formats abgebrochen. Angekommen ist es, wenn kein Teilformat verworfen
     * wurde und der Drucker es meldet: allein im Drucker → Formate im Puffer oder Restetiketten; hinter
     * einem druckenden Format → Formate im Puffer (es wurde erst gesendet, als das ältere begonnen
     * hatte, also kann nur es dort warten). */
    bool busy = status->formats_in_buffer > 0 || status->labels_remaining > 0;
    bool arrived = !had_partial && verdict == PRINTER_KEPT &&
                   (written_count == 0 ? busy : status->formats_in_buffer > 0);
    if (arrived) {
        tail->written = true;
        tail->st.fresh = true;
        if (status->formats_in_buffer > 0) {
            tail->st.queued = true;
            tail->st.queued_rest = status->labels_remaining;
        }
        j->prefixes = tail->after;
        return 0;
    }
    /* Nicht (vollständig) angekommen – ein Teilformat hat ~JX verworfen: erneut senden. */
    return send_flight(j, tail);
}

/*
 * Nach einem Verbindungsabbruch (nur getaktet): neu verbinden, prüfen, ob der Drucker neu
 * gestartet wurde, und das Nötige erneut senden. 0 = weiter, -2 = Abbruch, -3 = aufgegeben.
 */
static int recover(job *j)
{
    lwb_prefixes expected = j->prefixes;
    close_connection(j);
    message("INFO", "Verbindung zum Drucker %s:%d unterbrochen – wird neu aufgebaut.", j->host, j->port);
    for (;;) {
        lwb_host_status status;
        bool answered = false;
        bool reset = false;
        j->prefixes = expected;
        report_connecting(j, true);
        int rc = connect_with_retry(j, &status, &answered, true, &reset);
        if (rc != 0)
            return rc;
        if (!answered) {
            /* Verbunden, aber stumm (auch mit den gespeicherten Steuerzeichen): erneut versuchen. */
            message("DEBUG", "Drucker antwortet nicht auf ~HS – neue Verbindung.");
            close_connection(j);
            sleep_ms(j->t.reconnect);
            continue;
        }
        report_connecting(j, false);
        bool had_partial = status.partial_format;
        if (had_partial) {
            /* Teilformat im Drucker (beim Senden abgebrochen): nur dieses verwerfen (~JX). */
            char cancel[4] = { (char)j->prefixes.control, 'J', 'X', '\0' };
            rc = send_text(j, cancel, true);
            if (rc == -2)
                return -2;
            if (rc != 0) {
                close_connection(j);
                continue;
            }
            sleep_ms(j->t.cancel_delay);
        }
        lwb_host_status first = status;
        int verdict = restart_verdict(j, &status, reset, had_partial);
        if (verdict == -2)
            return -2;
        if (verdict == -1) {
            close_connection(j);
            continue;
        }
        rc = resume_after_reconnect(j, verdict, &first, had_partial, expected);
        if (rc == -2)
            return -2;
        if (rc != 0) {
            close_connection(j);
            continue;
        }
        return 0;
    }
}

/*
 * Vor dem ersten druckenden Format (der Drucker ist bereit): ^XA^JZY^XZ – nach dem Auftragskopf,
 * damit ein ~JA darin es nicht verwirft – und den Neustart-Merker speichern; beim ersten Mal prüfen,
 * ob der Drucker ihn per ^HW meldet. 0 = erledigt, -1 = Verbindungsfehler, -2 = Abbruch.
 */
static int arm_session(job *j)
{
    int rc = send_reprint_setting(j);
    if (rc != 0)
        return rc;
    rc = store_marker(j);
    if (rc != 0)
        return rc;
    if (!j->marker_checked) {
        int m = check_marker(j);
        if (m < 0)
            return m;
        j->marker_checked = true;
        j->marker_ok = m == 1;
        if (!j->marker_ok)
            message("DEBUG", "Drucker meldet den Neustart-Merker %s nicht – nach einem Verbindungsabbruch "
                             "wird nichts automatisch wiederholt.", MARKER_NAME);
    }
    j->session_armed = true;
    return 0;
}

/* Rohdaten (Auftragskopf, nicht druckende Formate) senden; nach einem Verbindungsabbruch vollständig
 * erneut (kurz und wiederholbar; ein Teilformat verwirft recover() per ~JX). */
static int send_raw_paced(job *j, const uint8_t *data, size_t len, lwb_prefixes after)
{
    for (;;) {
        int rc = send_raw_split(j, data, len);
        if (rc == 0) {
            j->prefixes = after;
            return 0;
        }
        if (rc != -1)
            return rc;
        rc = recover(j);
        if (rc != 0)
            return rc;
    }
}

/* Steuerzeichen umstellen, nach einem Verbindungsabbruch erneut. 0, -2 = Abbruch, -3 = aufgegeben. */
static int switch_prefixes_paced(job *j, lwb_prefixes to)
{
    for (;;) {
        int rc = switch_prefixes(j, to);
        if (rc != -1)
            return rc;
        rc = recover(j);
        if (rc != 0)
            return rc;
    }
}

/* Zurückgehaltene Rohdaten (zwischen druckenden Formaten) jetzt senden. */
static int flush_held(job *j)
{
    if (j->held.len == 0)
        return 0;
    int rc = switch_prefixes_paced(j, j->held_start);
    if (rc != 0)
        return rc;
    lw_buf data = j->held;
    lw_buf_init(&j->held);
    j->held_formats = false;
    rc = send_raw_paced(j, data.data, data.len, j->held_after);
    lw_buf_free(&data);
    return rc;
}

/*
 * Sendet `*f` als jüngstes Format im Drucker (der Aufrufer hat per wait_for_slot einen Platz
 * festgestellt); vorher beim ersten Mal ^JZY und Merker. `from_resend` = f ist eine Kopie von
 * j->resend[0] (wird beim Senden aus der Liste genommen). Muss nach einem Neustart zuerst anderes
 * erneut gesendet werden, sendet es nichts (*launched = false; der Aufrufer versucht es danach
 * wieder). Mit *launched = true gehören f->data jetzt dem Format im Drucker. 0, -2 = Abbruch,
 * -3 = aufgegeben.
 */
static int launch(job *j, flight *f, bool from_resend, bool *launched)
{
    int rc;
    *launched = false;
    while (!j->session_armed) {
        rc = arm_session(j);
        if (rc == 0)
            break;
        if (rc != -1)
            return rc;
        rc = recover(j);
        if (rc != 0)
            return rc;
    }
    rc = switch_prefixes_paced(j, f->start);
    if (rc != 0)
        return rc;
    /* Ein Neustart (in recover) hat Formate zum erneuten Senden vorgemerkt: die zuerst. */
    if (from_resend ? (j->resend_count == 0 || j->resend[0].data.data != f->data.data) : j->resend_count > 0)
        return 0;
    if (j->flight_count >= LWB_LOOKAHEAD)
        return 0;   /* kommt nicht vor (wait_for_slot) */
    if (from_resend)
        resend_drop_front(j, true);
    f->written = false;
    f->st.remaining = f->st.quantity;
    f->st.started = false;
    f->st.queued = false;
    f->st.queued_rest = 0;
    f->st.fresh = false;
    f->st.idle_seen = 0;
    f->st.unconfirmed = false;
    f->behind = j->flight_count > 0;
    j->flights[j->flight_count++] = *f;
    lw_buf_init(&f->data);
    *launched = true;
    report_progress(j, false);
    for (;;) {
        rc = send_flight(j, &j->flights[j->flight_count - 1]);
        if (rc != -1)
            return rc;
        rc = recover(j);   /* sendet ein nicht vollständig angekommenes Format selbst erneut */
        if (rc != 0)
            return rc;
        if (j->flight_count == 0 || j->flights[j->flight_count - 1].written)
            return 0;   /* angekommen, erneut gesendet oder nach einem Neustart vorgemerkt */
    }
}

/* Gemerktes Format, dessen Etiketten mit `first` beginnen (NULL = nicht mehr gespeichert). */
static const history_entry *history_find(const job *j, long first)
{
    for (size_t k = 0; k < j->history_count; k++) {
        if (j->history[k].run.first == first)
            return &j->history[k];
    }
    return NULL;
}

/*
 * Kann der älteste vorgemerkte Nachdruck beginnen? Erst, wenn alle Etiketten bis zum Fehler fertig
 * und gemerkt sind (kein Format des Auftrags im Drucker enthält Etiketten vor dem Fehler) und kein
 * Nachdruck mehr im Drucker ist. Was im Drucker wartet, druckt davor.
 */
static bool reprint_can_start(const job *j)
{
    if (j->reprint_active || j->pending_count == 0)
        return false;
    long anchor = j->pending[0].anchor;
    long first = j->labels_done;
    for (size_t k = 0; k < j->flight_count; k++) {
        const flight *f = &j->flights[k];
        if (f->reprint)
            return false;
        if (first < anchor)
            return false;
        first += f->st.quantity;
    }
    return true;
}

/* Muss vor dem nächsten Format des Auftrags etwas anderes hinaus (Wiederholung, Nachdruck)? */
static bool priority_work(const job *j)
{
    return j->resend_count > 0 || j->reprint_active || reprint_can_start(j);
}

/* So viele wartend gesendete Formate, die nie im Puffer zu sehen waren, schalten den Vorauslauf ab. */
#define UNSEEN_WAITING_LIMIT 2

/*
 * Vorauslauf setzt voraus, dass der Drucker ein wartendes Format unter „formats in receive buffer“ zählt,
 * bis es zu drucken beginnt. Belegt ist das, sobald eine Antwort ein wartendes Format im Puffer zeigt,
 * während ein anderes druckt (lwb_flights_update setzt waiting_counted) – dann nie mehr abschalten. Bis
 * dahin: Ein Format, das hinter einem druckenden gesendet wurde und begonnen bzw. fertig war, ohne je im
 * Puffer gesehen worden zu sein, ist ein Hinweis, kein Beweis – auch eine verspätete Antwort (das ältere
 * war schon fertig, das jüngere wartete nur zwischen zwei Abfragen) sieht so aus. Erst beim zweiten
 * solchen (UNSEEN_WAITING_LIMIT; bei Einzeletiketten das 4. Format) zählt dieser Drucker wartende
 * Formate offenbar nicht (er bereitet sie schon vor) – dann für den Rest des Auftrags immer nur ein
 * Format im Drucker (sicher, aber mit Vorschub je Format). `states` ist schon ausgewertet, `done` vordere
 * Formate sind fertig.
 */
static void check_waiting_counted(job *j, const lwb_flight_state *states, size_t n, size_t done,
                                  const lwb_host_status *status)
{
    for (size_t k = 0; k < n; k++) {
        flight *f = &j->flights[k];
        if (!f->behind || states[k].queued || !(k < done || states[k].started))
            continue;
        f->behind = false;   /* je Format einmal */
        if (j->waiting_counted)
            continue;
        j->unseen_waiting++;
        message("DEBUG", "Wartendes Format nie im Empfangspuffer gesehen (Formate im Puffer %d, Restetiketten "
                         "%ld) – %d von %d.", status->formats_in_buffer, status->labels_remaining,
                j->unseen_waiting, UNSEEN_WAITING_LIMIT);
        if (j->unseen_waiting >= UNSEEN_WAITING_LIMIT) {
            message("DEBUG", "Drucker zählt das wartende Format nicht im Empfangspuffer (Formate im Puffer %d, "
                             "Restetiketten %ld) – Vorauslauf für diesen Auftrag aus.",
                    status->formats_in_buffer, status->labels_remaining);
            j->lookahead = false;
            return;
        }
    }
}

/* Wofür wait_for_slot bzw. ready_for_next wartet. */
enum {
    WAIT_NEXT = 0,   /* Platz für das nächste Format (Vorauslauf) */
    WAIT_DRAIN = 1,  /* alles gedruckt, Drucker leer (vor Downloads) */
    WAIT_FINAL = 2   /* Auftragsende: wie WAIT_DRAIN, mit Nachdruck zweimal „leer“ */
};

/*
 * Fragt ~HS ab, zählt fertige Formate (lwb_flights_apply), meldet Fortschritt und Fehler und wartet,
 * bis ein Format hinaus darf (lwb_flights_slot, kein Fehler, keine Pause – auch keine gewollte nach
 * ^PQ…,p) bzw. – ohne etwas zu senden – bis der Drucker leer ist. Liest währenddessen die Eingabe
 * weiter (pump_input). 0 = bereit, -2 = Abbruch, -3 = aufgegeben.
 */
static int wait_for_slot(job *j, int mode)
{
    int idle_streak = 0;
    long long last_answer = now_ms();
    for (;;) {
        if (g_cancel)
            return -2;
        lwb_host_status status;
        int q = query_status(j, &status);
        if (q == -2)
            return -2;
        if (q == 0 && now_ms() - last_answer < j->t.stall) {
            message("DEBUG", "Keine Antwort auf ~HS – neuer Versuch.");
            continue;
        }
        if (q != 1) {
            int rc = recover(j);
            if (rc != 0)
                return rc;
            last_answer = now_ms();
            idle_streak = 0;
            continue;
        }
        last_answer = now_ms();
        if (status.formats_in_buffer != j->logged_buffer || status.labels_remaining != j->logged_remaining) {
            /* Für die Prüfung am echten Drucker (LogLevel debug): wie er wartende Formate zählt. */
            message("DEBUG", "~HS: Formate im Puffer %d, Restetiketten %ld (%zu druckende Format(e) gesendet).",
                    status.formats_in_buffer, status.labels_remaining, j->flight_count);
            j->logged_buffer = status.formats_in_buffer;
            j->logged_remaining = status.labels_remaining;
        }
        lwb_flight_state states[LWB_LOOKAHEAD];
        size_t n = flight_states(j, states);
        bool counted = j->waiting_counted;
        size_t done = lwb_flights_update(states, n, &status, now_ms(), j->t.idle_confirm, &j->waiting_counted);
        j->applied_status = status;
        j->applied_valid = true;
        if (j->waiting_counted && !counted)
            message("DEBUG", "Drucker zählt das wartende Format im Empfangspuffer – Vorauslauf bestätigt.");
        if (j->lookahead)
            check_waiting_counted(j, states, n, done, &status);
        for (size_t k = 0; k < n; k++) {
            j->flights[k].st = states[k];
            if (states[k].started)
                j->labels_unverified = 0;   /* begonnen: alle früheren sind gedruckt */
            else if (k < done)
                j->labels_unverified += states[k].quantity;
        }
        for (size_t k = 0; k < done; k++)
            flight_complete(j);
        unsigned reasons = 0;
        if (handle_reasons(j, &status, &reasons) == -2)
            return -2;
        report_progress(j, false);
        bool idle = reasons == 0 && j->flight_count == 0 && lwb_status_idle(&status);
        idle_streak = idle ? idle_streak + 1 : 0;
        if (mode == WAIT_NEXT || priority_work(j)) {
            n = flight_states(j, states);
            /* Ein Nachdruck ist vorgemerkt, kann aber noch nicht beginnen (das druckende Format enthält
             * noch Etiketten vor dem Fehler): kein weiteres Format des Auftrags davor – was beim Fehler
             * noch nicht im Drucker war, druckt erst nach dem Nachdruck. */
            bool hold = !priority_work(j) && j->pending_count > 0;
            if (!hold && reasons == 0 && (j->lookahead || n == 0) && lwb_flights_slot(states, n, &status))
                return 0;
        } else {
            /* Am Auftragsende mit Nachdruck zweimal „leer“ verlangen: Endet die Rolle genau mit dem
             * letzten Etikett, meldet der Drucker „Papier leer“ evtl. erst kurz danach. */
            int needed = (mode == WAIT_FINAL && j->reprint_setting > 0) ? 2 : 1;
            if (idle && idle_streak >= needed)
                return 0;
        }
        pump_input();
        sleep_ms(reasons != 0 ? j->t.error_poll : (j->flight_count > 0 ? j->t.lookahead_poll : j->t.poll));
    }
}

/*
 * Nächster Schritt eines Nachdrucks (ein Platz im Drucker ist frei): einen vorgemerkten Nachdruck
 * beginnen (Etiketten aus den gemerkten Formaten wählen) bzw. das nächste seiner Formate senden – mit
 * ^PQ = Zahl der Etiketten daraus, ohne Pause und im Schneidemodus geschnitten (lwb_pq_for_reprint).
 * 0 = weiter, -2 = Abbruch, -3 = aufgegeben.
 */
static int reprint_step(job *j)
{
    int rc;
    if (!j->reprint_active) {
        j->current = j->pending[0];
        memmove(j->pending, j->pending + 1, (j->pending_count - 1) * sizeof(*j->pending));
        j->pending_count--;
        lwb_label_run runs[256];
        size_t base = j->history_count > 256 ? j->history_count - 256 : 0;
        size_t n = j->history_count - base;
        for (size_t k = 0; k < n; k++)
            runs[k] = j->history[base + k].run;
        j->slice_count = lwb_reprint_slices(runs, n, j->current.anchor, j->current.count, j->slices, LWB_REPRINT_MAX);
        j->reprint_total = 0;
        for (size_t k = 0; k < j->slice_count; k++) {
            j->slices[k].run += base;
            j->slice_first[k] = j->history[j->slices[k].run].run.first;
            j->reprint_total += j->slices[k].count;
        }
        if (j->reprint_total < j->current.count)
            message("DEBUG", "Nur %ld von %ld Etiketten für den Nachdruck gespeichert.", j->reprint_total,
                    j->current.count);
        if (j->slice_count == 0)
            return 0;
        j->reprint_active = true;
        j->slice_next = 0;
        j->reprint_progress = 0;
        j->reported_reprint = 0;
        j->reprint_return = j->prefixes;
        message("DEBUG", "Nachdruck: %ld Etikett(en) vor dem %s.", j->reprint_total,
                j->current.kind == REPRINT_RIBBON ? "Farbbandende" : "Etikettenende");
    }
    if (j->slice_next >= j->slice_count) {
        j->reprint_active = false;
        rc = switch_prefixes_paced(j, j->reprint_return);
        if (rc != 0)
            return rc;
        report_progress(j, true);
        return 0;
    }
    if (g_cancel)
        return -2;
    lwb_reprint_slice slice = j->slices[j->slice_next];
    const history_entry *e = history_find(j, j->slice_first[j->slice_next]);
    if (e == NULL) {
        message("DEBUG", "Format für den Nachdruck nicht mehr gespeichert.");
        j->slice_next++;
        return 0;
    }
    flight f;
    memset(&f, 0, sizeof(f));
    lw_buf_init(&f.data);
    lw_buf_append(&f.data, e->data.data, e->data.len);
    if (f.data.failed) {
        message("DEBUG", "Zu wenig Speicher für den Nachdruck.");
        flight_free(&f);
        j->slice_next++;
        return 0;
    }
    f.start = e->start;
    f.after = e->after;
    lwb_pq format_pq;
    lwb_format_pq(f.data.data, f.data.len, f.start, &format_pq);
    /* Nachdruck: nie pausieren; im Schneidemodus schneiden und ausgeben (kein ^XB). */
    f.pq = lwb_pq_for_reprint(&format_pq, slice.count);
    f.rewrite = true;
    f.reprint = true;
    f.st.quantity = slice.count;
    bool launched = false;
    rc = launch(j, &f, false, &launched);
    if (launched)
        j->slice_next++;
    else
        flight_free(&f);
    return rc;
}

/*
 * Wartet auf einen Platz im Drucker und sendet davor, was Vorrang hat: nach einem Neustart erneut zu
 * sendende Formate, dann vorgemerkte Nachdrucke (je Format wieder mit Vorauslauf). `mode`: WAIT_NEXT =
 * Platz für das nächste Format des Auftrags; WAIT_DRAIN/WAIT_FINAL = bis alles gedruckt ist.
 * 0 = bereit, -2 = Abbruch, -3 = aufgegeben.
 */
static int ready_for_next(job *j, int mode)
{
    for (;;) {
        int rc = wait_for_slot(j, mode);
        if (rc != 0)
            return rc;
        if (j->resend_count > 0) {
            flight item = j->resend[0];
            bool launched = false;
            rc = launch(j, &item, true, &launched);
            if (rc != 0)
                return rc;
            continue;
        }
        if (j->reprint_active || reprint_can_start(j)) {
            rc = reprint_step(j);
            if (rc != 0)
                return rc;
            continue;
        }
        return 0;
    }
}

/* Ein druckendes Format (in j->next) mit Vorauslauf senden. */
static int send_format_paced(job *j, lwb_prefixes start, lwb_prefixes after, long quantity)
{
    flight f;
    memset(&f, 0, sizeof(f));
    f.data = j->next;
    lw_buf_init(&j->next);
    f.start = start;
    f.after = after;
    lwb_format_pq(f.data.data, f.data.len, start, &f.pq);
    f.rewrite = quantity != f.pq.quantity;
    f.pq.quantity = quantity;
    f.st.quantity = quantity;
    for (;;) {
        int rc = ready_for_next(j, WAIT_NEXT);
        /* Nicht druckende Formate davor zählen evtl. selbst im Puffer: kein Beleg für waiting_counted. */
        f.st.with_settings = f.st.with_settings || j->held_formats;
        if (rc == 0)
            rc = flush_held(j);
        if (rc != 0) {
            flight_free(&f);
            return rc;
        }
        bool launched = false;
        rc = launch(j, &f, false, &launched);
        if (rc != 0 || launched) {
            if (!launched)
                flight_free(&f);
            j->printing_sent = j->printing_sent || launched;
            return rc;
        }
    }
}

/*
 * Rohdaten bzw. ein nicht druckendes Format: vor dem ersten druckenden Format sofort senden (Kopf,
 * Einstellungen), danach zurückhalten und mit dem nächsten druckenden Format senden (flush_held) –
 * so liegt zwischen den Formaten im Drucker nichts, was „Formate im Puffer“ mitzählt. `format` = ein nicht
 * druckendes Format (held_formats). -2 = Abbruch, -3 = aufgegeben bzw. zu wenig Speicher.
 */
static int send_or_hold_raw(job *j, const uint8_t *data, size_t len, lwb_prefixes start, lwb_prefixes after,
                            bool format)
{
    if (!j->printing_sent)
        return send_raw_paced(j, data, len, after);
    if (j->held.len == 0)
        j->held_start = start;
    lw_buf_append(&j->held, data, len);
    if (j->held.failed) {
        message("ERROR", "Zu wenig Speicher für die Druckdaten.");
        return -3;
    }
    j->held_after = after;
    j->held_formats = j->held_formats || format;
    return 0;
}

/*
 * Ungetaktet (wie socket://) senden. Bricht die Verbindung ab, nachdem schon Auftragsdaten beim
 * Drucker sind, endet der Auftrag mit einem Fehler: Was davon angekommen ist, lässt sich nicht
 * feststellen; erneut senden könnte doppelt drucken. Nur ohne gesendete Daten wird neu verbunden.
 * `written` erhält die gesendeten Bytes. 0 = gesendet, -2 = Abbruch, -3 = Fehler.
 */
static int send_unpaced(job *j, const uint8_t *data, size_t len, size_t *written)
{
    *written = 0;
    for (;;) {
        bool before = j->data_sent;
        size_t now = 0;
        int rc = send_data(j, data, len, &now);
        *written += now;
        if (rc != -1)
            return rc;
        if (before || now > 0) {
            message("ERROR", "Verbindung zum Drucker %s:%d beim Senden unterbrochen – der Auftrag wird nicht "
                             "erneut gesendet, damit nichts doppelt gedruckt wird.", j->host, j->port);
            return -3;
        }
        close_connection(j);
        bool answered = false;
        rc = connect_with_retry(j, NULL, &answered, false, NULL);
        if (rc != 0)
            return rc;
    }
}

/* ------------------------------------------------------------------------------------------ */
/* Etiketten zählen                                                                           */
/* ------------------------------------------------------------------------------------------ */

/* Zählt die Etiketten aller Formate in data[0, len). */
static long count_labels(const uint8_t *data, size_t len, lwb_prefixes prefixes)
{
    long total = 0;
    size_t pos = 0;
    while (pos < len) {
        size_t seg = 0;
        lwb_prefixes start = prefixes;
        lwb_segment_kind kind = lwb_next_segment(data + pos, len - pos, true, &prefixes, &seg);
        if (kind == LWB_SEGMENT_NONE || seg == 0)
            break;
        if (kind == LWB_SEGMENT_FORMAT) {
            lwb_format_info info;
            lwb_format_analyze(data + pos, seg, start, &info);
            total += info.quantity;
        }
        pos += seg;
    }
    return total;
}

/* ------------------------------------------------------------------------------------------ */
/* Hauptprogramm                                                                              */
/* ------------------------------------------------------------------------------------------ */

static bool option_false(const char *value)
{
    return value != NULL && (lw_str_ieq(value, "false") || lw_str_ieq(value, "no") || lw_str_ieq(value, "off") ||
                             lw_str_ieq(value, "0"));
}

static int finish_cancelled(job *j)
{
    /* Ab hier ist der Abbruch beschlossen; weitere Signale ändern nichts mehr. Kein Nachdruck. */
    g_cancel = 0;
    j->cancelled = true;
    j->pending_count = 0;
    j->reprint_active = false;
    clear_states(j);
    message("INFO", "Auftrag abgebrochen – Druckerpuffer wird geleert.");
    if (j->fd < 0 && j->anything_sent) {
        j->t.connect_timeout = 2000;
        (void)open_connection(j);
    }
    if (j->fd >= 0) {
        char cancel[5] = { (char)j->prefixes.control, 'J', 'A', '\n', '\0' };
        j->t.stall = 0;
        (void)send_text(j, cancel, false);
        sleep_ms(env_ms("LW_BACKEND_CANCEL_DELAY_MS", 200, 0));
        close_connection(j);
    }
    return BACKEND_OK;
}

/* ------------------------------------------------------------------------------------------ */
/* Druckjournal                                                                               */
/* ------------------------------------------------------------------------------------------ */

/* Hängt Auftragsdaten an; über LWB_JOURNAL_MAX_JOB_BYTES kommt der Auftrag nicht ins Journal. */
static void journal_add(lw_buf *journal, const uint8_t *data, size_t len)
{
    if (journal->failed)
        return;
    if (journal->len + len > LWB_JOURNAL_MAX_JOB_BYTES) {
        message("DEBUG", "Auftrag größer als %u MB – kein Eintrag im Druckjournal.",
                LWB_JOURNAL_MAX_JOB_BYTES / (1024u * 1024u));
        lw_buf_free(journal);
        journal->failed = true;   /* weitere Daten verwerfen */
        return;
    }
    lw_buf_append(journal, data, len);
}

/* Schreibt den Auftrag ins Druckjournal; Fehler werden nur gemeldet (DEBUG). */
static void write_journal(const job *j, char *argv[], const uint8_t *data, size_t len, int copies, long printed,
                          const char *status)
{
    const char *root = getenv("LW_JOURNAL_DIR");
#ifdef __APPLE__
    if (root == NULL)
        root = LWB_JOURNAL_DEFAULT_DIR;
#endif
    if (root == NULL || root[0] == '\0')
        return;
    const char *queue = getenv("PRINTER");
    const char *uri = getenv("DEVICE_URI");
    lwb_journal_meta meta;
    memset(&meta, 0, sizeof(meta));
    meta.queue = queue != NULL && queue[0] != '\0' ? queue : "unbekannt";
    meta.job_id = strtol(argv[1], NULL, 10);
    meta.user = argv[2];
    meta.title = argv[3];
    meta.date = time(NULL);
    meta.printer_uri = uri != NULL ? uri : argv[0];
    meta.printed = printed;
    meta.reprinted = j->reprints_done;
    meta.copies = copies;
    meta.status = status;
    char error[512];
    int rc = lwb_journal_write(root, &meta, data, len, j->start_prefixes, error, sizeof(error));
    if (rc < 0)
        message("DEBUG", "Druckjournal nicht geschrieben: %s", error);
    else if (rc == 0)
        message("DEBUG", "Auftrag im Druckjournal %s gespeichert.", root);
}

int main(int argc, char *argv[])
{
    setbuf(stderr, NULL);
    signal(SIGPIPE, SIG_IGN);
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    sigemptyset(&action.sa_mask);
    action.sa_handler = on_sigterm;
    sigaction(SIGTERM, &action, NULL);

    if (argc == 1) {
        /* Geräteerkennung (lpinfo -v): keine eigene Suche, nur das Schema anbieten. */
        printf("network labelwerk \"Unknown\" \"LabelWerk Zebra network printer (resume after media out)\"\n");
        return BACKEND_OK;
    }
    if (argc < 6 || argc > 7) {
        fprintf(stderr, "Usage: %s job-id user title copies options [file]\n", argv[0]);
        return BACKEND_FAILED;
    }

    job j;
    memset(&j, 0, sizeof(j));
    j.logged_buffer = -1;
    j.logged_remaining = -1;
    j.fd = -1;
    lw_buf_init(&j.rx);
    lw_buf_init(&j.prologue);
    lw_buf_init(&j.next);
    lw_buf_init(&j.held);
    j.t.poll = env_ms("LW_BACKEND_POLL_MS", 200, 1);
    j.t.lookahead_poll = env_ms("LW_BACKEND_LOOKAHEAD_POLL_MS", j.t.poll < 100 ? j.t.poll : 100, 1);
    j.t.error_poll = env_ms("LW_BACKEND_ERROR_POLL_MS", 2000, 1);
    j.t.idle_confirm = env_ms("LW_BACKEND_IDLE_CONFIRM_MS", LWB_IDLE_CONFIRM_MS, 0);
    j.t.reply_timeout = env_ms("LW_BACKEND_REPLY_TIMEOUT_MS", 5000, 10);
    j.t.stall = env_ms("LW_BACKEND_STALL_MS", 30000, 10);
    j.t.reconnect = env_ms("LW_BACKEND_RECONNECT_MS", 1000, 1);
    j.t.reconnect_max = env_ms("LW_BACKEND_RECONNECT_MAX_MS", 30000, 1);
    j.t.reconnect_limit = env_ms("LW_BACKEND_RECONNECT_LIMIT", 0, 0);
    j.t.connect_timeout = env_ms("LW_BACKEND_CONNECT_TIMEOUT_MS", 10000, 10);
    j.t.cancel_delay = env_ms("LW_BACKEND_CANCEL_DELAY_MS", 500, 0);

    /* --- Geräte-URI ---------------------------------------------------------------------- */
    const char *uri = getenv("DEVICE_URI");
    if (uri == NULL || uri[0] == '\0')
        uri = argv[0];
    char options[512];
    if (!lwb_parse_uri(uri, j.host, sizeof(j.host), &j.port, options, sizeof(options))) {
        message("ERROR", "Ungültige Geräte-URI „%s“ – erwartet labelwerk://host:port.", uri);
        return BACKEND_FAILED;
    }

    /* --- Auftragsoptionen (Steuerzeichen, Sprache, Wartezeit nach ~JA) -------------------- */
    lw_cups_options opts;
    lw_cups_options_open(&opts, argv[5], NULL);
    lw_settings settings;
    lw_settings_init(&settings);
    lw_settings_resolve(&settings, lw_cups_lookup, &opts, NULL);
    j.start_prefixes = lwb_prefixes_standard();
    if (settings.control_printer) {
        j.start_prefixes.format = (uint8_t)settings.format_prefix;
        j.start_prefixes.control = (uint8_t)settings.control_prefix;
        j.start_prefixes.delimiter = (uint8_t)settings.delimiter;
    }
    j.prefixes = j.start_prefixes;
    j.prologue_prefixes = j.start_prefixes;
    j.t.ja_delay = settings.cancel_delay;
    const char *resume_option = lw_cups_lookup(&opts, "lwResumeOnError", LW_LEVEL_ARGV);
    char mode[32] = "";
    bool stream_requested = lwb_uri_option(options, "mode", mode, sizeof(mode)) && lw_str_ieq(mode, "stream");
    j.paced = settings.language == LW_LANGUAGE_ZPL && !option_false(resume_option) && !stream_requested;
    /* Vorauslauf (zwei Formate im Drucker); lookahead=0 in der URI: immer nur eines (wie bis 2026). */
    char lookahead_text[16] = "";
    j.lookahead = !(lwb_uri_option(options, "lookahead", lookahead_text, sizeof(lookahead_text)) &&
                    option_false(lookahead_text));
    if (j.paced && !j.lookahead)
        message("DEBUG", "Vorauslauf ausgeschaltet (lookahead=0): immer nur ein Format im Drucker.");
    if (!j.paced) {
        message("DEBUG", "Auftrag wird am Stück gesendet (%s).",
                settings.language != LW_LANGUAGE_ZPL ? lw_language_name(settings.language)
                                                     : (stream_requested ? "mode=stream" : "lwResumeOnError=False"));
    }
    /* Nachdruck nach Etiketten-/Farbbandende: Auftragsoption lwReprintAfterError=N (darin auch der
     * Warteschlangen-Standard lwReprintAfterError-default, den cupsd jedem Auftrag mitgibt; Name ohne
     * Groß-/Kleinschreibung) hat Vorrang vor der URI-Option reprint=N; ohne beides bzw. ungültig 1. */
    j.reprint_setting = LWB_REPRINT_DEFAULT;
    char reprint_text[32];
    if (lwb_uri_option(options, "reprint", reprint_text, sizeof(reprint_text)) &&
        !lwb_parse_reprint_count(reprint_text, &j.reprint_setting))
        message("DEBUG", "Ungültige URI-Option reprint=%s – es gilt %ld.", reprint_text, j.reprint_setting);
    const char *reprint_option = lw_cups_lookup(&opts, "lwReprintAfterError", LW_LEVEL_ARGV);
    if (reprint_option != NULL && !lwb_parse_reprint_count(reprint_option, &j.reprint_setting))
        message("DEBUG", "Ungültige Option lwReprintAfterError=%s – es gilt %ld.", reprint_option, j.reprint_setting);
    if (j.paced)
        message("DEBUG", "Nachdruck nach Etiketten- bzw. Farbbandende: %ld Etikett(en).", j.reprint_setting);
    bool journal_enabled = settings.language == LW_LANGUAGE_ZPL;
    lw_settings_free(&settings);
    lw_cups_options_close(&opts);

    /* --- Eingabe ------------------------------------------------------------------------- */
    input in;
    memset(&in, 0, sizeof(in));
    bool whole_input = false;   /* Eingabe vollständig im Speicher (weitere Kopien ohne Neulesen) */
    lw_buf_init(&in.data);
    lw_buf journal;             /* Auftrag (erste Kopie) für das Druckjournal */
    lw_buf_init(&journal);
    int copies = 1;
    if (argc == 7) {
        in.fd = open(argv[6], O_RDONLY);
        if (in.fd < 0) {
            message("ERROR", "Druckdatei „%s“ nicht lesbar: %s", argv[6], strerror(errno));
            return BACKEND_FAILED;
        }
        copies = atoi(argv[4]);
        if (copies < 1)
            copies = 1;
    } else {
        in.fd = 0;
    }

    int result = BACKEND_OK;
    size_t written = 0;

    /* --- Verbinden ----------------------------------------------------------------------- */
    message("INFO", "Verbinde mit Drucker %s:%d …", j.host, j.port);
    lwb_host_status status;
    bool answered = false;
    int rc = connect_with_retry(&j, &status, &answered, false, NULL);
    if (rc == -2)
        { result = finish_cancelled(&j); goto done; }
    if (rc != 0) {
        message("ERROR", "Drucker %s:%d nicht erreichbar.", j.host, j.port);
        clear_states(&j);
        result = BACKEND_RETRY;
        goto done;
    }
    if (j.paced && !answered) {
        message("WARNING", "Der Drucker beantwortet ~HS nicht – der Auftrag wird ohne Fortsetzen nach "
                           "Papier- oder Farbbandende gesendet.");
        j.paced = false;
    }
    if (j.paced)
        report_reasons(&j, lwb_status_reasons(&status));

    /* --- Daten --------------------------------------------------------------------------- */
    /* Eine Druckdatei (Kopien) ganz einlesen; vom Filter (stdin) nur, was schon da ist – das erste
     * Etikett geht los, sobald es vollständig ist; die Gesamtzahl folgt, sobald das Ende gelesen ist. */
    if (j.paced && argc == 7) {
        while (!in.eof && in.data.len < READ_AHEAD_LIMIT) {
            rc = read_more(&in);
            if (rc == -2)
                { result = finish_cancelled(&j); goto done; }
            if (rc != 0) {
                message("ERROR", "Druckdaten nicht lesbar: %s", strerror(errno));
                clear_states(&j);
                result = BACKEND_FAILED;
                goto done;
            }
        }
        whole_input = in.eof;
    }
    g_input = j.paced ? &in : NULL;
    long labels_seen = 0;         /* Etiketten der schon gesendeten Formate (erste Kopie) */
    bool total_known = false;
    /* Steuerzeichen am Lesestand der Eingabe (j.prefixes: die des Druckers – zurückgehaltene Rohdaten
     * sind noch nicht gesendet). */
    lwb_prefixes in_prefixes = j.start_prefixes;

    for (int copy = 0; copy < copies && result == BACKEND_OK; copy++) {
        if (copy > 0) {
            if (!whole_input) {
                if (lseek(in.fd, 0, SEEK_SET) != 0) {
                    message("ERROR", "Druckdatei für weitere Kopien nicht lesbar.");
                    result = BACKEND_FAILED;
                    break;
                }
                lw_buf_reset(&in.data);
                in.eof = false;
            }
            in.pos = 0;
            in_prefixes = j.start_prefixes;
            if (j.held.len > 0)
                j.held_after = j.start_prefixes;
            else
                j.prefixes = j.start_prefixes;
        }
        for (;;) {
            if (g_cancel)
                { result = finish_cancelled(&j); goto done; }
            if (j.paced)
                pump_input();
            if (in.failed) {
                message("ERROR", "Druckdaten nicht lesbar.");
                result = BACKEND_FAILED;
                break;
            }
            const uint8_t *data = in.data.data + in.pos;
            size_t len = in.data.len - in.pos;
            if (j.paced && copy == 0 && in.eof && !total_known) {
                total_known = true;
                j.labels_total = (labels_seen + count_labels(data, len, in_prefixes)) * copies;
            }
            if (!j.paced) {
                if (len > 0) {
                    rc = send_unpaced(&j, data, len, &written);
                    if (rc == -2)
                        { result = finish_cancelled(&j); goto done; }
                    if (rc != 0) {
                        result = BACKEND_FAILED;
                        break;
                    }
                    if (copy == 0 && journal_enabled)
                        journal_add(&journal, data, len);
                    in.pos += len;
                }
                if (in.eof)
                    break;
            } else {
                size_t seg = 0;
                lwb_prefixes start = in_prefixes;
                lwb_prefixes after = in_prefixes;
                lwb_segment_kind kind = lwb_next_segment(data, len, in.eof, &after, &seg);
                if (kind != LWB_SEGMENT_NONE && lwb_segment_is_download(data, seg, start)) {
                    /* Download (Grafik, Schrift, Firmware) bzw. Binärdaten: keine ~HS-Abfragen mehr
                     * einschieben, der Rest geht am Stück wie bei socket://. */
                    message("DEBUG", "Download- bzw. Binärdaten im Auftrag – Rest wird am Stück gesendet.");
                    rc = ready_for_next(&j, WAIT_DRAIN);
                    if (rc == 0)
                        rc = flush_held(&j);
                    if (rc == -2) {
                        result = finish_cancelled(&j);
                        goto done;
                    }
                    if (rc != 0) {
                        result = BACKEND_FAILED;
                        break;
                    }
                    j.paced = false;
                    g_input = NULL;
                    continue;   /* in.pos bleibt: der Download geht ab hier am Stück */
                }
                if (kind == LWB_SEGMENT_NONE) {
                    if (in.eof)
                        break;
                } else {
                    if (kind == LWB_SEGMENT_FORMAT) {
                        lwb_format_info info;
                        lwb_format_analyze(data, seg, start, &info);
                        j.prologue_closed = true;
                        if (info.prints) {
                            /* Kopie: während des Wartens liest pump_input weiter (Puffer kann wandern). */
                            lw_buf_reset(&j.next);
                            lw_buf_append(&j.next, data, seg);
                            if (j.next.failed) {
                                message("ERROR", "Zu wenig Speicher für ein Etikett.");
                                result = BACKEND_FAILED;
                                break;
                            }
                            rc = send_format_paced(&j, start, after, info.quantity);
                            if (rc == 0 && copy == 0)
                                labels_seen += info.quantity;
                        } else {
                            rc = send_or_hold_raw(&j, data, seg, start, after, true);
                        }
                    } else {
                        if (!j.prologue_closed && copy == 0) {
                            if (j.prologue.len + seg <= PROLOGUE_LIMIT) {
                                lw_buf_append(&j.prologue, data, seg);
                                j.prologue_prefixes = after;
                            }
                        }
                        rc = send_or_hold_raw(&j, data, seg, start, after, false);
                    }
                    if (rc == -2)
                        { result = finish_cancelled(&j); goto done; }
                    if (rc != 0) {
                        result = BACKEND_FAILED;
                        break;
                    }
                    if (copy == 0 && journal_enabled)
                        journal_add(&journal, data, seg);
                    in.pos += seg;
                    in_prefixes = after;
                    continue;
                }
            }
            rc = read_more(&in);
            if (rc == -2)
                { result = finish_cancelled(&j); goto done; }
            if (rc != 0) {
                message("ERROR", "Druckdaten nicht lesbar: %s", strerror(errno));
                result = BACKEND_FAILED;
                break;
            }
        }
    }

    if (result == BACKEND_OK && j.paced) {
        /* Zurückgehaltene Rohdaten am Ende erst, wenn alles gedruckt ist (sie sollen nicht zwischen
         * den Formaten im Drucker liegen), dann die letzte Prüfung. */
        rc = 0;
        if (j.held.len > 0) {
            rc = ready_for_next(&j, WAIT_DRAIN);
            if (rc == 0)
                rc = flush_held(&j);
        }
        if (rc == 0)
            rc = ready_for_next(&j, WAIT_FINAL);
        if (rc == -2)
            { result = finish_cancelled(&j); goto done; }
        if (rc != 0) {
            result = BACKEND_FAILED;
        } else {
            if (j.session_armed)
                delete_marker(&j);
            if (j.labels_uncertain > 0)
                message("WARNING", "%ld Etiketten gesendet – bis zu %ld davon nach einem Verbindungsabbruch "
                                   "möglicherweise nicht gedruckt; bitte nachzählen.",
                        j.labels_done, j.labels_uncertain);
            else if (j.labels_done > 0 && j.reprints_done > 0)
                message("INFO", "Alle %ld Etiketten gedruckt, dazu %ld Nachdruck(e) nach Etiketten- bzw. Farbbandende.",
                        j.labels_done, j.reprints_done);
            else if (j.labels_done > 0)
                message("INFO", "Alle %ld Etiketten gedruckt.", j.labels_done);
        }
    }
    if (result != BACKEND_OK && j.labels_done > 0)
        message("ERROR", "Verbindung zum Drucker verloren – %ld Etiketten wurden gedruckt.", j.labels_done);
    clear_states(&j);
    if (j.fd >= 0)
        shutdown(j.fd, SHUT_WR);

done:
    g_input = NULL;
    close_connection(&j);
    /* Druckjournal (nach dem Trennen: die Warteschlange wartet nicht auf den Drucker). Nur, wenn
     * Auftragsdaten beim Drucker ankamen – ein nicht erreichbarer Drucker (CUPS wiederholt) nicht. */
    if (journal_enabled && journal.len > 0 && j.data_sent) {
        const char *status = j.cancelled ? "cancelled" : (result == BACKEND_OK ? "completed" : "failed");
        long printed = (result == BACKEND_OK && !j.cancelled && !j.paced) ? -1 : j.labels_done;
        write_journal(&j, argv, journal.data, journal.len, copies, printed, status);
    }
    lw_buf_free(&journal);
    history_free(&j);
    while (j.flight_count > 0)
        flight_pop(&j);
    resend_free(&j);
    if (in.fd > 0)
        close(in.fd);
    lw_buf_free(&in.data);
    lw_buf_free(&j.rx);
    lw_buf_free(&j.prologue);
    lw_buf_free(&j.next);
    lw_buf_free(&j.held);
    return result;
}
