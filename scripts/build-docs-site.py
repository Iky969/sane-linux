#!/usr/bin/env python3
"""Build the static documentation site (GitHub Pages) from doc/.

Converts every Markdown file under doc/ (except doc/archives/) to HTML with a
shared template and sidebar, rewrites intra-doc .md links to .html, and points
links that leave doc/ at the GitHub repository.

Requires the third-party ``markdown`` package (installed in CI).
"""

from __future__ import annotations

import argparse
import html
import posixpath
import re
import shutil
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DOC_ROOT = REPO_ROOT / "doc"
EXCLUDED_DIRS = {"archives"}
SITE_TITLE = "SANE Linux Documentation"
REPO_URL = "https://github.com/Iky969/sane-linux"

HREF_RE = re.compile(r'href=(?:"([^"]+)"|\'([^\']+)\')')
TITLE_RE = re.compile(r"^#\s+(.+)$", re.M)


def page_url(rel: Path) -> str:
    """README.md -> index.html (same directory); everything else keeps its name."""
    if rel.name == "README.md":
        return (rel.parent / "index.html").as_posix()
    return rel.with_suffix(".html").as_posix()


def page_title(text: str, rel: Path) -> str:
    match = TITLE_RE.search(text)
    if match:
        title = re.sub(r"[*_`]", "", match.group(1)).strip()
        if title:
            return title
    return rel.stem.replace("-", " ").replace("_", " ").title()


def collect_pages() -> list[dict]:
    pages = []
    for path in sorted(DOC_ROOT.rglob("*.md")):
        rel = path.relative_to(DOC_ROOT)
        if any(part in EXCLUDED_DIRS for part in rel.parts):
            continue
        text = path.read_text(encoding="utf-8")
        pages.append({"rel": rel, "path": path, "text": text, "title": page_title(text, rel)})
    # Index pages first, then alphabetical by path.
    pages.sort(key=lambda p: (p["rel"].name != "README.md", str(p["rel"])))
    return pages


def rewrite_href(href: str, page_rel: Path, known: set[Path]) -> str:
    if href.startswith(("http://", "https://", "mailto:", "#", "//", "/")):
        return href
    target, _, anchor = href.partition("#")
    if not target:
        return href
    suffix = f"#{anchor}" if anchor else ""
    # Normalize "a/../b" without requiring the path to exist on disk.
    resolved = posixpath.normpath(posixpath.join(page_rel.parent.as_posix(), target))
    if resolved.startswith(".."):
        # Escapes doc/: point at the file in the repository instead of above the site root.
        repo_path = posixpath.normpath(posixpath.join("doc", resolved))
        return f"{REPO_URL}/blob/main/{repo_path}{suffix}"
    if target.endswith(".md") and Path(resolved) in known:
        # Relative link from the current page's directory to the target page.
        current_dir = posixpath.dirname(page_url(page_rel)) or "."
        return posixpath.relpath(page_url(Path(resolved)), start=current_dir) + suffix
    # Unpublished (archives, non-Markdown asset): link to the file in the repository.
    return f"{REPO_URL}/blob/main/doc/{resolved}{suffix}"


def sidebar(pages: list[dict], current: Path) -> str:
    groups: dict[str, list[dict]] = {"English": [], "Bahasa Indonesia": []}
    for page in pages:
        key = "Bahasa Indonesia" if page["rel"].parts[0] == "id" else "English"
        groups[key].append(page)
    items = []
    for group, entries in groups.items():
        if not entries:
            continue
        items.append(f'<p class="nav-group">{html.escape(group)}</p><ul>')
        current_depth = len(page_url(current).split("/")) - 1
        for entry in entries:
            url = page_url(entry["rel"])
            prefix = "../" * current_depth
            active = ' aria-current="page"' if entry["rel"] == current else ""
            items.append(
                f'<li><a href="{prefix}{url}"{active}>{html.escape(entry["title"])}</a></li>'
            )
        items.append("</ul>")
    return "\n".join(items)


TEMPLATE = """<!DOCTYPE html>
<html lang="{lang}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title} - {site}</title>
<style>
:root {{ color-scheme: light dark; --accent: #2f6f4f; --border: #d0d7de; }}
* {{ box-sizing: border-box; }}
body {{ margin: 0; font-family: system-ui, -apple-system, "Segoe UI", Roboto, sans-serif;
       line-height: 1.6; color: #1f2328; background: #fff; }}
@media (prefers-color-scheme: dark) {{ body {{ color: #e6edf3; background: #0d1117; }}
  a {{ color: #7ee2a8; }} nav {{ background: #161b22; border-color: #30363d; }} }}
a {{ color: var(--accent); text-decoration: none; }}
a:hover {{ text-decoration: underline; }}
header {{ border-bottom: 1px solid var(--border); padding: 0.8rem 1.5rem; }}
header a {{ font-weight: 600; color: inherit; }}
.layout {{ display: flex; gap: 2rem; max-width: 1200px; margin: 0 auto; padding: 1.5rem; }}
nav {{ flex: 0 0 260px; font-size: 0.9rem; position: sticky; top: 1rem; align-self: flex-start;
      max-height: calc(100vh - 2rem); overflow-y: auto; }}
nav .nav-group {{ font-size: 0.75rem; text-transform: uppercase; letter-spacing: 0.05em;
                 opacity: 0.6; margin: 1rem 0 0.3rem; }}
nav ul {{ list-style: none; margin: 0; padding: 0; }}
nav li a {{ display: block; padding: 0.15rem 0.4rem; border-radius: 4px; color: inherit; }}
nav li a[aria-current] {{ background: rgba(47, 111, 79, 0.15); font-weight: 600; }}
main {{ flex: 1; min-width: 0; max-width: 820px; }}
main h1, main h2 {{ border-bottom: 1px solid var(--border); padding-bottom: 0.3rem; }}
main table {{ border-collapse: collapse; display: block; overflow-x: auto; }}
main th, main td {{ border: 1px solid var(--border); padding: 0.4rem 0.7rem; }}
main code {{ background: rgba(127, 127, 127, 0.15); padding: 0.1rem 0.3rem; border-radius: 4px; }}
main pre {{ background: rgba(127, 127, 127, 0.12); padding: 0.8rem; overflow-x: auto; border-radius: 6px; }}
main pre code {{ background: none; padding: 0; }}
main blockquote {{ margin: 0; padding-left: 1rem; border-left: 3px solid var(--border); opacity: 0.85; }}
footer {{ border-top: 1px solid var(--border); padding: 1rem 1.5rem; font-size: 0.85rem; opacity: 0.7; }}
@media (max-width: 800px) {{ .layout {{ flex-direction: column; }} nav {{ position: static; max-height: none; }} }}
</style>
</head>
<body>
<header><a href="{prefix}index.html">{site}</a></header>
<div class="layout">
<nav>
{sidebar}
</nav>
<main>
{content}
</main>
</div>
<footer>Generated from <a href="{repo}">Iky969/sane-linux</a> doc/ - MIT License.</footer>
</body>
</html>
"""


def render_page(page: dict, pages: list[dict], markdown_module, domain: str | None) -> str:
    known = {p["rel"] for p in pages}
    body = markdown_module.markdown(
        page["text"], extensions=["tables", "fenced_code", "toc"]
    )
    body = HREF_RE.sub(lambda m: f'href="{rewrite_href(m.group(1) or m.group(2), page["rel"], known)}"', body)
    depth = len(page_url(page["rel"]).split("/")) - 1
    prefix = "../" * depth
    is_id = page["rel"].parts[0] == "id"
    return TEMPLATE.format(
        lang="id" if is_id else "en",
        title=html.escape(page["title"]),
        site=html.escape(SITE_TITLE),
        prefix=prefix,
        sidebar=sidebar(pages, page["rel"]),
        content=body,
        repo=REPO_URL,
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", default="_site", help="output directory")
    parser.add_argument("--domain", default="", help="custom domain; writes a CNAME file")
    args = parser.parse_args()

    try:
        import markdown
    except ImportError:
        print("error: the 'markdown' package is required (pip install markdown)", file=sys.stderr)
        return 1

    out_dir = Path(args.out)
    if not out_dir.is_absolute():
        out_dir = REPO_ROOT / out_dir
    if out_dir.exists():
        resolved = out_dir.resolve()
        if resolved in {Path("/"), Path.home().resolve(), REPO_ROOT.resolve()}:
            print(f"error: refusing to delete {resolved}", file=sys.stderr)
            return 1
        if any(resolved.iterdir()) and not (resolved / "index.html").exists():
            print(f"error: refusing to delete non-site directory {resolved} (no index.html marker)",
                  file=sys.stderr)
            return 1
        shutil.rmtree(resolved)
    out_dir.mkdir(parents=True)

    pages = collect_pages()
    if not pages:
        print("error: no Markdown pages found under doc/", file=sys.stderr)
        return 1

    for page in pages:
        target = out_dir / page_url(page["rel"])
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(render_page(page, pages, markdown, args.domain or None), encoding="utf-8")

    (out_dir / ".nojekyll").write_text("", encoding="utf-8")
    if args.domain:
        (out_dir / "CNAME").write_text(args.domain + "\n", encoding="utf-8")
    print(f"built {len(pages)} page(s) into {out_dir}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
