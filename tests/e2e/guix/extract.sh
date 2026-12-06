#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copies the kernel, the initrd and the kernel command line of the GRUB entry out of a Guix System
# image, so that QEMU boots them directly with a serial console. Runs in the container of run.sh.
# Usage: extract.sh IMAGE.qcow2 OUTDIR
set -eu

image=$1
outdir=$2
raw=$outdir/disk.raw
trap 'rm -f "$raw"' EXIT INT TERM

qemu-img convert -f qcow2 -O raw -S 4k "$image" "$raw"
start=$(sfdisk -d "$raw" | sed -n 's/.*start= *\([0-9]*\),.*type=83.*/\1/p' | head -n 1)
[ -n "$start" ] || { echo "extract: no Linux partition in $image" >&2; exit 1; }
fs="$raw?offset=$((start * 512))"

cfg=$(debugfs -R "cat /boot/grub/grub.cfg" "$fs" 2>/dev/null)
# shellcheck disable=SC2046
set -- $(printf '%s\n' "$cfg" | sed -n 's/^ *linux *//p' | head -n 1)
kernel=$1
shift
initrd=$(printf '%s\n' "$cfg" | sed -n 's/^ *initrd *//p' | head -n 1)
[ -n "$kernel" ] && [ -n "$initrd" ] || { echo "extract: no linux or initrd line in grub.cfg" >&2; exit 1; }

debugfs -R "dump $kernel $outdir/bzImage" "$fs" 2>/dev/null
debugfs -R "dump $initrd $outdir/initrd" "$fs" 2>/dev/null
[ -s "$outdir/bzImage" ] && [ -s "$outdir/initrd" ] || { echo "extract: cannot copy the kernel or the initrd" >&2; exit 1; }
echo "$*" >"$outdir/cmdline"
