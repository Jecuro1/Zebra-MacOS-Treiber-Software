/*
 * lwb_core.h – Reine Logik des CUPS-Backends „labelwerk“ (ohne Ein-/Ausgabe, unter Linux getestet).
 *
 * Das Backend schickt einen Auftrag nicht wie `socket` in einem Stück an den Drucker, sondern
 * Etikett für Etikett (ARCHITECTURE.md §10 „Backend labelwerk“):
 *
 *   - lwb_next_segment zerlegt den Datenstrom in Rohdaten außerhalb von Formaten (Auftragskopf mit
 *     ~SD, ~TA, ~JA …) und vollständige Formate ^XA … ^XZ – mit den Steuerzeichen des Auftrags
 *     (eigene Zeichen „Intern“, Wechsel per ^CC/~CC, ^CT/~CT, ^CD/~CD im Datenstrom) und ohne
 *     Fehltreffer in Binärdaten von ^GFB;
 *   - lwb_format_analyze erkennt, ob ein Format druckt und wie viele Etiketten (^PQ);
 *   - lwb_format_with_quantity setzt die Menge eines Formats neu; lwb_format_pq/lwb_format_with_pq
 *     lesen bzw. ersetzen alle ^PQ-Parameter (und ^XB) – für Nachdrucke (lwb_pq_for_reprint: ohne
 *     Pause) und die Wiederholung nach einem Neustart (lwb_pq_for_resend: Pausen/Schnitte bleiben
 *     an ihrer Stelle im Auftrag);
 *   - lwb_parse_host_status liest die Antwort auf ~HS (drei STX…ETX-Zeilen, wie
 *     LabelWerkStatus.HostStatusParser) aus einem Empfangspuffer, auch zwischen fremden Antworten;
 *   - lwb_parse_uri zerlegt labelwerk://host[:port][/][?optionen].
 *
 * Copyright (c) LabelWerk-Projekt. Zebra ist eine Marke der Zebra Technologies Corp.
 */

#ifndef LWB_CORE_H
#define LWB_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "lw_util.h"

/** Standardport der Zebra-Netzwerkdrucker (Rohdaten). */
#define LWB_DEFAULT_PORT 9100

/** Steuerzeichen des ZPL-Datenstroms (^ ~ , oder eigene Zeichen 33…126). */
typedef struct lwb_prefixes {
    uint8_t format;     /* ^ */
    uint8_t control;    /* ~ */
    uint8_t delimiter;  /* , */
} lwb_prefixes;

/** Standardzeichen ^ ~ ,. */
lwb_prefixes lwb_prefixes_standard(void);

/** Art eines Abschnitts des Datenstroms. */
typedef enum lwb_segment_kind {
    LWB_SEGMENT_NONE = 0,   /* noch kein vollständiger Abschnitt – mehr Daten lesen */
    LWB_SEGMENT_RAW,        /* Daten außerhalb eines Formats (sofort senden) */
    LWB_SEGMENT_FORMAT      /* vollständiges Format ^XA … ^XZ (samt folgendem Zeilenende) */
} lwb_segment_kind;

/**
 * Nächster Abschnitt am Anfang von data[0, len).
 *
 * `prefixes` sind die am Anfang gültigen Steuerzeichen; nach einem gelieferten Abschnitt enthält
 * es die an dessen Ende gültigen (Wechsel per ^CC/~CC, ^CT/~CT, ^CD/~CD). `final` = es folgen keine
 * Daten mehr: Dann wird nie LWB_SEGMENT_NONE geliefert, solange len > 0 ist, und ein
 * unvollständiges Format kommt als Rohdaten. Ohne `final` liefert die Funktion LWB_SEGMENT_NONE,
 * wenn der Abschnitt noch nicht vollständig ist (z. B. ^XA ohne ^XZ oder ein abgeschnittener
 * Befehlsname am Ende).
 */
lwb_segment_kind lwb_next_segment(const uint8_t *data, size_t len, bool final, lwb_prefixes *prefixes,
                                  size_t *segment_len);

/** Ergebnis von lwb_format_analyze. */
typedef struct lwb_format_info {
    bool prints;        /* druckt Etiketten (Feld- oder Grafikbefehle, kein ^DF) */
    long quantity;      /* Etiketten laut ^PQ (mindestens 1; 0, wenn das Format nicht druckt) */
    bool has_quantity;  /* ^PQ vorhanden */
} lwb_format_info;

/**
 * Enthält der Abschnitt Daten, in die das Backend keine ~HS-Abfrage einschieben darf? Das sind
 * Downloads (~DG, ~DY, ~DB, ~DS, ~DT, ~DU, ~DN: deren Daten können Binärdaten mit „^XA“ enthalten)
 * und Binärdaten außerhalb von ^GFB (Bytes < 0x09 bzw. 0x0E…0x1F, z. B. eine Firmware). Solche
 * Aufträge sendet das Backend ab dieser Stelle am Stück.
 */
bool lwb_segment_is_download(const uint8_t *data, size_t len, lwb_prefixes prefixes);

/** Wertet ein Format aus (Steuerzeichen am Formatanfang in `prefixes`). */
void lwb_format_analyze(const uint8_t *data, size_t len, lwb_prefixes prefixes, lwb_format_info *info);

/**
 * Schreibt das Format mit der Menge `quantity` nach `out` (ersetzt den ersten Wert von ^PQ bzw.
 * fügt ^PQ vor ^XZ ein). Liefert false bei Speicherfehler oder wenn das Format kein ^XZ hat.
 */
bool lwb_format_with_quantity(const uint8_t *data, size_t len, lwb_prefixes prefixes, long quantity,
                              lw_buf *out);

/**
 * ^PQq,p,r,o eines Formats samt ^XB. Mit p > 0 pausiert der Drucker (o = N) bzw. schneidet ohne
 * Pause (o = Y, Schneidemodus) nach je p Etiketten und – beobachtet am ZD421, nicht dokumentiert –
 * am Ende der Menge q. ^XB unterdrückt im Schneidemodus Schnitt und Rückzug am Formatende
 * (ARCHITECTURE.md §8 „Pausieren/Schneiden alle N“).
 */
typedef struct lwb_pq {
    long quantity;      /* q, mindestens 1 */
    long group;         /* p, 0 = ohne Pause/Schnitt */
    long replicates;    /* r */
    bool override;      /* o = Y */
    bool hold;          /* ^XB im Format */
} lwb_pq;

/** Liest ^PQ und ^XB eines Formats (ohne ^PQ: Menge 1, sonst alles 0). */
void lwb_format_pq(const uint8_t *data, size_t len, lwb_prefixes prefixes, lwb_pq *pq);

/**
 * Schreibt das Format mit den ^PQ-Werten `pq` nach `out`: ersetzt die ganze Parameterliste des
 * ersten ^PQ (bzw. fügt ^PQ vor ^XZ ein) als `^PQq` (p, r = 0, o = N) oder `^PQq,p,r,o`; ohne
 * `pq->hold` entfällt ein ^XB des Formats (samt Zeilenende), mit bleibt es (wird nicht ergänzt).
 * Liefert false bei Speicherfehler oder wenn das Format kein ^XZ hat.
 */
bool lwb_format_with_pq(const uint8_t *data, size_t len, lwb_prefixes prefixes, const lwb_pq *pq, lw_buf *out);

/**
 * ^PQ für einen Nachdruck von `quantity` Etiketten aus einem Format mit `format`: Ein Nachdruck
 * pausiert nie (Pause bzw. ohne p: `^PQk`) und wird im Schneidemodus geschnitten und ausgegeben
 * (o = Y mit p > 0: `^PQk,k,0,Y` ohne ^XB).
 */
lwb_pq lwb_pq_for_reprint(const lwb_pq *format, long quantity);

/**
 * Restliche `remaining` Etiketten eines Formats `format` nach einem Neustart des Druckers erneut
 * senden, ohne die Pausen bzw. Schnitte zu verschieben: Liegt der Stand (q − remaining) nicht auf
 * einer Grenze von p, zuerst bis zur nächsten Grenze (`^PQx,x,0,o`, ohne ^XB), dann der Rest mit dem
 * ursprünglichen p (und ^XB). Liefert die Zahl der Formate (1 oder 2) in `pieces`.
 */
size_t lwb_pq_for_resend(const lwb_pq *format, long remaining, lwb_pq pieces[2]);

/** Felder der ~HS-Antwort, die das Backend braucht. */
typedef struct lwb_host_status {
    /* Zeile 1: aaa,b,c,dddd,eee,f,g,h,iii,j,k,l */
    bool paper_out;
    bool paused;
    int formats_in_buffer;
    bool buffer_full;
    bool partial_format;
    bool corrupt_ram;
    bool under_temperature;
    bool over_temperature;
    /* Zeile 2: mmm,n,o,p,q,r,s,t,uuuuuuuu,v,www */
    bool head_open;
    bool ribbon_out;
    bool thermal_transfer;  /* Thermotransfer gewählt: nur dann zählt „Farbband leer“ */
    bool label_waiting;     /* Etikett wartet auf Entnahme (Spendemodus) */
    long labels_remaining;
} lwb_host_status;

/**
 * Sucht die erste vollständige ~HS-Antwort in data[0, len). Liefert true und in `consumed` die
 * Länge bis einschließlich der Antwort (Zeile 3 und CR LF, soweit vorhanden). Ohne vollständige
 * Antwort false; `consumed` nennt dann die Bytes, die sicher verworfen werden können (fremde
 * Antworten, Rauschen vor einem möglichen Anfang).
 */
bool lwb_parse_host_status(const uint8_t *data, size_t len, lwb_host_status *status, size_t *consumed);

/**
 * Sucht in data[0, len) die erste vollständige ^HW-Antwort (STX … ETX mit „DIR“- bzw.
 * „bytes free“-Zeile; andere Rahmen wie ~HS-Antworten werden übersprungen) und prüft, ob sie die
 * Datei `name` (z. B. „R:LWJOB.GRF“) als Eintrag („*R:LWJOB.GRF  1“) enthält. Liefert 1 =
 * vorhanden, 0 = nicht vorhanden, -1 = noch keine vollständige Antwort. `consumed` nennt die Bytes,
 * die verworfen werden können (bei -1 nur die sicher fremden).
 */
int lwb_parse_directory(const uint8_t *data, size_t len, const char *name, size_t *consumed);

/** Gründe, aus denen der Drucker nicht druckt (CUPS printer-state-reasons). */
enum {
    LWB_REASON_MEDIA_EMPTY = 1u << 0,   /* Papier/Etiketten leer   → media-empty-error */
    LWB_REASON_RIBBON_EMPTY = 1u << 1,  /* Farbband leer (nur Thermotransfer) → marker-supply-empty-error */
    LWB_REASON_COVER_OPEN = 1u << 2,    /* Druckkopf offen         → cover-open-error */
    LWB_REASON_PAUSED = 1u << 3         /* Pause am Drucker        → other-warning (siehe labelwerk.c) */
};

unsigned lwb_status_reasons(const lwb_host_status *status);

/** Der Drucker hat nichts mehr zu tun: keine Formate im Puffer, keine Restetiketten, kein Fehler. */
bool lwb_status_idle(const lwb_host_status *status);

/**
 * Zerlegt eine Geräte-URI labelwerk://host[:port][/pfad][?optionen]. IPv6 in eckigen Klammern,
 * Zone als %25 (wird zu %). Ohne Port gilt LWB_DEFAULT_PORT. `options` erhält den Text nach „?“
 * (leer ohne). Liefert false bei fehlendem Host, ungültigem Port oder zu kleinen Puffern.
 */
bool lwb_parse_uri(const char *uri, char *host, size_t host_size, int *port, char *options,
                   size_t options_size);

/**
 * Wert einer Option „name=wert“ aus einer Optionsliste „a=1&b=2“ bzw. „a=1+b=2“ (CUPS-Stil);
 * false, wenn sie fehlt.
 */
bool lwb_uri_option(const char *options, const char *name, char *value, size_t value_size);

/* ------------------------------------------------------------------------------------------ */
/* Nachdruck nach Etiketten- bzw. Farbbandende (ARCHITECTURE.md §10 „Nachdruck“)              */
/* ------------------------------------------------------------------------------------------ */

/** Nachdrucke ohne Angabe (URI-Option `reprint`, Auftragsoption `lwReprintAfterError`). */
#define LWB_REPRINT_DEFAULT 1
/** Höchstzahl der Nachdrucke je Fehler. */
#define LWB_REPRINT_MAX 99

/**
 * Liest die Zahl der Nachdrucke („2“, „ 3 “, „Custom.5“; „None“/„Off“/„False“/„Keins“ = 0).
 * Werte über LWB_REPRINT_MAX werden begrenzt. false bei ungültigem Text (Wert bleibt).
 */
bool lwb_parse_reprint_count(const char *text, long *count);

/**
 * Vom offenen Format (Menge `quantity`) fertig gedruckte Etiketten laut ~HS, wenn gerade ein
 * Fehler eintritt: Format noch im Empfangspuffer → 0; Restetiketten > 0 → Menge − Rest (das
 * unterbrochene Etikett zählt nicht – es wiederholt der Drucker wegen ^JZY selbst); nichts mehr
 * im Puffer → die ganze Menge. Nicht vollständig gesendet (`written` = false) → 0.
 */
long lwb_completed_in_format(const lwb_host_status *status, long quantity, bool written);

/* ------------------------------------------------------------------------------------------ */
/* Vorauslauf: Formate im Drucker (ARCHITECTURE.md §10 „Vorauslauf“)                          */
/* ------------------------------------------------------------------------------------------ */

/**
 * Höchstzahl druckender Formate, die das Backend gleichzeitig im Drucker hat: eines, das druckt,
 * und eines, das im Empfangspuffer wartet. Das wartende Format sorgt dafür, dass der Puffer zwischen
 * zwei Etiketten nie leer ist – sonst hält ein Zebra jedes Etikett für das Auftragsende (im
 * Abreißmodus Vorschub an die Abreißkante und Rückzug vor dem nächsten). Mehr als eines wartet nie:
 * Was nach einem Fehler schon im Drucker liegt, druckt vor einem Nachdruck.
 */
#define LWB_LOOKAHEAD 2

/** Was das Backend über ein gesendetes druckendes Format weiß. */
typedef struct lwb_flight_state {
    long quantity;      /* gesendete Menge (^PQ), mindestens 1 */
    long remaining;     /* zuletzt gemeldete Restetiketten (gültig mit `started`) */
    bool started;       /* der Drucker druckt es (bzw. hat es begonnen) */
    bool queued;        /* im Empfangspuffer gesehen („formats in receive buffer“ ≥ 1) */
    long queued_rest;   /* Rest des älteren in der letzten Antwort, die es (hinter ihm) im Puffer zeigte */
    bool fresh;         /* gesendet, seither noch keine ~HS-Antwort ausgewertet */
    int idle_seen;      /* Antworten in Folge „nicht im Puffer, kein Rest“, ohne dass es begonnen hat */
    long long idle_since; /* Zeitpunkt (ms) der ersten dieser Antworten */
    bool with_settings; /* mit nicht druckenden Formaten davor gesendet (zählen evtl. selbst im Puffer) */
    bool unconfirmed;   /* nach einem Verbindungsabbruch nicht gezeigt, dass es ankam (evtl. verloren) */
} lwb_flight_state;

/**
 * Ein Format, das nie als druckend gesehen wurde, gilt erst als fertig, wenn mindestens zwei Antworten in
 * Folge „Puffer leer, kein Rest“ melden, die mindestens so viele Millisekunden auseinanderliegen: Zwischen
 * dem Verlassen des Empfangspuffers und dem ersten gemeldeten Rest bereitet der Drucker das Format vor
 * (Grafik aufbauen) – eine einzelne Antwort darin sähe „fertig“. Wie früher „zweimal leer“ im Abstand der
 * Abfrage (200 ms).
 */
#define LWB_IDLE_CONFIRM_MS 200

/**
 * Wertet eine ~HS-Antwort für die gesendeten Formate flights[0, count) aus (älteste zuerst, höchstens
 * LWB_LOOKAHEAD, flights[0] begonnen, sobald ein zweites gesendet ist). Liefert die Zahl der vorderen
 * Formate, die fertig gedruckt sind (der Aufrufer entfernt sie); aktualisiert Restetiketten und
 * Merker der übrigen.
 *
 * Grundlage (~HS, ZPL-Handbuch): „formats in receive buffer“ zählt empfangene, noch nicht begonnene
 * Formate, „labels remaining in batch“ die Restetiketten der laufenden ^PQ-Menge (das unterbrochene
 * Etikett zählt mit). Weil höchstens ein Format wartet, gilt: Formate im Puffer > 0 ⇒ das jüngste
 * wartet, das ältere druckt (Rest > 0) bzw. ist fertig (Rest 0). Puffer leer und Rest > 0 ⇒ das jüngere
 * druckt (das ältere ist fertig) nur auf direkten Beleg: Der Rest ist größer als der zuletzt dem älteren
 * zugerechnete (ein Rest wächst nie – ein größerer gehört einem neuen Format), oder das jüngere wurde im
 * Puffer gesehen und der Rest ist seine volle Menge, mindestens der Rest des älteren, als es zuletzt
 * wartete (`queued_rest`; ein Drucker, der ein wartendes Format an einer Etikettengrenze des älteren schon
 * vorbereitet, meldet dann weniger). Sonst bleibt es offen (das jüngere evtl. noch nicht gezählt bzw.
 * eine verspätete Antwort); das ältere rechnet dann mit diesem Rest (nie zu viele Etiketten als
 * gedruckt). Ein gerade
 * gesendetes Format zählt der Drucker evtl. erst später (`fresh`); ein Format, das nie als druckend
 * gesehen wurde, gilt erst nach zwei Antworten „Puffer leer, kein Rest“ in Folge, die mindestens
 * `idle_confirm_ms` auseinanderliegen (`now_ms`: Zeitpunkt dieser Antwort), als fertig (`idle_seen`).
 */
size_t lwb_flights_apply(lwb_flight_state *flights, size_t count, const lwb_host_status *status, long long now_ms,
                         long idle_confirm_ms);

/**
 * Wie lwb_flights_apply; zusätzlich erkennt sie, was über den Drucker belegt ist: `*waiting_counted` = er
 * zählt ein Format, das hinter einem druckenden wartet, unter „formats in receive buffer“ (wie das
 * ZPL-Handbuch es beschreibt). Belegt ist das, wenn eine Antwort das jüngere Format im Puffer zeigt, während
 * das ältere noch druckt (Puffer > 0, Rest > 0) und mit dem jüngeren kein nicht druckendes Format gesendet
 * wurde, das selbst im Puffer zählen könnte (`with_settings`) – dann setzt die Funktion `*waiting_counted`.
 * Der Aufrufer merkt es sich für den Auftrag (nur, um den Vorauslauf nicht abzuschalten,
 * check_waiting_counted).
 *
 * Den offenen Fall (Puffer leer, Rest > 0, das jüngere nie im Puffer gesehen, Rest ≤ dem des älteren)
 * entscheidet der Beleg bewusst nicht: Ein Drucker, der ein gerade empfangenes Format erst nach einer
 * Weile verbucht (länger als eine Abfrage), zeigt dasselbe, während das ältere noch druckt, und ein
 * einzelner falscher Beleg wirkte sonst für den ganzen Auftrag (drittes Format im Drucker, falscher
 * Nachdruck, beim Neustart fehlende Etiketten ohne Warnung). Ohne direkten Beleg kostet eine verspätete
 * Antwort höchstens einen Vorschub (ARCHITECTURE.md §10 „Vorauslauf“).
 */
size_t lwb_flights_update(lwb_flight_state *flights, size_t count, const lwb_host_status *status, long long now_ms,
                          long idle_confirm_ms, bool *waiting_counted);

/**
 * Bleibt nach lwb_flights_apply bzw. lwb_flights_update der offene Fall (zwei Formate, das ältere
 * begonnen, das jüngere nicht – kein direkter Beleg: evtl. im Puffer gesehen, aber ein Rest, der nicht
 * seine volle Menge ist, kann auch noch dem älteren gehören –, Puffer leer, 0 < Rest ≤ Menge des
 * jüngeren)? Dann ist unklar, ob noch das ältere druckt (mit diesem Rest) oder schon das jüngere – ein
 * Drucker, der das jüngere (noch) nicht zählt bzw. schon vorbereitet, sieht genauso aus wie eine
 * verspätete Antwort. Beim
 * Nachdruck und nach einem Neustart rechnet der Aufrufer dann mit beiden Möglichkeiten
 * (lwb_reprint_certain; ARCHITECTURE.md §10 „Vorauslauf“).
 */
bool lwb_flights_open_pair(const lwb_flight_state *flights, size_t count, const lwb_host_status *status);

/**
 * Nachdruck, wenn beim Fehler offen ist, ob `low` oder `high` Etiketten fertig waren (lwb_flights_open_pair):
 * so viele der `setting` zuletzt fertigen gehören in beiden Fällen dazu – die letzten davon bis `low`.
 * Nur sie nachdrucken; nie eines, das in einem der Fälle nicht dazugehört (falscher Inhalt). Mit
 * `high` = `low` einfach min(setting, low).
 */
long lwb_reprint_certain(long low, long high, long setting);

/**
 * Ist noch ein Format zu bestätigen (Puffer leer, kein Rest, aber ein Format im Drucker, das nie als
 * druckend gesehen wurde – fertig oder in Vorbereitung)? Bei einem Fehler steht der Drucker; weitere
 * Abfragen bestätigen es nach `idle_confirm_ms`, ohne dass sich etwas ändert.
 */
bool lwb_flights_settling(size_t count, const lwb_host_status *status);

/**
 * Darf das nächste Format gesendet werden (ohne Fehler bzw. Pause, das prüft der Aufrufer)? Ohne
 * Format im Drucker: wenn der Drucker leer ist. Mit einem: sobald es druckt und nichts im Puffer
 * wartet (Formate im Puffer = 0, Rest > 0) – dann wartet das neue, während das vorige druckt.
 */
bool lwb_flights_slot(const lwb_flight_state *flights, size_t count, const lwb_host_status *status);

/** Schon fertig gedruckte Etiketten eines Formats (Menge − Rest, sobald es begonnen hat). */
long lwb_flight_printed(const lwb_flight_state *flight);

/** Fertig gedruckte Etiketten eines Formats: Etiketten first … first+count−1 des Auftrags. */
typedef struct lwb_label_run {
    long first;
    long count;
} lwb_label_run;

/** Teil eines Nachdrucks: `count` Etiketten aus dem Format runs[run]. */
typedef struct lwb_reprint_slice {
    size_t run;
    long count;
} lwb_reprint_slice;

/**
 * Wählt die Etiketten anchor−count … anchor−1 (die letzten `count` vor dem Fehler, in
 * ursprünglicher Reihenfolge) aus den aufsteigenden `runs`. Aufeinanderfolgende Etiketten eines
 * Formats bilden eine Scheibe (dasselbe Format mit ^PQ = Anzahl). Liefert die Zahl der Scheiben
 * (höchstens `out_size`); fehlen Etiketten in `runs` (nicht mehr gespeichert), werden sie
 * übersprungen.
 */
size_t lwb_reprint_slices(const lwb_label_run *runs, size_t run_count, long anchor, long count,
                          lwb_reprint_slice *out, size_t out_size);

#endif /* LWB_CORE_H */
