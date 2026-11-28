#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Derived from aml/build.sh in nimo-axis-linux-fixes (GPL-2.0-or-later).
#
# Compile epwr-fixed.asl and embed the resulting AML in ../epwr-fixed.h.
# Needs acpica (iasl) and xxd.
#
# The generated header is committed so that DKMS builds do not need iasl
# installed; run this only when the .asl changes.

set -e
cd "$(dirname "$0")"

iasl -p epwr-fixed epwr-fixed.asl

size=$(wc -c < epwr-fixed.aml)

{
	echo '/* SPDX-License-Identifier: GPL-2.0-or-later */'
	echo '/* Generated from aml/epwr-fixed.asl by aml/build.sh. Do not edit. */'
	xxd -i -n emd_epwr_ssdt epwr-fixed.aml |
		sed 's/^unsigned char/static const unsigned char/; s/^unsigned int/static const unsigned int/'
} > ../epwr-fixed.h

rm -f epwr-fixed.aml

echo "wrote ../epwr-fixed.h ($size bytes of AML)"
