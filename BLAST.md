# BLAST integration

SequenceServer is proxied at `/blast/`. Databases are built per uploaded file
by the genomics workers, written to the `blast-data` volume, and published
into SequenceServer's in-memory database list through `blast/databases.rb`
(`PUT /_emobase/databases/:name`), without restarting the container.

`blast/emobase.rb` loads three extensions with `-r`:

- `version_filter.rb` selects one Database Version per request.
- `databases.rb` provides the internal publish/unpublish registry.
- `links_jbrowse2.rb` adds the Genome Browser link.

## Version scoping

SequenceServer has no version concept: it serves every database in `/db` and
accepts any id on `POST`. The species site resolves the selected Database
Version (URL override → cookie → default) and puts its numeric id on the BLAST
iframe URL:

```
/blast/?version=3
```

`blast/version_filter.rb`, loaded through `blast/emobase.rb` with `-r`, reads
that id and:

- scopes `Database.all` to the requested version, so the picker and tree list
  only that version;
- scopes `BLAST::Job#validate_databases`, so a POST naming another version's
  database is rejected;
- keeps `Database[]` and `Database.ids` global, so a result page opened after
  switching versions can still download its own hits;
- hides databases whose files no longer exist, so deleting a version or
  assembly takes effect without a container restart.

The version comes from the database name, `v{versionID}a{assemblyID}-{type}`.

### Where the version is carried

- The query string is the normal carrier: SequenceServer's `form.js` forwards
  `location.search` to `searchdata.json` and POSTs to `window.location.href`.
- `search.js` strips the query on reload, and the POST redirect goes to
  `/blast/<job-id>` without it. The first request that carries `?version=`
  therefore also stores it in a `blast-version` cookie (`Path=/blast`,
  `HttpOnly`, `SameSite=Lax`), which the extension reads when the query is
  gone.
- With neither, the extension reads `.default-version`, written by
  `ReleaseVersion` when setting the default version. If that file is missing,
  or points to a version with no databases, it lists every version.

The cookie is per browser and per origin. Two visitors, or two species on
different hosts, do not share it. It is a navigation fallback, not shared
server state.

## Database lifecycle

- A fresh deployment starts with an empty `/db`; `databases.rb` lets
  SequenceServer start with an empty collection instead of waiting for input or
  exiting, and the first `BLAST:PUBLISH` adds the first database.
- Uploading a blastable file (`genomic.fna`, `protein.faa`, `rna.fna`) runs
  `makeblastdb` in the genomics worker, then enqueues `BLAST:PUBLISH`, which
  calls `PUT /_emobase/databases/<name>` on the internal registry. The
  endpoint runs `blastdbcmd -db /db/<name> -metadata` and atomically updates
  one entry in `Database.collection`; no container restart is needed.
- `/release` only switches the default Database Version and writes
  `.default-version`; it does not touch BLAST.
- Every version keeps its databases. Promoting a new default no longer
  deletes the previous version's files, so older versions stay BLASTable.
- Deleting an assembly or version removes the database files and calls the
  batch `DELETE /_emobase/databases` endpoint best-effort to drop their
  in-memory entries; `present?` also hides files that are gone.
- Titles are `{version} — {assembly} {type}`, for example
  `v0.0.3 — icTriCast1.1 Genome`. Re-uploading a file rebuilds the database and
  updates its title via `PUT`.

## Genome Browser link

`blast/links_jbrowse2.rb` adds a **Genome Browser** link to hits from a
`*-genome` nucleotide database. It opens JBrowse2 at the hit coordinates with a
temporary BLAST-hit track; the assembly comes from the database name
(`v2a4-genome` → `v2a4`). Protein/RNA hits and mixed searches get no link.

The link points at the portal's `/jbrowse/` as a fallback. Species deployments
proxy `/blast/` on their own origin and embed the page in an iframe;
`blast/genomebrowser-link.js` turns a click into a navigation of that site's
`/genomebrowser` page in the current tab, carrying the location, assembly,
selected tracks and temporary hit track (`sessionTracks`).

## Image pin

The `blast` image is pinned to `wurmlab/sequenceserver:v3.2.0` because the
extension patches `Database.all` and `BLAST::Job#validate_databases`. Bump the
image together with the extension and re-run `./e2e/run.sh` (or
`BLAST_IMAGE=<candidate> ./e2e/run.sh` before changing the default) and the
BLAST check in `scripts/smoke-test.sh`.

## Troubleshooting

- `GET /blast/searchdata.json` lists the databases SequenceServer loaded. With
  a version selected, only that version's databases appear. An empty list
  explains a `502` or empty results.
- A version's databases appear after `BLAST:PUBLISH` succeeds for the uploaded
  file; check `GET /_emobase/databases` inside the `blast` container or
  `GET /blast/searchdata.json` when troubleshooting.
- Public requests to `/blast/_emobase/...` return 404 by design; the registry
  is reachable only on the internal Docker network.
- On Apple Silicon, the amd64 SequenceServer image needs Rosetta; see
  [DEVELOPMENT.md](DEVELOPMENT.md#blast-on-apple-silicon).
