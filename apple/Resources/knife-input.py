#!/usr/bin/env python3
"""Terminal prompt input with bracketed paste, multi-line editing, and history.

Replaces bash `read` in knife-debate.sh so pasting multi-line text (plans, code,
stack traces) lands in ONE prompt instead of firing one agent turn per newline.

Usage:
    knife-input.py --prompt "‹claude codex› " --out /path/to/prompt.txt [--history /path/to/history.json] [--single-line]

Exit codes:
    0   submitted text written to --out
    1   EOF (Ctrl-D on empty line, or stdin closed)
    130 interrupted (Ctrl-C on empty line)
"""
import argparse
import json
import os
import select
import signal
import sys
import termios


PASTE_START = b"\x1b[200~"
PASTE_END = b"\x1b[201~"


def load_history(path):
    if not path or not os.path.exists(path):
        return []
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, list):
            return [str(x) for x in data if isinstance(x, str)][-200:]
    except Exception:
        pass
    return []


def save_history(path, items):
    if not path:
        return
    try:
        parent = os.path.dirname(path)
        if parent:
            os.makedirs(parent, exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            json.dump(items[-200:], f)
    except Exception:
        pass


def write_out(path, text):
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


def read_non_tty(prompt, out_path):
    # Read unbuffered 1 byte at a time so subsequent invocations on the same pipe
    # still see the remaining lines instead of losing them to Python's stdio buffer.
    if sys.stdout.isatty():
        sys.stdout.write(prompt)
        sys.stdout.flush()
    fd = sys.stdin.fileno()
    buf = bytearray()
    while True:
        chunk = os.read(fd, 1)
        if not chunk:
            break
        if chunk == b"\n":
            break
        buf.extend(chunk)
    if not buf and not chunk:
        return 1
    write_out(out_path, buf.decode("utf-8", errors="replace").rstrip("\r"))
    return 0


class RawReader:
    def __init__(self, fd):
        self.fd = fd
        self.buf = bytearray()

    def _fill(self, timeout=None):
        if timeout is not None:
            r, _, _ = select.select([self.fd], [], [], timeout)
            if not r:
                return False
        try:
            chunk = os.read(self.fd, 4096)
        except InterruptedError:
            return False
        if not chunk:
            return False
        self.buf.extend(chunk)
        return True

    def read_byte(self, timeout=None):
        if not self.buf:
            if not self._fill(timeout):
                return None
        b = self.buf[0]
        del self.buf[0]
        return b

    def peek_has(self, timeout=0.02):
        if self.buf:
            return True
        return self._fill(timeout)

    def read_until(self, marker):
        out = bytearray()
        mlen = len(marker)
        while True:
            idx = self.buf.find(marker)
            if idx != -1:
                out.extend(self.buf[:idx])
                del self.buf[: idx + mlen]
                return bytes(out)
            # Keep last mlen-1 bytes in case marker spans chunks
            if len(self.buf) >= mlen:
                keep = mlen - 1
                out.extend(self.buf[:-keep])
                del self.buf[:-keep]
            if not self._fill(timeout=0.5):
                # Timed out waiting for paste end — return what we have
                out.extend(self.buf)
                self.buf.clear()
                return bytes(out)

    def read_utf8_char(self, first_byte):
        if first_byte < 0x80:
            return chr(first_byte)
        if (first_byte & 0xE0) == 0xC0:
            need = 1
        elif (first_byte & 0xF0) == 0xE0:
            need = 2
        elif (first_byte & 0xF8) == 0xF0:
            need = 3
        else:
            return ""
        raw = bytearray([first_byte])
        for _ in range(need):
            nb = self.read_byte(timeout=0.05)
            if nb is None:
                break
            raw.append(nb)
        return raw.decode("utf-8", errors="ignore")


def display_preview(text, max_width=72):
    """Render buffer cleanly on a single line (multiline shows line count + tail)."""
    if "\n" not in text:
        return text
    lines = text.split("\n")
    first = lines[0].strip()
    if len(first) > max_width:
        first = first[: max_width - 1] + "…"
    last = lines[-1]
    extra = len(lines) - 1
    if last:
        if len(last) > 40:
            last = "…" + last[-39:]
        return f"[{len(lines)} lines: {first or '…'}] {last}"
    return f"[{len(lines)} lines: {first or '…'} · +{extra} more — Enter to send]"


def interactive_input(prompt, out_path, history_path, single_line=False):
    fd = sys.stdin.fileno()
    old = termios.tcgetattr(fd)
    history = load_history(history_path)
    hist_idx = len(history)
    saved_draft = ""

    chars = []  # list of single characters (including '\n')
    cursor = 0
    prev_rows = 1

    def get_cols():
        try:
            return max(20, os.get_terminal_size(sys.stdout.fileno()).columns)
        except OSError:
            return 80

    def render():
        nonlocal prev_rows
        text = "".join(chars)
        cols = get_cols()
        # Move back to start of rendered area and clear to end of screen
        out = "\r"
        if prev_rows > 1:
            out += f"\x1b[{prev_rows - 1}A\r"
        out += "\x1b[J"
        if "\n" in text:
            shown = display_preview(text, max_width=max(24, cols - len(prompt) - 24))
            out += prompt + shown
            total_len = len(prompt) + len(shown)
            prev_rows = max(1, (total_len + cols - 1) // cols)
        else:
            out += prompt + text
            total_len = len(prompt) + len(text)
            prev_rows = max(1, (total_len + cols - 1) // cols)
            # Reposition cursor inside single-line buffer
            tail = len(text) - cursor
            if tail > 0:
                # Move cursor to exact row/col from end
                end_row = total_len // cols
                cur_pos = len(prompt) + cursor
                cur_row = cur_pos // cols
                cur_col = cur_pos % cols
                if end_row > cur_row:
                    out += f"\x1b[{end_row - cur_row}A"
                out += f"\r\x1b[{cur_col}C" if cur_col > 0 else "\r"
        sys.stdout.write(out)
        sys.stdout.flush()

    def clear_and_newline():
        sys.stdout.write("\r\n")
        sys.stdout.flush()

    def sanitize_termios(attrs):
        # Always restore healthy cooked/post-processed TTY output so a previously
        # killed raw-mode TUI never leaves the tab stuck in -opost / -isig staircase mode.
        fixed = [attrs[0], attrs[1], attrs[2], attrs[3], attrs[4], attrs[5], list(attrs[6])]
        fixed[0] = (fixed[0] | termios.ICRNL) & ~(termios.INLCR | termios.IGNCR)
        fixed[1] = fixed[1] | termios.OPOST | termios.ONLCR
        fixed[3] = fixed[3] | termios.ISIG | termios.ICANON | termios.ECHO | termios.IEXTEN
        return fixed

    def enter_cbreak_keep_opost():
        mode = [old[0], old[1], old[2], old[3], old[4], old[5], list(old[6])]
        mode[0] &= ~(termios.BRKINT | termios.ICRNL | termios.INPCK | termios.ISTRIP | termios.IXON)
        mode[1] |= termios.OPOST | termios.ONLCR
        mode[2] = (mode[2] & ~(termios.CSIZE | termios.PARENB)) | termios.CS8
        mode[3] &= ~(termios.ECHO | termios.ICANON | termios.IEXTEN | termios.ISIG)
        mode[6][termios.VMIN] = 1
        mode[6][termios.VTIME] = 0
        termios.tcsetattr(fd, termios.TCSANOW, mode)

    prev_term_handler = signal.getsignal(signal.SIGTERM)
    def on_sigterm(_signum, _frame):
        raise SystemExit(143)
    signal.signal(signal.SIGTERM, on_sigterm)

    try:
        enter_cbreak_keep_opost()
        # Enable bracketed paste and make sure cursor is visible
        sys.stdout.write("\x1b[?2004h\x1b[?25h")
        sys.stdout.flush()
        render()
        reader = RawReader(fd)

        while True:
            b = reader.read_byte()
            if b is None:
                return 1

            # Enter (CR)
            if b == 0x0D:
                # Trailing backslash continues on next line (unless single_line)
                if not single_line and cursor > 0 and chars[cursor - 1] == "\\":
                    del chars[cursor - 1]
                    cursor -= 1
                    chars.insert(cursor, "\n")
                    cursor += 1
                    render()
                    continue
                text = "".join(chars)
                clear_and_newline()
                if text.strip() and history_path:
                    if not history or history[-1] != text:
                        history.append(text)
                        save_history(history_path, history)
                write_out(out_path, text)
                return 0

            # Ctrl-J (LF): insert newline in multi-line mode, or submit in single-line
            if b == 0x0A:
                if single_line:
                    text = "".join(chars)
                    clear_and_newline()
                    write_out(out_path, text)
                    return 0
                chars.insert(cursor, "\n")
                cursor += 1
                render()
                continue

            # Ctrl-C: clear non-empty draft, or return 130 on empty draft
            if b == 0x03:
                if chars:
                    chars.clear()
                    cursor = 0
                    render()
                    continue
                clear_and_newline()
                return 130

            # Ctrl-D: EOF on empty buffer, else forward-delete
            if b == 0x04:
                if not chars:
                    clear_and_newline()
                    return 1
                if cursor < len(chars):
                    del chars[cursor]
                    render()
                continue

            # Backspace (DEL or BS)
            if b in (0x7F, 0x08):
                if cursor > 0:
                    del chars[cursor - 1]
                    cursor -= 1
                    render()
                continue

            # Ctrl-A / Ctrl-E
            if b == 0x01:
                cursor = 0
                render()
                continue
            if b == 0x05:
                cursor = len(chars)
                render()
                continue

            # Ctrl-U: clear to start of line
            if b == 0x15:
                del chars[:cursor]
                cursor = 0
                render()
                continue

            # Ctrl-K: clear to end of line
            if b == 0x0B:
                del chars[cursor:]
                render()
                continue

            # Ctrl-W: delete previous word
            if b == 0x17:
                if cursor > 0:
                    i = cursor
                    while i > 0 and chars[i - 1].isspace():
                        i -= 1
                    while i > 0 and not chars[i - 1].isspace():
                        i -= 1
                    del chars[i:cursor]
                    cursor = i
                    render()
                continue

            # Escape sequences (arrows, Home/End, Alt+Enter, bracketed paste)
            if b == 0x1B:
                if not reader.peek_has(0.03):
                    # Bare Escape: clear draft if present
                    if chars:
                        chars.clear()
                        cursor = 0
                        render()
                    continue
                nxt = reader.read_byte(0.03)
                if nxt is None:
                    continue
                # Alt+Enter (ESC + CR/LF) -> newline
                if nxt in (0x0D, 0x0A) and not single_line:
                    chars.insert(cursor, "\n")
                    cursor += 1
                    render()
                    continue
                if nxt == ord("["):
                    seq = bytearray()
                    while True:
                        sb = reader.read_byte(0.03)
                        if sb is None:
                            break
                        seq.append(sb)
                        if 0x40 <= sb <= 0x7E:
                            break
                    s = bytes(seq)
                    if s == b"200~":
                        # Bracketed paste! Keep entire pasted block as one prompt.
                        pasted = reader.read_until(PASTE_END).decode("utf-8", errors="replace")
                        pasted = pasted.replace("\r\n", "\n").replace("\r", "\n")
                        if single_line:
                            pasted = " ".join(pasted.splitlines()).strip()
                        if pasted:
                            chars[cursor:cursor] = list(pasted)
                            cursor += len(pasted)
                            render()
                    elif s == b"D":  # Left
                        if cursor > 0:
                            cursor -= 1
                            render()
                    elif s == b"C":  # Right
                        if cursor < len(chars):
                            cursor += 1
                            render()
                    elif s == b"A":  # Up (history prev)
                        if history and hist_idx > 0:
                            if hist_idx == len(history):
                                saved_draft = "".join(chars)
                            hist_idx -= 1
                            chars = list(history[hist_idx])
                            cursor = len(chars)
                            render()
                    elif s == b"B":  # Down (history next)
                        if hist_idx < len(history):
                            hist_idx += 1
                            restored = saved_draft if hist_idx == len(history) else history[hist_idx]
                            chars = list(restored)
                            cursor = len(chars)
                            render()
                    elif s in (b"H", b"1~"):  # Home
                        cursor = 0
                        render()
                    elif s in (b"F", b"4~"):  # End
                        cursor = len(chars)
                        render()
                    elif s == b"3~":  # Forward Delete
                        if cursor < len(chars):
                            del chars[cursor]
                            render()
                    elif s in (b"13;2u", b"13;5u") and not single_line:
                        # Kitty/CSI-u Shift+Enter or Ctrl+Enter -> newline
                        chars.insert(cursor, "\n")
                        cursor += 1
                        render()
                elif nxt == ord("O"):
                    sb = reader.read_byte(0.03)
                    if sb == ord("H"):
                        cursor = 0
                        render()
                    elif sb == ord("F"):
                        cursor = len(chars)
                        render()
                continue

            # Ignore other control chars
            if b < 0x20:
                continue

            ch = reader.read_utf8_char(b)
            if ch:
                chars.insert(cursor, ch)
                cursor += 1
                render()
    finally:
        signal.signal(signal.SIGTERM, prev_term_handler)
        try:
            sys.stdout.write("\x1b[?2004l\x1b[?25h")
            sys.stdout.flush()
        except OSError:
            pass
        try:
            termios.tcsetattr(fd, termios.TCSANOW, sanitize_termios(old))
        except OSError:
            pass


def main():
    p = argparse.ArgumentParser(description="Multi-line bracketed-paste input helper for knife-debate.sh")
    p.add_argument("--prompt", default="› ")
    p.add_argument("--out", required=True)
    p.add_argument("--history", default="")
    p.add_argument("--single-line", action="store_true")
    args = p.parse_args()

    if not sys.stdin.isatty():
        sys.exit(read_non_tty(args.prompt, args.out))
    sys.exit(interactive_input(args.prompt, args.out, args.history, single_line=args.single_line))


if __name__ == "__main__":
    main()
