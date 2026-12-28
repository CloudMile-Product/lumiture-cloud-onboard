#!/usr/bin/env bash
# Maintainers: build dist/released-package.zip (code + Linux dependencies) and azuredeploy.json. Needs uv, zip and az.
set -euo pipefail
cd "$(dirname "$0")"
STAGE=$(mktemp -d); trap 'rm -rf "$STAGE"' EXIT
cp ../function_app.py ../splitter.py ../azure_io.py ../host.json ../requirements.txt "$STAGE"/
uv pip install -q --python-version 3.12 --python-platform x86_64-manylinux_2_28 --only-binary :all: \
  --target "$STAGE/.python_packages/lib/site-packages" -r ../requirements.txt
mkdir -p dist; rm -f dist/released-package.zip
(cd "$STAGE" && zip -qr "$OLDPWD/dist/released-package.zip" . -x '*/__pycache__/*' '.python_packages/lib/site-packages/bin/*')
az bicep build --file main.bicep --outfile azuredeploy.json
ls -lh dist/released-package.zip azuredeploy.json
shasum -a 256 dist/released-package.zip  # list it in the release notes
