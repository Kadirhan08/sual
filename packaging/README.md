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

The packages install `/usr/bin/sual`, `/usr/share/doc/sual/README.md` and
the license, and nothing else. The license is `/usr/share/licenses/sual/LICENSE`
in the pacman and RPM packages, and `/usr/share/doc/sual/copyright` in the
Debian one, where each distribution expects it. The binary is static, so they depend on nothing but bash.
None of them change `~/.bashrc`; the user adds the `eval` line.

## How a release reaches the repositories

Pushing a tag runs `.github/workflows/release.yml`:

1. `build` tests, builds the binaries and makes the packages.
2. `repo` waits for your approval, then signs the packages with the
   repository key and builds the site.
3. `publish` makes the GitHub release, with the signed packages.
4. `deploy` puts the site on GitHub Pages.

The site holds only the newest version. Each deploy replaces it.

## Setting up, once

Do these in order. Steps 1, 3 and 4 are in the repository's **Settings**.

### 1. The `release` environment

The signing key is kept in an environment, not in the repository's own
secrets, so that every release waits for you to approve it before anything
is signed.

In **Settings → Environments**, choose **New environment** and name it
`release`. Then:

* Under **Deployment protection rules**, tick **Required reviewers** and add
  yourself. Leave **Prevent self-review** off, or you cannot approve your
  own releases.
* Under **Deployment branches and tags**, choose **Selected branches and
  tags** and add a rule of type **Tag** with the pattern `v*`.

### 2. The signing key

Every package and repository index is signed with one OpenPGP key. pacman
and apt refuse unsigned repositories, and dnf checks each package. Users
trust the key once, when they add the repository.

Make the key on your own computer, not in CI. It has no passphrase, because
CI signs without a person there; the environment secret and the approval
are what protect it. You need `gpg` and `gh`, logged in to GitHub.

```bash
# A keyring of its own, in a new temporary directory.
export GNUPGHOME=$(mktemp -d)

# The key: RSA 4096, for signing only, with no expiry date.
gpg --batch --passphrase '' --quick-gen-key "sual packages" rsa4096 sign never
gpg --fingerprint

# The backup: the secret key, and the certificate that revokes it.
mkdir -m 700 sual-key-backup
gpg --armor --export-secret-keys > sual-key-backup/sual-signing-key.asc
cp "$GNUPGHOME"/openpgp-revocs.d/*.rev sual-key-backup/

# The secret key, as the REPO_SIGNING_KEY secret of the release environment.
gpg --armor --export-secret-keys | gh secret set REPO_SIGNING_KEY --env release -R Kadirhan08/sual

# Stop the gpg agent of this keyring, and remove the keyring.
gpgconf --kill gpg-agent
rm -rf "$GNUPGHOME"
unset GNUPGHOME
```

Move `sual-key-backup` into a password manager or onto an encrypted drive,
and delete it from the computer. Neither file has a passphrase: anyone who
has the key can sign packages that users of the repository will install.

* **If the secret is lost**, put the backup in the secret again:
  `gh secret set REPO_SIGNING_KEY --env release -R Kadirhan08/sual < sual-signing-key.asc`.
* **If the key leaks**, import the revocation certificate and publish the
  revoked key, make a new key, replace the secret, and tell users to remove
  the old key and trust the new one. Their package managers do not learn of
  the revocation by themselves.

Keep the same key for good otherwise. A new key means every user trusts it
again by hand. That is also why it has no expiry date: users' copies of the
key are files that do not update, so an expiry would stop their updates.

The public key goes on the site as `sual.asc` and `sual.gpg` at every
release, and its fingerprint on the site's front page. The main README's
Install section gives the fingerprint too, so users can check the site
against a second place. The key is:

```
FA55C2E200D26D37F4CBFA7BA45A8FA9B51F6399
```

### 3. GitHub Pages

1. In **Settings → Pages**, set **Source** to **GitHub Actions**.
2. In **Settings → Environments → github-pages**, under **Deployment
   branches and tags**, add a rule of type **Tag** with the pattern `v*`.
   Pages allows only the default branch at first, and releases deploy from
   tags.

To serve the site on a custom domain, set it in **Settings → Pages** and
put its address, such as `https://pkg.example.com`, in a repository
variable named `PAGES_URL`. The repository files then point there.

### 4. Who can make a release

Anyone who can push a `v*` tag can start a release. In **Settings → Rules →
Rulesets**, choose **New ruleset → New tag ruleset**:

* **Enforcement status**: Active.
* **Bypass list**: add **Repository admin**.
* **Target tags**: **Add target → Include by pattern**, `v*`.
* **Rules**: tick **Restrict creations**, **Restrict updates** and
  **Restrict deletions**.

Only admins can then create, move or delete release tags.

## Making a release

Set the new version in `build.zig.zon`, commit, tag and push, as the main
README says. On the run's page under **Actions**, choose **Review
deployments**, tick `release` and approve. When `deploy` is done,
`pacman -Syu`, `dnf upgrade` and `apt upgrade` bring the new version.

## Trying it locally

`repo/build.sh` needs gpg, `repo-add` (pacman, with makepkg's helper
scripts), `bsdtar`, `rpmsign`, `createrepo_c` and `apt-ftparchive`. On
Ubuntu they come from
`gpg gpg-agent pacman-package-manager makepkg libarchive-tools createrepo-c rpm apt-utils`.
With a test key as the only secret key in `GNUPGHOME`, and the release
files in `dist/`:

```bash
SITE_URL=http://127.0.0.1:8000 packaging/repo/build.sh dist site
python3 -m http.server -d site 8000
```
