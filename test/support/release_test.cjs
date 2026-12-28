const assert = require("node:assert/strict");
const { mkdirSync, mkdtempSync, writeFileSync, readFileSync, rmSync } = require("node:fs");
const { createHash } = require("node:crypto");
const { tmpdir } = require("node:os");
const { join, resolve } = require("node:path");
const { spawnSync } = require("node:child_process");
const { test } = require("node:test");
const { createServer } = require("node:http");
const { latestRelease, beginPublication, verifyRelease, recordQualification } = require("../../.github/scripts/release.cjs");
const { verifyHexDocs } = require("../../.github/scripts/verify-hexdocs.cjs");

const SHA = "a".repeat(40);
const OTHER = "b".repeat(40);
const PR_HEAD = "d".repeat(40);
const DIGEST = "c".repeat(64);
const marker = {
  context: "trellis/sbom-qualification", state: "success",
  description: `SBOM sha256:${DIGEST}`,
  target_url: "https://github.com/test/slate/actions/runs/42/artifacts/7",
};
const repo = { owner: "test", repo: "slate" };
const pr = {
  number: 1, merged: true, merged_at: "2026-11-01T00:00:00Z", merge_commit_sha: SHA,
  head: { ref: "release/next", repo: { full_name: "test/slate" } },
  base: { ref: "main", repo: { full_name: "test/slate" } },
};
function fixture(options = {}) {
  const writes = [];
  const prs = options.prs || [pr];
  const missing = () => { throw Object.assign(new Error("Not found"), { status: 404 }); };
  const list = () => {};
  const statuses = () => {};
  const github = {
    paginate: async method => method === list ? (options.live ? [options.live] : prs) : options.statuses || [],
    rest: {
      pulls: { list },
      git: {
        getRef: async () => ({ data: options.tag
          ? { object: { type: "commit", sha: options.tag } } : missing() }),
      },
      actions: {
        getArtifact: async ({ artifact_id }) => {
          assert.equal(artifact_id, 7);
          if (options.artifactError) throw Object.assign(new Error("Artifact unavailable"), { status: options.artifactError });
          return { data: {
            id: 7, name: "slate-sbom", expired: false, digest: `sha256:${DIGEST}`,
            workflow_run: { id: 42 }, ...options.artifact,
          } };
        },
        getWorkflowRun: async () => ({ data: {
          id: 42, path: ".github/workflows/release.yml", head_sha: PR_HEAD,
          repository: { full_name: "test/slate" }, event: "pull_request", ...options.run,
        } }),
      },
      repos: {
        compareCommitsWithBasehead: async () => ({ data: { status: options.comparison || "ahead" } }),
        getContent: async ({ ref }) => {
          assert.equal(ref, SHA);
          return { data: { encoding: "base64", content: Buffer.from(
            options.manifest || 'name = "slate"\nversion = "2.2.2"\n',
          ).toString("base64") } };
        },
        listCommitStatusesForRef: statuses,
        getReleaseByTag: async () => ({ data: options.release || missing() }),
        createCommitStatus: async status => { writes.push(status); },
      },
    },
  };
  const context = options.context || { repo, runId: 42 };
  const fetch = async url => {
    assert.equal(url, "https://hex.pm/api/packages/slate/releases/2.2.2");
    return { ok: !options.hexError, status: options.hexError || 200 };
  };
  return { github, context, fetch, writes };
}
const qualification = f => recordQualification({ ...f, sha: SHA, id: "7", digest: DIGEST });
const verify = f => verifyRelease({ ...f, sha: SHA, number: "1", id: "7", digest: DIGEST });
const begin = f => beginPublication({ ...f, number: "1", expectedSha: SHA });

test("merged release reserves its approved revision once; revalidation does not write", async () => {
  const f = fixture({ statuses: [marker] });
  assert.deepEqual(await begin(f), {
    publish_sha: SHA, version: "2.2.2", pr_number: "1",
    canonical_sbom_id: "7", canonical_sbom_digest: DIGEST,
  });
  await qualification(f);
  await verify(f);
  assert.deepEqual(f.writes.map(item => [item.sha, item.context, item.state]),
    [[SHA, "trellis/release", "pending"]]);
});

test("latest release lookup excludes unrelated, unmerged, and fork PRs", async () => {
  assert.equal(await latestRelease(fixture({ prs: [] }).github, repo), null);
  for (const changed of [
    { merged_at: null }, { head: { ...pr.head, ref: "feature" } },
    { head: { ...pr.head, repo: { full_name: "fork/slate" } } },
    { base: { ...pr.base, ref: "other" } },
  ]) {
    const f = fixture({ prs: [{ ...pr, ...changed }] });
    assert.equal(await latestRelease(f.github, repo), null);
    assert.equal(f.writes.length, 0);
  }
});

test("current API merge state must agree with the event", async () => {
  for (const changed of [{ merged_at: null }, { merge_commit_sha: OTHER }, { merge_commit_sha: "main" }]) {
    const f = fixture({ live: { ...pr, ...changed } });
    await assert.rejects(begin(f), /latest merged release|Invalid release merge|current merged PR state/);
    assert.equal(f.writes.length, 0);
  }
});

test("recovery validates PR numbers and main ancestry before writing", async () => {
  for (const number of [undefined, "", "1; echo", "1e3", "999999999999999999999"]) {
    const f = fixture();
    await assert.rejects(beginPublication({ ...f, number }), /PR number/);
    assert.equal(f.writes.length, 0);
  }
  const f = fixture({ comparison: "diverged" });
  await assert.rejects(begin(f), /ancestor/);
  assert.equal(f.writes.length, 0);
  await assert.rejects(begin(fixture({ prs: [] })), /latest merged release/);
});

test("superseded merges and changed qualification cannot cross the mutation boundary", async () => {
  const newer = { ...pr, number: 2, merged_at: "2026-11-02T00:00:00Z", merge_commit_sha: OTHER };
  await assert.rejects(begin(fixture({ prs: [pr, newer] })), /superseded/);
  for (const options of [
    { prs: [pr, newer], statuses: [marker] },
    { prs: [pr, { ...newer, merge_commit_sha: SHA }], statuses: [marker] },
    { comparison: "diverged" },
    { statuses: [] }, { statuses: [{ ...marker, description: `SBOM sha256:${"d".repeat(64)}` }] },
    { tag: SHA, statuses: [marker, { context: "trellis/release", state: "success" }] },
  ]) {
    const f = fixture(options);
    await assert.rejects(verify(f), /selection changed|ancestor|qualification changed/);
    assert.equal(f.writes.length, 0);
  }
});

test("completed retries skip publication but an older success cannot hide failure", async () => {
  const options = { tag: SHA, statuses: [{ context: "trellis/release", state: "success" }] };
  const f = fixture(options);
  assert.deepEqual(await begin(f), {});
  assert.equal(f.writes.length, 0);
  await assert.rejects(begin(fixture({ ...options, tag: null })), /missing its tag/);
  const retry = fixture({
    ...options, statuses: [{ context: "trellis/release", state: "failure" }, ...options.statuses, marker],
  });
  assert.equal((await begin(retry)).publish_sha, SHA);
  assert.equal(retry.writes[0].state, "pending");
});

test("API failures and malformed manifests are errors, not no-ops", async () => {
  const f = fixture();
  f.github.rest.git.getRef = async () => { throw new Error("Forbidden"); };
  await assert.rejects(begin(f), /Forbidden/);
  for (const manifest of ['name = "other"\nversion = "2.2.2"', 'name = "slate"\nversion = "main"']) {
    await assert.rejects(begin(fixture({ manifest })), /manifest/);
  }
});

test("qualification records immutable evidence before publication and preserves original recovery identity", async () => {
  const f = fixture({ hexError: 404 });
  assert.deepEqual(await qualification(f), { id: "7", digest: DIGEST });
  assert.deepEqual(f.writes, [{ ...repo, sha: SHA, ...marker }]);
  const recovery = fixture({
    context: { repo, runId: 99 },
    tag: SHA, statuses: [marker, { context: "trellis/release", state: "failure" }],
  });
  assert.equal((await begin(recovery)).publish_sha, SHA);
  assert.deepEqual(await recordQualification({
    ...recovery, sha: SHA, id: "99", digest: "d".repeat(64),
  }), { id: "7", digest: DIGEST });
  await verify(recovery);
  assert.equal(recovery.writes.length, 1);
});

test("missing, expired, corrupt, conflicting, and wrong-workflow evidence blocks recovery", async () => {
  for (const [options, pattern] of [
    [{ tag: SHA }, /missing original/],
    [{ artifact: { expired: true }, statuses: [marker] }, /expired or conflicts/],
    [{ artifact: { digest: `sha256:${"d".repeat(64)}` }, statuses: [marker] }, /expired or conflicts/],
    [{ artifactError: 404, statuses: [marker] }, /unavailable/],
    [{ artifactError: 403, statuses: [marker] }, /unavailable/],
    [{ run: { path: ".github/workflows/ci.yml" }, statuses: [marker] }, /unexpected repository or workflow/],
    [{ run: { repository: { full_name: "fork/slate" } }, statuses: [marker] }, /unexpected repository or workflow/],
    [{ statuses: [{ ...marker, target_url: "https://evil.example/test/slate/actions/runs/42/artifacts/7" }] }, /Invalid canonical/],
    [{ statuses: [{ ...marker, description: "unknown" }] }, /Invalid canonical/],
    [{ statuses: [marker, { ...marker, description: `SBOM sha256:${"d".repeat(64)}` }] }, /Conflicting canonical/],
  ]) {
    const f = fixture(options);
    await assert.rejects(begin(f), pattern);
    assert.equal(f.writes.length, 0);
  }
});

test("publication cannot appoint replacement evidence, and failed Hex lookups block recording", async () => {
  for (const [options, pattern] of [
    [{}, /already started without original/],
    [{ release: { tag_name: "v2.2.2" }, hexError: 404 }, /already started without original/],
    [{ tag: SHA, hexError: 404 }, /already started without original/],
    [{ hexError: 500 }, /HTTP 500/],
  ]) {
    const f = fixture(options);
    await assert.rejects(qualification(f), pattern);
    assert.equal(f.writes.length, 0);
  }
});

test("evidence is accepted from the run heads GitHub reports for merges and recovery", async () => {
  for (const run of [
    { event: "pull_request", head_sha: PR_HEAD }, // Merge: the PR's last commit.
    { event: "workflow_dispatch", head_sha: OTHER }, // Recovery: the current main commit.
  ]) {
    const first = fixture({ hexError: 404, run });
    assert.deepEqual(await qualification(first), { id: "7", digest: DIGEST });
    assert.deepEqual(first.writes.map(item => [item.sha, item.context, item.description, item.target_url]),
      [[SHA, marker.context, marker.description, marker.target_url]]);
    const recorded = fixture({ statuses: [marker], run });
    await qualification(recorded);
    await verify(recorded);
    assert.equal(recorded.writes.length, 0);
    assert.equal((await begin(recorded)).canonical_sbom_id, "7");
  }
});

test("steps that push have git credentials, because checkouts keep none", () => {
  const workflow = readFileSync(".github/workflows/release.yml", "utf8");
  assert.doesNotMatch(workflow, /persist-credentials: true/);
  const steps = workflow.split(/\n      - /);
  for (const command of [/trellis tag create/, /trellis "\$\{args\[@\]\}"/]) {
    const pushing = steps.filter(step => command.test(step));
    assert.equal(pushing.length, 1, String(command));
    assert.match(pushing[0], /GH_TOKEN:/);
    const setup = pushing[0].indexOf("gh auth setup-git");
    assert.ok(setup >= 0 && setup < pushing[0].search(command), String(command));
  }
});

test("release policy loads from the workflow commit, not the commit being released", () => {
  const ci = readFileSync(".github/workflows/ci.yml", "utf8");
  const policy = ci.split("- name: Checkout release verification policy\n")[1].split("- name:")[0];
  assert.match(policy, /ref: \$\{\{ github\.sha \}\}/);
  const publish = readFileSync(".github/workflows/release.yml", "utf8").split("\n  publish:\n")[1].split("\n  complete:\n")[0];
  assert.match(publish, /git show "\$GITHUB_SHA:\.github\/scripts\/release\.cjs" > "\$RUNNER_TEMP\/release\.cjs"/);
  assert.doesNotMatch(publish, /require\('\.\/\.github\/scripts\/release\.cjs'\)/);
});

test("HexDocs verification requires the exact package and version over successful HTTP without redirects", async t => {
  let status = 200;
  let body = "<html><head><title>slate \u00b7 v2.2.2</title></head></html>";
  let requests = 0;
  const server = createServer((request, response) => {
    requests++;
    assert.equal(request.url, "/2.2.2/index.html");
    response.writeHead(status, { location: "/latest/index.html", "content-type": "text/html" });
    response.end(body);
  });
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise(resolve => {
    server.close(resolve);
    server.closeAllConnections();
  }));
  const fetchDocs = (url, options) => {
    assert.equal(url, "https://slate.hexdocs.pm/2.2.2/index.html");
    return fetch(`http://127.0.0.1:${server.address().port}/2.2.2/index.html`, options);
  };
  await verifyHexDocs("2.2.2", { fetch: fetchDocs, attempts: 1 });
  for (const code of [404, 403, 429, 500, 301, 302, 307, 308]) {
    status = code;
    await assert.rejects(verifyHexDocs("2.2.2", { fetch: fetchDocs, attempts: 1 }),
      new RegExp(`slate v2\\.2\\.2.*https://slate\\.hexdocs\\.pm/2\\.2\\.2/index\\.html.*do not tag.*HTTP ${code}`));
  }
  status = 200;
  for (const page of [
    "<title>slate \u00b7 v2.2.3</title>",
    "<title>other \u00b7 v2.2.2</title>",
    "<title>slate \u00b7 v2.2.2-rc.1</title>",
    "<html>Not found</html>",
  ]) {
    body = page;
    await assert.rejects(verifyHexDocs("2.2.2", { fetch: fetchDocs, attempts: 1 }), /page does not identify the exact package and version/);
  }
  assert.equal(requests, 13);
});

test("HexDocs verification waits for new documentation, but only while it is missing", async () => {
  const page = "<title>slate \u00b7 v2.2.2</title>";
  const run = async (statuses, body = page) => {
    let requests = 0;
    const waits = [];
    const result = await verifyHexDocs("2.2.2", {
      fetch: async () => {
        const status = statuses[Math.min(requests++, statuses.length - 1)];
        return { status, text: async () => body };
      },
      wait: async ms => { waits.push(ms); },
    }).then(() => "verified", error => error.message);
    return { result, requests, waits };
  };
  const late = await run([404, 404, 200]);
  assert.equal(late.result, "verified");
  assert.equal(late.requests, 3);

  const missing = await run([404]);
  assert.match(missing.result, /do not tag.*HTTP 404/);
  const total = missing.waits.reduce((sum, ms) => sum + ms, 0);
  assert.ok(total >= 120_000 && total <= 600_000, `waited ${total} ms`);

  for (const status of [403, 500, 301]) assert.equal((await run([status])).requests, 1);
  assert.equal((await run([200], "<title>slate \u00b7 v2.2.3</title>")).requests, 1);
});

test("HexDocs verification rejects invalid versions, network failures, and interrupted bodies", async () => {
  for (const version of [undefined, "", "latest", "../2.2.2", "2.2.2/index.html"]) {
    await assert.rejects(verifyHexDocs(version, {
      fetch: () => { assert.fail("Invalid versions must not make HTTP requests"); },
    }), /exact release version/);
  }
  for (const [fetch, message] of [
    [async () => { throw new Error("connection refused"); }, "connection refused"],
    [async () => { throw new DOMException("request timed out", "TimeoutError"); }, "request timed out"],
    [async () => ({ status: 200, text: async () => { throw new Error("body interrupted"); } }), "body interrupted"],
  ]) {
    await assert.rejects(verifyHexDocs("2.2.2", { fetch }),
      new RegExp(`HexDocs for slate v2\\.2\\.2 not verified.*do not tag.*${message}`));
  }
  await verifyHexDocs("3.0.0-rc.1", { fetch: async url => {
    assert.equal(url, "https://slate.hexdocs.pm/3.0.0-rc.1/index.html");
    return { status: 200, text: async () => "<title>slate \u00b7 v3.0.0-rc.1</title>" };
  } });
});

function checkoutFixture(t) {
  const root = mkdtempSync(join(tmpdir(), "slate-attestation-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(join(root, "bin"));
  const files = ["slate.tar", "sbom.json"].map(name => {
    const file = join(root, name);
    writeFileSync(file, name);
    return file;
  });
  const digests = files.map(file => createHash("sha256").update(readFileSync(file)).digest("hex"));
  const trace = join(root, "verified.jsonl");
  writeFileSync(join(root, "bin/gh"), `#!/usr/bin/env node
const assert = require("node:assert/strict");
const { appendFileSync, readFileSync } = require("node:fs");
const { spawnSync } = require("node:child_process");
const args = process.argv.slice(2);
const value = flag => args[args.indexOf(flag) + 1];
const predicateType = "https://github.com/tylerbutler/slate/attestations/source-checkout/v1";
if (args[0] === "api") {
  assert.equal(value("--method"), "GET");
  assert(args.includes("predicate_type=" + predicateType));
  const endpoint = args.find(arg => arg.startsWith("repos/"));
  assert(${JSON.stringify(digests)}.some(digest => endpoint === "repos/test/slate/attestations/sha256:" + digest));
  const pages = process.env.EVIDENCE === "wrong-second-file" && endpoint.endsWith(${JSON.stringify(digests[1])})
    ? [[{ valid: true, predicate: { repository: "test/slate", revision: ${JSON.stringify(OTHER)} } }]]
    : JSON.parse(process.env.PAGES);
  for (const page of args.includes("--paginate") ? pages : pages.slice(0, 1)) {
    const result = spawnSync("jq", ["-cr", value("--jq")], {
      input: JSON.stringify({ attestations: page.map(bundle => ({ bundle })) }), encoding: "utf8",
    });
    assert.equal(result.status, 0, result.stderr);
    process.stdout.write(result.stdout);
  }
  if (process.env.EVIDENCE === "partial-download") process.exit(1);
  process.exit(0);
}
assert.deepEqual(args.slice(0, 2), ["attestation", "verify"]);
assert.equal(value("--repo"), "test/slate");
assert.equal(value("--signer-workflow"), "test/slate/.github/workflows/ci.yml");
assert.equal(value("--predicate-type"), predicateType);
assert(args.includes("--bundle"));
const lines = readFileSync(value("--bundle"), "utf8").trim();
const bundles = lines ? lines.split("\\n").map(line => JSON.parse(line)) : [];
appendFileSync(${JSON.stringify(trace)}, JSON.stringify({ file: args[2], count: bundles.length }) + "\\n");
if (process.env.EVIDENCE === "unavailable") process.exit(1);
const verified = bundles.filter(bundle => bundle.valid).map(bundle => ({
  verificationResult: { statement: { predicate: bundle.predicate } },
}));
const result = spawnSync("jq", ["-r", value("--jq")], {
  input: JSON.stringify(verified), encoding: "utf8",
});
assert.equal(result.status, 0, result.stderr);
process.stdout.write(result.stdout);
`, { mode: 0o755 });
  const run = (pages, evidence = "", paths = files, revision = SHA) => spawnSync("bash",
    [resolve(".github/scripts/verify-checkout.sh"), revision, ...paths], {
      encoding: "utf8",
      env: { ...process.env, PATH: `${join(root, "bin")}:${process.env.PATH}`,
        GH_REPO: "test/slate", EVIDENCE: evidence, PAGES: JSON.stringify(pages) },
    });
  return { run, files, trace };
}

const checkoutBundle = (revision = SHA, repository = "test/slate", valid = true) => ({
  valid, predicate: { repository, revision },
});

test("signed checkout verification finds original matching evidence beyond newer signatures and page one", t => {
  const f = checkoutFixture(t);
  const newer = Array.from({ length: 100 }, () => checkoutBundle(OTHER));
  const result = f.run([newer, [checkoutBundle()]]);
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(readFileSync(f.trace, "utf8").trim().split("\n").map(JSON.parse),
    f.files.map(file => ({ file, count: 101 })));
});

test("signed checkout verification rejects exhausted, invalid, wrong-repository, and unavailable evidence", t => {
  const f = checkoutFixture(t);
  for (const [pages, evidence, files, revision] of [
    [[[checkoutBundle()]], "", [], "not-a-sha"],
    [[[]]],
    [[[], [checkoutBundle(OTHER)]]],
    [[[checkoutBundle(OTHER)], []]],
    [[[checkoutBundle(SHA, "fork/slate")]]],
    [[[checkoutBundle(OTHER)], [checkoutBundle(SHA, "test/slate", false)]]],
    [[[checkoutBundle()]], "unavailable"],
    [[[checkoutBundle()]], "partial-download"],
    [[[checkoutBundle()]], "wrong-second-file"],
  ]) {
    const result = f.run(pages, evidence, files, revision);
    assert.notEqual(result.status, 0, JSON.stringify({ evidence, revision, ...result }));
  }
});
