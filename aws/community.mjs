// Family groups, SOS and resident damage reports. One device = one person: there are no accounts,
// only the existing installation credential and a short device code that others use to invite you.
// Support desks are a demo (/desk) until real partners agree to receive SOS.
import { createHash, randomInt, randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";

export const STATUSES = ["safe", "evacuating", "needHelp"];
export const NEEDS = ["medicine", "hearing", "wheelchair", "noJapanese", "allergy", "injured", "chronic", "lostFamily"];
export const REPORT_TYPES = ["flooding", "fallenTree", "roadBlocked", "stepGap", "powerOutage", "buildingDamage", "feltShaking"];
export const INTENSITIES = ["1", "2", "3", "4", "5-", "5+", "6-", "6+", "7"];
export const SOS_STATES = ["sent", "received", "responding", "resolved"];
export const REPORT_STATES = ["unconfirmed", "confirmed", "resolved", "hidden"];
const CODE_ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"; // no 0/O, 1/I/L
const MAX_GROUPS = 5;
const MAX_MEMBERS = 20;
const SOS_TTL_S = 3 * 24 * 3600;
const REPORT_TTL_S = 7 * 24 * 3600;
const REPORT_RADIUS_M = 10_000;
const MAX_PHOTO_BYTES = 1_200_000;

export class Conflict extends Error {}

const memberRef = (id) => createHash("sha256").update("member:" + id).digest("hex").slice(0, 16);
const newCode = () => Array.from({ length: 8 }, () => CODE_ALPHABET[randomInt(CODE_ALPHABET.length)]).join("");
export const normalizeCode = (value) => typeof value === "string" ? value.toUpperCase().replace(/[^A-Z0-9]/g, "") : "";
const text = (value, max) => typeof value === "string" && value.trim().length <= max ? value.trim() : null;
const validCoordinate = (lat, lon) => Number.isFinite(lat) && Number.isFinite(lon) && Math.abs(lat) <= 90 && Math.abs(lon) <= 180;
const location = (value) => {
  if (value === null) return null;
  if (typeof value !== "object" || !validCoordinate(value.latitude, value.longitude)) return undefined;
  const accuracy = Number.isFinite(value.accuracy) ? Math.max(0, Math.min(value.accuracy, 100_000)) : null;
  return { latitude: value.latitude, longitude: value.longitude, accuracy };
};
export function distanceMeters(a, b) {
  const r = 6_371_000, rad = Math.PI / 180;
  const dLat = (b.latitude - a.latitude) * rad, dLon = (b.longitude - a.longitude) * rad;
  const h = Math.sin(dLat / 2) ** 2 + Math.cos(a.latitude * rad) * Math.cos(b.latitude * rad) * Math.sin(dLon / 2) ** 2;
  return 2 * r * Math.asin(Math.sqrt(h));
}

/// In-memory store for tests and the local dev server.
export function memoryStore() {
  const items = new Map();
  const k = (kind, id) => kind + "\u0000" + id;
  return {
    async get(kind, id) { const v = items.get(k(kind, id)); return v && structuredClone(v); },
    async put(kind, id, data, expected) {
      const current = items.get(k(kind, id));
      if ((expected ?? null) !== (current?.revision ?? null)) throw new Conflict();
      items.set(k(kind, id), { data: structuredClone(data), revision: randomUUID() });
    },
    async remove(kind, id) { items.delete(k(kind, id)); },
    async list(kind) {
      return [...items].filter(([key]) => key.startsWith(kind + "\u0000")).map(([key, v]) => [key.slice(kind.length + 1), structuredClone(v.data)]);
    },
  };
}

export function memoryPhotos() {
  const photos = new Map();
  return { async put(id, bytes) { photos.set(id, bytes); }, async get(id) { return photos.get(id) ?? null; } };
}

const deskAssets = Object.fromEntries([
  ["/desk", "index.html", "text/html; charset=utf-8"],
  ["/desk/desk.js", "desk.js", "text/javascript; charset=utf-8"],
  ["/desk/desk.css", "desk.css", "text/css; charset=utf-8"],
].map(([path, file, type]) => [path, [type, readFileSync(new URL("./desk/" + file, import.meta.url), "utf8")]]));
const securityHeaders = {
  "cache-control": "no-store",
  "content-security-policy": "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' blob:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
  "x-content-type-options": "nosniff",
  "referrer-policy": "no-referrer",
};
const json = (statusCode, data) => ({ statusCode, headers: { "content-type": "application/json", "cache-control": "no-store" },
  ...(data !== undefined && { body: JSON.stringify(data) }) });

export function communityHandler({ store, photos, authenticate, notify = async () => {}, deskKey, now = Date.now }) {
  // Read-modify-write with optimistic concurrency; `change` returns the new data, or undefined to leave it.
  async function update(kind, id, change) {
    for (let attempt = 0; attempt < 5; attempt++) {
      const current = await store.get(kind, id);
      const next = await change(current?.data);
      if (next === undefined) return current?.data;
      try {
        await store.put(kind, id, next, current?.revision);
        return next;
      } catch (error) {
        if (!(error instanceof Conflict)) throw error;
      }
    }
    throw new Error("concurrent update");
  }

  async function member(id) {
    const existing = (await store.get("family-member", id))?.data;
    if (existing) return existing;
    for (let attempt = 0; attempt < 5; attempt++) {
      const code = newCode();
      try { await store.put("family-code", code, { installationId: id }, null); }
      catch (error) { if (error instanceof Conflict) continue; throw error; }
      return update("family-member", id, (current) => current ?? {
        ref: memberRef(id), code, name: "", status: null, shareLocation: false, location: null, battery: null,
        groups: [], invites: [], sos: null, updatedAt: now(),
      });
    }
    throw new Error("code space exhausted");
  }

  const publicMember = (id, m, me) => ({
    ref: m.ref, name: m.name, status: m.status, battery: m.battery, updatedAt: m.updatedAt, isMe: id === me,
    location: m.shareLocation ? m.location : null,
  });

  async function sosView(id) {
    const sos = id && (await store.get("family-sos", id))?.data;
    return sos && sos.expiresAt * 1000 > now() ? sos : null;
  }

  async function snapshot(id) {
    const me = await member(id);
    const groups = [];
    const alerts = [];
    for (const gid of me.groups) {
      const group = (await store.get("family-group", gid))?.data;
      if (!group) continue;
      const members = [];
      for (const mid of group.members) {
        const m = (await store.get("family-member", mid))?.data;
        if (!m) continue;
        members.push(publicMember(mid, m, id));
        const sos = mid !== id && await sosView(m.sos);
        if (sos && sos.status !== "resolved" && !alerts.some((a) => a.id === sos.id)) {
          alerts.push({ id: sos.id, fromRef: m.ref, name: m.name, needs: sos.needs, note: sos.note, location: sos.location,
            status: sos.status, createdAt: sos.createdAt, seen: sos.seenBy.includes(me.ref) });
        }
      }
      const pending = [];
      for (const pid of group.pending) {
        const p = (await store.get("family-member", pid))?.data;
        if (p) pending.push({ ref: p.ref, name: p.name });
      }
      groups.push({ id: gid, name: group.name, meeting: group.meeting, members, pending });
    }
    const mine = await sosView(me.sos);
    return {
      me: { ref: me.ref, code: me.code, name: me.name, status: me.status, shareLocation: me.shareLocation,
        location: me.location, battery: me.battery },
      invites: me.invites,
      groups,
      alerts,
      mySos: mine && { id: mine.id, needs: mine.needs, note: mine.note, status: mine.status, history: mine.history,
        seenCount: mine.seenBy.length, recipients: mine.recipients.length, createdAt: mine.createdAt },
    };
  }

  async function groupRecipients(me) {
    const ids = new Set();
    for (const gid of me.groups) {
      const group = (await store.get("family-group", gid))?.data;
      for (const mid of group?.members ?? []) if (mid !== me.id) ids.add(mid);
    }
    return [...ids];
  }

  async function family(id, method, parts, body) {
    if (method === "GET" && parts.length === 0) return json(200, await snapshot(id));
    let me = await member(id);
    if (method === "PUT" && parts[0] === "me" && parts.length === 1) {
      const patch = {};
      if (body.name !== undefined) { if ((patch.name = text(body.name, 40)) === null) return json(400); }
      if (body.status !== undefined) {
        if (!STATUSES.includes(body.status)) return json(400);
        patch.status = { value: body.status, at: now() };
      }
      if (body.shareLocation !== undefined) {
        if (typeof body.shareLocation !== "boolean") return json(400);
        patch.shareLocation = body.shareLocation;
        if (!body.shareLocation) patch.location = null;
      }
      if (body.location !== undefined) {
        const value = location(body.location);
        if (value === undefined) return json(400);
        if (patch.shareLocation ?? me.shareLocation) patch.location = value && { ...value, at: now() };
      }
      if (body.battery !== undefined) {
        const b = body.battery;
        if (b !== null && !(typeof b === "object" && Number.isFinite(b.level) && b.level >= 0 && b.level <= 1 &&
            typeof b.charging === "boolean")) return json(400);
        patch.battery = b && { level: Math.round(b.level * 100) / 100, charging: b.charging, at: now() };
      }
      await update("family-member", id, (m) => ({ ...m, ...patch, updatedAt: now() }));
      return json(200, await snapshot(id));
    }
    if (method === "POST" && parts[0] === "code" && parts.length === 1) {
      let code;
      for (let attempt = 0; attempt < 5 && !code; attempt++) {
        const candidate = newCode();
        try { await store.put("family-code", candidate, { installationId: id }, null); code = candidate; }
        catch (error) { if (!(error instanceof Conflict)) throw error; }
      }
      if (!code) return json(503);
      const previous = me.code;
      await update("family-member", id, (m) => ({ ...m, code }));
      await store.remove("family-code", previous);
      return json(200, await snapshot(id));
    }
    if (method === "POST" && parts[0] === "groups" && parts.length === 1) {
      const name = text(body.name, 40);
      if (!name) return json(400);
      if (me.groups.length >= MAX_GROUPS) return json(409, { error: "too_many_groups" });
      const gid = randomUUID();
      await store.put("family-group", gid, { name, owner: id, members: [id], pending: [], meeting: null, createdAt: now() }, null);
      await update("family-member", id, (m) => ({ ...m, groups: [...m.groups, gid] }));
      return json(200, await snapshot(id));
    }
    if (parts[0] === "groups" && parts.length === 3 && (method === "POST" || (method === "PUT" && parts[2] === "meeting"))) {
      const gid = parts[1];
      const group = (await store.get("family-group", gid))?.data;
      if (!group) return json(404);
      const action = parts[2];
      if (action === "invite") {
        if (!group.members.includes(id)) return json(404);
        const target = (await store.get("family-code", normalizeCode(body.code)))?.data?.installationId;
        if (!target) return json(404, { error: "unknown_code" });
        if (target === id || group.members.includes(target)) return json(409, { error: "already_member" });
        if (group.members.length + group.pending.length >= MAX_MEMBERS) return json(409, { error: "group_full" });
        await update("family-group", gid, (g) => g.pending.includes(target) ? undefined : { ...g, pending: [...g.pending, target] });
        await update("family-member", target, (m) => m && !m.invites.some((i) => i.group === gid)
          ? { ...m, invites: [...m.invites, { group: gid, groupName: group.name, fromName: me.name, at: now() }] } : undefined);
        await notify([target], { type: "familyInvite", name: me.name, group: group.name });
        return json(200, await snapshot(id));
      }
      if (action === "accept" || action === "decline") {
        if (!group.pending.includes(id)) return json(404);
        if (action === "accept" && me.groups.length >= MAX_GROUPS) return json(409, { error: "too_many_groups" });
        await update("family-group", gid, (g) => ({ ...g, pending: g.pending.filter((p) => p !== id),
          members: action === "accept" ? [...g.members, id] : g.members }));
        await update("family-member", id, (m) => ({ ...m, invites: m.invites.filter((i) => i.group !== gid),
          groups: action === "accept" ? [...m.groups, gid] : m.groups }));
        return json(200, await snapshot(id));
      }
      if (action === "leave") {
        if (!group.members.includes(id)) return json(404);
        const next = await update("family-group", gid, (g) => ({ ...g, members: g.members.filter((m) => m !== id) }));
        await update("family-member", id, (m) => ({ ...m, groups: m.groups.filter((g) => g !== gid) }));
        if (!next.members.length) {
          for (const pid of next.pending) await update("family-member", pid, (m) => m && { ...m, invites: m.invites.filter((i) => i.group !== gid) });
          await store.remove("family-group", gid);
        }
        return json(200, await snapshot(id));
      }
      if (action === "meeting" && method === "PUT") {
        if (!group.members.includes(id)) return json(404);
        let meeting = null;
        if (body.meeting !== null) {
          const name = text(body.meeting?.name, 60);
          if (!name || !validCoordinate(body.meeting?.latitude, body.meeting?.longitude)) return json(400);
          meeting = { name, latitude: body.meeting.latitude, longitude: body.meeting.longitude };
        }
        await update("family-group", gid, (g) => ({ ...g, meeting }));
        return json(200, await snapshot(id));
      }
      return json(404);
    }
    if (method === "POST" && parts[0] === "sos" && parts.length === 1) {
      const needs = Array.isArray(body.needs) ? [...new Set(body.needs)] : null;
      const note = text(body.note ?? "", 280);
      const where = body.location === undefined ? null : location(body.location);
      if (!needs || needs.some((n) => !NEEDS.includes(n)) || note === null || where === undefined) return json(400);
      const sid = randomUUID();
      const createdAt = now();
      const recipients = await groupRecipients({ ...me, id });
      await store.put("family-sos", sid, {
        id: sid, from: id, fromRef: me.ref, name: me.name, needs, note, location: where, recipients, seenBy: [],
        status: "sent", history: [{ status: "sent", at: createdAt }], createdAt, expiresAt: Math.ceil(createdAt / 1000) + SOS_TTL_S,
      }, null);
      const previous = me.sos;
      await update("family-member", id, (m) => ({ ...m, sos: sid, status: { value: "needHelp", at: createdAt }, updatedAt: createdAt }));
      if (previous) await update("family-sos", previous, (s) => s && s.status !== "resolved"
        ? { ...s, status: "resolved", history: [...s.history, { status: "resolved", at: createdAt }] } : undefined);
      await notify(recipients, { type: "sos", name: me.name, id: sid });
      return json(200, await snapshot(id));
    }
    if (method === "POST" && parts[0] === "sos" && parts.length === 3) {
      const sid = parts[1];
      const sos = await sosView(sid);
      if (!sos) return json(404);
      if (parts[2] === "resolve") {
        if (sos.from !== id) return json(404);
        await update("family-sos", sid, (s) => s.status === "resolved" ? undefined
          : { ...s, status: "resolved", history: [...s.history, { status: "resolved", at: now() }] });
        // "I'm OK now": the SOS set needHelp, so ending it reports safe to the family.
        await update("family-member", id, (m) => ({ ...m, status: { value: "safe", at: now() }, updatedAt: now() }));
        return json(200, await snapshot(id));
      }
      if (parts[2] === "seen") {
        if (!sos.recipients.includes(id)) return json(404);
        await update("family-sos", sid, (s) => s.seenBy.includes(me.ref) ? undefined : { ...s, seenBy: [...s.seenBy, me.ref] });
        return json(200, await snapshot(id));
      }
    }
    return json(404);
  }

  const publicReport = (id, r, viewer) => ({
    id, type: r.type, intensity: r.intensity, latitude: r.latitude, longitude: r.longitude, note: r.note,
    hasPhoto: r.hasPhoto, status: r.status, confirmations: r.confirmations.length, createdAt: r.createdAt,
    mine: r.by === viewer, confirmedByMe: r.confirmations.includes(viewer), flaggedByMe: r.flags.includes(viewer),
  });

  async function reports(id, method, parts, body, query) {
    if (method === "GET" && parts.length === 0) {
      const center = { latitude: Number(query.lat), longitude: Number(query.lon) };
      if (!validCoordinate(center.latitude, center.longitude)) return json(400);
      // shortcut: scans every live report; move to a geohash index once reports outgrow one table page.
      const all = await store.list("community-report");
      const nearby = all.filter(([, r]) => r.expiresAt * 1000 > now() && r.status !== "hidden" &&
        distanceMeters(center, r) <= REPORT_RADIUS_M).sort(([, a], [, b]) => b.createdAt - a.createdAt).slice(0, 200);
      return json(200, { reports: nearby.map(([rid, r]) => publicReport(rid, r, id)) });
    }
    if (method === "POST" && parts.length === 0) {
      const note = text(body.note ?? "", 280);
      const intensity = body.type === "feltShaking" ? body.intensity : null;
      if (!REPORT_TYPES.includes(body.type) || !validCoordinate(body.latitude, body.longitude) || note === null ||
          (body.type === "feltShaking" && !INTENSITIES.includes(intensity))) return json(400);
      let photo = null;
      if (body.photo !== undefined && body.photo !== null) {
        if (typeof body.photo !== "string") return json(400);
        photo = Buffer.from(body.photo, "base64");
        // JPEG only, by magic number; anything else is refused rather than stored.
        if (!photo.length || photo.length > MAX_PHOTO_BYTES || photo[0] !== 0xff || photo[1] !== 0xd8) return json(400);
      }
      const rid = randomUUID();
      const createdAt = now();
      if (photo) await photos.put(rid, photo);
      await store.put("community-report", rid, {
        by: id, type: body.type, intensity, latitude: body.latitude, longitude: body.longitude, note, hasPhoto: !!photo,
        status: "unconfirmed", confirmations: [], flags: [], createdAt, expiresAt: Math.ceil(createdAt / 1000) + REPORT_TTL_S,
      }, null);
      return json(200, publicReport(rid, (await store.get("community-report", rid)).data, id));
    }
    const rid = parts[0];
    const report = (await store.get("community-report", rid))?.data;
    if (!report || report.expiresAt * 1000 <= now() || report.status === "hidden") return json(404);
    if (method === "GET" && parts[1] === "photo" && parts.length === 2) return photoResponse(rid, report);
    if (method === "POST" && parts.length === 2 && (parts[1] === "confirm" || parts[1] === "flag")) {
      const field = parts[1] === "confirm" ? "confirmations" : "flags";
      const next = await update("community-report", rid, (r) => r[field].includes(id) || (field === "confirmations" && r.by === id)
        ? undefined : { ...r, [field]: [...r[field], id] });
      return json(200, publicReport(rid, next, id));
    }
    return json(404);
  }

  async function photoResponse(rid, report) {
    if (!report.hasPhoto) return json(404);
    const bytes = await photos.get(rid);
    if (!bytes) return json(404);
    return { statusCode: 200, headers: { "content-type": "image/jpeg", "cache-control": "private, max-age=3600" },
      isBase64Encoded: true, body: Buffer.from(bytes).toString("base64") };
  }

  async function desk(method, parts, body) {
    if (method === "GET" && parts[0] === "state" && parts.length === 1) {
      const sos = (await store.list("family-sos")).map(([, s]) => s).filter((s) => s.expiresAt * 1000 > now())
        .sort((a, b) => b.createdAt - a.createdAt).map(({ id, name, needs, note, location, status, history, createdAt, recipients, seenBy }) =>
          ({ id, name, needs, note, location, status, history, createdAt, recipients: recipients.length, seen: seenBy.length }));
      const reportList = (await store.list("community-report")).filter(([, r]) => r.expiresAt * 1000 > now())
        .sort(([, a], [, b]) => b.createdAt - a.createdAt)
        .map(([id, r]) => ({ ...publicReport(id, r, null), flags: r.flags.length }));
      return json(200, { sos, reports: reportList });
    }
    if (method === "POST" && parts[0] === "sos" && parts.length === 2) {
      if (!SOS_STATES.includes(body.status) || body.status === "sent") return json(400);
      const next = await update("family-sos", parts[1], (s) => !s ? undefined : s.status === body.status ? s
        : { ...s, status: body.status, history: [...s.history, { status: body.status, at: now(), by: "desk" }] });
      if (!next) return json(404);
      await notify([next.from], { type: "sosStatus", status: body.status, id: next.id });
      return json(204);
    }
    if (parts[0] === "reports" && parts.length >= 2) {
      const rid = parts[1];
      if (method === "GET" && parts[2] === "photo") {
        const report = (await store.get("community-report", rid))?.data;
        return report ? photoResponse(rid, report) : json(404);
      }
      if (method === "POST" && parts.length === 2) {
        if (!REPORT_STATES.includes(body.status)) return json(400);
        const next = await update("community-report", rid, (r) => r && { ...r, status: body.status });
        return next ? json(204) : json(404);
      }
    }
    return json(404);
  }

  return async (event) => {
    const method = event.requestContext?.http?.method;
    const path = (event.rawPath ?? "").replace(/\/+$/, "") || "/";
    if (path === "/desk" || path.startsWith("/desk/")) {
      if (method === "GET" && Object.hasOwn(deskAssets, path)) {
        const [type, body] = deskAssets[path];
        return { statusCode: 200, headers: { ...securityHeaders, "content-type": type }, body };
      }
      const key = event.headers?.authorization?.match(/^Bearer (\S{4,128})$/)?.[1];
      if (!deskKey || !key || key !== deskKey) return json(401);
      const parsed = parseBody(event, 1024);
      if (parsed === undefined) return json(400);
      return desk(method, path.split("/").slice(3), parsed);
    }
    const bearer = event.headers?.authorization?.match(/^Bearer ([a-f0-9]{64}\.[a-f0-9]{64})$/)?.[1];
    const id = bearer && await authenticate(bearer);
    if (!id) return json(403);
    const isReportUpload = method === "POST" && path === "/v2/reports";
    const body = parseBody(event, isReportUpload ? 1_700_000 : 8192);
    if (body === undefined) return json(400);
    const parts = path.split("/").slice(3);
    if (path === "/v2/family" || path.startsWith("/v2/family/")) return family(id, method, parts, body);
    if (path === "/v2/reports" || path.startsWith("/v2/reports/")) return reports(id, method, parts, body, event.queryStringParameters ?? {});
    return json(404);
  };
}

function parseBody(event, limit) {
  if (event.body === undefined || event.body === null || event.body === "") return {};
  if (event.isBase64Encoded || typeof event.body !== "string" || Buffer.byteLength(event.body) > limit) return undefined;
  try {
    const value = JSON.parse(event.body);
    return value && typeof value === "object" && !Array.isArray(value) ? value : undefined;
  } catch { return undefined; }
}
