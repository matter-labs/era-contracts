// Shared by the title check and the Linear project choice.
const INFRA = "infra";
// No space needed after the tag: `[v35]feat: ...` already has a tag.
const TAG = /^\[(v\d+(?:-era)?|infra)\]/i;
const RELEASE_BRANCH = /^(?:draft|release)\/v?0\.(\d+)[\d.]*(-era\b)?/;
const ERA_BRANCH = /^draft-v(\d+)-era/;
const RELEASE_TAG = /^v(\d+)(-era)?$/;

function titleTag(title) {
  return TAG.exec(title)?.[1].toLowerCase() ?? null;
}

function branchTag(branch) {
  const release = RELEASE_BRANCH.exec(branch);
  if (release) {
    return `v${release[1]}${release[2] ?? ""}`;
  }
  const era = ERA_BRANCH.exec(branch);
  return era ? `v${era[1]}-era` : null;
}

function conflict(tag, derived, fromHead) {
  if (!derived || tag === derived) {
    return null;
  }
  // A release head takes its own tag. Only stacked feature work can name a later release.
  if (!fromHead && tag !== INFRA) {
    const [, titleVersion, titleFlavor] = RELEASE_TAG.exec(tag);
    const [, branchVersion, branchFlavor] = RELEASE_TAG.exec(derived);
    if (titleFlavor === branchFlavor && BigInt(titleVersion) > BigInt(branchVersion)) {
      return null;
    }
  }
  return `the title says [${tag}], but the branches say [${derived}]`;
}

module.exports = { INFRA, titleTag, branchTag, conflict };
