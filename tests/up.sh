#!/bin/sh
# Tests "amber up", which replaces amber with the latest release that has a
# zip for this OS and CPU:
#
#   AMBER=./amber sh tests/up.sh
#
# AMBER_RELEASES_API_URL points it at a fake list of releases on disk: v2 is
# the newest, but its zips haven't been uploaded yet, so v1 is used. The zip
# (for every platform) holds a copy of amber with some bytes added, so the
# replacement can be told apart.

set -eu

: "${AMBER:?set AMBER to the amber binary to test}"

DIR=$(mktemp -d)
trap 'rm -rf "$DIR"' EXIT

mkdir "$DIR/bin"
cp "$AMBER" "$DIR/bin/amber"

# A build that isn't for a release (dev, or dev- and its commit) is only
# replaced with --force.
case $("$DIR/bin/amber" version | cut -d' ' -f1) in
v*-* | v | dev* | '')
	if "$DIR/bin/amber" up > "$DIR/out.txt" 2>&1; then
		exit 1
	fi
	cat "$DIR/out.txt"
	grep -q 'not built for a release' "$DIR/out.txt"
	;;
esac

RELEASES="$DIR/releases"
mkdir -p "$RELEASES/download/v1"
URL="file://$RELEASES"
ASSETS=
for PLATFORM in linux-x86-64 linux-arm64 macos-x86-64 macos-arm64; do
	NAME="amber-$PLATFORM"
	mkdir -p "$DIR/zip/$NAME"
	cp "$AMBER" "$DIR/zip/$NAME/amber"
	echo new >> "$DIR/zip/$NAME/amber"
	(cd "$DIR/zip/$NAME" && zip -q "$RELEASES/download/v1/$NAME.zip" amber)
	ASSETS="$ASSETS${ASSETS:+,}
      {
        \"name\": \"$NAME.zip\",
        \"browser_download_url\": \"$URL/download/v1/$NAME.zip\"
      }"
done
cat > "$RELEASES/releases.json" << EOF
[
  {
    "tag_name": "v2",
    "assets": []
  },
  {
    "tag_name": "v1",
    "assets": [$ASSETS
    ]
  }
]
EOF
export AMBER_RELEASES_API_URL="$URL/releases.json"

"$DIR/bin/amber" up --force | tee "$DIR/out.txt"
grep -q 'Downloading amber-.*(v1)' "$DIR/out.txt"
grep -q 'with amber v1' "$DIR/out.txt"
cmp "$DIR/bin/amber" "$DIR/zip/amber-linux-x86-64/amber"
test -x "$DIR/bin/amber"
test ! -e "$DIR/bin/amber.new"

# A release that can't be downloaded.
rm "$RELEASES/download/v1/"*.zip
if "$DIR/bin/amber" up --force > "$DIR/out.txt" 2>&1; then
	exit 1
else
	code=$?
fi
cat "$DIR/out.txt"
grep -q 'cannot download' "$DIR/out.txt"
test "$code" = 40

# No release has a zip yet.
printf '[{"tag_name": "v2", "assets": []}]' > "$RELEASES/releases.json"
if "$DIR/bin/amber" up --force > "$DIR/out.txt" 2>&1; then
	exit 1
fi
cat "$DIR/out.txt"
grep -q "no release with a zip" "$DIR/out.txt"

echo 'up.sh passed'
