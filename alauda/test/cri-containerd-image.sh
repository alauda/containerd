#!/usr/bin/env bash
# Contract test for the cri-containerd delivery image.
#
# usage: cri-containerd-image.sh <oci-archive> <version> <result-dir>
#
# <oci-archive> is the "type=oci" output of docker buildx for linux/amd64 and
# linux/arm64. <version> is the CONTAINERD_VERSION build argument. The result
# directory receives summary.txt with one "PASS|FAIL <case>" line per case.
#
# Needs bash, jq, tar, docker (with emulation for the foreign architecture).

set -u
set -o pipefail

if [ "$#" -ne 3 ]; then
	echo "usage: $0 <oci-archive> <version> <result-dir>" >&2
	exit 2
fi

ARCHIVE=$1
VERSION=$2
RESULT=$3

mkdir -p "$RESULT"
SUMMARY=$RESULT/summary.txt
: >"$SUMMARY"
FAILED=0
WORK=$(mktemp -d "$RESULT/work.XXXXXX")
IMAGES=()

cleanup() {
	local image
	for image in "${IMAGES[@]:-}"; do
		[ -z "$image" ] || docker rmi -f "$image" >/dev/null 2>&1
	done
	rm -rf "$WORK"
}
trap cleanup EXIT

check() {
	local name=$1
	shift
	if "$@" >"$RESULT/${name//[^a-zA-Z0-9_.-]/_}.log" 2>&1; then
		echo "PASS $name" | tee -a "$SUMMARY"
	else
		echo "FAIL $name" | tee -a "$SUMMARY"
		FAILED=1
	fi
}

blob() { printf '%s/blobs/%s' "$WORK/oci" "$(printf '%s' "$1" | tr ':' '/')"; }

# image-loader rejects every entry that is not a file, directory or symlink,
# and turns hard links into empty files.
layer_entries_supported() {
	local manifest=$1 digest bad
	for digest in $(jq -r '.layers[].digest' "$manifest"); do
		bad=$(tar -tvzf "$(blob "$digest")" | grep -vE '^[-dl]' || true)
		[ -z "$bad" ] || { echo "$digest:"; echo "$bad"; return 1; }
		bad=$(tar -tvzf "$(blob "$digest")" | grep -E ' link to ' || true)
		[ -z "$bad" ] || { echo "$digest hard links:"; echo "$bad"; return 1; }
		bad=$(tar -tzf "$(blob "$digest")" | grep -E '^/|\.\./|\\' || true)
		[ -z "$bad" ] || { echo "$digest names:"; echo "$bad"; return 1; }
	done
}

# image-loader reads gzip layers only.
layers_are_gzip() {
	jq -e '[.layers[].mediaType] | length > 0 and all(test("tar[+.]gzip$"))' "$1"
}

runs_as_root_without_entrypoint() {
	jq -e '((.config.User // "") | IN("", "0", "root")) and ((.config.Entrypoint // []) == []) and ((.config.Cmd // []) == [])' "$1"
}

run_in() {
	local image=$1 arch=$2
	shift 2
	docker run --rm --network none --platform "linux/$arch" "$image" "$@"
}

data_holds_both_tarballs() {
	local image=$1 arch=$2
	diff <(run_in "$image" "$arch" sh -c 'cd /data && ls -1' | sort) <(printf '%s\n' \
		"containerd-linux-amd64-$VERSION.tar.gz" "containerd-linux-arm64-$VERSION.tar.gz")
}

# The command of the CAPA CRI upgrade pod.
capa_cri_bin() {
	local image=$1 arch=$2
	docker run --rm --network none --platform "linux/$arch" --tmpfs /binaries:size=512m "$image" sh -c \
		"cp -f /data/containerd-linux-$arch-$VERSION.tar.gz /binaries/containerd.tgz && test -s /binaries/containerd.tgz"
}

# The command of the CAPA miniMode init containers, also as a non-root user
# that only owns the target volume.
capa_mini_mode() {
	local image=$1 arch=$2 user=$3
	docker run --rm --network none --platform "linux/$arch" --user "$user" \
		--tmpfs /app/provider/baremetal:size=1g,mode=1777 "$image" sh -c \
		"mkdir -p /app/provider/baremetal/target/containerd-$VERSION && cp -r /data/* /app/provider/baremetal/target/containerd-$VERSION && test \$(ls /app/provider/baremetal/target/containerd-$VERSION | wc -l) -eq 2"
}

# The unpack and checksum steps of CAPA upgrade-cri.sh.
tarballs_verify() {
	local image=$1 arch=$2
	docker run --rm --network none --platform "linux/$arch" --tmpfs /work:size=1g,exec "$image" sh -c \
		"set -e; for a in amd64 arm64; do mkdir -p /work/\$a; tar -xzf /data/containerd-linux-\$a-$VERSION.tar.gz --strip-components 1 -C /work/\$a; cd /work/\$a; for f in containerd containerd-shim-runc-v2 ctr runc nerdctl crictl sha512.txt; do test -f \$f; done; sha512sum -c sha512.txt; rm -rf /work/\$a; done"
}

no_network_clients() {
	local image=$1 arch=$2
	run_in "$image" "$arch" sh -c 'for a in nc wget telnet ssl_client; do if busybox --list | grep -qx "$a"; then echo "$a present"; exit 1; fi; done; ! command -v apk'
}

packages_are_static() {
	local image=$1 arch=$2
	run_in "$image" "$arch" sh -c 'set -e; db=/usr/lib/apk/db/installed; test -s $db || db=/lib/apk/db/installed; grep "^P:" $db; grep -qx "P:busybox-static" $db; ! grep -E "^P:(glibc|ld-linux|libcrypto|libssl|openssl|libcrypt1)" $db; grep -qx "ID=wolfi" /etc/os-release'
}

# The host-baseline audit: every account but root has a unique, non-zero UID
# and GID and a nologin shell, and the alpine shutdown accounts are absent.
accounts_audited() {
	local image=$1 arch=$2
	run_in "$image" "$arch" cat /etc/passwd >"$WORK/passwd-$arch" || return 1
	cat "$WORK/passwd-$arch"
	if grep -E '^(halt|shutdown|sync|operator):' "$WORK/passwd-$arch"; then return 1; fi
	awk -F: '$1 != "root" && ($3 == 0 || $4 == 0 || ($7 != "/sbin/nologin" && $7 != "/sbin/false" && $7 != "/bin/false")) { print "bad: " $0; bad = 1 } END { exit bad }' \
		"$WORK/passwd-$arch" || return 1
	[ -z "$(cut -d: -f3 "$WORK/passwd-$arch" | sort | uniq -d)" ]
}

mkdir -p "$WORK/oci"
tar -xf "$ARCHIVE" -C "$WORK/oci" || exit 1

INDEX=$(blob "$(jq -r '.manifests[0].digest' "$WORK/oci/index.json")")
for arch in amd64 arm64; do
	digest=$(jq -r --arg a "$arch" '.manifests[] | select(.platform.os == "linux" and .platform.architecture == $a) | .digest' "$INDEX")
	if [ -z "$digest" ]; then
		echo "FAIL $arch manifest" | tee -a "$SUMMARY"
		FAILED=1
		continue
	fi
	manifest=$(blob "$digest")
	config=$(blob "$(jq -r '.config.digest' "$manifest")")

	check "$arch layer-entries" layer_entries_supported "$manifest"
	check "$arch layer-gzip" layers_are_gzip "$manifest"
	check "$arch image-config" runs_as_root_without_entrypoint "$config"

	image="cri-containerd-contract:$arch-$$"
	mkdir -p "$WORK/$arch"
	jq -c --arg ref "$image" '[{Config: (.config.digest | sub(":"; "/") | "blobs/" + .), RepoTags: [$ref], Layers: [.layers[].digest | sub(":"; "/") | "blobs/" + .]}]' \
		"$manifest" >"$WORK/$arch/manifest.json"
	ln -s "$WORK/oci/blobs" "$WORK/$arch/blobs"
	if ! tar -chf - -C "$WORK/$arch" manifest.json blobs | docker load >"$RESULT/$arch-load.log" 2>&1; then
		echo "FAIL $arch docker-load" | tee -a "$SUMMARY"
		FAILED=1
		continue
	fi
	IMAGES+=("$image")

	check "$arch data" data_holds_both_tarballs "$image" "$arch"
	check "$arch capa-cri-bin" capa_cri_bin "$image" "$arch"
	check "$arch capa-mini-mode-root" capa_mini_mode "$image" "$arch" 0
	check "$arch capa-mini-mode-697" capa_mini_mode "$image" "$arch" 697:697
	check "$arch tarballs" tarballs_verify "$image" "$arch"
	check "$arch no-network-clients" no_network_clients "$image" "$arch"
	check "$arch packages" packages_are_static "$image" "$arch"
	check "$arch accounts" accounts_audited "$image" "$arch"
done

exit "$FAILED"
