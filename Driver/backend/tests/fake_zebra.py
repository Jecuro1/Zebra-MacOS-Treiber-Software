#!/usr/bin/env python3
"""
fake_zebra.py – Nachgebildeter Zebra-Netzwerkdrucker für die End-to-End-Tests des Backends.

Ein TCP-Server (Rohdatenport) mit dem Verhalten, auf das sich das Backend verlässt:

* ``~HS`` (bzw. mit eigenem Steuerzeichen) beantwortet er sofort mit drei Zeilen STX…ETX CR LF:
  Papier leer, Pause, Formate im Empfangspuffer, Druckkopf offen, Farbband leer, Restetiketten.
* Formate ``^XA … ^XZ`` kommen in den Empfangspuffer; ein Druckwerk druckt sie nacheinander,
  jedes Etikett dauert ``print_time`` Sekunden, ``^PQn`` druckt n Etiketten.
* Nicht druckende Formate (Einstellungen wie ``^JZY``, ``^HW``, ``^ID``) bearbeitet er erst nach
  ``process_delay`` Sekunden und nur, solange kein Fehler und keine Pause vorliegt; bis dahin zählen
  sie als „Formate im Empfangspuffer“.
* ``^PQq,p,r,o`` mit ``p`` > 0 und ``o`` ≠ ``Y``: Der Drucker pausiert nach je ``p`` Etiketten des
  Formats (ZPL-Handbuch, ^PQ) und am Ende seiner Menge (nicht dokumentiert, beobachtet am ZD421:
  ``^PQ1,10,0,N`` je Etikett pausierte nach jedem Etikett; ARCHITECTURE.md §8) – gewollte Pause,
  „Pausieren alle N“ – bis zur
  Pause-Taste (``press_pause_button``) oder ``~PS``. ``programmed_pauses`` zählt mit (Zahl der bis dahin
  gedruckten Etiketten).
* ``~JA`` löscht Empfangspuffer (auch noch nicht bearbeitete Formate davor) und laufenden Auftrag.
* ``~DG`` speichert eine Grafik (``R:`` = RAM, beim Aus- und Einschalten weg), ``^HW`` meldet die
  Dateiliste wie ein Zebra (STX, „- DIR …“, „*R:NAME  größe“, „bytes free“, ETX; mit
  ``answer_directory=False`` keine Antwort), ``^ID`` löscht.
* ``^JZY``/``^JZN``: Bei einem Fehler mitten im Etikett wird es nach dem Beheben erneut gedruckt
  (Y) bzw. geht verloren (N). Standard ist N (``reprint_default``) – so zeigt der Test, dass das
  Backend ^JZY selbst setzt.
* Fehler (``Fault``): nach N fertigen Etiketten tritt Papier leer / Farbband leer / Druckkopf offen /
  Pause ein, mitten im nächsten Etikett, und wird nach ``clear_after`` Sekunden behoben. Mit
  ``power_cycle`` wird der Drucker dabei aus- und eingeschaltet: Puffer weg, Verbindung getrennt,
  kurz nicht erreichbar. ``kind="media"`` ist ein Medienfehler, der von selbst verschwindet (etwa ein
  Klebestreifen, den der Sensor für das Rollenende hält): „Papier leer“ für ``clear_after`` Sekunden.
  ``at_end=True``: Der Fehler tritt direkt nach dem N-ten Etikett ein, ohne ein Etikett zu
  unterbrechen (die Rolle endet genau mit dem Auftrag).
* ``answer_status=False`` simuliert einen Drucker ohne Rückkanal (~HS bleibt unbeantwortet).
* ``offline_until``: nimmt Verbindungen erst ab diesem Zeitpunkt an (Drucker noch aus).
* ``drop_connection(down)``: nur die Netzverbindung bricht ab (WLAN, IP-Timeout), der Drucker behält
  Puffer und Zustand und druckt nach dem Beheben eines Fehlers allein weiter.
* ``power_cycle()``: aus- und einschalten ohne Fehler (mitten im Druck).
* ``read_throttle``: liest höchstens so viele Bytes je 5 ms (langsamer Empfang, für Abbrüche
  mitten im Senden).
* Abreißmodus (Vorschub/Rückzug): Ist nach dem letzten Etikett eines Formats kein weiteres druckendes
  Format im Empfangspuffer, hält ein Zebra das für das Auftragsende – er schiebt das Etikett an die
  Abreißkante und zieht es vor dem nächsten wieder zurück (Zebra: „in tear-off mode the printer
  backfeeds only the first label of a batch“). ``tear_off_advances`` zählt diese Vorschübe; liegt das
  nächste Format rechtzeitig im Puffer, druckt er ohne Vorschub durch. ``max_waiting`` ist die höchste
  Zahl druckender Formate, die gleichzeitig im Puffer warteten, während eines druckte.
* ``render_time``: Ein Format, das den Puffer verlässt, bereitet der Drucker so lange vor (Grafik
  aufbauen), bevor es druckt – währenddessen meldet ``~HS`` weder ein Format im Puffer noch Restetiketten.
* ``lose_format``: Kommt ein Format mit diesem ^FD-Inhalt an, gehen seine Bytes verloren und die
  Verbindung bricht ab (wie ein RST, während Daten unterwegs sind); ``lose_down`` Sekunden nicht
  erreichbar. Der Drucker bleibt an und behält alles andere.
* ``counts_waiting=False``: Ein Format, das hinter einem druckenden wartet, zählt nicht unter „Formate im
  Puffer“ (ein Drucker, der es schon vorbereitet) – das Backend darf dann nie mehr als zwei Formate im
  Drucker haben und muss trotzdem genau zählen.
* ``hold(at_printed)`` (Testhalt): Sobald so viele Etiketten gedruckt sind, wird keins mehr fertig – das
  laufende bleibt in Arbeit, als bräuchte es beliebig lange (``~HS`` meldet weiter seine Restetiketten,
  kein Fehler, keine Pause), bis ``release()`` oder ein Neustart. ``held_status_queries`` zählt die
  währenddessen beantworteten ``~HS``-Abfragen: Ab zwei hat das Backend mindestens eine Antwort mit
  dem festgehaltenen Stand ausgewertet (es fragt erst nach dem Auswerten erneut). So prüfen Tests
  einen Neustart mitten in einer Menge ohne Wettlauf mit festen Wartezeiten.
* ``late_status`` (verspätete Antwort, deterministisch): ``{"L005": 2.0}`` – die erste ``~HS``-Abfrage,
  nachdem das druckende Format mit diesem ^FD-Inhalt angekommen ist, beantwortet er erst, wenn genau dieses
  Format zu drucken beginnt (das vorige ist dann fertig; höchstens so viele Sekunden), mit dem Stand von
  dann (wie ein langsamer Rückkanal bzw. ein Host, der die Antwort erst spät liest). Die Antwort sieht das
  gerade gesendete Format so nie im Puffer – es druckt schon –, und es hat noch seine volle Druckzeit.
  Währenddessen liest er nichts weiter. ``late_snapshots`` hält je verspäteter Antwort (Formate im Puffer,
  Restetiketten) fest. An den Druckbeginn statt an eine feste Zeit gebunden, damit ein langsamer Rechner den
  Fall nicht verschiebt.
* ``min_queries`` (rechtzeitig versorgt, deterministisch): Ein Etikett wird erst fertig, wenn seit seinem
  Druckbeginn mindestens so viele ``~HS``-Abfragen angekommen sind (höchstens ``min_queries_limit``
  Sekunden zusätzlich). Das Backend fragt erst nach dem Auswerten der vorigen Antwort erneut; mit 2 hat es
  also mindestens eine Antwort, die das Etikett druckend zeigt, ausgewertet und das nächste Format davor
  gesendet, bevor das Etikett endet (gezählt ab dem Zeitpunkt, ab dem ``~HS`` das Etikett druckend meldet –
  nicht erst, wenn das Druckwerk evtl. verspätet aufwacht). Wartet ein Format im Puffer, außerdem erst, wenn
  eine Abfrage angekommen ist, nachdem es dort zählt (``count_lag``): Ihre Antwort zeigt es wartend, bevor
  das ältere fertig ist – sonst sähe das Backend bei einem überlasteten Rechner das wartende Format evtl. nie
  im Puffer. Ein Vorschub an die Abreißkante kommt dann nur noch daher, dass das Backend das nächste Format
  zurückhält, nie von einem überlasteten Testrechner.
* ``count_lag``: Ein druckendes Format zählt erst so viele Sekunden nach dem Ankommen unter „Formate im
  Puffer“ (und kann erst dann beginnen) – ein Drucker, der ein gerade empfangenes Format erst kurz danach
  verbucht (die erste Antwort nach dem Senden sieht es evtl. noch nicht). ``count_lag_for``: je ^FD-Inhalt
  eine eigene Verzögerung (einmal; z. B. so lang, dass das Format bis zu einem Neustart nie zählt).
* ``prepares_waiting``: Ein Format, das hinter einem druckenden wartet, zählt im Puffer, bis das druckende
  ein Etikett beendet und noch weitere hat (^PQ > 1) – dann nimmt der Drucker es heraus (bereitet es vor),
  während das ältere weiterdruckt. Nicht nach dem ZPL-Handbuch, aber denkbar: „im Puffer gesehen, jetzt
  nicht mehr“ belegt bei einem solchen Drucker nicht, dass es begonnen hat.
* ``render_hold`` (Testhalt): Das Format mit diesem ^FD-Inhalt bleibt nach dem Verlassen des Puffers in
  Vorbereitung (``~HS``: weder Puffer noch Rest), bis der Drucker aus- und eingeschaltet wird – eine
  Vorbereitung, die länger dauert als jede Bestätigung „zweimal leer“, ohne Wettlauf mit der Uhr.

Aufgezeichnet werden die gedruckten Etiketten (Kennung = Inhalt von ^FD), alle empfangenen Bytes,
gesehene Steuerbefehle und die höchste Zahl gleichzeitig im Drucker liegender druckender Formate.
"""

from __future__ import annotations

import re
import socket
import threading
import time
from dataclasses import dataclass, field
from typing import List, Optional

STX = b"\x02"
ETX = b"\x03"


@dataclass
class Fault:
    after_labels: int            # tritt beim Etikett nach so vielen fertigen Etiketten ein
    kind: str                    # "paper", "media" (verschwindet von selbst), "ribbon", "head", "pause"
    clear_after: float = 0.5     # Sekunden bis zur Behebung
    power_cycle: bool = False    # beim Beheben aus- und einschalten (Puffer weg)
    at_end: bool = False         # direkt nach dem N-ten Etikett, ohne eines zu unterbrechen
    triggered: bool = False
    printed_before: Optional[List[str]] = None   # beim Eintreten fertig gedruckte Etiketten


@dataclass
class Batch:
    label: str
    remaining: int
    pause_every: int = 0         # ^PQq,p,0,N: Pause nach je p Etiketten und am Formatende
    done: int = 0
    ready_at: float = 0.0        # vorbereitet (render_time) ab diesem Zeitpunkt
    begun: bool = False          # das Druckwerk hat ein Etikett davon begonnen (min_queries)
    label_end: Optional[float] = None   # Ende des vorigen Etiketts (min_queries)
    prepared: bool = False       # prepares_waiting: an einer Etikettengrenze schon aus dem Puffer genommen
    counted_at: float = 0.0      # zählt im Puffer ab diesem Zeitpunkt (count_lag)


@dataclass
class FakeZebra:
    format_prefix: str = "^"
    control_prefix: str = "~"
    delimiter: str = ","
    print_time: float = 0.05
    reprint_default: bool = False
    answer_status: bool = True
    faults: List[Fault] = field(default_factory=list)
    offline_until: float = 0.0
    power_cycle_downtime: float = 0.3
    thermal_transfer: bool = True
    pause_after_fault: bool = False   # nach dem Beheben angehalten (Pause-Taste bzw. ~PS nötig)
    process_delay: float = 0.03       # Bearbeitungszeit nicht druckender Formate
    answer_directory: bool = True     # ^HW beantworten
    read_throttle: int = 0            # Bytes je 5 ms (0 = unbegrenzt)
    render_time: float = 0.0          # Vorbereitung eines Formats nach dem Verlassen des Puffers
    counts_waiting: bool = True       # wartendes Format unter „Formate im Puffer“ zählen
    lose_format: str = ""             # Format mit diesem ^FD-Inhalt geht samt Verbindung verloren
    lose_down: float = 0.5
    late_status: dict = field(default_factory=dict)   # ^FD-Inhalt → längste Verzögerung der nächsten ~HS-Antwort
    min_queries: int = 0              # ~HS-Abfragen je Etikett, bevor es fertig wird (0 = aus)
    min_queries_limit: float = 3.0
    count_lag: float = 0.0            # Sekunden, bis ein angekommenes Format im Puffer zählt
    count_lag_for: dict = field(default_factory=dict)   # ^FD-Inhalt → eigene Zählverzögerung (einmal)
    render_hold: str = ""             # ^FD-Inhalt: bleibt bis zum Neustart in Vorbereitung
    prepares_waiting: bool = False    # nimmt wartende Formate an einer Etikettengrenze aus dem Puffer

    def __post_init__(self) -> None:
        self.lock = threading.RLock()
        # Steuerzeichen nach dem Einschalten (im Drucker gespeicherte Einstellung).
        self._prefixes0 = (self.format_prefix, self.control_prefix, self.delimiter)
        self.printed: List[str] = []
        self.lost: List[str] = []
        self.received = bytearray()
        self.control_commands: List[str] = []
        self.formats_received: List[str] = []
        self.events: List[tuple] = []          # (Zeit, Steuerbefehl) in Empfangsreihenfolge
        self.pending: List[tuple] = []         # (fällig ab, Formattext) nicht druckender Formate
        self.files: dict = {}                  # gespeicherte Dateien, z. B. "R:LWJOB.GRF" → Größe
        self.directory_queries = 0
        self.queue: List[Batch] = []
        self.batch: Optional[Batch] = None
        self.reprint = self.reprint_default
        self.paper_out = False
        self.ribbon_out = False
        self.head_open = False
        self.paused = False
        self.max_outstanding = 0
        self.max_waiting = 0
        self.tear_off_advances = 0
        self.advance_after: List[int] = []    # Zahl der gedruckten Etiketten bei jedem Vorschub
        self.connections = 0
        self.status_queries = 0
        self.cancels = 0
        self.resumes = 0
        self.power_cycles = 0
        self.programmed_pauses: List[int] = []
        self.button_presses = 0
        self.hold_at = -1                     # Testhalt (hold): ab so vielen gedruckten Etiketten
        self.held_status_queries = 0
        self.late_snapshots: List[tuple] = []  # (Formate im Puffer, Restetiketten) verspäteter Antworten
        self._late_armed: Optional[tuple] = None   # (^FD-Inhalt, längste Verzögerung)
        self.label_queries = 0                      # ~HS seit Beginn des laufenden Etiketts (min_queries)
        self.query_times: List[float] = []          # Ankunft jeder ~HS-Abfrage (min_queries)
        self.last_query_at = 0.0                    # Ankunft der letzten ~HS-Abfrage (min_queries, count_lag)
        self._late_holding = False                  # eine verspätete Antwort wird gerade zurückgehalten
        self._down_until = 0.0
        self._client: Optional[socket.socket] = None
        self._stop = threading.Event()
        self._server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self._server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        if self.read_throttle:
            self._server.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        self._server.bind(("127.0.0.1", 0))
        self._server.listen(4)
        self._server.settimeout(0.05)
        self.port = self._server.getsockname()[1]
        self._threads = [threading.Thread(target=self._accept_loop, daemon=True),
                         threading.Thread(target=self._engine_loop, daemon=True)]
        for t in self._threads:
            t.start()

    # --- Lebenszyklus --------------------------------------------------------------------

    def close(self) -> None:
        self._stop.set()
        for t in self._threads:
            t.join(timeout=2)
        try:
            self._server.close()
        except OSError:
            pass
        with self.lock:
            if self._client is not None:
                try:
                    self._client.close()
                except OSError:
                    pass

    def idle(self) -> bool:
        with self.lock:
            return not self.queue and self.batch is None

    def drop_connection(self, down: float = 0.0) -> None:
        """Nur die Netzverbindung bricht ab (Puffer und Zustand bleiben); `down` Sekunden nicht erreichbar."""
        with self.lock:
            self._down_until = time.monotonic() + down
            client, self._client = self._client, None
        if client is not None:
            try:
                client.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            client.close()

    def hold(self, at_printed: int) -> None:
        """Testhalt: Ab `at_printed` gedruckten Etiketten wird keins mehr fertig (bis release/Neustart)."""
        with self.lock:
            self.hold_at = max(0, at_printed)
            self.held_status_queries = 0

    def release(self) -> None:
        """Hebt den Testhalt auf; das laufende Etikett wird danach fertig."""
        with self.lock:
            self.hold_at = -1

    def _held(self) -> bool:
        return self.hold_at >= 0 and len(self.printed) >= self.hold_at

    def power_cycle(self) -> None:
        """Aus- und einschalten (ohne Fehler): Puffer, RAM-Dateien, Verbindung weg."""
        self._clear(Fault(after_labels=0, kind="none", power_cycle=True))

    # --- Netzwerk --------------------------------------------------------------------------

    def press_pause_button(self) -> None:
        """Pause-Taste am Drucker: hebt eine Pause auf (wie ~PS, aber ohne Befehl)."""
        with self.lock:
            self.button_presses += 1
            self.paused = False

    def _accept_loop(self) -> None:
        while not self._stop.is_set():
            try:
                conn, _ = self._server.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            now = time.monotonic()
            if now < self.offline_until or now < self._down_until:
                conn.close()   # Drucker (noch) aus
                continue
            with self.lock:
                self.connections += 1
                old = self._client
                self._client = conn
            if old is not None:
                try:
                    old.close()
                except OSError:
                    pass
            threading.Thread(target=self._client_loop, args=(conn,), daemon=True).start()

    def _client_loop(self, conn: socket.socket) -> None:
        conn.settimeout(0.05)
        buffer = bytearray()
        while not self._stop.is_set():
            try:
                if self.read_throttle:
                    time.sleep(0.005)
                data = conn.recv(self.read_throttle or 65536)
            except socket.timeout:
                continue
            except OSError:
                return
            if not data:
                return
            with self.lock:
                if self._client is not conn:
                    return
                self.received.extend(data)
            buffer.extend(data)
            self._parse(buffer, conn)

    def _send(self, conn: socket.socket, data: bytes) -> None:
        try:
            conn.sendall(data)
        except OSError:
            pass

    # --- Befehle ---------------------------------------------------------------------------

    def _parse(self, buffer: bytearray, conn: socket.socket) -> None:
        """Verarbeitet vollständige Befehle/Formate am Anfang des Puffers."""
        if self.lose_format:
            marker = (self.format_prefix + "FD" + self.lose_format + self.format_prefix + "FS").encode("latin-1")
            if marker in buffer:
                self.lose_format = ""
                buffer.clear()
                threading.Thread(target=self.drop_connection, kwargs={"down": self.lose_down}, daemon=True).start()
                return
        while buffer:
            fp = self.format_prefix.encode()
            cp = self.control_prefix.encode()
            head = bytes(buffer[:1])
            if head == cp:
                if len(buffer) < 3:
                    return
                name = buffer[1:3].decode("latin-1").upper()
                if name in ("CC", "CT", "CD"):
                    if len(buffer) < 4:
                        return
                    self._prefix_change(name, chr(buffer[3]))
                    del buffer[:4]
                    continue
                if name == "DG":
                    d = re.escape(self.delimiter)
                    m = re.match(rb"([A-Za-z]:)?([^" + d.encode() + rb"]+)" + d.encode() + rb"(\d+)" + d.encode()
                                 + rb"(\d+)" + d.encode(), bytes(buffer[3:]))
                    if m is None:
                        if len(buffer) < 64:
                            return
                        del buffer[:3]
                        continue
                    total = int(m.group(3))
                    end = 3 + m.end() + 2 * total
                    if len(buffer) < end:
                        return
                    path = ((m.group(1) or b"R:") + m.group(2)).decode("latin-1").upper()
                    del buffer[:end]
                    with self.lock:
                        self.events.append((time.monotonic(), "DG"))
                        self.control_commands.append("DG")
                        self.files[path] = total
                    continue
                del buffer[:3]
                self._control(name, conn)
                continue
            if head == fp:
                if len(buffer) < 3:
                    return
                name = buffer[1:3].decode("latin-1").upper()
                if name in ("CC", "CT", "CD"):
                    if len(buffer) < 4:
                        return
                    self._prefix_change(name, chr(buffer[3]))
                    del buffer[:4]
                    continue
                if name == "XA":
                    end = self._find_format_end(buffer)
                    if end < 0:
                        # Steuerbefehle wirken auch mitten in einem unvollständigen Format sofort.
                        ja = buffer.find(cp + b"JA")
                        if ja >= 0:
                            del buffer[:ja + 3]
                            self._control("JA", conn)
                            continue
                        return
                    text = bytes(buffer[:end]).decode("latin-1")
                    del buffer[:end]
                    self._format(text)
                    continue
                del buffer[:3]
                continue
            del buffer[:1]

    def _find_format_end(self, buffer: bytearray) -> int:
        marker = (self.format_prefix + "XZ").encode()
        upper = bytes(buffer).upper()
        index = upper.find(marker.upper(), 3)
        return -1 if index < 0 else index + 3

    def _prefix_change(self, name: str, value: str) -> None:
        with self.lock:
            if name == "CC":
                self.format_prefix = value
            elif name == "CT":
                self.control_prefix = value
            else:
                self.delimiter = value

    def _control(self, name: str, conn: socket.socket) -> None:
        late: Optional[tuple] = None
        with self.lock:
            self.control_commands.append(name)
            self.events.append((time.monotonic(), name))
            if name == "HS":
                self.status_queries += 1
                self.label_queries += 1
                self.last_query_at = time.monotonic()
                self.query_times.append(self.last_query_at)
                if self._held() and self.batch is not None:
                    self.held_status_queries += 1
                if self.answer_status:
                    if self._late_armed is None:
                        self._send(conn, self._host_status())
                    else:
                        late, self._late_armed = self._late_armed, None
                        self._late_holding = True
            elif name == "JA":
                # Löscht auch noch nicht bearbeitete Formate davor (z. B. ein ^XA^JZY^XZ).
                self.cancels += 1
                self.queue.clear()
                self.pending.clear()
                self.batch = None
            elif name == "PS":
                self.resumes += 1
                self.paused = False
            elif name == "PP":
                self.paused = True
        if late is not None:
            # Verspätete Antwort: Der Drucker liest währenddessen nichts weiter (wie ein Rückkanal, der
            # hängt), druckt aber weiter; geantwortet wird, sobald das Format zu drucken beginnt.
            target, limit = late
            deadline = time.monotonic() + limit
            while time.monotonic() < deadline and not self._stop.is_set():
                with self.lock:
                    batch = self.batch
                    if batch is not None and batch.label == target and time.monotonic() >= batch.ready_at:
                        break
                time.sleep(0.001)
            reply = self._host_status()
            with self.lock:
                self._late_holding = False
                fields = reply.split(ETX)
                self.late_snapshots.append((int(fields[0].split(b",")[4]), int(fields[1].split(b",")[8])))
            self._send(conn, reply)

    def _host_status(self) -> bytes:
        with self.lock:
            now = time.monotonic()
            # count_lag: noch nicht verbucht; prepares_waiting: schon aus dem Puffer genommen
            counted = [b for b in self.queue if now >= b.counted_at and not (self.batch is not None and b.prepared)]
            formats = len(counted) + len(self.pending)
            if not self.counts_waiting and self.batch is not None:
                formats -= len(counted)      # wartende schon in Vorbereitung, nicht gezählt
            remaining = self.batch.remaining if self.batch else 0
            if self.batch is not None and time.monotonic() < self.batch.ready_at:
                remaining = 0                 # wird noch vorbereitet
            line1 = "030,%d,%d,0609,%03d,0,0,0,000,0,0,0" % (self.paper_out, self.paused, formats)
            line2 = "000,0,%d,%d,%d,2,6,0,%08d,1,000" % (self.head_open, self.ribbon_out, self.thermal_transfer,
                                                         remaining)
            line3 = "1234,0"
        return b"".join(STX + line.encode() + ETX + b"\r\n" for line in (line1, line2, line3))

    def _format(self, text: str) -> None:
        fp = re.escape(self.format_prefix)
        d = re.escape(self.delimiter)
        with self.lock:
            self.formats_received.append(text)
            label = re.search(fp + r"FD(.*?)" + fp + "FS", text, re.DOTALL)
            prints = label is not None or re.search(fp + "GF", text, re.IGNORECASE) is not None
            if not prints:
                # Einstellungen, ^HW, ^ID: erst nach der Bearbeitungszeit (bis dahin im Puffer).
                self.pending.append((time.monotonic() + self.process_delay, text, self.format_prefix))
                return
            jz = re.search(fp + r"JZ([YN])", text, re.IGNORECASE)
            if jz:
                self.reprint = jz.group(1).upper() == "Y"
            quantity = 1
            pause_every = 0
            pq = re.search(fp + r"PQ(\d+)(?:" + d + r"(\d*)(?:" + d + r"(\d*)(?:" + d + r"([YNyn]?))?)?)?"
                           + r"(?=" + fp + r"|\s|$)", text)
            if pq:
                quantity = max(1, int(pq.group(1)))
                if pq.group(2) and (pq.group(4) or "N").upper() != "Y":
                    pause_every = int(pq.group(2))
            name = label.group(1) if label else "graphic"
            if name in self.late_status:
                self._late_armed = (name, self.late_status.pop(name))
            lag = self.count_lag_for.pop(name, self.count_lag)
            self.queue.append(Batch(name, quantity, pause_every, counted_at=time.monotonic() + lag))
            outstanding = len(self.queue) + (1 if self.batch else 0)
            self.max_outstanding = max(self.max_outstanding, outstanding)
            if self.batch is not None:
                self.max_waiting = max(self.max_waiting, len(self.queue))

    # --- Druckwerk --------------------------------------------------------------------------

    def _blocked(self) -> bool:
        return self.paper_out or self.ribbon_out or self.head_open or self.paused

    def _process_pending(self) -> None:
        """Fällige nicht druckende Formate bearbeiten (nicht bei Fehler oder Pause)."""
        with self.lock:
            while self.pending and not self._blocked() and self.pending[0][0] <= time.monotonic():
                _, text, fp_char = self.pending.pop(0)
                fp = re.escape(fp_char)
                jz = re.search(fp + r"JZ([YN])", text, re.IGNORECASE)
                if jz:
                    self.reprint = jz.group(1).upper() == "Y"
                hw = re.search(fp + r"HW([^" + fp + r"]*)", text, re.IGNORECASE)
                if hw:
                    self.directory_queries += 1
                    if self.answer_directory and self._client is not None:
                        self._send(self._client, self._directory(hw.group(1).strip().upper()))
                ident = re.search(fp + r"ID([^" + fp + r"]*)", text, re.IGNORECASE)
                if ident:
                    self.files.pop(ident.group(1).strip().upper(), None)

    def _directory(self, pattern: str) -> bytes:
        drive = pattern[:2] if len(pattern) >= 2 and pattern[1] == ":" else "R:"
        lines = ["", "- DIR " + pattern]
        for path, size in sorted(self.files.items()):
            if path.startswith(drive) and (pattern.endswith("*.*") or path == pattern):
                lines.append("*%-16s %8d" % (path, size))
        lines += ["", "-     794292 bytes free %sRAM" % drive, ""]
        return STX + "\r\n".join(lines).encode("latin-1") + ETX + b"\r\n"

    def _engine_loop(self) -> None:
        while not self._stop.is_set():
            self._process_pending()
            with self.lock:
                if (self.batch is None and self.queue and not self._blocked() and not self.pending
                        and time.monotonic() >= self.queue[0].counted_at):
                    self.batch = self.queue.pop(0)
                    self.batch.ready_at = time.monotonic() + self.render_time
                    if self.render_hold and self.batch.label == self.render_hold:
                        self.batch.ready_at = float("inf")   # Testhalt: bis zum Neustart in Vorbereitung
                batch = self.batch
                blocked = self._blocked()
            if batch is None or blocked:
                time.sleep(0.005)
                continue
            if time.monotonic() < batch.ready_at:
                time.sleep(max(0.0, min(batch.ready_at - time.monotonic(), 0.005)))
                continue
            # Ein Etikett drucken (Fehler kann mitten im Etikett eintreten). min_queries zählt die Abfragen ab
            # dem Zeitpunkt, ab dem ~HS es druckend meldet – nicht erst, wenn dieser Thread (evtl. verspätet)
            # aufwacht: beim ersten Etikett eines Formats ab ready_at, danach ab dem Ende des vorigen, nach
            # einem behobenen Fehler ab jetzt.
            with self.lock:
                now = time.monotonic()
                if batch.label_end is not None:
                    since = batch.label_end
                else:
                    since = now if batch.begun else min(batch.ready_at, now)
                batch.begun = True
                batch.label_end = None
                self.label_queries = sum(1 for at in self.query_times if at >= since)
            fault = self._due_fault()
            if fault is not None:
                time.sleep(self.print_time / 2)
                self._trigger(fault, batch)
                continue
            time.sleep(self.print_time)
            if self.min_queries:
                # Testhilfe: erst fertig, wenn das Backend das Etikett druckend sehen konnte (siehe oben).
                deadline = time.monotonic() + self.min_queries_limit
                while time.monotonic() < deadline and not self._stop.is_set():
                    with self.lock:
                        if self.batch is not batch or self._blocked():
                            break
                        # Ein wartendes Format: erst, wenn eine Abfrage es gezählt sehen konnte (nicht
                        # während einer verspäteten Antwort – deren Abfrage ist schon da).
                        seen = (not self.queue or self._late_holding
                                or self.last_query_at >= self.queue[0].counted_at)
                        if self.label_queries >= self.min_queries and seen:
                            break
                    time.sleep(0.001)
            with self.lock:
                if self.batch is not batch or self._blocked():
                    continue   # abgebrochen (~JA) oder Fehler
                if self._held():
                    continue   # Testhalt: das Etikett bleibt in Arbeit
                self.printed.append(batch.label)
                batch.remaining -= 1
                batch.done += 1
                batch.label_end = time.monotonic()
                if self.prepares_waiting and batch.remaining > 0:
                    for waiting in self.queue:
                        waiting.prepared = waiting.prepared or batch.label_end >= waiting.counted_at
                if batch.remaining <= 0:
                    self.batch = None
                    if not self.queue:
                        # Puffer leer nach dem letzten Etikett des Formats: Auftragsende für den Drucker –
                        # Vorschub an die Abreißkante (vor dem nächsten Etikett Rückzug).
                        self.tear_off_advances += 1
                        self.advance_after.append(len(self.printed))
                if batch.pause_every > 0 and (batch.done % batch.pause_every == 0 or batch.remaining <= 0):
                    # ^PQ…,p,0,N: gewollte Pause nach je p Etiketten (Handbuch) und am Ende der
                    # Formatmenge (beobachtet am ZD421, nicht dokumentiert).
                    self.paused = True
                    self.programmed_pauses.append(len(self.printed))
                # Rolle endet genau nach diesem Etikett: Fehler im selben Schritt (~HS sieht nie
                # „fertig“ ohne den Fehler).
                end_fault = self._due_fault(at_end=True)
                if end_fault is not None:
                    self._trigger(end_fault, None)

    def _due_fault(self, at_end: bool = False) -> Optional[Fault]:
        with self.lock:
            for fault in self.faults:
                if not fault.triggered and fault.at_end == at_end and len(self.printed) >= fault.after_labels:
                    fault.triggered = True
                    return fault
        return None

    def _trigger(self, fault: Fault, batch: Optional[Batch]) -> None:
        with self.lock:
            fault.printed_before = list(self.printed)
            if fault.kind in ("paper", "media"):
                self.paper_out = True
            elif fault.kind == "ribbon":
                self.ribbon_out = True
            elif fault.kind == "head":
                self.head_open = True
            elif fault.kind == "pause":
                self.paused = True
            interrupted = fault.kind != "pause" and batch is not None
            if interrupted and not self.reprint:
                # ^JZN: das unterbrochene Etikett ist verloren.
                self.lost.append(batch.label)
                batch.remaining -= 1
                if batch.remaining <= 0 and self.batch is batch:
                    self.batch = None
        threading.Timer(fault.clear_after, self._clear, args=(fault,)).start()

    def _clear(self, fault: Fault) -> None:
        with self.lock:
            if fault.power_cycle:
                self.power_cycles += 1
                self.hold_at = -1
                self.render_hold = ""
                self.queue.clear()
                self.pending.clear()
                self.files = {k: v for k, v in self.files.items() if not k.startswith("R:")}
                self.batch = None
                self.reprint = self.reprint_default
                self.format_prefix, self.control_prefix, self.delimiter = self._prefixes0
                self._down_until = time.monotonic() + self.power_cycle_downtime
                client, self._client = self._client, None
                if client is not None:
                    try:
                        client.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass
                    client.close()
            self.paper_out = self.ribbon_out = self.head_open = self.paused = False
            if self.pause_after_fault and fault.kind != "pause" and not fault.power_cycle:
                self.paused = True
