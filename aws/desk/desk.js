// Demo support desk: lists SOS and damage reports and changes their status. Polls every 5 s.
const NEEDS = {
  medicine: "薬が必要", hearing: "耳が聞こえにくい", wheelchair: "車椅子", noJapanese: "日本語が苦手",
  allergy: "食物アレルギー", injured: "けが", chronic: "持病", lostFamily: "家族とはぐれた",
};
const SOS_STATUS = { sent: "未受付", received: "受付済み", responding: "対応中", resolved: "解決" };
const REPORT_TYPES = {
  flooding: "冠水", fallenTree: "倒木", roadBlocked: "通行止め", stepGap: "段差・陥没", powerOutage: "停電",
  buildingDamage: "建物被害", feltShaking: "体感震度",
};
const REPORT_STATUS = { unconfirmed: "未確認", confirmed: "確認済み", resolved: "解消", hidden: "非表示" };

let key = "";
try { key = sessionStorage.getItem("deskKey") ?? ""; } catch {}
const $ = (id) => document.getElementById(id);
const time = (ms) => new Date(ms).toLocaleString("ja-JP", { month: "numeric", day: "numeric", hour: "2-digit", minute: "2-digit" });
const el = (tag, attrs = {}, ...children) => {
  const node = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (k === "class") node.className = v;
    else if (k.startsWith("on")) node.addEventListener(k.slice(2), v);
    else if (v !== false && v !== undefined) node.setAttribute(k, v);
  }
  for (const c of children.flat()) if (c !== null && c !== undefined && c !== false) node.append(c);
  return node;
};
const api = async (path, options = {}) => {
  const response = await fetch(path, { ...options, headers: { authorization: "Bearer " + key, "content-type": "application/json" } });
  if (response.status === 401) throw new Error("auth");
  if (!response.ok) throw new Error(String(response.status));
  return response.status === 204 ? null : response.json();
};
const mapLink = (loc) => loc && el("a", { href: `https://maps.apple.com/?ll=${loc.latitude},${loc.longitude}&q=SOS`, target: "_blank", rel: "noreferrer" },
  `地図で見る（${loc.latitude.toFixed(5)}, ${loc.longitude.toFixed(5)}）`);

function sosCard(s) {
  const next = { sent: ["received", "受付する"], received: ["responding", "対応開始"], responding: ["resolved", "解決にする"] }[s.status];
  return el("div", { class: "card" + (s.status === "sent" ? " urgent" : "") },
    el("div", { class: "row" },
      el("span", { class: "title" }, s.name || "（名前未設定）"),
      el("span", { class: "badge " + (s.status === "sent" ? "danger" : s.status === "resolved" ? "green" : "") }, SOS_STATUS[s.status])),
    el("div", { class: "row" }, s.needs.length ? s.needs.map((n) => el("span", { class: "badge dark" }, NEEDS[n] ?? n)) : el("span", { class: "muted" }, "困りごとの選択なし")),
    s.note && el("p", {}, s.note),
    mapLink(s.location) ?? el("p", { class: "muted" }, "位置情報なし"),
    el("p", { class: "muted" }, `${time(s.createdAt)} 受信 ・ 家族 ${s.seen}/${s.recipients} 人が確認`),
    next && el("div", { class: "row" }, el("button", { class: "primary", onclick: () => setSos(s.id, next[0]) }, next[1])));
}

function reportCard(r) {
  const title = REPORT_TYPES[r.type] + (r.type === "feltShaking" ? ` ${r.intensity.replace("-", "弱").replace("+", "強")}（体感・公式ではない）` : "");
  return el("div", { class: "card" },
    el("div", { class: "row" },
      el("span", { class: "title" }, title),
      el("span", { class: "badge " + (r.status === "confirmed" ? "green" : r.status === "hidden" ? "dark" : "") }, REPORT_STATUS[r.status]),
      r.flags ? el("span", { class: "badge danger" }, `通報 ${r.flags}`) : null),
    r.note && el("p", {}, r.note),
    el("p", { class: "muted" }, `${time(r.createdAt)} ・ 確認 ${r.confirmations} 人`),
    mapLink(r),
    el("div", { class: "row" },
      r.hasPhoto && el("button", { onclick: () => showPhoto(r.id) }, "写真を見る"),
      ["confirmed", "resolved", "hidden"].filter((s) => s !== r.status).map((s) =>
        el("button", { class: s === "confirmed" ? "accent" : "", onclick: () => setReport(r.id, s) }, { confirmed: "確認済みにする", resolved: "解消にする", hidden: "非表示にする" }[s]))));
}

async function refresh() {
  if (!key) return;
  try {
    const state = await api("/desk/api/state");
    $("sos").replaceChildren(...(state.sos.length ? state.sos.map(sosCard) : [el("p", { class: "muted" }, "SOSはまだありません。")]));
    $("reports").replaceChildren(...(state.reports.length ? state.reports.map(reportCard) : [el("p", { class: "muted" }, "報告はまだありません。")]));
    $("sos-count").textContent = String(state.sos.filter((s) => s.status === "sent").length);
    $("report-count").textContent = String(state.reports.filter((r) => r.status === "unconfirmed").length);
  } catch (error) {
    $("sos").replaceChildren(el("p", { class: "muted" }, error.message === "auth" ? "窓口キーが正しくありません。" : "読み込めませんでした。"));
  }
}

async function setSos(id, status) { await api(`/desk/api/sos/${id}`, { method: "POST", body: JSON.stringify({ status }) }); refresh(); }
async function setReport(id, status) { await api(`/desk/api/reports/${id}`, { method: "POST", body: JSON.stringify({ status }) }); refresh(); }
async function showPhoto(id) {
  const response = await fetch(`/desk/api/reports/${id}/photo`, { headers: { authorization: "Bearer " + key } });
  if (!response.ok) return;
  const img = $("photo").querySelector("img");
  URL.revokeObjectURL(img.src);
  img.src = URL.createObjectURL(await response.blob());
  $("photo").showModal();
}

$("login").addEventListener("submit", (event) => {
  event.preventDefault();
  key = $("key").value.trim();
  try { sessionStorage.setItem("deskKey", key); } catch {}
  refresh();
});
$("close-photo").addEventListener("click", () => $("photo").close());
$("key").value = key;
refresh();
setInterval(refresh, 5000);
