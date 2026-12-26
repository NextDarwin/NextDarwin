#!/bin/sh
# SPDX-License-Identifier: MIT
# gen-dcn401-sh-mask.sh SH_MASK FILE.i...: the fields of SH_MASK still named in FILE.i, the dcn401
# sources preprocessed against an empty include/dcn/dcn_4_1_0_sh_mask.h
set -eu

if [ $# -lt 2 ]; then
	echo "usage: $0 SH_MASK FILE.i..." >&2
	exit 1
fi
amd=$1
shift
used=$(mktemp)
trap 'rm -f "$used"' EXIT

# identifiers outside string literals
sed -E 's/"([^"\\]|\\.)*"//g' "$@" | grep -oE '[A-Za-z_][A-Za-z0-9_]*' | sort -u > "$used"
sum=$(sha256sum "$amd" | cut -d' ' -f1)

cat <<EOF
// SPDX-License-Identifier: MIT
// dcn 4.1.0 register fields used by dcn401, from dcn_4_1_0_sh_mask.h
// sha256 $sum, see gen-dcn401-sh-mask.sh
#ifndef _dcn_4_1_0_SH_MASK_HEADER
#define _dcn_4_1_0_SH_MASK_HEADER
EOF
awk -v used="$used" '
BEGIN {
	while ((getline n < used) > 0)
		want[n] = 1
}
/^\/\/[A-Za-z0-9_]+[ \t\r]*$/ {
	reg = $0
	sub(/[ \t\r]+$/, "", reg)
	next
}
$1 == "#define" && ($2 in want) {
	if (reg != last) {
		printf "\n%s\n", reg
		last = reg
	}
	printf "#define %s %s\n", $2, $3
}' "$amd"
printf '\n#endif\n'
