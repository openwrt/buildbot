#!/bin/sh
# Upload build output to S3 with rclone, transferring only what changed.
#
#   s3sync.sh LOCAL_DIR s3://bucket/prefix
#   s3sync.sh LOCAL_DIR s3://bucket/prefix FILES_FROM
#
# The first form compares LOCAL_DIR/sha256sums with the copy in the bucket
# using sha2rsync.pl and uploads new and changed files in parallel, then
# sha256sums and its signatures last, so an aborted run is redone next time.
# Nothing is deleted, stale objects are removed by a cleanup over the bucket.
#
# The second form uploads the files named in FILES_FROM that are missing
# remotely or differ in size, like rsync --size-only.
#
# Endpoint and credentials come from AWS_ENDPOINT_URL, AWS_ACCESS_KEY_ID,
# AWS_SECRET_ACCESS_KEY and AWS_DEFAULT_REGION. A destination that is not an
# s3:// URL is passed to rclone as is.

set -eu

dir=${1%/}
remote=${2%/}
case "$remote" in s3://*) remote=":s3:${remote#s3://}" ;; esac

export RCLONE_S3_PROVIDER=Other
export RCLONE_S3_ENV_AUTH=true
export RCLONE_S3_NO_CHECK_BUCKET=true
export RCLONE_S3_ENDPOINT="${AWS_ENDPOINT_URL:-}"
export RCLONE_S3_REGION="${AWS_DEFAULT_REGION:-}"

copy() {
	rclone copy --transfers 16 --checkers 16 --stats 60s --stats-one-line -v \
		"$@" "$dir/" "$remote/"
}

if [ $# -ge 3 ]; then
	copy --files-from-raw "$3" --size-only --no-traverse
	exit 0
fi

[ -s "$dir/sha256sums" ] || { echo "$dir/sha256sums missing or empty" >&2; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

rclone copyto --retries 1 "$remote/sha256sums" "$tmp/remote-sha256sums" ||
	echo "no remote sha256sums, uploading everything"

"$(dirname "$0")/sha2rsync.pl" "$tmp/remote-sha256sums" "$dir/sha256sums" "$tmp/list"
grep -v '^sha256sums' "$tmp/list" > "$tmp/files" || true
grep '^sha256sums' "$tmp/list" > "$tmp/sums"

copy --files-from-raw "$tmp/files" --no-check-dest --no-traverse
copy --files-from-raw "$tmp/sums" --no-check-dest --no-traverse \
	--header-upload "Content-Type: text/plain"
