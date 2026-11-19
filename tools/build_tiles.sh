#!/bin/bash
# Build Detour tiles in a memory-capped scope: build_tiles.sh [threads] [maps...] (default: both continents).
cd "$(dirname "$0")/../data"
threads=${1:-12}
shift
for m in ${@:-Azeroth Kalimdor}; do
	mkdir -p nav/$m
	systemd-run --user --scope -q -p MemoryMax=16G -p MemorySwapMax=0 nice -n 19 ../build/navbuild tiles geo/$m nav/$m $threads
done
