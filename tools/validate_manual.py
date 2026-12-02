#!/usr/bin/env python3
"""Validate offline links and prepare the blocks displayed by SlotIt Help."""

import argparse
import json
from pathlib import Path
import re
from urllib.parse import unquote, urlsplit

manual = Path(__file__).resolve().parents[1] / "manual"
link = re.compile(r"(!?)\[[^\]\n]*\]\(([^\s)]+)\)")
heading = re.compile(r"^(#{1,6}) +(.+?) *$")
picture = re.compile(r'^!\[([^\]]+)\]\(([^\s)]+) "([^"]+)"\)$')


def blocks(text):
    paragraph = []
    for line in [*text.splitlines(), ""]:
        match = heading.fullmatch(line)
        if match or not line.strip():
            if paragraph:
                content = "\n".join(paragraph)
                image = picture.fullmatch(content)
                if image:
                    alt, path, caption = image.groups()
                    yield {"text": alt, "imagePath": path, "caption": caption}
                else:
                    yield {"text": content}
                paragraph.clear()
            if match:
                marks, title = match.groups()
                anchor = re.sub(r"[^\w -]", "", title.lower()).replace(" ", "-")
                yield {"text": title, "level": len(marks), "anchor": anchor}
        else:
            paragraph.append(line)


def check(topics):
    if "index.md" not in topics or len(topics) < 2:
        yield "Include index.md and at least one Help topic."
        return
    sections = {}
    for name, content in topics.items():
        anchors = [block["anchor"] for block in content if "anchor" in block]
        if "" in anchors or len(anchors) != len(set(anchors)):
            yield f"{name}: headings need distinct, nonempty section names."
        sections[name] = set(anchors)
    listed = set()
    for name, content in topics.items():
        for block in content:
            if "imagePath" in block:
                targets = [("!", block["imagePath"])]
            else:
                if "![" in block["text"]:
                    yield f'{name}: put each picture in its own paragraph with alt text and a quoted caption.'
                targets = link.findall(block["text"])
            for image, target in targets:
                url = urlsplit(target)
                path = unquote(url.path) or name
                destination = (manual / path).resolve()
                if url.scheme or url.netloc or not destination.is_relative_to(manual) or not destination.is_file():
                    yield f"{name}: unavailable offline link {target}"
                elif not image and path not in topics:
                    yield f"{name}: link must point to a Markdown topic: {target}"
                elif url.fragment and unquote(url.fragment) not in sections.get(path, set()):
                    yield f"{name}: missing section {target}"
                elif name == "index.md" and not image:
                    listed.add(path)
    for name in sorted(topics.keys() - listed - {"index.md"}):
        yield f"index.md: missing link to {name}"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, help="Write the validated Help topics for the app.")
    args = parser.parse_args()
    topics = {topic.name: list(blocks(topic.read_text(encoding="utf-8"))) for topic in sorted(manual.glob("*.md"))}
    errors = list(check(topics))
    if errors:
        raise SystemExit("\n".join(errors))
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(topics, ensure_ascii=False), encoding="utf-8")
    print("SlotIt Help links are valid.")
