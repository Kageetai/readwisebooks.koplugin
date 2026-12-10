"""Package an explicit source allowlist; never include settings or local files."""
import pathlib
import re
import sys
import zipfile

root = pathlib.Path(__file__).resolve().parent.parent
if len(sys.argv) > 1:
    output = pathlib.Path(sys.argv[1])
else:
    metadata = (root / "_meta.lua").read_text(encoding="utf-8")
    match = re.search(r'^\s*version\s*=\s*"([0-9]+\.[0-9]+\.[0-9]+)"\s*,', metadata, re.MULTILINE)
    if not match:
        raise SystemExit('Expected version = "X.Y.Z", in _meta.lua.')
    output = root / "dist" / f"readwisebooks-{match[1]}.zip"
output.parent.mkdir(parents=True, exist_ok=True)
with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED) as archive:
    for name in ("_meta.lua", "main.lua", "readwisebooks_http.lua", "readwisebooks_history.lua", "readwisebooks_source.lua", "readwisebooks_sync.lua", "readwisebooks_worker.lua", "readwisebooks_settings.lua", "readwisebooks_upload.lua", "README.md", "LICENSE"):
        archive.write(root / name, "readwisebooks.koplugin/" + name)
print(output)
