#!/usr/bin/env bash
# Install the BUILT wheel into a fresh venv outside the checkout and smoke-test it, so a packaging
# mistake (process/ text left out, a wrong requires-python, a broken console-script) goes red
# before a release attaches it. Every other test runs from source and cannot see such a mistake.
# Used by .github/workflows/wheel-smoke.yml (PRs, main) and release-wheel.yml (before the release).
#
#   scripts/wheel-smoke.sh [DIST_DIR]      # default: dist/ — build it first with `pipx run build`
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dist="$(cd "${1:-${repo}/dist}" && pwd)"
python="${PYTHON:-python3}"

shopt -s nullglob
wheels=("${dist}"/*.whl)
sdists=("${dist}"/*.tar.gz)
[ "${#wheels[@]}" -eq 1 ] || { echo "wheel-smoke: want exactly one wheel in ${dist}, got ${#wheels[@]}" >&2; exit 1; }
[ "${#sdists[@]}" -eq 1 ] || { echo "wheel-smoke: want exactly one sdist in ${dist}, got ${#sdists[@]}" >&2; exit 1; }
wheel="${wheels[0]}"
sdist="${sdists[0]}"

# What the wheel must hold, read from the SOURCE tree: the pyproject version, its console scripts,
# and every file under allure_behavior_snippets/process/ (a brief added later is covered too).
expect="$(mktemp -d)"
work="$(mktemp -d)"
trap 'rm -rf "${expect}" "${work}"' EXIT
(cd "${repo}/allure_behavior_snippets" && find process -type f | LC_ALL=C sort) > "${expect}/process.txt"
"${python}" -I - "${repo}/pyproject.toml" "${expect}" <<'PY'
import sys, tomllib
meta = tomllib.load(open(sys.argv[1], "rb"))["tool"]["poetry"]
open(f"{sys.argv[2]}/version.txt", "w").write(meta["version"])
open(f"{sys.argv[2]}/scripts.txt", "w").write("".join(f"{k}\n" for k in sorted(meta["scripts"])))
PY
echo "wheel-smoke: $(basename "${wheel}") · expect version $(cat "${expect}/version.txt"), $(wc -l < "${expect}/process.txt") process files, $(wc -l < "${expect}/scripts.txt") console scripts"

# The sdist must carry the process text too (it is attached to the release beside the wheel).
tar -tzf "${sdist}" | sed -n 's#^[^/]*/allure_behavior_snippets/##p' | { grep '^process/.' || true; } \
  | { grep -v '/$' || true; } | LC_ALL=C sort > "${work}/sdist-process.txt"
diff -u "${expect}/process.txt" "${work}/sdist-process.txt" \
  || { echo "wheel-smoke: sdist process/ differs from the source tree" >&2; exit 1; }

# Fresh venv, installed and run from a directory that is not the checkout: nothing in the source
# tree can shadow the installed package.
"${python}" -m venv "${work}/venv"
cd "${work}"
"${work}/venv/bin/python" -m pip install --quiet --disable-pip-version-check "${wheel}"
bin="${work}/venv/bin"

# Every console script pyproject declares must be installed and start.
while read -r script; do
  [ -x "${bin}/${script}" ] || { echo "wheel-smoke: console script ${script} not installed" >&2; exit 1; }
  if [ "${script}" = process-path ]; then
    out="$("${bin}/${script}")" \
      || { echo "wheel-smoke: ${script} failed: installed process/ dir missing (${out:-no output})" >&2; exit 1; }
    echo "  ${script} → ${out}"
  else
    "${bin}/${script}" --help > /dev/null
    echo "  ${script} --help ok"
  fi
done < "${expect}/scripts.txt"

# The installed package itself: imported from the venv, not the checkout; process/ text read through
# importlib.resources and the package's own API; the version is the pyproject version.
"${bin}/python" -I - "${repo}" "${expect}" <<'PY'
import sys
from importlib import metadata, resources
from pathlib import Path

repo, expect = Path(sys.argv[1]), Path(sys.argv[2])
import allure_behavior_snippets as pkg
from allure_behavior_snippets.pack import process_dir

where = Path(pkg.__file__).resolve()
assert repo not in where.parents, f"imported from the checkout: {where}"

want_version = (expect / "version.txt").read_text()
got = {"__version__": pkg.__version__, "dist metadata": metadata.version("allure-behavior-snippets")}
assert all(v == want_version for v in got.values()), f"version mismatch, pyproject {want_version}: {got}"

want_scripts = (expect / "scripts.txt").read_text().split()
eps = sorted(e.name for e in metadata.entry_points(group="console_scripts")
             if e.dist is not None and e.dist.name.replace("_", "-") == "allure-behavior-snippets")
assert eps == want_scripts, f"console scripts {eps} != pyproject {want_scripts}"

root = resources.files("allure_behavior_snippets") / "process"
def walk(node, prefix="process"):
    for child in node.iterdir():
        name = f"{prefix}/{child.name}"
        if child.is_dir():
            yield from walk(child, name)
        elif child.name != "__pycache__":
            yield name
got_files = sorted(walk(root))
want_files = (expect / "process.txt").read_text().split()
missing, extra = sorted(set(want_files) - set(got_files)), sorted(set(got_files) - set(want_files))
assert not missing, f"process/ files missing from the wheel: {missing}"
assert not extra, f"process/ files in the wheel but not in the source tree: {extra}"
for name in want_files:
    text = (root / name.removeprefix("process/")).read_text(encoding="utf-8")
    assert text.strip(), f"{name} is empty in the wheel"
assert "## Rules" in (root / "RULES.md").read_text(encoding="utf-8"), "RULES.md lost its ## Rules section"
assert process_dir().is_dir() and (process_dir() / "RULES.md").is_file(), f"process_dir() → {process_dir()}"
print(f"  import ok: {where.parent} · version {pkg.__version__} · {len(got_files)} process files via importlib.resources")
PY
echo "wheel-smoke: ok"
