const { setTimeout: sleep } = require("node:timers/promises");

// HexDocs serves a new version some seconds after Hex accepts it, so a 404 is
// retried for five minutes. Every other result is final.
async function verifyHexDocs(version, {
  fetch = globalThis.fetch, wait = sleep, attempts = 31, delay = 10_000,
} = {}) {
  if (!/^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$/.test(version || "")) {
    throw new Error("Expected an exact release version for HexDocs verification.");
  }
  const url = `https://slate.hexdocs.pm/${version}/index.html`;
  const failure = `HexDocs for slate v${version} not verified at ${url}; do not tag or finalize the GitHub Release`;
  let response;
  let html;
  for (let attempt = 1; ; attempt++) {
    try {
      response = await fetch(url, { redirect: "manual", signal: AbortSignal.timeout(30_000) });
      if (response.status === 200) html = await response.text();
    } catch (error) {
      throw new Error(`${failure}: ${error.message}`, { cause: error });
    }
    if (response.status !== 404 || attempt >= attempts) break;
    await wait(delay);
  }
  if (response.status !== 200) {
    throw new Error(`${failure}: HTTP ${response.status}. Exact-version documentation must be available before recovery can complete.`);
  }
  if (!html.includes(`<title>slate \u00b7 v${version}</title>`)) {
    throw new Error(`${failure}: page does not identify the exact package and version.`);
  }
}

if (require.main === module) {
  verifyHexDocs(process.env.RELEASE_VERSION).catch(error => {
    console.error(`::error::${error.message}`);
    process.exitCode = 1;
  });
}

module.exports = { verifyHexDocs };
