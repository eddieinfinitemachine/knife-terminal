#!/usr/bin/env python3
"""Clean ANSI Markdown renderer for Knife Terminal's multi-agent terminal fallback.

Renders an agent response or merged plan as a readable editorial card:
- One colored header rule (never repeats a gutter prefix on every line)
- True word wrapping to the actual terminal width (capped at 92 cols)
- Clean headings, bold/italic, tinted inline code, hanging-indent bullets,
  framed code blocks, and aligned Markdown tables
"""
import argparse
import os
import re
import shutil
import sys


ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")
INLINE_RE = re.compile(
    r"(`[^`\n]+`|\*\*[^*\n]+\*\*|__[^_\n]+__|\[[^\]]+\]\([^)]+\)|(?<!\*)\*[^*\n]+\*(?!\*))"
)


def vis_len(s):
    return len(ANSI_RE.sub("", s))


def terminal_width():
    env_cols = os.environ.get("KNIFE_COLS", "")
    if env_cols.isdigit():
        cols = int(env_cols)
    else:
        cols = shutil.get_terminal_size((88, 24)).columns
    return max(40, cols)


def paint(code, text, color):
    return f"\x1b[{code}m{text}\x1b[0m" if color else text


def render_inline(text, color):
    if not color:
        # Still strip raw markdown noise cleanly for plain output
        def plain_sub(m):
            tok = m.group(0)
            if tok.startswith("`") and tok.endswith("`"):
                return tok[1:-1]
            if (tok.startswith("**") and tok.endswith("**")) or (tok.startswith("__") and tok.endswith("__")):
                return tok[2:-2]
            if tok.startswith("*") and tok.endswith("*"):
                return tok[1:-1]
            if tok.startswith("["):
                lm = re.match(r"^\[([^\]]+)\]\(([^)]+)\)$", tok)
                return f"{lm.group(1)} ({lm.group(2)})" if lm else tok
            return tok
        return INLINE_RE.sub(plain_sub, text)

    def color_sub(m):
        tok = m.group(0)
        if tok.startswith("`") and tok.endswith("`"):
            return f"\x1b[38;5;114m{tok[1:-1]}\x1b[0m"
        if (tok.startswith("**") and tok.endswith("**")) or (tok.startswith("__") and tok.endswith("__")):
            inner = render_inline(tok[2:-2], color)
            return f"\x1b[1m{inner}\x1b[22m"
        if tok.startswith("*") and tok.endswith("*"):
            return f"\x1b[3m{tok[1:-1]}\x1b[23m"
        if tok.startswith("["):
            lm = re.match(r"^\[([^\]]+)\]\(([^)]+)\)$", tok)
            if lm:
                return f"\x1b[4;38;5;111m{lm.group(1)}\x1b[0m \x1b[2m({lm.group(2)})\x1b[0m"
        return tok

    return INLINE_RE.sub(color_sub, text)


def wrap_ansi(text, width, first_indent="", sub_indent=""):
    """Word-wrap text containing ANSI SGR sequences without slicing words."""
    words = text.split(" ")
    lines = []
    cur = first_indent
    cur_w = vis_len(first_indent)
    first = True

    for w in words:
        if not w:
            continue
        wlen = vis_len(w)
        prefix = first_indent if first else sub_indent
        limit = max(16, width)
        if cur_w == vis_len(prefix):
            cur += w
            cur_w += wlen
        elif cur_w + 1 + wlen <= limit:
            cur += " " + w
            cur_w += 1 + wlen
        else:
            lines.append(cur)
            first = False
            cur = sub_indent + w
            cur_w = vis_len(sub_indent) + wlen
    if cur or not lines:
        lines.append(cur)
    return lines


def render_table(rows, width, color):
    parsed = []
    for r in rows:
        cells = [c.strip() for c in r.strip().strip("|").split("|")]
        if all(re.match(r"^:?-{2,}:?$", c) for c in cells if c):
            continue
        parsed.append(cells)
    if not parsed:
        return []
    ncols = max(len(r) for r in parsed)
    for r in parsed:
        while len(r) < ncols:
            r.append("")
    widths = [0] * ncols
    for r in parsed:
        for i, c in enumerate(r):
            widths[i] = max(widths[i], vis_len(render_inline(c, False)))
    # Cap overly wide tables to terminal width
    total = sum(widths) + 3 * (ncols - 1) + 4
    if total > width and ncols > 0:
        avail = max(ncols * 8, width - 3 * (ncols - 1) - 4)
        scale = avail / max(1, sum(widths))
        widths = [max(6, int(w * scale)) for w in widths]

    out = []
    for ri, r in enumerate(parsed):
        cells_fmt = []
        for i, c in enumerate(r):
            styled = render_inline(c, color)
            pad = max(0, widths[i] - vis_len(styled))
            if ri == 0 and color:
                styled = f"\x1b[1m{styled}\x1b[0m"
            cells_fmt.append(styled + " " * pad)
        sep = paint("2", " │ ", color)
        out.append("  " + sep.join(cells_fmt))
        if ri == 0:
            rule = paint("2", "─" * min(width - 2, sum(widths) + 3 * (ncols - 1)), color)
            out.append("  " + rule)
    return out


def render_markdown(md, width, color):
    lines = md.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    out = []
    i = 0
    in_code = False
    code_lang = ""
    prev_blank = True

    while i < len(lines):
        line = lines[i]

        # Fenced code block
        if line.strip().startswith("```"):
            if not in_code:
                in_code = True
                code_lang = line.strip()[3:].strip()
                if not prev_blank:
                    out.append("")
                label = f" {code_lang}" if code_lang else ""
                out.append("  " + paint("2", f"┌─{label}", color))
                prev_blank = False
            else:
                in_code = False
                out.append("  " + paint("2", "└─", color))
                prev_blank = False
            i += 1
            continue

        if in_code:
            bar = paint("2", "│ ", color)
            body = paint("38;5;114", line, color) if color else line
            out.append("  " + bar + body)
            i += 1
            continue

        stripped = line.strip()
        if not stripped:
            if not prev_blank:
                out.append("")
                prev_blank = True
            i += 1
            continue

        # Table block
        if stripped.startswith("|") and stripped.endswith("|") and i + 1 < len(lines) and "|" in lines[i + 1]:
            trows = []
            while i < len(lines) and lines[i].strip().startswith("|"):
                trows.append(lines[i])
                i += 1
            if not prev_blank:
                out.append("")
            out.extend(render_table(trows, width, color))
            prev_blank = False
            continue

        # Horizontal rule
        if re.match(r"^(-{3,}|\*{3,}|_{3,})$", stripped):
            out.append("  " + paint("2", "─" * min(48, width - 4), color))
            prev_blank = False
            i += 1
            continue

        # Headings
        hm = re.match(r"^(#{1,6})\s+(.+)$", stripped)
        if hm:
            level = len(hm.group(1))
            htext = render_inline(hm.group(2).strip(), color)
            if not prev_blank:
                out.append("")
            hcode = "1;38;5;215" if level <= 2 else "1"
            for wl in wrap_ansi(paint(hcode, htext, color), width, "  ", "  "):
                out.append(wl)
            prev_blank = False
            i += 1
            continue

        # Blockquote
        if stripped.startswith("> "):
            qtext = render_inline(stripped[2:].strip(), color)
            qbar = paint("2", "│ ", color)
            for wl in wrap_ansi(paint("2", qtext, color), width, "  " + qbar, "  " + qbar):
                out.append(wl)
            prev_blank = False
            i += 1
            continue

        # Unordered list item
        bm = re.match(r"^(\s*)[-*•]\s+(.+)$", line)
        if bm:
            depth = min(3, len(bm.group(1)) // 2)
            pad = "  " + "  " * depth
            bullet = paint("38;5;245", "• ", color)
            body = render_inline(bm.group(2).strip(), color)
            out.extend(wrap_ansi(body, width, pad + bullet, pad + "  "))
            prev_blank = False
            i += 1
            continue

        # Ordered list item
        om = re.match(r"^(\s*)(\d+[.)])\s+(.+)$", line)
        if om:
            depth = min(3, len(om.group(1)) // 2)
            pad = "  " + "  " * depth
            num = om.group(2) + " "
            body = render_inline(om.group(3).strip(), color)
            out.extend(wrap_ansi(body, width, pad + paint("38;5;245", num, color), pad + " " * len(num)))
            prev_blank = False
            i += 1
            continue

        # Paragraph — coalesce wrapped continuation lines into one clean paragraph
        para = [stripped]
        i += 1
        while i < len(lines):
            nxt = lines[i]
            ns = nxt.strip()
            if (
                not ns
                or ns.startswith(("```", "#", "> ", "|"))
                or re.match(r"^(-{3,}|\*{3,}|_{3,})$", ns)
                or re.match(r"^\s*([-*•]|\d+[.)])\s+", nxt)
            ):
                break
            para.append(ns)
            i += 1
        joined = render_inline(" ".join(para), color)
        out.extend(wrap_ansi(joined, width, "  ", "  "))
        prev_blank = False

    while out and not out[-1].strip():
        out.pop()
    return "\n".join(out)


def main():
    p = argparse.ArgumentParser(description="Render an agent Markdown card cleanly for terminal output")
    p.add_argument("--title", default="")
    p.add_argument("--meta", default="")
    p.add_argument("--color", type=int, default=250)
    p.add_argument("--heavy", action="store_true")
    p.add_argument("--file", required=True)
    args = p.parse_args()

    try:
        with open(args.file, "r", encoding="utf-8", errors="replace") as f:
            raw = f.read().strip()
    except OSError:
        sys.exit(0)
    if not raw:
        sys.exit(0)

    use_color = os.environ.get("KNIFE_COLOR") == "1"
    cols = terminal_width()
    body_w = min(cols - 2, 92)
    accent = f"38;5;{args.color}"

    lines = []
    if args.title:
        meta_s = f" · {args.meta}" if args.meta else ""
        head_plain = f"▌ {args.title}{meta_s} " if not args.heavy else f"┏━ {args.title}{meta_s} "
        rule_len = max(4, body_w - len(head_plain))
        rule_ch = "━" if args.heavy else "─"
        if use_color:
            bar = paint(f"1;{accent}", f"{'┏━' if args.heavy else '▌'} {args.title}", True)
            meta_p = paint("2", meta_s, True) if meta_s else ""
            rule_p = paint("2", " " + rule_ch * rule_len, True)
            lines.append("")
            lines.append(f"{bar}{meta_p}{rule_p}")
        else:
            lines.append("")
            lines.append(head_plain + rule_ch * rule_len)

    lines.append("")
    lines.append(render_markdown(raw, body_w, use_color))
    if args.heavy:
        foot = "┗" + "━" * max(8, body_w - 1)
        lines.append("")
        lines.append(paint(accent, foot, use_color))
    lines.append("")
    sys.stdout.write("\n".join(lines) + "\n")


if __name__ == "__main__":
    main()
