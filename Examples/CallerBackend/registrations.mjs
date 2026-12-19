// Server only. authenticate() verifies the app session. lookup() reads the
// signed-in user's permissions from the customer's server-side directory.
export function registrationHandler({ apiKey, authenticate, lookup, send = fetch }) {
  if (!apiKey) throw new Error("Missing server credential")
  const reply = (status, body = {}) => Response.json(body, {
    status, headers: { "cache-control": "no-store" },
  })
  return async (request) => {
    const url = new URL(request.url)
    const match = /^\/v2\/caller-registrations(?:\/(CR_[a-f0-9]{32})(\/suspend)?)?$/.exec(url.pathname)
    if (!match || url.search) return reply(404)
    const method = request.method
    const allowed = !match[1] || match[2] ? ["POST"] : ["GET", "DELETE"]
    if (!allowed.includes(method)) return reply(405)
    const user = await authenticate(request)
    if (!user) return reply(401)
    const profile = await lookup(user)
    const valid = (s) => typeof s === "string" && /^[A-Za-z0-9_.:@-]{1,128}$/.test(s)
    if (!profile || !valid(profile.appId) || !valid(profile.externalUserId)) return reply(403)
    let body
    if (!match[1]) {
      if (typeof profile.sharedNumber !== "string" || !/^070[0-9]{8}$/.test(profile.sharedNumber)) return reply(403)
      const input = await request.json().catch(() => null)
      if (!input || Object.keys(input).length !== 1 ||
          typeof input.deviceBindingId !== "string" || !/^DB_[a-f0-9]{32}$/.test(input.deviceBindingId)) {
        return reply(400)
      }
      body = JSON.stringify({ deviceBindingId: input.deviceBindingId, sharedNumber: profile.sharedNumber })
    } else if (request.body !== null && (await request.arrayBuffer()).byteLength !== 0) {
      return reply(400)
    }
    try {
      const response = await send("https://api.koreaaitel.com" + url.pathname, {
        method, body, redirect: "error", signal: AbortSignal.timeout(10000),
        headers: {
          authorization: "Bearer " + apiKey,
          "X-Verify-App-Id": profile.appId, "X-Verify-User-Id": profile.externalUserId,
          ...(body ? { "content-type": "application/json" } : {}),
        },
      })
      if (!response.ok) return reply(response.status >= 400 ? response.status : 502)
      const { registrationId, status } = await response.json()
      if (typeof registrationId !== "string" || !/^CR_[a-f0-9]{32}$/.test(registrationId) || (match[1] && registrationId !== match[1]) ||
        !["active", "stopped", "suspended", "revoked", "expired"].includes(status)) return reply(502)
      return reply(200, { registrationId, status })
    } catch { return reply(502) }
  }
}
