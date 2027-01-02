import { requireSetting } from './settings.js'

/**
 * The config repo's two names while it is renamed (example_conf#1966, map example_conf#1401).
 * Read from AGENT_LOOP_CONFIG_REPO_OLD and AGENT_LOOP_CONFIG_REPO_NEW in AGENT_LOOP_SETTINGS
 * (default ~/.config/agent-loop/settings.env) or the environment.
 */
function configRepoNames(): { oldName: string; newName: string } {
  return {
    oldName: requireSetting('AGENT_LOOP_CONFIG_REPO_OLD').toLowerCase(),
    newName: requireSetting('AGENT_LOOP_CONFIG_REPO_NEW').toLowerCase(),
  }
}

/** One comparison key for a repo: lower-cased, with the config repo's old name read as its new one. */
export function repoKey(repo: string): string {
  const { oldName, newName } = configRepoNames()
  const name = repo.toLowerCase()
  return name === oldName ? newName : name
}

/** The same for `owner/repo#N` (or a store-only `ticket:<id>`, which has no repo). */
export function issueKey(issue: string): string {
  const at = issue.lastIndexOf('#')
  if (at === -1) return issue.toLowerCase()
  return repoKey(issue.slice(0, at)) + issue.slice(at)
}

/** The config repo's issue under its other name; null for any other repo or store-only ticket. */
export function otherIssueName(issue: string): string | null {
  const at = issue.lastIndexOf('#')
  if (at === -1) return null
  const { oldName, newName } = configRepoNames()
  const repo = issue.slice(0, at).toLowerCase()
  if (repo === oldName) return newName + issue.slice(at)
  if (repo === newName) return oldName + issue.slice(at)
  return null
}
