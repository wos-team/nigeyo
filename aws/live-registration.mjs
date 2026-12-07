import { createHash, timingSafeEqual } from "node:crypto";
import { createOperationsHandler } from "./operations/handler.mjs";
import { GetObjectCommand, PutObjectCommand, S3Client } from "@aws-sdk/client-s3";
import { readAWSSecret, loadAPNsSecret, loadCachedAPNsSecret, makeHandler, providerToken, readConfig, sendToAPNs } from "./apns-training/index.mjs";
import { validActivityRegistration } from "./apns-training/activity-push.mjs";
import { validSubscription } from "../server/monitoring/regions.mjs";

import { communityHandler } from "./community.mjs";
import { authorized, dynamoRecords, installationStore } from "./installation-store.mjs";
import { selfRegistrationHandler } from "./self-registration.mjs";

const client = new S3Client({});
export const disabledSubscription = { version: 2, enabled: false, targets: [] };

export function deviceFingerprint(device) {
  return createHash("sha256").update(device.deviceToken.toLowerCase()).digest("hex");
}

function subscriptionKey(device) {
  return device.id ? `subscriptions/${deviceFingerprint(device)}.json` : "live-subscription.json";
}

export async function loadLiveSubscription(bucket, device) {
  try {
    const result = await client.send(new GetObjectCommand({ Bucket: bucket, Key: subscriptionKey(device) }));
    const subscription = JSON.parse(await result.Body.transformToString());
    if (!validSubscription(subscription)) throw new Error("Invalid live subscription");
    return subscription;
  } catch (error) {
    if (error.name !== "NoSuchKey") throw error;
    return disabledSubscription;
  }
}

export function registrationHandler({ getDevices, save, saveActivity }) {
  return async (event) => {
    const supplied = event.headers?.authorization?.match(/^Bearer ([0-9a-f]{32,512})$/i)?.[1]?.toLowerCase();
    if (!supplied) return { statusCode: 403 };
    const credential = Buffer.from(supplied);
    const device = (await getDevices()).find(({ deviceToken }) =>
      deviceToken.length === credential.length &&
      timingSafeEqual(credential, Buffer.from(deviceToken.toLowerCase())));
    if (!device) return { statusCode: 403 };
    if (event.isBase64Encoded || typeof event.body !== "string" || Buffer.byteLength(event.body) > 8192) {
      return { statusCode: 400 };
    }
    let subscription;
    try { subscription = JSON.parse(event.body); }
    catch { return { statusCode: 400 }; }
    if (event.rawPath === "/activity") {
      if (!saveActivity || !validUpdateToken(subscription)) return { statusCode: 400 };
      await saveActivity(device, subscription);
      return { statusCode: 204 };
    }
    if (!validSubscription(subscription) ||
        (Object.hasOwn(subscription, "activity") && !validActivityRegistration(subscription.activity))) {
      return { statusCode: 400 };
    }
    await save(device, subscription.enabled ? subscription : disabledSubscription);
    return { statusCode: 204 };
  };
}

const legacyHandler = registrationHandler({
  saveActivity: saveUpdateToken,
  getDevices: async () => {
    const { SecretString } = await loadAPNsSecret();
    const config = readConfig(SecretString);
    return config.devices ?? [{ deviceToken: config.deviceToken }];
  },
  save: (device, subscription) => client.send(new PutObjectCommand({
    Bucket: process.env.STATE_BUCKET, Key: subscriptionKey(device), ContentType: "application/json",
    Body: JSON.stringify(subscription),
  })),
});

const installationTable = process.env.INSTALLATION_TABLE;
const store = installationTable ? installationStore(installationTable) : null;
const androidEnabled = process.env.ANDROID_DELIVERY_ENABLED === "true";
const registerSelf = store && selfRegistrationHandler(store, { validUpdateToken, androidEnabled });

// Family, SOS and damage reports share the installation table (own kinds) and keep photos in the state bucket.
async function sendCommunityAlert(ids, message) {
  const text = {
    sos: { title: "SOS", body: `${message.name || "家族"}さんが助けを求めています / ${message.name || "Family"} needs help` },
    sosStatus: { title: "SOS", body: "支援窓口（デモ）が状況を更新しました / The support desk updated your SOS" },
    familyInvite: { title: "nigeyo", body: `${message.name || "家族"}さんから「${message.group}」への招待 / Group invitation` },
  }[message.type];
  if (!text || !ids.length) return;
  try {
    const secret = await loadCachedAPNsSecret();
    const config = readConfig(secret.SecretString, { signingOnly: true });
    const jwt = providerToken(config, Math.floor(Date.now() / 1000));
    await Promise.all(ids.map(async (id) => {
      const record = await store.get(id);
      if (!record?.deviceToken || record.platform === "android" || record.invalidDeviceToken === record.deviceToken) return;
      await sendToAPNs({
        ":method": "POST", ":path": `/3/device/${record.deviceToken}`, "content-type": "application/json",
        authorization: `bearer ${jwt}`, "apns-topic": config.bundleId, "apns-push-type": "alert", "apns-priority": "10",
      }, { aps: { alert: text, sound: "default" }, nigeyoType: "community", communityType: message.type });
    }));
  } catch (error) {
    console.error("community alert failed", error.name); // best effort: the app also polls while open
  }
}

const community = store && communityHandler({
  store: dynamoRecords(installationTable),
  photos: {
    put: (id, bytes) => client.send(new PutObjectCommand({ Bucket: process.env.STATE_BUCKET, Key: `reports/${id}.jpg`, ContentType: "image/jpeg", Body: bytes })),
    get: async (id) => {
      try {
        const result = await client.send(new GetObjectCommand({ Bucket: process.env.STATE_BUCKET, Key: `reports/${id}.jpg` }));
        return Buffer.from(await result.Body.transformToByteArray());
      } catch (error) {
        if (error.name === "NoSuchKey") return null;
        throw error;
      }
    },
  },
  authenticate: async (bearer) => {
    const [id, credential] = bearer.split(".");
    return authorized(await store.get(id), credential) ? id : null;
  },
  notify: sendCommunityAlert,
  deskKey: process.env.COMMUNITY_DESK_KEY || undefined,
});
const isCommunityPath = (path) => /^\/(?:v2\/family|v2\/reports|desk)(?:\/|$)/.test(path ?? "");

export const handler = (event) => {
  if (isCommunityPath(event.rawPath)) return community ? community(event) : { statusCode: 404 };
  if (event.rawPath?.startsWith("/v2/")) return registerSelf ? registerSelf(event) : { statusCode: 404 };
  return installationTable ? { statusCode: 410 } : legacyHandler(event);
};

export const trainingHandler = makeHandler({
  publishAndroid: androidEnabled && store ? store.publishAndroid : undefined,
  installationSource: store ? (id) => store.get(id) : undefined,
  loadSecret: store ? loadCachedAPNsSecret : loadAPNsSecret,
  subscriptionSource: process.env.STATE_BUCKET
    ? (device) => loadLiveSubscription(process.env.STATE_BUCKET, device)
    : undefined,
});

let opsConfig;
async function loadOperationsConfig() {
  if (opsConfig && Date.now() < opsConfig.expires) return opsConfig.value;
  const result = await readAWSSecret(process.env.OPS_SECRET_ARN);
  const value = JSON.parse(result.SecretString);
  opsConfig = { value, expires: Date.now() + 60_000 };
  return value;
}

export const operationsHandler = store && process.env.OPS_SECRET_ARN ?
  createOperationsHandler({ loadConfig: loadOperationsConfig, store, training: trainingHandler,
    allowShortKey: process.env.OPS_ALLOW_SHORT_KEY === "true" }) : undefined;

function updateTokenKey(device, hazard) {
  return `activity-updates/${deviceFingerprint(device)}/${hazard}.json`;
}

async function readUpdateToken(bucket, device, hazard) {
  try {
    const result = await client.send(new GetObjectCommand({ Bucket: bucket, Key: updateTokenKey(device, hazard) }));
    return { value: JSON.parse(await result.Body.transformToString()), etag: result.ETag };
  } catch (error) {
    if (error.name !== "NoSuchKey") throw error;
    return {};
  }
}

export async function loadActivityUpdate(bucket, device, hazard) {
  return (await readUpdateToken(bucket, device, hazard)).value;
}

function validUpdateToken(value) {
  return !!value && validActivityRegistration({ token: value.token, language: "en" }) &&
    ["earthquake", "tsunami"].includes(value.hazard) &&
    typeof value.sessionId === "string" && /^[\da-f]{8}(?:-[\da-f]{4}){3}-[\da-f]{12}$/i.test(value.sessionId) &&
    typeof value.sourceEventId === "string" && value.sourceEventId.length > 0 && value.sourceEventId.length <= 128 &&
    typeof value.issuedAt === "string" && Number.isFinite(Date.parse(value.issuedAt)) &&
    Date.parse(value.issuedAt) >= Date.now() - 8 * 3600_000 && Date.parse(value.issuedAt) <= Date.now() + 5000;
}

async function saveUpdateToken(device, value) {
  const bucket = process.env.STATE_BUCKET;
  for (let attempt = 0; attempt < 3; attempt++) {
    const current = await readUpdateToken(bucket, device, value.hazard);
    if (current.value && Date.parse(current.value.issuedAt) > Date.parse(value.issuedAt)) return;
    try {
      await client.send(new PutObjectCommand({
        Bucket: bucket, Key: updateTokenKey(device, value.hazard), ContentType: "application/json",
        Body: JSON.stringify(value),
        ...(current.etag ? { IfMatch: current.etag } : { IfNoneMatch: "*" }),
      }));
      return;
    } catch (error) {
      if (![409, 412].includes(error.$metadata?.httpStatusCode)) throw error;
    }
  }
  throw new Error("Activity registration was updated concurrently");
}
