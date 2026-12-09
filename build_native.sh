#!/usr/bin/env bash
# Builds the Cryptomator CLI as an Oracle GraalVM (GFTC) native executable with G1 GC, PGO, and -O3.
# Usage: build_native.sh <JAVA_HOME> <bundle.jar> <output-binary> [mainClass]
#
# Environment overrides (distinguishing unset = default vs empty VAR= = omit/disable):
#   NATIVE_MARCH  Target CPU baseline (default: armv8.1-a+aes on AArch64, haswell on AMD64)
#   NATIVE_OPT    Optimization flag (default: -O3)
#   NATIVE_GC     GC name (default: G1 on Linux x86_64/aarch64 and macOS arm64; unset elsewhere)
#   NATIVE_PGO    PGO mode: 'auto' (default, instrument -> train -> optimize), 'off'/'' (disable),
#                 or comma-separated path(s) to pre-collected .iprof profile file(s)
#   NATIVE_XMX    Max heap for native-image JVM (default: unset, uses native-image ergonomic sizing)
set -euo pipefail

JAVA_HOME="${1:?JAVA_HOME missing}"
BUNDLE_JAR="${2:?bundle jar missing}"
OUTPUT="${3:?output path missing}"
MAIN_CLASS="${4:-org.cryptomator.cli.CryptomatorCli}"

if [ -d "${OUTPUT}" ]; then
  echo "Output path is an existing directory: ${OUTPUT}" >&2
  exit 1
fi

NATIVE_IMAGE="${JAVA_HOME}/bin/native-image"
if [ ! -x "${NATIVE_IMAGE}" ]; then
  echo "native-image not found at ${NATIVE_IMAGE}; set JAVA_HOME to an Oracle GraalVM (GFTC) installation." >&2
  exit 1
fi

HERE="$(cd "$(dirname "$0")" && pwd)"
METADATA_B64="${HERE}/src/main/resources/META-INF/native-image/org.cryptomator/cli/reachability-metadata.json.gz.b64"
EXTRA_CP=""
UNAME_S="$(uname -s)"
UNAME_M="$(uname -m)"

# AArch64 default is armv8.1-a, and AMD64 default is x86-64-v3; NEITHER enables hardware
# AES/CLMUL crypto extensions. Without them AES-GCM falls back to software (~40-60 MiB/s per core
# instead of >500 MiB/s). Use armv8.1-a+aes on AArch64 and haswell (= x86-64-v3 + AES + CLMUL)
# on AMD64. Distinguish an unset NATIVE_MARCH (apply the architecture default) from an explicitly
# empty NATIVE_MARCH= (omit -march and use native-image's built-in default).
if [ "${NATIVE_MARCH+x}" = "x" ]; then
  MARCH="${NATIVE_MARCH}"
else
  MARCH=""
  case "${UNAME_M}" in
    aarch64|arm64) MARCH="armv8.1-a+aes" ;;
    x86_64|amd64)  MARCH="haswell" ;;
  esac
fi

if [ "${NATIVE_OPT+x}" = "x" ]; then
  OPT="${NATIVE_OPT}"
else
  OPT="-O3"
fi

if [ "${NATIVE_GC+x}" = "x" ]; then
  GC="${NATIVE_GC}"
else
  GC=""
  case "${UNAME_S}:${UNAME_M}" in
    Linux:x86_64|Linux:amd64|Linux:aarch64|Linux:arm64|Darwin:arm64|Darwin:aarch64)
      GC="G1"
      ;;
  esac
fi

if [ "${NATIVE_PGO+x}" = "x" ]; then
  PGO="${NATIVE_PGO}"
else
  PGO="auto"
fi
if [ -z "${PGO}" ]; then
  PGO="off"
fi

if [ "${NATIVE_XMX+x}" = "x" ]; then
  XMX="${NATIVE_XMX}"
else
  XMX=""
fi

# Verify Oracle GraalVM (GFTC) capabilities before starting a multi-minute image build.
if [ "${GC}" = "G1" ] || [ "${PGO}" != "off" ]; then
  NI_HELP="$("${NATIVE_IMAGE}" --help 2>&1)"
  if [ "${GC}" = "G1" ] && ! printf '%s\n' "${NI_HELP}" | grep -q "'G1':"; then
    echo "error: --gc=G1 is not supported by ${NATIVE_IMAGE}." >&2
    echo "       G1 GC requires Oracle GraalVM (GFTC) on Linux x86_64/aarch64 or macOS arm64." >&2
    echo "       To build with GraalVM CE or Serial GC, set NATIVE_GC=serial (or NATIVE_GC=)." >&2
    exit 1
  fi
  if [ "${PGO}" != "off" ] && ! printf '%s\n' "${NI_HELP}" | grep -q -- "--pgo-instrument"; then
    echo "error: --pgo is not supported by ${NATIVE_IMAGE}." >&2
    echo "       Profile-guided optimization requires Oracle GraalVM (GFTC)." >&2
    echo "       To build with GraalVM CE without PGO, set NATIVE_PGO=off (and NATIVE_GC=serial)." >&2
    exit 1
  fi
fi

OUTPUT_DIR="$(dirname "${OUTPUT}")"
BINARY_NAME="$(basename "${OUTPUT}")"
mkdir -p "${OUTPUT_DIR}"

# The reachability metadata is ~170 kB plain, so the repository keeps a base64-wrapped gzip of it.
# Unwrap and decompress it beside the output binary and pass the directory as an additional classpath entry.
if [ -f "${METADATA_B64}" ]; then
  METADATA_ROOT="${OUTPUT_DIR}/native-metadata"
  mkdir -p "${METADATA_ROOT}/META-INF/native-image/org.cryptomator/cli"
  base64 -d < "${METADATA_B64}" | gzip -dc > "${METADATA_ROOT}/META-INF/native-image/org.cryptomator/cli/reachability-metadata.json"
  EXTRA_CP=":${METADATA_ROOT}"
fi

run_native_image() {
  local out_path="$1"
  shift
  local cmd=(
    "${NATIVE_IMAGE}"
    -cp "${BUNDLE_JAR}${EXTRA_CP}"
    -o "${out_path}"
  )
  if [ -n "${XMX}" ]; then
    cmd+=("-J-Xmx${XMX}")
  fi
  if [ -n "${MARCH}" ]; then
    cmd+=("-march=${MARCH}")
  fi
  if [ -n "${GC}" ]; then
    cmd+=("--gc=${GC}")
  fi
  if [ "$#" -gt 0 ]; then
    cmd+=("$@")
  fi
  cmd+=(
    -H:+UnlockExperimentalVMOptions
    -H:+ForeignAPISupport
    -H:+ReportExceptionStackTraces
    --enable-url-protocols=http
    --enable-native-access=ALL-UNNAMED
    --initialize-at-build-time=org.cryptomator.cli.LazyCryptoFileSystemProvider
    "${MAIN_CLASS}"
  )
  "${cmd[@]}"
}

# Active PGO training state for trap cleanup.
PGO_WORK_DIR=""
PGO_MOUNT_PID=""
PGO_FUSE_MNT=""
PGO_INSTRUMENTED_BIN=""
PGO_PROFILES=""

unmount_fuse() {
  local mnt="$1"
  if [ -z "${mnt}" ]; then
    return 0
  fi
  if command -v fusermount3 >/dev/null 2>&1; then
    fusermount3 -u -z "${mnt}" 2>/dev/null || true
  elif command -v fusermount >/dev/null 2>&1; then
    fusermount -u -z "${mnt}" 2>/dev/null || true
  fi
}

cleanup_pgo() {
  if [ -n "${PGO_MOUNT_PID}" ] && kill -0 "${PGO_MOUNT_PID}" 2>/dev/null; then
    kill -TERM "${PGO_MOUNT_PID}" 2>/dev/null || true
    wait "${PGO_MOUNT_PID}" 2>/dev/null || true
  fi
  PGO_MOUNT_PID=""
  unmount_fuse "${PGO_FUSE_MNT}"
  PGO_FUSE_MNT=""
  if [ -n "${PGO_WORK_DIR}" ] && [ -d "${PGO_WORK_DIR}" ]; then
    rm -rf "${PGO_WORK_DIR}"
  fi
  PGO_WORK_DIR=""
  if [ -n "${PGO_INSTRUMENTED_BIN}" ] && [ -f "${PGO_INSTRUMENTED_BIN}" ]; then
    rm -f "${PGO_INSTRUMENTED_BIN}"
  fi
  PGO_INSTRUMENTED_BIN=""
}

wait_for_mount() {
  local pid="$1"
  local log_file="$2"
  local max_ticks="${3:-300}"
  local i=0
  while [ "${i}" -lt "${max_ticks}" ]; do
    if grep -q "Unlocked and mounted vault successfully to " "${log_file}" 2>/dev/null; then
      return 0
    fi
    if ! kill -0 "${pid}" 2>/dev/null; then
      return 1
    fi
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

stop_mount() {
  local pid="$1"
  local i=0
  if ! kill -0 "${pid}" 2>/dev/null; then
    wait "${pid}" 2>/dev/null || true
    return 0
  fi
  kill -TERM "${pid}" 2>/dev/null || true
  while [ "${i}" -lt 150 ]; do
    if ! kill -0 "${pid}" 2>/dev/null; then
      wait "${pid}" 2>/dev/null || true
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done
  kill -KILL "${pid}" 2>/dev/null || true
  wait "${pid}" 2>/dev/null || true
  return 1
}

# FallbackMounter works unprivileged on every OS, profiles cryptofs/cryptolib/Jetty,
# and seeds encrypted files in the vault so the subsequent FUSE training reads uncached data.
train_webdav() {
  local instrumented_bin="$1"
  local vault_dir="$2"
  local payload="$3"
  local webdav_iprof="$4"
  local webdav_log="${PGO_WORK_DIR}/webdav.log"
  local pids=()
  local pid idx pass mount_url

  if ! command -v curl >/dev/null 2>&1; then
    echo "warning: curl not found; skipping WebDAV PGO training." >&2
    return 0
  fi

  rm -f "${webdav_iprof}"
  PGO_VAULT_PW="pgo-training-passphrase" \
    "${instrumented_bin}" -XX:ProfilesDumpFile="${webdav_iprof}" \
    unlock --password:env=PGO_VAULT_PW \
    --mounter=org.cryptomator.frontend.webdav.mount.FallbackMounter \
    "${vault_dir}" >"${webdav_log}" 2>&1 &
  PGO_MOUNT_PID="$!"

  if ! wait_for_mount "${PGO_MOUNT_PID}" "${webdav_log}" 300; then
    echo "warning: WebDAV PGO training mount did not become ready; see log:" >&2
    cat "${webdav_log}" >&2 || true
    stop_mount "${PGO_MOUNT_PID}" || true
    PGO_MOUNT_PID=""
    return 0
  fi

  mount_url="$(sed -n 's/.*Unlocked and mounted vault successfully to \([^[:space:]]*\).*/\1/p' "${webdav_log}" | head -n 1)"
  mount_url="${mount_url%/}"

  curl -fsS --noproxy '*' -X MKCOL "${mount_url}/bench" >/dev/null
  for idx in 1 2 3 4; do
    curl -fsS --noproxy '*' -T "${payload}" "${mount_url}/bench/file-${idx}.bin" >/dev/null &
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do wait "${pid}"; done

  for pass in 1 2; do
    pids=()
    for idx in 1 2 3 4; do
      curl -fsS --noproxy '*' "${mount_url}/bench/file-${idx}.bin" -o /dev/null &
      pids+=("$!")
    done
    for pid in "${pids[@]}"; do wait "${pid}"; done
  done

  curl -fsS --noproxy '*' -X MKCOL "${mount_url}/small" >/dev/null
  for idx in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    printf 'pgo-small-file-%s\n' "${idx}" | curl -fsS --noproxy '*' -T - "${mount_url}/small/f-${idx}.txt" >/dev/null
  done
  curl -fsS --noproxy '*' -X PROPFIND -H 'Depth: 1' "${mount_url}/small/" -o /dev/null
  for idx in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    curl -fsS --noproxy '*' "${mount_url}/small/f-${idx}.txt" -o /dev/null
    curl -fsS --noproxy '*' -X DELETE "${mount_url}/small/f-${idx}.txt" >/dev/null
  done

  stop_mount "${PGO_MOUNT_PID}" || true
  PGO_MOUNT_PID=""
}

# Exercises multithreaded fuse_loop_mt, jfuse FFM upcalls/downcalls, uncached FUSE_READ
# on the files seeded by train_webdav, parallel FUSE_WRITE, and metadata operations.
train_fuse() {
  local instrumented_bin="$1"
  local vault_dir="$2"
  local payload="$3"
  local fuse_iprof="$4"
  local fuse_log="${PGO_WORK_DIR}/fuse.log"
  local pids=()
  local pid idx

  if [ "${UNAME_S}" != "Linux" ] || [ ! -r /dev/fuse ] || [ ! -w /dev/fuse ] \
      || { ! command -v fusermount3 >/dev/null 2>&1 && ! command -v fusermount >/dev/null 2>&1; }; then
    echo "warning: /dev/fuse or fusermount3 unavailable; FUSE PGO training skipped." >&2
    echo "         A WebDAV-only profile leaves jfuse/fuse-nio-adapter cold and regresses FUSE read throughput;" >&2
    echo "         build on a FUSE-capable host, pass NATIVE_PGO=<fuse.iprof>, or set NATIVE_PGO=off." >&2
    return 0
  fi

  PGO_FUSE_MNT="${PGO_WORK_DIR}/mnt"
  mkdir -p "${PGO_FUSE_MNT}"
  rm -f "${fuse_iprof}"

  PGO_VAULT_PW="pgo-training-passphrase" \
    "${instrumented_bin}" -XX:ProfilesDumpFile="${fuse_iprof}" \
    unlock --password:env=PGO_VAULT_PW \
    --mounter=org.cryptomator.frontend.fuse.mount.LinuxFuseMountProvider \
    --mountPoint="${PGO_FUSE_MNT}" \
    "${vault_dir}" >"${fuse_log}" 2>&1 &
  PGO_MOUNT_PID="$!"

  if ! wait_for_mount "${PGO_MOUNT_PID}" "${fuse_log}" 300; then
    echo "warning: FUSE PGO training skipped (mount failed, e.g. missing CAP_SYS_ADMIN)." >&2
    echo "         A WebDAV-only profile leaves jfuse/fuse-nio-adapter cold and regresses FUSE read throughput;" >&2
    echo "         build with CAP_SYS_ADMIN, pass NATIVE_PGO=<fuse.iprof>, or set NATIVE_PGO=off." >&2
    stop_mount "${PGO_MOUNT_PID}" || true
    PGO_MOUNT_PID=""
    unmount_fuse "${PGO_FUSE_MNT}"
    PGO_FUSE_MNT=""
    return 0
  fi

  if [ -d "${PGO_FUSE_MNT}/bench" ]; then
    for idx in 1 2 3 4; do
      cat "${PGO_FUSE_MNT}/bench/file-${idx}.bin" >/dev/null &
      pids+=("$!")
    done
    for pid in "${pids[@]}"; do wait "${pid}"; done
  fi

  mkdir -p "${PGO_FUSE_MNT}/fuse-bench/sub"
  pids=()
  for idx in 1 2 3 4; do
    cp "${payload}" "${PGO_FUSE_MNT}/fuse-bench/w-${idx}.bin" &
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do wait "${pid}"; done

  for idx in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24; do
    printf 'pgo-fuse-small-%s\n' "${idx}" > "${PGO_FUSE_MNT}/fuse-bench/sub/s-${idx}.txt"
  done
  ls -la "${PGO_FUSE_MNT}/fuse-bench/sub" >/dev/null
  for idx in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24; do
    cat "${PGO_FUSE_MNT}/fuse-bench/sub/s-${idx}.txt" >/dev/null
    mv "${PGO_FUSE_MNT}/fuse-bench/sub/s-${idx}.txt" "${PGO_FUSE_MNT}/fuse-bench/sub/r-${idx}.txt"
    rm -f "${PGO_FUSE_MNT}/fuse-bench/sub/r-${idx}.txt"
  done
  rmdir "${PGO_FUSE_MNT}/fuse-bench/sub"

  if ! stop_mount "${PGO_MOUNT_PID}"; then
    unmount_fuse "${PGO_FUSE_MNT}"
  fi
  PGO_MOUNT_PID=""
  PGO_FUSE_MNT=""
}

collect_pgo_profiles() {
  local instrumented_bin="$1"
  local pgo_dir="$2"
  local profiles=()

  PGO_PROFILES=""
  PGO_WORK_DIR="$(mktemp -d "${pgo_dir}/work.XXXXXX")"
  local vault_dir="${PGO_WORK_DIR}/vault"
  local payload="${PGO_WORK_DIR}/payload.bin"
  local discard_iprof="${PGO_WORK_DIR}/discard.iprof"
  local create_iprof="${pgo_dir}/create.iprof"
  local webdav_iprof="${pgo_dir}/webdav.iprof"
  local fuse_iprof="${pgo_dir}/fuse.iprof"
  dd if=/dev/urandom of="${payload}" bs=1048576 count=4 2>/dev/null

  # 1. CLI startup + vault creation (scrypt, CSPRNG, JWT vault config, masterkey)
  rm -f "${create_iprof}"
  "${instrumented_bin}" -XX:ProfilesDumpFile="${discard_iprof}" --version >/dev/null
  "${instrumented_bin}" -XX:ProfilesDumpFile="${discard_iprof}" list-mounters >/dev/null
  PGO_VAULT_PW="pgo-training-passphrase" \
    "${instrumented_bin}" -XX:ProfilesDumpFile="${create_iprof}" \
    create --password:env=PGO_VAULT_PW "${vault_dir}" >/dev/null
  if [ -s "${create_iprof}" ]; then
    profiles+=("${create_iprof}")
  fi

  # 2. WebDAV training (also seeds encrypted files for uncached FUSE reads)
  train_webdav "${instrumented_bin}" "${vault_dir}" "${payload}" "${webdav_iprof}"
  if [ -s "${webdav_iprof}" ]; then
    profiles+=("${webdav_iprof}")
  fi

  # 3. FUSE training on Linux when /dev/fuse and fusermount3/fusermount are available
  train_fuse "${instrumented_bin}" "${vault_dir}" "${payload}" "${fuse_iprof}"
  if [ -s "${fuse_iprof}" ]; then
    profiles+=("${fuse_iprof}")
  fi

  if [ "${#profiles[@]}" -eq 0 ]; then
    echo "error: PGO training produced no .iprof profile files." >&2
    exit 1
  fi

  local IFS=","
  PGO_PROFILES="${profiles[*]}"
}

if [ "${PGO}" = "off" ]; then
  if [ -n "${OPT}" ]; then
    run_native_image "${OUTPUT}" "${OPT}"
  else
    run_native_image "${OUTPUT}"
  fi
  exit 0
fi

if [ "${PGO}" = "auto" ]; then
  trap cleanup_pgo EXIT INT TERM
  PGO_DIR="${OUTPUT_DIR}/pgo"
  mkdir -p "${PGO_DIR}"
  PGO_INSTRUMENTED_BIN="${PGO_DIR}/${BINARY_NAME}-pgo-instrumented"

  echo "[pgo 1/3] Building instrumented native image..." >&2
  run_native_image "${PGO_INSTRUMENTED_BIN}" --pgo-instrument

  echo "[pgo 2/3] Collecting PGO profiles..." >&2
  collect_pgo_profiles "${PGO_INSTRUMENTED_BIN}" "${PGO_DIR}"
  echo "[pgo 2/3] Collected profiles: ${PGO_PROFILES}" >&2

  # Release the instrumented binary and training workspace before the final -O3 build.
  cleanup_pgo
  trap - EXIT INT TERM
else
  # Validate comma-separated pre-collected .iprof file list.
  IFS="," read -r -a PGO_LIST <<< "${PGO}"
  for prof in "${PGO_LIST[@]}"; do
    if [ ! -s "${prof}" ]; then
      echo "error: PGO profile file missing or empty: ${prof}" >&2
      exit 1
    fi
  done
  PGO_PROFILES="${PGO}"
fi

echo "[pgo 3/3] Building optimized native image (${OPT:-default}, GC=${GC:-serial}, PGO=${PGO_PROFILES})..." >&2
if [ -n "${OPT}" ]; then
  run_native_image "${OUTPUT}" "--pgo=${PGO_PROFILES}" "${OPT}"
else
  run_native_image "${OUTPUT}" "--pgo=${PGO_PROFILES}"
fi
