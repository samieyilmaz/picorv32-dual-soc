"""MkDocs hook: puts the block diagrams into the page as inline SVG.

The pages reference them as ordinary images, which is what GitHub shows. Inlined,
their classes can be re-coloured for the dark theme by docs/stylesheets/extra.css.
"""

import os
import re

IMAGE = re.compile(r"^!\[[^\]]*\]\((assets/diagrams/[\w.]+\.svg)\)$", re.M)


def on_page_markdown(markdown, page, config, files):
    def inline(match):
        with open(os.path.join(config["docs_dir"], match[1]), encoding="utf-8") as f:
            return f'<div class="diagram" markdown="0">\n{f.read().strip()}\n</div>'

    return IMAGE.sub(inline, markdown)
