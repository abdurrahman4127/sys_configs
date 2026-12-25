#!/usr/bin/env python3
"""TEMP prototype: wrap fish in a pty and prefix command-output lines
with a dim '┃ '. Uses OSC 133 marks from the temp fish prompt to tell
prompt/input apart from output. Alternate-screen programs pass through.
Usage (in a terminal):  python3 prefix-proxy.py
"""
import ctypes
import fcntl
import os
import pty
import select
import signal
import struct
import sys
import termios
import tty

DIM_RGB = {
    b"blue": (95, 135, 175), b"magenta": (138, 90, 127), b"yellow": (154, 138, 79),
    b"green": (79, 138, 90), b"red": (166, 90, 90), b"cyan": (95, 175, 175),
    b"white": (128, 128, 128),
}
DEFAULT_RGB = (128, 128, 128)


def set_winsize(fd, rows, cols):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))


class Proxy:
    def __init__(self, on_alt_change=None):
        self.on_alt_change = on_alt_change
        self.state = "prompt"       # prompt | input | output | alt
        self.prev_state = "prompt"
        self.buf = b""
        # output-line tracking:
        self.line_started = False   # prefix+content emitted for this line
        self.pending = b""          # leading ANSI/OSC held until 1st printable
        self.cr_pending = False     # saw \r after content; awaiting next token
        self.rewrite_line = False   # current line entered via cursor-up/down rewrite
        self.bar_rgb = DEFAULT_RGB  # dim shade of current prompt's bar colour
        self.head = b""             # held line-start bytes awaiting finishing check
        self.head_done = False      # line-start decision already made for this line
        self.head_escapes = []      # (pos, raw) escapes seen while head is held

    # paccache ends with "==> finished: ..."; render it as a green tick.
    _FINISHED_PREFIX = b"==> finished"
    _FINISHED_TICK = b"\x1b[1;32m[\xe2\x9c\x93]\x1b[m\x1b[1m finished"

    def _prefix(self):
        r, g, b = self.bar_rgb
        return b"\x1b[38;2;%d;%d;%dm\xe2\x94\x82\x1b[0m " % (r, g, b)

    def _flush_head(self):
        """Emit held line-start bytes as ordinary line content, replaying
        any escapes recorded mid-head at their original positions."""
        if not self.head:
            return b""
        out = self._prefix() + self.pending
        pos = 0
        for p, raw in self.head_escapes:
            out += self.head[pos:p] + raw
            pos = p
        out += self.head[pos:]
        self.head = b""
        self.head_escapes = []
        self.head_done = True
        self.pending = b""
        self.line_started = True
        self.rewrite_line = False
        return out

    @staticmethod
    def _step_state(head):
        """Classify a held line start as a partial/complete `(N/M)`
        step counter, or a mismatch."""
        if not head.startswith(b"("):
            return "mismatch"
        body = head[1:]
        i = 0
        while i < len(body) and body[i:i + 1].isdigit():
            i += 1
        if i == 0:
            return "partial" if not body else "mismatch"
        if i == len(body):
            return "partial"
        if body[i:i + 1] != b"/":
            return "mismatch"
        j = i + 1
        k = j
        while k < len(body) and body[k:k + 1].isdigit():
            k += 1
        if k == j:
            return "partial" if k == len(body) else "mismatch"
        if k == len(body):
            return "partial"
        if body[k:k + 1] != b")":
            return "mismatch"
        return "complete" if k + 1 == len(body) else "mismatch"

    def _emit_step(self):
        """Emit a completed `(N/M)` as a blue/bold `[N/M]`, preserving
        any escapes that appeared inside the held step bytes."""
        head = self.head
        escapes = {}
        for p, raw in self.head_escapes:
            escapes.setdefault(p, []).append(raw)
        out = self._prefix() + self.pending
        out += b"".join(escapes.get(0, ()))
        out += b"\x1b[1;34m["
        for idx in range(1, len(head) - 1):
            out += b"".join(escapes.get(idx, ()))
            out += head[idx:idx + 1]
        out += b"".join(escapes.get(len(head) - 1, ()))
        out += b"]\x1b[0m"
        out += b"".join(escapes.get(len(head), ()))
        self.head = b""
        self.head_escapes = []
        self.head_done = True
        self.pending = b""
        self.line_started = True
        self.rewrite_line = False
        return out

    def _reset_line_start(self):
        self.line_started = False
        self.head = b""
        self.head_escapes = []
        self.head_done = False
        self.pending = b""

    def _feed_head(self, ch):
        """Hold the first bytes of a line to render `==> finished` as a
        green tick and `(N/M)` step counters as `[N/M]`; flush verbatim
        on mismatch."""
        self.head += ch
        if self._FINISHED_PREFIX.startswith(self.head):
            if self.head != self._FINISHED_PREFIX:
                return b""
            self.head = b""
            self.head_escapes = []
            self.head_done = True
            self.pending = b""
            self.line_started = True
            self.rewrite_line = False
            return self._prefix() + self._FINISHED_TICK
        step = self._step_state(self.head)
        if step == "partial":
            return b""
        if step == "complete":
            return self._emit_step()
        head, self.head = self.head, b""
        escapes, self.head_escapes = self.head_escapes, []
        self.head_done = True
        self.line_started = True
        self.rewrite_line = False
        if head[:1] == b" ":
            # first-space drop, as in the normal line-start path
            out = self._prefix() + self.pending + head[1:]
        else:
            out = self._prefix() + self.pending
            pos = 0
            for p, raw in escapes:
                out += head[pos:p] + raw
                pos = p
            out += head[pos:]
        self.pending = b""
        return out

    # -- tokeniser ------------------------------------------------------
    def _parse_escape(self, buf, i):
        """Return ((kind, payload), consumed) or (None, 0) if incomplete."""
        n = len(buf)
        if i + 1 >= n:
            return None, 0
        c = buf[i + 1]
        if c == 0x5D:  # ']' OSC ... terminated by BEL or ESC\\
            j = i + 2
            while j < n:
                if buf[j] == 0x07:
                    payload = buf[i + 2:j]
                    if payload.startswith(b"133;"):
                        return ("osc133", payload[4:5] if len(payload) > 4 else b""), (j + 1 - i)
                    return ("osc", payload), (j + 1 - i)
                if buf[j] == 0x1B:
                    if j + 1 >= n:
                        return None, 0
                    if buf[j + 1] == 0x5C:
                        payload = buf[i + 2:j]
                        if payload.startswith(b"133;"):
                            return ("osc133", payload[4:5] if len(payload) > 4 else b""), (j + 2 - i)
                        return ("osc", payload), (j + 2 - i)
                    return ("osc", buf[i + 2:j]), (j - i)
                j += 1
            return None, 0
        if c == 0x5B:  # '[' CSI ... final byte 0x40-0x7e
            j = i + 2
            while j < n:
                if 0x40 <= buf[j] <= 0x7E:
                    return ("csi", buf[i + 2:j + 1]), (j + 1 - i)
                j += 1
            return None, 0
        return ("esc", buf[i + 1:i + 2]), 2

    # -- state transitions ---------------------------------------------
    def _on_osc133(self, code):
        if code == b"A":
            self.state = "prompt"
            self.line_started = False
            self.pending = b""
            self.cr_pending = False
            self.head = b""
            self.head_escapes = []
            self.head_done = False
        elif code == b"B":
            self.state = "input"
        elif code == b"C":
            if self.state != "alt":
                self.state = "output"
                self.line_started = False
                self.pending = b""
                self.cr_pending = False
                self.head = b""
                self.head_escapes = []
                self.head_done = False
        elif code.startswith(b"D"):
            if self.state != "alt":
                self.state = "prompt"

    def _on_alt_screen(self, payload):
        final = payload[-1:]
        params = payload.rstrip(b"hl")
        if params.startswith(b"?") and params[1:] in (b"1049", b"47", b"1047"):
            if final == b"h" and self.state != "alt":
                self.prev_state = self.state
                self.state = "alt"
                if self.on_alt_change:
                    self.on_alt_change(True)
            elif final == b"l" and self.state == "alt":
                self.state = self.prev_state
                if self.on_alt_change:
                    self.on_alt_change(False)

    # -- main feed ------------------------------------------------------
    def feed(self, data: bytes) -> bytes:
        self.buf += data
        out = b""
        buf = self.buf
        i = 0
        n = len(buf)
        while i < n:
            b = buf[i]
            if b == 0x1B:
                seq, consumed = self._parse_escape(buf, i)
                if seq is None:
                    break
                raw = buf[i:i + consumed]
                i += consumed
                kind, payload = seq
                if kind == "osc" and payload.startswith(b"999;BAR="):
                    name = payload[len(b"999;BAR="):].strip()
                    if name in DIM_RGB:
                        self.bar_rgb = DIM_RGB[name]
                    out += raw
                    continue
                if kind == "osc133":
                    if self.head:
                        out += self._flush_head()
                    if self.cr_pending and self.state == "output" and self.line_started:
                        # \r was a redraw, not CRLF: clear the old line
                        # and treat the next bytes as a fresh line start.
                        out += b"\r\x1b[K"
                        self.cr_pending = False
                        self._reset_line_start()
                    out += raw
                    self._on_osc133(payload)
                    if payload[:1] in (b"A", b"C", b"D"):
                        self.rewrite_line = False
                    continue
                if kind == "csi":
                    if self.head and payload[-1:] not in (b"t", b"n", b"c", b"m"):
                        out += self._flush_head()
                    self._on_alt_screen(payload)
                    if payload[-1:] in (b"t", b"n", b"c"):
                        # Terminal queries (e.g. CSI 14t pixel-size request used by
                        # fastfetch's chafa logo) must reach the outer terminal right
                        # away even before the line's first printable character.
                        # Holding them in `pending` makes the program time out and
                        # fall back (fastfetch -> built-in CachyOS ASCII logo).
                        out += raw
                        continue
                    if self.state == "output" and payload[-1:] in (b"F", b"E"):
                        # cursor to beginning of line up/down (e.g. pacman
                        # rewriting lines): forward the move now, then treat
                        # as a fresh line start so the next printable gets
                        # the prefix re-emitted on that line.
                        out += self.pending
                        self.pending = b""
                        self.cr_pending = False
                        out += raw
                        self.line_started = False
                        self.head_done = False
                        self.rewrite_line = True
                        continue
                if self.state == "output":
                    if self.cr_pending:
                        # redraw after \r: clear the old line and treat this
                        # sequence as part of a fresh line start (held in
                        # pending so it is replayed after the new prefix).
                        out += b"\r\x1b[K"
                        self.cr_pending = False
                        self._reset_line_start()
                    if not self.line_started:
                        if self.head:
                            # record position so a mismatch flush can
                            # replay escapes between the held bytes
                            self.head_escapes.append((len(self.head), raw))
                        else:
                            self.pending += raw
                    else:
                        out += raw
                else:
                    out += raw
                continue
            elif b == 0x0A:  # \n
                if self.state == "output":
                    if self.head:
                        out += self._flush_head()
                    empty_line = False
                    if self.cr_pending:
                        out += b"\r\n"  # CRLF line ending, no re-prefix
                        self.cr_pending = False
                    elif not self.line_started:
                        # Empty line (bare echo, trailing \n in a message,
                        # paccache's blank separator): drop it entirely
                        # instead of emitting a blank prefixed line. Keep
                        # `pending` -- its escapes carry over to the next
                        # real line so SGR state is not lost.
                        empty_line = True
                    else:
                        out += b"\r\n"
                    self.line_started = False
                    self.head_done = False
                    self.rewrite_line = False
                    if not empty_line:
                        self.pending = b""
                else:
                    out += b"\n"
                i += 1
            elif b == 0x0D:  # \r
                if self.state == "output" and self.head:
                    out += self._flush_head()
                if self.state == "output" and self.line_started:
                    self.cr_pending = True  # decide on next token
                elif self.state == "output":
                    pass  # redundant \r at line start: drop it
                else:
                    out += b"\r"
                i += 1
            else:
                if self.state == "output":
                    if self.cr_pending:
                        # redraw after \r: clear the old line, then process
                        # this byte as the first byte of the fresh line.
                        out += b"\r\x1b[K"
                        self.cr_pending = False
                        self._reset_line_start()
                    if not self.line_started:
                        if not self.head_done:
                            # Hold line-start bytes until the
                            # finished/step checks decide (see _feed_head).
                            out += self._feed_head(bytes([b]))
                        else:
                            if b == 0x20:
                                # prefix supplies the single space after the bar;
                                # drop the line's own first leading space so all
                                # lines align at bar + one space
                                out += self._prefix() + self.pending
                            else:
                                out += self._prefix() + self.pending + bytes([b])
                            self.line_started = True
                            self.rewrite_line = False
                            self.pending = b""
                    else:
                        out += bytes([b])
                else:
                    out += bytes([b])
                i += 1
        self.buf = buf[i:]
        return out


def main():
    # Name the proxy like a shell script so process-based terminal
    # detectors (e.g. fastfetch) skip it and find the real terminal.
    try:
        ctypes.CDLL(None).prctl(15, ctypes.c_char_p(b"fish-proxy.sh"), 0, 0, 0)
    except Exception:
        pass
    cols, rows = os.get_terminal_size(1)
    pid, master = pty.fork()
    if pid == 0:
        os.environ["FF_PREFIX_PROXY"] = "1"
        os.execvp("fish", ["fish", "-i"])
    # Autofit: the bar prefix ("| " glyph + space = 2 cells) is only
    # emitted in normal (non-alt-screen) mode, so give inner programs
    # cols-2 there -- full-width progress lines (e.g. pacman's, drawn
    # edge-to-edge) then fit exactly once the prefix is added, instead
    # of wrapping their last chars onto the next row and corrupting
    # cursor-up/down rewrites. Alt-screen TUIs get the full outer width.
    size_state = {"cols": cols, "rows": rows, "alt": False}

    def apply_size():
        c = size_state["cols"] if size_state["alt"] else max(1, size_state["cols"] - 2)
        set_winsize(master, size_state["rows"], c)

    def on_alt_change(is_alt):
        size_state["alt"] = is_alt
        apply_size()

    apply_size()

    old_term = termios.tcgetattr(0)
    tty.setraw(0)

    def on_winch(sig, frame):
        try:
            c, r = os.get_terminal_size(1)
            size_state["cols"], size_state["rows"] = c, r
            apply_size()
        except OSError:
            pass

    signal.signal(signal.SIGWINCH, on_winch)
    proxy = Proxy(on_alt_change)
    status = 0
    try:
        while True:
            r, _, _ = select.select([0, master], [], [])
            if 0 in r:
                data = os.read(0, 65536)
                if not data:
                    break
                os.write(master, data)
            if master in r:
                try:
                    data = os.read(master, 65536)
                except OSError:
                    break
                if not data:
                    break
                out = proxy.feed(data)
                if out:
                    os.write(1, out)
    finally:
        termios.tcsetattr(0, termios.TCSADRAIN, old_term)
        try:
            _, status = os.waitpid(pid, 0)
        except ChildProcessError:
            pass
    sys.exit(os.waitstatus_to_exitcode(status) or 0)


if __name__ == "__main__":
    main()
