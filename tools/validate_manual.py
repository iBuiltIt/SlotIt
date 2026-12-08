#!/usr/bin/env python3
"""Validate offline links and prepare the blocks displayed by SlotIt Help."""

import argparse
import json
from pathlib import Path
import re
import shutil
from tempfile import TemporaryDirectory
from urllib.parse import unquote, urlsplit

manual_root = Path(__file__).resolve().parents[1] / "manual"
link = re.compile(r"(!?)\[[^\]\n]*\]\(([^\s)]+)\)")
heading = re.compile(r"^(#{1,6}) +(.+?) *$")
picture = re.compile(r'^!\[([^\]]+)\]\(([^\s)]+) "([^"]+)"\)$')
mac_instructions = re.compile(
    r"[⌘⌥⇧⌃]|\b(?:command|option|shift|control)\b(?:\s*[-+]|\s+(?:key\b|[a-z0-9]\b))|"
    r"\b(?:escape|backspace|forward delete|"
    r"(?:(?:right|control|double)[ -])?click(?:s|ed|ing)?|hover|press (?:return|tab))\b",
    re.IGNORECASE,
)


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


def check(manual, platform, topics):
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
            if platform == "ios":
                for field in ("text", "caption"):
                    match = mac_instructions.search(block.get(field, ""))
                    if match:
                        yield f"{name}: Mac instruction in iPhone Help: {match[0]}"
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
                if (url.scheme or url.netloc or url.query
                    or not destination.is_relative_to(manual) or not destination.is_file()):
                    yield f"{name}: unavailable offline link {target}"
                elif image and (
                    Path(path).parent != Path("images")
                    or target != path
                    or destination.suffix != ".png"
                    or destination.name.startswith("ios-") != (platform == "ios")
                ):
                    yield f"{name}: use a PNG from the {platform} images folder: {target}"
                elif not image and path not in topics:
                    yield f"{name}: link must point to a Markdown topic: {target}"
                elif url.fragment and unquote(url.fragment) not in sections.get(path, set()):
                    yield f"{name}: missing section {target}"
                elif name == "index.md" and not image:
                    listed.add(path)
    for name in sorted(topics.keys() - listed - {"index.md"}):
        yield f"index.md: missing link to {name}"


def write_bundle(resources, manual, topics):
    output = resources.resolve()
    bundle_manual = output / "manual"
    if manual_root.is_relative_to(bundle_manual) or bundle_manual.is_relative_to(manual_root):
        raise SystemExit("Choose a bundle resources folder outside the manual source.")

    output.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(prefix="help-", dir=output) as staging_path:
        staging = Path(staging_path)
        staged_manual = staging / "manual"
        (staged_manual / "images").mkdir(parents=True)
        image_paths = {
            block["imagePath"] for content in topics.values()
            for block in content if "imagePath" in block
        }
        for path in sorted(image_paths):
            shutil.copyfile(manual / path, staged_manual / path)
        staged_topics = staging / "HelpTopics.json"
        staged_topics.write_text(json.dumps(topics, ensure_ascii=False), encoding="utf-8")

        if bundle_manual.exists():
            shutil.rmtree(bundle_manual)
        staged_manual.rename(bundle_manual)
        staged_topics.replace(output / "HelpTopics.json")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--platform", required=True, choices=("mac", "ios"))
    parser.add_argument("--bundle-resources", type=Path, help="Write topics and pictures into the app bundle.")
    args = parser.parse_args()
    manual = manual_root / args.platform
    topics = {topic.name: list(blocks(topic.read_text(encoding="utf-8"))) for topic in sorted(manual.glob("*.md"))}
    errors = list(check(manual, args.platform, topics))
    if errors:
        raise SystemExit("\n".join(errors))
    if args.bundle_resources:
        write_bundle(args.bundle_resources, manual, topics)
    print(f"SlotIt {args.platform} Help is valid.")
