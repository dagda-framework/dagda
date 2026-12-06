#!/usr/bin/env bash
# Write raw CSV to stdout. Compiler and test diagnostics go to stderr.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
bench=$(mktemp -d)
trap 'rm -rf "$bench"' EXIT
baseline=bf58dd39bc6fface5bc99c4505e1d55762dc0b20
mkdir "$bench/reference"
git -C "$root" archive "$baseline" | tar -x -C "$bench/reference"
src=dagda/sdlhost
cp "$root/$src/paragraph_bench_test.odin" "$bench/reference/$src/"
# This pinned reference has no counters. Each emitted line visits its
# measurement path; all 128 benchmark paragraphs are nonempty.
awk '
	/run_start := len\(layout.runs\)/ {print "\t\t\tparagraph_bench_measurements += 1"; n++}
	{print}
	END {if (n != 1) exit 1}
' "$bench/reference/$src/styled_text.odin" > "$bench/instrumented.odin"
mv "$bench/instrumented.odin" "$bench/reference/$src/styled_text.odin"

flags=(-build-mode:test -o:speed -define:DAGDA_PARAGRAPH_BENCH=true
       -define:ODIN_TEST_TRACK_MEMORY=false -define:ODIN_TEST_NAMES=sdlhost.paragraph_input_to_frame)
for tree in reference current; do
	dir="$root"
	extra=()
	if [[ $tree == reference ]]; then
		dir="$bench/reference"
		extra=(-define:DAGDA_PARAGRAPH_BASELINE=true)
	fi
	(cd "$dir" && "$root/scripts/odin.sh" build "$src" "-collection:dagda=$dir" "${flags[@]}" "${extra[@]}" "-out:$bench/$tree.bin") >&2
done

export SDL_VIDEODRIVER=dummy SDL_RENDER_DRIVER=software
unset DAGDA_BENCH_FRESH
pin=()
if [[ -n ${DAGDA_BENCH_CPU:-} ]]; then pin=(taskset -c "$DAGDA_BENCH_CPU"); fi
echo 'run,variant,sample,operation,paragraphs_measured,allocation_calls,requested_bytes,input_to_present_us'
orders=('reference spans cache' 'spans cache reference' 'cache reference spans')
for ((i=0; i<${#orders[@]}; i++)); do
	for variant in ${orders[i]}; do
		binary="$bench/current.bin"
		envargs=()
		if [[ $variant == reference ]]; then binary="$bench/reference.bin"; fi
		if [[ $variant == spans ]]; then envargs=(DAGDA_BENCH_FRESH=1); fi
		if ! env "${envargs[@]}" "${pin[@]}" "$binary" > "$bench/log" 2>&1; then
			cat "$bench/log" >&2
			exit 1
		fi
		awk -v run="$((i+1))" -v variant="$variant" '/^[0-9]+,/ {print run "," variant "," $0; n++} END {if (n != 49) exit 1}' "$bench/log"
	done
done
