#!/usr/bin/env bash
set -euo pipefail

root=/var/lib/bazel-criu-smoke
image="$RUNNER_TEMP/criu-smoke.img"
bundle="$RUNNER_TEMP/criu-smoke-bundle"
logs="$RUNNER_TEMP/criu-smoke-logs"
mkdir -p "$bundle" "$logs"

prepare() {
  sudo apt-get update -qq
  sudo apt-get install -y -qq build-essential libaio-dev libcap-dev liblz4-dev libnet-dev \
    libnl-3-dev libnl-route-3-dev libprotobuf-c-dev libprotobuf-dev pkg-config \
    protobuf-c-compiler protobuf-compiler python3-protobuf uuid-dev
  local criu_source="$RUNNER_TEMP/criu-source"
  git clone --quiet --depth 1 --branch v4.3 https://github.com/checkpoint-restore/criu.git "$criu_source"
  test "$(git -C "$criu_source" rev-parse HEAD)" = 2b7ac603cda31d015d91c856c34c557cb2300e7d
  make -s -C "$criu_source" -j"$(nproc)" criu
  sudo make -s -C "$criu_source" install-criu PREFIX=/usr/local SBINDIR=/usr/local/bin
  # GitHub's Ubuntu runners restrict the rootless user namespace Bazel needs.
  if [[ -e /proc/sys/kernel/apparmor_restrict_unprivileged_userns ]]; then
    sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
  fi
  unshare --user --map-root-user --mount --pid --fork --mount-proc true
  criu --version
}

bazel_command() {
  timeout -k 5s 90s env -i PATH=/usr/bin:/usr/sbin:/bin HOME="$root/home" \
    TMPDIR="$root/tmp" LANG=C.UTF-8 BAZEL_CRIU_BINARY="$(command -v criu)" \
    "$root/bin/bazel" --nosystem_rc --nohome_rc --noworkspace_rc --criu \
    "--install_base=$root/install" "--output_user_root=$root/user-root" \
    "--output_base=$root/ob" --host_jvm_args=-Xmx768m \
    --host_jvm_args=-XX:ActiveProcessorCount=4 "--host_jvm_args=-Djava.io.tmpdir=$root/tmp" "$@"
}

monotonic_seconds() {
  python3 -c 'import time; print(time.monotonic_ns() // 1_000_000_000)'
}

host_compatibility() {
  uname -m -r
  id -u
  id -g
  criu --version
}

mount_image() {
  sudo mkdir -p "$root"
  sudo mount -o loop "$image" "$root"
  trap cleanup EXIT
}

cleanup() {
  local status=$?
  trap - EXIT
  for file in ob/criu/dump.log ob/criu/restore.log ob/java.log ob/server/jvm.out; do
    if [[ -f "$root/$file" ]]; then
      cp "$root/$file" "$logs/${file//\//-}" || true
    fi
  done
  cd "$RUNNER_TEMP"
  sudo umount "$root" || true
  exit "$status"
}

build_probe() {
  bazel_command build --jobs=4 --incompatible_autoload_externally= //:probe
  test "$(cat bazel-bin/probe.txt)" = "$1"
}

produce() {
  local candidate="$RUNNER_TEMP/criu-candidate"
  local binary="$candidate/bazel-criu-profiler-linux-x86_64"
  test "$(cat "$candidate/SOURCE_SHA")" = "$CANDIDATE_SOURCE_SHA"
  printf '%s  %s\n' "$CANDIDATE_SHA256" "$binary" | sha256sum --check --strict
  truncate -s 1G "$image"
  mkfs.ext4 -q -F "$image"
  mount_image
  sudo chown "$(id -u):$(id -g)" "$root"
  mkdir -p "$root"/{bin,home,tmp,workspace}
  install -m 0755 "$binary" "$root/bin/bazel"
  cd "$root/workspace"
  printf 'module(name = "criu_smoke")\n' >MODULE.bazel
  cat >probe.bzl <<'EOF'
def _probe_impl(ctx):
    out = ctx.actions.declare_file("probe.txt")
    ctx.actions.write(out, ctx.attr.value)
    return [DefaultInfo(files = depset([out]))]

probe = rule(implementation = _probe_impl, attrs = {"value": attr.string()})
EOF
  printf 'load(":probe.bzl", "probe")\nprobe(name = "probe", value = "before")\n' >BUILD.bazel

  # The consumer clock must precede the JVM's startup, not just its checkpoint.
  local uptime
  uptime=$(monotonic_seconds)
  if ((uptime < 210)); then
    sleep "$((210 - uptime))"
  fi
  monotonic_seconds >"$bundle/server-start-clock"
  build_probe before 2>&1 | tee "$logs/build-before.log"

  host_compatibility >"$bundle/host"
  cat /proc/sys/kernel/random/boot_id >"$bundle/boot-id"
  monotonic_seconds >"$bundle/checkpoint-clock"
  bazel_command checkpoint 2>&1 | tee "$logs/checkpoint.log"
  test -s "$root/ob/criu/install-key"
  cp "$root/ob/criu/dump.log" "$logs/ob-criu-dump.log"
  cd "$RUNNER_TEMP"
  sudo umount "$root"
  trap - EXIT

  # Carry the filesystem itself across hosts to preserve inode and time metadata.
  tar --sparse -I 'gzip -1' -cf "$bundle/checkpoint.tar.gz" "${image##*/}"
  (cd "$bundle" && sha256sum checkpoint.tar.gz > checkpoint.sha256)
}

consume() {
  host_compatibility | diff -u "$bundle/host" -
  if [[ $(cat /proc/sys/kernel/random/boot_id) == "$(cat "$bundle/boot-id")" ]]; then
    echo 'Producer and consumer ran on the same host' >&2
    return 1
  fi
  (cd "$bundle" && sha256sum --check --strict checkpoint.sha256)
  tar -xzf "$bundle/checkpoint.tar.gz" -C "$RUNNER_TEMP"
  mount_image
  printf '%s  %s\n' "$CANDIDATE_SHA256" "$root/bin/bazel" | sha256sum --check --strict
  cd "$root/workspace"

  local server_start_clock producer_clock consumer_clock restored_pid reported_pid
  server_start_clock=$(cat "$bundle/server-start-clock")
  producer_clock=$(cat "$bundle/checkpoint-clock")
  consumer_clock=$(monotonic_seconds)
  printf 'Monotonic time: JVM startup %ss, checkpoint %ss, consumer %ss\n' \
    "$server_start_clock" "$producer_clock" "$consumer_clock"
  if ((consumer_clock + 10 >= server_start_clock)); then
    echo 'Consumer clock must be at least 10 seconds behind producer JVM startup' >&2
    return 1
  fi

  bazel_command info server_pid >"$logs/restore.out" 2>"$logs/restore.log" || {
    cat "$logs/restore.log" >&2
    return 1
  }
  cat "$logs/restore.log"
  restored_pid=$(sed -nE 's/.*criu: restored server at host PID ([0-9]+).*/\1/p' "$logs/restore.log")
  reported_pid=$(cat "$logs/restore.out")
  [[ $restored_pid =~ ^[1-9][0-9]*$ && $reported_pid == "$restored_pid" ]]
  if grep -Eq 'falling back to cold startup|Starting local' "$logs/restore.log"; then
    echo 'Bazel fell back to a cold server' >&2
    return 1
  fi

  sed -i 's/value = "before"/value = "after"/' BUILD.bazel
  build_probe after 2>&1 | tee "$logs/build-after.log"
  test "$(bazel_command info server_pid)" = "$restored_pid"
  bazel_command shutdown
  echo "Native cross-host restore and changed-input build passed on PID $restored_pid"
}

case "$1" in
  prepare) prepare ;;
  produce) produce ;;
  consume) consume ;;
  *) exit 2 ;;
esac
