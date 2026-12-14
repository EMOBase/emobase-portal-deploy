# BLAST integration

SequenceServer is proxied at `/blast/`. Databases are built from a release by
the genomics workers, written to the `blast-data` volume, and loaded by
restarting the `blast` container. That is why the workers mount the Docker
socket and `BLAST_CONTAINER_NAME` must match the `blast` service.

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
- With neither, the extension reads `.default-version`, written by the worker
  after a release. If that file is missing, or points to a version with no
  databases, it lists every version.

The cookie is per browser and per origin. Two visitors, or two species on
different hosts, do not share it. It is a navigation fallback, not shared
server state.

## Database lifecycle

- A release builds one database per assembly and type with the genomics worker
  (`makeblastdb`), then restarts the blast container so SequenceServer rescans
  `/db`.
- Every released version keeps its databases. Promoting a new default no
  longer deletes the previous version's files, so older versions stay
  BLASTable. Deleting a version (or an assembly) still removes its databases.
- Titles are `{version} — {assembly} {type}`, for example
  `v0.0.3 — icTriCast1.1 Genome`. Existing databases keep their old title
  until that version is rebuilt.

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
image together with the extension and re-run the BLAST check in
`scripts/smoke-test.sh`.

## Troubleshooting

- `GET /blast/searchdata.json` lists the databases SequenceServer loaded. With
  a version selected, only that version's databases appear. An empty list
  explains a `502` or empty results.
- A version's databases appear only after the worker restarts the blast
  container, which happens when every BLAST job for the release is done.
- On Apple Silicon, the amd64 SequenceServer image needs Rosetta; see
  [DEVELOPMENT.md](DEVELOPMENT.md#blast-on-apple-silicon).
