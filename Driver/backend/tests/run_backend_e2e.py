#!/usr/bin/env python3
"""
run_backend_e2e.py – End-to-End-Tests des CUPS-Backends ``labelwerk`` gegen einen nachgebildeten
Zebra-Drucker (fake_zebra.py).

Das echte Backend wird wie von CUPS gestartet (argv[0] bzw. DEVICE_URI = labelwerk://127.0.0.1:port,
argv 1–5, Druckdaten auf stdin bzw. als Datei in argv[6]); kurze Zeiten über LW_BACKEND_*.
Geprüft wird jeweils:

* jedes Etikett genau einmal gedruckt (auch ^PQ > 1); Vorauslauf: höchstens zwei druckende Formate im
  Drucker, davon höchstens eines wartend im Empfangspuffer – und mindestens eines wartend, solange
  eines druckt, damit der Drucker durchdruckt (im Abreißmodus nur ein Vorschub an die Abreißkante je
  Auftrag statt je Etikett, ``tear_off_advances``);
* der Auftrag endet erst, wenn der Drucker fertig ist;
* Papier leer / Farbband leer / Druckkopf offen / Pause: STATE-Meldungen gesetzt und wieder gelöscht,
  deutsche INFO-Meldung, Fortsetzen nach dem Beheben (der Drucker druckt das unterbrochene Etikett
  wegen ^JZY erneut – der Nachbau verliert es ohne ^JZY);
* Drucker beim Einlegen aus- und eingeschaltet: Wiederverbinden, Rest erneut gesendet;
* nur die Netzverbindung bricht ab, während der Drucker wartet, und die Rolle wird in der Zeit
  eingelegt: nichts erneut gesendet (Neustart-Merker R:LWJOB.GRF vorhanden) – auch mit ^PQ;
* Drucker mitten im Druck ohne Fehler aus- und eingeschaltet: Rest erneut gesendet;
* Neustart nach Steuerzeichenwechsel im Auftrag (^CC/~CT): Antwort mit den gespeicherten Zeichen;
* Drucker ohne ^HW-Antwort: nach einem Abbruch nichts automatisch wiederholen, WARNING;
* „Aufträge vor dem Drucken abbrechen“ (~JA im Kopf): ^JZY erst danach, Pause lwCancelDelay;
* am Stück gesendet und Verbindung mitten im Senden weg: Fehler statt alles doppelt;
* Filter liefert langsam: das erste Etikett druckt, bevor der Auftrag vollständig gelesen ist;
* Abbrechen (SIGTERM): ~JA leert den Druckerpuffer (auch das wartende Format);
* Drucker ohne ~HS-Antwort, EPL, lwResumeOnError=False, ?mode=stream: Senden am Stück;
* eigene Steuerzeichen („Intern“), Kopien aus einer Datei, Drucker anfangs nicht erreichbar;
* Downloads (~DY mit Binärdaten): danach keine ~HS-Abfrage mehr mitten in den Daten;
* Nachdruck nach Etiketten-/Farbbandende (Auftragsoption ``lwReprintAfterError`` – so kommt der
  Warteschlangen-Standard ``lwReprintAfterError-default`` an –, ersatzweise URI ``reprint=N``):
  0/1/2/3/mehr als fertig, Optionsname ohne Groß-/Kleinschreibung, ungültiger Wert = 1, ^PQ-Mengen, Rolle endet genau mit dem Auftrag, Farbband leer, ein
  Medienfehler, der von selbst verschwindet, Abbruch im Fehler und Kopf offen (beide ohne Nachdruck);
  ein Format, das beim Fehler schon im Drucker wartet, druckt nach dem Beheben vor dem Nachdruck;
* Druckjournal (``LW_JOURNAL_DIR``): job.zpl wie empfangen, meta.json mit Etiketten, Status.

Die übrigen Fälle laufen mit ``reprint=0`` (jedes Etikett genau einmal).

Aufruf:
    run_backend_e2e.py --backend build/labelwerk [--quick] [--only MUSTER] [--wrapper "valgrind -q"]
"""

from __future__ import annotations

import argparse
import collections
import dataclasses
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from typing import Callable, Dict, List, Optional, Sequence, Tuple

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

from fake_zebra import Fault, FakeZebra  # noqa: E402

FAST_ENV = {
    "LW_BACKEND_POLL_MS": "15",
    "LW_BACKEND_ERROR_POLL_MS": "40",
    # Zwei „leer“-Antworten für ein nie begonnenes Format mindestens so weit auseinander (länger als die
    # Vorbereitung RENDER_TIME; am echten Drucker 200 ms).
    "LW_BACKEND_IDLE_CONFIRM_MS": "60",
    "LW_BACKEND_REPLY_TIMEOUT_MS": "400",
    "LW_BACKEND_STALL_MS": "1500",
    "LW_BACKEND_RECONNECT_MS": "50",
    "LW_BACKEND_RECONNECT_MAX_MS": "200",
    "LW_BACKEND_CONNECT_TIMEOUT_MS": "1000",
    "LW_BACKEND_CANCEL_DELAY_MS": "50",
    # Ein Backend, dessen Testdrucker schon geschlossen ist, gibt nach höchstens ~20 s auf, statt endlos neu
    # zu verbinden: Bekäme ein späterer Testdrucker denselben Port, schickte es ihm seine eigenen Formate
    # (gleicher Merker, gleiche Namen L00x) – das sah aus wie doppelt gedruckte Etiketten.
    "LW_BACKEND_RECONNECT_LIMIT": "100",
}


class Failure(AssertionError):
    pass


def check(condition: bool, message: str) -> None:
    if not condition:
        raise Failure(message)


def make_job(labels: Sequence[Tuple[str, int]], fp: str = "^", cp: str = "~", d: str = ",",
             prologue: bool = True, rtc_between: bool = False) -> bytes:
    """ZPL wie vom Filter: Kopf, je Etikett ein Format mit ^PQ (optional ^ST-Formate dazwischen)."""
    parts: List[str] = []
    if prologue:
        parts.append(f"{cp}SD15\n{cp}TA010\n{cp}JSN\n")
    for index, (name, quantity) in enumerate(labels):
        if rtc_between and index > 0:
            parts.append(f"{fp}XA{fp}ST11{d}13{d}2026{d}10{d}00{d}{index:02d}{d}M{fp}XZ\n")
        parts.append(f"{fp}XA\n{fp}PW832\n{fp}LL609\n{fp}FO0{d}0{fp}GFA{d}2{d}2{d}1{d}0F0F{fp}FS\n"
                     f"{fp}FO10{d}10{fp}FD{name}{fp}FS\n{fp}PQ{quantity}\n{fp}XZ\n")
    return "".join(parts).encode("latin-1")


def labels(count: int, quantity: int = 1, prefix: str = "L") -> List[Tuple[str, int]]:
    return [(f"{prefix}{i + 1:03d}", quantity) for i in range(count)]


class Run:
    def __init__(self, returncode: int, stderr: str, duration: float):
        self.returncode = returncode
        self.stderr = stderr
        self.duration = duration

    def lines(self, prefix: str) -> List[str]:
        return [line[len(prefix) + 2:] for line in self.stderr.splitlines() if line.startswith(prefix + ": ")]


class Context:
    def __init__(self, backend: str, wrapper: List[str], quick: bool):
        self.backend = backend
        self.wrapper = wrapper
        self.quick = quick
        # Druckjournal aller Läufe (eigene Fälle setzen LW_JOURNAL_DIR selbst).
        self.journal = tempfile.mkdtemp(prefix="lwbackend-journal-")
        # Alle gestarteten Backends: nach jedem Fall beendet (reap), auch wenn ein check() zwischen start()
        # und communicate() scheitert – sonst liefe es weiter und verbände sich mit späteren Testdruckern.
        self.processes: List[subprocess.Popen] = []

    def reap(self) -> None:
        """Beendet Backends, die nach einem Fall noch laufen."""
        for process in self.processes:
            if process.poll() is None:
                process.kill()
                try:
                    process.communicate(timeout=10)
                except (subprocess.TimeoutExpired, ValueError, OSError):
                    pass
        self.processes.clear()

    def start(self, printer: FakeZebra, data: bytes, options: str = "", uri_suffix: str = "",
              file_copies: Optional[int] = None, env: Optional[Dict[str, str]] = None,
              port: Optional[int] = None, keep_stdin: bool = False,
              reprint: Optional[int] = 0) -> Tuple[subprocess.Popen, Optional[str]]:
        """`reprint`: URI-Option reprint=N (None = ohne, d. h. Standard 1)."""
        uri = f"labelwerk://127.0.0.1:{port or printer.port}{uri_suffix}"
        if reprint is not None:
            uri += ("&" if "?" in uri else "?") + f"reprint={reprint}"
        environment = dict(os.environ)
        environment.pop("PPD", None)
        environment.update(FAST_ENV)
        environment["LW_JOURNAL_DIR"] = self.journal
        environment["PRINTER"] = "E2E"
        environment["DEVICE_URI"] = uri
        if env:
            environment.update(env)
        args = [uri, "42", "tester", "Etiketten", str(file_copies or 1), options]
        path = None
        if file_copies is not None:
            handle, path = tempfile.mkstemp(prefix="lwbackend-", suffix=".zpl")
            with os.fdopen(handle, "wb") as f:
                f.write(data)
            args.append(path)
        process = subprocess.Popen(self.wrapper + [self.backend] + args[1:] if self.wrapper else args,
                                   executable=None if self.wrapper else self.backend,
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   env=environment)
        self.processes.append(process)
        if file_copies is None:
            process.stdin.write(data)
        if not keep_stdin:
            process.stdin.close()
            # communicate() würde in manchen Python-Versionen (z. B. 3.12 auf CI) eine bereits
            # geschlossene stdin flushen und mit „flush of closed file“ abbrechen.
            process.stdin = None
        return process, path

    def run(self, printer: FakeZebra, data: bytes, timeout: float = 30, **kwargs) -> Run:
        started = time.monotonic()
        process, path = self.start(printer, data, **kwargs)
        try:
            _, stderr = process.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            process.kill()
            _, stderr = process.communicate()
            raise Failure("Backend hat nicht rechtzeitig beendet:\n" + stderr.decode(errors="replace")[-3000:])
        finally:
            if path:
                os.unlink(path)
        return Run(process.returncode, stderr.decode("utf-8", errors="replace"), time.monotonic() - started)


def assert_exactly_once(printer: FakeZebra, expected: Sequence[Tuple[str, int]], copies: int = 1) -> None:
    counts = collections.Counter(printer.printed)
    want = collections.Counter()
    for name, quantity in expected:
        want[name] += quantity * copies
    missing = {k: want[k] - counts[k] for k in want if counts[k] < want[k]}
    extra = {k: counts[k] - want[k] for k in counts if counts[k] > want[k]}
    check(not missing and not extra,
          f"Etiketten nicht genau einmal gedruckt – fehlend {missing}, doppelt {extra}, verloren {printer.lost}, "
          f"{printer.connections} Verbindung(en)")


def wait_until_printed(printer: FakeZebra, count: int, timeout: float = 5) -> None:
    """Am Stück gesendet: Das Backend ist fertig, bevor der Drucker gedruckt hat – warten."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        with printer.lock:
            done = len(printer.printed) + len(printer.lost) >= count and printer.idle()
        if done:
            return
        time.sleep(0.01)


def assert_lookahead(printer: FakeZebra) -> None:
    """Vorauslauf: höchstens zwei druckende Formate im Drucker, davon höchstens eines wartend."""
    check(printer.max_outstanding <= 2, f"{printer.max_outstanding} druckende Formate gleichzeitig im Drucker")
    check(printer.max_waiting <= 1, f"{printer.max_waiting} Formate warteten gleichzeitig im Puffer")


GUARD_MESSAGE = "Drucker zählt das wartende Format nicht im Empfangspuffer"


# Verspätete ~HS-Antworten (late_status): höchstens so lange wartet der Testdrucker auf den Druckbeginn.
LATE = 2.0


def assert_late_replies(printer: FakeZebra, run_text: str, expected: int) -> None:
    """Verspätete ~HS-Antworten (late_status) sind eingetreten und sahen das gerade gesendete Format nie
    im Puffer, sondern druckend (Puffer 0, Rest > 0) – sonst prüfte der Fall nichts. Der Vorauslauf bleibt an."""
    check(len(printer.late_snapshots) == expected,
          f"{len(printer.late_snapshots)} verspätete Antworten statt {expected}")
    check(all(formats == 0 and remaining > 0 for formats, remaining in printer.late_snapshots),
          f"verspätete Antwort sah das Format nicht druckend: {printer.late_snapshots}")
    check(GUARD_MESSAGE not in run_text, "Vorauslauf wegen einer verspäteten Antwort abgeschaltet")


def reprinted_labels(printer: FakeZebra) -> List[str]:
    """Vom Backend nachgedruckte Etiketten (jede weitere Kopie; ^JZY druckt das unterbrochene Etikett nur
    einmal fertig)."""
    counts = collections.Counter(printer.printed)
    return [name for name, count in sorted(counts.items()) for _ in range(count - 1)]


def assert_reprint_safe(printer: FakeZebra, run: "Run", fault: Fault, setting: int, job: Sequence[str]) -> None:
    """Nachdruck, wenn offen sein kann, welches Format beim Fehler druckte: Jedes Etikett des Auftrags ist
    gedruckt, nachgedruckt nur Etiketten, die wirklich zu den letzten `setting` vor dem Fehler fertigen
    gehören (nie falscher Inhalt) – fehlt einer davon, warnt das Backend."""
    check(set(printer.printed) == set(job) and not printer.lost, f"gedruckt {printer.printed}, verloren {printer.lost}")
    before = fault.printed_before or []
    allowed = before[-setting:] if setting > 0 else []
    reprints = reprinted_labels(printer)
    check(all(name in allowed for name in reprints) and len(reprints) == len(set(reprints)),
          f"nachgedruckt {reprints}, vor dem Fehler fertig {before} – erlaubt nur {allowed}")
    if len(reprints) < len(allowed):
        check(any("offen, ob" in line and "bitte prüfen" in line for line in run.lines("WARNING")),
              f"nur {reprints} statt {allowed} nachgedruckt, ohne Warnung: {run.lines('WARNING')}")


def check_reprint_order(printed: Sequence[str], before: Sequence[str], interrupted: str,
                        reprints: Sequence[str], rest: Sequence[str]) -> None:
    """Nach dem Fehler: das unterbrochene Etikett (^JZY), dann – falls es beim Fehler schon im Drucker
    wartete – das nächste Format, dann die Nachdrucke, dann der Rest."""
    head = list(before) + [interrupted]
    options = [head + list(reprints) + list(rest)]
    if rest and reprints:
        options.append(head + list(rest[:1]) + list(reprints) + list(rest[1:]))
    check(list(printed) in options, f"Reihenfolge {list(printed)}, erwartet eine von {options}")


def assert_ok(run: Run) -> None:
    check(run.returncode == 0, f"Exitcode {run.returncode}\n{run.stderr[-3000:]}")


def assert_states(run: Run, keyword: str) -> None:
    states = run.lines("STATE")
    check(f"+{keyword}" in states, f"STATE +{keyword} fehlt: {states}")
    check(f"-{keyword}" in states, f"STATE -{keyword} fehlt: {states}")
    check(states.index(f"+{keyword}") < len(states) - 1 - states[::-1].index(f"-{keyword}"),
          f"STATE -{keyword} vor +{keyword}: {states}")


# --- Testfälle ------------------------------------------------------------------------------

def test_normal(ctx: Context) -> None:
    printer = FakeZebra(print_time=0.03)
    try:
        job = labels(8)
        run = ctx.run(printer, make_job(job, rtc_between=True))
        assert_ok(run)
        assert_exactly_once(printer, job)
        check(printer.idle(), "Auftrag endete, bevor der Drucker fertig war")
        assert_lookahead(printer)
        check(run.duration >= 8 * 0.03, f"Auftrag zu schnell beendet ({run.duration:.2f} s)")
        infos = run.lines("INFO")
        check("Etikett 1 von 8" in infos and ("Etikett 8 von 8" in infos or "Alle 8 Etiketten gedruckt." in infos),
              f"Fortschritt fehlt: {infos}")
        check("Alle 8 Etiketten gedruckt." in infos, f"Abschlussmeldung fehlt: {infos}")
        check(printer.formats_received[0].upper().startswith("^XA^JZY^XZ"), "^XA^JZY^XZ nicht zuerst gesendet")
        check(bytes(printer.received).find(b"~SD15") > 0, "Auftragskopf fehlt")
        check(len([f for f in printer.formats_received if "^ST" in f]) == 7, "^ST-Formate fehlen")
        check(not run.lines("STATE") or set(run.lines("STATE")) <= {"-connecting-to-device"},
              f"unerwartete STATE-Meldungen: {run.lines('STATE')}")
    finally:
        printer.close()


def fault_case(kind: str, keyword: str, text: str) -> Callable[[Context], None]:
    def test(ctx: Context) -> None:
        printer = FakeZebra(print_time=0.03, faults=[Fault(after_labels=4, kind=kind, clear_after=0.6)])
        try:
            job = labels(10)
            run = ctx.run(printer, make_job(job))
            assert_ok(run)
            assert_exactly_once(printer, job)
            check(not printer.lost, f"verlorene Etiketten: {printer.lost}")
            assert_states(run, keyword)
            check(any(line.startswith(text) for line in run.lines("INFO")), f"INFO „{text} …“ fehlt: {run.lines('INFO')}")
            assert_lookahead(printer)
            check(printer.idle(), "Auftrag endete, bevor der Drucker fertig war")
        finally:
            printer.close()
    return test


def test_quantity_batches(ctx: Context) -> None:
    printer = FakeZebra(print_time=0.02, min_queries=2, faults=[Fault(after_labels=6, kind="paper", clear_after=0.5)])
    try:
        job = labels(3, quantity=4)
        run = ctx.run(printer, make_job(job))
        assert_ok(run)
        assert_exactly_once(printer, job)
        check(len(printer.printed) == 12, f"{len(printer.printed)} statt 12 Etiketten")
        infos = run.lines("INFO")
        check("Etikett 12 von 12" in infos or any(line.startswith("Alle 12 Etiketten gedruckt") for line in infos),
              f"Fortschritt mit ^PQ fehlt: {infos}")
        assert_states(run, "media-empty-error")
    finally:
        printer.close()


def test_power_cycle(ctx: Context) -> None:
    """Papier leer, Drucker zum Einlegen aus- und eingeschaltet: Puffer weg, Verbindung weg."""
    printer = FakeZebra(print_time=0.02, min_queries=2, faults=[Fault(after_labels=5, kind="paper", clear_after=0.6,
                                                         power_cycle=True)])
    try:
        job = [("A", 3), ("B", 4), ("C", 2)]
        run = ctx.run(printer, make_job(job))
        assert_ok(run)
        assert_exactly_once(printer, job)
        check(printer.power_cycles == 1, "kein Neustart simuliert")
        check(printer.connections >= 2, "Backend hat nicht neu verbunden")
        check(any("erneut gesendet" in line for line in run.lines("INFO")), f"Wiederholung nicht gemeldet: {run.lines('INFO')}")
        # Kopf nach dem Neustart erneut gesendet.
        check(bytes(printer.received).count(b"~SD15") == 2, "Auftragskopf nach Neustart nicht erneut gesendet")
        assert_states(run, "media-empty-error")
    finally:
        printer.close()


def test_cancel(ctx: Context) -> None:
    """Abbruch, während ein Format druckt und das nächste im Puffer wartet: ~JA verwirft beide."""
    printer = FakeZebra(print_time=0.05)
    try:
        job = labels(40)
        process, _ = ctx.start(printer, make_job(job))
        deadline = time.monotonic() + 10
        while len(printer.printed) < 3 and time.monotonic() < deadline:
            time.sleep(0.01)
        check(wait_for(lambda: bool(printer.queue), timeout=2), "kein Format wartete im Puffer")
        process.send_signal(signal.SIGTERM)
        _, stderr = process.communicate(timeout=10)
        check(process.returncode == 0, f"Exitcode {process.returncode} nach Abbruch")
        # Auf das Bearbeiten von ~JA warten statt fester Zeit: Das Backend sendet es sofort (auch mit offener
        # ~HS-Abfrage), ein Drucker, der die Abfrage davor langsam bearbeitet, liest es aber erst danach.
        check(wait_for(lambda: "JA" in printer.control_commands, timeout=2), "~JA nach dem Abbruch nicht gesendet")
        check(wait_for(printer.idle, timeout=2), "Druckerpuffer nach ~JA nicht leer")
        check(len(printer.printed) < 40, "Abbruch hat nichts bewirkt")
        after_cancel = len(printer.printed)
        time.sleep(0.3)
        check(len(printer.printed) == after_cancel, "nach ~JA weitergedruckt (wartendes Format nicht verworfen)")
        assert_lookahead(printer)
        check("Auftrag abgebrochen" in stderr.decode(errors="replace"), "Abbruch nicht gemeldet")
    finally:
        printer.close()


def test_cancel_while_paper_out(ctx: Context) -> None:
    printer = FakeZebra(print_time=0.02, faults=[Fault(after_labels=2, kind="paper", clear_after=30)])
    try:
        process, _ = ctx.start(printer, make_job(labels(10)))
        deadline = time.monotonic() + 10
        while not printer.paper_out and time.monotonic() < deadline:
            time.sleep(0.01)
        time.sleep(0.2)
        process.send_signal(signal.SIGTERM)
        _, stderr = process.communicate(timeout=10)
        text = stderr.decode(errors="replace")
        check(process.returncode == 0, f"Exitcode {process.returncode}")
        check("STATE: +media-empty-error" in text and "STATE: -media-empty-error" in text,
              "Fehlerzustand beim Abbruch nicht zurückgesetzt")
        check(wait_for(lambda: "JA" in printer.control_commands and printer.idle(), timeout=2),
              "Druckerpuffer nicht geleert")
    finally:
        printer.close()


def test_no_status_answer(ctx: Context) -> None:
    printer = FakeZebra(print_time=0.01, answer_status=False)
    try:
        job = labels(5)
        run = ctx.run(printer, make_job(job))
        assert_ok(run)
        check(any("beantwortet ~HS nicht" in line for line in run.lines("WARNING")), "Warnung fehlt")
        wait_until_printed(printer, len(job))
        assert_exactly_once(printer, job)
        check(printer.status_queries == 1, f"{printer.status_queries} ~HS-Abfragen statt 1")
    finally:
        printer.close()


def stream_case(options: str = "", uri_suffix: str = "") -> Callable[[Context], None]:
    def test(ctx: Context) -> None:
        printer = FakeZebra(print_time=0.01)
        try:
            job = labels(4)
            run = ctx.run(printer, make_job(job), options=options, uri_suffix=uri_suffix)
            assert_ok(run)
            check(printer.status_queries == 0, "Stream-Modus fragt ~HS ab")
            check(b"^JZY" not in bytes(printer.received), "Stream-Modus sendet ^JZY")
            wait_until_printed(printer, len(job))
            assert_exactly_once(printer, job)
        finally:
            printer.close()
    return test


def test_stream_loses_label(ctx: Context) -> None:
    """Gegenprobe: am Stück gesendet (wie socket://) und ohne ^JZY geht das unterbrochene Etikett verloren."""
    printer = FakeZebra(print_time=0.02, faults=[Fault(after_labels=3, kind="paper", clear_after=0.3)])
    try:
        run = ctx.run(printer, make_job(labels(6)), uri_suffix="?mode=stream")
        assert_ok(run)
        wait_until_printed(printer, 6)
        check(printer.lost == ["L004"], f"Gegenprobe: erwartet verlorenes Etikett L004, war {printer.lost}")
        check(len(printer.printed) == 5, f"Gegenprobe: {len(printer.printed)} gedruckt")
    finally:
        printer.close()


def test_custom_prefixes(ctx: Context) -> None:
    printer = FakeZebra(format_prefix="!", control_prefix="#", delimiter=";", print_time=0.02,
                        faults=[Fault(after_labels=2, kind="ribbon", clear_after=0.4)])
    try:
        job = labels(5, quantity=2)
        options = "lwControlChars=Printer lwFormatPrefix=33 lwControlPrefix=35 lwDelimiter=59"
        run = ctx.run(printer, make_job(job, fp="!", cp="#", d=";"), options=options)
        assert_ok(run)
        assert_exactly_once(printer, job)
        check(b"#HS" in bytes(printer.received), "~HS nicht mit eigenem Steuerzeichen gesendet")
        check(b"!XA!JZY!XZ" in bytes(printer.received), "^JZY nicht mit eigenem Formatzeichen gesendet")
        assert_lookahead(printer)
        assert_states(run, "marker-supply-empty-error")
    finally:
        printer.close()


def test_file_copies(ctx: Context) -> None:
    printer = FakeZebra(print_time=0.01)
    try:
        job = labels(3)
        run = ctx.run(printer, make_job(job), file_copies=2)
        assert_ok(run)
        assert_exactly_once(printer, job, copies=2)
        check("Etikett 6 von 6" in run.lines("INFO")
              or any(line.startswith("Alle 6 Etiketten gedruckt") for line in run.lines("INFO")),
              f"Fortschritt mit Kopien: {run.lines('INFO')}")
    finally:
        printer.close()


def test_offline_at_start(ctx: Context) -> None:
    printer = FakeZebra(print_time=0.01)
    printer.offline_until = time.monotonic() + 0.6
    try:
        job = labels(3)
        run = ctx.run(printer, make_job(job))
        assert_ok(run)
        assert_exactly_once(printer, job)
        assert_states(run, "connecting-to-device")
        check(any("nicht erreichbar" in line for line in run.lines("INFO")), "Wiederholung nicht gemeldet")
    finally:
        printer.close()


def test_unreachable_gives_up(ctx: Context) -> None:
    # Freier Port ohne Server; mit Versuchsgrenze: CUPS soll den Auftrag später erneut versuchen.
    printer = FakeZebra()
    port = printer.port
    printer.close()
    run = ctx.run(printer, make_job(labels(1)), port=port, env={"LW_BACKEND_RECONNECT_LIMIT": "3"})
    check(run.returncode == 6, f"Exitcode {run.returncode} statt CUPS_BACKEND_RETRY (6)")


def test_bad_uri(ctx: Context) -> None:
    printer = FakeZebra()
    try:
        run = ctx.run(printer, b"", env={"DEVICE_URI": "labelwerk://"})
        check(run.returncode == 1, f"Exitcode {run.returncode} statt 1")
        check(any("Ungültige Geräte-URI" in line for line in run.lines("ERROR")), "Fehlermeldung fehlt")
    finally:
        printer.close()


def test_discovery(ctx: Context) -> None:
    result = subprocess.run(ctx.wrapper + [ctx.backend] if ctx.wrapper else [ctx.backend],
                            capture_output=True, text=True, timeout=10)
    check(result.returncode == 0, f"Exitcode {result.returncode}")
    check(result.stdout.startswith("network labelwerk "), f"Ausgabe: {result.stdout!r}")


def test_commands_only(ctx: Context) -> None:
    """Befehlsfilter (Kalibrieren): nur Steuerbefehle, kein Format."""
    printer = FakeZebra()
    try:
        run = ctx.run(printer, b"~JC\n")
        assert_ok(run)
        check("JC" in printer.control_commands, "~JC nicht gesendet")
        check(not printer.printed, "unerwarteter Druck")
    finally:
        printer.close()


def test_paused_after_reload(ctx: Context) -> None:
    """Nach dem Einlegen bleibt der Drucker angehalten: das Backend setzt mit ~PS fort."""
    printer = FakeZebra(print_time=0.02, pause_after_fault=True,
                        faults=[Fault(after_labels=3, kind="paper", clear_after=0.4)])
    try:
        job = labels(6)
        run = ctx.run(printer, make_job(job))
        assert_ok(run)
        assert_exactly_once(printer, job)
        check(printer.resumes >= 1, "~PS nicht gesendet")
        assert_states(run, "media-empty-error")
    finally:
        printer.close()


def test_user_pause_is_not_overridden(ctx: Context) -> None:
    """Eine Pause ohne vorherigen Fehler beendet nur der Benutzer (kein ~PS)."""
    printer = FakeZebra(print_time=0.02, faults=[Fault(after_labels=2, kind="pause", clear_after=0.5)])
    try:
        job = labels(4)
        run = ctx.run(printer, make_job(job))
        assert_ok(run)
        assert_exactly_once(printer, job)
        check(printer.resumes == 0, "~PS bei einer gewollten Pause gesendet")
    finally:
        printer.close()


def pause_job(groups: Sequence[Tuple[str, int, str]]) -> bytes:
    """ZPL wie vom Filter mit „Pausieren alle N“: je Eintrag (Kennung, Menge, Rest von ^PQ)."""
    parts = ["~SD15\n~TA010\n~JSN\n"]
    for name, quantity, rest in groups:
        parts.append(f"^XA\n^PW832\n^LL609\n^FO0,0^GFA,2,2,1,0F0F^FS\n^FO10,10^FD{name}^FS\n"
                     f"^PQ{quantity}{rest}\n^XZ\n")
    return "".join(parts).encode("latin-1")


def press_pause_when_paused(printer: FakeZebra, presses: int, delay: float = 0.4,
                            timeout: float = 20) -> threading.Thread:
    """Bediener: drückt nach jeder gewollten Pause (^PQ) nach `delay` Sekunden die Pause-Taste."""
    def operator() -> None:
        deadline = time.monotonic() + timeout
        done = 0
        while done < presses and time.monotonic() < deadline:
            with printer.lock:
                paused = printer.paused
            if paused:
                time.sleep(delay)
                printer.press_pause_button()
                done += 1
            time.sleep(0.01)
    thread = threading.Thread(target=operator, daemon=True)
    thread.start()
    return thread


def test_programmed_pause(ctx: Context) -> None:
    """Pausieren alle 10 (Filterausgabe für 25 Etiketten: ^PQ20,10,0,N + ^PQ5): Der Drucker pausiert
    nach Etikett 10 und 20; das Backend wartet mit „Drucker pausiert …“, sendet kein ~PS, druckt nichts
    nach und setzt nach der Pause-Taste fort."""
    printer = FakeZebra(print_time=0.01)
    try:
        operator = press_pause_when_paused(printer, presses=2)
        run = ctx.run(printer, pause_job([("A", 20, ",10,0,N"), ("B", 5, "")]))
        operator.join(5)
        assert_ok(run)
        assert_exactly_once(printer, [("A", 20), ("B", 5)])
        check(printer.programmed_pauses == [10, 20], f"Pausen nach {printer.programmed_pauses}, erwartet [10, 20]")
        check(printer.button_presses == 2, f"{printer.button_presses} Tastendrücke")
        check(printer.resumes == 0, "~PS bei einer gewollten Pause gesendet")
        check(not printer.paused, "Drucker am Ende noch pausiert (Pause nach dem letzten Etikett)")
        assert_states(run, "other-warning")
        infos = run.lines("INFO")
        check(any(line.startswith("Drucker pausiert – zum Fortsetzen die Pause-Taste am Drucker drücken")
                  for line in infos), f"INFO „Drucker pausiert …“ fehlt: {infos}")
        # Fortschritt wird abgefragt: Auf langsamen Rechnern kann „Etikett 25 von 25“ entfallen.
        check("Etikett 25 von 25" in infos or "Alle 25 Etiketten gedruckt." in infos, f"Fortschritt fehlt: {infos}")
        printing = [f for f in printer.formats_received if "^FD" in f]
        check(len(printing) == 2, f"{len(printing)} druckende Formate statt 2 (Nachdruck?)")
    finally:
        printer.close()


def test_programmed_pause_per_label_formats(ctx: Context) -> None:
    """Je Etikett ein Format (mehrseitiges Dokument): ^PQ1,1,0,N nur bei Etikett 10 und 20, sonst ^PQ1.
    Mit Vorauslauf wartet während der gewollten Pause schon das nächste Format im Puffer: Pausen nur nach
    10 und 20, kein ~PS, nichts doppelt, durchgedruckt (ein Vorschub an die Abreißkante, am Ende)."""
    run_programmed_pause_per_label_formats(ctx, {})


def test_programmed_pause_per_label_late_replies(ctx: Context) -> None:
    """Wie eben, aber die erste ~HS-Antwort nach L017 und nach L018 kommt erst, wenn das vorige Etikett
    fertig ist und das neue druckt (macOS-CI: „Vorschübe nach [17, 18, 25]“, Vorauslauf danach aus): Ob
    L016 noch druckt oder schon L017, zeigt keine Antwort direkt – das Backend schickt kein drittes Format
    (ein Vorschub nach 17), lässt den Vorauslauf aber an. L018 geht allein hinaus (verspätet, aber ohne
    offenes Paar): kein weiterer Vorschub."""
    run_programmed_pause_per_label_formats(ctx, {"L017": LATE, "L018": LATE}, [17, 25])


def run_programmed_pause_per_label_formats(ctx: Context, late: Dict[str, float],
                                           advances: Sequence[int] = (25,)) -> None:
    # min_queries: Vorschübe nur, wenn das Backend ein Format zurückhält – nicht, weil ein überlasteter
    # Testrechner zu spät fragt.
    printer = FakeZebra(print_time=0.06, late_status=dict(late), min_queries=2)
    try:
        operator = press_pause_when_paused(printer, presses=2, delay=0.2)
        groups = [(f"L{i:03d}", 1, ",1,0,N" if i in (10, 20) else "") for i in range(1, 26)]
        run = ctx.run(printer, pause_job(groups))
        operator.join(5)
        assert_ok(run)
        assert_exactly_once(printer, [(name, 1) for name, _, _ in groups])
        check(printer.programmed_pauses == [10, 20], f"Pausen nach {printer.programmed_pauses}, erwartet [10, 20]")
        check(printer.resumes == 0, "~PS bei einer gewollten Pause gesendet")
        assert_states(run, "other-warning")
        assert_lookahead(printer)
        check(printer.max_waiting == 1, "kein Format wartete im Puffer – kein Vorauslauf")
        check(printer.advance_after == list(advances),
              f"Vorschübe an die Abreißkante nach {printer.advance_after}, erwartet {list(advances)}")
        printing = [f for f in printer.formats_received if "^FD" in f]
        check(len(printing) == 25, f"{len(printing)} druckende Formate statt 25")
        assert_late_replies(printer, run.stderr, len(late))
    finally:
        printer.close()


def test_programmed_pause_reprint(ctx: Context) -> None:
    """Papier leer bei Etikett 14 in ^PQ20,10,0,N mit Nachdruck 2: Der Nachdruck (^PQ2, ohne p) pausiert
    nicht – Pausen bleiben nach Etikett 10 und 20 (früher ^PQ2,10,0,N: zusätzliche Pause nach 22)."""
    printer = FakeZebra(print_time=0.01, min_queries=2, faults=[Fault(after_labels=13, kind="paper", clear_after=0.3)])
    try:
        operator = press_pause_when_paused(printer, presses=4, delay=0.2, timeout=15)
        run = ctx.run(printer, pause_job([("A", 20, ",10,0,N"), ("B", 5, "")]), reprint=2)
        operator.join(5)
        assert_ok(run)
        counts = collections.Counter(printer.printed)
        check(counts == collections.Counter({"A": 22, "B": 5}), f"gedruckt {dict(counts)}, erwartet A 22 (2 nachgedruckt), B 5")
        check(printer.programmed_pauses == [10, 20], f"Pausen nach {printer.programmed_pauses}, erwartet [10, 20]")
        check(printer.button_presses == 2, f"{printer.button_presses} Tastendrücke statt 2")
        printing = [f for f in printer.formats_received if "^FD" in f]
        reprints = [f for f in printing[1:] if "^FDA^FS" in f]
        check(len(printing) == 3 and len(reprints) == 1 and "^PQ2\n" in reprints[0] and "^PQ2," not in reprints[0],
              f"Nachdruck nicht als ^PQ2 gesendet: {[f[-30:] for f in printing]}")
    finally:
        printer.close()


def test_programmed_pause_power_cycle(ctx: Context) -> None:
    """Neustart nach 6 Etiketten in ^PQ20,10,0,N: Der Rest (14) geht als ^PQ4,4,0,N + ^PQ10,10,0,N
    an den Drucker – die Pausen bleiben nach Etikett 10 und 20 (früher ^PQ14,10,0,N: Pause nach 16)."""
    printer = FakeZebra(print_time=0.01, min_queries=2, faults=[Fault(after_labels=6, kind="paper", clear_after=0.3,
                                                         power_cycle=True)])
    try:
        operator = press_pause_when_paused(printer, presses=4, delay=0.2, timeout=15)
        job = [("A", 20, ",10,0,N"), ("B", 5, "")]
        run = ctx.run(printer, pause_job(job), reprint=0)
        operator.join(5)
        assert_ok(run)
        assert_exactly_once(printer, [(name, quantity) for name, quantity, _ in job])
        check(printer.power_cycles == 1, "kein Neustart simuliert")
        check(printer.programmed_pauses == [10, 20], f"Pausen nach {printer.programmed_pauses}, erwartet [10, 20]")
        printing = [f for f in printer.formats_received if "^FD" in f]
        quantities = [re.search(r"\^PQ([0-9,YN]*)", f).group(1) for f in printing]
        # B (^PQ5) wartete beim Neustart schon im Drucker (Vorauslauf) und geht danach erneut hinaus.
        check(quantities in (["20,10,0,N", "4,4,0,N", "10,10,0,N", "5"],
                             ["20,10,0,N", "5", "4,4,0,N", "10,10,0,N", "5"]), f"Formate {quantities}")
    finally:
        printer.close()


# Drucker, der ein Format nach dem Verlassen des Puffers erst vorbereitet (render_time): ~HS meldet so
# lange weder Puffer noch Rest – bei Abfragen alle 15 ms zwei Antworten in Folge. Ein Format, das nie als
# druckend gesehen wurde, gilt erst nach zwei „leer“-Antworten, die LW_BACKEND_IDLE_CONFIRM_MS (60 ms)
# auseinanderliegen, als fertig.
RENDER_TIME = 0.03


def continuous_tear_off_case(render: bool, late: Optional[Dict[str, float]] = None,
                             advances: Sequence[int] = (25,)) -> Callable[[Context], None]:
    def test(ctx: Context) -> None:
        run_continuous_tear_off(ctx, render, late or {}, list(advances))
    return test


# Verspätete ~HS-Antworten (macOS-CI: „24 Vorschübe … erwartet 1 nach 25“): Die erste Antwort nach dem
# Senden kommt erst, wenn das vorige Etikett fertig ist und das gerade gesendete druckt. Ob noch das ältere
# druckt oder schon das jüngere, zeigt dann keine Antwort direkt (ein Drucker, der das jüngere erst später
# verbucht, sähe genauso aus) – das Backend schickt kein drittes Format: ein Vorschub nach dem verspätet
# gemeldeten Etikett, der Vorauslauf bleibt an (früher: aus für den Rest des Auftrags, bzw. mit dem Beleg
# „zählt wartende Formate“ kein Vorschub – derselbe Schluss gab bei verzögert verbuchten Formaten drei bis
# fünf Formate im Drucker und falsche Nachdrucke).
def run_continuous_tear_off(ctx: Context, render: bool, late: Dict[str, float], advances: List[int],
                            count_lag: float = 0.0, env: Optional[Dict[str, str]] = None) -> None:
    """Fehlerbild ZD421 (Abreißmodus, 25 Einzel-Etiketten-Formate): Mit Vorauslauf liegt zwischen den
    Etiketten immer das nächste Format im Puffer – genau ein Vorschub an die Abreißkante, am
    Auftragsende (früher nach jedem Etikett: Vorschub und Rückzug je Etikett). min_queries: Vorschübe
    nur, wenn das Backend ein Format zurückhält – nicht, weil ein überlasteter Testrechner zu spät fragt."""
    printer = FakeZebra(print_time=0.08, render_time=RENDER_TIME if render else 0.0, late_status=dict(late),
                        min_queries=2, count_lag=count_lag)
    try:
        job = labels(25)
        run = ctx.run(printer, make_job(job), timeout=40, env=env)
        assert_ok(run)
        assert_exactly_once(printer, job)
        assert_lookahead(printer)
        check(printer.max_waiting == 1, "kein Format wartete im Puffer – kein Vorauslauf")
        check(printer.advance_after == advances,
              f"{printer.tear_off_advances} Vorschübe an die Abreißkante (nach {printer.advance_after}), erwartet nach {advances}")
        check(printer.idle(), "Auftrag endete, bevor der Drucker fertig war")
        infos = run.lines("INFO")
        check("Etikett 25 von 25" in infos and "Alle 25 Etiketten gedruckt." in infos, f"Fortschritt: {infos}")
        assert_late_replies(printer, run.stderr, len(late))
        if count_lag:
            check("Vorauslauf bestätigt" in run.stderr, "wartendes Format nie im Puffer gesehen")
    finally:
        printer.close()


# Drucker, der ein gerade empfangenes Format erst später im Puffer zählt (count_lag): 8 ms (kürzer als der
# Abfrageabstand von 15 ms), 25 ms (1,7 Abfragen) und 60 ms (4 Abfragen; Bestätigung „zweimal leer“ dafür auf
# 200 ms, sonst sähe das erste Format wie ein leerer Drucker aus – die bekannte Lücke wie bei der
# Vorbereitung). Antworten, die es noch nicht zeigen, dürfen nie „das jüngere druckt“ heißen – sonst gälte
# das ältere als fertig, und das Backend schickte ein drittes Format (früher bis zu 24 im Drucker; mit dem
# Beleg „zählt wartende Formate“ noch bei jeder Verzögerung über einer Abfrage). min_queries hält das ältere
# Etikett, bis eine Abfrage das wartende gezählt sehen konnte: genau ein Vorschub, auch auf langsamen Rechnern.
def test_count_lag(ctx: Context) -> None:
    run_continuous_tear_off(ctx, False, {}, [25], count_lag=0.008)


def test_count_lag_slow(ctx: Context) -> None:
    run_continuous_tear_off(ctx, False, {}, [25], count_lag=0.025)


def test_count_lag_very_slow(ctx: Context) -> None:
    run_continuous_tear_off(ctx, False, {}, [25], count_lag=0.06, env={"LW_BACKEND_IDLE_CONFIRM_MS": "200"})


def count_lag_reprint_case(count_lag: float) -> Callable[[Context], None]:
    """Wie eben, Papier leer mitten im 11. Etikett, Nachdruck 2: L009 und L010 (früher L014 und L015 bzw.
    mit 25 ms L010 und L011 – Etiketten, die beim Fehler noch gar nicht gedruckt waren)."""
    def test(ctx: Context) -> None:
        run_count_lag_reprint(ctx, count_lag)
    return test


def run_count_lag_reprint(ctx: Context, count_lag: float) -> None:
    fault = Fault(after_labels=10, kind="paper", clear_after=0.4)
    printer = FakeZebra(print_time=0.08, count_lag=count_lag, min_queries=2, faults=[fault])
    try:
        job = labels(16)
        run = ctx.run(printer, make_job(job), reprint=2, timeout=40)
        assert_ok(run)
        names = [name for name, _ in job]
        check_reprint_order(printer.printed, names[:10], names[10], ["L009", "L010"], names[11:])
        assert_lookahead(printer)
        check("Nachdruck 2 von 2 (Etikettenende)" in run.lines("INFO"), f"Fortschritt: {run.lines('INFO')}")
    finally:
        printer.close()


def test_count_lag_restart(ctx: Context) -> None:
    """Neustart, während L002 druckt (Testhalt) und L003 gesendet, aber noch nicht verbucht ist (der Drucker
    zählt es erst nach 30 s – also nie vor dem Neustart). Das Backend hat schon belegt, dass der Drucker
    wartende Formate zählt; trotzdem heißt „Puffer leer, Rest 1“ nicht „L003 druckt“. Früher: L002 als
    gedruckt gezählt, L004 schon gesendet, nach dem Neustart L002 still verloren (ohne „nachzählen“). Jetzt:
    kein drittes Format; offen, ob L002 oder L003 druckt – nichts doppelt, Fehlendes mit WARNING."""
    printer = FakeZebra(print_time=0.08, min_queries=2, count_lag_for={"L003": 30.0})
    printer.hold(1)   # L002 bleibt bis zum Neustart in Arbeit
    try:
        job = labels(6)
        process, _ = ctx.start(printer, make_job(job))
        check(wait_for(lambda: any("^FDL003^FS" in f for f in printer.formats_received)),
              f"L003 nicht gesendet: {printer.printed}")
        # Ab hier zwei weitere Antworten: Das Backend fragt erst nach dem Auswerten der vorigen erneut – mit
        # der dritten Abfrage hat es mindestens eine Antwort nach der ersten (frischen) ausgewertet.
        queries = printer.status_queries
        check(wait_for(lambda: printer.status_queries >= queries + 3), "Backend fragte nicht weiter ab")
        sent = [f for f in printer.formats_received if "^FD" in f]
        check(len(sent) == 3, f"drittes Format gesendet, während L002 druckt: {len(sent)} Formate")
        printer.power_cycle()
        _, stderr = process.communicate(timeout=30)
        text = stderr.decode("utf-8", errors="replace")
        check(process.returncode == 0, f"Exitcode {process.returncode}\n{text[-2000:]}")
        check("Drucker wurde neu gestartet" in text, f"Neustart nicht erkannt:\n{text[-1500:]}")
        check("Vorauslauf bestätigt" in text, "Beleg „zählt wartende Formate“ fehlt – der Fall prüfte nichts")
        wait_for(printer.idle, timeout=3)
        assert_restart_safe(printer, text, [name for name, _ in job])
        assert_lookahead(printer)
    finally:
        printer.close()


def prepares_waiting_case(fault: Optional[Fault], reprint: int = 0) -> Callable[[Context], None]:
    """Ein Drucker, der das wartende Format im Puffer zeigt, es aber an der nächsten Etikettengrenze des
    druckenden (^PQ3) schon herausnimmt, während jenes weiterdruckt (prepares_waiting). „Im Puffer gesehen,
    jetzt nicht mehr“ belegt dann nicht, dass es begonnen hat – nur zusammen mit seiner vollen Menge als Rest.
    Früher: ein drittes Format im Drucker, Nachdruck noch nicht gedruckter Etiketten, nach einem Neustart
    Etiketten still verloren. Jetzt: höchstens zwei Formate im Drucker, nachgedruckt nur sicher fertige (sonst
    WARNING „offen, ob“), nach einem Neustart nichts doppelt und Fehlendes mit „nachzählen“."""
    def test(ctx: Context) -> None:
        faults = [dataclasses.replace(fault)] if fault is not None else []
        printer = FakeZebra(print_time=0.08, min_queries=2, prepares_waiting=True, faults=faults)
        try:
            job = [("A", 3), ("B", 3), ("C", 3), ("D", 3)]
            run = ctx.run(printer, make_job(job), reprint=reprint, timeout=40)
            assert_ok(run)
            assert_lookahead(printer)
            counts = collections.Counter(printer.printed)
            want = collections.Counter({name: quantity for name, quantity in job})
            extra, missing = counts - want, want - counts
            warnings = run.lines("WARNING")
            if faults and faults[0].power_cycle:
                check(not extra, f"doppelt gedruckt: {printer.printed}")
                check(not missing or any("nachzählen" in line for line in warnings),
                      f"fehlt {dict(missing)} ohne Warnung: {warnings}")
                check(printer.power_cycles == 1, "kein Neustart simuliert")
            elif faults:
                check(not missing and not printer.lost, f"gedruckt {printer.printed}, verloren {printer.lost}")
                allowed = collections.Counter((faults[0].printed_before or [])[-reprint:])
                check(not (extra - allowed), f"nachgedruckt {dict(extra)}, erlaubt nur {dict(allowed)}")
                if sum(extra.values()) < reprint:
                    check(any("offen, ob" in line and "bitte prüfen" in line for line in warnings),
                          f"weniger nachgedruckt ({dict(extra)}) ohne Warnung: {warnings}")
            else:
                assert_exactly_once(printer, job)
        finally:
            printer.close()
    return test


def not_counted_reprint_case(fault_after: int, setting: int) -> Callable[[Context], None]:
    """Drucker, der wartende Formate nicht im Puffer zählt (counts_waiting=False): Papier leer mitten im
    Etikett nach `fault_after`. Solange der Vorauslauf an ist, bleibt offen, ob noch das ältere Format druckt
    oder schon das jüngere – nachgedruckt werden nur Etiketten, die sicher zu den letzten gehören (früher:
    das ältere galt als fertig – falscher Inhalt, etwa L002, L003 statt L001, L002)."""
    def test(ctx: Context) -> None:
        fault = Fault(after_labels=fault_after, kind="paper", clear_after=0.5)
        printer = FakeZebra(print_time=0.2, counts_waiting=False, faults=[fault])
        try:
            job = labels(5)
            run = ctx.run(printer, make_job(job), reprint=setting, timeout=40)
            assert_ok(run)
            assert_reprint_safe(printer, run, fault, setting, [name for name, _ in job])
            assert_lookahead(printer)
        finally:
            printer.close()
    return test


def test_lookahead_off(ctx: Context) -> None:
    """URI-Option lookahead=0: wie früher immer nur ein Format im Drucker (Vorschub nach jedem Etikett)."""
    printer = FakeZebra(print_time=0.03)
    try:
        job = labels(5)
        run = ctx.run(printer, make_job(job), uri_suffix="?lookahead=0")
        assert_ok(run)
        assert_exactly_once(printer, job)
        check(printer.max_outstanding <= 1, f"{printer.max_outstanding} Formate gleichzeitig im Drucker")
        check(printer.tear_off_advances == 5, f"{printer.tear_off_advances} Vorschübe statt 5")
    finally:
        printer.close()


def test_continuous_with_clock_formats(ctx: Context) -> None:
    """Zwischen den Etiketten nicht druckende Formate (^XA^ST…^XZ, „RTC aktualisieren“): Sie gehen mit
    dem folgenden druckenden Format hinaus – der Drucker druckt trotzdem durch. Sie zählen selbst evtl.
    im Puffer: kein Beleg „zählt wartende Formate“ (with_settings)."""
    printer = FakeZebra(print_time=0.08, min_queries=2)
    try:
        job = labels(10)
        run = ctx.run(printer, make_job(job, rtc_between=True), timeout=30)
        assert_ok(run)
        assert_exactly_once(printer, job)
        assert_lookahead(printer)
        check(len([f for f in printer.formats_received if "^ST" in f]) == 9, "^ST-Formate fehlen")
        check(printer.advance_after == [10], f"Vorschübe an die Abreißkante nach {printer.advance_after}, erwartet [10]")
        received = bytes(printer.received)
        check(received.find(b"^FDL002^FS") > received.find(b"^ST11,13,2026,10,00,01"),
              "^ST-Format nicht vor dem folgenden Etikett gesendet")
        check("Vorauslauf bestätigt" not in run.stderr, "Beleg trotz ^ST-Formaten vor dem wartenden Format")
    finally:
        printer.close()


def test_continuous_blank_lines(ctx: Context) -> None:
    """Leerzeilen zwischen den Formaten (zusammengefügtes bzw. exportiertes ZPL): Sie gehen als Rohdaten mit
    dem folgenden Format hinaus, sind aber kein Format, das im Puffer zählen könnte – der Beleg „zählt
    wartende Formate“ gilt wie ohne sie (wie die App; früher setzte das Backend with_settings für alle
    folgenden Formate und hätte den Vorauslauf schon nach zwei verspäteten Antworten abgeschaltet)."""
    printer = FakeZebra(print_time=0.08, min_queries=2)
    try:
        job = labels(10)
        data = make_job(job).replace(b"^XZ\n", b"^XZ\n\r\n\r\n")
        run = ctx.run(printer, data, timeout=30)
        assert_ok(run)
        assert_exactly_once(printer, job)
        assert_lookahead(printer)
        check(printer.advance_after == [10], f"Vorschübe an die Abreißkante nach {printer.advance_after}, erwartet [10]")
        check("Vorauslauf bestätigt" in run.stderr, "wartendes Format trotz Leerzeilen nicht als Beleg gezählt")
        check(bytes(printer.received).count(b"\r\n\r\n") == 10, "Leerzeilen nicht gesendet")
    finally:
        printer.close()


def reprint_after_waiting_format_case(render: bool) -> Callable[[Context], None]:
    def test(ctx: Context) -> None:
        run_reprint_after_waiting_format(ctx, render)
    return test


def run_reprint_after_waiting_format(ctx: Context, render: bool) -> None:
    """Papier leer mitten in Etikett 5, Etikett 6 wartet schon im Puffer (Vorauslauf), Nachdruck 1: Das
    wartende Format bleibt im Drucker und druckt nach dem Beheben (nicht erneut gesendet), danach der
    Nachdruck von Etikett 4 (zuletzt vor dem Fehler fertig), dann der Rest – nichts doppelt, nichts fehlt."""
    printer = FakeZebra(print_time=0.08, min_queries=2, faults=[Fault(after_labels=4, kind="paper", clear_after=0.4)],
                        render_time=RENDER_TIME if render else 0.0)
    try:
        job = labels(10)
        run = ctx.run(printer, make_job(job), reprint=1, timeout=30)
        assert_ok(run)
        check(printer.idle() and len(printer.printed) == 11, f"Auftrag endete vor dem letzten Etikett: {printer.printed}")
        names = [name for name, _ in job]
        expected = names[:5] + ["L006", "L004"] + names[6:]
        check(printer.printed == expected, f"Reihenfolge {printer.printed}, erwartet {expected}")
        check(not printer.lost, f"verlorene Etiketten: {printer.lost}")
        assert_lookahead(printer)
        sent = collections.Counter(re.search(r"\^FD(L\d+)\^FS", f).group(1)
                                   for f in printer.formats_received if "^FDL" in f)
        check(sent["L006"] == 1, f"wartendes Format {sent['L006']}× gesendet")
        check(sent["L004"] == 2 and sum(sent.values()) == 11, f"gesendet {dict(sent)}")
        infos = run.lines("INFO")
        check("Nachdruck 1 von 1 (Etikettenende)" in infos, f"Fortschritt: {infos}")
        check("Alle 10 Etiketten gedruckt, dazu 1 Nachdruck(e) nach Etiketten- bzw. Farbbandende." in infos,
              f"Abschlussmeldung: {infos}")
        assert_states(run, "media-empty-error")
    finally:
        printer.close()


def power_cycle_two_in_flight_case(render: bool) -> Callable[[Context], None]:
    def test(ctx: Context) -> None:
        run_power_cycle_two_in_flight(ctx, render)
    return test


def run_power_cycle_two_in_flight(ctx: Context, render: bool) -> None:
    """Neustart, während A (^PQ6) druckt und B (^PQ3) im Puffer wartet: A ab den zuletzt gemeldeten
    Restetiketten, B ganz erneut – jedes Etikett genau einmal."""
    printer = FakeZebra(print_time=0.1, render_time=RENDER_TIME if render else 0.0)
    printer.hold(2)   # das 3. A bleibt bis zum Neustart in Arbeit
    try:
        job = [("A", 6), ("B", 3), ("C", 1)]
        process, _ = ctx.start(printer, make_job(job))
        check(wait_for(lambda: len(printer.printed) >= 2), "Druck nicht begonnen")
        check(wait_for(lambda: len(printer.queue) == 1, timeout=5), "B wartete nicht im Puffer")
        # Das Backend hat „4 Restetiketten“ (und B im Puffer) gesehen, Etikett 3 läuft.
        check(wait_for(lambda: printer.held_status_queries >= 2 and len(printer.queue) == 1),
              "Backend fragte während des Halts nicht ab")
        check(len(printer.printed) == 2, f"gedruckt {printer.printed}")
        printer.power_cycle()
        _, stderr = process.communicate(timeout=30)
        text = stderr.decode("utf-8", errors="replace")
        check(process.returncode == 0, f"Exitcode {process.returncode}\n{text[-2000:]}")
        assert_exactly_once(printer, job)
        check(printer.printed == ["A"] * 6 + ["B"] * 3 + ["C"], f"Reihenfolge {printer.printed}")
        check("Drucker wurde neu gestartet – 7 Etikett(en) werden erneut gesendet." in text,
              f"Wiederholung nicht gemeldet:\n{text[-1500:]}")
        printing = [f for f in printer.formats_received if "^FD" in f]
        quantities = [re.search(r"\^FD(\w)\^FS.*\^PQ(\d+)", f, re.S).groups() for f in printing]
        check(quantities == [("A", "6"), ("B", "3"), ("A", "4"), ("B", "3"), ("C", "1")], f"Formate {quantities}")
        assert_lookahead(printer)
    finally:
        printer.close()


def test_cut_held_reprint(ctx: Context) -> None:
    """Nachdruck aus einem Format ^PQ3,3,0,Y + ^XB (Schnitt zurückgehalten): ^PQk,k,0,Y ohne ^XB – der
    nachgedruckte Streifen wird geschnitten und ausgegeben, statt bis zum nächsten Auftrag im Drucker
    zu bleiben."""
    printer = FakeZebra(print_time=0.01, min_queries=2, faults=[Fault(after_labels=2, kind="paper", clear_after=0.3)])
    try:
        run = ctx.run(printer, pause_job([("A", 3, ",3,0,Y\n^XB"), ("B", 2, ",2,0,Y")]), reprint=2)
        assert_ok(run)
        printing = [f for f in printer.formats_received if "^FD" in f]
        check(len(printing) == 3, f"{len(printing)} druckende Formate statt 3")
        if len(printing) == 3:
            # Der Nachdruck (aus A) folgt evtl. erst nach B, das beim Fehler schon im Drucker wartete.
            reprint = [f for f in printing[1:] if "^FDA^FS" in f]
            check(len(reprint) == 1 and "^PQ2,2,0,Y" in reprint[0] and "^XB" not in reprint[0],
                  f"Nachdruck nicht als ^PQ2,2,0,Y ohne ^XB gesendet: {[f[-40:] for f in printing]!r}")
            check("^XB" in printing[0], "^XB im ursprünglichen Format verloren")
    finally:
        printer.close()


def test_direct_thermal_ignores_ribbon_flag(ctx: Context) -> None:
    """Thermo-Direkt: ein gemeldetes „Farbband leer“ hält den Auftrag nicht an."""
    printer = FakeZebra(print_time=0.01, thermal_transfer=False)
    printer.ribbon_out = True
    printer._blocked = lambda: printer.paper_out or printer.head_open or printer.paused  # type: ignore[method-assign]
    try:
        job = labels(3)
        run = ctx.run(printer, make_job(job))
        assert_ok(run)
        assert_exactly_once(printer, job)
        check("+marker-supply-empty-error" not in run.lines("STATE"), f"STATE: {run.lines('STATE')}")
    finally:
        printer.close()


def test_download_is_streamed(ctx: Context) -> None:
    """~DY mit Binärdaten (darin „^XA…^XZ“): ab dem Download keine ~HS-Abfrage mehr mitten in den Daten."""
    printer = FakeZebra(print_time=0.01)
    try:
        job = labels(2)
        payload = b"\x00\x01^XA^FDfake^FS^XZ\x02\x03" * 8
        data = make_job(job) + b"~DYE:LOGO.PNG,B,P,%d,0," % len(payload) + payload + make_job([("Z", 1)], prologue=False)
        run = ctx.run(printer, data)
        assert_ok(run)
        # Ab dem Download geht der Rest am Stück (wie socket://): Das Backend endet nach dem Senden, der
        # Testdrucker liest die letzten Bytes evtl. erst danach (unter Last) – auf das letzte Format warten.
        wait_for(lambda: b"^FDZ^FS" in bytes(printer.received), timeout=5)
        received = bytes(printer.received)
        start = received.find(b"~DYE:LOGO.PNG")
        check(start > 0, "Download nicht gesendet")
        check(b"~HS" not in received[start:], "~HS mitten in den Download-Daten gesendet")
        check(received[start:].startswith(b"~DYE:LOGO.PNG,B,P,%d,0," % len(payload) + payload),
              "Download-Daten verändert")
        check(collections.Counter(printer.printed)["L001"] == 1 and collections.Counter(printer.printed)["L002"] == 1,
              f"Etiketten vor dem Download: {printer.printed}")
    finally:
        printer.close()


def assert_restart_safe(printer: FakeZebra, text: str, job: Sequence[str]) -> None:
    """Nach einem Neustart: nichts doppelt; fehlt ein Etikett, hat das Backend gewarnt (nachzählen)."""
    counts = collections.Counter(printer.printed)
    check(all(count == 1 for count in counts.values()), f"doppelt gedruckt: {printer.printed}")
    missing = [name for name in job if counts[name] == 0]
    warnings = [line for line in text.splitlines() if line.startswith("WARNING: ")]
    check(not missing or any("nachzählen" in line for line in warnings),
          f"fehlt {missing} ohne Warnung: {warnings}")
    if missing:
        check(f"Alle {len(job)} Etiketten gedruckt." not in text, "Erfolg gemeldet, obwohl Etiketten fehlen")


def not_counted_restart_case(hold: int) -> Callable[[Context], None]:
    """Ein Drucker, der wartende Formate nicht im Puffer zählt; aus- und einschalten, während das Etikett nach
    `hold` gedruckten in Arbeit ist. Ist der Vorauslauf da noch an (die ersten wartenden Formate), bleibt
    offen, ob das ältere der beiden Formate im Drucker noch druckt oder schon das jüngere: Das Backend sendet
    nur erneut, was in beiden Fällen fehlt, und warnt – nie doppelt (früher: das ältere doppelt, ohne Warnung)."""
    def test(ctx: Context) -> None:
        printer = FakeZebra(print_time=0.1, counts_waiting=False)
        printer.hold(hold)
        try:
            job = labels(8)
            process, _ = ctx.start(printer, make_job(job))
            check(wait_for(lambda: len(printer.printed) >= hold), "Druck nicht begonnen")
            check(wait_for(lambda: printer.batch is not None and printer.held_status_queries >= 3),
                  "kein Etikett in Arbeit bzw. Backend fragte nicht ab")
            printer.power_cycle()
            _, stderr = process.communicate(timeout=30)
            text = stderr.decode("utf-8", errors="replace")
            check(process.returncode == 0, f"Exitcode {process.returncode}\n{text[-2000:]}")
            check("Drucker wurde neu gestartet" in text, f"Neustart nicht erkannt:\n{text[-1500:]}")
            wait_for(printer.idle, timeout=3)
            assert_restart_safe(printer, text, [name for name, _ in job])
            assert_lookahead(printer)
        finally:
            printer.close()
    return test


def test_waiting_format_not_counted(ctx: Context) -> None:
    """Ein Drucker, der das wartende Format nicht unter „Formate im Puffer“ zählt (bereitet es schon vor):
    Das Backend rät nicht, welches druckt – nie mehr als zwei Formate im Drucker –, erkennt das Verhalten
    (DEBUG), schaltet den Vorauslauf für den Auftrag ab und zählt so genau, dass ein Neustart danach
    weder Etiketten auslässt noch doppelt druckt. (Fing eine Abfrage ein wartendes Format zufällig zwischen
    zwei Etiketten im Puffer, ist der Vorauslauf beim Neustart evtl. noch an – dann gilt dasselbe wie in
    not_counted_restart_case: nichts doppelt, Fehlendes gemeldet.)"""
    printer = FakeZebra(print_time=0.1, counts_waiting=False)
    printer.hold(4)   # das 5. Etikett bleibt bis zum Neustart in Arbeit
    try:
        job = labels(8)
        process, _ = ctx.start(printer, make_job(job))
        check(wait_for(lambda: len(printer.printed) >= 4), "Druck nicht begonnen")
        # Mitten in einem Etikett (das Backend hat es beginnen sehen) aus- und einschalten.
        check(wait_for(lambda: printer.batch is not None and printer.held_status_queries >= 2),
              "kein Etikett in Arbeit bzw. Backend fragte nicht ab")
        printer.power_cycle()
        _, stderr = process.communicate(timeout=30)
        text = stderr.decode("utf-8", errors="replace")
        check(process.returncode == 0, f"Exitcode {process.returncode}\n{text[-2000:]}")
        assert_lookahead(printer)
        check(GUARD_MESSAGE in text, f"Verhalten nicht erkannt:\n{text[-2000:]}")
        check("Drucker wurde neu gestartet" in text, f"Neustart nicht erkannt:\n{text[-1500:]}")
        if text.index(GUARD_MESSAGE) < text.index("Drucker wurde neu gestartet"):
            assert_exactly_once(printer, job)
            check("WARNING" not in text, f"Warnung, obwohl genau gezählt:\n{text[-1500:]}")
        else:
            assert_restart_safe(printer, text, [name for name, _ in job])
    finally:
        printer.close()


def test_waiting_format_not_counted_continuous(ctx: Context) -> None:
    """Wie eben ohne Neustart: höchstens zwei Formate im Drucker, jedes Etikett genau einmal, das Backend
    endet erst nach dem letzten Etikett."""
    printer = FakeZebra(print_time=0.05, counts_waiting=False)
    try:
        job = labels(6) + [("Q", 3)]
        run = ctx.run(printer, make_job(job), timeout=30)
        assert_ok(run)
        assert_exactly_once(printer, job)
        assert_lookahead(printer)
        check(printer.idle(), "Auftrag endete, bevor der Drucker fertig war")
        check("Alle 9 Etiketten gedruckt." in run.lines("INFO"), f"Fortschritt: {run.lines('INFO')}")
    finally:
        printer.close()


def test_reprint_before_late_format(ctx: Context) -> None:
    """Papier leer mitten in einem Format ^PQ5 (nach 2 Etiketten), Nachdruck 1; das nächste Format kommt
    vom Filter erst nach dem Fehler: Es war beim Fehler nicht im Drucker und druckt deshalb erst nach dem
    Nachdruck (§7b: „der Rest des Auftrags erst nach dem Senden der Nachdrucke“)."""
    printer = FakeZebra(print_time=0.1, faults=[Fault(after_labels=2, kind="paper", clear_after=0.4)])
    try:
        job = [("A", 5), ("B", 1), ("C", 1)]
        data = make_job(job)
        first_end = data.find(b"^PQ5\n^XZ\n") + len(b"^PQ5\n^XZ\n")
        process, _ = ctx.start(printer, b"", keep_stdin=True, reprint=1)
        process.stdin.write(data[:first_end])
        process.stdin.flush()
        check(wait_for(lambda: printer.paper_out), "Papier leer nicht eingetreten")
        time.sleep(0.1)
        process.stdin.write(data[first_end:])
        process.stdin.close()
        process.stdin = None
        _, stderr = process.communicate(timeout=30)
        text = stderr.decode("utf-8", errors="replace")
        check(process.returncode == 0, f"Exitcode {process.returncode}\n{text[-2000:]}")
        check(printer.printed == ["A"] * 6 + ["B", "C"], f"Reihenfolge {printer.printed}")
        assert_lookahead(printer)
    finally:
        printer.close()


def test_net_drop_loses_sent_format(ctx: Context) -> None:
    """Die Verbindung reißt ab, während L007 unterwegs ist – seine Bytes erreichen den Drucker nie (RST),
    der Drucker bleibt an. Nach dem Wiederverbinden ist er leer, der Merker da: Ob L007 ankam und schon
    gedruckt wurde, lässt sich nicht feststellen – das Backend meldet es (WARNING, nachzählen) statt
    „Alle 10 Etiketten gedruckt“ und sendet nichts doppelt."""
    printer = FakeZebra(print_time=0.1, lose_format="L007", lose_down=0.8)
    try:
        job = labels(10)
        run = ctx.run(printer, make_job(job), timeout=40)
        assert_ok(run)
        counts = collections.Counter(printer.printed)
        check(all(count <= 1 for count in counts.values()), f"doppelt gedruckt: {printer.printed}")
        check(counts["L007"] == 0 and len(printer.printed) == 9, f"gedruckt {printer.printed}")
        warnings = run.lines("WARNING")
        check(any("ob das zuletzt gesendete Format ankam, lässt sich nicht prüfen" in line and
                  "bis zu 1 Etikett(en)" in line for line in warnings), f"Warnung fehlt: {warnings}")
        check(any("bis zu 1 davon" in line and "bitte nachzählen" in line for line in warnings),
              f"Abschlusswarnung fehlt: {warnings}")
        check(not any(line.startswith("Alle ") for line in run.lines("INFO")), f"INFO: {run.lines('INFO')}")
        check("neu gestartet" not in run.stderr, "Neustart vermutet, obwohl nur die Verbindung weg war")
    finally:
        printer.close()


def wait_for(condition: Callable[[], bool], timeout: float = 10) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if condition():
            return True
        time.sleep(0.005)
    return condition()


def net_drop_case(quantity: int) -> Callable[[Context], None]:
    """Papier leer, dann bricht nur die Netzverbindung ab; die Rolle wird eingelegt, während das
    Backend neu verbindet, und der Drucker druckt allein weiter. Nichts darf doppelt kommen."""
    def test(ctx: Context) -> None:
        printer = FakeZebra(print_time=0.03, faults=[Fault(after_labels=2, kind="paper", clear_after=0.6)])
        try:
            job = [("A", quantity), ("B", 1)] if quantity > 1 else labels(5)
            process, _ = ctx.start(printer, make_job(job))
            check(wait_for(lambda: printer.paper_out), "Papier leer nicht eingetreten")
            time.sleep(0.15)   # das Backend hat den Fehler gesehen
            printer.drop_connection(down=1.5)   # länger als bis zum Einlegen
            _, stderr = process.communicate(timeout=30)
            text = stderr.decode("utf-8", errors="replace")
            check(process.returncode == 0, f"Exitcode {process.returncode}\n{text[-2000:]}")
            assert_exactly_once(printer, job)
            check("neu gestartet" not in text, "Neustart vermutet, obwohl nur die Verbindung weg war")
            check(printer.connections >= 2, "Backend hat nicht neu verbunden")
            check(printer.directory_queries >= 2, "Neustart-Merker nach dem Wiederverbinden nicht geprüft")
        finally:
            printer.close()
    return test


def test_power_cycle_while_printing(ctx: Context) -> None:
    """Drucker mitten in einer ^PQ-Menge ohne Fehler aus- und eingeschaltet: Rest erneut gesendet."""
    printer = FakeZebra(print_time=0.1)
    printer.hold(2)   # das 3. A bleibt bis zum Neustart in Arbeit
    try:
        job = [("A", 6), ("B", 1)]
        process, _ = ctx.start(printer, make_job(job))
        check(wait_for(lambda: len(printer.printed) >= 2), "Druck nicht begonnen")
        # Das Backend hat „4 Restetiketten“ gesehen und B (Vorauslauf) gesendet, Etikett 3 läuft.
        check(wait_for(lambda: printer.held_status_queries >= 2 and len(printer.queue) == 1),
              "Backend fragte während des Halts nicht ab bzw. B wartete nicht")
        check(len(printer.printed) == 2, f"gedruckt {printer.printed}")
        printer.power_cycle()
        _, stderr = process.communicate(timeout=30)
        text = stderr.decode("utf-8", errors="replace")
        check(process.returncode == 0, f"Exitcode {process.returncode}\n{text[-2000:]}")
        assert_exactly_once(printer, job)
        check("Drucker wurde neu gestartet – 5 Etikett(en) werden erneut gesendet." in text,
              f"Wiederholung nicht (mit 4 × A + B) gemeldet:\n{text[-1500:]}")
        check(bytes(printer.received).count(b"~SD15") == 2, "Auftragskopf nach Neustart nicht erneut gesendet")
        check(printer.reprint, "^JZY nach dem Neustart nicht erneut gesetzt")
    finally:
        printer.close()


def test_power_cycle_after_prefix_change(ctx: Context) -> None:
    """Der Auftrag stellt per ^CC/~CT auf ! und # um; nach dem Neustart antwortet der Drucker nur auf ~HS."""
    printer = FakeZebra(print_time=0.02, min_queries=2, faults=[Fault(after_labels=1, kind="paper", clear_after=0.4,
                                                         power_cycle=True)])
    try:
        job = labels(3)
        data = b"~SD15\n^CC!\n!CT#\n" + make_job(job, fp="!", cp="#", prologue=False)
        run = ctx.run(printer, data, timeout=20)
        assert_ok(run)
        assert_exactly_once(printer, job)
        check(printer.power_cycles == 1, "kein Neustart simuliert")
        assert_lookahead(printer)
    finally:
        printer.close()


def test_restart_after_idle_confirmed(ctx: Context) -> None:
    """Grenze von „zweimal leer“: Der Drucker bereitet L002 länger vor, als LW_BACKEND_IDLE_CONFIRM_MS
    (60 ms) wartet (Testhalt render_hold: bis zum Neustart – kein Wettlauf mit der Uhr) – das Backend zählt
    L002 als fertig, während es noch vorbereitet wird, und sendet L003. Jetzt aus- und einschalten: L002 ist
    verloren. Nicht stillschweigend – ein Format, das nie druckend gesehen wurde, gilt bis zum Beginn eines
    späteren als nicht geprüft: WARNING „nachzählen“, keine Erfolgsmeldung."""
    printer = FakeZebra(print_time=0.05, render_hold="L002")
    try:
        job = labels(4)
        process, _ = ctx.start(printer, make_job(job))

        def l002_rendering_l003_sent() -> bool:
            with printer.lock:
                batch = printer.batch
                return (batch is not None and batch.label == "L002"
                        and any("^FDL003^FS" in f for f in printer.formats_received))
        check(wait_for(l002_rendering_l003_sent), f"L003 nicht während der Vorbereitung von L002 gesendet: {printer.printed}")
        printer.power_cycle()
        _, stderr = process.communicate(timeout=30)
        text = stderr.decode("utf-8", errors="replace")
        check(process.returncode == 0, f"Exitcode {process.returncode}\n{text[-2000:]}")
        wait_for(lambda: printer.idle() and len(printer.printed) >= 3, timeout=3)
        check("L002" not in printer.printed, f"L002 wurde doch gedruckt: {printer.printed}")
        warnings = [line for line in text.splitlines() if line.startswith("WARNING: ")]
        check(any("nie druckend gesehen" in line and "nachzählen" in line for line in warnings),
              f"Warnung fehlt: {warnings}")
        check("Alle 4 Etiketten gedruckt." not in text, "Erfolg gemeldet, obwohl L002 fehlt")
        check(collections.Counter(printer.printed) == collections.Counter(["L001", "L003", "L004"]),
              f"gedruckt {printer.printed}")
    finally:
        printer.close()


def test_no_marker_support(ctx: Context) -> None:
    """Drucker ohne ^HW-Antwort: nach einem Abbruch nichts automatisch wiederholen, sondern warnen."""
    printer = FakeZebra(print_time=0.03, answer_directory=False,
                        faults=[Fault(after_labels=2, kind="paper", clear_after=0.6)])
    try:
        job = labels(5)
        process, _ = ctx.start(printer, make_job(job))
        check(wait_for(lambda: printer.paper_out), "Papier leer nicht eingetreten")
        time.sleep(0.15)
        printer.drop_connection(down=1.5)
        _, stderr = process.communicate(timeout=30)
        text = stderr.decode("utf-8", errors="replace")
        check(process.returncode == 0, f"Exitcode {process.returncode}\n{text[-2000:]}")
        assert_exactly_once(printer, job)
        warnings = [line for line in text.splitlines() if line.startswith("WARNING: ")]
        check(any("nachzählen" in line for line in warnings), f"Warnung fehlt: {warnings}")
        check("Alle 5 Etiketten gedruckt." not in text, "Erfolg gemeldet, obwohl nicht prüfbar")
    finally:
        printer.close()


def test_cancel_before_prologue(ctx: Context) -> None:
    """~JA im Kopf („Aufträge vor dem Drucken abbrechen“): Pause danach, ^JZY erst danach – sonst
    verwirft ~JA das ^JZY und das unterbrochene Etikett ginge verloren."""
    printer = FakeZebra(print_time=0.03, faults=[Fault(after_labels=2, kind="paper", clear_after=0.4)])
    try:
        job = labels(5)
        run = ctx.run(printer, b"~JA\n~SD15\n" + make_job(job, prologue=False), options="lwCancelDelay=150")
        assert_ok(run)
        assert_exactly_once(printer, job)
        check(not printer.lost, f"verlorene Etiketten: {printer.lost}")
        check(printer.reprint, "^JZY wurde von ~JA verworfen")
        received = bytes(printer.received)
        check(0 <= received.find(b"~JA") < received.find(b"^JZY"), "^JZY vor ~JA gesendet")
        times = {name: when for when, name in reversed(printer.events)}
        check(times["SD"] - times["JA"] >= 0.12, f"keine Pause nach ~JA ({times['SD'] - times['JA']:.3f} s)")
    finally:
        printer.close()


def test_stream_drop_fails(ctx: Context) -> None:
    """Am Stück gesendet (Drucker ohne ~HS) und Verbindung mitten im Senden weg: Fehler, nichts doppelt."""
    printer = FakeZebra(print_time=0.0, answer_status=False, read_throttle=2048)
    try:
        # Groß genug, dass der Auftrag nicht vollständig in den Socket-Puffern verschwindet, bevor die
        # Verbindung abbricht (macOS puffert auf der Loopback-Schnittstelle deutlich mehr als Linux).
        job = labels(20000)
        process, _ = ctx.start(printer, make_job(job), env={"LW_BACKEND_SNDBUF": "4096"})
        check(wait_for(lambda: len(printer.received) > 20000), "Senden nicht begonnen")
        printer.drop_connection(down=2.0)
        _, stderr = process.communicate(timeout=30)
        text = stderr.decode("utf-8", errors="replace")
        check(process.returncode == 1, f"Exitcode {process.returncode} statt 1\n{text[-2000:]}")
        check("nicht erneut gesendet" in text, f"Fehlermeldung fehlt:\n{text[-1500:]}")
        check(printer.connections == 1, f"{printer.connections} Verbindungen – Auftrag erneut gesendet")
        counts = collections.Counter(printer.printed)
        check(not any(n > 1 for n in counts.values()), "Etiketten doppelt gedruckt")
    finally:
        printer.close()


def test_slow_filter(ctx: Context) -> None:
    """Der Filter liefert langsam: das erste Etikett druckt, bevor der Auftrag vollständig gelesen ist."""
    printer = FakeZebra(print_time=0.02)
    try:
        job = labels(4)
        data = make_job(job)
        first_end = data.find(b"^XZ\n") + 4
        process, _ = ctx.start(printer, b"", keep_stdin=True)
        process.stdin.write(data[:first_end])
        process.stdin.flush()
        printed_early = wait_for(lambda: printer.printed[:1] == ["L001"], timeout=10)
        process.stdin.write(data[first_end:])
        process.stdin.close()
        process.stdin = None
        _, stderr = process.communicate(timeout=30)
        text = stderr.decode("utf-8", errors="replace")
        check(printed_early, "erstes Etikett erst nach dem Auftragsende gedruckt")
        check(process.returncode == 0, f"Exitcode {process.returncode}\n{text[-2000:]}")
        assert_exactly_once(printer, job)
        infos = [line[6:] for line in text.splitlines() if line.startswith("INFO: ")]
        check("Etikett 1" in infos, f"Fortschritt ohne Gesamtzahl fehlt: {infos}")
        check("Etikett 4 von 4" in infos, f"Gesamtzahl nach dem Auftragsende fehlt: {infos}")
    finally:
        printer.close()



# --- Nachdruck nach Etiketten- bzw. Farbbandende -------------------------------------------------

def reprint_case(count: Optional[int], fault_after: int, expected_reprints: List[str], kind: str = "paper",
                 options: str = "", labels_count: int = 8, clear_after: float = 0.4,
                 cause: str = "Etikettenende") -> Callable[[Context], None]:
    """Fehler nach `fault_after` Etiketten mitten im nächsten: nach dem Beheben druckt der Drucker das
    unterbrochene Etikett erneut (^JZY), dann folgen die Nachdrucke in Auftragsreihenfolge, dann der Rest."""
    def test(ctx: Context) -> None:
        printer = FakeZebra(print_time=0.02, min_queries=2,
                            faults=[Fault(after_labels=fault_after, kind=kind, clear_after=clear_after)])
        try:
            job = labels(labels_count)
            run = ctx.run(printer, make_job(job), reprint=count, options=options)
            assert_ok(run)
            names = [name for name, _ in job]
            check_reprint_order(printer.printed, names[:fault_after], names[fault_after], expected_reprints,
                                names[fault_after + 1:])
            check(not printer.lost, f"verlorene Etiketten: {printer.lost}")
            assert_lookahead(printer)
            infos = run.lines("INFO")
            total = len(expected_reprints)
            # Fortschritt wird per ~HS abgefragt: Auf langsamen Rechnern können Zwischenstände entfallen.
            if total:
                check(any(line.startswith("Nachdruck ") and line.endswith(f" von {total} ({cause})") for line in infos),
                      f"„Nachdruck … von {total}“ fehlt: {infos}")
            if total:
                check(f"Alle {labels_count} Etiketten gedruckt, dazu {total} Nachdruck(e) nach Etiketten- bzw. "
                      "Farbbandende." in infos, f"Abschlussmeldung: {infos}")
            else:
                check(not any(line.startswith("Nachdruck") for line in infos), f"unerwarteter Nachdruck: {infos}")
                check(f"Alle {labels_count} Etiketten gedruckt." in infos, f"Abschlussmeldung: {infos}")
            keyword = "marker-supply-empty-error" if kind == "ribbon" else "media-empty-error"
            assert_states(run, keyword)
        finally:
            printer.close()
    return test


def test_reprint_quantity_batch(ctx: Context) -> None:
    """^PQ-Mengen: die letzten 3 fertigen Etiketten stammen aus zwei Formaten – A mit ^PQ1, B mit ^PQ2."""
    printer = FakeZebra(print_time=0.02, min_queries=2, faults=[Fault(after_labels=7, kind="paper", clear_after=0.4)])
    try:
        job = [("A", 5), ("B", 5), ("C", 2)]
        run = ctx.run(printer, make_job(job), reprint=3)
        assert_ok(run)
        # B unterbrochen (^JZY), C wartete schon im Drucker – der Nachdruck folgt danach (bzw. davor,
        # falls C beim Fehler noch nicht gesendet war).
        first = ["A"] * 5 + ["B"] * 2 + ["B"] * 3
        options = [first + ["A", "B", "B"] + ["C"] * 2, first + ["C"] * 2 + ["A", "B", "B"]]
        check(printer.printed in options, f"Reihenfolge {printer.printed}, erwartet eine von {options}")
        reprints = [f for f in printer.formats_received if "^FDA^FS" in f or "^FDB^FS" in f][2:]
        check(any(re.search(r"\^FDA\^FS.*\^PQ1\b", f, re.S) for f in reprints), f"A nicht mit ^PQ1 nachgedruckt: {reprints}")
        check(any(re.search(r"\^FDB\^FS.*\^PQ2\b", f, re.S) for f in reprints), f"B nicht mit ^PQ2 nachgedruckt: {reprints}")
        infos = run.lines("INFO")
        check(any(line.startswith("Nachdruck ") and line.endswith(" von 3 (Etikettenende)") for line in infos),
              f"Fortschritt: {infos}")
        check("Alle 12 Etiketten gedruckt, dazu 3 Nachdruck(e) nach Etiketten- bzw. Farbbandende." in infos,
              f"Abschlussmeldung: {infos}")
    finally:
        printer.close()


def reprint_roll_ends_case(count: int, late: Optional[Dict[str, float]] = None) -> Callable[[Context], None]:
    """Die Rolle endet genau mit dem letzten Etikett: Das Backend wartet auf das Einlegen und druckt
    dann die letzten 2 nach – der Auftrag endet erst danach. `late`: Die erste ~HS-Antwort nach dem
    letzten Format kommt erst, als es druckt (macOS-CI: Nachdruck L003, L004 statt L004, L005) – das
    letzte Format wurde nie im Puffer gesehen und ist beim Fehler noch nicht bestätigt; der Drucker steht,
    das Backend fragt weiter, bis es bestätigt ist, und merkt sich erst dann den Stand."""
    def test(ctx: Context) -> None:
        printer = FakeZebra(print_time=0.02, late_status=dict(late or {}), min_queries=2 if late else 0,
                            faults=[Fault(after_labels=count, kind="paper", clear_after=0.5, at_end=True)])
        try:
            job = labels(count)
            run = ctx.run(printer, make_job(job), reprint=2)
            assert_ok(run)
            names = [name for name, _ in job]
            expected = names + names[-2:]
            check(printer.printed == expected, f"Reihenfolge {printer.printed}, erwartet {expected}")
            check(printer.idle(), "Auftrag endete vor dem Nachdruck")
            assert_states(run, "media-empty-error")
            check(run.duration >= 0.5, f"nicht auf das Einlegen gewartet ({run.duration:.2f} s)")
            check("Nachdruck 2 von 2 (Etikettenende)" in run.lines("INFO"), f"Fortschritt: {run.lines('INFO')}")
            assert_late_replies(printer, run.stderr, len(late or {}))
        finally:
            printer.close()
    return test


def test_reprint_late_reply_mid_label(ctx: Context) -> None:
    """Papier leer mitten im 2. Etikett; die erste ~HS-Antwort nach L002 kommt erst, als L001 fertig ist
    und L002 druckt – L002 ist das erste wartende Format, ob der Drucker wartende Formate zählt, ist noch
    nicht belegt. Druckt noch L001 (ein Drucker, der L002 nicht zählt) oder schon L002? Offen: L001 nicht
    nachdrucken (es könnte das unterbrochene sein), sondern warnen – nie ein falsches Etikett."""
    printer = FakeZebra(print_time=0.06, late_status={"L002": LATE}, min_queries=2,
                        faults=[Fault(after_labels=1, kind="paper", clear_after=0.4)])
    try:
        job = labels(3)
        run = ctx.run(printer, make_job(job), reprint=1)
        assert_ok(run)
        check(printer.printed == ["L001", "L002", "L003"], f"Reihenfolge {printer.printed}")
        check(not printer.lost, f"verlorene Etiketten: {printer.lost}")
        assert_late_replies(printer, run.stderr, 1)
        check(any("offen, ob 1 weitere(s) Etikett(en) schon fertig" in line for line in run.lines("WARNING")),
              f"Warnung fehlt: {run.lines('WARNING')}")
        check(not any(line.startswith("Nachdruck") for line in run.lines("INFO")), f"INFO: {run.lines('INFO')}")
    finally:
        printer.close()


def test_reprint_late_reply_after_evidence(ctx: Context) -> None:
    """Papier leer mitten im 4. Etikett; die erste ~HS-Antwort nach L004 kommt erst, als L004 druckt. Das
    Backend hat schon gesehen, dass der Drucker wartende Formate zählt – das entscheidet aber nicht, ob L003
    fertig ist (ein Drucker, der L004 erst später verbucht, zeigte dasselbe, während L003 noch druckt).
    Offen: L003 nicht nachdrucken, sondern warnen – nie ein falsches Etikett (früher hier L003 nachgedruckt,
    bei verzögert verbuchten Formaten aber ein nie gedrucktes)."""
    printer = FakeZebra(print_time=0.06, late_status={"L004": LATE}, min_queries=2,
                        faults=[Fault(after_labels=3, kind="paper", clear_after=0.4)])
    try:
        job = labels(5)
        run = ctx.run(printer, make_job(job), reprint=1)
        assert_ok(run)
        check(printer.printed == [name for name, _ in job], f"Reihenfolge {printer.printed}")
        check(not printer.lost, f"verlorene Etiketten: {printer.lost}")
        assert_late_replies(printer, run.stderr, 1)
        check("Vorauslauf bestätigt" in run.stderr, "Beleg „zählt wartende Formate“ fehlt – der Fall prüfte nichts")
        check(any("offen, ob 1 weitere(s) Etikett(en) schon fertig" in line for line in run.lines("WARNING")),
              f"Warnung fehlt: {run.lines('WARNING')}")
        check(not any(line.startswith("Nachdruck") for line in run.lines("INFO")), f"INFO: {run.lines('INFO')}")
    finally:
        printer.close()


def test_reprint_cancel_during_fault(ctx: Context) -> None:
    """Abbruch, während Papier leer ist: kein Nachdruck, ~JA leert den Drucker."""
    printer = FakeZebra(print_time=0.02, min_queries=2, faults=[Fault(after_labels=3, kind="paper", clear_after=0.8)])
    try:
        process, _ = ctx.start(printer, make_job(labels(8)), reprint=3)
        check(wait_for(lambda: printer.paper_out), "Papier leer nicht eingetreten")
        time.sleep(0.2)
        process.send_signal(signal.SIGTERM)
        _, stderr = process.communicate(timeout=10)
        text = stderr.decode("utf-8", errors="replace")
        check(process.returncode == 0, f"Exitcode {process.returncode}")
        time.sleep(1.0)   # Fehler behoben – der Drucker darf nichts mehr drucken
        counts = collections.Counter(printer.printed)
        check(not any(n > 1 for n in counts.values()), f"nach dem Abbruch nachgedruckt: {printer.printed}")
        check(not any(line.startswith("INFO: Nachdruck") for line in text.splitlines()),
              "Nachdruck nach dem Abbruch gemeldet")
        check("JA" in printer.control_commands, "~JA fehlt")
    finally:
        printer.close()


def test_reprint_not_after_head_open(ctx: Context) -> None:
    """Druckkopf offen allein (ohne Papier-/Farbbandende) löst keinen Nachdruck aus; Pause auch nicht."""
    printer = FakeZebra(print_time=0.02, min_queries=2, faults=[Fault(after_labels=2, kind="head", clear_after=0.3),
                                                  Fault(after_labels=4, kind="pause", clear_after=0.3)])
    try:
        job = labels(6)
        run = ctx.run(printer, make_job(job), reprint=3)
        assert_ok(run)
        assert_exactly_once(printer, job)
        check(not any(line.startswith("Nachdruck") for line in run.lines("INFO")), f"Nachdruck: {run.lines('INFO')}")
    finally:
        printer.close()


def test_reprint_once_per_fault_with_power_cycle(ctx: Context) -> None:
    """Papier leer, Drucker zum Einlegen aus- und eingeschaltet: Rest erneut gesendet, dazu genau ein
    Nachdruck (nicht doppelt für denselben Fehler)."""
    printer = FakeZebra(print_time=0.02, min_queries=2,
                        faults=[Fault(after_labels=3, kind="paper", clear_after=0.5, power_cycle=True)])
    try:
        job = labels(6)
        run = ctx.run(printer, make_job(job), reprint=1)
        assert_ok(run)
        counts = collections.Counter(printer.printed)
        expected = collections.Counter({name: 1 for name, _ in job})
        expected["L003"] += 1
        check(counts == expected, f"gedruckt {printer.printed}")
        check(printer.printed.index("L004") < len(printer.printed) - 1 - printer.printed[::-1].index("L003"),
              f"Nachdruck nicht nach dem unterbrochenen Etikett: {printer.printed}")
    finally:
        printer.close()


def test_reprint_overlapping_faults_in_batch(ctx: Context) -> None:
    """Zwei Medienfehler im selben ^PQ-Format, ein Etikett auseinander (N=2): Die Bereiche 2–3 und 3–4
    überlappen und werden zusammengefasst – Etikett 3 kommt nicht doppelt (wie die App)."""
    printer = FakeZebra(print_time=0.08, min_queries=2, faults=[Fault(after_labels=3, kind="media", clear_after=0.15),
                                                  Fault(after_labels=4, kind="media", clear_after=0.15)])
    try:
        run = ctx.run(printer, make_job([("A", 8), ("B", 1)]), reprint=2)
        assert_ok(run)
        counts = collections.Counter(printer.printed)
        check(counts == collections.Counter({"A": 8 + 3, "B": 1}), f"gedruckt {counts}, erwartet A×11, B×1")
        check(any("erweitert" in line for line in run.lines("DEBUG")), f"nicht zusammengefasst: {run.lines('DEBUG')}")
        check("Nachdruck 3 von 3 (Etikettenende)" in run.lines("INFO"), f"Fortschritt: {run.lines('INFO')}")
    finally:
        printer.close()


# --- Druckjournal -----------------------------------------------------------------------------------

def journal_entries(root: str, queue: str = "E2E") -> List[str]:
    directory = os.path.join(root, queue)
    if not os.path.isdir(directory):
        return []
    return sorted(os.path.join(directory, name) for name in os.listdir(directory) if not name.startswith("."))


def test_journal_written(ctx: Context) -> None:
    printer = FakeZebra(print_time=0.01)
    root = tempfile.mkdtemp(prefix="lwjournal-")
    try:
        job = [("A", 2), ("B", 1), ("C", 3)]
        data = make_job(job, rtc_between=True)
        run = ctx.run(printer, data, env={"LW_JOURNAL_DIR": root, "PRINTER": "Zebra ZD421"}, reprint=None)
        assert_ok(run)
        entries = journal_entries(root, "Zebra ZD421")
        check(len(entries) == 1, f"Journal: {entries}")
        check(re.fullmatch(r"\d{8}-\d{6}-42", os.path.basename(entries[0])) is not None, f"Name {entries[0]}")
        with open(os.path.join(entries[0], "job.zpl"), "rb") as f:
            zpl = f.read()
        check(zpl == data, "job.zpl weicht vom Auftrag ab")
        check(b"~HS" not in zpl and b"JZY" not in zpl and b"LWJOB" not in zpl, "Backend-Befehle im Journal")
        with open(os.path.join(entries[0], "meta.json"), encoding="utf-8") as f:
            meta = json.load(f)
        check(meta["version"] == 1 and meta["queue"] == "Zebra ZD421" and meta["jobId"] == 42, f"meta {meta}")
        check(meta["title"] == "Etiketten" and meta["user"] == "tester", f"meta {meta}")
        check(meta["status"] == "completed" and meta["printed"] == 6, f"meta {meta}")
        check(re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", meta["date"]) is not None, f"Datum {meta['date']}")
        check(meta["printerURI"].startswith("labelwerk://127.0.0.1:"), f"URI {meta['printerURI']}")
        check([label["quantity"] for label in meta["labels"]] == [2, 1, 3], f"Etiketten {meta['labels']}")
        check([label["index"] for label in meta["labels"]] == [1, 2, 3], f"Etiketten {meta['labels']}")
        check(meta["prologueLength"] == data.find(b"^XA\n^PW"), f"prologueLength {meta['prologueLength']}")
        for label, (name, _) in zip(meta["labels"], job):
            text = zpl[label["offset"]:label["offset"] + label["length"]]
            check(text.startswith(b"^XA") and text.rstrip().endswith(b"^XZ") and f"^FD{name}^FS".encode() in text,
                  f"Etikett {name}: {text[:40]!r}")
        mode = os.stat(os.path.join(entries[0], "job.zpl")).st_mode & 0o777
        check(mode == 0o644, f"Rechte job.zpl {oct(mode)}")
    finally:
        printer.close()
        shutil.rmtree(root, ignore_errors=True)


def test_journal_cancelled_and_commands(ctx: Context) -> None:
    """Abgebrochener Auftrag: Status „cancelled“ mit den gedruckten Etiketten; reine Befehle: kein Eintrag."""
    printer = FakeZebra(print_time=0.05)
    root = tempfile.mkdtemp(prefix="lwjournal-")
    try:
        run = ctx.run(printer, b"~JC\n", env={"LW_JOURNAL_DIR": root})
        assert_ok(run)
        check(journal_entries(root) == [], "Eintrag für einen reinen Befehlsauftrag")
        # Testhalt nach 2 Etiketten; abbrechen erst, wenn das Backend den Stand ausgewertet hat (ab zwei
        # Abfragen im Halt). Gezählt werden nur durch eine ~HS-Antwort bestätigte Etiketten – ohne Halt hinge
        # das Ergebnis davon ab, ob die Antwort nach dem zweiten Etikett vor dem Abbruch schon da war.
        printer.hold(2)
        process, _ = ctx.start(printer, make_job(labels(30)), env={"LW_JOURNAL_DIR": root})
        check(wait_for(lambda: printer.held_status_queries >= 2), "Druck nicht begonnen")
        process.send_signal(signal.SIGTERM)
        process.communicate(timeout=10)
        entries = journal_entries(root)
        check(len(entries) == 1, f"Journal: {entries}")
        with open(os.path.join(entries[0], "meta.json"), encoding="utf-8") as f:
            meta = json.load(f)
        check(meta["status"] == "cancelled", f"Status {meta['status']}")
        # Höchstens die zwei gedruckten; ^PQ1-Formate: „Rest 1“ kann noch L002 oder schon L003 sein.
        check(1 <= meta["printed"] <= 2, f"printed {meta['printed']}")
    finally:
        printer.close()
        shutil.rmtree(root, ignore_errors=True)


def test_journal_unwritable(ctx: Context) -> None:
    """Journalordner nicht schreibbar: der Auftrag gelingt trotzdem."""
    printer = FakeZebra(print_time=0.01)
    handle, path = tempfile.mkstemp(prefix="lwjournal-file-")
    os.close(handle)
    try:
        job = labels(2)
        run = ctx.run(printer, make_job(job), env={"LW_JOURNAL_DIR": os.path.join(path, "sub")})
        assert_ok(run)
        assert_exactly_once(printer, job)
        check(any("Druckjournal nicht geschrieben" in line for line in run.lines("DEBUG")), "DEBUG-Meldung fehlt")
    finally:
        printer.close()
        os.unlink(path)

def test_journal_queue_dir_is_symlink(ctx: Context) -> None:
    """Ein vorab angelegter Link Journal/<queue> (das Journal war früher für alle beschreibbar) lenkt
    weder Aufträge noch das Aufräumen an ein fremdes Ziel; der Druck läuft trotzdem."""
    printer = FakeZebra(print_time=0.001)
    base = tempfile.mkdtemp(prefix="lwjournal-link-")
    try:
        root = os.path.join(base, "Journal")
        victim = os.path.join(base, "victim")
        os.mkdir(root)
        os.mkdir(victim)
        for index in range(35):
            folder = os.path.join(victim, f"keep{index:02d}")
            os.mkdir(folder)
            with open(os.path.join(folder, "file"), "w", encoding="utf-8") as f:
                f.write("wichtig")
        os.symlink(victim, os.path.join(root, "Q"))
        job = labels(1)
        run = ctx.run(printer, make_job(job), env={"LW_JOURNAL_DIR": root, "PRINTER": "Q"})
        assert_ok(run)
        assert_exactly_once(printer, job)
        left = sorted(os.listdir(victim))
        check(len(left) == 35 and all(name.startswith("keep") for name in left), f"Ziel des Links verändert: {left[:8]}")
        check(any("Druckjournal nicht geschrieben" in line for line in run.lines("DEBUG")), "DEBUG-Meldung fehlt")
    finally:
        printer.close()
        shutil.rmtree(base, ignore_errors=True)


def test_journal_queue_dir_foreign_owner(ctx: Context) -> None:
    """Ordner der Warteschlange gehört einem anderen Benutzer: nichts hineinschreiben, nichts darin
    löschen (nur als root prüfbar – sonst übersprungen)."""
    if not hasattr(os, "geteuid") or os.geteuid() != 0:
        return
    printer = FakeZebra(print_time=0.001)
    root = tempfile.mkdtemp(prefix="lwjournal-owner-")
    try:
        queue_dir = os.path.join(root, "Q")
        os.mkdir(queue_dir)
        for index in range(32):
            os.mkdir(os.path.join(queue_dir, f"2026010{index % 10}-000000-{index}"))
        os.chown(queue_dir, 4242, 4242)
        job = labels(1)
        run = ctx.run(printer, make_job(job), env={"LW_JOURNAL_DIR": root, "PRINTER": "Q"})
        assert_ok(run)
        assert_exactly_once(printer, job)
        check(len(os.listdir(queue_dir)) == 32, f"fremder Ordner verändert: {len(os.listdir(queue_dir))} Einträge")
        check(any("gehört nicht dem Backend" in line for line in run.lines("DEBUG")), f"DEBUG: {run.lines('DEBUG')}")
    finally:
        printer.close()
        shutil.rmtree(root, ignore_errors=True)


TESTS: List[Tuple[str, Callable[[Context], None], bool]] = [
    ("normal", test_normal, True),
    ("paper_out", fault_case("paper", "media-empty-error", "Kein Papier"), True),
    ("ribbon_out", fault_case("ribbon", "marker-supply-empty-error", "Farbband leer"), False),
    ("head_open", fault_case("head", "cover-open-error", "Druckkopf offen"), False),
    ("pause", fault_case("pause", "other-warning", "Drucker pausiert"), False),
    ("programmed_pause_every_10", test_programmed_pause, True),
    ("programmed_pause_per_label_formats", test_programmed_pause_per_label_formats, False),
    ("programmed_pause_per_label_late_replies", test_programmed_pause_per_label_late_replies, False),
    ("programmed_pause_reprint", test_programmed_pause_reprint, True),
    ("programmed_pause_power_cycle", test_programmed_pause_power_cycle, True),
    ("cut_held_reprint", test_cut_held_reprint, False),
    ("continuous_tear_off", continuous_tear_off_case(False), False),
    ("continuous_tear_off_render", continuous_tear_off_case(True), False),
    ("continuous_tear_off_late_replies", continuous_tear_off_case(False, {"L012": LATE, "L013": LATE}, (12, 25)),
     False),
    ("count_lag", test_count_lag, False),
    ("count_lag_slow", test_count_lag_slow, False),
    ("count_lag_very_slow", test_count_lag_very_slow, False),
    ("count_lag_reprint", count_lag_reprint_case(0.008), False),
    ("count_lag_slow_reprint", count_lag_reprint_case(0.025), False),
    ("count_lag_restart", test_count_lag_restart, False),
    ("prepares_waiting", prepares_waiting_case(None), False),
    ("prepares_waiting_reprint", prepares_waiting_case(Fault(after_labels=4, kind="paper", clear_after=0.4), 2),
     False),
    ("prepares_waiting_restart",
     prepares_waiting_case(Fault(after_labels=4, kind="paper", clear_after=0.4, power_cycle=True)), False),
    ("not_counted_reprint_first_label", not_counted_reprint_case(0, 1), False),
    ("not_counted_reprint_third_label", not_counted_reprint_case(2, 2), False),
    ("continuous_tear_off_render_late_replies",
     continuous_tear_off_case(True, {"L012": LATE, "L020": LATE}, (12, 20, 25)), False),
    ("continuous_tear_off_late_first_pair", continuous_tear_off_case(False, {"L002": LATE}, (2, 25)), False),
    ("continuous_with_clock_formats", test_continuous_with_clock_formats, False),
    ("continuous_blank_lines", test_continuous_blank_lines, False),
    ("lookahead_off", test_lookahead_off, False),
    ("reprint_after_waiting_format", reprint_after_waiting_format_case(False), False),
    ("reprint_after_waiting_format_render", reprint_after_waiting_format_case(True), False),
    ("power_cycle_two_in_flight", power_cycle_two_in_flight_case(False), False),
    ("power_cycle_two_in_flight_render", power_cycle_two_in_flight_case(True), False),
    ("waiting_format_not_counted", test_waiting_format_not_counted, False),
    ("waiting_format_not_counted_continuous", test_waiting_format_not_counted_continuous, False),
    ("reprint_before_late_format", test_reprint_before_late_format, False),
    ("net_drop_loses_sent_format", test_net_drop_loses_sent_format, False),
    ("quantity_batches", test_quantity_batches, False),
    ("power_cycle", test_power_cycle, True),
    ("cancel", test_cancel, True),
    ("cancel_while_paper_out", test_cancel_while_paper_out, False),
    ("no_status_answer", test_no_status_answer, False),
    ("stream_epl", stream_case(options="lwLanguage=EPL"), False),
    ("stream_option", stream_case(options="lwResumeOnError=False"), False),
    ("stream_uri", stream_case(uri_suffix="?mode=stream"), False),
    ("stream_loses_label", test_stream_loses_label, False),
    ("custom_prefixes", test_custom_prefixes, True),
    ("file_copies", test_file_copies, False),
    ("offline_at_start", test_offline_at_start, False),
    ("unreachable_gives_up", test_unreachable_gives_up, False),
    ("bad_uri", test_bad_uri, False),
    ("discovery", test_discovery, True),
    ("commands_only", test_commands_only, False),
    ("download_is_streamed", test_download_is_streamed, False),
    ("paused_after_reload", test_paused_after_reload, False),
    ("user_pause_is_not_overridden", test_user_pause_is_not_overridden, False),
    ("direct_thermal_ignores_ribbon_flag", test_direct_thermal_ignores_ribbon_flag, False),
    ("net_drop_during_fault", net_drop_case(1), True),
    ("net_drop_during_fault_quantity", net_drop_case(6), False),
    ("power_cycle_while_printing", test_power_cycle_while_printing, True),
    ("power_cycle_after_prefix_change", test_power_cycle_after_prefix_change, False),
    ("restart_after_idle_confirmed", test_restart_after_idle_confirmed, False),
    ("not_counted_restart_first_pair", not_counted_restart_case(1), False),
    ("not_counted_restart_second_pair", not_counted_restart_case(3), False),
    ("no_marker_support", test_no_marker_support, False),
    ("cancel_before_prologue", test_cancel_before_prologue, True),
    ("stream_drop_fails", test_stream_drop_fails, False),
    ("slow_filter", test_slow_filter, False),
    ("reprint_none", reprint_case(0, 4, []), False),
    ("reprint_default_one", reprint_case(None, 4, ["L004"]), True),
    ("reprint_two", reprint_case(2, 4, ["L003", "L004"]), True),
    ("reprint_three", reprint_case(3, 4, ["L002", "L003", "L004"]), False),
    ("reprint_more_than_completed", reprint_case(9, 2, ["L001", "L002"]), False),
    ("reprint_job_option_overrides_uri", reprint_case(0, 5, ["L001", "L002", "L003", "L004", "L005"],
                                                      options="lwReprintAfterError=Custom.12"), False),
    # Warteschlangen-Standard lwReprintAfterError-default=N: cupsd gibt ihn als Auftragsoption in argv[5]
    # mit (URI ohne reprint=). Name ohne Groß-/Kleinschreibung (cupsGetOption); ungültig = Standard 1.
    ("reprint_queue_default_option", reprint_case(None, 4, ["L003", "L004"], options="lwReprintAfterError=2"), True),
    ("reprint_option_name_case", reprint_case(None, 4, [], options="lwreprintaftererror=0"), False),
    ("reprint_option_invalid_is_one", reprint_case(None, 4, ["L004"], options="lwReprintAfterError=viele"), False),
    ("reprint_ribbon_out", reprint_case(2, 3, ["L002", "L003"], kind="ribbon", cause="Farbbandende"), True),
    ("reprint_transient_media_error", reprint_case(1, 3, ["L003"], kind="media", clear_after=0.12), True),
    ("reprint_quantity_batch", test_reprint_quantity_batch, True),
    ("reprint_roll_ends_with_job", reprint_roll_ends_case(5), True),
    ("reprint_roll_ends_with_job_late_reply", reprint_roll_ends_case(5, {"L005": LATE}), False),
    ("reprint_roll_ends_late_first_pair", reprint_roll_ends_case(2, {"L002": LATE}), False),
    ("reprint_late_reply_mid_label", test_reprint_late_reply_mid_label, False),
    ("reprint_late_reply_after_evidence", test_reprint_late_reply_after_evidence, False),
    ("reprint_cancel_during_fault", test_reprint_cancel_during_fault, False),
    ("reprint_not_after_head_open", test_reprint_not_after_head_open, False),
    ("reprint_once_per_fault_with_power_cycle", test_reprint_once_per_fault_with_power_cycle, False),
    ("reprint_overlapping_faults_in_batch", test_reprint_overlapping_faults_in_batch, False),
    ("journal_written", test_journal_written, True),
    ("journal_cancelled_and_commands", test_journal_cancelled_and_commands, False),
    ("journal_unwritable", test_journal_unwritable, False),
    ("journal_queue_dir_is_symlink", test_journal_queue_dir_is_symlink, False),
    ("journal_queue_dir_foreign_owner", test_journal_queue_dir_foreign_owner, False),
]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--backend", required=True, help="Pfad zum gebauten Backend")
    parser.add_argument("--quick", action="store_true", help="nur die Kernfälle")
    parser.add_argument("--only", action="append", default=[], help="nur Fälle, deren Name das Muster enthält")
    parser.add_argument("--wrapper", default="", help="Befehl vor dem Backend (z. B. valgrind)")
    args = parser.parse_args()
    ctx = Context(os.path.abspath(args.backend), shlex.split(args.wrapper), args.quick)
    if ctx.wrapper:
        # Valgrind ist langsam: Zeiten großzügiger.
        FAST_ENV.update({"LW_BACKEND_REPLY_TIMEOUT_MS": "3000", "LW_BACKEND_STALL_MS": "8000"})
    failures = 0
    count = 0
    for name, test, core in TESTS:
        if args.quick and not core:
            continue
        if args.only and not any(re.search(pattern, name) for pattern in args.only):
            continue
        count += 1
        started = time.monotonic()
        try:
            test(ctx)
            print(f"ok    {name} ({time.monotonic() - started:.2f} s)")
        except Failure as error:
            failures += 1
            print(f"FAIL  {name}: {error}")
        finally:
            ctx.reap()
    shutil.rmtree(ctx.journal, ignore_errors=True)
    print(f"{count} Backend-Fälle, {failures} Fehler")
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
