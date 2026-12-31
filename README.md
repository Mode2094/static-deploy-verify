# deploy-verify

Deploy changed static files over SSH — with a backup, a checksum parity gate, a live
verification step, and automatic rollback. Dependencies: `bash`, `ssh`, `scp`, `tar`,
`curl`, `python3`, and `md5sum` on the remote host.

## The problem

Copying files to a web host by hand is the classic way to take a site down. A
half-finished upload, a truncated file, or a change nobody noticed until a page
returns 500. Worse, when it goes wrong there is usually no clean copy to go back to.

`deploy-verify.sh` makes the risky part boring by gating every step:

1. **Diff first.** Upload only the files whose `md5` actually differs on the remote.
   Everything else is skipped.
2. **Back up before touching anything.** Write a timestamped `tar.gz` of the web root
   and keep an unpacked rollback copy.
3. **Replace, then compare.** After copying each file, compare `md5(local) == md5(remote)`.
   A mismatch fails the gate.
4. **Verify live over HTTP.** Optionally check `200` on key paths, and compare the live
   `<title>` and `<meta name="description">` against the local file.
5. **Roll back on failure.** If any gate fails, the changed files are restored from the
   backup.

It changes **only the files you list**, and refuses to run if a protected file
(CSS/JS/`robots.txt`/`.htaccess` by default) appears in the deploy set.

## Usage

```bash
FILES="index.html about/index.html sitemap.xml" \
SSH_HOST=user@host \
WWW_DIR=domains/example.com/public_html \
SITE=https://example.com/ \
CHECK_PATHS="/ /about/ /robots.txt" \
./deploy-verify.sh
```

## Environment

| Variable | Required | Default | Meaning |
|---|---|---|---|
| `FILES` | yes | — | Space separated relative paths to deploy |
| `SSH_HOST` | yes | — | `user@host` |
| `WWW_DIR` | yes | — | Remote directory holding the public web root |
| `SITE` | yes | — | Public base URL, with trailing slash |
| `SSH_PORT` | no | `22` | SSH port |
| `SSH_KEY` | no | ssh agent/config | Private key path |
| `CHECK_PATHS` | no | none | Extra paths under `SITE` expected to return `200` |
| `PROTECT_RE` | no | `\.(css\|js)$\|robots\.txt$\|\.htaccess$` | Extended regex of paths that must never be deployed |
| `WORK` | no | `/tmp/deploy-verify` | Where logs and backups are kept |

Exit codes: `0` success, `1` a gate failed (rollback ran) or a required variable is
missing, `2` the deploy set contained a protected or missing file.

## Notes

- Written for **bash 3.2+** (the version shipped with macOS), so it avoids
  associative arrays and other 4.x-only features.
- The remote must be a normal Linux host where `md5sum`, `tar`, `gzip`, and `cp` exist.
- Nothing here is specific to any framework: it works for any tree of static files.
- This is an extracted, generalized version of the deploy routine used on a real
  production site; project-specific paths and checks have been removed.

## License

MIT — see [LICENSE](LICENSE).

---

**Project portfolio:** https://engmohammad.com/work/

## Use as a GitHub Action

The repository ships a composite action, so the same gates can run from a workflow.
Write the key from a secret first, then call the action:

```yaml
- name: Write deploy key
  run: |
    install -m 600 /dev/null /tmp/deploy_key
    printf '%s' "${{ secrets.DEPLOY_KEY }}" > /tmp/deploy_key

- uses: Mode2094/static-deploy-verify@v1
  with:
    files: 'index.html about/index.html sitemap.xml'
    host: 'user@example.com'
    www-dir: 'domains/example.com/public_html'
    site: 'https://example.com/'
    check-paths: '/ /about/ /robots.txt'
    ssh-key: '/tmp/deploy_key'
```

The action only maps its inputs to the documented environment variables above; all
gates, the backup and the rollback behave exactly as they do on the command line.

## Licence

MIT.
