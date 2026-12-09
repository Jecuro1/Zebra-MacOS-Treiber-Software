/*
 * test_backend.c – C-Unit-Tests des Backend-Kerns (lwb_core): Zerlegung in Auftragskopf und Formate
 * (Standard- und eigene Steuerzeichen, Präfixwechsel im Datenstrom, ^GFB-Binärdaten, stückweise
 * Eingabe), Erkennung von Downloads und Binärdaten, Etikettenzählung (^PQ, ^DF, Formate ohne Druck), Mengenänderung, ~HS-Auswertung
 * (wie LabelWerkStatus.HostStatusParser, auch zwischen fremden Antworten und stückweise), ^HW-Antworten
 * (Neustart-Merker R:LWJOB.GRF), URIs und den Vorauslauf (Formate im Drucker aus ~HS zählen).
 *
 * Aufruf: test_backend [Namensfilter …]; Exitcode 0, wenn alle Prüfungen bestehen.
 */

#if !defined(__APPLE__) && !defined(_DEFAULT_SOURCE)
#  define _DEFAULT_SOURCE 1
#endif

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "lwb_core.h"

static long g_checks = 0;
static long g_failures = 0;
static const char *g_current = "";

#define CHECK(cond)                                                                                  \
    do {                                                                                             \
        g_checks++;                                                                                  \
        if (!(cond)) {                                                                               \
            g_failures++;                                                                            \
            fprintf(stderr, "  FEHLER [%s] %s:%d: %s\n", g_current, __FILE__, __LINE__, #cond);     \
        }                                                                                            \
    } while (0)

#define CHECK_INT(actual, expected)                                                                  \
    do {                                                                                             \
        long long a_ = (long long)(actual), e_ = (long long)(expected);                              \
        g_checks++;                                                                                  \
        if (a_ != e_) {                                                                              \
            g_failures++;                                                                            \
            fprintf(stderr, "  FEHLER [%s] %s:%d: %s = %lld, erwartet %lld\n", g_current, __FILE__, \
                    __LINE__, #actual, a_, e_);                                                      \
        }                                                                                            \
    } while (0)

#define CHECK_STR(actual, expected)                                                                  \
    do {                                                                                             \
        const char *a_ = (actual), *e_ = (expected);                                                 \
        g_checks++;                                                                                  \
        if (strcmp(a_, e_) != 0) {                                                                   \
            g_failures++;                                                                            \
            fprintf(stderr, "  FEHLER [%s] %s:%d: „%s“, erwartet „%s“\n", g_current, __FILE__,      \
                    __LINE__, a_, e_);                                                               \
        }                                                                                            \
    } while (0)

/* --- Hilfen ------------------------------------------------------------------------------ */

#define MAX_SEGMENTS 64

typedef struct split_result {
    int count;
    lwb_segment_kind kind[MAX_SEGMENTS];
    char text[MAX_SEGMENTS][512];
    lwb_prefixes start[MAX_SEGMENTS];
} split_result;

/* Zerlegt `data` vollständig; `chunk` > 0 = stückweise wie beim Lesen aus einer Pipe. */
static void split(const char *data, size_t len, lwb_prefixes prefixes, size_t chunk, split_result *r)
{
    memset(r, 0, sizeof(*r));
    size_t available = chunk > 0 ? (chunk < len ? chunk : len) : len;
    size_t pos = 0;
    while (pos < len && r->count < MAX_SEGMENTS) {
        bool final = available >= len;
        size_t seg = 0;
        lwb_prefixes start = prefixes;
        lwb_segment_kind kind =
            lwb_next_segment((const uint8_t *)data + pos, available - pos, final, &prefixes, &seg);
        if (kind == LWB_SEGMENT_NONE) {
            if (final)
                break;
            available = available + chunk < len ? available + chunk : len;
            continue;
        }
        r->kind[r->count] = kind;
        r->start[r->count] = start;
        size_t copy = seg < sizeof(r->text[0]) - 1 ? seg : sizeof(r->text[0]) - 1;
        memcpy(r->text[r->count], data + pos, copy);
        r->text[r->count][copy] = '\0';
        r->count++;
        pos += seg;
        if (pos > available)
            available = pos;
    }
}

static lwb_prefixes custom_prefixes(char format, char control, char delimiter)
{
    lwb_prefixes p = { (uint8_t)format, (uint8_t)control, (uint8_t)delimiter };
    return p;
}

/* Fügt Segmente wieder zusammen (Verlustfreiheit). */
static void joined(const split_result *r, char *out, size_t size)
{
    out[0] = '\0';
    for (int k = 0; k < r->count; k++)
        strncat(out, r->text[k], size - strlen(out) - 1);
}

/* --- Zerlegung --------------------------------------------------------------------------- */

static const char JOB[] =
    "~SD15\n~TA010\n~JSN\n"
    "^XA\n^PW832\n^LL609\n^FO0,0^GFA,4,4,1,FF00FF00^FS\n^PQ3\n^XZ\n"
    "^XA^ST11,13,2026,10,00,00,M^XZ\n"
    "^XA\n^FO0,0^GFA,2,2,1,0F0F^FS\n^PQ1\n^XZ\n"
    "^XA\n^FO0,0^GFA,2,2,1,F0F0^FS\n^XZ\n";

static void test_split_standard(void)
{
    split_result r;
    split(JOB, strlen(JOB), lwb_prefixes_standard(), 0, &r);
    CHECK_INT(r.count, 5);
    CHECK_INT(r.kind[0], LWB_SEGMENT_RAW);
    CHECK_STR(r.text[0], "~SD15\n~TA010\n~JSN\n");
    CHECK_INT(r.kind[1], LWB_SEGMENT_FORMAT);
    CHECK_STR(r.text[1], "^XA\n^PW832\n^LL609\n^FO0,0^GFA,4,4,1,FF00FF00^FS\n^PQ3\n^XZ\n");
    CHECK_INT(r.kind[2], LWB_SEGMENT_FORMAT);
    CHECK_STR(r.text[2], "^XA^ST11,13,2026,10,00,00,M^XZ\n");
    CHECK_INT(r.kind[3], LWB_SEGMENT_FORMAT);
    CHECK_INT(r.kind[4], LWB_SEGMENT_FORMAT);
    char all[4096];
    joined(&r, all, sizeof(all));
    CHECK_STR(all, JOB);
}

static void test_split_chunked(void)
{
    /* Jede Stückgröße liefert dieselbe Zerlegung. */
    split_result whole;
    split(JOB, strlen(JOB), lwb_prefixes_standard(), 0, &whole);
    for (size_t chunk = 1; chunk <= 17; chunk++) {
        split_result r;
        split(JOB, strlen(JOB), lwb_prefixes_standard(), chunk, &r);
        char all[4096];
        joined(&r, all, sizeof(all));
        CHECK_STR(all, JOB);
        int formats = 0;
        for (int k = 0; k < r.count; k++) {
            if (r.kind[k] == LWB_SEGMENT_FORMAT) {
                formats++;
                CHECK(strncmp(r.text[k], "^XA", 3) == 0);
                CHECK(strstr(r.text[k], "^XZ") != NULL);
            }
        }
        CHECK_INT(formats, 4);
    }
}

static void test_split_custom_prefixes(void)
{
    /* „Intern“: ^ → !, ~ → #, , → ; (wie der Filter mit lwControlChars=Printer). */
    const char job[] = "#SD15\n!XA\n!FO0;0!GFA;2;2;1;0F0F!FS\n!PQ2;0;0;N\n!XZ\n!XA\n!FO0;0!FDx!FS\n!XZ\n";
    split_result r;
    split(job, strlen(job), custom_prefixes('!', '#', ';'), 0, &r);
    CHECK_INT(r.count, 3);
    CHECK_INT(r.kind[0], LWB_SEGMENT_RAW);
    CHECK_STR(r.text[0], "#SD15\n");
    CHECK_INT(r.kind[1], LWB_SEGMENT_FORMAT);
    CHECK_INT(r.kind[2], LWB_SEGMENT_FORMAT);
    lwb_format_info info;
    lwb_format_analyze((const uint8_t *)r.text[1], strlen(r.text[1]), r.start[1], &info);
    CHECK(info.prints);
    CHECK_INT(info.quantity, 2);

    /* Mit Standardzeichen gelesen: kein Format erkannt – alles Rohdaten. */
    split(job, strlen(job), lwb_prefixes_standard(), 0, &r);
    CHECK_INT(r.count, 1);
    CHECK_INT(r.kind[0], LWB_SEGMENT_RAW);
}

static void test_split_prefix_change(void)
{
    /* ^CC! im Kopf wechselt das Formatzeichen; ~CT# das Steuerzeichen; danach !XA … !XZ. */
    const char job[] = "^CC!\n~CT#\n!XA!FO0,0!FDa!FS!XZ\n#JA\n!XA!FDb!FS!CC^^PQ2^XZ\n^XA^FDc^FS^XZ";
    split_result r;
    split(job, strlen(job), lwb_prefixes_standard(), 0, &r);
    CHECK_INT(r.count, 5);
    CHECK_INT(r.kind[0], LWB_SEGMENT_RAW);
    CHECK_STR(r.text[0], "^CC!\n~CT#\n");
    CHECK_INT(r.kind[1], LWB_SEGMENT_FORMAT);
    CHECK_STR(r.text[1], "!XA!FO0,0!FDa!FS!XZ\n");
    CHECK_INT(r.kind[2], LWB_SEGMENT_RAW);
    CHECK_STR(r.text[2], "#JA\n");
    CHECK_INT(r.kind[3], LWB_SEGMENT_FORMAT);
    CHECK_STR(r.text[3], "!XA!FDb!FS!CC^^PQ2^XZ\n");
    CHECK_INT(r.start[3].control, '#');
    lwb_format_info info;
    lwb_format_analyze((const uint8_t *)r.text[3], strlen(r.text[3]), r.start[3], &info);
    CHECK(info.prints);
    CHECK_INT(info.quantity, 2);
    CHECK_INT(r.kind[4], LWB_SEGMENT_FORMAT);
    CHECK_STR(r.text[4], "^XA^FDc^FS^XZ");
    /* Stückweise dieselben Formate (Rohdaten dürfen in mehreren Stücken kommen). */
    for (size_t chunk = 1; chunk <= 7; chunk++) {
        split_result c;
        split(job, strlen(job), lwb_prefixes_standard(), chunk, &c);
        int formats = 0;
        for (int k = 0; k < c.count; k++) {
            if (c.kind[k] != LWB_SEGMENT_FORMAT)
                continue;
            int expected[] = { 1, 3, 4 };
            /* Endet ein Stück direkt nach ^XZ, folgt das Zeilenende als Rohdaten. */
            if (formats < 3)
                CHECK(strncmp(c.text[k], r.text[expected[formats]], strlen(c.text[k])) == 0 &&
                      strlen(r.text[expected[formats]]) - strlen(c.text[k]) <= 1);
            formats++;
        }
        CHECK_INT(formats, 3);
        char all[512];
        joined(&c, all, sizeof(all));
        CHECK_STR(all, job);
    }
}

static void test_split_binary_graphic(void)
{
    /* ^GFB mit Binärdaten, die „^XZ“ und „^XA“ enthalten: kein Fehltreffer. */
    char job[256];
    const char head[] = "^XA^FO0,0^GFB,8,8,1,";
    const char data[8] = { '^', 'X', 'Z', 0, '^', 'X', 'A', 1 };
    const char tail[] = "^FS^PQ4^XZ\n^XA^FDz^FS^XZ\n";
    size_t n = 0;
    memcpy(job + n, head, strlen(head));
    n += strlen(head);
    memcpy(job + n, data, sizeof(data));
    n += sizeof(data);
    memcpy(job + n, tail, strlen(tail));
    n += strlen(tail);
    size_t seg = 0;
    lwb_prefixes p = lwb_prefixes_standard();
    lwb_segment_kind kind = lwb_next_segment((const uint8_t *)job, n, true, &p, &seg);
    CHECK_INT(kind, LWB_SEGMENT_FORMAT);
    CHECK_INT(seg, strlen(head) + sizeof(data) + strlen("^FS^PQ4^XZ\n"));
    lwb_format_info info;
    lwb_format_analyze((const uint8_t *)job, seg, lwb_prefixes_standard(), &info);
    CHECK(info.prints);
    CHECK_INT(info.quantity, 4);
    /* Unvollständige Binärdaten ohne final: weiterlesen. */
    p = lwb_prefixes_standard();
    kind = lwb_next_segment((const uint8_t *)job, strlen(head) + 5, false, &p, &seg);
    CHECK_INT(kind, LWB_SEGMENT_NONE);
}

static void test_split_edge_cases(void)
{
    size_t seg = 0;
    lwb_prefixes p = lwb_prefixes_standard();
    /* Leerer Puffer */
    CHECK_INT(lwb_next_segment((const uint8_t *)"", 0, true, &p, &seg), LWB_SEGMENT_NONE);
    /* Abgeschnittenes Präfix am Ende: Rohdaten nur bis davor. */
    const char *a = "~SD10\n^X";
    CHECK_INT(lwb_next_segment((const uint8_t *)a, strlen(a), false, &p, &seg), LWB_SEGMENT_RAW);
    CHECK_INT(seg, 6);
    CHECK_INT(lwb_next_segment((const uint8_t *)a + 6, 2, false, &p, &seg), LWB_SEGMENT_NONE);
    /* … mit final als Rohdaten. */
    CHECK_INT(lwb_next_segment((const uint8_t *)a + 6, 2, true, &p, &seg), LWB_SEGMENT_RAW);
    CHECK_INT(seg, 2);
    /* Format ohne ^XZ: ohne final weiterlesen, mit final Rohdaten. */
    const char *b = "^XA^FDx^FS";
    CHECK_INT(lwb_next_segment((const uint8_t *)b, strlen(b), false, &p, &seg), LWB_SEGMENT_NONE);
    CHECK_INT(lwb_next_segment((const uint8_t *)b, strlen(b), true, &p, &seg), LWB_SEGMENT_RAW);
    CHECK_INT(seg, strlen(b));
    /* Kleinbuchstaben und CR LF */
    const char *c = "^xa^fdx^fs^xz\r\n~HS";
    CHECK_INT(lwb_next_segment((const uint8_t *)c, strlen(c), true, &p, &seg), LWB_SEGMENT_FORMAT);
    CHECK_INT(seg, strlen("^xa^fdx^fs^xz\r\n"));
    /* Nur Steuerbefehle (Befehlsfilter: Kalibrieren) */
    const char *d = "~JC\n";
    CHECK_INT(lwb_next_segment((const uint8_t *)d, strlen(d), true, &p, &seg), LWB_SEGMENT_RAW);
    CHECK_INT(seg, 4);
    /* EPL-Daten ohne ^: alles Rohdaten */
    const char *e = "\nN\nq832\nQ609,24\nP1\n";
    CHECK_INT(lwb_next_segment((const uint8_t *)e, strlen(e), true, &p, &seg), LWB_SEGMENT_RAW);
    CHECK_INT(seg, strlen(e));
}

static void test_download_detection(void)
{
    lwb_prefixes p = lwb_prefixes_standard();
    const char *label = "^XA^FO0,0^GFA,2,2,1,0F0F^FS^PQ1^XZ\n";
    CHECK(!lwb_segment_is_download((const uint8_t *)label, strlen(label), p));
    const char *prologue = "~SD15\n~TA010\n! U1 setvar \"media.printmode\" \"L\"\r\n";
    CHECK(!lwb_segment_is_download((const uint8_t *)prologue, strlen(prologue), p));
    const char *download = "~DYE:LOGO.PNG,B,P,4,0,";
    CHECK(lwb_segment_is_download((const uint8_t *)download, strlen(download), p));
    const char *graphic = "~DGR:LOGO.GRF,2,1,FFFF\n";
    CHECK(lwb_segment_is_download((const uint8_t *)graphic, strlen(graphic), p));
    /* Eigenes Steuerzeichen */
    const char *custom = "#DYE:X.TTF,B,T,3,0,abc";
    CHECK(lwb_segment_is_download((const uint8_t *)custom, strlen(custom), custom_prefixes('!', '#', ';')));
    CHECK(!lwb_segment_is_download((const uint8_t *)custom, strlen(custom), p));
    /* Binärdaten (Firmware) */
    const uint8_t binary[] = { 'Z', 'E', 'B', 0x00, 0x01, '^', 'X', 'A' };
    CHECK(lwb_segment_is_download(binary, sizeof(binary), p));
    /* ^GFB-Binärdaten sind erlaubt. */
    char gfb[64];
    const char head[] = "^XA^GFB,4,4,1,";
    memcpy(gfb, head, strlen(head));
    const char bytes[4] = { 0x00, 0x01, 0x02, 0x03 };
    memcpy(gfb + strlen(head), bytes, 4);
    memcpy(gfb + strlen(head) + 4, "^FS^XZ", 6);
    CHECK(!lwb_segment_is_download((const uint8_t *)gfb, strlen(head) + 10, p));
}

/* --- Formate ----------------------------------------------------------------------------- */

static void test_format_analyze(void)
{
    struct {
        const char *format;
        bool prints;
        long quantity;
    } cases[] = {
        { "^XA^FO0,0^GFA,1,1,1,FF^FS^PQ5^XZ", true, 5 },
        { "^XA^FO0,0^GFA,1,1,1,FF^FS^PQ5,2,0,N^XZ", true, 5 },
        { "^XA^FO10,10^A0N,30,30^FDHallo^FS^XZ", true, 1 },
        { "^XA^PQ0^FDx^FS^XZ", true, 1 },
        { "^XA^ST11,13,2026,10,00,00,M^XZ", false, 0 },
        { "^XA^MFF,C^XZ", false, 0 },
        { "^XA^JUS^XZ", false, 0 },
        { "^XA^JZY^XZ", false, 0 },
        { "^XA^DFR:FORM.ZPL^FS^FO0,0^FN1^FS^XZ", false, 0 },
        { "^XA^XFR:FORM.ZPL^FN1^FDWert^FS^PQ2^XZ", true, 2 },
        { "^XA^FO0,0^GB100,100,3^FS^PQ12^XZ", true, 12 },
    };
    for (size_t k = 0; k < sizeof(cases) / sizeof(cases[0]); k++) {
        lwb_format_info info;
        lwb_format_analyze((const uint8_t *)cases[k].format, strlen(cases[k].format), lwb_prefixes_standard(), &info);
        CHECK_INT(info.prints, cases[k].prints);
        CHECK_INT(info.quantity, cases[k].quantity);
    }
}

static void test_format_quantity(void)
{
    lw_buf out;
    lw_buf_init(&out);
    const char *a = "^XA^FDx^FS^PQ5,2,0,N^XZ\n";
    CHECK(lwb_format_with_quantity((const uint8_t *)a, strlen(a), lwb_prefixes_standard(), 2, &out));
    CHECK_STR((const char *)out.data, "^XA^FDx^FS^PQ2,2,0,N^XZ\n");
    const char *b = "^XA^FDx^FS^XZ\n";
    CHECK(lwb_format_with_quantity((const uint8_t *)b, strlen(b), lwb_prefixes_standard(), 3, &out));
    CHECK_STR((const char *)out.data, "^XA^FDx^FS^PQ3\n^XZ\n");
    const char *c = "!XA!FDx!FS!XZ";
    CHECK(lwb_format_with_quantity((const uint8_t *)c, strlen(c), custom_prefixes('!', '#', ';'), 7, &out));
    CHECK_STR((const char *)out.data, "!XA!FDx!FS!PQ7\n!XZ");
    const char *d = "^XA^FDx^FS";
    CHECK(!lwb_format_with_quantity((const uint8_t *)d, strlen(d), lwb_prefixes_standard(), 1, &out));
    lw_buf_free(&out);
}

/* ^PQ samt p,r,o und ^XB lesen bzw. ersetzen (Nachdruck, Wiederholung nach Neustart). */
static void test_format_pq(void)
{
    lw_buf out;
    lw_buf_init(&out);
    lwb_pq pq;
    const char *pause = "^XA^FDx^FS^PQ20,10,0,N\n^XZ\n";
    lwb_format_pq((const uint8_t *)pause, strlen(pause), lwb_prefixes_standard(), &pq);
    CHECK_INT(pq.quantity, 20);
    CHECK_INT(pq.group, 10);
    CHECK_INT(pq.replicates, 0);
    CHECK(!pq.override);
    CHECK(!pq.hold);
    /* Nachdruck aus einem Pause-Format: nie pausieren. */
    lwb_pq reprint = lwb_pq_for_reprint(&pq, 2);
    CHECK(lwb_format_with_pq((const uint8_t *)pause, strlen(pause), lwb_prefixes_standard(), &reprint, &out));
    CHECK_STR((const char *)out.data, "^XA^FDx^FS^PQ2\n^XZ\n");

    /* Schnitt zurückgehalten (^XB): Nachdruck schneidet und gibt aus. */
    const char *held = "^XA^FDx^FS^PQ3,3,0,Y\n^XB\n^XZ\n";
    lwb_format_pq((const uint8_t *)held, strlen(held), lwb_prefixes_standard(), &pq);
    CHECK_INT(pq.quantity, 3);
    CHECK(pq.override);
    CHECK(pq.hold);
    reprint = lwb_pq_for_reprint(&pq, 1);
    CHECK(lwb_format_with_pq((const uint8_t *)held, strlen(held), lwb_prefixes_standard(), &reprint, &out));
    CHECK_STR((const char *)out.data, "^XA^FDx^FS^PQ1,1,0,Y\n^XZ\n");
    const char *cut = "^XA^FDx^FS^PQ20,10,0,Y\n^XZ\n";
    lwb_format_pq((const uint8_t *)cut, strlen(cut), lwb_prefixes_standard(), &pq);
    reprint = lwb_pq_for_reprint(&pq, 4);
    CHECK(lwb_format_with_pq((const uint8_t *)cut, strlen(cut), lwb_prefixes_standard(), &reprint, &out));
    CHECK_STR((const char *)out.data, "^XA^FDx^FS^PQ4,4,0,Y\n^XZ\n");

    /* Eigene Steuerzeichen, Format ohne ^PQ, fünf Parameter, Wiederholungen bleiben. */
    const char *custom = "!XA!FDx!FS!PQ6;2;1;N;N!XZ";
    lwb_format_pq((const uint8_t *)custom, strlen(custom), custom_prefixes('!', '#', ';'), &pq);
    CHECK_INT(pq.quantity, 6);
    CHECK_INT(pq.group, 2);
    CHECK_INT(pq.replicates, 1);
    reprint = lwb_pq_for_reprint(&pq, 3);
    CHECK(lwb_format_with_pq((const uint8_t *)custom, strlen(custom), custom_prefixes('!', '#', ';'), &reprint, &out));
    CHECK_STR((const char *)out.data, "!XA!FDx!FS!PQ3;0;1;N!XZ");
    const char *bare = "^XA^FDx^FS^XZ\n";
    lwb_format_pq((const uint8_t *)bare, strlen(bare), lwb_prefixes_standard(), &pq);
    CHECK_INT(pq.quantity, 1);
    CHECK_INT(pq.group, 0);
    CHECK(lwb_format_with_pq((const uint8_t *)bare, strlen(bare), lwb_prefixes_standard(), &pq, &out));
    CHECK_STR((const char *)out.data, "^XA^FDx^FS^PQ1\n^XZ\n");
    const char *open = "^XA^FDx^FS^PQ2";
    CHECK(!lwb_format_with_pq((const uint8_t *)open, strlen(open), lwb_prefixes_standard(), &pq, &out));

    /* Neustart: Rest auf einer Grenze unverändert, sonst bis zur Grenze + Rest mit p. */
    lwb_pq pieces[2];
    lwb_pq group = { 20, 10, 0, false, false };
    CHECK_INT(lwb_pq_for_resend(&group, 10, pieces), 1);
    CHECK_INT(pieces[0].quantity, 10);
    CHECK_INT(pieces[0].group, 10);
    CHECK_INT(lwb_pq_for_resend(&group, 14, pieces), 2);   /* 6 fertig: 4 bis zur Pause, dann 10 */
    CHECK_INT(pieces[0].quantity, 4);
    CHECK_INT(pieces[0].group, 4);
    CHECK_INT(pieces[1].quantity, 10);
    CHECK_INT(pieces[1].group, 10);
    CHECK_INT(lwb_pq_for_resend(&group, 3, pieces), 1);    /* 17 fertig: 3 bis zur letzten Pause */
    CHECK_INT(pieces[0].quantity, 3);
    CHECK_INT(pieces[0].group, 3);
    CHECK_INT(lwb_pq_for_resend(&group, 20, pieces), 1);
    CHECK_INT(pieces[0].quantity, 20);
    lwb_pq plain = { 5, 0, 0, false, false };
    CHECK_INT(lwb_pq_for_resend(&plain, 2, pieces), 1);
    CHECK_INT(pieces[0].quantity, 2);
    CHECK_INT(pieces[0].group, 0);
    lwb_pq cut_held = { 3, 3, 0, true, true };
    CHECK_INT(lwb_pq_for_resend(&cut_held, 2, pieces), 1);
    CHECK_INT(pieces[0].quantity, 2);
    CHECK(pieces[0].hold);
    lwb_pq cut_group = { 20, 10, 0, true, true };
    CHECK_INT(lwb_pq_for_resend(&cut_group, 12, pieces), 2);
    CHECK(!pieces[0].hold);   /* erster Teil endet an einer Grenze: schneiden */
    CHECK(pieces[0].override);
    CHECK(pieces[1].hold);
    CHECK(lwb_format_with_pq((const uint8_t *)held, strlen(held), lwb_prefixes_standard(), &pieces[0], &out));
    CHECK_STR((const char *)out.data, "^XA^FDx^FS^PQ2,2,0,Y\n^XZ\n");
    lw_buf_free(&out);
}

/* --- ~HS --------------------------------------------------------------------------------- */

static const char HS_IDLE[] =
    "\x02" "030,0,0,0609,000,0,0,0,000,0,0,0" "\x03\r\n"
    "\x02" "000,0,0,0,1,2,6,0,00000000,1,000" "\x03\r\n"
    "\x02" "1234,0" "\x03\r\n";

static void test_host_status(void)
{
    lwb_host_status st;
    size_t consumed = 0;
    CHECK(lwb_parse_host_status((const uint8_t *)HS_IDLE, strlen(HS_IDLE), &st, &consumed));
    CHECK_INT(consumed, strlen(HS_IDLE));
    CHECK(!st.paper_out);
    CHECK(!st.paused);
    CHECK_INT(st.formats_in_buffer, 0);
    CHECK_INT(st.labels_remaining, 0);
    CHECK(lwb_status_idle(&st));
    CHECK_INT(lwb_status_reasons(&st), 0);

    const char busy[] =
        "\x02" "030,1,1,0609,002,0,0,1,000,0,0,1" "\x03\r\n"
        "\x02" "000,0,1,1,1,2,6,1,00000037,1,000" "\x03\r\n"
        "\x02" "1234,0" "\x03\r\n";
    CHECK(lwb_parse_host_status((const uint8_t *)busy, strlen(busy), &st, &consumed));
    CHECK(st.paper_out);
    CHECK(st.paused);
    CHECK_INT(st.formats_in_buffer, 2);
    CHECK(st.partial_format);
    CHECK(st.over_temperature);
    CHECK(st.head_open);
    CHECK(st.ribbon_out);
    CHECK(st.label_waiting);
    CHECK_INT(st.labels_remaining, 37);
    CHECK(!lwb_status_idle(&st));
    CHECK_INT(lwb_status_reasons(&st), LWB_REASON_MEDIA_EMPTY | LWB_REASON_RIBBON_EMPTY |
                                           LWB_REASON_COVER_OPEN | LWB_REASON_PAUSED);
    CHECK(st.thermal_transfer);

    /* Thermo-Direkt (q = 0): „Farbband leer“ zählt nicht. */
    const char direct[] =
        "\x02" "030,0,0,0609,000,0,0,0,000,0,0,0" "\x03\r\n"
        "\x02" "000,0,0,1,0,2,6,0,00000000,1,000" "\x03\r\n"
        "\x02" "1234,0" "\x03\r\n";
    CHECK(lwb_parse_host_status((const uint8_t *)direct, strlen(direct), &st, &consumed));
    CHECK(st.ribbon_out);
    CHECK(!st.thermal_transfer);
    CHECK_INT(lwb_status_reasons(&st), 0);
    CHECK(lwb_status_idle(&st));
}

static void test_host_status_noise(void)
{
    /* Fremde Antwort (~HI) und Rauschen davor; Druckmodus als Buchstabe (K). */
    char data[512];
    snprintf(data, sizeof(data), "xx\x02ZD421-203dpi,V84.20.18Z,8,8192KB\x03\r\n%s",
             "\x02" "030,0,0,0609,001,0,0,0,000,0,0,0" "\x03\r\n"
             "\x02" "000,0,0,0,1,K,6,0,00000002,1,000" "\x03\r\n"
             "\x02" "1234,0" "\x03\r\n");
    lwb_host_status st;
    size_t consumed = 0;
    CHECK(lwb_parse_host_status((const uint8_t *)data, strlen(data), &st, &consumed));
    CHECK_INT(consumed, strlen(data));
    CHECK_INT(st.formats_in_buffer, 1);
    CHECK_INT(st.labels_remaining, 2);

    /* Stückweise: erst bei vollständigen Zeilen 1 und 2 ein Ergebnis. */
    size_t full = strlen(HS_IDLE);
    size_t line12 = strlen("\x02" "030,0,0,0609,000,0,0,0,000,0,0,0" "\x03\r\n"
                           "\x02" "000,0,0,0,1,2,6,0,00000000,1,000" "\x03");
    for (size_t cut = 0; cut < full; cut++) {
        bool ok = lwb_parse_host_status((const uint8_t *)HS_IDLE, cut, &st, &consumed);
        CHECK_INT(ok, cut >= line12);
        if (!ok)
            CHECK_INT(consumed, 0);   /* nichts verwerfen, was zur Antwort gehört */
    }

    /* Nur fremde Antworten: alles verwerfbar. */
    const char other[] = "\x02" "ZD421-203dpi,V84.20.18Z,8,8192KB" "\x03\r\n";
    CHECK(!lwb_parse_host_status((const uint8_t *)other, strlen(other), &st, &consumed));
    CHECK(consumed >= strlen(other) - 2);
}

/* --- ^HW (Neustart-Merker) -------------------------------------------------------------- */

static void test_directory(void)
{
    size_t consumed = 0;
    const char present[] = "\x02\r\n- DIR R:LWJOB.GRF\r\n*R:LWJOB.GRF        1\r\n\r\n"
                           "-     794292 bytes free R:RAM\r\n\x03\r\n";
    CHECK_INT(lwb_parse_directory((const uint8_t *)present, strlen(present), "R:LWJOB.GRF", &consumed), 1);
    CHECK_INT(consumed, strlen(present));
    CHECK_INT(lwb_parse_directory((const uint8_t *)present, strlen(present), "r:lwjob.grf", &consumed), 1);

    /* Nur die Kopfzeile nennt den Namen: nicht vorhanden. */
    const char absent[] = "\x02\r\n- DIR R:LWJOB.GRF\r\n\r\n-     794293 bytes free R:RAM\r\n\x03\r\n";
    CHECK_INT(lwb_parse_directory((const uint8_t *)absent, strlen(absent), "R:LWJOB.GRF", &consumed), 0);
    CHECK_INT(consumed, strlen(absent));

    /* Ähnlicher Name zählt nicht; Leerzeichen nach „*“ schon. */
    const char other[] = "\x02- DIR R:*.*\r\n*R:LWJOB.GRF2  1\r\n* R:LWJOB.GRF 1\r\n-1 bytes free\x03";
    CHECK_INT(lwb_parse_directory((const uint8_t *)other, strlen(other), "R:LWJOB.GRF", &consumed), 1);
    const char similar[] = "\x02- DIR R:*.*\r\n*R:LWJOB.GRF2  1\r\n-1 bytes free\x03";
    CHECK_INT(lwb_parse_directory((const uint8_t *)similar, strlen(similar), "R:LWJOB.GRF", &consumed), 0);

    /* Eine ~HS-Antwort davor wird übersprungen, keine Verwechslung mit „nicht vorhanden“. */
    char mixed[512];
    snprintf(mixed, sizeof(mixed), "%s%s", HS_IDLE, present);
    CHECK_INT(lwb_parse_directory((const uint8_t *)mixed, strlen(mixed), "R:LWJOB.GRF", &consumed), 1);
    CHECK_INT(lwb_parse_directory((const uint8_t *)HS_IDLE, strlen(HS_IDLE), "R:LWJOB.GRF", &consumed), -1);
    CHECK_INT(consumed, strlen(HS_IDLE));

    /* Stückweise: erst mit ETX ein Ergebnis, vorher nichts von der Antwort verwerfen. */
    size_t full = strlen(present);
    size_t etx = (size_t)(strchr(present, '\x03') - present);
    for (size_t cut = 0; cut < full; cut++) {
        int r = lwb_parse_directory((const uint8_t *)present, cut, "R:LWJOB.GRF", &consumed);
        CHECK_INT(r, cut > etx ? 1 : -1);
        if (r == -1)
            CHECK_INT(consumed, 0);
    }
}

/* --- URI --------------------------------------------------------------------------------- */

static void test_uri(void)
{
    char host[256], options[128];
    int port = 0;
    CHECK(lwb_parse_uri("labelwerk://10.62.13.19:9100", host, sizeof(host), &port, options, sizeof(options)));
    CHECK_STR(host, "10.62.13.19");
    CHECK_INT(port, 9100);
    CHECK_STR(options, "");
    CHECK(lwb_parse_uri("labelwerk://zd421.local", host, sizeof(host), &port, options, sizeof(options)));
    CHECK_STR(host, "zd421.local");
    CHECK_INT(port, 9100);
    CHECK(lwb_parse_uri("labelwerk://[fe80::1%25en0]:6101/?mode=stream", host, sizeof(host), &port, options,
                        sizeof(options)));
    CHECK_STR(host, "fe80::1%en0");
    CHECK_INT(port, 6101);
    CHECK_STR(options, "mode=stream");
    char value[32];
    CHECK(lwb_uri_option(options, "mode", value, sizeof(value)));
    CHECK_STR(value, "stream");
    CHECK(!lwb_uri_option(options, "other", value, sizeof(value)));
    CHECK(lwb_uri_option("a=1&mode=x", "MODE", value, sizeof(value)));
    CHECK_STR(value, "x");
    CHECK(lwb_parse_uri("labelwerk://user@host:1", host, sizeof(host), &port, NULL, 0));
    CHECK_STR(host, "host");
    CHECK(!lwb_parse_uri("labelwerk://", host, sizeof(host), &port, NULL, 0));
    CHECK(!lwb_parse_uri("labelwerk://host:0", host, sizeof(host), &port, NULL, 0));
    CHECK(!lwb_parse_uri("labelwerk://host:99999", host, sizeof(host), &port, NULL, 0));
    CHECK(!lwb_parse_uri("labelwerk://host:12a", host, sizeof(host), &port, NULL, 0));
    CHECK(!lwb_parse_uri("labelwerk://[::1", host, sizeof(host), &port, NULL, 0));
    CHECK(!lwb_parse_uri("nonsense", host, sizeof(host), &port, NULL, 0));
}

/* --- Vorauslauf: Formate im Drucker (lwb_flights_apply/_slot) ------------------------------ */

static lwb_host_status hs(int formats, long remaining)
{
    lwb_host_status s;
    memset(&s, 0, sizeof(s));
    s.formats_in_buffer = formats;
    s.labels_remaining = remaining;
    return s;
}

static lwb_flight_state sent(long quantity)
{
    lwb_flight_state f;
    memset(&f, 0, sizeof(f));
    f.quantity = quantity;
    f.remaining = quantity;
    f.fresh = true;
    return f;
}

static void test_flights(void)
{
    /* Jede Antwort 100 ms nach der vorigen; „leer“ muss 100 ms bestätigt sein (zwei Antworten). */
    long long clock_ms = 0;
    lwb_host_status s;
    lwb_flight_state f[2];

    /* Ein Format, noch nicht gezählt: Die erste „leer“-Antwort gilt nicht (frisch), danach braucht es
     * LWB_IDLE_CONFIRM in Folge (der Drucker könnte es gerade vorbereiten). */
    f[0] = sent(1);
    s = hs(0, 0);
    CHECK_INT(lwb_flights_apply(f, 1, &s, clock_ms += 100, 100), 0);
    CHECK(!f[0].fresh);
    CHECK_INT(lwb_flights_apply(f, 1, &s, clock_ms += 100, 100), 0);
    CHECK_INT(lwb_flights_apply(f, 1, &s, clock_ms += 100, 100), 1);

    /* Die zwei „leer“-Antworten müssen mindestens idle_confirm_ms auseinanderliegen: Antworten alle
     * 15 ms bei 30 ms Vorbereitung zählen erst die dritte (30 ms nach der ersten). */
    f[0] = sent(1);
    f[0].queued = true;
    f[0].fresh = false;
    s = hs(0, 0);
    CHECK_INT(lwb_flights_apply(f, 1, &s, 1000, 30), 0);
    CHECK_INT(lwb_flights_apply(f, 1, &s, 1015, 30), 0);
    CHECK_INT(f[0].idle_seen, 2);
    CHECK_INT(lwb_flights_apply(f, 1, &s, 1030, 30), 1);
    /* … und ein Rest dazwischen setzt die Zählung zurück. */
    f[0] = sent(2);
    f[0].queued = true;
    f[0].fresh = false;
    CHECK_INT(lwb_flights_apply(f, 1, &s, 2000, 30), 0);
    CHECK_INT(lwb_flights_apply(f, 1, &s, 2015, 30), 0);
    s = hs(0, 2);
    CHECK_INT(lwb_flights_apply(f, 1, &s, 2030, 30), 0);
    CHECK(f[0].started && f[0].idle_seen == 0);
    /* Selbst mit 0 ms braucht es zwei Antworten. */
    f[0] = sent(1);
    f[0].queued = true;
    f[0].fresh = false;
    s = hs(0, 0);
    CHECK_INT(lwb_flights_apply(f, 1, &s, 3000, 0), 0);
    CHECK_INT(lwb_flights_apply(f, 1, &s, 3000, 0), 1);

    /* Im Puffer gesehen, dann „leer“ (vorbereitet: noch kein Rest gemeldet), dann druckt es: Eine
     * einzelne „leer“-Antwort zählt es nicht als fertig. */
    f[0] = sent(2);
    s = hs(1, 0);
    CHECK_INT(lwb_flights_apply(f, 1, &s, clock_ms += 100, 100), 0);
    s = hs(0, 0);
    CHECK_INT(lwb_flights_apply(f, 1, &s, clock_ms += 100, 100), 0);
    CHECK_INT(f[0].idle_seen, 1);
    s = hs(0, 2);
    CHECK_INT(lwb_flights_apply(f, 1, &s, clock_ms += 100, 100), 0);
    CHECK(f[0].started && f[0].idle_seen == 0);
    CHECK_INT(lwb_flight_printed(&f[0]), 0);
    /* Begonnen und Rest 0: fertig (keine zweite Antwort nötig). */
    s = hs(0, 0);
    CHECK_INT(lwb_flights_apply(f, 1, &s, clock_ms += 100, 100), 1);
    /* Im Puffer gesehen, dann zweimal „leer“: fertig (zwischen zwei Abfragen ganz gedruckt). */
    f[0] = sent(1);
    s = hs(1, 0);
    CHECK_INT(lwb_flights_apply(f, 1, &s, clock_ms += 100, 100), 0);
    s = hs(0, 0);
    CHECK_INT(lwb_flights_apply(f, 1, &s, clock_ms += 100, 100), 0);
    CHECK_INT(lwb_flights_apply(f, 1, &s, clock_ms += 100, 100), 1);

    /* Wartet im Puffer, beginnt, druckt: Platz für das nächste, sobald es druckt und nichts wartet. */
    f[0] = sent(3);
    s = hs(1, 0);
    CHECK_INT(lwb_flights_apply(f, 1, &s, clock_ms += 100, 100), 0);
    CHECK(f[0].queued && !f[0].started);
    CHECK(!lwb_flights_slot(f, 1, &s));
    s = hs(0, 3);
    CHECK_INT(lwb_flights_apply(f, 1, &s, clock_ms += 100, 100), 0);
    CHECK(f[0].started);
    CHECK_INT(lwb_flight_printed(&f[0]), 0);
    CHECK(lwb_flights_slot(f, 1, &s));
    s = hs(0, 2);
    CHECK_INT(lwb_flights_apply(f, 1, &s, clock_ms += 100, 100), 0);
    CHECK_INT(lwb_flight_printed(&f[0]), 1);
    /* Ohne Format im Drucker: nur ein leerer Drucker gibt Platz. */
    s = hs(0, 0);
    CHECK(lwb_flights_slot(f, 0, &s));
    s = hs(1, 0);
    CHECK(!lwb_flights_slot(f, 0, &s));

    /* Zwei: das jüngere wartet (Formate im Puffer 1), dann beginnt es – das ältere ist fertig. */
    f[0] = sent(1);
    f[0].started = true;
    f[0].fresh = false;
    f[1] = sent(1);
    s = hs(1, 1);
    CHECK(!lwb_flights_slot(f, 2, &s));
    CHECK_INT(lwb_flights_apply(f, 2, &s, clock_ms += 100, 100), 0);
    CHECK(f[1].queued && !f[1].fresh);
    s = hs(0, 1);
    CHECK_INT(lwb_flights_apply(f, 2, &s, clock_ms += 100, 100), 1);
    CHECK(f[1].started);
    CHECK_INT(f[1].remaining, 1);

    /* Das jüngere nie im Puffer gesehen, „Puffer leer, Rest 1“: Ob noch das ältere (Rest 1) druckt oder
     * schon das jüngere, bleibt offen – auch nach der ersten Antwort (ein Drucker, der das wartende
     * Format vorbereitet und nicht mehr zählt). Nichts fertig, der Rest des älteren bleibt. */
    f[0] = sent(1);
    f[0].started = true;
    f[0].fresh = false;
    f[1] = sent(1);
    s = hs(0, 1);
    CHECK_INT(lwb_flights_apply(f, 2, &s, clock_ms += 100, 100), 0);
    CHECK(!f[1].started && !f[1].fresh);
    CHECK_INT(lwb_flights_apply(f, 2, &s, clock_ms += 100, 100), 0);
    CHECK(!f[1].started);
    CHECK_INT(f[0].remaining, 1);
    /* Beide fertig: das ältere sofort, das jüngere nach einer weiteren „leer“-Antwort. */
    s = hs(0, 0);
    CHECK_INT(lwb_flights_apply(f, 2, &s, clock_ms += 100, 100), 1);
    CHECK_INT(f[1].idle_seen, 1);
    f[0] = f[1];
    CHECK_INT(lwb_flights_apply(f, 1, &s, clock_ms += 100, 100), 1);

    /* Wie eben, das ältere druckt noch (Rest fällt 3 → 2): offen; das ältere rechnet mit dem gemeldeten
     * Rest (druckt schon das jüngere ^PQ2, ist das ältere ganz fertig – mehr als gedruckt zählt es so nie). */
    f[0] = sent(3);
    f[0].started = true;
    f[0].fresh = false;
    f[1] = sent(2);
    s = hs(0, 3);
    CHECK_INT(lwb_flights_apply(f, 2, &s, clock_ms += 100, 100), 0);
    s = hs(0, 2);
    CHECK_INT(lwb_flights_apply(f, 2, &s, clock_ms += 100, 100), 0);
    CHECK_INT(f[0].remaining, 2);
    CHECK(!f[1].started && !f[1].queued);
    CHECK(lwb_flights_open_pair(f, 2, &s));
    /* Danach wieder mehr Rest (1 → 2): Ein Rest wächst nie – ein neues Format hat begonnen, das jüngere. */
    s = hs(0, 1);
    CHECK_INT(lwb_flights_apply(f, 2, &s, clock_ms += 100, 100), 0);
    CHECK_INT(f[0].remaining, 1);
    s = hs(0, 2);
    CHECK_INT(lwb_flights_apply(f, 2, &s, clock_ms += 100, 100), 1);
    CHECK(f[1].started);
    CHECK_INT(f[1].remaining, 2);
    /* Hat das jüngere weniger Etiketten (^PQ1) als der Rest, gehört er sicher dem älteren: übernehmen
     * (für den Nachdruck nach einem Fehler; offen bleibt nichts). */
    f[0] = sent(3);
    f[0].started = true;
    f[0].fresh = false;
    f[1] = sent(1);
    s = hs(0, 3);
    CHECK_INT(lwb_flights_apply(f, 2, &s, clock_ms += 100, 100), 0);
    s = hs(0, 2);
    CHECK_INT(lwb_flights_apply(f, 2, &s, clock_ms += 100, 100), 0);
    CHECK_INT(f[0].remaining, 2);
    CHECK(!f[1].started && !f[1].queued);
    CHECK(!lwb_flights_open_pair(f, 2, &s));

    /* Rest größer als der des älteren: das jüngere (^PQ5) hat sicher begonnen. */
    f[0] = sent(2);
    f[0].started = true;
    f[0].remaining = 1;
    f[0].fresh = false;
    f[1] = sent(5);
    s = hs(0, 5);
    CHECK_INT(lwb_flights_apply(f, 2, &s, clock_ms += 100, 100), 1);
    CHECK(f[1].started);
    CHECK_INT(f[1].remaining, 5);

    /* Kein Rest, das jüngere war gezählt: das ältere ist fertig; das jüngere erst mit der nächsten
     * „leer“-Antwort – dazwischen kann es vorbereitet werden und dann doch noch drucken. */
    f[0] = sent(1);
    f[0].started = true;
    f[0].fresh = false;
    f[1] = sent(1);
    f[1].queued = true;
    f[1].fresh = false;
    s = hs(0, 0);
    CHECK_INT(lwb_flights_apply(f, 2, &s, clock_ms += 100, 100), 1);
    CHECK_INT(f[1].idle_seen, 1);
    f[0] = f[1];
    lwb_flight_state rendering = f[0];
    CHECK_INT(lwb_flights_apply(f, 1, &s, clock_ms += 100, 100), 1);
    f[0] = rendering;
    s = hs(0, 1);
    CHECK_INT(lwb_flights_apply(f, 1, &s, clock_ms += 100, 100), 0);
    CHECK(f[0].started && f[0].idle_seen == 0);
    /* Mit frischem jüngeren: zwei weitere „leer“-Antworten. */
    f[0] = sent(1);
    f[0].started = true;
    f[0].fresh = false;
    f[1] = sent(1);
    s = hs(0, 0);
    CHECK_INT(lwb_flights_apply(f, 2, &s, clock_ms += 100, 100), 1);
    CHECK_INT(f[1].idle_seen, 0);
    f[0] = f[1];
    CHECK_INT(lwb_flights_apply(f, 1, &s, clock_ms += 100, 100), 0);
    CHECK_INT(lwb_flights_apply(f, 1, &s, clock_ms += 100, 100), 1);

    /* Papier leer mitten im älteren (^PQ5, 2 fertig), das jüngere wartet: nichts fertig, 2 gedruckt. */
    f[0] = sent(5);
    f[0].started = true;
    f[0].remaining = 4;
    f[0].fresh = false;
    f[1] = sent(1);
    s = hs(1, 3);
    s.paper_out = true;
    CHECK_INT(lwb_flights_apply(f, 2, &s, clock_ms += 100, 100), 0);
    CHECK_INT(lwb_flight_printed(&f[0]), 2);
    CHECK(f[1].queued);
    /* Rolle endet genau mit dem älteren: Rest 0, das jüngere wartet – das ältere ist fertig. */
    s = hs(1, 0);
    s.paper_out = true;
    CHECK_INT(lwb_flights_apply(f, 2, &s, clock_ms += 100, 100), 1);
}

/* Verspätete Antworten: das jüngere nie im Puffer gesehen (lwb_flights_update, _open_pair, _settling). */
static void test_flights_waiting_counted(void)
{
    long long clock_ms = 0;
    lwb_host_status s;
    lwb_flight_state f[2];
    bool counted = false;

    /* Ohne Beleg bleibt der Fall offen (Einzeletiketten: Rest 1 kann zu beiden gehören). */
    f[0] = sent(1);
    f[0].started = true;
    f[0].fresh = false;
    f[1] = sent(1);
    s = hs(0, 1);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 0);
    CHECK(!counted);
    CHECK(!f[1].started);
    CHECK(lwb_flights_open_pair(f, 2, &s));
    CHECK(!lwb_flights_slot(f, 2, &s));
    /* NULL wie lwb_flights_apply. */
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, NULL), 0);

    /* Beleg: das jüngere wartet im Puffer, während das ältere druckt. */
    f[1] = sent(1);
    s = hs(1, 1);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 0);
    CHECK(counted);
    CHECK(f[1].queued);
    CHECK(!lwb_flights_open_pair(f, 2, &s));
    /* Rest 0 mit Puffer > 0 (zwischen zwei Formaten) belegt nichts. */
    bool between = false;
    f[0] = sent(1);
    f[0].started = true;
    f[1] = sent(1);
    s = hs(1, 0);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &between), 1);
    CHECK(!between);
    /* Mit nicht druckenden Formaten davor gesendet: Sie können selbst im Puffer zählen – kein Beleg. */
    f[0] = sent(1);
    f[0].started = true;
    f[1] = sent(1);
    f[1].with_settings = true;
    s = hs(1, 1);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &between), 0);
    CHECK(!between);
    CHECK(f[1].queued);

    /* Belegt, aber das jüngere nie im Puffer gesehen und „Puffer leer, Rest 1“ – auch nach mehreren
     * Antworten: Der Beleg entscheidet das nicht. Ein Drucker, der ein gerade empfangenes Format erst nach
     * einer Weile verbucht (länger als eine Abfrage), zeigt das, während das ältere noch druckt; „fertig“
     * gäbe Platz für ein drittes Format (früher: drei bis fünf im Drucker, Nachdruck eines nie gedruckten
     * Etiketts, beim Neustart fehlende Etiketten ohne Warnung). Offen, kein Platz. */
    f[0] = sent(1);
    f[0].started = true;
    f[0].fresh = false;
    f[1] = sent(1);
    s = hs(0, 1);
    for (int k = 0; k < 4; k++) {
        CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 0);
        CHECK(!f[1].started && !f[1].fresh);
        CHECK(lwb_flights_open_pair(f, 2, &s));
        CHECK(!lwb_flights_slot(f, 2, &s));
    }
    CHECK(counted);
    /* Verbucht: das jüngere wartet (das ältere druckte also noch); dann verlässt es den Puffer – direkt
     * belegt, das ältere ist fertig. */
    s = hs(1, 1);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 0);
    CHECK(f[1].queued);
    s = hs(0, 1);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 1);
    CHECK(f[1].started);
    CHECK(lwb_flights_slot(&f[1], 1, &s));
    /* Verspätete Antwort (das ältere ist schon fertig, das jüngere druckt): ebenso offen, bis eine Antwort es
     * direkt zeigt – hier „kein Rest“ (das ältere fertig, das jüngere danach wie ein einzelnes bestätigt). */
    f[0] = sent(1);
    f[0].started = true;
    f[0].fresh = false;
    f[1] = sent(1);
    s = hs(0, 1);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 0);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 0);
    s = hs(0, 0);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 1);
    CHECK_INT(f[1].idle_seen, 1);
    /* Mit ^PQ: das jüngere (^PQ3) hat schon eines gedruckt, Rest 2 ≤ Rest des älteren (3) – offen; das
     * ältere rechnet mit Rest 2 (nie zu viel gedruckt). */
    f[0] = sent(5);
    f[0].started = true;
    f[0].remaining = 3;
    f[1] = sent(3);
    s = hs(0, 2);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 0);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 0);
    CHECK(lwb_flights_open_pair(f, 2, &s));
    CHECK_INT(lwb_flight_printed(&f[0]), 3);
    /* Im Puffer gesehen, dann nicht mehr, Rest kleiner als die Menge des jüngeren: Das kann eine verspätete
     * Antwort sein (das jüngere druckt schon sein zweites) – oder ein Drucker, der das wartende an einer
     * Etikettengrenze des älteren schon vorbereitet, während das ältere weiterdruckt. Offen (früher: „im Puffer
     * gesehen“ genügte – ein drittes Format, Nachdruck- und Neustartstand zu hoch). Die volle Menge als Rest,
     * mindestens queued_rest, belegt den Beginn. */
    f[0] = sent(3);
    f[0].started = true;
    f[0].fresh = false;
    f[1] = sent(3);
    s = hs(1, 3);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 0);
    CHECK(f[1].queued);
    CHECK_INT(f[1].queued_rest, 3);
    s = hs(0, 2);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 0);
    CHECK(!f[1].started);
    CHECK(lwb_flights_open_pair(f, 2, &s));
    CHECK(!lwb_flights_slot(f, 2, &s));
    CHECK_INT(lwb_flight_printed(&f[0]), 1);
    s = hs(0, 3);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 1);
    CHECK(f[1].started);
    CHECK_INT(f[1].remaining, 3);
    /* Gemischte Mengen: das jüngere (^PQ2) hat weniger, als das ältere (^PQ5) beim letzten Sehen noch hatte (3).
     * Rest 2 nach dem Verlassen des Puffers ist dann nicht sicher seiner – offen; das ältere rechnet mit 2.
     * Ein späterer größerer Rest (1 → 2) belegt den Beginn. */
    f[0] = sent(5);
    f[0].started = true;
    f[0].fresh = false;
    f[0].remaining = 4;
    f[1] = sent(2);
    s = hs(1, 3);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 0);
    s = hs(0, 2);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 0);
    CHECK(lwb_flights_open_pair(f, 2, &s));
    CHECK_INT(f[0].remaining, 2);
    s = hs(0, 1);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 0);
    s = hs(0, 2);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 1);
    CHECK(f[1].started);
    /* ^PQ1: Rest 1 = volle Menge ≥ queued_rest 1 – Beginn belegt, der Vorauslauf von Einzeletiketten bleibt. */
    f[0] = sent(1);
    f[0].started = true;
    f[0].fresh = false;
    f[1] = sent(1);
    s = hs(1, 1);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 0);
    s = hs(0, 1);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 1);
    CHECK(f[1].started);
    /* Nach einem Verbindungsabbruch nicht gezeigt, dass das jüngere ankam: nicht auflösen (evtl. verloren). */
    f[0] = sent(1);
    f[0].started = true;
    f[1] = sent(1);
    f[1].unconfirmed = true;
    s = hs(0, 1);
    CHECK_INT(lwb_flights_update(f, 2, &s, clock_ms += 100, 100, &counted), 0);
    CHECK(lwb_flights_open_pair(f, 2, &s));

    /* Zu bestätigen: Puffer leer, kein Rest, ein Format im Drucker (nie druckend gesehen). */
    CHECK(lwb_flights_settling(1, &(lwb_host_status){ 0 }));
    CHECK(!lwb_flights_settling(0, &(lwb_host_status){ 0 }));
    s = hs(1, 0);
    CHECK(!lwb_flights_settling(1, &s));
    s = hs(0, 1);
    CHECK(!lwb_flights_settling(1, &s));
    /* Papier leer genau nach dem jüngeren (nie gesehen): Das ältere ist fertig, das jüngere wird bei
     * stehendem Drucker nach idle_confirm bestätigt. */
    f[0] = sent(1);
    f[0].started = true;
    f[0].fresh = false;
    f[1] = sent(1);
    f[1].fresh = false;
    s = hs(0, 0);
    s.paper_out = true;
    CHECK_INT(lwb_flights_update(f, 2, &s, 1000, 100, NULL), 1);
    CHECK(lwb_flights_settling(1, &s));
    CHECK_INT(lwb_flights_update(&f[1], 1, &s, 1050, 100, NULL), 0);
    CHECK_INT(lwb_flights_update(&f[1], 1, &s, 1100, 100, NULL), 1);

    /* Offen nur, solange der Rest zum jüngeren gehören kann (≤ seiner Menge). */
    f[0] = sent(3);
    f[0].started = true;
    f[1] = sent(2);
    f[1].fresh = false;
    s = hs(0, 2);
    CHECK(lwb_flights_open_pair(f, 2, &s));
    s = hs(0, 3);
    CHECK(!lwb_flights_open_pair(f, 2, &s));
    CHECK(!lwb_flights_open_pair(f, 1, &s));
}

/*
 * Simulation in Millisekunden-Schritten: ein Drucker mit Zählverzögerung (ein empfangenes Format zählt
 * erst `lag` ms später im Puffer und kann erst dann beginnen) bzw. einer, der wartende Formate nicht zählt,
 * gegen dieselbe Schleife wie wait_for_slot (Abfrage, lwb_flights_update, sofort nach dem Senden erneut
 * fragen, sonst `poll` ms warten). Geprüft wird bei jeder Antwort, dass die Zählung stimmt: Ohne offenes
 * Paar sind genau die gemeldeten Etiketten gedruckt; bei offenem Paar bzw. zu bestätigendem Format liegt
 * die Wahrheit zwischen dem sicheren Stand (Grenze des Nachdrucks, lwb_reprint_certain) und dem höchsten
 * möglichen. Daraus folgen Nachdruck (nie ein nicht gedrucktes Etikett) und Neustart (nichts fehlt ohne
 * Warnung, flights_to_resend). Außerdem: nie mehr als zwei Formate im Drucker.
 */
typedef struct sim_config {
    long label_ms;      /* Druckzeit je Etikett */
    long poll_ms;       /* Abfrageabstand (lookahead_poll) */
    long rtt_ms;        /* Abfrage bis Auswertung der Antwort (erzeugt nach der Hälfte) */
    long lag_ms;        /* Zählverzögerung */
    long quantity;      /* ^PQ je Format */
    int formats;
    bool counts_waiting;
    /* Zeigt ein wartendes Format im Puffer, nimmt es aber an der nächsten Etikettengrenze des druckenden
     * heraus (bereitet es vor), während jenes weiterdruckt (^PQ > 1) – nicht nach dem ZPL-Handbuch, aber
     * denkbar (ein Drucker, der vorbereitet, und eine Antwort zwischen zwei Etiketten). */
    bool prepares_at_boundary;
    bool proven;        /* Beleg „zählt wartende Formate“ schon gesetzt (z. B. durch eine einzelne falsche Antwort) */
    long late_ms;       /* die zweite Antwort nach dem Senden von Format `late_format` wird so viel später erzeugt */
    int late_format;
    long idle_confirm_ms;
} sim_config;

typedef struct sim_result {
    int max_in_printer;
    int advances;
    long printed;
    long counted;       /* vom Backend gezählt */
    long accounting_errors;
    long open_replies;
} sim_result;

typedef struct sim_format {
    int id;
    long quantity;
    long counted_at;
    bool prepared;      /* prepares_at_boundary: schon aus dem Puffer genommen */
} sim_format;

static sim_result sim_run(const sim_config *c)
{
    sim_result r;
    memset(&r, 0, sizeof(r));
    sim_format queue[32];
    int queued = 0;
    int batch = -1;
    long batch_rem = 0, label_end = 0;
    long t = 0;
    /* Druckwerk bis zum Zeitpunkt `until` laufen lassen. */
#define SIM_ADVANCE(until)                                                                               \
    for (long until_ = (until); t < until_; t++) {                                                       \
        if (batch >= 0 && t >= label_end) {                                                              \
            batch_rem--;                                                                                 \
            r.printed++;                                                                                 \
            if (batch_rem > 0) {                                                                         \
                label_end = t + c->label_ms;                                                             \
                for (int p_ = 0; c->prepares_at_boundary && p_ < queued; p_++)                           \
                    queue[p_].prepared = queue[p_].prepared || t >= queue[p_].counted_at;                \
            } else {                                                                                     \
                batch = -1;                                                                              \
                if (queued == 0)                                                                         \
                    r.advances++;                                                                        \
            }                                                                                            \
        }                                                                                                \
        if (batch < 0 && queued > 0 && t >= queue[0].counted_at) {                                       \
            batch = queue[0].id;                                                                         \
            batch_rem = queue[0].quantity;                                                               \
            label_end = t + c->label_ms;                                                                 \
            memmove(queue, queue + 1, (size_t)(--queued) * sizeof(*queue));                              \
        }                                                                                                \
    }

    lwb_flight_state fl[LWB_LOOKAHEAD];
    size_t n = 0;
    int next = 0;
    int replies_since_send = 0;
    int last_sent = -1;
    bool counted = c->proven;
    long done_labels = 0;
    while (t < 1000000) {
        /* Abfrage: Antwort nach rtt/2 erzeugt (ggf. verspätet), nach rtt ausgewertet. */
        long late = (c->late_ms > 0 && last_sent == c->late_format && replies_since_send == 1) ? c->late_ms : 0;
        long generated = t + c->rtt_ms / 2 + late;
        SIM_ADVANCE(generated);
        lwb_host_status st;
        memset(&st, 0, sizeof(st));
        int fib = 0;
        for (int k = 0; k < queued; k++)
            fib += t >= queue[k].counted_at && !(batch >= 0 && queue[k].prepared);
        if (!c->counts_waiting && batch >= 0)
            fib = 0;
        st.formats_in_buffer = fib;
        st.labels_remaining = batch >= 0 ? batch_rem : 0;
        long truth = r.printed;
        SIM_ADVANCE(generated + c->rtt_ms - c->rtt_ms / 2);
        replies_since_send++;
        size_t done = lwb_flights_update(fl, n, &st, t, c->idle_confirm_ms, &counted);
        /* Stand wie note_reprint (offenes Paar: low/high) bzw. ein noch zu bestätigendes Format. */
        long low = done_labels, high;
        for (size_t k = 0; k < done; k++)
            low += fl[k].quantity;
        for (size_t k = done; k < n; k++)
            low += lwb_flight_printed(&fl[k]);
        high = low;
        if (n - done == 2 && lwb_flights_open_pair(&fl[done], 2, &st)) {
            long rem = st.labels_remaining;
            low = done_labels + fl[done].quantity - (rem < fl[done].quantity ? rem : fl[done].quantity);
            high = done_labels + fl[done].quantity + fl[done + 1].quantity - rem;
            r.open_replies++;
        } else if (lwb_flights_settling(n - done, &st)) {
            for (size_t k = done; k < n; k++)
                high += fl[k].quantity - lwb_flight_printed(&fl[k]);
        }
        if (truth < low || truth > high) {
            if (r.accounting_errors++ < 3)
                fprintf(stderr, "  [sim lag %ld q %ld counts %d prepares %d proven %d] t=%ld: gedruckt %ld, Backend "
                                "%ld…%ld (Puffer %d, Rest %ld)\n", c->lag_ms, c->quantity, c->counts_waiting,
                        c->prepares_at_boundary, c->proven, t,
                        truth, low, high, st.formats_in_buffer, st.labels_remaining);
        }
        for (size_t k = 0; k < done; k++) {
            done_labels += fl[0].quantity;
            memmove(fl, fl + 1, (n - 1) * sizeof(*fl));
            n--;
        }
        if (next >= c->formats && n == 0 && lwb_status_idle(&st) && batch < 0 && queued == 0)
            break;
        if (next < c->formats && queued < 32 && lwb_flights_slot(fl, n, &st)) {
            SIM_ADVANCE(t + 1);
            queue[queued].id = next;
            queue[queued].quantity = c->quantity;
            queue[queued].counted_at = t + c->lag_ms;
            queue[queued].prepared = false;
            queued++;
            int in_printer = queued + (batch >= 0);
            if (in_printer > r.max_in_printer)
                r.max_in_printer = in_printer;
            fl[n] = sent(c->quantity);
            n++;
            last_sent = next++;
            replies_since_send = 0;
            continue;   /* sofort wieder fragen (wie nach launch) */
        }
        SIM_ADVANCE(t + c->poll_ms);
    }
#undef SIM_ADVANCE
    r.counted = done_labels;
    return r;
}

static void test_flights_count_lag_sim(void)
{
    /* ZD421t: Etikett 300 ms, Abfrage alle 100 ms. Zählverzögerung 0, unter einer Abfrage, 1,5 und 4
     * Abfragen – unter idle_confirm (sonst sähe ein einzelnes, noch nicht verbuchtes Format wie ein leerer
     * Drucker aus: die bekannte Lücke wie bei der Vorbereitung, ARCHITECTURE.md §10). */
    const long lags[] = { 0, 50, 150, 400 };
    const long quantities[] = { 1, 3 };
    for (size_t a = 0; a < sizeof(lags) / sizeof(lags[0]); a++) {
        for (size_t b = 0; b < 2; b++) {
            for (int proven = 0; proven <= 1; proven++) {
                sim_config c = { .label_ms = 300, .poll_ms = 100, .rtt_ms = 10, .lag_ms = lags[a],
                                 .quantity = quantities[b], .formats = 20, .counts_waiting = true,
                                 .proven = proven != 0, .idle_confirm_ms = 500 };
                sim_result r = sim_run(&c);
                CHECK(r.max_in_printer <= 2);
                CHECK_INT(r.accounting_errors, 0);
                CHECK_INT(r.printed, 20 * quantities[b]);
                CHECK_INT(r.counted, 20 * quantities[b]);
                /* Verbucht der Drucker schneller, als abgefragt wird, sieht das Backend das wartende Format im
                 * Puffer: nur am Ende ein Vorschub. Langsamer verbucht, verpasst es das Fenster evtl. – dann
                 * bleibt das Paar offen (kein drittes Format), was einen Vorschub kosten kann, nie Etiketten. */
                if (lags[a] < c.poll_ms)
                    CHECK_INT(r.advances, 1);
            }
        }
    }
    /* Ein einzelner falscher Beleg (z. B. eine Antwort zwischen zwei Etiketten) bei einem Drucker, der
     * wartende Formate nicht zählt: früher bis zu 18 Formate im Drucker und falsche Zählung für den ganzen
     * Auftrag. Jetzt höchstens zwei, Zählung stimmt (Vorschub je Format ist der Preis). */
    for (size_t b = 0; b < 2; b++) {
        sim_config c = { .label_ms = 300, .poll_ms = 100, .rtt_ms = 10, .lag_ms = 0, .quantity = quantities[b],
                         .formats = 20, .counts_waiting = false, .proven = true, .idle_confirm_ms = 200 };
        sim_result r = sim_run(&c);
        CHECK(r.max_in_printer <= 2);
        CHECK_INT(r.accounting_errors, 0);
        CHECK_INT(r.counted, 20 * quantities[b]);
        CHECK(r.open_replies > 0);
    }
    /* Ein Drucker, der das wartende Format im Puffer zeigt, es aber an der nächsten Etikettengrenze des
     * druckenden (^PQ > 1) schon herausnimmt, während jenes weiterdruckt: „im Puffer gesehen, jetzt nicht
     * mehr“ belegt dann nicht, dass es begonnen hat – nur zusammen mit seiner vollen Menge als Rest, die
     * mindestens der Rest des älteren beim letzten Sehen ist (queued_rest). Früher: bis zu 9 Formate im
     * Drucker, Nachdruck nie gedruckter Etiketten, beim Neustart Etiketten still verloren. Auch gemischte
     * Mengen (das jüngere kleiner als der Rest des älteren) und mit verspäteter Antwort. */
    const long boundary_quantities[] = { 2, 3, 5 };
    for (size_t b = 0; b < 3; b++) {
        for (int late = 0; late <= 1; late++) {
            sim_config c = { .label_ms = 300, .poll_ms = 100, .rtt_ms = 10, .lag_ms = 0,
                             .quantity = boundary_quantities[b], .formats = 12, .counts_waiting = true,
                             .prepares_at_boundary = true, .late_ms = late ? 350 : 0, .late_format = 5,
                             .idle_confirm_ms = 200 };
            sim_result r = sim_run(&c);
            CHECK(r.max_in_printer <= 2);
            CHECK_INT(r.accounting_errors, 0);
            CHECK_INT(r.printed, 12 * boundary_quantities[b]);
            CHECK_INT(r.counted, 12 * boundary_quantities[b]);
        }
    }
    /* Verspätete Antwort (erzeugt erst 350 ms später, das ältere ist dann fertig): kostet höchstens einen
     * Vorschub, die Zählung stimmt. */
    for (size_t b = 0; b < 2; b++) {
        sim_config c = { .label_ms = 300, .poll_ms = 100, .rtt_ms = 10, .lag_ms = 0, .quantity = quantities[b],
                         .formats = 20, .counts_waiting = true, .proven = true, .late_ms = 350, .late_format = 7,
                         .idle_confirm_ms = 200 };
        sim_result r = sim_run(&c);
        CHECK(r.max_in_printer <= 2);
        CHECK_INT(r.accounting_errors, 0);
        CHECK_INT(r.counted, 20 * quantities[b]);
        CHECK(r.advances <= 2);
    }
}

/* Nachdruck bei offenem Paar: nur, was in beiden Fällen zu den letzten gehört (lwb_reprint_certain). */
static void test_reprint_certain(void)
{
    CHECK_INT(lwb_reprint_certain(5, 5, 2), 2);   /* nicht offen */
    CHECK_INT(lwb_reprint_certain(1, 1, 3), 1);
    CHECK_INT(lwb_reprint_certain(0, 0, 2), 0);
    /* L001, L002 sicher fertig, L003 offen: von 2 nur L002 (L001 gehört dazu, wenn L003 noch druckt;
     * L003, wenn es fertig ist – beides nicht sicher). */
    CHECK_INT(lwb_reprint_certain(2, 3, 2), 1);
    CHECK_INT(lwb_reprint_certain(0, 1, 1), 0);   /* mitten im 1.: vielleicht noch keins fertig */
    CHECK_INT(lwb_reprint_certain(4, 5, 1), 0);
    CHECK_INT(lwb_reprint_certain(4, 6, 5), 3);   /* jüngeres mit ^PQ2: zwei offen */
    CHECK_INT(lwb_reprint_certain(4, 6, 2), 0);
    CHECK_INT(lwb_reprint_certain(3, 2, 2), 2);   /* high < low zählt wie low */
}

/* --- Rahmen ------------------------------------------------------------------------------ */

typedef struct test_case {
    const char *name;
    void (*run)(void);
} test_case;

static const test_case TESTS[] = {
    { "split_standard", test_split_standard },
    { "split_chunked", test_split_chunked },
    { "split_custom_prefixes", test_split_custom_prefixes },
    { "split_prefix_change", test_split_prefix_change },
    { "split_binary_graphic", test_split_binary_graphic },
    { "split_edge_cases", test_split_edge_cases },
    { "download_detection", test_download_detection },
    { "format_analyze", test_format_analyze },
    { "format_quantity", test_format_quantity },
    { "format_pq", test_format_pq },
    { "host_status", test_host_status },
    { "host_status_noise", test_host_status_noise },
    { "directory", test_directory },
    { "uri", test_uri },
    { "flights", test_flights },
    { "flights_waiting_counted", test_flights_waiting_counted },
    { "flights_count_lag_sim", test_flights_count_lag_sim },
    { "reprint_certain", test_reprint_certain },
};

int main(int argc, char **argv)
{
    int run = 0;
    for (size_t k = 0; k < sizeof(TESTS) / sizeof(TESTS[0]); k++) {
        bool selected = argc < 2;
        for (int a = 1; a < argc; a++) {
            if (strstr(TESTS[k].name, argv[a]) != NULL)
                selected = true;
        }
        if (!selected)
            continue;
        g_current = TESTS[k].name;
        long before = g_failures;
        TESTS[k].run();
        printf("%s %s\n", g_failures == before ? "ok  " : "FAIL", TESTS[k].name);
        run++;
    }
    printf("%d Tests, %ld Prüfungen, %ld Fehler\n", run, g_checks, g_failures);
    return g_failures == 0 ? 0 : 1;
}
