#!/usr/bin/env node

const { createHash } = require("node:crypto");
const { readFileSync } = require("node:fs");
const { inspect } = require("node:util");
const { INFRA, branchTag, conflict, titleTag } = require("./release_tag");

const USAGE = [
  "Usage: node linear_review_queue.js [--dry-run] --event <event.json>",
  "       node linear_review_queue.js [--dry-run] --open-prs <prs.json>",
  "Set LINEAR_API_KEY and GH_TOKEN. LINEAR_RELEASE_PROJECTS is an optional JSON map of release tags to project IDs.",
  "--dry-run reads from Linear and GitHub and prints what it would change.",
].join("\n");

const TEAM_KEY = "EVM";
const LABEL = "era-contracts PR";
const AREA_GROUP = "Area";
const DRAFT_STATE = "In Progress";
const READY_STATE = "Code review";
const OPEN = new Set(["triage", "backlog", "unstarted", "started"]);
// Gap left between the last issue of a status and a new one in Linear's manual order.
const SORT_ORDER_STEP = 1000;
// GitHub lists at most 3000 files per PR.
const FILES_PER_PAGE = 100;
const MAX_FILE_PAGES = 30;
const ISSUE_KEY = /(?<![\p{L}\p{N}_])EVM-\d+(?![\p{L}\p{N}_])/giu;

// Area from the title's conventional-commit type and scope, after optional ticket keys and tags.
const TITLE = /^(?:\s*(?:\[[^\]]*\]|[A-Z]+-\d+))*\s*([\p{L}\p{N}_]+)(?:\(([^)]*)\))?!?:/u;
const TYPE_AREAS = new Map([
  ["ci", "CI"],
  ["docs", "Docs"],
  ["test", "Test-only"],
]);
const SCOPE_AREAS = [
  [/^(?:verifiers?|zisk|airbender)$/, "Verifier"],
  [/^protocol-ops$/, "protocol-ops"],
  [/^(?:zkip|poc|research)$/, "Research"],
  [/^(?:deploy-scripts|scripts|deploy)$/, "Scripts"],
  [/^(?:bootloader|interop|atomic-interop|state-transition|l1|l2|bridge|l1-contracts|system-contracts)$/, "Contracts"],
];
// First match wins. Tests don't count, and generated files count only when nothing else changed.
const TESTS =
  /(^|\/)(tests?|test-contracts|testdata)\/|\.(test|spec)\.[cm]?[jt]s$|\.t\.sol$|(^|\/)(tests\.rs|test_[^/]*\.py)$/;
const GENERATED = /(^|\/)((zkstack-out|output)\/|selectors$)|AllContractsHashes|^configs\//;
const PATH_AREAS = [
  [/^zkip-poc\//, "Research"],
  [/(^|\/)verifiers?\/|[Vv]erifier[^/]*\.sol$|^tools\/verifier-gen\//, "Verifier"],
  [/^tools\/upgrade-readiness-checker\//, "Upgrade"],
  [/^(l1|l2|da|system)-contracts\/(contracts|bootloader)\//, "Contracts"],
  [/(^|\/)upgrade-envs\//, "Upgrade"],
  [/^protocol-ops\//, "protocol-ops"],
  [/^(?!\.github\/)(.*\/)?(deploy-scripts|scripts)\//, "Scripts"],
  [/^\.github\//, "CI"],
  [/^(docs|protocol-docs|audits|\.oss-scanner)\/|\.md$/, "Docs"],
];
const RELEASE_LIKE_BRANCH = /^(?:draft|release)[/-]/;
const PR_URL = /^https:\/\/github\.com\/([^/]+\/[^/]+)\/pull\/(\d+)/;
const WRITE_PERMISSIONS = new Set(["admin", "write"]);
const permissionCache = new Map();

const ISSUE_FIELDS = `id identifier team { key } state { type } project { name }
  labels { nodes { name parent { name } } } attachments { nodes { url sourceType } }`;
const TEAM = `query ($key: String!, $label: String!, $group: String!) {
  teams(filter: { key: { eq: $key } }) {
    nodes {
      id
      label: labels(filter: { name: { eq: $label } }) { nodes { id } }
      areas: labels(filter: { parent: { name: { eq: $group } } }) { nodes { id name } }
      states { nodes { id name } }
    }
  }
}`;
// Together with TEAM, this exceeds Linear's complexity limit.
const PROJECTS = `query ($id: String!) {
  team(id: $id) {
    projects(first: 100, filter: { status: { type: { nin: ["completed", "canceled"] } } }) { nodes { id name } }
  }
}`;
const ATTACHED = `query ($url: String!) { attachmentsForURL(url: $url) { nodes { issue { ${ISSUE_FIELDS} } } } }`;
const BY_NUMBER = `query ($team: String!, $n: Float!) {
  issues(filter: { team: { key: { eq: $team } }, number: { eq: $n } }) { nodes { ${ISSUE_FIELDS} } }
}`;
const BY_ID = `query ($id: ID!) {
  issues(filter: { id: { eq: $id } }, includeArchived: true) { nodes { id identifier url archivedAt } }
}`;
const IN_STATE = `query ($team: ID!, $label: ID!, $state: ID!, $after: String) {
  issues(
    first: 250
    after: $after
    filter: { team: { id: { eq: $team } }, labels: { id: { eq: $label } }, state: { id: { eq: $state } } }
  ) {
    pageInfo { hasNextPage endCursor }
    nodes { sortOrder }
  }
}`;
const LABELS = `query ($id: String!) { issue(id: $id) { labels { nodes { id } } } }`;
const LINK_PR = `mutation ($id: String!, $url: String!) {
  attachmentLinkGitHubPR(issueId: $id, url: $url) { success attachment { sourceType } }
}`;
const ADD_LABEL = `mutation ($id: String!, $label: String!) { issueAddLabel(id: $id, labelId: $label) { success } }`;
const SET_PROJECT = `mutation ($id: String!, $p: String!) { issueUpdate(id: $id, input: { projectId: $p }) { success } }`;
const CREATE = `mutation ($input: IssueCreateInput!) { issueCreate(input: $input) { success issue { id identifier url } } }`;

class LinearError extends Error {}

class GitHubError extends Error {
  constructor(status) {
    super("GitHub HTTP " + status);
    this.status = status;
  }
}

async function gql(query, variables) {
  const token = process.env.LINEAR_API_KEY;
  if (!token) {
    throw new Error("LINEAR_API_KEY is required");
  }
  const response = await fetch("https://api.linear.app/graphql", {
    method: "POST",
    headers: { Authorization: token, "Content-Type": "application/json" },
    body: JSON.stringify({ query, variables }),
    signal: AbortSignal.timeout(30_000),
    redirect: "error",
  });
  if (!response.ok) {
    const error = (await response.text()).slice(0, 500);
    throw new LinearError("HTTP " + response.status + ": " + error);
  }
  const output = await response.json();
  if (output.errors?.length) {
    throw new LinearError(
      output.errors
        .map((error) => error.message)
        .join("; ")
        .slice(0, 500)
    );
  }
  return output.data;
}

async function github(path) {
  const token = process.env.GH_TOKEN;
  if (!token) {
    throw new Error("GH_TOKEN is required");
  }
  const response = await fetch("https://api.github.com/" + path, {
    headers: { Authorization: "Bearer " + token, Accept: "application/vnd.github+json" },
    signal: AbortSignal.timeout(30_000),
    redirect: "error",
  });
  if (!response.ok) {
    await response.body?.cancel();
    throw new GitHubError(response.status);
  }
  return response.json();
}

async function changedPullRequestFiles(url) {
  const [, repo, number] = PR_URL.exec(url);
  const files = [];
  for (let page = 1; page <= MAX_FILE_PAGES; page++) {
    const batch = await github(
      "repos/" + repo + "/pulls/" + number + "/files?per_page=" + FILES_PER_PAGE + "&page=" + page
    );
    files.push(...batch.map(({ filename }) => filename));
    if (batch.length < FILES_PER_PAGE) {
      return files;
    }
  }
  return null;
}

async function headInRepo(pr) {
  if (pr.fork === null) {
    const [, repo, number] = PR_URL.exec(pr.url);
    const data = await github("repos/" + repo + "/pulls/" + number);
    pr.fork = data.head.repo?.full_name !== repo;
  }
  return !pr.fork;
}

async function canPush(repo, login) {
  const key = repo + "/" + login;
  if (!permissionCache.has(key)) {
    try {
      const { permission } = await github(
        "repos/" + repo + "/collaborators/" + encodeURIComponent(login) + "/permission"
      );
      permissionCache.set(key, WRITE_PERMISSIONS.has(permission));
    } catch (error) {
      if (!(error instanceof GitHubError) || error.status !== 404) {
        throw error;
      }
      // Bots and deleted users can return 404.
      permissionCache.set(key, false);
    }
  }
  return permissionCache.get(key);
}

async function area(pr) {
  const releaseHead = RELEASE_LIKE_BRANCH.test(pr.branch) && (await headInRepo(pr));
  if (releaseHead || (/\b(sync|merge)\b/i.test(pr.title) && /\b(draft|release)\//.test(pr.title))) {
    return "Release";
  }
  const match = TITLE.exec(pr.title);
  if (match) {
    const kind = match[1].toLowerCase();
    const scope = (match[2] ?? "").toLowerCase();
    if (TYPE_AREAS.has(kind)) {
      return TYPE_AREAS.get(kind);
    }
    for (const [pattern, name] of SCOPE_AREAS) {
      if (pattern.test(scope)) {
        return name;
      }
    }
  }
  const files = await changedPullRequestFiles(pr.url);
  if (!files) {
    return null;
  }
  const nonTests = files.filter((file) => !TESTS.test(file));
  const nonGenerated = nonTests.filter((file) => !GENERATED.test(file));
  const candidates = nonGenerated.length ? nonGenerated : nonTests;
  for (const [pattern, name] of PATH_AREAS) {
    if (candidates.some((file) => pattern.test(file))) {
      return name;
    }
  }
  return files.length && !nonTests.length ? "Test-only" : null;
}

async function release(pr) {
  const branch = branchTag(pr.branch);
  const headTag = branch && (await headInRepo(pr)) ? branch : null;
  const derived = headTag ?? branchTag(pr.base);
  const tag = titleTag(pr.title);
  // A project set before the author fixes a conflicting tag would stay on the issue.
  return tag && conflict(tag, derived, Boolean(headTag)) ? null : (tag ?? derived);
}

async function loadTeam() {
  const data = await gql(TEAM, { key: TEAM_KEY, label: LABEL, group: AREA_GROUP });
  const [team] = data.teams.nodes;
  if (!team?.label.nodes.length) {
    throw new Error("Linear team " + TEAM_KEY + " or its label " + inspect(LABEL) + " not found");
  }
  const projects = await gql(PROJECTS, { id: team.id });
  return {
    id: team.id,
    label: team.label.nodes[0].id,
    areas: new Map(team.areas.nodes.map(({ name, id }) => [name, id])),
    states: new Map(team.states.nodes.map(({ name, id }) => [name, id])),
    projects: projects.team.projects.nodes,
  };
}

function releaseProject(tag, team) {
  // Infra work has no release project, even when a stale repo variable still maps it to one.
  if (!tag || tag === INFRA) {
    return null;
  }
  const chosen = JSON.parse(process.env.LINEAR_RELEASE_PROJECTS || "{}")[tag];
  if (chosen) {
    return team.projects.find(({ id }) => id === chosen);
  }
  if (!/^v\d+$/.test(tag)) {
    return null;
  }
  const pattern = new RegExp("(?<![\\p{L}\\p{N}_])" + tag + "(?![\\p{L}\\p{N}_])", "iu");
  const hits = team.projects.filter(({ name }) => pattern.test(name));
  return hits.length === 1 ? hits[0] : null;
}

async function attachedIssues(url) {
  const data = await gql(ATTACHED, { url });
  return data.attachmentsForURL.nodes.map(({ issue }) => issue).filter(Boolean);
}

async function linkedIssues(pr) {
  const found = new Map((await attachedIssues(pr.url)).map((issue) => [issue.identifier, issue]));
  // The PR body often mentions related tickets that aren't this PR's.
  const keys = new Set(((pr.branch + " " + pr.title).match(ISSUE_KEY) ?? []).map((key) => key.toUpperCase()));
  for (const key of [...keys].filter((key) => !found.has(key)).sort()) {
    const data = await gql(BY_NUMBER, { team: TEAM_KEY, n: Number(key.slice(TEAM_KEY.length + 1)) });
    for (const issue of data.issues.nodes) {
      found.set(issue.identifier, issue);
    }
  }
  return [...found.values()];
}

function prIssueId(url, team) {
  // Preserve the UUID v4 derived from the team and PR URL so existing tickets are reused.
  const bytes = createHash("sha256")
    .update(team.id + " " + url)
    .digest()
    .subarray(0, 16);
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = bytes.toString("hex");
  return [hex.slice(0, 8), hex.slice(8, 12), hex.slice(12, 16), hex.slice(16, 20), hex.slice(20)].join("-");
}

async function createdIssue(id) {
  const data = await gql(BY_ID, { id });
  return data.issues.nodes[0];
}

async function mutate(query, variables) {
  const [[name, result]] = Object.entries(await gql(query, variables));
  if (!result.success) {
    throw new LinearError(name + " failed");
  }
  return result;
}

async function linkPr(issueId, url) {
  let result;
  try {
    result = await mutate(LINK_PR, { id: issueId, url });
  } catch (error) {
    // A concurrent run may have linked it first.
    if (
      !(error instanceof LinearError) ||
      !(await attachedIssues(url)).some((issue) => issue.id === issueId && hasGitHubAttachment(issue, url))
    ) {
      throw error;
    }
    return;
  }
  const { sourceType } = result.attachment;
  if (sourceType !== "github") {
    return `Expected a GitHub attachment for issue ${issueId}, but Linear returned source type ${inspect(sourceType)}`;
  }
}

function hasGitHubAttachment(issue, url) {
  return issue.attachments.nodes.some((attachment) => attachment.url === url && attachment.sourceType === "github");
}

async function endOfState(team, stateId) {
  let highest = null;
  let after = null;
  do {
    const { issues } = await gql(IN_STATE, { team: team.id, label: team.label, state: stateId, after });
    for (const { sortOrder } of issues.nodes) {
      highest = highest === null ? sortOrder : Math.max(highest, sortOrder);
    }
    after = issues.pageInfo.hasNextPage ? issues.pageInfo.endCursor : null;
  } while (after !== null);
  return (highest ?? 0) + SORT_ORDER_STEP;
}

async function addLabel(issueId, labelId) {
  try {
    await mutate(ADD_LABEL, { id: issueId, label: labelId });
  } catch (error) {
    if (!(error instanceof LinearError)) {
      throw error;
    }
    // A concurrent run may have added it first.
    const { issue } = await gql(LABELS, { id: issueId });
    if (!issue.labels.nodes.some(({ id }) => id === labelId)) {
      throw error;
    }
  }
}

async function queue(pr, team, dryRun) {
  console.log(`PR ${pr.url} (${pr.draft ? "draft" : "ready"}, ${pr.branch} -> ${pr.base}): ${inspect(pr.title)}`);
  const [, repo] = PR_URL.exec(pr.url);
  const trusted = await canPush(repo, pr.author);
  const issueId = prIssueId(pr.url, team);
  let issues = trusted ? await linkedIssues(pr) : await attachedIssues(pr.url);
  if (!trusted) {
    const theirs = issues.filter(({ id }) => id !== issueId);
    issues = issues.filter(({ id }) => id === issueId);
    if (theirs.length) {
      console.log(
        `  @${pr.author} can't push to the repo: attached issues left alone: ${theirs.map((i) => i.identifier).join(", ")}`
      );
    }
    const queued = theirs.filter(
      (issue) =>
        issue.team.key === TEAM_KEY &&
        OPEN.has(issue.state.type) &&
        issue.labels.nodes.some(({ name }) => name === LABEL)
    );
    if (queued.length && !issues.length) {
      console.log(`  in the queue through ${queued.map((i) => i.identifier).join(", ")}: no issue of its own`);
      return;
    }
  }
  const ours = [];
  const closed = [];
  const others = [];
  for (const issue of issues) {
    if (issue.team.key !== TEAM_KEY) {
      others.push(issue.identifier);
    } else if (issue.id !== issueId && !OPEN.has(issue.state.type)) {
      // Leave closed tickets alone. The PR's own closed ticket still prevents a duplicate.
      closed.push(issue.identifier);
    } else {
      ours.push(issue);
    }
  }
  if (closed.length) {
    console.log(`  closed issues left alone: ${closed.join(", ")}`);
  }
  if (others.length) {
    console.log(`  attached to issues of other teams, left alone: ${others.join(", ")}`);
  }
  const project = releaseProject(await release(pr), team);
  // Report URL fallbacks after processing the other ticket updates for this PR.
  const linkFallbacks = [];
  let prArea;
  for (const issue of ours) {
    const labels = issue.labels.nodes;
    const needsLabel = !labels.some(({ name }) => name === LABEL);
    const needsLink = !hasGitHubAttachment(issue, pr.url);
    let areaLabel;
    if (!labels.some(({ parent }) => parent?.name === AREA_GROUP)) {
      if (prArea === undefined) {
        prArea = await area(pr);
      }
      areaLabel = team.areas.get(prArea);
    }
    const newProject = issue.project ? null : project;
    const changes = [
      needsLabel && `label ${inspect(LABEL)}`,
      needsLink && `attach ${inspect(pr.url)}`,
      areaLabel && `area ${inspect(prArea)}`,
      newProject && `project ${inspect(newProject.name)}`,
    ].filter(Boolean);
    console.log(`  ${issue.identifier}: ${changes.join(", ") || "nothing to do"}`);
    if (dryRun) {
      continue;
    }
    if (needsLabel) {
      await addLabel(issue.id, team.label);
    }
    if (needsLink) {
      const fallback = await linkPr(issue.id, pr.url);
      if (fallback) {
        linkFallbacks.push(`${issue.identifier}: ${fallback}`);
      }
    }
    if (areaLabel) {
      await addLabel(issue.id, areaLabel);
    }
    if (newProject) {
      await mutate(SET_PROJECT, { id: issue.id, p: newProject.id });
    }
  }
  if (linkFallbacks.length) {
    throw new Error(linkFallbacks.join("; "));
  }
  if (ours.length || others.length) {
    return;
  }

  let created = await createdIssue(issueId);
  if (created?.archivedAt) {
    console.log(`  ${created.identifier}, created for it earlier, is archived or deleted: left alone`);
    return;
  }
  if (created) {
    console.log(`  ${created.identifier}, created for it earlier, isn't linked: linking it`);
  } else {
    const state = pr.draft ? DRAFT_STATE : READY_STATE;
    const stateId = team.states.get(state);
    if (!stateId) {
      throw new Error(`Linear status ${inspect(state)} not found`);
    }
    const sortOrder = await endOfState(team, stateId);
    prArea = await area(pr);
    const labelIds = [team.label];
    if (team.areas.has(prArea)) {
      labelIds.push(team.areas.get(prArea));
    }
    console.log(
      `  no issue yet: creating one in ${TEAM_KEY}, status ${inspect(state)}, area ${inspect(prArea)}, ` +
        `project ${inspect(project?.name ?? null)}, sortOrder ${sortOrder}`
    );
    if (dryRun) {
      return;
    }
    try {
      const result = await mutate(CREATE, {
        input: {
          id: issueId,
          teamId: team.id,
          title: pr.title,
          labelIds,
          stateId,
          sortOrder,
          preserveSortOrderOnCreate: true,
          description: `Review-queue ticket for ${pr.url}, opened by @${pr.author} on GitHub.`,
          ...(project ? { projectId: project.id } : {}),
        },
      });
      created = result.issue;
    } catch (error) {
      if (!(error instanceof LinearError)) {
        throw error;
      }
      // A concurrent run may have created it first.
      created = await createdIssue(issueId);
      if (!created) {
        throw error;
      }
    }
    console.log(`  created ${created.identifier}: ${created.url}`);
  }
  if (!dryRun) {
    const fallback = await linkPr(created.id, pr.url);
    if (fallback) {
      throw new Error(fallback);
    }
  }
}

async function main(argv) {
  const dryRun = argv.includes("--dry-run");
  const args = argv.filter((arg) => arg !== "--dry-run");
  if (args.length !== 2 || !["--event", "--open-prs"].includes(args[0])) {
    throw new Error(USAGE);
  }
  const data = JSON.parse(readFileSync(args[1], "utf8"));
  let prs;
  if (args[0] === "--event") {
    const { pull_request: pr } = data;
    prs = [
      {
        url: pr.html_url,
        title: pr.title,
        branch: pr.head.ref,
        base: pr.base.ref,
        draft: pr.draft,
        author: pr.user.login,
        fork: pr.head.repo?.full_name !== pr.base.repo.full_name,
      },
    ];
  } else {
    prs = data.map((pr) => ({
      url: pr.url,
      title: pr.title,
      branch: pr.headRefName,
      base: pr.baseRefName,
      draft: pr.isDraft,
      author: pr.author.login,
      fork: null,
    }));
  }
  const team = await loadTeam();
  let failed = 0;
  for (const pr of prs) {
    try {
      await queue(pr, team, dryRun);
    } catch (error) {
      console.log(`::error title=Linear review queue::${pr.url}: ${error.message}`);
      failed++;
    }
  }
  if (failed) {
    throw new Error(`${failed} of ${prs.length} PRs failed`);
  }
}

main(process.argv.slice(2)).catch((error) => {
  console.error(error.message);
  process.exitCode = 1;
});
