/* eslint-env node */
// zk-governance uses master for releases. Its main branch has a separate history.
module.exports = async function checkGovernanceCommit(github, sha) {
  if (typeof sha !== "string" || !/^[0-9a-f]{40}$/.test(sha)) {
    throw new Error("zk_governance_commit must be a full lowercase commit SHA");
  }
  const { data } = await github.rest.repos.compareCommitsWithBasehead({
    owner: "zksync-association",
    repo: "zk-governance",
    basehead: `${sha}...master`,
    per_page: 1,
  });
  if (data.merge_base_commit?.sha !== sha) {
    throw new Error(`zk_governance_commit ${sha} is not on zk-governance/master`);
  }
};
