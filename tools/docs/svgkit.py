"""A tiny SVG kit for the project's block diagrams.

Every diagram is a Python function that draws boxes, groups and arrows with
absolute coordinates and returns the SVG text. Strings are {'en': ..., 'tr': ...}
dicts (or plain strings, used for both), so one drawing yields both languages.

The generated SVG carries its own <style> with a light palette so it also
renders on its own (a viewer, an image converter). docs/stylesheets/extra.css
overrides the same classes for the dark theme, so the inlined SVGs follow the
site's palette switch.

No blank lines are ever emitted: the SVG is inlined into Markdown, and a blank
line would end the raw HTML block.
"""

from xml.sax.saxutils import escape

# One entry per colour class: fill, stroke. The dark palette lives in extra.css.
PALETTE = {
    "cpu":   ("#dbeafe", "#2563eb"),   # blue    : CPU
    "mem":   ("#dcfce7", "#16a34a"),   # green   : memories
    "flash": ("#ffe4e6", "#e11d48"),   # rose    : flash and its path
    "boot":  ("#ede9fe", "#7c3aed"),   # violet  : boot logic
    "io":    ("#ffedd5", "#ea580c"),   # orange  : peripherals
    "bus":   ("#e2e8f0", "#475569"),   # slate   : buses, arbiters, decode
    "clk":   ("#ccfbf1", "#0d9488"),   # teal    : clock and reset
    "dma":   ("#fef9c3", "#ca8a04"),   # amber   : DMA
    "ipc":   ("#e0e7ff", "#4f46e5"),   # indigo  : IPC, ownership
    "ext":   ("#f1f5f9", "#64748b"),   # grey    : things outside the FPGA
}


def _style():
    rules = [
        ".dg .bg{fill:#fff}",   # as an image; extra.css clears it on the site
        ".dg text{font-family:Roboto,'Segoe UI',system-ui,sans-serif;fill:#1f2937}",
        ".dg .t{font-size:13.5px;font-weight:600}",
        ".dg .s{font-size:10.5px;fill:#4b5563}",
        ".dg .m{font-family:'Roboto Mono',ui-monospace,Menlo,monospace}",
        ".dg .l{font-size:12px;font-weight:600;fill:#475569}",
        ".dg .n{font-size:10.5px;fill:#64748b;font-style:italic}",
        ".dg .box{stroke-width:1.5}",
        ".dg .grp{fill:#f8fafc;stroke:#94a3b8;stroke-width:1.2;stroke-dasharray:6 4}",
        ".dg .arr{fill:none;stroke:#475569;stroke-width:1.6}",
        ".dg .arr.dash{stroke-dasharray:5 4}",
        ".dg .mk{fill:#475569}",
        ".dg .axis{stroke:#94a3b8;stroke-width:1}",
        ".dg .wave{fill:none;stroke:#2563eb;stroke-width:1.8}",
    ]
    for name, (fill, stroke) in PALETTE.items():
        rules.append(f".dg .c-{name}{{fill:{fill};stroke:{stroke}}}")
        rules.append(f".dg .k-{name}{{fill:{stroke}}}")
    return "".join(rules)


class Svg:
    def __init__(self, width, height, lang, label=""):
        self.w, self.h, self.lang = width, height, lang
        self.label = label
        self.parts = []

    # -- text ---------------------------------------------------------------
    def tr(self, s):
        if isinstance(s, dict):
            return s[self.lang]
        return s

    def text(self, x, y, s, cls="t", anchor="middle"):
        self.parts.append(
            f'<text class="{cls}" x="{x}" y="{y}" text-anchor="{anchor}">{escape(self.tr(s))}</text>')

    # -- shapes -------------------------------------------------------------
    def group(self, x, y, w, h, label, mono=False, side="left"):
        self.parts.append(f'<rect class="grp" x="{x}" y="{y}" width="{w}" height="{h}" rx="12"/>')
        cls = "l m" if mono else "l"
        if side == "left":
            self.text(x + 14, y + 20, label, cls, "start")
        elif side == "right":
            self.text(x + w - 14, y + 20, label, cls, "end")
        else:  # bottom-right
            self.text(x + w - 14, y + h - 10, label, cls, "end")

    def box(self, x, y, w, h, title, sub=None, cls="cpu", mono_title=False):
        self.parts.append(
            f'<rect class="box c-{cls}" x="{x}" y="{y}" width="{w}" height="{h}" rx="8"/>')
        subs = [] if sub is None else (sub if isinstance(sub, list) else [sub])
        tcls = "t m" if mono_title else "t"
        n = len(subs)
        cx = x + w / 2
        if n == 0:
            self.text(cx, y + h / 2 + 5, title, tcls)
        else:
            top = y + h / 2 - (n * 12) / 2 - 3
            self.text(cx, top + 4, title, tcls)
            for i, s in enumerate(subs):
                self.text(cx, top + 4 + 14 + i * 12, s, "s")

    def diamond(self, x, y, w, h, title, sub=None, cls="bus"):
        pts = f"{x + w / 2},{y} {x + w},{y + h / 2} {x + w / 2},{y + h} {x},{y + h / 2}"
        self.parts.append(f'<polygon class="box c-{cls}" points="{pts}"/>')
        cx, cy = x + w / 2, y + h / 2
        if sub is None:
            self.text(cx, cy + 5, title, "t")
        else:
            self.text(cx, cy - 2, title, "t")
            self.text(cx, cy + 12, sub, "s")

    def note(self, x, y, s, anchor="middle"):
        self.text(x, y, s, "n", anchor)

    def swatch(self, x, y, cls, label):
        self.parts.append(f'<rect class="box c-{cls}" x="{x}" y="{y}" width="16" height="12" rx="3"/>')
        self.text(x + 24, y + 10, label, "s", "start")

    def line(self, x1, y1, x2, y2, cls="axis"):
        self.parts.append(f'<path class="{cls}" d="M{x1} {y1} L{x2} {y2}"/>')

    def path(self, d, cls):
        self.parts.append(f'<path class="{cls}" d="{d}"/>')

    def arrow(self, pts, both=False, dash=False):
        d = "M" + " L".join(f"{x} {y}" for x, y in pts)
        cls = "arr dash" if dash else "arr"
        ms = ' marker-start="url(#dg-ms)"' if both else ""
        self.parts.append(f'<path class="{cls}" d="{d}" marker-end="url(#dg-me)"{ms}/>')

    # -- output -------------------------------------------------------------
    def render(self):
        head = (
            f'<svg class="dg" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {self.w} {self.h}" '
            f'width="{self.w}" height="{self.h}" role="img" aria-label="{escape(self.tr(self.label))}">'
            f'<style>{_style()}</style>'
            '<defs>'
            '<marker id="dg-me" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" orient="auto">'
            '<path class="mk" d="M0,0 L10,5 L0,10 z"/></marker>'
            '<marker id="dg-ms" viewBox="0 0 10 10" refX="1" refY="5" markerWidth="7" markerHeight="7" orient="auto-start-reverse">'
            '<path class="mk" d="M0,0 L10,5 L0,10 z"/></marker>'
            '</defs>'
            f'<rect class="bg" width="{self.w}" height="{self.h}"/>')
        return head + "".join(self.parts) + "</svg>"
