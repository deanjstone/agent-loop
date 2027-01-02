// The agent-engine deploy workflow reads the engine's health back after the
// restart. It must pass the ARGUS_PORT name to that step through the step's
// own env, not rely on the runner's ambient environment (which it does not have).
import { readFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, expect, it } from 'vitest';

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../..');
const WORKFLOW_PATH = path.join(REPO_ROOT, '.github/workflows/agent-engine-deploy.yml');

const healthStepOf = (workflow: string): string => {
  const start = workflow.indexOf('name: Read health back after the restart');
  if (start === -1) {
    throw new Error('health step not found in agent-engine-deploy.yml');
  }
  const rest = workflow.slice(start);
  const nextStep = rest.indexOf('\n      - ', 1);
  return nextStep === -1 ? rest : rest.slice(0, nextStep);
};

describe('agent-engine deploy workflow', () => {
  it('passes ARGUS_PORT to the health read-back step through its env', async () => {
    const workflow = await readFile(WORKFLOW_PATH, 'utf8');
    const step = healthStepOf(workflow);

    expect(step).toMatch(/^\s+env:\n\s+ARGUS_PORT: "?\d+"?$/m);
    expect(step).toContain('127.0.0.1:${ARGUS_PORT}/health');
  });

  it('reads deploy runner labels from repository variables instead of hard-coding them', async () => {
    const cliWorkflow = await readFile(path.join(REPO_ROOT, '.github/workflows/agent-cli-deploy.yml'), 'utf8');
    const engineWorkflow = await readFile(WORKFLOW_PATH, 'utf8');
    const mcpWorkflow = await readFile(path.join(REPO_ROOT, '.github/workflows/loop-state-mcp-deploy.yml'), 'utf8');

    expect(cliWorkflow).toContain('runs-on: ${{ fromJSON(vars.AGENT_LOOP_WSL2_RUNNER) }}');
    expect(cliWorkflow).not.toMatch(/runs-on:\s*\[.*wsl2-deploy/);

    expect(engineWorkflow).toContain('runs-on: ${{ fromJSON(vars.AGENT_LOOP_WSL2_RUNNER) }}');
    expect(engineWorkflow).not.toMatch(/runs-on:\s*\[.*wsl2-deploy/);

    expect(mcpWorkflow).toContain('runs-on: ${{ fromJSON(vars.AGENT_LOOP_HOMELAB_RUNNER) }}');
    expect(mcpWorkflow).not.toMatch(/runs-on:\s*\[.*homelab/);
  });
});
