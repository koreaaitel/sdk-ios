import test from "node:test"
import assert from "node:assert/strict"
import { registrationHandler } from "./registrations.mjs"

test("server binds org user and shared line and never forwards a direct dial", async () => {
  const id = "CR_" + "a".repeat(32)
  const deviceBindingId = "DB_" + "b".repeat(32)
  const path = "/v2/caller-registrations"
  const sent = []
  const handle = registrationHandler({
    apiKey: "fixture",
    authenticate: async (r) => r.headers.get("authorization") === "Bearer session" && "member",
    lookup: async () => ({ appId: "app", externalUserId: "alice", sharedNumber: "07000000000" }),
    send: async (url, opts) => {
      sent.push({url,...opts})
      return Response.json({ registrationId: id, status:"active", privateField: "hidden" })
    },
  })
  const post = (suffix, data, token = "session") => handle(new Request("https://example.invalid" + path + suffix, {
    method: "POST", body: JSON.stringify(data), headers: {authorization: "Bearer " + token, "X-Verify-User-Id":"other"},
  }))
  assert.equal((await post("", {deviceBindingId}, "unknown")).status, 401)
  assert.equal((await post("", {deviceBindingId, sharedNumber:"07000000001"})).status, 400)
  assert.equal((await post("/" + id + "/dial", {})).status, 404)
  assert.deepEqual(await (await post("", {deviceBindingId})).json(), {registrationId:id,status:"active"})
  assert.equal(sent.length, 1)
  assert.equal(sent[0].headers["X-Verify-User-Id"], "alice")
  assert.equal(sent[0].redirect, "error")
  assert.deepEqual(JSON.parse(sent[0].body), { deviceBindingId, sharedNumber:"07000000000" })
})
