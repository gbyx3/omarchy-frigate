#!/usr/bin/env bash
# Register this checkout as an Omarchy shell plugin.
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
exec omarchy plugin add "$here" --enable --yes
