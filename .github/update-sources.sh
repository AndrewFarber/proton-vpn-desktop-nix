#!/usr/bin/env bash
# Rewrite sources.json from Proton VPN's signed apt repository.
# Trust chain: pinned key (keys/) -> signed InRelease -> SHA-256 of each
# Packages index -> SHA-256 of each .deb -> the .deb's own control file
# (package, version, architecture).
# Also refuses version downgrades, a pinned version whose checksum changed,
# a repository snapshot older than the pinned one, file names outside the
# expected pool layout, and a set of packages whose Depends: version
# constraints on each other aren't met.
# Needs: curl, gpgv, jq, sha256sum, dpkg (dpkg-deb, dpkg --compare-versions),
# GNU awk, date and sort.
set -euo pipefail
# Keep errexit inside $(...) too; entry runs in a substitution.
shopt -s inherit_errexit

# Work from the repo root whatever the caller's cwd.
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.."

repo_url=https://repo.protonvpn.com/debian
suite=stable
keyring=keys/protonvpn-stable-archive-keyring.gpg
# The GUI and the libraries it imports. The first one names the version.
packages=(
  proton-vpn-gtk-app
  python3-proton-vpn-api-core
  python3-proton-vpn-local-agent
  python3-proton-core
  python3-proton-keyring-linux
)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

die() {
  echo "update-sources: $*" >&2
  exit 1
}

fetch() { # url file
  curl -fsSL --proto '=https' --tlsv1.2 "$1" -o "$2" || die "could not download $1"
}

# Query the current sources.json. A missing file means a fresh start; an
# unreadable one is an error, so it can't silently skip the downgrade check.
pinned() {
  [[ -e sources.json ]] || return 0
  jq "$@" sources.json || die "cannot read sources.json"
}

# Only the signed part of InRelease is parsed from here on: gpgv writes it
# to Release, and only if the signature is good.
fetch "$repo_url/dists/$suite/InRelease" "$work/InRelease"
gpgv --keyring "$PWD/$keyring" --output "$work/Release" "$work/InRelease" 2>"$work/gpgv.log" ||
  die "bad signature on InRelease: $(cat "$work/gpgv.log")"

timestamp=$(sed -nE 's/^Date: +//p' "$work/Release" | head -1 | xargs -I{} date -ud {} +%s)
[[ "$timestamp" =~ ^[0-9]+$ ]] || die "no Date in InRelease"

# InRelease carries no Valid-Until, so a replayed older (validly signed)
# snapshot would pass the signature check. Refuse to go back in time.
pinned_timestamp=$(pinned -r '[.[].timestamp] | max // empty')
if [[ -n "$pinned_timestamp" ]]; then
  ((timestamp >= pinned_timestamp)) ||
    die "refusing older repository snapshot: $timestamp < pinned $pinned_timestamp"
fi

index() { # deb-arch -> path of the verified Packages file
  local name=main/binary-$1/Packages sha256
  sha256=$(awk -v name="$name" '
    /^[^ ]/ { section = $1 }
    section == "SHA256:" && $3 == name { print $1 }
  ' "$work/Release")
  [[ "$sha256" =~ ^[0-9a-f]{64}$ ]] || die "no SHA-256 for $name in InRelease"
  if [[ ! -e "$work/Packages-$1" ]]; then
    fetch "$repo_url/dists/$suite/$name" "$work/Packages-$1"
    echo "$sha256  $work/Packages-$1" | sha256sum --check --quiet >&2 ||
      die "$name does not match its SHA-256 in InRelease"
  fi
  echo "$work/Packages-$1"
}

# One tab-separated line per stanza of $1: Package, Version, Architecture,
# Filename, SHA256, Depends.
stanzas() {
  awk -v RS= -v FS='\n' '{
    delete f
    for (i = 1; i <= NF; i++) {
      if (match($i, /^[A-Za-z0-9-]+: /)) {
        f[substr($i, 1, RLENGTH - 2)] = substr($i, RLENGTH + 1)
      }
    }
    printf "%s\t%s\t%s\t%s\t%s\t%s\n", f["Package"], f["Version"], f["Architecture"], f["Filename"], f["SHA256"], f["Depends"]
  }' "$@"
}

# Print the first "pkg (op version)" clause in $deps that names one of the
# packages in the chosen-versions file and isn't met by the version chosen
# for it. Prints nothing if all are met.
unmet_depends() { # deps chosen-versions-file
  local clause name op want have re='^([a-z0-9.+-]+) *\((<<|<=|=|>=|>>) *([^)]+)\)$'
  while IFS= read -r clause; do
    [[ "$clause" =~ $re ]] || continue
    name=${BASH_REMATCH[1]} op=${BASH_REMATCH[2]} want=${BASH_REMATCH[3]}
    have=$(awk -F'\t' -v n="$name" '$1 == n { print $2 }' "$2")
    [[ -n "$have" ]] || continue
    if ! dpkg --compare-versions "$have" "$op" "$want"; then
      echo "$name ($op $want), but $name is $have"
      return
    fi
  done < <(tr ',' '\n' <<<"$1" | sed -E 's/^ +//; s/ +$//')
}

# SC2016: the single-quoted $vars are jq variables.
# shellcheck disable=SC2016
entry() { # nix-system deb-arch
  local all arch pkg line version file_arch filename sha256 deps url current newest
  local pinned_sha256 deb control chosen=$work/chosen-$2 debs='{}' candidates unmet
  local candidate chosen_deps trial=$work/trial-$2
  all=$(index all)
  arch=$(index "$2")
  : >"$chosen"

  for pkg in "${packages[@]}"; do
    # Versions of the package for this architecture (or "all"), newest first.
    mapfile -t candidates < <(stanzas "$all" "$arch" | awk -F'\t' -v p="$pkg" -v a="$2" '
      $1 == p && ($3 == "all" || $3 == a) && $2 ~ /^[0-9]+(\.[0-9]+)+(-[0-9]+)?$/
    ' | sort -t$'\t' -k2,2Vr)
    ((${#candidates[@]})) || die "no $pkg for $2 in the repository"

    # Don't silently skip a newer release whose version the filter above
    # doesn't recognise (e.g. 4.21.0+deb1); let a human look.
    IFS=$'\t' read -r _ newest _ <<<"${candidates[0]}"
    while IFS= read -r other; do
      if dpkg --compare-versions "$other" gt "$newest"; then
        die "$pkg $other is newer than $newest but has an unexpected version format"
      fi
    done < <(stanzas "$all" "$arch" | awk -F'\t' -v p="$pkg" -v a="$2" '
      $1 == p && ($3 == "all" || $3 == a) && $2 !~ /^[0-9]+(\.[0-9]+)+(-[0-9]+)?$/ { print $2 }
    ')

    # The newest version that fits the packages chosen so far. Proton may
    # publish a library before the app that accepts it (e.g. api-core 7.0
    # while the app still needs << 7.0), so the newest isn't always right.
    # Packages are listed app first and the app is never stepped back, so a
    # new app whose libraries aren't published yet stops the update.
    line='' unmet=''
    for candidate in "${candidates[@]}"; do
      IFS=$'\t' read -r _ version _ _ _ deps <<<"$candidate"
      { cat "$chosen"; printf '%s\t%s\t\n' "$pkg" "$version"; } >"$trial"
      # Both ways: what the packages chosen so far need from this version,
      # and what this version needs from them.
      unmet=$(
        while IFS=$'\t' read -r _ _ chosen_deps; do
          unmet_depends "$chosen_deps" "$trial"
        done <"$chosen"
        unmet_depends "$deps" "$trial"
      )
      # First line only. Not `| head -1`: under pipefail, a writer cut off by
      # head's exit would end the script with SIGPIPE and no message.
      unmet=${unmet%%$'\n'*}
      if [[ -z "$unmet" ]]; then
        line=$candidate
        break
      fi
    done
    [[ -n "$line" ]] || die "no version of $pkg for $2 fits what the other packages need: $unmet"
    IFS=$'\t' read -r _ version file_arch filename sha256 deps <<<"$line"

    [[ "$filename" == "dists/$suite/main/binary-${file_arch}/${pkg}_${version}_${file_arch}.deb" ]] ||
      die "unexpected file name for $pkg $version: $filename"
    [[ "$sha256" =~ ^[0-9a-f]{64}$ ]] || die "bad SHA-256 for $pkg $version: $sha256"
    url=$repo_url/$filename

    current=$(pinned -r --arg sys "$1" --arg p "$pkg" '.[$sys].debs[$p].version // empty')
    if [[ -n "$current" ]]; then
      newest=$(printf '%s\n%s\n' "$current" "$version" | sort -V | tail -1)
      [[ "$newest" == "$version" ]] || die "refusing downgrade of $pkg on $1: $current -> $version"
    fi

    # A release is never rebuilt under the same version; if the checksum
    # moved, stop and let a human look rather than follow it.
    pinned_sha256=$(pinned -r --arg sys "$1" --arg p "$pkg" --arg v "$version" \
      'if .[$sys].debs[$p].version == $v then .[$sys].debs[$p].sha256 // empty else empty end')
    if [[ -n "$pinned_sha256" ]]; then
      [[ "$pinned_sha256" == "$sha256" ]] ||
        die "checksum of the pinned $pkg $version changed upstream: $pinned_sha256 -> $sha256"
    else
      # New release: download it once to check the archive matches the index.
      deb=$work/$pkg.deb
      fetch "$url" "$deb"
      echo "$sha256  $deb" | sha256sum --check --quiet >&2 || die "$url does not match its SHA-256"
      control=$(dpkg-deb --showformat='${Package} ${Version} ${Architecture}' --show "$deb") ||
        die "could not read the control file of $url"
      [[ "$control" == "$pkg $version $file_arch" ]] ||
        die "$url declares '$control', expected '$pkg $version $file_arch'"
      rm -f "$deb"
    fi

    printf '%s\t%s\t%s\n' "$pkg" "$version" "$deps" >>"$chosen"
    debs=$(jq -c --arg p "$pkg" --arg version "$version" --arg url "$url" --arg sha256 "$sha256" \
      '. + {($p): {$version, $url, $sha256}}' <<<"$debs")
  done

  # Libraries chosen later may also constrain those chosen earlier.
  local lines
  mapfile -t lines <"$chosen"
  for line in "${lines[@]}"; do
    IFS=$'\t' read -r pkg _ deps <<<"$line"
    unmet=$(unmet_depends "$deps" "$chosen")
    [[ -z "$unmet" ]] || die "$pkg needs $unmet"
  done

  # The repo is re-signed whenever any package in it changes. If none of ours
  # did, keep the pinned timestamp so sources.json (and the update workflow)
  # sees no change.
  local stamp=$timestamp
  if [[ "$(pinned -cS --arg sys "$1" '.[$sys].debs // empty')" == "$(jq -cS . <<<"$debs")" ]]; then
    stamp=$(pinned -r --arg sys "$1" '.[$sys].timestamp // empty')
    [[ -n "$stamp" ]] || stamp=$timestamp
  fi

  jq -n --arg sys "$1" --arg version "$(jq -r --arg p "${packages[0]}" '.[$p].version' <<<"$debs")" \
    --argjson timestamp "$stamp" --argjson debs "$debs" \
    '{($sys): {$version, $timestamp, $debs}}'
}

# Build into the work dir: entry() reads the current sources.json, and a
# failure must leave it untouched.
{
  entry x86_64-linux amd64
  entry aarch64-linux arm64
} | jq -s --sort-keys 'add' >"$work/sources.json"

mv "$work/sources.json" sources.json
