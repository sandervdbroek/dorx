#!/usr/bin/env bash
# Put everything that DORX needs in dorx.zip.
set -euo pipefail
cd "$(dirname "$0")"
rm -rf zip dorx.zip
mkdir -p zip/dorx/ccxdocker/docker zip/dorx/example
cp dorx.bat dorx.ps1 servers.ini.example README.md zip/dorx/
[ ! -f "manual/DORX manual.pdf" ] || cp "manual/DORX manual.pdf" zip/dorx/
cp ccxdocker/ccx-submit ccxdocker/LICENSE zip/dorx/ccxdocker/
cp ccxdocker/docker/ccx-job zip/dorx/ccxdocker/docker/
cp ccxdocker/examples/cantilever.inp zip/dorx/example/
if command -v zip >/dev/null; then
  (cd zip && zip -qr ../dorx.zip dorx)
else
  (cd zip && 7z a -bso0 ../dorx.zip dorx)
fi
rm -rf zip
echo "Made dorx.zip"
