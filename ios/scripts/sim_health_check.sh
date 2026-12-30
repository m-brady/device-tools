#!/usr/bin/env bash
#
# Run it THROUGH the wrapper (`sim run sim_health_check.sh`)
# so it probes the PATH every other skill script gets, on the machine that holds
# the simulator. Run directly, an interactive shell can resolve a different idb
# than the wrapper does, and the answer is then about a tool nothing uses.
#
# Usage: sim run sim_health_check.sh [--help] [--check-idb]

set -e

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

SHOW_HELP=false
CHECK_IDB_ONLY=false

for arg in "$@"; do
    case $arg in
        --help|-h)
            SHOW_HELP=true
            shift
            ;;
        --check-idb)
            CHECK_IDB_ONLY=true
            shift
            ;;
    esac
done

if [ "$SHOW_HELP" = true ]; then
    cat <<EOF
iOS Simulator Testing - Environment Health Check

Verifies that your environment is properly configured for iOS simulator testing.

Usage: sim run sim_health_check.sh [options]

Options:
  --help, -h    Show this help message
  --check-idb   Run only the IDB check and exit 0/1 on its result

This script checks for:
  - Xcode Command Line Tools installation
  - iOS Simulator availability
  - IDB (iOS Development Bridge) installation
  - Available simulator devices
  - Python 3.9 or later (for scripts)

Exit codes:
  0 - All checks passed
  1 - One or more checks failed (see output for details)
EOF
    exit 0
fi

echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${BLUE}  iOS Simulator Testing - Environment Health Check${NC}"
echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""

CHECKS_PASSED=0
CHECKS_FAILED=0

check_passed() {
    echo -e "${GREEN}✓${NC} $1"
    CHECKS_PASSED=$((CHECKS_PASSED + 1))
}

check_failed() {
    echo -e "${RED}✗${NC} $1"
    CHECKS_FAILED=$((CHECKS_FAILED + 1))
}

check_warning() {
    echo -e "${YELLOW}⚠${NC} $1"
}

# idb has no --version flag: it prints usage and exits non-zero for a dead AND
# a working install. A version-shaped probe therefore said "installed /
# Version: Unknown" either way, and a dead pipx idb hid behind a green check.
# The only honest probe is a real subcommand.
check_idb() {
    if command -v idb &> /dev/null; then
        IDB_PATH=$(command -v idb)
        if idb list-targets &> /dev/null; then
            check_passed "IDB is installed and runs (probe: idb list-targets)"
            echo "       Path: $IDB_PATH"
        elif ! command -v idb_companion &> /dev/null; then
            # A HEALTHY idb fails this probe when idb_companion is not resolvable:
            # `idb list-targets` shells out to it, and idb's fallback path
            # (/usr/local/bin/idb_companion) does not exist on Apple Silicon, so it
            # raises FileNotFoundError. Same symptom as a dead install, opposite fix
            # -- telling a caller to "remove the dead install" here would be wrong.
            # The wrapper already prepends /opt/homebrew/bin, so this
            # fires mainly under a hand-narrowed PATH.
            check_failed "idb_companion is NOT on PATH, so 'idb list-targets' cannot run"
            echo "       idb itself looks fine: $IDB_PATH"
            echo "       idb shells out to idb_companion and falls back to a"
            echo "       /usr/local/bin path that does not exist on Apple Silicon."
            echo "       Fix: put idb_companion on PATH (usually /opt/homebrew/bin),"
            echo "       or run this through sim, whose login PATH already has it."
            echo "       Do NOT remove any idb install for this."
        else
            check_failed "IDB is on PATH but does NOT run: $IDB_PATH"
            echo "       Probe 'idb list-targets' failed, and idb_companion IS present,"
            echo "       so this is the install itself. Every idb-dependent script"
            echo "       (screen_mapper, navigator, gesture, keyboard) fails with this idb."
            echo "       All idb installs on this PATH:"
            which -a idb 2>/dev/null | sed 's/^/         /' || true
            echo "       Fix: remove the dead install, or put a working idb ahead of it."
        fi
    else
        check_failed "IDB not found in PATH"
        echo "       boot, and every script that reads or taps the screen, needs idb."
        echo "       Install: brew install facebook/fb/idb-companion facebook/fb/idb-cli"
    fi
}

# --check-idb: run only the idb probe. Exit 0 on pass, 1 on failure.
if [ "$CHECK_IDB_ONLY" = true ]; then
    check_idb
    if [ "$CHECKS_FAILED" -eq 0 ]; then exit 0; fi
    exit 1
fi

echo -e "${BLUE}[1/8]${NC} Checking operating system..."
if [[ "$OSTYPE" == "darwin"* ]]; then
    OS_VERSION=$(sw_vers -productVersion)
    check_passed "macOS detected (version $OS_VERSION)"
else
    check_failed "Not running on macOS (detected: $OSTYPE)"
    echo "       iOS Simulator testing requires macOS"
fi
echo ""

echo -e "${BLUE}[2/8]${NC} Checking Xcode Command Line Tools..."
if command -v xcrun &> /dev/null; then
    XCODE_PATH=$(xcode-select -p 2>/dev/null || echo "not found")
    if [ "$XCODE_PATH" != "not found" ]; then
        XCODE_VERSION=$(xcodebuild -version 2>/dev/null | head -n 1 || echo "Unknown")
        check_passed "Xcode Command Line Tools installed"
        echo "       Path: $XCODE_PATH"
        echo "       Version: $XCODE_VERSION"
    else
        check_failed "Xcode Command Line Tools path not set"
        echo "       Run: xcode-select --install"
    fi
else
    check_failed "xcrun command not found"
    echo "       Install Xcode Command Line Tools: xcode-select --install"
fi
echo ""

echo -e "${BLUE}[3/8]${NC} Checking simctl (Simulator Control)..."
if command -v xcrun &> /dev/null && xcrun simctl help &> /dev/null; then
    check_passed "simctl is available"
else
    check_failed "simctl not available"
    echo "       simctl comes with Xcode Command Line Tools"
fi
echo ""

echo -e "${BLUE}[4/8]${NC} Checking IDB (iOS Development Bridge)..."
check_idb
echo ""

echo -e "${BLUE}[5/8]${NC} Checking Python 3..."
if command -v python3 &> /dev/null; then
    PYTHON_VERSION=$(python3 -c 'import platform; print(platform.python_version())' 2>/dev/null || true)
    if [ -z "$PYTHON_VERSION" ]; then
        check_failed "python3 is on PATH but does not run: $(command -v python3)"
    elif python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))' 2>/dev/null; then
        check_passed "Python 3 is installed (version $PYTHON_VERSION)"
    else
        check_failed "Python $PYTHON_VERSION is too old: the scripts need 3.9 or later"
        echo "       Install: brew install python3"
    fi
else
    check_failed "Python 3 not found"
    echo "       Python 3 is required for testing scripts"
    echo "       Install: brew install python3"
fi
echo ""

echo -e "${BLUE}[6/8]${NC} Checking available iOS Simulators..."
if command -v xcrun &> /dev/null; then
    # One read for this check and the next.
    DEVICES=$(xcrun simctl list devices available 2>/dev/null || true)
    SIMULATOR_COUNT=$(printf '%s\n' "$DEVICES" | grep -c "iPhone\|iPad" || true)

    if [ "$SIMULATOR_COUNT" -gt 0 ]; then
        check_passed "Found $SIMULATOR_COUNT available simulator(s)"

        echo ""
        echo "       Available simulators (showing up to 5):"
        printf '%s\n' "$DEVICES" | grep "iPhone\|iPad" | head -5 | while read -r line; do
            echo "       - $line"
        done
    else
        check_warning "No simulators found"
        echo "       Create simulators via Xcode or simctl"
        echo "       Example: xcrun simctl create 'iPhone 15' 'iPhone 15'"
    fi
else
    check_failed "Cannot check simulators (simctl not available)"
fi
echo ""

echo -e "${BLUE}[7/8]${NC} Checking booted simulators..."
if command -v xcrun &> /dev/null; then
    # Match the "(Booted)" marker, not the device name: a device can be named
    # anything, so a name match misses it.
    BOOTED_SIMS=$(printf '%s\n' "$DEVICES" | grep -c "(Booted)" || true)

    if [ "$BOOTED_SIMS" -gt 0 ]; then
        check_passed "$BOOTED_SIMS simulator(s) currently booted"

        echo ""
        echo "       Booted simulators:"
        printf '%s\n' "$DEVICES" | grep "(Booted)" | while read -r line; do
            echo "       - $line"
        done
        echo ""

        # A dead idb still reads the tree and passes everything above, so send one tap.
        # The corner of the status bar has no control, so the app stays on its screen.
        # SIM_UDID is the device the sim wrapper resolved.
        BOOTED_UDID=${SIM_UDID:-$(printf '%s\n' "$DEVICES" | sed -nE 's/.*\(([A-F0-9-]{36})\) \(Booted\).*/\1/p' | head -1)}
        if command -v idb &> /dev/null && idb ui tap 1 1 --udid "$BOOTED_UDID" &> /dev/null; then
            check_passed "idb can send a tap"
        else
            check_failed "idb cannot send a tap"
            echo "       Recover with: sim boot --restart"
        fi
    else
        check_failed "No simulator is booted"
        echo "       Boot one with: sim boot"
        echo "       To watch it (Xcode 27): open -a /Applications/Xcode.app/Contents/Applications/DeviceHub.app"
    fi
else
    check_failed "Cannot check booted simulators (simctl not available)"
fi
echo ""

echo -e "${BLUE}[8/8]${NC} Checking Python packages..."
if command -v python3 &> /dev/null; then
    MISSING_PACKAGES=()

    if python3 -c "import PIL" 2>/dev/null; then
        check_passed "Pillow (PIL) installed - visual diff available"
    else
        MISSING_PACKAGES+=("pillow")
        check_warning "Pillow (PIL) not installed - visual diff won't work"
    fi

    if [ ${#MISSING_PACKAGES[@]} -gt 0 ]; then
        echo ""
        echo "       Install missing packages:"
        echo "       pip3 install ${MISSING_PACKAGES[*]}"
    fi
else
    check_warning "Cannot check Python packages (Python 3 not available)"
fi
echo ""

echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${BLUE}  Summary${NC}"
echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""
echo -e "Checks passed: ${GREEN}$CHECKS_PASSED${NC}"
if [ "$CHECKS_FAILED" -gt 0 ]; then
    echo -e "Checks failed: ${RED}$CHECKS_FAILED${NC}"
    echo ""
    echo -e "${YELLOW}Action required:${NC} Fix the failed checks above before testing"
    exit 1
else
    echo ""
    echo -e "${GREEN}✓ Environment is ready for iOS simulator testing${NC}"
    echo ""
    echo "Next steps:"
    echo "  1. Open a page or an app: sim openurl <url>, or sim run app_launcher.py --restart <bundle id>"
    echo "  2. Map the screen: sim run screen_mapper.py --frames"
    exit 0
fi
