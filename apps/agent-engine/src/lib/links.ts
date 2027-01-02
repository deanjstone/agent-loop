// The link registry: every URL in the engine's code comes from here.
// Domain and tailnet host are read from AGENT_LOOP_SETTINGS (default ~/.config/agent-loop/settings.env).
import { createLinks, type LinkOptions } from "./links-core.js"
import { requireSetting } from "./settings.js"

export type LinkId = "shell" | "loop-state"
type SwitcherId = "shell"

export function buildRegistry(env: NodeJS.ProcessEnv = process.env) {
  const domain = requireSetting("AGENT_LOOP_DOMAIN", env)
  const tailnetHost = requireSetting("ARGUS_CONFIG_TAILNET_HOST_HOMELAB", env)
  return {
    revision: 1,
    domain,
    cookieDomain: `.${domain}`,
    tailnetHost,
    entries: [
      {
        id: "shell" as const,
        name: "Portal",
        description: "Plans and the system map",
        bucket: "internal" as const,
        status: "live" as const,
        host: domain,
        path: "/",
        hosting: "pages",
        access: true,
        switcher: true as const,
        routes: ["/plans", "/plans/:slug"] as const,
        probe: { status: 302 },
      },
      {
        id: "loop-state" as const,
        name: "Loop-state MCP",
        description: "The loop's shared state",
        bucket: "tailnet" as const,
        status: "live" as const,
        port: 3791,
        hosting: "tailnet",
        access: false,
        switcher: false as const,
        routes: [] as const,
        probe: null,
      },
    ],
  } as const
}

function links(env: NodeJS.ProcessEnv = process.env) {
  return createLinks(buildRegistry(env))
}

export const appUrl = (id: LinkId, options?: LinkOptions): string => links().appUrl(id, options)
export const routeUrl = (
  id: LinkId,
  path: string,
  params: Record<string, string | number> = {},
  options?: LinkOptions,
): string => links().routeUrl(id, path, params, options)
export const apiUrl = (id: LinkId, options?: LinkOptions): string => links().apiUrl(id, options)
export const mcpUrl = (id: LinkId, options?: LinkOptions): string => links().mcpUrl(id, options)
export const tailnetUrl = (id: LinkId, options?: LinkOptions): string => links().tailnetUrl(id, options)
export const switcherApps = (currentId: SwitcherId) => links().switcherApps(currentId)
export const cookieDomain = (): string => links().COOKIE_DOMAIN
