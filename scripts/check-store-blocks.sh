#!/usr/bin/env bash
# check-store-blocks.sh <manifest.tsv> <store list: name TAB size>
# Every block a client manifest lists must be in the block store, and the blocks of each file must add up to the file's
# size; otherwise a fresh install can never be assembled. Exit 0 = fine, 1 = wrong (the files are printed).
set -eu
awk -F'\t' '
  FILENAME==ARGV[1] { size[$1]=$2; next }
  $1=="" || $4=="" || $4=="-" { if ($3+0 > 0) { print "X no blocks: " $1; bad++ } next }
  { files++; n=split($4,b,","); sum=0; miss=""
    for (i=1;i<=n;i++) { if (!(b[i] in size)) miss=miss " " b[i]; else sum+=size[b[i]] }
    if (miss!="") { print "X not in the store: " $1 " ->" miss; bad++ }
    else if (sum!=$3) { printf "X %s: %d block(s) add up to %.0f bytes, the file has %.0f\n", $1, n, sum, $3; bad++ } }
  END { if (!files) { print "X empty manifest"; exit 1 } if (bad) exit 1; print "blocks OK: " files " files" }' "$2" "$1"
