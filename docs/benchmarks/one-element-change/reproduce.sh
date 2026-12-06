#!/bin/sh
# Reproduce the #109 one-element-change comparison.
#
# Needs Linux x86-64 with the pinned Odin compiler (./scripts/odin.sh) and the
# native prerequisites in docs/first-app.md, Python 3.10+, Git and pkg-config.
# Alternates ROUNDS rounds of the unmodified (full repaint) build and the
# measurement-only skip build (paint only the changed shape), one fresh process per scene and build,
# SAMPLES warmed samples per workload per round, so both builds see the same
# machine conditions.
#
# OUT must not exist yet (default: a new timestamped directory under build/);
# nothing is ever deleted. The skip patch is applied only for its build
# and reverse-applied afterwards, also on error or interrupt, and only while
# this script knows it applied it; other edits in the checkout are untouched.
set -eu
cd "$(git rev-parse --show-toplevel)"
ROUNDS=${ROUNDS:-3}
SAMPLES=${SAMPLES:-36}
OUT=${OUT:-build/one-element-change-$(date +%Y%m%d-%H%M%S)}
PATCH=docs/benchmarks/one-element-change/paint-only-changed.patch
if [ -e "$OUT" ]; then
	echo "$OUT already exists; choose a new OUT directory" >&2
	exit 1
fi
if ! git apply -p1 --check "$PATCH"; then
	echo "the skip patch does not apply to this checkout" >&2
	exit 1
fi
mkdir -p "$OUT"

applied=0
unapply() {
	if [ "$applied" = 1 ]; then
		git apply -p1 -R "$PATCH"
		applied=0
	fi
}
trap unapply EXIT
trap 'unapply; exit 130' INT TERM

r=1
while [ "$r" -le "$ROUNDS" ]; do
	python3 scripts/benchmark-frames.py --runs 1 --samples "$SAMPLES" --out "$OUT/full-$r"
	git apply -p1 "$PATCH"
	applied=1
	python3 scripts/benchmark-frames.py --runs 1 --samples "$SAMPLES" --out "$OUT/bound-$r" \
		--define DAGDA_BENCH_PAINT_ONLY_ID1=true
	unapply
	r=$((r + 1))
done
python3 docs/benchmarks/one-element-change/analyze.py "$OUT"/full-*/samples.csv \
	--compare "$OUT"/bound-*/samples.csv
echo "samples in $OUT"
