# Packaging

sual is served from its own package repositories on GitHub Pages, at
<https://kadirhan08.github.io/sual/>:

| Repository | For | Address |
| --- | --- | --- |
| pacman | Arch Linux, CachyOS, Arch Linux ARM | `arch/$arch` |
| dnf | Fedora x86_64 and aarch64 | `fedora` |
| apt | Raspberry Pi OS (64-bit), Debian, Ubuntu | `deb`, suite `stable` |

The site's front page says how to add each one.

| File | What it does |
| --- | --- |
| `nfpm.yaml` | Makes the `.deb`, `.rpm` and pacman packages of the static binaries. |
| `repo/build.sh` | Signs the packages and builds the three repositories. |
| `repo/index.html` | The site's front page. |

The packages install `/usr/bin/sual` and `/usr/share/doc/sual/README.md`,
and nothing else. The binary is static, so they depend on nothing but bash.
None of them change `~/.bashrc`; the user adds the `eval` line.

## How a release reaches the repositories

Pushing a tag runs `.github/workflows/release.yml`:

1. `build` tests, builds the binaries and makes the packages.
2. `repo` signs the packages with the repository key and builds the site.
3. `publish` makes the GitHub release, with the signed packages.
4. `deploy` puts the site on GitHub Pages.

The site holds only the newest version. Each deploy replaces it.

## Setting up, once

### The signing key

Every package and repository index is signed with one OpenPGP key. pacman
and apt refuse unsigned repositories, and dnf checks each package. Users
trust the key once, when they add the repository.

Make the key on your own computer, not in CI. It has no passphrase, because
CI signs without a person there; the GitHub secret is what protects it.

```bash
export GNUPGHOME=$(mktemp -d)
gpg --batch --passphrase '' --quick-gen-key "sual packages" rsa4096 sign never
gpg --list-secret-keys --with-colons | awk -F: '$1 == "fpr" { print $10; exit }'
```

The last line prints the key's fingerprint. Then store the secret key in
the repository's secrets, and keep a copy somewhere safe and offline:

```bash
gpg --armor --export-secret-keys | gh secret set REPO_SIGNING_KEY -R Kadirhan08/sual
gpg --armor --export-secret-keys > sual-signing-key.asc   # the backup
rm -rf "$GNUPGHOME"
```

Without the secret, the `repo` job stops and nothing is released. The
public key is put on the site as `sual.asc` and `sual.gpg` at every release.

Keep the same key for good. If it changes, every user has to trust the new
one by hand before they get updates. If it leaks, make a new one, replace
the secret, and tell users to remove the old one.

### GitHub Pages

1. In the repository's **Settings → Pages**, set **Source** to
   **GitHub Actions**.
2. In **Settings → Environments → github-pages**, under
   **Deployment branches and tags**, add a tag rule `v*`. Pages allows only
   the default branch at first, and releases deploy from tags.

To serve the site on a custom domain, set it in **Settings → Pages** and
put its address, such as `https://pkg.example.com`, in a repository
variable named `PAGES_URL`. The repository files then point there.

## Making a release

Set the new version in `build.zig.zon`, commit, tag and push, as the main
README says. Check the run on the Actions page. When `deploy` is done,
`pacman -Syu`, `dnf upgrade` and `apt upgrade` bring the new version.

## Trying it locally

`repo/build.sh` needs gpg, `repo-add` (pacman), `bsdtar`, `rpmsign`,
`createrepo_c` and `apt-ftparchive`. On Ubuntu they come from
`pacman-package-manager libarchive-tools createrepo-c rpm apt-utils`.
With a test key as the only secret key in `GNUPGHOME`, and the release
files in `dist/`:

```bash
SITE_URL=http://127.0.0.1:8000 packaging/repo/build.sh dist site
python3 -m http.server -d site 8000
```
