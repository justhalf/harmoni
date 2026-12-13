"""Render the version-matched booth documentation as offline Help."""

from html import escape
from pathlib import Path
import re
import shutil
import sys

from markdown_it import MarkdownIt


def render(source: Path, destination: Path, output: str) -> None:
    markdown = source.read_text(encoding="utf-8")
    markdown = re.sub(r"\]\((?:docs/)?([a-z-]+)\.md([#a-z-]*)\)", r"](\1.html\2)", markdown)
    markdown = markdown.replace("../deploy/windows/site-profile.example.json", "site-profile.example.json")
    title = re.match(r"# (.+)", markdown)
    name = title[1] if title else "GPBB Harmoni Help"
    content = MarkdownIt("commonmark", {"html": False}).enable("table").render(markdown)
    page = f"""<!doctype html>
<html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{escape(name)}</title>
<link rel="stylesheet" href="../shared/theme.css">
<style>
body {{ max-width:64rem; margin:auto; padding:1rem; font:1rem/1.6 system-ui,sans-serif;
  color:var(--harmoni-text); background:var(--harmoni-surface); }}
header {{ display:flex; align-items:center; flex-wrap:wrap; gap:1rem;
  background:var(--harmoni-masthead); padding:.75rem 1rem; }}
header a {{ color:var(--harmoni-on-masthead); }}
header img {{ vertical-align:middle; height:24px; }}
main {{ overflow-wrap:anywhere; }}
main img {{ max-width:100%; height:auto; }}
pre {{ overflow:auto; }}
a {{ color:var(--harmoni-link); }}
:focus-visible {{ outline:2px solid var(--harmoni-focus); outline-offset:3px; }}
header a:focus-visible {{ outline-color:var(--harmoni-gold); }}
table {{ width:100%; border-collapse:collapse; }}
td,th {{ border-bottom:1px solid var(--harmoni-divider); text-align:left; padding:.5rem; }}
</style>
<header><a href="index.html"><img src="../shared/brand/assets/harmoni-lockup-night.svg" alt="Harmoni Help"></a>
<a href="windows-setup.html">Windows setup</a></header>
<main>{content}</main></html>
"""
    (destination / output).write_text(page, encoding="utf-8")


def main(repository: Path, destination: Path) -> None:
    destination.mkdir(parents=True, exist_ok=True)
    # Keep the offline home page independent of GitHub's README markup.
    docs = repository / "docs"
    if not (docs / "index.md").is_file():
        raise FileNotFoundError(docs / "index.md")
    for source in sorted(docs.glob("*.md")):
        render(source, destination, f"{source.stem}.html")
    images = docs / "images"
    if images.is_dir():
        shutil.copytree(images, destination / "images", dirs_exist_ok=True)
    profile = repository / "deploy/windows/site-profile.example.json"
    (destination / profile.name).write_bytes(profile.read_bytes())


if __name__ == "__main__":
    main(Path(sys.argv[1]), Path(sys.argv[2]))
