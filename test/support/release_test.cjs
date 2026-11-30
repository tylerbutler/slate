const assert = require("node:assert/strict");
const { mkdirSync, mkdtempSync, writeFileSync, rmSync } = require("node:fs");
const { tmpdir } = require("node:os");
const { join, resolve } = require("node:path");
const { spawnSync } = require("node:child_process");
const { test } = require("node:test");
const { selectRelease, verifyRelease, recordOutcome, recordQualification } = require("../../.github/scripts/release.cjs");

const SHA = "a".repeat(40);
const OTHER = "b".repeat(40);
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
const push = { repo, eventName: "push", ref: "refs/heads/main", sha: OTHER, payload: {} };
const manual = inputs => ({
  repo, runId: 42, eventName: "workflow_dispatch", ref: "refs/heads/main", payload: { inputs },
});

function fixture(options = {}) {
  const writes = [];
  const prs = options.prs || [pr];
  const missing = () => { throw Object.assign(new Error("Not found"), { status: 404 }); };
  const list = () => {};
  const statuses = () => {};
  const github = {
    paginate: async method => method === list ? prs : options.statuses || [],
    rest: {
      pulls: { list, get: async ({ pull_number }) => ({
        data: options.live || prs.find(item => item.number === pull_number) || missing(),
      }) },
      git: {
        getRef: async () => ({ data: options.tag
          ? { object: { type: "commit", sha: options.tag } } : missing() }),
        getTag: async () => { throw new Error("Unexpected annotated tag"); },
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
          id: 42, path: ".github/workflows/release.yml",
          repository: { full_name: "test/slate" }, event: "workflow_dispatch", ...options.run,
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
  const context = options.context || {
    repo, runId: 42, eventName: "pull_request", payload: { action: "closed", pull_request: pr },
  };
  const fetch = async url => {
    assert.equal(url, "https://hex.pm/api/packages/slate/releases/2.2.2");
    return { ok: !options.hexError, status: options.hexError || 200 };
  };
  return { github, context, fetch, writes };
}
const qualification = f => recordQualification({ ...f, sha: SHA, id: "7", digest: DIGEST });
const verify = f => verifyRelease({ ...f, sha: SHA, number: "1", id: "7", digest: DIGEST });

test("merged release reserves its approved revision once; revalidation does not write", async () => {
  const f = fixture({ statuses: [marker] });
  assert.deepEqual(await selectRelease(f), {
    publish_sha: SHA, version: "2.2.2", pr_number: "1",
    canonical_sbom_id: "7", canonical_sbom_digest: DIGEST,
  });
  await qualification(f);
  await verify(f);
  assert.deepEqual(f.writes.map(item => [item.sha, item.context, item.state]),
    [[SHA, "trellis/release", "pending"]]);
});

test("first preparation needs no previous release", async () => {
  assert.deepEqual(await selectRelease(fixture({ context: push, prs: [] })), { prepare: "true" });
});

test("unrelated, unmerged, and fork PR events do not publish", async () => {
  for (const changed of [
    { merged: false }, { head: { ...pr.head, ref: "feature" } },
    { head: { ...pr.head, repo: { full_name: "fork/slate" } } },
    { base: { ...pr.base, ref: "other" } },
  ]) {
    const f = fixture({ context: {
      repo, eventName: "pull_request",
      payload: { action: "closed", pull_request: { ...pr, ...changed } },
    } });
    assert.deepEqual(await selectRelease(f), {});
    assert.equal(f.writes.length, 0);
  }
});

test("current API merge state must agree with the event", async () => {
  for (const changed of [{ merged: false }, { merge_commit_sha: OTHER }]) {
    const f = fixture({ live: { ...pr, ...changed } });
    await assert.rejects(selectRelease(f), /current merged PR state/);
    assert.equal(f.writes.length, 0);
  }
});

test("recovery validates intent, PR identity, and main ancestry", async () => {
  for (const [options, message] of [
    [{ context: manual({ operation: "recover" }) }, /PR number/],
    [{ context: manual({ operation: "recover", pr_number: "1; echo" }) }, /PR number/],
    [{ context: manual({ operation: "recover", pr_number: "999999999999999999999" }) }, /PR number/],
    [{ context: manual({ operation: "recover", pr_number: "1", pre: "none" }) }, /cannot change/],
    [{ context: manual({ operation: "unknown" }) }, /Invalid operation/],
    [{ context: { ...push, ref: "refs/heads/feature" } }, /from main/],
    [{ context: manual({ operation: "prepare", pr_number: "1" }) }, /only used for recovery/],
    [{ context: manual({ operation: "prepare", replace: "true" }) }, /requires an explicit/],
    [{ comparison: "diverged" }, /ancestor/],
    [{ context: manual({ operation: "recover", pr_number: "1" }),
      live: { ...pr, merged: false } }, /same-repository merged/],
  ]) {
    const f = fixture(options);
    await assert.rejects(selectRelease(f), message);
    assert.equal(f.writes.length, 0);
  }
});

test("superseded merges and changed qualification cannot cross the mutation boundary", async () => {
  const newer = { ...pr, number: 2, merged_at: "2026-11-02T00:00:00Z", merge_commit_sha: OTHER };
  await assert.rejects(selectRelease(fixture({ prs: [pr, newer] })), /superseded/);
  for (const options of [
    { prs: [pr, newer], statuses: [marker] },
    { prs: [pr, { ...newer, merge_commit_sha: SHA }], statuses: [marker] },
    { comparison: "diverged" },
    { statuses: [] }, { statuses: [{ ...marker, description: `SBOM sha256:${"d".repeat(64)}` }] },
    { statuses: [marker, { context: "trellis/release", state: "success" }] },
  ]) {
    const f = fixture(options);
    await assert.rejects(verify(f), /selection changed|ancestor|qualification changed/);
    assert.equal(f.writes.length, 0);
  }
});

test("incomplete release blocks automatic and manual preparation without legacy inference", async () => {
  for (const context of [push, manual({ operation: "prepare" })]) {
    for (const state of [undefined, "pending", "failure", "error"]) {
      const f = fixture({
        context, tag: SHA, release: { draft: false, tag_name: "v2.2.2" },
        statuses: state ? [{ context: "trellis/release", state }] : [],
      });
      await assert.rejects(selectRelease(f), /incomplete.*recover/);
      assert.equal(f.writes.length, 0);
    }
  }
});

test("release merge push is a no-op before and after publication", async () => {
  for (const state of [undefined, "pending", "failure", "success"]) {
    const f = fixture({
      context: { ...push, sha: SHA },
      statuses: state ? [{ context: "trellis/release", state }] : [],
    });
    assert.deepEqual(await selectRelease(f), {});
    assert.equal(f.writes.length, 0);
  }
});

test("completed retries are no-ops; subsequent main pushes can prepare", async () => {
  const options = { tag: SHA, statuses: [{ context: "trellis/release", state: "success" }] };
  for (const context of [undefined, manual({ operation: "recover", pr_number: "1" })]) {
    const f = fixture({ ...options, ...(context ? { context } : {}) });
    assert.deepEqual(await selectRelease(f), {});
    assert.equal(f.writes.length, 0);
  }
  assert.deepEqual(await selectRelease(fixture({ ...options, context: push })), { prepare: "true" });
  await assert.rejects(selectRelease(fixture({
    ...options, context: push,
    statuses: [{ context: "trellis/release", state: "failure" }, ...options.statuses],
  })), /incomplete/);
});

test("API failures and malformed manifests are errors, not no-ops", async () => {
  const f = fixture();
  f.github.rest.git.getRef = async () => { throw new Error("Forbidden"); };
  await assert.rejects(selectRelease(f), /Forbidden/);
  for (const manifest of ['name = "other"\nversion = "2.2.2"', 'name = "slate"\nversion = "main"']) {
    await assert.rejects(selectRelease(fixture({ manifest })), /manifest/);
  }
});

test("qualification records immutable evidence before publication and preserves original recovery identity", async () => {
  const f = fixture({ hexError: 404 });
  assert.deepEqual(await qualification(f), { id: "7", digest: DIGEST });
  assert.deepEqual(f.writes, [{ ...repo, sha: SHA, ...marker }]);
  const recovery = fixture({
    context: { ...manual({ operation: "recover", pr_number: "1" }), runId: 99 },
    tag: SHA, statuses: [marker, { context: "trellis/release", state: "failure" }],
  });
  assert.equal((await selectRelease(recovery)).publish_sha, SHA);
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
    await assert.rejects(selectRelease(f), pattern);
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

test("only successful qualification and publication mark completion", async () => {
  for (const [qualification, publication, state] of [
    ["success", "success", "success"], ["success", "failure", "failure"],
    ["cancelled", "skipped", "failure"],
  ]) {
    const f = fixture();
    await recordOutcome({ ...f, sha: SHA, qualification, publication });
    assert.equal(f.writes[0].state, state);
    assert.equal(f.writes[0].sha, SHA);
  }
});

test("signed checkout verification checks each file and rejects invalid or unavailable evidence", t => {
  const root = mkdtempSync(join(tmpdir(), "slate-attestation-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(join(root, "bin"));
  writeFileSync(join(root, "bin/gh"), `#!/usr/bin/env node
const assert = require("node:assert/strict");
const args = process.argv.slice(2);
assert.deepEqual(args.slice(0, 2), ["attestation", "verify"]);
assert.equal(args[args.indexOf("--repo") + 1], "test/slate");
assert.equal(args[args.indexOf("--signer-workflow") + 1], "test/slate/.github/workflows/ci.yml");
assert.equal(args[args.indexOf("--predicate-type") + 1], "https://github.com/tylerbutler/slate/attestations/source-checkout/v1");
assert.equal(args[args.indexOf("--jq") + 1], ${JSON.stringify(`any(.[]; .verificationResult.statement.predicate.repository == "test/slate" and .verificationResult.statement.predicate.revision == "${SHA}")`)});
if (process.env.EVIDENCE === "unavailable") process.exit(1);
console.log(args[2] === "bad.json" ? "false" : process.env.EVIDENCE);
`, { mode: 0o755 });
  const run = (evidence, files = ["slate.tar", "sbom.json"], revision = SHA) => spawnSync("bash",
    [resolve(".github/scripts/verify-checkout.sh"), revision, ...files], {
      encoding: "utf8",
      env: { ...process.env, PATH: `${join(root, "bin")}:${process.env.PATH}`,
        GH_REPO: "test/slate", EVIDENCE: evidence },
    });
  const valid = run("true");
  assert.equal(valid.status, 0, valid.stderr);
  for (const [evidence, files, revision] of [
    ["false"], ["unavailable"], [""], ["null"],
    ["true", ["slate.tar", "bad.json"]], ["true", [], "not-a-sha"],
  ]) {
    const result = run(evidence, files, revision);
    assert.notEqual(result.status, 0, JSON.stringify({ evidence, files, revision, ...result }));
  }
});
