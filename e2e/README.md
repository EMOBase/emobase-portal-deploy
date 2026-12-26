# End-to-end tests

`run.sh` starts a completely fresh, throwaway portal stack — MySQL,
Elasticsearch, Keycloak, genomics API + two workers, portal web, nginx,
JBrowse2 and SequenceServer — and runs black-box tests through the public
nginx entrypoint. It uses its own Docker network, project name, volumes and
temporary upload directory, so it can run beside a real deployment.

The tests cover:

- public entrypoints and JBrowse2 setup
- version/assembly creation and tus uploads
- upload-time BLAST setup + `BLAST:PUBLISH`
- `GENOMIC.GFF:SETUP_JBROWSE2` and species synonyms
- JBrowse2 annotation/track ordering and default-session membership
- `/release`: default switch, `.default-version`, no new jobs
- SequenceServer database titles, version scoping, real BLAST searches and
  the internal database registry
- track deletion and version deletion (including BLAST unpublish)

## Run

```bash
cd emobase-portal-deploy
./e2e/run.sh
```

By default the genomics and portal-web images are built from the sibling
checkouts `../emobase-genomics` and `../emobase-portal-web`:

```text
emobase-genomics/
emobase-portal-web/
emobase-portal-deploy/
```

Override the source paths if needed:

```bash
EMOBASE_GENOMICS_DIR=/path/to/emobase-genomics \
EMOBASE_PORTAL_WEB_DIR=/path/to/emobase-portal-web \
./e2e/run.sh
```

To test published images instead:

```bash
E2E_LOCAL_IMAGES=0 \
EMOBASE_GENOMICS_IMAGE=ghcr.io/emobase/emobase-genomics:dev \
EMOBASE_PORTAL_WEB_IMAGE=ghcr.io/emobase/emobase-portal-web:main \
./e2e/run.sh
```

## Test a new SequenceServer image

The BLAST image is pinned by default but overridable:

```bash
BLAST_IMAGE=wurmlab/sequenceserver:v3.3.0 ./e2e/run.sh
```

If it passes, update the default in `compose.yml` (and `.env.example`).

## Notes

- The portal API runs with `KEYCLOAK__DEV_BYPASS_AUTH=true` for this throwaway
  stack; API tests send an unsigned JWT with an email claim. Keycloak is not
  started unless `E2E_WITH_KEYCLOAK=1` is set.
- The e2e compose override resets the production container names so the stack
  can coexist with a running deployment.
- On failure, container logs and `ps` output are written to
  `${TMPDIR:-/tmp}/emobase-e2e-logs-<timestamp>/`.
- On Apple Silicon, SequenceServer is `linux/amd64` and needs Rosetta as
  described in [DEVELOPMENT.md](../DEVELOPMENT.md#blast-on-apple-silicon).
