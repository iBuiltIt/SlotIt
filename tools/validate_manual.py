#!/usr/bin/env python3
"""Validate links and images in SlotIt's bundled Markdown manual."""

from pathlib import Path
import re
from urllib.parse import unquote, urlsplit

manual = Path(__file__).resolve().parents[1] / "manual"
link = re.compile(r"(!?)\[[^\]\n]*\]\(([^\s)]+)\)")
heading = re.compile(r"^#{1,6} +(.+)$", re.MULTILINE)


def anchors(file):
    return {re.sub(r"[^\w -]", "", title.lower()).replace(" ", "-")
            for title in heading.findall(file.read_text(encoding="utf-8"))}


def check():
    index = manual / "index.md"
    topics = sorted(manual.glob("*.md"))
    if index not in topics or len(topics) < 2:
        yield "Include index.md and at least one Help topic."
        return
    listed_topics = set()
    for topic in topics:
        for image, target in link.findall(topic.read_text(encoding="utf-8")):
            url = urlsplit(target)
            path = unquote(url.path)
            destination = (topic.parent / path).resolve() if path else topic
            if url.scheme or url.netloc or not destination.is_relative_to(manual) or not destination.is_file():
                yield f"{topic.name}: unavailable offline link {target}"
            elif not image and destination not in topics:
                yield f"{topic.name}: link must point to a Markdown topic: {target}"
            elif url.fragment and (destination not in topics or unquote(url.fragment) not in anchors(destination)):
                yield f"{topic.name}: missing section {target}"
            elif topic == index and not image:
                listed_topics.add(destination)
    for topic in set(topics) - listed_topics - {index}:
        yield f"index.md: missing link to {topic.name}"


if __name__ == "__main__":
    errors = list(check())
    if errors:
        raise SystemExit("\n".join(errors))
    print("SlotIt Help links are valid.")
