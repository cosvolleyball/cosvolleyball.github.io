"""Copy the static site and tie local code and stylesheet requests to the Pages revision."""
import argparse
import re
import shutil
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("output", type=Path)
parser.add_argument("revision")
args = parser.parse_args()
if not re.fullmatch(r"[0-9a-f]{7,40}", args.revision):
    parser.error("revision must be a Git commit hash")

source = Path(__file__).resolve().parents[1] / "website"
shutil.copytree(source, args.output)
# Keep document URLs, external SDK imports, and private query links intact.
html_asset = re.compile(r'((?:href|src)="[\w./-]+\.(?:css|m?js))"')
module_import = re.compile(r'(from "\.{1,2}/[\w./-]+\.mjs)"')
for pattern, files in [(html_asset, "*.html"), (module_import, "*.mjs"), (module_import, "*.js")]:
    for file in args.output.rglob(files):
        original = file.read_text()
        updated = pattern.sub(r'\1?v=' + args.revision + '"', original)
        if original != updated:
            file.write_text(updated)
