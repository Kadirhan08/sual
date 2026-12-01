# Packaging

| Directory | What it builds | For |
| --- | --- | --- |
| `nfpm.yaml` | `.deb`, `.rpm` and pacman packages of the release binaries | Every release, by the release workflow |
| `aur/sual/` | The AUR package `sual`, built from source | Arch Linux, CachyOS, Arch Linux ARM |
| `aur/sual-bin/` | The AUR package `sual-bin`, the release binary | Arch Linux, CachyOS, Arch Linux ARM |
| `fedora/` | An RPM built from source, for COPR | Fedora x86_64 and aarch64 |

All of them install `/usr/bin/sual` and `/usr/share/doc/sual/README.md`,
and nothing else. The binary is static, so the packages depend on nothing
but bash. None of them change `~/.bashrc`; the user adds the `eval` line.

The from-source packages need Zig 0.17. Distributions' own `zig` packages
may be older or newer, and Zig changes between versions. So both use the
official Zig 0.17.1 release as one of their sources. The Fedora source
package carries Zig for both architectures, so it is about 110 MB.

## Making a release

1. Set the new version in `build.zig.zon`, in `pkgver` in both
   `PKGBUILD`s, and in `Version` in `fedora/sual.spec`. Reset `pkgrel` and
   `Release` to 1, and add a `%changelog` entry. The release workflow stops
   if a version does not match the tag.
2. Commit, tag and push, as the main README says. The workflow publishes the
   tarballs, the six packages and `SHA256SUMS`.
3. Update the AUR and COPR, as below.

## AUR

An AUR package is a git repository on `aur.archlinux.org` with a `PKGBUILD`
and a `.SRCINFO`. You need an AUR account with your SSH key added. For each
of `sual` and `sual-bin`, the first time:

```bash
git clone ssh://aur@aur.archlinux.org/sual.git aur-sual
```

Then at each release, on an Arch-based system with `pacman-contrib`:

```bash
cp packaging/aur/sual/PKGBUILD aur-sual/
cd aur-sual
updpkgsums                      # fills in the checksums of the new release
makepkg -f                      # builds, and runs the unit tests
makepkg --printsrcinfo > .SRCINFO
git add PKGBUILD .SRCINFO && git commit -m "Update to 0.2.0" && git push
```

Copy the checksums `updpkgsums` wrote back into `packaging/aur/`, so the
repository holds what the AUR holds.

Users then install with an AUR helper, `paru -S sual` or `yay -S sual`.
CachyOS ships `paru`. Arch Linux ARM on a Raspberry Pi 5 uses the same
packages, as both list `aarch64`.

## COPR

COPR builds RPMs for Fedora and hosts them as a dnf repository.

1. Sign in at <https://copr.fedorainfracloud.org> and create a project
   named `sual`. Select the Fedora chroots for `x86_64` and `aarch64`.
2. Install `copr-cli` and save its API token in `~/.config/copr`, as the
   COPR site's API page shows.
3. At each release, on Fedora, build the source package and send it:

```bash
sudo dnf install rpmdevtools copr-cli
spectool -g -C ~/rpmbuild/SOURCES packaging/fedora/sual.spec
rpmbuild -bs packaging/fedora/sual.spec
copr-cli build sual ~/rpmbuild/SRPMS/sual-0.2.0-1.*.src.rpm
```

COPR builds it once for each chroot, offline, and runs the unit tests in
`%check`. Users then install with:

```bash
sudo dnf copr enable <your-fas-name>/sual
sudo dnf install sual
```

To try the spec without COPR: `rpmbuild -ba packaging/fedora/sual.spec`.
