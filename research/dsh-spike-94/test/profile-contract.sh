#!/bin/sh
# Profile-contract test of the golos dsh profile (issue #119): the composed
# tree (bundles + spike overlay) must expose ONLY the golos-qa tools to the
# model. Boots nothing: the launcher composes the tree and prints it, and
# test/profile-contract.mjs asserts the row states.
#
#   1. every built-in tool-providing host row is disabled: true;
#   2. every shipped agent preset is overridden to infrastructure-only plugins;
#   3. the golos-qa plugin row is present.
set -eu
cd "$(dirname "$0")/.."

# A fresh dsh profile does not inherit installed plugins, persisted settings
# or credentials from a developer's previous manual session.
profile=$(mktemp -d "${TMPDIR:-/tmp}/golos-profile.XXXXXX")
trap 'rm -rf -- "$profile"' EXIT
dump_profile() {
  env -i PATH="$PATH" HOME="$profile" LANG=en_US.UTF-8 DSH_HOME="$profile/dsh" TMPDIR="$profile" \
    node ./node_modules/@deepseek-ai/dsh/lib/bin.js golos "$@" --dump-config
}
dump_profile --from-default-profile web >/dev/null
dump_profile --patch ./dsh-patch.yml > "$profile/dump"
node test/profile-contract.mjs < "$profile/dump"
