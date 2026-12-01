#!/usr/bin/env bash
# Signs the release packages and builds the package repositories that GitHub
# Pages serves: pacman for Arch and CachyOS, dnf for Fedora, apt for
# Raspberry Pi OS and Debian.
#
#   packaging/repo/build.sh DIST SITE
#
# DIST holds the release files from the build job. The .rpm files there are
# signed in place, a .sig is added for each pacman package, and SHA256SUMS
# is written again. SITE is created and gets the repositories.
#
# The signing key must be the only secret key in gpg's keyring. SITE_URL is
# the address the site is served at. Needs gpg, repo-add (pacman), rpmsign,
# createrepo_c and apt-ftparchive, and repo-add needs bsdtar and makepkg's
# helper scripts.

set -euo pipefail

dist=$(realpath "$1")
site=$2
url=${SITE_URL:?set SITE_URL to the address of the site}
url=${url%/}

key=$(gpg --batch --list-secret-keys --with-colons | awk -F: '$1 == "fpr" { print $10; exit }')
if [[ -z $key ]]; then
  echo "build.sh: no secret key in gpg's keyring" >&2
  exit 1
fi
sign() { gpg --batch --yes --local-user "$key" "$@"; }

rm -rf "$site"
mkdir -p "$site"
site=$(realpath "$site")

# Sign the packages, so the release files are the same as those in the
# repositories.
# rpm runs gpg2 by default, which not every system has; use the same gpg.
rpmsign --addsign --define "_gpg_name $key" --define "__gpg $(command -v gpg)" \
  "$dist"/*.rpm > /dev/null
for pkg in "$dist"/*.pkg.tar.zst; do
  sign --detach-sign --output "$pkg.sig" "$pkg"
done
(cd "$dist" && rm -f SHA256SUMS && sha256sum -- * > SHA256SUMS)

# The public key, armored for pacman and dnf, binary for apt's signed-by.
gpg --batch --armor --export "$key" > "$site/sual.asc"
gpg --batch --export "$key" > "$site/sual.gpg"

# pacman: one repository named `sual` for each architecture, as one database
# cannot hold two packages with the same name. Pages serves no symlinks, so
# the links repo-add makes become copies.
for arch in x86_64 aarch64; do
  dir="$site/arch/$arch"
  mkdir -p "$dir"
  cp "$dist"/*-"$arch".pkg.tar.zst "$dist"/*-"$arch".pkg.tar.zst.sig "$dir/"
  (
    cd "$dir"
    repo-add --quiet sual.db.tar.gz ./*.pkg.tar.zst
    for db in db files; do
      rm "sual.$db"
      sign --detach-sign --output "sual.$db.tar.gz.sig" "sual.$db.tar.gz"
      cp "sual.$db.tar.gz" "sual.$db"
      cp "sual.$db.tar.gz.sig" "sual.$db.sig"
    done
  )
done

# dnf: one repository for both architectures. dnf picks the one it needs.
mkdir -p "$site/fedora"
cp "$dist"/*.rpm "$site/fedora/"
createrepo_c --quiet "$site/fedora"
sign --armor --detach-sign --output "$site/fedora/repodata/repomd.xml.asc" \
  "$site/fedora/repodata/repomd.xml"
cat > "$site/sual.repo" <<REPO
[sual]
name=sual
baseurl=$url/fedora
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=$url/sual.asc
REPO

# apt: suite `stable`, component `main`.
deb="$site/deb"
mkdir -p "$deb/pool/main/s/sual"
cp "$dist"/*.deb "$deb/pool/main/s/sual/"
(
  cd "$deb"
  for arch in amd64 arm64; do
    mkdir -p "dists/stable/main/binary-$arch"
    apt-ftparchive --arch "$arch" packages pool > "dists/stable/main/binary-$arch/Packages"
    gzip -9kn "dists/stable/main/binary-$arch/Packages"
  done
  apt-ftparchive \
    -o APT::FTPArchive::Release::Origin=sual \
    -o APT::FTPArchive::Release::Label=sual \
    -o APT::FTPArchive::Release::Suite=stable \
    -o APT::FTPArchive::Release::Codename=stable \
    -o APT::FTPArchive::Release::Architectures="amd64 arm64" \
    -o APT::FTPArchive::Release::Components=main \
    release dists/stable > Release
  mv Release dists/stable/Release
  sign --clearsign --output dists/stable/InRelease dists/stable/Release
  sign --armor --detach-sign --output dists/stable/Release.gpg dists/stable/Release
)
cat > "$site/sual.list" <<LIST
deb [signed-by=/etc/apt/keyrings/sual.gpg] $url/deb stable main
LIST

# A page that says how to add each repository.
version=$(cd "$dist" && ls sual_*_amd64.deb | sed 's/^sual_\(.*\)-[0-9]*_amd64\.deb$/\1/')
sed -e "s|@URL@|$url|g" -e "s|@KEY@|$key|g" -e "s|@VERSION@|$version|g" \
  "$(dirname "$0")/index.html" > "$site/index.html"

echo "built the repositories of sual $version in $site, signed by $key"
