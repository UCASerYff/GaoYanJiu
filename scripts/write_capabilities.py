"""Write the GaoAction capabilities manifest for the exact host being bundled."""

import argparse
import json
import plistlib
import re
from pathlib import Path


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("info", type=Path)
    parser.add_argument("template", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()

    host = plistlib.loads(args.info.read_bytes())
    capabilities = json.loads(args.template.read_text(encoding="utf-8"))
    version = host.get("CFBundleShortVersionString")
    if not isinstance(version, str) or not re.fullmatch(r"\d+\.\d+", version):
        parser.error("the host plist does not declare a valid marketing version")
    if not host.get("CFBundleIdentifier") or capabilities.get("bundleID") != host["CFBundleIdentifier"]:
        parser.error("the capabilities template does not match the host bundle identifier")
    capabilities["appVersion"] = version
    args.destination.write_text(json.dumps(capabilities, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
