#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SDK_DIR="${ZEPHYR_SDK_INSTALL_DIR:-/home/user/.opt/zephyr-sdk-0.17.4}"
BOARD="${BOARD:-xiao_ble/nrf52840/zmk}"
BOARD_FILE="${BOARD//\//_}"
CONFIG_DIR="${ZMK_CONFIG:-$ROOT_DIR/config}"
BUILD_ROOT="${BUILD_ROOT:-$ROOT_DIR/build}"
FIRMWARE_DIR="${FIRMWARE_DIR:-$ROOT_DIR/firmware}"
ZEPHYR_BASE="${ZEPHYR_BASE:-$ROOT_DIR/zephyr}"
ZEPHYR_PACKAGE_DIR="$ZEPHYR_BASE/share/zephyr-package/cmake"
SIDES=("left" "right")
DO_UPDATE=0
DO_PY_DEPS=0
DO_BUILD=1
PRISTINE=auto
VENV_DIR="${VENV_DIR:-$ROOT_DIR/.venv-zmk}"
WEST_BIN=""

usage() {
  cat <<EOF
Usage: $0 [options]

Offline by default. It checks the local ZMK workspace and builds only if the
dependencies already exist.

Options:
  --check-only         Check tools and workspace, then exit.
  --update            Run west update. This needs network; use later.
  --python-deps       Create/recreate a local west + Python environment in
                      .venv-zmk and install Zephyr's base requirements.
                      This may need network unless your pip cache is warm.
  --left              Build only the left half.
  --right             Build only the right half.
  --board NAME        Override board target. Default: xiao_ble.
  --sdk PATH          Override Zephyr SDK path.
  --pristine MODE     west pristine mode: auto, always, never. Default: auto.
  -h, --help          Show this help.

Useful environment overrides:
  ZEPHYR_SDK_INSTALL_DIR, BOARD, ZMK_CONFIG, BUILD_ROOT, FIRMWARE_DIR,
  WEST, VENV_DIR

The script uses, in order: $WEST, .venv-zmk/bin/west, `west` from PATH,
then $HOME/.local/bin/west. Missing Python modules in the west environment are
reported with the exact command needed to install them.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check-only)
      DO_BUILD=0
      shift
      ;;
    --update)
      DO_UPDATE=1
      shift
      ;;
    --python-deps)
      DO_PY_DEPS=1
      shift
      ;;
    --left)
      SIDES=("left")
      shift
      ;;
    --right)
      SIDES=("right")
      shift
      ;;
    --board)
      BOARD="$2"
      shift 2
      ;;
    --sdk)
      SDK_DIR="$2"
      shift 2
      ;;
    --pristine)
      PRISTINE="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

need_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing required command: $1" >&2
    return 1
  fi
}

find_west() {
  local candidate
  for candidate in \
    "${WEST:-}" \
    "$VENV_DIR/bin/west" \
    "$(command -v west 2>/dev/null || true)" \
    "${HOME:-}/.local/bin/west" \
    "/home/user/.local/bin/west"; do
    if [[ -n "$candidate" && -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

west_python() {
  local shebang interp
  shebang="$(head -n 1 "$WEST_BIN" 2>/dev/null || true)"
  if [[ "$shebang" == '#!'* ]]; then
    # shellcheck disable=SC2086
    set -- ${shebang#\#!}
    interp="$1"
    if [[ -x "$interp" ]]; then
      printf '%s\n' "$interp"
      return 0
    fi
  fi
  command -v python3
}

check_west_python_deps() {
  local py missing=()
  py="$(west_python)"
  for module in elftools yaml pykwalify; do
    if ! "$py" -c "import $module" >/dev/null 2>&1; then
      missing+=("$module")
    fi
  done
  if (( ${#missing[@]} > 0 )); then
    cat >&2 <<EOF
The Python environment used by west ($py) is missing: ${missing[*]}

Fix it with either:

  $0 --python-deps --check-only

or install just what is missing:

  $py -m pip install $(printf '%s ' "${missing[@]}")
EOF
    exit 1
  fi
}

repair_dependency_tree() {
  local repo deleted=() repos=()
  # Restore only files that were deleted from tracked checkouts. Deletions are
  # recoverable from git and always break the build (for example a missing
  # zephyr/drivers/sensor/nordic/temp/Kconfig), unlike local modifications.
  mapfile -t repos < <("$WEST_BIN" list -f '{abspath}' 2>/dev/null || true)
  if (( ${#repos[@]} == 0 )); then
    repos=("$ZEPHYR_BASE" "$ROOT_DIR/zmk")
  fi
  for repo in "${repos[@]}"; do
    if [[ ! -d "$repo/.git" ]]; then
      continue
    fi
    mapfile -t deleted < <(git -C "$repo" ls-files -d)
    if (( ${#deleted[@]} > 0 )); then
      echo "Restoring ${#deleted[@]} deleted tracked file(s) in $repo"
      git -C "$repo" checkout -- "${deleted[@]}"
    fi
  done
}

echo "Repo:      $ROOT_DIR"
echo "Config:    $CONFIG_DIR"
echo "SDK:       $SDK_DIR"
echo "Zephyr:    $ZEPHYR_BASE"
echo "Board:     $BOARD"

need_cmd cmake
need_cmd ninja
need_cmd python3

if [[ ! -d "$SDK_DIR" ]]; then
  echo "Zephyr SDK directory does not exist: $SDK_DIR" >&2
  exit 1
fi

export ZEPHYR_SDK_INSTALL_DIR="$SDK_DIR"
export ZEPHYR_TOOLCHAIN_VARIANT=zephyr

if [[ "$DO_PY_DEPS" -eq 1 ]]; then
  echo "Installing west and Zephyr Python requirements into $VENV_DIR..."
  python3 -m venv "$VENV_DIR"
  "$VENV_DIR/bin/python" -m pip install --upgrade pip
  req_args=()
  if [[ -f "$ZEPHYR_BASE/scripts/requirements-base.txt" ]]; then
    req_args+=(-r "$ZEPHYR_BASE/scripts/requirements-base.txt")
  fi
  if [[ -f "$ROOT_DIR/zmk/app/requirements.txt" ]]; then
    req_args+=(-r "$ROOT_DIR/zmk/app/requirements.txt")
  fi
  "$VENV_DIR/bin/python" -m pip install west "${req_args[@]}"
fi

if ! WEST_BIN="$(find_west)"; then
  cat >&2 <<EOF
Could not find a west executable.

Looked for \$WEST, $VENV_DIR/bin/west, west on PATH, and
\$HOME/.local/bin/west.

To create a self-contained local environment (needs network once):

  $0 --python-deps --check-only
EOF
  exit 1
fi

echo "West:      $WEST_BIN"

if [[ ! -d "$ROOT_DIR/.west" ]]; then
  echo "Initializing west workspace from local manifest..."
  (cd "$ROOT_DIR" && "$WEST_BIN" init -l "$CONFIG_DIR")
fi

if [[ "$DO_UPDATE" -eq 1 ]]; then
  echo "Running west update. This can download several repositories."
  (cd "$ROOT_DIR" && "$WEST_BIN" update)
fi

if [[ ! -f "$ROOT_DIR/zmk/app/CMakeLists.txt" ]]; then
  cat >&2 <<EOF
ZMK sources are not present yet.

This script did not fetch anything because it is offline by default.
When you have a better connection, run:

  $0 --update --check-only

Then optionally install Python deps:

  $0 --python-deps --check-only

After that, build with:

  $0
EOF
  exit 1
fi

if [[ ! -f "$ZEPHYR_PACKAGE_DIR/ZephyrConfig.cmake" ]]; then
  cat >&2 <<EOF
Zephyr is not present or is incomplete.

Expected:

  $ZEPHYR_PACKAGE_DIR/ZephyrConfig.cmake

When you have connectivity, refresh the workspace:

  $0 --update --check-only
EOF
  exit 1
fi

export ZEPHYR_BASE
export CMAKE_PREFIX_PATH="$ZEPHYR_PACKAGE_DIR${CMAKE_PREFIX_PATH:+:$CMAKE_PREFIX_PATH}"

check_west_python_deps
repair_dependency_tree

if [[ "$DO_BUILD" -eq 0 ]]; then
  echo "Check complete."
  exit 0
fi

mkdir -p "$FIRMWARE_DIR"

for side in "${SIDES[@]}"; do
  shield="totem_${side}"
  build_dir="$BUILD_ROOT/$shield"
  echo "Building $shield..."
  (cd "$ROOT_DIR" && "$WEST_BIN" build \
    -s "$ROOT_DIR/zmk/app" \
    -d "$build_dir" \
    -b "$BOARD" \
    -p "$PRISTINE" \
    -- \
    -DZephyr_DIR="$ZEPHYR_PACKAGE_DIR" \
    -DSHIELD="$shield" \
    -DZMK_CONFIG="$CONFIG_DIR")

  uf2="$build_dir/zephyr/zmk.uf2"
  if [[ -f "$uf2" ]]; then
    cp "$uf2" "$FIRMWARE_DIR/${shield}-${BOARD_FILE}-zmk.uf2"
    echo "Wrote $FIRMWARE_DIR/${shield}-${BOARD_FILE}-zmk.uf2"
  else
    echo "Build completed, but UF2 was not found at $uf2" >&2
    exit 1
  fi
done
