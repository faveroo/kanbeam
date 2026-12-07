"""Check each locked Hex release with its registry checksum and security advisories."""
import concurrent.futures
import json
import tomllib
import urllib.request
from pathlib import Path

manifest = Path(__file__).resolve().parents[1] / "server" / "manifest.toml"
packages = tomllib.loads(manifest.read_text(encoding="utf-8"))["packages"]


def review(pkg):
    name, version = pkg["name"], pkg["version"]
    with urllib.request.urlopen(f"https://hex.pm/api/packages/{name}/releases/{version}", timeout=35) as response:
        release = json.load(response)
    findings = []
    if release["checksum"].upper() != pkg["outer_checksum"]:
        findings.append("checksum mismatch")
    for advisory in release["security_advisories"]:
        findings.append(str(advisory))
    if release.get("retirement"):
        findings.append(str(release["retirement"]))
    return [f"{name} {version}: {finding}" for finding in findings]


with concurrent.futures.ThreadPoolExecutor(max_workers=6) as executor:
    findings = [finding for group in executor.map(review, packages) for finding in group]
if findings:
    raise SystemExit("\n".join(findings))
print(f"Hex verified {len(packages)} checksums and reported no advisories or retired releases.")
