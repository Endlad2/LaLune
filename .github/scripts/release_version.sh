# Release version helpers sourced by build.yml.

# Fails unless the tag is v<major>.<minor>.<patch> and its commit is on main.
check_release_tag() {
  local tag=$1
  if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "::error::Tag $tag is not v<major>.<minor>.<patch>"
    return 1
  fi
  git fetch --quiet --no-tags origin main
  if ! git merge-base --is-ancestor "refs/tags/$tag^{commit}" FETCH_HEAD; then
    echo "::error::Tag $tag points to a commit that is not on main"
    return 1
  fi
}

# Prints the X.Y.Z written into the project files: v1.1.7 -> 1.1.7, 1.1.6-0abc123 -> 1.1.6.
file_version() {
  local version=${1#v}
  echo "${version%%-*}"
}

# Prints the highest stable version merged into HEAD, from vX.Y.Z tags and legacy X.Y.Z tags.
stable_base() {
  local base
  base=$(git tag --merged HEAD | { grep -E '^v?[0-9]+\.[0-9]+\.[0-9]+$' || true; } | sed 's/^v//' | sort -V | tail -n 1)
  if [[ -z "$base" ]]; then
    echo "No stable release tag is merged into HEAD" >&2
    return 1
  fi
  echo "$base"
}
