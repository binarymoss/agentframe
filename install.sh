#!/usr/bin/env bash
set -euo pipefail

skills_dir="$HOME/.agents/skills"
skill_only=false
for arg in "$@"; do
  case "$arg" in
    --claude) skills_dir="$HOME/.claude/skills" ;;
    --skill-only) skill_only=true ;;
    *)
      printf 'Usage: bash install.sh [--skill-only] [--claude]\n' >&2
      exit 2
      ;;
  esac
done

installer_path="${BASH_SOURCE[0]:-}"

install_skill() (
  target_dir="$skills_dir/agentframe"
  source_file=
  if [[ -n "$installer_path" ]]; then
    source_file="$(dirname -- "$installer_path")/skills/agentframe/SKILL.md"
  fi
  mkdir -p -- "$target_dir"
  temp_file=$(mktemp "$target_dir/.SKILL.md.XXXXXXXX")
  trap 'rm -f -- "$temp_file"' EXIT

  if [[ -f "$source_file" ]]; then
    cp -- "$source_file" "$temp_file"
  else
    curl -fsSL -o "$temp_file" \
      https://raw.githubusercontent.com/binarymoss/agentframe/main/skills/agentframe/SKILL.md
  fi

  mv -fT -- "$temp_file" "$target_dir/SKILL.md"
  printf 'Installed %s\n' "$target_dir/SKILL.md"
)

if [[ "$skill_only" == true ]]; then
  install_skill
  exit 0
fi

if command -v nix >/dev/null; then
  printf 'Nix detected. Add github:binarymoss/agentframe as an input in your flake.nix manually.\n'
  exit 0
fi

node_ready() {
  "${1:-node}" -e 'const [major, minor] = process.versions.node.split(".").map(Number); process.exit(major > 22 || (major === 22 && minor >= 18) ? 0 : 1)' 2>/dev/null
}

managed_node="$HOME/.local/share/agentframe/node"
use_managed_node=false
if ! node_ready; then
  use_managed_node=true
  if node_ready "$managed_node/bin/node"; then
    export PATH="$managed_node/bin:$PATH"
  fi
fi

install_node() (
  local arch version archive temp_dir
  case "$(uname -m)" in
    x86_64) arch=x64 ;;
    aarch64|arm64) arch=arm64 ;;
    *)
      printf 'Automatic Node.js installation supports Linux x64 and arm64. Install Node.js 22.18.0 or newer separately.\n' >&2
      exit 1
      ;;
  esac
  mkdir -p -- "$(dirname -- "$managed_node")"
  temp_dir=$(mktemp -d "$(dirname -- "$managed_node")/.node.XXXXXXXX")
  trap 'rm -r -- "$temp_dir"' EXIT
  curl -fsSL https://nodejs.org/dist/index.tab -o "$temp_dir/index.tab"
  version=$(awk '$1 ~ /^v26\./ { print $1; exit }' "$temp_dir/index.tab")
  if [[ ! "$version" =~ ^v26\.[0-9]+\.[0-9]+$ ]]; then
    printf 'Could not resolve the latest Node.js 26 release.\n' >&2
    exit 1
  fi
  archive="node-$version-linux-$arch.tar.gz"
  curl -fsSL "https://nodejs.org/dist/$version/$archive" -o "$temp_dir/$archive"
  curl -fsSL "https://nodejs.org/dist/$version/SHASUMS256.txt" -o "$temp_dir/SHASUMS256.txt"
  (
    cd -- "$temp_dir"
    awk -v file="$archive" '$2 == file { print; found=1 } END { if (!found) exit 1 }' SHASUMS256.txt > checksum
    sha256sum -c checksum
  )
  tar -xzf "$temp_dir/$archive" -C "$temp_dir"
  node_ready "$temp_dir/node-$version-linux-$arch/bin/node"
  if [[ -e "$managed_node" || -L "$managed_node" ]]; then
    printf 'Cannot replace an unusable Node.js installation at %s. Move it aside and rerun this script.\n' "$managed_node" >&2
    exit 1
  fi
  mv -- "$temp_dir/node-$version-linux-$arch" "$managed_node"
)

ffmpeg_ready() {
  command -v ffprobe >/dev/null &&
    ffmpeg -hide_banner -encoders 2>/dev/null | grep -E '[[:space:]]libvpx-vp9[[:space:]]' >/dev/null &&
    ffmpeg -hide_banner -encoders 2>/dev/null | grep -E '[[:space:]]libopus[[:space:]]' >/dev/null
}

find_browser() {
  if [[ -x "${AGENTFRAME_BROWSER_PATH:-}" ]]; then
    printf '%s\n' "$AGENTFRAME_BROWSER_PATH"
  else
    command -v chromium || command -v chromium-browser ||
      command -v google-chrome || command -v google-chrome-stable
  fi
}

install_system_dependencies() {
  local npm_package=npm browser_package=chromium pnpm_package=
  local -a manager elevate=() packages=()

  if command -v apt-get >/dev/null; then
    manager=(apt-get install)
    if grep -Eq '^ID="?ubuntu"?$' /etc/os-release; then
      browser_package=chromium-browser
    fi
    if apt-cache show pnpm >/dev/null 2>&1; then
      pnpm_package=pnpm
    elif apt-cache show node-pnpm >/dev/null 2>&1; then
      pnpm_package=node-pnpm
    fi
  elif command -v dnf >/dev/null; then
    manager=(dnf install)
    if dnf -q list --available nodejs24-npm >/dev/null 2>&1; then
      npm_package=nodejs24-npm
    elif dnf -q list --available nodejs26-npm >/dev/null 2>&1; then
      npm_package=nodejs26-npm
    fi
    if dnf -q list --available pnpm >/dev/null 2>&1; then
      pnpm_package=pnpm
    fi
  elif command -v pacman >/dev/null; then
    manager=(pacman -S --needed)
    pnpm_package=pnpm
  else
    return 0
  fi

  if ! node_ready; then
    if command -v apt-get >/dev/null; then
      if [[ "$(dpkg-query -W -f='${Status}' libatomic1 2>/dev/null)" != "install ok installed" ]]; then
        packages+=(libatomic1)
      fi
    elif command -v dnf >/dev/null; then
      rpm -q libatomic >/dev/null 2>&1 || packages+=(libatomic)
    fi
    command -v curl >/dev/null || packages+=(curl ca-certificates)
    command -v tar >/dev/null || packages+=(tar)
    command -v gzip >/dev/null || packages+=(gzip)
    command -v sha256sum >/dev/null || packages+=(coreutils)
  fi
  ffmpeg_ready || packages+=(ffmpeg)
  find_browser >/dev/null || packages+=("$browser_package")
  if [[ "$use_managed_node" == false ]] && ! command -v pnpm >/dev/null; then
    if [[ -n "$pnpm_package" ]]; then
      packages+=("$pnpm_package")
    elif ! command -v npm >/dev/null; then
      packages+=("$npm_package")
    fi
  fi

  if ((${#packages[@]})); then
    if ((EUID != 0)); then
      elevate=(sudo)
    fi
    local input=/dev/stdin
    if [[ -z "$installer_path" ]]; then
      input=/dev/null
      if [[ -t 1 ]]; then
        input=/dev/tty
      fi
    fi
    "${elevate[@]}" "${manager[@]}" "${packages[@]}" < "$input"
    hash -r
  fi
}

if ! node_ready || ! ffmpeg_ready || ! find_browser >/dev/null || ! command -v pnpm >/dev/null; then
  install_system_dependencies
fi
if ! node_ready; then
  install_node
  export PATH="$managed_node/bin:$PATH"
fi
if ! ffmpeg_ready || ! find_browser >/dev/null; then
  printf 'Install FFmpeg with libvpx-vp9 and libopus, ffprobe, and Chromium with VP9 decoding, then rerun this script.\n' >&2
  exit 1
fi

if [[ "$use_managed_node" == true ]]; then
  npm_prefix="$HOME/.local/share/agentframe/npm"
  npm install --global --prefix "$npm_prefix" agentframe
  mkdir -p -- "$HOME/.local/bin"
  launcher=$(mktemp "$HOME/.local/bin/.agentframe.XXXXXXXX")
  trap 'rm -f -- "$launcher"' EXIT
  {
    printf '#!/usr/bin/env bash\n'
    printf 'export PATH=%q:"$PATH"\n' "$managed_node/bin"
    printf 'exec %q %q "$@"\n' "$managed_node/bin/node" "$npm_prefix/lib/node_modules/agentframe/dist/cli.js"
  } > "$launcher"
  chmod +x "$launcher"
  mv -fT -- "$launcher" "$HOME/.local/bin/agentframe"
  export PATH="$HOME/.local/bin:$PATH"
else
  pnpm_home="${PNPM_HOME:-$HOME/.local/share/pnpm}"
  pnpm_path="$pnpm_home/bin:$pnpm_home:$PATH"
  if command -v pnpm >/dev/null &&
     mkdir -p -- "$pnpm_home/bin" &&
     PNPM_HOME="$pnpm_home" PATH="$pnpm_path" pnpm add -g agentframe; then
    export PATH="$pnpm_path"
  else
    if ! command -v npm >/dev/null; then
      printf 'pnpm could not install AgentFrame and npm is unavailable. Install npm or fix pnpm, then rerun this script.\n' >&2
      exit 1
    fi
    printf 'Installing AgentFrame with npm.\n'
    npm install --global --prefix "$HOME/.local" agentframe
    export PATH="$HOME/.local/bin:$PATH"
  fi
fi
if ! cli_path=$(command -v agentframe); then
  printf 'AgentFrame was installed but its executable was not found on PATH.\n' >&2
  exit 1
fi

install_skill
printf 'Add %s to PATH if it is not already there.\n' "$(dirname -- "$cli_path")"
