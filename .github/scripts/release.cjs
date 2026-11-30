const BASE = "main";
const BRANCH = "release/next";
const STATUS = "trellis/release";
const QUALIFICATION = "trellis/sbom-qualification";
const SHA = /^[0-9a-f]{40}$/;
const DIGEST = /^[0-9a-f]{64}$/;
const VERSION = /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$/;

async function optional(request) {
  try {
    return (await request()).data;
  } catch (error) {
    if (error.status === 404) return null;
    throw error;
  }
}

function sameRelease(pr, repo) {
  const fullName = `${repo.owner}/${repo.repo}`;
  return pr.head?.ref === BRANCH && pr.base?.ref === BASE
    && pr.head.repo?.full_name === fullName && pr.base.repo?.full_name === fullName;
}

async function releaseTag(github, repo, version) {
  return optional(() => github.rest.git.getRef({
    ...repo, ref: `tags/v${version}`,
  }));
}

async function releaseVersion(github, repo, sha) {
  const { data } = await github.rest.repos.getContent({ ...repo, path: "gleam.toml", ref: sha });
  if (data.encoding !== "base64" || typeof data.content !== "string") {
    throw new Error("Cannot read the release manifest.");
  }
  const manifest = Buffer.from(data.content, "base64").toString("utf8");
  if (!/^name = "slate"$/m.test(manifest)) throw new Error("Expected the Slate manifest.");
  const version = manifest.match(/^version = "([^"]+)"$/m)?.[1];
  if (!version || !VERSION.test(version)) throw new Error("Invalid release manifest version.");
  return version;
}

function qualificationMarker(statuses, context) {
  const prefix = `${context.serverUrl || "https://github.com"}/${context.repo.owner}/${context.repo.repo}/actions/runs/`;
  let canonical;
  for (const status of statuses.filter(item => item.context === QUALIFICATION)) {
    const suffix = typeof status.target_url === "string" && status.target_url.startsWith(prefix)
      ? status.target_url.slice(prefix.length) : "";
    const ids = suffix.match(/^([1-9]\d*)\/artifacts\/([1-9]\d*)$/);
    const digest = status.description?.match(/^SBOM sha256:([0-9a-f]{64})$/)?.[1];
    if (status.state !== "success" || !ids || !digest
        || !Number.isSafeInteger(Number(ids[1])) || !Number.isSafeInteger(Number(ids[2]))) {
      throw new Error("Invalid canonical SBOM qualification marker.");
    }
    const marker = { run: ids[1], id: ids[2], digest };
    if (canonical && JSON.stringify(canonical) !== JSON.stringify(marker)) {
      throw new Error("Conflicting canonical SBOM qualification markers.");
    }
    canonical = marker;
  }
  return canonical;
}

async function validateArtifact(github, context, marker) {
  const artifact = (await github.rest.actions.getArtifact({
    ...context.repo, artifact_id: Number(marker.id),
  })).data;
  if (artifact.id !== Number(marker.id) || artifact.name !== "slate-sbom"
      || artifact.expired !== false || artifact.digest !== `sha256:${marker.digest}`
      || artifact.workflow_run?.id !== Number(marker.run)) {
    throw new Error("Original qualified SBOM artifact is expired or conflicts with its marker.");
  }
  const run = (await github.rest.actions.getWorkflowRun({
    ...context.repo, run_id: Number(marker.run),
  })).data;
  if (run.id !== Number(marker.run) || run.path !== ".github/workflows/release.yml"
      || run.repository?.full_name !== `${context.repo.owner}/${context.repo.repo}`
      || !["push", "pull_request", "workflow_dispatch"].includes(run.event)) {
    throw new Error("Canonical SBOM artifact came from an unexpected repository or workflow.");
  }
}

async function releaseState(github, context) {
  const statuses = await github.paginate(github.rest.repos.listCommitStatusesForRef, {
    ...context.repo, ref: context.sha,
  });
  return {
    complete: statuses.find(item => item.context === STATUS)?.state === "success",
    canonical: qualificationMarker(statuses, context),
  };
}

async function latestRelease(github, repo, requested) {
  const closed = await github.paginate(github.rest.pulls.list, {
    ...repo, state: "closed", base: BASE, sort: "updated", direction: "desc",
  });
  const latest = closed.filter(pr => pr.merged_at && sameRelease(pr, repo))
    .sort((a, b) => Date.parse(b.merged_at) - Date.parse(a.merged_at))[0];
  if (requested && latest?.number !== requested.number) {
    throw new Error("A newer release exists; cannot recover a superseded release.");
  }
  if (!latest) return null;
  const pr = requested || (await github.rest.pulls.get({
    ...repo, pull_number: latest.number,
  })).data;
  if (!pr.merged || !sameRelease(pr, repo) || !SHA.test(pr.merge_commit_sha || "")) {
    throw new Error("Invalid release merge.");
  }
  const comparison = (await github.rest.repos.compareCommitsWithBasehead({
    ...repo, basehead: `${pr.merge_commit_sha}...${BASE}`,
  })).data;
  if (!["ahead", "identical"].includes(comparison.status)) {
    throw new Error("Release merge is not an ancestor of main.");
  }
  return pr;
}

async function selectRelease({ github, context }) {
  const repo = context.repo;
  const manual = context.eventName === "workflow_dispatch";
  const inputs = context.payload.inputs || {};
  const recover = manual && inputs.operation === "recover";
  if (!["push", "pull_request", "workflow_dispatch"].includes(context.eventName)) {
    throw new Error("Unsupported release event.");
  }
  if (context.eventName !== "pull_request" && context.ref !== `refs/heads/${BASE}`) {
    throw new Error("Run release operations from main.");
  }
  if (manual) {
    if (!["prepare", "recover"].includes(inputs.operation)) throw new Error("Invalid operation.");
    if (recover && (inputs.pre || inputs.version || inputs.replace === "true")) {
      throw new Error("Recovery cannot change release intent.");
    }
    if (!recover) {
      if (inputs.pr_number) throw new Error("A PR number is only used for recovery.");
      if (inputs.replace === "true" && !inputs.pre && !inputs.version) {
        throw new Error("Replacing release intent requires an explicit pre or version.");
      }
    }
  }
  let requested;
  if (context.eventName === "pull_request") {
    const event = context.payload.pull_request;
    if (context.payload.action !== "closed" || !event?.merged || !sameRelease(event, repo)) {
      return {};
    }
    requested = (await github.rest.pulls.get({ ...repo, pull_number: event.number })).data;
    if (!requested.merged || !sameRelease(requested, repo)
        || requested.merge_commit_sha !== event.merge_commit_sha) {
      throw new Error("Release event does not match current merged PR state.");
    }
  } else if (recover) {
    if (!/^[1-9]\d*$/.test(inputs.pr_number || "") || !Number.isSafeInteger(Number(inputs.pr_number))) {
      throw new Error("Recovery requires a merged release PR number.");
    }
    requested = (await github.rest.pulls.get({
      ...repo, pull_number: Number(inputs.pr_number),
    })).data;
    if (!requested.merged || !sameRelease(requested, repo)) {
      throw new Error("Recovery requires a same-repository merged release PR into main.");
    }
  }
  const pr = await latestRelease(github, repo, requested);
  if (!pr) return { prepare: "true" };
  const sha = pr.merge_commit_sha;
  // The merged-PR event handles publication; its companion push has no work.
  if (context.eventName === "push" && context.sha === sha) return {};
  const version = await releaseVersion(github, repo, sha);
  const tag = await releaseTag(github, repo, version);
  const { complete, canonical } = await releaseState(github, { ...context, sha });
  if (complete) {
    if (!tag) throw new Error("Completed release is missing its tag.");
    return requested ? {} : { prepare: "true" };
  }
  if (!requested) {
    throw new Error(`Release PR #${pr.number} is incomplete; recover that PR before preparing another.`);
  }
  if (canonical) await validateArtifact(github, context, canonical);
  else if (tag) throw new Error("Already-tagged recovery is missing original SBOM qualification evidence.");
  await github.rest.repos.createCommitStatus({
    ...repo, sha, context: STATUS, state: "pending",
    description: "Qualifying and publishing the approved release merge",
  });
  return {
    publish_sha: sha, version, pr_number: String(pr.number),
    ...(canonical ? { canonical_sbom_id: canonical.id, canonical_sbom_digest: canonical.digest } : {}),
  };
}

async function recordQualification({ github, context, sha, id, digest, fetch = globalThis.fetch }) {
  if (!SHA.test(sha)) throw new Error("Invalid qualification revision.");
  const { complete, canonical } = await releaseState(github, { ...context, sha });
  if (complete) throw new Error("Release already completed during qualification.");
  if (canonical) {
    await validateArtifact(github, context, canonical);
    return { id: canonical.id, digest: canonical.digest };
  }
  if (!/^[1-9]\d*$/.test(id || "") || !Number.isSafeInteger(Number(id))
      || !DIGEST.test(digest || "") || !Number.isSafeInteger(context.runId) || context.runId < 1) {
    throw new Error("Invalid qualified SBOM artifact identity.");
  }
  const version = await releaseVersion(github, context.repo, sha);
  const release = await optional(() => github.rest.repos.getReleaseByTag({
    ...context.repo, tag: `v${version}`,
  }));
  const hex = await fetch(`https://hex.pm/api/packages/slate/releases/${version}`);
  if (release || hex.ok || await releaseTag(github, context.repo, version)) {
    throw new Error("Publication already started without original SBOM qualification evidence.");
  }
  if (hex.status !== 404) throw new Error(`Hex qualification check failed: HTTP ${hex.status}.`);
  const marker = { run: String(context.runId), id, digest };
  await validateArtifact(github, context, marker);
  await github.rest.repos.createCommitStatus({
    ...context.repo, sha, context: QUALIFICATION, state: "success",
    description: `SBOM sha256:${digest}`,
    target_url: `${context.serverUrl || "https://github.com"}/${context.repo.owner}/${context.repo.repo}/actions/runs/${marker.run}/artifacts/${id}`,
  });
  return { id, digest };
}

async function recordOutcome({ github, context, sha, qualification, publication }) {
  if (!SHA.test(sha)) throw new Error("Invalid completion revision.");
  const complete = qualification === "success" && publication === "success";
  await github.rest.repos.createCommitStatus({
    ...context.repo, sha, context: STATUS, state: complete ? "success" : "failure",
    description: complete ? "Hex, tags, and SBOM attachments complete" : "Recover the original release PR",
  });
}

async function verifyRelease({ github, context, sha, number, id, digest }) {
  if (!SHA.test(sha)) throw new Error("Invalid publication revision.");
  const pr = await latestRelease(github, context.repo);
  if (pr?.merge_commit_sha !== sha || String(pr.number) !== number) {
    throw new Error("Release selection changed; do not publish or tag.");
  }
  const { complete, canonical } = await releaseState(github, { ...context, sha });
  if (complete || !canonical || canonical.id !== id || canonical.digest !== digest) {
    throw new Error("Release completion or original SBOM qualification changed; do not publish.");
  }
  await validateArtifact(github, context, canonical);
}

module.exports = { selectRelease, verifyRelease, recordOutcome, recordQualification };
