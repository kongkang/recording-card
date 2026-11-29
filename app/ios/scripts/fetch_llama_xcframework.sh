#!/usr/bin/env bash
set -euo pipefail

TAG="${LLAMA_CPP_TAG:-b12823}"
ZIP_NAME="llama-${TAG}-xcframework.zip"
URL="https://github.com/ggml-org/llama.cpp/releases/download/${TAG}/${ZIP_NAME}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
FRAMEWORKS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)/Frameworks"
TARGET_XCFRAMEWORK="${FRAMEWORKS_DIR}/llama.xcframework"
ZIP_PATH="${FRAMEWORKS_DIR}/${ZIP_NAME}"
MARKER_FILE="${TARGET_XCFRAMEWORK}/.llama_tag"

mkdir -p "${FRAMEWORKS_DIR}"

if [ -d "${TARGET_XCFRAMEWORK}" ] && [ -f "${MARKER_FILE}" ] && [ "$(cat "${MARKER_FILE}")" = "${TAG}" ]; then
  echo "llama.xcframework (${TAG}) already present at ${TARGET_XCFRAMEWORK}"
  exit 0
fi

echo "Downloading ${URL}..."
curl -L --fail -C - -o "${ZIP_PATH}" "${URL}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

echo "Extracting ${ZIP_NAME}..."
unzip -q "${ZIP_PATH}" -d "${TMP_DIR}"

FOUND_XC="$(find "${TMP_DIR}" -maxdepth 3 -type d -name 'llama.xcframework' | head -n 1)"
if [ -z "${FOUND_XC}" ] || [ ! -d "${FOUND_XC}" ]; then
  echo "error: llama.xcframework not found inside ${ZIP_NAME}" >&2
  exit 1
fi

rm -rf "${TARGET_XCFRAMEWORK}"
mv "${FOUND_XC}" "${TARGET_XCFRAMEWORK}"
printf '%s\n' "${TAG}" > "${MARKER_FILE}"
rm -f "${ZIP_PATH}"

echo "Installed ${TARGET_XCFRAMEWORK} (${TAG})"
