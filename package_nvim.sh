#!/usr/bin/env bash

set -euo pipefail

script_name=$(basename "$0")
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
target_dir="$script_dir/target"
installer_path="$target_dir/install.sh"

usage() {
  cat <<EOF
Usage: $script_name [-h]

Build a self-extracting Neovim installer at:
  $installer_path

The generated installer embeds:
  - this Neovim config
  - lazy.nvim plugin downloads
  - Mason packages and registries
  - local JDKs under ~/.jdks if present
  - optional site/ runtime data if present

Running the generated install.sh will:
  1. Remove existing Neovim config and data directories
  2. Extract and install the bundled config and data

Options:
  -h, --help    Show this help message
EOF
}

case $# in
  0)
    ;;
  1)
    case "$1" in
      -h|--help)
        usage
        exit 0
        ;;
      *)
        usage >&2
        exit 1
        ;;
    esac
    ;;
  *)
    usage >&2
    exit 1
    ;;
esac

mkdir -p "$target_dir"

tmp_dir=$(mktemp -d "$target_dir/.nvim-bundle.XXXXXX")
trap 'rm -rf "$tmp_dir"' EXIT

bundle_root="$tmp_dir/nvim-bundle"
config_root="$bundle_root/config/nvim"
data_root="$bundle_root/data/nvim"

mkdir -p "$config_root" "$data_root"

for entry in "$script_dir"/* "$script_dir"/.*; do
  [ -e "$entry" ] || continue
  name=$(basename "$entry")
  if [ "$name" != "." ] && [ "$name" != ".." ] && [ "$name" != ".git" ] && [ "$name" != "target" ] && [ "$name" != "test" ]; then
    cp -a "$entry" "$config_root/"
  fi
done

data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
source_data_root="$data_home/nvim"

escape_sed_replacement() {
  printf '%s' "$1" | sed -e 's/[\/&|]/\\&/g'
}

sed_in_place() {
  local expr="$1"
  local file="$2"
  if [ "$(uname)" = "Darwin" ]; then
    sed -i '' "$expr" "$file"
  else
    sed -i "$expr" "$file"
  fi
}

copy_data_dir() {
  local name="$1"
  local source="$source_data_root/$name"
  if [ -e "$source" ]; then
    cp -a "$source" "$data_root/$name"
  fi
}

copy_data_dir "lazy"
copy_data_dir "mason"
copy_data_dir "site"

if [ -d "$HOME/.jdks" ]; then
  mkdir -p "$bundle_root/jdks"
  cp -a "$HOME/.jdks"/* "$bundle_root/jdks/"
fi

# Clean up unnecessary packaging bloat from config and data bundles to keep installer size small
find "$config_root" -type f -name ".DS_Store" -delete
find "$config_root" -type d -name "__pycache__" -exec rm -rf {} +

# Remove JDK compile/link-time bloat from the bundled copy (saves ~127MB raw)
if [ -d "$bundle_root/jdks" ]; then
  find "$bundle_root/jdks" -type d -name "jmods" -exec rm -rf {} +
  find "$bundle_root/jdks" -type f -name "src.zip" -delete
fi

if [ -d "$data_root" ]; then
  # 1. Remove all git metadata directories (takes up a massive amount of space)
  find "$data_root" -type d -name ".git" -exec rm -rf {} +
  # 2. Remove all git configurations (useless offline)
  find "$data_root" -type f -name ".gitignore" -delete
  find "$data_root" -type f -name ".gitattributes" -delete
  find "$data_root" -type f -name ".gitmodules" -delete
  # 3. Remove macOS system files
  find "$data_root" -type f -name ".DS_Store" -delete
  # 4. Remove log files and temp files
  find "$data_root" -type f -name "*.log" -delete
  find "$data_root" -type f -name "*.tmp" -delete
fi

payload_archive="$tmp_dir/payload.tar.gz"
tar -czf "$payload_archive" -C "$tmp_dir" "nvim-bundle"

# Write the installer header to a temp file first, then compute byte offset
installer_header="$tmp_dir/header.sh"
cat >"$installer_header" <<'HEADER'
#!/usr/bin/env bash

set -euo pipefail

script_name=$(basename "$0")

usage() {
  cat <<USAGE
Usage: $script_name [-h] [-y]

Install the bundled Neovim config and data into the current user's XDG paths.

This will REMOVE any existing Neovim configuration before installing.

Targets:
  config -> ${XDG_CONFIG_HOME:-$HOME/.config}/nvim
  data   -> ${XDG_DATA_HOME:-$HOME/.local/share}/nvim

Options:
  -h, --help    Show this help message
  -y, --yes     Skip confirmation prompt
USAGE
}

skip_confirm=false

for arg in "$@"; do
  case "$arg" in
    -h|--help)
      usage
      exit 0
      ;;
    -y|--yes)
      skip_confirm=true
      ;;
    *)
      usage >&2
      exit 1
      ;;
  esac
done

config_target="${XDG_CONFIG_HOME:-$HOME/.config}/nvim"
data_target="${XDG_DATA_HOME:-$HOME/.local/share}/nvim"
BUNDLED_DATA_ROOT=PLACEHOLDER_DATA_ROOT

escape_sed_replacement() {
  printf '%s' "$1" | sed -e 's/[\/&|]/\\&/g'
}

sed_in_place() {
  local expr="$1"
  local file="$2"
  if [ "$(uname)" = "Darwin" ]; then
    sed -i '' "$expr" "$file"
  else
    sed -i "$expr" "$file"
  fi
}

rewrite_embedded_data_paths() {
  local search_root="$1"
  local target_root="$2"
  local from_escaped
  local to_escaped
  local path

  [ -d "$search_root" ] || return 0

  # Rewrite embedded absolute data paths in bundled text files so Mason-managed
  # wrappers and similar launchers still work after installing as another user.
  from_escaped=$(escape_sed_replacement "$BUNDLED_DATA_ROOT")
  to_escaped=$(escape_sed_replacement "$target_root")

  while IFS= read -r -d '' path; do
    sed_in_place "s|$from_escaped|$to_escaped|g" "$path"
  done < <(grep -rIlZ -F "$BUNDLED_DATA_ROOT" "$search_root" || true)
}

if [ "$skip_confirm" = false ]; then
  echo "This will remove and replace:"
  echo "  config: $config_target"
  echo "  data:   $data_target"
  printf "Continue? [y/N] "
  read -r answer
  case "$answer" in
    [yY]|[yY][eE][sS]) ;;
    *)
      echo "Aborted."
      exit 0
      ;;
  esac
fi

# Resolve absolute path to $0 to survive parent directory deletion
if [[ "$0" = /* ]]; then
  installer_self="$0"
else
  installer_self="$(pwd)/$0"
fi

tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

# Use byte offset to extract payload (robust against binary content)
HEADER_BYTES=PLACEHOLDER_BYTES
tail -c +"$((HEADER_BYTES + 1))" "$installer_self" | tar -xzf - -C "$tmp_dir"

echo "Removing old Neovim config and data..."
rm -rf "$config_target"
rm -rf "$data_target"

rewrite_embedded_data_paths "$tmp_dir/nvim-bundle/data/nvim" "$data_target"

mkdir -p "$config_target" "$data_target"

cp -a "$tmp_dir/nvim-bundle/config/nvim"/. "$config_target"/

if [ -d "$tmp_dir/nvim-bundle/data/nvim" ]; then
  for source_path in "$tmp_dir/nvim-bundle/data/nvim"/*; do
    [ -e "$source_path" ] || continue
    name=$(basename "$source_path")
    if [ -d "$source_path" ]; then
      mkdir -p "$data_target/$name"
      cp -a "$source_path"/. "$data_target/$name"/
    else
      cp -a "$source_path" "$data_target/$name"
    fi
  done
fi

if [ -d "$tmp_dir/nvim-bundle/jdks" ]; then
  echo "Installing bundled JDKs to $HOME/.jdks..."
  mkdir -p "$HOME/.jdks"
  cp -a "$tmp_dir/nvim-bundle/jdks"/. "$HOME/.jdks"/
fi

echo ""
echo "Installed config to $config_target"
echo "Installed data to   $data_target"
echo "Done! Run 'nvim' to verify."
exit 0
HEADER

# Patch the byte-offset placeholder to the real header size.
# Iterate because replacing the placeholder changes the file size.
bundled_data_root=$(printf '%q' "$source_data_root")
bundled_data_root_escaped=$(escape_sed_replacement "$bundled_data_root")
sed_in_place "s|^BUNDLED_DATA_ROOT=.*$|BUNDLED_DATA_ROOT=${bundled_data_root_escaped}|" "$installer_header"
prev_bytes=0
header_bytes=$(wc -c < "$installer_header")
while [ "$header_bytes" != "$prev_bytes" ]; do
  prev_bytes=$header_bytes
  sed_in_place "s/^HEADER_BYTES=.*$/HEADER_BYTES=${header_bytes}/" "$installer_header"
  header_bytes=$(wc -c < "$installer_header")
done

# Assemble: header + binary payload
cat "$installer_header" "$payload_archive" > "$installer_path"
chmod +x "$installer_path"

echo "Created $installer_path ($(du -h "$installer_path" | cut -f1))"
