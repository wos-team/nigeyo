import assert from "node:assert/strict";
import test from "node:test";
import { communityHandler, memoryPhotos, memoryStore, normalizeCode } from "./community.mjs";

const A = "a".repeat(64), B = "b".repeat(64), C = "c".repeat(64);
const bearer = (id) => `Bearer ${id}.${"f".repeat(64)}`;

function setup() {
  const notified = [];
  const handler = communityHandler({
    store: memoryStore(), photos: memoryPhotos(), deskKey: "demo-key",
    authenticate: async (token) => token.split(".")[0],
    notify: async (ids, message) => { notified.push({ ids, message }); },
  });
  const call = async (who, method, rawPath, body, query) => {
    const res = await handler({ requestContext: { http: { method } }, rawPath, queryStringParameters: query,
      headers: { authorization: who === "desk" ? "Bearer demo-key" : bearer(who) }, body: body === undefined ? undefined : JSON.stringify(body) });
    return { status: res.statusCode, body: res.body && res.headers["content-type"] === "application/json" ? JSON.parse(res.body) : res.body };
  };
  return { call, notified };
}

test("family: device code invite needs the invitee to accept", async () => {
  const { call, notified } = setup();
  let a = (await call(A, "PUT", "/v2/family/me", { name: "母", status: "safe" })).body;
  const b = (await call(B, "PUT", "/v2/family/me", { name: "ジャス" })).body;
  assert.match(a.me.code, /^[A-HJ-NP-Z2-9]{8}$/);
  a = (await call(A, "POST", "/v2/family/groups", { name: "家族" })).body;
  const gid = a.groups[0].id;

  const formatted = b.me.code.slice(0, 4).toLowerCase() + "-" + b.me.code.slice(4);
  assert.equal(normalizeCode(formatted), b.me.code);
  a = (await call(A, "POST", `/v2/family/groups/${gid}/invite`, { code: formatted })).body;
  assert.deepEqual(a.groups[0].pending.map((p) => p.name), ["ジャス"]);
  assert.equal(a.groups[0].members.length, 1, "not a member before accepting");
  assert.deepEqual(notified.at(-1).ids, [B]);

  assert.equal((await call(A, "POST", `/v2/family/groups/${gid}/invite`, { code: "ZZZZZZZZ" })).status, 404);
  assert.equal((await call(C, "POST", `/v2/family/groups/${gid}/accept`)).status, 404, "uninvited device cannot join");

  let bView = (await call(B, "GET", "/v2/family")).body;
  assert.equal(bView.invites[0].fromName, "母");
  bView = (await call(B, "POST", `/v2/family/groups/${gid}/accept`)).body;
  assert.deepEqual(bView.groups[0].members.map((m) => m.name).sort(), ["ジャス", "母"]);
  assert.equal(bView.invites.length, 0);
});

test("family: location is shared only while the person opts in", async () => {
  const { call } = setup();
  const gid = (await call(A, "POST", "/v2/family/groups", { name: "家族" })).body.groups[0].id;
  const code = (await call(B, "GET", "/v2/family")).body.me.code;
  await call(A, "POST", `/v2/family/groups/${gid}/invite`, { code });
  await call(B, "POST", `/v2/family/groups/${gid}/accept`);

  const here = { latitude: 35.17, longitude: 136.88, accuracy: 20 };
  await call(B, "PUT", "/v2/family/me", { location: here, battery: { level: 0.42, charging: false } });
  let seen = (await call(A, "GET", "/v2/family")).body.groups[0].members.find((m) => !m.isMe);
  assert.equal(seen.location, null);
  assert.equal(seen.battery.level, 0.42);

  await call(B, "PUT", "/v2/family/me", { shareLocation: true, location: here });
  seen = (await call(A, "GET", "/v2/family")).body.groups[0].members.find((m) => !m.isMe);
  assert.equal(seen.location.latitude, 35.17);

  await call(B, "PUT", "/v2/family/me", { shareLocation: false });
  seen = (await call(A, "GET", "/v2/family")).body.groups[0].members.find((m) => !m.isMe);
  assert.equal(seen.location, null, "turning sharing off also clears the last location");

  assert.equal((await call(B, "PUT", "/v2/family/me", { status: "fine" })).status, 400);
  assert.equal((await call(B, "PUT", "/v2/family/me", { location: { latitude: 200, longitude: 0 } })).status, 400);
});

test("family: rotating the code retires the old one; leaving the last member deletes the group", async () => {
  const { call } = setup();
  const old = (await call(B, "GET", "/v2/family")).body.me.code;
  const fresh = (await call(B, "POST", "/v2/family/code")).body.me.code;
  assert.notEqual(fresh, old);
  const gid = (await call(A, "POST", "/v2/family/groups", { name: "G" })).body.groups[0].id;
  assert.equal((await call(A, "POST", `/v2/family/groups/${gid}/invite`, { code: old })).status, 404);
  assert.equal((await call(A, "POST", `/v2/family/groups/${gid}/invite`, { code: fresh })).status, 200);
  const left = (await call(A, "POST", `/v2/family/groups/${gid}/leave`)).body;
  assert.equal(left.groups.length, 0);
  assert.equal((await call(B, "GET", "/v2/family")).body.invites.length, 0, "dangling invite removed with the group");
});

test("sos: reaches the group and the demo desk, and the desk status comes back", async () => {
  const { call, notified } = setup();
  const gid = (await call(A, "POST", "/v2/family/groups", { name: "家族" })).body.groups[0].id;
  await call(A, "PUT", "/v2/family/me", { name: "母" });
  await call(B, "PUT", "/v2/family/me", { name: "ジャス" });
  await call(A, "POST", `/v2/family/groups/${gid}/invite`, { code: (await call(B, "GET", "/v2/family")).body.me.code });
  await call(B, "POST", `/v2/family/groups/${gid}/accept`);

  assert.equal((await call(B, "POST", "/v2/family/sos", { needs: ["nope"] })).status, 400);
  let mine = (await call(B, "POST", "/v2/family/sos", { needs: ["injured", "injured"], note: "足をけが", location: { latitude: 35, longitude: 136 } })).body;
  assert.deepEqual(mine.mySos.needs, ["injured"]);
  assert.equal(mine.me.status.value, "needHelp");
  assert.deepEqual(notified.at(-1).ids, [A]);

  const alert = (await call(A, "GET", "/v2/family")).body.alerts[0];
  assert.equal(alert.name, "ジャス");
  assert.equal(alert.seen, false);
  await call(A, "POST", `/v2/family/sos/${alert.id}/seen`);
  assert.equal((await call(B, "GET", "/v2/family")).body.mySos.seenCount, 1);

  assert.equal((await call(A, "GET", "/desk/api/state")).status, 401, "app credentials do not open the desk");
  const desk = (await call("desk", "GET", "/desk/api/state")).body;
  assert.equal(desk.sos[0].note, "足をけが");
  assert.equal((await call("desk", "POST", `/desk/api/sos/${alert.id}`, { status: "received" })).status, 204);
  mine = (await call(B, "GET", "/v2/family")).body;
  assert.deepEqual(mine.mySos.history.map((h) => h.status), ["sent", "received"]);

  await call(B, "POST", `/v2/family/sos/${alert.id}/resolve`);
  assert.equal((await call(A, "GET", "/v2/family")).body.alerts.length, 0);
  assert.equal((await call(B, "GET", "/v2/family")).body.me.status.value, "safe", "ending an SOS reports safe");
});

test("reports: post with a JPEG, list nearby, confirm once, desk hides", async () => {
  const { call } = setup();
  const jpeg = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3]).toString("base64");
  assert.equal((await call(A, "POST", "/v2/reports", { type: "flooding", latitude: 35, longitude: 136, photo: Buffer.from("GIF89a").toString("base64") })).status, 400);
  assert.equal((await call(A, "POST", "/v2/reports", { type: "feltShaking", latitude: 35, longitude: 136 })).status, 400, "felt shaking needs an intensity");
  const posted = (await call(A, "POST", "/v2/reports", { type: "flooding", latitude: 35, longitude: 136, note: "膝まで", photo: jpeg })).body;
  assert.equal(posted.status, "unconfirmed");
  await call(A, "POST", "/v2/reports", { type: "feltShaking", intensity: "5-", latitude: 35.001, longitude: 136 });
  await call(A, "POST", "/v2/reports", { type: "fallenTree", latitude: 36, longitude: 137 });

  let list = (await call(B, "GET", "/v2/reports", undefined, { lat: "35", lon: "136" })).body.reports;
  assert.deepEqual(list.map((r) => r.type).sort(), ["feltShaking", "flooding"], "far report excluded");
  const photo = await call(B, "GET", `/v2/reports/${posted.id}/photo`);
  assert.equal(photo.status, 200);

  assert.equal((await call(A, "POST", `/v2/reports/${posted.id}/confirm`)).body.confirmations, 0, "reporter cannot confirm own report");
  await call(B, "POST", `/v2/reports/${posted.id}/confirm`);
  assert.equal((await call(B, "POST", `/v2/reports/${posted.id}/confirm`)).body.confirmations, 1);

  await call("desk", "POST", `/desk/api/reports/${posted.id}`, { status: "hidden" });
  list = (await call(B, "GET", "/v2/reports", undefined, { lat: "35", lon: "136" })).body.reports;
  assert.equal(list.some((r) => r.id === posted.id), false);
});

test("auth and body limits", async () => {
  const { call } = setup();
  const handler = communityHandler({ store: memoryStore(), photos: memoryPhotos(), authenticate: async () => null });
  assert.equal((await handler({ requestContext: { http: { method: "GET" } }, rawPath: "/v2/family", headers: { authorization: bearer(A) } })).statusCode, 403);
  assert.equal((await call(A, "PUT", "/v2/family/me", { name: "x".repeat(9000) })).status, 400);
  assert.equal((await call(A, "PUT", "/v2/family/me", { name: "x".repeat(41) })).status, 400);
  const page = await handler({ requestContext: { http: { method: "GET" } }, rawPath: "/desk", headers: {} });
  assert.match(page.body, /支援窓口/);
});
