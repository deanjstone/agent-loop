// OpenCode plugin for opencode-claude-api (config#2434).
//
// opencode-claude-api isolates XDG_CONFIG_HOME / XDG_DATA_HOME / XDG_STATE_HOME for
// OpenCode itself, while saving the caller's pre-wrapper values in
// OPENCODE_CLAUDE_API_ORIG_XDG_* variables. This shell create.before hook restores
// the caller's XDG paths on every tool shell so gh, git and other XDG-aware CLIs
// keep their normal config/auth without reading credential files directly.

const XDG_VARS = ["XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME"];

export function restoreXdgEnv(env, sourceEnv = process.env) {
  if (!env || typeof env !== "object") return;
  for (const name of XDG_VARS) {
    const setKey = `OPENCODE_CLAUDE_API_ORIG_${name}_SET`;
    const valKey = `OPENCODE_CLAUDE_API_ORIG_${name}`;
    if (sourceEnv[setKey] === "1") {
      env[name] = sourceEnv[valKey] ?? "";
    } else {
      delete env[name];
    }
    delete env[setKey];
    delete env[valKey];
  }
  delete env.OPENCODE_CONFIG_CONTENT;
}

export default {
  id: "opencode-claude-api.restore-xdg",
  setup(api) {
    api.shell.hook("create.before", (ctx) => {
      restoreXdgEnv(ctx?.env, process.env);
    });
  },
};
