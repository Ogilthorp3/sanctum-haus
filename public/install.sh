#!/usr/bin/env bash
# install.sh - Sanctum Family Pass v1.0 installer
# Hash-pinned 2-step: download, shasum -c, less install.sh, bash install.sh
set -euo pipefail

VERSION="1.0.0"
SANCTUM_HOME="${SANCTUM_HOME:-$HOME/.sanctum}"
SANCTUM_OPT="${SANCTUM_OPT:-/opt/sanctum}"
SANCTUM_REPOS="sanctum-runtime sanctum-screen-time sanctum-family-pass"
LIMA_VERSION_MIN="2.1"

DRY_RUN=0
SKIP_CONFIRM=0

usage() {
  cat >&2 <<U
Usage: bash install.sh [--dry-run] [--yes]

Sanctum Family Pass v$VERSION installer.

The expected invocation is the two-step pattern:
  curl -fsSLO https://sanctum.haus/install.sh
  curl -fsSLO https://sanctum.haus/install.sh.sha256
  shasum -a 256 -c install.sh.sha256
  less install.sh
  bash install.sh

Options:
  --dry-run   Print every action without executing
  --yes       Skip the confirmation prompt (CI / re-runs)
  -h, --help  Print this help
U
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --yes)     SKIP_CONFIRM=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown flag: $1" >&2; usage; exit 2 ;;
  esac
done

run() {
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "  would $*"
  else
    # shellcheck disable=SC2294
    # Callers pass a single command string; eval-as-string is intentional.
    eval "$*"
  fi
}

confirm() {
  local prompt="$1"
  if [ "$SKIP_CONFIRM" -eq 1 ]; then return 0; fi
  read -r -p "$prompt [y/N] " ans
  [ "$ans" = "y" ] || [ "$ans" = "Y" ]
}

log() { printf '[sanctum-install] %s\n' "$*"; }
die() { printf '[sanctum-install] FATAL: %s\n' "$*" >&2; exit 1; }

if [ "$DRY_RUN" -eq 1 ]; then
  echo "=== DRY RUN - no changes will be made ==="
fi

log "Sanctum Family Pass v$VERSION installer"
log "Targets: SANCTUM_HOME=$SANCTUM_HOME  SANCTUM_OPT=$SANCTUM_OPT"
log "Repos:   $SANCTUM_REPOS"
log "What this installer will do:"
cat <<PLAN
  1. Check prerequisites (macOS >=14 arm64, >=16GB RAM, brew, Firewalla reachable)
  2. Install/verify socket_vmnet at /opt/socket_vmnet (root-owned)
  3. Install Lima >=$LIMA_VERSION_MIN via brew + validated 0440 /etc/sudoers.d/lima
  3.5. Install pyyaml (sanctum CLI config reads need it)
  4. Clone sanctum-runtime, sanctum-screen-time, sanctum-family-pass to $SANCTUM_OPT
  5. Generate sops age keypair at ~/.config/sops/age/keys.txt
  6. Write $SANCTUM_HOME/sanctum.yaml stub, open in editor
  7. Boot Lima 'openclaw-staging' VM
  8. Register LaunchAgents (pilot subset, with path rewrite)
  8.5. Rebrand PWA assets to haushold.name from sanctum.yaml
  9. Run 'sanctum self-test' (must pass >=95% probes)
PLAN

if ! confirm "Continue?"; then
  log "Aborted by user."
  exit 0
fi

# --- Step 1: Prereq check ---
log "=== Step 1: Prereq check ==="
osv=$(sw_vers -productVersion)
major=${osv%%.*}
[ "$major" -ge 14 ] || die "macOS $osv too old, need >=14"
log "  macOS $osv [ok]"

arch=$(uname -m)
[ "$arch" = "arm64" ] || die "arch $arch, need arm64 (Apple Silicon)"
log "  Apple Silicon $arch [ok]"

ram_gb=$(( $(sysctl -n hw.memsize) / 1024 / 1024 / 1024 ))
[ "$ram_gb" -ge 16 ] || die "RAM ${ram_gb}GB, need >=16GB"
log "  RAM ${ram_gb}GB [ok]"

command -v brew >/dev/null || die "brew not installed"
log "  brew [ok]"

# (Firewalla reachability checked later - needs sanctum.yaml first)

# --- Step 2: socket_vmnet at /opt/socket_vmnet ---
log "=== Step 2: socket_vmnet ==="
if [ -x /opt/socket_vmnet/bin/socket_vmnet ]; then
  log "  socket_vmnet already installed at /opt/socket_vmnet [ok]"
else
  log "  installing socket_vmnet via brew, copying to /opt/socket_vmnet..."
  run "brew install socket_vmnet"
  run "sudo mkdir -p /opt/socket_vmnet/bin"
  run "sudo cp /opt/homebrew/opt/socket_vmnet/bin/socket_vmnet /opt/socket_vmnet/bin/"
  run "sudo cp /opt/homebrew/opt/socket_vmnet/bin/socket_vmnet_client /opt/socket_vmnet/bin/"
  run "sudo chown -R root:wheel /opt/socket_vmnet"
fi

# --- Step 3: Lima ---
log "=== Step 3: Lima ==="
if command -v limactl >/dev/null 2>&1; then
  log "  $(limactl --version 2>&1 | head -1) already installed [ok]"
else
  run "brew install lima"
fi

# Sudoers for Lima (staged via mktemp 0600, validated with visudo -cf, installed 0440 root:wheel)
if [ -f /etc/sudoers.d/lima ]; then
  log "  /etc/sudoers.d/lima already present [ok]"
else
  log "  generating and validating Lima sudoers entry"
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "  would stage limactl sudoers via mktemp, verify with visudo -cf, and install 0440 /etc/sudoers.d/lima"
  else
    tmp_sudoers=$(umask 077 && mktemp "${TMPDIR:-/tmp}/lima.sudoers.XXXXXXXXXX")
    if ! limactl sudoers > "$tmp_sudoers" || [ ! -s "$tmp_sudoers" ]; then
      rm -f "$tmp_sudoers"
      die "limactl sudoers failed to produce output"
    fi
    if ! sudo /usr/sbin/visudo -cf "$tmp_sudoers" >/dev/null; then
      rm -f "$tmp_sudoers"
      die "limactl sudoers failed visudo -cf validation; refusing to touch /etc/sudoers.d/lima"
    fi
    sudo install -o root -g wheel -m 0440 "$tmp_sudoers" /etc/sudoers.d/lima
    rm -f "$tmp_sudoers"
  fi
fi

# --- Step 3.5: pyyaml (for sanctum CLI config reads) ---
# config_get() in lib/common.sh degrades gracefully when pyyaml is missing,
# but the CLI is materially less useful without it (everything that reads
# sanctum.yaml falls back to defaults). Make it an explicit install-time
# dependency.
log "=== Step 3.5: pyyaml ==="
if python3 -c "import yaml" 2>/dev/null; then
  log "  pyyaml already importable [ok]"
else
  run "python3 -m pip install --user pyyaml"
fi

# --- Step 4: Clone repos ---
log "=== Step 4: Clone repos ==="
run "sudo mkdir -p $SANCTUM_OPT"
run "sudo chown $(whoami):staff $SANCTUM_OPT"
# shellcheck disable=SC2086
# SANCTUM_REPOS is a controlled whitespace-separated list defined near the head of this file.
for repo in $SANCTUM_REPOS; do
  if [ -d "$SANCTUM_OPT/$repo/.git" ]; then
    log "  $repo already present, pulling latest"
    run "git -C $SANCTUM_OPT/$repo pull --ff-only"
  else
    run "git clone https://github.com/Ogilthorp3/$repo.git $SANCTUM_OPT/$repo"
  fi
done

# --- Step 5: sops age keypair ---
log "=== Step 5: sops age keypair ==="
AGE_KEYS="$HOME/.config/sops/age/keys.txt"
if [ -f "$AGE_KEYS" ]; then
  log "  age key already exists at $AGE_KEYS [ok]"
else
  run "mkdir -p $(dirname "$AGE_KEYS")"
  run "age-keygen -o $AGE_KEYS"
  run "chmod 600 $AGE_KEYS"
  log "  !! IMPORTANT: this key is your haushold's sole decryption key for sops secrets."
  log "      Back it up immediately after install with:"
  log "        sanctum keys backup ~/Desktop/sanctum-keys.age"
fi

# --- Step 6: sanctum.yaml stub ---
log "=== Step 6: sanctum.yaml stub ==="
run "mkdir -p $SANCTUM_HOME"
if [ -f "$SANCTUM_HOME/sanctum.yaml" ]; then
  log "  $SANCTUM_HOME/sanctum.yaml already exists, not overwriting"
else
  if [ -f "$SANCTUM_OPT/sanctum-family-pass/sanctum.yaml.example" ]; then
    run "cp $SANCTUM_OPT/sanctum-family-pass/sanctum.yaml.example $SANCTUM_HOME/sanctum.yaml"
  elif [ -f "$SANCTUM_OPT/sanctum-screen-time/sanctum.yaml.example" ]; then
    # T1.3 placed sanctum.yaml.example in sanctum-screen-time
    run "cp $SANCTUM_OPT/sanctum-screen-time/sanctum.yaml.example $SANCTUM_HOME/sanctum.yaml"
  else
    log "  no sanctum.yaml.example found in repos - writing minimal stub"
    if [ "$DRY_RUN" -eq 1 ]; then
      echo "  would write sanctum.yaml stub to $SANCTUM_HOME/sanctum.yaml"
    else
      cat > "$SANCTUM_HOME/sanctum.yaml" <<'STUB'
haushold:
  name: "Your Haushold"
  slug: "yourhaushold"
firewalla:
  host: "192.168.1.1"
  bridge_token_keychain_label: "firewalla-bridge-token"
paths:
  sanctum_home: "${HOME}/.sanctum"
  openclaw_home: "${HOME}/.openclaw"
modules: {}
STUB
    fi
  fi
  log "  Stub written to $SANCTUM_HOME/sanctum.yaml. Opening in your \$EDITOR..."
  log "  Fill in Firewalla bridge token (Keychain label) + haushold name + devices."
  if [ "$DRY_RUN" -eq 0 ]; then
    "${EDITOR:-nano}" "$SANCTUM_HOME/sanctum.yaml"
  fi
fi

# --- Step 7: Lima VM ---
log "=== Step 7: Lima VM ==="
LIMA_INSTANCE="${LIMA_INSTANCE:-openclaw-staging}"
LIMA_READY=0
if LIMA_HOME="$HOME/.lima" limactl list "$LIMA_INSTANCE" >/dev/null 2>&1; then
  log "  Lima instance '$LIMA_INSTANCE' already exists"
  LIMA_READY=1
else
  if [ -f "$SANCTUM_OPT/sanctum-runtime/lima/openclaw.yaml" ]; then
    run "LIMA_HOME=$HOME/.lima limactl create --name $LIMA_INSTANCE $SANCTUM_OPT/sanctum-runtime/lima/openclaw.yaml"
    LIMA_READY=1
  else
    log "  WARN: no sanctum-runtime/lima/openclaw.yaml found - Lima VM creation skipped"
    log "        (T3.4 ships the canonical Lima config; complete that first or copy your own openclaw.yaml here)"
  fi
fi
if [ "$LIMA_READY" -eq 1 ]; then
  run "LIMA_HOME=$HOME/.lima limactl start $LIMA_INSTANCE --tty=false"
else
  log "  Lima start skipped because instance was not created."
fi

# --- Step 8: LaunchAgents (pilot subset only, with path rewrite) ---
log "=== Step 8: LaunchAgents ==="
PILOT_LA_DIR="$SANCTUM_OPT/sanctum-runtime/launchagents/pilot"
if [ -d "$PILOT_LA_DIR" ]; then
  for plist in "$PILOT_LA_DIR"/com.sanctum.*.plist; do
    [ -e "$plist" ] || continue
    label=$(basename "$plist" .plist)
    target_path="$HOME/Library/LaunchAgents/$label.plist"
    # Rewrite hardcoded /Users/bert/ paths to current $HOME at install time.
    # Source plists in sanctum-runtime/launchagents/pilot/ are author-side templates
    # and intentionally carry the canonical /Users/bert/ prefix so the rewrite is mechanical.
    run "sed 's|/Users/bert/|$HOME/|g' $plist > $target_path"
    run "launchctl bootstrap gui/$(id -u) $target_path || true"
  done
else
  log "  WARN: $PILOT_LA_DIR not found - skipping LaunchAgent registration"
  log "        (Expected: sanctum-runtime/launchagents/pilot/ should ship 7 plists)"
fi

# --- Step 8.5: PWA asset rewriter ---
# pwa/index.html and pwa/manifest.json carry the canonical "Manoir Nepveu"
# brand strings as install-time templates. Rewrite them to the pilot's
# haushold name from sanctum.yaml before they're served.
log "=== Step 8.5: PWA branding ==="
PWA_DIR="$SANCTUM_OPT/sanctum-screen-time/pwa"
if [ -d "$PWA_DIR" ]; then
  # Read haushold.name from sanctum.yaml. Prefer pyyaml (Step 3.5 installs
  # it). If pyyaml is unavailable, fall back to a crude line-grep that finds
  # the first `name:` line under a `haushold:` block. The grep heuristic is
  # imperfect (only handles flat top-level structure, picks the first match,
  # ignores nested context past one level) but it's good enough for the
  # canonical haushold.name in the example sanctum.yaml. Falls back to
  # "Your Haushold" if neither path yields a value.
  HAUSHOLD_NAME=$(python3 - "$SANCTUM_HOME/sanctum.yaml" <<'PY' 2>/dev/null || echo "Your Haushold"
import sys, pathlib
p = pathlib.Path(sys.argv[1])
if not p.exists():
    print("Your Haushold"); sys.exit(0)
text = p.read_text()
try:
    import yaml
    d = yaml.safe_load(text) or {}
    print(d.get("haushold", {}).get("name", "Your Haushold"))
except ImportError:
    # No pyyaml -- best-effort line grep.
    # Look for a `name:` line whose preceding text contains `haushold:`.
    for line in text.splitlines():
        if line.strip().startswith("name:"):
            idx = text.find(line)
            if idx >= 0 and "haushold" in text[:idx]:
                val = line.split(":", 1)[1].strip().strip('"').strip("'")
                print(val); sys.exit(0)
    print("Your Haushold")
PY
)
  log "  haushold name: $HAUSHOLD_NAME"
  if [ "$DRY_RUN" -eq 1 ]; then
    log "  would rewrite Manoir Nepveu -> $HAUSHOLD_NAME in $PWA_DIR/index.html + manifest.json"
  else
    python3 - "$PWA_DIR" "$HAUSHOLD_NAME" <<'PY'
import html, json, pathlib, sys

pwa_dir = pathlib.Path(sys.argv[1])
brand = sys.argv[2]

idx = pwa_dir / "index.html"
if idx.is_file() and not idx.is_symlink():
    safe_html = html.escape(brand, quote=True)
    idx.write_text(idx.read_text(encoding="utf-8").replace("Manoir Nepveu", safe_html), encoding="utf-8")

mf = pwa_dir / "manifest.json"
if mf.is_file() and not mf.is_symlink():
    raw = mf.read_text(encoding="utf-8")
    try:
        data = json.loads(raw)
        def _rw(v):
            if isinstance(v, str):
                return v.replace("Manoir Nepveu", brand)
            if isinstance(v, list):
                return [_rw(x) for x in v]
            if isinstance(v, dict):
                return {k: _rw(val) for k, val in v.items()}
            return v
        mf.write_text(json.dumps(_rw(data), indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    except ValueError:
        pass
PY
    log "  [ok] PWA assets rebranded"
  fi
else
  log "  WARN: $PWA_DIR not found - skipping PWA branding"
fi

# --- Step 9: self-test (launch gate) ---
log "=== Step 9: self-test (launch gate) ==="
log "  Running 'sanctum self-test' as the hard install gate..."
export PATH="$SANCTUM_OPT/sanctum-family-pass/bin:$PATH"
if [ "$DRY_RUN" -eq 0 ]; then
  if sanctum self-test; then
    log "  [ok] Install verified by self-test."
    log ""
    log "Sanctum Family Pass v$VERSION is ready."
    log "   Next: sanctum keys backup ~/Desktop/sanctum-keys.age   <- do this NOW"
    log "         sanctum status                                   <- daily health check"
  else
    log "  [FAIL] Self-test failed. Sanctum is partially installed; see output above."
    log "  Common fixes: re-run 'sanctum doctor', check $SANCTUM_HOME/sanctum.yaml,"
    log "                verify Firewalla bridge token via 'security find-generic-password -s firewalla-bridge-token'"
    exit 1
  fi
else
  log "  (dry-run - would run sanctum self-test)"
fi
