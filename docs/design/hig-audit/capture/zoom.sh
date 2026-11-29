#!/bin/bash
# zoom.sh in.png out.png x y w h factor  (crop then enlarge with nearest-ish scaling)
in=$1; out=$2; x=$3; y=$4; w=$5; h=$6; f=${7:-3}
sips -c $h $w --cropOffset $y $x "$in" --out "$out" >/dev/null 2>&1
sips --resampleWidth $((w * f)) "$out" >/dev/null 2>&1
