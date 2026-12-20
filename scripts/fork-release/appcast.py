#!/usr/bin/env python3
"""Create the fork's Sparkle feed for its signed installer."""

import base64
import os
import sys
from email.utils import formatdate
from pathlib import Path
from xml.etree import ElementTree as ET

NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", NS)
pkg = Path(sys.argv[1])
signature = sys.argv[2]
if len(base64.b64decode(signature, validate=True)) != 64:
    raise ValueError("Invalid Sparkle signature")
rss = ET.Element("rss", version="2.0")
channel = ET.SubElement(rss, "channel")
ET.SubElement(channel, "title").text = "Coder Desktop Fork"
ET.SubElement(channel, "link").text = "https://github.com/RicAlexM/coder-desktop-macos/releases"
ET.SubElement(channel, "description").text = "Coder Desktop Fork releases"
item = ET.SubElement(channel, "item")
tag = os.environ["RELEASE_TAG"]
ET.SubElement(item, "title").text = tag
ET.SubElement(item, "pubDate").text = formatdate(usegmt=True)
ET.SubElement(item, f"{{{NS}}}version").text = os.environ["BUILD_VERSION"]
ET.SubElement(item, f"{{{NS}}}shortVersionString").text = tag[1:]
ET.SubElement(item, f"{{{NS}}}minimumSystemVersion").text = "15.0"
ET.SubElement(item, "enclosure", {
    "url": f"https://github.com/RicAlexM/coder-desktop-macos/releases/download/{tag}/{pkg.name}",
    "length": str(pkg.stat().st_size),
    "type": "application/octet-stream",
    f"{{{NS}}}installationType": "package",
    f"{{{NS}}}edSignature": signature,
})
ET.indent(rss)
ET.ElementTree(rss).write(pkg.parent / "appcast.xml", encoding="utf-8", xml_declaration=True)
