#!/usr/bin/env node

const { readFileSync } = require("node:fs");
const { inspect } = require("node:util");
const { INFRA, branchTag, conflict, titleTag } = require("./release_tag");

const USAGE = "Usage: node pr_release_tag.js [--dry-run] <event.json>";
const HELP =
  "Start the PR title with the release it ships in: [v36], [v34-era], ..., or [infra] for work into main that isn't " +
  `tied to a release (CI, tooling, docs). For example: \`[v36] feat(interop): ...\` or \`[${INFRA}] ci: ...\`.`;

async function setTitle(pr, title) {
  const token = process.env.GH_TOKEN;
  if (!token) {
    throw new Error("GH_TOKEN is required");
  }
  const response = await fetch(pr.url, {
    method: "PATCH",
    headers: {
      Authorization: `Bearer ${token}`,
      Accept: "application/vnd.github+json",
      "Content-Type": "application/json",
    },
    body: JSON.stringify({ title }),
    signal: AbortSignal.timeout(30_000),
    redirect: "error",
  });
  await response.body?.cancel();
  if (!response.ok) {
    throw new Error(`GitHub HTTP ${response.status} updating the PR title`);
  }
}

async function main(argv) {
  const dryRun = argv.includes("--dry-run");
  const paths = argv.filter((arg) => arg !== "--dry-run");
  if (paths.length !== 1) {
    throw new Error(USAGE);
  }
  const { pull_request: pr } = JSON.parse(readFileSync(paths[0], "utf8"));
  const fork = pr.head.repo?.full_name !== pr.base.repo.full_name;
  const headTag = fork ? null : branchTag(pr.head.ref);
  const derived = headTag ?? branchTag(pr.base.ref);
  const tag = titleTag(pr.title);
  console.log(
    `title: ${inspect(pr.title)}; tag: ${tag}; branches ${pr.head.ref} -> ${pr.base.ref} say: ${derived}` +
      (fork ? " (a fork's head doesn't count)" : "")
  );

  const why = tag
    ? conflict(tag, derived, Boolean(headTag))
    : !derived && "No release tag, and the branches don't say which release";
  if (why) {
    console.log(`::error title=PR title release tag::${why}. ${HELP}`);
    process.exitCode = 1;
    return;
  }
  if (tag) {
    console.log("ok");
    return;
  }
  const title = `[${derived}] ${pr.title}`;
  console.log(`adding the tag the branches say: ${inspect(title)}`);
  if (!dryRun) {
    await setTitle(pr, title);
  }
}

main(process.argv.slice(2)).catch((error) => {
  console.error(error.message);
  process.exitCode = 1;
});
