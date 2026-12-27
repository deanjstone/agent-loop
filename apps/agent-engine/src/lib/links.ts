// The link registry: every URL in the engine's code comes from here. Replace the placeholder hosts with yours.
import { createLinks } from "./links-core.js"

export const REGISTRY = {
  "revision": 1,
  "domain": "example.com",
  "cookieDomain": ".example.com",
  "tailnetHost": "invented-tailnet.ts.net",
  "entries": [
    {
      "id": "shell",
      "name": "Portal",
      "description": "Plans and the system map",
      "bucket": "internal",
      "status": "live",
      "host": "example.com",
      "path": "/",
      "hosting": "pages",
      "access": true,
      "switcher": true,
      "routes": ["/plans", "/plans/:slug"],
      "probe": { "status": 302 }
    },
    {
      "id": "loop-state",
      "name": "Loop-state MCP",
      "description": "The loop's shared state",
      "bucket": "tailnet",
      "status": "live",
      "port": 3791,
      "hosting": "tailnet",
      "access": false,
      "switcher": false,
      "routes": [],
      "probe": null
    }
  ]
} as const

export const { appUrl, routeUrl, apiUrl, mcpUrl, tailnetUrl, switcherApps, COOKIE_DOMAIN } = createLinks(REGISTRY)

export type LinkId = (typeof REGISTRY.entries)[number]["id"]
