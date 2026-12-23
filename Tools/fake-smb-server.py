#!/usr/bin/env python3
"""A read-only SMB 2.1 stand-in on loopback, for tests that need a NAS to misbehave.

It accepts any login and any path, speaks no encryption, and hangs up on a
client that sends any. It can call itself another dialect, still without any.
Every path outside the tree below is the same file, whose byte at offset `o` is
`(o % 1048573) & 0xff`, so a reader can check what it was given. Some names open
like the rest and then misbehave when they are read, as a file or as a folder:

    bad*      every READ or QUERY_DIRECTORY fails with IO_DEVICE_ERROR
    eof*      every READ fails with END_OF_FILE (cut short while open)
    stuck*    READs and QUERY_DIRECTORYs are never answered, other requests are
    hangup*   a READ or QUERY_DIRECTORY closes the client's connection
    short*    a READ returns 100000 bytes at most, however many were asked for
    late*     opens a second late, as if a disk had to spin up first
    missing*  does not exist
    media*    is a folder of 20 files, clip 00.mov to clip 19.mov, as large as any
              file outside the tree
    posing*   is a folder, but opens as a file for a client that wants no folder
    old*      was last written in 1964
    broken*   is described by replies that contradict their own length, one kind
              for each of `brokenname.mov`, `brokenentry/` and `brokenoffset/`

`--content NAME=FILE`, which may be given more than once, makes every file
called NAME outside the tree hold the bytes of the local FILE instead, with its
size. That is how a real media file is served. The file is read at startup.

Every share holds the same small tree (`TREE`), listed in a scrambled order:

    /         folder, empty, large and root.mov
    folder/   files and folders with their own sizes and times, names in composed
              and decomposed Unicode and with an emoji, and link.mov, a symlink:
              opening it fails with STOPPED_ON_SYMLINK unless the client asks for
              the link itself
    empty/    nothing but . and ..
    large/    2000 files, four replies' worth: none is over 64 KiB

A share named missing* does not exist and one named denied* refuses access.
Asking IPC$ for the shares gives `SHARES`: visible, hidden, a pipe, a
printer and one of an unknown type.

Nothing leaves loopback. The server answers on 127.0.0.1 only, and [::1] on the
same port swallows connection attempts, so "localhost" is a server whose first
address is dead.

    Tools/fake-smb-server.py --port 24450 --control 24451 --max-read 1048576

The package's tests start one for themselves, with free ports and
`--exit-with-parent`. Once it listens, the server prints `ready PORT CONTROL`.

The control port takes one command per line and answers each with one line:

    counts    requests seen since the last reset, as JSON. MESSAGES counts what
              arrived together (a compound) once
    reset     clear the counts
    mute      from now on read requests and never answer (a hung server)
    unmute    answer again (requests swallowed meanwhile stay unanswered)
    hold      pause READ and QUERY_DIRECTORY responses until release (5 s at
              most), still count the requests
    release   resume paused responses
    expire    forget every open file: later READs on them get FILE_CLOSED
    expire X  the same for the files named X only
    replace NAME SIZE LETTER DATE
              every file called NAME outside the tree is another one from now on,
              as if it had been renamed over: SIZE bytes, each of them LETTER,
              last written at DATE, such as 2024-05-01T10:00:00 in UTC, or never
              for `-`. What is open goes on as the file it was, until `expire` or
              `drop` makes the client open it again. NAME may contain spaces
    logout    forget every login: later requests get USER_SESSION_DELETED
    deny      refuse logins with LOGON_FAILURE
    allow     accept them again
    dialect N answer negotiations with dialect N, 528 (2.1) at first. 785 is
              3.1.1, which names no cipher
    rtt N     change the added round trip to N ms
    rate N    change the link rate to N MB/s (0: unlimited)
    drop      close every client connection
    cut       the same with a TCP reset: nothing more can be written to them
    clients   number of client connections currently open
    opened    names in the CREATEs since the last reset, in order, as JSON
    share     share access mask of the last CREATE
    maxread   the largest READ the server accepts
"""
import argparse
import collections
import datetime
import json
import os
import queue
import socket
import struct
import threading
import time
import types
import uuid
import zlib

PERIOD = 1048573
# How far behind its schedule the link may be and still make it up, in seconds.
CATCH_UP = 0.05
NAMES = {0: "NEGOTIATE", 1: "SESSION_SETUP", 2: "LOGOFF", 3: "TREE_CONNECT", 4: "TREE_DISCONNECT",
         5: "CREATE", 6: "CLOSE", 8: "READ", 11: "IOCTL", 13: "ECHO", 14: "QUERY_DIRECTORY", 16: "QUERY_INFO"}
END_OF_FILE, FILE_CLOSED, NOT_SUPPORTED = 0xC0000011, 0xC0000128, 0xC00000BB
IO_DEVICE_ERROR, LOGON_FAILURE, SESSION_DELETED = 0xC0000185, 0xC000006D, 0xC0000203
IS_A_DIRECTORY = 0xC00000BA
BAD_NETWORK_NAME, ACCESS_DENIED, NAME_NOT_FOUND = 0xC00000CC, 0xC0000022, 0xC0000034
NOT_A_DIRECTORY, STOPPED_ON_SYMLINK, NO_MORE_FILES = 0xC0000103, 0x8000002D, 0x80000006
ERROR = struct.pack("<HHIB", 9, 0, 0, 0)
RELATED = b"\xff" * 16
DIRECTORY, ARCHIVE, NORMAL, REPARSE_POINT = 0x10, 0x20, 0x80, 0x400  # file attributes
DIRECTORY_FILE, NON_DIRECTORY_FILE, OPEN_REPARSE_POINT = 0x1, 0x40, 0x200000  # create options
SYMLINK_TAG = 0xA000000C
PIPE_TRANSCEIVE = 0x11C017
NDR32 = uuid.UUID("8a885d04-1ceb-11c9-9fe8-08002b104860").bytes_le + struct.pack("<I", 2)

Node = collections.namedtuple("Node", "attributes size times")  # created, accessed, written, changed


def node(written, size=0, attributes=ARCHIVE):
    """Written at `written` (UTC). The other three times are that plus or minus a fixed distance."""
    since = datetime.datetime.fromisoformat(written) - datetime.datetime(1601, 1, 1)
    ticks = since // datetime.timedelta(microseconds=1) * 10
    return Node(attributes, size, (ticks - 864_005_000_000, ticks + 72_000_000_000, ticks, ticks + 36_000_000_000))


TREE = {
    "": node("2024-01-01T00:00:00", 0, DIRECTORY),
    "root.mov": node("2024-01-02T03:04:05.678901", 4096),
    "large": node("2024-01-03T00:00:00", 0, DIRECTORY),
    "folder": node("2024-02-29T12:30:15.250000", 0, DIRECTORY),
    "empty": node("2024-01-04T00:00:00", 0, DIRECTORY),
    "folder\\clip 10.mov": node("2024-03-10T10:10:10.101010", 1_010),
    "folder\\Sub B": node("2024-03-02T00:00:02", 0, DIRECTORY),
    "folder\\\U0001F3AC take.mov": node("2024-03-03T03:03:03.030303", 303),
    "folder\\link.mov": node("2024-03-04T04:04:04.040404", 8, REPARSE_POINT | ARCHIVE),
    "folder\\zero.mov": node("1999-12-31T23:59:59.999999", 0),
    "folder\\clip 9.mov": node("2024-03-09T09:09:09.090909", (5 << 30) + 9),
    "folder\\sub a": node("2024-03-01T00:00:01", 0, DIRECTORY),
    "folder\\Caf\u00e9.mov": node("2024-03-05T05:05:05.050505", 505),
    "folder\\Cafe\u0301 2.mov": node("2024-03-06T06:06:06.060606", 606),
}
for number in range(2000):
    # 7 is coprime to 2000, so this visits every number once, out of order.
    TREE[f"large\\clip {number * 7 % 2000:04}.mov"] = node("2024-04-01T00:00:00", number * 7 % 2000)
OLD = node("1964-07-08T00:00:00.707071", 707)
CHILDREN = collections.defaultdict(list)
for path in filter(None, TREE):
    CHILDREN[path.rpartition("\\")[0]].append(path)

# name, type, remark. Bit 31 of the type marks an administrative share.
SHARES = [("Movies 10", 0, "Films"), ("IPC$", 0x80000003, "Remote IPC"), ("Printer", 1, ""),
          ("Pr\u00f6jekte", 0, "Gr\u00f6\u00dfer"), ("C$", 0x80000000, "Default share"), ("Movies 9", 0, ""),
          ("home$", 0, ""), ("backstage", 0x80000000, "No dollar, still administrative"), ("archive", 0, ""),
          ("Gadget", 7, "Of no known type")]


def listing(folder, size):
    """A folder's FileIdFullDirectoryInformation entries, each without its leading offset.
    `size` is that of the files in a media* folder."""
    entries = [(".", folder), ("..", folder.rpartition("\\")[0])]
    entries += [(path.rpartition("\\")[2], path) for path in CHILDREN[folder]]
    entries = [(name, path, TREE.get(path, TREE["empty"])) for name, path in entries]
    if folder not in TREE and folder.rpartition("\\")[2].startswith("media"):
        entries += [(f"clip {number:02}.mov", f"{folder}\\clip {number:02}.mov", Node(NORMAL, size, (0,) * 4))
                    for number in range(20)]
    for name, path, entry in entries:
        encoded = name.encode("utf-16le")
        tag = SYMLINK_TAG if entry.attributes & REPARSE_POINT else 0
        yield struct.pack("<I4QQQIIIIQ", 0, *entry.times, entry.size, entry.size, entry.attributes,
                          len(encoded), tag, 0, zlib.crc32(path.encode()) + 1) + encoded


def symlink_error(target):
    """The body that tells a client where the symlink it ran into points."""
    text = target.encode("utf-16le")
    data = struct.pack("<IIHHHHHHI", 0x4C4D5953, SYMLINK_TAG, 12 + 2 * len(text), 0,
                       0, len(text), len(text), len(text), 1) + 2 * text
    return struct.pack("<HHII", 9, 0, 4 + len(data), len(data)) + data


def rpc(request):
    """srvsvc's answer to one DCE/RPC request: the bind, and NetrShareEnum at level 1."""
    kind, call = request[2], request[12:16]
    if kind == 11:
        address = b"\\PIPE\\srvsvc\0"
        # Takes the first context, plain NDR. Newer transfer syntaxes are turned down.
        results = [struct.pack("<HH", 0, 0) + NDR32] + [struct.pack("<HH20x", 2, 2)] * (request[24] - 1)
        body = struct.pack("<HHIH", 4280, 4280, 1, len(address)) + address
        body += bytes(-(16 + len(body)) % 4) + struct.pack("<I", len(results)) + b"".join(results)
        kind = 12
    elif struct.unpack_from("<H", request, 22)[0] == 15:
        count = len(SHARES)
        stub = struct.pack("<IIIIII", 1, 1, 0x20000, count, 0x20004, count)
        for index, (_, kind_of_share, _) in enumerate(SHARES):
            stub += struct.pack("<III", 0x20008 + 8 * index, kind_of_share, 0x2000C + 8 * index)
        for name, _, remark in SHARES:
            for text in (name, remark):
                encoded = (text + "\0").encode("utf-16le")
                stub += struct.pack("<III", len(encoded) // 2, 0, len(encoded) // 2) + encoded
                stub += bytes(-len(stub) % 4)
        stub += struct.pack("<IIII", count, 0x30000, 0, 0)
        kind, body = 2, struct.pack("<IHBB", len(stub), 0, 0, 0) + stub
    else:
        kind, body = 3, struct.pack("<IHBBII", 0, 0, 0, 0, 0x1C010002, 0)  # fault: no such operation
    return struct.pack("<BBBBIHH", 5, 0, kind, 3, 0x10, 16 + len(body), 0) + call + body


class Server:
    def __init__(self, options):
        self.rtt, self.rate = options.rtt / 1000, options.rate * 1e6
        self.max_read, self.size = options.max_read, options.size
        self.pattern = memoryview(bytes(o & 0xFF for o in range(PERIOD)) * (self.max_read // PERIOD + 2))
        self.contents = {}  # leaf name: node and bytes of a --content file or of one put there by `replace`
        for name, path in options.content:
            with open(path, "rb") as source:
                data = source.read()
            self.contents[name] = Node(NORMAL, len(data), (0,) * 4), memoryview(data)
        self.lock = threading.Lock()
        self.counts = collections.Counter()
        self.clients = set()
        self.files = {}  # file id: name, node, content if any and, for a folder, the entries not sent yet
        self.next_file = 1
        self.link_free = 0.0
        self.opened = []
        self.share = 0
        self.muted = False
        self.denied = False
        self.dialect = 0x0210
        self.logins = 0  # counts logouts; a client is logged in while it has the current value
        self.read_gate = threading.Event()
        self.read_gate.set()

    def reserve(self, count, ready):
        """When `count` bytes, there to be sent since `ready`, have left on the shared, rate-capped link.

        The link keeps a schedule in its own time rather than the clock's: a
        sleep that overshoots does not push back what follows, so the rate holds.
        An idle link earns nothing, and a sender that fell far behind, because
        its client did not read, does not make all of it up at once."""
        if self.rate <= 0:
            return 0
        with self.lock:
            start = max(self.link_free, ready, time.perf_counter() - CATCH_UP)
            self.link_free = start + count / self.rate
            return self.link_free

    def command(self, line):
        with self.lock:
            if line == "counts":
                return json.dumps(self.counts)
            if line == "reset":
                self.counts.clear()
                self.opened.clear()
            elif line in ("mute", "unmute"):
                self.muted = line == "mute"
            elif line == "hold":
                self.read_gate.clear()
            elif line == "release":
                self.read_gate.set()
            elif line == "expire":
                self.files.clear()
            elif line.startswith("expire "):
                self.files = {key: file for key, file in self.files.items() if file.name != line[7:]}
            elif line.startswith("replace "):
                name, size, letter, written = line[8:].rsplit(" ", 3)
                times = (0,) * 4 if written == "-" else node(written).times
                self.contents[name] = Node(NORMAL, int(size), times), memoryview(letter.encode() * int(size))
            elif line == "logout":
                self.logins += 1
            elif line in ("deny", "allow"):
                self.denied = line == "deny"
            elif line.startswith("dialect "):
                self.dialect = int(line[8:])
            elif line.startswith("rtt "):
                self.rtt = float(line[4:]) / 1000
            elif line.startswith("rate "):
                self.rate = float(line[5:]) * 1e6
            elif line in ("drop", "cut"):
                for client in self.clients:
                    if line == "cut":
                        client.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                    client.shutdown(socket.SHUT_RDWR)
            elif line == "clients":
                return str(len(self.clients))
            elif line == "opened":
                return json.dumps(self.opened)
            elif line == "share":
                return str(self.share)
            elif line == "maxread":
                return str(self.max_read)
            else:
                return "unknown command"
        return "ok"

    def find(self, share, name, options):
        """(status, node, content) of the thing a CREATE names. The content is None unless it has its own."""
        leaf, content = name.rpartition("\\")[2], None
        if share == "IPC$":
            return (0, Node(NORMAL, 0, (0,) * 4), None) if name == "srvsvc" else (NAME_NOT_FOUND, None, None)
        found = TREE.get(name)
        if not found:
            if leaf.startswith("missing"):
                return NAME_NOT_FOUND, None, None
            if leaf.startswith("posing"):
                return 0, TREE["empty"], None
            if options & DIRECTORY_FILE and leaf.startswith(("bad", "stuck", "hangup", "broken", "media")):
                return 0, TREE["empty"], None
            found = OLD if leaf.startswith("old") else Node(NORMAL, self.size, (0,) * 4)
            if leaf in self.contents:
                found, content = self.contents[leaf]
        if found.attributes & REPARSE_POINT and not options & OPEN_REPARSE_POINT:
            return STOPPED_ON_SYMLINK, None, None
        if options & DIRECTORY_FILE and not found.attributes & DIRECTORY:
            return NOT_A_DIRECTORY, None, None
        if options & NON_DIRECTORY_FILE and found.attributes & DIRECTORY:
            return IS_A_DIRECTORY, None, None
        return 0, found, content

    def reply(self, command, body, state):
        """(status, fixed body) for one request, None for no answer. A READ adds
        the file offset, the data length and the bytes of a file with its own."""
        if command == 0:
            return 0, struct.pack("<HHHH16sIIIIQQHHI", 65, 1, self.dialect, 0, b"g" * 16, 4, 8 << 20,
                                  self.max_read, 8 << 20, 0, 0, 128, 0, 0)
        if command == 1:
            state["setups"] += 1
            if state["setups"] % 2:
                challenge = (b"NTLMSSP\0" + struct.pack("<IHHII", 2, 0, 0, 56, 0xA2898205) + b"\x11" * 8
                             + b"\0" * 8 + struct.pack("<HHI", 4, 4, 56) + b"\x06\x01\0\0\0\0\0\x0f" + b"\0" * 4)
                return 0xC0000016, struct.pack("<HHHH", 9, 0, 72, len(challenge)) + challenge
            if self.denied:
                return LOGON_FAILURE, ERROR
            state["login"] = self.logins
            return 0, struct.pack("<HHHH", 9, 1, 72, 0)
        if state["login"] != self.logins:
            return SESSION_DELETED, ERROR
        if command == 3:
            start, length = struct.unpack_from("<HH", body, 4)
            state["share"] = share = body[start - 64:start - 64 + length].decode("utf-16le").split("\\")[-1]
            if share.startswith("missing"):
                return BAD_NETWORK_NAME, ERROR
            if share.startswith("denied"):
                return ACCESS_DENIED, ERROR
            return 0, struct.pack("<HBBIII", 16, 2 if share == "IPC$" else 1, 0, 0, 0, 0x1F01FF)
        if command == 5:
            start, length = struct.unpack_from("<HH", body, 44)
            name = body[start - 64:start - 64 + length].decode("utf-16le")
            with self.lock:
                self.opened.append(name)
                status, found, content = self.find(state["share"], name, struct.unpack_from("<I", body, 40)[0])
            state["file"] = None
            state["delay"] = name.rpartition("\\")[2].startswith("late")
            if status:
                return status, symlink_error("root.mov") if status == STOPPED_ON_SYMLINK else ERROR
            with self.lock:
                file_id = struct.pack("<QQ", self.next_file, self.next_file)
                self.next_file += 1
                self.files[file_id] = types.SimpleNamespace(name=name, node=found, content=content, entries=None)
                self.share, = struct.unpack_from("<I", body, 32)
            state["file"] = file_id
            return 0, (struct.pack("<HBBIQQQQQQII", 89, 0, 0, 1, *found.times, found.size, found.size,
                                   found.attributes, 0) + file_id + struct.pack("<II", 0, 0))
        if command == 6:
            file_id = body[8:24]
            if file_id == RELATED and not state["file"]:
                return FILE_CLOSED, ERROR  # as macOS does; Windows repeats the CREATE's error
            with self.lock:
                self.files.pop(state["file"] if file_id == RELATED else file_id, None)
            return 0, struct.pack("<HHI", 60, 0, 0) + b"\0" * 52
        if command in (8, 11, 14, 16):
            start = {8: 16, 11: 8, 14: 8, 16: 24}[command]
            file_id = body[start:start + 16]
            if file_id == RELATED and not state["file"]:
                return FILE_CLOSED, ERROR  # as macOS does; Windows repeats the CREATE's error
            with self.lock:
                file = self.files.get(state["file"] if file_id == RELATED else file_id)
            if file is None:
                return FILE_CLOSED, ERROR
        if command == 16:
            times, size, attributes = file.node.times, file.node.size, file.node.attributes
            if body[3] == 35:  # FileAttributeTagInformation
                info = struct.pack("<II", attributes, SYMLINK_TAG if attributes & REPARSE_POINT else 0)
            else:
                name = ("\\" + file.name).encode("utf-16le")
                info = (struct.pack("<QQQQII", *times, attributes, 0)
                        + struct.pack("<QQIBBH", size, size, 1, 0, bool(attributes & DIRECTORY), 0)
                        + struct.pack("<QIIQIII", 1, 0, 0, 0, 0, 0,
                                      1 << 20 if file.name == "brokenname.mov" else len(name)) + name)
            return 0, struct.pack("<HHI", 9, 72, len(info)) + info
        if command == 11:
            control, = struct.unpack_from("<I", body, 4)
            start, length = struct.unpack_from("<II", body, 24)
            if control != PIPE_TRANSCEIVE or file.name != "srvsvc":
                return NOT_SUPPORTED, ERROR
            output = rpc(body[start - 64:start - 64 + length])
            return 0, (struct.pack("<HHI", 49, 0, control) + file_id
                       + struct.pack("<IIIIII", 112, 0, 112, len(output), 0, 0) + output)
        if command in (8, 14):
            leaf = file.name.rpartition("\\")[2]
            if leaf.startswith("bad"):
                return IO_DEVICE_ERROR, ERROR
            if leaf.startswith("stuck"):
                return None
            if leaf.startswith("hangup"):
                raise ConnectionAbortedError
        if command == 14:
            limit = min(struct.unpack_from("<I", body, 28)[0], 65536)
            if body[2] != 38:  # FileIdFullDirectoryInformation
                return NOT_SUPPORTED, ERROR
            if file.entries is None or body[3] & 0x11:  # restart or reopen
                folder = "folder" if leaf.startswith("broken") else file.name
                file.entries = collections.deque(listing(folder, self.size))
            buffer, last = bytearray(), 0
            while file.entries and (start := len(buffer) + -len(buffer) % 8) + 4 + len(file.entries[0]) <= limit:
                if buffer:
                    struct.pack_into("<I", buffer, last, start - last)
                buffer += bytes(start - len(buffer) + 4) + file.entries.popleft()
                last = start
            if not buffer:
                return NO_MORE_FILES, ERROR
            second, = struct.unpack_from("<I", buffer)
            if leaf == "brokenentry":  # the second entry's name is longer than the reply
                struct.pack_into("<I", buffer, second + 60, 1 << 20)
            elif leaf == "brokenoffset":  # the second entry leads 4 GiB on, which is back to the first
                struct.pack_into("<I", buffer, second, (1 << 32) - second)
            return 0, struct.pack("<HHI", 9, 72, len(buffer)) + buffer
        if command == 8:
            length, offset = struct.unpack_from("<IQ", body, 4)
            size = file.node.size
            if offset >= size or leaf.startswith("eof"):
                return END_OF_FILE, ERROR
            length = min(length, self.max_read, size - offset, 100_000 if leaf.startswith("short") else length)
            return 0, struct.pack("<HBBIII", 17, 80, 0, length, 0, 0), offset, length, file.content
        if command in (2, 4, 13):
            return 0, struct.pack("<HH", 4, 0)
        return NOT_SUPPORTED, ERROR

    def send_loop(self, client, replies):
        while (item := replies.get()) is not None:
            ready, head, offset, length, content, gated = item
            if gated:
                self.read_gate.wait(timeout=5)
            time.sleep(max(0, ready - time.perf_counter()))
            try:
                for start in range(0, len(head), 4096):  # a long listing trickles in on a slow link
                    self.paced_send(client, head[start:start + 4096], ready)
                sent = 0
                while sent < length:
                    count = min(65536, length - sent)
                    source, start = (self.pattern, (offset + sent) % PERIOD) if content is None \
                        else (content, offset + sent)
                    self.paced_send(client, source[start:start + count], ready)
                    sent += count
            except OSError:
                return

    def paced_send(self, client, data, ready):
        delay = self.reserve(len(data), ready) - time.perf_counter()
        if delay > 0.0002:
            time.sleep(delay)
        client.sendall(data)

    def serve(self, client):
        client.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        state = {"setups": 0, "login": None, "share": "", "file": None}
        replies, stream = queue.Queue(), client.makefile("rb")
        threading.Thread(target=self.send_loop, args=(client, replies), daemon=True).start()
        with self.lock:
            self.clients.add(client)
        try:
            while len(prefix := stream.read(4)) == 4:
                packet = stream.read(struct.unpack(">I", prefix)[0])
                ready = time.perf_counter() + self.rtt
                with self.lock:
                    self.counts["MESSAGES"] += 1
                if packet[:4] != b"\xfeSMB":  # encrypted: SMB 2.1 has to hang up
                    break
                while packet:
                    charge, = struct.unpack_from("<H", packet, 6)
                    command, credits = struct.unpack_from("<HH", packet, 12)
                    following, message = struct.unpack_from("<IQ", packet, 20)
                    with self.lock:
                        self.counts[NAMES.get(command, str(command))] += 1
                        muted = self.muted
                    answer = None if muted else self.reply(command, packet[64:following or None], state)
                    if answer:
                        status, body, *data = answer
                        offset, length, content = data or (0, 0, None)
                        header = struct.pack("<4sHHIHHIIQIIQ16s", b"\xfeSMB", 64, charge, status, command,
                                             max(charge, min(credits, 512), 1), 1, 0, message, 0xFEFF, 1, 1, b"")
                        head = struct.pack(">I", 64 + len(body) + length) + header + body
                        ready += state.pop("delay", 0)
                        replies.put((ready, head, offset, length, content, length or command == 14))
                    packet = packet[following:] if following else b""
        except OSError:
            pass
        finally:
            replies.put(None)
            stream.close()
            client.close()
            with self.lock:
                self.clients.discard(client)

    def control(self, client):
        with client, client.makefile("rw") as stream:
            for line in stream:
                stream.write(self.command(line.strip()) + "\n")
                stream.flush()


def loopback(port):
    """A listener on 127.0.0.1. Port 0 picks a free one."""
    return socket.create_server(("127.0.0.1", port), backlog=64)


def serve_forever(listener, handler):
    while True:
        client, _ = listener.accept()
        threading.Thread(target=handler, args=(client,), daemon=True).start()


def dead_address(port):
    """Listen on [::1] with a backlog that is already full: SYNs go unanswered."""
    listener = socket.socket(socket.AF_INET6)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("::1", port))
    listener.listen(1)
    held = [listener]
    while True:
        client = socket.socket(socket.AF_INET6)
        client.settimeout(0.5)
        held.append(client)
        try:
            client.connect(("::1", port))
        except OSError:
            return held


def bind(port):
    """The SMB listener and the dead address beside it, on one port number."""
    if port:
        return loopback(port), dead_address(port)
    for _ in range(20):
        listener = loopback(0)
        try:
            return listener, dead_address(listener.getsockname()[1])
        except OSError:  # someone else has that port on [::1]
            listener.close()
    raise OSError("no port is free on both 127.0.0.1 and [::1]")


def exit_with_parent():
    """Ends the process when stdin closes or the parent dies, so that a test run
    that crashed leaves no server behind."""
    parent = os.getppid()

    def watch_stdin():
        while os.read(0, 4096):
            pass
        os._exit(0)

    def watch_parent():
        while os.getppid() == parent:
            time.sleep(1)
        os._exit(0)

    for watch in (watch_stdin, watch_parent):
        threading.Thread(target=watch, daemon=True).start()


def named_file(argument):
    name, separator, path = argument.partition("=")
    if not (name and separator and path):
        raise argparse.ArgumentTypeError("expected NAME=FILE")
    return name, path


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--port", type=int, required=True, help="SMB port (0: any free one)")
    parser.add_argument("--control", type=int, required=True, help="control port (0: any free one)")
    parser.add_argument("--rtt", type=float, default=0, help="added round trip, ms")
    parser.add_argument("--rate", type=float, default=0, help="link rate shared by all clients, MB/s (0: unlimited)")
    parser.add_argument("--max-read", type=int, default=8 << 20)
    parser.add_argument("--size", type=int, default=12 << 30)
    parser.add_argument("--content", action="append", default=[], metavar="NAME=FILE", type=named_file,
                        help="serve the bytes of FILE for files called NAME")
    parser.add_argument("--exit-with-parent", action="store_true",
                        help="exit when stdin closes or the parent process dies")
    options = parser.parse_args()
    if options.exit_with_parent:
        exit_with_parent()
    server = Server(options)
    listener, held = bind(options.port)  # noqa: F841 - held open for the process lifetime
    control = loopback(options.control)
    threading.Thread(target=serve_forever, args=(control, server.control), daemon=True).start()
    print("ready", listener.getsockname()[1], control.getsockname()[1], flush=True)
    serve_forever(listener, server.serve)


if __name__ == "__main__":
    main()
