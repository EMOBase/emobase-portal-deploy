#!/usr/bin/env python3
"""Black-box end-to-end checks for a running e2e portal stack.

Driven by e2e/run.sh; only uses the public nginx entrypoint plus docker
compose exec for assertions on the internal BLAST registry/default marker.
"""

import base64
import gzip
import io
import json
import os
import random
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile

BASE = os.environ["E2E_BASE_URL"].rstrip("/")
API = f"{BASE}/api/genomicsservice/v1"
PROJECT = os.environ["E2E_COMPOSE_PROJECT"]
PORTAL_DIR = os.environ["E2E_PORTAL_DIR"]
E2E_DIR = os.environ["E2E_E2E_DIR"]
ENV_FILE = os.environ["E2E_ENV_FILE"]
LOCAL_IMAGES = os.environ.get("E2E_LOCAL_IMAGES", "1") == "1"

VERSION1 = "e2e-v1"
VERSION2 = "e2e-v2"


def b64url(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


# Dev-bypass auth only needs a JWT with an email claim (no signature checked).
AUTH = "Bearer " + b64url(b'{"alg":"none","typ":"JWT"}') + "." + b64url(
    b'{"email":"e2e@example.org"}'
) + "."


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def http(method, url, *, headers=None, data=None, opener=None, timeout=120):
    hdrs = dict(headers or {})
    if url.startswith(API) and "Authorization" not in hdrs:
        hdrs["Authorization"] = AUTH
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    op = opener or urllib.request.build_opener()
    try:
        resp = op.open(req, timeout=timeout)
        return resp.status, resp.headers, resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.headers, exc.read()


def api_json(method, path, body=None, expected=200):
    data = None
    headers = {}
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    code, resp_headers, raw = http(method, API + path, headers=headers, data=data)
    expected_set = expected if isinstance(expected, (tuple, list, set)) else (expected,)
    if code not in expected_set:
        raise AssertionError(f"{method} {path}: status {code}, want {expected_set}: {raw[:800]!r}")
    if not raw:
        return None
    parsed = json.loads(raw)
    return parsed.get("data") if isinstance(parsed, dict) and "data" in parsed else parsed


def base_json(path, expected=200):
    code, _, raw = http("GET", BASE + path)
    if code != expected:
        raise AssertionError(f"GET {path}: status {code}, want {expected}: {raw[:800]!r}")
    return json.loads(raw)


def wait_for(label, fn, timeout=180, interval=0.5):
    deadline = time.time() + timeout
    last_exc = None
    while time.time() < deadline:
        try:
            result = fn()
            if result:
                return result
        except Exception as exc:  # keep polling through startup/transient states
            last_exc = exc
        time.sleep(interval)
    if last_exc:
        raise AssertionError(f"timed out waiting for {label}: {last_exc}") from last_exc
    raise AssertionError(f"timed out waiting for {label}")


def wait_health():
    def check():
        code, _, body = http("GET", API + "/health")
        return code == 200 and b"OK" in body

    wait_for("genomics API health", check, timeout=120)


def get_version_detail(name):
    return api_json("GET", f"/versions/{urllib.parse.quote(name)}/detail")


def get_jobs(name):
    return api_json("GET", f"/jobs?version={urllib.parse.quote(name)}")


def wait_jobs_done(name, expected_types=None, track_jobs_min=0, timeout=180):
    expected_types = set(expected_types or ())

    def check():
        jobs = get_jobs(name)
        failed = [j for j in jobs if j["status"] == "FAILED"]
        if failed:
            details = ", ".join(
                f"{j['id']} {j['type']}: {j.get('error')}" for j in failed
            )
            raise AssertionError(f"failed jobs for {name}: {details}")
        types = {j["type"] for j in jobs}
        if not expected_types.issubset(types):
            return None
        if track_jobs_min and sum(1 for j in jobs if j["type"] == "JBROWSE.TRACK") < track_jobs_min:
            return None
        if all(j["status"] == "DONE" for j in jobs):
            if get_version_detail(name)["status"] != "READY":
                return None
            return jobs
        return None

    return wait_for(f"jobs for {name} (expected {sorted(expected_types)})", check, timeout=timeout)


def upload(version_name, assembly_id, file_type, file_name, content, extra=None):
    metadata = {
        "fileType": file_type,
        "fileName": file_name,
        "version": version_name,
        "assembly": str(assembly_id),
    }
    metadata.update({k: str(v) for k, v in (extra or {}).items()})
    meta_header = ",".join(
        f"{k} {base64.b64encode(str(v).encode()).decode()}"
        for k, v in metadata.items()
    )
    code, headers, body = http(
        "POST",
        API + "/uploads/",
        headers={
            "Tus-Resumable": "1.0.0",
            "Upload-Length": str(len(content)),
            "Upload-Metadata": meta_header,
        },
        data=b"",
    )
    if code != 201:
        raise AssertionError(f"tus create {file_type} {file_name}: status {code}: {body[:800]!r}")
    location = headers.get("Location")
    if not location:
        raise AssertionError(f"tus create {file_type}: no Location header")
    patch_url = urllib.parse.urljoin(BASE + "/", location)
    code, headers, body = http(
        "PATCH",
        patch_url,
        headers={
            "Tus-Resumable": "1.0.0",
            "Upload-Offset": "0",
            "Content-Type": "application/offset+octet-stream",
        },
        data=content,
    )
    if code != 204:
        raise AssertionError(f"tus patch {file_type} {file_name}: status {code}: {body[:800]!r}")
    return patch_url.rstrip("/").split("/")[-1]


def gz(text: str) -> bytes:
    return gzip.compress(text.encode(), mtime=0)


def make_genome():
    rng = random.Random(20261226)
    seq = "".join(rng.choice("ACGT") for _ in range(1500))
    # A unique region for BLAST queries.
    query = seq[300:380]
    return seq, query


def make_protein():
    rng = random.Random(42)
    aas = "ACDEFGHIKLMNPQRSTVWY"
    seq = "M" + "".join(rng.choice(aas) for _ in range(119))
    return seq, seq[20:70]


def make_rna():
    rng = random.Random(77)
    seq = "".join(rng.choice("ACGT") for _ in range(300))
    return seq, seq[50:130]


def make_gff() -> str:
    return "\n".join(
        [
            "##gff-version 3",
            "chr1\te2e\tgene\t101\t220\t.\t+\t.\tID=gene1;Name=Gene1;description=First gene",
            "chr1\te2e\tmRNA\t101\t220\t.\t+\t.\tID=tx1;Parent=gene1",
            "chr1\te2e\texon\t101\t160\t.\t+\t.\tID=exon1;Parent=tx1",
            "chr1\te2e\texon\t181\t220\t.\t+\t.\tID=exon2;Parent=tx1",
            "chr1\te2e\tCDS\t101\t160\t.\t+\t0\tID=cds1;Parent=tx1",
            "chr1\te2e\tgene\t401\t520\t.\t-\t.\tID=gene2;Name=Gene2;description=Second gene",
            "chr1\te2e\tmRNA\t401\t520\t.\t-\t.\tID=tx2;Parent=gene2",
            "chr1\te2e\texon\t401\t520\t.\t-\t.\tID=exon3;Parent=tx2",
            "chr1\te2e\tCDS\t410\t500\t.\t-\t0\tID=cds2;Parent=tx2",
            "",
        ]
    )


def make_track_gff(feature_id: str) -> bytes:
    text = "\n".join(
        [
            "##gff-version 3",
            f"chr1\te2e\tfeature\t20\t60\t.\t+\t.\tID={feature_id}",
            f"chr1\te2e\tfeature\t200\t240\t.\t-\t.\tID={feature_id}_b",
            "",
        ]
    )
    return gz(text)


def make_track_bundle() -> bytes:
    buf = io.BytesIO()
    manifest = [
        "fileName,trackName,category,description,selectInDefaultSession,textIndex",
        "bundle1.sorted.gff.gz,Bundle Track 1,Extra,First bundle track,true,false",
        "bundle2.sorted.gff.gz,Bundle Track 2,Extra,Second bundle track,false,false",
    ]
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("manifest.csv", "\n".join(manifest) + "\n")
        archive.writestr("bundle1.sorted.gff.gz", make_track_gff("bundle_feat1"))
        archive.writestr("bundle2.sorted.gff.gz", make_track_gff("bundle_feat2"))
    return buf.getvalue()


def track_id_by_name(version_name, track_name):
    for job in get_jobs(version_name):
        if job["type"] == "JBROWSE.TRACK" and job.get("payload", {}).get("track_name") == track_name:
            payload = job["payload"]
            return "track-" + payload["file_id"], payload["file_id"]
    raise AssertionError(f"no JBROWSE.TRACK job for {track_name!r}")


def assert_tracks_in_config(assembly_key, expected_ids):
    cfg = base_json("/jbrowse/data/config.json")
    assemblies = {a.get("name") for a in cfg.get("assemblies", [])}
    assert assembly_key in assemblies, f"{assembly_key} missing from JBrowse assemblies {assemblies}"
    tracks = [t for t in cfg.get("tracks", []) if assembly_key in t.get("assemblyNames", [])]
    actual = [t.get("trackId") for t in tracks]
    assert actual == expected_ids, f"track order = {actual}, want {expected_ids}"
    return cfg


def find_assembly_view(cfg, assembly_key):
    for view in cfg.get("defaultSession", {}).get("views", []):
        init = view.get("init", view)
        if init.get("assembly") == assembly_key:
            return init
    raise AssertionError(f"no default-session view for {assembly_key}")


def track_ref_ids(view):
    ids = []
    for entry in view.get("tracks", []):
        if isinstance(entry, str):
            ids.append(entry)
        elif isinstance(entry, dict):
            ids.append(entry.get("trackId") or entry.get("configuration") or "")
    return ids


def compose_capture(args):
    cmd = [
        "docker",
        "compose",
        "-p",
        PROJECT,
        "--env-file",
        ENV_FILE,
        "-f",
        os.path.join(PORTAL_DIR, "compose.yml"),
    ]
    if LOCAL_IMAGES:
        cmd += ["-f", os.path.join(PORTAL_DIR, "compose.local.yml")]
    cmd += ["-f", os.path.join(E2E_DIR, "compose.e2e.yml")] + args
    env = dict(os.environ, COMPOSE_ANSI="never")
    for key in (
        "COMPOSE_PROJECT_NAME",
        "COMPOSE_FILE",
        "COMPOSE_PROFILES",
        "PUBLIC_SERVER",
        "HTTP_PORT",
        "PUBLIC_DATA_DIR",
        "EMOBASE_INFRA_NETWORK",
        "EMOBASE_GENOMICS_MYSQL__HOST",
        "EMOBASE_GENOMICS_MYSQL__PORT",
        "EMOBASE_GENOMICS_MYSQL__USER",
        "EMOBASE_GENOMICS_MYSQL__DATABASE",
        "EMOBASE_GENOMICS_ELASTICSEARCH__INDEX_PREFIX",
        "EMOBASE_GENOMICS_KEYCLOAK__DEV_BYPASS_AUTH",
        "KEYCLOAK_PUBLIC_URL",
        "KEYCLOAK_INTERNAL_URL",
        "KEYCLOAK_REALM",
        "KEYCLOAK_CLIENT_ID",
        "KEYCLOAK_CLIENT_SECRET",
        "KEYCLOAK_ADMIN",
        "KEYCLOAK_ADMIN_PASSWORD",
        "COCO_USERNAME",
        "COCO_PASSWORD",
        "AUTH_SECRET",
        "MYSQL_ROOT_PASSWORD",
        "EMOBASE_GENOMICS_IMAGE",
        "EMOBASE_PORTAL_WEB_IMAGE",
        "EMOBASE_GENOMICS_DIR",
        "EMOBASE_PORTAL_WEB_DIR",
    ):
        env.pop(key, None)
    result = subprocess.run(cmd, cwd=PORTAL_DIR, env=env, text=True, capture_output=True)
    if result.returncode != 0:
        raise AssertionError(
            f"compose {' '.join(args)} failed ({result.returncode}):\n{result.stdout}\n{result.stderr}"
        )
    return result.stdout


def registry_databases():
    out = compose_capture(
        ["exec", "-T", "blast", "curl", "-fsS", "http://127.0.0.1:4567/_emobase/databases"]
    )
    return json.loads(out)


def blast_submit(version_id, database_id, sequence, method="blastn"):
    jar = urllib.request.HTTPCookieProcessor()
    opener = urllib.request.build_opener(jar, NoRedirect())
    code, _, html = http("GET", f"{BASE}/blast/?version={version_id}", opener=opener)
    assert code == 200, f"GET /blast/: {code}"
    m = re.search(rb'name="_csrf" content="([^"]+)"', html)
    assert m, "blast page has no _csrf meta tag"
    csrf = m.group(1).decode()
    form = urllib.parse.urlencode(
        {
            "_csrf": csrf,
            "method": method,
            "sequence": sequence,
            "databases[]": database_id,
            "advanced": "",
        }
    ).encode()
    code, headers, body = http(
        "POST",
        f"{BASE}/blast/?version={version_id}",
        headers={"Content-Type": "application/x-www-form-urlencoded"},
        data=form,
        opener=opener,
    )
    return code, headers, body, opener


def blast_search(version_id, database_id, sequence, method="blastn"):
    code, headers, body, opener = blast_submit(version_id, database_id, sequence, method)
    if code not in (301, 302, 303, 307, 308):
        raise AssertionError(f"BLAST POST status {code}: {body[:800]!r}")
    location = headers.get("Location", "")
    match = re.search(r"/blast/([^/?#]+)(?:\?.*)?$", location)
    assert match, f"unexpected BLAST redirect location {location!r}"
    job_id = match.group(1)

    def done():
        code, _, body = http(
            "GET", f"{BASE}/blast/{job_id}.json?version={version_id}", opener=opener
        )
        if code == 202:
            return None
        if code != 200:
            raise AssertionError(f"BLAST result {job_id}: status {code}: {body[:500]!r}")
        return json.loads(body)

    return wait_for(f"BLAST result {job_id}", done, timeout=120)


def run():
    print("✓ health and public entrypoints")
    wait_health()
    for path, expected in [
        ("/", 200),
        ("/admin/versions", 200),
        ("/api/auth/session", 200),
        ("/api/genomicsservice/v1/public/versions", 200),
        ("/jbrowse/", 200),
        ("/blast/_emobase/databases", 404),
    ]:
        code, _, body = http("GET", BASE + path)
        assert code == expected, f"GET {path}: status {code}, want {expected}: {body[:300]!r}"

    print("✓ create version and assembly")
    v1 = api_json("POST", "/versions", {"name": VERSION1}, expected=201)
    version1_id = v1["id"]
    asm1 = api_json(
        "POST",
        f"/versions/{VERSION1}/assemblies",
        {"name": "E2E Assembly 1", "speciesName": "Drosophila melanogaster"},
        expected=201,
    )
    assembly1_id = asm1["id"]
    assembly1_key = f"v{version1_id}a{assembly1_id}"

    genome, genome_query = make_genome()
    protein, protein_query = make_protein()
    rna, rna_query = make_rna()

    print("✓ upload genomic.fna → JBrowse2 assembly + BLAST genome DB")
    upload(
        VERSION1,
        assembly1_id,
        "genomic.fna",
        "e2e_genomic.fna.gz",
        gz(f">chr1\n{genome}\n"),
    )
    wait_jobs_done(
        VERSION1,
        {
            "GENOMIC.FNA:SETUP_JBROWSE2",
            "GENOMIC.FNA:SETUP_BLAST",
            "BLAST:PUBLISH",
        },
    )

    print("✓ upload genomic.gff → annotation track/index + synonyms")
    upload(
        VERSION1,
        assembly1_id,
        "genomic.gff",
        "e2e_genomic.gff.gz",
        gz(make_gff()),
        extra={
            "geneIDKey": "ID",
            "trimPrefixChars": "0",
            "trimSuffixChars": "0",
        },
    )
    wait_jobs_done(
        VERSION1,
        {"GENOMIC.GFF", "SPECIES.SYNONYM", "GENOMIC.GFF:SETUP_JBROWSE2"},
    )

    print("✓ upload protein.faa and rna.fna → BLAST protein/RNA DBs")
    upload(
        VERSION1,
        assembly1_id,
        "protein.faa",
        "e2e_protein.faa.gz",
        gz(f">prot1\n{protein}\n"),
    )
    upload(
        VERSION1,
        assembly1_id,
        "rna.fna",
        "e2e_rna.fna.gz",
        gz(f">rna1\n{rna}\n"),
    )
    wait_jobs_done(
        VERSION1,
        {"PROTEIN.FAA", "RNA.FNA", "GENOMIC.FNA:SETUP_BLAST", "PROTEIN.FAA:SETUP_BLAST", "RNA.FNA:SETUP_BLAST"},
    )

    print("✓ upload single track and track bundle → upload order")
    single_file_id = upload(
        VERSION1,
        assembly1_id,
        "jbrowse.track",
        "single.sorted.gff.gz",
        make_track_gff("single_feat"),
        extra={
            "trackName": "Single Track",
            "category": "Extra",
            "description": "Single track",
            "selectInDefaultSession": "true",
            "textIndex": "false",
        },
    )
    wait_jobs_done(VERSION1, {"JBROWSE.TRACK"}, track_jobs_min=1)

    upload(
        VERSION1,
        assembly1_id,
        "jbrowse.track.bundle",
        "e2e_tracks.zip",
        make_track_bundle(),
    )
    wait_jobs_done(
        VERSION1,
        {"JBROWSE.TRACK.BUNDLE"},
        track_jobs_min=3,
    )

    single_track_id, single_track_file_id = track_id_by_name(VERSION1, "Single Track")
    bundle1_track_id, bundle1_file_id = track_id_by_name(VERSION1, "Bundle Track 1")
    bundle2_track_id, bundle2_file_id = track_id_by_name(VERSION1, "Bundle Track 2")
    annotation_track_id = f"{assembly1_key}.genomic.sorted.gff"
    cfg = assert_tracks_in_config(
        assembly1_key,
        [annotation_track_id, single_track_id, bundle1_track_id, bundle2_track_id],
    )
    view = find_assembly_view(cfg, assembly1_key)
    selected = track_ref_ids(view)
    assert selected == [annotation_track_id, single_track_id, bundle1_track_id], (
        f"default view selected tracks = {selected}"
    )

    print("✓ release switches the default with no new jobs")
    before_release = get_jobs(VERSION1)
    before_ids = {j["id"] for j in before_release}
    released = api_json("POST", f"/versions/{VERSION1}/release", expected=200)
    assert released.get("jobs") == [], f"release returned jobs: {released.get('jobs')}"
    after_ids = {j["id"] for j in get_jobs(VERSION1)}
    assert after_ids == before_ids, "release enqueued jobs"
    detail1 = get_version_detail(VERSION1)
    assert detail1["isDefault"] is True, "released version is not default"
    assert detail1["status"] == "READY", f"released version status = {detail1['status']}"
    assert compose_capture(["exec", "-T", "blast", "cat", "/db/.default-version"]).strip() == str(version1_id)

    print("✓ BLAST databases are published, titled, scoped and searchable")
    searchdata = base_json(f"/blast/searchdata.json?version={version1_id}")
    dbs = {d["name"]: d for d in searchdata["database"]}
    expected_names = {
        f"/db/{assembly1_key}-genome",
        f"/db/{assembly1_key}-protein",
        f"/db/{assembly1_key}-rna",
    }
    assert set(dbs) == expected_names, f"BLAST databases = {sorted(dbs)}, want {sorted(expected_names)}"
    titles = {name: dbs[name]["title"] for name in expected_names}
    assert titles[f"/db/{assembly1_key}-genome"] == "e2e-v1 — E2E Assembly 1 Genome"
    assert titles[f"/db/{assembly1_key}-protein"] == "e2e-v1 — E2E Assembly 1 Protein"
    assert titles[f"/db/{assembly1_key}-rna"] == "e2e-v1 — E2E Assembly 1 RNA"
    default_searchdata = base_json("/blast/searchdata.json")
    assert {d["name"] for d in default_searchdata["database"]} == expected_names

    genome_db_id = dbs[f"/db/{assembly1_key}-genome"]["id"]
    protein_db_id = dbs[f"/db/{assembly1_key}-protein"]["id"]
    result = blast_search(version1_id, genome_db_id, genome_query, "blastn")
    assert isinstance(result, dict) and result, "empty BLAST result"
    result_protein = blast_search(version1_id, protein_db_id, protein_query, "blastp")
    assert isinstance(result_protein, dict) and result_protein, "empty protein BLAST result"

    registry = registry_databases()
    registry_names = {d["name"] for d in registry}
    for suffix in ("genome", "protein", "rna"):
        assert f"{assembly1_key}-{suffix}" in registry_names, f"missing {assembly1_key}-{suffix} in registry"

    print("✓ deleting a track removes it from JBrowse2 config")
    deleted = api_json("DELETE", f"/upload-files/{single_track_file_id}", expected=200)
    assert deleted["type"] == "JBROWSE.TRACK:DELETE"
    wait_jobs_done(VERSION1, {"JBROWSE.TRACK:DELETE"})
    cfg = base_json("/jbrowse/data/config.json")
    remaining = [
        t.get("trackId")
        for t in cfg.get("tracks", [])
        if assembly1_key in t.get("assemblyNames", [])
    ]
    assert single_track_id not in remaining, "deleted track still in JBrowse config"
    assert annotation_track_id in remaining and bundle1_track_id in remaining

    print("✓ second version is scoped separately; deleting first removes its BLAST DBs")
    v2 = api_json("POST", "/versions", {"name": VERSION2}, expected=201)
    version2_id = v2["id"]
    asm2 = api_json(
        "POST",
        f"/versions/{VERSION2}/assemblies",
        {"name": "E2E Assembly 2", "speciesName": "Tribolium castaneum"},
        expected=201,
    )
    assembly2_id = asm2["id"]
    assembly2_key = f"v{version2_id}a{assembly2_id}"
    upload(
        VERSION2,
        assembly2_id,
        "genomic.fna",
        "e2e_genomic2.fna.gz",
        gz(f">chr1\n{genome}\n"),
    )
    wait_jobs_done(
        VERSION2,
        {
            "GENOMIC.FNA:SETUP_JBROWSE2",
            "GENOMIC.FNA:SETUP_BLAST",
            "BLAST:PUBLISH",
        },
    )
    api_json("POST", f"/versions/{VERSION2}/release", expected=200)
    detail2 = get_version_detail(VERSION2)
    assert detail2["isDefault"] is True, "second version is not default"
    assert compose_capture(["exec", "-T", "blast", "cat", "/db/.default-version"]).strip() == str(version2_id)

    search2 = base_json(f"/blast/searchdata.json?version={version2_id}")
    assert {d["name"] for d in search2["database"]} == {f"/db/{assembly2_key}-genome"}
    search1 = base_json(f"/blast/searchdata.json?version={version1_id}")
    assert {d["name"] for d in search1["database"]} == expected_names
    default_searchdata = base_json("/blast/searchdata.json")
    assert {d["name"] for d in default_searchdata["database"]} == {f"/db/{assembly2_key}-genome"}
    # Version filter must reject a database id from another version.
    db2_id = search2["database"][0]["id"]
    code, _, body, _ = blast_submit(version1_id, db2_id, genome_query, "blastn")
    assert code not in (301, 302, 303, 307, 308), (
        f"cross-version BLAST database was accepted: {code} {body[:400]!r}"
    )

    api_json("DELETE", f"/versions/{VERSION1}", expected=204)
    code, _, _ = http("GET", API + f"/versions/{VERSION1}/detail")
    assert code == 404, f"deleted version detail returned {code}"
    registry = registry_databases()
    registry_names = {d["name"] for d in registry}
    assert all(f"{assembly1_key}-{suffix}" not in registry_names for suffix in ("genome", "protein", "rna")), (
        f"deleted version databases still published: {sorted(registry_names)}"
    )
    cfg = base_json("/jbrowse/data/config.json")
    assert assembly1_key not in {a.get("name") for a in cfg.get("assemblies", [])}, (
        "deleted version assembly still in JBrowse config"
    )
    assert registry_databases() and any(
        d["name"] == f"{assembly2_key}-genome" for d in registry_databases()
    ), "remaining version's BLAST database was removed"


if __name__ == "__main__":
    try:
        run()
    except Exception:
        print("E2E test failed", file=sys.stderr)
        raise
    print("E2E passed")
