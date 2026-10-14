#!/usr/bin/env python3
"""Update (or create) appcast.xml with a new release entry for Sparkle."""

import argparse
import os
import re
import sys
import xml.etree.ElementTree as ET

SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", SPARKLE)
ET.register_namespace("dc", "http://purl.org/dc/elements/1.1/")

APPCAST_PATH = os.path.join(os.path.dirname(__file__), "..", "appcast.xml")

EMPTY_APPCAST = """<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
    <channel>
        <title>Notchly</title>
        <link>https://github.com/javierpr0/notchly</link>
        <description>Most recent changes with links to updates.</description>
        <language>en</language>
    </channel>
</rss>
"""


def parse_signature_line(line: str) -> dict:
    """Parse sign_update output like:  sparkle:edSignature="..." length="..."
    Returns a dict of attribute name -> value.
    """
    attrs = {}
    for match in re.finditer(r'(\S+?)="([^"]*)"', line):
        attrs[match.group(1)] = match.group(2)
    return attrs


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--version", required=True)
    parser.add_argument("--pub-date", required=True)
    parser.add_argument("--url", required=True)
    parser.add_argument("--length", required=True)
    parser.add_argument("--signature-line", required=True,
                        help='Output line from sign_update, e.g. sparkle:edSignature="..." length="..."')
    parser.add_argument("--release-notes-url", required=True)
    parser.add_argument("--min-macos", default="26.0")
    args = parser.parse_args()

    sig_attrs = parse_signature_line(args.signature_line)
    ed_signature = sig_attrs.get("sparkle:edSignature", "")
    length = sig_attrs.get("length", args.length)

    if not ed_signature:
        print("ERROR: could not extract sparkle:edSignature from signature line:", args.signature_line, file=sys.stderr)
        sys.exit(1)

    # Load or initialize appcast
    if os.path.exists(APPCAST_PATH):
        with open(APPCAST_PATH, "r", encoding="utf-8") as f:
            content = f.read()
    else:
        content = EMPTY_APPCAST

    if re.search(r"<!\s*(?:DOCTYPE|ENTITY)\b", content, flags=re.IGNORECASE):
        raise ValueError("DTD and entity declarations are not allowed in appcast.xml")
    parser = ET.XMLParser(target=ET.TreeBuilder(insert_comments=True))
    root = ET.fromstring(content, parser=parser)
    channel = root.find("channel")
    if channel is None:
        raise ValueError("appcast.xml has no channel")

    new_item = ET.Element("item")
    for tag, value in [
        ("title", f"Version {args.version}"),
        (f"{{{SPARKLE}}}version", args.version),
        (f"{{{SPARKLE}}}shortVersionString", args.version),
        (f"{{{SPARKLE}}}minimumSystemVersion", args.min_macos),
        (f"{{{SPARKLE}}}releaseNotesLink", args.release_notes_url),
        ("pubDate", args.pub_date),
    ]:
        ET.SubElement(new_item, tag).text = value
    ET.SubElement(new_item, "enclosure", {
        "url": args.url, f"{{{SPARKLE}}}edSignature": ed_signature,
        "length": length, "type": "application/octet-stream",
    })

    items = list(channel)
    matches = [item for item in items if item.tag == "item"
               and (item.findtext(f"{{{SPARKLE}}}version") or "").strip() == args.version]
    if matches:
        insertion_index = items.index(matches[0])
        for item in matches:
            channel.remove(item)
    else:
        insertion_index = next((i for i, item in enumerate(items) if item.tag == "item"), len(items))
    channel.insert(insertion_index, new_item)
    ET.indent(root, space="    ")
    ET.ElementTree(root).write(APPCAST_PATH, encoding="utf-8", xml_declaration=True)

    print(f"appcast.xml updated with version {args.version}")


if __name__ == "__main__":
    main()
