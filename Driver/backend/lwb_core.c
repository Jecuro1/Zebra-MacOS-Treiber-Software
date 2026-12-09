/*
 * lwb_core.c – Reine Logik des CUPS-Backends „labelwerk“ (siehe lwb_core.h).
 *
 * Copyright (c) LabelWerk-Projekt. Zebra ist eine Marke der Zebra Technologies Corp.
 */

#include "lwb_core.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define STX 0x02
#define ETX 0x03

lwb_prefixes lwb_prefixes_standard(void)
{
    lwb_prefixes p = { '^', '~', ',' };
    return p;
}

static int upper(int c)
{
    return (c >= 'a' && c <= 'z') ? c - 'a' + 'A' : c;
}

static bool is_command_char(int c)
{
    return c >= 33 && c <= 126;
}

/* ------------------------------------------------------------------------------------------ */
/* Befehlsscanner                                                                             */
/* ------------------------------------------------------------------------------------------ */

/* Ergebnis eines Scanschritts an Position i. */
typedef enum scan_step {
    SCAN_BYTE = 0,      /* gewöhnliches Byte, weiter mit i + 1 */
    SCAN_COMMAND,       /* Befehl erkannt: cmd[0..1], next = Position nach dem Befehl */
    SCAN_INCOMPLETE     /* Befehl am Pufferende abgeschnitten */
} scan_step;

typedef struct scan_result {
    scan_step step;
    bool format;        /* mit Formatzeichen (^) eingeleitet, sonst Steuerzeichen (~) */
    char cmd[3];
    size_t next;
} scan_result;

/*
 * Liest den Befehl an Position i (data[i] ist ein Präfix). Behandelt Präfixwechsel (CC/CT/CD,
 * aktualisiert `p`) und überspringt die Binärdaten von ^GFB (Länge = zweiter Parameter).
 */
static scan_result scan_command(const uint8_t *data, size_t len, size_t i, bool final, lwb_prefixes *p)
{
    scan_result r;
    memset(&r, 0, sizeof(r));
    r.step = SCAN_BYTE;
    r.next = i + 1;
    int c = data[i];
    if (c != p->format && c != p->control)
        return r;
    if (i + 2 >= len) {
        r.step = final ? SCAN_BYTE : SCAN_INCOMPLETE;
        return r;
    }
    r.format = (c == p->format);
    r.cmd[0] = (char)upper(data[i + 1]);
    r.cmd[1] = (char)upper(data[i + 2]);
    r.cmd[2] = '\0';
    r.step = SCAN_COMMAND;
    r.next = i + 3;

    if (r.cmd[0] == 'C' && (r.cmd[1] == 'C' || r.cmd[1] == 'T' || r.cmd[1] == 'D')) {
        if (i + 3 >= len) {
            if (!final)
                r.step = SCAN_INCOMPLETE;
            return r;
        }
        int value = data[i + 3];
        if (is_command_char(value)) {
            if (r.cmd[1] == 'C')
                p->format = (uint8_t)value;
            else if (r.cmd[1] == 'T')
                p->control = (uint8_t)value;
            else
                p->delimiter = (uint8_t)value;
        }
        r.next = i + 4;
        return r;
    }

    if (r.format && r.cmd[0] == 'G' && r.cmd[1] == 'F' && i + 3 < len && upper(data[i + 3]) == 'B') {
        /* ^GFB,b,c,d,<b Binärbytes>: Kopf bis zum vierten Trennzeichen lesen. */
        size_t j = i + 4;
        int delimiters = 0;
        long count = -1;
        long value = 0;
        bool digits = false;
        while (j < len && delimiters < 4) {
            int ch = data[j];
            if (ch == p->delimiter) {
                if (delimiters == 1)
                    count = digits ? value : -1;
                delimiters++;
                value = 0;
                digits = false;
            } else if (ch >= '0' && ch <= '9') {
                if (value < 100000000L)
                    value = value * 10 + (ch - '0');
                digits = true;
            } else if (ch == p->format || ch == p->control) {
                break;   /* kein vollständiger Kopf – wie ein gewöhnlicher Befehl behandeln */
            }
            j++;
        }
        if (delimiters < 4) {
            if (j >= len && !final)
                r.step = SCAN_INCOMPLETE;
            return r;
        }
        if (count < 0)
            return r;
        if ((size_t)count > len - j) {
            if (!final)
                r.step = SCAN_INCOMPLETE;
            else
                r.next = len;
            return r;
        }
        r.next = j + (size_t)count;
    }
    return r;
}

lwb_segment_kind lwb_next_segment(const uint8_t *data, size_t len, bool final, lwb_prefixes *prefixes,
                                  size_t *segment_len)
{
    *segment_len = 0;
    if (len == 0)
        return LWB_SEGMENT_NONE;
    lwb_prefixes p = *prefixes;
    size_t i = 0;

    bool at_format = false;
    /* Rohdaten bis zum nächsten ^XA. */
    while (i < len) {
        lwb_prefixes before = p;
        scan_result r = scan_command(data, len, i, final, &p);
        if (r.step == SCAN_INCOMPLETE) {
            p = before;
            if (i > 0) {
                *segment_len = i;
                *prefixes = p;
                return LWB_SEGMENT_RAW;
            }
            return LWB_SEGMENT_NONE;
        }
        if (r.step == SCAN_COMMAND && r.format && r.cmd[0] == 'X' && r.cmd[1] == 'A') {
            p = before;
            if (i > 0) {
                *segment_len = i;
                *prefixes = p;
                return LWB_SEGMENT_RAW;
            }
            at_format = true;
            i = r.next;
            break;
        }
        i = r.next;
    }
    if (!at_format) {
        *segment_len = len;
        *prefixes = p;
        return LWB_SEGMENT_RAW;
    }

    /* Format bis ^XZ (Präfixwechsel innerhalb des Formats gelten sofort). */
    while (i < len) {
        scan_result r = scan_command(data, len, i, final, &p);
        if (r.step == SCAN_INCOMPLETE)
            break;
        if (r.step == SCAN_COMMAND && r.format && r.cmd[0] == 'X' && r.cmd[1] == 'Z') {
            size_t end = r.next;
            if (end < len && data[end] == '\r')
                end++;
            if (end < len && data[end] == '\n')
                end++;
            *segment_len = end;
            *prefixes = p;
            return LWB_SEGMENT_FORMAT;
        }
        i = r.next > len ? len : r.next;
    }
    if (final) {
        *segment_len = len;
        *prefixes = p;
        return LWB_SEGMENT_RAW;
    }
    return LWB_SEGMENT_NONE;
}

/* ------------------------------------------------------------------------------------------ */
/* Formate                                                                                    */
/* ------------------------------------------------------------------------------------------ */

/* Befehle, mit denen ein Format etwas druckt (Felder, Grafiken, Barcodes über ^FD …). */
static bool is_printing_command(const char *cmd)
{
    static const char *const printing[] = { "FO", "FT", "FD", "FV", "GF", "GB", "GC", "GD", "GE", "XG", "XF", NULL };
    for (size_t k = 0; printing[k] != NULL; k++) {
        if (cmd[0] == printing[k][0] && cmd[1] == printing[k][1])
            return true;
    }
    return false;
}

/* Liest eine Dezimalzahl ab data[i]; liefert die Position danach (i, wenn keine Ziffer folgt). */
static size_t read_number(const uint8_t *data, size_t len, size_t i, long *value)
{
    long v = 0;
    size_t j = i;
    while (j < len && data[j] >= '0' && data[j] <= '9') {
        if (v < 100000000L)
            v = v * 10 + (data[j] - '0');
        j++;
    }
    *value = v;
    return j;
}

bool lwb_segment_is_download(const uint8_t *data, size_t len, lwb_prefixes prefixes)
{
    size_t i = 0;
    while (i < len) {
        int c = data[i];
        if (c < 0x09 || (c >= 0x0E && c < 0x20)) {
            /* STX/ETX kommen in ZPL-Aufträgen nicht vor; alles andere Binäre auch nicht. */
            return true;
        }
        scan_result r = scan_command(data, len, i, true, &prefixes);
        if (r.step == SCAN_COMMAND && !r.format && r.cmd[0] == 'D' &&
            (r.cmd[1] == 'G' || r.cmd[1] == 'Y' || r.cmd[1] == 'B' || r.cmd[1] == 'S' || r.cmd[1] == 'T' ||
             r.cmd[1] == 'U' || r.cmd[1] == 'N'))
            return true;
        i = r.next > len ? len : r.next;
    }
    return false;
}

void lwb_format_analyze(const uint8_t *data, size_t len, lwb_prefixes prefixes, lwb_format_info *info)
{
    memset(info, 0, sizeof(*info));
    bool stores = false;
    long quantity = 1;
    size_t i = 0;
    while (i < len) {
        scan_result r = scan_command(data, len, i, true, &prefixes);
        if (r.step == SCAN_COMMAND && r.format) {
            if (is_printing_command(r.cmd))
                info->prints = true;
            if (r.cmd[0] == 'D' && r.cmd[1] == 'F')
                stores = true;
            if (r.cmd[0] == 'P' && r.cmd[1] == 'Q' && !info->has_quantity) {
                long value = 0;
                size_t end = read_number(data, len, r.next, &value);
                info->has_quantity = true;
                quantity = (end > r.next && value > 0) ? value : 1;
            }
        }
        i = r.next > len ? len : r.next;
    }
    if (stores)
        info->prints = false;
    info->quantity = info->prints ? quantity : 0;
}

bool lwb_format_with_quantity(const uint8_t *data, size_t len, lwb_prefixes prefixes, long quantity,
                              lw_buf *out)
{
    if (quantity < 1)
        quantity = 1;
    lw_buf_reset(out);
    size_t i = 0;
    size_t pq_start = 0, pq_end = 0, xz = 0;
    bool have_pq = false, have_xz = false;
    uint8_t format_prefix = prefixes.format;
    while (i < len) {
        lwb_prefixes before = prefixes;
        scan_result r = scan_command(data, len, i, true, &prefixes);
        if (r.step == SCAN_COMMAND && r.format) {
            if (r.cmd[0] == 'P' && r.cmd[1] == 'Q' && !have_pq) {
                long value = 0;
                have_pq = true;
                pq_start = r.next;
                pq_end = read_number(data, len, r.next, &value);
            } else if (r.cmd[0] == 'X' && r.cmd[1] == 'Z') {
                have_xz = true;
                xz = i;
                format_prefix = before.format;
                break;
            }
        }
        i = r.next > len ? len : r.next;
    }
    if (!have_xz)
        return false;
    if (have_pq) {
        lw_buf_append(out, data, pq_start);
        lw_buf_printf(out, "%ld", quantity);
        lw_buf_append(out, data + pq_end, len - pq_end);
    } else {
        lw_buf_append(out, data, xz);
        lw_buf_printf(out, "%cPQ%ld\n", format_prefix, quantity);
        lw_buf_append(out, data + xz, len - xz);
    }
    return !out->failed;
}

/* Liest die Parameter von ^PQ ab data[i] (direkt nach „PQ“) mit dem Trennzeichen `delimiter`;
 * liefert das Ende der Parameterliste (höchstens fünf Parameter q,p,r,o,e). */
static size_t read_pq(const uint8_t *data, size_t len, size_t i, lwb_prefixes p, lwb_pq *pq)
{
    long values[3] = { 0, 0, 0 };
    bool override = false;
    size_t j = i;
    for (int index = 0; index < 5; index++) {
        size_t start = j;
        while (j < len && data[j] != p.delimiter && data[j] != p.format && data[j] != p.control &&
               data[j] != '\r' && data[j] != '\n')
            j++;
        size_t k = start;
        while (k < j && data[k] == ' ')
            k++;
        if (index < 3)
            read_number(data, j, k, &values[index]);
        else if (index == 3)
            override = k < j && upper(data[k]) == 'Y';
        if (j >= len || data[j] != p.delimiter || index == 4)
            break;
        j++;   /* Trennzeichen */
    }
    pq->quantity = values[0] > 0 ? values[0] : 1;
    pq->group = values[1];
    pq->replicates = values[2];
    pq->override = override;
    return j;
}

/* Lage von ^PQ, ^XB und ^XZ in einem Format. */
typedef struct pq_layout {
    bool have_pq, have_xb, have_xz;
    size_t pq_start, pq_end;   /* Parameterliste */
    size_t xb_start, xb_end;   /* ^XB samt Zeilenende */
    size_t xz;
    uint8_t xz_prefix;         /* Formatzeichen vor ^XZ */
    uint8_t delimiter;         /* Trennzeichen bei ^PQ bzw. ^XZ */
    lwb_pq pq;
} pq_layout;

static void scan_pq_layout(const uint8_t *data, size_t len, lwb_prefixes prefixes, pq_layout *l)
{
    memset(l, 0, sizeof(*l));
    l->pq.quantity = 1;
    l->delimiter = prefixes.delimiter;
    size_t i = 0;
    while (i < len) {
        lwb_prefixes before = prefixes;
        scan_result r = scan_command(data, len, i, true, &prefixes);
        if (r.step == SCAN_COMMAND && r.format) {
            if (r.cmd[0] == 'P' && r.cmd[1] == 'Q' && !l->have_pq) {
                l->have_pq = true;
                l->pq_start = r.next;
                l->pq_end = read_pq(data, len, r.next, prefixes, &l->pq);
                l->delimiter = prefixes.delimiter;
                i = l->pq_end;
                continue;
            }
            if (r.cmd[0] == 'X' && r.cmd[1] == 'B' && !l->have_xb) {
                size_t end = r.next;
                if (end < len && data[end] == '\r')
                    end++;
                if (end < len && data[end] == '\n')
                    end++;
                l->have_xb = true;
                l->pq.hold = true;
                l->xb_start = i;
                l->xb_end = end;
            } else if (r.cmd[0] == 'X' && r.cmd[1] == 'Z') {
                l->have_xz = true;
                l->xz = i;
                l->xz_prefix = before.format;
                if (!l->have_pq)
                    l->delimiter = before.delimiter;
                return;
            }
        }
        i = r.next > len ? len : r.next;
    }
}

void lwb_format_pq(const uint8_t *data, size_t len, lwb_prefixes prefixes, lwb_pq *pq)
{
    pq_layout l;
    scan_pq_layout(data, len, prefixes, &l);
    *pq = l.pq;
}

static void append_pq_parameters(lw_buf *out, const lwb_pq *pq, uint8_t delimiter)
{
    long quantity = pq->quantity < 1 ? 1 : pq->quantity;
    if (pq->group <= 0 && pq->replicates <= 0 && !pq->override)
        lw_buf_printf(out, "%ld", quantity);
    else
        lw_buf_printf(out, "%ld%c%ld%c%ld%c%c", quantity, (char)delimiter, pq->group > 0 ? pq->group : 0,
                      (char)delimiter, pq->replicates > 0 ? pq->replicates : 0, (char)delimiter,
                      pq->override ? 'Y' : 'N');
}

bool lwb_format_with_pq(const uint8_t *data, size_t len, lwb_prefixes prefixes, const lwb_pq *pq, lw_buf *out)
{
    lw_buf_reset(out);
    pq_layout l;
    scan_pq_layout(data, len, prefixes, &l);
    if (!l.have_xz)
        return false;
    bool drop_xb = l.have_xb && !pq->hold;
    /* Änderungen in Reihenfolge: ^PQ-Parameter ersetzen (bzw. ^PQ vor ^XZ einfügen), ^XB entfernen. */
    size_t edit_start[2], edit_end[2];
    int edit_kind[2];   /* 0 = ^PQ-Parameter, 1 = ^PQ einfügen, 2 = ^XB entfernen */
    int edits = 0;
    if (l.have_pq) {
        edit_start[edits] = l.pq_start;
        edit_end[edits] = l.pq_end;
        edit_kind[edits++] = 0;
    } else {
        edit_start[edits] = l.xz;
        edit_end[edits] = l.xz;
        edit_kind[edits++] = 1;
    }
    if (drop_xb) {
        edit_start[edits] = l.xb_start;
        edit_end[edits] = l.xb_end;
        edit_kind[edits++] = 2;
        if (edit_start[1] < edit_start[0]) {
            size_t s = edit_start[0], e = edit_end[0];
            int k = edit_kind[0];
            edit_start[0] = edit_start[1];
            edit_end[0] = edit_end[1];
            edit_kind[0] = edit_kind[1];
            edit_start[1] = s;
            edit_end[1] = e;
            edit_kind[1] = k;
        }
    }
    size_t cursor = 0;
    for (int k = 0; k < edits; k++) {
        lw_buf_append(out, data + cursor, edit_start[k] - cursor);
        if (edit_kind[k] == 0) {
            append_pq_parameters(out, pq, l.delimiter);
        } else if (edit_kind[k] == 1) {
            lw_buf_printf(out, "%cPQ", (char)l.xz_prefix);
            append_pq_parameters(out, pq, l.delimiter);
            lw_buf_append_byte(out, '\n');
        }
        cursor = edit_end[k];
    }
    lw_buf_append(out, data + cursor, len - cursor);
    return !out->failed;
}

lwb_pq lwb_pq_for_reprint(const lwb_pq *format, long quantity)
{
    lwb_pq pq = *format;
    pq.quantity = quantity < 1 ? 1 : quantity;
    if (format->override && format->group > 0) {
        pq.group = pq.quantity;   /* Schneidemodus: am Ende schneiden und ausgeben */
        pq.hold = false;
    } else {
        pq.group = 0;             /* nie pausieren */
    }
    return pq;
}

size_t lwb_pq_for_resend(const lwb_pq *format, long remaining, lwb_pq pieces[2])
{
    long quantity = format->quantity < 1 ? 1 : format->quantity;
    if (remaining < 1)
        remaining = 1;
    if (remaining > quantity)
        remaining = quantity;
    long done = quantity - remaining;
    pieces[0] = *format;
    pieces[0].quantity = remaining;
    if (format->group <= 0 || done == 0 || done % format->group == 0)
        return 1;   /* Stand auf einer Grenze: Rest mit demselben p */
    long to_boundary = format->group - done % format->group;
    if (to_boundary >= remaining) {
        /* Der Rest endet vor bzw. an der nächsten Grenze – wie das Format: Pause/Schnitt (bzw. ^XB)
         * an seinem Ende. */
        pieces[0].group = remaining;
        return 1;
    }
    pieces[0].quantity = to_boundary;
    pieces[0].group = to_boundary;
    pieces[0].hold = false;
    pieces[1] = *format;
    pieces[1].quantity = remaining - to_boundary;
    return 2;
}

/* ------------------------------------------------------------------------------------------ */
/* ~HS                                                                                        */
/* ------------------------------------------------------------------------------------------ */

#define MAX_FIELDS 16

typedef struct frame {
    size_t start;   /* Position von STX */
    size_t end;     /* Position nach ETX */
    int count;
    long values[MAX_FIELDS];
    bool numeric[MAX_FIELDS];
    size_t field_len[MAX_FIELDS];
} frame;

/* Zerlegt den Inhalt zwischen STX und ETX in kommagetrennte Felder. */
static void split_frame(const uint8_t *data, frame *f)
{
    f->count = 0;
    size_t i = f->start + 1;
    size_t stop = f->end - 1;   /* ETX */
    while (f->count < MAX_FIELDS) {
        size_t j = i;
        while (j < stop && data[j] != ',')
            j++;
        /* Feld data[i, j) ohne Leerraum am Rand */
        size_t a = i, b = j;
        while (a < b && (data[a] == ' ' || data[a] == '\t'))
            a++;
        while (b > a && (data[b - 1] == ' ' || data[b - 1] == '\t'))
            b--;
        long value = 0;
        bool numeric = b > a;
        for (size_t k = a; k < b; k++) {
            if (data[k] < '0' || data[k] > '9') {
                numeric = false;
                break;
            }
            if (value < 1000000000L)
                value = value * 10 + (data[k] - '0');
        }
        f->values[f->count] = value;
        f->numeric[f->count] = numeric;
        f->field_len[f->count] = b - a;
        f->count++;
        if (j >= stop)
            break;
        i = j + 1;
    }
}

static bool frame_is_line1(const frame *f)
{
    if (f->count < 12)
        return false;
    for (int k = 0; k < 8; k++) {
        if (!f->numeric[k])
            return false;
    }
    return f->numeric[9] && f->numeric[10] && f->numeric[11];
}

static bool frame_is_line2(const frame *f)
{
    if (f->count < 9)
        return false;
    for (int k = 0; k < 9; k++) {
        if (k == 5)
            continue;   /* Druckmodus: Ziffer oder Buchstabe */
        if (!f->numeric[k])
            return false;
    }
    return true;
}

static bool frame_is_line3(const uint8_t *data, const frame *f)
{
    if (f->count < 1 || f->count > 3 || f->field_len[0] == 0 || f->field_len[0] > 8)
        return false;
    for (size_t k = f->start + 1; k < f->start + 1 + f->field_len[0]; k++) {
        int c = data[k];
        bool alnum = (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z');
        if (!alnum)
            return false;
    }
    return true;
}

/* Nächster vollständiger Rahmen ab `from`; false, wenn keiner vollständig ist (`*pending` = Anfang
 * eines unvollständigen Rahmens oder len). */
static bool next_frame(const uint8_t *data, size_t len, size_t from, frame *f, size_t *pending)
{
    size_t i = from;
    while (i < len && data[i] != STX)
        i++;
    if (i >= len) {
        *pending = len;
        return false;
    }
    size_t j = i + 1;
    while (j < len && data[j] != ETX) {
        if (data[j] == STX)
            i = j;   /* neuer Anfang (abgebrochener Rahmen davor) */
        j++;
    }
    if (j >= len) {
        *pending = i;
        return false;
    }
    f->start = i;
    f->end = j + 1;
    return true;
}

static size_t skip_line_end(const uint8_t *data, size_t len, size_t i)
{
    if (i < len && data[i] == '\r')
        i++;
    if (i < len && data[i] == '\n')
        i++;
    return i;
}

bool lwb_parse_host_status(const uint8_t *data, size_t len, lwb_host_status *status, size_t *consumed)
{
    size_t pos = 0;
    size_t discard = 0;
    frame f1, f2, f3;
    for (;;) {
        size_t pending = len;
        if (!next_frame(data, len, pos, &f1, &pending)) {
            *consumed = pending;
            return false;
        }
        split_frame(data, &f1);
        if (!frame_is_line1(&f1)) {
            pos = f1.end;
            discard = pos;
            continue;
        }
        discard = f1.start;
        if (!next_frame(data, len, f1.end, &f2, &pending)) {
            *consumed = discard;
            return false;
        }
        split_frame(data, &f2);
        if (!frame_is_line2(&f2)) {
            /* Zeile 1 ohne passende Zeile 2: verwerfen und beim zweiten Rahmen weitersuchen. */
            pos = f1.end;
            discard = pos;
            continue;
        }
        break;
    }

    memset(status, 0, sizeof(*status));
    status->paper_out = f1.values[1] != 0;
    status->paused = f1.values[2] != 0;
    status->formats_in_buffer = (int)f1.values[4];
    status->buffer_full = f1.values[5] != 0;
    status->partial_format = f1.values[7] != 0;
    status->corrupt_ram = f1.values[9] != 0;
    status->under_temperature = f1.values[10] != 0;
    status->over_temperature = f1.values[11] != 0;
    status->head_open = f2.values[2] != 0;
    status->ribbon_out = f2.values[3] != 0;
    status->thermal_transfer = f2.values[4] != 0;
    status->label_waiting = f2.values[7] != 0;
    status->labels_remaining = f2.values[8];

    size_t end = skip_line_end(data, len, f2.end);
    size_t pending = len;
    if (next_frame(data, len, end, &f3, &pending)) {
        bool adjacent = true;
        for (size_t k = end; k < f3.start; k++) {
            if (data[k] != '\r' && data[k] != '\n')
                adjacent = false;
        }
        split_frame(data, &f3);
        if (adjacent && frame_is_line3(data, &f3))
            end = skip_line_end(data, len, f3.end);
    }
    *consumed = end;
    return true;
}

/* ------------------------------------------------------------------------------------------ */
/* ^HW-Antwort                                                                                */
/* ------------------------------------------------------------------------------------------ */

static bool contains_ci(const uint8_t *data, size_t len, const char *needle)
{
    size_t n = strlen(needle);
    for (size_t i = 0; n > 0 && i + n <= len; i++) {
        size_t k = 0;
        while (k < n && upper(data[i + k]) == upper((unsigned char)needle[k]))
            k++;
        if (k == n)
            return true;
    }
    return false;
}

/* Eintragszeile „*R:NAME.EXT  größe“ (Leerzeichen vor/nach „*“ erlaubt) mit genau `name`? */
static bool line_lists(const uint8_t *line, size_t len, const char *name)
{
    size_t i = 0;
    while (i < len && (line[i] == ' ' || line[i] == '\t'))
        i++;
    if (i >= len || line[i] != '*')
        return false;
    i++;
    while (i < len && (line[i] == ' ' || line[i] == '\t'))
        i++;
    size_t start = i;
    while (i < len && line[i] != ' ' && line[i] != '\t')
        i++;
    size_t n = strlen(name);
    if (i - start != n)
        return false;
    for (size_t k = 0; k < n; k++) {
        if (upper(line[start + k]) != upper((unsigned char)name[k]))
            return false;
    }
    return true;
}

int lwb_parse_directory(const uint8_t *data, size_t len, const char *name, size_t *consumed)
{
    size_t pos = 0;
    for (;;) {
        const uint8_t *stx = pos < len ? memchr(data + pos, STX, len - pos) : NULL;
        if (stx == NULL) {
            *consumed = len;
            return -1;
        }
        size_t start = (size_t)(stx - data);
        const uint8_t *etx = memchr(data + start + 1, ETX, len - start - 1);
        if (etx == NULL) {
            *consumed = start;
            return -1;
        }
        size_t end = (size_t)(etx - data);
        const uint8_t *body = data + start + 1;
        size_t body_len = end - start - 1;
        if (!contains_ci(body, body_len, "bytes free") && !contains_ci(body, body_len, "DIR")) {
            pos = end + 1;   /* fremder Rahmen (z. B. ~HS) */
            continue;
        }
        bool found = false;
        size_t line = 0;
        for (size_t i = 0; i <= body_len && !found; i++) {
            if (i == body_len || body[i] == '\r' || body[i] == '\n') {
                found = line_lists(body + line, i - line, name);
                line = i + 1;
            }
        }
        *consumed = skip_line_end(data, len, end + 1);
        return found ? 1 : 0;
    }
}

unsigned lwb_status_reasons(const lwb_host_status *status)
{
    unsigned reasons = 0;
    if (status->paper_out)
        reasons |= LWB_REASON_MEDIA_EMPTY;
    /* Thermo-Direkt braucht kein Farbband: manche Modelle melden dann „Farbband leer“ ohne Folgen. */
    if (status->ribbon_out && status->thermal_transfer)
        reasons |= LWB_REASON_RIBBON_EMPTY;
    if (status->head_open)
        reasons |= LWB_REASON_COVER_OPEN;
    if (status->paused)
        reasons |= LWB_REASON_PAUSED;
    return reasons;
}

bool lwb_status_idle(const lwb_host_status *status)
{
    return lwb_status_reasons(status) == 0 && status->formats_in_buffer == 0 && status->labels_remaining == 0;
}

/* ------------------------------------------------------------------------------------------ */
/* URI                                                                                        */
/* ------------------------------------------------------------------------------------------ */

static bool copy_text(char *dst, size_t size, const char *src, size_t len)
{
    if (size == 0 || len >= size)
        return false;
    memcpy(dst, src, len);
    dst[len] = '\0';
    return true;
}

bool lwb_parse_uri(const char *uri, char *host, size_t host_size, int *port, char *options,
                   size_t options_size)
{
    if (uri == NULL || host == NULL || port == NULL)
        return false;
    const char *rest = strstr(uri, "://");
    if (rest == NULL)
        return false;
    rest += 3;
    const char *query = strchr(rest, '?');
    if (options != NULL) {
        if (query != NULL) {
            const char *qend = strchr(query + 1, '#');
            size_t qlen = qend ? (size_t)(qend - query - 1) : strlen(query + 1);
            if (!copy_text(options, options_size, query + 1, qlen))
                return false;
        } else if (options_size > 0) {
            options[0] = '\0';
        }
    }
    size_t authority_len = strcspn(rest, "/?#");
    const char *authority = rest;
    const char *at = NULL;
    for (size_t k = 0; k < authority_len; k++) {
        if (authority[k] == '@')
            at = authority + k;
    }
    if (at != NULL) {
        authority_len -= (size_t)(at + 1 - authority);
        authority = at + 1;
    }
    const char *host_start = authority;
    size_t host_len = 0;
    const char *port_text = NULL;
    size_t port_len = 0;
    if (authority_len > 0 && authority[0] == '[') {
        const char *close = memchr(authority, ']', authority_len);
        if (close == NULL)
            return false;
        host_start = authority + 1;
        host_len = (size_t)(close - host_start);
        size_t after = (size_t)(close + 1 - authority);
        if (after < authority_len) {
            if (authority[after] != ':')
                return false;
            port_text = authority + after + 1;
            port_len = authority_len - after - 1;
        }
    } else {
        const char *colon = memchr(authority, ':', authority_len);
        if (colon != NULL) {
            host_len = (size_t)(colon - authority);
            port_text = colon + 1;
            port_len = authority_len - host_len - 1;
        } else {
            host_len = authority_len;
        }
    }
    if (host_len == 0)
        return false;
    /* Prozentkodierung im Host (Zone %25) auflösen. */
    char decoded[512];
    size_t d = 0;
    for (size_t k = 0; k < host_len; k++) {
        if (d + 1 >= sizeof(decoded))
            return false;
        char c = host_start[k];
        if (c == '%' && k + 2 < host_len) {
            char hex[3] = { host_start[k + 1], host_start[k + 2], 0 };
            char *end = NULL;
            long v = strtol(hex, &end, 16);
            if (end == hex + 2 && v > 0) {
                decoded[d++] = (char)v;
                k += 2;
                continue;
            }
        }
        decoded[d++] = c;
    }
    decoded[d] = '\0';
    if (!copy_text(host, host_size, decoded, d))
        return false;
    *port = LWB_DEFAULT_PORT;
    if (port_text != NULL) {
        if (port_len == 0 || port_len > 5)
            return false;
        long v = 0;
        for (size_t k = 0; k < port_len; k++) {
            if (port_text[k] < '0' || port_text[k] > '9')
                return false;
            v = v * 10 + (port_text[k] - '0');
        }
        if (v < 1 || v > 65535)
            return false;
        *port = (int)v;
    }
    return true;
}

bool lwb_uri_option(const char *options, const char *name, char *value, size_t value_size)
{
    if (options == NULL || name == NULL)
        return false;
    size_t name_len = strlen(name);
    const char *p = options;
    while (*p != '\0') {
        size_t item_len = strcspn(p, "&+");
        if (item_len > name_len && lw_str_nieq(p, name, name_len) && p[name_len] == '=') {
            return copy_text(value, value_size, p + name_len + 1, item_len - name_len - 1);
        }
        if (item_len == name_len && lw_str_nieq(p, name, name_len))
            return copy_text(value, value_size, "", 0);
        p += item_len;
        if (*p != '\0')
            p++;
    }
    return false;
}

/* ------------------------------------------------------------------------------------------ */
/* Nachdruck                                                                                  */
/* ------------------------------------------------------------------------------------------ */

bool lwb_parse_reprint_count(const char *text, long *count)
{
    if (text == NULL)
        return false;
    char value[32];
    lw_trim_copy(value, sizeof(value), text);
    const char *p = value;
    if (lw_str_nieq(p, "custom.", 7))
        p += 7;
    if (lw_str_ieq(p, "none") || lw_str_ieq(p, "off") || lw_str_ieq(p, "false") || lw_str_ieq(p, "no") ||
        lw_str_ieq(p, "keins")) {
        *count = 0;
        return true;
    }
    if (*p == '+')
        p++;
    if (*p < '0' || *p > '9')
        return false;
    long v = 0;
    for (; *p != '\0'; p++) {
        if (*p < '0' || *p > '9')
            return false;
        if (v <= LWB_REPRINT_MAX)
            v = v * 10 + (*p - '0');
    }
    *count = v > LWB_REPRINT_MAX ? LWB_REPRINT_MAX : v;
    return true;
}

long lwb_completed_in_format(const lwb_host_status *status, long quantity, bool written)
{
    if (!written || quantity <= 0 || status->formats_in_buffer > 0)
        return 0;
    if (status->labels_remaining > 0)
        return status->labels_remaining >= quantity ? 0 : quantity - status->labels_remaining;
    return quantity;
}

static long clamp_remaining(long rem, long quantity)
{
    return rem > quantity ? quantity : rem;
}

/* Noch eine Antwort „nicht im Puffer, kein Rest“ für ein nicht begonnenes Format: fertig? */
static bool idle_confirmed(lwb_flight_state *f, long long now_ms, long idle_confirm_ms)
{
    if (f->idle_seen == 0)
        f->idle_since = now_ms;
    f->idle_seen++;
    return f->idle_seen >= 2 && now_ms - f->idle_since >= idle_confirm_ms;
}

size_t lwb_flights_apply(lwb_flight_state *flights, size_t count, const lwb_host_status *status, long long now_ms,
                         long idle_confirm_ms)
{
    return lwb_flights_update(flights, count, status, now_ms, idle_confirm_ms, NULL);
}

size_t lwb_flights_update(lwb_flight_state *flights, size_t count, const lwb_host_status *status, long long now_ms,
                          long idle_confirm_ms, bool *waiting_counted)
{
    if (count == 0)
        return 0;
    long fib = status->formats_in_buffer;
    long rem = status->labels_remaining;
    size_t done = 0;
    lwb_flight_state *h = &flights[0];
    if (count == 1 || !h->started) {
        /* Ein Format (bzw. – kommt nicht vor – das ältere noch nicht begonnen: nur es auswerten). */
        if (h->started) {
            if (rem > 0)
                h->remaining = clamp_remaining(rem, h->quantity);
            else
                done = 1;
        } else if (fib > 0) {
            h->queued = true;           /* wartet im Puffer (ein Rest davor gehört nicht zum Auftrag) */
            h->idle_seen = 0;
        } else if (rem > 0) {
            h->started = true;
            h->remaining = clamp_remaining(rem, h->quantity);
            h->idle_seen = 0;
        } else if (h->queued || !h->fresh) {
            /* Nicht (mehr) im Puffer, kein Rest: fertig – oder der Drucker bereitet es gerade vor (hat es
             * aus dem Puffer genommen, meldet die Restetiketten aber erst, wenn es druckt). Erst eine
             * weitere solche Antwort, mindestens idle_confirm_ms später, zählt es als fertig (wie früher
             * „zweimal leer“). */
            if (idle_confirmed(h, now_ms, idle_confirm_ms))
                done = 1;
        }
        /* fresh und leer: evtl. noch nicht gezählt – die nächste Antwort entscheidet */
    } else {
        lwb_flight_state *t = &flights[1];
        if (fib > 0) {
            t->queued = true;           /* das jüngere wartet */
            t->idle_seen = 0;
            if (rem > 0) {
                h->remaining = clamp_remaining(rem, h->quantity);
                t->queued_rest = rem;
                /* Wartet, während das ältere druckt: Der Drucker zählt wartende Formate. */
                if (waiting_counted != NULL && !t->with_settings)
                    *waiting_counted = true;
            } else {
                done = 1;
            }
        } else if (rem > 0) {
            /* Das jüngere hat begonnen und das ältere ist fertig – nur auf direkten Beleg: Der Rest ist größer
             * als der zuletzt dem älteren zugerechnete (Restetiketten eines Formats werden nie mehr – also hat
             * ein neues begonnen, und das kann nur das jüngere sein), oder das jüngere wurde im Puffer gesehen,
             * hat ihn jetzt verlassen und der Rest ist seine volle Menge, mindestens der Rest des älteren, als
             * es zuletzt wartete (`queued_rest`). Letzteres schließt einen Drucker aus, der ein wartendes
             * Format an einer Etikettengrenze des älteren schon vorbereitet (aus dem Puffer nimmt), während
             * das ältere weiterdruckt: Dessen Rest ist dann kleiner als `queued_rest`. Sonst bleibt offen, ob
             * noch das ältere druckt (das jüngere evtl. noch nicht gezählt – verzögert verbucht – bzw. schon
             * vorbereitet) oder schon das jüngere (eine verspätete Antwort): warten; der Aufrufer sendet
             * nichts Drittes. Auch der Beleg, dass der Drucker wartende Formate zählt (`waiting_counted`),
             * entscheidet das nicht – ein Drucker, der ein gerade empfangenes Format erst später verbucht, sähe
             * sonst „fertig“, während das ältere noch druckt (ARCHITECTURE.md §10 „Vorauslauf“). */
            bool shown = t->queued && rem == t->quantity && rem >= t->queued_rest;
            if (shown || rem > h->remaining) {
                done = 1;
                t->started = true;
                t->remaining = clamp_remaining(rem, t->quantity);
                t->idle_seen = 0;
            } else {
                /* Offen: Druckt noch das ältere, ist das sein Rest; druckt schon das jüngere, ist das ältere
                 * fertig (Rest 0 ≤ rem). Mit rem rechnet das ältere also nie zu viele Etiketten als gedruckt,
                 * und ein späterer größerer Rest zeigt sicher den Beginn des jüngeren. */
                h->remaining = clamp_remaining(rem, h->quantity);
            }
        } else {
            /* Kein Rest: das ältere ist fertig. Das jüngere kann ebenfalls fertig sein oder gerade
             * vorbereitet werden – das entscheidet (gezählt bzw. nicht mehr frisch) die nächste
             * Antwort, wie für ein einzelnes Format. */
            done = 1;
            if (t->queued || !t->fresh) {
                t->idle_seen = 0;
                (void)idle_confirmed(t, now_ms, idle_confirm_ms);
            }
        }
    }
    for (size_t k = done; k < count; k++)
        flights[k].fresh = false;
    return done;
}

bool lwb_flights_open_pair(const lwb_flight_state *flights, size_t count, const lwb_host_status *status)
{
    /* Mehr Rest, als das jüngere Etiketten hat: Er gehört sicher zum älteren. */
    return count >= 2 && flights[0].started && !flights[1].started &&
           status->formats_in_buffer == 0 && status->labels_remaining > 0 &&
           status->labels_remaining <= flights[1].quantity;
}

long lwb_reprint_certain(long low, long high, long setting)
{
    if (high < low)
        high = low;
    long count = setting - (high - low);
    if (count > low)
        count = low;
    return count < 0 ? 0 : count;
}

bool lwb_flights_settling(size_t count, const lwb_host_status *status)
{
    return count > 0 && status->formats_in_buffer == 0 && status->labels_remaining == 0;
}

bool lwb_flights_slot(const lwb_flight_state *flights, size_t count, const lwb_host_status *status)
{
    if (count == 0)
        return status->formats_in_buffer == 0 && status->labels_remaining == 0;
    if (count >= LWB_LOOKAHEAD)
        return false;
    return flights[0].started && status->formats_in_buffer == 0 && status->labels_remaining > 0;
}

long lwb_flight_printed(const lwb_flight_state *flight)
{
    if (!flight->started)
        return 0;
    long printed = flight->quantity - flight->remaining;
    return printed < 0 ? 0 : printed;
}

size_t lwb_reprint_slices(const lwb_label_run *runs, size_t run_count, long anchor, long count,
                          lwb_reprint_slice *out, size_t out_size)
{
    if (count <= 0 || anchor <= 0)
        return 0;
    long first = anchor - count < 0 ? 0 : anchor - count;
    size_t n = 0;
    for (size_t k = 0; k < run_count && n < out_size; k++) {
        long lo = runs[k].first > first ? runs[k].first : first;
        long end = runs[k].first + runs[k].count;
        long hi = end < anchor ? end : anchor;
        if (hi <= lo)
            continue;
        out[n].run = k;
        out[n].count = hi - lo;
        n++;
    }
    return n;
}
