#!/bin/sh
# Regression for issues #94, #103 and #119. Local HTTP fixture and temporary SQLite only.
set -eu
cd "$(dirname "$0")/.."
sh test/profile-contract.sh
node test/permission-change.mjs
exec node test/run-mock.mjs
